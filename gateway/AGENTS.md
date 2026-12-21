# Agent Guide

`gateway/` is the high-performance, Linux-first AI gateway written in Zig.
Prefer the smallest correct change, keep resource use bounded, and do not trade
correctness for unmeasured performance. The repository-level `../AGENTS.md`
describes the component boundaries and the local stack.

## Route first

Start from [`docs/task-routing.md`](docs/task-routing.md): it maps a task to
its subsystem and the `docs/architecture/` module to read. Read that module,
then the code. Load additional modules only when the task crosses their
boundary.

## Operating rules

- The Zig process never connects to PostgreSQL or parses durable
  configuration; serving shards use only published immutable runtime state.
- One thread owns both ends of a request: downstream socket, connection state,
  epoll, and the shard-local libcurl multi handle. Cross-thread work carries
  owned bytes and identifiers, never socket state or pointers.
- Preserve bounded queues, protocol validation, backpressure, cancellation,
  stale-event checks, and cleanup paths.
- Never commit or expose real credentials in source, SQL, logs, errors, tests
  or benchmark fixtures.

## Documentation

`docs/` is current-state only: how the system works now. Keep `docs/reference/limits.md`
current for every count/byte/timeout bound and `docs/reference/failures.md` for
failure behavior. Update the owning `docs/architecture/` module when behavior,
ownership or lifecycle changes. History lives in Git — do not record it in docs.

## Cross-component contracts

- The control plane in `../control-plane` owns durable administration and its
  public OpenAPI document. This component owns no administrative HTTP schema.
- The gateway's cross-process contracts are the authenticated runtime snapshot
  and event responses it consumes and the usage-event batches it publishes.
  Change wire shapes or bounds together with `../control-plane`, in the same
  pull request.
- Canonical provider wire vectors under `tests/fixtures/` are pinned by their
  `manifest.json`; update the vectors and the manifest together.

## Build and test

```sh
zig fmt --check src tests build.zig   # formatting gate
zig build test -Doptimize=ReleaseFast # full test suite
```

Tests that must wait out tens of seconds of wall-clock time (today one: the
provider-silence test proving that only the absolute deadline bounds a silent
provider, about 40 s) are skipped unless `-Dslow-tests` is passed. CI always
passes it; pass it locally when you change upstream timeouts or the transfer
configuration:

```sh
zig build test -Doptimize=ReleaseFast -Dslow-tests
```

Run them inside the Nix dev shell (`direnv allow` or `nix develop`) or with Zig
0.16.0 and the libcurl headers installed, as CI does.

Benchmark hot-path changes with `make bench-mock` at the repository root per
[`bench/README.md`](bench/README.md); the compose image is a `ReleaseFast`
build and the upstream is the repository's Go mock provider, so no provider
values are needed.
