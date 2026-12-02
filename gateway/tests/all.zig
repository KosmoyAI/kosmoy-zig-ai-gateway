const std = @import("std");
const linux = std.os.linux;

const kosmoy = @import("kosmoy-gateway");
// `-Dslow-tests` build option; see AGENTS.md.
const test_options = @import("test_options");

fn emptyTestCatalog() !*kosmoy.catalog.Catalog {
    const builder = try kosmoy.catalog.CatalogBuilder.init(std.testing.allocator);
    defer builder.deinit();
    return builder.finish();
}

// Test convenience: either an explicit remote list, or one direct remote whose
// identity is the model name (the pre-remotes singular test shorthand).
const TestModel = struct {
    name: []const u8,
    upstream_model: []const u8 = "",
    provider_account_id: []const u8 = "",
    remotes: ?[]const kosmoy.catalog.ModelRemoteRoute = null,
    evaluator: ?kosmoy.catalog.ModelEvaluator = null,
};

fn buildTestCatalog(
    provider_id: []const u8,
    provider_type: []const u8,
    provider_name: []const u8,
    provider_config: []const u8,
    models: []const TestModel,
) !*kosmoy.catalog.Catalog {
    const builder = try kosmoy.catalog.CatalogBuilder.init(std.testing.allocator);
    defer builder.deinit();
    const account = try kosmoy.provider.buildAccount(
        std.testing.allocator,
        provider_id,
        provider_type,
        provider_name,
        provider_config,
    );
    // The catalog rejects a remote whose telemetry identity does not match its
    // provider's upstream protocol, so the shorthand remote follows the account.
    const anthropic = kosmoy.provider.upstreamProtocolOf(account.serving.wire_format) == .anthropic_messages;
    try builder.addProvider(account);
    for (models) |model| {
        if (model.remotes) |remotes| {
            try builder.addModel(.{ .name = model.name, .remotes = remotes, .evaluator = model.evaluator });
        } else {
            var remote: kosmoy.catalog.ModelRemoteRoute = .{ .id = model.name, .provider_account_id = model.provider_account_id, .upstream_model = model.upstream_model, .position = 0, .api_surface = "openai_chat", .usage_dialect = "openai_chat.v1", .pricing_calculator = "openai_chat.v1" };
            if (anthropic) {
                remote.api_surface = "anthropic_messages";
                remote.usage_dialect = "anthropic_messages.v1";
                remote.pricing_calculator = "anthropic_messages.v1";
            }
            try builder.addModel(.{ .name = model.name, .remotes = &.{remote}, .evaluator = model.evaluator });
        }
    }
    return builder.finish();
}

// Catalog with exactly one compiled MCP server granted to the fixture gateway.
fn buildTestMcpCatalog(mcp_name: []const u8, upstream_url: []const u8) !*kosmoy.catalog.Catalog {
    const builder = try kosmoy.catalog.CatalogBuilder.init(std.testing.allocator);
    defer builder.deinit();
    try builder.addMcp(.{
        .name = mcp_name,
        .upstream_url = upstream_url,
        .auth_header_line = "authorization: Bearer mcp-forward-key",
    });
    return builder.finish();
}

test "exact catalog generations keep tracked live bytes bounded across publications" {
    var tracking = kosmoy.debug.memory.Tracking.init(std.testing.allocator);
    const allocator = tracking.allocator();
    const initial = try kosmoy.catalog.initFixture(allocator);
    const manager = try kosmoy.runtime_state.RuntimeManager.init(allocator, initial);

    const active_bytes = tracking.stats.live_bytes.load(.seq_cst);
    for (0..100) |_| {
        var staged = try manager.stage(try kosmoy.catalog.initFixture(allocator));
        manager.publish(&staged);
        try std.testing.expectEqual(active_bytes, tracking.stats.live_bytes.load(.seq_cst));
    }

    const retained = manager.currentHandle();
    var staged = try manager.stage(try kosmoy.catalog.initFixture(allocator));
    manager.publish(&staged);
    const overlapping_bytes = tracking.stats.live_bytes.load(.seq_cst);
    try std.testing.expect(overlapping_bytes > active_bytes);
    retained.deinit();
    try std.testing.expectEqual(active_bytes, tracking.stats.live_bytes.load(.seq_cst));
    std.debug.print("catalog tracked bytes: active={} overlap={} released={}\n", .{ active_bytes, overlapping_bytes, tracking.stats.live_bytes.load(.seq_cst) });

    manager.destroy();
    try std.testing.expectEqual(@as(usize, 0), tracking.stats.live_bytes.load(.seq_cst));
}

test "shard local authentication performs no heap allocation" {
    var registry = kosmoy.runtime_state.Registry.init(std.testing.allocator);
    defer registry.deinit();
    const gateway = try kosmoy.runtime_state.VirtualGateway.create(std.testing.allocator, "gateway-1", "Gateway");
    try gateway.addCredential("credential-1", "Credential");
    try registry.install(gateway);
    const publisher = try kosmoy.runtime_state.AuthPublisher.create(std.testing.allocator, &registry, 1);
    defer publisher.destroy();
    const service = try kosmoy.security.Service.init("0123456789abcdef0123456789abcdef");
    const token = try service.issue(std.testing.allocator, "credential-1", "gateway-1");
    defer std.testing.allocator.free(token);
    const request_bytes = try std.fmt.allocPrint(std.testing.allocator, "POST /chat/completions HTTP/1.1\r\nAuthorization: Bearer {s}\r\n\r\n", .{token});
    defer std.testing.allocator.free(request_bytes);
    const request = try kosmoy.http.parseRequest(request_bytes);
    var tracking = kosmoy.debug.memory.Tracking.init(std.testing.allocator);
    _ = tracking.allocator();
    const before = tracking.stats.total_allocated.load(.seq_cst);
    const authenticator = kosmoy.security.auth.Authenticator{ .jwt_service = service, .slot = publisher.slot(0) };
    const authenticated = try authenticator.authenticate(std.testing.allocator, request, .bearer);
    authenticated.handle.deinit();
    std.testing.allocator.free(authenticated.credential_id);
    try std.testing.expectEqual(before, tracking.stats.total_allocated.load(.seq_cst));
}

const TestGatewayFixture = struct {
    const gateway_id = "test-gateway";
    const credential_id = "test-credential";
    const test_secret = "0123456789abcdef0123456789abcdef";

    registry: kosmoy.runtime_state.Registry,
    service: kosmoy.security.Service,

    fn init(catalog: *const kosmoy.catalog.Catalog) !TestGatewayFixture {
        var fixture = TestGatewayFixture{
            .registry = kosmoy.runtime_state.Registry.init(std.testing.allocator),
            .service = try kosmoy.security.Service.init(test_secret),
        };
        errdefer fixture.registry.deinit();

        const gateway = try kosmoy.runtime_state.VirtualGateway.create(std.testing.allocator, gateway_id, "Test Gateway");
        errdefer gateway.deinit();
        for (catalog.models()) |*model| try gateway.addModel(model);
        for (catalog.mcps()) |*mcp| try gateway.addMcp(mcp);
        try gateway.addCredential(credential_id, "Test Credential");
        try fixture.registry.install(gateway);
        return fixture;
    }

    fn deinit(self: *TestGatewayFixture) void {
        self.registry.deinit();
    }

    fn authenticator(self: *TestGatewayFixture) kosmoy.security.auth.Authenticator {
        return .{ .jwt_service = self.service, .registry = &self.registry };
    }

    fn issueToken(self: *TestGatewayFixture) ![]u8 {
        const header = try encodeJwtSegment("{\"alg\":\"HS256\",\"typ\":\"JWT\"}");
        defer std.testing.allocator.free(header);
        const claims = try encodeJwtSegment("{\"iss\":\"kosmoy-gateway\",\"aud\":\"kosmoy-gateway-chat\",\"sub\":\"test-credential\",\"vgw\":\"test-gateway\"}");
        defer std.testing.allocator.free(claims);
        const signing_input = try std.fmt.allocPrint(std.testing.allocator, "{s}.{s}", .{ header, claims });
        defer std.testing.allocator.free(signing_input);

        const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
        var signature: [Hmac.mac_length]u8 = undefined;
        var mac = Hmac.init(self.service.secret);
        mac.update(signing_input);
        mac.final(&signature);
        const encoded_signature = try encodeJwtSegment(&signature);
        defer std.testing.allocator.free(encoded_signature);
        return std.fmt.allocPrint(std.testing.allocator, "{s}.{s}", .{ signing_input, encoded_signature });
    }

    fn authenticate(self: *TestGatewayFixture) !kosmoy.runtime_state.Handle {
        return self.registry.authenticate(gateway_id, credential_id) orelse error.TestGatewayAuthenticationFailed;
    }

    fn acquire(self: *TestGatewayFixture) !kosmoy.runtime_state.Handle {
        return self.registry.acquire(gateway_id) orelse error.TestGatewayNotFound;
    }
};

fn encodeJwtSegment(bytes: []const u8) ![]u8 {
    const encoder = std.base64.url_safe_no_pad.Encoder;
    const encoded = try std.testing.allocator.alloc(u8, encoder.calcSize(bytes.len));
    _ = encoder.encode(encoded, bytes);
    return encoded;
}

const ForwardedChatPreparation = @typeInfo(@typeInfo(@TypeOf(kosmoy.api.router.prepareForwardedChat)).@"fn".return_type.?).error_union.payload;

fn prepareTestForwardedChat(fixture: *TestGatewayFixture, body: []u8, keep_alive: bool) anyerror!ForwardedChatPreparation {
    const gateway = try fixture.acquire();
    defer gateway.deinit();
    return kosmoy.api.router.prepareForwardedChat(std.testing.allocator, gateway, body, keep_alive);
}

const ForwardedMessagesPreparation = @typeInfo(@typeInfo(@TypeOf(kosmoy.api.router.prepareForwardedMessages)).@"fn".return_type.?).error_union.payload;

fn prepareTestForwardedMessages(fixture: *TestGatewayFixture, body: []u8, keep_alive: bool) anyerror!ForwardedMessagesPreparation {
    const gateway = try fixture.acquire();
    defer gateway.deinit();
    return kosmoy.api.router.prepareForwardedMessages(std.testing.allocator, gateway, body, keep_alive);
}

fn testContext(request_id: u64, preparer_id: u16, shard_id: u16, session_id: u64, keep_alive: bool) kosmoy.net.Server.RequestContext {
    return .{
        .token = .{ .request_id = request_id, .preparer_id = preparer_id },
        .shard_id = shard_id,
        .session_id = session_id,
        .keep_alive = keep_alive,
    };
}

test "http waits for full headers" {
    try std.testing.expectEqual(@as(?kosmoy.http.ParsedRequest, null), try kosmoy.http.parse("GET / HTTP/1.1\r\n"));
}

test "http parses keep alive get" {
    const parsed = (try kosmoy.http.parse("GET / HTTP/1.1\r\nHost: x\r\n\r\n")).?;
    try std.testing.expectEqual(@as(usize, 27), parsed.frame_len);
    try std.testing.expectEqual(@as(usize, 27), parsed.body_offset);
    try std.testing.expect(parsed.keep_alive);
    try std.testing.expectEqualStrings("GET", parsed.request.method);
    try std.testing.expectEqualStrings("/", parsed.request.path);
}

test "http parses request without headers" {
    const parsed = (try kosmoy.http.parse("GET / HTTP/1.1\r\n\r\n")).?;
    try std.testing.expectEqual(@as(usize, 18), parsed.frame_len);
    try std.testing.expect(parsed.keep_alive);
}

test "http parses content length and close" {
    const parsed = (try kosmoy.http.parse("POST / HTTP/1.1\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhelloextra")).?;
    try std.testing.expectEqual(@as(usize, 62), parsed.frame_len);
    try std.testing.expectEqualStrings("hello", parsed.request.body);
    try std.testing.expect(!parsed.keep_alive);
}

test "http preserves header and body limits" {
    const oversized_head = try std.testing.allocator.alloc(u8, kosmoy.http.max_header_bytes + 1);
    defer std.testing.allocator.free(oversized_head);
    @memset(oversized_head, 'x');
    try std.testing.expectError(error.RequestTooLarge, kosmoy.http.parse(oversized_head));

    var request_buffer: [128]u8 = undefined;
    const oversized_body = try std.fmt.bufPrint(&request_buffer, "POST / HTTP/1.1\r\nContent-Length: {}\r\n\r\n", .{kosmoy.http.max_body_bytes + 1});
    try std.testing.expectError(error.RequestTooLarge, kosmoy.http.parse(oversized_body));
}

test "http rejects malformed header lines" {
    const requests = [_][]const u8{
        "GET / HTTP/1.1\r\nMissing-Colon\r\n\r\n",
        "GET / HTTP/1.1\r\n Host: x\r\n\r\n",
        "GET / HTTP/1.1\r\nBad Name: x\r\n\r\n",
        "GET / HTTP/1.1\r\n: x\r\n\r\n",
    };
    for (requests) |request| try std.testing.expectError(error.InvalidRequest, kosmoy.http.parse(request));
}

test "http rejects unsupported versions" {
    try std.testing.expectError(error.InvalidRequest, kosmoy.http.parse("GET / HTTP/2.0\r\n\r\n"));
    try std.testing.expectError(error.InvalidRequest, kosmoy.http.parseRequest("GET / HTTP/0.9\r\n\r\n"));
}

test "http rejects duplicate content length" {
    try std.testing.expectError(error.InvalidRequest, kosmoy.http.parse("POST / HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 1\r\n\r\nx"));
    try std.testing.expectError(error.InvalidRequest, kosmoy.http.parse("POST / HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\nxx"));
}

test "http rejects transfer encoding and content length combinations" {
    try std.testing.expectError(error.InvalidRequest, kosmoy.http.parse("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"));
    try std.testing.expectError(error.InvalidRequest, kosmoy.http.parse("POST / HTTP/1.1\r\nContent-Length: 1\r\nTransfer-Encoding: identity\r\n\r\nx"));
}

test "preparation pool teardown frees queued job payloads" {
    const catalog = try emptyTestCatalog();
    defer catalog.destroy();
    var gateway = try TestGatewayFixture.init(catalog);
    defer gateway.deinit();
    var pool = try kosmoy.net.Server.PreparationPool.init(std.testing.allocator, .{ .preparation_worker_count = 1, .shard_count = 0 }, kosmoy.api.router.forwardedChatPreparer());
    const body = try std.testing.allocator.dupe(u8, "queued");
    _ = try pool.submit(.{ .shard_id = 0, .session_id = 1, .gateway = try gateway.authenticate(), .body = .fromAllocation(body), .keep_alive = false });
    pool.deinit();
}

test "cancel removes a queued start before a worker runs" {
    const catalog = try emptyTestCatalog();
    defer catalog.destroy();
    var gateway = try TestGatewayFixture.init(catalog);
    defer gateway.deinit();
    var pool = try kosmoy.net.Server.PreparationPool.init(std.testing.allocator, .{ .preparation_worker_count = 1, .shard_count = 0 }, kosmoy.api.router.forwardedChatPreparer());
    defer pool.deinit();
    const token = try pool.submit(.{
        .shard_id = 0,
        .session_id = 1,
        .gateway = try gateway.acquire(),
        .body = .fromAllocation(try std.testing.allocator.dupe(u8, "queued")),
        .keep_alive = false,
    });
    pool.cancel(token);
}

test "submit consumes payload when the pool is stopped" {
    const catalog = try emptyTestCatalog();
    defer catalog.destroy();
    var gateway = try TestGatewayFixture.init(catalog);
    defer gateway.deinit();
    var pool = try kosmoy.net.Server.PreparationPool.init(std.testing.allocator, .{ .preparation_worker_count = 1, .shard_count = 0 }, kosmoy.api.router.forwardedChatPreparer());
    defer pool.deinit();
    pool.stopAndJoin();
    try std.testing.expectError(error.SchedulerStopped, pool.submit(.{
        .shard_id = 0,
        .session_id = 1,
        .gateway = try gateway.acquire(),
        .body = .fromAllocation(try std.testing.allocator.dupe(u8, "owned")),
        .keep_alive = false,
    }));
}

test "preparation pool cleanly stops idle workers" {
    const catalog = try emptyTestCatalog();
    defer catalog.destroy();
    var pool = try kosmoy.net.Server.PreparationPool.init(std.testing.allocator, .{ .preparation_worker_count = 2, .shard_count = 0 }, kosmoy.api.router.forwardedChatPreparer());
    defer pool.deinit();
    try pool.start();
    pool.stopAndJoin();
}

test "http parses request without parsing body" {
    const request = try kosmoy.http.parseRequest("POST /v1/chat HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n\r\nhello");

    try std.testing.expectEqualStrings("POST", request.method);
    try std.testing.expectEqualStrings("/v1/chat", request.path);
    try std.testing.expectEqualStrings("HTTP/1.1", request.version);
    try std.testing.expectEqualStrings("hello", request.body);

    var headers = request.headerIterator();
    const host = (try headers.next()).?;
    try std.testing.expectEqualStrings("Host", host.name);
    try std.testing.expectEqualStrings("x", host.value);
    const content_length = (try headers.next()).?;
    try std.testing.expectEqualStrings("Content-Length", content_length.name);
    try std.testing.expectEqualStrings("5", content_length.value);
    try std.testing.expectEqual(@as(?kosmoy.http.Header, null), try headers.next());
}

test "endpoints routes status endpoint" {
    const response = try kosmoy.api.router.handle(std.testing.allocator, "GET /status HTTP/1.1\r\n\r\n", true);
    defer std.testing.allocator.free(response);

    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "connection: keep-alive") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "{\"status\":\"ok\"}") != null);
}

test "forwarded chat route is not callable as a local handler" {
    const status_request = try kosmoy.http.parseRequest("GET /status HTTP/1.1\r\n\r\n");
    const status = kosmoy.api.router.route(status_request);
    try std.testing.expect(status == .local);

    const chat_request = try kosmoy.http.parseRequest("POST /chat/completions HTTP/1.1\r\nContent-Length: 2\r\n\r\n{}");
    const chat = kosmoy.api.router.route(chat_request);
    try std.testing.expect(chat == .forwarded_chat);
    try std.testing.expectError(error.RouteRequiresUpstream, kosmoy.api.router.handleParsed(std.testing.allocator, chat_request, false));
}

test "messages route is not callable as a local handler" {
    const messages_request = try kosmoy.http.parseRequest("POST /v1/messages HTTP/1.1\r\nContent-Length: 2\r\n\r\n{}");
    const messages = kosmoy.api.router.route(messages_request);
    try std.testing.expect(messages == .forwarded_messages);
    try std.testing.expectError(error.RouteRequiresUpstream, kosmoy.api.router.handleParsed(std.testing.allocator, messages_request, false));
}

test "application routes preserve exact matching and ignore query suffixes" {
    const status_query = try kosmoy.http.parseRequest("GET /status?full=1 HTTP/1.1\r\n\r\n");
    try std.testing.expect(kosmoy.api.router.route(status_query) == .local);

    const chat_query = try kosmoy.http.parseRequest("POST /chat/completions?trace=1 HTTP/1.1\r\nContent-Length: 2\r\n\r\n{}");
    try std.testing.expect(kosmoy.api.router.route(chat_query) == .forwarded_chat);

    const messages_query = try kosmoy.http.parseRequest("POST /v1/messages?trace=1 HTTP/1.1\r\nContent-Length: 2\r\n\r\n{}");
    try std.testing.expect(kosmoy.api.router.route(messages_query) == .forwarded_messages);

    const mismatches = [_][]const u8{
        "get /status HTTP/1.1\r\n\r\n",
        "GET /Status HTTP/1.1\r\n\r\n",
        "GET /status/ HTTP/1.1\r\n\r\n",
        "POST /status HTTP/1.1\r\n\r\n",
        "GET /chat/completions HTTP/1.1\r\n\r\n",
        "GET /v1/messages HTTP/1.1\r\n\r\n",
    };
    for (mismatches) |request_bytes| {
        const response = try kosmoy.api.router.handle(std.testing.allocator, request_bytes, false);
        defer std.testing.allocator.free(response);
        try std.testing.expect(std.mem.startsWith(u8, response, "HTTP/1.1 404 Not Found\r\n"));
    }
}

test "local routes accept HTTP 1.0" {
    const local = try kosmoy.api.router.handle(std.testing.allocator, "GET /status HTTP/1.0\r\n\r\n", false);
    defer std.testing.allocator.free(local);
    try std.testing.expect(std.mem.indexOf(u8, local, "200 OK") != null);
}

const status_head_keep_alive = "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: 15\r\nconnection: keep-alive\r\n\r\n";
const not_found_head_keep_alive = "HTTP/1.1 404 Not Found\r\ncontent-type: application/json\r\ncontent-length: 21\r\nconnection: keep-alive\r\n\r\n";

test "endpoints answer HEAD with the GET head and no body" {
    const status = try kosmoy.api.router.handle(std.testing.allocator, "HEAD /status HTTP/1.1\r\n\r\n", true);
    defer std.testing.allocator.free(status);
    try std.testing.expectEqualStrings(status_head_keep_alive, status);

    for ([_][]const u8{
        "HEAD /missing HTTP/1.1\r\n\r\n",
        "HEAD /chat/completions HTTP/1.1\r\n\r\n",
        "HEAD /v1/messages HTTP/1.1\r\n\r\n",
        "HEAD /mcp HTTP/1.1\r\n\r\n",
        "HEAD /debug/memory HTTP/1.1\r\n\r\n",
    }) |request_bytes| {
        const response = try kosmoy.api.router.handle(std.testing.allocator, request_bytes, true);
        defer std.testing.allocator.free(response);
        try std.testing.expectEqualStrings(not_found_head_keep_alive, response);
    }
}

test "HEAD responses keep a keep-alive connection in sync" {
    const catalog = try emptyTestCatalog();
    defer catalog.destroy();
    var harness: ShardHarness = .{};
    try harness.start(catalog);
    defer harness.stop();

    const client_fd = try connectLocalhost(harness.port);
    defer _ = linux.close(client_fd);
    try writeAll(client_fd, "HEAD /status HTTP/1.1\r\n\r\nHEAD /missing HTTP/1.1\r\n\r\nGET /status HTTP/1.1\r\nConnection: close\r\n\r\n");
    const response = try readUntilClose(client_fd, 2000);
    defer std.testing.allocator.free(response);
    // Each HEAD response ends at its blank line, so the next response starts
    // exactly where a client that skips HEAD bodies expects it.
    try std.testing.expectEqualStrings(
        status_head_keep_alive ++ not_found_head_keep_alive ++
            "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: 15\r\nconnection: close\r\n\r\n{\"status\":\"ok\"}",
        response,
    );
}

test "chat preparation uses the explicitly selected catalog" {
    const catalog = try buildTestCatalog(
        "body-offset",
        "openai_compatible",
        "Body Offset",
        "{\"api_key\":\"test\",\"base_url\":\"https://example.com/v1\"}",
        &.{
            .{ .name = "offset-model", .upstream_model = "offset-model", .provider_account_id = "body-offset" },
            .{ .name = "public-model", .upstream_model = "provider-model", .provider_account_id = "body-offset" },
        },
    );
    defer catalog.destroy();
    var gateway = try TestGatewayFixture.init(catalog);
    defer gateway.deinit();

    const request_body = "{\"model\":\"offset-model\"}";
    const direct_body = try std.testing.allocator.dupe(u8, request_body);
    const direct_body_ptr = direct_body.ptr;
    const direct = try prepareTestForwardedChat(&gateway, direct_body, false);
    switch (direct) {
        .upstream => |prepared| {
            defer prepared.deinit(std.testing.allocator);
            try std.testing.expect(prepared.body.bytes.ptr == direct_body_ptr);
            try std.testing.expect(prepared.operation.url().ptr == catalog.resolveRoute("offset-model").?.remotes[0].provider.chat_url.ptr);
            try std.testing.expect(!prepared.operation.streaming());
        },
        .response => |local| {
            std.testing.allocator.free(local.body);
            return error.UnexpectedResponse;
        },
    }
    const other = try buildTestCatalog(
        "other",
        "openai_compatible",
        "Other",
        "{\"api_key\":\"other\",\"base_url\":\"https://other.example/v1\"}",
        &.{.{ .name = "offset-model", .upstream_model = "offset-model", .provider_account_id = "other" }},
    );
    defer other.destroy();
    var other_gateway = try TestGatewayFixture.init(other);
    defer other_gateway.deinit();
    const selected = try prepareTestForwardedChat(&other_gateway, try std.testing.allocator.dupe(u8, request_body), false);
    switch (selected) {
        .upstream => |prepared| {
            defer prepared.deinit(std.testing.allocator);
            try std.testing.expect(prepared.operation.url().ptr == other.resolveRoute("offset-model").?.remotes[0].provider.chat_url.ptr);
            try std.testing.expect(prepared.operation.url().ptr != catalog.resolveRoute("offset-model").?.remotes[0].provider.chat_url.ptr);
        },
        .response => |local| {
            std.testing.allocator.free(local.body);
            return error.UnexpectedResponse;
        },
    }
    const streaming = try prepareTestForwardedChat(&gateway, try std.testing.allocator.dupe(u8, "{\"model\":\"offset-model\",\"stream\":true}"), false);
    switch (streaming) {
        .upstream => |prepared| {
            defer prepared.deinit(std.testing.allocator);
            try std.testing.expect(prepared.operation.streaming());
        },
        .response => |local| {
            std.testing.allocator.free(local.body);
            return error.UnexpectedResponse;
        },
    }
    const invalid_stream = try prepareTestForwardedChat(&gateway, try std.testing.allocator.dupe(u8, "{\"model\":\"offset-model\",\"stream\":\"yes\"}"), false);
    switch (invalid_stream) {
        .response => |local| {
            defer std.testing.allocator.free(local.body);
            try std.testing.expect(std.mem.indexOf(u8, local.body, "400 Bad Request") != null);
        },
        .upstream => |prepared| {
            prepared.deinit(std.testing.allocator);
            return error.UnexpectedUpstreamDispatch;
        },
    }

    const alias_body = try std.testing.allocator.dupe(u8, "{\"model\":\"public-model\",\"nested\":{\"model\":\"unchanged\"}}");
    const alias = try prepareTestForwardedChat(&gateway, alias_body, false);
    switch (alias) {
        .upstream => |prepared| {
            defer prepared.deinit(std.testing.allocator);
            try std.testing.expect(prepared.body.bytes.ptr == prepared.body.allocation.ptr);
            try std.testing.expect(prepared.body.bytes.len <= prepared.body.allocation.len);
            try std.testing.expect(std.mem.indexOf(u8, prepared.body.bytes, "\"model\":\"provider-model\"") != null);
            try std.testing.expect(std.mem.indexOf(u8, prepared.body.bytes, "\"model\":\"unchanged\"") != null);
        },
        .response => |local| {
            std.testing.allocator.free(local.body);
            return error.UnexpectedResponse;
        },
    }
}

test "chat preparation resolves a concrete model remote before rewriting" {
    const catalog = try buildTestCatalog(
        "remote-provider",
        "openai_compatible",
        "Remote Provider",
        "{\"api_key\":\"test\",\"base_url\":\"https://example.com/v1\"}",
        &.{.{ .name = "public-model", .remotes = &.{
            .{ .id = "primary", .provider_account_id = "remote-provider", .upstream_model = "provider-primary", .position = 0, .api_surface = "openai_chat", .usage_dialect = "openai_chat.v1", .pricing_calculator = "openai_chat.v1" },
            .{ .id = "secondary", .provider_account_id = "remote-provider", .upstream_model = "provider-secondary", .position = 1, .api_surface = "openai_chat", .usage_dialect = "openai_chat.v1", .pricing_calculator = "openai_chat.v1" },
        }, .evaluator = .priority }},
    );
    defer catalog.destroy();
    const model = catalog.resolveRoute("public-model").?;
    model.remotes[0].status().reachable.store(false, .release);
    model.remotes[0].status().last_updated.store(std.math.maxInt(i64), .release);
    var gateway = try TestGatewayFixture.init(catalog);
    defer gateway.deinit();

    const outcome = try prepareTestForwardedChat(&gateway, try std.testing.allocator.dupe(u8, "{\"model\":\"public-model\"}"), false);
    switch (outcome) {
        .upstream => |prepared| {
            defer prepared.deinit(std.testing.allocator);
            try std.testing.expectEqualStrings("secondary", prepared.operation.model.target.remote_id);
            try std.testing.expect(std.mem.indexOf(u8, prepared.body.bytes, "provider-secondary") != null);
        },
        .response => |local| {
            std.testing.allocator.free(local.body);
            return error.UnexpectedResponse;
        },
    }
}

// One OpenAI-compatible model with remotes `primary` then `secondary`.
fn buildTwoRemoteCatalog(evaluator: kosmoy.catalog.ModelEvaluator) !*kosmoy.catalog.Catalog {
    return buildTestCatalog(
        "remote-provider",
        "openai_compatible",
        "Remote Provider",
        "{\"api_key\":\"test\",\"base_url\":\"https://example.com/v1\"}",
        &.{.{ .name = "public-model", .remotes = &.{
            .{ .id = "primary", .provider_account_id = "remote-provider", .upstream_model = "provider-primary", .position = 0, .api_surface = "openai_chat", .usage_dialect = "openai_chat.v1", .pricing_calculator = "openai_chat.v1" },
            .{ .id = "secondary", .provider_account_id = "remote-provider", .upstream_model = "provider-secondary", .position = 1, .api_surface = "openai_chat", .usage_dialect = "openai_chat.v1", .pricing_calculator = "openai_chat.v1" },
        }, .evaluator = evaluator }},
    );
}

// Prepares one chat request that must reach the upstream path; the caller
// owns the returned request.
fn prepareTestUpstreamChat(gateway: *TestGatewayFixture) !kosmoy.upstream.messages.PreparedRequest {
    const outcome = try prepareTestForwardedChat(gateway, try std.testing.allocator.dupe(u8, "{\"model\":\"public-model\"}"), false);
    return switch (outcome) {
        .upstream => |prepared| prepared,
        .response => |local| {
            std.testing.allocator.free(local.body);
            return error.UnexpectedResponse;
        },
    };
}

// Seconds on the clock remote selection uses, minus `ago`.
fn statusSecondsAgo(ago: i64) i64 {
    return @as(i64, @intCast(monotonicNs() / std.time.ns_per_s)) - ago;
}

test "a probe reserved by a request disposed before the transport is released" {
    const catalog = try buildTwoRemoteCatalog(.priority);
    defer catalog.destroy();
    const primary = catalog.resolveRoute("public-model").?.remotes[0].status();
    // The primary failed long enough ago for its recovery probe to be due.
    primary.completeTransportFailure(statusSecondsAgo(60));
    var gateway = try TestGatewayFixture.init(catalog);
    defer gateway.deinit();

    const probe = try prepareTestUpstreamChat(&gateway);
    try std.testing.expectEqualStrings("primary", probe.operation.model.target.remote_id);
    try std.testing.expect(probe.operation.model.holds_probe);
    try std.testing.expect(primary.probe_reserved.load(.acquire));
    // Client disconnect while pending, pending overflow, a stale prepared
    // start and a rejected transport add all dispose of the request through
    // its destructor before any transfer exists.
    probe.deinit(std.testing.allocator);
    try std.testing.expect(!primary.probe_reserved.load(.acquire));

    // The primary is probed again rather than excluded for good.
    const retry = try prepareTestUpstreamChat(&gateway);
    defer retry.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("primary", retry.operation.model.target.remote_id);
    try std.testing.expect(retry.operation.model.holds_probe);
}

