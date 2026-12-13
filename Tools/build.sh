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
  debug) ;;
  *) echo "Usage: Tools/build.sh [debug|release]" >&2; exit 2 ;;
esac
swift build "${args[@]}"
bin=$(swift build "${args[@]}" --show-bin-path)
app="$PWD/dist/$mode/MUTX.app"
contents="$app/Contents"
if [[ -d "$app" ]]; then rm -r "$app"; fi
mkdir -p "$contents/MacOS" "$contents/Resources" "$contents/Library/LaunchAgents"
cp "$bin/MUTX" "$contents/MacOS/"
cp Resources/Mark.png LICENSE NOTICE "$contents/Resources/"
cp Resources/Info.plist "$contents/Info.plist"
agent="$contents/Library/LaunchAgents/dev.mutx.desktop.tidy.plist"
cp Resources/LaunchAgents/dev.mutx.desktop.tidy.plist "$agent"
# The resident indexer's LaunchAgent (MUTX --resident) and its Mach service.
resident="$contents/Library/LaunchAgents/dev.mutx.desktop.resident.plist"
cp Resources/LaunchAgents/dev.mutx.desktop.resident.plist "$resident"
xcrun actool "$PWD/Resources/MUTX.icon" --compile "$contents/Resources" \
  --output-format human-readable-text --notices --warnings --platform macosx \
  --minimum-deployment-target 14.0 --target-device mac --app-icon MUTX \
  --output-partial-info-plist "$PWD/dist/$mode/icon.plist"
/usr/libexec/PlistBuddy -c "Merge '$PWD/dist/$mode/icon.plist'" "$contents/Info.plist"
if [[ $mode == debug ]]; then
  plutil -replace CFBundleIdentifier -string dev.mutx.desktop.debug "$contents/Info.plist"
  plutil -replace Label -string dev.mutx.desktop.debug.tidy "$agent"
  plutil -replace Label -string dev.mutx.desktop.debug.resident "$resident"
  plutil -replace MachServices -json '{"dev.mutx.desktop.debug.resident":true}' "$resident"
else
  binary="$contents/MacOS/MUTX"
  strip -S -x "$binary"
  for arch in arm64 x86_64; do lipo "$binary" -verify_arch "$arch"; done
  if LC_ALL=C grep -aq '/Users/' "$binary"; then
    echo "The distribution binary contains a local home directory." >&2
    exit 1
  fi
fi
plutil -lint "$contents/Info.plist" "$agent" "$resident"
codesign --force --sign - "$app"
codesign --verify --deep --strict --verbose=2 "$app"
echo "$app"
