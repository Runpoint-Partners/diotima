// Shared-course landing page. With the app installed, iOS opens this link in Diotima (universal link);
// otherwise this page shows the course and how to get the app.
const API = "https://rapid-tutor.samgaddis.workers.dev";
const APP_STORE = "https://apps.apple.com/app/id6843694195";
const esc = (s) => String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]);

export async function onRequestGet({ params }) {
  const id = String(params.id || "").replace(/[^a-z0-9]/g, "").slice(0, 16);
  const res = await fetch(`${API}/share/meta?id=${id}`);
  const share = res.ok ? await res.json() : null;
  const title = share ? `${share.topic} · Diotima` : "Course not found · Diotima";
  const primers = (share?.primers || []).map((p) => `
    <div class="card"><span class="chip">${p.subtopic ? "Deep dive: " + esc(p.subtopic) : "Primer"}${p.duration ? " · " + Math.round(p.duration / 60) + " min" : ""}</span>
    <h3>${esc(p.title)}</h3><audio controls preload="none" src="${API}/share/audio?id=${id}&amp;primer=${encodeURIComponent(p.id)}"></audio></div>`).join("");
  const body = share ? `
    <div class="hero"><img src="/img/bust.png" alt=""><div><span class="chip">Shared course</span><h1>${esc(share.topic)}</h1>
    ${share.vision ? `<p class="muted">${esc(share.vision)}</p>` : ""}</div></div>
    <p>Diotima teaches this topic by asking you questions out loud. Add the course and its primers are ready to play, no waiting.</p>
    <p><a class="btn" href="${APP_STORE}">Get Diotima on the App Store</a><a class="btn ghost" href="socrates://course/${id}">Already have it? Open the course</a></p>
    <p class="muted">After installing, come back to this page and tap Open the course. It adds the course with its primers, nothing to wait for.</p>${primers}`
    : `<h1>Course not found</h1><p>This link doesn't match a shared course. It may have been mistyped.</p><p><a class="btn" href="/">About Diotima</a></p>`;
  const pageUrl = `https://diotima.runpoint.ai/c/${id}`;
  const count = share?.primers?.length || 0;
  const ogTitle = share ? `Learn ${share.topic} with Diotima` : "Diotima";
  const ogDesc = share
    ? [share.vision ? share.vision.split(/(?<=[.!?])\s/)[0].slice(0, 140) : null,
       count ? `${count} primer podcast${count === 1 ? "" : "s"} ready to play.` : null,
       "Diotima teaches by asking you questions, out loud. Free to try on iPhone."].filter(Boolean).join(" ")
    : "A voice tutor for iPhone.";
  const ogImage = share?.hasImage ? `${API}/share/og?id=${id}` : "https://diotima.runpoint.ai/img/og.png";
  const ogAlt = share ? `Diotima course card: ${share.topic}` : "Diotima";
  return new Response(`<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>${esc(title)}</title><meta name="description" content="${esc(ogDesc)}"><link rel="canonical" href="${pageUrl}">
<meta name="apple-itunes-app" content="app-id=6843694195, app-argument=${pageUrl}">
<meta property="og:type" content="website"><meta property="og:site_name" content="Diotima"><meta property="og:url" content="${pageUrl}">
<meta property="og:title" content="${esc(ogTitle)}"><meta property="og:description" content="${esc(ogDesc)}">
<meta property="og:image" content="${ogImage}"><meta property="og:image:width" content="1200"><meta property="og:image:height" content="630"><meta property="og:image:type" content="image/png"><meta property="og:image:alt" content="${esc(ogAlt)}">
<meta name="twitter:card" content="summary_large_image"><meta name="twitter:title" content="${esc(ogTitle)}"><meta name="twitter:description" content="${esc(ogDesc)}"><meta name="twitter:image" content="${ogImage}"><meta name="twitter:image:alt" content="${esc(ogAlt)}">
<link rel="icon" href="/img/icon.png"><link rel="stylesheet" href="/style.css"></head>
<body><main>${body}<footer><a href="https://learn.runpoint.ai/">More courses</a> · <a href="/">Diotima</a> · <a href="/privacy/">Privacy</a> · Inspired by <a href="https://github.com/janestreet/agent_skills/blob/master/socratic-tutor/SKILL.md" target="_blank" rel="noopener">Jane Street's socratic-tutor</a></footer></main></body></html>`,
    { status: share ? 200 : 404, headers: { "Content-Type": "text/html; charset=utf-8", "Cache-Control": "public, max-age=60" } });
}
