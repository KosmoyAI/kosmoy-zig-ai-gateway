#!/usr/bin/env bash
# Re-export the control plane's OpenAPI document into the console and regenerate
# the console's typed SDK, query options and UI limits from it.
#
# Requires uv (control plane) and Node.js 22+ (console) on the host.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

echo "[openapi] exporting control-plane schema"
(cd control-plane && uv run --frozen python scripts/export_openapi.py ../console/openapi/control-plane.json)

echo "[openapi] regenerating console SDK"
(cd console && { [[ -d node_modules ]] || npm ci; } && npm run gen:api)

echo "[openapi] checking the console registry snapshot"
if ! (cd console && npm run --silent check:registry); then
  echo "[openapi] registry drift: review the change, then run 'node scripts/check-registry.mjs --write' in console/" >&2
  exit 1
fi

echo "[openapi] changed files:"
git status --short console/openapi console/src/lib/api/generated console/src/lib/api/limits.ts console/docs/registry.json
echo "[openapi] commit the control-plane change, the snapshot and the generated code together."