test "a protocol mismatch after remote selection releases the reserved probe" {
    const catalog = try buildTwoRemoteCatalog(.priority);
    defer catalog.destroy();
    const primary = catalog.resolveRoute("public-model").?.remotes[0].status();
    primary.completeTransportFailure(statusSecondsAgo(60));
    var gateway = try TestGatewayFixture.init(catalog);
    defer gateway.deinit();

    // An Anthropic-protocol request for an OpenAI model is a local 400 after
    // selection already reserved the primary's probe.
    const outcome = try prepareTestForwardedMessages(&gateway, try std.testing.allocator.dupe(u8, "{\"model\":\"public-model\"}"), false);
    switch (outcome) {
        .upstream => |prepared| {
            prepared.deinit(std.testing.allocator);
            return error.UnexpectedUpstream;
        },
        .response => |local| std.testing.allocator.free(local.body),
    }
    try std.testing.expect(!primary.probe_reserved.load(.acquire));

    const retry = try prepareTestUpstreamChat(&gateway);
    defer retry.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("primary", retry.operation.model.target.remote_id);
}

test "a request that does not own the probe never releases another request's probe" {
    const catalog = try buildTwoRemoteCatalog(.priority);
    defer catalog.destroy();
    const primary = catalog.resolveRoute("public-model").?.remotes[0].status();
    var gateway = try TestGatewayFixture.init(catalog);
    defer gateway.deinit();

    // Routed while the primary was healthy: no probe.
    const routine = try prepareTestUpstreamChat(&gateway);
    try std.testing.expectEqualStrings("primary", routine.operation.model.target.remote_id);
    try std.testing.expect(!routine.operation.model.holds_probe);
    // The primary then fails and a later request takes its recovery probe.
    primary.completeTransportFailure(statusSecondsAgo(60));
    const probe = try prepareTestUpstreamChat(&gateway);
    try std.testing.expect(probe.operation.model.holds_probe);

    // The earlier request ends without owning the probe: the reservation
    // stays, so a third request still falls back instead of probing too.
    routine.deinit(std.testing.allocator);
    try std.testing.expect(primary.probe_reserved.load(.acquire));
    const fallback = try prepareTestUpstreamChat(&gateway);
    try std.testing.expectEqualStrings("secondary", fallback.operation.model.target.remote_id);
    try std.testing.expect(!fallback.operation.model.holds_probe);
    fallback.deinit(std.testing.allocator);
    try std.testing.expect(primary.probe_reserved.load(.acquire));

    probe.deinit(std.testing.allocator);
    try std.testing.expect(!primary.probe_reserved.load(.acquire));
}

test "the priority evaluator re-probes a quota-exhausted remote" {
    const catalog = try buildTwoRemoteCatalog(.priority);
    defer catalog.destroy();
    const primary = catalog.resolveRoute("public-model").?.remotes[0].status();
    // One definitive insufficient_quota 429 long enough ago for the probe.
    primary.completeHttp(429, true, 1000, statusSecondsAgo(60));
    var gateway = try TestGatewayFixture.init(catalog);
    defer gateway.deinit();

    const probe = try prepareTestUpstreamChat(&gateway);
    defer probe.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("primary", probe.operation.model.target.remote_id);
    try std.testing.expect(probe.operation.model.holds_probe);
    const concurrent = try prepareTestUpstreamChat(&gateway);
    defer concurrent.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("secondary", concurrent.operation.model.target.remote_id);
}

test "messages preparation uses the explicitly selected catalog" {
    const catalog = try buildTestCatalog(
        "anthropic-offset",
        "anthropic_compatible",
        "Anthropic Body Offset",
        "{\"api_key\":\"test\",\"base_url\":\"https://api.deepseek.com/anthropic\"}",
        &.{
            .{ .name = "offset-model", .upstream_model = "offset-model", .provider_account_id = "anthropic-offset" },
            .{ .name = "public-model", .upstream_model = "provider-model", .provider_account_id = "anthropic-offset" },
        },
    );
    defer catalog.destroy();
    var gateway = try TestGatewayFixture.init(catalog);
    defer gateway.deinit();

    const request_body = "{\"model\":\"offset-model\",\"max_tokens\":100}";
    const direct_body = try std.testing.allocator.dupe(u8, request_body);
    const direct_body_ptr = direct_body.ptr;
    const direct = try prepareTestForwardedMessages(&gateway, direct_body, false);
    switch (direct) {
        .upstream => |prepared| {
            defer prepared.deinit(std.testing.allocator);
            try std.testing.expect(prepared.body.bytes.ptr == direct_body_ptr);
            try std.testing.expect(prepared.operation.url().ptr == catalog.resolveRoute("offset-model").?.remotes[0].provider.chat_url.ptr);
            try std.testing.expectEqualStrings("https://api.deepseek.com/anthropic/v1/messages", prepared.operation.url());
            try std.testing.expectEqualStrings("x-api-key: test", prepared.operation.authHeaderLine());
            try std.testing.expectEqualStrings("anthropic-version: 2023-06-01", prepared.operation.extraHeaderLine());
            try std.testing.expectEqual(@as(kosmoy.provider.UpstreamProtocol, .anthropic_messages), prepared.upstream_protocol);
            try std.testing.expect(!prepared.operation.streaming());
        },
        .response => |local| {
            std.testing.allocator.free(local.body);
            return error.UnexpectedResponse;
        },
    }
    const other = try buildTestCatalog(
        "anthropic-other",
        "anthropic_compatible",
        "Other",
        "{\"api_key\":\"other\",\"base_url\":\"https://other.example/anthropic\"}",
        &.{.{ .name = "offset-model", .upstream_model = "offset-model", .provider_account_id = "anthropic-other" }},
    );
    defer other.destroy();
    var other_gateway = try TestGatewayFixture.init(other);
    defer other_gateway.deinit();
    const selected = try prepareTestForwardedMessages(&other_gateway, try std.testing.allocator.dupe(u8, request_body), false);
    switch (selected) {
        .upstream => |prepared| {
            defer prepared.deinit(std.testing.allocator);
            try std.testing.expect(prepared.operation.url().ptr == other.resolveRoute("offset-model").?.remotes[0].provider.chat_url.ptr);
            try std.testing.expect(prepared.operation.url().ptr != catalog.resolveRoute("offset-model").?.remotes[0].provider.chat_url.ptr);
        },
        .response => |local| {
            std.testing.allocator.free(local.body);
            return error.UnexpectedResponse;
        },
    }
    const streaming = try prepareTestForwardedMessages(&gateway, try std.testing.allocator.dupe(u8, "{\"model\":\"offset-model\",\"stream\":true,\"max_tokens\":10}"), false);
    switch (streaming) {
        .upstream => |prepared| {
            defer prepared.deinit(std.testing.allocator);
            try std.testing.expect(prepared.operation.streaming());
        },
        .response => |local| {
            std.testing.allocator.free(local.body);
            return error.UnexpectedResponse;
        },
    }
    const invalid_stream = try prepareTestForwardedMessages(&gateway, try std.testing.allocator.dupe(u8, "{\"model\":\"offset-model\",\"stream\":\"yes\"}"), false);
    switch (invalid_stream) {
        .response => |local| {
            defer std.testing.allocator.free(local.body);
            try std.testing.expect(std.mem.indexOf(u8, local.body, "400 Bad Request") != null);
            try std.testing.expect(std.mem.indexOf(u8, local.body, "\"type\":\"invalid_request_error\"") != null);
            try std.testing.expect(std.mem.indexOf(u8, local.body, "optional boolean stream field") != null);
        },
        .upstream => |prepared| {
            prepared.deinit(std.testing.allocator);
            return error.UnexpectedUpstreamDispatch;
        },
    }

    const unknown_body = try std.testing.allocator.dupe(u8, "{\"model\":\"missing-model\"}");
    const unknown = try prepareTestForwardedMessages(&gateway, unknown_body, false);
    switch (unknown) {
        .response => |local| {
            defer std.testing.allocator.free(local.body);
            try std.testing.expect(std.mem.indexOf(u8, local.body, "404 Not Found") != null);
            try std.testing.expect(std.mem.indexOf(u8, local.body, "\"type\":\"not_found_error\"") != null);
            try std.testing.expect(std.mem.indexOf(u8, local.body, "\"message\":\"model not found\"") != null);
        },
        .upstream => |prepared| {
            prepared.deinit(std.testing.allocator);
            return error.UnexpectedUpstreamDispatch;
        },
    }

    const alias_body = try std.testing.allocator.dupe(u8, "{\"model\":\"public-model\",\"nested\":{\"model\":\"unchanged\"},\"max_tokens\":1}");
    const alias = try prepareTestForwardedMessages(&gateway, alias_body, false);
    switch (alias) {
        .upstream => |prepared| {
            defer prepared.deinit(std.testing.allocator);
            try std.testing.expect(prepared.body.bytes.len <= prepared.body.allocation.len);
            try std.testing.expect(std.mem.indexOf(u8, prepared.body.bytes, "\"model\":\"provider-model\"") != null);
            try std.testing.expect(std.mem.indexOf(u8, prepared.body.bytes, "\"model\":\"unchanged\"") != null);
            try std.testing.expectEqual(@as(kosmoy.provider.UpstreamProtocol, .anthropic_messages), prepared.upstream_protocol);
        },
        .response => |local| {
            std.testing.allocator.free(local.body);
            return error.UnexpectedResponse;
        },
    }
}

test "chat and messages alias preparation owns an escaped replacement after input is overwritten" {
    const openai_catalog = try buildTestCatalog(
        "alias-openai",
        "openai_compatible",
        "Alias OpenAI",
        "{\"api_key\":\"test\",\"base_url\":\"https://example.com/v1\"}",
        &.{.{ .name = "public-escaped", .upstream_model = "provider\\\"model", .provider_account_id = "alias-openai" }},
    );
    defer openai_catalog.destroy();
    var openai_gateway = try TestGatewayFixture.init(openai_catalog);
    defer openai_gateway.deinit();

    const chat_body = try std.testing.allocator.dupe(u8, "{ \"model\" : \"public-escaped\", \"n\": 7 }");
    const chat_result = try prepareTestForwardedChat(&openai_gateway, chat_body, false);
    switch (chat_result) {
        .upstream => |prepared| {
            defer prepared.deinit(std.testing.allocator);
            try std.testing.expectEqualStrings("{ \"model\" : \"provider\\\\\\\"model\", \"n\": 7 }", prepared.body.bytes);
        },
        .response => |local| {
            std.testing.allocator.free(local.body);
            return error.UnexpectedResponse;
        },
    }

    const anthropic_catalog = try buildTestCatalog(
        "alias-anthropic",
        "anthropic_compatible",
        "Alias Anthropic",
        "{\"api_key\":\"test\",\"base_url\":\"https://example.com/anthropic\"}",
        &.{.{ .name = "public-escaped", .upstream_model = "provider\\\"model", .provider_account_id = "alias-anthropic" }},
    );
    defer anthropic_catalog.destroy();
    var anthropic_gateway = try TestGatewayFixture.init(anthropic_catalog);
    defer anthropic_gateway.deinit();
    const messages_body = try std.testing.allocator.dupe(u8, "{\"max_tokens\":1,\"model\":\"public-escaped\",\"nested\":{\"model\":\"keep\"}}");
    const messages_result = try prepareTestForwardedMessages(&anthropic_gateway, messages_body, false);
    switch (messages_result) {
        .upstream => |prepared| {
            defer prepared.deinit(std.testing.allocator);
            try std.testing.expectEqualStrings("{\"max_tokens\":1,\"model\":\"provider\\\\\\\"model\",\"nested\":{\"model\":\"keep\"}}", prepared.body.bytes);
        },
        .response => |local| {
            std.testing.allocator.free(local.body);
            return error.UnexpectedResponse;
        },
    }
}

test "partial vectored output preserves framing and delays credit" {
    var session = kosmoy.net.ClientSession{ .fd = -1 };
    defer session.deinit(std.testing.allocator);
    const body = try std.testing.allocator.dupe(u8, "abc");
    try session.enqueue(std.testing.allocator, .framed(body.len, body));

    var vectors: [8]std.posix.iovec_const = undefined;
    var count = session.outputVectors(&vectors);
    try std.testing.expectEqual(@as(usize, 3), count);
    try std.testing.expectEqualStrings("3\r\n", vectors[0].base[0..vectors[0].len]);
    try std.testing.expectEqualStrings("abc", vectors[1].base[0..vectors[1].len]);
    try std.testing.expectEqualStrings("\r\n", vectors[2].base[0..vectors[2].len]);

    try std.testing.expectEqual(@as(usize, 0), session.consumeOutput(std.testing.allocator, 4).bytes);
    count = session.outputVectors(&vectors);
    try std.testing.expectEqualStrings("bc", vectors[0].base[0..vectors[0].len]);
    try std.testing.expectEqual(@as(usize, 0), session.consumeOutput(std.testing.allocator, 2).bytes);
    const released = session.consumeOutput(std.testing.allocator, 2);
    try std.testing.expectEqual(@as(usize, 3), released.bytes);
    try std.testing.expectEqual(@as(usize, 1), released.chunks);
    try std.testing.expect(session.currentOutput() == null);

    try session.enqueue(std.testing.allocator, .framed(3, try std.testing.allocator.dupe(u8, "one")));
    try session.enqueue(std.testing.allocator, .framed(3, try std.testing.allocator.dupe(u8, "two")));
    const aggregate = session.consumeOutput(std.testing.allocator, 16);
    try std.testing.expectEqual(@as(usize, 6), aggregate.bytes);
    try std.testing.expectEqual(@as(usize, 2), aggregate.chunks);
}

test "bodyless streaming response omits chunk framing and 204/304 omit content length" {
    // RFC 9110: a 204 must not carry Content-Length and a 304 may carry only
    // the 200 length, so neither head carries any body framing.
    inline for (.{ 204, 304 }) |status| {
        inline for (.{ null, "session-1" }) |session_id| {
            const head = try kosmoy.upstream.buildStreamingHead(std.testing.allocator, .{
                .status = status,
                .content_type = .application_json,
                .chunked = false,
                .session_id = session_id,
            }, true);
            defer std.testing.allocator.free(head);
            try std.testing.expect(std.mem.indexOf(u8, head, "transfer-encoding") == null);
            try std.testing.expect(std.ascii.indexOfIgnoreCase(head, "content-length") == null);
            try std.testing.expect(std.mem.endsWith(u8, head, "\r\nconnection: keep-alive\r\n\r\n"));
        }
    }
    // A 205 states its empty body explicitly.
    const reset = try kosmoy.upstream.buildStreamingHead(std.testing.allocator, .{
        .status = 205,
        .content_type = .application_json,
        .chunked = false,
    }, true);
    defer std.testing.allocator.free(reset);
    try std.testing.expect(std.mem.indexOf(u8, reset, "transfer-encoding") == null);
    try std.testing.expect(std.mem.indexOf(u8, reset, "content-length: 0\r\n") != null);
}

test "bodyless buffered 204 omits content length and 205 uses content length zero" {
    const no_content = try kosmoy.upstream.buildBufferedHead(std.testing.allocator, .{
        .status = 204,
        .content_type = .application_json,
        .body = @constCast(&.{}),
        .session_id = "session-1",
    }, true);
    defer std.testing.allocator.free(no_content);
    try std.testing.expectEqualStrings("HTTP/1.1 204 No Content\r\ncontent-type: application/json\r\nmcp-session-id: session-1\r\nconnection: keep-alive\r\n\r\n", no_content);

    const reset = try kosmoy.upstream.buildBufferedHead(std.testing.allocator, .{
        .status = 205,
        .content_type = .application_json,
        .body = @constCast(&.{}),
    }, true);
    defer std.testing.allocator.free(reset);
    try std.testing.expect(std.mem.indexOf(u8, reset, "transfer-encoding") == null);
    try std.testing.expect(std.mem.indexOf(u8, reset, "content-length: 0\r\n") != null);
}

test "endpoints routes chat completions endpoint" {
    var upstream = try MockUpstream.start(1);
    defer upstream.join();

    const base_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/v1", .{upstream.port});
    defer std.testing.allocator.free(base_url);

    const config = try std.fmt.allocPrint(std.testing.allocator, "{{\"api_key\":\"forward-test-key\",\"base_url\":\"{s}\"}}", .{base_url});
    defer std.testing.allocator.free(config);

    const state = try buildTestCatalog("openai_test", "openai", "OpenAI Test", config, &.{.{
        .name = "gpt-4o",
        .upstream_model = "gpt-4o",
        .provider_account_id = "openai_test",
    }});
    defer state.destroy();

    var harness: ShardHarness = .{};
    try harness.start(state);
    defer harness.stop();
    const response = try harnessForward(&harness, "/chat/completions", "{\"model\":\"gpt-4o\"}", "");
    defer std.testing.allocator.free(response);

    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "content-length: 53") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "transfer-encoding") == null);
    try std.testing.expect(std.mem.indexOf(u8, response, "chatcmpl-upstream") != null);

    try std.testing.expect(upstream.saw_chat_path.load(.acquire));
    try std.testing.expect(upstream.saw_auth.load(.acquire));
}

test "chat completions forwards identically on the /v1 alias" {
    const alias = try kosmoy.http.parseRequest("POST /v1/chat/completions?trace=1 HTTP/1.1\r\nContent-Length: 2\r\n\r\n{}");
    try std.testing.expect(kosmoy.api.router.route(alias) == .forwarded_chat);

    var upstream = try MockUpstream.start(2);
    defer upstream.join();
    const base_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/v1", .{upstream.port});
    defer std.testing.allocator.free(base_url);
    const config = try std.fmt.allocPrint(std.testing.allocator, "{{\"api_key\":\"forward-test-key\",\"base_url\":\"{s}\"}}", .{base_url});
    defer std.testing.allocator.free(config);
    const state = try buildTestCatalog("openai_test", "openai", "OpenAI Test", config, &.{.{
        .name = "gpt-4o",
        .upstream_model = "gpt-4o",
        .provider_account_id = "openai_test",
    }});
    defer state.destroy();

    var harness: ShardHarness = .{};
    try harness.start(state);
    defer harness.stop();
    for ([_][]const u8{ "/chat/completions", "/v1/chat/completions" }) |path| {
        const response = try harnessForward(&harness, path, "{\"model\":\"gpt-4o\"}", "");
        defer std.testing.allocator.free(response);
        try std.testing.expect(std.mem.startsWith(u8, response, "HTTP/1.1 200 OK\r\n"));
        try std.testing.expect(std.mem.indexOf(u8, response, "chatcmpl-upstream") != null);
    }
    // Both reached the provider's own chat path with the provider credential.
    try std.testing.expectEqual(@as(usize, 2), upstream.request_count.load(.acquire));
    try std.testing.expect(upstream.saw_chat_path.load(.acquire));
    try std.testing.expect(upstream.saw_auth.load(.acquire));
}

test "endpoints routes anthropic messages endpoint" {
    var upstream = try AnthropicMockUpstream.start(200);
    defer upstream.join();

    const base_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/anthropic", .{upstream.port});
    defer std.testing.allocator.free(base_url);
    const config = try std.fmt.allocPrint(std.testing.allocator, "{{\"api_key\":\"anthropic-forward-key\",\"base_url\":\"{s}\"}}", .{base_url});
    defer std.testing.allocator.free(config);

    const state = try buildTestCatalog("anthropic_test", "anthropic_compatible", "Anthropic Test", config, &.{.{
        .name = "claude-3-5-sonnet",
        .upstream_model = "claude-3-5-sonnet",
        .provider_account_id = "anthropic_test",
    }});
    defer state.destroy();

    var harness: ShardHarness = .{};
    try harness.start(state);
    defer harness.stop();
    const response = try harnessForward(&harness, "/v1/messages", "{\"model\":\"claude-3-5-sonnet\",\"max_tokens\":100}", "");
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "content-length:") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "transfer-encoding") == null);
    try std.testing.expect(std.mem.indexOf(u8, response, "msg_upstream") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "\"input_tokens\":10") != null);

    try std.testing.expect(upstream.saw_messages_path.load(.acquire));
    try std.testing.expect(upstream.saw_x_api_key.load(.acquire));
    try std.testing.expect(upstream.saw_anthropic_version.load(.acquire));
    try std.testing.expect(!upstream.saw_authorization.load(.acquire));
}

fn anthropicForwardCatalog(port: u16) !*kosmoy.catalog.Catalog {
    const base_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/anthropic", .{port});
    defer std.testing.allocator.free(base_url);
    const config = try std.fmt.allocPrint(std.testing.allocator, "{{\"api_key\":\"anthropic-forward-key\",\"base_url\":\"{s}\"}}", .{base_url});
    defer std.testing.allocator.free(config);
    return buildTestCatalog("anthropic_test", "anthropic_compatible", "Anthropic Test", config, &.{.{
        .name = "claude-3-5-sonnet",
        .upstream_model = "claude-3-5-sonnet",
        .provider_account_id = "anthropic_test",
    }});
}

fn harnessRaw(harness: *ShardHarness, request: []const u8) ![]u8 {
    const client_fd = try connectLocalhost(harness.port);
    defer _ = linux.close(client_fd);
    try writeAll(client_fd, request);
    return readUntilClose(client_fd, 8000);
}

const anthropic_test_body = "{\"model\":\"claude-3-5-sonnet\",\"max_tokens\":100}";

test "anthropic messages accepts the gateway key in x-api-key and forwards only the provider key" {
    var upstream = try AnthropicMockUpstream.start(200);
    defer upstream.join();
    const state = try anthropicForwardCatalog(upstream.port);
    defer state.destroy();
    var harness: ShardHarness = .{};
    try harness.start(state);
    defer harness.stop();
    const token = try harness.issueToken();
    defer std.testing.allocator.free(token);

    var request_buffer: [8192]u8 = undefined;
    const request = try std.fmt.bufPrint(&request_buffer, "POST /v1/messages HTTP/1.1\r\nX-Api-Key: {s}\r\nanthropic-version: 2023-06-01\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{s}", .{ token, anthropic_test_body.len, anthropic_test_body });
    const response = try harnessRaw(&harness, request);
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.startsWith(u8, response, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, response, "msg_upstream") != null);
    // The provider saw its own key as the only x-api-key and no
    // Authorization header: the client's key never travels upstream.
    try std.testing.expect(upstream.saw_x_api_key.load(.acquire));
    try std.testing.expect(!upstream.saw_authorization.load(.acquire));
}

test "authorization wins over x-api-key on anthropic messages" {
    var upstream = try AnthropicMockUpstream.start(200);
    defer upstream.join();
    const state = try anthropicForwardCatalog(upstream.port);
    defer state.destroy();
    var harness: ShardHarness = .{};
    try harness.start(state);
    defer harness.stop();
    const token = try harness.issueToken();
    defer std.testing.allocator.free(token);
    var request_buffer: [8192]u8 = undefined;

    // A valid x-api-key does not rescue an invalid Authorization header.
    const rejected = try std.fmt.bufPrint(&request_buffer, "POST /v1/messages HTTP/1.1\r\nAuthorization: Bearer not.a.token\r\nx-api-key: {s}\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{s}", .{ token, anthropic_test_body.len, anthropic_test_body });
    const unauthorized = try harnessRaw(&harness, rejected);
    defer std.testing.allocator.free(unauthorized);
    try std.testing.expect(std.mem.startsWith(u8, unauthorized, "HTTP/1.1 401 Unauthorized\r\n"));

    // A valid Authorization header is used and the x-api-key ignored.
    const accepted = try std.fmt.bufPrint(&request_buffer, "POST /v1/messages HTTP/1.1\r\nx-api-key: sk-ant-environment-key\r\nAuthorization: Bearer {s}\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{s}", .{ token, anthropic_test_body.len, anthropic_test_body });
    const response = try harnessRaw(&harness, accepted);
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.startsWith(u8, response, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(upstream.saw_x_api_key.load(.acquire));
    try std.testing.expect(!upstream.saw_authorization.load(.acquire));
}

test "x-api-key is rejected off the anthropic route and when repeated" {
    const catalog = try emptyTestCatalog();
    defer catalog.destroy();
    var harness: ShardHarness = .{};
    try harness.start(catalog);
    defer harness.stop();
    const token = try harness.issueToken();
    defer std.testing.allocator.free(token);
    var request_buffer: [8192]u8 = undefined;

    // An authenticated request against the empty catalog would get a 404;
    // the 401 shows the key itself was refused.
    const requests = [_]struct { head: []const u8, repeat: bool }{
        .{ .head = "POST /chat/completions HTTP/1.1\r\n", .repeat = false },
        .{ .head = "POST /v1/chat/completions HTTP/1.1\r\n", .repeat = false },
        .{ .head = "POST /mcp/tools HTTP/1.1\r\n", .repeat = false },
        .{ .head = "POST /v1/messages HTTP/1.1\r\n", .repeat = true },
    };
    for (requests) |case| {
        const extra: []const u8 = if (case.repeat) token else "";
        const request = try std.fmt.bufPrint(&request_buffer, "{s}x-api-key: {s}\r\n{s}{s}{s}Connection: close\r\nContent-Length: 2\r\n\r\n{{}}", .{
            case.head,
            token,
            if (case.repeat) "x-api-key: " else "",
            extra,
            if (case.repeat) "\r\n" else "",
        });
        const response = try harnessRaw(&harness, request);
        defer std.testing.allocator.free(response);
        try std.testing.expect(std.mem.startsWith(u8, response, "HTTP/1.1 401 Unauthorized\r\n"));
    }
}

test "messages endpoint forwards client anthropic-beta and anthropic-version but never authorization" {
    var upstream = try CaptureUpstream.start("HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: 2\r\nconnection: close\r\n\r\n{}");
    defer upstream.deinit();

    const base_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/anthropic", .{upstream.port});
    defer std.testing.allocator.free(base_url);
    const config = try std.fmt.allocPrint(std.testing.allocator, "{{\"api_key\":\"anthropic-forward-key\",\"base_url\":\"{s}\"}}", .{base_url});
    defer std.testing.allocator.free(config);
    const state = try buildTestCatalog("anthropic_beta", "anthropic_compatible", "Anthropic Beta", config, &.{.{
        .name = "claude-beta",
        .upstream_model = "claude-beta",
        .provider_account_id = "anthropic_beta",
    }});
    defer state.destroy();

    var harness: ShardHarness = .{};
    try harness.start(state);
    defer harness.stop();
    const response = try harnessForward(&harness, "/v1/messages", "{\"model\":\"claude-beta\",\"max_tokens\":1}", "anthropic-beta: tools-2024-04-04,prompt-caching-2024-07-31\r\nAnthropic-Version: 2024-01-01\r\nX-Client-Extra: never-forwarded\r\n");
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 200 OK") != null);
    upstream.join();
    const request = upstream.request();
    try std.testing.expect(std.mem.indexOf(u8, request, "anthropic-beta: tools-2024-04-04,prompt-caching-2024-07-31\r\n") != null);
    // The client's version wins over the account default, which is not sent.
    try std.testing.expect(std.mem.indexOf(u8, request, "anthropic-version: 2024-01-01\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, request, "2023-06-01") == null);
    try std.testing.expect(std.mem.indexOf(u8, request, "x-api-key: anthropic-forward-key\r\n") != null);
    // Only the allowlisted headers cross: the gateway credential and any other
    // client header never reach the provider.
    try std.testing.expect(std.ascii.indexOfIgnoreCase(request, "authorization:") == null);
    try std.testing.expect(std.ascii.indexOfIgnoreCase(request, "x-client-extra") == null);
}

test "messages endpoint rejects a duplicate anthropic-beta header before the upstream" {
    const catalog = try emptyTestCatalog();
    defer catalog.destroy();
    var harness: ShardHarness = .{};
    try harness.start(catalog);
    defer harness.stop();
    const response = try harnessForward(&harness, "/v1/messages", "{\"model\":\"m\"}", "anthropic-beta: a\r\nanthropic-beta: b\r\n");
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 400 Bad Request") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "\"type\":\"error\"") != null);
}

test "absolute upstream deadline returns 504 before the head" {
    // The provider accepts the connection and never responds; the shard's
    // absolute deadline must fail the transfer and produce a 504.
    var upstream = try HeldUpstream.start();
    defer upstream.join();

    const base_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/v1", .{upstream.port});
    defer std.testing.allocator.free(base_url);
    const config = try std.fmt.allocPrint(std.testing.allocator, "{{\"api_key\":\"deadline-test-key\",\"base_url\":\"{s}\"}}", .{base_url});
    defer std.testing.allocator.free(config);

    const state = try buildTestCatalog("openai_test", "openai", "OpenAI Test", config, &.{.{
        .name = "gpt-4o",
        .upstream_model = "gpt-4o",
        .provider_account_id = "openai_test",
    }});
    defer state.destroy();

    var harness: ShardHarness = .{ .limits = .{ .upstream_deadline_ms = 300 } };
    try harness.start(state);
    defer harness.stop();
    const response = try harnessForward(&harness, "/chat/completions", "{\"model\":\"gpt-4o\"}", "");
    defer std.testing.allocator.free(response);

    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 504 Gateway Timeout") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "{\"error\":{\"message\":\"upstream request timed out\",\"type\":\"server_error\",\"param\":null,\"code\":\"upstream_timeout\"}}") != null);
    try std.testing.expect(upstream.received.load(.acquire));
}

