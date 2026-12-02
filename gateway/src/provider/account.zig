const std = @import("std");
const types = @import("types.zig");

pub const ProviderType = types.ProviderType;
pub const ProviderConfig = types.ProviderConfig;
pub const ProviderAccount = types.ProviderAccount;
pub const ServingProvider = types.ServingProvider;
pub const WireFormat = types.WireFormat;
pub const ClientProtocol = types.ClientProtocol;
pub const UpstreamProtocol = types.UpstreamProtocol;
pub const validateCompatibility = types.validateCompatibility;
pub const upstreamProtocolOf = types.upstreamProtocolOf;
pub const upstreamProtocolOfClient = types.upstreamProtocolOfClient;
pub const ProviderCacheId = types.ProviderCacheId;

// Provider configuration arrives as a JSON object in the runtime snapshot. It
// is parsed and validated once while building CatalogBuilder; forwarding must
// use the typed, precomputed ProviderAccount and never parse JSON on the
// request path.
pub fn parseType(value: []const u8) !ProviderType {
    if (std.mem.eql(u8, value, "openai")) return .openai;
    if (std.mem.eql(u8, value, "openai_compatible")) return .openai_compatible;
    if (std.mem.eql(u8, value, "azure_openai")) return .azure_openai;
    if (std.mem.eql(u8, value, "anthropic_compatible")) return .anthropic_compatible;
    return error.UnsupportedProviderType;
}

fn wireFormatOf(provider_type: ProviderType) WireFormat {
    return switch (provider_type) {
        .openai, .openai_compatible, .azure_openai => .openai,
        .anthropic_compatible => .anthropic,
    };
}

fn extraHeaderLine(provider_type: ProviderType) [:0]const u8 {
    return switch (provider_type) {
        .anthropic_compatible => "anthropic-version: 2023-06-01",
        else => "",
    };
}

pub fn buildAccount(allocator: std.mem.Allocator, id: []const u8, type_text: []const u8, name: []const u8, config_json: []const u8) !ProviderAccount {
    const provider_type = try parseType(type_text);
    const config = try parseConfig(allocator, provider_type, config_json);
    errdefer types.deinitConfig(allocator, config);

    const owned_id = try allocator.dupe(u8, id);
    errdefer allocator.free(owned_id);
    const owned_name = try allocator.dupe(u8, name);
    errdefer allocator.free(owned_name);
    const base_url = try buildBaseUrl(allocator, config);
    errdefer allocator.free(base_url);
    const chat_url = try buildChatUrl(allocator, base_url, config);
    errdefer allocator.free(chat_url);
    const auth_header_line = try buildAuthHeaderLine(allocator, provider_type, config);
    errdefer types.freeSecret(allocator, auth_header_line);
    const wire_format = wireFormatOf(provider_type);
    const extra_header = extraHeaderLine(provider_type);

    return .{
        .allocator = allocator,
        .id = owned_id,
        .type = provider_type,
        .name = owned_name,
        .config = config,
        .base_url = base_url,
        .chat_url = chat_url,
        .auth_header_line = auth_header_line,
        .serving = .{
            .allocator = allocator,
            .id = owned_id,
            .chat_url = chat_url,
            .auth_header_line = auth_header_line,
            .extra_header_line = extra_header,
            .wire_format = wire_format,
        },
    };
}

fn buildChatUrl(allocator: std.mem.Allocator, base_url: []const u8, config: ProviderConfig) ![:0]const u8 {
    const separator = if (std.mem.endsWith(u8, base_url, "/")) "" else "/";
    return switch (config) {
        .azure_openai => |azure| std.fmt.allocPrintSentinel(allocator, "{s}{s}chat/completions?api-version={s}", .{ base_url, separator, azure.api_version }, 0),
        .anthropic_compatible => std.fmt.allocPrintSentinel(allocator, "{s}{s}v1/messages", .{ base_url, separator }, 0),
        else => std.fmt.allocPrintSentinel(allocator, "{s}{s}chat/completions", .{ base_url, separator }, 0),
    };
}

fn parseConfig(allocator: std.mem.Allocator, provider_type: ProviderType, config_json: []const u8) !ProviderConfig {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, config_json, .{});
    defer parsed.deinit();

    if (parsed.value != .object) return error.InvalidProviderConfig;
    const object = parsed.value.object;

    switch (provider_type) {
        .openai, .openai_compatible, .anthropic_compatible => {
            if (object.count() != 2) return error.InvalidProviderConfig;
            const api_key = try dupeRequiredString(allocator, object, "api_key");
            errdefer types.freeSecret(allocator, api_key);
            // curl_slist_append receives a complete header line. Reject every
            // control byte here: NUL would truncate the C string, while CR/LF
            // (and other controls) can turn one configured secret into headers.
            try validateHeaderValue(api_key);
            const base_url = try dupeRequiredString(allocator, object, "base_url");
            errdefer allocator.free(base_url);
            try validateBaseUrl(base_url);
            const config = types.OpenAIConfig{ .api_key = api_key, .base_url = base_url };
            return switch (provider_type) {
                .openai => .{ .openai = config },
                .openai_compatible => .{ .openai_compatible = config },
                .anthropic_compatible => .{ .anthropic_compatible = .{
                    .api_key = config.api_key,
                    .base_url = config.base_url,
                } },
                .azure_openai => unreachable,
            };
        },
        .azure_openai => {
            if (object.count() != 4) return error.InvalidProviderConfig;
            const api_key = try dupeRequiredString(allocator, object, "api_key");
            errdefer types.freeSecret(allocator, api_key);
            try validateHeaderValue(api_key);
            const resource_name = try dupeRequiredString(allocator, object, "resource_name");
            errdefer allocator.free(resource_name);
            try validateAzureResource(resource_name);
            const deployment = try dupeRequiredString(allocator, object, "deployment");
            errdefer allocator.free(deployment);
            try validateAzurePathComponent(deployment);
            const api_version = try dupeRequiredString(allocator, object, "api_version");
            errdefer allocator.free(api_version);
            try validateAzureQueryComponent(api_version);
            return .{ .azure_openai = .{
                .api_key = api_key,
                .resource_name = resource_name,
                .deployment = deployment,
                .api_version = api_version,
            } };
        },
    }
}

