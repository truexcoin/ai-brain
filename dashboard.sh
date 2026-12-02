#!/bin/zsh
# Opens the Brain dashboard at http://localhost:4747. Add --demo for made-up memories.
cd "$(dirname "$0")" || exit 1
( sleep 1 && open "http://localhost:${BRAIN_PORT:-4747}" ) &
exec /usr/bin/env python3 -I serve.py "$@"
