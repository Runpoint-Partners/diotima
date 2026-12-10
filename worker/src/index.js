// Diotima backend, for the iPhone app and the web app. Keeps every API key server-side.
// The iPhone app sends X-App-Key and signs in with Apple; the web app is let in by its origin and signs in
// with a code sent by email. Either way, everything that spends a key needs the session token.
//   GET  /relay           WebSocket: the metered voice session (token in the header, or ?token= from a browser)
//   POST /auth/apple      {identityToken} -> {token, account}
//   POST /auth/request-code {email} then POST /auth/verify-code {email, code} -> {token, email, account}
//   POST /flavors         {topic} -> {options:[{title, pitch, focus[]}]}  course "flavors" to pick from
//   POST /primer/start    {jobId, topic, vision?, subtopic?, minutes?, script?} -> job status (idempotent on jobId)
//   POST /primer/status   {jobId} -> job status
//   POST /primer/chunk    {jobId, index} -> audio/mpeg for one recorded part
//   POST /primer/cancel   {jobId} -> stops the job (and its spending)
//   POST /primer/done     {jobId} -> app has the audio; delete it here
//
// A primer is made by a PrimerJob Durable Object, one step per alarm (write the script, then record one
// part per alarm), so it keeps going after the phone closes the app. Audio parts are kept in the job's
// storage until the app downloads them.

import { DurableObject } from "cloudflare:workers";
import { Account } from "./account.js";
import { verifyAppleToken, issueToken, readToken } from "./auth.js";
import { normalizeEmail, emailToUserId, generateCode, hashCode, sendLoginEmail } from "./email.js";
import { stripe, verifyWebhook } from "./stripe.js";
import { chargeForCreditCents, RECHARGE_CENTS } from "./pricing.js";
import { createShare, uploadAudio, getShare, getAudio, uploadOgImage, getOgImage } from "./share.js";

export { Account };


function json(body, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store" },
  });
}

async function safeEqual(a, b) {
  const enc = new TextEncoder();
  const [ha, hb] = await Promise.all([
    crypto.subtle.digest("SHA-256", enc.encode(a)),
    crypto.subtle.digest("SHA-256", enc.encode(b)),
  ]);
  const x = new Uint8Array(ha), y = new Uint8Array(hb);
  let diff = 0;
  for (let i = 0; i < x.length; i++) diff |= x[i] ^ y[i];
  return diff === 0;
}

// ---------- The web app ----------

/// The request's origin, if it is one of the web app's (ALLOWED_ORIGINS, comma-separated). A browser can't
/// keep an app key secret, so its origin stands in for one. Like the app key, this only keeps stray traffic
/// out: anything that spends a key still needs a session token.
function webOrigin(request, env) {
  const origin = request.headers.get("Origin");
  if (!origin) return null;
  const allowed = String(env.ALLOWED_ORIGINS || "").split(",").map((s) => s.trim()).filter(Boolean);
  return allowed.includes(origin) ? origin : null;
}

function corsHeaders(request, env) {
  const origin = webOrigin(request, env);
  if (!origin) return null;
  return {
    "Access-Control-Allow-Origin": origin,
    "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
    "Access-Control-Allow-Headers": "Authorization, Content-Type",
    "Access-Control-Max-Age": "86400",
    Vary: "Origin",
  };
}

const CODES_PER_IP_PER_DAY = 8;

class HttpError extends Error {
  constructor(status, message) { super(message); this.status = status; }
}

// ---------- OpenAI text (structured JSON) ----------

async function structured(env, { instructions, input, name, schema, effort = "low", apiKey }) {
  const res = await fetch("https://api.openai.com/v1/responses", {
    method: "POST",
    headers: { Authorization: `Bearer ${apiKey || env.OPENAI_API_KEY}`, "Content-Type": "application/json" },
    body: JSON.stringify({
      model: env.OPENAI_TEXT_MODEL || "gpt-5.5",
      reasoning: { effort },
      instructions,
      input,
      text: { format: { type: "json_schema", name, schema, strict: true } },
    }),
  });
  const data = await res.json().catch(() => null);
  if (!res.ok) {
    console.error("responses failed", res.status, data?.error?.message);
    throw new HttpError(502, "The writing model didn't respond. Try again.");
  }
  const text = data.output_text
    ?? data.output?.flatMap((o) => o.content ?? []).find((c) => c.type === "output_text")?.text;
  try { return JSON.parse(text); } catch { throw new HttpError(502, "The writing model returned something unreadable. Try again."); }
}

const FLAVORS_SCHEMA = {
  type: "object", additionalProperties: false, required: ["options"],
  properties: {
    options: {
      type: "array",
      items: {
        type: "object", additionalProperties: false, required: ["title", "pitch", "focus"],
        properties: {
          title: { type: "string" },
          pitch: { type: "string" },
          focus: { type: "array", items: { type: "string" } },
        },
      },
    },
  },
};

