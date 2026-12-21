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

These are **strict compatibility probes**. The separate October 26 buffered
comparison accepts absent `object` and `id` metadata for this Rust build.
A wrong or null object,
wrong model, malformed response, error, incomplete content or incorrect token
usage still fails. The exception does not apply to other gateways or SSE. The
standalone binary is distinct from Python-hosted `rust: true` and the unrelated
community `litellm-rs` project. LiteLLM Python is measured separately.

To run only the two buffered profiles, follow the
[five-target comparison procedure](../benchmark.md#five-target-buffered-comparison).
Use `KOSMOY_BENCH_RUST=true make bench-release` to include a separate
four-target streaming attempt as well.

The default `make bench-release` uses four targets. The October 26
[buffered measurements](../../gateway/bench/published/2026-10-26-rust/README.md)
use the pinned `dd20bb0` revision and five targets. An unsupported streaming
route has no latency measurement. The findings here apply to the pinned
build and the tested routes.
