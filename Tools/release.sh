#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
: "${SIGNING_IDENTITY:?Set SIGNING_IDENTITY to a Developer ID Application identity}"
: "${NOTARY_PROFILE:?Set NOTARY_PROFILE to the name of a notarytool Keychain profile}"
version=$(plutil -extract CFBundleShortVersionString raw Resources/Info.plist)
name="MUTX-$version-macOS-universal"
output="$PWD/dist/$version"
state="$PWD/dist/notary/$version"
app="$PWD/dist/release/MUTX.app"

notarize() {
  local request=$1 target=$2 record="$state/$3.json"
  xcrun notarytool submit "$request" --keychain-profile "$NOTARY_PROFILE" --wait \
    --no-progress --output-format json | tee "$record"
  if [[ $(plutil -extract status raw "$record") != Accepted ]]; then
    echo "Apple didn't accept the submission. See $record for the submission ID." >&2
    exit 1
  fi
  xcrun stapler staple "$target"
  xcrun stapler validate "$target"
}

Tools/build.sh release
[[ -s "$app/Contents/Resources/Cleanup.metallib" ]] || {
  echo 'Release requires the Metal Toolchain. Install it with xcodebuild -downloadComponent MetalToolchain.' >&2
  exit 1
}
mkdir -p "$output" "$state"
# The helper, and with ES_PROFILE the Endpoint Security extension, are signed before the app that contains them.
Tools/sign.sh "$app" "$SIGNING_IDENTITY" --options runtime --timestamp
ditto -c -k --sequesterRsrc --keepParent "$app" "$state/submission.zip"
notarize "$state/submission.zip" "$app" app
spctl --assess --type execute --verbose=2 "$app"

ditto -c -k --sequesterRsrc --keepParent "$app" "$output/$name.zip"
Tools/dmg.sh "$app" "$output/$name.dmg"
codesign --force --timestamp --sign "$SIGNING_IDENTITY" "$output/$name.dmg"
notarize "$output/$name.dmg" "$output/$name.dmg" installer

(cd "$output" && shasum -a 256 "$name.dmg" "$name.zip" >SHA256SUMS)
Tools/verify-release.sh "$output"
