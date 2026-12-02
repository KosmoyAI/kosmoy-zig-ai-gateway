<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/kosmoy-logo-on-dark.png">
    <img alt="Kosmoy" src="docs/assets/kosmoy-logo-on-light.png" width="220">
  </picture>
</p>

<h1 align="center">Kosmoy Zig AI Gateway</h1>

<p align="center">
  How little overhead does an AI gateway need to add?<br>
  An experimental gateway for LLM and MCP traffic, written in Zig.
</p>

<p align="center">
  <a href="LICENSE"><img alt="License: Apache-2.0" src="https://img.shields.io/badge/license-Apache--2.0-blue"></a>
  <a href="https://github.com/KosmoyAI/kosmoy-zig-ai-gateway/actions/workflows/gateway.yml"><img alt="gateway CI" src="https://github.com/KosmoyAI/kosmoy-zig-ai-gateway/actions/workflows/gateway.yml/badge.svg"></a>
</p>

---

Every request that passes through an AI gateway pays for the trip: parsing,
authentication, routing, logging, sometimes a database lookup or a hop between
threads. Next to a model that takes seconds to answer, that cost is easy to
ignore. It gets harder to ignore when an agent makes hundreds of calls to finish
one task, when a gateway carries thousands of requests a second, or when you
are the team paying for its CPUs.

We wanted to know where the floor is. So the Kosmoy engineering team built a
gateway in Zig and moved everything it could off the request path. This
repository holds the result: the data plane, the control plane that configures
it, a management console, and tooling to measure the gateway against a direct
call and against other proxies on your own hardware, with a mock upstream so
the numbers do not depend on a provider.

It is an experiment. We are publishing it so others can read it, run it,
measure it and tell us where we got it wrong.

**Unsupported research code:** we do not recommend deploying or relying on this
software. We will not respond to security reports or provide security fixes.
There are no security-supported versions; see [SECURITY.md](SECURITY.md).

**The whole stack is Apache-2.0:** gateway, control plane and console, with no
withheld enterprise edition of this experiment. The trade-off is a **single-core
throughput ceiling per shard and no cross-shard rebalancing**: the kernel assigns
connections, and a busy shard cannot move a request to an idle one. Bodies above
8 KiB use preparation workers while socket ownership stays on the shard. Measure
these choices on your hardware and prove us wrong; this is not a claim to be the
fastest gateway or to have established a theoretical lower bound.

## How it works

- **One thread owns each request, end to end.** A serving shard owns the client
  socket, its epoll loop and its own libcurl multi handle. A request with a body
  of 8 KiB or less is parsed, authenticated, routed, sent upstream and answered
  without crossing a thread boundary. Larger bodies go to a bounded pool of
  preparation workers, so one big JSON document cannot stall the shard.
- **Configuration is compiled before traffic arrives.** Providers, models,
  routes and API keys are validated and compiled into an immutable in-memory
  catalog. The serving path never queries a database, never calls the control
  plane and never parses configuration. A new configuration is built on the
  side and swapped in atomically; requests in flight finish on the version they
  started with.
- **Every queue and buffer the gateway owns has a limit.** 16 KiB of request
  headers, 16 MiB of request body, 64 MiB of queued output per connection,
  256 MiB per shard, 512 upstream transfers per shard, 32 MiB of decoded
  response per transfer. At a limit the gateway answers with an error or closes
  the connection instead of growing.
  [`limits.md`](gateway/docs/reference/limits.md) lists every bound.
- **Streaming has backpressure.** At most 64 KiB, in at most four chunks, of a
  response stream can be in flight between provider and client. When a client
  reads slowly, the gateway pauses the provider transfer instead of buffering
  the stream.
- **Usage is recorded off the request path.** Completed requests land in
  bounded per-thread lanes; a separate thread sends them to the control plane in
  batches of up to 512. If telemetry falls behind, records are dropped and
  counted. A request never waits for its usage record, and never fails because
  of it.

