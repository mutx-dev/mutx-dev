#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
version=$(plutil -extract CFBundleShortVersionString raw Resources/Info.plist)
name="MUTX-$version-macOS-universal"
dest=$(cd "${1:-dist/$version}" && pwd)
dmg="$dest/$name.dmg"
zip="$dest/$name.zip"
work=$(mktemp -d)
mounted=false
cleanup() {
  if $mounted; then
    # Gatekeeper can hold the mounted app open briefly after assessment.
    for delay in 1 1 2 3; do
      if hdiutil detach "$work/volume" -quiet; then mounted=false; break; fi
      sleep "$delay"
    done
    if $mounted; then hdiutil detach "$work/volume" || return 1; fi
  fi
  rm -r "$work"
}
trap cleanup EXIT

verify_app() {
  local app=$1 binary="$1/Contents/MacOS/MUTX" info="$1/Contents/Info.plist"
  [[ $(plutil -extract CFBundleIdentifier raw "$info") == dev.mutx.desktop ]]
  [[ $(plutil -extract CFBundleShortVersionString raw "$info") == "$version" ]]
  cmp LICENSE "$app/Contents/Resources/LICENSE"
  cmp NOTICE "$app/Contents/Resources/NOTICE"
  [[ -s "$app/Contents/Resources/Cleanup.metallib" ]]
  [[ $(plutil -extract CFBundleVersion raw "$info") == "$(plutil -extract CFBundleVersion raw Resources/Info.plist)" ]]
  for arch in arm64 x86_64; do
    lipo "$binary" -verify_arch "$arch"
    xcrun vtool -arch "$arch" -show-build "$binary" >"$work/$arch"
    grep -Eq '^[[:space:]]*minos 14\.0(\.0)?$' "$work/$arch"
  done
  codesign --verify --deep --strict --verbose=2 "$app"
  codesign --display --verbose=4 "$app" 2>&1 | tee "$work/signature"
  grep -q '^Authority=Developer ID Application:' "$work/signature"
  grep -q '^Timestamp=' "$work/signature"
  grep -q 'flags=.*runtime' "$work/signature"
  xcrun stapler validate "$app"
  spctl --assess --type execute --verbose=2 "$app"
  # The root helper ships in every release, signed like the app; its plist is where SMAppService looks.
  plutil -lint "$app/Contents/Library/LaunchDaemons/dev.mutx.desktop.helper.plist"
  codesign --display --verbose=4 "$app/Contents/MacOS/MUTXHelper" 2>&1 | tee "$work/helper"
  grep -q '^Identifier=dev.mutx.desktop.helper$' "$work/helper"
  grep -q 'flags=.*runtime' "$work/helper"
  # Without an embedded extension, the app must carry no restricted entitlement or it won't launch.
  if [[ ! -d "$app/Contents/Library/SystemExtensions" ]] &&
    codesign --display --entitlements - "$app" 2>/dev/null | grep -q 'endpoint-security\|system-extension'; then
    echo "The app has Endpoint Security entitlements but no extension." >&2
    exit 1
  fi
}

(cd "$dest" && shasum -a 256 "$name.dmg" "$name.zip") | diff -u "$dest/SHA256SUMS" -
codesign --verify --strict --verbose=2 "$dmg"
xcrun stapler validate "$dmg"
spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg"
hdiutil verify -quiet "$dmg"
ditto -x -k "$zip" "$work/unpacked"
verify_app "$work/unpacked/MUTX.app"
mkdir "$work/volume"
hdiutil attach -nobrowse -readonly -mountpoint "$work/volume" -quiet "$dmg"
mounted=true
[[ $(readlink "$work/volume/Applications") == /Applications ]]
verify_app "$work/volume/MUTX.app"
diff -qr "$work/unpacked/MUTX.app" "$work/volume/MUTX.app"
trap - EXIT
cleanup
echo "Verified both $name packages."
