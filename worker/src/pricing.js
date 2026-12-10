// What things cost Diotima, in micro-dollars (1,000,000 = $1). Credit is spent at our cost plus 20%
// (Sam, Dec 7 2026); the margin also covers Stripe's card fee, so $10 of credit costs $10.

export const MICROS = 1_000_000;
export const MARGIN = 1.2;

// gpt-realtime-2.1 per 1M tokens (OpenAI model page, Dec 2026): text in $4, cached $0.40, audio in $32, text out $24, audio out $64.
const RT = { textIn: 4, cachedIn: 0.4, audioIn: 32, textOut: 24, audioOut: 64 };
// Input transcription (gpt-4o-mini-transcribe), billed by audio time: ~$0.003 per minute.
const TRANSCRIBE_PER_SECOND = 0.003 / 60;

/// Cost of one realtime response's usage plus the transcription of `seconds` of audio.
export function realtimeCostMicros(usage, seconds) {
  let dollars = seconds * TRANSCRIBE_PER_SECOND;
  if (usage) {
    const inD = usage.input_token_details || {};
    const cachedD = inD.cached_tokens_details || {};
    const outD = usage.output_token_details || {};
    const cachedText = cachedD.text_tokens || 0, cachedAudio = cachedD.audio_tokens || 0;
    const textIn = Math.max(0, (inD.text_tokens || 0) - cachedText);
    const audioIn = Math.max(0, (inD.audio_tokens || 0) - cachedAudio);
    dollars += (textIn * RT.textIn + audioIn * RT.audioIn + (cachedText + cachedAudio) * RT.cachedIn) / 1e6;
    dollars += ((outD.text_tokens || 0) * RT.textOut + (outD.audio_tokens || 0) * RT.audioOut) / 1e6;
  }
  return Math.round(dollars * MICROS);
}

// Primers on Diotima's keys: ElevenLabs eleven_v4 ~ $0.08 per 1,000 characters (third-party reading of
// ElevenLabs' price page, Nov 2026) plus the script (~$0.05 of gpt-5.5).
export function primerCostMicros(characters) {
  return Math.round((characters * 0.08 / 1000 + 0.05) * MICROS);
}
/// Charged up front when a primer starts (the script length isn't known yet).
export function primerEstimateMicros(minutes) {
  return primerCostMicros(minutes === 5 ? 5000 : 9800);
}

// What a card is charged for a given amount of credit.
export function chargeForCreditCents(creditCents) {
  return creditCents;   // no separate card fee: the 20% margin covers it
}

export const FREE_SECONDS = { appstore: 600, web: 600, testflight: 10800 };
export const RECHARGE_CENTS = 1000;          // $10 of credit per (auto-)recharge
export const RECHARGE_BELOW_MICROS = 1_000_000; // top up when credit drops under $1
