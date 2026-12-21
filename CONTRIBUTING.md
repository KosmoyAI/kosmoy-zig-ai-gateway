# Contributing

Thanks for taking the time. This file covers the repository as a whole; each
component has its own notes in its directory.

## Before you start

- **Bugs:** open an [issue](https://github.com/KosmoyAI/kosmoy-zig-ai-gateway/issues/new/choose)
  with a reproduction.
- **Questions, ideas, benchmark results:** start a
  [discussion](https://github.com/KosmoyAI/kosmoy-zig-ai-gateway/discussions).
- **Security support:** none is provided; read [SECURITY.md](SECURITY.md).
- **Larger changes** (a new provider, a new API surface, a change to the
  runtime snapshot or usage contract, anything on the gateway's hot path): open
  an issue or discussion first so we can agree on the approach before you write
  the code.

## Reproduce a measurement

Start with [the local mock](README.md#quick-start). For a specific question,
[change the request body by one byte](docs/one-byte.md) and report whether
the difference survives reversing the test order. Include failed runs.
For the published workloads, use the [comparison guide](docs/benchmark.md).
Share only sanitized results from synthetic traffic.

## Set up

```sh
make up      # full stack built from this checkout
make dev     # PostgreSQL on :5432 plus a hot-reloading control plane
```

Native toolchains per component:

| Component | Toolchain | Dev shell |
|---|---|---|
| `gateway/` | Zig 0.16.0, libcurl headers, pkg-config | `cd gateway && direnv allow` (Nix + devenv) or `nix develop ./gateway` |
| `control-plane/` | Python 3.12, [uv](https://docs.astral.sh/uv/) | `uv sync --frozen` |
| `console/` | Node.js 22 | `npm ci` |
| `mock-provider/` | Go 1.27 (Docker builds it; `nix shell nixpkgs#go` for native work) | none, standard library only |

To work on the gateway without the rest of the stack, run it from a snapshot
file: see [`gateway/examples/standalone/`](gateway/examples/standalone/README.md).

## Before opening a pull request

Run the checks of every component you touched. They are the checks CI runs.

```sh
# gateway
(cd gateway && zig fmt --check src tests build.zig && zig build test -Doptimize=ReleaseFast)

# control plane (PostgreSQL on 127.0.0.1:5432 with trust auth: `make dev`)
(cd control-plane && uv run ruff check . && uv run ruff format --check . && uv run mypy src tests && uv run pytest -q)

# console
(cd console && npm run check:generated && npm run check:registry && npm run test:registry && npm run test:pricing && npm run test:session && npm run test:proxy && npm run lint && npm run typecheck && npm run build)

# mock provider (the image build runs gofmt, go vet and go test; natively: gofmt -l . && go vet ./... && go test -race ./...)
docker compose --profile bench build mock-provider

# stack files
make check
```

## Sign your commits (DCO)

We use the [Developer Certificate of Origin](https://developercertificate.org/)
instead of a contributor license agreement. By adding a `Signed-off-by` line to
a commit you certify that you wrote the change, or otherwise have the right to
submit it under the project's license (Apache-2.0).

```sh
git commit -s -m "gateway: explain what changed"
```

Every commit in a pull request needs the line, with your real name and an email
address you can be reached at. `git rebase --signoff main` adds it to commits
you already made.

## AI-assisted contributions

Welcome. This project is built with coding agents (see the README), and
contributions made with them follow the same rules as any other: you understand
what you submit and can explain it in review, it passes the checks, and your
DCO sign-off covers it. Point your agent at [AGENTS.md](AGENTS.md) and the
`AGENTS.md` of the component you change; they hold the repository's rules.

## Cross-component contracts

- **OpenAPI.** The control plane's exported document is canonical and the
  console commits an exact snapshot plus generated code. After changing the
  control-plane API, run `make openapi` and commit the control-plane change, the
  snapshot and the regenerated console code in the same pull request. CI
  re-exports the document and fails when the committed snapshot differs.
- **Runtime snapshot and usage wire.** The gateway consumes the snapshot the
  control plane publishes (or a snapshot file in standalone mode) and posts
  usage batches back. Change both sides in one pull request and update
  `gateway/docs/reference/limits.md` for every new bound.
- **Wire fixtures.** `gateway/tests/fixtures/` holds the canonical provider wire
  vectors; update them and their `manifest.json` together.

## Engineering expectations

- Preserve shard-only ownership of downstream sockets in the gateway.
- Keep PostgreSQL and durable configuration outside the gateway process.
- Keep every queue and buffer bounded; document new bounds.
- Add focused tests for protocol, ownership, streaming and cancellation changes.
- Benchmark hot-path changes with `make bench-mock` (a `ReleaseFast` image
  against the mock upstream, see `gateway/bench/README.md`) and put
  before/after numbers in the pull request; `make bench` measures against a
  real provider.
- Never commit credentials, `.env` files or generated build state.

## Pull requests

Keep pull requests small enough to review. Do not mix mechanical moves or
renames with behavior changes unless the change requires it. Explain what
changed and why, and link the architecture page or decision record you updated.

## Documentation

Documentation describes the current state only; history lives in Git. Update
the owning page when behavior or a module boundary changes. Add an architecture
decision record under `gateway/docs/decisions/` when the reason for a choice is
not apparent from the code, especially for ownership, concurrency,
backpressure, protocol, persistence or measured performance trade-offs. Do not
rewrite old decisions; supersede them with a new record.

## Code of conduct

Participation in this project is governed by the
[Code of Conduct](CODE_OF_CONDUCT.md).