async function flavors(env, { topic }, apiKey) {
  if (!topic?.trim()) throw new HttpError(400, "Missing topic.");
  return structured(env, {
    name: "course_flavors",
    schema: FLAVORS_SCHEMA,
    apiKey,
    instructions:
      "You design short self-study courses. Given a topic, propose 4 distinct angles ('flavors') someone might " +
      "want, differing by goal and depth (e.g. practical day-one user, decision-maker overview, deep expert, " +
      "a specific role's perspective). Each: a 3-6 word title, a one-sentence pitch in plain English saying who " +
      "it's for and what they'll be able to do, and 4-6 short focus areas. No hype, no emoji.",
    input: `Topic: ${topic.trim().slice(0, 300)}`,
  });
}

// ---------- Primer script ----------

const SCRIPT_SCHEMA = {
  type: "object", additionalProperties: false, required: ["title", "outline", "lines"],
  properties: {
    title: { type: "string" },
    outline: { type: "string" },
    lines: {
      type: "array",
      items: {
        type: "object", additionalProperties: false, required: ["speaker", "text"],
        properties: { speaker: { type: "string", enum: ["host", "expert"] }, text: { type: "string" } },
      },
    },
  },
};

/// Line counts the model reliably follows; character caps are enforced in code (voice is billed per character).
const LENGTHS = { 5: { lines: 48, max: 5000 }, 10: { lines: 96, max: 9800 } };

function scriptInstructions(minutes, subtopic) {
  const { lines } = LENGTHS[minutes];
  const scope = subtopic
    ? `This episode zooms in on one part of the topic. Assume the listener has the basic big picture; go deeper on this part: what it is, how it actually works step by step, the decisions and trade-offs, a worked real-world example, the common mistakes, and how it connects to the rest of the topic.`
    : `This episode is the big-picture primer: a hook in the first 20 seconds, then what it is and why it matters, then the 4-6 core ideas in a sensible order each anchored to a concrete example, then common misconceptions, then a quick recap of the mental model to carry into practice.`;
  return `You write primer podcast episodes: two hosts having a real, engaging conversation that teaches a listener, about ${minutes} minutes long, before they study the subject in depth with a tutor.

Hosts:
- host: Maya, curious and quick, asks what a smart newcomer would ask, pushes for concrete examples, sums things up in plain words.
- expert: Theo, has done this for years, explains with specific real-world scenarios, numbers and stories, admits nuance.

${scope}

Style:
- Sounds like NotebookLM's Audio Overviews: natural back-and-forth, short turns, interruptions and reactions ("Wait, so...", "Right, and that's the part people miss."), a little humor, genuine enthusiasm. Never a lecture with one host monologuing.
- Plain spoken English. No lists read aloud, no headings, no URLs, no markdown, no stage directions in prose.
- You may add sparing audio tags inside text, in square brackets, at most one every few lines: [laughs], [chuckles], [sighs], [excited], [curious], [thoughtful]. Never anything else in brackets.
- Length is strict: exactly ${lines} lines, every line between 60 and 150 characters (one or two full sentences). Longer scripts will be cut.
- Accuracy matters: if something varies by company, version or region, say so rather than inventing specifics.

Also return a title (under 60 characters) and an outline: 4-8 short lines summarizing what the episode covered, which a tutor will read later to know what the listener has heard.`;
}

async function writeScript(env, { topic, vision, subtopic, minutes, userKey }) {
  const input = [
    `Topic: ${topic.trim().slice(0, 300)}`,
    `The listener's goal for this course: ${(vision || "a practical, well-rounded overview").slice(0, 1200)}`,
    subtopic ? `This episode's focus: ${subtopic.slice(0, 300)}` : null,
  ].filter(Boolean).join("\n");
  const script = await structured(env, {
    name: "podcast_script", schema: SCRIPT_SCHEMA, instructions: scriptInstructions(minutes, subtopic), input, effort: "medium",
    apiKey: userKey || undefined,
  });
  return capScript(script, LENGTHS[minutes].max);
}

const scriptLength = (s) => s.lines.reduce((n, l) => n + l.text.length, 0);

/// Drop middle lines (never the opening hook or the closing recap) until the script fits the budget.
function capScript(script, max) {
  while (scriptLength(script) > max && script.lines.length > 16) {
    script.lines.splice(Math.floor(script.lines.length * 0.6), 1);
  }
  return script;
}

/// A script sent by the app, made safe to record: the right shape, and never over the character budget
/// the primer was charged for. `capScript` alone stops at 16 lines, however long each line is.
function cleanScript(script, max) {
  const lines = (Array.isArray(script?.lines) ? script.lines : [])
    .filter((l) => l && typeof l.text === "string" && l.text.trim())
    .slice(0, 200)
    .map((l) => ({ speaker: l.speaker === "expert" ? "expert" : "host", text: l.text.slice(0, 400) }));
  if (!lines.length) return null;
  const clean = capScript({ title: String(script.title || "").slice(0, 120), outline: String(script.outline || "").slice(0, 1500), lines }, max);
  while (scriptLength(clean) > max && clean.lines.length > 1) clean.lines.pop();
  if (scriptLength(clean) > max) clean.lines[0].text = clean.lines[0].text.slice(0, max);
  return clean;
}

/// Split at speaker turns into requests under the dialogue API's ~2,000 character limit.
function planChunks(lines, limit = 1800) {
  const chunks = [[]];
  let size = 0;
  for (const line of lines) {
    if (size + line.text.length > limit && chunks.at(-1).length) { chunks.push([]); size = 0; }
    chunks.at(-1).push(line);
    size += line.text.length;
  }
  return chunks.filter((c) => c.length);
}

