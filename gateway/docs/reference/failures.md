# Failure Reference

This matrix covers the current Zig serving process. It has no administrative
listener, PostgreSQL connection or database fallback. Durable state and usage
processing are external dependencies reached only through internal HTTP
contracts.

## Startup and runtime synchronization

| Trigger | Behavior |
|---|---|
| Initial snapshot dependency, authentication, parsing, bound, reference, or compilation failure | Gateway startup fails closed; no serving socket is exposed |
| Soft `RLIMIT_NOFILE` below the hard limit | Raised to the hard limit; a warning is printed when it stays below shards × max clients per shard |
| Later snapshot fetch failure | Existing immutable generation remains active; synchronizer retries after the one-second interval and logs the failure once until it changes or recovers |
| Malformed snapshot or revision regression | Complete snapshot is re-fetched and validated next poll |
| Candidate snapshot exceeds a bound or contains an unknown reference/configuration | Candidate is discarded atomically; current catalog/auth snapshots remain active |
| Runtime event stream history is trimmed | Periodic/event-gap complete fetch converges from authoritative FastAPI/PostgreSQL state |
| Snapshot file missing or unreadable at startup (standalone mode) | Startup fails closed; there is no retry |
| Snapshot file replaced with a non-newer revision | Logged and ignored; the installed generation remains active |
| Snapshot file read, parse or application failure | Logged; the installed generation remains active; retry every interval, including transient allocation failure, without requiring a file edit |

## Authentication and routing

| Trigger | Client-visible behavior |
|---|---|
| Missing, malformed, incorrectly signed, revoked, or unknown gateway credential | `401 Unauthorized` with `www-authenticate: Bearer`, without provider contact |
| Repeated `Authorization` header, or repeated `x-api-key` on `POST /v1/messages` | `401 Unauthorized`; `x-api-key` is ignored when `Authorization` is present and on every other route |
| Requested model is absent from the authenticated gateway | `404` route-specific error |
| Broken top-level JSON structure | `400` route-specific error |
| Missing, repeated, non-string or oversized `model`, or invalid `stream` | `400` route-specific error |
| Model served by the other protocol's endpoint (an Anthropic model on `/chat/completions` or the reverse) | `400` route-specific error |
| Alias rewrite would grow the body past 16 MiB | `400` route-specific error |
| Duplicated, oversized or invalid forwarded client header (MCP or Anthropic passthrough) | `400` route-specific error before the body is prepared |
| All model remotes currently unusable | Evaluator uses its deterministic fallback; the request is attempted once |
| Unknown path or method | `404 Not Found` |
| `GET /debug/memory` without allocation tracking | The same `404 Not Found` as an unknown path |
| `HEAD` request | The response head of the matching local `GET` route, otherwise the `404` head; never a body, never forwarded |
| HTTP/1.0 on a forwarded route | `505`; connection closes |

Secrets and authorization values are never included in errors or telemetry.

## Gateway error bodies

Gateway-generated errors use the envelope of the route's own protocol so
client SDKs can parse them: `/chat/completions` answers
`{"error":{"message":...,"type":...,"param":null,"code":...}}`,
`/v1/messages` answers `{"type":"error","error":{"type":...,"message":...}}`,
and the MCP routes answer a JSON-RPC 2.0 error object with `"id":null`.
Provider responses, including provider error statuses and bodies, are
forwarded unchanged and never rewritten into these envelopes.

| Status | Cause | Message | OpenAI `type` / `code` | Anthropic `type` |
|---|---|---|---|---|
| `400` | Broken top-level JSON | `request body must be a JSON object` | `invalid_request_error` / `invalid_json` | `invalid_request_error` |
| `400` | Invalid `model` or `stream` field | `request needs one string model field of at most 1024 bytes and an optional boolean stream field` | `invalid_request_error` / `invalid_request` | `invalid_request_error` |
| `400` | Alias rewrite past the body bound | `request body exceeds 16 MiB after the model alias is applied` | `invalid_request_error` / `request_too_large` | `invalid_request_error` |
| `400` | Model on the other protocol's endpoint | `model is not served on /chat/completions` or `model is not served on /v1/messages` | `invalid_request_error` / `model_not_supported` | `invalid_request_error` |
| `400` | Invalid forwarded client header | `invalid request header` (OpenAI) or `invalid anthropic-version or anthropic-beta header` (Anthropic) | `invalid_request_error` / `invalid_header` | `invalid_request_error` |
| `401` | Missing or invalid gateway credential | `missing or invalid gateway credential` | `invalid_request_error` / `invalid_api_key` | `authentication_error` |
| `404` | Unknown model | `model not found` | `invalid_request_error` / `model_not_found` | `not_found_error` |
| `502` | Provider transfer failed before the head | `upstream request failed` | `server_error` / `upstream_error` | `api_error` |
| `503` | Bounded admission is full | `gateway is overloaded, retry later` | `server_error` / `overloaded` | `overloaded_error` |
| `504` | Provider deadline or low-speed timeout before the head | `upstream request timed out` | `server_error` / `upstream_timeout` | `api_error` |
| `505` | HTTP/1.0 on a forwarded route | `HTTP/1.1 is required` | `invalid_request_error` / `http_version_not_supported` | `invalid_request_error` |

