# Gateway benchmark reference

For a first run with no provider key, follow the
[quick start](../../README.md#quick-start). Its eight-connection smoke test
overrides the mock's higher default. For the published results, use the
[reproduction guide](../../docs/benchmark.md).

- [October 26](published/2026-10-26-rust/README.md) covers five targets on
  buffered requests, the LiteLLM Rust metadata exception and a rejected
  streaming attempt.
- [October 14](published/2026-10-14-comparisons/README.md) covers four targets
  including streaming. Its rejected 64-connection buffered attempt predates the
  explicit provider connection cache.
- [The one-byte experiment](../../docs/one-byte.md) lets you test where
  the gateway switches from inline preparation to a worker.

`make bench-mock` and `make bench` at the repository root are the benchmark.
Each load-tests `POST /chat/completions` twice with the same `wrk` shape and
the load script in this directory: once directly against the upstream, once
through the gateway of the compose stack. `make bench-mock` uses the mock
provider in `mock-provider/`, a Go server started for the run from the compose
`bench` profile, and needs no configuration; `make bench` uses the provider
set in `.env`. Both first build the gateway image from the checkout (a
`ReleaseFast` build), so the numbers belong to the code in front of you; the
run line prints the commit, with `-dirty` when the working tree has
uncommitted changes. The summary shows both columns and differences between
their percentiles; those differences are not percentiles of gateway overhead.
The [release experiment](../../docs/benchmark.md) supplies the reproducible
three-profile procedure and explains the evidence schema.

The mock recognizes both `max_tokens` and the newer `max_completion_tokens`,
so proxies that normalize that field still receive the same response length.
Bifrost raises token caps below 16, so comparisons including it default to 16
for every column and reject explicitly smaller caps rather than comparing
different amounts of work. Direct-versus-Kosmoy runs still default to one token.

## Run it

1. From a fresh checkout, use `KOSMOY_BENCH_CONNECTIONS=8 make bench-mock`.
   It generates `.env`, starts the local stack and compares the mock with the gateway.
2. To add LiteLLM Python and Bifrost, run
   `KOSMOY_BENCH_CONNECTIONS=8 make bench-mock-vs-all`.
3. For a real provider, set `KOSMOY_BENCH_PROVIDER_BASE_URL`,
   `KOSMOY_BENCH_PROVIDER_API_KEY` and `KOSMOY_BENCH_UPSTREAM_MODEL` in `.env`
   (`.env.example` explains each value; any OpenAI-compatible chat completions
   API works), then `make bench`, `make bench-vs-litellm`,
   `make bench-vs-bifrost` or `make bench-vs-all`.

The host needs Make and Python 3. `wrk` runs as the `wrk` service of the compose
`bench` profile, built from this directory (`Dockerfile`, Alpine's wrk
   package), once per pass on the compose network, so every column uses the same
path. `KOSMOY_BENCH_WRK` names a host command to run instead; the passes then
use the published ports.

The run, implemented in `scripts/bench.py` at the repository root:

- signs in to the control plane as `administrator` with the password in `.env`;
- with the mock upstream, derives the provider values from it: a base URL on
  the compose network that carries the `KOSMOY_BENCH_MOCK_*` delays, the key
  the mock requires, and the `mock-chat` model id it echoes;
- creates or updates `bench-provider`, `bench-model` and `bench-gateway` so they
  match, revokes earlier bench keys and issues a new one;
- with the mock upstream, starts the `mock-provider` service and waits for its
  health check;
- sends one direct request to the upstream, then runs `wrk` with `wrk_chat.lua`
  against its `/chat/completions`: the baseline;
- waits until the gateway serves `bench-model` with that key;
- runs the same `wrk` load against the gateway's `/chat/completions`;
- reads the usage the control plane recorded for the run window;
- prints one summary with the run context, writes the run as JSON to
  `results/` in this directory (`KOSMOY_BENCH_RESULTS_DIR`; `none` disables
  it) and removes the services it started. The proxies' generated config in
  `.bench/` goes with them.

A failure names the `.env` value to fix; an upstream problem surfaces on the
direct request, before the gateway is involved. The bench key is revoked when
the run ends, whatever the outcome.

## Knobs

| Variable | Default | Effect |
|---|---|---|
| `KOSMOY_BENCH_UPSTREAM` | `provider` | `mock` loads the mock provider (`make bench-mock` sets it); `provider` the `.env` provider |
| `KOSMOY_BENCH_MOCK_HEAD_MS` | `0` | mock time to first byte, in milliseconds |
| `KOSMOY_BENCH_MOCK_CHUNK_MS` | `0` | mock delay between streamed chunks, in milliseconds |
| `KOSMOY_BENCH_MOCK_API_KEY` | | when set, the mock requires it and the run seeds it as the provider key |
| `MOCK_PROVIDER_PORT` | `18080` | published mock provider port, used by the direct pass |
| `KOSMOY_BENCH_THREADS` | `2`, `4` with the mock | wrk threads |
| `KOSMOY_BENCH_CONNECTIONS` | `8`, `64` with the mock | open connections, at least the thread count |
| `KOSMOY_BENCH_DURATION` | `20s` | run length |
| `KOSMOY_BENCH_TIMEOUT` | `30s` | per-request timeout |
| `KOSMOY_BENCH_STREAM` | `false` | send `"stream": true` |
| `KOSMOY_BENCH_MAX_TOKENS` | `1` | `max_tokens` in the request body; the mock returns that many chunks |
| `KOSMOY_BENCH_DIRECT` | `true` | run the direct upstream load; `false` omits its timed column (mock semantic probes still use a direct control) |
| `KOSMOY_BENCH_ROUNDS` | `1` | alternate the passes this many times and report medians; requests are totals |
| `KOSMOY_BENCH_WARMUP` | `3s` | unmeasured load before every measured pass; `0s` disables it |
| `KOSMOY_BENCH_PROMPT_BYTES` | `13` | ASCII prompt length, at most 65,536; use 16,384 to exercise preparation workers |
| `KOSMOY_BENCH_COMPARE` | | comma-separated proxies to add as columns, from the registry in `scripts/bench.py`; `make bench-vs-litellm` sets `litellm`, `make bench-vs-bifrost` sets `bifrost`, `make bench-vs-all` and `make bench-mock-vs-all` set both |
| `KOSMOY_BENCH_LITELLM_MASTER_KEY` | random per run | key clients present to LiteLLM; set it to keep the container between runs |
| `LITELLM_PORT` | `4000` | published LiteLLM port |
| `LITELLM_WORKERS` | `min(CPUs, 4)` | LiteLLM uvicorn workers, the gateway's reactor default |
| `BIFROST_PORT` | `8090` | published Bifrost port |
| `KOSMOY_BENCH_USAGE_DIALECT` | `openai_chat.v1` | usage dialect and pricing calculator of the model remote; `deepseek_chat.v1` and `openrouter_chat.v1` are the alternatives |
| `KOSMOY_BENCH_USAGE_WAIT` | `60s` | how long to wait for the control plane to record the run's usage |
| `KOSMOY_BENCH_RESULTS_DIR` | `gateway/bench/results` | where the run's JSON goes, relative to the repository root; `none` writes nothing |
| `KOSMOY_BENCH_WRK` | | host command that runs wrk instead of the compose `wrk` service; the passes then use the published ports |

Set them in `.env` or on the command line, which wins:
`KOSMOY_BENCH_DURATION=60s make bench-mock`. The driver renews its administrator
session for credential cleanup and usage collection after a long run.

## Topologies

**Mock provider.** `make bench-mock`. The upstream is `mock-provider/`, a Go
server in its own container: deterministic OpenAI chat completions, buffered
or streamed, with the time to first byte and the delay between chunks set by
`KOSMOY_BENCH_MOCK_HEAD_MS` and `KOSMOY_BENCH_MOCK_CHUNK_MS` (they travel in
the seeded base URL, so nothing restarts between profiles), no rate limit, no
cost. The direct pass reaches it on the Compose network by default. The mock
and generator must retain CPU headroom; verify the recorded resource samples.

With both delays at 0 the columns exercise the closed-loop
requests-per-second ceiling; this is the topology for before/after comparisons
of hot-path changes. With delays, the columns show how each proxy holds many
slow concurrent streams, the regime a deployment runs in:

```sh
KOSMOY_BENCH_MOCK_HEAD_MS=300 KOSMOY_BENCH_MOCK_CHUNK_MS=20 KOSMOY_BENCH_STREAM=true \
KOSMOY_BENCH_MAX_TOKENS=50 KOSMOY_BENCH_CONNECTIONS=256 make bench-mock
```

Every request then lasts about 1.3 s, well inside the gateway's 120 s upstream
deadline. Keep `KOSMOY_BENCH_CONNECTIONS` below the gateway's isolation cap,
128 active upstream transfers per shard and provider
(`KOSMOY_GATEWAY_ISOLATION_ACTIVE_CAP`, 512 with the default four shards):
beyond it requests queue inside the gateway, which is worth measuring but is a
different measurement.

**Real provider.** `make bench`. Every request is billed twice over, once per
pass, and the provider's rate limits apply, so the default load is small. The
absolute numbers are dominated by provider latency; differences between passes
include that variability. Use this topology to check end-to-end behaviour,
usage recording and cost stamping against a real API, with
`KOSMOY_BENCH_ROUNDS=3` or more, because provider latency drifts between
passes.

## Compare with LiteLLM and Bifrost

`make bench-mock-vs-all` runs everything `make bench-mock` runs, plus the same
load through a [LiteLLM](https://github.com/BerriAI/litellm) proxy and a
[Bifrost](https://github.com/maximhq/bifrost) gateway as extra columns;
`KOSMOY_BENCH_COMPARE=litellm make bench-mock` adds one of them. On a real
provider, `make bench-vs-litellm`, `make bench-vs-bifrost` and
`make bench-vs-all` do the same. Each proxy comes from the compose `bench`
profile with a pinned image. The run writes its config from the same upstream
values into `.bench/`, removed together with the containers when the run
ends, and the provider key reaches every proxy through the environment only.

LiteLLM gets `.bench/litellm.yaml`: one `bench-model` entry whose upstream is
the same base URL, model id and key. It runs without a database, with telemetry
off, `LITELLM_WORKERS` uvicorn workers and a master key that clients present
the way they present the gateway key.

Bifrost gets `.bench/bifrost.json`: one OpenAI-compatible custom provider named
`bench-provider` on the same base URL, with `bench-model` aliased to the
upstream model id, so clients request `bench-provider/bench-model` on
`/v1/chat/completions`. It runs in file-only mode (no SQLite config or log
store, nothing written), as one Go process on every host core, with its
Prometheus telemetry plugin at its default (on). Its first start fetches a model
catalogue from the vendor, so readiness takes a few seconds longer than LiteLLM.

What keeps the comparison fair:

- same host, same upstream, same wrk shape, same prompt and token cap, a
  pass order that rotates every round (so no pass always runs first or last),
  a warm-up before every measured pass;
- authentication on where the proxy supports it without a database: the gateway
  verifies a signed key and LiteLLM checks the master key, while Bifrost in
  file-only mode accepts every request and ignores the bearer (its virtual keys
  need its config store), which the summary notes as `no inbound auth`;
- worker parity by default, `LITELLM_WORKERS` equal to the gateway's reactor
  default; Bifrost has no worker knob and uses every core; add equal `cpus` and
  `mem_limit` to the services in a compose override when the host is shared;
- the report records every proxy's image tag and, where it applies, worker count.

The configurations differ. LiteLLM runs without database spend logging and
Bifrost checks no credential. The Zig gateway checks keys and publishes usage
on a best-effort basis. On the mock provider every column forwards to the
same container on the compose network. On a real provider use
`KOSMOY_BENCH_ROUNDS=3` or more, because provider latency drifts between
passes.

## Methodology

Record with every result the git commit, CPU count, reactor and preparation
worker counts (`KOSMOY_GATEWAY_REACTORS`, `KOSMOY_GATEWAY_PREPARATION_WORKERS`),
connections, duration, mock delays, p50, p99, requests per second and failed
requests. Compose explicitly defaults to four reactors and four preparation
workers; override them for the machine being tested. The JSON manifest records
the actual container tuning, image identities and resource limits, plus every
round's raw output and resource samples. Attach it to the pull request. Compare
equivalent workloads only and report dispersion before attributing a change to
the gateway. Debug builds are not performance evidence.

The usage summary counts every request the gateway saw in the window, including
the ones `wrk` aborted when the run ended, so it can exceed the `wrk` count by a
number of requests and show an error rate. Latency numbers never depend on it:
usage publication is best-effort and off the request path. A zero-delay mock
run completes tens of thousands of requests per second while the control plane
ingests a few hundred, so the gateway's bounded usage lanes fill within the
first seconds (the warm-up, mostly) and drop the rest; the summary then shows a
partial count, or none at the end of `KOSMOY_BENCH_USAGE_WAIT` while the
warm-up's events are still draining. With delays that keep the rate in the
hundreds per second, recording can keep up, but is still best-effort. Cost stays unpriced until a
pricing policy is set for `bench-model` in the console or the dialect records
the cost the provider reports.

## What these numbers do not show

`make bench-mock` and `make bench` are closed-loop experiments. The release
procedure adds longer repeated profiles, not a different load model. Keep their
limits in mind before quoting a result:

- **Closed-loop load.** `wrk` keeps a fixed number of connections busy, so when
  a proxy stalls it simply sends fewer requests. Tail latency is understated,
  and requests per second is connections divided by latency. A fixed-rate
  generator (wrk2, k6 constant arrival rate) is needed for tail-latency claims.
- **A mock is not a model.** The mock provider answers in microseconds and
  never stalls, rate-limits or errors, so it shows proxy overhead and
  concurrency handling, not how a proxy behaves when a provider misbehaves.
- **Docker networking is in every column.** Every pass runs from the `wrk`
  container on the compose network, so the direct, gateway and proxy columns
  take the same path, Docker's networking included (and, on macOS and Windows,
  the Docker Desktop VM). With `KOSMOY_BENCH_WRK` the passes run from the host
  through the published ports, and a direct pass to a real provider skips that
  hop while the others pay it.
- **No CPU pinning.** The `wrk` container, the gateway, the control plane
  (ingesting usage during the run), PostgreSQL, the mock provider, LiteLLM and
  Bifrost share the host's cores unless you pin them in a compose override. A
  run that saturates the host measures the host.
- **Errors invalidate the run.** wrk itself includes errors in its throughput and
  latency. The driver exits nonzero and marks the JSON invalid for HTTP/transport/
  protocol failures; do not quote those timing columns as successful throughput.
- **Percentile deltas are not percentiles of overhead.** The delta column
  subtracts one p99 from another; label it that way when you report it.

## Sending results

Share [a short report in Discussions](../../docs/one-byte.md#share-a-result).
Separate exploratory measurements from the published profiles. Include
versions, resource limits, error counts, and the spread across rounds.
Review any attachments. Never post credentials or real-provider logs.