The [architecture docs](gateway/docs/architecture/system-overview.md) explain
each choice, what it costs, and the alternatives that were measured.

## What it does today

| | |
|---|---|
| Client APIs | OpenAI Chat Completions (`POST /chat/completions`), Anthropic Messages (`POST /v1/messages`), MCP Streamable HTTP (`/mcp`, `/mcp/{server}`) |
| Providers | OpenAI, Azure OpenAI, any OpenAI-compatible API, any Anthropic-compatible API |
| Routing | Public model names, each mapped to up to 16 provider deployments, selected by priority, quota fallback or measured latency |
| Streaming | Server-sent events passed through as they arrive, with the backpressure described above |
| Access | Virtual gateways, each with its own models, MCP servers and API keys; revocation applies after successful runtime synchronization, normally within about a second |
| Accounting | Best-effort per-request token usage, priced and stored by the control plane, shown in the console |
| Operation | Configuration changes normally apply within about a second, without a restart; failed synchronization retains the last valid configuration |

The gateway does not translate between API formats. An OpenAI-format request
goes to an OpenAI-family provider, an Anthropic-format request to an
Anthropic-compatible one, and apart from the model name the request body
reaches the provider unchanged.

## Quick start

### The gateway alone, from one file

No database, no control plane, no console. The gateway reads its whole
configuration from a JSON file and reloads it when the file changes.

```sh
git clone https://github.com/KosmoyAI/kosmoy-zig-ai-gateway.git
cd kosmoy-zig-ai-gateway

mkdir -p standalone
cp gateway/examples/standalone/snapshot.json standalone/
chmod 600 standalone/snapshot.json
$EDITOR standalone/snapshot.json   # put your OpenAI key in providers[0].config.api_key

export KOSMOY_GATEWAY_JWT_SECRET="$(openssl rand -hex 32)"
KEY="$(scripts/gateway-key.py --snapshot standalone/snapshot.json --gateway local --subject local-key-1)"

docker build -f gateway/Dockerfile -t kosmoy-gateway .   # ReleaseFast build
docker run --rm -d --name kosmoy-standalone --user "$(id -u):$(id -g)" -p 127.0.0.1:8080:8080 \
  -e KOSMOY_GATEWAY_JWT_SECRET \
  -e KOSMOY_GATEWAY_RUNTIME_SNAPSHOT_FILE=/etc/kosmoy/snapshot.json \
  -v "$PWD/standalone:/etc/kosmoy:ro" \
  kosmoy-gateway
```

Then, in the **same terminal** (which holds `$KEY`):

```sh
curl --retry 30 --retry-connrefused --retry-delay 1 http://127.0.0.1:8080/chat/completions \
  -H "Authorization: Bearer $KEY" -H 'content-type: application/json' \
  -d '{"model":"gpt-4o-mini","messages":[{"role":"user","content":"Say hello"}]}'
```

[`gateway/examples/standalone/`](gateway/examples/standalone/README.md) covers
the file format, live reloads and key revocation. `standalone/` is ignored by Git;
keep its secret-bearing files private. Stop the example with
`docker stop kosmoy-standalone`.

### The full stack

The control plane adds a management API, users and roles, encrypted provider
credentials, pricing and usage history. The console is a web UI on top of it.
You need Docker with Compose v2, Make and Python 3, on Linux, macOS or Windows
with WSL 2.

```sh
make up
```

`make up` writes a `.env` with generated secrets, starts PostgreSQL, the control
plane, the gateway and the console, waits until each one is healthy, and prints
the addresses and the administrator password.

| Service | Address | |
|---|---|---|
| Console | http://127.0.0.1:3000 | sign in as `administrator` |
| Gateway | http://127.0.0.1:8080 | `POST /chat/completions` (also at `/v1/chat/completions`), `POST /v1/messages`, `/mcp` |
| Control plane | http://127.0.0.1:8081 | REST API, interactive docs at `/docs` |

