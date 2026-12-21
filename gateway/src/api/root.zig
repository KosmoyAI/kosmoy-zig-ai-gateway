// `kosmoy-gateway-api` module facade.
//
// The routing/application layer: the endpoint table (`routes.zig`), the router
// and preparation seam (`router.zig` — a supported domain concept kept as a
// namespace), the local handlers (`status.zig`, `debug.zig`) and the three
// forwarded wire-format adapters (`chat.zig` OpenAI, `messages.zig` Anthropic,
// `mcp.zig` JSON-RPC — the three protocol-adapter domain concepts, kept narrow).
// The data plane depends on this facade for route dispatch, per-protocol error
// rendering and the preparation seam (`router.forwardedChatPreparer`).
//
// Per ADR 0022 the `kit`/`routes`/`status`/`debug` implementation namespaces are
// private. The pre-existing `kosmoy-gateway-api` surface (the kit toolkit symbols)
// stays reachable at the facade root as documented back-compat re-exports.
const std = @import("std");

const kit = @import("kit.zig");

pub const router = @import("router.zig");
pub const chat = @import("chat.zig");
pub const messages = @import("messages.zig");
pub const mcp = @import("mcp.zig");

// Back-compat: the pre-existing `kosmoy-gateway-api` surface (`Request`, `Route`,
// `Endpoint`, the constructors and the router). Retained so code built against
// the pre-facade surface keeps compiling; not the supported domain surface.
pub const Request = kit.Request;
pub const response = kit.response;
pub const Handler = kit.Handler;
pub const Route = kit.Route;
pub const Endpoint = kit.Endpoint;
pub const ValidationError = kit.ValidationError;
pub const local = kit.local;
pub const forwardedChat = kit.forwardedChat;
pub const forwardedMessages = kit.forwardedMessages;
pub const forwardedMcp = kit.forwardedMcp;
pub const forwardedMcpPrefix = kit.forwardedMcpPrefix;
pub const validate = kit.validate;
pub const StaticRouter = kit.StaticRouter;

test {
    _ = @import("kit.zig");
    _ = @import("routes.zig");
    _ = @import("router.zig");
    _ = @import("status.zig");
    _ = @import("debug.zig");
    _ = @import("chat.zig");
    _ = @import("messages.zig");
    _ = @import("mcp.zig");
}
