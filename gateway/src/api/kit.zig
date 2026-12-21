const std = @import("std");
const http = @import("kosmoy-gateway-http");

pub const Request = http.Request;
pub const response = http.response;

// Local handlers execute synchronously on the owning shard. Request slices
// are borrowed for the call; the returned complete response is allocator-owned.
pub const Handler = *const fn (std.mem.Allocator, Request, bool) anyerror![]u8;

pub const Route = union(enum) {
    local: Handler,
    forwarded_chat,
    forwarded_messages,
    // MCP Streamable HTTP passthrough (`/mcp` + `/mcp/{name}`, JSON-RPC body
    // forwarded byte-for-byte). Matched exactly (`/mcp`) or by prefix
    // (`/mcp/` with a single segment); resolved on the shard, never locally.
    forwarded_mcp,
};

pub const Endpoint = struct {
    method: []const u8,
    path: []const u8,
    route: Route,
    // Dynamic-segment route: matches every single-segment path that starts
    // with `path` (which must end in `/`). Only `.forwarded_mcp` uses this
    // today (`/mcp/{name}`).
    prefix: bool = false,
};

pub const ValidationError = error{
    EmptyMethod,
    EmptyPath,
    PathMustStartWithSlash,
    QueryInPath,
    PrefixMustEndWithSlash,
    DuplicateRoute,
};

pub fn local(comptime method: []const u8, comptime path: []const u8, comptime handler: Handler) Endpoint {
    return .{ .method = method, .path = path, .route = .{ .local = handler } };
}

pub fn forwardedChat(comptime method: []const u8, comptime path: []const u8) Endpoint {
    return .{ .method = method, .path = path, .route = .forwarded_chat };
}

pub fn forwardedMessages(comptime method: []const u8, comptime path: []const u8) Endpoint {
    return .{ .method = method, .path = path, .route = .forwarded_messages };
}

pub fn forwardedMcp(comptime method: []const u8, comptime path: []const u8) Endpoint {
    return .{ .method = method, .path = path, .route = .forwarded_mcp };
}

pub fn forwardedMcpPrefix(comptime method: []const u8, comptime prefix: []const u8) Endpoint {
    return .{ .method = method, .path = prefix, .route = .forwarded_mcp, .prefix = true };
}

pub fn validate(declarations: []const Endpoint) ValidationError!void {
    for (declarations, 0..) |endpoint, index| {
        if (endpoint.method.len == 0) return error.EmptyMethod;
        if (endpoint.path.len == 0) return error.EmptyPath;
        if (endpoint.path[0] != '/') return error.PathMustStartWithSlash;
        if (std.mem.indexOfScalar(u8, endpoint.path, '?') != null) return error.QueryInPath;
        if (endpoint.prefix and endpoint.path[endpoint.path.len - 1] != '/') return error.PrefixMustEndWithSlash;

        for (declarations[0..index]) |previous| {
            if (std.mem.eql(u8, endpoint.method, previous.method) and
                std.mem.eql(u8, endpoint.path, previous.path))
            {
                return error.DuplicateRoute;
            }
        }
    }
}

pub fn StaticRouter(comptime declarations: []const Endpoint, comptime not_found: Handler) type {
    comptime {
        validate(declarations) catch |err| @compileError("invalid endpoint declarations: " ++ @errorName(err));
    }

    return struct {
        pub fn route(request: Request) Route {
            const path = if (std.mem.indexOfScalar(u8, request.path, '?')) |query|
                request.path[0..query]
            else
                request.path;

            // HEAD is answered with the GET response head and no body (RFC
            // 9110 section 9.3.2), so a keep-alive client never has to skip
            // body bytes it will not read. Only local GET routes answer it;
            // forwarded routes never send HEAD upstream, and everything else
            // gets the bodyless 404.
            if (std.mem.eql(u8, request.method, "HEAD")) {
                inline for (declarations) |endpoint| {
                    if (comptime (!endpoint.prefix and endpoint.route == .local and std.mem.eql(u8, endpoint.method, "GET"))) {
                        if (std.mem.eql(u8, path, endpoint.path)) return .{ .local = headOnly(endpoint.route.local) };
                    }
                }
                return .{ .local = headOnly(not_found) };
            }

            // Exact match first: `/mcp` (header form) wins over the `/mcp/`
            // prefix declarations when both are present for a method.
            inline for (declarations) |endpoint| {
                if (!endpoint.prefix and
                    std.mem.eql(u8, request.method, endpoint.method) and
                    std.mem.eql(u8, path, endpoint.path))
                {
                    return endpoint.route;
                }
            }
            // Prefix match: `/mcp/{name}` with exactly one segment. An empty
            // segment (`/mcp/`) never matches and a second `/` (`/mcp/a/b`)
            // does not either; both fall through to `not_found`.
            inline for (declarations) |endpoint| {
                if (endpoint.prefix and
                    std.mem.eql(u8, request.method, endpoint.method) and
                    std.mem.startsWith(u8, path, endpoint.path) and
                    path.len > endpoint.path.len and
                    std.mem.indexOfScalar(u8, path[endpoint.path.len..], '/') == null)
                {
                    return endpoint.route;
                }
            }
            return .{ .local = not_found };
        }

        pub fn dispatch(allocator: std.mem.Allocator, request: Request, keep_alive: bool) ![]u8 {
            return switch (route(request)) {
                .local => |handler| handler(allocator, request, keep_alive),
                .forwarded_chat, .forwarded_messages, .forwarded_mcp => error.RouteRequiresUpstream,
            };
        }
    };
}

