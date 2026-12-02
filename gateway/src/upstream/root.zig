// `kosmoy-gateway-upstream` module facade.
//
// The upstream contract bag (`messages.zig` — a supported domain concept shared
// with api/forwarding/net/scheduler), the libcurl global lifecycle
// (`curl.zig`), downstream response framing (`client.zig`) and the shard-local
// libcurl multi transport (`engine/transport.zig`). `Limits` is the documented
// source for the transport bounds consumed outside `upstream/` (the transport
// keeps its comptime constants because `max_active_transfers` sizes fixed slot
// arrays; the facade re-exports the same values).
//
// Per ADR 0022 the facade exposes the semantic capabilities directly: the
// contract bag, the transport seam, the framing/global-lifecycle functions and
// the documented limits. The `client`/`curl`/`engine`/`c` implementation
// namespaces are private (raw libcurl is never exposed).
const std = @import("std");

const client = @import("client.zig");
const curl = @import("curl.zig");
const engine = @import("engine/transport.zig");

pub const messages = @import("messages.zig");
pub const OwnedBody = @import("owned_body.zig").OwnedBody;

pub const Limits = struct {
    pub const max_active_transfers = engine.max_active_transfers;
    pub const min_upstream_deadline_ms = engine.min_upstream_deadline_ms;
    pub const max_upstream_deadline_ms = engine.max_upstream_deadline_ms;
    pub const default_upstream_deadline_ms = engine.default_upstream_deadline_ms;
};

// Transport surface re-exported for the data-plane consumers (shard, server,
// admission, config). The transport keeps its own module namespace via `engine`.
pub const UpstreamTransport = engine.UpstreamTransport;
pub const LifecycleProbe = engine.LifecycleProbe;
pub const max_buffered_response_bytes_per_shard = engine.max_buffered_response_bytes_per_shard;

pub const buildBufferedHead = client.buildBufferedHead;
pub const buildStreamingHead = client.buildStreamingHead;
pub const finalChunk = client.finalChunk;
pub const acquireGlobal = curl.acquireGlobal;
pub const releaseGlobal = curl.releaseGlobal;

test {
    _ = @import("messages.zig");
    _ = @import("client.zig");
    _ = @import("curl.zig");
    _ = @import("engine/transport.zig");
    _ = @import("engine/transfer.zig");
    _ = @import("engine/transfer_pool.zig");
    _ = @import("engine/callbacks.zig");
    _ = @import("engine/curl_config.zig");
}
