<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/kosmoy-logo-on-dark.png">
    <img alt="Kosmoy" src="docs/assets/kosmoy-logo-on-light.png" width="180">
  </picture>
</p>

<h1 align="center">Kosmoy Zig AI Gateway</h1>

<p align="center">
  An experimental Linux gateway for OpenAI Chat Completions, Anthropic Messages and MCP Streamable HTTP.<br>
  <a href="#quick-start">Run it locally</a> ·
  <a href="docs/one-byte.md">Try the one-byte experiment</a> ·
  <a href="#measuring-it">See the measurements</a> ·
  <a href="gateway/docs/architecture/system-overview.md">Read the design</a>
</p>

<p align="center">
  <a href="LICENSE"><img alt="License: Apache-2.0" src="https://img.shields.io/badge/license-Apache--2.0-blue"></a>
  <a href="https://github.com/KosmoyAI/kosmoy-zig-ai-gateway/actions/workflows/main.yml"><img alt="Component tests" src="https://github.com/KosmoyAI/kosmoy-zig-ai-gateway/actions/workflows/main.yml/badge.svg?branch=main"></a>
  <a href="https://github.com/KosmoyAI/kosmoy-zig-ai-gateway/actions/workflows/stack.yml"><img alt="Stack smoke test" src="https://github.com/KosmoyAI/kosmoy-zig-ai-gateway/actions/workflows/stack.yml/badge.svg?branch=main"></a>
</p>

**What changes when a request grows from 8,192 bytes to 8,193?**

In this gateway, one byte changes which thread prepares the request. At the
default limit, the thread that owns the client socket prepares the JSON body
itself. Above it, a worker takes over preparation. The socket stays put.

We built the gateway in Zig to explore how much work belongs on that thread.
The repository includes the gateway, a FastAPI control plane, a Next.js
console and a Go mock provider. All four are open source under Apache 2.0.

> **For local experiments only.** This project is unsupported. Keep production
> traffic and credentials out of it. There are no security-supported versions,
> responses to security reports or security fixes. [Security policy](SECURITY.md)

## Quick start

Use a fresh clone with Git, Bash, Make, Python 3 and Docker Compose v2.
The first run builds the stack. You need internet access for the build,
but no Kosmoy account, model download or provider key.

```sh
git clone https://github.com/KosmoyAI/kosmoy-zig-ai-gateway.git
cd kosmoy-zig-ai-gateway
KOSMOY_BENCH_CONNECTIONS=8 KOSMOY_BENCH_DURATION=5s \
  KOSMOY_BENCH_USAGE_WAIT=2s make bench-mock
```

Look for `VALID closed-loop run`. The driver sends requests to a local mock
provider directly and through the gateway. It saves the settings,
checks and timings in `gateway/bench/results/`. This is a smoke test. The
published comparison uses a different workload.

- **Change one byte.** [Compare 8,192-byte and 8,193-byte requests](docs/one-byte.md)
  and compare their whole-response latencies.