// ---------- ElevenLabs ----------

async function recordDialogue(env, lines) {
  const voices = { host: env.VOICE_HOST, expert: env.VOICE_EXPERT };
  const inputs = lines.map((l) => ({ text: String(l.text).slice(0, 2000), voice_id: voices[l.speaker] || voices.host }));
  const res = await fetch("https://api.elevenlabs.io/v1/text-to-dialogue?output_format=mp3_44100_128", {
    method: "POST",
    headers: { "xi-api-key": env.ELEVENLABS_API_KEY, "Content-Type": "application/json" },
    body: JSON.stringify({ model_id: env.ELEVENLABS_MODEL || "eleven_v4", inputs }),
  });
  if (!res.ok) {
    const body = await res.text();
    console.error("elevenlabs failed", res.status, body.slice(0, 300));
    if (res.status === 401 || res.status === 402 || /quota|credits|limit/i.test(body)) {
      throw new HttpError(402, "The podcast voice account is out of characters for this billing period.");
    }
    throw new HttpError(502, "Couldn't record part of the podcast.");
  }
  return new Uint8Array(await res.arrayBuffer());
}

// ---------- OpenAI voices (own-key primers: the learner's key pays) ----------

const OPENAI_VOICES = { host: "coral", expert: "ash" };
const OPENAI_TTS_STYLE = {
  host: "A curious, quick, warm podcast co-host. Natural conversational energy, genuine reactions.",
  expert: "A seasoned expert podcast guest: relaxed, confident, concrete, a little dry humor.",
};

/// One chunk as a WAV: each line voiced separately (24 kHz 16-bit PCM) and joined.
async function recordOpenAIDialogue(apiKey, lines) {
  const pcm = [];
  for (const line of lines) {
    const text = String(line.text).replace(/\[[^\]]*\]/g, "").replace(/\s+/g, " ").trim();
    if (!text) continue;
    const res = await fetch("https://api.openai.com/v1/audio/speech", {
      method: "POST",
      headers: { Authorization: `Bearer ${apiKey}`, "Content-Type": "application/json" },
      body: JSON.stringify({
        model: "gpt-4o-mini-tts", voice: OPENAI_VOICES[line.speaker] || OPENAI_VOICES.host,
        input: text, instructions: OPENAI_TTS_STYLE[line.speaker] || OPENAI_TTS_STYLE.host, response_format: "pcm",
      }),
    });
    if (!res.ok) {
      const body = await res.text();
      console.error("openai tts failed", res.status, body.slice(0, 200));
      if (res.status === 401) throw Object.assign(new HttpError(402, "Your OpenAI API key was rejected. Check it in Settings."), { final: true });
      if (res.status === 429) throw new HttpError(429, "Your OpenAI account is rate-limited or out of credit.");
      throw new HttpError(502, "Couldn't record part of the podcast.");
    }
    pcm.push(new Uint8Array(await res.arrayBuffer()));
    pcm.push(new Uint8Array(24000 * 2 * 0.25));   // a quarter-second beat between speakers
  }
  const size = pcm.reduce((n, p) => n + p.length, 0);
  const wav = new Uint8Array(44 + size);
  const v = new DataView(wav.buffer);
  const tag = (o, t) => [...t].forEach((c, i) => v.setUint8(o + i, c.charCodeAt(0)));
  tag(0, "RIFF"); v.setUint32(4, 36 + size, true); tag(8, "WAVE"); tag(12, "fmt ");
  v.setUint32(16, 16, true); v.setUint16(20, 1, true); v.setUint16(22, 1, true); v.setUint32(24, 24000, true);
  v.setUint32(28, 48000, true); v.setUint16(32, 2, true); v.setUint16(34, 16, true); tag(36, "data"); v.setUint32(40, size, true);
  let offset = 44;
  for (const p of pcm) { wav.set(p, offset); offset += p.length; }
  return wav;
}

/// Units left on the ElevenLabs plan. Measured: about 0.22 units per character on eleven_v4.
async function voiceAllowance(env) {
  const res = await fetch("https://api.elevenlabs.io/v1/user/subscription", { headers: { "xi-api-key": env.ELEVENLABS_API_KEY } });
  if (!res.ok) return null;
  const d = await res.json();
  return d.character_limit - d.character_count;
}
const UNITS_PER_CHARACTER = 0.3; // measured ~0.22; padded so the check errs toward refusing

// ---------- The primer job ----------

const PART_BYTES = 1_000_000;   // audio is stored in ≤1 MB pieces (Durable Object values cap at a few MB)
const MAX_ATTEMPTS = 3;
const KEEP_FOR_MS = 7 * 24 * 3600 * 1000;

export class PrimerJob extends DurableObject {
  async fetch(request) {
    const { action, input } = await request.json();
    if (action === "start") return json(await this.start(input));
    if (action === "status") return json(await this.status());
    if (action === "cancel") return json(await this.cancel());
    if (action === "done") { await this.ctx.storage.deleteAll(); await this.ctx.storage.deleteAlarm(); return json({ state: "gone" }); }
    if (action === "chunk") return this.chunk(input.index);
    return json({ error: "Unknown action" }, 400);
  }

