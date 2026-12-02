const std = @import("std");
const http = @import("kosmoy-gateway-http");
const response = http.response;
const virtual_gateway = @import("kosmoy-gateway-runtime-state");
const messages = @import("kosmoy-gateway-upstream").messages;
const forwarding = @import("kosmoy-gateway-forwarding");
const forwarding_errors = @import("kosmoy-gateway-forwarding");
const runtime = @import("kosmoy-gateway-catalog");

// MCP Streamable HTTP wire adapter (`POST|GET|DELETE /mcp` and `/mcp/{name}`).
//
// Unlike the chat/messages adapters, this module does NOT reuse
// `forwarding.prepare`: that pipeline scans the body for a `model` field, and
// MCP bodies are JSON-RPC with no server identifier and must never be scanned
// or rewritten. Routing comes only from the URL path segment or the
// `x-mcp-servers` request header; the JSON-RPC body reaches the upstream
// byte-for-byte.
//
// The adapter also builds the owned per-request `McpRouteMeta` on the shard
// (`collectRouteMeta`) and renders gateway-local failures (400/401/404/502/503/
// 505) as JSON-RPC 2.0 error objects.

pub const max_mcp_header_bytes = messages.max_passthrough_header_value_bytes;

// Collect the owned per-request MCP routing metadata from a parsed request
// head. Runs on the owning shard thread before the body is duplicated; the
// name and header values are views into ONE owned allocation (built by `McpRouteMeta.init`,
// never views into `ClientSession` storage), so the meta can cross the
// preparation boundary. The caller frees the meta on every path that does not
// hand it to the preparer.
pub fn collectRouteMeta(allocator: std.mem.Allocator, request: http.Request) !messages.McpRouteMeta {
    const stripped_path = if (std.mem.indexOfScalar(u8, request.path, '?')) |query|
        request.path[0..query]
    else
        request.path;

    // The route guarantees the path is exactly `/mcp` or `/mcp/{segment}`.
    const header_form = std.mem.eql(u8, stripped_path, "/mcp");
    // ONE header walk collects the server selector (header form only) and the
    // forwarded headers together instead of one scan per header.
    const collected = try collectMcpHeaders(request, header_form);
    const name_value = if (header_form)
        collected.mcp_server orelse return error.InvalidMcpName
    else
        stripped_path["/mcp/".len..];
    try validateMcpName(name_value);

    const method = methodOf(request.method);
    // One allocation backs the name and every forwarded header value (laid out
    // contiguously); the name is always non-empty (validated above), so the
    // storage is always a real allocation. The views stay valid across the
    // preparation boundary because they point into this owned buffer, never
    // into `read_buf`.
    var meta = try messages.McpRouteMeta.init(allocator, name_value, collected.values);
    meta.method = method;
    return meta;
}

// Collected in ONE pass over the request head: the MCP server selector (only
// when the path form does not carry the name) plus the forwarded headers. All
// values are trimmed request-head slices; absent optional headers read as "".
// Duplicate occurrences of any one collected header are rejected with
// `error.InvalidMcpName`.
const CollectedMcpHeaders = struct {
    mcp_server: ?[]const u8 = null,
    values: messages.McpHeaderValues = .{},
};

// The client headers forwarded to the MCP upstream. `MCP-Protocol-Version`
// carries the negotiated protocol revision on every request after
// initialization; `Last-Event-ID` lets a client resume an SSE stream after a
// disconnect.
const ForwardedMcpHeader = struct { name: []const u8, field: []const u8 };
const forwarded_mcp_headers = [_]ForwardedMcpHeader{
    .{ .name = "Accept", .field = "accept" },
    .{ .name = "Content-Type", .field = "content_type" },
    .{ .name = "Mcp-Session-Id", .field = "session_id" },
    .{ .name = "MCP-Protocol-Version", .field = "protocol_version" },
    .{ .name = "Last-Event-ID", .field = "last_event_id" },
};

