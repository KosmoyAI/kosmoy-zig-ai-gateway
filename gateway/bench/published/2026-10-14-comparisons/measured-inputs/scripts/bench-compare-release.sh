#!/usr/bin/env bash
# Direct + Kosmoy + LiteLLM + Bifrost, with equal proxy resource ceilings.
# Four rounds rotate every column through every pass position (about one hour).
# An explicit profile allows an interrupted experiment to resume.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
profile=${1:-all}
case "$profile" in
  all|small|stream|large) ;;
  *) echo "usage: bash scripts/bench-compare-release.sh [all|small|stream|large]" >&2; exit 2 ;;
esac
if [[ -n "$(git status --porcelain)" ]]; then
  echo "Commit source changes before collecting comparison evidence." >&2
  exit 1
fi
export COMPOSE="docker compose -f compose.yml -f compose.bench-compare.yml"
export KOSMOY_BENCH_UPSTREAM=mock KOSMOY_BENCH_DIRECT=true
export KOSMOY_BENCH_COMPARE=litellm,bifrost LITELLM_WORKERS=4
export KOSMOY_BENCH_ROUNDS=4 KOSMOY_BENCH_DURATION=60s KOSMOY_BENCH_WARMUP=5s
export KOSMOY_BENCH_TIMEOUT=30s KOSMOY_BENCH_USAGE_WAIT=5s KOSMOY_BENCH_THREADS=4
export KOSMOY_BENCH_RESULTS_DIR="${KOSMOY_BENCH_RESULTS_DIR:-gateway/bench/results/comparisons-low-load}"
make build
make up
if [[ "$profile" == all || "$profile" == small ]]; then
  KOSMOY_BENCH_STREAM=false KOSMOY_BENCH_MAX_TOKENS=16 KOSMOY_BENCH_PROMPT_BYTES=13 \
  KOSMOY_BENCH_CONNECTIONS=16 KOSMOY_BENCH_MOCK_HEAD_MS=0 KOSMOY_BENCH_MOCK_CHUNK_MS=0 \
    python3 scripts/bench.py
fi
if [[ "$profile" == all || "$profile" == stream ]]; then
  KOSMOY_BENCH_STREAM=true KOSMOY_BENCH_MAX_TOKENS=50 KOSMOY_BENCH_PROMPT_BYTES=13 \
  KOSMOY_BENCH_CONNECTIONS=64 KOSMOY_BENCH_MOCK_HEAD_MS=300 KOSMOY_BENCH_MOCK_CHUNK_MS=20 \
    python3 scripts/bench.py
fi
if [[ "$profile" == all || "$profile" == large ]]; then
  KOSMOY_BENCH_STREAM=false KOSMOY_BENCH_MAX_TOKENS=16 KOSMOY_BENCH_PROMPT_BYTES=16384 \
  KOSMOY_BENCH_CONNECTIONS=16 KOSMOY_BENCH_MOCK_HEAD_MS=0 KOSMOY_BENCH_MOCK_CHUNK_MS=0 \
    python3 scripts/bench.py
fi
python3 scripts/bench-report.py "$KOSMOY_BENCH_RESULTS_DIR"/*.json
