#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
python3 eval/make_audio.py "$@"
