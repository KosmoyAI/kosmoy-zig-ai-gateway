const std = @import("std");

pub const ProviderType = enum {
    openai,
    openai_compatible,
    azure_openai,
    anthropic_compatible,
};

// The single wire-format dispatch key carried from the route match, through the
// worker Job/Start, into the prepared request, and across the completion queue
// to the shard. The generic flow (routing, preparation, usage parsing) never
// knows a provider by name; it dispatches on this scalar.
pub const WireFormat = enum {
    openai,
    anthropic,
    // MCP Streamable HTTP passthrough (JSON-RPC over /mcp routes). Never
    // produced by provider construction (`wireFormatOf`); set only by the
    // route match for `.forwarded_mcp`.
    mcp,
};

// Stable slot-cache identity. A provider ordinal may be zero; generation zero
// alone is reserved as the invalid/uninitialized value.
pub const ProviderCacheId = struct {
    generation_id: u64 = 0,
    provider_ordinal: u32 = 0,

    pub fn valid(self: ProviderCacheId) bool {
        return self.generation_id != 0;
    }

    pub fn eql(self: ProviderCacheId, other: ProviderCacheId) bool {
        return self.generation_id == other.generation_id and self.provider_ordinal == other.provider_ordinal;
    }
};

// The downstream wire protocol a routed client request speaks. Derived from
// the route match (`.openai_chat` /v1/chat/completions, `.anthropic_messages`
// /v1/messages, `.mcp_jsonrpc` /mcp); it selects the error envelope and the
// 401 body on the shard and is the client half of the compatibility check run
// at preparation. It is a protocol, never an asset taxonomy: a route is
// always one of these three, independent of which provider or MCP server the
// gateway resolves.
pub const ClientProtocol = enum {
    openai_chat,
    anthropic_messages,
    mcp_jsonrpc,
};

// The wire protocol a compiled upstream target speaks. Derived from the
// provider's `WireFormat` for model targets (`ServingProvider.wire_format`);
// MCP targets always speak Streamable HTTP. The transport dispatches header
// composition and the usage parser on this value, and preparation validates it
// against the client protocol exhaustively.
pub const UpstreamProtocol = enum {
    openai_chat,
    anthropic_messages,
    mcp_streamable_http,
};

// Exhaustive client/upstream compatibility: OpenAI chat clients may target the
// OpenAI-family upstream protocol, Anthropic messages clients only the
// Anthropic protocol, and MCP clients only Streamable HTTP. There is no
// fallthrough arm; adding a protocol forces this function to grow.
pub fn validateCompatibility(client: ClientProtocol, upstream: UpstreamProtocol) bool {
    return switch (client) {
        .openai_chat => upstream == .openai_chat,
        .anthropic_messages => upstream == .anthropic_messages,
        .mcp_jsonrpc => upstream == .mcp_streamable_http,
    };
}

// Map a compiled provider wire format to the typed upstream protocol. `mcp` is
// never produced by provider construction (`wireFormatOf`), so this arm is
// defensive and unreachable from the provider path.
pub fn upstreamProtocolOf(wire_format: WireFormat) UpstreamProtocol {
    return switch (wire_format) {
        .openai => .openai_chat,
        .anthropic => .anthropic_messages,
        .mcp => .mcp_streamable_http,
    };
}

// The upstream protocol a routed client protocol resolves to on a compatible
// gateway (used for the initial telemetry stamp before the transport overrides
// it with the exact resolved target's protocol).
pub fn upstreamProtocolOfClient(client: ClientProtocol) UpstreamProtocol {
    return switch (client) {
        .openai_chat => .openai_chat,
        .anthropic_messages => .anthropic_messages,
        .mcp_jsonrpc => .mcp_streamable_http,
    };
}

