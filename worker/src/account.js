// One Durable Object per user. Holds free time, prepaid credit, and the saved card for auto-recharge.
import { DurableObject } from "cloudflare:workers";
import { realtimeCostMicros, primerEstimateMicros, chargeForCreditCents, FREE_SECONDS, RECHARGE_CENTS, RECHARGE_BELOW_MICROS, MICROS, MARGIN } from "./pricing.js";
import { stripe } from "./stripe.js";

const FLAVORS_PER_DAY = 40;
const json = (body, status = 200) => new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } });

export class Account extends DurableObject {
  async load() {
    const a = (await this.ctx.storage.get("account")) || null;
    if (a) return a;
    // Build-7 TestFlight accounts stored only "used" seconds against a 3-hour allowance.
    const legacyUsed = await this.ctx.storage.get("used");
    return legacyUsed === undefined ? null : { freeSeconds: Math.max(0, FREE_SECONDS.testflight - legacyUsed), balance: 0, channel: "testflight", createdAt: Date.now() };
  }
  async save(a) { await this.ctx.storage.put("account", a); }

  view(a) {
    return {
      ok: a.freeSeconds > 0 || a.balance > 0,
      email: a.email || null,
      freeSeconds: Math.max(0, Math.round(a.freeSeconds)),
      balanceCents: Math.floor(a.balance / 10_000),
      autoRecharge: !!a.autoRecharge,
      hasCard: !!a.paymentMethod,
      rechargeCents: RECHARGE_CENTS,
      rechargeChargeCents: chargeForCreditCents(RECHARGE_CENTS),
      marginPercent: Math.round((MARGIN - 1) * 100),
      // Kept for build 7, which shows "left" seconds of a 3-hour limit.
      left: Math.max(0, Math.round(a.freeSeconds)), limit: FREE_SECONDS[a.channel] || FREE_SECONDS.appstore,
    };
  }