// Wrap a local handler for HEAD: run it as for GET and keep only the response
// head (status line and fields, including the would-be `content-length`).
fn headOnly(comptime handler: Handler) Handler {
    return &struct {
        fn handle(allocator: std.mem.Allocator, request: Request, keep_alive: bool) anyerror![]u8 {
            const full = try handler(allocator, request, keep_alive);
            defer allocator.free(full);
            const head_end = std.mem.indexOf(u8, full, "\r\n\r\n") orelse return error.InvalidLocalResponse;
            return allocator.dupe(u8, full[0 .. head_end + 4]);
        }
    }.handle;
}

fn testHandler(allocator: std.mem.Allocator, _: Request, _: bool) ![]u8 {
    return allocator.dupe(u8, "ok");
}

fn testResponseHandler(allocator: std.mem.Allocator, _: Request, _: bool) ![]u8 {
    return allocator.dupe(u8, "HTTP/1.1 200 OK\r\ncontent-length: 4\r\n\r\nbody");
}

fn testMissingHandler(allocator: std.mem.Allocator, _: Request, _: bool) ![]u8 {
    return allocator.dupe(u8, "HTTP/1.1 404 Not Found\r\ncontent-length: 7\r\n\r\nmissing");
}

test "static router answers HEAD with the GET head and no body" {
    const Router = StaticRouter(&.{
        local("GET", "/status", testResponseHandler),
        local("POST", "/mock", testResponseHandler),
        forwardedChat("POST", "/chat/completions"),
        forwardedMcp("GET", "/mcp"),
        forwardedMcpPrefix("GET", "/mcp/"),
    }, testMissingHandler);

    const cases = [_]struct { request: []const u8, response: []const u8 }{
        .{ .request = "HEAD /status HTTP/1.1\r\n\r\n", .response = "HTTP/1.1 200 OK\r\ncontent-length: 4\r\n\r\n" },
        .{ .request = "HEAD /status?full=1 HTTP/1.1\r\n\r\n", .response = "HTTP/1.1 200 OK\r\ncontent-length: 4\r\n\r\n" },
        // Non-GET local routes, forwarded routes and unknown paths: the 404
        // head, never a body and never an upstream request.
        .{ .request = "HEAD /mock HTTP/1.1\r\n\r\n", .response = "HTTP/1.1 404 Not Found\r\ncontent-length: 7\r\n\r\n" },
        .{ .request = "HEAD /chat/completions HTTP/1.1\r\n\r\n", .response = "HTTP/1.1 404 Not Found\r\ncontent-length: 7\r\n\r\n" },
        .{ .request = "HEAD /mcp HTTP/1.1\r\n\r\n", .response = "HTTP/1.1 404 Not Found\r\ncontent-length: 7\r\n\r\n" },
        .{ .request = "HEAD /mcp/tools HTTP/1.1\r\n\r\n", .response = "HTTP/1.1 404 Not Found\r\ncontent-length: 7\r\n\r\n" },
        .{ .request = "HEAD /missing HTTP/1.1\r\n\r\n", .response = "HTTP/1.1 404 Not Found\r\ncontent-length: 7\r\n\r\n" },
    };
    for (cases) |case| {
        const request = try http.parseRequest(case.request);
        try std.testing.expect(Router.route(request) == .local);
        const bytes = try Router.dispatch(std.testing.allocator, request, true);
        defer std.testing.allocator.free(bytes);
        try std.testing.expectEqualStrings(case.response, bytes);
    }
}