  async start(input) {
    const existing = await this.ctx.storage.get("job");
    if (existing) return this.view(existing);   // same id again: never start a second job
    const minutes = input.minutes === 5 ? 5 : 10;
    const script = input.script ? cleanScript(input.script, LENGTHS[minutes].max) : null;
    const job = {
      state: script ? "recording" : "writing",
      topic: String(input.topic || "").slice(0, 300),
      vision: input.vision || "",
      subtopic: input.subtopic || "",
      minutes,
      script,
      // Who paid, set by the route and never by the app, so a primer that fails before recording can be refunded.
      jobId: String(input.jobId || ""),
      payer: input.__charged === true && typeof input.__payer === "string" ? input.__payer : null,
      chunks: null,
      chunksDone: 0,
      attempts: 0,
      error: null,
      createdAt: Date.now(),
      // The learner's own OpenAI key, if they use one: kept only while this job runs, then deleted.
      userKey: typeof input.openaiKey === "string" && input.openaiKey.startsWith("sk-") ? input.openaiKey : null,
    };
    job.voices = job.userKey ? "openai" : "elevenlabs";
    if (!job.topic) return { state: "failed", error: "Missing topic." };
    job.chunkLimit = Math.max(200, Math.min(1800, Number(input.chunkLimit) || 1800));   // smaller only for tests
    if (job.script) job.chunks = planChunks(job.script.lines, job.chunkLimit);
    await this.ctx.storage.put("job", job);
    await this.ctx.storage.setAlarm(Date.now() + 100);
    return this.view(job);
  }

  async status() {
    const job = await this.ctx.storage.get("job");
    return job ? this.view(job) : { state: "missing" };
  }

  async cancel() {
    const job = await this.ctx.storage.get("job");
    await this.ctx.storage.deleteAlarm();
    if (job) { if (job.state !== "ready") job.state = "cancelled"; job.userKey = null; await this.ctx.storage.put("job", job); }
    return job ? this.view(job) : { state: "missing" };
  }

  async chunk(index) {
    const count = await this.ctx.storage.get(`chunk-${index}-parts`);
    if (!count) return json({ error: "Not recorded yet." }, 404);
    const parts = [];
    for (let p = 0; p < count; p++) parts.push(await this.ctx.storage.get(`chunk-${index}-${p}`));
    const type = (await this.ctx.storage.get(`chunk-${index}-type`)) || "audio/mpeg";
    return new Response(new Blob(parts), { headers: { "Content-Type": type, "Cache-Control": "no-store" } });
  }

  view(job) {
    return {
      state: job.state,
      title: job.script?.title ?? null,
      outline: job.script?.outline ?? null,
      lines: job.state === "ready" ? job.script.lines : undefined,
      chunkCount: job.chunks?.length ?? null,
      chunksDone: job.chunksDone,
      subtopic: job.subtopic || null,
      minutes: job.minutes,
      voices: job.voices,
      error: job.error,
    };
  }

  /// One step per alarm. Never throws: a thrown alarm is retried by the platform, which could pay for a part twice.
  async alarm() {
    const job = await this.ctx.storage.get("job");
    if (!job) return;
    if (job.state === "ready" || job.state === "failed" || job.state === "cancelled") {
      if (job.refundDue) return this.refund(job);
      if (Date.now() - job.createdAt > KEEP_FOR_MS) await this.ctx.storage.deleteAll();   // never downloaded
      return;
    }
    try {
      if (job.state === "writing") {
        job.script = await writeScript(this.env, job);
        job.chunks = planChunks(job.script.lines, job.chunkLimit);
        // Refuse up front if the plan can't fit the voice allowance, before spending any of it.
        const left = job.userKey ? null : await voiceAllowance(this.env);
        const needed = Math.ceil(scriptLength(job.script) * UNITS_PER_CHARACTER);
        if (left !== null && left < needed) {
          throw Object.assign(new Error(`Not enough podcast voice characters left this month (needs about ${needed}, ${left} left).`), { final: true });
        }
        job.state = "recording";
      } else if (job.state === "recording") {
        const i = job.chunksDone;
        if (!(await this.ctx.storage.get(`chunk-${i}-parts`))) {
          const audio = job.userKey ? await recordOpenAIDialogue(job.userKey, job.chunks[i]) : await recordDialogue(this.env, job.chunks[i]);
          // The job may have been cancelled while we waited; don't store or continue.
          const now = await this.ctx.storage.get("job");
          if (now?.state === "cancelled") return;
          const pieces = Math.ceil(audio.length / PART_BYTES);
          for (let p = 0; p < pieces; p++) await this.ctx.storage.put(`chunk-${i}-${p}`, audio.slice(p * PART_BYTES, (p + 1) * PART_BYTES));
          await this.ctx.storage.put(`chunk-${i}-type`, job.userKey ? "audio/wav" : "audio/mpeg");
          await this.ctx.storage.put(`chunk-${i}-parts`, pieces);
        }
        job.chunksDone = i + 1;
        if (job.chunksDone >= job.chunks.length) job.state = "ready";
      }
      job.attempts = 0;
      job.error = null;
    } catch (err) {
      job.attempts += 1;
      console.error("primer step failed", job.state, job.attempts, err.message);
      if (err.final || err.status === 402 || job.attempts >= MAX_ATTEMPTS) {
        job.state = "failed";
        job.error = err.message || "Something went wrong.";
        // Nothing was recorded, so nothing was spent on voices: give the free time or credit back.
        if (job.payer && job.chunksDone === 0) job.refundDue = true;
      }
    }
    const latest = await this.ctx.storage.get("job");
    if (latest?.state === "cancelled") { if (latest.userKey) { latest.userKey = null; await this.ctx.storage.put("job", latest); } return; }
    if (!["writing", "recording"].includes(job.state)) job.userKey = null;   // finished: forget the learner's key
    await this.ctx.storage.put("job", job);
    if (job.state === "writing" || job.state === "recording") await this.ctx.storage.setAlarm(Date.now() + (job.attempts ? 15_000 : 100));
    else await this.ctx.storage.setAlarm(Date.now() + (job.refundDue ? 100 : KEEP_FOR_MS));   // refund, or housekeeping
  }

