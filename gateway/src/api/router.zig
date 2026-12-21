const std = @import("std");
const api = @import("kit.zig");
const http = @import("kosmoy-gateway-http");
const chat = @import("chat.zig");
const messages_mod = @import("messages.zig");
const mcp = @import("mcp.zig");
const routes = @import("routes.zig");
const virtual_gateway = @import("kosmoy-gateway-runtime-state");
const messages = @import("kosmoy-gateway-upstream").messages;
const forwarding = @import("kosmoy-gateway-forwarding");

// Tiny routing layer.
//
// The handler receives a zero-copy parsed request view.  Request body bytes are
// not parsed here; handlers can interpret request.body only when needed.
pub const Handler = api.Handler;
pub const Route = api.Route;
pub const Endpoint = api.Endpoint;

pub fn handle(allocator: std.mem.Allocator, request_bytes: []const u8, keep_alive: bool) ![]u8 {
    const request = try http.parseRequest(request_bytes);
    return handleParsed(allocator, request, keep_alive);
}

pub const handleParsed = routes.Router.dispatch;

pub fn prepareForwardedChat(allocator: std.mem.Allocator, gateway: virtual_gateway.Handle, body: []u8, keep_alive: bool) !forwarding.Preparation {
    return chat.prepareBody(allocator, gateway, .fromAllocation(body), keep_alive);
}

pub fn prepareForwardedMessages(allocator: std.mem.Allocator, gateway: virtual_gateway.Handle, body: []u8, keep_alive: bool) !forwarding.Preparation {
    return messages_mod.prepareBody(allocator, gateway, null, .fromAllocation(body), keep_alive);
}

// Public test wrapper for the MCP wire adapter. `mcp_meta` is owned and
// consumed on every outcome.
pub fn prepareForwardedMcp(allocator: std.mem.Allocator, gateway: virtual_gateway.Handle, mcp_meta: messages.McpRouteMeta, body: []u8, keep_alive: bool) !forwarding.Preparation {
    return mcp.prepareBody(allocator, gateway, .{ .mcp = mcp_meta }, .fromAllocation(body), keep_alive);
}

// Collect the owned route metadata a forwarded request carries from its head:
// the MCP server selector and passthrough headers, or the Anthropic
// passthrough headers. OpenAI chat requests carry none. Runs on the owning
// shard thread before the head bytes can be compacted; a malformed, duplicate
// or oversized collected header is `error.InvalidRouteHeader` (a local 400).
pub fn collectRouteMeta(allocator: std.mem.Allocator, client_protocol: messages.ClientProtocol, request: http.Request) !?messages.RouteMeta {
    return switch (client_protocol) {
        .openai_chat => null,
        .anthropic_messages => messages_mod.collectRouteMeta(allocator, request) catch |err| switch (err) {
            error.InvalidPassthroughHeader, error.InvalidRequest => error.InvalidRouteHeader,
            else => err,
        },
        .mcp_jsonrpc => .{ .mcp = mcp.collectRouteMeta(allocator, request) catch |err| switch (err) {
            error.InvalidMcpName, error.InvalidRequest => return error.InvalidRouteHeader,
            else => return err,
        } },
    };
}

// The only place a client protocol maps to its adapter file. Chat and messages
// share the model preparation pipeline; MCP has its own JSON-RPC adapter.
// `route_meta` is owned and consumed on every outcome.
fn prepareForwarded(allocator: std.mem.Allocator, gateway: virtual_gateway.Handle, client_protocol: messages.ClientProtocol, route_meta: ?messages.RouteMeta, body: forwarding.OwnedBody, keep_alive: bool) !forwarding.Preparation {
    return switch (client_protocol) {
        .openai_chat => {
            if (route_meta) |meta| meta.deinit(allocator);
            return chat.prepareBody(allocator, gateway, body, keep_alive);
        },
        .anthropic_messages => messages_mod.prepareBody(allocator, gateway, route_meta, body, keep_alive),
        .mcp_jsonrpc => mcp.prepareBody(allocator, gateway, route_meta, body, keep_alive),
    };
}

pub fn forwardedChatPreparer() forwarding.Preparer {
    return .{
        .prepareFn = prepareForwarded,
    };
}

pub const route = routes.Router.route;
