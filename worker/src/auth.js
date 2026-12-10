// Sign in with Apple: verify Apple's identity token, then issue our own signed session token.

const enc = new TextEncoder();
const b64url = (buf) => btoa(String.fromCharCode(...new Uint8Array(buf))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
const fromB64url = (s) => Uint8Array.from(atob(s.replace(/-/g, "+").replace(/_/g, "/") + "===".slice((s.length + 3) % 4)), (c) => c.charCodeAt(0));

let appleKeys = null, appleKeysAt = 0;
async function appleJwks() {
  if (!appleKeys || Date.now() - appleKeysAt > 3600_000) {
    appleKeys = (await (await fetch("https://appleid.apple.com/auth/keys")).json()).keys;
    appleKeysAt = Date.now();
  }
  return appleKeys;
}

/// Returns Apple's `sub` (stable user id) and email if the token is genuine and meant for this app.
export async function verifyAppleToken(token, bundleId) {
  const [h, p, sig] = String(token).split(".");
  if (!sig) throw new Error("Malformed token");
  const header = JSON.parse(new TextDecoder().decode(fromB64url(h)));
  const payload = JSON.parse(new TextDecoder().decode(fromB64url(p)));
  const jwk = (await appleJwks()).find((k) => k.kid === header.kid);
  if (!jwk) throw new Error("Unknown signing key");
  const key = await crypto.subtle.importKey("jwk", jwk, { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" }, false, ["verify"]);
  const ok = await crypto.subtle.verify("RSASSA-PKCS1-v1_5", key, fromB64url(sig), enc.encode(`${h}.${p}`));
  if (!ok) throw new Error("Bad signature");
  if (payload.iss !== "https://appleid.apple.com") throw new Error("Wrong issuer");
  if (payload.aud !== bundleId) throw new Error("Wrong audience");
  if (payload.exp * 1000 < Date.now()) throw new Error("Expired");
  return { sub: payload.sub, email: payload.email || null };
}

async function hmac(secret, data) {
  const key = await crypto.subtle.importKey("raw", enc.encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  return b64url(await crypto.subtle.sign("HMAC", key, enc.encode(data)));
}

/// Our session token: "<userId>.<expiry>.<signature>", valid for a year.
export async function issueToken(secret, userId) {
  const exp = Math.floor(Date.now() / 1000) + 365 * 24 * 3600;
  const body = `${b64url(enc.encode(userId))}.${exp}`;
  return `${body}.${await hmac(secret, body)}`;
}

export async function readToken(secret, token) {
  const [u, exp, sig] = String(token || "").split(".");
  if (!sig || Number(exp) * 1000 < Date.now()) return null;
  if ((await hmac(secret, `${u}.${exp}`)) !== sig) return null;
  return new TextDecoder().decode(fromB64url(u));
}
