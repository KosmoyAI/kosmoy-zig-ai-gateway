# Runtime State

Runtime state is the immutable serving representation of provider accounts,
model routes, MCP servers, virtual gateways and gateway credentials. It arrives
as a complete versioned snapshot; the Zig gateway has no database loader.

## Snapshot Sources

`runtime_remote.Source` selects where the snapshot comes from:

- **Remote** (default): the control plane's authenticated
  `GET /internal/v1/runtime-snapshot`, configured with
  `KOSMOY_GATEWAY_RUNTIME_SNAPSHOT_URL` and `KOSMOY_GATEWAY_RUNTIME_SYNC_TOKEN`.
- **File** (standalone mode): a local JSON document in the same schema,
  configured with `KOSMOY_GATEWAY_RUNTIME_SNAPSHOT_FILE`. Setting both a file
  and a URL is a configuration error. `examples/standalone/` shows a complete
  file and `scripts/gateway-key.py` at the repository root issues API keys for
  it.

Both sources feed the same parsing, validation, compilation and publication
code; only the bytes' origin differs.

## Startup

`runtime_remote.loadWhenAvailable` retries connection failures of the remote
source with exponential backoff capped at 30 seconds before the public server
starts. HTTP rejection, invalid authentication, malformed snapshots and every
failure of the file source (missing, unreadable, invalid) remain fail-closed
rather than being retried. The response or file is limited to 256 MiB and
parsed with unknown fields rejected. Snapshot schema version and positive revision are mandatory.
Cardinality, identifiers, URLs, credentials and all references are validated
while constructing the candidate.

Runtime snapshot schema v3 is the only accepted schema. Model remotes carry an
explicit API surface, usage dialect, and versioned pricing calculator identity. Models compile up to 16
remotes sorted deterministically by `(position, id)`; positions use the
backend's inclusive `0..32767` bound. Each model has a priority, quota-fallback,
or latency evaluator. Every remote in one model must use the same upstream
protocol family.

Providers are compiled with `provider.buildAccount`, models and MCP servers with
`CatalogBuilder`, and gateways against the resulting exact `RuntimeHandle`.
Nothing is published until all objects exist. Startup failure is fail-closed;
there is no database or fixture fallback.

## Live Synchronization

`runtime_remote.Synchronizer` owns one non-serving thread. Once per second it
fetches the complete snapshot from `GET /internal/v1/runtime-snapshot` and
performs the same strict validation as startup; a snapshot whose revision is not
newer than the installed one is discarded without being compiled. Every attempt,
successful or failed, is followed by the one-second interval, so an unreachable
control plane or an invalid snapshot is retried once per second rather than in a
tight loop. The thread logs when a failure starts or changes and when it
recovers.

The backend's runtime-event long-poll (`KOSMOY_GATEWAY_RUNTIME_EVENTS_URL`) is
still required configuration but the synchronizer does not call it.

With the file source the synchronizer checks the file's inode, size,
modification time and change time once per second and re-reads it when one changes, so an
atomic replace (write then rename) or an in-place edit is picked up within a
second. The same revision rule applies: a changed file whose revision is not
newer is logged and ignored. Failed reads, parsing and staging are retried once
per second, including transient allocation failure, without requiring another
file edit. This costs a bounded read/parse per retry on the synchronization thread.
The installed generation stays active throughout. Use atomic replacement and
increase the revision; revocation requires successful synchronization.

The candidate catalog is staged with `RuntimeManager.stage`. Gateway candidates
retain that staged generation. `runtime_state.sync.publishAndInstall` prepares
the complete replacement auth snapshot, atomically replaces the registry, then
publishes the catalog generation. A malformed snapshot, missing reference,
allocation failure, HTTP failure or stale revision leaves active state intact.

## Serving Invariants

- Serving shards perform no control-plane or database I/O.
- Published catalogs and gateways are immutable.
- Every borrowed provider/model/MCP slice is protected by an exact generation
  reference.
- Old generations are destroyed only after their gateway/request/telemetry
  references drain; provider secrets are released with the generation.
- A process-wide status registry keys remotes by id and exact provider/upstream
  configuration. Unchanged entries survive catalog reload; changed entries
  reset. Catalog-held refcounts keep replaced entries alive for stale
  completions, while the registry retains at most 65,536 identities for the
  process lifetime. This fixed cache avoids unbounded churn at the tradeoff that
  exhausting it requires a process restart.
- A gateway credential JWT grants nothing unless its subject is present in the
  active gateway snapshot.
- Runtime revisions increase in PostgreSQL before the outbox event is delivered.
  PostgreSQL NOTIFY is notification transport, not the source of configuration
  truth.

## Bounds

- snapshot response: 256 MiB
- providers, models, MCP servers and gateways: 4,096 each
- remotes per model: 16; model remotes retained by the process: 65,536
- remote position: 0..32,767 inclusive
- models and MCP servers per gateway: 4,096 each
- credentials per gateway: 256
- IDs: 64 bytes
- names: 256 bytes; model names: 1,024 bytes
- MCP URLs: 4,096 bytes; MCP header: 1,024 bytes

See `docs/reference/limits.md` for request-path bounds.
