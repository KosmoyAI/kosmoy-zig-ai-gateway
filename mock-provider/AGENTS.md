# Agent Guide

`mock-provider/` is the benchmark's upstream: a Go server that answers OpenAI
chat completions with deterministic bodies and configurable delays. Read the
repository-level `../AGENTS.md` first; `README.md` here documents the routes
and knobs.

## Boundary

- Bench only. It runs under the compose `bench` profile, started and removed by
  `scripts/bench.py`, and is never part of the served stack or of a deployment.
- Standard library only, one binary, `FROM scratch` image, no state, no
  logging per request: nothing that could become the bottleneck of a
  measurement or a source of jitter.
- Deterministic bodies. For the request fixture in `gateway/tests/fixtures/`
  the bodies are the pinned response and SSE vectors, checked by hash in the
  tests here. Change the bodies only together with those fixtures and their
  manifest.
- The latency profile lives in the URL (`/delay/{head_ms}/{chunk_ms}`), so one
  container serves every profile; do not add per-container profile state.
- Bounded: request bodies are capped at 1 MiB, completion tokens at
  `MOCK_PROVIDER_MAX_CHUNKS`, and every delay stops when the client leaves.

## Validation

Docker builds and tests it; no Go toolchain is needed on the host:

```sh
docker compose --profile bench build mock-provider
```

With Go 1.27 installed (`nix shell nixpkgs#go` on a Nix host):

```sh
cd mock-provider
gofmt -l .            # prints nothing
go vet ./...
go test -race ./...
```

Keep `README.md`, `gateway/bench/README.md` and `.env.example` current when a
route, a knob or a default changes.
