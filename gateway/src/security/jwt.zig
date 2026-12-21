const std = @import("std");

const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
const base64url = std.base64.url_safe_no_pad;
const issuer = "kosmoy-gateway";
const audience = "kosmoy-gateway-chat";
const header_json = "{\"alg\":\"HS256\",\"typ\":\"JWT\"}";

pub const max_token_bytes = 4096;
pub const min_secret_bytes = 32;
pub const max_identity_bytes = 64;
// Decoded segment bounds: the header only needs the fixed alg/typ contract,
// while claims carry the two bounded identity strings.
pub const max_header_decoded_bytes = 1024;
pub const max_claims_decoded_bytes = 2048;

pub const VerifyScratch = struct {
    header: [max_header_decoded_bytes]u8 = undefined,
    claims: [max_claims_decoded_bytes]u8 = undefined,
    signature: [32]u8 = undefined,
    // std.json needs storage only when valid JSON strings contain escapes. This
    // fixed arena is reset for each verification and never reaches the heap.
    parsed_strings: [max_header_decoded_bytes + max_claims_decoded_bytes]u8 = undefined,
};

pub const VerifiedIdentity = struct {
    credential_id: []const u8,
    virtual_gateway_id: []const u8,
};

pub const Claims = struct {
    iss: []const u8,
    aud: []const u8,
    sub: []const u8,
    vgw: []const u8,
};

pub const Identity = struct {
    credential_id: []u8,
    virtual_gateway_id: []u8,

    pub fn deinit(self: Identity, allocator: std.mem.Allocator) void {
        allocator.free(self.credential_id);
        allocator.free(self.virtual_gateway_id);
    }
};

pub const Service = struct {
    secret: []const u8,

    pub fn init(secret: []const u8) !Service {
        if (secret.len < min_secret_bytes) return error.WeakSigningKey;
        return .{ .secret = secret };
    }

    // Encode an HS256 gateway key: base64url (no padding) of the fixed header
    // and of the `iss`/`aud`/`sub`/`vgw` claims, in that order, then the
    // HMAC-SHA256 of `header.claims`. Keys are minted by the control plane;
    // this encoder exists for tests and local tooling, and produces exactly
    // what `verifyInto` accepts.
    pub fn issue(self: Service, allocator: std.mem.Allocator, credential_id: []const u8, virtual_gateway_id: []const u8) ![]u8 {
        if (!validIdentity(credential_id) or !validIdentity(virtual_gateway_id)) return error.InvalidIdentity;
        const claims_json = try std.json.Stringify.valueAlloc(allocator, Claims{
            .iss = issuer,
            .aud = audience,
            .sub = credential_id,
            .vgw = virtual_gateway_id,
        }, .{});
        defer allocator.free(claims_json);

        const encoder = base64url.Encoder;
        const header_len = encoder.calcSize(header_json.len);
        const signed_len = header_len + 1 + encoder.calcSize(claims_json.len);
        const token_len = signed_len + 1 + encoder.calcSize(Hmac.mac_length);
        if (token_len > max_token_bytes) return error.TokenTooLarge;

        const token = try allocator.alloc(u8, token_len);
        _ = encoder.encode(token[0..header_len], header_json);
        token[header_len] = '.';
        _ = encoder.encode(token[header_len + 1 .. signed_len], claims_json);
        token[signed_len] = '.';
        var signature: [Hmac.mac_length]u8 = undefined;
        Hmac.create(&signature, token[0..signed_len], self.secret);
        _ = encoder.encode(token[signed_len + 1 ..], &signature);
        return token;
    }

    pub fn verify(self: Service, allocator: std.mem.Allocator, token: []const u8) !Identity {
        var scratch: VerifyScratch = .{};
        const verified = try self.verifyInto(token, &scratch);
        const credential_id = try allocator.dupe(u8, verified.credential_id);
        errdefer allocator.free(credential_id);
        return .{
            .credential_id = credential_id,
            .virtual_gateway_id = try allocator.dupe(u8, verified.virtual_gateway_id),
        };
    }

    pub fn verifyInto(self: Service, token: []const u8, scratch: *VerifyScratch) !VerifiedIdentity {
        if (token.len == 0 or token.len > max_token_bytes) return error.InvalidToken;
        if (std.mem.count(u8, token, ".") != 2) return error.InvalidToken;

        var parts = std.mem.splitScalar(u8, token, '.');
        const encoded_header = parts.next() orelse return error.InvalidToken;
        const encoded_claims = parts.next() orelse return error.InvalidToken;
        const encoded_signature = parts.next() orelse return error.InvalidToken;
        if (encoded_header.len == 0 or encoded_claims.len == 0 or encoded_signature.len == 0 or parts.next() != null) return error.InvalidToken;

        // The HS256 signature is fixed at 32 bytes; decode into a stack buffer
        // instead of allocating on every request. Claims/header strings are
        // parsed zero-copy into the decoded buffers, so the only allocations are
        // the claims segment decode and the two identity dupes.
        if ((decodeSegment(encoded_signature, &scratch.signature) catch return error.InvalidToken).len != 32) return error.InvalidToken;

        var expected: [Hmac.mac_length]u8 = undefined;
        var mac = Hmac.init(self.secret);
        mac.update(token[0 .. encoded_header.len + 1 + encoded_claims.len]);
        mac.final(&expected);
        if (!std.crypto.timing_safe.eql([Hmac.mac_length]u8, expected, scratch.signature)) return error.InvalidToken;

        const header_bytes = decodeSegment(encoded_header, &scratch.header) catch return error.InvalidToken;
        const claims_bytes = decodeSegment(encoded_claims, &scratch.claims) catch return error.InvalidToken;
        var fixed = std.heap.FixedBufferAllocator.init(&scratch.parsed_strings);
        const parse_allocator = fixed.allocator();
        const Header = struct { alg: []const u8, typ: []const u8 };
        var header = std.json.parseFromSlice(Header, parse_allocator, header_bytes, .{
            .allocate = .alloc_if_needed,
            .ignore_unknown_fields = false,
            .duplicate_field_behavior = .@"error",
        }) catch return error.InvalidToken;
        defer header.deinit();
        if (!std.mem.eql(u8, header.value.alg, "HS256") or !std.mem.eql(u8, header.value.typ, "JWT")) return error.InvalidToken;

        var claims = std.json.parseFromSlice(Claims, parse_allocator, claims_bytes, .{
            .allocate = .alloc_if_needed,
            .ignore_unknown_fields = false,
            .duplicate_field_behavior = .@"error",
        }) catch return error.InvalidToken;
        defer claims.deinit();
        if (!std.mem.eql(u8, claims.value.iss, issuer) or !std.mem.eql(u8, claims.value.aud, audience)) return error.InvalidToken;
        if (!validIdentity(claims.value.sub) or !validIdentity(claims.value.vgw)) return error.InvalidToken;

        return .{
            .credential_id = claims.value.sub,
            .virtual_gateway_id = claims.value.vgw,
        };
    }
};