fn dupeRequiredString(allocator: std.mem.Allocator, object: std.json.ObjectMap, key: []const u8) ![]const u8 {
    const value = object.get(key) orelse return error.InvalidProviderConfig;
    if (value != .string or value.string.len == 0) return error.InvalidProviderConfig;
    return allocator.dupe(u8, value.string);
}

fn validateHeaderValue(value: []const u8) !void {
    for (value) |byte| if (std.ascii.isControl(byte)) return error.InvalidProviderConfig;
}

fn validateBaseUrl(value: []const u8) !void {
    // This value later becomes CURLOPT_URL without another parsing boundary.
    // Keep the accepted form narrow: one absolute HTTP(S) origin/path, with no
    // userinfo, query or fragment for our appended chat/completions suffix.
    for (value) |byte| {
        if (byte <= ' ' or byte == 0x7f or byte >= 0x80) return error.InvalidProviderConfig;
    }
    try validatePercentEncoding(value);

    const uri = std.Uri.parse(value) catch return error.InvalidProviderConfig;
    if (!std.mem.eql(u8, uri.scheme, "http") and !std.mem.eql(u8, uri.scheme, "https")) return error.InvalidProviderConfig;
    if (uri.host == null or uri.user != null or uri.password != null or uri.query != null or uri.fragment != null) return error.InvalidProviderConfig;
}

fn validatePercentEncoding(value: []const u8) !void {
    var index: usize = 0;
    while (index < value.len) : (index += 1) {
        if (value[index] != '%') continue;
        if (value.len - index < 3) return error.InvalidProviderConfig;
        const decoded = std.fmt.parseUnsigned(u8, value[index + 1 .. index + 3], 16) catch return error.InvalidProviderConfig;
        // Encoded controls are not C-string terminators in our process, but
        // providers and proxies may decode them before parsing the request URL.
        if (std.ascii.isControl(decoded)) return error.InvalidProviderConfig;
        index += 2;
    }
}

fn validateAzureResource(value: []const u8) !void {
    if (value.len > 63 or !std.ascii.isAlphanumeric(value[0]) or !std.ascii.isAlphanumeric(value[value.len - 1])) return error.InvalidProviderConfig;
    for (value) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-') return error.InvalidProviderConfig;
    }
}

fn validateAzurePathComponent(value: []const u8) !void {
    // Deployment is inserted as exactly one path segment. Percent, slash and
    // dot-only segments are rejected rather than relying on URL normalization.
    if (std.mem.eql(u8, value, ".") or std.mem.eql(u8, value, "..")) return error.InvalidProviderConfig;
    try validateUnreserved(value);
}

fn validateAzureQueryComponent(value: []const u8) !void {
    // API versions are opaque to the gateway, but must remain one unescaped
    // query value; '&', '#', '=' and '%' would change that structure.
    try validateUnreserved(value);
}

fn validateUnreserved(value: []const u8) !void {
    for (value) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '.' and byte != '_' and byte != '~') return error.InvalidProviderConfig;
    }
}

fn buildBaseUrl(allocator: std.mem.Allocator, config: ProviderConfig) ![]const u8 {
    return switch (config) {
        .openai => |openai| allocator.dupe(u8, openai.base_url),
        .openai_compatible => |compatible| allocator.dupe(u8, compatible.base_url),
        .anthropic_compatible => |anthropic| allocator.dupe(u8, anthropic.base_url),
        .azure_openai => |azure| std.fmt.allocPrint(
            allocator,
            "https://{s}.openai.azure.com/openai/deployments/{s}",
            .{ azure.resource_name, azure.deployment },
        ),
    };
}

fn buildAuthHeaderLine(allocator: std.mem.Allocator, provider_type: ProviderType, config: ProviderConfig) ![:0]const u8 {
    return switch (config) {
        .openai => |openai| std.fmt.allocPrintSentinel(allocator, "authorization: Bearer {s}", .{openai.api_key}, 0),
        .openai_compatible => |compatible| std.fmt.allocPrintSentinel(allocator, "authorization: Bearer {s}", .{compatible.api_key}, 0),
        .anthropic_compatible => |anthropic| std.fmt.allocPrintSentinel(allocator, "x-api-key: {s}", .{anthropic.api_key}, 0),
        .azure_openai => |azure| blk: {
            std.debug.assert(provider_type == .azure_openai);
            break :blk std.fmt.allocPrintSentinel(allocator, "api-key: {s}", .{azure.api_key}, 0);
        },
    };
}
