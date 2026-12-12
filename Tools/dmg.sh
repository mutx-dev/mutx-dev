#!/bin/bash
set -euo pipefail

if [[ $# != 2 || $1 != /*/MUTX.app || ! -x "$1/Contents/MacOS/MUTX" ||
      $2 != /*.dmg || -d $2 || $2 == "$1/"* ]]; then
  echo "Usage: Tools/dmg.sh /path/to/MUTX.app /path/to/output.dmg" >&2
  exit 2
fi

cd "$(dirname "$0")/.."
mkdir -p "$(dirname "$2")"
work=$(mktemp -d "$(dirname "$2")/.mutx-dmg.XXXXXX")
trap 'rm -rf "$work"' EXIT

# dmgbuild combines these representations into a single Retina TIFF for Finder.
sips -s format png Resources/Installer/background.svg --out "$work/paper@2x.png" >/dev/null
sips --resampleWidth 560 "$work/paper@2x.png" --out "$work/paper.png" >/dev/null
uv run --no-project --with dmgbuild==1.6.7 Tools/dmg-settings.py "$1" "$work"
mv "$work/MUTX.dmg" "$2"