// One `headerIterator` walk collects every MCP header at once instead of one
// scan per header over the whole header block. `x-mcp-servers` follows the
// same single-occurrence rule as the `authorization` scan in
// `src/security/auth.zig`: a duplicate of any collected header, or a forwarded
// value that is over `max_mcp_header_bytes` or not a valid field value, is
// `error.InvalidMcpName`. The server-name checks stay in `validateMcpName`.
fn collectMcpHeaders(request: http.Request, need_server_selector: bool) !CollectedMcpHeaders {
    var collected = CollectedMcpHeaders{};
    var seen = [_]bool{false} ** forwarded_mcp_headers.len;
    var headers = request.headerIterator();
    while (try headers.next()) |header| {
        if (need_server_selector and std.ascii.eqlIgnoreCase(header.name, "x-mcp-servers")) {
            if (collected.mcp_server != null) return error.InvalidMcpName;
            collected.mcp_server = std.mem.trim(u8, header.value, " \t");
            continue;
        }
        inline for (forwarded_mcp_headers, 0..) |forwarded, index| {
            if (std.ascii.eqlIgnoreCase(header.name, forwarded.name)) {
                if (seen[index]) return error.InvalidMcpName;
                seen[index] = true;
                const value = std.mem.trim(u8, header.value, " \t");
                if (!messages.validPassthroughValue(value)) return error.InvalidMcpName;
                @field(collected.values, forwarded.field) = value;
            }
        }
    }
    return collected;
}

// Prepare one MCP request. `route_meta` is owned and consumed on every outcome;
// `body_bytes` follows the chat consuming contract (moved on the upstream path,
// freed on every error and local-response path). The exact body allocation
// moves into `PreparedRequest.body` unchanged — MCP bodies are never scanned
// or rewritten. The routed client protocol is `.mcp_jsonrpc` by construction
// and always validates against the MCP target's `.mcp_streamable_http`.
pub fn prepareBody(
    allocator: std.mem.Allocator,
    gateway: virtual_gateway.Handle,
    route_meta: ?messages.RouteMeta,
    body_bytes: forwarding.OwnedBody,
    keep_alive: bool,
) !forwarding.Preparation {
    var owned_body = body_bytes;
    var body_owned = true;
    defer forwarding.freeBody(allocator, &owned_body, &body_owned);
    // Unreachable in production: the route guarantees the meta. Defensive arm
    // so a mis-wired caller cannot leak the body.
    const meta = switch (route_meta orelse return error.MissingMcpMeta) {
        .mcp => |mcp_meta| mcp_meta,
        .anthropic => |headers| {
            headers.deinit(allocator);
            return error.MissingMcpMeta;
        },
    };
    var meta_owned = true;
    defer if (meta_owned) meta.deinit(allocator);

    if (meta.mcp_name.len > runtime.max_mcp_name_bytes) {
        return .{ .response = .{ .body = try renderError(.invalid_request, allocator, keep_alive), .failure = .of(.invalid_request) } };
    }
    const mcp = gateway.resolveMcp(meta.mcp_name) orelse {
        return .{ .response = .{ .body = try renderError(.asset_not_found, allocator, keep_alive), .failure = .of(.asset_not_found) } };
    };

    const generation_id = gateway.gateway.catalog_handle.generationId();
    const upstream_protocol = runtime.UpstreamProtocol.mcp_streamable_http;
    const prepared = messages.PreparedRequest{
        .body = forwarding.moveBody(&owned_body),
        .client_protocol = .mcp_jsonrpc,
        .upstream_protocol = upstream_protocol,
        .operation = .{
            .mcp = .{
                .target = .{
                    .url = mcp.upstream_url,
                    .auth_header_line = mcp.auth_header_line,
                    .catalog_ordinal = mcp.catalog_ordinal,
                    .mcp_server_name = mcp.name,
                },
                .cache_key = .{
                    // Hand-built unit-test gateways may intentionally omit catalog
                    // ownership (same convention as `forwarding.prepare`); published
                    // production gateways always have a nonzero exact generation.
                    .generation_id = if (generation_id != 0) generation_id else std.math.maxInt(u64),
                    .provider_ordinal = mcp.catalog_ordinal,
                },
                .method = meta.method,
                .streaming = acceptsEventStream(meta.accept),
                .header_storage = meta.storage,
                .accept = meta.accept,
                .content_type = meta.content_type,
                .session_id = meta.session_id,
                .protocol_version = meta.protocol_version,
                .last_event_id = meta.last_event_id,
            },
        },
        .runtime_handle = gateway.gateway.catalog_handle.clone(),
    };
    // The single storage allocation and the header views move into the prepared
    // operation (the allocation address does not change, so the views stay
    // valid); the deferred full deinit is skipped so nothing is double-freed.
    // Every local-error path above freed the storage through the deferred
    // `meta.deinit`.
    meta_owned = false;
    body_owned = false;
    return .{ .upstream = prepared };
}