test "provider silence before the head or inside a stream is bounded only by the absolute deadline" {
    // Waits 40 s of wall-clock time: runs only with `-Dslow-tests` (CI).
    if (!test_options.slow_tests) return error.SkipZigTest;
    // A non-streaming completion whose head arrives after a long silence, and
    // a stream with an equally long gap after its head, must both succeed while
    // the absolute deadline has not fired. A libcurl low-speed abort of 30 s
    // below 1 byte/s fails both at about 35 s (its speed window still counts
    // the request upload), so the silence is 40 s. The two silences overlap,
    // so the test costs one silence of wall time.
    const silence_ms = 40_000;
    var upstream = try SilentUpstream.start(silence_ms);
    defer upstream.join();
    const base_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/v1", .{upstream.port});
    defer std.testing.allocator.free(base_url);
    const config = try std.fmt.allocPrint(std.testing.allocator, "{{\"api_key\":\"silence-test-key\",\"base_url\":\"{s}\"}}", .{base_url});
    defer std.testing.allocator.free(config);
    const state = try buildTestCatalog("silent", "openai", "Silent", config, &.{.{ .name = "silent-model", .upstream_model = "silent-model", .provider_account_id = "silent" }});
    defer state.destroy();
    var harness: ShardHarness = .{ .limits = .{ .max_clients_per_shard = 1024, .upstream_deadline_ms = silence_ms + 15_000 } };
    try harness.start(state);
    defer harness.stop();

    const token = try harness.issueToken();
    defer std.testing.allocator.free(token);
    var client_fds = [_]i32{ -1, -1 };
    defer for (client_fds) |client_fd| {
        if (client_fd >= 0) _ = linux.close(client_fd);
    };
    const bodies = [_][]const u8{ "{\"model\":\"silent-model\"}", "{\"model\":\"silent-model\",\"stream\":true}" };
    for (&client_fds, bodies) |*client_fd, body| {
        client_fd.* = try connectLocalhost(harness.port);
        var request_buffer: [8 * 1024]u8 = undefined;
        const request = try std.fmt.bufPrint(&request_buffer, "POST /chat/completions HTTP/1.1\r\nAuthorization: Bearer {s}\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{s}", .{ token, body.len, body });
        try writeAll(client_fd.*, request);
    }
    const buffered = try readUntilClose(client_fds[0], silence_ms + 20_000);
    defer std.testing.allocator.free(buffered);
    const streamed = try readUntilClose(client_fds[1], 20_000);
    defer std.testing.allocator.free(streamed);

    try std.testing.expect(std.mem.startsWith(u8, buffered, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.endsWith(u8, buffered, SilentUpstream.buffered_body));
    try std.testing.expect(std.mem.startsWith(u8, streamed, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, streamed, "data: before-gap") != null);
    try std.testing.expect(std.mem.indexOf(u8, streamed, "data: after-gap") != null);
    try std.testing.expect(std.mem.endsWith(u8, streamed, "0\r\n\r\n"));
    try std.testing.expect(state.resolveRoute("silent-model").?.remotes[0].status().reachable.load(.acquire));
}

test "post-head deadline timeout does not mark a healthy remote unreachable" {
    // The provider sends its head and a first record, then outlives the
    // gateway's absolute deadline. The stream is truncated, but the provider
    // answered, so the remote stays reachable and routing does not move.
    var upstream = try ScriptedUpstream.start(&.{
        "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\nconnection: close\r\n\r\n" ++ "d\r\ndata: first\n\n\r\n",
        "c\r\ndata: late\n\n\r\n0\r\n\r\n",
    }, 1500);
    defer upstream.join();
    const base_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/v1", .{upstream.port});
    defer std.testing.allocator.free(base_url);
    const config = try std.fmt.allocPrint(std.testing.allocator, "{{\"api_key\":\"deadline-test-key\",\"base_url\":\"{s}\"}}", .{base_url});
    defer std.testing.allocator.free(config);
    const state = try buildTestCatalog("deadline", "openai", "Deadline", config, &.{.{ .name = "deadline-model", .upstream_model = "deadline-model", .provider_account_id = "deadline" }});
    defer state.destroy();
    var harness: ShardHarness = .{ .limits = .{ .max_clients_per_shard = 1024, .upstream_deadline_ms = 1000 } };
    try harness.start(state);
    defer harness.stop();
    const response = try harnessForward(&harness, "/chat/completions", "{\"model\":\"deadline-model\",\"stream\":true}", "");
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.startsWith(u8, response, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, response, "data: first") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "data: late") == null);
    try std.testing.expect(!std.mem.endsWith(u8, response, "0\r\n\r\n"));
    try std.testing.expect(state.resolveRoute("deadline-model").?.remotes[0].status().reachable.load(.acquire));
}

test "remote latency records the time to first byte, not the stream length" {
    // The head and a first record arrive at once; the stream then runs for
    // another 800 ms. The latency evaluator must see provider responsiveness,
    // so the measurement stays far below the transfer's total duration.
    const gap_ms = 800;
    var upstream = try ScriptedUpstream.start(&.{
        "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\nconnection: close\r\n\r\n" ++ "d\r\ndata: first\n\n\r\n",
        "d\r\ndata: later\n\n\r\n0\r\n\r\n",
    }, gap_ms);
    defer upstream.join();
    const base_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/v1", .{upstream.port});
    defer std.testing.allocator.free(base_url);
    const config = try std.fmt.allocPrint(std.testing.allocator, "{{\"api_key\":\"latency-test-key\",\"base_url\":\"{s}\"}}", .{base_url});
    defer std.testing.allocator.free(config);
    const state = try buildTestCatalog("latency", "openai", "Latency", config, &.{.{ .name = "latency-model", .upstream_model = "latency-model", .provider_account_id = "latency" }});
    defer state.destroy();
    var harness: ShardHarness = .{};
    try harness.start(state);
    defer harness.stop();
    const started_ns = monotonicNs();
    const response = try harnessForward(&harness, "/chat/completions", "{\"model\":\"latency-model\",\"stream\":true}", "");
    defer std.testing.allocator.free(response);
    try std.testing.expect(monotonicNs() - started_ns >= gap_ms * std.time.ns_per_ms);
    try std.testing.expect(std.mem.endsWith(u8, response, "0\r\n\r\n"));
    const latency_us = state.resolveRoute("latency-model").?.remotes[0].status().latency_us.load(.acquire);
    try std.testing.expect(latency_us > 0);
    try std.testing.expect(latency_us < gap_ms * std.time.us_per_ms / 2);
}

test "isolation cap defers the second request to the same provider until capacity frees" {
    // The provider answers each request after a short delay, so the two
    // requests overlap. With the per-compiled-target cap at 1, the
    // second request must wait in the bounded shard-local pending list and
    // complete only after the first transfer finishes.
    var upstream = try DelayedUpstream.start(2);
    defer upstream.join();

    const base_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/v1", .{upstream.port});
    defer std.testing.allocator.free(base_url);
    const config = try std.fmt.allocPrint(std.testing.allocator, "{{\"api_key\":\"iso-test-key\",\"base_url\":\"{s}\"}}", .{base_url});
    defer std.testing.allocator.free(config);

    const state = try buildTestCatalog("iso_provider", "openai", "Isolation Test", config, &.{.{
        .name = "iso-model",
        .upstream_model = "iso-model",
        .provider_account_id = "iso_provider",
    }});
    defer state.destroy();

    var harness: ShardHarness = .{ .limits = .{ .isolation_active_cap = 1 } };
    try harness.start(state);
    defer harness.stop();

    const Result = struct { response: ?[]u8 = null, err: ?anyerror = null };
    var first: Result = .{};
    var second: Result = .{};
    const Send = struct {
        fn run(shard: *ShardHarness, out: *Result) void {
            out.response = harnessForward(shard, "/chat/completions", "{\"model\":\"iso-model\"}", "") catch |err| {
                out.err = err;
                return;
            };
        }
    };
    const first_thread = try std.Thread.spawn(.{}, Send.run, .{ &harness, &first });
    const second_thread = try std.Thread.spawn(.{}, Send.run, .{ &harness, &second });
    first_thread.join();
    second_thread.join();
    defer {
        if (first.response) |response| std.testing.allocator.free(response);
        if (second.response) |response| std.testing.allocator.free(response);
    }
    try std.testing.expect(first.err == null and second.err == null);
    for ([_][]const u8{ first.response.?, second.response.? }) |response| {
        try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 200 OK") != null);
    }
    // The cap was actually exercised: at least one request was deferred.
    try std.testing.expect(harness.pool.instrument.isolation_cap_events.load(.acquire) >= 1);
}

test "messages endpoint forwards provider error responses verbatim" {
    var upstream = try AnthropicMockUpstream.start(429);
    defer upstream.join();

    const base_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/anthropic", .{upstream.port});
    defer std.testing.allocator.free(base_url);
    const config = try std.fmt.allocPrint(std.testing.allocator, "{{\"api_key\":\"anthropic-forward-key\",\"base_url\":\"{s}\"}}", .{base_url});
    defer std.testing.allocator.free(config);

    const state = try buildTestCatalog("anthropic_status", "anthropic_compatible", "Anthropic Status", config, &.{.{
        .name = "claude-status",
        .upstream_model = "claude-status",
        .provider_account_id = "anthropic_status",
    }});
    defer state.destroy();

    var harness: ShardHarness = .{};
    try harness.start(state);
    defer harness.stop();
    const response = try harnessForward(&harness, "/v1/messages", "{\"model\":\"claude-status\",\"max_tokens\":100}", "");
    defer std.testing.allocator.free(response);
    // The provider's 429 and its Anthropic error body reach the client with
    // the exact status and body bytes; the gateway neither replaces nor
    // suppresses them.
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 429 Too Many Requests") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "\"type\":\"rate_limit_error\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "\"message\":\"rate limited\"") != null);
    try std.testing.expect(upstream.saw_messages_path.load(.acquire));
    try std.testing.expect(upstream.saw_x_api_key.load(.acquire));
    try std.testing.expect(upstream.saw_anthropic_version.load(.acquire));
}

test "endpoints routes mcp endpoint path and header forms reach the upstream" {
    var upstream = try McpMockUpstream.start(2);
    defer upstream.join();
    const upstream_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/mcp", .{upstream.port});
    defer std.testing.allocator.free(upstream_url);
    const state = try buildTestMcpCatalog("tools-server", upstream_url);
    defer state.destroy();

    var harness: ShardHarness = .{};
    try harness.start(state);
    defer harness.stop();

    const body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"echo\",\"arguments\":{\"text\":\"hi\"}}}";
    // Path form: the JSON-RPC body reaches the upstream byte-for-byte and the
    // upstream's echo comes back byte-for-byte; the catalog auth line crosses.
    const response = try harnessForward(&harness, "/mcp/tools-server", body, "");
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, body) != null);
    try std.testing.expect(upstream.saw_mcp_path.load(.acquire));
    try std.testing.expect(upstream.saw_auth.load(.acquire));

    // Header form is an exact alias: /mcp + x-mcp-servers reaches the same
    // upstream with the same body and auth.
    const header_response = try harnessForward(&harness, "/mcp", body, "x-mcp-servers: tools-server\r\n");
    defer std.testing.allocator.free(header_response);
    try std.testing.expect(std.mem.indexOf(u8, header_response, "HTTP/1.1 200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, header_response, body) != null);
    try std.testing.expectEqual(@as(usize, 2), upstream.request_count.load(.acquire));
}

test "mcp endpoint rejects missing x-mcp-servers with a json rpc 400" {
    const catalog = try emptyTestCatalog();
    defer catalog.destroy();
    var harness: ShardHarness = .{};
    try harness.start(catalog);
    defer harness.stop();
    const response = try harnessForward(&harness, "/mcp", "{}", "");
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 400 Bad Request") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32600,\"message\":\"invalid request\"},\"id\":null}") != null);
}

test "shard rejects HTTP 1.0 forwarded mcp before preparation" {
    const catalog = try emptyTestCatalog();
    defer catalog.destroy();
    var harness: ShardHarness = .{};
    try harness.start(catalog);
    defer harness.stop();

    const client_fd = try connectLocalhost(harness.port);
    defer _ = linux.close(client_fd);
    const token = try harness.issueToken();
    defer std.testing.allocator.free(token);
    var request_buffer: [512]u8 = undefined;
    const request = try std.fmt.bufPrint(&request_buffer, "POST /mcp/tools-server HTTP/1.0\r\nAuthorization: Bearer {s}\r\nContent-Length: 2\r\n\r\n{{}}", .{token});
    try writeAll(client_fd, request);
    const response = try readUntilClose(client_fd, 8000);
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, response, "505 HTTP Version Not Supported") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32603,\"message\":\"HTTP/1.1 is required\"},\"id\":null}") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "connection: close") != null);
}

test "shard rejects unauthenticated mcp with a json rpc 401" {
    const catalog = try emptyTestCatalog();
    defer catalog.destroy();
    var harness: ShardHarness = .{};
    try harness.start(catalog);
    defer harness.stop();

    // Path form.
    const client_fd = try connectLocalhost(harness.port);
    defer _ = linux.close(client_fd);
    try writeAll(client_fd, "POST /mcp/tools-server HTTP/1.1\r\nConnection: close\r\nContent-Length: 2\r\n\r\n{}");
    const response = try readUntilClose(client_fd, 8000);
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, response, "401 Unauthorized") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32001,\"message\":\"unauthorized\"},\"id\":null}") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "www-authenticate: Bearer") != null);

    // Header form (aggregate path).
    const header_client = try connectLocalhost(harness.port);
    defer _ = linux.close(header_client);
    try writeAll(header_client, "POST /mcp HTTP/1.1\r\nx-mcp-servers: tools-server\r\nConnection: close\r\nContent-Length: 2\r\n\r\n{}");
    const header_response = try readUntilClose(header_client, 8000);
    defer std.testing.allocator.free(header_response);
    try std.testing.expect(std.mem.indexOf(u8, header_response, "401 Unauthorized") != null);
    try std.testing.expect(std.mem.indexOf(u8, header_response, "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32001,\"message\":\"unauthorized\"},\"id\":null}") != null);
}

test "shard rejects unauthenticated mcp after headers without waiting for body" {
    const catalog = try emptyTestCatalog();
    defer catalog.destroy();
    var harness: ShardHarness = .{};
    try harness.start(catalog);
    defer harness.stop();

    const client_fd = try connectLocalhost(harness.port);
    defer _ = linux.close(client_fd);
    try writeAll(client_fd, "POST /mcp/tools-server HTTP/1.1\r\nContent-Length: 16777216\r\n\r\n");
    const response = try readUntilClose(client_fd, 8000);
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, response, "401 Unauthorized") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32001,\"message\":\"unauthorized\"},\"id\":null}") != null);
}

test "mcp endpoint returns not found for an unknown server" {
    const state = try buildTestMcpCatalog("tools-server", "http://127.0.0.1:9/mcp");
    defer state.destroy();
    var harness: ShardHarness = .{};
    try harness.start(state);
    defer harness.stop();
    const response = try harnessForward(&harness, "/mcp/unknown-server", "{}", "");
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 404 Not Found") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32002,\"message\":\"mcp server not found\"},\"id\":null}") != null);
}

test "mcp endpoint forwards the client session id and returns the upstream session id" {
    var upstream = try McpMockUpstream.start(1);
    defer upstream.join();
    const upstream_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/mcp", .{upstream.port});
    defer std.testing.allocator.free(upstream_url);
    const state = try buildTestMcpCatalog("session-server", upstream_url);
    defer state.destroy();

    var harness: ShardHarness = .{};
    try harness.start(state);
    defer harness.stop();
    const body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}";
    const response = try harnessForward(&harness, "/mcp/session-server", body, "Mcp-Session-Id: client-session-1\r\n");
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 200 OK") != null);
    // The client's session id reached the upstream and the upstream's response
    // session id appears in the downstream head.
    try std.testing.expect(upstream.saw_client_session.load(.acquire));
    try std.testing.expect(std.mem.indexOf(u8, response, "mcp-session-id: mock-session-1") != null);
}

test "mcp endpoint forwards protocol version and last event id but never the gateway credential" {
    var upstream = try CaptureUpstream.start("HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: 2\r\nconnection: close\r\n\r\n{}");
    defer upstream.deinit();
    const upstream_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/mcp", .{upstream.port});
    defer std.testing.allocator.free(upstream_url);
    const state = try buildTestMcpCatalog("resume-server", upstream_url);
    defer state.destroy();

    var harness: ShardHarness = .{};
    try harness.start(state);
    defer harness.stop();
    const token = try harness.issueToken();
    defer std.testing.allocator.free(token);
    const response = try harnessForward(&harness, "/mcp/resume-server", "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}", "MCP-Protocol-Version: 2025-06-18\r\nLast-Event-ID: stream-7:42\r\nMcp-Session-Id: client-session-1\r\n");
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 200 OK") != null);
    upstream.join();
    const request = upstream.request();
    try std.testing.expect(std.mem.indexOf(u8, request, "mcp-protocol-version: 2025-06-18\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, request, "last-event-id: stream-7:42\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, request, "mcp-session-id: client-session-1\r\n") != null);
    // The catalog credential is the only authorization that crosses.
    try std.testing.expect(std.mem.indexOf(u8, request, "authorization: Bearer mcp-forward-key\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, request, token) == null);
}

test "mcp endpoint fails an upstream session id with a bare CR instead of injecting it" {
    var upstream = try CaptureUpstream.start("HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: 2\r\nmcp-session-id: abc\rinjected: yes\r\nconnection: close\r\n\r\n{}");
    defer upstream.deinit();
    const upstream_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/mcp", .{upstream.port});
    defer std.testing.allocator.free(upstream_url);
    const state = try buildTestMcpCatalog("inject-server", upstream_url);
    defer state.destroy();

    var harness: ShardHarness = .{};
    try harness.start(state);
    defer harness.stop();
    const response = try harnessForward(&harness, "/mcp/inject-server", "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}", "");
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.startsWith(u8, response, "HTTP/1.1 502 Bad Gateway\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, response, "injected") == null);
    try std.testing.expect(std.mem.indexOf(u8, response, "mcp-session-id") == null);
}

test "mcp GET passthrough streams sse head data end" {
    var upstream = try McpMockUpstream.start(1);
    defer upstream.join();
    const upstream_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/mcp", .{upstream.port});
    defer std.testing.allocator.free(upstream_url);
    const state = try buildTestMcpCatalog("stream-server", upstream_url);
    defer state.destroy();

    var harness: ShardHarness = .{};
    try harness.start(state);
    defer harness.stop();
    const response = try harnessRequest(&harness, "GET", "/mcp/stream-server", "Accept: text/event-stream\r\n", "");
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "text/event-stream") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "event: message") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "\"ok\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "\"done\":true") != null);
    try std.testing.expect(std.mem.endsWith(u8, response, "0\r\n\r\n"));
    try std.testing.expect(upstream.saw_method_get.load(.acquire));
    try std.testing.expect(upstream.saw_accept_sse.load(.acquire));
}

test "mcp POST with event stream accept streams too" {
    var upstream = try McpMockUpstream.start(1);
    defer upstream.join();
    const upstream_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/mcp", .{upstream.port});
    defer std.testing.allocator.free(upstream_url);
    const state = try buildTestMcpCatalog("post-stream-server", upstream_url);
    defer state.destroy();

    var harness: ShardHarness = .{};
    try harness.start(state);
    defer harness.stop();
    const body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\"}";
    const response = try harnessForward(&harness, "/mcp/post-stream-server", body, "Accept: text/event-stream\r\n");
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "event: message") != null);
    try std.testing.expect(std.mem.endsWith(u8, response, "0\r\n\r\n"));
}

test "mcp DELETE passthrough forwards the method and the 204 with session id" {
    var upstream = try McpMockUpstream.start(1);
    defer upstream.join();
    const upstream_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/mcp", .{upstream.port});
    defer std.testing.allocator.free(upstream_url);
    const state = try buildTestMcpCatalog("delete-server", upstream_url);
    defer state.destroy();

    var harness: ShardHarness = .{};
    try harness.start(state);
    defer harness.stop();
    const response = try harnessRequest(&harness, "DELETE", "/mcp/delete-server", "Mcp-Session-Id: client-session-1\r\n", "");
    defer std.testing.allocator.free(response);
    try std.testing.expect(upstream.saw_method_delete.load(.acquire));
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 204 No Content") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "mcp-session-id: mock-session-1") != null);
    try std.testing.expect(std.ascii.indexOfIgnoreCase(response, "content-length") == null);
}

test "small mcp body never leaves the fused shard" {
    var upstream = try McpMockUpstream.start(1);
    defer upstream.join();
    const upstream_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/mcp", .{upstream.port});
    defer std.testing.allocator.free(upstream_url);
    const state = try buildTestMcpCatalog("small-mcp", upstream_url);
    defer state.destroy();

    var harness: ShardHarness = .{};
    try harness.start(state);
    defer harness.stop();
    const body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}";
    const response = try harnessForward(&harness, "/mcp/small-mcp", body, "");
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 200 OK") != null);
    try std.testing.expect(harness.pool.instrument.inline_preparations.load(.acquire) == 1);
    try std.testing.expect(harness.pool.instrument.prep_round_trips.load(.acquire) == 0);
}

test "mcp request routes through the preparation pool for large bodies" {
    var upstream = try McpMockUpstream.start(1);
    defer upstream.join();
    const upstream_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/mcp", .{upstream.port});
    defer std.testing.allocator.free(upstream_url);
    const state = try buildTestMcpCatalog("big-mcp", upstream_url);
    defer state.destroy();

    var harness: ShardHarness = .{};
    try harness.start(state);
    defer harness.stop();
    var payload_buf: [9 * 1024]u8 = undefined;
    @memset(&payload_buf, 'x');
    const body = try std.fmt.allocPrint(std.testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{{\"payload\":\"{s}\"}}}}", .{payload_buf[0..payload_buf.len]});
    defer std.testing.allocator.free(body);
    const response = try harnessForward(&harness, "/mcp/big-mcp", body, "");
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 200 OK") != null);
    // Byte identity across the preparation pool: the exact body is echoed back.
    try std.testing.expect(std.mem.indexOf(u8, response, body) != null);
    try std.testing.expect(harness.pool.instrument.prep_round_trips.load(.acquire) == 1);
    try std.testing.expect(harness.pool.instrument.inline_preparations.load(.acquire) == 0);
}

test "shard forwards an mcp request and retains pipelined bytes" {
    var upstream = try McpMockUpstream.start(1);
    defer upstream.join();
    const upstream_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/mcp", .{upstream.port});
    defer std.testing.allocator.free(upstream_url);
    const state = try buildTestMcpCatalog("pip-mcp", upstream_url);
    defer state.destroy();

    var harness: ShardHarness = .{};
    try harness.start(state);
    defer harness.stop();

    const client_fd = try connectLocalhost(harness.port);
    defer _ = linux.close(client_fd);
    const token = try harness.issueToken();
    defer std.testing.allocator.free(token);
    const body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}";
    var request_buffer: [1024]u8 = undefined;
    const requests = try std.fmt.bufPrint(
        &request_buffer,
        "POST /mcp/pip-mcp HTTP/1.1\r\nAuthorization: Bearer {s}\r\nContent-Length: {}\r\n\r\n{s}GET /status HTTP/1.1\r\nConnection: close\r\n\r\n",
        .{ token, body.len, body },
    );
    try writeAll(client_fd, requests);

    const responses = try readUntilClose(client_fd, 5000);
    defer std.testing.allocator.free(responses);
    const first_status = std.mem.indexOf(u8, responses, "HTTP/1.1 200 OK") orelse return error.MissingForwardedResponse;
    const echoed = std.mem.indexOf(u8, responses, body) orelse return error.MissingForwardedResponse;
    const second_status_offset = std.mem.indexOf(u8, responses[first_status + 1 ..], "HTTP/1.1 200 OK") orelse return error.MissingPipelinedResponse;
    const second_status = first_status + 1 + second_status_offset;
    const status_body = std.mem.indexOf(u8, responses, "{\"status\":\"ok\"}") orelse return error.MissingPipelinedResponse;
    try std.testing.expect(first_status < echoed);
    try std.testing.expect(echoed < second_status);
    try std.testing.expect(second_status < status_body);
}

test "downstream disconnect cancels the shard token for mcp" {
    var upstream = try HeldUpstream.start();
    defer upstream.join();
    const upstream_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/mcp", .{upstream.port});
    defer std.testing.allocator.free(upstream_url);
    const state = try buildTestMcpCatalog("held-mcp", upstream_url);
    defer state.destroy();

    var harness: ShardHarness = .{};
    try harness.start(state);
    defer harness.stop();

    const client_fd = try connectLocalhost(harness.port);
    const token = try harness.issueToken();
    defer std.testing.allocator.free(token);
    const body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\"}";
    var request_buffer: [1024]u8 = undefined;
    const request = try std.fmt.bufPrint(
        &request_buffer,
        "POST /mcp/held-mcp HTTP/1.1\r\nAuthorization: Bearer {s}\r\nContent-Length: {}\r\n\r\n{s}",
        .{ token, body.len, body },
    );
    try writeAll(client_fd, request);
    try waitForAtomicBool(upstream.received, true, 2000);
    try waitForShardTransfers(&harness, 1, 2000);

    _ = linux.close(client_fd);
    try waitForShardTransfers(&harness, 0, 2000);
}

test "mcp preparation resolves servers and honors accept only streaming" {
    const state = try buildTestMcpCatalog("prep-server", "http://127.0.0.1:9/mcp");
    defer state.destroy();
    var gateway = try TestGatewayFixture.init(state);
    defer gateway.deinit();
    const handle = try gateway.acquire();
    defer handle.deinit();

    // Valid request: the exact body allocation moves into the prepared request.
    const body = try std.testing.allocator.dupe(u8, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}");
    const body_ptr = body.ptr;
    const meta = try kosmoy.upstream.messages.McpRouteMeta.init(std.testing.allocator, "prep-server", .{ .accept = "application/json", .content_type = "application/json", .session_id = "client-session-1" });
    const prepared = try kosmoy.api.router.prepareForwardedMcp(std.testing.allocator, handle, meta, body, true);
    switch (prepared) {
        .upstream => |value| {
            var prepared_upstream = value;
            defer prepared_upstream.deinit(std.testing.allocator);
            try std.testing.expect(prepared_upstream.body.bytes.ptr == body_ptr);
            try std.testing.expect(prepared_upstream.body.len() == body.len);
            try std.testing.expect(!prepared_upstream.operation.streaming());
            try std.testing.expectEqualStrings("http://127.0.0.1:9/mcp", prepared_upstream.operation.url());
            try std.testing.expectEqualStrings("authorization: Bearer mcp-forward-key", prepared_upstream.operation.authHeaderLine());
            try std.testing.expectEqual(@as(kosmoy.provider.UpstreamProtocol, .mcp_streamable_http), prepared_upstream.upstream_protocol);
            try std.testing.expectEqualStrings("client-session-1", prepared_upstream.operation.sessionId());
        },
        .response => |local| {
            std.testing.allocator.free(local.body);
            return error.UnexpectedResponse;
        },
    }

    // Accept: text/event-stream selects streaming from the header only.
    const stream_body = try std.testing.allocator.dupe(u8, "{}");
    const stream_meta = try kosmoy.upstream.messages.McpRouteMeta.init(std.testing.allocator, "prep-server", .{ .accept = "text/event-stream" });
    const streamed = try kosmoy.api.router.prepareForwardedMcp(std.testing.allocator, handle, stream_meta, stream_body, true);
    switch (streamed) {
        .upstream => |prepared_stream| {
            defer prepared_stream.deinit(std.testing.allocator);
            try std.testing.expect(prepared_stream.operation.streaming());
        },
        .response => |local| {
            std.testing.allocator.free(local.body);
            return error.UnexpectedResponse;
        },
    }

    // Unknown server -> 404 JSON-RPC; the meta and body are consumed.
    const unknown_meta = try kosmoy.upstream.messages.McpRouteMeta.init(std.testing.allocator, "missing-server", .{});
    const not_found = try kosmoy.api.router.prepareForwardedMcp(std.testing.allocator, handle, unknown_meta, try std.testing.allocator.dupe(u8, "{}"), true);
    switch (not_found) {
        .response => |local| {
            defer std.testing.allocator.free(local.body);
            try std.testing.expect(std.mem.indexOf(u8, local.body, "HTTP/1.1 404 Not Found") != null);
            try std.testing.expect(std.mem.indexOf(u8, local.body, "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32002,\"message\":\"mcp server not found\"},\"id\":null}") != null);
        },
        .upstream => |not_found_prepared| {
            not_found_prepared.deinit(std.testing.allocator);
            return error.UnexpectedUpstreamDispatch;
        },
    }

    // Oversized name -> 400 JSON-RPC.
    var long_name: [kosmoy.catalog.max_mcp_name_bytes + 1]u8 = undefined;
    @memset(&long_name, 'x');
    const long_meta = try kosmoy.upstream.messages.McpRouteMeta.init(std.testing.allocator, &long_name, .{});
    const invalid = try kosmoy.api.router.prepareForwardedMcp(std.testing.allocator, handle, long_meta, try std.testing.allocator.dupe(u8, "{}"), true);
    switch (invalid) {
        .response => |local| {
            defer std.testing.allocator.free(local.body);
            try std.testing.expect(std.mem.indexOf(u8, local.body, "HTTP/1.1 400 Bad Request") != null);
            try std.testing.expect(std.mem.indexOf(u8, local.body, "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32600,\"message\":\"invalid request\"},\"id\":null}") != null);
        },
        .upstream => |invalid_prepared| {
            invalid_prepared.deinit(std.testing.allocator);
            return error.UnexpectedUpstreamDispatch;
        },
    }
}

test "preparation pool dispatches forwarded preparation by wire format" {
    var anthropic_upstream = try AnthropicMockUpstream.start(200);
    defer anthropic_upstream.join();
    var openai_upstream = try MockUpstream.start(1);
    defer openai_upstream.join();

    const anthropic_base = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/anthropic", .{anthropic_upstream.port});
    defer std.testing.allocator.free(anthropic_base);
    const anthropic_config = try std.fmt.allocPrint(std.testing.allocator, "{{\"api_key\":\"anthropic-forward-key\",\"base_url\":\"{s}\"}}", .{anthropic_base});
    defer std.testing.allocator.free(anthropic_config);
    const openai_base = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/v1", .{openai_upstream.port});
    defer std.testing.allocator.free(openai_base);
    const openai_config = try std.fmt.allocPrint(std.testing.allocator, "{{\"api_key\":\"forward-test-key\",\"base_url\":\"{s}\"}}", .{openai_base});
    defer std.testing.allocator.free(openai_config);

    const builder = try kosmoy.catalog.CatalogBuilder.init(std.testing.allocator);
    defer builder.deinit();
    try builder.addProvider(try kosmoy.provider.buildAccount(
        std.testing.allocator,
        "anthropic_dispatch",
        "anthropic_compatible",
        "Anthropic Dispatch",
        anthropic_config,
    ));
    try builder.addProvider(try kosmoy.provider.buildAccount(
        std.testing.allocator,
        "openai_dispatch",
        "openai",
        "OpenAI Dispatch",
        openai_config,
    ));
    try builder.addModel(.{
        .name = "claude-dispatch",
        .remotes = &.{.{ .id = "claude-dispatch", .provider_account_id = "anthropic_dispatch", .upstream_model = "claude-dispatch", .position = 0, .api_surface = "anthropic_messages", .usage_dialect = "anthropic_messages.v1", .pricing_calculator = "anthropic_messages.v1" }},
        .evaluator = .priority,
    });
    try builder.addModel(.{
        .name = "gpt-dispatch",
        .remotes = &.{.{ .id = "gpt-dispatch", .provider_account_id = "openai_dispatch", .upstream_model = "gpt-dispatch", .position = 0, .api_surface = "openai_chat", .usage_dialect = "openai_chat.v1", .pricing_calculator = "openai_chat.v1" }},
        .evaluator = .priority,
    });
    const catalog = try builder.finish();
    defer catalog.destroy();

    var harness: ShardHarness = .{};
    try harness.start(catalog);
    defer harness.stop();
    const claude_response = try harnessForward(&harness, "/v1/messages", "{\"model\":\"claude-dispatch\",\"max_tokens\":1}", "");
    defer std.testing.allocator.free(claude_response);
    const gpt_response = try harnessForward(&harness, "/chat/completions", "{\"model\":\"gpt-dispatch\"}", "");
    defer std.testing.allocator.free(gpt_response);
    try std.testing.expect(std.mem.indexOf(u8, claude_response, "HTTP/1.1 200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, gpt_response, "HTTP/1.1 200 OK") != null);

    // The anthropic job reached the /anthropic/v1/messages path with x-api-key
    // and anthropic-version; the openai job reached /v1/chat/completions.
    try std.testing.expect(anthropic_upstream.saw_messages_path.load(.acquire));
    try std.testing.expect(anthropic_upstream.saw_x_api_key.load(.acquire));
    try std.testing.expect(anthropic_upstream.saw_anthropic_version.load(.acquire));
    try std.testing.expect(openai_upstream.saw_chat_path.load(.acquire));
    try std.testing.expect(openai_upstream.saw_auth.load(.acquire));
}

test "endpoints rewrites alias model and reuses upstream connection" {
    var upstream = try MockUpstream.start(2);
    defer upstream.join();

    const base_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/v1", .{upstream.port});
    defer std.testing.allocator.free(base_url);
    const config = try std.fmt.allocPrint(std.testing.allocator, "{{\"api_key\":\"forward-test-key\",\"base_url\":\"{s}\"}}", .{base_url});
    defer std.testing.allocator.free(config);

    const state = try buildTestCatalog("openai_alias", "openai", "OpenAI Alias", config, &.{.{
        .name = "public-chat",
        .upstream_model = "provider-chat",
        .provider_account_id = "openai_alias",
    }});
    defer state.destroy();

    var harness: ShardHarness = .{};
    try harness.start(state);
    defer harness.stop();
    // Two requests on one keep-alive connection so the upstream must reuse its
    // single accepted socket.
    const client_fd = try connectLocalhost(harness.port);
    defer _ = linux.close(client_fd);
    const token = try harness.issueToken();
    defer std.testing.allocator.free(token);
    const body = "{\"model\":\"public-chat\",\"metadata\":{\"model\":\"keep-me\"}}";
    var request_buffer: [2048]u8 = undefined;
    const requests = try std.fmt.bufPrint(
        &request_buffer,
        "POST /chat/completions HTTP/1.1\r\nAuthorization: Bearer {s}\r\nContent-Length: {}\r\n\r\n{s}" ++
            "POST /chat/completions HTTP/1.1\r\nAuthorization: Bearer {s}\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{s}",
        .{ token, body.len, body, token, body.len, body },
    );
    try writeAll(client_fd, requests);
    const responses = try readUntilClose(client_fd, 8000);
    defer std.testing.allocator.free(responses);
    const first = std.mem.indexOf(u8, responses, "HTTP/1.1 200 OK");
    const second = std.mem.indexOf(u8, responses[first.? + 1 ..], "HTTP/1.1 200 OK");
    try std.testing.expect(first != null);
    try std.testing.expect(second != null);

    try std.testing.expect(upstream.saw_alias_rewrite.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), upstream.request_count.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), upstream.connection_count.load(.acquire));
}

test "one shard overlaps delayed upstream requests" {
    var upstream = try ConcurrentUpstream.start();
    defer upstream.join();

    const base_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/v1", .{upstream.port});
    defer std.testing.allocator.free(base_url);
    const config = try std.fmt.allocPrint(std.testing.allocator, "{{\"api_key\":\"forward-test-key\",\"base_url\":\"{s}\"}}", .{base_url});
    defer std.testing.allocator.free(config);

    const state = try buildTestCatalog("concurrent", "openai", "Concurrent", config, &.{.{
        .name = "delayed",
        .upstream_model = "delayed",
        .provider_account_id = "concurrent",
    }});
    defer state.destroy();

    var harness: ShardHarness = .{};
    try harness.start(state);
    defer harness.stop();

    // Two concurrent clients so the shard's single engine overlaps both
    // upstream requests.
    const token = try harness.issueToken();
    defer std.testing.allocator.free(token);
    const first = try connectLocalhost(harness.port);
    defer _ = linux.close(first);
    const second = try connectLocalhost(harness.port);
    defer _ = linux.close(second);
    const body = "{\"model\":\"delayed\"}";
    var first_buffer: [512]u8 = undefined;
    var second_buffer: [512]u8 = undefined;
    const first_request = try std.fmt.bufPrint(&first_buffer, "POST /chat/completions HTTP/1.1\r\nAuthorization: Bearer {s}\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{s}", .{ token, body.len, body });
    const second_request = try std.fmt.bufPrint(&second_buffer, "POST /chat/completions HTTP/1.1\r\nAuthorization: Bearer {s}\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{s}", .{ token, body.len, body });
    try writeAll(first, first_request);
    try writeAll(second, second_request);
    const first_response = try readUntilClose(first, 8000);
    defer std.testing.allocator.free(first_response);
    const second_response = try readUntilClose(second, 8000);
    defer std.testing.allocator.free(second_response);
    try std.testing.expect(std.mem.indexOf(u8, first_response, "HTTP/1.1 200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, second_response, "HTTP/1.1 200 OK") != null);
    try std.testing.expect(upstream.overlapped.load(.acquire));
}

test "upstream transport preserves upstream status" {
    var upstream = try MockUpstream.startStatus(1, 429);
    defer upstream.join();

    const base_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/v1", .{upstream.port});
    defer std.testing.allocator.free(base_url);
    const config = try std.fmt.allocPrint(std.testing.allocator, "{{\"api_key\":\"forward-test-key\",\"base_url\":\"{s}\"}}", .{base_url});
    defer std.testing.allocator.free(config);

    const state = try buildTestCatalog("status", "openai", "Status", config, &.{.{
        .name = "status-test",
        .upstream_model = "status-test",
        .provider_account_id = "status",
    }});
    defer state.destroy();

    var harness: ShardHarness = .{};
    try harness.start(state);
    defer harness.stop();
    const response = try harnessForward(&harness, "/chat/completions", "{\"model\":\"status-test\"}", "");
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 429 Too Many Requests") != null);
}

test "upstream transport accepts a provider head terminated by bare LF" {
    var upstream = try CaptureUpstream.start("HTTP/1.1 200 OK\ncontent-type: application/json\ncontent-length: 11\nconnection: close\n\n{\"ok\":true}");
    defer upstream.deinit();
    const base_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/v1", .{upstream.port});
    defer std.testing.allocator.free(base_url);
    const config = try std.fmt.allocPrint(std.testing.allocator, "{{\"api_key\":\"lf-test-key\",\"base_url\":\"{s}\"}}", .{base_url});
    defer std.testing.allocator.free(config);
    const state = try buildTestCatalog("lf_provider", "openai", "LF Provider", config, &.{.{ .name = "lf-model", .upstream_model = "lf-model", .provider_account_id = "lf_provider" }});
    defer state.destroy();

    var harness: ShardHarness = .{};
    try harness.start(state);
    defer harness.stop();
    const response = try harnessForward(&harness, "/chat/completions", "{\"model\":\"lf-model\"}", "");
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.startsWith(u8, response, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, response, "content-type: application/json\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, response, "\r\n\r\n{\"ok\":true}"));
}

test "upstream transport streams SSE head and fragmented data before completion" {
    var upstream = try StreamingUpstream.start();
    defer upstream.join();

    const base_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/v1", .{upstream.port});
    defer std.testing.allocator.free(base_url);
    const config = try std.fmt.allocPrint(std.testing.allocator, "{{\"api_key\":\"test\",\"base_url\":\"{s}\"}}", .{base_url});
    defer std.testing.allocator.free(config);
    const state = try buildTestCatalog("sse", "openai", "SSE", config, &.{.{
        .name = "sse-test",
        .upstream_model = "sse-test",
        .provider_account_id = "sse",
    }});
    defer state.destroy();

    var harness: ShardHarness = .{};
    try harness.start(state);
    defer harness.stop();
    // StreamingUpstream pauses for 400 ms between chunks four and five; the
    // fused shard must keep the stream alive across the pause and deliver the
    // delayed chunks and the terminal end.
    const response = try harnessForward(&harness, "/chat/completions", "{\"model\":\"sse-test\",\"stream\":true}", "");
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "text/event-stream") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "data: one") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "data: four") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "data: five") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "data: six") != null);
    try std.testing.expect(std.mem.endsWith(u8, response, "0\r\n\r\n"));
}

