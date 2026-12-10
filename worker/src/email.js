// Sign in by email for the web app: a 6-digit code sent to the address, then the same signed session
// token the iPhone app gets. One verified address maps to one account ("web-<hash>"), so the free time
// can't be had again by signing in twice.

const enc = new TextEncoder();
const hex = (buf) => [...new Uint8Array(buf)].map((b) => b.toString(16).padStart(2, "0")).join("");

/// Lower-cased and trimmed, or null if it isn't an address. Gmail's "+tag" and dots are dropped, so
/// a+1@gmail.com and a+2@gmail.com are the same account.
export function normalizeEmail(raw) {
  const email = String(raw || "").trim().toLowerCase();
  if (!/^[^\s@]+@[^\s@]+\.[^\s@]{2,}$/.test(email) || email.length > 254) return null;
  const [local, domain] = email.split("@");
  if (domain === "gmail.com" || domain === "googlemail.com") return `${local.split("+")[0].replace(/\./g, "")}@gmail.com`;
  return `${local.split("+")[0]}@${domain}`;
}

export async function emailToUserId(normalizedEmail) {
  const digest = await crypto.subtle.digest("SHA-256", enc.encode(`socrates-web:${normalizedEmail}`));
  return `web-${hex(digest).slice(0, 32)}`;
}

export function generateCode() {
  const bytes = new Uint32Array(1);
  crypto.getRandomValues(bytes);
  return String(bytes[0] % 1_000_000).padStart(6, "0");
}

/// What is stored for a pending code: a keyed hash, never the code itself.
export async function hashCode(secret, email, code) {
  const key = await crypto.subtle.importKey("raw", enc.encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  return hex(await crypto.subtle.sign("HMAC", key, enc.encode(`otp:${email}:${code}`)));
}

/// Sends the code with Resend. With DEV_AUTH_ECHO=1 and no Resend key (local development only), the
/// code is returned instead so the sign-in can be tested without email.
export async function sendLoginEmail(env, toEmail, code) {
  if (!env.RESEND_API_KEY) {
    if (env.DEV_AUTH_ECHO === "1") return { devCode: code };
    throw new Error("Email delivery isn't set up (missing RESEND_API_KEY).");
  }
  const base = env.WEB_APP_BASE || "";
  const res = await fetch("https://api.resend.com/emails", {
    method: "POST",
    headers: { Authorization: `Bearer ${env.RESEND_API_KEY}`, "Content-Type": "application/json" },
    body: JSON.stringify({
      from: env.FROM_EMAIL,
      to: [toEmail],
      subject: `${code} is your Diotima sign-in code`,
      text: `Your Diotima sign-in code is: ${code}\n\nIt expires in 10 minutes. If you did not request this, you can ignore this email.${base ? `\n\n${base}` : ""}`,
    }),
  });
  if (!res.ok) {
    console.error("resend failed", res.status, (await res.text()).slice(0, 200));
    throw new Error("Couldn't send the sign-in email.");
  }
  return {};
}
