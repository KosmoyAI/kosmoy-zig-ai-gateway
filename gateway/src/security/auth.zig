const std = @import("std");
const http = @import("kosmoy-gateway-http");
const jwt = @import("jwt.zig");
const virtual_gateway = @import("kosmoy-gateway-runtime-state");

pub const Authenticator = struct {
    jwt_service: jwt.Service,
    registry: ?*virtual_gateway.Registry = null,
    slot: ?*virtual_gateway.AuthSlot = null,

    // Result of one successful authentication. The handle is the retained
    // gateway; `credential_id` is an owned copy (<= jwt.max_identity_bytes) of
    // the authenticated API-key id from the JWT `sub` claim. The caller takes
    // ownership of both: the handle must be released and the credential dup
    // freed.
    pub const Authenticated = struct {
        handle: virtual_gateway.Handle,
        credential_id: []u8,
    };

    pub fn authenticate(self: Authenticator, allocator: std.mem.Allocator, request: http.Request, headers: CredentialHeaders) !Authenticated {
        const token = credentialToken(request, headers) catch return error.Unauthorized;
        var scratch: jwt.VerifyScratch = .{};
        const identity = self.jwt_service.verifyInto(token, &scratch) catch return error.Unauthorized;
        const handle = if (self.slot) |slot|
            slot.authenticate(identity.virtual_gateway_id, identity.credential_id)
        else if (self.registry) |registry|
            registry.authenticate(identity.virtual_gateway_id, identity.credential_id)
        else
            null;
        const gateway = handle orelse return error.Unauthorized;
        errdefer gateway.deinit();
        const credential_id = try allocator.dupe(u8, identity.credential_id);
        return .{ .handle = gateway, .credential_id = credential_id };
    }
};

// Which request headers may carry the gateway key.
pub const CredentialHeaders = enum {
    // `Authorization: Bearer <key>` only.
    bearer,
    // The Anthropic SDK convention, for the Anthropic messages route:
    // `Authorization: Bearer <key>`, or `x-api-key: <key>` when no
    // Authorization header is present. When both are present Authorization
    // wins and x-api-key is ignored (the SDK sends both when an auth token is
    // configured next to an API key in the environment).
    bearer_or_x_api_key,
};

// Extract the gateway key. A repeated Authorization header, or a repeated
// x-api-key where x-api-key is accepted, is rejected even when the values
// agree. Only the key is returned; the headers themselves are never forwarded
// upstream, where the provider's own credential is the only one sent.
pub fn credentialToken(request: http.Request, accepted: CredentialHeaders) ![]const u8 {
    var authorization: ?[]const u8 = null;
    var api_key: ?[]const u8 = null;
    var headers = request.headerIterator();
    while (try headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "authorization")) {
            if (authorization != null) return error.InvalidAuthorization;
            authorization = header.value;
        } else if (accepted == .bearer_or_x_api_key and std.ascii.eqlIgnoreCase(header.name, "x-api-key")) {
            if (api_key != null) return error.InvalidAuthorization;
            api_key = header.value;
        }
    }
    if (authorization) |value| {
        const separator = std.mem.indexOfAny(u8, value, " \t") orelse return error.InvalidAuthorization;
        if (!std.ascii.eqlIgnoreCase(value[0..separator], "Bearer")) return error.InvalidAuthorization;
        return validToken(std.mem.trim(u8, value[separator..], " \t"));
    }
    return validToken(api_key orelse return error.MissingAuthorization);
}

fn validToken(token: []const u8) ![]const u8 {
    if (token.len == 0 or token.len > jwt.max_token_bytes or std.mem.indexOfAny(u8, token, " \t") != null) return error.InvalidAuthorization;
    return token;
}

test "bearer token parser rejects missing duplicate and alternate authorization" {
    const missing = try http.parseRequest("POST /chat/completions HTTP/1.1\r\n\r\n");
    try std.testing.expectError(error.MissingAuthorization, credentialToken(missing, .bearer));

    const duplicate = try http.parseRequest("POST /chat/completions HTTP/1.1\r\nAuthorization: Bearer a\r\nauthorization: Bearer b\r\n\r\n");
    try std.testing.expectError(error.InvalidAuthorization, credentialToken(duplicate, .bearer));

    const alternate = try http.parseRequest("POST /chat/completions HTTP/1.1\r\nAuthorization: Basic abc\r\n\r\n");
    try std.testing.expectError(error.InvalidAuthorization, credentialToken(alternate, .bearer));

    const valid = try http.parseRequest("POST /chat/completions HTTP/1.1\r\nAuthorization: bearer a.b.c\r\n\r\n");
    try std.testing.expectEqualStrings("a.b.c", try credentialToken(valid, .bearer));
}

