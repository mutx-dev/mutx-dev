#!/bin/bash
# Signs MUTX.app from the inside out: the root helper, the Endpoint Security extension when the bundle has one, then
# the app. Usage: Tools/sign.sh <app> <identity> [codesign options…]
#
# Restricted entitlements without a matching provisioning profile stop the app at launch, so the extension and the
# entitlements are signed in only when Tools/build.sh embedded the extension (ES_PROFILE was set). Every other
# build gets no entitlements at all.
set -euo pipefail

app=$1
identity=$2
shift 2
contents="$app/Contents"
id=$(plutil -extract CFBundleIdentifier raw "$contents/Info.plist")

codesign --force "$@" --sign "$identity" --identifier "$id.helper" "$contents/MacOS/MUTXHelper"

entitlements=()
extension="$contents/Library/SystemExtensions/$id.endpoint.systemextension"
if [[ -d $extension ]]; then
  work=$(mktemp -d)
  trap 'rm -r "$work"' EXIT
  team=$(security cms -D -i "$contents/embedded.provisionprofile" | plutil -extract TeamIdentifier.0 raw -o - -)
  plutil -create xml1 "$work/endpoint.entitlements"
  plutil -insert com.apple.developer.endpoint-security.client -bool true "$work/endpoint.entitlements"
  plutil -insert com.apple.application-identifier -string "$team.$id.endpoint" "$work/endpoint.entitlements"
  plutil -insert com.apple.developer.team-identifier -string "$team" "$work/endpoint.entitlements"
  plutil -create xml1 "$work/app.entitlements"
  plutil -insert com.apple.developer.system-extension.install -bool true "$work/app.entitlements"
  plutil -insert com.apple.application-identifier -string "$team.$id" "$work/app.entitlements"
  plutil -insert com.apple.developer.team-identifier -string "$team" "$work/app.entitlements"
  codesign --force "$@" --sign "$identity" --entitlements "$work/endpoint.entitlements" "$extension"
  entitlements=(--entitlements "$work/app.entitlements")
fi

codesign --force "$@" --sign "$identity" ${entitlements[@]+"${entitlements[@]}"} "$app"
codesign --verify --deep --strict --verbose=2 "$app"
