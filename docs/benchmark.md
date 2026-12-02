# Reproducing the R&D experiment

The question is how much work a bounded, shard-owned gateway adds to a particular
workload on a particular machine. This is not a fastest-gateway leaderboard or
a measurement of a theoretical lower bound. The whole gateway, control plane and
console are Apache-2.0; dependencies keep their own licenses.

## Run the experiment

A [recorded example with raw results and a regenerated table](../gateway/bench/published/2026-10-14-comparisons/README.md)
is available. It documents the measured revision and shared-host limitations.

Use a clean Linux checkout with Docker Compose v2, Make and Python 3. Stop other
CPU-intensive workloads. Docker Desktop adds a VM: report that topology, do not
compare it directly with native Linux. Run:

```sh
make bench-release
python3 scripts/bench-report.py gateway/bench/results/comparisons-low-load/*.json > summary.md
```

The target builds the local stack, pulls pinned Python/Bifrost images and runs
these three profiles, each with four 60-second
rounds and five seconds of warm-up before every pass:

| Profile | Prompt bytes | Connections | Mock delay | Response |
| --- | ---: | ---: | --- | --- |
| Small buffered | 13 | 16 | zero | 16 completion tokens |
| Streaming | 13 | 64 | 300 ms before first byte, 20 ms between events | 50 tokens |
| Preparation workers | 16,384 | 16 | zero | 16 completion tokens |

Direct control, Zig gateway, LiteLLM Python and Bifrost rotate pass order each
round. Optional Rust adds a fifth buffered column and round with an explicit
missing-object/id metadata exception; streaming remains unsupported. See
[the retained strict probes and exception](benchmark-litellm-rust/README.md).
The prompt is ASCII
`x` repeated to the chosen length. Request bytes include JSON framing; exact byte
counts appear in each sample. All streaming requests request usage explicitly.
The upstream is the deterministic Go mock, not a real billed provider.

Use `make bench-mock-vs-all` for exploratory LiteLLM/Bifrost comparisons. Every
proxy receives the same mock key, including a custom `KOSMOY_BENCH_MOCK_API_KEY`.
LiteLLM authenticates a master key; Bifrost's file-only mode does not authenticate
callers. Kosmoy still verifies JWTs and publishes best-effort usage. These are
different features, not like-for-like enterprise products.

## Full LiteLLM and Bifrost comparison

The [2026-10-26 Rust-inclusive buffered results](../gateway/bench/published/2026-10-26-rust/README.md)
contain 50 valid timed passes, the explicit Rust metadata exception and the
rejected fresh Python streaming run. The root README displays these newer
buffered figures. The earlier bundle below remains historical evidence.

[Committed raw results and table](../gateway/bench/published/2026-10-14-comparisons/README.md)
include both comparators and the rejected higher-load attempt.

```sh
bash scripts/bench-compare-release.sh
python3 scripts/bench-report.py gateway/bench/results/comparisons-low-load/*.json > comparisons.md
```

This runs direct upstream, Kosmoy, LiteLLM Python and Bifrost in all three profiles.
There are **four 60-second rounds**, so each column occupies each pass position
once, with a five-second warm-up before every pass. Allow about one hour plus builds.
Use `small`, `stream` or `large` as an argument to resume an individual profile.

Buffered responses use **16 tokens in every column**, because Bifrost raises
smaller limits to 16. Streaming keeps the 50-token, 300/20-ms delay profile.
Prompt lengths match the table above. Use **16 connections for buffered requests
and 64 for streaming**, identically in every column. A 64-connection buffered
attempt produced Kosmoy HTTP errors and was rejected; retain that failed run as
failure evidence rather than treating its timings as successful throughput.
This lower-load comparison is not a claim about maximum sustainable capacity.
Results from different token limits or concurrency levels are different workloads.