  /// Give back what a failed primer cost. Runs from the alarm, so it never throws: it tries again in a minute.
  async refund(job) {
    try {
      await account(this.env, job.payer, "primerRefund", { jobId: job.jobId });
      job.refundDue = false;
    } catch (err) {
      job.refundTries = (job.refundTries || 0) + 1;
      console.error("primer refund failed", job.refundTries, err.message);
      if (job.refundTries >= 10) job.refundDue = false;
    }
    await this.ctx.storage.put("job", job);
    await this.ctx.storage.setAlarm(Date.now() + (job.refundDue ? 60_000 : KEEP_FOR_MS));
  }
}

// ---------- Accounts ----------

function account(env, userId, action, input = {}) {
  const stub = env.ACCOUNT.get(env.ACCOUNT.idFromName(userId));
  return stub.fetch("https://account/", { method: "POST", body: JSON.stringify({ action, input: { ...input, userId } }) }).then((r) => r.json());
}

const validUser = (id) => typeof id === "string" && /^[A-Za-z0-9-]{16,64}$/.test(id);
const UPDATE_APP = "This version of Diotima is no longer supported. Update it from the App Store or TestFlight.";
const TOO_MANY_IDEAS = "That's a lot of course ideas for one day. Try again tomorrow.";
const FREE_TIME_USED = "Your free time with Diotima is used up. Add credit or your own OpenAI API key in Settings to keep going.";

/// Signed-in user from the session token. An id sent in the request body is never trusted: anyone could
/// make one up, and each new id would get its own free time.
async function currentUser(env, request) {
  const auth = request.headers.get("Authorization") || "";
  if (auth.startsWith("Bearer ") && env.SESSION_SECRET) {
    const id = await readToken(env.SESSION_SECRET, auth.slice(7));
    if (id && validUser(id)) return id;
  }
  return null;
}

async function requireUser(env, request) {
  const id = await currentUser(env, request);
  if (!id) throw new HttpError(401, "Please sign in again.");
  return id;
}

// ---------- Realtime relay (sessions on Diotima's key) ----------

/// Proxies the app's WebSocket to OpenAI with Diotima's key, so usage can be metered and a session
/// ended when credit runs out. `onUsage(usage, seconds)` returns false to stop the session.
async function relay(request, env, { model, onUsage }) {
  const upstreamRes = await fetch(`https://api.openai.com/v1/realtime?model=${model}`, {
    headers: { Upgrade: "websocket", Authorization: `Bearer ${env.OPENAI_API_KEY}` },
  });
  const upstream = upstreamRes.webSocket;
  if (!upstream) {
    console.error("relay upstream refused", upstreamRes.status);
    return json({ error: "Couldn't reach OpenAI." }, 502);
  }
  const [client, server] = Object.values(new WebSocketPair());
  upstream.accept();
  server.accept();
  let last = Date.now();
  let closed = false;
  const close = (code = 1000, reason = "") => {
    if (closed) return;
    closed = true;
    // A dropped upstream reports 1006 (or 1015), which close() refuses to send. Left as is, the throw
    // was swallowed and the phone's socket stayed open with nothing behind it.
    const sendable = code === 1000 || (code >= 1001 && code <= 1014 && code !== 1004 && code !== 1005 && code !== 1006) || (code >= 3000 && code <= 4999);
    if (!sendable) console.error("relay upstream dropped", code, reason);
    try { server.close(sendable ? code : 1011, String(reason || "").slice(0, 100)); } catch { try { server.close(1011); } catch {} }
    try { upstream.close(1000, "relay closed"); } catch {}
  };
  server.addEventListener("message", (e) => { try { upstream.send(e.data); } catch { close(1011); } });
  upstream.addEventListener("message", async (e) => {
    try { server.send(e.data); } catch { close(1011); return; }
    if (typeof e.data === "string" && e.data.includes('"response.done"') && onUsage) {
      try {
        const usage = JSON.parse(e.data).response?.usage;
        const now = Date.now();
        const keepGoing = await onUsage(usage, (now - last) / 1000);
        last = now;
        if (keepGoing === false) {
          server.send(JSON.stringify({ type: "error", error: { code: "insufficient_credit", message: "Out of credit." } }));
          close(4002, "out of credit");
        }
      } catch (err) { console.error("meter failed", err.message); }
    }
  });
  server.addEventListener("close", () => close());
  upstream.addEventListener("close", (e) => close(e.code === 1005 ? 1000 : e.code, e.reason));
  server.addEventListener("error", () => close(1011));
  upstream.addEventListener("error", () => close(1011));
  return new Response(null, { status: 101, webSocket: client });
}