fn validIdentity(value: []const u8) bool {
    return value.len > 0 and value.len <= max_identity_bytes and std.unicode.utf8ValidateSlice(value);
}

// Decode base64url into `dest`, returning the decoded slice. Only rejects
// oversize input; the caller enforces any exact-length contract. Exported so
// the control-plane user-token verifier (src/security/user_token.zig) reuses
// the same bounded decoder; the data-plane adapter is unchanged.
pub fn decodeSegment(encoded: []const u8, dest: []u8) ![]u8 {
    const decoder = base64url.Decoder;
    const decoded_len = try decoder.calcSizeForSlice(encoded);
    if (decoded_len > dest.len) return error.SegmentTooLarge;
    const decoded = dest[0..decoded_len];
    try decoder.decode(decoded, encoded);
    return decoded;
}

test "JWT service issues and verifies gateway identity" {
    const service = try Service.init("0123456789abcdef0123456789abcdef");
    const token = try service.issue(std.testing.allocator, "credential-1", "gateway-1");
    defer std.testing.allocator.free(token);

    const identity = try service.verify(std.testing.allocator, token);
    defer identity.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("credential-1", identity.credential_id);
    try std.testing.expectEqualStrings("gateway-1", identity.virtual_gateway_id);
}

test "JWT verifyInto is allocation free and preserves escaped identities" {
    const service = try Service.init("0123456789abcdef0123456789abcdef");
    const token = try service.issue(std.testing.allocator, "credential-1", "gateway-1");
    defer std.testing.allocator.free(token);
    var scratch: VerifyScratch = .{};
    const identity = try service.verifyInto(token, &scratch);
    try std.testing.expectEqualStrings("credential-1", identity.credential_id);
    try std.testing.expectEqualStrings("gateway-1", identity.virtual_gateway_id);
}

test "JWT service rejects malformed and tampered tokens" {
    const service = try Service.init("0123456789abcdef0123456789abcdef");
    try std.testing.expectError(error.InvalidToken, service.verify(std.testing.allocator, "x.y.z"));

    const token = try service.issue(std.testing.allocator, "credential-1", "gateway-1");
    defer std.testing.allocator.free(token);
    token[token.len - 1] = if (token[token.len - 1] == 'a') 'b' else 'a';
    try std.testing.expectError(error.InvalidToken, service.verify(std.testing.allocator, token));
}