test "metrics records buffered usage and attribution end to end" {
    var upstream = try UsageUpstream.start();
    defer upstream.join();

    const base_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/v1", .{upstream.port});
    defer std.testing.allocator.free(base_url);
    const config = try std.fmt.allocPrint(std.testing.allocator, "{{\"api_key\":\"metrics-key\",\"base_url\":\"{s}\"}}", .{base_url});
    defer std.testing.allocator.free(config);
    const catalog = try buildTestCatalog("metrics", "openai", "Metrics", config, &.{.{
        .name = "metrics-test",
        .upstream_model = "metrics-test",
        .provider_account_id = "metrics",
    }});
    defer catalog.destroy();

    var engine = kosmoy.telemetry.MetricsEngine.init(std.testing.allocator, 1, 1) catch unreachable;
    defer engine.deinit();
    try engine.start();

    var harness: ShardHarness = .{ .metrics_engine = &engine };
    try harness.start(catalog);
    defer harness.stop();

    const client_fd = try connectLocalhost(harness.port);
    defer _ = linux.close(client_fd);
    const token = try harness.issueToken();
    defer std.testing.allocator.free(token);
    const body = "{\"model\":\"metrics-test\"}";
    var request_buffer: [512]u8 = undefined;
    const request = try std.fmt.bufPrint(
        &request_buffer,
        "POST /chat/completions HTTP/1.1\r\nAuthorization: Bearer {s}\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{s}",
        .{ token, body.len, body },
    );
    try writeAll(client_fd, request);
    const response = try readUntilClose(client_fd, 8000);
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 200 OK") != null);

    // The shard submits the completed record only after the terminal output
    // drains; poll the staging inbox until it lands.
    var record: ?*kosmoy.telemetry.RequestMetrics = null;
    const deadline = monotonicNs() + 8000 * std.time.ns_per_ms;
    while (monotonicNs() < deadline) {
        var batch: [4]*kosmoy.telemetry.RequestMetrics = undefined;
        const count = engine.drain(&batch);
        if (count > 0) {
            record = batch[0];
            for (batch[1..count]) |extra| extra.destroy();
            break;
        }
        var delay = linux.timespec{ .sec = 0, .nsec = 1 * std.time.ns_per_ms };
        while (linux.errno(linux.nanosleep(&delay, &delay)) == .INTR) {}
    }
    const metrics_record = record orelse return error.NoMetricsRecord;
    defer metrics_record.destroy();

    try std.testing.expectEqualStrings(TestGatewayFixture.gateway_id, metrics_record.gatewayId());
    try std.testing.expectEqualStrings("metrics-test", metrics_record.modelName());
    try std.testing.expectEqualStrings("metrics", metrics_record.providerAccountId());
    try std.testing.expectEqual(.ok, metrics_record.outcome);
    try std.testing.expectEqual(@as(u16, 200), metrics_record.downstream_status);
    try std.testing.expectEqual(@as(u16, 200), metrics_record.upstream_status);
    try std.testing.expect(metrics_record.usage.present);
    try std.testing.expectEqual(@as(u64, 5), metrics_record.usage.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 3), metrics_record.usage.completion_tokens);
    try std.testing.expectEqual(@as(u64, 2), metrics_record.usage.cached_prompt_tokens);
    try std.testing.expectEqual(@as(u64, 3), metrics_record.usage.uncached_prompt_tokens);
    try std.testing.expect(metrics_record.t_frame_ns > 0);
    try std.testing.expect(metrics_record.t_submit_ns > 0);
    try std.testing.expect(metrics_record.t_transfer_end_ns >= metrics_record.t_transfer_start_ns);
    try std.testing.expect(metrics_record.t_drained_ns >= metrics_record.t_head_ns);
}

test "metrics records streaming usage parsed from the final sse chunk" {
    var upstream = try StreamingUsageUpstream.start();
    defer upstream.join();

    const base_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/v1", .{upstream.port});
    defer std.testing.allocator.free(base_url);
    const config = try std.fmt.allocPrint(std.testing.allocator, "{{\"api_key\":\"metrics-key\",\"base_url\":\"{s}\"}}", .{base_url});
    defer std.testing.allocator.free(config);
    const catalog = try buildTestCatalog("metrics-stream", "openai", "Metrics Stream", config, &.{.{
        .name = "metrics-stream-test",
        .upstream_model = "metrics-stream-test",
        .provider_account_id = "metrics-stream",
    }});
    defer catalog.destroy();

    var engine = kosmoy.telemetry.MetricsEngine.init(std.testing.allocator, 1, 1) catch unreachable;
    defer engine.deinit();
    try engine.start();

    var harness: ShardHarness = .{ .metrics_engine = &engine };
    try harness.start(catalog);
    defer harness.stop();

    const client_fd = try connectLocalhost(harness.port);
    defer _ = linux.close(client_fd);
    const token = try harness.issueToken();
    defer std.testing.allocator.free(token);
    const body = "{\"model\":\"metrics-stream-test\",\"stream\":true}";
    var request_buffer: [512]u8 = undefined;
    const request = try std.fmt.bufPrint(
        &request_buffer,
        "POST /chat/completions HTTP/1.1\r\nAuthorization: Bearer {s}\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{s}",
        .{ token, body.len, body },
    );
    try writeAll(client_fd, request);
    const response = try readUntilClose(client_fd, 8000);
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 200 OK") != null);

    var record: ?*kosmoy.telemetry.RequestMetrics = null;
    const deadline = monotonicNs() + 8000 * std.time.ns_per_ms;
    while (monotonicNs() < deadline) {
        var batch: [4]*kosmoy.telemetry.RequestMetrics = undefined;
        const count = engine.drain(&batch);
        if (count > 0) {
            record = batch[0];
            for (batch[1..count]) |extra| extra.destroy();
            break;
        }
        var delay = linux.timespec{ .sec = 0, .nsec = 1 * std.time.ns_per_ms };
        while (linux.errno(linux.nanosleep(&delay, &delay)) == .INTR) {}
    }
    const metrics_record = record orelse return error.NoMetricsRecord;
    defer metrics_record.destroy();

    try std.testing.expect(metrics_record.streaming);
    try std.testing.expectEqual(.ok, metrics_record.outcome);
    try std.testing.expect(metrics_record.usage.present);
    try std.testing.expectEqual(@as(u64, 7), metrics_record.usage.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 3), metrics_record.usage.completion_tokens);
    try std.testing.expect(metrics_record.stream_chunks >= 4);
    try std.testing.expect(metrics_record.t_first_byte_ns > 0);
    try std.testing.expect(metrics_record.t_transfer_end_ns >= metrics_record.t_first_byte_ns);
}
test "metrics records streaming usage with an unrepresentable counter as overflow" {
    var upstream = try CaptureUpstream.start("HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\nconnection: close\r\n\r\n" ++
        "2f\r\ndata: {\"choices\":[{\"delta\":{\"content\":\"a\"}}]}\n\n\r\n" ++
        "6c\r\ndata: {\"choices\":[],\"usage\":{\"prompt_tokens\":9223372036854775808,\"completion_tokens\":3,\"total_tokens\":11}}\n\n\r\n" ++
        "e\r\ndata: [DONE]\n\n\r\n0\r\n\r\n");
    defer upstream.deinit();
    const base_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/v1", .{upstream.port});
    defer std.testing.allocator.free(base_url);
    const config = try std.fmt.allocPrint(std.testing.allocator, "{{\"api_key\":\"metrics-key\",\"base_url\":\"{s}\"}}", .{base_url});
    defer std.testing.allocator.free(config);
    const catalog = try buildTestCatalog("metrics-overflow", "openai", "Metrics Overflow", config, &.{.{
        .name = "metrics-overflow-test",
        .upstream_model = "metrics-overflow-test",
        .provider_account_id = "metrics-overflow",
    }});
    defer catalog.destroy();

    var engine = try kosmoy.telemetry.MetricsEngine.init(std.testing.allocator, 1, 1);
    defer engine.deinit();
    try engine.start();
    var harness: ShardHarness = .{ .metrics_engine = &engine };
    try harness.start(catalog);
    defer harness.stop();

    const response = try harnessForward(&harness, "/chat/completions", "{\"model\":\"metrics-overflow-test\",\"stream\":true}", "");
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "9223372036854775808") != null);

    const metrics_record = try drainOneMetricsRecord(&engine);
    defer metrics_record.destroy();
    try std.testing.expect(metrics_record.streaming);
    try std.testing.expect(metrics_record.usage.overflowed);
    // Published as `overflow` without raw usage, so the control plane never
    // receives or prices the unrepresentable counter.
    try std.testing.expect(metrics_record.raw_usage.status == .overflow);
    try std.testing.expect(metrics_record.raw_usage.value() == null);
}

// Waits for the next staged telemetry record; the caller owns it.
fn drainOneMetricsRecord(engine: *kosmoy.telemetry.MetricsEngine) !*kosmoy.telemetry.RequestMetrics {
    const deadline = monotonicNs() + 8000 * std.time.ns_per_ms;
    while (monotonicNs() < deadline) {
        var batch: [4]*kosmoy.telemetry.RequestMetrics = undefined;
        const count = engine.drain(&batch);
        if (count > 0) {
            for (batch[1..count]) |extra| extra.destroy();
            return batch[0];
        }
        var delay = linux.timespec{ .sec = 0, .nsec = 1 * std.time.ns_per_ms };
        while (linux.errno(linux.nanosleep(&delay, &delay)) == .INTR) {}
    }
    return error.NoMetricsRecord;
}

test "metrics records anthropic streaming usage across split events" {
    var upstream = try AnthropicStreamingUpstream.start();
    defer upstream.join();

    const base_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/anthropic", .{upstream.port});
    defer std.testing.allocator.free(base_url);
    const config = try std.fmt.allocPrint(std.testing.allocator, "{{\"api_key\":\"metrics-key\",\"base_url\":\"{s}\"}}", .{base_url});
    defer std.testing.allocator.free(config);
    const catalog = try buildTestCatalog("anthropic-stream-metrics", "anthropic_compatible", "Anthropic Stream Metrics", config, &.{.{
        .name = "anthropic-stream-test",
        .upstream_model = "anthropic-stream-test",
        .provider_account_id = "anthropic-stream-metrics",
    }});
    defer catalog.destroy();

    var engine = kosmoy.telemetry.MetricsEngine.init(std.testing.allocator, 1, 1) catch unreachable;
    defer engine.deinit();
    try engine.start();

    var harness: ShardHarness = .{ .metrics_engine = &engine };
    try harness.start(catalog);
    defer harness.stop();

    const client_fd = try connectLocalhost(harness.port);
    defer _ = linux.close(client_fd);
    const token = try harness.issueToken();
    defer std.testing.allocator.free(token);
    const body = "{\"model\":\"anthropic-stream-test\",\"stream\":true,\"max_tokens\":10}";
    var request_buffer: [512]u8 = undefined;
    const request = try std.fmt.bufPrint(
        &request_buffer,
        "POST /v1/messages HTTP/1.1\r\nAuthorization: Bearer {s}\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{s}",
        .{ token, body.len, body },
    );
    try writeAll(client_fd, request);
    const response = try readUntilClose(client_fd, 8000);
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "event: message_start") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "event: message_delta") != null);

    var record: ?*kosmoy.telemetry.RequestMetrics = null;
    const deadline = monotonicNs() + 8000 * std.time.ns_per_ms;
    while (monotonicNs() < deadline) {
        var batch: [4]*kosmoy.telemetry.RequestMetrics = undefined;
        const count = engine.drain(&batch);
        if (count > 0) {
            record = batch[0];
            for (batch[1..count]) |extra| extra.destroy();
            break;
        }
        var delay = linux.timespec{ .sec = 0, .nsec = 1 * std.time.ns_per_ms };
        while (linux.errno(linux.nanosleep(&delay, &delay)) == .INTR) {}
    }
    const metrics_record = record orelse return error.NoMetricsRecord;
    defer metrics_record.destroy();

    try std.testing.expect(metrics_record.streaming);
    try std.testing.expectEqual(.ok, metrics_record.outcome);
    // input_tokens from message_start and output_tokens from message_delta are
    // merged into one record even though both events arrive coalesced in a
    // single HTTP chunk (the production chunking the mock now mirrors).
    try std.testing.expect(metrics_record.usage.present);
    try std.testing.expectEqual(@as(u64, 7), metrics_record.usage.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 3), metrics_record.usage.completion_tokens);
    try std.testing.expect(metrics_record.stream_chunks >= 1);
}

test "completion worker mismatch is rejected by the connection token" {
    var session = kosmoy.net.ClientSession{ .fd = -1, .token = .{ .request_id = 7, .preparer_id = 2 } };
    defer session.deinit(std.testing.allocator);
    try std.testing.expect(session.matchesToken(.{ .request_id = 7, .preparer_id = 2 }));
    try std.testing.expect(!session.matchesToken(.{ .request_id = 8, .preparer_id = 2 }));
    try std.testing.expect(!session.matchesToken(.{ .request_id = 7, .preparer_id = 3 }));
    try std.testing.expectEqual(.send_gateway_error, session.upstreamFailureAction());
    session.response_head_committed = true;
    try std.testing.expectEqual(.close_after_drain, session.upstreamFailureAction());

    try session.enqueue(std.testing.allocator, .owned(try std.testing.allocator.dupe(u8, "first"), 5));
    try session.enqueue(std.testing.allocator, .owned(try std.testing.allocator.dupe(u8, "second"), 6));
    try std.testing.expectEqualStrings("first", session.currentOutput().?.remainingPart());
    try std.testing.expectEqual(@as(usize, 5), session.releaseCurrent(std.testing.allocator));
    try std.testing.expectEqualStrings("second", session.currentOutput().?.remainingPart());
    try std.testing.expectEqual(@as(usize, 6), session.releaseCurrent(std.testing.allocator));
}

test "shard rejects HTTP 1.0 forwarded chat before preparation" {
    const catalog = try emptyTestCatalog();
    defer catalog.destroy();
    var harness: ShardHarness = .{};
    try harness.start(catalog);
    defer harness.stop();

    const client_fd = try connectLocalhost(harness.port);
    defer _ = linux.close(client_fd);
    const token = try harness.issueToken();
    defer std.testing.allocator.free(token);
    var request_buffer: [512]u8 = undefined;
    const request = try std.fmt.bufPrint(&request_buffer, "POST /chat/completions HTTP/1.0\r\nAuthorization: Bearer {s}\r\nContent-Length: 2\r\n\r\n{{}}", .{token});
    try writeAll(client_fd, request);
    const response = try readUntilClose(client_fd, 8000);
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, response, "505 HTTP Version Not Supported") != null);
}

test "shard rejects HTTP 1.0 forwarded messages before preparation" {
    const catalog = try emptyTestCatalog();
    defer catalog.destroy();
    var harness: ShardHarness = .{};
    try harness.start(catalog);
    defer harness.stop();

    const client_fd = try connectLocalhost(harness.port);
    defer _ = linux.close(client_fd);
    const token = try harness.issueToken();
    defer std.testing.allocator.free(token);
    var request_buffer: [512]u8 = undefined;
    const request = try std.fmt.bufPrint(&request_buffer, "POST /v1/messages HTTP/1.0\r\nAuthorization: Bearer {s}\r\nContent-Length: 2\r\n\r\n{{}}", .{token});
    try writeAll(client_fd, request);
    const response = try readUntilClose(client_fd, 8000);
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, response, "505 HTTP Version Not Supported") != null);
    // The local error body uses the Anthropic envelope.
    try std.testing.expect(std.mem.indexOf(u8, response, "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"HTTP/1.1 is required\"}}") != null);
}

test "shard rejects unauthenticated forwarded chat" {
    const catalog = try emptyTestCatalog();
    defer catalog.destroy();
    var harness: ShardHarness = .{};
    try harness.start(catalog);
    defer harness.stop();

    const client_fd = try connectLocalhost(harness.port);
    defer _ = linux.close(client_fd);
    try writeAll(client_fd, "POST /chat/completions HTTP/1.1\r\nConnection: close\r\nContent-Length: 2\r\n\r\n{}");
    const response = try readUntilClose(client_fd, 8000);
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, response, "401 Unauthorized") != null);
    try std.testing.expect(std.mem.endsWith(u8, response, "{\"error\":{\"message\":\"missing or invalid gateway credential\",\"type\":\"invalid_request_error\",\"param\":null,\"code\":\"invalid_api_key\"}}"));

    // The Anthropic route answers in the Anthropic envelope.
    const messages_fd = try connectLocalhost(harness.port);
    defer _ = linux.close(messages_fd);
    try writeAll(messages_fd, "POST /v1/messages HTTP/1.1\r\nConnection: close\r\nContent-Length: 2\r\n\r\n{}");
    const messages_response = try readUntilClose(messages_fd, 8000);
    defer std.testing.allocator.free(messages_response);
    try std.testing.expect(std.mem.indexOf(u8, messages_response, "401 Unauthorized") != null);
    try std.testing.expect(std.mem.endsWith(u8, messages_response, "{\"type\":\"error\",\"error\":{\"type\":\"authentication_error\",\"message\":\"missing or invalid gateway credential\"}}"));
}

test "a model on the other protocol's endpoint is rejected as not served there" {
    const openai = try buildTestCatalog("openai_only", "openai", "OpenAI Only", "{\"api_key\":\"k\",\"base_url\":\"https://example.com/v1\"}", &.{.{ .name = "chat-model", .upstream_model = "chat-model", .provider_account_id = "openai_only" }});
    defer openai.destroy();
    var openai_gateway = try TestGatewayFixture.init(openai);
    defer openai_gateway.deinit();
    const on_messages = try prepareTestForwardedMessages(&openai_gateway, try std.testing.allocator.dupe(u8, "{\"model\":\"chat-model\"}"), false);
    switch (on_messages) {
        .response => |local| {
            defer std.testing.allocator.free(local.body);
            try std.testing.expect(std.mem.startsWith(u8, local.body, "HTTP/1.1 400 Bad Request\r\n"));
            try std.testing.expect(std.mem.endsWith(u8, local.body, "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"model is not served on /v1/messages\"}}"));
        },
        .upstream => |prepared| {
            prepared.deinit(std.testing.allocator);
            return error.UnexpectedUpstreamDispatch;
        },
    }

    const anthropic = try buildTestCatalog("anthropic_only", "anthropic_compatible", "Anthropic Only", "{\"api_key\":\"k\",\"base_url\":\"https://example.com\"}", &.{.{ .name = "messages-model", .upstream_model = "messages-model", .provider_account_id = "anthropic_only" }});
    defer anthropic.destroy();
    var anthropic_gateway = try TestGatewayFixture.init(anthropic);
    defer anthropic_gateway.deinit();
    const on_chat = try prepareTestForwardedChat(&anthropic_gateway, try std.testing.allocator.dupe(u8, "{\"model\":\"messages-model\"}"), false);
    switch (on_chat) {
        .response => |local| {
            defer std.testing.allocator.free(local.body);
            try std.testing.expect(std.mem.startsWith(u8, local.body, "HTTP/1.1 400 Bad Request\r\n"));
            try std.testing.expect(std.mem.endsWith(u8, local.body, "{\"error\":{\"message\":\"model is not served on /chat/completions\",\"type\":\"invalid_request_error\",\"param\":null,\"code\":\"model_not_supported\"}}"));
        },
        .upstream => |prepared| {
            prepared.deinit(std.testing.allocator);
            return error.UnexpectedUpstreamDispatch;
        },
    }
}

test "shard rejects unauthenticated chat after headers without waiting for body" {
    const catalog = try emptyTestCatalog();
    defer catalog.destroy();
    var harness: ShardHarness = .{};
    try harness.start(catalog);
    defer harness.stop();

    const client_fd = try connectLocalhost(harness.port);
    defer _ = linux.close(client_fd);
    try writeAll(client_fd, "POST /chat/completions HTTP/1.1\r\nContent-Length: 16777216\r\n\r\n");
    const response = try readUntilClose(client_fd, 8000);
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, response, "401 Unauthorized") != null);
}

test "shard remains live after malformed framing closes a connection" {
    const catalog = try emptyTestCatalog();
    defer catalog.destroy();
    var harness: ShardHarness = .{};
    try harness.start(catalog);
    defer harness.stop();

    const malformed_client = try connectLocalhost(harness.port);
    var malformed: [16 * 1024 + 1]u8 = undefined;
    @memset(&malformed, 'x');
    const prefix = "GET /status HTTP/1.1\r\nbroken-header\r\n\r\n";
    @memcpy(malformed[0..prefix.len], prefix);
    try writeAll(malformed_client, &malformed);
    _ = linux.close(malformed_client);

    const status_client = try connectLocalhost(harness.port);
    defer _ = linux.close(status_client);
    try writeAll(status_client, "GET /status HTTP/1.1\r\nConnection: close\r\n\r\n");
    const response = try readUntilClose(status_client, 2000);
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, response, "200 OK") != null);
}

test "descriptor exhaustion pauses accepting instead of failing the shard" {
    const catalog = try emptyTestCatalog();
    defer catalog.destroy();
    var harness: ShardHarness = .{};
    try harness.start(catalog);
    defer harness.stop();

    // Allocate the client socket while descriptors are still available.
    const raw = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    try std.testing.expect(linux.errno(raw) == .SUCCESS);
    const client_fd: i32 = @intCast(raw);
    defer _ = linux.close(client_fd);

    // Lower the soft RLIMIT_NOFILE to the lowest free descriptor number so the
    // shard's next accept fails with EMFILE.
    const probe: i32 = @intCast(linux.eventfd(0, linux.EFD.CLOEXEC));
    _ = linux.close(probe);
    const original = try std.posix.getrlimit(.NOFILE);
    try std.posix.setrlimit(.NOFILE, .{ .cur = @intCast(probe), .max = original.max });
    var restored = false;
    defer if (!restored) std.posix.setrlimit(.NOFILE, original) catch {};

    var addr = linux.sockaddr.in{
        .family = linux.AF.INET,
        .port = std.mem.nativeToBig(u16, harness.port),
        .addr = @bitCast([4]u8{ 127, 0, 0, 1 }),
        .zero = [_]u8{0} ** 8,
    };
    const rc = linux.connect(client_fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in));
    try std.testing.expect(linux.errno(rc) == .SUCCESS);

    var waited: usize = 0;
    while (harness.shard.accept_pauses.load(.monotonic) == 0 and !harness.shard_failed.load(.acquire) and waited < 2000) : (waited += 1) sleepTestTick();
    // Hold the exhaustion for a while: a paused listener is not retried
    // every turn, so the pause count stays at the tick cadence.
    for (0..300) |_| sleepTestTick();
    const pauses = harness.shard.accept_pauses.load(.monotonic);
    try std.posix.setrlimit(.NOFILE, original);
    restored = true;
    try std.testing.expect(!harness.shard_failed.load(.acquire));
    try std.testing.expect(pauses >= 1);
    try std.testing.expect(pauses <= 3);

    // Once descriptors are available again, the next maintenance tick
    // resumes accepting and the backlogged client is served.
    try writeAll(client_fd, "GET /status HTTP/1.1\r\nConnection: close\r\n\r\n");
    const response = try readUntilClose(client_fd, 5000);
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.startsWith(u8, response, "HTTP/1.1 200 OK"));
}

test "connection write idle deadline tracks progress" {
    var session = kosmoy.net.ClientSession{ .fd = -1 };
    session.markWriting(100);
    try std.testing.expect(!session.writeStalled(129, 30));
    try std.testing.expect(session.writeStalled(130, 30));
    session.write_progress_ns = 125;
    try std.testing.expect(!session.writeStalled(130, 30));
}

