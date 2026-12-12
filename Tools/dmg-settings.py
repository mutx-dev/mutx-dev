"""Build the unsigned installer. Finder coordinates are in points."""

import subprocess
import sys

from dmgbuild import build_dmg

app, work = sys.argv[1:]


def verify_copy(mount, _options):
    # dmgbuild 1.6.7 ignores ditto's return code.
    subprocess.run(["/usr/bin/diff", "-qr", app, mount + "/MUTX.app"], check=True)


build_dmg(
    work + "/MUTX.dmg",
    "MUTX",
    settings={
        "format": "ULMO",
        "files": [app],
        "symlinks": {"Applications": "/Applications"},
        "icon": app + "/Contents/Resources/MUTX.icns",
        "background": work + "/paper.png",
        "window_rect": ((180, 150), (560, 308)),
        "icon_locations": {"MUTX.app": (134, 161), "Applications": (426, 161)},
        "icon_size": 112,
        "text_size": 13,
        "create_hook": verify_copy,
    },
)