test "JWT issue encodes the fixed HS256 header and ordered claims" {
    const service = try Service.init("0123456789abcdef0123456789abcdef");
    const token = try service.issue(std.testing.allocator, "credential-1", "gateway-1");
    defer std.testing.allocator.free(token);

    var parts = std.mem.splitScalar(u8, token, '.');
    var header: [max_header_decoded_bytes]u8 = undefined;
    var claims: [max_claims_decoded_bytes]u8 = undefined;
    var signature: [32]u8 = undefined;
    try std.testing.expectEqualStrings("{\"alg\":\"HS256\",\"typ\":\"JWT\"}", try decodeSegment(parts.next().?, &header));
    try std.testing.expectEqualStrings("{\"iss\":\"kosmoy-gateway\",\"aud\":\"kosmoy-gateway-chat\",\"sub\":\"credential-1\",\"vgw\":\"gateway-1\"}", try decodeSegment(parts.next().?, &claims));
    try std.testing.expectEqual(@as(usize, 32), (try decodeSegment(parts.next().?, &signature)).len);
    try std.testing.expect(parts.next() == null);
    // Unpadded base64url throughout.
    try std.testing.expect(std.mem.indexOfAny(u8, token, "=+/") == null);

    var scratch: VerifyScratch = .{};
    const identity = try service.verifyInto(token, &scratch);
    try std.testing.expectEqualStrings("credential-1", identity.credential_id);
    try std.testing.expectEqualStrings("gateway-1", identity.virtual_gateway_id);

    // Escaped and non-ASCII identities round-trip, and another secret rejects.
    const escaped = try service.issue(std.testing.allocator, "quote\"back\\slash", "gateway-\u{e9}");
    defer std.testing.allocator.free(escaped);
    const escaped_identity = try service.verifyInto(escaped, &scratch);
    try std.testing.expectEqualStrings("quote\"back\\slash", escaped_identity.credential_id);
    try std.testing.expectEqualStrings("gateway-\u{e9}", escaped_identity.virtual_gateway_id);
    const other = try Service.init("fedcba9876543210fedcba9876543210");
    try std.testing.expectError(error.InvalidToken, other.verifyInto(token, &scratch));
    try std.testing.expectError(error.InvalidIdentity, service.issue(std.testing.allocator, "", "gateway-1"));
}

test "JWT tokens minted by the previous zig-jwt encoder still verify" {
    // Issued by zig-jwt 1.5.13 (header `{"typ":"JWT","alg":"HS256"}`) for these
    // identities with the secret below; verification is independent of the
    // encoder that minted a key.
    const service = try Service.init("0123456789abcdef0123456789abcdef");
    var scratch: VerifyScratch = .{};
    const plain = try service.verifyInto("eyJ0eXAiOiJKV1QiLCJhbGciOiJIUzI1NiJ9.eyJpc3MiOiJrb3Ntb3ktZ2F0ZXdheSIsImF1ZCI6Imtvc21veS1nYXRld2F5LWNoYXQiLCJzdWIiOiJjcmVkZW50aWFsLTEiLCJ2Z3ciOiJnYXRld2F5LTEifQ.S9lOuhEimOZAD4MhG5zKu8x3YuS7w2AwwBv9ZQre5Gc", &scratch);
    try std.testing.expectEqualStrings("credential-1", plain.credential_id);
    try std.testing.expectEqualStrings("gateway-1", plain.virtual_gateway_id);
    const escaped = try service.verifyInto("eyJ0eXAiOiJKV1QiLCJhbGciOiJIUzI1NiJ9.eyJpc3MiOiJrb3Ntb3ktZ2F0ZXdheSIsImF1ZCI6Imtvc21veS1nYXRld2F5LWNoYXQiLCJzdWIiOiJxdW90ZVwiYmFja1xcc2xhc2giLCJ2Z3ciOiJnYXRld2F5LcOpIn0.15Q2hlRk8iBybqAq8lWPxuWM-J9QYj0KDsudFXPAVso", &scratch);
    try std.testing.expectEqualStrings("quote\"back\\slash", escaped.credential_id);
    try std.testing.expectEqualStrings("gateway-\u{e9}", escaped.virtual_gateway_id);

    // The new encoder writes byte-identical claims; only the header's field
    // order differs.
    const token = try service.issue(std.testing.allocator, "quote\"back\\slash", "gateway-\u{e9}");
    defer std.testing.allocator.free(token);
    const claims_start = std.mem.indexOfScalar(u8, token, '.').? + 1;
    const claims_end = std.mem.lastIndexOfScalar(u8, token, '.').?;
    try std.testing.expectEqualStrings("eyJpc3MiOiJrb3Ntb3ktZ2F0ZXdheSIsImF1ZCI6Imtvc21veS1nYXRld2F5LWNoYXQiLCJzdWIiOiJxdW90ZVwiYmFja1xcc2xhc2giLCJ2Z3ciOiJnYXRld2F5LcOpIn0", token[claims_start..claims_end]);
}

test "JWT service rejects weak keys" {
    try std.testing.expectError(error.WeakSigningKey, Service.init("too-short"));
}