test "small-body request never leaves the fused shard" {
    var upstream = try MockUpstream.start(1);
    defer upstream.join();
    const base_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/v1", .{upstream.port});
    defer std.testing.allocator.free(base_url);
    const config = try std.fmt.allocPrint(std.testing.allocator, "{{\"api_key\":\"forward-test-key\",\"base_url\":\"{s}\"}}", .{base_url});
    defer std.testing.allocator.free(config);
    const state = try buildTestCatalog("inline_path", "openai", "Inline Path", config, &.{.{
        .name = "small-model",
        .upstream_model = "small-model",
        .provider_account_id = "inline_path",
    }});
    defer state.destroy();

    var harness: ShardHarness = .{};
    try harness.start(state);
    defer harness.stop();
    const response = try harnessForward(&harness, "/chat/completions", "{\"model\":\"small-model\"}", "");
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 200 OK") != null);
    // Path proof: a small body prepares inline on the shard thread; zero
    // cross-thread handoffs, zero preparation-worker round trips, zero
    // preparation wakes, and exactly one direct completion.
    try std.testing.expect(harness.pool.instrument.inline_preparations.load(.acquire) == 1);
    try std.testing.expect(harness.pool.instrument.direct_completions.load(.acquire) == 1);
    try std.testing.expect(harness.pool.instrument.prep_round_trips.load(.acquire) == 0);
    try std.testing.expect(harness.pool.instrument.prep_eventfd_writes.load(.acquire) == 0);
}

test "large-body streaming request routes through the preparation pool" {
    var upstream = try StreamingUpstream.start();
    defer upstream.join();
    const base_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/v1", .{upstream.port});
    defer std.testing.allocator.free(base_url);
    const config = try std.fmt.allocPrint(std.testing.allocator, "{{\"api_key\":\"test\",\"base_url\":\"{s}\"}}", .{base_url});
    defer std.testing.allocator.free(config);
    const state = try buildTestCatalog("prep_stream", "openai", "Prep Stream", config, &.{.{
        .name = "big-stream-model",
        .upstream_model = "big-stream-model",
        .provider_account_id = "prep_stream",
    }});
    defer state.destroy();

    var harness: ShardHarness = .{};
    try harness.start(state);
    defer harness.stop();
    // A body above the inline threshold with stream=true: the preparation pool
    // prepares it, the owning shard adds the transfer, and the SSE response
    // (including the mid-stream 400 ms hold) streams through the fused loop.
    var payload_buf: [9 * 1024]u8 = undefined;
    @memset(&payload_buf, 'x');
    const body = try std.fmt.allocPrint(std.testing.allocator, "{{\"model\":\"big-stream-model\",\"stream\":true,\"payload\":\"{s}\"}}", .{payload_buf[0..payload_buf.len]});
    defer std.testing.allocator.free(body);
    const response = try harnessForward(&harness, "/chat/completions", body, "");
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "text/event-stream") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "data: one") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "data: six") != null);
    try std.testing.expect(std.mem.endsWith(u8, response, "0\r\n\r\n"));
    try std.testing.expect(harness.pool.instrument.prep_round_trips.load(.acquire) == 1);
    try std.testing.expect(harness.pool.instrument.inline_preparations.load(.acquire) == 0);
}

test "large-body anthropic request routes through the preparation pool" {
    var upstream = try AnthropicMockUpstream.start(200);
    defer upstream.join();
    const base_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/anthropic", .{upstream.port});
    defer std.testing.allocator.free(base_url);
    const config = try std.fmt.allocPrint(std.testing.allocator, "{{\"api_key\":\"anthropic-forward-key\",\"base_url\":\"{s}\"}}", .{base_url});
    defer std.testing.allocator.free(config);
    const state = try buildTestCatalog("prep_anthropic", "anthropic_compatible", "Prep Anthropic", config, &.{.{
        .name = "big-claude-model",
        .upstream_model = "big-claude-model",
        .provider_account_id = "prep_anthropic",
    }});
    defer state.destroy();

    var harness: ShardHarness = .{};
    try harness.start(state);
    defer harness.stop();
    var payload_buf: [9 * 1024]u8 = undefined;
    @memset(&payload_buf, 'x');
    const body = try std.fmt.allocPrint(std.testing.allocator, "{{\"model\":\"big-claude-model\",\"max_tokens\":100,\"payload\":\"{s}\"}}", .{payload_buf[0..payload_buf.len]});
    defer std.testing.allocator.free(body);
    const response = try harnessForward(&harness, "/v1/messages", body, "");
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "msg_upstream") != null);
    try std.testing.expect(upstream.saw_messages_path.load(.acquire));
    try std.testing.expect(upstream.saw_anthropic_version.load(.acquire));
    // The anthropic wire format crosses the preparation pool exactly once.
    try std.testing.expect(harness.pool.instrument.prep_round_trips.load(.acquire) == 1);
    try std.testing.expect(harness.pool.instrument.inline_preparations.load(.acquire) == 0);
}

test "small then large body on one keep-alive connection use both paths" {
    var upstream = try MockUpstream.start(2);
    defer upstream.join();
    const base_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/v1", .{upstream.port});
    defer std.testing.allocator.free(base_url);
    const config = try std.fmt.allocPrint(std.testing.allocator, "{{\"api_key\":\"forward-test-key\",\"base_url\":\"{s}\"}}", .{base_url});
    defer std.testing.allocator.free(config);
    const state = try buildTestCatalog("mixed_path", "openai", "Mixed Path", config, &.{.{
        .name = "mixed-model",
        .upstream_model = "mixed-model",
        .provider_account_id = "mixed_path",
    }});
    defer state.destroy();

    var harness: ShardHarness = .{};
    try harness.start(state);
    defer harness.stop();
    const client_fd = try connectLocalhost(harness.port);
    defer _ = linux.close(client_fd);
    const token = try harness.issueToken();
    defer std.testing.allocator.free(token);
    var payload_buf: [9 * 1024]u8 = undefined;
    @memset(&payload_buf, 'x');
    const large_body = try std.fmt.allocPrint(std.testing.allocator, "{{\"model\":\"mixed-model\",\"payload\":\"{s}\"}}", .{payload_buf[0..payload_buf.len]});
    defer std.testing.allocator.free(large_body);
    const small_body = "{\"model\":\"mixed-model\"}";
    var request_buffer: [64 * 1024]u8 = undefined;
    const requests = try std.fmt.bufPrint(
        &request_buffer,
        "POST /chat/completions HTTP/1.1\r\nAuthorization: Bearer {s}\r\nContent-Length: {}\r\n\r\n{s}" ++
            "POST /chat/completions HTTP/1.1\r\nAuthorization: Bearer {s}\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{s}",
        .{ token, small_body.len, small_body, token, large_body.len, large_body },
    );
    try writeAll(client_fd, requests);
    const responses = try readUntilClose(client_fd, 8000);
    defer std.testing.allocator.free(responses);
    const first = std.mem.indexOf(u8, responses, "HTTP/1.1 200 OK");
    const second = std.mem.indexOf(u8, responses[first.? + 1 ..], "HTTP/1.1 200 OK");
    try std.testing.expect(first != null);
    try std.testing.expect(second != null);
    try std.testing.expectEqual(@as(usize, 2), upstream.request_count.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), upstream.connection_count.load(.acquire));
    // One request took each path on the same connection.
    try std.testing.expect(harness.pool.instrument.inline_preparations.load(.acquire) == 1);
    try std.testing.expect(harness.pool.instrument.prep_round_trips.load(.acquire) == 1);
}

test "large-body request routes through the preparation pool" {
    var upstream = try MockUpstream.start(1);
    defer upstream.join();
    const base_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/v1", .{upstream.port});
    defer std.testing.allocator.free(base_url);
    const config = try std.fmt.allocPrint(std.testing.allocator, "{{\"api_key\":\"forward-test-key\",\"base_url\":\"{s}\"}}", .{base_url});
    defer std.testing.allocator.free(config);
    const state = try buildTestCatalog("prep_pool", "openai", "Prep Pool", config, &.{.{
        .name = "big-model",
        .upstream_model = "big-model",
        .provider_account_id = "prep_pool",
    }});
    defer state.destroy();

    var harness: ShardHarness = .{};
    try harness.start(state);
    defer harness.stop();
    // A body above the 8 KiB inline threshold must cross the preparation pool
    // (shard -> preparation worker -> shard) and still reach the upstream.
    var payload_buf: [9 * 1024]u8 = undefined;
    @memset(&payload_buf, 'x');
    const body = try std.fmt.allocPrint(std.testing.allocator, "{{\"model\":\"big-model\",\"payload\":\"{s}\"}}", .{payload_buf[0..payload_buf.len]});
    defer std.testing.allocator.free(body);
    const response = try harnessForward(&harness, "/chat/completions", body, "");
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "chatcmpl-upstream") != null);
    try std.testing.expect(upstream.saw_chat_path.load(.acquire));
    try std.testing.expect(upstream.saw_auth.load(.acquire));
    // Path proof: the body exceeds the inline threshold, so the request must
    // have crossed the preparation pool exactly once (shard -> preparation
    // worker -> shard) and never prepared inline on the shard.
    try std.testing.expect(harness.pool.instrument.prep_round_trips.load(.acquire) == 1);
    try std.testing.expect(harness.pool.instrument.inline_preparations.load(.acquire) == 0);
    try std.testing.expect(harness.pool.instrument.prep_eventfd_writes.load(.acquire) >= 1);
    try std.testing.expect(harness.pool.instrument.direct_completions.load(.acquire) == 1);
    try std.testing.expect(harness.pool.instrument.saturation_events.load(.acquire) == 0);
}

test "shard forwards a request and retains pipelined bytes" {
    var upstream = try MockUpstream.start(1);
    defer upstream.join();
    const state = try installTestRoute("shard-forward", upstream.port);
    defer uninstallTestRoute(state);

    var harness: ShardHarness = .{};
    try harness.start(state);
    defer harness.stop();

    const client_fd = try connectLocalhost(harness.port);
    defer _ = linux.close(client_fd);
    const token = try harness.issueToken();
    defer std.testing.allocator.free(token);
    const body = "{\"model\":\"shard-forward\"}";
    var request_buffer: [1024]u8 = undefined;
    const requests = try std.fmt.bufPrint(
        &request_buffer,
        "POST /chat/completions HTTP/1.1\r\nAuthorization: Bearer {s}\r\nContent-Length: {}\r\n\r\n{s}GET /status HTTP/1.1\r\nConnection: close\r\n\r\n",
        .{ token, body.len, body },
    );
    try writeAll(client_fd, requests);

    const responses = try readUntilClose(client_fd, 5000);
    defer std.testing.allocator.free(responses);
    const first_status = std.mem.indexOf(u8, responses, "HTTP/1.1 200 OK") orelse return error.MissingForwardedResponse;
    const forwarded_body = std.mem.indexOf(u8, responses, "chatcmpl-upstream") orelse return error.MissingForwardedResponse;
    const second_status_offset = std.mem.indexOf(u8, responses[first_status + 1 ..], "HTTP/1.1 200 OK") orelse return error.MissingPipelinedResponse;
    const second_status = first_status + 1 + second_status_offset;
    const status_body = std.mem.indexOf(u8, responses, "{\"status\":\"ok\"}") orelse return error.MissingPipelinedResponse;
    try std.testing.expect(first_status < forwarded_body);
    try std.testing.expect(forwarded_body < second_status);
    try std.testing.expect(second_status < status_body);
}

test "shard keeps delayed streaming token until end" {
    var upstream = try StreamingUpstream.start();
    defer upstream.join();
    const state = try installTestRoute("shard-stream", upstream.port);
    defer uninstallTestRoute(state);

    var harness: ShardHarness = .{};
    try harness.start(state);
    defer harness.stop();

    const client_fd = try connectLocalhost(harness.port);
    defer _ = linux.close(client_fd);
    const token = try harness.issueToken();
    defer std.testing.allocator.free(token);
    const body = "{\"model\":\"shard-stream\",\"stream\":true}";
    var request_buffer: [1024]u8 = undefined;
    const request = try std.fmt.bufPrint(
        &request_buffer,
        "POST /chat/completions HTTP/1.1\r\nAuthorization: Bearer {s}\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{s}",
        .{ token, body.len, body },
    );
    try writeAll(client_fd, request);

    // StreamingUpstream pauses for 400 ms between chunks four and five. The
    // shard must keep the token after its first output drain and accept
    // the delayed data and terminal event.
    const response = try readUntilClose(client_fd, 5000);
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "data: one") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "data: four") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "data: five") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "data: six") != null);
    try std.testing.expect(std.mem.endsWith(u8, response, "0\r\n\r\n"));
}

test "downstream disconnect cancels the shard token" {
    var upstream = try HeldUpstream.start();
    defer upstream.join();
    const state = try installTestRoute("shard-cancel", upstream.port);
    defer uninstallTestRoute(state);

    var harness: ShardHarness = .{};
    try harness.start(state);
    defer harness.stop();

    const client_fd = try connectLocalhost(harness.port);
    const token = try harness.issueToken();
    defer std.testing.allocator.free(token);
    const body = "{\"model\":\"shard-cancel\",\"stream\":true}";
    var request_buffer: [1024]u8 = undefined;
    const request = try std.fmt.bufPrint(
        &request_buffer,
        "POST /chat/completions HTTP/1.1\r\nAuthorization: Bearer {s}\r\nContent-Length: {}\r\n\r\n{s}",
        .{ token, body.len, body },
    );
    try writeAll(client_fd, request);
    try waitForAtomicBool(upstream.received, true, 2000);
    try waitForShardTransfers(&harness, 1, 2000);

    _ = linux.close(client_fd);
    try waitForShardTransfers(&harness, 0, 2000);
}

test "shard disposes completions with stale routing identity" {
    const catalog = try emptyTestCatalog();
    defer catalog.destroy();
    var harness: ShardHarness = .{};
    try harness.start(catalog);
    defer harness.stop();

    const client_fd = try connectLocalhost(harness.port);
    defer _ = linux.close(client_fd);
    try writeAll(client_fd, "GET /status HTTP/1.1\r\n\r\n");
    const first_response = try readUntilMarker(client_fd, "{\"status\":\"ok\"}", 2000);
    defer std.testing.allocator.free(first_response);

    _ = try harness.shard.completions.push(0, .{
        .context = testContext(1, 0, 1, 1, false),
        .result = .{ .response = try std.testing.allocator.dupe(u8, "wrong shard") },
    });
    _ = try harness.shard.completions.push(0, .{
        .context = testContext(1, 0, 0, 1, false),
        .result = .{ .response = try std.testing.allocator.dupe(u8, "stale request") },
    });
    wakeTestFd(harness.shard.event_fd);
    try waitForCompletionDrain(&harness.shard.completions, 2000);

    try writeAll(client_fd, "GET /status HTTP/1.1\r\nConnection: close\r\n\r\n");
    const second_response = try readUntilClose(client_fd, 2000);
    defer std.testing.allocator.free(second_response);
    try std.testing.expect(std.mem.indexOf(u8, second_response, "HTTP/1.1 200 OK") != null);
}

test "chat completions rejects invalid model fields" {
    const catalog = try emptyTestCatalog();
    defer catalog.destroy();
    var gateway = try TestGatewayFixture.init(catalog);
    defer gateway.deinit();
    const Case = struct { body: []const u8, message: []const u8 };
    const cases = [_]Case{
        .{ .body = "{}", .message = "optional boolean stream field" },
        .{ .body = "{\"model\":42}", .message = "optional boolean stream field" },
        .{ .body = "{\"model\":\"broken\"", .message = "request body must be a JSON object" },
        .{ .body = "[1,2]", .message = "request body must be a JSON object" },
    };
    for (cases) |case| {
        const result = try prepareTestForwardedChat(&gateway, try std.testing.allocator.dupe(u8, case.body), false);
        switch (result) {
            .response => |local| {
                defer std.testing.allocator.free(local.body);
                try std.testing.expect(std.mem.indexOf(u8, local.body, "HTTP/1.1 400 Bad Request") != null);
                try std.testing.expect(std.mem.indexOf(u8, local.body, "{\"error\":{\"message\":\"") != null);
                try std.testing.expect(std.mem.indexOf(u8, local.body, case.message) != null);
            },
            .upstream => |prepared| {
                prepared.deinit(std.testing.allocator);
                return error.UnexpectedUpstreamDispatch;
            },
        }
    }
}

test "chat completions returns not found for an unknown model" {
    const catalog = try emptyTestCatalog();
    defer catalog.destroy();
    var gateway = try TestGatewayFixture.init(catalog);
    defer gateway.deinit();
    const result = try prepareTestForwardedChat(&gateway, try std.testing.allocator.dupe(u8, "{\"model\":\"unknown\"}"), false);
    switch (result) {
        .response => |local| {
            defer std.testing.allocator.free(local.body);
            try std.testing.expect(std.mem.indexOf(u8, local.body, "HTTP/1.1 404 Not Found") != null);
            try std.testing.expect(std.mem.endsWith(u8, local.body, "{\"error\":{\"message\":\"model not found\",\"type\":\"invalid_request_error\",\"param\":null,\"code\":\"model_not_found\"}}"));
        },
        .upstream => |prepared| {
            prepared.deinit(std.testing.allocator);
            return error.UnexpectedUpstreamDispatch;
        },
    }
}

test "chat routing delegates non-routing JSON validation to provider" {
    const catalog = try buildTestCatalog(
        "body-offset",
        "openai_compatible",
        "Body Offset",
        "{\"api_key\":\"test\",\"base_url\":\"https://example.com/v1\"}",
        &.{.{ .name = "router-model", .upstream_model = "router-model", .provider_account_id = "body-offset" }},
    );
    defer catalog.destroy();
    var gateway = try TestGatewayFixture.init(catalog);
    defer gateway.deinit();

    // Content after both routing fields is not validated: it is forwarded
    // unchanged, exactly as the client sent it. On the upstream path the body
    // moves into `prepared`, so the input is not freed here.
    const trailing_junk = try std.testing.allocator.dupe(u8, "{\"model\":\"router-model\",\"stream\":false}this is not json,{");
    const forwarded = try prepareTestForwardedChat(&gateway, trailing_junk, false);
    switch (forwarded) {
        .upstream => |prepared| {
            defer prepared.deinit(std.testing.allocator);
            try std.testing.expect(prepared.body.bytes.ptr == trailing_junk.ptr);
            try std.testing.expect(!prepared.operation.streaming());
        },
        .response => |local| {
            std.testing.allocator.free(local.body);
            return error.UnexpectedResponse;
        },
    }

    // Unknown value grammar remains the provider's responsibility when the
    // top-level routing skeleton is unambiguous.
    const invalid_unknown = try std.testing.allocator.dupe(u8, "{\"model\":\"router-model\",\"stream\":false,\"temperature\":01}");
    const delegated = try prepareTestForwardedChat(&gateway, invalid_unknown, false);
    switch (delegated) {
        .upstream => |prepared| {
            defer prepared.deinit(std.testing.allocator);
            try std.testing.expect(prepared.body.bytes.ptr == invalid_unknown.ptr);
        },
        .response => |local| {
            std.testing.allocator.free(local.body);
            return error.UnexpectedResponse;
        },
    }

    const invalid_unknown_literal = try std.testing.allocator.dupe(u8, "{\"model\":\"router-model\",\"stream\":false,\"extension\":truejunk}");
    const delegated_literal = try prepareTestForwardedChat(&gateway, invalid_unknown_literal, false);
    switch (delegated_literal) {
        .upstream => |prepared| {
            defer prepared.deinit(std.testing.allocator);
            try std.testing.expect(prepared.body.bytes.ptr == invalid_unknown_literal.ptr);
        },
        .response => |local| {
            std.testing.allocator.free(local.body);
            return error.UnexpectedResponse;
        },
    }

    const escaped_route = try std.testing.allocator.dupe(u8, "{\"mo\\u0064el\":\"router\\u002dmodel\",\"stream\":false}");
    const escaped = try prepareTestForwardedChat(&gateway, escaped_route, false);
    switch (escaped) {
        .upstream => |prepared| {
            defer prepared.deinit(std.testing.allocator);
            try std.testing.expect(prepared.body.bytes.ptr == escaped_route.ptr);
        },
        .response => |local| {
            std.testing.allocator.free(local.body);
            return error.UnexpectedResponse;
        },
    }

    // A nested object before model must be skipped, not read as routing data.
    const nested_before = try std.testing.allocator.dupe(u8, "{\"meta\":{\"model\":\"not-me\"},\"model\":\"router-model\"}");
    const nested = try prepareTestForwardedChat(&gateway, nested_before, false);
    switch (nested) {
        .upstream => |prepared| {
            defer prepared.deinit(std.testing.allocator);
            try std.testing.expect(prepared.body.bytes.ptr == nested_before.ptr);
        },
        .response => |local| {
            std.testing.allocator.free(local.body);
            return error.UnexpectedResponse;
        },
    }
}

test "chat routing rejects ambiguous routing structure" {
    const catalog = try buildTestCatalog(
        "body-offset",
        "openai_compatible",
        "Body Offset",
        "{\"api_key\":\"test\",\"base_url\":\"https://example.com/v1\"}",
        &.{.{ .name = "router-model", .upstream_model = "router-model", .provider_account_id = "body-offset" }},
    );
    defer catalog.destroy();
    var gateway = try TestGatewayFixture.init(catalog);
    defer gateway.deinit();
    const broken = [_][]const u8{
        "{\"model\":\"router-model\"", // object never closes
        "{\"model\":\"router-model\",\"stream\":fal", // truncated stream value
        "{\"model\":\"router-model\",\"stream\":\"yes\"}", // non-boolean stream
        "{\"model\":\"router-model\",\"model\":\"other\"}", // duplicate model key
        "{\"model\":\"router-model\",\"stream\":false,\"model\":\"other\"}", // duplicate after both fields
        "{\"model\":\"router-model\",\"stream\":false,\"mo\\u0064el\":\"other\"}", // escaped duplicate
        "{\"model\":\"router-model\" \"stream\":false}", // missing member comma
        "{\"model\":\"router-model\",\"stream\":falsejunk}", // literal prefix
        "{\"model\":\"router-model\",\"x\":}", // broken value before stream
        "{\"stream\":false,\"model\":42}", // non-string model after stream
    };
    for (broken) |body| {
        const result = try prepareTestForwardedChat(&gateway, try std.testing.allocator.dupe(u8, body), false);
        switch (result) {
            .response => |local| {
                defer std.testing.allocator.free(local.body);
                try std.testing.expect(std.mem.indexOf(u8, local.body, "HTTP/1.1 400 Bad Request") != null);
            },
            .upstream => |prepared| {
                prepared.deinit(std.testing.allocator);
                return error.UnexpectedUpstreamDispatch;
            },
        }
    }
}

test "chat alias splice preserves every byte outside the model value" {
    const catalog = try buildTestCatalog(
        "body-offset",
        "openai_compatible",
        "Body Offset",
        "{\"api_key\":\"test\",\"base_url\":\"https://example.com/v1\"}",
        &.{.{ .name = "public-model", .upstream_model = "provider-model", .provider_account_id = "body-offset" }},
    );
    defer catalog.destroy();
    var gateway = try TestGatewayFixture.init(catalog);
    defer gateway.deinit();

    const alias_body = try std.testing.allocator.dupe(u8, "{\"model\":\"public\\u002dmodel\",\"meta\":{\"model\":\"keep\"} , \"x\" : 1.50 }");
    const alias = try prepareTestForwardedChat(&gateway, alias_body, false);
    switch (alias) {
        .upstream => |prepared| {
            defer prepared.deinit(std.testing.allocator);
            try std.testing.expect(prepared.body.bytes.len <= prepared.body.allocation.len);
            // Only the model value changes; whitespace, numbers, and nested
            // fields survive byte-for-byte.
            try std.testing.expectEqualStrings("{\"model\":\"provider-model\",\"meta\":{\"model\":\"keep\"} , \"x\" : 1.50 }", prepared.body.bytes);
        },
        .response => |local| {
            std.testing.allocator.free(local.body);
            return error.UnexpectedResponse;
        },
    }
}

test "fixture chat alias request rewrites to the upstream model" {
    // The canonical cross-repo chat request vector carries the alias
    // `mock-v1`; the real preparation pipeline must rewrite exactly that
    // model value to the upstream model and forward the rest byte-identically.
    const catalog = try buildTestCatalog(
        "fixture-provider",
        "openai_compatible",
        "Fixture Provider",
        "{\"api_key\":\"fixture-key\",\"base_url\":\"https://fixture.example.com/v1\"}",
        &.{.{ .name = "mock-v1", .upstream_model = "mock-v1-upstream", .provider_account_id = "fixture-provider" }},
    );
    defer catalog.destroy();
    var gateway = try TestGatewayFixture.init(catalog);
    defer gateway.deinit();

    const vector = @embedFile("fixtures/chat_completions_request.json");
    const alias_body = try std.testing.allocator.dupe(u8, vector);
    // The preparation pipeline consumes `alias_body` (alias mode frees the
    // original); the prepared body owns its own allocation.
    const prepared = try prepareTestForwardedChat(&gateway, alias_body, false);
    switch (prepared) {
        .upstream => |up| {
            defer up.deinit(std.testing.allocator);
            try std.testing.expect(std.mem.indexOf(u8, up.body.bytes, "\"mock-v1-upstream\"") != null);
            try std.testing.expect(std.mem.indexOf(u8, up.body.bytes, "\"mock-v1\"") == null);
            // The canonical alias body keeps its alias length elsewhere; only
            // the model value span grows by the upstream-model delta.
            try std.testing.expectEqual(alias_body.len - "mock-v1".len + "mock-v1-upstream".len, up.body.bytes.len);
        },
        .response => |local| {
            std.testing.allocator.free(local.body);
            return error.UnexpectedResponse;
        },
    }
}

test "the former mock route path is an unknown path" {
    const response = try kosmoy.api.router.handle(std.testing.allocator, "POST /mock/v1/chat/completions HTTP/1.1\r\nContent-Length: 2\r\n\r\n{}", true);
    defer std.testing.allocator.free(response);
    const missing = try kosmoy.api.router.handle(std.testing.allocator, "POST /missing HTTP/1.1\r\nContent-Length: 2\r\n\r\n{}", true);
    defer std.testing.allocator.free(missing);
    try std.testing.expect(std.mem.startsWith(u8, response, "HTTP/1.1 404 Not Found\r\n"));
    try std.testing.expectEqualStrings(missing, response);
}

test "messages alias splice preserves every byte outside the model value" {
    const catalog = try buildTestCatalog(
        "anthropic-body-offset",
        "anthropic_compatible",
        "Anthropic Body Offset",
        "{\"api_key\":\"test\",\"base_url\":\"https://example.com/anthropic\"}",
        &.{.{ .name = "public-model", .upstream_model = "provider-model", .provider_account_id = "anthropic-body-offset" }},
    );
    defer catalog.destroy();
    var gateway = try TestGatewayFixture.init(catalog);
    defer gateway.deinit();

    const alias_body = try std.testing.allocator.dupe(u8, "{\"model\":\"public\\u002dmodel\",\"meta\":{\"model\":\"keep\"} , \"x\" : 1.50 }");
    const alias = try prepareTestForwardedMessages(&gateway, alias_body, false);
    switch (alias) {
        .upstream => |prepared| {
            defer prepared.deinit(std.testing.allocator);
            try std.testing.expect(prepared.body.bytes.len <= prepared.body.allocation.len);
            try std.testing.expectEqualStrings("{\"model\":\"provider-model\",\"meta\":{\"model\":\"keep\"} , \"x\" : 1.50 }", prepared.body.bytes);
            try std.testing.expectEqual(@as(kosmoy.provider.UpstreamProtocol, .anthropic_messages), prepared.upstream_protocol);
        },
        .response => |local| {
            std.testing.allocator.free(local.body);
            return error.UnexpectedResponse;
        },
    }
}

test "endpoints returns not found" {
    const response = try kosmoy.api.router.handle(std.testing.allocator, "GET /missing HTTP/1.1\r\n\r\n", false);
    defer std.testing.allocator.free(response);

    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 404 Not Found") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "connection: close") != null);
}

test "debug memory endpoint is gated behind the tracking flag" {
    kosmoy.debug.memory.enabled = false;
    const disabled = try kosmoy.api.router.handle(std.testing.allocator, "GET /debug/memory HTTP/1.1\r\n\r\n", true);
    defer std.testing.allocator.free(disabled);
    try std.testing.expect(std.mem.indexOf(u8, disabled, "HTTP/1.1 404 Not Found") != null);
    try std.testing.expect(std.mem.indexOf(u8, disabled, "{\"error\":\"not found\"}") != null);

    kosmoy.debug.memory.enabled = true;
    defer kosmoy.debug.memory.enabled = false;
    const response = try kosmoy.api.router.handle(std.testing.allocator, "GET /debug/memory HTTP/1.1\r\n\r\n", true);
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "\"tracking\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "\"process\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "\"enabled\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "connection: keep-alive") != null);
}

fn putRequiredGatewayEnv(env: *std.process.Environ.Map) !void {
    try env.put("KOSMOY_GATEWAY_JWT_SECRET", "0123456789abcdef0123456789abcdef");
    try env.put("KOSMOY_GATEWAY_RUNTIME_SNAPSHOT_URL", "http://control/internal/v1/runtime-snapshot");
    try env.put("KOSMOY_GATEWAY_RUNTIME_EVENTS_URL", "http://control/internal/v1/runtime-events");
    try env.put("KOSMOY_GATEWAY_RUNTIME_SYNC_TOKEN", "abcdefghijklmnopqrstuvwxyz012345");
    try env.put("KOSMOY_GATEWAY_USAGE_URL", "http://control/internal/v1/usage-events");
}

test "bootstrap loads config from environment" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("KOSMOY_GATEWAY_PORT", "9090");
    try putRequiredGatewayEnv(&env);
    try env.put("KOSMOY_GATEWAY_REACTORS", "2");
    try env.put("KOSMOY_GATEWAY_PREPARATION_WORKERS", "4");

    const config = try kosmoy.config.load(&env);
    try std.testing.expectEqual(@as(u16, 9090), config.server.server_port);
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef", config.security.jwt_secret);
    try std.testing.expectEqualStrings("http://control/internal/v1/runtime-snapshot", config.runtime.snapshot_url.?);
    try std.testing.expectEqualStrings("http://control/internal/v1/runtime-events", config.runtime.events_url.?);
    try std.testing.expectEqual(@as(?[]const u8, null), config.runtime.snapshot_file);
    try std.testing.expectEqualStrings("abcdefghijklmnopqrstuvwxyz012345", config.runtime.sync_token.?);
    try std.testing.expectEqualStrings("http://control/internal/v1/usage-events", config.telemetry.usage_url.?);
    try std.testing.expectEqual(@as(u16, 2), config.data_plane.shards);
    try std.testing.expectEqual(@as(u16, 4), config.preparation.preparation_workers);
}

test "runtime sync token is required and bounded" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("KOSMOY_GATEWAY_JWT_SECRET", "0123456789abcdef0123456789abcdef");
    try env.put("KOSMOY_GATEWAY_RUNTIME_SNAPSHOT_URL", "http://control/snapshot");
    try env.put("KOSMOY_GATEWAY_RUNTIME_EVENTS_URL", "http://control/events");
    try env.put("KOSMOY_GATEWAY_USAGE_URL", "http://control/usage");
    try std.testing.expectError(error.MissingEnvironmentVariable, kosmoy.config.load(&env));
    try env.put("KOSMOY_GATEWAY_RUNTIME_SYNC_TOKEN", "too-short");
    try std.testing.expectError(error.InvalidEnvironmentVariable, kosmoy.config.load(&env));
}

