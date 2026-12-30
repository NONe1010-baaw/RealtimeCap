#!/bin/bash
# L3 评测入口：eval/run.sh [case|scene ...] [--no-translate] [--note 说明]
set -euo pipefail
cd "$(dirname "$0")/.."
exec python3 eval/eval.py "$@"
