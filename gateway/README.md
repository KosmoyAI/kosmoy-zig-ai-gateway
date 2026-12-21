# Gateway

The data plane of the Kosmoy Zig AI Gateway: a Linux-only AI gateway written in
Zig 0.16 on top of libcurl. It serves OpenAI Chat Completions
(`POST /chat/completions`), Anthropic Messages (`POST /v1/messages`) and MCP
Streamable HTTP (`/mcp`, `/mcp/{server}`), and routes the public model names
you define to the provider accounts you configure.

Routing and authentication settings are compiled into an immutable
in-memory catalog before the first request arrives, and each request is
handled by one execution shard that owns both the client socket and its own
non-blocking libcurl transport. The serving path does no database or
control-plane I/O and parses no configuration.

## Design in brief

- **Fused execution shards.** One thread owns the downstream socket, its epoll
  loop and a shard-local libcurl multi handle. Requests with bodies up to 8 KiB
  never cross a thread boundary; larger bodies are parsed on bounded
  preparation workers.
- **Immutable, precompiled runtime state.** Provider URLs, authentication
  headers and model routes are compiled at startup and on each configuration
  change, then published atomically. Requests in flight keep the generation
  they started with.
- **Bounded resources.** Every queue, buffer, payload and stream the gateway
  owns has a numeric ceiling, enforced by backpressure and admission control.
- **Streaming backpressure.** The provider is paused against a 64 KiB credit
  window until bytes have actually been written to the client.
- **Write-behind usage telemetry.** Per-request usage is staged in bounded
  lanes and published by a separate thread; a dropped record never changes a
  request's outcome.
- **External configuration.** The gateway consumes complete, versioned runtime
  snapshots, from the control plane or from a local file, and exposes no
  administrative API.

## Status

Experimental. Linux only, IPv4 and HTTP/1.1 downstream, no downstream TLS
(run it behind a TLS terminator), HTTP/2 not enabled upstream. The
[architecture documentation](docs/architecture/system-overview.md) describes
the current design and its known limits.

## Run it

**Without a provider key.** Start with the [local mock](../README.md#quick-start)
or [measure the 8 KiB preparation boundary](../docs/one-byte.md).

**Alone, from a snapshot file.** No control plane needed:
[`examples/standalone/`](examples/standalone/README.md) has a complete file, a
key-issuing script and a `docker run` command.

**With the full stack.** From the repository root:

```sh
make up      # PostgreSQL, control plane, gateway, console
```

The gateway listens on `127.0.0.1:8080`, the control plane on `127.0.0.1:8081`
and the console on `127.0.0.1:3000`.

**Natively, against a local control plane.** Start `make dev` at the repository
root (PostgreSQL plus a hot-reloading control plane on `127.0.0.1:8081`), then:

```sh
cp .env.example .env     # set the secrets to the values in the root .env
make run                 # or: zig build run
```

`KOSMOY_GATEWAY_JWT_SECRET` must equal the control plane's
`KOSMOY_CONTROL_PLANE_GATEWAY_KEY_SECRET` (`KOSMOY_GATEWAY_KEY_SECRET` in the root
`.env`), never its session secret, and `KOSMOY_GATEWAY_RUNTIME_SYNC_TOKEN` must
equal its `KOSMOY_CONTROL_PLANE_RUNTIME_SYNC_TOKEN`.

## Requirements

- Linux (epoll, `SO_REUSEPORT`)
- Zig 0.16.0 (see `AGENTS.md` for the build and test commands)
- libcurl headers and library

## Documentation

- **[Architecture](docs/architecture/system-overview.md):** how the data plane,
  request preparation, upstream transport, runtime synchronization and telemetry
  work, and why.
- **[Reference](docs/reference/limits.md):** limits and budgets, and failure
  behavior ([failures](docs/reference/failures.md)).
- **[Decisions](docs/decisions/index.md):** the architecture decision records
  behind the current design.
- **[Benchmarks](bench/README.md):** how to measure the gateway and what the
  numbers do and do not show.
- **[Contributing](CONTRIBUTING.md)** and **[Security](SECURITY.md)**.
