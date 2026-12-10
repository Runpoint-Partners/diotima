#!/bin/bash
# Deploy the Worker. wrangler.toml is public, so it carries placeholders where the KV namespace ids go;
# this fills them in from worker/.deploy.env (untracked) and deploys from the filled-in copy.
#   SHARES_KV_ID=...       npx wrangler kv namespace create SHARES
#   AUTH_CODES_KV_ID=...   npx wrangler kv namespace create AUTH_CODES
set -euo pipefail
cd "$(dirname "$0")"
[ -f .deploy.env ] || { echo "Missing worker/.deploy.env (see the top of this script)."; exit 1; }
source .deploy.env
sed -e "s/REPLACE_WITH_YOUR_KV_NAMESPACE_ID/${SHARES_KV_ID:?}/" \
    -e "s/REPLACE_WITH_YOUR_AUTH_CODES_NAMESPACE_ID/${AUTH_CODES_KV_ID:?}/" wrangler.toml > .wrangler.deploy.toml
if grep -q REPLACE_WITH .wrangler.deploy.toml; then echo "A placeholder is still unfilled."; exit 1; fi
npx wrangler deploy --config .wrangler.deploy.toml "$@"