test "x-api-key carries the key only where accepted and never overrides authorization" {
    const api_key_only = try http.parseRequest("POST /v1/messages HTTP/1.1\r\nX-Api-Key: a.b.c\r\n\r\n");
    try std.testing.expectEqualStrings("a.b.c", try credentialToken(api_key_only, .bearer_or_x_api_key));
    try std.testing.expectError(error.MissingAuthorization, credentialToken(api_key_only, .bearer));

    // Both present: Authorization wins, x-api-key is ignored, whichever
    // comes first and whatever x-api-key holds.
    const both = try http.parseRequest("POST /v1/messages HTTP/1.1\r\nx-api-key: other\r\nAuthorization: Bearer a.b.c\r\n\r\n");
    try std.testing.expectEqualStrings("a.b.c", try credentialToken(both, .bearer_or_x_api_key));
    const bad_authorization = try http.parseRequest("POST /v1/messages HTTP/1.1\r\nAuthorization: Basic abc\r\nx-api-key: a.b.c\r\n\r\n");
    try std.testing.expectError(error.InvalidAuthorization, credentialToken(bad_authorization, .bearer_or_x_api_key));

    const invalid = [_][]const u8{
        "POST /v1/messages HTTP/1.1\r\nx-api-key: a.b.c\r\nX-API-KEY: a.b.c\r\n\r\n",
        "POST /v1/messages HTTP/1.1\r\nAuthorization: Bearer a.b.c\r\nx-api-key: a\r\nx-api-key: b\r\n\r\n",
        "POST /v1/messages HTTP/1.1\r\nAuthorization: Bearer a\r\nAuthorization: Bearer a\r\nx-api-key: a.b.c\r\n\r\n",
        "POST /v1/messages HTTP/1.1\r\nx-api-key:\r\n\r\n",
        "POST /v1/messages HTTP/1.1\r\nx-api-key: a b\r\n\r\n",
    };
    for (invalid) |bytes| try std.testing.expectError(error.InvalidAuthorization, credentialToken(try http.parseRequest(bytes), .bearer_or_x_api_key));

    var oversized: [jwt.max_token_bytes + 64]u8 = undefined;
    const prefix = "POST /v1/messages HTTP/1.1\r\nx-api-key: ";
    const suffix = "\r\n\r\n";
    @memcpy(oversized[0..prefix.len], prefix);
    @memset(oversized[prefix.len .. oversized.len - suffix.len], 'a');
    @memcpy(oversized[oversized.len - suffix.len ..], suffix);
    try std.testing.expectError(error.InvalidAuthorization, credentialToken(try http.parseRequest(&oversized), .bearer_or_x_api_key));
}

test "authenticator requires the live gateway credential" {
    var registry = virtual_gateway.Registry.init(std.testing.allocator);
    defer registry.deinit();
    const gateway = try virtual_gateway.VirtualGateway.create(std.testing.allocator, "gateway-1", "Gateway");
    try gateway.addCredential("credential-1", "CI");
    try registry.install(gateway);
    const publisher = try virtual_gateway.AuthPublisher.create(std.testing.allocator, &registry, 1);
    defer publisher.destroy();
    const service = try jwt.Service.init("0123456789abcdef0123456789abcdef");
    const token = try service.issue(std.testing.allocator, "credential-1", "gateway-1");
    defer std.testing.allocator.free(token);
    const request_bytes = try std.fmt.allocPrint(std.testing.allocator, "POST /chat/completions HTTP/1.1\r\nAuthorization: Bearer {s}\r\n\r\n", .{token});
    defer std.testing.allocator.free(request_bytes);
    const request = try http.parseRequest(request_bytes);
    const authenticator = Authenticator{ .jwt_service = service, .slot = publisher.slot(0) };
    const authenticated = try authenticator.authenticate(std.testing.allocator, request, .bearer);
    defer std.testing.allocator.free(authenticated.credential_id);
    try std.testing.expectEqualStrings("credential-1", authenticated.credential_id);
    authenticated.handle.deinit();

    const replacement = try virtual_gateway.VirtualGateway.create(std.testing.allocator, "gateway-1", "Gateway");
    try registry.install(replacement);
    try registry.publishAuth();
    _ = publisher.slot(0).adoptPending();
    try std.testing.expectError(error.Unauthorized, authenticator.authenticate(std.testing.allocator, request, .bearer));
}
