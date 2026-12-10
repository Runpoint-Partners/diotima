# Diotima

A voice tutor for iPhone. Type a topic. Diotima asks a few questions to find out what you already know, builds a map of the skills involved, and then teaches by asking more questions, out loud. It moves you up a level when you can answer from memory.

Before a session you can listen to a primer: two hosts talking through the topic for five or ten minutes.

- [Diotima on the App Store](https://apps.apple.com/us/app/diotima-learn-anything/id6843694195)
- [diotima.runpoint.ai](https://diotima.runpoint.ai/)
- [How it was built: a voice tutor over a weekend](https://runpoint.ai/field-notes/we-built-a-voice-tutor-over-a-weekend)

The teaching method is adapted from Jane Street's open-source [socratic-tutor](https://github.com/janestreet/agent_skills/tree/master/socratic-tutor) skill, reshaped for speech and an on-screen skill map. See [NOTICE](NOTICE).

## What's here

| Folder | What it is |
|---|---|
| `ios/` | The SwiftUI app. The project file is generated with XcodeGen. |
| `worker/` | A Cloudflare Worker. It holds the API keys, relays the voice session, makes primers, meters usage and handles sign-in, credit and shared courses. |
| `site/` | The static website, plus the page a shared course link opens. |
| `art/` | Icon, bust and background texture. |

## How it works

- **Voice.** Sessions run on OpenAI's Realtime API (`gpt-realtime-2.1`). The API caps speech at 1.5x, so the 2x setting time-stretches audio on the phone with `AVAudioUnitTimePitch`.
- **Skill map.** The tutor updates the screen through three tools: `set_skill_map`, `update_level` and `save_progress`. The prompt is in `ios/RapidTutor/TutorPrompt.swift`.
- **Primers.** The Worker writes a two-host script, records it with ElevenLabs and joins the parts into one file. Each primer is a Durable Object job, so it finishes if the app is closed.
- **Keys.** No provider key ships in the app. Everything that spends a key needs a session token, which the Worker issues after Sign in with Apple. The shared `X-App-Key` only keeps stray traffic out.
- **Web.** The same Worker serves a browser version of the tutor. A browser can't hold the app key, so the Worker lets in the origins listed in `ALLOWED_ORIGINS` and signs people in with a 6-digit code sent by email. The web app itself lives at [learn.runpoint.ai/app](https://learn.runpoint.ai/app/) and is not in this repository.
- **Testers.** Set `TESTER_EMAILS` on the Worker to give named Apple IDs the 3-hour tester allowance.
- **Cost.** The first ten minutes are free. After that a user adds their own OpenAI key or buys credit at cost plus 20%. The rates are in `worker/src/pricing.js`.

## Run your own

You need an Apple developer account, a Cloudflare account and an OpenAI API key. ElevenLabs is needed for primers and Stripe for paid credit.

**Worker**

```
cd worker
npx wrangler kv namespace create SHARES     # shared courses
npx wrangler kv namespace create AUTH_CODES # web sign-in codes
npx wrangler secret put OPENAI_API_KEY
npx wrangler secret put APP_KEY             # any long random string
npx wrangler secret put SESSION_SECRET
npx wrangler secret put ELEVENLABS_API_KEY  # primers
npx wrangler secret put STRIPE_SECRET_KEY   # paid credit
npx wrangler secret put STRIPE_WEBHOOK_SECRET
npx wrangler secret put RESEND_API_KEY      # web sign-in emails
./deploy.sh
```

`wrangler.toml` has placeholders where the two namespace ids go. Put the real ids in `worker/.deploy.env`, which is not tracked, and `deploy.sh` fills them in:

```
SHARES_KV_ID=...
AUTH_CODES_KV_ID=...
```

Set `BUNDLE_ID`, `SHARE_BASE`, `WEB_APP_BASE`, `ALLOWED_ORIGINS` and `FROM_EMAIL` in `wrangler.toml` to your own.

**App**

```
cd ios
cp config/Secrets.xcconfig.example config/Secrets.xcconfig   # your Worker URL and APP_KEY
xcodegen generate
open RapidTutor.xcodeproj
```

Change the bundle ID (`com.samgaddis.rapidtutor`) and the development team in `project.yml`, `config/ExportOptions.plist`, `fastlane/Fastfile` and `site/.well-known/apple-app-site-association` to your own. Launch with `-demo YES` for sample data.

`scripts/testflight.sh` archives and uploads a build. It reads an App Store Connect API key from `~/.appstoreconnect/diotima.env`, or the file named by `ASC_ENV_FILE`. The fastlane lanes also read `DIOTIMA_INTERNAL_TESTERS` and `DIOTIMA_FEEDBACK_EMAIL`. All three can go in `ios/fastlane/.env`, which is not tracked.

## Status

This is the code behind the App Store app, published as it is. It was built in a weekend and it shows in places. Issues and pull requests are welcome; I can't promise a fast reply.

## License

MIT. See [LICENSE](LICENSE).