test "protocol compatibility is exhaustive and asymmetric" {
    // OpenAI chat clients target the OpenAI-family upstream protocol only.
    try std.testing.expect(validateCompatibility(.openai_chat, .openai_chat));
    try std.testing.expect(!validateCompatibility(.openai_chat, .anthropic_messages));
    try std.testing.expect(!validateCompatibility(.openai_chat, .mcp_streamable_http));
    // Anthropic messages clients target the Anthropic protocol only.
    try std.testing.expect(validateCompatibility(.anthropic_messages, .anthropic_messages));
    try std.testing.expect(!validateCompatibility(.anthropic_messages, .openai_chat));
    try std.testing.expect(!validateCompatibility(.anthropic_messages, .mcp_streamable_http));
    // MCP clients target Streamable HTTP only.
    try std.testing.expect(validateCompatibility(.mcp_jsonrpc, .mcp_streamable_http));
    try std.testing.expect(!validateCompatibility(.mcp_jsonrpc, .openai_chat));
    try std.testing.expect(!validateCompatibility(.mcp_jsonrpc, .anthropic_messages));

    // Exhaustiveness: every client/upstream pair is covered by the three
    // compatibility cases above (count the valid pairs via inline for).
    var valid_pairs: usize = 0;
    inline for (std.meta.tags(ClientProtocol)) |client| {
        inline for (std.meta.tags(UpstreamProtocol)) |upstream| {
            if (validateCompatibility(client, upstream)) valid_pairs += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 3), valid_pairs);
}

test "upstream protocol mapping preserves the provider wire format" {
    try std.testing.expectEqual(UpstreamProtocol.openai_chat, upstreamProtocolOf(.openai));
    try std.testing.expectEqual(UpstreamProtocol.anthropic_messages, upstreamProtocolOf(.anthropic));
    try std.testing.expectEqual(UpstreamProtocol.mcp_streamable_http, upstreamProtocolOf(.mcp));
}

test "client protocols map to their compatible upstream protocol" {
    try std.testing.expectEqual(UpstreamProtocol.openai_chat, upstreamProtocolOfClient(.openai_chat));
    try std.testing.expectEqual(UpstreamProtocol.anthropic_messages, upstreamProtocolOfClient(.anthropic_messages));
    try std.testing.expectEqual(UpstreamProtocol.mcp_streamable_http, upstreamProtocolOfClient(.mcp_jsonrpc));
    inline for (std.meta.tags(ClientProtocol)) |client| {
        try std.testing.expect(validateCompatibility(client, upstreamProtocolOfClient(client)));
    }
}

test "provider type stays a provider dialect, never an asset taxonomy" {
    // `ProviderType` is the provider *dialect* only. It must
    // never grow model|mcp|agent-like tags; a client protocol and an upstream
    // protocol are separate typed concepts, and MCP has its own asset kind.
    const tags = std.meta.tags(ProviderType);
    try std.testing.expectEqual(@as(usize, 4), tags.len);
    try std.testing.expectEqual(ProviderType.openai, tags[0]);
    try std.testing.expectEqual(ProviderType.openai_compatible, tags[1]);
    try std.testing.expectEqual(ProviderType.azure_openai, tags[2]);
    try std.testing.expectEqual(ProviderType.anthropic_compatible, tags[3]);
    // MCP is never a provider type; it is a `TelemetryAttribution`/asset kind.
    try std.testing.expect(!@hasDecl(ProviderType, "mcp"));
    try std.testing.expect(!@hasDecl(ProviderType, "model"));
    try std.testing.expect(!@hasDecl(ProviderType, "agent"));
}

pub const OpenAIConfig = struct {
    api_key: []const u8,
    base_url: []const u8,
};

pub const OpenAICompatibleConfig = OpenAIConfig;

pub const AzureOpenAIConfig = struct {
    api_key: []const u8,
    resource_name: []const u8,
    deployment: []const u8,
    api_version: []const u8,
};

// A distinct named struct (not an alias) so the tag's semantics stay explicit.
pub const AnthropicCompatibleConfig = struct {
    api_key: []const u8,
    base_url: []const u8,
};

pub const ProviderConfig = union(ProviderType) {
    openai: OpenAIConfig,
    openai_compatible: OpenAICompatibleConfig,
    azure_openai: AzureOpenAIConfig,
    anthropic_compatible: AnthropicCompatibleConfig,
};