test "static router classifies local forwarded query and missing routes" {
    const Router = StaticRouter(&.{
        local("GET", "/status", testHandler),
        forwardedChat("POST", "/chat/completions"),
    }, testHandler);

    const local_request = try http.parseRequest("GET /status?full=1 HTTP/1.1\r\n\r\n");
    try std.testing.expect(Router.route(local_request) == .local);

    const forwarded_request = try http.parseRequest("POST /chat/completions HTTP/1.1\r\n\r\n");
    try std.testing.expect(Router.route(forwarded_request) == .forwarded_chat);
    try std.testing.expectError(error.RouteRequiresUpstream, Router.dispatch(std.testing.allocator, forwarded_request, true));

    const missing_request = try http.parseRequest("GET /missing HTTP/1.1\r\n\r\n");
    const result = try Router.dispatch(std.testing.allocator, missing_request, false);
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("ok", result);
}

test "endpoint validation rejects invalid and duplicate declarations" {
    try std.testing.expectError(error.EmptyMethod, validate(&.{local("", "/status", testHandler)}));
    try std.testing.expectError(error.EmptyPath, validate(&.{local("GET", "", testHandler)}));
    try std.testing.expectError(error.PathMustStartWithSlash, validate(&.{local("GET", "status", testHandler)}));
    try std.testing.expectError(error.QueryInPath, validate(&.{local("GET", "/status?full=1", testHandler)}));
    try std.testing.expectError(error.DuplicateRoute, validate(&.{
        local("GET", "/status", testHandler),
        local("GET", "/status", testHandler),
    }));
}

test "prefix validation requires a trailing slash and tolerates exact coexistence" {
    try std.testing.expectError(error.PrefixMustEndWithSlash, validate(&.{forwardedMcpPrefix("POST", "/mcp")}));
    try std.testing.expectError(error.QueryInPath, validate(&.{forwardedMcpPrefix("POST", "/mcp/?x=1")}));
    // Exact and prefix declarations for the same method coexist: they match
    // disjoint path sets (`/mcp` vs `/mcp/{segment}`).
    try validate(&.{
        forwardedMcp("POST", "/mcp"),
        forwardedMcpPrefix("POST", "/mcp/"),
        forwardedMcpPrefix("GET", "/mcp/"),
        forwardedMcpPrefix("DELETE", "/mcp/"),
    });
}

test "static router classifies mcp prefix routes for every method" {
    const Router = StaticRouter(&.{
        forwardedMcp("POST", "/mcp"),
        forwardedMcp("GET", "/mcp"),
        forwardedMcp("DELETE", "/mcp"),
        forwardedMcpPrefix("POST", "/mcp/"),
        forwardedMcpPrefix("GET", "/mcp/"),
        forwardedMcpPrefix("DELETE", "/mcp/"),
    }, testHandler);

    inline for (.{ "POST", "GET", "DELETE" }) |method| {
        const exact = try http.parseRequest(method ++ " /mcp HTTP/1.1\r\n\r\n");
        try std.testing.expect(Router.route(exact) == .forwarded_mcp);
        const prefixed = try http.parseRequest(method ++ " /mcp/tools-server HTTP/1.1\r\n\r\n");
        try std.testing.expect(Router.route(prefixed) == .forwarded_mcp);
        try std.testing.expectError(error.RouteRequiresUpstream, Router.dispatch(std.testing.allocator, exact, true));
        try std.testing.expectError(error.RouteRequiresUpstream, Router.dispatch(std.testing.allocator, prefixed, true));
    }
}

test "static router mcp prefix rules keep exact empty and multi segment 404" {
    const Router = StaticRouter(&.{
        forwardedMcp("POST", "/mcp"),
        forwardedMcpPrefix("POST", "/mcp/"),
    }, testHandler);

    // Exact `/mcp` wins over the prefix declaration.
    const exact = try http.parseRequest("POST /mcp HTTP/1.1\r\n\r\n");
    try std.testing.expect(Router.route(exact) == .forwarded_mcp);
    // `/mcp/` (empty segment) and `/mcp/a/b` (second slash) never match.
    const empty_segment = try http.parseRequest("POST /mcp/ HTTP/1.1\r\n\r\n");
    try std.testing.expect(Router.route(empty_segment) == .local);
    const deep = try http.parseRequest("POST /mcp/a/b HTTP/1.1\r\n\r\n");
    try std.testing.expect(Router.route(deep) == .local);
    // Query is stripped before prefix matching, like exact matching.
    const query = try http.parseRequest("POST /mcp/tools-server?session=1 HTTP/1.1\r\n\r\n");
    try std.testing.expect(Router.route(query) == .forwarded_mcp);
    // A different method on the same path falls through to not_found.
    const wrong_method = try http.parseRequest("PUT /mcp/tools-server HTTP/1.1\r\n\r\n");
    try std.testing.expect(Router.route(wrong_method) == .local);
}
