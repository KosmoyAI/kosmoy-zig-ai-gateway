const records = @import("kosmoy-gateway-telemetry");

// Typed semantic outcomes shared by every wire-format request-preparation
// adapter (OpenAI chat completions, Anthropic messages, MCP JSON-RPC) and the
// shard's terminal error paths.
//
// The kind is protocol-neutral: nothing here knows about HTTP, JSON, or a
// specific provider protocol. Each adapter (`src/api/chat.zig`,
// `src/api/messages.zig`, `src/api/mcp.zig`) renders a kind into its own
// wire-format error body; the shard renders the transport-level kinds
// (`gateway`, `upstream_timeout`, `http_version`, `saturated`) per client
// protocol. Adding a new compatible protocol means adding one adapter that
// reuses `forwarding.prepare` and renders these kinds; the shared pipeline is
// not copied.
pub const FailureKind = enum {
    // The body's top-level JSON structure is broken -> 400.
    malformed_body,
    // A missing, repeated, non-string or oversized `model`, an invalid
    // `stream`, or an invalid MCP server name -> 400.
    invalid_request,
    // The alias rewrite would grow the body past the request bound -> 400.
    body_too_large,
    // The resolved model's provider protocol is not the one this endpoint
    // speaks (an Anthropic model on the OpenAI route or the reverse) -> 400.
    endpoint_mismatch,
    // A forwarded client header is repeated, oversized or invalid -> 400.
    invalid_header,
    // The requested model or MCP server does not exist (or is not granted) on
    // the gateway -> 404. The single protocol-neutral kind replaces the
    // model-only `model_not_found` / `mcp_not_found` pair so MCP is never
    // encoded as a model.
    asset_not_found,
    // Preparation infrastructure saturated -> 503.
    unavailable,
    // The transport/worker admission lane saturated -> 503.
    saturated,
    // Absolute upstream deadline or connect timeout expired before the
    // response head -> 504.
    upstream_timeout,
    // Upstream request failed after preparation -> 502.
    gateway,
    // Streaming routes require HTTP/1.1 -> 505.
    http_version,
};

// A tagged preparation failure: the protocol-neutral kind plus the telemetry
// attribution of the asset the request resolved (model or MCP server). Local
// failures that never resolved an asset carry `.local`. `attribution` is
// borrowed (no owned memory) and is used by the worker to stamp the telemetry
// record of a locally-rendered response.
pub const PreparationFailure = struct {
    kind: FailureKind,
    attribution: records.TelemetryAttribution = .{ .local = .{} },

    pub fn of(kind: FailureKind) PreparationFailure {
        return .{ .kind = kind };
    }
};

// Map a protocol-neutral failure kind to the telemetry outcome. The kinds that
// never surface through preparation (`.gateway`, `.http_version`) keep their
// dedicated outcomes for the shard's transport-level paths.
pub fn outcomeOfFailure(kind: FailureKind) records.Outcome {
    return switch (kind) {
        .malformed_body, .invalid_request, .body_too_large, .endpoint_mismatch, .invalid_header => .invalid_request,
        .asset_not_found => .asset_not_found,
        .unavailable, .saturated => .saturated,
        .upstream_timeout => .upstream_timeout,
        .gateway => .upstream_failure,
        .http_version => .version_not_supported,
    };
}