test "standalone mode reads the snapshot from a file without control-plane settings" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("KOSMOY_GATEWAY_JWT_SECRET", "0123456789abcdef0123456789abcdef");
    try env.put("KOSMOY_GATEWAY_RUNTIME_SNAPSHOT_FILE", "/etc/kosmoy/snapshot.json");

    const config = try kosmoy.config.load(&env);
    try std.testing.expectEqualStrings("/etc/kosmoy/snapshot.json", config.runtime.snapshot_file.?);
    try std.testing.expectEqual(@as(?[]const u8, null), config.runtime.snapshot_url);
    try std.testing.expectEqual(@as(?[]const u8, null), config.runtime.sync_token);
    try std.testing.expectEqual(@as(?[]const u8, null), config.telemetry.usage_url);
    try std.testing.expectEqualStrings("/etc/kosmoy/snapshot.json", kosmoy.bootstrap.runtimeSource(config).file);
}

test "standalone mode rejects a second snapshot source" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try putRequiredGatewayEnv(&env);
    try env.put("KOSMOY_GATEWAY_RUNTIME_SNAPSHOT_FILE", "/etc/kosmoy/snapshot.json");
    try std.testing.expectError(error.ConflictingEnvironmentVariables, kosmoy.config.load(&env));
}

test "usage publication is optional and needs the sync token when enabled" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("KOSMOY_GATEWAY_JWT_SECRET", "0123456789abcdef0123456789abcdef");
    try env.put("KOSMOY_GATEWAY_RUNTIME_SNAPSHOT_FILE", "/etc/kosmoy/snapshot.json");
    try env.put("KOSMOY_GATEWAY_USAGE_URL", "http://control/internal/v1/usage-events");
    try std.testing.expectError(error.MissingEnvironmentVariable, kosmoy.config.load(&env));
    try env.put("KOSMOY_GATEWAY_RUNTIME_SYNC_TOKEN", "too-short");
    try std.testing.expectError(error.InvalidEnvironmentVariable, kosmoy.config.load(&env));
    try env.put("KOSMOY_GATEWAY_RUNTIME_SYNC_TOKEN", "abcdefghijklmnopqrstuvwxyz012345");
    const config = try kosmoy.config.load(&env);
    try std.testing.expectEqualStrings("http://control/internal/v1/usage-events", config.telemetry.usage_url.?);

    var remote_env = std.process.Environ.Map.init(std.testing.allocator);
    defer remote_env.deinit();
    try putRequiredGatewayEnv(&remote_env);
    _ = remote_env.swapRemove("KOSMOY_GATEWAY_USAGE_URL");
    try std.testing.expectEqual(@as(?[]const u8, null), (try kosmoy.config.load(&remote_env)).telemetry.usage_url);
}

test "JWT signing secret is required and bounded" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("KOSMOY_GATEWAY_RUNTIME_SNAPSHOT_URL", "http://control/snapshot");
    try env.put("KOSMOY_GATEWAY_RUNTIME_EVENTS_URL", "http://control/events");
    try env.put("KOSMOY_GATEWAY_RUNTIME_SYNC_TOKEN", "abcdefghijklmnopqrstuvwxyz012345");
    try env.put("KOSMOY_GATEWAY_USAGE_URL", "http://control/usage");
    try std.testing.expectError(error.MissingEnvironmentVariable, kosmoy.config.load(&env));
    try env.put("KOSMOY_GATEWAY_JWT_SECRET", "too-short");
    try std.testing.expectError(error.InvalidEnvironmentVariable, kosmoy.config.load(&env));
}

test "shard and preparation worker config default and reject invalid values" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try putRequiredGatewayEnv(&env);
    const automatic = try kosmoy.config.load(&env);
    try std.testing.expect(automatic.data_plane.shards >= 1 and automatic.data_plane.shards <= 4);
    try std.testing.expect(automatic.preparation.preparation_workers >= 1 and automatic.preparation.preparation_workers <= 4);

    for ([_][]const u8{ "KOSMOY_GATEWAY_REACTORS", "KOSMOY_GATEWAY_PREPARATION_WORKERS" }) |name| {
        for ([_][]const u8{ "0", "65536", "not-a-number" }) |value| {
            try env.put(name, value);
            try std.testing.expectError(error.InvalidEnvironmentVariable, kosmoy.config.load(&env));
        }
        try env.put(name, "1");
    }
}

test "tracking allocator config flag parses and rejects invalid values" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try putRequiredGatewayEnv(&env);
    try env.put("KOSMOY_GATEWAY_TRACK_ALLOCATIONS", "true");
    try std.testing.expect((try kosmoy.config.load(&env)).diagnostics.track_allocations);
    try env.put("KOSMOY_GATEWAY_TRACK_ALLOCATIONS", "0");
    try std.testing.expect(!(try kosmoy.config.load(&env)).diagnostics.track_allocations);
    try env.put("KOSMOY_GATEWAY_TRACK_ALLOCATIONS", "not-a-boolean");
    try std.testing.expectError(error.InvalidEnvironmentVariable, kosmoy.config.load(&env));
}

test "downstream shard limit config parses and rejects invalid values" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try putRequiredGatewayEnv(&env);
    const defaults = try kosmoy.config.load(&env);
    try std.testing.expectEqual(@as(usize, 65536), defaults.data_plane.max_clients_per_shard);
    try std.testing.expectEqual(@as(usize, 64 * 1024 * 1024), defaults.data_plane.max_output_bytes_per_connection);
    try std.testing.expectEqual(@as(usize, 256 * 1024 * 1024), defaults.data_plane.max_output_bytes_per_shard);
    try std.testing.expectEqual(@as(usize, 64 * 1024), defaults.data_plane.read_budget_bytes);
    try std.testing.expectEqual(@as(u64, 120), defaults.data_plane.read_idle_timeout_seconds);
    try std.testing.expectEqual(@as(u32, 120_000), defaults.data_plane.upstream_deadline_ms);
    try std.testing.expectEqual(@as(usize, 256 * 1024 * 1024), defaults.data_plane.max_read_capacity_bytes_per_shard);
    try std.testing.expectEqual(@as(u64, 30), defaults.data_plane.read_progress_timeout_seconds);
    try std.testing.expectEqual(@as(usize, 128), defaults.data_plane.isolation_active_cap);
    try std.testing.expectEqual(@as(u32, 0), defaults.data_plane.isolation_token_rate_per_second);

    try env.put("KOSMOY_GATEWAY_MAX_CLIENTS_PER_REACTOR", "1000");
    try env.put("KOSMOY_GATEWAY_MAX_OUTPUT_BYTES_PER_CONNECTION", "100000");
    try env.put("KOSMOY_GATEWAY_MAX_OUTPUT_BYTES_PER_REACTOR", "200000");
    try env.put("KOSMOY_GATEWAY_READ_BUDGET_BYTES", "4096");
    try env.put("KOSMOY_GATEWAY_READ_IDLE_TIMEOUT_SECONDS", "30");
    try env.put("KOSMOY_GATEWAY_UPSTREAM_DEADLINE_MS", "5000");
    try env.put("KOSMOY_GATEWAY_MAX_READ_CAPACITY_BYTES_PER_SHARD", "1000");
    try env.put("KOSMOY_GATEWAY_READ_PROGRESS_TIMEOUT_SECONDS", "60");
    try env.put("KOSMOY_GATEWAY_ISOLATION_ACTIVE_CAP", "64");
    try env.put("KOSMOY_GATEWAY_ISOLATION_TOKEN_RATE_PER_SECOND", "100");
    const overridden = try kosmoy.config.load(&env);
    try std.testing.expectEqual(@as(usize, 1000), overridden.data_plane.max_clients_per_shard);
    try std.testing.expectEqual(@as(usize, 100000), overridden.data_plane.max_output_bytes_per_connection);
    try std.testing.expectEqual(@as(usize, 200000), overridden.data_plane.max_output_bytes_per_shard);
    try std.testing.expectEqual(@as(usize, 4096), overridden.data_plane.read_budget_bytes);
    try std.testing.expectEqual(@as(u64, 30), overridden.data_plane.read_idle_timeout_seconds);
    try std.testing.expectEqual(@as(u32, 5000), overridden.data_plane.upstream_deadline_ms);
    try std.testing.expectEqual(@as(usize, 1000), overridden.data_plane.max_read_capacity_bytes_per_shard);
    try std.testing.expectEqual(@as(u64, 60), overridden.data_plane.read_progress_timeout_seconds);
    try std.testing.expectEqual(@as(usize, 64), overridden.data_plane.isolation_active_cap);
    try std.testing.expectEqual(@as(u32, 100), overridden.data_plane.isolation_token_rate_per_second);

    for ([_][]const u8{
        "KOSMOY_GATEWAY_MAX_CLIENTS_PER_REACTOR",
        "KOSMOY_GATEWAY_MAX_OUTPUT_BYTES_PER_CONNECTION",
        "KOSMOY_GATEWAY_MAX_OUTPUT_BYTES_PER_REACTOR",
        "KOSMOY_GATEWAY_READ_BUDGET_BYTES",
        "KOSMOY_GATEWAY_READ_IDLE_TIMEOUT_SECONDS",
        "KOSMOY_GATEWAY_MAX_READ_CAPACITY_BYTES_PER_SHARD",
        "KOSMOY_GATEWAY_READ_PROGRESS_TIMEOUT_SECONDS",
        "KOSMOY_GATEWAY_ISOLATION_TOKEN_RATE_PER_SECOND",
    }) |name| {
        try env.put(name, "not-a-number");
        try std.testing.expectError(error.InvalidEnvironmentVariable, kosmoy.config.load(&env));
        try env.put(name, "1");
    }
    // The upstream deadline is range-bounded: below 1 s, above 900 s, and
    // malformed values are rejected.
    for ([_][]const u8{ "999", "900001", "not-a-number" }) |value| {
        try env.put("KOSMOY_GATEWAY_UPSTREAM_DEADLINE_MS", value);
        try std.testing.expectError(error.InvalidEnvironmentVariable, kosmoy.config.load(&env));
    }
    try env.put("KOSMOY_GATEWAY_UPSTREAM_DEADLINE_MS", "1000");
    try std.testing.expectEqual(@as(u32, 1000), (try kosmoy.config.load(&env)).data_plane.upstream_deadline_ms);
    try env.put("KOSMOY_GATEWAY_UPSTREAM_DEADLINE_MS", "900000");
    try std.testing.expectEqual(@as(u32, 900000), (try kosmoy.config.load(&env)).data_plane.upstream_deadline_ms);
    // The isolation cap is range-bounded to 1..512.
    for ([_][]const u8{ "0", "513", "not-a-number" }) |value| {
        try env.put("KOSMOY_GATEWAY_ISOLATION_ACTIVE_CAP", value);
        try std.testing.expectError(error.InvalidEnvironmentVariable, kosmoy.config.load(&env));
    }
    try env.put("KOSMOY_GATEWAY_ISOLATION_ACTIVE_CAP", "512");
    try std.testing.expectEqual(@as(usize, 512), (try kosmoy.config.load(&env)).data_plane.isolation_active_cap);
    // The token rate is u32: a value above 2^32-1 is rejected, not truncated.
    try env.put("KOSMOY_GATEWAY_ISOLATION_TOKEN_RATE_PER_SECOND", "4294967295");
    try std.testing.expectEqual(@as(u32, 4294967295), (try kosmoy.config.load(&env)).data_plane.isolation_token_rate_per_second);
    try env.put("KOSMOY_GATEWAY_ISOLATION_TOKEN_RATE_PER_SECOND", "4294967296");
    try std.testing.expectError(error.InvalidEnvironmentVariable, kosmoy.config.load(&env));
    try env.put("KOSMOY_GATEWAY_ISOLATION_TOKEN_RATE_PER_SECOND", "100");
    // Read timeouts convert seconds to nanoseconds in main: a value whose
    // seconds * ns_per_s would overflow u64 is rejected at parse time.
    // maxInt(u64) / ns_per_s == 18446744073 (the largest safe value).
    try env.put("KOSMOY_GATEWAY_READ_IDLE_TIMEOUT_SECONDS", "18446744073");
    try std.testing.expectEqual(@as(u64, 18446744073), (try kosmoy.config.load(&env)).data_plane.read_idle_timeout_seconds);
    try env.put("KOSMOY_GATEWAY_READ_IDLE_TIMEOUT_SECONDS", "18446744074");
    try std.testing.expectError(error.InvalidEnvironmentVariable, kosmoy.config.load(&env));
    try env.put("KOSMOY_GATEWAY_READ_IDLE_TIMEOUT_SECONDS", "18446744073709551615");
    try std.testing.expectError(error.InvalidEnvironmentVariable, kosmoy.config.load(&env));
    try env.put("KOSMOY_GATEWAY_READ_PROGRESS_TIMEOUT_SECONDS", "18446744073709551615");
    try std.testing.expectError(error.InvalidEnvironmentVariable, kosmoy.config.load(&env));
    try env.put("KOSMOY_GATEWAY_READ_PROGRESS_TIMEOUT_SECONDS", "30");
    try env.put("KOSMOY_GATEWAY_READ_IDLE_TIMEOUT_SECONDS", "120");
}

test "server rejects topology outside identifier bounds" {
    const catalog = try emptyTestCatalog();
    defer catalog.destroy();
    var gateway = try TestGatewayFixture.init(catalog);
    defer gateway.deinit();
    try std.testing.expectError(
        error.InvalidShardCount,
        kosmoy.net.Server.initForTesting(std.testing.allocator, .{ .port = 0, .preparation_workers = 1, .shard_count = 0, .limits = .{} }, .{ .preparer = kosmoy.api.router.forwardedChatPreparer(), .authenticator = gateway.authenticator() }),
    );
    try std.testing.expectError(
        error.InvalidShardCount,
        kosmoy.net.Server.initForTesting(std.testing.allocator, .{ .port = 0, .preparation_workers = 1, .shard_count = @as(usize, std.math.maxInt(u16)) + 1, .limits = .{} }, .{ .preparer = kosmoy.api.router.forwardedChatPreparer(), .authenticator = gateway.authenticator() }),
    );
    try std.testing.expectError(
        error.InvalidWorkerCount,
        kosmoy.net.Server.init(std.testing.allocator, .{ .port = 0, .preparation_workers = 0, .shard_count = 1, .limits = .{} }, .{ .preparer = kosmoy.api.router.forwardedChatPreparer(), .authenticator = gateway.authenticator() }),
    );
}

test "provider compiles an anthropic-compatible account" {
    const account = try kosmoy.provider.buildAccount(
        std.testing.allocator,
        "anthropic_test",
        "anthropic_compatible",
        "Anthropic Test",
        "{\"api_key\":\"anthropic-secret\",\"base_url\":\"https://api.deepseek.com/anthropic\"}",
    );
    defer account.deinit();

    try std.testing.expectEqualStrings("https://api.deepseek.com/anthropic/v1/messages", account.chat_url);
    try std.testing.expectEqual(@as(u8, 0), account.chat_url[account.chat_url.len]);
    try std.testing.expectEqualStrings("x-api-key: anthropic-secret", account.auth_header_line);
    try std.testing.expectEqual(@as(u8, 0), account.auth_header_line[account.auth_header_line.len]);
    try std.testing.expectEqualStrings("anthropic-version: 2023-06-01", account.serving.extra_header_line);
    try std.testing.expectEqual(@as(u8, 0), account.serving.extra_header_line[account.serving.extra_header_line.len]);
    try std.testing.expectEqual(@as(kosmoy.provider.WireFormat, .anthropic), account.serving.wire_format);

    // A trailing slash on base_url must not produce a double slash in chat_url.
    const trailing = try kosmoy.provider.buildAccount(
        std.testing.allocator,
        "anthropic_trailing",
        "anthropic_compatible",
        "Anthropic Trailing",
        "{\"api_key\":\"key\",\"base_url\":\"https://api.deepseek.com/anthropic/\"}",
    );
    defer trailing.deinit();
    try std.testing.expectEqualStrings("https://api.deepseek.com/anthropic/v1/messages", trailing.chat_url);

    // The OpenAI-family types keep reporting .openai.
    const openai = try kosmoy.provider.buildAccount(
        std.testing.allocator,
        "openai_test",
        "openai",
        "OpenAI",
        "{\"api_key\":\"key\",\"base_url\":\"https://example.com/v1\"}",
    );
    defer openai.deinit();
    try std.testing.expectEqual(@as(kosmoy.provider.WireFormat, .openai), openai.serving.wire_format);
    try std.testing.expectEqualStrings("", openai.serving.extra_header_line);
    const compatible = try kosmoy.provider.buildAccount(
        std.testing.allocator,
        "compatible_test",
        "openai_compatible",
        "Compatible",
        "{\"api_key\":\"key\",\"base_url\":\"https://example.com/v1\"}",
    );
    defer compatible.deinit();
    try std.testing.expectEqual(@as(kosmoy.provider.WireFormat, .openai), compatible.serving.wire_format);
    const azure = try kosmoy.provider.buildAccount(
        std.testing.allocator,
        "azure_test",
        "azure_openai",
        "Azure",
        "{\"api_key\":\"key\",\"resource_name\":\"example\",\"deployment\":\"chat\",\"api_version\":\"2026-01-01\"}",
    );
    defer azure.deinit();
    try std.testing.expectEqual(@as(kosmoy.provider.WireFormat, .openai), azure.serving.wire_format);

    // Wrong-case and unknown type text are rejected.
    try std.testing.expectError(error.UnsupportedProviderType, kosmoy.provider.parseType("Anthropic_Compatible"));
    try std.testing.expectError(error.UnsupportedProviderType, kosmoy.provider.parseType("anthropic"));

    // Missing, empty, or wrong-type config fields are rejected.
    try std.testing.expectError(error.InvalidProviderConfig, kosmoy.provider.buildAccount(
        std.testing.allocator,
        "a",
        "anthropic_compatible",
        "A",
        "{\"base_url\":\"https://api.deepseek.com/anthropic\"}",
    ));
    try std.testing.expectError(error.InvalidProviderConfig, kosmoy.provider.buildAccount(
        std.testing.allocator,
        "a",
        "anthropic_compatible",
        "A",
        "{\"api_key\":\"\",\"base_url\":\"https://api.deepseek.com/anthropic\"}",
    ));
    try std.testing.expectError(error.InvalidProviderConfig, kosmoy.provider.buildAccount(
        std.testing.allocator,
        "a",
        "anthropic_compatible",
        "A",
        "{\"api_key\":42,\"base_url\":\"https://api.deepseek.com/anthropic\"}",
    ));

    // NUL/CRLF/control keys and malformed base URLs are rejected exactly like
    // the OpenAI-family types.
    const bad_configs = [_][]const u8{
        "{\"api_key\":\"secret\\u0000suffix\",\"base_url\":\"https://api.deepseek.com/anthropic\"}",
        "{\"api_key\":\"secret\\r\\ninjected: yes\",\"base_url\":\"https://api.deepseek.com/anthropic\"}",
        "{\"api_key\":\"secret\",\"base_url\":\"ftp://api.deepseek.com/anthropic\"}",
        "{\"api_key\":\"secret\",\"base_url\":\"https://user@api.deepseek.com/anthropic\"}",
        "{\"api_key\":\"secret\",\"base_url\":\"https://api.deepseek.com/%0d%0ainjected\"}",
    };
    for (bad_configs) |config| {
        try std.testing.expectError(error.InvalidProviderConfig, kosmoy.provider.buildAccount(
            std.testing.allocator,
            "anthropic-malicious",
            "anthropic_compatible",
            "Anthropic Malicious",
            config,
        ));
    }
}

test "provider precomputes Azure chat URL" {
    const account = try kosmoy.provider.buildAccount(
        std.testing.allocator,
        "azure_test",
        "azure_openai",
        "Azure Test",
        "{\"api_key\":\"secret\",\"resource_name\":\"example\",\"deployment\":\"chat\",\"api_version\":\"2026-01-01\"}",
    );
    defer account.deinit();

    try std.testing.expectEqualStrings(
        "https://example.openai.azure.com/openai/deployments/chat/chat/completions?api-version=2026-01-01",
        account.chat_url,
    );
    try std.testing.expectEqual(@as(u8, 0), account.chat_url[account.chat_url.len]);
    try std.testing.expectEqualStrings("api-key: secret", account.auth_header_line);
    try std.testing.expectEqual(@as(u8, 0), account.auth_header_line[account.auth_header_line.len]);
}

test "provider rejects unknown config fields for every provider type" {
    const cases = [_]struct {
        provider_type: []const u8,
        config: []const u8,
    }{
        .{ .provider_type = "openai", .config = "{\"api_key\":\"secret\",\"base_url\":\"https://example.com/v1\",\"unknown\":true}" },
        .{ .provider_type = "openai_compatible", .config = "{\"api_key\":\"secret\",\"base_url\":\"https://example.com/v1\",\"resource_name\":\"extra\"}" },
        .{ .provider_type = "anthropic_compatible", .config = "{\"api_key\":\"secret\",\"base_url\":\"https://example.com\",\"api_version\":\"extra\"}" },
        .{ .provider_type = "azure_openai", .config = "{\"api_key\":\"secret\",\"resource_name\":\"example\",\"deployment\":\"chat\",\"api_version\":\"2026-01-01\",\"base_url\":\"https://example.com\"}" },
    };
    for (cases) |case| {
        try std.testing.expectError(error.InvalidProviderConfig, kosmoy.provider.buildAccount(
            std.testing.allocator,
            "strict-provider",
            case.provider_type,
            "Strict Provider",
            case.config,
        ));
    }
}

test "provider accepts supported absolute HTTP and HTTPS base URLs" {
    const urls = [_][]const u8{
        "https://example.com/v1",
        "https://example.com:8443/openai/v1/",
        "http://127.0.0.1:18080/v1",
    };
    for (urls) |base_url| {
        const config = try std.fmt.allocPrint(std.testing.allocator, "{{\"api_key\":\"test\",\"base_url\":\"{s}\"}}", .{base_url});
        defer std.testing.allocator.free(config);
        const account = try kosmoy.provider.buildAccount(std.testing.allocator, "compatible", "openai_compatible", "Compatible", config);
        defer account.deinit();
        try std.testing.expect(std.mem.startsWith(u8, account.chat_url, base_url));
    }
}

test "provider rejects controls and malformed base URLs before transport setup" {
    const configs = [_][]const u8{
        "{\"api_key\":\"secret\\u0000suffix\",\"base_url\":\"https://example.com/v1\"}",
        "{\"api_key\":\"secret\\r\\ninjected: yes\",\"base_url\":\"https://example.com/v1\"}",
        "{\"api_key\":\"secret\\u001fsuffix\",\"base_url\":\"https://example.com/v1\"}",
        "{\"api_key\":\"secret\\u007fsuffix\",\"base_url\":\"https://example.com/v1\"}",
        "{\"api_key\":\"secret\",\"base_url\":\"https://example.com/\\u0000hidden\"}",
        "{\"api_key\":\"secret\",\"base_url\":\"ftp://example.com/v1\"}",
        "{\"api_key\":\"secret\",\"base_url\":\"https:example.com/v1\"}",
        "{\"api_key\":\"secret\",\"base_url\":\"https:///v1\"}",
        "{\"api_key\":\"secret\",\"base_url\":\"https://user@example.com/v1\"}",
        "{\"api_key\":\"secret\",\"base_url\":\"https://example.com/v1?tenant=other\"}",
        "{\"api_key\":\"secret\",\"base_url\":\"https://example.com/v1#fragment\"}",
        "{\"api_key\":\"secret\",\"base_url\":\"https://example.com/%0d%0ainjected\"}",
        "{\"api_key\":\"secret\",\"base_url\":\"https://example.com/%zz\"}",
    };
    for (configs) |config| {
        try std.testing.expectError(error.InvalidProviderConfig, kosmoy.provider.buildAccount(
            std.testing.allocator,
            "malicious",
            "openai_compatible",
            "Malicious",
            config,
        ));
    }
}

test "provider rejects unsafe Azure URL components" {
    const configs = [_][]const u8{
        "{\"api_key\":\"secret\\nother: value\",\"resource_name\":\"example\",\"deployment\":\"chat\",\"api_version\":\"2026-01-01\"}",
        "{\"api_key\":\"secret\",\"resource_name\":\"-example\",\"deployment\":\"chat\",\"api_version\":\"2026-01-01\"}",
        "{\"api_key\":\"secret\",\"resource_name\":\"example.invalid\",\"deployment\":\"chat\",\"api_version\":\"2026-01-01\"}",
        "{\"api_key\":\"secret\",\"resource_name\":\"example\",\"deployment\":\"../other\",\"api_version\":\"2026-01-01\"}",
        "{\"api_key\":\"secret\",\"resource_name\":\"example\",\"deployment\":\"chat?other=true\",\"api_version\":\"2026-01-01\"}",
        "{\"api_key\":\"secret\",\"resource_name\":\"example\",\"deployment\":\"chat\",\"api_version\":\"2026-01-01&other=true\"}",
        "{\"api_key\":\"secret\",\"resource_name\":\"example\",\"deployment\":\"chat\",\"api_version\":\"2026-01-01%0d%0a\"}",
    };
    for (configs) |config| {
        try std.testing.expectError(error.InvalidProviderConfig, kosmoy.provider.buildAccount(
            std.testing.allocator,
            "azure-malicious",
            "azure_openai",
            "Azure Malicious",
            config,
        ));
    }
}

test "catalog models share one compiled provider after publication" {
    const builder = try kosmoy.catalog.CatalogBuilder.init(std.testing.allocator);
    defer builder.deinit();

    try builder.addProvider(try kosmoy.provider.buildAccount(
        std.testing.allocator,
        "shared",
        "openai_compatible",
        "Shared Provider",
        "{\"api_key\":\"test\",\"base_url\":\"https://example.com/v1\"}",
    ));
    try builder.addModel(.{ .name = "public-a", .remotes = &.{.{ .id = "public-a", .provider_account_id = "shared", .upstream_model = "upstream-a", .position = 0, .api_surface = "openai_chat", .usage_dialect = "openai_chat.v1", .pricing_calculator = "openai_chat.v1" }}, .evaluator = .priority });
    try builder.addModel(.{ .name = "public-b", .remotes = &.{.{ .id = "public-b", .provider_account_id = "shared", .upstream_model = "upstream-b", .position = 0, .api_surface = "openai_chat", .usage_dialect = "openai_chat.v1", .pricing_calculator = "openai_chat.v1" }}, .evaluator = .priority });
    const catalog = try builder.finish();
    defer catalog.destroy();

    const first = catalog.resolveRoute("public-a").?;
    const second = catalog.resolveRoute("public-b").?;
    try std.testing.expectEqual(@as(usize, 1), catalog.providerCount());
    try std.testing.expectEqual(@as(usize, 2), catalog.modelCount());
    try std.testing.expect(first.remotes[0].provider == second.remotes[0].provider);
    try std.testing.expect(!@hasDecl(kosmoy.catalog.Catalog, "addProvider"));
    try std.testing.expect(!@hasDecl(kosmoy.catalog.Catalog, "addModel"));
}

test "catalog builder rejects duplicate providers and models" {
    const builder = try kosmoy.catalog.CatalogBuilder.init(std.testing.allocator);
    defer builder.deinit();

    try builder.addProvider(try kosmoy.provider.buildAccount(
        std.testing.allocator,
        "shared",
        "openai_compatible",
        "Shared Provider",
        "{\"api_key\":\"test\",\"base_url\":\"https://example.com/v1\"}",
    ));
    try std.testing.expectError(error.DuplicateProviderAccount, builder.addProvider(try kosmoy.provider.buildAccount(
        std.testing.allocator,
        "shared",
        "openai_compatible",
        "Duplicate",
        "{\"api_key\":\"test\",\"base_url\":\"https://example.com/v1\"}",
    )));

    try builder.addModel(.{ .name = "public", .remotes = &.{.{ .id = "public", .provider_account_id = "shared", .upstream_model = "upstream", .position = 0, .api_surface = "openai_chat", .usage_dialect = "openai_chat.v1", .pricing_calculator = "openai_chat.v1" }}, .evaluator = .priority });
    try std.testing.expectError(error.DuplicateModel, builder.addModel(.{
        .name = "public",
        .remotes = &.{.{ .id = "public", .provider_account_id = "shared", .upstream_model = "other", .position = 0, .api_surface = "openai_chat", .usage_dialect = "openai_chat.v1", .pricing_calculator = "openai_chat.v1" }},
        .evaluator = .priority,
    }));

    var long_model: [kosmoy.catalog.max_model_name_bytes + 1]u8 = @splat('x');
    try std.testing.expectError(error.ModelNameTooLong, builder.addModel(.{
        .name = &long_model,
        .remotes = &.{.{ .id = "bounded", .provider_account_id = "shared", .upstream_model = "upstream", .position = 0, .api_surface = "openai_chat", .usage_dialect = "openai_chat.v1", .pricing_calculator = "openai_chat.v1" }},
        .evaluator = .priority,
    }));
    try std.testing.expectError(error.ModelNameTooLong, builder.addModel(.{
        .name = "bounded",
        .remotes = &.{.{ .id = "bounded", .provider_account_id = "shared", .upstream_model = &long_model, .position = 0, .api_surface = "openai_chat", .usage_dialect = "openai_chat.v1", .pricing_calculator = "openai_chat.v1" }},
        .evaluator = .priority,
    }));
    const invalid_utf8 = [_]u8{0xff};
    try std.testing.expectError(error.InvalidModelNameEncoding, builder.addModel(.{
        .name = "valid",
        .remotes = &.{.{ .id = "bounded", .provider_account_id = "shared", .upstream_model = &invalid_utf8, .position = 0, .api_surface = "openai_chat", .usage_dialect = "openai_chat.v1", .pricing_calculator = "openai_chat.v1" }},
        .evaluator = .priority,
    }));
}

const MockUpstream = struct {
    thread: std.Thread,
    port: u16,
    saw_chat_path: *std.atomic.Value(bool),
    saw_auth: *std.atomic.Value(bool),
    saw_alias_rewrite: *std.atomic.Value(bool),
    request_count: *std.atomic.Value(usize),
    connection_count: *std.atomic.Value(usize),

    fn start(expected_requests: usize) !MockUpstream {
        return startStatus(expected_requests, 200);
    }

    fn startStatus(expected_requests: usize, status_code: u16) !MockUpstream {
        const fd = try listenLocalhost();
        errdefer _ = linux.close(fd);

        const port = try socketPort(fd);
        const saw_chat_path = try std.testing.allocator.create(std.atomic.Value(bool));
        errdefer std.testing.allocator.destroy(saw_chat_path);
        saw_chat_path.* = .init(false);
        const saw_auth = try std.testing.allocator.create(std.atomic.Value(bool));
        errdefer std.testing.allocator.destroy(saw_auth);
        saw_auth.* = .init(false);
        const saw_alias_rewrite = try std.testing.allocator.create(std.atomic.Value(bool));
        errdefer std.testing.allocator.destroy(saw_alias_rewrite);
        saw_alias_rewrite.* = .init(false);
        const request_count = try std.testing.allocator.create(std.atomic.Value(usize));
        errdefer std.testing.allocator.destroy(request_count);
        request_count.* = .init(0);
        const connection_count = try std.testing.allocator.create(std.atomic.Value(usize));
        errdefer std.testing.allocator.destroy(connection_count);
        connection_count.* = .init(0);

        return .{
            .thread = try std.Thread.spawn(.{}, serveRequests, .{ fd, expected_requests, status_code, saw_chat_path, saw_auth, saw_alias_rewrite, request_count, connection_count }),
            .port = port,
            .saw_chat_path = saw_chat_path,
            .saw_auth = saw_auth,
            .saw_alias_rewrite = saw_alias_rewrite,
            .request_count = request_count,
            .connection_count = connection_count,
        };
    }

    fn join(self: *MockUpstream) void {
        self.thread.join();
        std.testing.allocator.destroy(self.saw_chat_path);
        std.testing.allocator.destroy(self.saw_auth);
        std.testing.allocator.destroy(self.saw_alias_rewrite);
        std.testing.allocator.destroy(self.request_count);
        std.testing.allocator.destroy(self.connection_count);
    }
};

