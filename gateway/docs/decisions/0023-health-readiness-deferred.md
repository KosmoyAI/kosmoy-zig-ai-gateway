# Decision 0023 — Generic health/readiness is deferred

The gateway deliberately does **not** expose generic `/health` or `/ready`.
The existing local `GET /status` route is preserved exactly and is not renamed
or broadened into a readiness contract. The route definitions in
`src/api/routes.zig` are the source of truth.

Before a shared endpoint can be specified, the project must decide: liveness
versus readiness; degraded dependency reporting; startup and catalog
convergence; whether runtime synchronization or usage-publication dependencies
participate; provider probes; auth requirements; status codes and cache policy;
and privacy/redaction rules.

Any future implementation must publish immutable state off-shard and let the
handler read that publication only. The Zig process has no PostgreSQL
dependency; a serving handler must not perform backend or provider I/O, acquire
locks, or run blocking probes.
