# Reproduce the gateway comparison

How many complete responses can the same set of clients receive through
each gateway? How does that change when the mock provider waits before
sending each chunk? The harness runs the client directly against the same
mock as a control.

| Goal | Start here |
| --- | --- |
| Make a first local request without a provider key | [Quick start](../README.md#quick-start) |
| Change only one byte at the preparation boundary | [8,192 versus 8,193 bytes](one-byte.md) |
| Audit a result without Docker | [Verify the checked-in evidence](release.md#verify-the-evidence) |
| Measure the five-target buffered profiles | [October 26 procedure](#five-target-buffered-comparison) |
| Include a delayed stream | [Four-target procedure](#four-target-comparison-with-streaming) |

## Published results

| Evidence | What passed | What was excluded |
| --- | --- | --- |
| [October 26](../gateway/bench/published/2026-10-26-rust/summary.md) · [Raw files](../gateway/bench/published/2026-10-26-rust/) | 50 buffered passes across direct, Zig, LiteLLM Python, LiteLLM Rust and Bifrost | The four-target streaming attempt recorded 34 LiteLLM Python read errors in round three. The pinned Rust server returned HTTP 501 for streaming and was excluded from that attempt. |
| [October 14](../gateway/bench/published/2026-10-14-comparisons/summary.md) · [Raw files](../gateway/bench/published/2026-10-14-comparisons/) | 48 passes across four targets, including the delayed stream | An earlier 64-connection buffered attempt recorded 3,163 non-2xx responses from the Zig gateway across its first two rounds. That run is excluded and its raw file is kept. The failure has since been [reproduced and fixed](#the-64-connection-failure). |

Treat each profile separately. On October 26 the large run was resumed
after the streaming failure. Locally built images have different IDs between
the two buffered runs. The source revision and pinned external images match.
The October 14 bundle preserves its original harness in
[`measured-inputs/`](../gateway/bench/published/2026-10-14-comparisons/measured-inputs/).
The current scripts support the Rust exception described below.

### The 64-connection failure

The gateway closed and reopened provider connections until the host ran out
of ephemeral ports, then answered `502`. The current source keeps those
connections open with an explicit
[provider connection cache](../gateway/docs/architecture/upstream-transport.md#connection-reuse-and-header-caching).

On December 22, 2026 we ran the gateway's part of that workload on a four-CPU
cloud VM, with four 60-second rounds for each version. Connection counts
include the warm-up passes.

| Gateway | Requests | `502` responses | New outbound connections |
| --- | ---: | ---: | ---: |
| Before the fix | 1,701,151 | 78,983 | 142,084 |
| After the fix | 4,866,816 | 0 | 532 |

The old version also stopped failing when the kernel was allowed to reuse
the blocked ports (`net.ipv4.tcp_tw_reuse=1`). The October run did not record
status codes, so this reproduces its failure but cannot prove that every one of
its errors had this cause. The published October results all predate the fix.
Use `KOSMOY_BENCH_CONNECTIONS=64 KOSMOY_BENCH_DURATION=60s make bench-mock` to
try it on your machine.

## Five-target buffered comparison

Use a fresh Git clone on native Linux with Bash, Docker Compose v2, Make
and Python 3. Use a clean working tree and the default Compose project.
Allow roughly an hour plus initial builds. No provider account is required.
Avoid other CPU-intensive workloads on the same host.

```sh
make env
KOSMOY_BENCH_RUST=true bash scripts/bench-compare-release.sh small
KOSMOY_BENCH_RUST=true bash scripts/bench-compare-release.sh large
python3 scripts/bench-report.py gateway/bench/results/comparisons-rust/*.json
```

The two named profiles avoid running the separate streaming workload
between them. A nonzero exit means you should inspect the error and the saved
JSON before continuing. Use a new results directory for a new comparison.
If port 8080 is busy, set `GATEWAY_PORT=8085` in your local `.env` first.

| Target | Configuration in the October 26 measurement |
| --- | --- |
| Direct | Same deterministic [Go mock](../mock-provider/README.md), no gateway |
| Kosmoy Zig | Four serving shards, four preparation workers, JWT verification and best-effort usage publication |
| LiteLLM Python 1.104.2 | Four workers, a master key and no database |
| LiteLLM Rust [`dd20bb0`](https://github.com/BerriAI/litellm/tree/dd20bb0ae9bd8f59ce4d34aadeac62c4cbda1b9f) | Standalone server, four Tokio workers, a master key, no Python host or database |
| Bifrost 2.2.6 | File-only mode, `GOMAXPROCS=4`, no inbound authentication |

**Compatibility exception.** The pinned Rust server omitted `object` and
`id` in buffered replies. The comparison accepts those omissions for that
target while checking model, content, finish reason and usage. Its
[original strict probes](benchmark-litellm-rust/README.md) remain available.
This exception tells you what the comparison accepts. It does not establish
full API compatibility.

## Four-target comparison with streaming

```sh
make bench-release
python3 scripts/bench-report.py gateway/bench/results/comparisons-low-load/*.json
```

This runs the direct, Zig, LiteLLM Python and Bifrost paths with four
rounds per profile. Pass order rotates so each target occupies each position
once. Adding Rust to the buffered profiles increases their round count to
five. Each timed pass lasts 60 seconds after five seconds of warm-up.

| Profile | Prompt bytes | Connections | Mock delay | Output tokens |
| --- | ---: | ---: | --- | ---: |
| Small buffered | 13 | 16 | None | 16 |
| Delayed stream | 13 | 64 | 300 ms before the first byte, 20 ms between events | 50 |
| Large buffered | 16,384 | 16 | None | 16 |

The prompt consists of ASCII `x` characters. JSON framing and model names
add bytes. The two October 26 requests reaching the Zig gateway were 109 and
16,480 bytes. Bifrost raises smaller token limits to 16, so each buffered
target uses the same limit. Streaming requests ask for usage explicitly.

Use `make down` when you finish. See [the benchmark reference](../gateway/bench/README.md)
for custom workloads, output paths and environment variables.

## Read the evidence

1. **Check validity first.** Each JSON file records `valid` and
   `invalid_reasons`. Failed runs stay in the evidence under `rejected/`
   and do not contribute timing data to the published tables.
2. **Check what was tested.** The manifest records source revision, host,
   resolved images, effective resource limits and gateway tuning. Each round
   includes raw `wrk` output, request size, timing, error counts and sampled
   container resources. Image tags alone cannot identify a build.
3. **Check the response.** Before and after load, semantic probes check
   response content and usage against the direct mock. During load,
   [the callback](../gateway/bench/wrk_chat.lua) checks HTTP status, content
   type and basic response framing on every target. It does not fully parse
   every timed response.
4. **Read the ranges.** Each number in the summary is the median of
   per-round statistics. The reports show individual round ranges for
   throughput and p99. Keep all rounds, including noisy ones.

## What the measurements mean

The recorded runs shared an Intel i9-8950HK. The
[Compose override](../compose.bench-compare.yml) sets a four-CPU quota and
4 GiB memory ceiling per proxy. There is no dedicated CPU isolation.
The generator, mock, database and control plane also use the host.
Authentication and accounting differ across targets.

`wrk` keeps a fixed number of connections busy. As a target slows, clients
offer fewer new requests. A whole-response p99 at that concurrency says
little about a fixed arrival rate. Subtracting two p99s does not produce
a percentile of gateway overhead. The streaming figures cover the complete
response, including simulated provider delays. They do not measure time to
first token or the gaps between tokens.

To investigate further, separate the generator and mock from the proxy,
report CPU placement, sweep concurrency, count errors and dropped starts,
and use a fixed-arrival generator for latency under a fixed offered load.
For streams, record first-byte and inter-event timestamps at the client.

The gateway's background usage publisher can drop events. Its counts may
also include requests interrupted as the load generator stops. Use the
driver's completed responses and error checks to evaluate each pass.

[Share a sanitized result](one-byte.md#share-a-result) ·
[How the gateway works](../gateway/docs/architecture/system-overview.md)
