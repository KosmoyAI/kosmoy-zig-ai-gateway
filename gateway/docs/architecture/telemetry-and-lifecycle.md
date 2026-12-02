# Telemetry And Lifecycle

Request telemetry is best-effort and write-behind. It cannot block or alter a
request outcome. Durable `usage_events`, pricing and aggregation belong to the
Python backend.

## Capture And Staging

`RequestMetrics` follows the request ownership chain and records identity,
attribution, statuses, bytes, token usage and monotonic stage stamps. Shards and
preparation workers submit completed records to startup-preallocated SPSC lanes.
Aggregate capacity remains 65,536 records and 64 MiB. Admission is `tryPush`;
overflow destroys the metric and increments a counter.

## Usage Publisher

`telemetry_http.Flusher` owns one background thread. It drains fairly across
lanes in batches of at most 512, converts stamps to optional microsecond
durations, assigns a deterministic UUID from process identity plus request
sequence, and sends one JSON batch to `POST /internal/v1/usage-events`.

The publisher authenticates with the runtime-sync token. Bodies contain no
request/response content or provider credentials. A batch is sent at most five
times in total; the waits between attempts are 250, 500, 1,000 and 2,000 ms.
Only 202 is success. A 4xx other than 408 or 429 means the control plane
refused that exact batch, so it is dropped at once and counted
(`batches_rejected`, `records_rejected`) instead of being resent; transport
failures and every other status are retried. Retry exhaustion drops the batch
and counts the loss. Shutdown performs one final bounded send.

FastAPI validates usage wire v2 and persists each batch transactionally before
returning 202, and rejects the whole batch when one event is invalid. The
publisher therefore never emits an event the schema refuses: captured usage
that is not valid JSON (the routing scanner does not validate provider
values) is sent as `overflow` without `raw_usage`, upstream and downstream
statuses outside 100..599 are omitted, negative or non-finite provider-reported
totals and costs are omitted, and a token counter that is negative, fractional
or above the signed 64-bit range, in a buffered body or in any event of a
stream, turns the usage into `overflow`. Event UUID
uniqueness makes retries idempotent. The gateway may retain only the parsed
provider usage subtree. The exact compact UTF-8 JSON value transmitted as
`raw_usage` is capped at 16 KiB; overflow is reported without changing the
request outcome. An observed provider `usage: null` is
tracked distinctly while producing wire status `absent`. Anthropic stream
usage is merged into one valid object with unique keys and latest cumulative
values. OpenRouter's reported `usage.cost` follows its documented USD convention.

## Streaming Usage

A streamed response is metered only when the provider puts usage into the
stream. Anthropic Messages streams always do (`message_start` and
`message_delta`). OpenAI Chat Completions streams, including those of
OpenAI-compatible providers, add a final usage chunk only when the request
carries `"stream_options": {"include_usage": true}`. The gateway forwards
request bodies unchanged apart from the model alias and never injects that
option, so an OpenAI-family streaming request without it is recorded with
usage `absent` and no token counts, and it is not priced. Clients that need
metered streaming must send the option themselves.

## Shutdown

The process blocks termination signals before creating threads. Shutdown joins
serving shards and preparation workers, then stops the runtime synchronizer and
usage publisher before releasing the runtime registry/catalog and global
libcurl state. Metrics records retain their exact runtime generation until they
are sent or dropped, so a publisher never dereferences retired catalog memory.

## Failure Rules

- Control-plane or network failure never fails a serving request.
- Runtime synchronization failure keeps the last valid runtime generation.
- Initial snapshot failure prevents the public listener from starting.
- Usage queue/batch bounds never grow under outage.
- Logs contain error classes and counters, not configuration, tokens or request
  content.
