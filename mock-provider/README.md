# Mock provider

The benchmark upstream of the Kosmoy Zig AI Gateway: an OpenAI-compatible chat
completions server in Go with deterministic bodies and configurable delays,
built as a compose service of the `bench` profile. `make bench-mock` at the
repository root starts it, seeds it as the bench provider and loads the gateway
against it; `make bench-mock-vs-all` adds LiteLLM and Bifrost on the same
upstream. It is never part of the served stack.

## Routes

| Route | Answer |
|---|---|
| `GET /healthz` | `{"status":"ok"}` |
| `POST /v1/chat/completions` | a chat completion; `"stream": true` selects server-sent events |
| `POST /delay/{head_ms}/v1/chat/completions` | the same, after `head_ms` before the first byte |
| `POST /delay/{head_ms}/{chunk_ms}/v1/chat/completions` | the same, plus `chunk_ms` between streamed events |

Anything else is a `404` in the OpenAI error shape; a wrong method is `405`,
invalid JSON `400`, a body over 1 MiB `413`.

The delay prefix makes the latency profile part of the provider base URL, so
one container serves every profile and nothing restarts between runs: the
bench seeds `http://mock-provider:18080/delay/300/20/v1`, and the gateway,
LiteLLM and Bifrost all append `/chat/completions` to it.

### Bodies

Only `model`, `messages[].content`, `stream`, `max_tokens` and
`max_completion_tokens` are read; every other field is ignored. The newer
`max_completion_tokens` takes precedence when present, including when a proxy
normalizes the older field. The response echoes `model`, returns the token limit in words
of a fixed pool (clamped to `1..MOCK_PROVIDER_MAX_CHUNKS`,
`MOCK_PROVIDER_DEFAULT_CHUNKS` when absent) and reports usage: `prompt_tokens`
is a quarter of each message's length, at least one per message, and
`completion_tokens` the word count. `created` and the ids are fixed, so the
bodies are byte-deterministic: for
`gateway/tests/fixtures/chat_completions_request.json` they are the pinned
`chat_completions_response.json` and `chat_completions_sse_body.json`, which
the tests here check by hash.

A stream is a sequence of `data: <json>` events, each followed by a blank line
and flushed on its own: a role delta, one word per content delta, a final chunk
with `finish_reason` and the `usage` object, then `data: [DONE]`. The usage
rides on the last chunk because the gateway records the last usage object it
sees.

## Configuration

`MOCK_PROVIDER_*` environment values; flags of the same names override them
(`mock-provider -help`).

| Variable | Default | Meaning |
|---|---|---|
| `MOCK_PROVIDER_LISTEN` | `:18080` | bind address |
| `MOCK_PROVIDER_HEAD_DELAY_MS` | `0` | milliseconds before the first response byte, unless the URL says otherwise |
| `MOCK_PROVIDER_CHUNK_DELAY_MS` | `0` | milliseconds between streamed events, unless the URL says otherwise |
| `MOCK_PROVIDER_JITTER_MS` | `0` | uniform +/- jitter on both delays; 0 keeps runs reproducible |
| `MOCK_PROVIDER_DEFAULT_CHUNKS` | `20` | completion tokens when the request has no `max_tokens` |
| `MOCK_PROVIDER_MAX_CHUNKS` | `4096` | upper bound on completion tokens |
| `MOCK_PROVIDER_API_KEY` | unset | when set, every request must present it as `Authorization: Bearer` or `x-api-key`, else `401` |

`mock-provider -healthcheck` probes `GET /healthz` on the listen port and
exits 0 when it answers; the compose health check uses it because the image
has no shell or curl.

The server keeps idle connections for 300 s (the gateway's libcurl reuses one
for up to 118 s), sets no write timeout (a stream runs as long as its delays
say), serves plain HTTP/1.1 only and logs nothing per request. A client that
leaves mid-stream stops its goroutine at the next delay.

## Run it

Through compose (the image builds with the repository root as context; the build runs
`gofmt`, `go vet` and the tests first):

```sh
docker compose --profile bench up -d --wait mock-provider
curl -s http://127.0.0.1:18080/v1/chat/completions -H 'content-type: application/json' \
  -d '{"model":"mock-chat","messages":[{"role":"user","content":"Reply with OK."}],"max_tokens":3}'
curl -sN http://127.0.0.1:18080/delay/200/20/v1/chat/completions -H 'content-type: application/json' \
  -d '{"model":"mock-chat","messages":[{"role":"user","content":"Reply with OK."}],"max_tokens":3,"stream":true}'
docker compose --profile bench rm --stop --force mock-provider
```

Natively, with Go 1.27 (`nix shell nixpkgs#go` works on a Nix host):

```sh
go run . -head-delay-ms 300 -chunk-delay-ms 20
```

## Checks

```sh
docker compose --profile bench build mock-provider   # gofmt, go vet, go test, then the image
```

With Go installed, in this directory: `gofmt -l .` (prints nothing),
`go vet ./...`, `go test -race ./...`. CI runs those on every pull request that
touches `mock-provider/`.
