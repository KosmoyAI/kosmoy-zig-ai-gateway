const std = @import("std");
const http = @import("kosmoy-gateway-http");
const response = http.response;
const virtual_gateway = @import("kosmoy-gateway-runtime-state");
const messages = @import("kosmoy-gateway-upstream").messages;
const chat = @import("chat.zig");
const forwarding = @import("kosmoy-gateway-forwarding");
const forwarding_errors = @import("kosmoy-gateway-forwarding");

// Anthropic Messages wire adapter (`POST /v1/messages`).
//
// Thin protocol adapter: the shared model request-preparation pipeline lives in
// `forwarding.prepare`; this module renders its semantic outcomes into
// Anthropic-envelope error bodies so Anthropic SDKs can parse them. All body
// ownership semantics are owned by the shared pipeline and are identical to the
// OpenAI adapter's. Only `model` and `stream` are interpreted by the shared
// pipeline; every other top-level field is forwarded byte-for-byte. The client
// protocol is fixed to `.anthropic_messages` by the route; compatibility with
// the resolved upstream target is validated inside the shared pipeline.
//
// `route_meta` carries the client's `anthropic-version` / `anthropic-beta`
// headers collected on the shard (`collectRouteMeta`). It is owned and
// consumed on every outcome: it moves into the prepared model operation on the
// upstream path and is freed otherwise.
pub fn prepareBody(allocator: std.mem.Allocator, gateway: virtual_gateway.Handle, route_meta: ?messages.RouteMeta, body_bytes: forwarding.OwnedBody, keep_alive: bool) !forwarding.Preparation {
    var headers: messages.AnthropicHeaders = .{};
    if (route_meta) |meta| switch (meta) {
        .anthropic => |collected| headers = collected,
        .mcp => |mcp_meta| mcp_meta.deinit(allocator),
    };
    var headers_owned = true;
    defer if (headers_owned) headers.deinit(allocator);
    return switch (try forwarding.prepare.prepare(allocator, gateway, .anthropic_messages, body_bytes)) {
        .upstream => |prepared_value| blk: {
            var prepared = prepared_value;
            prepared.operation.model.anthropic_headers = headers;
            headers_owned = false;
            break :blk .{ .upstream = prepared };
        },
        .local_error => |failure| .{ .response = .{
            .body = try renderError(failure.kind, allocator, keep_alive),
            .failure = failure,
        } },
    };
}

// Upper bound for one forwarded Anthropic header value; the same bound as
// every other forwarded client header.
pub const max_anthropic_header_bytes = messages.max_passthrough_header_value_bytes;

// Collect the client's `anthropic-version` and `anthropic-beta` headers from a
// parsed request head in one pass, on the owning shard thread, into one owned
// allocation that can cross the preparation boundary. The client's
// `anthropic-version` replaces the account default; `anthropic-beta` enables
// beta-gated provider features. Both are optional: returns null (and allocates
// nothing) when neither is present or both are empty. A duplicate occurrence,
// or a value over `max_anthropic_header_bytes` or with control bytes, is
// `error.InvalidPassthroughHeader` (a local 400); several betas travel
// comma-separated in one header. No other client header, and never the
// client's `Authorization`, reaches the upstream.
pub fn collectRouteMeta(allocator: std.mem.Allocator, request: http.Request) !?messages.RouteMeta {
    var version: ?[]const u8 = null;
    var beta: ?[]const u8 = null;
    var headers = request.headerIterator();
    while (try headers.next()) |header| {
        const slot = if (std.ascii.eqlIgnoreCase(header.name, "anthropic-version"))
            &version
        else if (std.ascii.eqlIgnoreCase(header.name, "anthropic-beta"))
            &beta
        else
            continue;
        if (slot.* != null) return error.InvalidPassthroughHeader;
        const value = std.mem.trim(u8, header.value, " \t");
        if (!messages.validPassthroughValue(value)) return error.InvalidPassthroughHeader;
        slot.* = value;
    }
    const collected = try messages.AnthropicHeaders.init(allocator, version orelse "", beta orelse "");
    if (!collected.present()) return null;
    return .{ .anthropic = collected };
}

// Render a protocol-neutral `FailureKind` into the Anthropic error envelope
// {"type":"error","error":{"type":...,"message":...}} so Anthropic clients and
// SDKs can parse it. `.http_version` always closes the connection.
pub fn renderError(kind: forwarding_errors.FailureKind, allocator: std.mem.Allocator, keep_alive: bool) ![]u8 {
    return switch (kind) {
        .malformed_body => response.json(allocator, 400, "Bad Request", comptime errorBody("invalid_request_error", "request body must be a JSON object"), keep_alive),
        .invalid_request => response.json(allocator, 400, "Bad Request", comptime errorBody("invalid_request_error", chat.invalid_routing_fields), keep_alive),
        .body_too_large => response.json(allocator, 400, "Bad Request", comptime errorBody("invalid_request_error", chat.body_too_large), keep_alive),
        .endpoint_mismatch => response.json(allocator, 400, "Bad Request", comptime errorBody("invalid_request_error", "model is not served on /v1/messages"), keep_alive),
        .invalid_header => response.json(allocator, 400, "Bad Request", comptime errorBody("invalid_request_error", "invalid anthropic-version or anthropic-beta header"), keep_alive),
        .asset_not_found => response.json(allocator, 404, "Not Found", comptime errorBody("not_found_error", "model not found"), keep_alive),
        .gateway => response.json(allocator, 502, "Bad Gateway", comptime errorBody("api_error", "upstream request failed"), keep_alive),
        .unavailable, .saturated => response.json(allocator, 503, "Service Unavailable", comptime errorBody("overloaded_error", "gateway is overloaded, retry later"), keep_alive),
        .upstream_timeout => response.json(allocator, 504, "Gateway Timeout", comptime errorBody("api_error", "upstream request timed out"), keep_alive),
        .http_version => response.json(allocator, 505, "HTTP Version Not Supported", comptime errorBody("invalid_request_error", "HTTP/1.1 is required"), false),
    };
}