- **Explore the console.** Run `make info` for the local administrator login,
  then open [localhost:3000](http://127.0.0.1:3000). The benchmark stops
  the mock provider and revokes its temporary key when it finishes.
- **Stop the stack.** Run `make down`. The local database volume is retained.
- **Skip Docker.** Run `python3 scripts/benchmark_readme.py --check` to verify
  the table below against the checked-in JSON. This sends no requests.

## How it works

The same serving thread, called a *shard*, owns the client connection, its
Linux `epoll` loop and a libcurl multi handle for upstream transfers. Keeping
that ownership fixed simplifies cancellation and backpressure. It also means
a busy shard cannot move an active connection to an idle one. Each shard has
a single-core throughput ceiling.

| Decision | Consequence |
| --- | --- |
| [Prepare small bodies inline](gateway/docs/architecture/request-preparation.md) | Up to and including 8 KiB by default, the shard avoids a worker handoff. Larger bodies use a bounded queue so parsing a large document doesn't monopolize the event loop. |
| [Compile routes before serving](gateway/docs/architecture/runtime-state.md) | The gateway reads an immutable snapshot. No request waits for PostgreSQL or a control-plane lookup. A failed refresh leaves the previous configuration active, including any keys it still accepts. |
| [Pause slow streams](gateway/docs/architecture/upstream-transport.md) | Each transfer has credit for at most 64 KiB and four outstanding chunks. When credit runs out, the gateway pauses the upstream transfer until the client drains data. |
| [Publish usage in the background](gateway/docs/architecture/telemetry-and-lifecycle.md) | The gateway batches usage records. If publishing falls behind, it can drop records. Request success and complete accounting are different guarantees. |

See the [code that assigns work to a thread](gateway/src/net/shard/read_path.zig#L392-L463),
[resource limits](gateway/docs/reference/limits.md) and
[failure behavior](gateway/docs/reference/failures.md).

## Measuring it

On a shared Intel i9-8950HK, the gateway completed a median **10,247 requests/s**
with a 13-byte prompt. The same mock served **25,841 requests/s** directly.
With a 16 KiB prompt, the Zig gateway and the pinned LiteLLM Rust server
finished within two requests/s of each other. The spread between rounds
was much larger than that gap.

These are two separate buffered workloads from October 26, 2026. Neither
isolates the effect of crossing the 8 KiB threshold. Each used 16 connections,
16 output tokens, five rotating 60-second rounds per target and a five-second
warm-up per pass. Each proxy had a four-CPU quota and 4 GiB of memory on a
shared host without CPU isolation.

[Per-round ranges and latency](gateway/bench/published/2026-10-26-rust/summary.md) ·
[Raw data and checksums](gateway/bench/published/2026-10-26-rust/README.md) ·
[Method and versions](docs/benchmark.md)

<details>
<summary>All five targets, in completed requests per second, and relative differences</summary>

LiteLLM Python 1.104.2, standalone LiteLLM Rust at `dd20bb0` and Bifrost
2.2.6 were measured against the same mock. **Rust\*** denotes a buffered-only
exception for missing `object` and `id` metadata. The tests still checked
content, model, finish reason and usage. [Compatibility probes](docs/benchmark-litellm-rust/README.md)

<!-- benchmark-table:start -->
| Profile | Direct upstream | Kosmoy Zig | LiteLLM Python | LiteLLM Rust* | Bifrost |
| --- | ---: | ---: | ---: | ---: | ---: |
| Small buffered | 25,841.12 | 10,247.35 | 183.77 | 7,899.68 | 2,956.79 |
| Large buffered (16 KiB) | 5,798.82 | 4,707.89 | 200.93 | 4,709.51 | 2,189.08 |

**Zig throughput difference relative to each named baseline:**

| Profile | vs direct upstream | vs LiteLLM Python | vs LiteLLM Rust* | vs Bifrost |
| --- | ---: | ---: | ---: | ---: |
| Small buffered | -60.3% | +5,476.2% | +29.7% | +246.6% |
| Large buffered (16 KiB) | -18.8% | +2,243.0% | -0.0% | +115.1% |
<!-- benchmark-table:end -->

Each percentage is `100 × (Zig median / baseline median − 1)` before rounding.
The displayed −0.0% is a rounding artifact. Authentication and accounting
differ across the proxies. The two profiles also have different local image
IDs. The results describe these builds and workloads only.

</details>

### What failed

- **64 buffered connections.** In an [earlier attempt](gateway/bench/published/2026-10-14-comparisons/rejected/20261014T130149Z-2aba808.json),
  the Zig gateway returned **3,163 non-2xx responses** across two rounds.
  The cause remains unresolved. Successful runs at 16 connections leave
  that question open.
- **Streaming.** The pinned Rust server returned HTTP 501. The
  [October 26 streaming run](gateway/bench/published/2026-10-26-rust/rejected/20261026T095731Z-13e3124.json)
  excluded Rust and failed after 34 LiteLLM Python read errors in round three.
  The [October 14 streaming results](gateway/bench/published/2026-10-14-comparisons/summary.md)
  belong to a separate experiment.

All 50 timed passes in the October 26 **buffered** comparison passed the HTTP,
socket and framing checks. The harness validates semantics before and after
load. Closed-loop `wrk` measures completed responses at fixed concurrency.
It cannot tell you the gateway's isolated overhead, time to first token or
maximum sustainable request rate.

### Reproduce it

To regenerate the October 26 report from the saved data, run this from the
repository root with Python 3.

```sh
python3 scripts/bench-report.py gateway/bench/published/2026-10-26-rust/*.json
```

To collect fresh data for the same two buffered profiles on native Linux,
start with a clean checkout and allow about an hour plus initial builds.

```sh
make env
KOSMOY_BENCH_RUST=true bash scripts/bench-compare-release.sh small
KOSMOY_BENCH_RUST=true bash scripts/bench-compare-release.sh large
python3 scripts/bench-report.py gateway/bench/results/comparisons-rust/*.json
```

[Reproduction guide](docs/benchmark.md) · [Benchmark options](gateway/bench/README.md) ·
[Source provenance](docs/release.md)

## What it supports

| Interface | Routes and behavior |
| --- | --- |
| OpenAI Chat Completions | `POST /chat/completions` and `POST /v1/chat/completions`, including SSE |
| Anthropic Messages | `POST /v1/messages`, including SSE |
| MCP Streamable HTTP | `/mcp` and `/mcp/{server}` |
| Providers | OpenAI, Azure OpenAI and compatible OpenAI or Anthropic endpoints |
| Model routing | Up to 16 deployments per public model, with priority, quota fallback or measured latency |
| Access | Virtual gateways with their own model and MCP bindings and API keys |

The gateway forwards each API in its native format. For model calls it
rewrites the model name and preserves the rest of the body. It does not
translate between OpenAI and Anthropic.

### Run with your own configuration

| Option | How to start |
| --- | --- |
| [Standalone gateway](gateway/examples/standalone/README.md) | Load one JSON file and increase its revision to reload it. No database or console is required. Usage publication is off by default. |
| [Full stack](docs/local-stack.md) | `make up` starts the [gateway](gateway/), [control plane](control-plane/), PostgreSQL and [console](console/). Configure providers, models, virtual gateways and keys in the UI. |

### Status and limits

- Linux x86-64 or arm64. Docker Desktop runs Linux in a VM. The client side
  uses HTTP/1.1 over IPv4 and does not terminate TLS.
- No OpenAI Responses API, embeddings, images, audio, batches, response
  caching, content guardrails or per-key rate limiting.
- Gateway keys do not expire. Revocation takes effect after a successful
  configuration refresh. Remote snapshots are normally checked every second.
- For OpenAI streaming usage, request `"stream_options":{"include_usage":true}`.
  The gateway does not add it. Usage can be incomplete even when requests succeed.
- Queues are bounded. Overload can result in HTTP 503 or a closed connection.
  [Limits](gateway/docs/reference/limits.md) · [Security](SECURITY.md) · [Support](SUPPORT.md)

## What would you test?

Does the cost of the worker handoff change on your CPU? How do slow readers
affect other connections on the same shard? Can you reproduce the buffered
errors in an isolated local test?

Share a [benchmark report](docs/one-byte.md#share-a-result) in
[Discussions](https://github.com/KosmoyAI/kosmoy-zig-ai-gateway/discussions)
or [report a reproducible bug](https://github.com/KosmoyAI/kosmoy-zig-ai-gateway/issues/new/choose).
Include the commit, workload, hardware and failures. Remove all credentials
and private data. [Contributing](CONTRIBUTING.md) covers local checks and pull requests.

## Why Kosmoy built this

An agent can make dozens of model and tool calls to finish one task. Each
call needs an access decision. Does each one also need to wait for a database
query or a usage write? We built this gateway to explore what we could take
off that path and what we would give up.

[Kosmoy](https://www.kosmoy.com/?utm_source=github&utm_medium=readme&utm_campaign=zig-ai-gateway)
builds an enterprise AI management platform. It helps teams identify who owns
each AI system, set policies for agents, and track behavior and cost across
platforms. This repository contains the complete gateway experiment. The
commercial platform is a separate product.

**Credits.** Lorenzo Di Giovanni built the gateway, control plane and console
as the project's main developer. Kosmoy engineers used Claude Code, Codex and
open-source models extensively for implementation, review and tests. The
engineers own the design and review decisions. See [engineering guidelines](AGENTS.md)
and [wire fixtures](gateway/tests/fixtures/).

**License.** [Apache 2.0](LICENSE) · [NOTICE](NOTICE) · [Third-party licenses](docs/distribution.md).
Dependencies retain their licenses. The license grants no trademark rights
beyond describing the source of the code.
