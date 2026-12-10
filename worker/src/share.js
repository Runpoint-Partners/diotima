// Shared courses: a topic, its focus and its finished primers (script + audio), stored in KV so anyone
// with the link can add the course without regenerating anything.

const json = (body, status = 200) => new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json", "Cache-Control": "no-store" } });
const MAX_AUDIO = 24 * 1024 * 1024;   // KV values cap at 25 MiB
const ID_CHARS = "abcdefghjkmnpqrstuvwxyz23456789";
const newId = () => Array.from(crypto.getRandomValues(new Uint8Array(8)), (b) => ID_CHARS[b % ID_CHARS.length]).join("");

/// {course:{topic, vision}, primers:[{id, title, outline, subtopic, minutes, duration, lines}]} -> {id, url, uploads:[primer ids]}
export async function createShare(env, userId, body) {
  const topic = String(body.course?.topic || "").trim().slice(0, 300);
  if (!topic) return json({ error: "Missing topic." }, 400);
  const primers = (Array.isArray(body.primers) ? body.primers : []).slice(0, 12).map((p) => ({
    id: String(p.id), title: String(p.title || "").slice(0, 200), outline: String(p.outline || "").slice(0, 2000),
    subtopic: p.subtopic ? String(p.subtopic).slice(0, 300) : null, minutes: p.minutes || null,
    duration: Number(p.duration) || null, lines: Array.isArray(p.lines) ? p.lines.slice(0, 200) : [], uploaded: false,
  }));
  const id = newId();
  const share = { id, topic, vision: String(body.course?.vision || "").slice(0, 1500), primers, by: userId, createdAt: Date.now() };
  await env.SHARES.put(`share:${id}`, JSON.stringify(share));
  return json({ id, url: `${env.SHARE_BASE || "https://diotima.runpoint.ai"}/c/${id}`, uploads: primers.map((p) => p.id) });
}

/// Raw m4a body for one primer of a share the caller created.
export async function uploadAudio(env, userId, url, request) {
  const id = url.searchParams.get("id"), primer = url.searchParams.get("primer");
  const share = JSON.parse((await env.SHARES.get(`share:${id}`)) || "null");
  if (!share || share.by !== userId) return json({ error: "Not found." }, 404);
  const p = share.primers.find((x) => x.id === primer);
  if (!p) return json({ error: "Unknown primer." }, 404);
  const audio = await request.arrayBuffer();
  if (audio.byteLength > MAX_AUDIO || audio.byteLength < 1000) return json({ error: "Audio too large or empty." }, 413);
  await env.SHARES.put(`audio:${id}:${primer}`, audio);
  p.uploaded = true;
  await env.SHARES.put(`share:${id}`, JSON.stringify(share));
  return json({ ok: true });
}

/// Public course details (what the landing page and the app's import screen show).
export async function getShare(env, id) {
  const share = JSON.parse((await env.SHARES.get(`share:${id}`)) || "null");
  if (!share) return json({ error: "This course link doesn't exist." }, 404);
  const { by, ...pub } = share;
  pub.hasImage = !!share.hasImage;
  pub.primers = pub.primers.filter((p) => p.uploaded);
  return json(pub);
}

export async function getAudio(env, id, primer) {
  const audio = await env.SHARES.get(`audio:${id}:${primer}`, "arrayBuffer");
  if (!audio) return json({ error: "Not found." }, 404);
  return new Response(audio, { headers: { "Content-Type": "audio/mp4", "Cache-Control": "public, max-age=86400" } });
}

/// The link-preview card (1200x630 PNG) the app draws when sharing.
export async function uploadOgImage(env, userId, url, request) {
  const id = url.searchParams.get("id");
  const share = JSON.parse((await env.SHARES.get(`share:${id}`)) || "null");
  if (!share || share.by !== userId) return json({ error: "Not found." }, 404);
  const png = await request.arrayBuffer();
  const sig = new Uint8Array(png.slice(0, 4));
  if (png.byteLength > 3_000_000 || !(sig[0] === 0x89 && sig[1] === 0x50)) return json({ error: "Expected a PNG under 3 MB." }, 400);
  await env.SHARES.put(`og:${id}`, png);
  share.hasImage = true;
  await env.SHARES.put(`share:${id}`, JSON.stringify(share));
  return json({ ok: true });
}

export async function getOgImage(env, id) {
  const png = await env.SHARES.get(`og:${id}`, "arrayBuffer");
  if (!png) return json({ error: "Not found." }, 404);
  return new Response(png, { headers: { "Content-Type": "image/png", "Cache-Control": "public, max-age=86400" } });
}