  async fetch(request) {
    const { action, input = {} } = await request.json();
    let a = await this.load();
    if (action === "init" || !a) {
      if (!a) a = { freeSeconds: FREE_SECONDS[input.channel] ?? FREE_SECONDS.appstore, balance: 0, channel: input.channel || "appstore", createdAt: Date.now() };
      if (input.email) a.email = input.email;
      if (input.userId) a.userId = input.userId;
      await this.save(a);
      if (action === "init") return json(this.view(a));
    }
    switch (action) {
      case "get": return json(this.view(a));

      case "meter": {
        // Free time is spent by the clock; after that, credit is spent at cost per response.
        const seconds = Math.max(0, Math.min(Number(input.seconds) || 0, 600));
        if (a.freeSeconds > 0) a.freeSeconds -= seconds;
        else a.balance -= Math.round(realtimeCostMicros(input.usage, seconds) * MARGIN);
        await this.save(a);
        await this.maybeRecharge(a);
        return json(this.view(a));
      }

      case "tick": {   // build 7: time-based reporting from the phone
        a.freeSeconds -= Math.max(0, Math.min(Number(input.seconds) || 0, 90));
        await this.save(a);
        return json(this.view(a));
      }

      case "primer": {
        // Charged once per job: 5 or 10 minutes of free time, or the estimated cost from credit.
        const key = `job-${input.jobId}`;
        if (await this.ctx.storage.get(key)) return json({ ...this.view(a), charged: false });
        const seconds = (input.minutes === 5 ? 5 : 10) * 60;
        const micros = Math.round(primerEstimateMicros(input.minutes) * MARGIN);
        let paid;   // what was taken, so a primer that fails before recording can give it back
        if (a.freeSeconds >= seconds) { a.freeSeconds -= seconds; paid = { seconds }; }
        else if (a.balance >= micros) { a.balance -= micros; paid = { micros }; }
        else return json({ ...this.view(a), refused: true });
        await this.ctx.storage.put(key, paid);
        await this.save(a);
        await this.maybeRecharge(a);
        return json({ ...this.view(a), charged: true });
      }

      case "primerRefund": {   // once per job, and only for jobs charged since refunds were recorded
        const key = `job-${input.jobId}`;
        const paid = await this.ctx.storage.get(key);
        if (!paid || paid === true || paid.refunded) return json({ ...this.view(a), refunded: false });
        if (paid.seconds) a.freeSeconds += paid.seconds;
        if (paid.micros) a.balance += paid.micros;
        await this.ctx.storage.put(key, { ...paid, refunded: true });
        await this.save(a);
        return json({ ...this.view(a), refunded: true });
      }

      case "flavors": {   // course suggestions are free; cap them per day
        const day = Math.floor(Date.now() / 86_400_000);
        if (a.flavorDay !== day) { a.flavorDay = day; a.flavorCount = 0; }
        if (a.flavorCount >= FLAVORS_PER_DAY) return json({ refused: true });
        a.flavorCount += 1;
        await this.save(a);
        return json({ refused: false });
      }

      case "credit": {
        // From a verified Stripe webhook or a successful off-session charge; applied once per payment.
        const key = `pay-${input.paymentId}`;
        if (await this.ctx.storage.get(key)) return json(this.view(a));
        a.balance += Number(input.creditCents) * 10_000;
        if (input.customer) a.customer = input.customer;
        if (input.paymentMethod) { a.paymentMethod = input.paymentMethod; if (a.autoRecharge === undefined) a.autoRecharge = true; }
        a.rechargeInFlight = false;
        await this.ctx.storage.put(key, true);
        await this.save(a);
        return json(this.view(a));
      }

      case "customer": {   // create the Stripe customer once
        if (!a.customer) {
          try {
            const c = await stripe(this.env, "POST", "customers", { metadata: { userId: input.userId, app: "socrates" }, email: a.email || undefined }, `cust-${input.userId}`);
            a.customer = c.id;
            await this.save(a);
          } catch (err) { return json({ error: err.message }); }
        }
        return json({ customer: a.customer });
      }

      case "auto": a.autoRecharge = !!input.on; await this.save(a); if (a.autoRecharge) await this.maybeRecharge(a); return json(this.view(a));

      case "delete": await this.ctx.storage.deleteAll(); return json({ deleted: true });
    }
    return json({ error: "Unknown action" }, 400);
  }

  /// Off-session $10 top-up when credit runs low and the user has auto-recharge on.
  async maybeRecharge(a) {
    if (a.freeSeconds > 0 || a.balance >= RECHARGE_BELOW_MICROS || !a.autoRecharge || !a.paymentMethod || !a.customer || !this.env.STRIPE_SECRET_KEY) return;
    if (a.rechargeInFlight && Date.now() - a.rechargeInFlight < 10 * 60_000) return;
    a.rechargeInFlight = Date.now();
    a.rechargeSeq = (a.rechargeSeq || 0) + 1;
    await this.save(a);
    try {
      const pi = await stripe(this.env, "POST", "payment_intents", {
        amount: chargeForCreditCents(RECHARGE_CENTS), currency: "usd", customer: a.customer, payment_method: a.paymentMethod,
        off_session: true, confirm: true, description: "Diotima credit (auto-recharge)",
        metadata: { kind: "socrates_recharge", userId: a.userId || "", creditCents: RECHARGE_CENTS },
      }, `recharge-${a.customer}-${a.rechargeSeq}`);
      if (pi.status === "succeeded") {
        a.balance += RECHARGE_CENTS * 10_000;
        await this.ctx.storage.put(`pay-${pi.id}`, true);   // the webhook for this payment is then a no-op
      }
      a.rechargeInFlight = false;
      await this.save(a);
    } catch (err) {
      console.error("auto-recharge failed", err.message);
      a.rechargeInFlight = false;
      a.autoRecharge = false;   // card declined or needs authentication: stop retrying until the user fixes it
      a.rechargeError = err.message;
      await this.save(a);
    }
  }
}
