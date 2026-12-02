#!/usr/bin/env bash
# Public release evidence always includes both comparison gateways.
set -euo pipefail
exec bash "$(dirname "${BASH_SOURCE[0]}")/bench-compare-release.sh" "$@"