MCP uses JSON-RPC code `-32600` (`invalid request`) for every 400, `-32001`
(`unauthorized`) for 401, `-32002` (`mcp server not found`) for 404, `-32603`
for 502, 504 and 505, and `-32000` for 503, with the same messages as above
where one applies.

## Admission and resource pressure

| Trigger | Behavior |
|---|---|
| Preparation or pending-admission count/byte bound | Route-specific `503` before an upstream head |
| Per-target isolation capacity unavailable | Request waits in the bounded pending list; overflow follows the `503` path |
| Per-connection/per-shard output bound | Connection is closed or the largest shard holder is evicted according to the owning-shard policy |
| Per-shard read-capacity bound or malformed/oversized HTTP framing | Silent close before unsafe bytes are admitted |
| `accept` fails with `EMFILE`/`ENFILE` (descriptor limits) or `ENOBUFS`/`ENOMEM` | The shard stops accepting until its next one-second maintenance tick; pending clients wait in the listen backlog and existing connections keep being served |
| Epoll registration of an accepted client fails | That client is closed; the shard keeps accepting |
| Buffered provider response exceeds 32 MiB or shard buffered meter | Only that transfer fails |

Queue publication never transfers socket ownership. Cancellation and teardown
release every owned request body, response buffer, runtime handle and telemetry
record exactly once.

## Provider transfer

| Trigger | Before response head | After response head |
|---|---|---|
| DNS/connect/TLS/provider disconnect/libcurl failure | `502` | Drain queued bytes, omit a final chunk, then close |
| Absolute deadline or connect timeout (a silent provider fails only at the absolute deadline) | `504` | Drain-close |
| Invalid provider status/headers or response bound | `502` | Drain-close |
| Successful provider response | Provider status/body is forwarded | Streaming chunks retain bounded credit until downstream release |

POST requests are never automatically retried by the gateway.
Only a bounded OpenAI-family 429 JSON envelope with
`insufficient_quota` in `error.code` or `error.type` marks the selected remote
out of quota. Error-status responses (HTTP >= 400) are buffered even for
streaming requests, so a definitive 429 is classified for either `stream` value;
generic rate-limit 429s and genuine SSE streams are quota-neutral, and a 2xx
restores quota. A genuine transport failure before the provider's response head
marks a remote unreachable; after the head, a deadline, truncation or receive
error is status-neutral. Every evaluator skips an unreachable or out-of-quota
remote and admits one CAS-reserved recovery probe to it once its cooldown
elapses: 30 seconds after unreachability, and after quota exhaustion quota
fallback's `probe_after_seconds` or 30 seconds for priority and latency.
Gateway-local callback failures are status-neutral. An inconclusive transfer completion
that owns a probe renews its cooldown before releasing it; it does not change
reachability, quota or measured latency. Disposals without a transport completion still release
the reservation immediately.

## Usage transport

Usage records enter bounded off-path lanes. Control-plane outage, validation
failure, or retry exhaustion may drop telemetry but never alters a request
outcome. A batch refused with a 4xx other than 408/429 is dropped without
retries. The publisher contains no request/response content or credentials.
The control plane validates each record on its own and persists the valid
records of a batch in one PostgreSQL transaction before returning 202; an
invalid record is dropped and counted in the response, and its content is not
logged. A batch that is not a list of 1 to 512 objects is rejected as a whole.

## Shutdown

SIGINT/SIGTERM stops admission, wakes blocked owners, joins synchronization,
usage, preparation and shard threads, drains or releases bounded queues, and
destroys the current immutable generation after its exact references reach zero.
