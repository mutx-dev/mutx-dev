#!/bin/bash
# Render the hero still from the shader in Site/horizon.js. The page shows this still first and then
# fades in the live canvas, which starts on the same frame, so rerun this after changing the shader.
# Needs Google Chrome, Node for the Playwright CLI, and avifenc and cwebp (brew install libavif webp).
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
python3 -m http.server "$port" --bind 127.0.0.1 >/dev/null 2>&1 &
server=$!
trap 'kill $server 2>/dev/null; wait $server 2>/dev/null; rm -rf "$work"' EXIT
sleep 0.5

npx --yes playwright@1.66.0 screenshot --channel chrome --viewport-size "2912, 1040" \
    --wait-for-selector "body[data-ready]" "http://127.0.0.1:$port/Tools/horizon.html" "$work/2912.png" >/dev/null
sips --resampleWidth 1920 "$work/2912.png" --out "$work/1920.png" >/dev/null

for width in 2912 1920; do
  avifenc --speed 0 --depth 10 --yuv 444 --qcolor 58 --jobs all "$work/$width.png" "Site/horizon-$width.avif" >/dev/null
  cwebp -quiet -q 84 -m 6 -sharp_yuv "$work/$width.png" -o "$work/$width.webp"
done
mv "$work/2912.webp" Site/horizon.webp
mv "$work/1920.webp" Site/horizon-1920.webp
ls -l Site/horizon*.avif Site/horizon*.webp