// Streaming detection comes from the `Accept` header only, never the body:
// split on `,`, ignore media-type parameters, and compare each media range
// case-insensitively to `text/event-stream`.
pub fn acceptsEventStream(accept: []const u8) bool {
    var it = std.mem.splitScalar(u8, accept, ',');
    while (it.next()) |token| {
        const media_type = std.mem.sliceTo(token, ';');
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, media_type, " \t"), "text/event-stream")) return true;
    }
    return false;
}

// Render a protocol-neutral `FailureKind` into a JSON-RPC 2.0 error body with
// computed Content-Length and explicit connection header. `.http_version`
// always closes the connection; `keep_alive` is honored exactly like the chat
// adapter's builder otherwise. The `.gateway`/`.unavailable`/`.saturated`/
// `.upstream_timeout` arms cover the shard's transport-level failures rendered
// through this adapter for MCP clients.
pub fn renderError(kind: forwarding_errors.FailureKind, allocator: std.mem.Allocator, keep_alive: bool) ![]u8 {
    return switch (kind) {
        .malformed_body, .invalid_request, .body_too_large, .endpoint_mismatch, .invalid_header => response.json(allocator, 400, "Bad Request", "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32600,\"message\":\"invalid request\"},\"id\":null}", keep_alive),
        // MCP routes never produce model `asset_not_found`; the unknown-server
        // arm renders the JSON-RPC 404 object.
        .asset_not_found => response.json(allocator, 404, "Not Found", "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32002,\"message\":\"mcp server not found\"},\"id\":null}", keep_alive),
        .gateway => response.json(allocator, 502, "Bad Gateway", "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32603,\"message\":\"upstream request failed\"},\"id\":null}", keep_alive),
        .unavailable, .saturated => response.json(allocator, 503, "Service Unavailable", "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32000,\"message\":\"gateway is overloaded, retry later\"},\"id\":null}", keep_alive),
        .upstream_timeout => response.json(allocator, 504, "Gateway Timeout", "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32603,\"message\":\"upstream request timed out\"},\"id\":null}", keep_alive),
        .http_version => response.json(allocator, 505, "HTTP Version Not Supported", "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32603,\"message\":\"HTTP/1.1 is required\"},\"id\":null}", false),
    };
}

// Wire-format-aware 401 for MCP: JSON-RPC error body plus the
// `www-authenticate: Bearer` challenge line.
pub fn renderUnauthorized(allocator: std.mem.Allocator, keep_alive: bool) ![]u8 {
    return response.bearerUnauthorized(allocator, "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32001,\"message\":\"unauthorized\"},\"id\":null}", keep_alive);
}

// One URL path segment (or header value): non-empty, <= max_mcp_name_bytes, no
// ASCII control bytes and no `/`. `%`-encoding is intentionally not decoded —
// names match the route table byte-for-byte.
fn validateMcpName(name: []const u8) !void {
    if (name.len == 0 or name.len > runtime.max_mcp_name_bytes) return error.InvalidMcpName;
    for (name) |byte| {
        if (std.ascii.isControl(byte) or byte == '/') return error.InvalidMcpName;
    }
}