// The minimal published serving form of one provider account: exactly the
// transport-ready immutable bytes the data plane needs, retained by the
// catalog generation. `CatalogBuilder.finish` moves ONLY this struct into the
// published provider storage and destroys the construction-only parts of the
// account (the parsed `ProviderConfig`, the display name, the base URL and the
// duplicate API-key representations) as soon as these bytes exist.
//
// Ownership contract:
//   - `id`, `chat_url` and `auth_header_line` are owned by this struct and
//     released by `deinit` through `allocator` (the destructor metadata).
//   - `auth_header_line` is the single retained secret copy per published
//     provider (plus slot-private libcurl copies made at serving time); it is
//     zeroized before the allocator releases it.
//   - `extra_header_line` is always one of the compile-time constants in
//     `provider/account.zig` (`""` or `"anthropic-version: 2023-06-01"`); it is
//     never owned and never freed.
pub const ServingProvider = struct {
    // Destructor metadata: the allocator that compiled this account and owns
    // every byte below.
    allocator: std.mem.Allocator,
    // Owned provider account id, stable for the catalog generation. It flows
    // into `ModelTarget.provider_account_id` for telemetry attribution.
    id: []const u8,
    kind: ProviderType = .openai,
    catalog_ordinal: u32 = 0,
    // Owned sentinel-terminated upstream chat URL.
    chat_url: [:0]const u8,
    // Owned sentinel-terminated auth header line.
    auth_header_line: [:0]const u8,
    // Static per-account extra header line (e.g. "anthropic-version: 2023-06-01"),
    // appended between the auth line and `expect:` when non-empty. Not owned.
    extra_header_line: [:0]const u8 = "",
    // Wire format spoken by this provider; selects the request-preparation and
    // usage-parsing adapters.
    wire_format: WireFormat = .openai,

    pub fn deinit(self: ServingProvider) void {
        // The three owned slices are always real allocations for a published
        // provider; the guards mirror `ProviderAccount.deinit`'s rule that an
        // empty sentinel literal is never passed to the allocator.
        if (self.id.len > 0) self.allocator.free(self.id);
        if (self.chat_url.len > 0) self.allocator.free(self.chat_url);
        if (self.auth_header_line.len > 0) freeSecret(self.allocator, self.auth_header_line);
    }
};

// Runtime-ready provider account — the construction-time type.
//
// The config union preserves provider-specific fields for control-plane style
// validation and redacted views.  URL and auth data are precomputed so
// forwarding does not rebuild provider details per request. The account owns
// every byte it references (the serving struct borrows the same allocations
// during construction); `publishServing` moves exactly the serving bytes into
// the published form and leaves the account owning only the construction-only
// parts, which `deinit` then releases.
pub const ProviderAccount = struct {
    allocator: std.mem.Allocator,
    id: []const u8,
    type: ProviderType,
    name: []const u8,
    config: ProviderConfig,
    base_url: []const u8,
    chat_url: [:0]const u8,
    auth_header_line: [:0]const u8,
    serving: ServingProvider,

    pub fn deinit(self: ProviderAccount) void {
        // `publishServing` moves id/chat_url/auth_header_line out of the
        // account (leaving them as empty sentinel literals that the allocator
        // never saw), so release only the fields this account still owns.
        if (self.id.len > 0) self.allocator.free(self.id);
        if (self.name.len > 0) self.allocator.free(self.name);
        deinitConfig(self.allocator, self.config);
        if (self.base_url.len > 0) self.allocator.free(self.base_url);
        if (self.chat_url.len > 0) self.allocator.free(self.chat_url);
        if (self.auth_header_line.len > 0) freeSecret(self.allocator, self.auth_header_line);
    }

    // Move the transport-ready serving bytes out of this construction account
    // into the minimal published form, leaving the account owning only its
    // construction-only parts (name, config, base_url) so a following `deinit`
    // releases exactly those. Infallible: `extra_header_line` is a compile-time
    // constant, never copied. The account must not be used after the move.
    pub fn publishServing(self: *ProviderAccount, ordinal: u32) ServingProvider {
        const published = ServingProvider{
            .allocator = self.allocator,
            .id = self.id,
            .kind = self.type,
            .catalog_ordinal = ordinal,
            .chat_url = self.chat_url,
            .auth_header_line = self.auth_header_line,
            .extra_header_line = self.serving.extra_header_line,
            .wire_format = self.serving.wire_format,
        };
        self.id = &.{};
        self.chat_url = "";
        self.auth_header_line = "";
        self.serving = undefined;
        return published;
    }
};

