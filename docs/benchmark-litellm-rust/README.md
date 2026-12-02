# Official LiteLLM Rust: rejected compatibility probe

The official standalone BerriAI Rust gateway at
`dd20bb0ae9bd8f59ce4d34aadeac62c4cbda1b9f` built successfully using its upstream
Dockerfile and pinned Rust/Debian bases. Image ID and sanitized mock requests /
responses are retained in [probe.json](probe.json), with [checksums](SHA256SUMS).

On 2026-10-20, each of the small, delayed-stream and 16-KiB prompt fixtures was
probed in both buffered and streaming modes against the same authenticated mock:

| Mode | Observed response | Validation |
| --- | --- | --- |
| Buffered | HTTP 200, but `object` and `id` absent | Rejected: missing `chat.completion` object discriminator |
| Streaming | HTTP 501 | Rejected: streaming unsupported |

Invalid caller credentials were rejected in all three profiles. The Rust
configuration uses `openai_like/`, `OPENAI_LIKE_API_KEY` from the environment,
and `general_settings.master_key`; Python-style `openai/` is unsupported by
this Rust chat path. The model-level `os.environ/...` key string is not expanded
by this path, so the supported provider environment variable is used instead.

This is **strict compatibility evidence, not performance evidence**. The owner
subsequently approved measuring buffered responses with a narrowly scoped
exception: only absent object/id metadata is accepted. A wrong/null object,
wrong model, malformed response, error, incomplete content or incorrect token
usage still fails. The exception does not apply to other gateways or SSE. The
standalone binary is distinct from Python-hosted `rust: true` and the unrelated
community `litellm-rs` project. The other published results use LiteLLM Python.

To measure the optional fifth buffered column under that explicit exception:

```sh
KOSMOY_BENCH_RUST=true make bench-release
```

Default `make bench-release` retains the four-column experiment. Rust-enabled
buffered profiles run all five columns together for five balanced rounds;
streaming retains four columns/four rounds and Rust is unsupported, not zero
latency. The latest upstream revision checked on 2026-10-26 was
`dddbaa803d6e9fcc862ea7a5412f771cb1ae040e`; its chat endpoint remains unary and
the OpenAI-like streaming rejection is unchanged. Measurements retain the
already built/tested `dd20bb0` pin. The [fresh buffered performance evidence](../../gateway/bench/published/2026-10-26-rust/README.md)
contains all five columns and the explicit exception; strict protocol rejection
above remains valid and is not represented as repaired.
