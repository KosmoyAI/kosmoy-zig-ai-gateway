# Launch messaging for the experimental Zig AI Gateway

Updated 26 October 2026 against the release candidate. **Draft material for owner review**, not permission to publish. The source repository is still private.

## What we are releasing

A Linux-first AI gateway in Zig, plus its configuration control plane and web console, released as source under Apache-2.0. It is an engineering experiment, not Kosmoy's enterprise AI governance platform and not a supported product.

A serving shard owns the client socket, epoll loop and upstream libcurl multi handle for the lifetime of each request. Requests of up to 8 KiB avoid the preparation-worker handoff. Runtime configuration is validated and compiled off the serving path. The gateway bounds its own queues and buffers and pauses upstream streams when consumers read slowly. Trade-offs: a single-core ceiling per shard, no cross-shard rebalancing and a preparation-worker handoff for larger requests.

The engineering question is **what an AI gateway needs to do on the hot path**. We are publishing the design and evidence, not claiming a theoretical minimum or a fastest-gateway result.

## What the benchmark actually supports

The latest published benchmark uses a shared Intel i9-8950HK host, the same deterministic Go mock, a direct-to-upstream control, five balanced 60-second rounds per buffered profile, resource ceilings, correctness probes, raw results and checksums. It compares the Zig gateway with LiteLLM **Python** 1.104.2, official standalone LiteLLM **Rust** at `dd20bb0`, and Bifrost 2.2.6. This is closed-loop wrk load with **no dedicated CPU isolation**, no equal feature set and no measurement of independent gateway-overhead percentiles. Rust buffered measurements use an explicitly approved exception for absent object/id metadata; content, model, finish reason and token usage remain validated. Rust streaming is unsupported (HTTP 501), not zero latency. Locally built image IDs differ between the small and resumed large profiles, as disclosed in the bundle.

Latest small-buffered throughput: direct 25,841 requests/s, Zig 10,247, official LiteLLM Rust 7,900, Bifrost 2,957 and LiteLLM Python 184 (medians rounded). Large-buffered Zig/Rust throughput was effectively equal at the README's percentage precision. Do not elevate ratios to a general speed claim. All 50 buffered timed passes were valid. The fresh four-column streaming attempt was rejected for 34 LiteLLM Python read errors in round three; retain it without publishing its timings as successful performance. At 64 buffered connections, Zig returned 3,163 non-2xx responses in an earlier run. Its cause remains unresolved; the 16-connection successful run is not proof of higher-load stability. Earlier successful streaming evidence remains in its separate historical bundle and is not combined with the new measurements.

**Do not use** '69x faster', '100x faster', 'fastest', 'microsecond gateway overhead', 'production ready', 'drop-in replacement for every provider', or 'works with the Responses API'. The currently supported client APIs are OpenAI Chat Completions, Anthropic Messages and MCP Streamable HTTP; the gateway does not translate OpenAI and Anthropic payload formats.

Link performance claims to the raw bundles and rejected runs in the README. Keep the separate private fixed-arrival comparison and its FastAPI/Go measurements out of public launch claims and source artifacts.

## Hacker News: topic briefing, NOT ready-to-post copy

**HN forbids generated and AI-edited submission text and comments.** The following is a factual briefing for Umberto, not words to paste or lightly edit. He must write his own title, submission and first comment, and every reply. No automated posting, coordinated commenting or upvote requests.

Possible human-written story directions:

1. **One shard owns the request:** explain the design, why it avoids handoffs for small bodies, the curl/epoll integration, and where it loses (the per-shard ceiling and lack of rebalancing).
2. **Reproducibility over rankings:** why existing AI gateway performance comparisons are hard to interpret; direct baseline, raw per-round outputs, admission failures, version pins and feature mismatches.
3. **A full-stack experiment, not an enterprise edition:** gateway, control plane and console are all Apache-2.0. The experiment explores one gateway data path inside a much broader enterprise AI governance problem.

Facts the first comment should cover, in Umberto's own words: he founded Kosmoy; why the engineers ran this experiment; how to run the repository without signing up; the one-thread/shard design; what was measured and not measured; a concrete limitation or failed test; extensive use of AI coding agents with engineers responsible for the architecture and merges; what feedback would be most useful. The technical team should be available to brief him on low-level questions without posting scripted replies.

Link the **GitHub repository**, not a product landing page. Check eligibility from Umberto's HN account first: new/inactive accounts can be restricted from Show HN. An established engineer can post instead if the founder account is ineligible; no attempts to game restrictions.

Official rules: https://news.ycombinator.com/newsguidelines.html and https://news.ycombinator.com/showhn.html.

## Draft A — engineering announcement (GitHub release notes, company engineering blog, or venues permitting drafted copy)

We built an AI gateway in Zig because we were curious about what happens on the request path, before a model ever starts generating tokens.

The design keeps a small request on one serving shard from downstream socket through upstream transfer and back. It compiles routing and authentication state before traffic arrives, and uses bounded queues and explicit streaming backpressure.

We have released the gateway, its FastAPI control plane and its management console under Apache-2.0. You can run the gateway from one JSON file without the other components, or build the full local stack from source.

