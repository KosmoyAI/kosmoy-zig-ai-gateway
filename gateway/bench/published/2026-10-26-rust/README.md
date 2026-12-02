# Official LiteLLM Rust-inclusive buffered comparison — 2026-10-26

[Results and per-round ranges](summary.md) · [Reproduction commands](../../../../README.md#reproduce-it)

**50 valid timed passes:** two buffered profiles × five targets × five 60-second
rounds, with five seconds of warm-up before each pass and balanced pass order.
All timed passes had zero HTTP, socket or framing errors. Pre/post semantics
matched the direct control for supported routes (18 checks per profile).

The same deterministic mock served direct, Zig, LiteLLM Python, official LiteLLM
Rust and Bifrost. Both profiles used 16 connections and 16 completion tokens;
prompts were 13 and 16,384 bytes respectively. The host was a shared Intel
i9-8950HK without CPU isolation. Each proxy's actual limits were four CPUs and
4 GiB. Source revision: `13e3124bca08f42a38240350053b6d95d8afd958`.

## Explicit Rust compatibility exception

Official BerriAI standalone Rust revision:
`dd20bb0ae9bd8f59ce4d34aadeac62c4cbda1b9f`, built using the upstream Dockerfile.
It runs with four Tokio workers, master-key auth, no database and no Python
host/fallback. Provider configuration uses `openai_like/` and the supported
`OPENAI_LIKE_API_KEY` environment variable.

The owner approved accepting **absent object/id metadata in buffered Rust
responses only**. Content, model, finish reason and token usage must still match
the direct control. Other gateways retain strict probes; a wrong or null object
is not accepted. Every timed response receives the common framing/error checks.
These latency/throughput figures do not establish OpenAI protocol compatibility.

**Rust streaming is unsupported (HTTP 501).** The strict rejection probe is
retained in [docs](../../../../docs/benchmark-litellm-rust/README.md).

## Retained streaming failure

`rejected/20261026T095731Z-13e3124.json` is the fresh four-column streaming attempt
(Rust excluded). LiteLLM Python incurred **34 read errors in round three**.
The runner rejected the run; none of its timings appear in the successful table.
Its cause is not established. The large buffered profile was resumed separately
after that failure with the same source revision; manifests retain exact images,
timestamps and resource evidence. Locally built image IDs differ between the
small and resumed large profiles (including Rust, Zig, mock and generator);
the Python/Bifrost pinned image IDs match. Old local images are unavailable for
filesystem comparison, so identical rebuilt binaries are not claimed. Treat
each profile as its own comparison, not a cross-profile controlled experiment.
Historical successful streaming results are in
the separate 2026-10-14 bundle, not combined with these results.

## Verify

`SOURCE_SHA256SUMS` pins the measured source/build inputs from the measured
revision. Inputs superseded by reporting changes are retained in `measured-inputs/`
if needed. `SHA256SUMS` covers the entire bundle. Raw result JSON is unchanged.

```sh
sha256sum --check gateway/bench/published/2026-10-26-rust/SOURCE_SHA256SUMS
(cd gateway/bench/published/2026-10-26-rust && sha256sum --check SHA256SUMS)
python3 scripts/bench-report.py gateway/bench/published/2026-10-26-rust/*.json
```

RPS and latency values are medians of per-round statistics, not pooled percentiles.
This is closed-loop completion latency, not fixed-rate tails, TTFT, isolated
overhead or maximum sustainable capacity. Authentication/accounting differences
and shared-host effects remain material. No fastest-gateway claim follows.