In the console, create a provider and paste its API key, create a model that
maps a public name to it, then create a virtual gateway, bind the model and
issue an API key. Point your SDK at the gateway:

```python
from openai import OpenAI
client = OpenAI(base_url="http://127.0.0.1:8080", api_key=KEY)  # a /v1 suffix works too

from anthropic import Anthropic
client = Anthropic(base_url="http://127.0.0.1:8080", auth_token=KEY)  # sent as Authorization: Bearer
```

## Measuring it

### Recorded LiteLLM and Bifrost comparison

The 2026-10-26 table includes **LiteLLM Python and official standalone Rust**.
**LiteLLM Rust (asterisked below)** uses an explicit buffered-only compatibility exception:
missing object/id metadata is accepted, while content, model and token usage are
validated. Streaming returns HTTP 501 and is reported as unsupported. See the
[retained evidence and opt-in command](docs/benchmark-litellm-rust/README.md).

Completed requests/second, median of five 60-second rounds on a **shared
Intel i9-8950HK host**. Each proxy had a four-CPU quota and 4-GiB memory ceiling;
there was no CPU isolation. Every column used the same deterministic mock.
Comparator versions: **LiteLLM 1.104.2** and **Bifrost 2.2.6**, digest-pinned in
Compose and recorded in the raw evidence.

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

Percentages use **`100 × (Zig median RPS / baseline median RPS − 1)`**, calculated
before rounding. Positive means more completed requests/second; negative means
fewer. For example, +100% means twice the throughput of the named baseline.
These are differences between observed medians, not isolated gateway overhead
or statistical significance. Small differences may be noise; Zig/Rust large-body
throughput is effectively equal at the displayed precision.

[Full latency table and per-round ranges](gateway/bench/published/2026-10-26-rust/summary.md)
· [Raw JSON, checksums, versions and methodology](gateway/bench/published/2026-10-26-rust/README.md)

The **50 buffered timed passes** had no HTTP, socket or framing errors, using
16 connections and 16 output tokens. Large prompts were 16 KiB.
**Rust streaming is unsupported.** The fresh four-column streaming attempt also
failed: LiteLLM Python had 34 read errors in round three. Its raw evidence is
retained under the new bundle's `rejected/`, excluded from successful tables.
The [older four-column results](gateway/bench/published/2026-10-14-comparisons/README.md)
remain available, including their successful streaming profile; they are not
combined with the new measurements.

**A higher-load attempt failed:** at 64 buffered connections, Kosmoy returned
3,163 non-2xx responses. That raw run is retained in the older bundle's `rejected/`; its cause
is unresolved. Lower-load success is not a fix or a maximum-capacity claim.

Authentication and accounting differ: Kosmoy verifies JWTs and publishes
best-effort usage; LiteLLM uses a master key without a database; Bifrost's
file-only mode has no inbound authentication. These shared-host, closed-loop
results are not a fastest-gateway ranking, isolated overhead measurement,
fixed-arrival tail latency or streaming time-to-first-token.

### Reproduce it

From a clean checkout, with **native Linux, Docker Compose v2, Make and Python 3**:

```sh
make env
for profile in small large; do
  KOSMOY_BENCH_RUST=true bash scripts/bench-compare-release.sh "$profile"
done
python3 scripts/bench-report.py gateway/bench/results/comparisons-rust/*.json > comparison.md
```

Allow about one hour plus first builds. These commands configure four gateways,
run five rounds for both buffered profiles, rotate pass order, validate responses
and retains raw results. No real provider or provider API key is required.
Use `GATEWAY_PORT=8085 make bench-release` if host port 8080 is occupied.

