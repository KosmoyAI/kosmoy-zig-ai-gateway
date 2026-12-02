# Contributing

Read `AGENTS.md` and the owning `docs/architecture/` module before changing the
data plane.

## Required Checks

```sh
zig fmt --check src tests build.zig
zig build test -Doptimize=ReleaseFast
```

Run commands inside the Nix/devenv shell (`direnv allow` or `nix develop`) so
the pinned Zig, libcurl headers and library are available. The full stack and
the repository-wide rules live at the repository root (`../CONTRIBUTING.md`).

## Engineering Expectations

- Preserve shard-only ownership of downstream sockets.
- Keep PostgreSQL and durable configuration entirely outside the Zig process;
  request handling uses only prevalidated immutable runtime snapshots.
- Keep every queue and response buffer bounded.
- Add focused tests for protocol, ownership, streaming and cancellation changes.
- Benchmark hot-path changes with `make bench-mock` at the repository root, a
  `ReleaseFast` image against the repository's mock provider; record
  before/after results in the pull request (see `bench/README.md`).
- Do not commit credentials or generated build state.

Commits should be small enough to review and should not mix mechanical file moves
with behavior changes unless the move is required by the implementation.

## Documentation Decisions

Update the owning architecture page when behavior or a module boundary changes.
Add an architecture decision record under `docs/decisions/` when the reason for
a choice is not apparent from code, especially for ownership, concurrency,
backpressure, protocol, persistence or measured performance tradeoffs.

Decision records must describe context, constraints, credible alternatives,
accepted consequences and conditions that would justify reconsideration. Do not
rewrite old decisions to erase history; supersede them with a new record.
