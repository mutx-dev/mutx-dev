#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
mode=${1:-debug}
args=(-c "$mode" -j "${JOBS:-4}")
case "$mode" in
  release)
    export MACOSX_DEPLOYMENT_TARGET=14.0
    args+=(--arch arm64 --arch x86_64 -debug-info-format none)
    ;;
  # Optimized like a release, but for this Mac and under the debug identifier, so it never touches real data.
  profile) args=(-c release -j "${JOBS:-4}" --arch arm64) ;;
  debug) ;;
  *) echo "Usage: Tools/build.sh [debug|profile|release]" >&2; exit 2 ;;
esac
# Endpoint Security builds embed the system extension and sign restricted entitlements, which need both
# provisioning profiles and a real identity. Without ES_PROFILE nothing about the extension reaches the bundle.
if [[ -n ${ES_PROFILE:-} ]]; then
  : "${ES_APP_PROFILE:?Set ES_APP_PROFILE to the profile of the app with the system extension entitlement}"
  : "${SIGNING_IDENTITY:?Endpoint Security builds need SIGNING_IDENTITY}"
fi
swift build "${args[@]}"
bin=$(swift build "${args[@]}" --show-bin-path)
app="$PWD/dist/$mode/MUTX.app"
contents="$app/Contents"
if [[ -d "$app" ]]; then rm -r "$app"; fi
mkdir -p "$contents/MacOS" "$contents/Resources" "$contents/Library/LaunchAgents" "$contents/Library/LaunchDaemons"
cp "$bin/MUTX" "$bin/MUTXHelper" "$contents/MacOS/"
cp Resources/Mark.png LICENSE NOTICE "$contents/Resources/"
if xcrun --sdk macosx metal --version >/dev/null 2>&1; then
  air="$PWD/dist/$mode/Cleanup.air"
  xcrun --sdk macosx metal -std=metal3.1 -mmacosx-version-min=14.0 -Wall -Werror \
    -c Resources/Cleanup.metal -o "$air"
  xcrun --sdk macosx metallib "$air" -o "$contents/Resources/Cleanup.metallib"
else
  echo 'Metal Toolchain unavailable. Building with a static cleanup indicator.' >&2
fi
cp Resources/Info.plist "$contents/Info.plist"
agent="$contents/Library/LaunchAgents/dev.mutx.desktop.tidy.plist"
cp Resources/LaunchAgents/dev.mutx.desktop.tidy.plist "$agent"
daemon="$contents/Library/LaunchDaemons/dev.mutx.desktop.helper.plist"
cp Resources/LaunchDaemons/dev.mutx.desktop.helper.plist "$daemon"
# The resident indexer's LaunchAgent (MUTX --resident) and its Mach service.
resident="$contents/Library/LaunchAgents/dev.mutx.desktop.resident.plist"
cp Resources/LaunchAgents/dev.mutx.desktop.resident.plist "$resident"
xcrun actool "$PWD/Resources/MUTX.icon" --compile "$contents/Resources" \
  --output-format human-readable-text --notices --warnings --platform macosx \
  --minimum-deployment-target 14.0 --target-device mac --app-icon MUTX \
  --output-partial-info-plist "$PWD/dist/$mode/icon.plist"
/usr/libexec/PlistBuddy -c "Merge '$PWD/dist/$mode/icon.plist'" "$contents/Info.plist"
if [[ $mode != release ]]; then
  plutil -replace CFBundleIdentifier -string dev.mutx.desktop.debug "$contents/Info.plist"
  plutil -replace Label -string dev.mutx.desktop.debug.tidy "$agent"
  # A debug helper serves only the debug app, under its own launchd label and Mach service.
  plutil -replace Label -string dev.mutx.desktop.debug.helper "$daemon"
  plutil -replace MachServices -json '{"dev.mutx.desktop.debug.helper":true}' "$daemon"
  plutil -replace AssociatedBundleIdentifiers -json '["dev.mutx.desktop.debug"]' "$daemon"
  plutil -replace Label -string dev.mutx.desktop.debug.resident "$resident"
  plutil -replace MachServices -json '{"dev.mutx.desktop.debug.resident":true}' "$resident"
else
  for binary in "$contents/MacOS/MUTX" "$contents/MacOS/MUTXHelper"; do
    strip -S -x "$binary"
    for arch in arm64 x86_64; do lipo "$binary" -verify_arch "$arch"; done
    if LC_ALL=C grep -aq '/Users/' "$binary"; then
      echo "The distribution binary $binary contains a local home directory." >&2
      exit 1
    fi
  done
fi
if [[ -n ${ES_PROFILE:-} ]]; then
  id=$(plutil -extract CFBundleIdentifier raw "$contents/Info.plist")
  extension="$contents/Library/SystemExtensions/$id.endpoint.systemextension"
  mkdir -p "$extension/Contents/MacOS"
  cp "$bin/MUTXEndpoint" "$extension/Contents/MacOS/$id.endpoint"
  [[ $mode == debug ]] || strip -S -x "$extension/Contents/MacOS/$id.endpoint"
  cp Resources/Endpoint/Info.plist "$extension/Contents/Info.plist"
  for key in CFBundleIdentifier CFBundleExecutable; do
    plutil -replace "$key" -string "$id.endpoint" "$extension/Contents/Info.plist"
  done
  for key in CFBundleShortVersionString CFBundleVersion; do
    plutil -replace "$key" -string "$(plutil -extract "$key" raw "$contents/Info.plist")" \
      "$extension/Contents/Info.plist"
  done
  cp "$ES_PROFILE" "$extension/Contents/embedded.provisionprofile"
  cp "$ES_APP_PROFILE" "$contents/embedded.provisionprofile"
  plutil -lint "$extension/Contents/Info.plist"
fi
plutil -lint "$contents/Info.plist" "$agent" "$resident" "$daemon"
identity=-
if [[ -n ${ES_PROFILE:-} ]]; then identity=$SIGNING_IDENTITY; fi
Tools/sign.sh "$app" "$identity"
echo "$app"
