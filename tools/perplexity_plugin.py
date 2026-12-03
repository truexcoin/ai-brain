"""
Packs the Brain plugin for Perplexity: the brain-memory skill plus your connector, in one .zip you
upload to Perplexity (Plugins > Add custom > Upload plugin or skill).

    python3 tools/perplexity_plugin.py           uses the "perplexity" address in my-connectors.txt,
                                                 or asks you to paste one (it won't show)
    python3 tools/perplexity_plugin.py --out X   writes the plugin somewhere else

The .zip holds your connector address, which works like a password: keep it private and delete it
once it's uploaded. It is never committed (see .gitignore). Make a separate key for Perplexity
(./setup.sh does, or `python3 serve.py --new-key perplexity`), so you can cut it off on its own.
"""

from __future__ import annotations

import argparse
import getpass
import json
import os
import re
import sys
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PLUGIN = ROOT / "perplexity"
CONNECTORS = ROOT / "my-connectors.txt"
DEFAULT_OUT = ROOT / "Brain-for-Perplexity.zip"
ADDRESS = re.compile(r"^https://[a-z0-9]{20}\.supabase\.co/functions/v1/brain/[A-Za-z0-9_-]{20,}/mcp$")


def saved_address() -> str | None:
    if not CONNECTORS.exists():
        return None
    for line in CONNECTORS.read_text().splitlines():
        label, _, url = line.partition(": ")
        if label.strip() == "perplexity":
            return url.strip()
    return None


def build(address: str, out: Path) -> Path:
    """Writes the plugin .zip (readable only by you) and returns its path."""
    if not ADDRESS.match(address):
        raise ValueError("That isn't a Brain connector address "
                         "(https://<project>.supabase.co/functions/v1/brain/<key>/mcp).")
    files: dict[str, str] = {
        "plugin.json": (PLUGIN / "plugin.json").read_text(),
        "mcp.json": json.dumps({"mcpServers": {"brain": {"type": "http", "url": address}}}, indent=2) + "\n",
    }
    for skill in sorted((PLUGIN / "skills").rglob("*")):
        if skill.is_file() and skill.name != ".DS_Store":
            files[skill.relative_to(PLUGIN).as_posix()] = skill.read_text()
    out.parent.mkdir(parents=True, exist_ok=True)
    tmp = out.with_name(out.name + ".part")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "wb") as f, zipfile.ZipFile(f, "w", zipfile.ZIP_DEFLATED) as z:
        for name, text in files.items():
            z.writestr(name, text)
    os.replace(tmp, out)
    return out


def main() -> None:
    ap = argparse.ArgumentParser(prog="python3 tools/perplexity_plugin.py",
                                 description="Packs the Brain plugin for Perplexity.")
    ap.add_argument("--out", type=Path, default=DEFAULT_OUT, help=f"where to write it (default {DEFAULT_OUT.name})")
    args = ap.parse_args()

    address = saved_address()
    if address:
        print("Using the “perplexity” address in my-connectors.txt.")
    elif sys.stdin.isatty():
        print("Paste your Brain connector address for Perplexity (it won't show).")
        print("No key for Perplexity yet? Run ./setup.sh, or `python3 serve.py --new-key perplexity`.")
        address = getpass.getpass("Address: ").strip()
    else:
        address = sys.stdin.readline().strip()
    if not address:
        raise SystemExit("No address, so nothing was written.")
    try:
        out = build(address, args.out)
    except ValueError as e:
        raise SystemExit(str(e))
    print(f"✓ Wrote {out} (only your user can read it; it holds your connector key).")
    print("Upload it in Perplexity: Plugins > Add custom > Upload plugin or skill, then connect “brain”.")
    print("Delete the file once it's uploaded.")


if __name__ == "__main__":
    main()
