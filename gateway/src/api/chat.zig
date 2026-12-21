const std = @import("std");
const http = @import("kosmoy-gateway-http");
const response = http.response;
const virtual_gateway = @import("kosmoy-gateway-runtime-state");
const forwarding = @import("kosmoy-gateway-forwarding");
const forwarding_errors = @import("kosmoy-gateway-forwarding");

// OpenAI Chat Completions wire adapter (`POST /v1/chat/completions`).
//
// Thin protocol adapter: the shared model request-preparation pipeline lives in
// `forwarding.prepare`; this module renders its semantic outcomes into
// OpenAI-style error bodies. All body ownership semantics are owned by the
// shared pipeline and are identical to the Anthropic adapter's. The client
// protocol is fixed to `.openai_chat` by the route; compatibility with the
// resolved upstream target is validated inside the shared pipeline.
pub fn prepareBody(allocator: std.mem.Allocator, gateway: virtual_gateway.Handle, body_bytes: forwarding.OwnedBody, keep_alive: bool) !forwarding.Preparation {
    return switch (try forwarding.prepare.prepare(allocator, gateway, .openai_chat, body_bytes)) {
        .upstream => |prepared| .{ .upstream = prepared },
        .local_error => |failure| .{ .response = .{
            .body = try renderError(failure.kind, allocator, keep_alive),
            .failure = failure,
        } },
    };
}

// Render a protocol-neutral `FailureKind` into the OpenAI error envelope
// {"error":{"message":...,"type":...,"param":null,"code":...}} so OpenAI
// clients and SDKs can parse it. `.http_version` always closes the connection.
pub fn renderError(kind: forwarding_errors.FailureKind, allocator: std.mem.Allocator, keep_alive: bool) ![]u8 {
    return switch (kind) {
        .malformed_body => response.json(allocator, 400, "Bad Request", comptime errorBody("request body must be a JSON object", "invalid_request_error", "invalid_json"), keep_alive),
        .invalid_request => response.json(allocator, 400, "Bad Request", comptime errorBody(invalid_routing_fields, "invalid_request_error", "invalid_request"), keep_alive),
        .body_too_large => response.json(allocator, 400, "Bad Request", comptime errorBody(body_too_large, "invalid_request_error", "request_too_large"), keep_alive),
        .endpoint_mismatch => response.json(allocator, 400, "Bad Request", comptime errorBody("model is not served on /chat/completions", "invalid_request_error", "model_not_supported"), keep_alive),
        .invalid_header => response.json(allocator, 400, "Bad Request", comptime errorBody("invalid request header", "invalid_request_error", "invalid_header"), keep_alive),
        .asset_not_found => response.json(allocator, 404, "Not Found", comptime errorBody("model not found", "invalid_request_error", "model_not_found"), keep_alive),
        .gateway => response.json(allocator, 502, "Bad Gateway", comptime errorBody("upstream request failed", "server_error", "upstream_error"), keep_alive),
        .unavailable, .saturated => response.json(allocator, 503, "Service Unavailable", comptime errorBody("gateway is overloaded, retry later", "server_error", "overloaded"), keep_alive),
        .upstream_timeout => response.json(allocator, 504, "Gateway Timeout", comptime errorBody("upstream request timed out", "server_error", "upstream_timeout"), keep_alive),
        .http_version => response.json(allocator, 505, "HTTP Version Not Supported", comptime errorBody("HTTP/1.1 is required", "invalid_request_error", "http_version_not_supported"), false),
    };
}

// The 401 for a missing or invalid gateway credential, with the bearer
// challenge.
pub fn renderUnauthorized(allocator: std.mem.Allocator, keep_alive: bool) ![]u8 {
    return response.bearerUnauthorized(allocator, comptime errorBody("missing or invalid gateway credential", "invalid_request_error", "invalid_api_key"), keep_alive);
}

// Shared with the Anthropic adapter so both routes describe the same local
// failure with the same words.
pub const invalid_routing_fields = "request needs one string model field of at most 1024 bytes and an optional boolean stream field";
pub const body_too_large = "request body exceeds 16 MiB after the model alias is applied";

fn errorBody(comptime message: []const u8, comptime error_type: []const u8, comptime code: []const u8) []const u8 {
    return "{\"error\":{\"message\":\"" ++ message ++ "\",\"type\":\"" ++ error_type ++ "\",\"param\":null,\"code\":\"" ++ code ++ "\"}}";
}

test "renderError emits the OpenAI error envelope with distinct messages" {
    const cases = .{
        .{ forwarding_errors.FailureKind.malformed_body, "HTTP/1.1 400 Bad Request\r\n", "{\"error\":{\"message\":\"request body must be a JSON object\",\"type\":\"invalid_request_error\",\"param\":null,\"code\":\"invalid_json\"}}" },
        .{ forwarding_errors.FailureKind.endpoint_mismatch, "HTTP/1.1 400 Bad Request\r\n", "{\"error\":{\"message\":\"model is not served on /chat/completions\",\"type\":\"invalid_request_error\",\"param\":null,\"code\":\"model_not_supported\"}}" },
        .{ forwarding_errors.FailureKind.asset_not_found, "HTTP/1.1 404 Not Found\r\n", "{\"error\":{\"message\":\"model not found\",\"type\":\"invalid_request_error\",\"param\":null,\"code\":\"model_not_found\"}}" },
        .{ forwarding_errors.FailureKind.saturated, "HTTP/1.1 503 Service Unavailable\r\n", "{\"error\":{\"message\":\"gateway is overloaded, retry later\",\"type\":\"server_error\",\"param\":null,\"code\":\"overloaded\"}}" },
        .{ forwarding_errors.FailureKind.gateway, "HTTP/1.1 502 Bad Gateway\r\n", "{\"error\":{\"message\":\"upstream request failed\",\"type\":\"server_error\",\"param\":null,\"code\":\"upstream_error\"}}" },
        .{ forwarding_errors.FailureKind.upstream_timeout, "HTTP/1.1 504 Gateway Timeout\r\n", "{\"error\":{\"message\":\"upstream request timed out\",\"type\":\"server_error\",\"param\":null,\"code\":\"upstream_timeout\"}}" },
    };
    inline for (cases) |case| {
        const rendered = try renderError(case[0], std.testing.allocator, true);
        defer std.testing.allocator.free(rendered);
        try std.testing.expect(std.mem.startsWith(u8, rendered, case[1]));
        try std.testing.expect(std.mem.endsWith(u8, rendered, "\r\n\r\n" ++ case[2]));
    }
    const unauthorized = try renderUnauthorized(std.testing.allocator, false);
    defer std.testing.allocator.free(unauthorized);
    try std.testing.expect(std.mem.startsWith(u8, unauthorized, "HTTP/1.1 401 Unauthorized\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, unauthorized, "www-authenticate: Bearer\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, unauthorized, "{\"error\":{\"message\":\"missing or invalid gateway credential\",\"type\":\"invalid_request_error\",\"param\":null,\"code\":\"invalid_api_key\"}}"));
}