The Rust comparator uses the official BerriAI repository at
`dd20bb0ae9bd8f59ce4d34aadeac62c4cbda1b9f`, built with its upstream Dockerfile.
It runs without a Python host, with four Tokio workers, master-key authentication
and no database. It is opt-in with `KOSMOY_BENCH_RUST=true`; buffered profiles
run all five columns for five rounds. Streaming runs the other four columns.
Use `KOSMOY_BENCH_RUST=true make bench-release` to also attempt the separate
four-column streaming profile; invalid runs exit nonzero.
The historical four-column bundle retains its original measured harness inputs.

To verify and regenerate the **committed** results without running load:

```sh
sha256sum --check gateway/bench/published/2026-10-26-rust/SOURCE_SHA256SUMS
(cd gateway/bench/published/2026-10-26-rust && sha256sum --check SHA256SUMS)
python3 scripts/bench-report.py gateway/bench/published/2026-10-26-rust/*.json
```

[Reproduction details and limits](docs/benchmark.md) cover source provenance,
tool/image identities, resource samples and workload equivalence. Invalid runs
exit nonzero and must not become successful comparison tables.
[`gateway/bench/README.md`](gateway/bench/README.md) documents shorter exploratory runs.

## Status and limits

This is an experiment, not a supported product. Interfaces and configuration
can change without notice before 1.0.

- The gateway runs on Linux only (epoll, `SO_REUSEPORT`), on x86-64 and arm64.
  Docker Desktop on macOS and Windows runs it inside a Linux VM.
- It speaks HTTP/1.1 to clients and listens on IPv4. It does not terminate TLS,
  so put it behind a TLS-terminating proxy or load balancer. It verifies the
  certificates of upstream providers.
- It covers chat and messages. Embeddings, images, audio, the OpenAI Responses
  API and batch APIs are not implemented.
- There is no response caching, no content guardrails and no per-key rate
  limiting.
- For OpenAI streaming, token usage is recorded only when the client asks for
  it (`"stream_options": {"include_usage": true}`). The gateway does not edit
  request bodies to add it.
- Usage capture is best-effort and off the request path. The gateway's bounded
  publication lanes can drop records when requests arrive faster than the control
  plane ingests them, so a load test may record only part of its requests.
  Nothing on the request path waits for it.
- Requests over the per-provider isolation cap (128 active upstream transfers
  per shard, `KOSMOY_GATEWAY_ISOLATION_ACTIVE_CAP`) wait in the shard's pending
  list. Full queues apply backpressure and can eventually return HTTP 503;
  see the [admission limits](gateway/docs/reference/limits.md). Queueing latency
  depends on the workload and available capacity.
- Gateway API keys do not expire. Revoke a key by removing it from its virtual
  gateway.
- The console keeps session tokens in browser storage. Run it on a network you
  trust.
- The compose stack is for local experiments. [SECURITY.md](SECURITY.md)
  describes its assumptions and the unsupported security policy.

## Architecture

```text
Browser ──▶ Console (Next.js) ──▶ Control plane (FastAPI) ──▶ PostgreSQL
                                          │
                                          │ complete configuration snapshot,
                                          │ polled every second
                                          ▼
Your apps ──▶ Gateway (Zig) ──▶ OpenAI · Anthropic · Azure OpenAI · compatible APIs · MCP servers
                  │
                  └──▶ usage batches ──▶ Control plane ──▶ PostgreSQL
```

The gateway starts fail-closed: it loads one complete configuration, validates
it, compiles it, and only then opens its port. It never connects to PostgreSQL
and exposes no administrative API. In standalone mode the configuration comes
from a file and the control plane is not involved.

| Path | Component | Stack |
|---|---|---|
| [`gateway/`](gateway/) | Data plane: serving, routing, streaming, upstream transport, usage capture | Zig 0.16, libcurl |
| [`control-plane/`](control-plane/) | Users, roles, providers, models, pricing, virtual gateways, API keys, usage, configuration snapshots | Python 3.12, FastAPI, SQLAlchemy, Alembic |
| [`console/`](console/) | Web UI, generated from the control plane's OpenAPI document | Next.js, React, TanStack Query |
| [`mock-provider/`](mock-provider/) | Benchmark upstream: deterministic OpenAI chat completions with configurable delays, bench profile only | Go 1.27 |
| [`scripts/`](scripts/) | Stack helpers, API key issuing, benchmark | bash, Python |