// ---------- Stripe webhook ----------

/// Credits a user once per successful Diotima payment. The Stripe account is shared with another product,
/// so anything without Diotima metadata is ignored (and acknowledged).
async function stripeWebhook(request, env) {
  const payload = await request.text();
  if (!env.STRIPE_WEBHOOK_SECRET || !(await verifyWebhook(payload, request.headers.get("Stripe-Signature"), env.STRIPE_WEBHOOK_SECRET))) {
    return json({ error: "Bad signature" }, 400);
  }
  const event = JSON.parse(payload);
  const obj = event.data?.object || {};
  try {
    if (event.type === "checkout.session.completed" && obj.metadata?.kind === "socrates_credit" && obj.payment_status === "paid") {
      const pi = await stripe(env, "GET", `payment_intents/${obj.payment_intent}`);
      await account(env, obj.metadata.userId, "credit", {
        paymentId: pi.id, creditCents: Number(obj.metadata.creditCents), customer: obj.customer, paymentMethod: pi.payment_method,
      });
    } else if (event.type === "payment_intent.succeeded" && obj.metadata?.kind === "socrates_recharge") {
      await account(env, obj.metadata.userId, "credit", { paymentId: obj.id, creditCents: Number(obj.metadata.creditCents) });
    }
  } catch (err) {
    console.error("webhook handling failed", event.type, err.message);
    return json({ error: "retry" }, 500);   // Stripe retries
  }
  return json({ received: true });
}

// ---------- Router ----------

function job(env, body, action) {
  const id = String(body.jobId || "");
  if (!/^[A-Za-z0-9-]{8,64}$/.test(id)) throw new HttpError(400, "Missing or invalid jobId.");
  const stub = env.PRIMER_JOB.get(env.PRIMER_JOB.idFromName(id));
  return stub.fetch("https://job/", { method: "POST", body: JSON.stringify({ action, input: body }) });
}

