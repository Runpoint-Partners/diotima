#!/bin/bash
# Archive Diotima, sign it with the "Rapid Tutor App Store" profile and upload it to TestFlight.
# Usage: scripts/testflight.sh [BUILD_NUMBER]   (defaults to a timestamp, always higher than the last)
#        scripts/testflight.sh --export-only    (build the .ipa without uploading)
# Uses the App Store Connect API key in ~/.appstoreconnect/diotima.env, or the file named by ASC_ENV_FILE (kept out of the repo).
set -euo pipefail
cd "$(dirname "$0")/.."
upload=1
build=$(date +%Y%m%d%H%M)
case "${1:-}" in --export-only) upload=0 ;; "") ;; *) build=$1 ;; esac
# fastlane/.env (untracked) can name the key file with ASC_ENV_FILE, as it does for the fastlane lanes.
if [ -f fastlane/.env ]; then set -a; source fastlane/.env; set +a; fi
source "${ASC_ENV_FILE:-$HOME/.appstoreconnect/diotima.env}"
out="build/testflight/$build"
mkdir -p "$out"
xcodegen generate -q
xcodebuild -project RapidTutor.xcodeproj -scheme RapidTutor -configuration Release \
  -destination 'generic/platform=iOS' -archivePath "$out/RapidTutor.xcarchive" \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="Apple Distribution" \
  PROVISIONING_PROFILE_SPECIFIER="Rapid Tutor App Store" \
  CURRENT_PROJECT_VERSION="$build" archive >"$out/archive.log" 2>&1 || { tail -30 "$out/archive.log"; exit 1; }
xcodebuild -exportArchive -archivePath "$out/RapidTutor.xcarchive" \
  -exportOptionsPlist config/ExportOptions.plist -exportPath "$out/export" >"$out/export.log" 2>&1 || { tail -30 "$out/export.log"; exit 1; }
echo "Exported $out/export/RapidTutor.ipa (build $build)"
[ "$upload" = 1 ] || exit 0
# altool finds the key file in ~/.appstoreconnect/private_keys by its ID.
xcrun altool --upload-app -f "$out/export/RapidTutor.ipa" -t ios \
  --apiKey "$ASC_KEY_ID" --apiIssuer "$ASC_ISSUER_ID" >"$out/upload.log" 2>&1 || { tail -30 "$out/upload.log"; exit 1; }
echo "Uploaded build $build. Apple processes it before it shows in TestFlight."
