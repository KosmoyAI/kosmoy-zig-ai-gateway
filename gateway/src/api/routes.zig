const std = @import("std");
const api = @import("kit.zig");
const status = @import("status.zig");
const debug = @import("debug.zig");

pub const Router = api.StaticRouter(&.{
    api.local("GET", "/status", status.ok),
    api.local("GET", "/debug/memory", debug.memory),
    api.forwardedChat("POST", "/chat/completions"),
    // OpenAI SDKs configured with a base URL ending in `/v1` call this path;
    // it is the same route as `/chat/completions`.
    api.forwardedChat("POST", "/v1/chat/completions"),
    api.forwardedMessages("POST", "/v1/messages"),
    // MCP Streamable HTTP passthrough: aggregate `/mcp` (server name in the
    // `x-mcp-servers` header) and `/mcp/{name}` (path segment). All three
    // methods are forwarded; JSON-RPC bodies reach the upstream unchanged.
    api.forwardedMcp("POST", "/mcp"),
    api.forwardedMcp("GET", "/mcp"),
    api.forwardedMcp("DELETE", "/mcp"),
    api.forwardedMcpPrefix("POST", "/mcp/"),
    api.forwardedMcpPrefix("GET", "/mcp/"),
    api.forwardedMcpPrefix("DELETE", "/mcp/"),
}, notFound);

fn notFound(allocator: std.mem.Allocator, _: api.Request, keep_alive: bool) ![]u8 {
    return status.notFound(allocator, keep_alive);
}