fn methodOf(method: []const u8) messages.Method {
    if (std.mem.eql(u8, method, "GET")) return .get;
    if (std.mem.eql(u8, method, "DELETE")) return .delete;
    // POST is the only other routed method for `.forwarded_mcp`.
    return .post;
}

test "collectRouteMeta reads the path form and header form" {
    const path_request = try http.parseRequest(
        "POST /mcp/tools-server?x=1 HTTP/1.1\r\n" ++
            "Accept: text/event-stream\r\n" ++
            "Content-Type: application/json\r\n" ++
            "Mcp-Session-Id: abc-123\r\n\r\n",
    );
    var path_meta = try collectRouteMeta(std.testing.allocator, path_request);
    defer path_meta.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("tools-server", path_meta.mcp_name);
    try std.testing.expectEqual(messages.Method.post, path_meta.method);
    try std.testing.expectEqualStrings("text/event-stream", path_meta.accept);
    try std.testing.expectEqualStrings("application/json", path_meta.content_type);
    try std.testing.expectEqualStrings("abc-123", path_meta.session_id);

    const header_request = try http.parseRequest(
        "GET /mcp HTTP/1.1\r\nx-mcp-servers:  tools-server \r\n\r\n",
    );
    var header_meta = try collectRouteMeta(std.testing.allocator, header_request);
    defer header_meta.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("tools-server", header_meta.mcp_name);
    try std.testing.expectEqual(messages.Method.get, header_meta.method);
    try std.testing.expectEqualStrings("", header_meta.accept);
    try std.testing.expectEqualStrings("", header_meta.content_type);
    try std.testing.expectEqualStrings("", header_meta.session_id);

    const delete_request = try http.parseRequest("DELETE /mcp/tools-server HTTP/1.1\r\n\r\n");
    var delete_meta = try collectRouteMeta(std.testing.allocator, delete_request);
    defer delete_meta.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("tools-server", delete_meta.mcp_name);
    try std.testing.expectEqual(messages.Method.delete, delete_meta.method);
}

test "collectRouteMeta rejects duplicate missing and invalid server selectors" {
    // Duplicate x-mcp-servers headers.
    const dup = try http.parseRequest(
        "POST /mcp HTTP/1.1\r\nx-mcp-servers: a\r\nX-Mcp-Servers: b\r\n\r\n",
    );
    try std.testing.expectError(error.InvalidMcpName, collectRouteMeta(std.testing.allocator, dup));
    // Missing x-mcp-servers on the aggregate path.
    const missing = try http.parseRequest("POST /mcp HTTP/1.1\r\n\r\n");
    try std.testing.expectError(error.InvalidMcpName, collectRouteMeta(std.testing.allocator, missing));
    // Empty value.
    const empty = try http.parseRequest("POST /mcp HTTP/1.1\r\nx-mcp-servers:   \r\n\r\n");
    try std.testing.expectError(error.InvalidMcpName, collectRouteMeta(std.testing.allocator, empty));
    // Slash in the header value.
    const slash = try http.parseRequest("POST /mcp HTTP/1.1\r\nx-mcp-servers: a/b\r\n\r\n");
    try std.testing.expectError(error.InvalidMcpName, collectRouteMeta(std.testing.allocator, slash));
    // Request parsing rejects controls before MCP route metadata is collected.
    try std.testing.expectError(error.InvalidRequest, http.parseRequest("POST /mcp/bad\x01name HTTP/1.1\r\n\r\n"));
}

