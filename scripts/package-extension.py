#!/usr/bin/env python3
"""Build the unpacked and Chrome Web Store ZIPs from reviewed runtime files."""
import json
from pathlib import Path
from zipfile import ZipFile, ZipInfo, ZIP_DEFLATED

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "BrowserExtension"
OUTPUT = ROOT / "dist"
RUNTIME = (
    "background.js", "policy.js", "session-policy.js", "content.js", "guard.css",
    "popup.html", "popup.js", "options.html", "options.js", "ui.css",
    "blocked.html", "blocked.css", "blocked.js",
)


def build(store):
    manifest = json.loads((SOURCE / "manifest.json").read_text())
    if store:
        # Chrome assigns the production ID. The local copy keeps the Mac bridge ID.
        manifest.pop("key")
    kind = "store" if store else "chrome"
    path = OUTPUT / f"vaulty-{kind}-{manifest['version']}.zip"
    files = {name: (SOURCE / name).read_bytes() for name in (*RUNTIME, *manifest["icons"].values())}
    files["manifest.json"] = (json.dumps(manifest, indent=2, ensure_ascii=False) + "\n").encode()
    with ZipFile(path, "w") as archive:
        for name, content in sorted(files.items()):
            info = ZipInfo(name)
            info.create_system = 3
            info.external_attr = 0o100644 << 16
            archive.writestr(info, content, compress_type=ZIP_DEFLATED, compresslevel=9)
    print(path)


if __name__ == "__main__":
    OUTPUT.mkdir(exist_ok=True)
    build(store=False)
    build(store=True)