const AnthropicMockUpstream = struct {
    thread: std.Thread,
    port: u16,
    saw_messages_path: *std.atomic.Value(bool),
    saw_x_api_key: *std.atomic.Value(bool),
    saw_anthropic_version: *std.atomic.Value(bool),
    saw_authorization: *std.atomic.Value(bool),

    fn start(status_code: u16) !AnthropicMockUpstream {
        const fd = try listenLocalhost();
        errdefer _ = linux.close(fd);

        const port = try socketPort(fd);
        const saw_messages_path = try std.testing.allocator.create(std.atomic.Value(bool));
        errdefer std.testing.allocator.destroy(saw_messages_path);
        saw_messages_path.* = .init(false);
        const saw_x_api_key = try std.testing.allocator.create(std.atomic.Value(bool));
        errdefer std.testing.allocator.destroy(saw_x_api_key);
        saw_x_api_key.* = .init(false);
        const saw_anthropic_version = try std.testing.allocator.create(std.atomic.Value(bool));
        errdefer std.testing.allocator.destroy(saw_anthropic_version);
        saw_anthropic_version.* = .init(false);
        const saw_authorization = try std.testing.allocator.create(std.atomic.Value(bool));
        errdefer std.testing.allocator.destroy(saw_authorization);
        saw_authorization.* = .init(false);

        return .{
            .thread = try std.Thread.spawn(.{}, serve, .{ fd, status_code, saw_messages_path, saw_x_api_key, saw_anthropic_version, saw_authorization }),
            .port = port,
            .saw_messages_path = saw_messages_path,
            .saw_x_api_key = saw_x_api_key,
            .saw_anthropic_version = saw_anthropic_version,
            .saw_authorization = saw_authorization,
        };
    }

    fn join(self: *AnthropicMockUpstream) void {
        self.thread.join();
        std.testing.allocator.destroy(self.saw_messages_path);
        std.testing.allocator.destroy(self.saw_x_api_key);
        std.testing.allocator.destroy(self.saw_anthropic_version);
        std.testing.allocator.destroy(self.saw_authorization);
    }

    fn serve(fd: i32, status_code: u16, saw_messages_path: *std.atomic.Value(bool), saw_x_api_key: *std.atomic.Value(bool), saw_anthropic_version: *std.atomic.Value(bool), saw_authorization: *std.atomic.Value(bool)) void {
        defer _ = linux.close(fd);
        const client_fd = acceptTestClient(fd) orelse return;
        defer _ = linux.close(client_fd);
        var request_buf: [64 * 1024]u8 = undefined;
        const request = readHttpRequest(client_fd, &request_buf) catch return;
        // Header names are case-insensitive: a forwarded client header would
        // keep the client's spelling.
        var lower_buf: [64 * 1024]u8 = undefined;
        const lower = std.ascii.lowerString(&lower_buf, request);
        saw_messages_path.store(std.mem.indexOf(u8, request, "POST /anthropic/v1/messages HTTP/1.1") != null, .release);
        // Exactly one x-api-key, and it is the provider's own key.
        saw_x_api_key.store(std.mem.count(u8, lower, "\r\nx-api-key:") == 1 and std.mem.indexOf(u8, request, "\r\nx-api-key: anthropic-forward-key\r\n") != null, .release);
        saw_anthropic_version.store(std.mem.indexOf(u8, request, "anthropic-version: 2023-06-01") != null, .release);
        saw_authorization.store(std.mem.indexOf(u8, lower, "\r\nauthorization:") != null, .release);

        const body = if (status_code == 200)
            "{\"id\":\"msg_upstream\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude-3-5-sonnet\",\"content\":[{\"type\":\"text\",\"text\":\"hi\"}],\"stop_reason\":\"end_turn\",\"stop_sequence\":null,\"usage\":{\"input_tokens\":10,\"output_tokens\":5}}"
        else
            "{\"type\":\"error\",\"error\":{\"type\":\"rate_limit_error\",\"message\":\"rate limited\"}}";
        var response_buf: [512]u8 = undefined;
        const status: std.http.Status = @enumFromInt(status_code);
        const response = std.fmt.bufPrint(&response_buf, "HTTP/1.1 {} {s}\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{s}", .{ status_code, status.phrase() orelse "", body.len, body }) catch return;
        writeAll(client_fd, response) catch return;
    }
};

const McpMockUpstream = struct {
    thread: std.Thread,
    port: u16,
    saw_mcp_path: *std.atomic.Value(bool),
    saw_auth: *std.atomic.Value(bool),
    saw_client_session: *std.atomic.Value(bool),
    saw_accept_sse: *std.atomic.Value(bool),
    saw_method_get: *std.atomic.Value(bool),
    saw_method_delete: *std.atomic.Value(bool),
    request_count: *std.atomic.Value(usize),

    fn start(expected_requests: usize) !McpMockUpstream {
        const fd = try listenLocalhost();
        errdefer _ = linux.close(fd);
        const port = try socketPort(fd);
        const saw_mcp_path = try std.testing.allocator.create(std.atomic.Value(bool));
        errdefer std.testing.allocator.destroy(saw_mcp_path);
        saw_mcp_path.* = .init(false);
        const saw_auth = try std.testing.allocator.create(std.atomic.Value(bool));
        errdefer std.testing.allocator.destroy(saw_auth);
        saw_auth.* = .init(false);
        const saw_client_session = try std.testing.allocator.create(std.atomic.Value(bool));
        errdefer std.testing.allocator.destroy(saw_client_session);
        saw_client_session.* = .init(false);
        const saw_accept_sse = try std.testing.allocator.create(std.atomic.Value(bool));
        errdefer std.testing.allocator.destroy(saw_accept_sse);
        saw_accept_sse.* = .init(false);
        const saw_method_get = try std.testing.allocator.create(std.atomic.Value(bool));
        errdefer std.testing.allocator.destroy(saw_method_get);
        saw_method_get.* = .init(false);
        const saw_method_delete = try std.testing.allocator.create(std.atomic.Value(bool));
        errdefer std.testing.allocator.destroy(saw_method_delete);
        saw_method_delete.* = .init(false);
        const request_count = try std.testing.allocator.create(std.atomic.Value(usize));
        errdefer std.testing.allocator.destroy(request_count);
        request_count.* = .init(0);

        return .{
            .thread = try std.Thread.spawn(.{}, serve, .{ fd, expected_requests, saw_mcp_path, saw_auth, saw_client_session, saw_accept_sse, saw_method_get, saw_method_delete, request_count }),
            .port = port,
            .saw_mcp_path = saw_mcp_path,
            .saw_auth = saw_auth,
            .saw_client_session = saw_client_session,
            .saw_accept_sse = saw_accept_sse,
            .saw_method_get = saw_method_get,
            .saw_method_delete = saw_method_delete,
            .request_count = request_count,
        };
    }

    fn join(self: *McpMockUpstream) void {
        self.thread.join();
        std.testing.allocator.destroy(self.saw_mcp_path);
        std.testing.allocator.destroy(self.saw_auth);
        std.testing.allocator.destroy(self.saw_client_session);
        std.testing.allocator.destroy(self.saw_accept_sse);
        std.testing.allocator.destroy(self.saw_method_get);
        std.testing.allocator.destroy(self.saw_method_delete);
        std.testing.allocator.destroy(self.request_count);
    }

    fn serve(
        fd: i32,
        expected_requests: usize,
        saw_mcp_path: *std.atomic.Value(bool),
        saw_auth: *std.atomic.Value(bool),
        saw_client_session: *std.atomic.Value(bool),
        saw_accept_sse: *std.atomic.Value(bool),
        saw_method_get: *std.atomic.Value(bool),
        saw_method_delete: *std.atomic.Value(bool),
        request_count: *std.atomic.Value(usize),
    ) void {
        defer _ = linux.close(fd);
        for (0..expected_requests) |_| {
            const client_fd = acceptTestClient(fd) orelse return;
            var request_buf: [64 * 1024]u8 = undefined;
            const request = readHttpRequest(client_fd, &request_buf) catch {
                _ = linux.close(client_fd);
                return;
            };
            const is_get = std.mem.indexOf(u8, request, "GET /mcp HTTP/1.1") != null;
            const is_delete = std.mem.indexOf(u8, request, "DELETE /mcp HTTP/1.1") != null;
            saw_mcp_path.store(std.mem.indexOf(u8, request, " /mcp HTTP/1.1") != null, .release);
            saw_auth.store(std.mem.indexOf(u8, request, "authorization: Bearer mcp-forward-key") != null, .release);
            saw_client_session.store(std.mem.indexOf(u8, request, "mcp-session-id: client-session-1") != null, .release);
            saw_accept_sse.store(std.mem.indexOf(u8, request, "text/event-stream") != null, .release);
            saw_method_get.store(is_get, .release);
            saw_method_delete.store(is_delete, .release);
            _ = request_count.fetchAdd(1, .release);

            if (is_delete) {
                writeAll(client_fd, "HTTP/1.1 204 No Content\r\nmcp-session-id: mock-session-1\r\nconnection: close\r\n\r\n") catch {
                    _ = linux.close(client_fd);
                    return;
                };
                _ = linux.close(client_fd);
                continue;
            }
            if (std.mem.indexOf(u8, request, "text/event-stream") != null) {
                writeAll(client_fd, "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\nmcp-session-id: mock-session-1\r\nconnection: close\r\n\r\n") catch {
                    _ = linux.close(client_fd);
                    return;
                };
                writeHttpChunk(client_fd, "event: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"ok\":true}}\n\n") catch {
                    _ = linux.close(client_fd);
                    return;
                };
                writeHttpChunk(client_fd, "event: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"done\":true}}\n\n") catch {
                    _ = linux.close(client_fd);
                    return;
                };
                writeAll(client_fd, "0\r\n\r\n") catch {
                    _ = linux.close(client_fd);
                    return;
                };
                _ = linux.close(client_fd);
                continue;
            }
            // Buffered: echo the exact request body back (byte identity check).
            const sep = std.mem.indexOf(u8, request, "\r\n\r\n") orelse {
                _ = linux.close(client_fd);
                return;
            };
            const body = request[sep + 4 ..];
            var response_buf: [128 * 1024]u8 = undefined;
            const response = std.fmt.bufPrint(&response_buf, "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\nmcp-session-id: mock-session-1\r\nconnection: close\r\n\r\n{s}", .{ body.len, body }) catch {
                _ = linux.close(client_fd);
                return;
            };
            writeAll(client_fd, response) catch {
                _ = linux.close(client_fd);
                return;
            };
            _ = linux.close(client_fd);
        }
    }
};

// One-shot fake upstream that records the exact request bytes it received and
// answers with a canned response, so tests can assert which headers crossed.
const CaptureUpstream = struct {
    thread: std.Thread,
    port: u16,
    captured: *Captured,
    joined: bool = false,

    const Captured = struct {
        buffer: [64 * 1024]u8 = undefined,
        len: usize = 0,
    };

    fn start(response: []const u8) !CaptureUpstream {
        const fd = try listenLocalhost();
        errdefer _ = linux.close(fd);
        const port = try socketPort(fd);
        const captured = try std.testing.allocator.create(Captured);
        errdefer std.testing.allocator.destroy(captured);
        captured.len = 0;
        return .{
            .thread = try std.Thread.spawn(.{}, serve, .{ fd, response, captured }),
            .port = port,
            .captured = captured,
        };
    }

    fn join(self: *CaptureUpstream) void {
        if (self.joined) return;
        self.thread.join();
        self.joined = true;
    }

    fn deinit(self: *CaptureUpstream) void {
        self.join();
        std.testing.allocator.destroy(self.captured);
    }

    // Valid after `join`.
    fn request(self: *const CaptureUpstream) []const u8 {
        return self.captured.buffer[0..self.captured.len];
    }

    fn serve(fd: i32, response: []const u8, captured: *Captured) void {
        defer _ = linux.close(fd);
        const client_fd = acceptTestClient(fd) orelse return;
        defer _ = linux.close(client_fd);
        const received = readHttpRequest(client_fd, &captured.buffer) catch return;
        captured.len = received.len;
        writeAll(client_fd, response) catch return;
    }
};

const UsageUpstream = struct {
    thread: std.Thread,
    port: u16,

    fn start() !UsageUpstream {
        const fd = try listenLocalhost();
        errdefer _ = linux.close(fd);
        return .{
            .thread = try std.Thread.spawn(.{}, serve, .{fd}),
            .port = try socketPort(fd),
        };
    }

    fn join(self: *UsageUpstream) void {
        self.thread.join();
    }

    fn serve(fd: i32) void {
        defer _ = linux.close(fd);
        const client_fd = acceptTestClient(fd) orelse return;
        defer _ = linux.close(client_fd);
        var request_buf: [64 * 1024]u8 = undefined;
        _ = readHttpRequest(client_fd, &request_buf) catch return;
        const body = "{\"id\":\"chatcmpl-metrics\",\"object\":\"chat.completion\",\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":3,\"total_tokens\":8,\"prompt_tokens_details\":{\"cached_tokens\":2}}}";
        var response_buf: [512]u8 = undefined;
        const response = std.fmt.bufPrint(&response_buf, "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{s}", .{ body.len, body }) catch return;
        writeAll(client_fd, response) catch return;
    }
};

const AnthropicStreamingUpstream = struct {
    thread: std.Thread,
    port: u16,

    fn start() !AnthropicStreamingUpstream {
        const fd = try listenLocalhost();
        errdefer _ = linux.close(fd);
        return .{
            .thread = try std.Thread.spawn(.{}, serve, .{fd}),
            .port = try socketPort(fd),
        };
    }

    fn join(self: *AnthropicStreamingUpstream) void {
        self.thread.join();
    }

    fn serve(fd: i32) void {
        defer _ = linux.close(fd);
        const client_fd = acceptTestClient(fd) orelse return;
        defer _ = linux.close(client_fd);
        var request_buf: [64 * 1024]u8 = undefined;
        _ = readHttpRequest(client_fd, &request_buf) catch return;

        writeAll(client_fd, "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\nconnection: close\r\n\r\n") catch return;
        // Real providers coalesce several SSE events into one HTTP chunk
        // (observed from api.deepseek.com), so input_tokens on message_start
        // and output_tokens on message_delta arrive in the SAME chunked frame.
        // This mirrors production chunking, not one-event-per-chunk.
        writeHttpChunk(
            client_fd,
            "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude-x\",\"content\":[],\"stop_reason\":null,\"stop_sequence\":null,\"usage\":{\"input_tokens\":7,\"output_tokens\":0}}}\n\n" ++
                "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
                "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"hi\"}}\n\n" ++
                "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
                "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\",\"stop_sequence\":null},\"usage\":{\"output_tokens\":3}}\n\n" ++
                "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n",
        ) catch return;
        writeAll(client_fd, "0\r\n\r\n") catch return;
    }
};

const StreamingUsageUpstream = struct {
    thread: std.Thread,
    port: u16,

    fn start() !StreamingUsageUpstream {
        const fd = try listenLocalhost();
        errdefer _ = linux.close(fd);
        return .{
            .thread = try std.Thread.spawn(.{}, serve, .{fd}),
            .port = try socketPort(fd),
        };
    }

    fn join(self: *StreamingUsageUpstream) void {
        self.thread.join();
    }

    fn serve(fd: i32) void {
        defer _ = linux.close(fd);
        const client_fd = acceptTestClient(fd) orelse return;
        defer _ = linux.close(client_fd);
        var request_buf: [64 * 1024]u8 = undefined;
        _ = readHttpRequest(client_fd, &request_buf) catch return;

        writeAll(client_fd, "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\nconnection: close\r\n\r\n") catch return;
        writeHttpChunk(client_fd, "data: {\"choices\":[{\"delta\":{\"content\":\"a\"}}]}\n\n") catch return;
        writeHttpChunk(client_fd, "data: {\"choices\":[{\"delta\":{\"content\":\"b\"}}]}\n\n") catch return;
        writeHttpChunk(client_fd, "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":7,\"completion_tokens\":3,\"total_tokens\":10}}\n\n") catch return;
        writeHttpChunk(client_fd, "data: [DONE]\n\n") catch return;
        writeAll(client_fd, "0\r\n\r\n") catch return;
    }
};

// Upstream that answers each request after a fixed delay, so concurrent
// requests overlap while every request eventually succeeds. Serves
// `expected` connections sequentially.
const DelayedUpstream = struct {
    thread: std.Thread,
    port: u16,

    fn start(expected: usize) !DelayedUpstream {
        const fd = try listenLocalhost();
        errdefer _ = linux.close(fd);
        const port = try socketPort(fd);
        return .{
            .thread = try std.Thread.spawn(.{}, serve, .{ fd, expected }),
            .port = port,
        };
    }

    fn join(self: *DelayedUpstream) void {
        self.thread.join();
    }

    fn serve(fd: i32, expected: usize) void {
        defer _ = linux.close(fd);
        for (0..expected) |_| {
            const client_fd = acceptTestClient(fd) orelse return;
            defer _ = linux.close(client_fd);
            var request_buf: [64 * 1024]u8 = undefined;
            _ = readHttpRequest(client_fd, &request_buf) catch return;
            var delay = linux.timespec{ .sec = 0, .nsec = 250 * std.time.ns_per_ms };
            while (linux.errno(linux.nanosleep(&delay, &delay)) == .INTR) {}
            const body = "{\"id\":\"chatcmpl-delayed\",\"object\":\"chat.completion\",\"model\":\"iso-model\",\"choices\":[{\"index\":0,\"message\":{\"role\":\"assistant\",\"content\":\"hi\"},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":1,\"total_tokens\":2}}";
            var response_buf: [512]u8 = undefined;
            const response = std.fmt.bufPrint(&response_buf, "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{s}", .{ body.len, body }) catch return;
            writeAll(client_fd, response) catch return;
        }
    }
};

const HeldUpstream = struct {
    thread: std.Thread,
    port: u16,
    release_fd: i32,
    received: *std.atomic.Value(bool),

    fn start() !HeldUpstream {
        const fd = try listenLocalhost();
        errdefer _ = linux.close(fd);
        const release_fd_raw = linux.eventfd(0, linux.EFD.CLOEXEC);
        if (linux.errno(release_fd_raw) != .SUCCESS) return error.EventFdFailed;
        const release_fd: i32 = @intCast(release_fd_raw);
        errdefer _ = linux.close(release_fd);
        const received = try std.testing.allocator.create(std.atomic.Value(bool));
        errdefer std.testing.allocator.destroy(received);
        received.* = .init(false);
        const port = try socketPort(fd);
        return .{
            .thread = try std.Thread.spawn(.{}, serve, .{ fd, release_fd, received }),
            .port = port,
            .release_fd = release_fd,
            .received = received,
        };
    }

    fn join(self: *HeldUpstream) void {
        wakeTestFd(self.release_fd);
        self.thread.join();
        _ = linux.close(self.release_fd);
        std.testing.allocator.destroy(self.received);
    }

    fn serve(fd: i32, release_fd: i32, received: *std.atomic.Value(bool)) void {
        defer _ = linux.close(fd);
        const client_fd = acceptTestClient(fd) orelse return;
        defer _ = linux.close(client_fd);
        var request_buf: [64 * 1024]u8 = undefined;
        _ = readHttpRequest(client_fd, &request_buf) catch return;
        received.store(true, .release);

        // The provider must outlive the cancellation assertion. A fixed delay
        // would let natural completion race the downstream disconnect.
        var poll_fd = [_]linux.pollfd{.{ .fd = release_fd, .events = linux.POLL.IN, .revents = 0 }};
        while (true) {
            const rc = linux.poll(&poll_fd, 1, -1);
            if (linux.errno(rc) == .INTR) continue;
            return;
        }
    }
};

// Upstream serving one non-streaming and one streaming request that stays
// silent for `silence_ms`: before the non-streaming head, and after the
// streaming head and first record. Both connections are accepted before the
// silence so the two waits overlap.
const SilentUpstream = struct {
    thread: std.Thread,
    port: u16,

    const buffered_body = "{\"id\":\"chatcmpl-silent\",\"object\":\"chat.completion\"}";

    fn start(silence_ms: u64) !SilentUpstream {
        const fd = try listenLocalhost();
        errdefer _ = linux.close(fd);
        const port = try socketPort(fd);
        return .{
            .thread = try std.Thread.spawn(.{}, serve, .{ fd, silence_ms }),
            .port = port,
        };
    }

    fn join(self: *SilentUpstream) void {
        self.thread.join();
    }

    fn serve(fd: i32, silence_ms: u64) void {
        defer _ = linux.close(fd);
        var client_fds = [_]i32{ -1, -1 };
        defer for (client_fds) |client_fd| {
            if (client_fd >= 0) _ = linux.close(client_fd);
        };
        var streaming = [_]bool{ false, false };
        for (&client_fds, &streaming) |*client_fd, *is_stream| {
            client_fd.* = acceptTestClient(fd) orelse return;
            var request_buf: [64 * 1024]u8 = undefined;
            const request = readHttpRequest(client_fd.*, &request_buf) catch return;
            is_stream.* = std.mem.indexOf(u8, request, "\"stream\":true") != null;
            if (is_stream.*) {
                writeAll(client_fd.*, "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\nconnection: close\r\n\r\n") catch return;
                writeHttpChunk(client_fd.*, "data: before-gap\n\n") catch return;
            }
        }
        var delay = linux.timespec{ .sec = @intCast(silence_ms / std.time.ms_per_s), .nsec = @intCast((silence_ms % std.time.ms_per_s) * std.time.ns_per_ms) };
        while (linux.errno(linux.nanosleep(&delay, &delay)) == .INTR) {}
        for (client_fds, streaming) |client_fd, is_stream| {
            if (is_stream) {
                writeHttpChunk(client_fd, "data: after-gap\n\n") catch return;
                writeAll(client_fd, "0\r\n\r\n") catch return;
            } else {
                var response_buf: [256]u8 = undefined;
                const response = std.fmt.bufPrint(&response_buf, "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{s}", .{ buffered_body.len, buffered_body }) catch return;
                writeAll(client_fd, response) catch return;
            }
        }
    }
};

// Upstream serving one connection with raw response bytes: `parts[0]` right
// after the request, each later part after `gap_ms`. A write the gateway no
// longer reads ends the script.
const ScriptedUpstream = struct {
    thread: std.Thread,
    port: u16,

    fn start(parts: []const []const u8, gap_ms: u64) !ScriptedUpstream {
        const fd = try listenLocalhost();
        errdefer _ = linux.close(fd);
        const port = try socketPort(fd);
        return .{
            .thread = try std.Thread.spawn(.{}, serve, .{ fd, parts, gap_ms }),
            .port = port,
        };
    }

    fn join(self: *ScriptedUpstream) void {
        self.thread.join();
    }

    fn serve(fd: i32, parts: []const []const u8, gap_ms: u64) void {
        defer _ = linux.close(fd);
        const client_fd = acceptTestClient(fd) orelse return;
        defer _ = linux.close(client_fd);
        var request_buf: [64 * 1024]u8 = undefined;
        _ = readHttpRequest(client_fd, &request_buf) catch return;
        for (parts, 0..) |part, index| {
            if (index > 0) {
                var delay = linux.timespec{ .sec = @intCast(gap_ms / std.time.ms_per_s), .nsec = @intCast((gap_ms % std.time.ms_per_s) * std.time.ns_per_ms) };
                while (linux.errno(linux.nanosleep(&delay, &delay)) == .INTR) {}
            }
            writeAll(client_fd, part) catch return;
        }
    }
};

const ShardHarness = struct {
    gateway: TestGatewayFixture = undefined,
    pool: kosmoy.net.Server.PreparationPool = undefined,
    shard: kosmoy.net.GatewayShard = undefined,
    thread: std.Thread = undefined,
    port: u16 = 0,
    gateway_initialized: bool = false,
    pool_initialized: bool = false,
    shard_initialized: bool = false,
    pool_started: bool = false,
    thread_started: bool = false,
    shard_failed: std.atomic.Value(bool) = .init(false),
    // The harness keeps the client ceiling small so the startup container
    // preallocation stays light; admission itself is not under test.
    limits: kosmoy.net.GatewayShard.Limits = .{ .max_clients_per_shard = 1024 },
    // Optional telemetry engine; when set, the shard and worker record
    // per-request metrics into it.
    metrics_engine: ?*kosmoy.telemetry.MetricsEngine = null,
    owned_metrics_engine: ?kosmoy.telemetry.MetricsEngine = null,

    fn start(self: *ShardHarness, catalog: *const kosmoy.catalog.Catalog) !void {
        self.gateway = try TestGatewayFixture.init(catalog);
        self.gateway_initialized = true;
        errdefer self.stop();

        self.pool = try kosmoy.net.Server.PreparationPool.init(std.testing.allocator, .{ .preparation_worker_count = 1, .shard_count = 1 }, kosmoy.api.router.forwardedChatPreparer());
        self.pool_initialized = true;

        self.shard = kosmoy.net.GatewayShard.init(0, &self.pool, self.gateway.authenticator(), self.limits);
        self.shard.allocator = std.testing.allocator;
        try self.shard.initCompletionLanes(std.testing.allocator, 1);
        try self.shard.prepared_inbox.init(std.testing.allocator, 1);
        if (self.metrics_engine == null) {
            self.owned_metrics_engine = try kosmoy.telemetry.MetricsEngine.init(std.testing.allocator, 1, 1);
            try self.owned_metrics_engine.?.start();
            self.metrics_engine = &self.owned_metrics_engine.?;
        }
        const engine = self.metrics_engine.?;
        self.shard.metrics_engine = engine;
        self.shard.metrics_lane = engine.laneForShard(0);
        try self.shard.setup(std.testing.allocator, .{
            .addr = .{
                .family = linux.AF.INET,
                .port = 0,
                .addr = 0,
                .zero = [_]u8{0} ** 8,
            },
            .len = @sizeOf(linux.sockaddr.in),
        });
        self.shard_initialized = true;
        self.port = try socketPort(self.shard.listen_fd);
        try self.shard.makeTransport(std.testing.allocator);
        self.pool.shards[0] = .{
            .event_fd = self.shard.event_fd,
            .completions = &self.shard.completions,
            .prepared_inbox = &self.shard.prepared_inbox,
        };
        self.pool.instrument.enabled = true;
        try self.pool.start();
        self.pool_started = true;
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        self.thread_started = true;
    }

    fn stop(self: *ShardHarness) void {
        if (self.thread_started) {
            self.shard.stop();
            self.thread.join();
            self.thread_started = false;
        }
        // Workers hold completion-queue pointers, so they are joined before the
        // shard releases its queue and connection table.
        if (self.pool_started) {
            self.pool.stopAndJoin();
            self.pool_started = false;
        }
        if (self.shard_initialized) {
            self.shard.deinit(std.testing.allocator);
            self.shard_initialized = false;
        }
        if (self.pool_initialized) {
            self.pool.deinit();
            self.pool_initialized = false;
        }
        if (self.owned_metrics_engine) |*engine| {
            engine.deinit();
            self.owned_metrics_engine = null;
            self.metrics_engine = null;
        }
        if (self.gateway_initialized) {
            self.gateway.deinit();
            self.gateway_initialized = false;
        }
        std.debug.assert(!self.shard_failed.load(.acquire));
    }

    fn issueToken(self: *ShardHarness) ![]u8 {
        return self.gateway.issueToken();
    }

    fn run(self: *ShardHarness) void {
        self.shard.run(std.testing.allocator) catch self.shard_failed.store(true, .release);
    }
};

const StreamingUpstream = struct {
    thread: std.Thread,
    port: u16,

    fn start() !StreamingUpstream {
        const fd = try listenLocalhost();
        errdefer _ = linux.close(fd);
        return .{
            .thread = try std.Thread.spawn(.{}, serve, .{fd}),
            .port = try socketPort(fd),
        };
    }

    fn join(self: *StreamingUpstream) void {
        self.thread.join();
    }

    fn serve(fd: i32) void {
        defer _ = linux.close(fd);
        const client_fd = acceptTestClient(fd) orelse return;
        defer _ = linux.close(client_fd);
        var request_buf: [64 * 1024]u8 = undefined;
        _ = readHttpRequest(client_fd, &request_buf) catch return;

        writeAll(client_fd, "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\nconnection: close\r\n\r\n") catch return;
        writeHttpChunk(client_fd, "data: one\n\n") catch return;
        writeHttpChunk(client_fd, "data: two\n\n") catch return;
        writeHttpChunk(client_fd, "data: three\n\n") catch return;
        writeHttpChunk(client_fd, "data: four\n\n") catch return;
        var delay = linux.timespec{ .sec = 0, .nsec = 400 * std.time.ns_per_ms };
        while (linux.errno(linux.nanosleep(&delay, &delay)) == .INTR) {}
        writeHttpChunk(client_fd, "data: five\n\n") catch return;
        writeHttpChunk(client_fd, "data: six\n\n") catch return;
        writeAll(client_fd, "0\r\n\r\n") catch return;
    }
};

const ConcurrentUpstream = struct {
    thread: std.Thread,
    port: u16,
    overlapped: *std.atomic.Value(bool),

    fn start() !ConcurrentUpstream {
        const fd = try listenLocalhost();
        errdefer _ = linux.close(fd);
        const overlapped = try std.testing.allocator.create(std.atomic.Value(bool));
        errdefer std.testing.allocator.destroy(overlapped);
        overlapped.* = .init(false);
        return .{
            .thread = try std.Thread.spawn(.{}, serve, .{ fd, overlapped }),
            .port = try socketPort(fd),
            .overlapped = overlapped,
        };
    }

    fn join(self: *ConcurrentUpstream) void {
        self.thread.join();
        std.testing.allocator.destroy(self.overlapped);
    }

    fn serve(fd: i32, overlapped: *std.atomic.Value(bool)) void {
        defer _ = linux.close(fd);
        const first = acceptTestClient(fd) orelse return;
        defer _ = linux.close(first);
        var first_buffer: [4096]u8 = undefined;
        _ = readHttpRequest(first, &first_buffer) catch return;

        var listener = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
        const poll_result = linux.poll(&listener, 1, 1500);
        if (linux.errno(poll_result) != .SUCCESS or poll_result == 0) {
            writeMockResponse(first, "close") catch return;
            const second = acceptTestClient(fd) orelse return;
            defer _ = linux.close(second);
            var second_buffer: [4096]u8 = undefined;
            _ = readHttpRequest(second, &second_buffer) catch return;
            writeMockResponse(second, "close") catch return;
            return;
        }

        const second = acceptTestClient(fd) orelse return;
        defer _ = linux.close(second);
        var second_buffer: [4096]u8 = undefined;
        _ = readHttpRequest(second, &second_buffer) catch return;
        overlapped.store(true, .release);
        var delay = linux.timespec{ .sec = 0, .nsec = 250 * std.time.ns_per_ms };
        while (linux.errno(linux.nanosleep(&delay, &delay)) == .INTR) {}
        writeMockResponse(first, "close") catch return;
        writeMockResponse(second, "close") catch return;
    }
};