pub fn deinitConfig(allocator: std.mem.Allocator, config: ProviderConfig) void {
    switch (config) {
        .openai => |openai| {
            freeSecret(allocator, openai.api_key);
            allocator.free(openai.base_url);
        },
        .openai_compatible => |compatible| {
            freeSecret(allocator, compatible.api_key);
            allocator.free(compatible.base_url);
        },
        .azure_openai => |azure| {
            freeSecret(allocator, azure.api_key);
            allocator.free(azure.resource_name);
            allocator.free(azure.deployment);
            allocator.free(azure.api_version);
        },
        .anthropic_compatible => |anthropic| {
            freeSecret(allocator, anthropic.api_key);
            allocator.free(anthropic.base_url);
        },
    }
}

// Zeroize a secret-bearing allocation before releasing it to the allocator.
// `bytes` must be owned by `allocator`. The sentinel of a `[:0]` slice is
// absorbed (like `Allocator.free`) so the full allocation — including its
// sentinel byte — is zeroized and released; a zero-length sentinel literal is
// a no-op (it may alias a static canonical address and must never reach the
// allocator).
pub fn freeSecret(allocator: std.mem.Allocator, bytes: anytype) void {
    const slice_info = @typeInfo(@TypeOf(bytes)).pointer;
    comptime std.debug.assert(slice_info.size == .slice);
    const full: []u8 = @ptrCast(@constCast(std.mem.absorbSentinel(bytes)));
    if (full.len == 0) return;
    @memset(full, 0);
    allocator.free(full);
}

test "serving provider publishes only transport-ready bytes" {
    const account = try buildFixtureAccount();
    defer account.deinit();
    const serving = account.publishServing(7);
    defer serving.deinit();
    // The published form carries the serving identity/URL/auth/protocol and the
    // destructor allocator, never the construction config, display name or base
    // URL duplicate.
    try std.testing.expectEqualStrings("published", serving.id);
    try std.testing.expectEqual(@as(u32, 7), serving.catalog_ordinal);
    try std.testing.expectEqualStrings("https://example.com/v1/chat/completions", serving.chat_url);
    try std.testing.expectEqualStrings("authorization: Bearer secret", serving.auth_header_line);
    try std.testing.expect(!@hasField(@TypeOf(serving), "config"));
    try std.testing.expect(!@hasField(@TypeOf(serving), "name"));
    try std.testing.expect(!@hasField(@TypeOf(serving), "base_url"));
    // The account now owns only its construction-only parts.
    try std.testing.expectEqual(@as(usize, 0), account.id.len);
    try std.testing.expectEqual(@as(usize, 0), account.chat_url.len);
    try std.testing.expectEqual(@as(usize, 0), account.auth_header_line.len);
}

fn buildFixtureAccount() !ProviderAccount {
    var account = ProviderAccount{
        .allocator = std.testing.allocator,
        .id = try std.testing.allocator.dupe(u8, "published"),
        .type = .openai,
        .name = try std.testing.allocator.dupe(u8, "Display Name"),
        .config = .{ .openai = .{
            .api_key = try std.testing.allocator.dupe(u8, "secret"),
            .base_url = try std.testing.allocator.dupe(u8, "https://example.com/v1"),
        } },
        .base_url = try std.testing.allocator.dupe(u8, "https://example.com/v1"),
        .chat_url = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/chat/completions", .{"https://example.com/v1"}, 0),
        .auth_header_line = try std.fmt.allocPrintSentinel(std.testing.allocator, "authorization: Bearer {s}", .{"secret"}, 0),
        .serving = undefined,
    };
    account.serving = .{
        .allocator = std.testing.allocator,
        .id = account.id,
        .kind = .openai,
        .chat_url = account.chat_url,
        .auth_header_line = account.auth_header_line,
        .wire_format = .openai,
    };
    return account;
}