const ROUTES = {
  // Builds before sign-in talked to OpenAI directly with a secret minted here. Nothing mints secrets now.
  "/session": async () => { throw new HttpError(410, UPDATE_APP); },
  "/account": async (env, body, request) => json(await account(env, await requireUser(env, request), "get")),
  "/usage/tick": async (env, body, request) => json(await account(env, await requireUser(env, request), "tick", { seconds: body.seconds })),
  "/auth/apple": async (env, body) => {
    if (!env.SESSION_SECRET) throw new HttpError(503, "Sign-in isn't set up.");
    let apple;
    try { apple = await verifyAppleToken(body.identityToken, env.BUNDLE_ID || "com.samgaddis.rapidtutor"); }
    catch (err) { console.error("apple token", err.message); throw new HttpError(401, "Couldn't verify your Apple sign-in."); }
    const userId = `apple-${apple.sub}`.replace(/[^A-Za-z0-9-]/g, "-").slice(0, 64);
    // The server decides who gets the tester allowance, from the email Apple verified. The app's word isn't taken.
    const testers = String(env.TESTER_EMAILS || "").toLowerCase().split(",").map((e) => e.trim()).filter(Boolean);
    const channel = apple.email && testers.includes(apple.email.toLowerCase()) ? "testflight" : "appstore";
    const acct = await account(env, userId, "init", { channel, email: apple.email });
    return json({ token: await issueToken(env.SESSION_SECRET, userId), account: acct });
  },
  // Web sign-in: a 6-digit code by email. Codes live in the AUTH_CODES namespace for ten minutes.
  "/auth/request-code": async (env, body, request) => {
    if (!env.SESSION_SECRET || !env.AUTH_CODES) throw new HttpError(503, "Sign-in isn't set up.");
    const email = normalizeEmail(body.email);
    if (!email) throw new HttpError(400, "Enter a valid email address.");
    // One code per address every 30 seconds. (KV entries can't expire sooner than 60, so it holds the time.)
    const lastSent = Number(await env.AUTH_CODES.get(`rate:${email}`));
    if (lastSent && Date.now() - lastSent < 30_000) throw new HttpError(429, "We just sent a code. Wait 30 seconds before asking for another.");
    // Each new address is another stretch of free time, so one network can only ask for a few codes a day.
    const ipKey = `ip:${request.headers.get("CF-Connecting-IP") || "unknown"}:${Math.floor(Date.now() / 86_400_000)}`;
    const ipCount = Number(await env.AUTH_CODES.get(ipKey)) || 0;
    if (ipCount >= CODES_PER_IP_PER_DAY) throw new HttpError(429, "Too many sign-in codes from this network today. Try again tomorrow.");
    await env.AUTH_CODES.put(ipKey, String(ipCount + 1), { expirationTtl: 86_400 });
    const code = generateCode();
    await env.AUTH_CODES.put(`otp:${email}`, JSON.stringify({ digest: await hashCode(env.SESSION_SECRET, email, code), attempts: 0 }), { expirationTtl: 600 });
    await env.AUTH_CODES.put(`rate:${email}`, String(Date.now()), { expirationTtl: 60 });
    let sent;
    try { sent = await sendLoginEmail(env, email, code); }
    catch (err) { throw new HttpError(502, "Couldn't send the sign-in email. Try again in a moment."); }
    return json({ ok: true, email, ...(sent.devCode ? { devCode: sent.devCode } : {}) });
  },
  "/auth/verify-code": async (env, body) => {
    if (!env.SESSION_SECRET || !env.AUTH_CODES) throw new HttpError(503, "Sign-in isn't set up.");
    const email = normalizeEmail(body.email);
    const code = String(body.code || "").replace(/\s+/g, "");
    if (!email || !/^\d{6}$/.test(code)) throw new HttpError(400, "Enter the 6-digit code from your email.");
    const stored = await env.AUTH_CODES.get(`otp:${email}`);
    if (!stored) throw new HttpError(401, "That code expired. Ask for a new one.");
    const record = JSON.parse(stored);
    if (record.attempts >= 5) {
      await env.AUTH_CODES.delete(`otp:${email}`);
      throw new HttpError(429, "Too many wrong tries. Ask for a new code.");
    }
    if (!(await safeEqual(await hashCode(env.SESSION_SECRET, email, code), record.digest))) {
      record.attempts += 1;
      await env.AUTH_CODES.put(`otp:${email}`, JSON.stringify(record), { expirationTtl: 600 });
      throw new HttpError(401, "That code isn't right. Check your email and try again.");
    }
    await env.AUTH_CODES.delete(`otp:${email}`);
    const userId = await emailToUserId(email);
    const acct = await account(env, userId, "init", { channel: "web", email });
    return json({ token: await issueToken(env.SESSION_SECRET, userId), email, account: acct });
  },
  "/account/delete": async (env, body, request) => json(await account(env, await requireUser(env, request), "delete")),
  "/billing/auto": async (env, body, request) => json(await account(env, await requireUser(env, request), "auto", { on: !!body.on })),
  "/billing/checkout": async (env, body, request) => {
    const userId = await requireUser(env, request);
    if (!env.STRIPE_SECRET_KEY) throw new HttpError(503, "Payments aren't set up yet.");
    const { customer, error } = await account(env, userId, "customer");
    if (!customer) throw new HttpError(502, error || "Payment provider error. Try again.");
    const base = env.SHARE_BASE || "https://diotima.runpoint.ai";
    // A web account comes back to the web app; the iPhone app comes back through the site's /paid page.
    const web = userId.startsWith("web-") && env.WEB_APP_BASE;
    const back = (status) => (web ? `${env.WEB_APP_BASE}/app/?paid=${status}` : `${base}/paid?status=${status}`);
    const session = await stripe(env, "POST", "checkout/sessions", {
      mode: "payment", customer, client_reference_id: userId,
      line_items: [
        { quantity: 1, price_data: { currency: "usd", unit_amount: chargeForCreditCents(RECHARGE_CENTS), product_data: { name: "Diotima credit", description: "Pays for sessions and primers at Diotima's cost plus 20%." } } },
      ],
      payment_intent_data: { setup_future_usage: "off_session", statement_descriptor_suffix: "DIOTIMA", metadata: { kind: "socrates_credit", userId, creditCents: RECHARGE_CENTS } },
      metadata: { kind: "socrates_credit", userId, creditCents: RECHARGE_CENTS },
      success_url: back("ok"), cancel_url: back("cancelled"),
    });
    return json({ url: session.url });
  },
  "/share/create": async (env, body, request) => {
    // Sharing publishes a page on the site. Only the iPhone app does it; an email sign-in is too cheap to allow that.
    const userId = await requireUser(env, request);
    if (userId.startsWith("web-")) throw new HttpError(403, "Sharing a course needs the iPhone app.");
    return createShare(env, userId, body);
  },
  "/share/get": async (env, body) => getShare(env, String(body.id || "")),
  "/flavors": async (env, body, request) => {
    // Free, but each one is a model call on Diotima's key, so an account gets a day's worth and no more.
    // With the learner's own key (the web app offers this without an account) it's their call to make.
    if (typeof body.openaiKey === "string" && body.openaiKey.startsWith("sk-")) return json(await flavors(env, body, body.openaiKey));
    const limit = await account(env, await requireUser(env, request), "flavors");
    if (limit.refused) throw new HttpError(429, TOO_MANY_IDEAS);
    return json(await flavors(env, body));
  },
  "/primer/start": async (env, body, request) => {
    // On Diotima's keys a primer spends free time or credit; with the learner's own key it's free.
    const userId = await requireUser(env, request);
    // Only a real-looking key counts as the learner's own. Anything else is charged: the job would run on
    // Diotima's keys, and "openaiKey": "x" used to get it for nothing.
    const ownKey = typeof body.openaiKey === "string" && body.openaiKey.startsWith("sk-");
    let charged = false;
    if (!ownKey) {
      const charge = await account(env, userId, "primer", { jobId: body.jobId, minutes: body.minutes });
      if (charge.refused) return json({ state: "failed", error: FREE_TIME_USED, code: "free_time_used" });
      charged = charge.charged === true;
    }
    return job(env, { ...body, openaiKey: ownKey ? body.openaiKey : undefined, __payer: userId, __charged: charged }, "start");
  },
  "/primer/status": async (env, body, request) => { await requireUser(env, request); return job(env, body, "status"); },
  "/primer/chunk": async (env, body, request) => { await requireUser(env, request); return job(env, body, "chunk"); },
  "/primer/cancel": async (env, body, request) => { await requireUser(env, request); return job(env, body, "cancel"); },
  "/primer/done": async (env, body, request) => { await requireUser(env, request); return job(env, body, "done"); },
  // Build 4 made primers on the phone through these. They spent the voice keys with no account behind them.
  "/podcast/script": async () => { throw new HttpError(410, UPDATE_APP); },
  "/podcast/audio": async () => { throw new HttpError(410, UPDATE_APP); },
};

