# Direct, Kosmoy, LiteLLM and Bifrost comparison

[Results table](summary.md) · [Methodology](../../../../docs/benchmark.md)

The three JSON files here contain all 48 valid timed passes: four columns,
four 60-second rounds, three profiles. Each column occupies each pass position
once. Each pass has five seconds of warm-up. Buffered and SSE semantic probes
passed before and after load; timed passes had no HTTP, socket or framing errors.

| File prefix | Profile | Prompt bytes | Connections | Output tokens | Head/chunk delay |
| --- | --- | ---: | ---: | ---: | --- |
| `20261014T132512Z` | Small buffered | 13 | 16 | 16 | 0/0 ms |
| `20261014T134706Z` | Delayed streaming | 13 | 64 | 50 | 300/20 ms |
| `20261014T140826Z` | Large buffered | 16384 | 16 | 16 | 0/0 ms |

## Limits and rejected run

`rejected/20261014T130149Z-2aba808.json` retains the initial 64-connection
small-buffered attempt. Kosmoy returned 3,163 non-2xx responses across its first
two rounds. The harness rejected it. Its timings are excluded from the successful
results table. The cause has not been established or fixed; lowering concurrency
is a workload change, not a repair. The later comparison is not evidence of
maximum sustainable capacity or error-free operation at higher loads.

All proxies had four-CPU quotas and 4-GiB memory ceilings. Kosmoy used four
reactors and four preparation workers; LiteLLM used four workers; Bifrost used
`GOMAXPROCS=4`. Image identities, effective tuning and sampled resources are in
the JSON. The host was a shared Intel i9-8950HK (12 logical CPUs, approximately
32 GiB RAM), without CPU isolation. The generator, mock and supporting stack
shared its resources. Port 8085 was used for host access because 8080 was occupied;
timed traffic stayed on the Docker network.

LiteLLM authenticates a master key; Bifrost's file-only mode does not authenticate
callers. Kosmoy verifies JWTs and publishes best-effort usage. Equal quotas do not
make these feature-equivalent deployments. All buffered columns use 16 tokens
because Bifrost raises smaller limits to 16. Results with different token limits
are different workloads.

These are closed-loop throughput and whole-response latency measurements on this
host, not isolated overhead, streaming TTFT, fixed-rate tails or a fastest-gateway
ranking. Read the per-round ranges as well as medians.

## Reproduce and verify

From the repository root:

```sh
sha256sum --check gateway/bench/published/2026-10-14-comparisons/SOURCE_SHA256SUMS
(cd gateway/bench/published/2026-10-14-comparisons && sha256sum --check SHA256SUMS)
GATEWAY_PORT=8085 bash scripts/bench-compare-release.sh
python3 scripts/bench-report.py gateway/bench/published/2026-10-14-comparisons/*.json
```

`make bench-release` runs the same comparison. The last command regenerates
`summary.md`; the rejected run is deliberately in
a subdirectory. Original measured revision `96ee13b` belongs to the private
development history, not a public checkout target. `SOURCE_SHA256SUMS` verifies
the measured source/build inputs in the fresh public snapshot. The Makefile and
release-only wrappers are excluded from that manifest: reproduction
uses the unchanged `scripts/bench-compare-release.sh` and its measured inputs.
Raw JSON is
unchanged. The rejected run used `2aba808`; its workload settings are recorded
in that file (64 buffered connections rather than 16).
# Historical measured inputs

This four-column bundle predates the standalone LiteLLM Rust comparator.
`measured-inputs/` preserves the original benchmark driver and Compose files
that changed when adding Rust. `SOURCE_SHA256SUMS` references those preserved
copies and the unchanged source files; the raw result JSON is unchanged.
To reproduce this historical harness, copy the contents of `measured-inputs/`
over a disposable checkout before running its comparison script. Current
`KOSMOY_BENCH_RUST=true make bench-release` opts into five columns with five
balanced rounds; the current Rust pin fails compatibility probes before timed load.
