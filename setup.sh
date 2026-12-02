#!/bin/sh
# One command to set up your own AI Brain: ./setup.sh   (./setup.sh --help lists the options)
cd "$(dirname "$0")" || exit 1
command -v python3 >/dev/null 2>&1 || { echo "Install Python 3.10 or later first (python.org or Homebrew), then run ./setup.sh again." >&2; exit 1; }
exec python3 -I tools/setup.py "$@"
