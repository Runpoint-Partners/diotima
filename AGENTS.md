# Diotima

The iPhone app (`ios/`), the Worker behind the iPhone app and the web app (`worker/`), and diotima.runpoint.ai (`site/`). The web app itself is in the Runpoint Learn repo and is served at learn.runpoint.ai/app.

## This repository is public

- Never commit keys, namespace ids, personal email addresses, tester names or App Store review contact details. They live in untracked files: `ios/config/Secrets.xcconfig`, `ios/fastlane/.env`, `ios/fastlane/metadata/review_information/` and `worker/.deploy.env`.
- Read the diff before every push and look for private details.

## The Worker is live

- One Worker, `rapid-tutor`, serves the App Store app and the web app. Deploy with `worker/deploy.sh`, never plain `wrangler deploy`, which would ship the placeholder namespace ids.
- Note the current version id before a deploy (`npx wrangler deployments list --name rapid-tutor`) so it can be rolled back.
- Keep the Worker name and the bundle id. Shipped apps and the site depend on both.
- Do not add or change Durable Object migrations without a plan to roll back.
- Test locally first with `npx wrangler dev` and fake keys in `worker/.dev.vars` (`DEV_AUTH_ECHO=1` returns web sign-in codes in the response when no email key is set).

## Releases

- `ios/scripts/testflight.sh` archives and uploads a build. `fastlane external build:N` sends it to outside testers; `fastlane submit build:N` submits it to the App Store.
- Credit Jane Street's `socratic-tutor` skill wherever the method is described. See `NOTICE`.
