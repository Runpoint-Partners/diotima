// Stripe calls (form-encoded REST) and webhook signature checks. No SDK needed.

function form(obj, prefix = "", out = new URLSearchParams()) {
  for (const [k, v] of Object.entries(obj)) {
    if (v === undefined || v === null) continue;
    const key = prefix ? `${prefix}[${k}]` : k;
    if (typeof v === "object" && !Array.isArray(v)) form(v, key, out);
    else if (Array.isArray(v)) v.forEach((item, i) => typeof item === "object" ? form(item, `${key}[${i}]`, out) : out.append(`${key}[${i}]`, item));
    else out.append(key, String(v));
  }
  return out;
}

export async function stripe(env, method, path, params, idempotencyKey) {
  if (!env.STRIPE_SECRET_KEY) throw Object.assign(new Error("Payments aren't set up yet."), { status: 503 });
  const headers = { Authorization: `Bearer ${env.STRIPE_SECRET_KEY}`, "Content-Type": "application/x-www-form-urlencoded" };
  if (idempotencyKey) headers["Idempotency-Key"] = idempotencyKey;
  const res = await fetch(`https://api.stripe.com/v1/${path}`, { method, headers, body: params ? form(params) : undefined });
  const data = await res.json();
  if (!res.ok) throw Object.assign(new Error(data.error?.message || "Stripe error"), { status: res.status, stripe: data.error });
  return data;
}

/// Verifies the Stripe-Signature header (v1 HMAC-SHA256 over "t.payload"), allowing 5 minutes of clock skew.
export async function verifyWebhook(payload, header, secret) {
  const parts = Object.fromEntries(String(header || "").split(",").map((p) => p.split("=")));
  if (!parts.t || !parts.v1 || Math.abs(Date.now() / 1000 - Number(parts.t)) > 300) return false;
  const key = await crypto.subtle.importKey("raw", new TextEncoder().encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const sig = await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(`${parts.t}.${payload}`));
  const hex = [...new Uint8Array(sig)].map((b) => b.toString(16).padStart(2, "0")).join("");
  const candidates = String(header).split(",").filter((p) => p.startsWith("v1=")).map((p) => p.slice(3));
  return candidates.includes(hex);
}
