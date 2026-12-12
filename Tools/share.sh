#!/bin/zsh
# Renders Tools/share.html to Site/share.png (1200×630) with headless Chrome.
set -euo pipefail
cd "${0:A:h}/.."
chrome="${CHROME:-/Applications/Google Chrome.app/Contents/MacOS/Google Chrome}"
"$chrome" --headless=new --disable-gpu --hide-scrollbars --allow-file-access-from-files \
    --force-device-scale-factor=1 --window-size=1200,630 --virtual-time-budget=2000 \
    --screenshot="$PWD/Site/share.png" "file://$PWD/Tools/share.html" 2>/dev/null
sips -g pixelWidth -g pixelHeight Site/share.png | tail -2
