# What does one extra byte change?

A short request can be prepared on the thread that owns the connection.
That saves a trip through a worker queue. But what happens to other sockets
on the same thread while it parses a long document?

Kosmoy Zig AI Gateway makes that trade-off explicit. At the default setting,
an 8,192-byte JSON body is prepared inline. An 8,193-byte body goes to a
bounded pool of workers. In both cases the same shard owns the socket and
the upstream transfer.

This is an experiment you can run. The [published comparison](benchmark.md)
used much smaller and much larger prompts. It did not measure this one-byte step.

## 1. Check the request sizes without Docker

From the repository root, use the same request builder as the benchmark.

```sh
PYTHONPATH=scripts python3 - <<'PY'
import json
from bench import MODEL_NAME
from bench_support import request_body

for n in (8096, 8097):
    request = request_body(MODEL_NAME, 16, False, n)
    body = json.dumps(request, separators=(",", ":")).encode()
    print(f"{n} prompt bytes -> {len(body)} body bytes")
PY
```

With `bench-model`, a 16-token limit and streaming off, the JSON envelope
adds 96 bytes. The two bodies should be **8,192** and **8,193** bytes.
The limit applies to the whole body the gateway receives. HTTP headers are
separate. Changing model names, token limits or JSON spacing changes the math.

## 2. Run both cases against the same local mock

Use a fresh clone with Docker Compose v2, Make, Bash and Python 3. Prefer
native Linux for comparisons. The first run builds the images. These
commands create or update local benchmark objects in the Compose stack.

```sh
(
  set -e
  export KOSMOY_GATEWAY_INLINE_PREPARE_THRESHOLD=8192
  export KOSMOY_BENCH_STREAM=false KOSMOY_BENCH_MAX_TOKENS=16
  export KOSMOY_BENCH_THREADS=2 KOSMOY_BENCH_CONNECTIONS=8
  export KOSMOY_BENCH_WARMUP=3s KOSMOY_BENCH_DURATION=10s
  export KOSMOY_BENCH_USAGE_WAIT=2s KOSMOY_BENCH_ROUNDS=2
  for n in 8096 8097; do
    KOSMOY_BENCH_PROMPT_BYTES="$n" \
      KOSMOY_BENCH_RESULTS_DIR="gateway/bench/results/one-byte/$n" \
      make bench-mock
  done
)
```

The driver runs the direct mock and gateway in alternating order. Check
for `VALID closed-loop run` **twice**. If a run fails, keep the error and
the JSON it wrote. A failed result can be more useful than a timing.

## 3. Read the results

```sh
python3 - <<'PY'
import json
from pathlib import Path

for n in (8096, 8097):
    folder = Path("gateway/bench/results/one-byte") / str(n)
    files = sorted(folder.glob("*.json"))
    if not files:
        raise SystemExit(f"No result in {folder}")
    run = json.loads(files[-1].read_text())
    if not run["valid"]:
        raise SystemExit(f"{files[-1]}: {run['invalid_reasons']}")
    samples = run["columns"]["gateway"]["rounds"]
    sizes = {s["request_bytes"] for s in samples}
    limit = run["manifest"]["containers"]["gateway"]["tuning"]["KOSMOY_GATEWAY_INLINE_PREPARE_THRESHOLD"]
    if sizes != {n + 96} or int(limit) != 8192:
        raise SystemExit(f"Unexpected body size or threshold in {files[-1]}")
    print(f"Gateway body {n + 96} bytes, threshold {limit}")
    for name in ("direct", "gateway"):
        for i, sample in enumerate(run["columns"][name]["rounds"], 1):
            print(name, i, round(sample["requests_per_second"], 1), "req/s",
                  "p99", sample["latency_ms"]["p99"], "ms")
PY
```

Use a fresh results directory for each comparison. The snippet reads the
newest saved file in each folder. Check the dates if a run stopped early.

Compare the variation between rounds with the difference between sizes.
Repeat the pair in reverse order. Then hold the 8,192-byte body fixed and
change only the threshold to 8,191 for a separate run.

```sh
KOSMOY_GATEWAY_INLINE_PREPARE_THRESHOLD=8191 \
  KOSMOY_BENCH_PROMPT_BYTES=8096 KOSMOY_BENCH_MAX_TOKENS=16 \
  KOSMOY_BENCH_STREAM=false KOSMOY_BENCH_ROUNDS=2 \
  KOSMOY_BENCH_THREADS=2 KOSMOY_BENCH_CONNECTIONS=8 \
  KOSMOY_BENCH_WARMUP=3s KOSMOY_BENCH_DURATION=10s KOSMOY_BENCH_USAGE_WAIT=2s \
  KOSMOY_BENCH_RESULTS_DIR=gateway/bench/results/moved-threshold make bench-mock
python3 scripts/bench-report.py gateway/bench/results/moved-threshold/*.json
```

Check the new threshold in the JSON manifest. Compare this gateway result
with the first case above. If a difference follows the threshold, that gives
you a better reason to investigate preparation. It still includes the cost of buffer handling, scheduling and
other work on the host.

The [read path](../gateway/src/net/shard/read_path.zig#L392-L463) shows
two decisions. Small bodies are copied before the read buffer is compacted.
Larger bodies take ownership of the existing allocation. Only the larger
ones cross the [worker queue](../gateway/docs/architecture/request-preparation.md).
The benchmark time includes the whole response. It cannot isolate queue time.

Run `make down` when you finish. It keeps the database volume and result files.

## Share a result

Post a short, sanitized report in [GitHub Discussions](https://github.com/KosmoyAI/kosmoy-zig-ai-gateway/discussions).
A result where the difference disappears is useful too.

| Include | What to record |
| --- | --- |
| Machine | CPU, OS, native Linux or VM, Docker version and CPU limits |
| Setup | Commit, effective threshold, request bytes, threads, connections and pass order |
| Results | Direct and gateway req/s, p50 and p99 by round, plus any failures |
| Interpretation | What changed when you reversed the order or moved the threshold? |

Use synthetic traffic. Never post credentials, environment files, private
endpoints, customer prompts or a raw terminal transcript. For a reproducible
bug use the [issue form](https://github.com/KosmoyAI/kosmoy-zig-ai-gateway/issues/new/choose).
