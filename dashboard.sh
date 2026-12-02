#!/bin/sh
# Opens the Brain dashboard at http://localhost:4747. Add --demo for made-up memories.
cd "$(dirname "$0")" || exit 1
# brain.env (written by setup.sh) holds the Anthropic key, if you added one.
if [ -f brain.env ]; then set -a; . ./brain.env; set +a; fi
PY=python3
[ -x .venv/bin/python ] && PY=.venv/bin/python
URL="http://localhost:${BRAIN_PORT:-4747}"
( sleep 1; if command -v open >/dev/null 2>&1; then open "$URL"; elif command -v xdg-open >/dev/null 2>&1; then xdg-open "$URL"; fi ) >/dev/null 2>&1 &
exec "$PY" -I serve.py "$@"