`compose.bench-compare.yml` gives each proxy a four-CPU quota and 4-GiB memory
ceiling. Kosmoy uses four reactors and four preparation workers, LiteLLM Python four
workers, LiteLLM Rust four Tokio workers, and Bifrost `GOMAXPROCS=4`.
The Rust server is built from the official BerriAI commit pinned in `compose.yml`,
using the upstream Dockerfile, with master-key auth and no database or Python
fallback. Its source build reference is recorded with the image identity.
These are equal ceilings, not CPU affinity or
identical implementations. The mock, generator, database and control plane share
the host. Authentication/accounting differences described above still apply.
The pinned image versions and actual container quotas are retained in every run.
The README overview is generated from the committed JSON by
`python3 scripts/benchmark_readme.py`; `make check` and the source exporter reject
an overview that differs from the raw results.

## Evidence and validity

Schema-v2 JSON records:

- Full source SHA and dirty status, CPU model/count, RAM, kernel, Docker/Compose.
- Resolved image IDs/digests, actual running container image IDs, CPU affinity/
  quotas, memory limits and the allowlisted effective gateway tuning values.
- Exact workload settings, script hash, request byte count and wall-clock windows.
- Buffered/SSE semantic probes before and after load, compared to the direct
  mock's content and token usage. These reject wrong models, error-shaped HTTP
  200s, invalid JSON, inconsistent usage and missing/truncated SSE termination.
- Every round's raw wrk output, a percentile grid, parsed values, response-check
  counts, transport errors and sampled container CPU/RSS (`docker stats`).

Every timed response is checked for HTTP 200, content type and basic completion/
SSE framing. This callback costs CPU in the generator for **every** column; it is
not full JSON semantic validation of every timed response. The more expensive
semantic probes are outside timing. Errors, redirects, missing samples, failed
probes or failed resource capture make the run invalid and exit nonzero. The JSON
retains the reason. Do not turn an invalid run into a throughput claim.

The report generator accepts valid mock runs only. Review the JSON before sharing:
the driver exports an allowlist of tuning fields, never resolved Compose config,
signing keys or provider credentials. Raw outputs for real providers are private
diagnostics and must not be published by the mock report workflow.

## What to infer, and what not to infer

`wrk` is **closed-loop**: at a fixed connection count it reduces offered load when
the service slows. Report successful completed RPS and whole-response latency at
that load, along with every round and its spread. A difference between two p99s
is not the p99 of gateway overhead. Do not infer streaming time-to-first-token
or inter-token latency from full-response latency.

The harness and mock must have spare CPU at the tested rate; check resource
samples and repeat on separate/pinned cores if either saturates. The control
plane ingests telemetry during testing and shares resources unless you isolate
it. `docker stats` is sampled container-level evidence, not a CPU profiler or
complete host-utilization trace. Very short runs can miss spikes.

For stronger claims, sweep concurrency through saturation and use a fixed-arrival
generator with scheduled/achieved rates, dropped starts and timeouts. Measure
TTFT/inter-token gaps explicitly for streaming and include slow readers and
provider faults. Those experiments are outside the published closed-loop scope.
An independent reproduction on another machine matters more than a headline.

Gateway tuning is explicitly passed through Compose: reactors and preparation
workers default to four, provider isolation to 128 active transfers per shard,
inline preparation to 8,192 bytes. Set the `KOSMOY_GATEWAY_*` values documented in
`.env.example` and recreate the gateway when changing them. On small machines,
reduce worker counts. For resource-matched comparisons supply a Compose override
with explicit `cpuset`, `cpus` and `mem_limit` for each service, pass it through
`COMPOSE="docker compose -f compose.yml -f your-override.yml"`, and retain the
override with your results. Do not claim parity just from matching worker counts.

The architectural cost is deliberate: one shard has a single-core throughput
ceiling; active connections never move to an idle shard. Large requests cross
the preparation-worker boundary. Usage capture can permanently drop records
and is not the source of latency measurements. In-flight requests at a wrk stop
can also appear as errors in telemetry; the populations differ.

Kosmoy builds an AI governance platform for enterprises; this repository is an engineering experiment on one piece of it.