export default {
  async fetch(request, env) {
    const cors = corsHeaders(request, env);
    if (request.method === "OPTIONS") return new Response(null, { status: cors ? 204 : 403, headers: cors || {} });
    const res = await handle(request, env);
    if (!cors || res.status === 101) return res;
    const out = new Response(res.body, res);   // a copy: responses from Durable Objects have fixed headers
    for (const [name, value] of Object.entries(cors)) out.headers.set(name, value);
    return out;
  },
};

async function handle(request, env) {
  {
    const url = new URL(request.url);
    // Stripe calls this directly; it's authenticated by its signature, not the app key.
    if (url.pathname === "/billing/webhook" && request.method === "POST") return stripeWebhook(request, env);
    // Public: shared-course audio (the landing page and the app both fetch it).
    if (url.pathname === "/share/audio" && request.method === "GET") return getAudio(env, url.searchParams.get("id"), url.searchParams.get("primer"));
    if (url.pathname === "/share/meta" && request.method === "GET") return getShare(env, url.searchParams.get("id") || "");
    if (url.pathname === "/share/og" && request.method === "GET") return getOgImage(env, url.searchParams.get("id") || "");

    const given = request.headers.get("X-App-Key") || "";
    const keyOK = env.APP_KEY && (await safeEqual(given, env.APP_KEY));
    const fromWeb = !!webOrigin(request, env);
    const appOK = keyOK || fromWeb;

    // Metered relay for sessions on Diotima's key.
    if (url.pathname === "/relay" && request.headers.get("Upgrade") === "websocket") {
      if (!appOK) return json({ error: "Unauthorized" }, 401);
      // A browser can't set headers on a WebSocket, so here (and only here) the token may come in the address.
      const queryToken = url.searchParams.get("token");
      const fromQuery = queryToken && env.SESSION_SECRET ? await readToken(env.SESSION_SECRET, queryToken) : null;
      const userId = (await currentUser(env, request)) || (fromQuery && validUser(fromQuery) ? fromQuery : null);
      if (!userId) return json({ error: "Please sign in again." }, 401);
      const acct = await account(env, userId, "get");
      if (!acct.ok) return json({ error: FREE_TIME_USED, code: "free_time_used" }, 402);
      return relay(request, env, {
        model: env.OPENAI_REALTIME_MODEL || "gpt-realtime-2.1",
        onUsage: async (usage, seconds) => (await account(env, userId, "meter", { usage, seconds })).ok,
      });
    }
    if (url.pathname === "/share/og-upload" && request.method === "POST") {
      if (!keyOK) return json({ error: "Unauthorized" }, 401);
      const userId = await currentUser(env, request);
      if (!userId) return json({ error: "Please sign in again." }, 401);
      return uploadOgImage(env, userId, url, request);
    }
    if (url.pathname === "/share/upload" && request.method === "POST") {
      if (!keyOK) return json({ error: "Unauthorized" }, 401);
      const userId = await currentUser(env, request);
      if (!userId) return json({ error: "Please sign in again." }, 401);
      return uploadAudio(env, userId, url, request);
    }

    const route = ROUTES[url.pathname];
    if (!route) return json({ error: "Not found" }, 404);
    // The web app reads its account with GET; everything else is POST.
    if (request.method !== "POST" && !(request.method === "GET" && url.pathname === "/account")) return json({ error: "Use POST" }, 405);
    if (!env.APP_KEY || !env.OPENAI_API_KEY) return json({ error: "Backend isn't configured." }, 503);
    if (!appOK) return json({ error: "Unauthorized" }, 401);
    try {
      const body = request.method === "POST" ? await request.json().catch(() => ({})) : {};
      return await route(env, body, request);
    } catch (err) {
      if (err instanceof HttpError) return json({ error: err.message }, err.status);
      if (err.stripe || err.status === 503) { console.error("stripe", err.message); return json({ error: err.status === 503 ? err.message : "Payment provider error. Try again." }, err.status === 503 ? 503 : 502); }
      console.error(err);
      return json({ error: "Something went wrong. Try again." }, 500);
    }
  }
}