// The 401 for a missing or invalid gateway credential, with the bearer
// challenge.
pub fn renderUnauthorized(allocator: std.mem.Allocator, keep_alive: bool) ![]u8 {
    return response.bearerUnauthorized(allocator, comptime errorBody("authentication_error", "missing or invalid gateway credential"), keep_alive);
}

fn errorBody(comptime error_type: []const u8, comptime message: []const u8) []const u8 {
    return "{\"type\":\"error\",\"error\":{\"type\":\"" ++ error_type ++ "\",\"message\":\"" ++ message ++ "\"}}";
}

test "renderError emits the Anthropic error envelope with distinct messages" {
    const cases = .{
        .{ forwarding_errors.FailureKind.malformed_body, "HTTP/1.1 400 Bad Request\r\n", "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"request body must be a JSON object\"}}" },
        .{ forwarding_errors.FailureKind.endpoint_mismatch, "HTTP/1.1 400 Bad Request\r\n", "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"model is not served on /v1/messages\"}}" },
        .{ forwarding_errors.FailureKind.invalid_header, "HTTP/1.1 400 Bad Request\r\n", "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"invalid anthropic-version or anthropic-beta header\"}}" },
        .{ forwarding_errors.FailureKind.asset_not_found, "HTTP/1.1 404 Not Found\r\n", "{\"type\":\"error\",\"error\":{\"type\":\"not_found_error\",\"message\":\"model not found\"}}" },
        .{ forwarding_errors.FailureKind.unavailable, "HTTP/1.1 503 Service Unavailable\r\n", "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"gateway is overloaded, retry later\"}}" },
        .{ forwarding_errors.FailureKind.gateway, "HTTP/1.1 502 Bad Gateway\r\n", "{\"type\":\"error\",\"error\":{\"type\":\"api_error\",\"message\":\"upstream request failed\"}}" },
        .{ forwarding_errors.FailureKind.upstream_timeout, "HTTP/1.1 504 Gateway Timeout\r\n", "{\"type\":\"error\",\"error\":{\"type\":\"api_error\",\"message\":\"upstream request timed out\"}}" },
    };
    inline for (cases) |case| {
        const rendered = try renderError(case[0], std.testing.allocator, true);
        defer std.testing.allocator.free(rendered);
        try std.testing.expect(std.mem.startsWith(u8, rendered, case[1]));
        try std.testing.expect(std.mem.endsWith(u8, rendered, "\r\n\r\n" ++ case[2]));
    }
    const unauthorized = try renderUnauthorized(std.testing.allocator, true);
    defer std.testing.allocator.free(unauthorized);
    try std.testing.expect(std.mem.startsWith(u8, unauthorized, "HTTP/1.1 401 Unauthorized\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, unauthorized, "www-authenticate: Bearer\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, unauthorized, "{\"type\":\"error\",\"error\":{\"type\":\"authentication_error\",\"message\":\"missing or invalid gateway credential\"}}"));
}

test "collectRouteMeta copies the anthropic passthrough headers into one allocation" {
    const request = try http.parseRequest(
        "POST /v1/messages HTTP/1.1\r\n" ++
            "Authorization: Bearer gateway-token\r\n" ++
            "Anthropic-Version: 2024-01-01\r\n" ++
            "anthropic-beta:  tools-2024-04-04,prompt-caching-2024-07-31 \r\n\r\n",
    );
    const meta = (try collectRouteMeta(std.testing.allocator, request)).?;
    defer meta.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("anthropic-version: 2024-01-01", meta.anthropic.version_line);
    try std.testing.expectEqualStrings("anthropic-beta: tools-2024-04-04,prompt-caching-2024-07-31", meta.anthropic.beta_line);
    try std.testing.expectEqual(meta.anthropic.storage.len, meta.ownedBytes());

    // No passthrough header, or only empty values: nothing is allocated.
    const plain = try http.parseRequest("POST /v1/messages HTTP/1.1\r\nAuthorization: Bearer gateway-token\r\nanthropic-beta:\r\n\r\n");
    try std.testing.expect((try collectRouteMeta(std.testing.allocator, plain)) == null);
}

test "collectRouteMeta rejects duplicate and oversized anthropic headers" {
    const duplicate = try http.parseRequest("POST /v1/messages HTTP/1.1\r\nanthropic-version: a\r\nAnthropic-Version: b\r\n\r\n");
    try std.testing.expectError(error.InvalidPassthroughHeader, collectRouteMeta(std.testing.allocator, duplicate));

    var long_value: [max_anthropic_header_bytes + 1]u8 = undefined;
    @memset(&long_value, 'x');
    const oversized_bytes = try std.fmt.allocPrint(std.testing.allocator, "POST /v1/messages HTTP/1.1\r\nanthropic-beta: {s}\r\n\r\n", .{long_value[0..]});
    defer std.testing.allocator.free(oversized_bytes);
    const oversized = try http.parseRequest(oversized_bytes);
    try std.testing.expectError(error.InvalidPassthroughHeader, collectRouteMeta(std.testing.allocator, oversized));
}