We also included the benchmark harness, raw results and unsuccessful runs. The recorded buffered comparison with LiteLLM Python, official LiteLLM Rust, Bifrost and direct upstream is useful evidence about this particular workload on a shared host. Rust's missing response metadata is an explicit compatibility exception; its streaming path is unsupported. The results do **not** prove that Zig is the fastest gateway, and the 64-connection buffered attempt exposed an unresolved failure.

This is research code, not a supported deployment. Please do not use it with production credentials or rely on it for production traffic.

Read the implementation, run the benchmark on your machine, or challenge the architecture. We would especially value reports about protocol compatibility, throughput under isolation and behavior under slow readers or upstream failures.

https://github.com/KosmoyAI/kosmoy-zig-ai-gateway

Kosmoy builds an AI governance platform for enterprises; this repository is an engineering experiment on one piece of it.

## Draft B — evidence-first announcement (GitHub Discussions / engineering newsletter)

A benchmark result is easy to publish. Making it reproducible and keeping the runs that fail is harder.

We are releasing the source of our Zig AI gateway together with the control plane, console, benchmark driver, Go mock, pinned comparator versions, per-round outputs and checksums. Everything in this experimental stack is Apache-2.0.

Our implementation uses shard-local epoll and libcurl, precompiled immutable configuration, and bounded output and streaming credit. The shared-host buffered benchmark includes direct upstream, LiteLLM Python, official LiteLLM Rust and Bifrost. Rust has an explicit missing-metadata compatibility exception and no streaming result. The evidence also retains an excluded high-concurrency run in which our gateway returned HTTP errors. The README shows the absolute measurements and the limitations, not a universal 'faster than X' claim.

If you work on proxies, systems networking or performance measurement, we would value a rerun and criticism of the method. The project is unsupported research software, not a recommended production gateway.

https://github.com/KosmoyAI/kosmoy-zig-ai-gateway

Kosmoy builds an AI governance platform for enterprises; this repository is an engineering experiment on one piece of it.

## Draft C — founder post (LinkedIn)

Our engineers had a question: how much work does an AI gateway really need to do on every request?

They built a separate gateway in Zig to explore it. Instead of sending small requests between threads, one shard handles the socket, routing and upstream transfer. Configuration is compiled before serving. Streams use bounded backpressure.

We decided to release the experiment as open source, including the gateway, control plane, console and benchmark code, all under Apache-2.0.

The measurements are interesting, but the part I value most is that we are publishing the method and the failures too. One of our higher-load runs produced errors. It remains in the results so others can investigate it rather than being shown only the numbers we liked.

This is experimental software, not a product we recommend deploying. We would like engineers to test the design, inspect the source and tell us what we missed.

[GitHub repository URL once public]

Kosmoy builds an AI governance platform for enterprises; this repository is an engineering experiment on one piece of it.

## Draft D — short release listing / newsletter

Kosmoy Zig AI Gateway is an experimental, Apache-2.0 AI gateway written in Zig, released with its FastAPI control plane, web console, deterministic Go mock and benchmark evidence. The design uses shard-owned request execution, precompiled configuration and bounded streaming backpressure. Source-only distribution; standalone JSON configuration and Docker build instructions included. Shared-host buffered comparisons with LiteLLM Python, official LiteLLM Rust and Bifrost include raw results, reproduction steps, Rust's explicit metadata exception and retained failures. Rust streaming is unsupported. Not supported or recommended for production.

https://github.com/KosmoyAI/kosmoy-zig-ai-gateway

Kosmoy builds an AI governance platform for enterprises; this repository is an engineering experiment on one piece of it.

## Channel handling

- **HN:** Umberto writes every word himself, posts a runnable repository as Show HN only if his account is eligible, remains in the discussion and does not solicit votes. Treat the briefing above as internal factual preparation.
- **Ziggit:** moderators permit disclosed AI-assisted showcases tagged `llm`, but prohibit generated posts and responses. The poster must write the forum text. Do not submit AI-assisted changes upstream to Zig in violation of Zig's own rules.
- **GitHub release, Kosmoy engineering blog, LinkedIn, newsletters:** use the reviewed drafts above where venue rules permit; link to source and measurements. Publish in stages rather than duplicating text across communities.
- **Benchmark boards:** seek an independent reproduction after the source release. The current results alone should not become a performance leaderboard.
- **AI-assisted development:** be transparent that Claude Code, Codex and other models were used extensively; engineers own design, review and integration. Do not make 'manual coding is dead' the launch subject.

## Release gate and schedule

The destination public repository has not yet been created. The source-only release plan requires the owner to merge the preparation PR if approved, export and re-scan a source snapshot, preserve notices and bench checksums, rename the private archive, create a **new** public repository, and check a truly fresh clone. CI and repository settings do not move over automatically.

Before Show HN: public clone/build and quickstart tested by someone outside the team; reproducibility script works without private paths or credentials; full-stack and standalone smoke verified; known security limits plainly documented; HN account eligibility checked; the HN poster has read the code and results.

A quiet source publication can precede the community launch. Prefer a Tuesday or Thursday with an engineer available to triage issues. Do not promise fixes or incident response unless the owner revises the current unsupported-security policy.

**Agreed security posture:** there are no security-supported versions, security-report responses or security fixes for this experiment. Keep launch copy consistent with SECURITY.md; no monitored reporting address or support commitment is implied.