## Configuration

`make env` (run by `make up`) creates `.env` for the compose stack:

| Variable | Purpose |
|---|---|
| `KOSMOY_JWT_SECRET` | Signs console sessions; only the control plane receives it (32+ bytes) |
| `KOSMOY_GATEWAY_KEY_SECRET` | Signs gateway API keys; the control plane signs and the gateway verifies with it. Must differ from `KOSMOY_JWT_SECRET`; rotating it invalidates every API key (32+ bytes). `make env` adds it to an existing `.env` |
| `KOSMOY_ENCRYPTION_KEY` | Encrypts provider credentials at rest (32+ bytes) |
| `KOSMOY_RUNTIME_SYNC_TOKEN` | Authenticates the gateway to the control plane's internal endpoints |
| `KOSMOY_ADMIN_PASSWORD` | Initial `administrator` password, applied only when the account is created |
| `BIND_ADDRESS` | Interface for the published ports, default `127.0.0.1` |
| `CONSOLE_PORT`, `GATEWAY_PORT`, `CONTROL_PLANE_PORT` | Published ports |
| `MOCK_PROVIDER_PORT` | Published port of the mock provider while `make bench-mock` runs, default `18080` |
| `KOSMOY_BENCH_*` | Upstream choice, provider, mock delays and load shape for `make bench` and `make bench-mock`; see `.env.example` |

Gateway tuning (shard and worker counts, buffer bounds, timeouts) is documented
in [`gateway/.env.example`](gateway/.env.example), control-plane settings in
[`config.py`](control-plane/src/kosmoy_control_plane/config.py).

## Development

```sh
make dev     # PostgreSQL on :5432 and a hot-reloading control plane
make help    # every other command
```

Each component has its own README, toolchain and tests.
[CONTRIBUTING.md](CONTRIBUTING.md) lists the checks CI runs. Questions and ideas
go to [Discussions](https://github.com/KosmoyAI/kosmoy-zig-ai-gateway/discussions),
bugs to [Issues](https://github.com/KosmoyAI/kosmoy-zig-ai-gateway/issues).
These community channels carry no response commitment. The unsupported security
policy is described in [SECURITY.md](SECURITY.md).

## How this is built

Kosmoy is an AI-first company. We help our clients put AI to work, and we build
our own software with it. This project was developed with extensive use of
coding agents (Claude Code, Codex and open-source models) for implementation,
code review and tests, including the pull requests that prepared this release.

Our engineers decide the architecture, direct the agents and review every
change before it merges. We do not label which lines came from a model and
which from a person: every line meets the same bar, review plus the checks in
CI. The rules the agents follow in this repository are in
[AGENTS.md](AGENTS.md). The tests, wire fixtures and benchmark are in the
repository, so you can judge the result yourself.

## Why Kosmoy built this

[Kosmoy](https://www.kosmoy.com/?utm_source=github&utm_medium=readme&utm_campaign=zig-ai-gateway)
builds a platform that helps large organisations keep track of, and control,
the AI systems and agents they run: inventory and ownership, risk and policy,
monitoring, cost, and the gateways their traffic passes through.

This repository is not that platform and not an open-source edition of it. It
is an engineering experiment on one piece of it, the gateway's data path, which
we decided to publish in full.

## Credits

Lorenzo Di Giovanni is the main developer of the Kosmoy Zig AI Gateway. He
built the gateway, the control plane and the console.

## License

Apache License 2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE).

The license covers the project code. Dependencies retain their own licenses;
see [distribution notes](docs/distribution.md). It does not grant rights to use
the Kosmoy name or logo beyond describing where the code comes from.

Kosmoy builds an AI governance platform for enterprises; this repository is an engineering experiment on one piece of it.