test "collectRouteMeta enforces name and header bounds" {
    var long_name_buffer: [runtime.max_mcp_name_bytes + 1]u8 = undefined;
    @memset(&long_name_buffer, 'x');
    const long = try std.fmt.allocPrint(std.testing.allocator, "POST /mcp/{s} HTTP/1.1\r\n\r\n", .{long_name_buffer[0..]});
    defer std.testing.allocator.free(long);
    const long_request = try http.parseRequest(long);
    try std.testing.expectError(error.InvalidMcpName, collectRouteMeta(std.testing.allocator, long_request));

    var long_header_buffer: [max_mcp_header_bytes + 1]u8 = undefined;
    @memset(&long_header_buffer, 'x');
    const oversized = try std.fmt.allocPrint(std.testing.allocator, "POST /mcp/s HTTP/1.1\r\nAccept: {s}\r\n\r\n", .{long_header_buffer[0..]});
    defer std.testing.allocator.free(oversized);
    const oversized_request = try http.parseRequest(oversized);
    try std.testing.expectError(error.InvalidMcpName, collectRouteMeta(std.testing.allocator, oversized_request));
}

test "acceptsEventStream splits trims and compares tokens case-insensitively" {
    try std.testing.expect(acceptsEventStream("text/event-stream"));
    try std.testing.expect(acceptsEventStream("text/event-stream, application/json"));
    try std.testing.expect(acceptsEventStream("application/json, text/event-stream"));
    try std.testing.expect(acceptsEventStream("TEXT/EVENT-STREAM"));
    try std.testing.expect(!acceptsEventStream(""));
    try std.testing.expect(!acceptsEventStream("application/json"));
    try std.testing.expect(!acceptsEventStream("application/json, application/xml"));
}

test "renderError builds exact JSON-RPC error bodies" {
    const bad_request = try renderError(.invalid_request, std.testing.allocator, true);
    defer std.testing.allocator.free(bad_request);
    try std.testing.expect(std.mem.startsWith(u8, bad_request, "HTTP/1.1 400 Bad Request\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, bad_request, "connection: keep-alive") != null);
    try std.testing.expect(std.mem.indexOf(u8, bad_request, "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32600,\"message\":\"invalid request\"},\"id\":null}") != null);

    const not_found = try renderError(.asset_not_found, std.testing.allocator, true);
    defer std.testing.allocator.free(not_found);
    try std.testing.expect(std.mem.startsWith(u8, not_found, "HTTP/1.1 404 Not Found\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, not_found, "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32002,\"message\":\"mcp server not found\"},\"id\":null}") != null);

    const gateway = try renderError(.gateway, std.testing.allocator, true);
    defer std.testing.allocator.free(gateway);
    try std.testing.expect(std.mem.startsWith(u8, gateway, "HTTP/1.1 502 Bad Gateway\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, gateway, "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32603,\"message\":\"upstream request failed\"},\"id\":null}") != null);

    const unavailable = try renderError(.unavailable, std.testing.allocator, true);
    defer std.testing.allocator.free(unavailable);
    try std.testing.expect(std.mem.startsWith(u8, unavailable, "HTTP/1.1 503 Service Unavailable\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, unavailable, "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32000,\"message\":\"gateway is overloaded, retry later\"},\"id\":null}") != null);

    const http_version = try renderError(.http_version, std.testing.allocator, true);
    defer std.testing.allocator.free(http_version);
    try std.testing.expect(std.mem.startsWith(u8, http_version, "HTTP/1.1 505 HTTP Version Not Supported\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, http_version, "connection: close") != null);
    try std.testing.expect(std.mem.indexOf(u8, http_version, "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32603,\"message\":\"HTTP/1.1 is required\"},\"id\":null}") != null);
}

test "renderUnauthorized renders the JSON-RPC 401 with the bearer challenge" {
    const unauthorized = try renderUnauthorized(std.testing.allocator, false);
    defer std.testing.allocator.free(unauthorized);
    try std.testing.expect(std.mem.startsWith(u8, unauthorized, "HTTP/1.1 401 Unauthorized\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, unauthorized, "www-authenticate: Bearer") != null);
    try std.testing.expect(std.mem.indexOf(u8, unauthorized, "connection: close") != null);
    try std.testing.expect(std.mem.indexOf(u8, unauthorized, "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32001,\"message\":\"unauthorized\"},\"id\":null}") != null);
}
