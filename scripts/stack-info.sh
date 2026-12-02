#!/usr/bin/env bash
# Compose parses quoting, comments and interpolation; never source .env as shell.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
python3 scripts/stack-info.py