fn writeMockResponse(fd: i32, connection: []const u8) !void {
    const body = "{\"id\":\"chatcmpl-delayed\"}";
    var buffer: [256]u8 = undefined;
    const response = try std.fmt.bufPrint(&buffer, "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: {s}\r\n\r\n{s}", .{ body.len, connection, body });
    try writeAll(fd, response);
}

fn writeHttpChunk(fd: i32, data: []const u8) !void {
    var prefix: [32]u8 = undefined;
    const header = try std.fmt.bufPrint(&prefix, "{x}\r\n", .{data.len});
    try writeAll(fd, header);
    try writeAll(fd, data);
    try writeAll(fd, "\r\n");
}

fn waitEventFd(event_fd: i32, timeout_ms: i32) !void {
    var poll_fd = [_]linux.pollfd{.{ .fd = event_fd, .events = linux.POLL.IN, .revents = 0 }};
    const poll_result = linux.poll(&poll_fd, 1, timeout_ms);
    if (linux.errno(poll_result) != .SUCCESS or poll_result == 0) return error.CompletionTimeout;
    var value: u64 = 0;
    _ = linux.read(event_fd, @ptrCast(&value), @sizeOf(u64));
}

fn eventFdReady(event_fd: i32, timeout_ms: i32) bool {
    var poll_fd = [_]linux.pollfd{.{ .fd = event_fd, .events = linux.POLL.IN, .revents = 0 }};
    const poll_result = linux.poll(&poll_fd, 1, timeout_ms);
    return linux.errno(poll_result) == .SUCCESS and poll_result > 0;
}

fn drainTestEventFd(event_fd: i32) void {
    var value: u64 = 0;
    while (linux.errno(linux.read(event_fd, @ptrCast(&value), @sizeOf(u64))) == .SUCCESS) {}
}

fn monotonicNs() u64 {
    var now: linux.timespec = undefined;
    std.debug.assert(linux.errno(linux.clock_gettime(.MONOTONIC, &now)) == .SUCCESS);
    return @as(u64, @intCast(now.sec)) * std.time.ns_per_s + @as(u64, @intCast(now.nsec));
}

fn listenLocalhost() !i32 {
    const fd: i32 = @intCast(linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0));
    if (linux.errno(@intCast(fd)) != .SUCCESS) return error.ListenFailed;
    errdefer _ = linux.close(fd);

    var reuse: i32 = 1;
    const opt_rc = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, std.mem.asBytes(&reuse).ptr, @sizeOf(i32));
    if (linux.errno(opt_rc) != .SUCCESS) return error.ListenFailed;

    var addr = linux.sockaddr.in{
        .family = linux.AF.INET,
        .port = 0,
        .addr = @bitCast([4]u8{ 127, 0, 0, 1 }),
        .zero = [_]u8{0} ** 8,
    };
    const bind_rc = linux.bind(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in));
    if (linux.errno(bind_rc) != .SUCCESS) return error.ListenFailed;
    const listen_rc = linux.listen(fd, 1);
    if (linux.errno(listen_rc) != .SUCCESS) return error.ListenFailed;
    return fd;
}

// Every fake upstream is joined in a `defer` that runs even when the test
// fails before the gateway reaches the upstream, so its waits are bounded: a
// failing test then reports its error instead of blocking forever in join.
const fake_upstream_timeout_ms = 10_000;

// Accepts one gateway connection within the bound and applies the same bound
// to reads on it. The listener is nonblocking: stale poll readiness cannot
// turn accept into an unbounded wait. Accepted sockets remain blocking on Linux.
// Null means no connection arrived or accept failed.
fn acceptTestClient(listen_fd: i32) ?i32 {
    var poll_fd = [_]linux.pollfd{.{ .fd = listen_fd, .events = linux.POLL.IN, .revents = 0 }};
    while (true) {
        const poll_rc = linux.poll(&poll_fd, 1, fake_upstream_timeout_ms);
        switch (linux.errno(poll_rc)) {
            .SUCCESS => if (poll_rc == 0) return null else break,
            .INTR => continue,
            else => return null,
        }
    }
    const accept_rc = linux.accept4(listen_fd, null, null, linux.SOCK.CLOEXEC);
    if (linux.errno(accept_rc) != .SUCCESS) return null;
    const client_fd: i32 = @intCast(accept_rc);
    const read_timeout = linux.timeval{ .sec = fake_upstream_timeout_ms / std.time.ms_per_s, .usec = 0 };
    const opt_rc = linux.setsockopt(client_fd, linux.SOL.SOCKET, linux.SO.RCVTIMEO, std.mem.asBytes(&read_timeout).ptr, @sizeOf(linux.timeval));
    if (linux.errno(opt_rc) != .SUCCESS) {
        _ = linux.close(client_fd);
        return null;
    }
    return client_fd;
}

fn socketPort(fd: i32) !u16 {
    var addr: linux.sockaddr.in = undefined;
    var len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
    const rc = linux.getsockname(fd, @ptrCast(&addr), &len);
    if (linux.errno(rc) != .SUCCESS) return error.ListenFailed;
    return std.mem.bigToNative(u16, addr.port);
}

fn connectLocalhost(port: u16) !i32 {
    const fd_raw = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(fd_raw) != .SUCCESS) return error.ConnectFailed;
    const fd: i32 = @intCast(fd_raw);
    errdefer _ = linux.close(fd);
    var addr = linux.sockaddr.in{
        .family = linux.AF.INET,
        .port = std.mem.nativeToBig(u16, port),
        .addr = @bitCast([4]u8{ 127, 0, 0, 1 }),
        .zero = [_]u8{0} ** 8,
    };
    const rc = linux.connect(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in));
    if (linux.errno(rc) != .SUCCESS) return error.ConnectFailed;
    return fd;
}

fn readUntilClose(fd: i32, timeout_ms: i32) ![]u8 {
    var bytes = std.ArrayListUnmanaged(u8).empty;
    errdefer bytes.deinit(std.testing.allocator);
    const deadline = monotonicNs() + @as(u64, @intCast(timeout_ms)) * std.time.ns_per_ms;
    var buffer: [4096]u8 = undefined;
    while (true) {
        const now = monotonicNs();
        if (now >= deadline) return error.ResponseTimeout;
        const remaining_ms: i32 = @intCast(@max(@as(u64, 1), (deadline - now) / std.time.ns_per_ms));
        var poll_fd = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
        const poll_rc = linux.poll(&poll_fd, 1, remaining_ms);
        switch (linux.errno(poll_rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.ReadFailed,
        }
        if (poll_rc == 0) return error.ResponseTimeout;
        const read_rc = linux.read(fd, &buffer, buffer.len);
        switch (linux.errno(read_rc)) {
            .SUCCESS => {
                if (read_rc == 0) return bytes.toOwnedSlice(std.testing.allocator);
                try bytes.appendSlice(std.testing.allocator, buffer[0..read_rc]);
            },
            .INTR => continue,
            else => return error.ReadFailed,
        }
    }
}

fn readUntilMarker(fd: i32, marker: []const u8, timeout_ms: i32) ![]u8 {
    var bytes = std.ArrayListUnmanaged(u8).empty;
    errdefer bytes.deinit(std.testing.allocator);
    const deadline = monotonicNs() + @as(u64, @intCast(timeout_ms)) * std.time.ns_per_ms;
    var buffer: [4096]u8 = undefined;
    while (std.mem.indexOf(u8, bytes.items, marker) == null) {
        const now = monotonicNs();
        if (now >= deadline) return error.ResponseTimeout;
        const remaining_ms: i32 = @intCast(@max(@as(u64, 1), (deadline - now) / std.time.ns_per_ms));
        var poll_fd = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
        const poll_rc = linux.poll(&poll_fd, 1, remaining_ms);
        switch (linux.errno(poll_rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.ReadFailed,
        }
        if (poll_rc == 0) return error.ResponseTimeout;
        const read_rc = linux.read(fd, &buffer, buffer.len);
        switch (linux.errno(read_rc)) {
            .SUCCESS => {
                if (read_rc == 0) return error.EndOfStream;
                try bytes.appendSlice(std.testing.allocator, buffer[0..read_rc]);
            },
            .INTR => continue,
            else => return error.ReadFailed,
        }
    }
    return bytes.toOwnedSlice(std.testing.allocator);
}

fn installTestRoute(model: []const u8, upstream_port: u16) !*kosmoy.catalog.Catalog {
    const base_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{}/v1", .{upstream_port});
    defer std.testing.allocator.free(base_url);
    const config = try std.fmt.allocPrint(std.testing.allocator, "{{\"api_key\":\"shard-test-key\",\"base_url\":\"{s}\"}}", .{base_url});
    defer std.testing.allocator.free(config);
    return buildTestCatalog(model, "openai", "GatewayShard Test", config, &.{.{
        .name = model,
        .upstream_model = model,
        .provider_account_id = model,
    }});
}

fn uninstallTestRoute(catalog: *kosmoy.catalog.Catalog) void {
    catalog.destroy();
}

test "fatal shard failure stops its sibling and is returned" {
    const catalog = try emptyTestCatalog();
    defer catalog.destroy();
    var gateway = try TestGatewayFixture.init(catalog);
    defer gateway.deinit();
    // `Server.run` now re-verifies the inherited synchronous-termination mask
    // as its first statement, so every run() call site passes a real blocked
    // mask. The guard is created BEFORE `initForTesting` so its `previous_mask`
    // is the pristine pre-test mask and `deinit` restores it deterministically.
    var mask = kosmoy.net.Server.blockTerminationSignals();
    defer mask.deinit();
    var server = try kosmoy.net.Server.initForTesting(std.testing.allocator, .{ .port = 0, .preparation_workers = 1, .shard_count = 2, .limits = .{} }, .{ .preparer = kosmoy.api.router.forwardedChatPreparer(), .authenticator = gateway.authenticator() });
    defer server.deinit();

    var context: ServerShutdownTestContext = .{};
    server.setRunHooksForTesting(.{
        .context = &context,
        .run_shard = failFirstTestShard,
        .before_worker_stop = observeJoinedShards,
    });

    try std.testing.expectError(error.InjectedShardFailure, server.run(&mask));
    try std.testing.expectEqual(@as(u32, 2), context.completed.load(.acquire));
    try std.testing.expect(context.ordering_observed.load(.acquire));
}

test "external stop joins shards before worker teardown" {
    const catalog = try emptyTestCatalog();
    defer catalog.destroy();
    var gateway = try TestGatewayFixture.init(catalog);
    defer gateway.deinit();
    var mask = kosmoy.net.Server.blockTerminationSignals();
    defer mask.deinit();
    var server = try kosmoy.net.Server.initForTesting(std.testing.allocator, .{ .port = 0, .preparation_workers = 1, .shard_count = 2, .limits = .{} }, .{ .preparer = kosmoy.api.router.forwardedChatPreparer(), .authenticator = gateway.authenticator() });
    defer server.deinit();

    var context: ServerShutdownTestContext = .{};
    server.setRunHooksForTesting(.{
        .context = &context,
        .run_shard = runTestShard,
        .before_worker_stop = observeJoinedShards,
    });
    var result = ServerRunResult{ .server = &server, .mask = &mask };
    const thread = try std.Thread.spawn(.{}, ServerRunResult.run, .{&result});

    context.barrier.waitForAll();
    server.stop();
    thread.join();

    try std.testing.expectEqual(@as(ServerErrorInt, 0), result.error_value.load(.acquire));
    try std.testing.expectEqual(@as(u32, 2), context.completed.load(.acquire));
    try std.testing.expect(context.ordering_observed.load(.acquire));
}

test "SIGINT and SIGTERM use coordinated server teardown" {
    try runSignalShutdownTest(.INT);
    try runSignalShutdownTest(.TERM);
}

test "server startup failure restores the process signal mask" {
    var mask_before: std.posix.sigset_t = undefined;
    std.posix.sigprocmask(std.posix.SIG.BLOCK, null, &mask_before);
    const fds_before = countOpenTestFds();

    const catalog = try emptyTestCatalog();
    defer catalog.destroy();
    var gateway = try TestGatewayFixture.init(catalog);
    defer gateway.deinit();
    // The run() mask guard is created before initForTesting so its
    // `previous_mask` is the true pre-test mask; it is deinit'd explicitly
    // before the mask assertion so that assertion still verifies the process
    // mask returned to `mask_before`.
    var mask = kosmoy.net.Server.blockTerminationSignals();
    var owns_mask = true;
    defer if (owns_mask) mask.deinit();
    var server = try kosmoy.net.Server.initForTesting(std.testing.allocator, .{ .port = 0, .preparation_workers = 0, .shard_count = 1, .limits = .{} }, .{ .preparer = kosmoy.api.router.forwardedChatPreparer(), .authenticator = gateway.authenticator() });
    var owns_server = true;
    defer if (owns_server) server.deinit();
    try std.testing.expectError(error.InvalidWorkerCount, server.run(&mask));
    server.deinit();
    owns_server = false;
    mask.deinit();
    owns_mask = false;

    var mask_after: std.posix.sigset_t = undefined;
    std.posix.sigprocmask(std.posix.SIG.BLOCK, null, &mask_after);
    try std.testing.expectEqual(fds_before, countOpenTestFds());
    try std.testing.expectEqual(std.posix.sigismember(&mask_before, .INT), std.posix.sigismember(&mask_after, .INT));
    try std.testing.expectEqual(std.posix.sigismember(&mask_before, .TERM), std.posix.sigismember(&mask_after, .TERM));
}

test "net server run refuses without the termination-signal mask" {
    // `Server.run` re-verifies the inherited synchronous-termination mask as
    // its FIRST statement, before `PreparationPool.init` (which spawns the
    // preparation workers) and before the signal-monitor/shard thread spawns.
    // An inactive mask must therefore refuse even for a zero-preparation-worker
    // server that would otherwise fail with `error.InvalidWorkerCount` at the
    // pool boundary — proving the proof runs first. The inactive guard restores
    // the process mask deterministically (deinit returns the prior mask), and
    // the same before/after assertion as the startup-failure test holds.
    var mask_before: std.posix.sigset_t = undefined;
    std.posix.sigprocmask(std.posix.SIG.BLOCK, null, &mask_before);

    const catalog = try emptyTestCatalog();
    defer catalog.destroy();
    var gateway = try TestGatewayFixture.init(catalog);
    defer gateway.deinit();
    var inactive_mask = kosmoy.net.Server.blockTerminationSignals();
    inactive_mask.deinit();
    var server = try kosmoy.net.Server.initForTesting(std.testing.allocator, .{ .port = 0, .preparation_workers = 0, .shard_count = 1, .limits = .{} }, .{ .preparer = kosmoy.api.router.forwardedChatPreparer(), .authenticator = gateway.authenticator() });
    var owns_server = true;
    defer if (owns_server) server.deinit();

    try std.testing.expectError(error.TerminationSignalsNotBlocked, server.run(&inactive_mask));
    server.deinit();
    owns_server = false;

    var mask_after: std.posix.sigset_t = undefined;
    std.posix.sigprocmask(std.posix.SIG.BLOCK, null, &mask_after);
    try std.testing.expectEqual(std.posix.sigismember(&mask_before, .INT), std.posix.sigismember(&mask_after, .INT));
    try std.testing.expectEqual(std.posix.sigismember(&mask_before, .TERM), std.posix.sigismember(&mask_after, .TERM));
}

test "partial shard initialization unwinds every reached stage before curl cleanup" {
    const Context = struct {
        target: kosmoy.net.Server.ShardInitStage,
        curl_release_reached: bool = false,
        lifecycle_zero_before_curl_release: bool = false,
        lifecycle: kosmoy.net.Server.TransportLifecycleProbe = .{},

        fn afterStage(context_ptr: *anyopaque, shard_index: usize, stage: kosmoy.net.Server.ShardInitStage) !void {
            const self: *@This() = @ptrCast(@alignCast(context_ptr));
            if (shard_index == 1 and stage == self.target) return error.InjectedShardInitFailure;
        }

        fn afterTransportReady(context_ptr: *anyopaque, shard_index: usize, shard: *kosmoy.net.GatewayShard) !void {
            _ = shard_index;
            const self: *@This() = @ptrCast(@alignCast(context_ptr));
            const transport = if (shard.transport) |*value| value else return error.TransportUnavailable;
            transport.attachLifecycleProbeForTesting(&self.lifecycle);
            try transport.primeIdleTransferForTesting();
        }

        fn beforeCurlRelease(context_ptr: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context_ptr));
            self.curl_release_reached = true;
            self.lifecycle_zero_before_curl_release =
                self.lifecycle.live_transports.load(.acquire) == 0 and
                self.lifecycle.live_multis.load(.acquire) == 0 and
                self.lifecycle.live_easy_handles.load(.acquire) == 0;
        }
    };

    inline for (std.meta.tags(kosmoy.net.Server.ShardInitStage)) |stage| {
        const fds_before = countOpenTestFds();
        const catalog = try emptyTestCatalog();
        defer catalog.destroy();
        var gateway = try TestGatewayFixture.init(catalog);
        defer gateway.deinit();
        var mask = kosmoy.net.Server.blockTerminationSignals();
        defer mask.deinit();
        var server = try kosmoy.net.Server.initForTesting(std.testing.allocator, .{ .port = 0, .preparation_workers = 1, .shard_count = 2, .limits = .{} }, .{ .preparer = kosmoy.api.router.forwardedChatPreparer(), .authenticator = gateway.authenticator() });
        defer server.deinit();
        var context: Context = .{ .target = stage };
        server.setRunHooksForTesting(.{
            .context = &context,
            .after_shard_init_stage = Context.afterStage,
            .after_transport_ready = Context.afterTransportReady,
            .before_curl_release = Context.beforeCurlRelease,
        });
        try std.testing.expectError(error.InjectedShardInitFailure, server.run(&mask));
        try std.testing.expect(context.curl_release_reached);
        try std.testing.expect(context.lifecycle.transports_created.load(.acquire) >= 1);
        try std.testing.expect(context.lifecycle.easy_handles_created.load(.acquire) >= 1);
        try std.testing.expect(context.lifecycle_zero_before_curl_release);
        try std.testing.expectEqual(fds_before + 2, countOpenTestFds());
    }
}

fn countOpenTestFds() usize {
    var count: usize = 0;
    for (0..4096) |fd| {
        const rc = linux.fcntl(@intCast(fd), linux.F.GETFD, 0);
        if (linux.errno(rc) == .SUCCESS) count += 1;
    }
    return count;
}

fn runSignalShutdownTest(signal: std.posix.SIG) !void {
    var mask_before: std.posix.sigset_t = undefined;
    std.posix.sigprocmask(std.posix.SIG.BLOCK, null, &mask_before);

    const catalog = try emptyTestCatalog();
    defer catalog.destroy();
    var gateway = try TestGatewayFixture.init(catalog);
    defer gateway.deinit();
    // The run() mask guard is created before initForTesting so its
    // `previous_mask` is the true pre-test mask; it is deinit'd explicitly
    // before the mask assertion so that assertion still verifies the process
    // mask returned to `mask_before`.
    var mask = kosmoy.net.Server.blockTerminationSignals();
    var owns_mask = true;
    defer if (owns_mask) mask.deinit();
    var server = try kosmoy.net.Server.initForTesting(std.testing.allocator, .{ .port = 0, .preparation_workers = 1, .shard_count = 2, .limits = .{} }, .{ .preparer = kosmoy.api.router.forwardedChatPreparer(), .authenticator = gateway.authenticator() });
    var owns_server = true;
    defer if (owns_server) server.deinit();

    var context: ServerShutdownTestContext = .{ .signal = signal };
    server.setRunHooksForTesting(.{
        .context = &context,
        .run_shard = signalFromFirstTestShard,
        .before_worker_stop = observeJoinedShards,
    });

    try server.run(&mask);
    try std.testing.expectEqual(@as(u32, 2), context.completed.load(.acquire));
    try std.testing.expect(context.ordering_observed.load(.acquire));
    server.deinit();
    owns_server = false;
    mask.deinit();
    owns_mask = false;

    var mask_after: std.posix.sigset_t = undefined;
    std.posix.sigprocmask(std.posix.SIG.BLOCK, null, &mask_after);
    try std.testing.expectEqual(std.posix.sigismember(&mask_before, .INT), std.posix.sigismember(&mask_after, .INT));
    try std.testing.expectEqual(std.posix.sigismember(&mask_before, .TERM), std.posix.sigismember(&mask_after, .TERM));
}

const ServerTestBarrier = struct {
    target: u32,
    arrived: std.atomic.Value(u32) = .init(0),

    fn wait(self: *ServerTestBarrier) void {
        const arrived = self.arrived.fetchAdd(1, .acq_rel) + 1;
        if (arrived == self.target) {
            // Wake every waiter: one can be the test thread while the other is a
            // shard held at the injection point. Waking only one makes success
            // depend on scheduler order instead of the barrier condition.
            _ = linux.futex_3arg(&self.arrived.raw, .{ .cmd = .WAKE, .private = true }, std.math.maxInt(i32));
            return;
        }
        self.waitForAll();
    }

    fn waitForAll(self: *ServerTestBarrier) void {
        while (true) {
            const observed = self.arrived.load(.acquire);
            if (observed >= self.target) return;
            _ = linux.futex_4arg(&self.arrived.raw, .{ .cmd = .WAIT, .private = true }, observed, null);
        }
    }
};

const ServerShutdownTestContext = struct {
    barrier: ServerTestBarrier = .{ .target = 2 },
    completed: std.atomic.Value(u32) = .init(0),
    ordering_observed: std.atomic.Value(bool) = .init(false),
    signal: ?std.posix.SIG = null,
};

fn runTestShard(context_ptr: *anyopaque, shard: *kosmoy.net.GatewayShard, allocator: std.mem.Allocator, stopping: *const std.atomic.Value(bool)) !void {
    const context: *ServerShutdownTestContext = @ptrCast(@alignCast(context_ptr));
    defer _ = context.completed.fetchAdd(1, .release);
    context.barrier.wait();
    try shard.runUntilStopped(allocator, stopping);
}

fn failFirstTestShard(context_ptr: *anyopaque, shard: *kosmoy.net.GatewayShard, allocator: std.mem.Allocator, stopping: *const std.atomic.Value(bool)) !void {
    const context: *ServerShutdownTestContext = @ptrCast(@alignCast(context_ptr));
    defer _ = context.completed.fetchAdd(1, .release);
    context.barrier.wait();
    if (shard.id == 0) return error.InjectedShardFailure;
    try shard.runUntilStopped(allocator, stopping);
}

fn signalFromFirstTestShard(context_ptr: *anyopaque, shard: *kosmoy.net.GatewayShard, allocator: std.mem.Allocator, stopping: *const std.atomic.Value(bool)) !void {
    const context: *ServerShutdownTestContext = @ptrCast(@alignCast(context_ptr));
    defer _ = context.completed.fetchAdd(1, .release);
    context.barrier.wait();
    if (shard.id == 0) try std.posix.kill(std.os.linux.getpid(), context.signal.?);
    try shard.runUntilStopped(allocator, stopping);
}

fn observeJoinedShards(context_ptr: *anyopaque, pool: *kosmoy.net.Server.PreparationPool, shards: []kosmoy.net.GatewayShard) void {
    const context: *ServerShutdownTestContext = @ptrCast(@alignCast(context_ptr));
    var resources_alive = true;
    for (pool.preparation_workers) |worker| resources_alive = resources_alive and worker.started and worker.event_fd >= 0;
    for (shards) |shard| resources_alive = resources_alive and shard.event_fd >= 0 and shard.transport != null;
    context.ordering_observed.store(context.completed.load(.acquire) == @as(u32, @intCast(shards.len)) and resources_alive, .release);
}

const ServerErrorInt = std.meta.Int(.unsigned, @bitSizeOf(anyerror));

const ServerRunResult = struct {
    server: *kosmoy.net.Server,
    mask: *const kosmoy.net.Server.TerminationSignalMask,
    error_value: std.atomic.Value(ServerErrorInt) = .init(0),

    fn run(self: *ServerRunResult) void {
        self.server.run(self.mask) catch |err| self.error_value.store(@intFromError(err), .release);
    }
};

fn waitForAtomicBool(value: *std.atomic.Value(bool), expected: bool, timeout_ms: u64) !void {
    const deadline = monotonicNs() + timeout_ms * std.time.ns_per_ms;
    while (value.load(.acquire) != expected) {
        if (monotonicNs() >= deadline) return error.WaitTimeout;
        sleepTestTick();
    }
}

fn waitForShardTransfers(harness: *const ShardHarness, expected: usize, timeout_ms: u64) !void {
    const deadline = monotonicNs() + timeout_ms * std.time.ns_per_ms;
    // The test thread never dereferences the shard's engine directly; it reads
    // the atomic snapshot published by the fused loop.
    while (harness.shard.activeTransferCount() != expected) {
        if (monotonicNs() >= deadline) return error.WaitTimeout;
        sleepTestTick();
    }
}

fn waitForCompletionDrain(queue: anytype, timeout_ms: u64) !void {
    const deadline = monotonicNs() + timeout_ms * std.time.ns_per_ms;
    while (!queue.isEmpty()) {
        if (monotonicNs() >= deadline) return error.WaitTimeout;
        sleepTestTick();
    }
}

fn sleepTestTick() void {
    var delay = linux.timespec{ .sec = 0, .nsec = std.time.ns_per_ms };
    while (linux.errno(linux.nanosleep(&delay, &delay)) == .INTR) {}
}

fn wakeTestFd(fd: i32) void {
    var value: u64 = 1;
    _ = linux.write(fd, @ptrCast(&value), @sizeOf(u64));
}

fn serveRequests(
    fd: i32,
    expected_requests: usize,
    status_code: u16,
    saw_chat_path: *std.atomic.Value(bool),
    saw_auth: *std.atomic.Value(bool),
    saw_alias_rewrite: *std.atomic.Value(bool),
    request_count: *std.atomic.Value(usize),
    connection_count: *std.atomic.Value(usize),
) void {
    defer _ = linux.close(fd);

    var client_fd = acceptTestClient(fd) orelse return;
    defer _ = linux.close(client_fd);
    connection_count.store(1, .release);

    const body = "{\"id\":\"chatcmpl-upstream\",\"object\":\"chat.completion\"}";
    for (0..expected_requests) |index| {
        if (index > 0) {
            var poll_fds = [_]linux.pollfd{
                .{ .fd = client_fd, .events = linux.POLL.IN, .revents = 0 },
                .{ .fd = fd, .events = linux.POLL.IN, .revents = 0 },
            };
            const poll_rc = linux.poll(&poll_fds, poll_fds.len, 5000);
            if (linux.errno(poll_rc) != .SUCCESS or poll_rc == 0) return;
            if (poll_fds[1].revents & linux.POLL.IN != 0) {
                const next_fd = acceptTestClient(fd) orelse return;
                _ = linux.close(client_fd);
                client_fd = next_fd;
                _ = connection_count.fetchAdd(1, .release);
            }
        }
        var request_buf: [64 * 1024]u8 = undefined;
        const request = readHttpRequest(client_fd, &request_buf) catch return;
        saw_chat_path.store(std.mem.indexOf(u8, request, "POST /v1/chat/completions HTTP/1.1") != null, .release);
        saw_auth.store(std.mem.indexOf(u8, request, "authorization: Bearer forward-test-key") != null, .release);
        if (std.mem.indexOf(u8, request, "\"model\":\"provider-chat\"") != null and
            std.mem.indexOf(u8, request, "\"model\":\"keep-me\"") != null and
            std.mem.indexOf(u8, request, "\"model\":\"public-chat\"") == null)
        {
            saw_alias_rewrite.store(true, .release);
        }
        _ = request_count.fetchAdd(1, .release);

        var response_buf: [256]u8 = undefined;
        const connection = if (index + 1 == expected_requests) "close" else "keep-alive";
        const status: std.http.Status = @enumFromInt(status_code);
        const response = std.fmt.bufPrint(&response_buf, "HTTP/1.1 {} {s}\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: {s}\r\n\r\n{s}", .{ status_code, status.phrase() orelse "", body.len, connection, body }) catch return;
        writeAll(client_fd, response) catch return;
    }
}

fn readHttpRequest(fd: i32, buffer: []u8) ![]const u8 {
    var length: usize = 0;
    while (length < buffer.len) {
        const rc = linux.read(fd, buffer[length..].ptr, buffer.len - length);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return error.EndOfStream;
                length += rc;
                const header_end = std.mem.indexOf(u8, buffer[0..length], "\r\n\r\n") orelse continue;
                const marker = "content-length: ";
                const content_length_pos = std.ascii.indexOfIgnoreCase(buffer[0..header_end], marker) orelse return error.InvalidRequest;
                const value_start = content_length_pos + marker.len;
                const value_end_offset = std.mem.indexOf(u8, buffer[value_start..header_end], "\r\n") orelse header_end - value_start;
                const content_length = try std.fmt.parseUnsigned(usize, buffer[value_start .. value_start + value_end_offset], 10);
                const total = header_end + 4 + content_length;
                if (length >= total) return buffer[0..total];
            },
            .INTR => continue,
            else => return error.ReadFailed,
        }
    }
    return error.RequestTooLarge;
}

fn writeAll(fd: i32, bytes: []const u8) !void {
    var written: usize = 0;
    while (written < bytes.len) {
        const rc = linux.write(fd, bytes[written..].ptr, bytes.len - written);
        switch (linux.errno(rc)) {
            .SUCCESS => written += rc,
            .INTR => continue,
            else => return error.WriteFailed,
        }
    }
}

fn harnessRequest(harness: *ShardHarness, method: []const u8, path: []const u8, headers: []const u8, body: []const u8) ![]u8 {
    const client_fd = try connectLocalhost(harness.port);
    defer _ = linux.close(client_fd);
    const token = try harness.issueToken();
    defer std.testing.allocator.free(token);
    var request_buffer: [64 * 1024]u8 = undefined;
    const request = try std.fmt.bufPrint(
        &request_buffer,
        "{s} {s} HTTP/1.1\r\nAuthorization: Bearer {s}\r\n{s}Connection: close\r\nContent-Length: {}\r\n\r\n{s}",
        .{ method, path, token, headers, body.len, body },
    );
    try writeAll(client_fd, request);
    return readUntilClose(client_fd, 8000);
}

fn harnessForward(harness: *ShardHarness, path: []const u8, body: []const u8, headers: []const u8) ![]u8 {
    return harnessRequest(harness, "POST", path, headers, body);
}

fn requestBodyOffset(request_bytes: []const u8) !usize {
    const request = try kosmoy.http.parseRequest(request_bytes);
    return request_bytes.len - request.body.len;
}

test {
    // Canonical fixture vectors: SHA-256 manifest pins plus
    // wire-bytes assertions against the gateway's parsing/rendering.
    _ = @import("fixture_vectors.zig");
}
