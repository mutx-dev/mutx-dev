#!/bin/bash
# Render the social card with an isolated Chrome profile and verify the new image before replacing it.
set -euo pipefail
cd "$(dirname "$0")/.."
chrome="${CHROME:-/Applications/Google Chrome.app/Contents/MacOS/Google Chrome}"
profile=$(mktemp -d)
trap 'rm -rf "$profile"' EXIT
"$chrome" --headless=new --disable-gpu --hide-scrollbars --allow-file-access-from-files \
    --disable-background-networking --no-first-run --user-data-dir="$profile/chrome" \
    --force-device-scale-factor=1 --window-size=1200,630 --virtual-time-budget=2000 \
    --screenshot="$profile/share.png" "file://$PWD/Tools/share.html"
dimensions=$(sips -g pixelWidth -g pixelHeight "$profile/share.png" | awk '/pixelWidth|pixelHeight/ {print $2}' | paste -sd x -)
[[ $dimensions == 1200x630 ]] || { echo "Unexpected card size $dimensions" >&2; exit 1; }
mv "$profile/share.png" Site/share.png
echo "Site/share.png $dimensions"
