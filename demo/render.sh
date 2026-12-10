#!/usr/bin/env bash
# Renders gateway-federation.mp4 from the recordings in this directory (see README.md).
# Needs python3, ffmpeg, and rsvg-convert; render.py uses macOS's Menlo font.
set -euo pipefail
cd "$(dirname "$0")"
venv="${VENV:-.venv}"
[[ -x "${venv}/bin/python" ]] || { python3 -m venv "${venv}"; "${venv}/bin/pip" install -q pyte pillow; }
rsvg-convert -z 2 ../docs/diagrams/gateway-federation-flow.svg -o flow.png
"${venv}/bin/python" -I render.py gateway-federation.mp4 spec.json
rm -f flow.png
