const std = @import("std");
const provider = @import("kosmoy-gateway-provider");
const model_status = @import("model_status.zig");

pub const ProviderType = provider.ProviderType;
pub const ProviderConfig = provider.ProviderConfig;
pub const ProviderAccount = provider.ProviderAccount;
pub const ServingProvider = provider.ServingProvider;
pub const WireFormat = provider.WireFormat;
pub const ClientProtocol = provider.ClientProtocol;
pub const UpstreamProtocol = provider.UpstreamProtocol;
pub const validateCompatibility = provider.validateCompatibility;
pub const upstreamProtocolOf = provider.upstreamProtocolOf;
pub const upstreamProtocolOfClient = provider.upstreamProtocolOfClient;
pub const ProviderCacheId = provider.ProviderCacheId;
pub const ModelStatus = model_status.ModelStatus;
pub const ModelStatusRegistry = model_status.ModelStatusRegistry;
pub const max_model_remotes = model_status.max_model_remotes;
pub const max_total_model_remotes = model_status.max_total_model_remotes;
pub const max_model_remote_position = 32767;

pub const max_model_name_bytes = 1024;
pub const max_provider_accounts = 4096;
// Total MCP servers per compiled catalog generation. A snapshot with more
// servers is rejected as a whole at startup or reload; the catalog is never
// partially published.
pub const max_mcp_servers = 4096;
// MCP server names are single URL path segments plus the `x-mcp-servers`
// header value; 256 mirrors the gateway/credential name bounds.
pub const max_mcp_name_bytes = 256;
// An MCP auth header line delivered in the runtime snapshot is at most 1024
// bytes, the same bound the control plane enforces on the stored header.
pub const max_mcp_auth_line_bytes = 1024;

pub const ModelRoute = struct {
    name: []const u8,
    remotes: []const ModelRemoteRoute,
    evaluator: ?ModelEvaluator = null,
};

pub const ModelRemoteRoute = struct {
    id: []const u8,
    provider_account_id: []const u8,
    upstream_model: []const u8,
    position: u16,
    api_surface: []const u8,
    usage_dialect: []const u8,
    pricing_calculator: []const u8,
};

pub const ModelEvaluator = union(enum) {
    priority,
    quota_fallback: struct { probe_after_seconds: u32 },
    latency,
};

pub const CompiledModelRemote = struct {
    id: []const u8,
    upstream_model: []const u8,
    provider: *const ServingProvider,
    position: u16,
    status_handle: model_status.StatusHandle,
    api_surface: []const u8,
    usage_dialect: []const u8,
    pricing_calculator: []const u8,

    pub fn status(self: *const CompiledModelRemote) *ModelStatus {
        return self.status_handle.get();
    }
};

fn modelRemoteLessThan(_: void, left: CompiledModelRemote, right: CompiledModelRemote) bool {
    if (left.position != right.position) return left.position < right.position;
    return std.mem.order(u8, left.id, right.id) == .lt;
}

fn validateTelemetryCombination(provider_kind: ProviderType, protocol: UpstreamProtocol, api_surface: []const u8, usage_dialect: []const u8, pricing_calculator: []const u8) !void {
    const valid = switch (protocol) {
        .openai_chat => provider_kind != .anthropic_compatible and
            std.mem.eql(u8, api_surface, "openai_chat") and
            std.mem.eql(u8, usage_dialect, pricing_calculator) and
            (std.mem.eql(u8, usage_dialect, "openai_chat.v1") or
                std.mem.eql(u8, usage_dialect, "deepseek_chat.v1") or
                std.mem.eql(u8, usage_dialect, "openrouter_chat.v1")),
        .anthropic_messages => provider_kind == .anthropic_compatible and
            std.mem.eql(u8, api_surface, "anthropic_messages") and
            std.mem.eql(u8, usage_dialect, "anthropic_messages.v1") and
            std.mem.eql(u8, pricing_calculator, "anthropic_messages.v1"),
        .mcp_streamable_http => false,
    };
    if (!valid) return error.InvalidTelemetryCombination;
}

test "telemetry combinations match the backend identity matrix" {
    const openai_dialects = [_][]const u8{ "openai_chat.v1", "deepseek_chat.v1", "openrouter_chat.v1" };
    inline for (.{ ProviderType.openai, .openai_compatible, .azure_openai }) |kind| {
        for (openai_dialects) |dialect| try validateTelemetryCombination(kind, .openai_chat, "openai_chat", dialect, dialect);
    }
    try validateTelemetryCombination(.anthropic_compatible, .anthropic_messages, "anthropic_messages", "anthropic_messages.v1", "anthropic_messages.v1");
    try std.testing.expectError(error.InvalidTelemetryCombination, validateTelemetryCombination(.openai, .openai_chat, "openai_chat", "openrouter_chat.v1", "openai_chat.v1"));
    try std.testing.expectError(error.InvalidTelemetryCombination, validateTelemetryCombination(.anthropic_compatible, .anthropic_messages, "anthropic_messages", "openai_chat.v1", "openai_chat.v1"));
    try std.testing.expectError(error.InvalidTelemetryCombination, validateTelemetryCombination(.anthropic_compatible, .openai_chat, "openai_chat", "openai_chat.v1", "openai_chat.v1"));
}

// One evaluator decision. `holds_probe` is true when this selection
// CAS-reserved the remote's single probe: the request then owns the
// reservation and must release it exactly once, whether it completes or is
// disposed of before reaching the transport.
pub const RemoteSelection = struct {
    remote: *const CompiledModelRemote,
    holds_probe: bool = false,
};

pub const CompiledModel = struct {
    name: []const u8,
    remotes: []CompiledModelRemote,
    evaluator: ModelEvaluator,

    pub fn selectRemote(self: *const CompiledModel, now: i64) RemoteSelection {
        std.debug.assert(self.remotes.len > 0);
        return switch (self.evaluator) {
            .priority => self.selectPriority(now),
            .quota_fallback => |config| self.selectQuotaFallback(now, config.probe_after_seconds),
            .latency => self.selectLatency(now),
        };
    }

    // Priority and quota fallback differ only in the quota probe interval:
    // the first usable remote in order wins, and an unusable remote ahead of
    // it takes its due recovery probe.
    fn selectPriority(self: *const CompiledModel, now: i64) RemoteSelection {
        return self.selectInOrder(now, model_status.recovery_probe_after_seconds);
    }

    fn selectQuotaFallback(self: *const CompiledModel, now: i64, probe_after_seconds: u32) RemoteSelection {
        return self.selectInOrder(now, probe_after_seconds);
    }

    fn selectInOrder(self: *const CompiledModel, now: i64, quota_probe_after_seconds: u32) RemoteSelection {
        for (self.remotes) |*remote| {
            const status = remote.status();
            if (status.usable()) return .{ .remote = remote };
            if (status.reserveRecoveryProbe(now, quota_probe_after_seconds)) return .{ .remote = remote, .holds_probe = true };
        }
        return .{ .remote = &self.remotes[0] };
    }

    // Recovery probes first, then exploration: a usable remote without a
    // measurement takes one request at a time (its probe) until a 2xx
    // measures it; after an error response it is retried only once the
    // recovery cooldown elapsed. Otherwise the usable remote with the lowest
    // smoothed time to first byte wins, with the first usable remote (or the
    // first remote) as the stable fallback. An unmeasured remote never wins.
    fn selectLatency(self: *const CompiledModel, now: i64) RemoteSelection {
        var fallback: ?*const CompiledModelRemote = null;
        var best: ?*const CompiledModelRemote = null;
        var best_latency: u64 = std.math.maxInt(u64);
        for (self.remotes) |*remote| if (remote.status().reserveRecoveryProbe(now, model_status.recovery_probe_after_seconds)) return .{ .remote = remote, .holds_probe = true };
        for (self.remotes) |*remote| {
            const status = remote.status();
            if (!status.usable()) continue;
            if (fallback == null) fallback = remote;
            const latency = status.latency_us.load(.acquire);
            if (latency == 0) {
                if (status.reserveLatencyProbe(now)) return .{ .remote = remote, .holds_probe = true };
                continue;
            }
            if (latency < best_latency) {
                best = remote;
                best_latency = latency;
            }
        }
        return .{ .remote = best orelse fallback orelse &self.remotes[0] };
    }
};

// Durable MCP server definition fed to `CatalogBuilder.addMcp`.
pub const McpRoute = struct {
    name: []const u8,
    upstream_url: []const u8,
    auth_header_line: []const u8,
};

// A compiled MCP server in the immutable catalog. `upstream_url` and
// `auth_header_line` are sentinel-terminated owned dups; serving borrows them
// for the whole transfer because `runtime_handle` retains the exact generation.
pub const CompiledMcp = struct {
    name: []const u8,
    upstream_url: [:0]const u8,
    auth_header_line: [:0]const u8,
    catalog_ordinal: u32 = 0,
};

// ---------------------------------------------------------------------------
// Typed upstream concepts. These are narrow, named shapes that replace
// overloaded generic fields; they never form a broad model|mcp|agent taxonomy,
// and `ProviderType` remains a provider *dialect* only.
// ---------------------------------------------------------------------------

// The compiled serving shape of a model target: the exact pieces the transport
// needs, pre-resolved from the provider at compile time. All slices are
// borrowed from the retained catalog generation (the prepared request's
// `runtime_handle` keeps it alive for the whole transfer).
pub const ModelTarget = struct {
    url: [:0]const u8,
    auth_header_line: [:0]const u8,
    extra_header_line: [:0]const u8 = "",
    upstream_protocol: UpstreamProtocol,
    provider_ordinal: u32,
    model_name: []const u8,
    provider_account_id: []const u8,
    remote_id: []const u8 = "",
    provider_kind: ProviderType = .openai,
    api_surface: []const u8 = "openai_chat",
    usage_dialect: []const u8 = "openai_chat.v1",
    pricing_calculator: []const u8 = "openai_chat.v1",
    status: ?*ModelStatus = null,
};

// The compiled serving shape of an MCP target. `upstream_protocol` is fixed to
// Streamable HTTP by construction; `catalog_ordinal` drives the per-request
// cache key.
pub const McpTarget = struct {
    url: [:0]const u8,
    auth_header_line: [:0]const u8,
    upstream_protocol: UpstreamProtocol = .mcp_streamable_http,
    catalog_ordinal: u32,
    mcp_server_name: []const u8,
};

// One compiled upstream destination for a request: a model target or an MCP
// target, never both, never an overloaded URL-bearing struct. The transport
// switches on this union exactly once per configuration concern.
pub const CompiledUpstreamTarget = union(enum) {
    model: ModelTarget,
    mcp: McpTarget,

    pub fn upstreamProtocol(self: CompiledUpstreamTarget) UpstreamProtocol {
        return switch (self) {
            .model => |target| target.upstream_protocol,
            .mcp => |target| target.upstream_protocol,
        };
    }
};

test "compiled upstream target exposes its typed protocol exhaustively" {
    const target = CompiledUpstreamTarget{ .model = .{
        .url = "http://127.0.0.1/v1",
        .auth_header_line = "authorization: test",
        .upstream_protocol = .openai_chat,
        .provider_ordinal = 0,
        .model_name = "model",
        .provider_account_id = "provider",
    } };
    try std.testing.expectEqual(UpstreamProtocol.openai_chat, target.upstreamProtocol());
    try std.testing.expect(validateCompatibility(.openai_chat, target.upstreamProtocol()));
    try std.testing.expect(!validateCompatibility(.anthropic_messages, target.upstreamProtocol()));
    const mcp_target = CompiledUpstreamTarget{ .mcp = .{
        .url = "http://127.0.0.1/mcp",
        .auth_header_line = "",
        .catalog_ordinal = 1,
        .mcp_server_name = "tools",
    } };
    try std.testing.expectEqual(UpstreamProtocol.mcp_streamable_http, mcp_target.upstreamProtocol());
    try std.testing.expect(validateCompatibility(.mcp_jsonrpc, mcp_target.upstreamProtocol()));
}

const ModelIndex = std.StringHashMapUnmanaged(usize);
const McpIndex = std.StringHashMapUnmanaged(usize);

const CatalogStorage = struct {
    allocator: std.mem.Allocator,
    // Minimal published serving storage: the transport-ready bytes only.
    // Construction-only parts of each provider account (parsed config, display
    // name, base URL, duplicate API-key representations) are destroyed at
    // `finish`; each entry retains exactly one zeroizable secret copy (its
    // auth header line) plus the destructor allocator.
    providers: []ServingProvider,
    models: []CompiledModel,
    model_by_name: ModelIndex,
    mcps: []CompiledMcp,
    mcp_by_name: McpIndex,
    owned_status_registry: ?*ModelStatusRegistry = null,

    fn deinit(self: *CatalogStorage) void {
        self.model_by_name.deinit(self.allocator);
        for (self.models) |model| {
            self.allocator.free(model.name);
            for (model.remotes) |remote| {
                remote.status_handle.deinit();
                self.allocator.free(remote.id);
                self.allocator.free(remote.upstream_model);
                self.allocator.free(remote.api_surface);
                self.allocator.free(remote.usage_dialect);
                self.allocator.free(remote.pricing_calculator);
            }
            self.allocator.free(model.remotes);
        }
        self.allocator.free(self.models);
        self.mcp_by_name.deinit(self.allocator);
        for (self.mcps) |mcp| {
            self.allocator.free(mcp.name);
            self.allocator.free(mcp.upstream_url);
            self.allocator.free(mcp.auth_header_line);
        }
        self.allocator.free(self.mcps);
        if (self.owned_status_registry) |registry| {
            registry.deinit();
            self.allocator.destroy(registry);
        }
        for (self.providers) |provider_account| provider_account.deinit();
        self.allocator.free(self.providers);
    }
};

// Catalog is immutable after CatalogBuilder.finish. Its opaque representation
// prevents serving consumers from reaching the mutable maps and storage that
// establish provider/model pointer stability.
pub const Catalog = opaque {
    pub fn destroy(self: *Catalog) void {
        const storage = catalogStorage(self);
        const allocator = storage.allocator;
        storage.deinit();
        allocator.destroy(storage);
    }

    pub fn resolveRoute(self: *const Catalog, name: []const u8) ?*const CompiledModel {
        const storage = catalogStorageConst(self);
        const index = storage.model_by_name.get(name) orelse return null;
        return &storage.models[index];
    }

    pub fn resolveMcp(self: *const Catalog, name: []const u8) ?*const CompiledMcp {
        const storage = catalogStorageConst(self);
        const index = storage.mcp_by_name.get(name) orelse return null;
        return &storage.mcps[index];
    }

    pub fn providerCount(self: *const Catalog) usize {
        return catalogStorageConst(self).providers.len;
    }

    pub fn modelCount(self: *const Catalog) usize {
        return catalogStorageConst(self).models.len;
    }

    pub fn models(self: *const Catalog) []const CompiledModel {
        return catalogStorageConst(self).models;
    }

    pub fn mcpCount(self: *const Catalog) usize {
        return catalogStorageConst(self).mcps.len;
    }

    pub fn mcps(self: *const Catalog) []const CompiledMcp {
        return catalogStorageConst(self).mcps;
    }
};

// CatalogBuilder is opaque so construction callers cannot reach movable lists,
// owning allocations, or phase state before publication.
pub const CatalogBuilder = opaque {
    pub fn init(allocator: std.mem.Allocator) !*CatalogBuilder {
        const registry = try allocator.create(ModelStatusRegistry);
        registry.* = ModelStatusRegistry.init(allocator);
        errdefer allocator.destroy(registry);
        const builder = try initWithStatusRegistry(allocator, registry);
        builderStorage(builder).owned_status_registry = registry;
        return builder;
    }

    pub fn initWithStatusRegistry(allocator: std.mem.Allocator, registry: *ModelStatusRegistry) !*CatalogBuilder {
        const storage = try allocator.create(BuilderStorage);
        errdefer allocator.destroy(storage);
        storage.* = try BuilderStorage.init(allocator, registry);
        return @ptrCast(storage);
    }

    pub fn deinit(self: *CatalogBuilder) void {
        const storage = builderStorage(self);
        const allocator = storage.allocator;
        storage.deinit();
        allocator.destroy(storage);
    }

    // Consumes account on success and every error.
    pub fn addProvider(self: *CatalogBuilder, account: ProviderAccount) !void {
        return builderStorage(self).addProvider(account);
    }

    pub fn addModel(self: *CatalogBuilder, model: ModelRoute) !void {
        return builderStorage(self).addModel(model);
    }

    pub fn addMcp(self: *CatalogBuilder, mcp: McpRoute) !void {
        return builderStorage(self).addMcp(mcp);
    }

    pub fn finish(self: *CatalogBuilder) !*Catalog {
        return builderStorage(self).finish();
    }
};

// Typestate-like construction phase. The phase replaces the boolean soup
// (`providers_finalized`, `provider_index_ready`, `models_finalized`,
// `mcps_finalized`, `finished`): each phase permits exactly one set of calls and
// the provider finalization transition happens once.
const Phase = enum {
    // Only `addProvider` (and `addMcp`, which does not depend on providers) is
    // legal. The first `addModel` — or `finish` — finalizes the provider slice
    // and transitions to `collecting_assets` exactly once.
    collecting_providers,
    // Providers are frozen and indexed; `addModel` and `addMcp` accumulate
    // assets. `addProvider` is rejected with
    // `ProvidersAlreadyFinalized`.
    collecting_assets,
    // The catalog is published; the builder is inert and every call is rejected
    // with `CatalogBuilderFinished`.
    finished,
};

const BuilderStorage = struct {
    allocator: std.mem.Allocator,
    status_registry: *ModelStatusRegistry,
    owned_status_registry: ?*ModelStatusRegistry = null,
    phase: Phase = .collecting_providers,
    provider_builder: std.ArrayList(ProviderAccount) = .empty,
    // The finalized provider slice. `provider_by_id` maps account ids to the
    // accounts in this slice, whose addresses are stable until the infallible
    // publish at `finish`.
    providers: []ProviderAccount = &.{},
    provider_by_id: std.StringHashMapUnmanaged(*const ProviderAccount) = .empty,
    model_builder: std.ArrayList(CompiledModel) = .empty,
    model_by_name: ModelIndex = .empty,
    mcp_builder: std.ArrayList(CompiledMcp) = .empty,
    mcp_by_name: McpIndex = .empty,

    fn init(allocator: std.mem.Allocator, status_registry: *ModelStatusRegistry) !BuilderStorage {
        var storage = BuilderStorage{ .allocator = allocator, .status_registry = status_registry };
        // Construction maps preallocate at their canonical maxima (providers
        // and MCP servers both capped at 4096 per catalog generation) with
        // checked capacity, so provider finalization and MCP collection never
        // rehash mid-build. The model-name index has no canonical maximum and
        // grows on demand.
        try storage.provider_by_id.ensureTotalCapacity(allocator, max_provider_accounts);
        errdefer storage.provider_by_id.deinit(allocator);
        try storage.mcp_by_name.ensureTotalCapacity(allocator, max_mcp_servers);
        return storage;
    }

    // Free whichever container currently owns each asset family. Exactly one of
    // the builder list or the moved provider slice owns the items at any time
    // (`toOwnedSlice` empties its source list only on success; the finished
    // builder has emptied every container), so running both loops is safe: the
    // empty side contributes nothing.
    fn deinit(self: *BuilderStorage) void {
        self.model_by_name.deinit(self.allocator);
        for (self.model_builder.items) |model| {
            self.allocator.free(model.name);
            for (model.remotes) |remote| {
                remote.status_handle.deinit();
                self.allocator.free(remote.id);
                self.allocator.free(remote.upstream_model);
                self.allocator.free(remote.api_surface);
                self.allocator.free(remote.usage_dialect);
                self.allocator.free(remote.pricing_calculator);
            }
            self.allocator.free(model.remotes);
        }
        self.model_builder.deinit(self.allocator);
        self.provider_by_id.deinit(self.allocator);
        self.mcp_by_name.deinit(self.allocator);
        for (self.mcp_builder.items) |mcp| {
            self.allocator.free(mcp.name);
            self.allocator.free(mcp.upstream_url);
            self.allocator.free(mcp.auth_header_line);
        }
        self.mcp_builder.deinit(self.allocator);
        for (self.providers) |account| account.deinit();
        self.allocator.free(self.providers);
        for (self.provider_builder.items) |account| account.deinit();
        self.provider_builder.deinit(self.allocator);
        if (self.owned_status_registry) |registry| {
            registry.deinit();
            self.allocator.destroy(registry);
            self.owned_status_registry = null;
        }
        self.phase = .finished;
    }

    fn addProvider(self: *BuilderStorage, account: ProviderAccount) !void {
        errdefer account.deinit();
        switch (self.phase) {
            .finished => return error.CatalogBuilderFinished,
            .collecting_assets => return error.ProvidersAlreadyFinalized,
            .collecting_providers => {},
        }
        if (self.provider_builder.items.len >= max_provider_accounts) return error.TooManyProviderAccounts;
        for (self.provider_builder.items) |existing| {
            if (std.mem.eql(u8, existing.id, account.id)) return error.DuplicateProviderAccount;
        }
        try self.provider_builder.append(self.allocator, account);
    }

    fn addModel(self: *BuilderStorage, model: ModelRoute) !void {
        if (self.phase == .finished) return error.CatalogBuilderFinished;
        try self.finalizeProviders();
        if (model.name.len > max_model_name_bytes or !std.unicode.utf8ValidateSlice(model.name)) return error.ModelNameTooLong;
        const route_count = model.remotes.len;
        if (route_count == 0) return error.ModelRequiresRemote;
        if (route_count > max_model_remotes or self.totalRemoteCount() + route_count > max_total_model_remotes) return error.TooManyModelRemotes;

        const owned_name = try self.allocator.dupe(u8, model.name);
        errdefer self.allocator.free(owned_name);
        const remotes = try self.allocator.alloc(CompiledModelRemote, route_count);
        var built: usize = 0;
        errdefer {
            for (remotes[0..built]) |remote| {
                remote.status_handle.deinit();
                self.allocator.free(remote.id);
                self.allocator.free(remote.upstream_model);
                self.allocator.free(remote.api_surface);
                self.allocator.free(remote.usage_dialect);
                self.allocator.free(remote.pricing_calculator);
            }
            self.allocator.free(remotes);
        }
        var protocol: ?UpstreamProtocol = null;
        while (built < route_count) : (built += 1) {
            const route = model.remotes[built];
            if (route.position > max_model_remote_position) return error.InvalidModelRemotePosition;
            if (route.id.len == 0) return error.InvalidModelRemote;
            if (route.upstream_model.len > max_model_name_bytes) return error.ModelNameTooLong;
            if (!std.unicode.utf8ValidateSlice(route.upstream_model)) return error.InvalidModelNameEncoding;
            const account = self.provider_by_id.get(route.provider_account_id) orelse return error.UnknownProviderAccount;
            const current_protocol = upstreamProtocolOf(account.serving.wire_format);
            if (protocol) |expected| {
                if (expected != current_protocol) return error.MixedModelProtocols;
            } else protocol = current_protocol;
            try validateTelemetryCombination(account.type, current_protocol, route.api_surface, route.usage_dialect, route.pricing_calculator);
            for (remotes[0..built]) |existing| if (std.mem.eql(u8, existing.id, route.id)) return error.DuplicateModelRemote;
            const owned_id = try self.allocator.dupe(u8, route.id);
            const owned_upstream = self.allocator.dupe(u8, route.upstream_model) catch |err| {
                self.allocator.free(owned_id);
                return err;
            };
            const owned_surface = self.allocator.dupe(u8, route.api_surface) catch |err| {
                self.allocator.free(owned_upstream);
                self.allocator.free(owned_id);
                return err;
            };
            const owned_dialect = self.allocator.dupe(u8, route.usage_dialect) catch |err| {
                self.allocator.free(owned_surface);
                self.allocator.free(owned_upstream);
                self.allocator.free(owned_id);
                return err;
            };
            const owned_calculator = self.allocator.dupe(u8, route.pricing_calculator) catch |err| {
                self.allocator.free(owned_dialect);
                self.allocator.free(owned_surface);
                self.allocator.free(owned_upstream);
                self.allocator.free(owned_id);
                return err;
            };
            const status_handle = self.status_registry.getOrCreate(route.id, route.provider_account_id, route.upstream_model) catch |err| {
                self.allocator.free(owned_calculator);
                self.allocator.free(owned_dialect);
                self.allocator.free(owned_surface);
                self.allocator.free(owned_upstream);
                self.allocator.free(owned_id);
                return err;
            };
            remotes[built] = .{ .id = owned_id, .upstream_model = owned_upstream, .provider = &account.serving, .position = route.position, .status_handle = status_handle, .api_surface = owned_surface, .usage_dialect = owned_dialect, .pricing_calculator = owned_calculator };
        }
        std.mem.sort(CompiledModelRemote, remotes, {}, modelRemoteLessThan);

        const entry = try self.model_by_name.getOrPut(self.allocator, owned_name);
        if (entry.found_existing) return error.DuplicateModel;
        errdefer _ = self.model_by_name.remove(owned_name);
        const index = self.model_builder.items.len;
        try self.model_builder.append(self.allocator, .{
            .name = owned_name,
            .remotes = remotes,
            .evaluator = model.evaluator orelse .priority,
        });
        entry.value_ptr.* = index;
    }

    fn totalRemoteCount(self: *const BuilderStorage) usize {
        var total: usize = 0;
        for (self.model_builder.items) |model| total += model.remotes.len;
        return total;
    }

    // Compile one MCP server route. The name stays a single URL path segment
    // (no `?`/`#`/`/`); the URL and auth line are validated and duplicated
    // sentinel-terminated exactly like provider chat URLs.
    fn addMcp(self: *BuilderStorage, mcp: McpRoute) !void {
        if (self.phase == .finished) return error.CatalogBuilderFinished;
        if (mcp.name.len == 0 or mcp.name.len > max_mcp_name_bytes) return error.McpNameTooLong;
        if (!std.unicode.utf8ValidateSlice(mcp.name)) return error.InvalidMcpNameEncoding;
        // Reject separators so the name stays one path segment and one header
        // value; `%`-encoded names are matched byte-for-byte, so any encoding
        // of a separator is not decoded and needs no explicit rejection.
        for (mcp.name) |byte| {
            if (byte == '/' or byte == '?' or byte == '#') return error.InvalidMcpNameEncoding;
            if (std.ascii.isControl(byte)) return error.InvalidMcpNameEncoding;
        }
        try validateMcpUrl(mcp.upstream_url);
        try validateAuthHeaderLine(mcp.auth_header_line);

        const owned_name = try self.allocator.dupe(u8, mcp.name);
        errdefer self.allocator.free(owned_name);
        const owned_url = try std.fmt.allocPrintSentinel(self.allocator, "{s}", .{mcp.upstream_url}, 0);
        errdefer self.allocator.free(owned_url);
        const owned_auth = try std.fmt.allocPrintSentinel(self.allocator, "{s}", .{mcp.auth_header_line}, 0);
        errdefer self.allocator.free(owned_auth);

        const entry = try self.mcp_by_name.getOrPut(self.allocator, owned_name);
        if (entry.found_existing) return error.DuplicateMcp;
        errdefer _ = self.mcp_by_name.remove(owned_name);
        if (self.mcp_builder.items.len >= max_mcp_servers) return error.TooManyMcpServers;
        const index = self.mcp_builder.items.len;
        try self.mcp_builder.append(self.allocator, .{
            .name = owned_name,
            .upstream_url = owned_url,
            .auth_header_line = owned_auth,
        });
        entry.value_ptr.* = index;
    }

    // On success all construction ownership moves to the returned Catalog and
    // this builder becomes inert. On error the builder remains valid and owning.
    //
    // Every fallible allocation runs before the commit section mutates any
    // construction state, so a failed finish leaves the builder exactly in its
    // current phase (retry-safe) and `deinit` always frees whichever container
    // owns each asset family. The commit itself is infallible: it moves only
    // `ServingProvider` into the published storage, destroys the construction-
    // only parts of every account as soon as their serving bytes exist, and
    // re-points the compiled models at the published slice (each serving
    // struct's `catalog_ordinal` is the dense provider index assigned at
    // finalization).
    fn finish(self: *BuilderStorage) !*Catalog {
        if (self.phase == .finished) return error.CatalogBuilderFinished;
        if (self.phase == .collecting_providers) try self.finalizeProviders();

        const models = try self.allocator.alloc(CompiledModel, self.model_builder.items.len);
        errdefer self.allocator.free(models);
        @memcpy(models, self.model_builder.items);
        const mcps = try self.allocator.alloc(CompiledMcp, self.mcp_builder.items.len);
        errdefer self.allocator.free(mcps);
        @memcpy(mcps, self.mcp_builder.items);
        const published = try self.allocator.alloc(ServingProvider, self.providers.len);
        errdefer self.allocator.free(published);
        const storage = try self.allocator.create(CatalogStorage);
        errdefer self.allocator.destroy(storage);

        // Infallible commit.
        for (models) |*model| {
            for (model.remotes) |*remote| remote.provider = &published[remote.provider.catalog_ordinal];
        }
        for (self.providers, 0..) |*account, ordinal| {
            published[ordinal] = account.publishServing(@intCast(ordinal));
            account.deinit();
        }
        self.allocator.free(self.providers);
        self.providers = &.{};
        for (mcps, 0..) |*mcp, ordinal| mcp.catalog_ordinal = @intCast(ordinal);
        self.provider_by_id.deinit(self.allocator);
        self.provider_by_id = .empty;
        self.model_builder.clearRetainingCapacity();
        self.mcp_builder.clearRetainingCapacity();

        storage.* = .{
            .allocator = self.allocator,
            .providers = published,
            .models = models,
            .model_by_name = self.model_by_name,
            .mcps = mcps,
            .mcp_by_name = self.mcp_by_name,
            .owned_status_registry = self.owned_status_registry,
        };
        self.owned_status_registry = null;
        self.model_by_name = .empty;
        self.mcp_by_name = .empty;
        self.phase = .finished;
        return @ptrCast(storage);
    }

    // The single provider finalization transition. It moves the construction
    // list into the owned provider slice, assigns dense catalog ordinals, and
    // builds the id index against the now-stable addresses. Runs exactly once
    // (on the first `addModel` or at `finish`); later calls are no-ops.
    fn finalizeProviders(self: *BuilderStorage) !void {
        switch (self.phase) {
            .collecting_providers => {
                self.providers = try self.provider_builder.toOwnedSlice(self.allocator);
                for (self.providers, 0..) |*account, ordinal| {
                    account.serving.catalog_ordinal = @intCast(ordinal);
                    self.provider_by_id.putAssumeCapacity(account.id, account);
                }
                self.phase = .collecting_assets;
            },
            .collecting_assets => {},
            .finished => unreachable,
        }
    }
};

pub fn initFixture(allocator: std.mem.Allocator) !*Catalog {
    const builder = try CatalogBuilder.init(allocator);
    defer builder.deinit();

    try builder.addProvider(try provider.buildAccount(
        allocator,
        "openai_shared",
        "openai",
        "OpenAI Shared",
        "{\"api_key\":\"fixture-only\",\"base_url\":\"https://api.openai.com/v1\"}",
    ));
    try addModelSingle(builder, "gpt-4o", "openai_shared", "gpt-4o");
    try addModelSingle(builder, "gpt-4o-mini", "openai_shared", "gpt-4o-mini");
    return builder.finish();
}

fn catalogStorage(catalog: *Catalog) *CatalogStorage {
    return @ptrCast(@alignCast(catalog));
}

fn catalogStorageConst(catalog: *const Catalog) *const CatalogStorage {
    return @ptrCast(@alignCast(catalog));
}

fn builderStorage(builder: *CatalogBuilder) *BuilderStorage {
    return @ptrCast(@alignCast(builder));
}

// Test/fixture convenience: one direct remote whose identity is the model name.
fn addModelSingle(builder: *CatalogBuilder, name: []const u8, provider_id: []const u8, upstream: []const u8) !void {
    try builder.addModel(.{
        .name = name,
        .remotes = &.{.{ .id = name, .provider_account_id = provider_id, .upstream_model = upstream, .position = 0, .api_surface = "openai_chat", .usage_dialect = "openai_chat.v1", .pricing_calculator = "openai_chat.v1" }},
        .evaluator = .priority,
    });
}

// Mirror of `src/provider/account.zig` `validateBaseUrl`/`validatePercentEncoding`:
// one absolute HTTP(S) URL with no userinfo, query or fragment, no control
// bytes and no encoded controls. A path component is allowed (MCP upstreams
// commonly live under /mcp).
fn validateMcpUrl(value: []const u8) !void {
    if (value.len == 0) return error.InvalidMcpUrl;
    for (value) |byte| {
        if (byte <= ' ' or byte == 0x7f or byte >= 0x80) return error.InvalidMcpUrl;
    }
    try validateMcpPercentEncoding(value);

    const uri = std.Uri.parse(value) catch return error.InvalidMcpUrl;
    if (!std.mem.eql(u8, uri.scheme, "http") and !std.mem.eql(u8, uri.scheme, "https")) return error.InvalidMcpUrl;
    if (uri.host == null or uri.user != null or uri.password != null or uri.query != null or uri.fragment != null) return error.InvalidMcpUrl;
}

fn validateMcpPercentEncoding(value: []const u8) !void {
    var index: usize = 0;
    while (index < value.len) : (index += 1) {
        if (value[index] != '%') continue;
        if (value.len - index < 3) return error.InvalidMcpUrl;
        const decoded = std.fmt.parseUnsigned(u8, value[index + 1 .. index + 3], 16) catch return error.InvalidMcpUrl;
        if (std.ascii.isControl(decoded)) return error.InvalidMcpUrl;
        index += 2;
    }
}

// A stored full header line (e.g. `authorization: Bearer <key>`). The empty
// line means "no auth line". Any nonempty value must be a valid HTTP header
// line: ASCII-visible bytes only (no control bytes, no DEL, no bytes >= 0x80),
// at most `max_mcp_auth_line_bytes`, containing a colon whose field name is an
// RFC 7230 token — so NUL cannot truncate the C string and CR/LF cannot inject
// extra headers. This is the canonical header-line grammar check applied
// when a snapshot is compiled into the catalog.
fn validateAuthHeaderLine(value: []const u8) !void {
    if (value.len == 0) return;
    if (!isValidHeaderLineGrammar(value)) return error.InvalidMcpAuthLine;
}

// The header-line grammar itself, exported through the catalog facade so
// every caller validates the same contract.
pub fn isValidHeaderLineGrammar(value: []const u8) bool {
    if (value.len == 0 or value.len > max_mcp_auth_line_bytes) return false;
    // ASCII-visible only: 0x20 (SP) .. 0x7E (~). Rejects every control byte,
    // DEL, and any byte >= 0x80.
    for (value) |byte| {
        if (byte < 0x20 or byte > 0x7e) return false;
    }
    const colon = std.mem.indexOfScalar(u8, value, ':') orelse return false;
    const name = value[0..colon];
    if (name.len == 0) return false;
    for (name) |byte| {
        if (!isTokenChar(byte)) return false;
    }
    return true;
}

fn isTokenChar(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or switch (byte) {
        '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => true,
        else => false,
    };
}

test "catalog builder publishes an empty immutable catalog" {
    const builder = try CatalogBuilder.init(std.testing.allocator);
    defer builder.deinit();
    const catalog = try builder.finish();
    defer catalog.destroy();
    try std.testing.expectEqual(@as(usize, 0), catalog.providerCount());
    try std.testing.expectEqual(@as(usize, 0), catalog.modelCount());
    try std.testing.expect(catalog.resolveRoute("missing") == null);
    try std.testing.expectEqual(@as(usize, 0), catalog.mcpCount());
    try std.testing.expect(catalog.resolveMcp("missing") == null);
    try std.testing.expectError(error.CatalogBuilderFinished, addModelSingle(builder, "model", "provider", "model"));
}

test "compiled model evaluators select deterministic concrete remotes" {
    const builder = try CatalogBuilder.init(std.testing.allocator);
    defer builder.deinit();
    try builder.addProvider(try provider.buildAccount(std.testing.allocator, "provider", "openai", "Provider", "{\"api_key\":\"test-only\",\"base_url\":\"http://127.0.0.1/v1\"}"));
    const routes = [_]ModelRemoteRoute{
        .{ .id = "primary", .provider_account_id = "provider", .upstream_model = "one", .position = 0, .api_surface = "openai_chat", .usage_dialect = "openai_chat.v1", .pricing_calculator = "openai_chat.v1" },
        .{ .id = "secondary", .provider_account_id = "provider", .upstream_model = "two", .position = 1, .api_surface = "openai_chat", .usage_dialect = "openai_chat.v1", .pricing_calculator = "openai_chat.v1" },
    };
    try builder.addModel(.{ .name = "priority", .remotes = &routes, .evaluator = .priority });
    try builder.addModel(.{ .name = "quota", .remotes = &.{
        .{ .id = "quota-primary", .provider_account_id = "provider", .upstream_model = "one", .position = 0, .api_surface = "openai_chat", .usage_dialect = "openai_chat.v1", .pricing_calculator = "openai_chat.v1" },
        .{ .id = "quota-secondary", .provider_account_id = "provider", .upstream_model = "two", .position = 1, .api_surface = "openai_chat", .usage_dialect = "openai_chat.v1", .pricing_calculator = "openai_chat.v1" },
    }, .evaluator = .{ .quota_fallback = .{ .probe_after_seconds = 10 } } });
    try builder.addModel(.{ .name = "latency", .remotes = &.{
        .{ .id = "slow", .provider_account_id = "provider", .upstream_model = "one", .position = 0, .api_surface = "openai_chat", .usage_dialect = "openai_chat.v1", .pricing_calculator = "openai_chat.v1" },
        .{ .id = "fast", .provider_account_id = "provider", .upstream_model = "two", .position = 1, .api_surface = "openai_chat", .usage_dialect = "openai_chat.v1", .pricing_calculator = "openai_chat.v1" },
    }, .evaluator = .latency });
    const catalog = try builder.finish();
    defer catalog.destroy();

    const priority = catalog.resolveRoute("priority").?;
    priority.remotes[0].status().reachable.store(false, .release);
    priority.remotes[0].status().last_updated.store(95, .release);
    const routine = priority.selectRemote(100);
    try std.testing.expectEqualStrings("secondary", routine.remote.id);
    try std.testing.expect(!routine.holds_probe);
    const probe = priority.selectRemote(126);
    try std.testing.expectEqualStrings("primary", probe.remote.id);
    try std.testing.expect(probe.holds_probe);
    // The single probe is owned: a concurrent selection falls through.
    try std.testing.expectEqualStrings("secondary", priority.selectRemote(126).remote.id);
    probe.remote.status().releaseProbe();

    const quota = catalog.resolveRoute("quota").?;
    quota.remotes[0].status().has_quota.store(false, .release);
    quota.remotes[0].status().last_updated.store(95, .release);
    try std.testing.expectEqualStrings("quota-secondary", quota.selectRemote(100).remote.id);
    quota.remotes[1].status().has_quota.store(false, .release);
    quota.remotes[1].status().last_updated.store(95, .release);
    try std.testing.expectEqualStrings("quota-primary", quota.selectRemote(106).remote.id);
    try std.testing.expectEqualStrings("quota-secondary", quota.selectRemote(106).remote.id);

    const latency = catalog.resolveRoute("latency").?;
    latency.remotes[0].status().latency_us.store(900, .release);
    latency.remotes[1].status().latency_us.store(100, .release);
    try std.testing.expectEqualStrings("fast", latency.selectRemote(100).remote.id);
    latency.remotes[0].status().reachable.store(false, .release);
    latency.remotes[0].status().last_updated.store(100, .release);
    try std.testing.expectEqualStrings("fast", latency.selectRemote(110).remote.id);
    const latency_probe = latency.selectRemote(131);
    try std.testing.expectEqualStrings("slow", latency_probe.remote.id);
    try std.testing.expect(latency_probe.holds_probe);
}

test "every evaluator re-probes a quota-exhausted remote after its cooldown" {
    const builder = try CatalogBuilder.init(std.testing.allocator);
    defer builder.deinit();
    try builder.addProvider(try provider.buildAccount(std.testing.allocator, "provider", "openai", "Provider", "{\"api_key\":\"test-only\",\"base_url\":\"http://127.0.0.1/v1\"}"));
    const evaluators = [_]struct { name: []const u8, evaluator: ModelEvaluator, quota_probe_after_seconds: i64 }{
        .{ .name = "priority", .evaluator = .priority, .quota_probe_after_seconds = model_status.recovery_probe_after_seconds },
        .{ .name = "quota", .evaluator = .{ .quota_fallback = .{ .probe_after_seconds = 10 } }, .quota_probe_after_seconds = 10 },
        .{ .name = "latency", .evaluator = .latency, .quota_probe_after_seconds = model_status.recovery_probe_after_seconds },
    };
    for (evaluators) |entry| {
        try builder.addModel(.{ .name = entry.name, .remotes = &.{
            .{ .id = "exhausted", .provider_account_id = "provider", .upstream_model = "one", .position = 0, .api_surface = "openai_chat", .usage_dialect = "openai_chat.v1", .pricing_calculator = "openai_chat.v1" },
            .{ .id = "healthy", .provider_account_id = "provider", .upstream_model = "two", .position = 1, .api_surface = "openai_chat", .usage_dialect = "openai_chat.v1", .pricing_calculator = "openai_chat.v1" },
        }, .evaluator = entry.evaluator });
    }
    const catalog = try builder.finish();
    defer catalog.destroy();

    for (evaluators) |entry| {
        const model = catalog.resolveRoute(entry.name).?;
        const exhausted = model.remotes[0].status();
        // One definitive quota response at t=100; the healthy remote is measured.
        exhausted.completeHttp(429, true, 500, 100);
        model.remotes[1].status().completeHttp(200, false, 900, 100);
        const cooling = model.selectRemote(100 + entry.quota_probe_after_seconds - 1);
        try std.testing.expectEqualStrings("healthy", cooling.remote.id);
        try std.testing.expect(!cooling.holds_probe);
        const probe = model.selectRemote(100 + entry.quota_probe_after_seconds);
        try std.testing.expectEqualStrings("exhausted", probe.remote.id);
        try std.testing.expect(probe.holds_probe);
        // While the probe is out, traffic stays on the healthy remote.
        try std.testing.expectEqualStrings("healthy", model.selectRemote(100 + entry.quota_probe_after_seconds).remote.id);
        // A 2xx probe restores quota and the remote serves again.
        exhausted.completeHttp(200, false, 500, 100 + entry.quota_probe_after_seconds);
        exhausted.releaseProbe();
        try std.testing.expectEqualStrings("exhausted", model.selectRemote(100 + entry.quota_probe_after_seconds).remote.id);
    }
}

test "latency evaluator measures every usable remote before comparing smoothed latencies" {
    const builder = try CatalogBuilder.init(std.testing.allocator);
    defer builder.deinit();
    try builder.addProvider(try provider.buildAccount(std.testing.allocator, "provider", "openai", "Provider", "{\"api_key\":\"test-only\",\"base_url\":\"http://127.0.0.1/v1\"}"));
    try builder.addModel(.{ .name = "latency", .remotes = &.{
        .{ .id = "first", .provider_account_id = "provider", .upstream_model = "one", .position = 0, .api_surface = "openai_chat", .usage_dialect = "openai_chat.v1", .pricing_calculator = "openai_chat.v1" },
        .{ .id = "second", .provider_account_id = "provider", .upstream_model = "two", .position = 1, .api_surface = "openai_chat", .usage_dialect = "openai_chat.v1", .pricing_calculator = "openai_chat.v1" },
        .{ .id = "third", .provider_account_id = "provider", .upstream_model = "three", .position = 2, .api_surface = "openai_chat", .usage_dialect = "openai_chat.v1", .pricing_calculator = "openai_chat.v1" },
    }, .evaluator = .latency });
    const catalog = try builder.finish();
    defer catalog.destroy();
    const model = catalog.resolveRoute("latency").?;
    const first = model.remotes[0].status();
    const second = model.remotes[1].status();
    const third = model.remotes[2].status();

    // Nothing is measured: each remote takes one exploring request, then
    // traffic waits on the stable fallback instead of piling onto one remote.
    for ([_][]const u8{ "first", "second", "third" }) |id| {
        const explore = model.selectRemote(100);
        try std.testing.expectEqualStrings(id, explore.remote.id);
        try std.testing.expect(explore.holds_probe);
    }
    const waiting = model.selectRemote(100);
    try std.testing.expectEqualStrings("first", waiting.remote.id);
    try std.testing.expect(!waiting.holds_probe);

    // The second remote is measured first and wins while the others explore.
    second.completeHttp(200, false, 100, 100);
    second.releaseProbe();
    try std.testing.expectEqualStrings("second", model.selectRemote(100).remote.id);
    first.completeHttp(200, false, 900, 100);
    first.releaseProbe();
    third.completeHttp(200, false, 400, 100);
    third.releaseProbe();
    const exploit = model.selectRemote(100);
    try std.testing.expectEqualStrings("second", exploit.remote.id);
    try std.testing.expect(!exploit.holds_probe);

    // One slow response does not flip the choice; a sustained slowdown does.
    second.completeHttp(200, false, 2_100, 101);
    try std.testing.expectEqual(@as(u64, 350), second.latency_us.load(.acquire));
    try std.testing.expectEqualStrings("second", model.selectRemote(101).remote.id);
    second.completeHttp(200, false, 2_100, 102);
    try std.testing.expectEqualStrings("third", model.selectRemote(102).remote.id);
}

test "latency evaluator never lets a fast error response win" {
    const builder = try CatalogBuilder.init(std.testing.allocator);
    defer builder.deinit();
    try builder.addProvider(try provider.buildAccount(std.testing.allocator, "provider", "openai", "Provider", "{\"api_key\":\"test-only\",\"base_url\":\"http://127.0.0.1/v1\"}"));
    try builder.addModel(.{ .name = "latency", .remotes = &.{
        .{ .id = "broken", .provider_account_id = "provider", .upstream_model = "one", .position = 0, .api_surface = "openai_chat", .usage_dialect = "openai_chat.v1", .pricing_calculator = "openai_chat.v1" },
        .{ .id = "healthy", .provider_account_id = "provider", .upstream_model = "two", .position = 1, .api_surface = "openai_chat", .usage_dialect = "openai_chat.v1", .pricing_calculator = "openai_chat.v1" },
    }, .evaluator = .latency });
    const catalog = try builder.finish();
    defer catalog.destroy();
    const model = catalog.resolveRoute("latency").?;
    const broken = model.remotes[0].status();
    const healthy = model.remotes[1].status();
    const cooldown = model_status.recovery_probe_after_seconds;

    // Both are explored; the broken remote answers a fast 401 (bad key), the
    // healthy one a slower 200.
    try std.testing.expect(model.selectRemote(100).holds_probe);
    try std.testing.expect(model.selectRemote(100).holds_probe);
    broken.completeHttp(401, false, 30, 100);
    broken.releaseProbe();
    healthy.completeHttp(200, false, 900, 100);
    healthy.releaseProbe();
    try std.testing.expectEqual(@as(u64, 0), broken.latency_us.load(.acquire));

    // The healthy remote serves every request; within the cooldown the broken
    // remote is not explored again, so it cannot take every free-probe request.
    var now: i64 = 100;
    while (now < 100 + cooldown) : (now += 1) {
        const selection = model.selectRemote(now);
        try std.testing.expectEqualStrings("healthy", selection.remote.id);
        try std.testing.expect(!selection.holds_probe);
    }
    // After the cooldown it gets one more exploring request; a fast generic
    // 429 does not measure it either.
    const retry = model.selectRemote(100 + cooldown);
    try std.testing.expectEqualStrings("broken", retry.remote.id);
    try std.testing.expect(retry.holds_probe);
    try std.testing.expectEqualStrings("healthy", model.selectRemote(100 + cooldown).remote.id);
    broken.completeHttp(429, false, 20, 100 + cooldown);
    broken.releaseProbe();
    try std.testing.expectEqual(@as(u64, 0), broken.latency_us.load(.acquire));
    try std.testing.expectEqualStrings("healthy", model.selectRemote(100 + cooldown).remote.id);

    // A fast 5xx from the measured winner does not lower its latency either.
    healthy.completeHttp(503, false, 10, 100 + cooldown);
    try std.testing.expectEqual(@as(u64, 900), healthy.latency_us.load(.acquire));
}

test "catalog rejects mixed protocol model remotes" {
    const builder = try CatalogBuilder.init(std.testing.allocator);
    defer builder.deinit();
    try builder.addProvider(try provider.buildAccount(std.testing.allocator, "openai", "openai", "OpenAI", "{\"api_key\":\"test-only\",\"base_url\":\"http://127.0.0.1/v1\"}"));
    try builder.addProvider(try provider.buildAccount(std.testing.allocator, "anthropic", "anthropic_compatible", "Anthropic", "{\"api_key\":\"test-only\",\"base_url\":\"http://127.0.0.1\"}"));
    try std.testing.expectError(error.MixedModelProtocols, builder.addModel(.{ .name = "mixed", .remotes = &.{
        .{ .id = "openai-remote", .provider_account_id = "openai", .upstream_model = "one", .position = 0, .api_surface = "openai_chat", .usage_dialect = "openai_chat.v1", .pricing_calculator = "openai_chat.v1" },
        .{ .id = "anthropic-remote", .provider_account_id = "anthropic", .upstream_model = "two", .position = 1, .api_surface = "openai_chat", .usage_dialect = "openai_chat.v1", .pricing_calculator = "openai_chat.v1" },
    } }));
}

test "catalog sorts broad model remote positions by position and id" {
    const builder = try CatalogBuilder.init(std.testing.allocator);
    defer builder.deinit();
    try builder.addProvider(try provider.buildAccount(std.testing.allocator, "provider", "openai", "Provider", "{\"api_key\":\"test-only\",\"base_url\":\"http://127.0.0.1/v1\"}"));
    try builder.addModel(.{ .name = "ordered", .remotes = &.{
        .{ .id = "z-last-tie", .provider_account_id = "provider", .upstream_model = "z", .position = 1024, .api_surface = "openai_chat", .usage_dialect = "openai_chat.v1", .pricing_calculator = "openai_chat.v1" },
        .{ .id = "first", .provider_account_id = "provider", .upstream_model = "first", .position = 300, .api_surface = "openai_chat", .usage_dialect = "openai_chat.v1", .pricing_calculator = "openai_chat.v1" },
        .{ .id = "a-first-tie", .provider_account_id = "provider", .upstream_model = "a", .position = 1024, .api_surface = "openai_chat", .usage_dialect = "openai_chat.v1", .pricing_calculator = "openai_chat.v1" },
    } });
    try std.testing.expectError(error.InvalidModelRemotePosition, builder.addModel(.{ .name = "invalid", .remotes = &.{
        .{ .id = "too-high", .provider_account_id = "provider", .upstream_model = "bad", .position = 32768, .api_surface = "openai_chat", .usage_dialect = "openai_chat.v1", .pricing_calculator = "openai_chat.v1" },
    } }));
    const catalog = try builder.finish();
    defer catalog.destroy();
    const remotes = catalog.resolveRoute("ordered").?.remotes;
    try std.testing.expectEqualStrings("first", remotes[0].id);
    try std.testing.expectEqualStrings("a-first-tie", remotes[1].id);
    try std.testing.expectEqualStrings("z-last-tie", remotes[2].id);
}

test "catalog builder compiles mcp servers with stable pointers and ordinals" {
    const builder = try CatalogBuilder.init(std.testing.allocator);
    defer builder.deinit();
    try builder.addMcp(.{
        .name = "alpha",
        .upstream_url = "http://127.0.0.1:18080/mcp",
        .auth_header_line = "authorization: Bearer benchmark-only",
    });
    try builder.addMcp(.{
        .name = "beta",
        .upstream_url = "https://mcp.example.com/mcp",
        .auth_header_line = "",
    });
    const catalog = try builder.finish();
    defer catalog.destroy();
    try std.testing.expectEqual(@as(usize, 2), catalog.mcpCount());
    const alpha = catalog.resolveMcp("alpha").?;
    try std.testing.expectEqualStrings("alpha", alpha.name);
    try std.testing.expectEqualStrings("http://127.0.0.1:18080/mcp", alpha.upstream_url);
    try std.testing.expectEqualStrings("authorization: Bearer benchmark-only", alpha.auth_header_line);
    try std.testing.expectEqual(@as(u32, 0), alpha.catalog_ordinal);
    const beta = catalog.resolveMcp("beta").?;
    try std.testing.expectEqual(@as(u32, 1), beta.catalog_ordinal);
    // Pointer and ordinal stability across lookups.
    try std.testing.expect(alpha == catalog.resolveMcp("alpha").?);
    try std.testing.expect(beta == catalog.resolveMcp("beta").?);
    try std.testing.expect(catalog.resolveMcp("missing") == null);
    try std.testing.expectEqual(@as(usize, 2), catalog.mcps().len);

    try std.testing.expectError(error.CatalogBuilderFinished, builder.addMcp(.{
        .name = "late",
        .upstream_url = "http://127.0.0.1/mcp",
        .auth_header_line = "",
    }));
}

test "catalog builder rejects invalid mcp routes" {
    const builder = try CatalogBuilder.init(std.testing.allocator);
    defer builder.deinit();
    const valid = .{ .upstream_url = "http://127.0.0.1/mcp", .auth_header_line = "" };

    // Name bounds and encoding.
    var long_name: [max_mcp_name_bytes + 1]u8 = undefined;
    @memset(&long_name, 'x');
    try std.testing.expectError(error.McpNameTooLong, builder.addMcp(.{ .name = &long_name, .upstream_url = valid.upstream_url, .auth_header_line = valid.auth_header_line }));
    try std.testing.expectError(error.McpNameTooLong, builder.addMcp(.{ .name = "", .upstream_url = valid.upstream_url, .auth_header_line = valid.auth_header_line }));
    try std.testing.expectError(error.InvalidMcpNameEncoding, builder.addMcp(.{ .name = "bad/name", .upstream_url = valid.upstream_url, .auth_header_line = valid.auth_header_line }));
    try std.testing.expectError(error.InvalidMcpNameEncoding, builder.addMcp(.{ .name = "bad?name", .upstream_url = valid.upstream_url, .auth_header_line = valid.auth_header_line }));
    try std.testing.expectError(error.InvalidMcpNameEncoding, builder.addMcp(.{ .name = "bad\x01name", .upstream_url = valid.upstream_url, .auth_header_line = valid.auth_header_line }));
    try std.testing.expectError(error.InvalidMcpNameEncoding, builder.addMcp(.{ .name = "bad\xc3name", .upstream_url = valid.upstream_url, .auth_header_line = valid.auth_header_line }));

    // Duplicate names.
    try builder.addMcp(.{ .name = "dup", .upstream_url = valid.upstream_url, .auth_header_line = valid.auth_header_line });
    try std.testing.expectError(error.DuplicateMcp, builder.addMcp(.{ .name = "dup", .upstream_url = valid.upstream_url, .auth_header_line = valid.auth_header_line }));

    // URL validation: scheme, host, userinfo, query, fragment, controls.
    try std.testing.expectError(error.InvalidMcpUrl, builder.addMcp(.{ .name = "ftp", .upstream_url = "ftp://127.0.0.1/mcp", .auth_header_line = "" }));
    try std.testing.expectError(error.InvalidMcpUrl, builder.addMcp(.{ .name = "nohost", .upstream_url = "http:///mcp", .auth_header_line = "" }));
    try std.testing.expectError(error.InvalidMcpUrl, builder.addMcp(.{ .name = "userinfo", .upstream_url = "http://user@127.0.0.1/mcp", .auth_header_line = "" }));
    try std.testing.expectError(error.InvalidMcpUrl, builder.addMcp(.{ .name = "query", .upstream_url = "http://127.0.0.1/mcp?x=1", .auth_header_line = "" }));
    try std.testing.expectError(error.InvalidMcpUrl, builder.addMcp(.{ .name = "fragment", .upstream_url = "http://127.0.0.1/mcp#frag", .auth_header_line = "" }));
    try std.testing.expectError(error.InvalidMcpUrl, builder.addMcp(.{ .name = "controls", .upstream_url = "http://127.0.0.1/mcp\x01", .auth_header_line = "" }));
    try std.testing.expectError(error.InvalidMcpUrl, builder.addMcp(.{ .name = "pct", .upstream_url = "http://127.0.0.1/mc%01p", .auth_header_line = "" }));

    // Auth-line control bytes.
    try std.testing.expectError(error.InvalidMcpAuthLine, builder.addMcp(.{ .name = "auth", .upstream_url = valid.upstream_url, .auth_header_line = "authorization: Bearer a\r\nx: y" }));
}

test "catalog builder rejects mcp servers beyond the total catalog cap" {
    const builder = try CatalogBuilder.init(std.testing.allocator);
    defer builder.deinit();
    var name_buf: [32]u8 = undefined;
    for (0..max_mcp_servers) |index| {
        const name = try std.fmt.bufPrint(&name_buf, "mcp-{d}", .{index});
        try builder.addMcp(.{ .name = name, .upstream_url = "http://127.0.0.1/mcp", .auth_header_line = "" });
    }
    const overflow_name = try std.fmt.bufPrint(&name_buf, "mcp-overflow", .{});
    try std.testing.expectError(error.TooManyMcpServers, builder.addMcp(.{ .name = overflow_name, .upstream_url = "http://127.0.0.1/mcp", .auth_header_line = "" }));
    // A duplicate of an existing entry still reports DuplicateMcp at the cap.
    try std.testing.expectError(error.DuplicateMcp, builder.addMcp(.{ .name = "mcp-0", .upstream_url = "http://127.0.0.1/mcp", .auth_header_line = "" }));
    // The builder remains usable: removing nothing, the cap is sticky; the
    // 4096 compiled servers publish normally.
    const catalog = try builder.finish();
    defer catalog.destroy();
    try std.testing.expectEqual(@as(usize, max_mcp_servers), catalog.mcpCount());
}

test "mcp header line grammar accepts valid lines and rejects malformed ones" {
    // Valid: full header lines and the empty "no auth" form.
    try std.testing.expect(isValidHeaderLineGrammar("authorization: Bearer key"));
    try std.testing.expect(isValidHeaderLineGrammar("x-api-key: secret-value"));
    try std.testing.expect(isValidHeaderLineGrammar("a:b"));
    try std.testing.expect(isValidHeaderLineGrammar("authorization: Bearer key with spaces"));
    try std.testing.expect(isValidHeaderLineGrammar("custom-token!#$%&'*+-.^_`|~0: v"));
    // Empty is not a valid grammar line (the no-auth case is handled by the
    // caller checking length before calling this).
    try std.testing.expect(!isValidHeaderLineGrammar(""));
    // Missing colon, invalid field name, control/DEL/non-ASCII bytes, and the
    // 1024-byte bound.
    try std.testing.expect(!isValidHeaderLineGrammar("no-colon"));
    try std.testing.expect(!isValidHeaderLineGrammar(": value"));
    try std.testing.expect(!isValidHeaderLineGrammar("bad name: value"));
    try std.testing.expect(!isValidHeaderLineGrammar("tab\tname: value"));
    try std.testing.expect(!isValidHeaderLineGrammar("x: a\nb"));
    try std.testing.expect(!isValidHeaderLineGrammar("x: a\rb"));
    try std.testing.expect(!isValidHeaderLineGrammar("x: a\x00b"));
    try std.testing.expect(!isValidHeaderLineGrammar("x: a\x7fb"));
    try std.testing.expect(!isValidHeaderLineGrammar("x: a\x80b"));
    try std.testing.expect(!isValidHeaderLineGrammar("x: " ** 1025));
}

test "catalog mcp builder finish cleans every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator) !void {
            const builder = try CatalogBuilder.init(allocator);
            defer builder.deinit();
            try builder.addMcp(.{
                .name = "alpha",
                .upstream_url = "http://127.0.0.1:18080/mcp",
                .auth_header_line = "authorization: Bearer benchmark-only",
            });
            const catalog = try builder.finish();
            catalog.destroy();
        }
    }.run, .{});
}

test "catalog publication stabilizes model and provider addresses" {
    const builder = try CatalogBuilder.init(std.testing.allocator);
    defer builder.deinit();
    try builder.addProvider(try provider.buildAccount(
        std.testing.allocator,
        "shared",
        "openai_compatible",
        "Shared",
        "{\"api_key\":\"test\",\"base_url\":\"https://example.com/v1\"}",
    ));

    for (0..128) |index| {
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "model-{}", .{index});
        try addModelSingle(builder, name, "shared", name);
    }

    const catalog = try builder.finish();
    defer catalog.destroy();
    try std.testing.expectEqual(@as(usize, 1), catalog.providerCount());
    try std.testing.expectEqual(@as(usize, 128), catalog.modelCount());
    const first = catalog.resolveRoute("model-0").?;
    const last = catalog.resolveRoute("model-127").?;
    // The published provider is the minimal owning serving form: it owns its
    // transport bytes and frees them through its own deinit,
    // and it exposes none of the construction-only account fields. Every model
    // remote resolves to that single published provider.
    try std.testing.expect(@hasDecl(@TypeOf(first.remotes[0].provider.*), "deinit"));
    try std.testing.expect(!@hasField(@TypeOf(first.remotes[0].provider.*), "config"));
    try std.testing.expect(!@hasField(@TypeOf(first.remotes[0].provider.*), "name"));
    try std.testing.expect(!@hasField(@TypeOf(first.remotes[0].provider.*), "base_url"));
    try std.testing.expect(first == catalog.resolveRoute("model-0").?);
    try std.testing.expect(first.remotes[0].provider == last.remotes[0].provider);
    try std.testing.expectEqual(@as(usize, 128), catalog.models().len);

    try std.testing.expectError(error.CatalogBuilderFinished, builder.addProvider(try provider.buildAccount(
        std.testing.allocator,
        "rejected",
        "openai",
        "Rejected",
        "{\"api_key\":\"test\",\"base_url\":\"https://example.com/v1\"}",
    )));
}

test "catalog builder closes provider construction when models begin" {
    const builder = try CatalogBuilder.init(std.testing.allocator);
    defer builder.deinit();
    try builder.addProvider(try provider.buildAccount(
        std.testing.allocator,
        "shared",
        "openai",
        "Shared",
        "{\"api_key\":\"test\",\"base_url\":\"https://example.com/v1\"}",
    ));
    try addModelSingle(builder, "model", "shared", "model");
    try std.testing.expectError(error.ProvidersAlreadyFinalized, builder.addProvider(try provider.buildAccount(
        std.testing.allocator,
        "late",
        "openai",
        "Late",
        "{\"api_key\":\"test\",\"base_url\":\"https://example.com/v1\"}",
    )));
    try std.testing.expectError(error.UnknownProviderAccount, addModelSingle(builder, "unknown", "missing", "unknown"));
}

test "catalog preserves the compiled provider allocator" {
    var provider_storage: [4096]u8 = undefined;
    var provider_allocator = std.heap.FixedBufferAllocator.init(&provider_storage);
    const builder = try CatalogBuilder.init(std.testing.allocator);
    defer builder.deinit();
    try builder.addProvider(try provider.buildAccount(
        provider_allocator.allocator(),
        "separate-allocator",
        "openai",
        "Separate Allocator",
        "{\"api_key\":\"test\",\"base_url\":\"https://example.com/v1\"}",
    ));
    try addModelSingle(builder, "model", "separate-allocator", "model");
    const catalog = try builder.finish();
    catalog.destroy();
}

test "catalog assigns stable provider ordinals" {
    const builder = try CatalogBuilder.init(std.testing.allocator);
    defer builder.deinit();
    inline for (.{ "alpha", "beta" }) |id| {
        try builder.addProvider(try provider.buildAccount(
            std.testing.allocator,
            id,
            "openai_compatible",
            id,
            "{\"api_key\":\"test\",\"base_url\":\"https://example.com/v1\"}",
        ));
    }
    try addModelSingle(builder, "a", "alpha", "a");
    try addModelSingle(builder, "b", "beta", "b");
    const catalog = try builder.finish();
    defer catalog.destroy();
    try std.testing.expectEqual(@as(u32, 0), catalog.resolveRoute("a").?.remotes[0].provider.catalog_ordinal);
    try std.testing.expectEqual(@as(u32, 1), catalog.resolveRoute("b").?.remotes[0].provider.catalog_ordinal);
}

test "catalog rejects provider accounts beyond the construction limit" {
    const builder = try CatalogBuilder.init(std.testing.allocator);
    defer builder.deinit();
    for (0..max_provider_accounts) |index| {
        var id_buf: [32]u8 = undefined;
        const id = try std.fmt.bufPrint(&id_buf, "provider-{}", .{index});
        try builder.addProvider(try provider.buildAccount(
            std.testing.allocator,
            id,
            "openai_compatible",
            id,
            "{\"api_key\":\"test\",\"base_url\":\"https://example.com/v1\"}",
        ));
    }
    try std.testing.expectError(error.TooManyProviderAccounts, builder.addProvider(try provider.buildAccount(
        std.testing.allocator,
        "overflow",
        "openai_compatible",
        "Overflow",
        "{\"api_key\":\"test\",\"base_url\":\"https://example.com/v1\"}",
    )));
}

test "fixture catalog cleans every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator) !void {
            const catalog = try initFixture(allocator);
            defer catalog.destroy();
        }
    }.run, .{});
}

test "construction maps preallocate at the canonical maxima" {
    const builder = try CatalogBuilder.init(std.testing.allocator);
    defer builder.deinit();
    const storage = builderStorage(builder);
    // The provider and MCP name indexes are preallocated for the full catalog
    // bounds so provider finalization and MCP collection never rehash; every
    // insert below the cap uses the infallible `*AssumeCapacity` paths.
    try std.testing.expect(storage.provider_by_id.capacity() >= max_provider_accounts);
    try std.testing.expect(storage.mcp_by_name.capacity() >= max_mcp_servers);
}

test "catalog phases reject construction in the wrong phase" {
    // collecting_providers: addProvider legal, addMcp legal.
    const builder = try CatalogBuilder.init(std.testing.allocator);
    defer builder.deinit();
    const valid_url = "http://127.0.0.1/mcp";
    try builder.addMcp(.{ .name = "tools", .upstream_url = valid_url, .auth_header_line = "" });
    try builder.addProvider(try provider.buildAccount(
        std.testing.allocator,
        "shared",
        "openai",
        "Shared",
        "{\"api_key\":\"test\",\"base_url\":\"https://example.com/v1\"}",
    ));
    // collecting_assets: the first addModel freezes providers once.
    try addModelSingle(builder, "model", "shared", "model");
    try std.testing.expectError(error.ProvidersAlreadyFinalized, builder.addProvider(try provider.buildAccount(
        std.testing.allocator,
        "late",
        "openai",
        "Late",
        "{\"api_key\":\"test\",\"base_url\":\"https://example.com/v1\"}",
    )));
    const catalog = try builder.finish();
    defer catalog.destroy();
    // finished: every construction call is rejected.
    try std.testing.expectError(error.CatalogBuilderFinished, builder.addProvider(try provider.buildAccount(
        std.testing.allocator,
        "after",
        "openai",
        "After",
        "{\"api_key\":\"test\",\"base_url\":\"https://example.com/v1\"}",
    )));
    try std.testing.expectError(error.CatalogBuilderFinished, addModelSingle(builder, "after", "shared", "after"));
    try std.testing.expectError(error.CatalogBuilderFinished, builder.addMcp(.{
        .name = "after",
        .upstream_url = valid_url,
        .auth_header_line = "",
    }));
}

test "published provider storage drops the construction-only bytes" {
    // The construction account owns id/name/config(api_key+base_url)/base_url
    // duplicate/chat_url/auth_header_line; at `finish` only the serving bytes
    // (id, chat_url, auth_header_line) and the destructor allocator move into
    // the published storage, and the construction-only strings are released.
    //
    // Magnitude pins (exact, fixture-shaped — the same strings as
    // `initFixture`): the published per-provider footprint is exactly
    // `@sizeOf(ServingProvider)` (88 B) + id `openai_shared` (13 B) + chat URL
    // `https://api.openai.com/v1/chat/completions` (42 B) + sentinel (1 B) +
    // auth line `authorization: Bearer fixture-only` (34 B) + sentinel (1 B) =
    // 179 B, and the construction `ProviderAccount` struct is 264 B vs the
    // 88 B `ServingProvider` struct (176 B saved per provider), so a regression
    // in the published size fails CI instead of being direction-only.
    const struct_bytes_saved = @sizeOf(ProviderAccount) - @sizeOf(ServingProvider);
    try std.testing.expectEqual(@as(usize, 264), @sizeOf(ProviderAccount));
    try std.testing.expectEqual(@as(usize, 88), @sizeOf(ServingProvider));
    try std.testing.expectEqual(@as(usize, 176), struct_bytes_saved);

    const allocator = std.testing.allocator;
    const builder = try CatalogBuilder.init(allocator);
    defer builder.deinit();
    const id = "openai_shared";
    const name = "OpenAI Shared";
    const api_key = "fixture-only";
    const base_url = "https://api.openai.com/v1";
    const config_json = try std.fmt.allocPrint(allocator, "{{\"api_key\":\"{s}\",\"base_url\":\"{s}\"}}", .{ api_key, base_url });
    defer allocator.free(config_json);
    try builder.addProvider(try provider.buildAccount(allocator, id, "openai", name, config_json));
    try addModelSingle(builder, "model", id, "model");
    const catalog = try builder.finish();
    defer catalog.destroy();

    const serving = catalog.resolveRoute("model").?.remotes[0].provider;
    const published_bytes = @sizeOf(ServingProvider) +
        serving.id.len + serving.chat_url.len + 1 + serving.auth_header_line.len + 1;
    // Construction-only bytes released at finish for this account: the display
    // name (13 B), the base URL duplicate (25 B) and the config api_key (12 B)/
    // base_url (25 B) pair — 75 B in total for this fixture shape.
    const construction_only_bytes = name.len + base_url.len + api_key.len + base_url.len;
    try std.testing.expectEqualStrings(id, serving.id);
    try std.testing.expectEqualStrings("authorization: Bearer fixture-only", serving.auth_header_line);
    try std.testing.expectEqualStrings("https://api.openai.com/v1/chat/completions", serving.chat_url);
    try std.testing.expectEqual(@as(usize, 179), published_bytes);
    try std.testing.expectEqual(@as(usize, 75), construction_only_bytes);
}

test "published provider secret is zeroized when the serving provider is released" {
    // `ServingProvider.deinit` zeroizes its auth header line (the one retained
    // secret copy) before releasing it to the allocator. A fixed buffer keeps
    // freed memory observable, so the zeroization is verifiable deterministically.
    var buffer: [4096]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    const allocator = fixed.allocator();
    const id = try allocator.dupe(u8, "provider");
    const url = try std.fmt.allocPrintSentinel(allocator, "{s}", .{"https://example.com/v1/chat/completions"}, 0);
    const auth = try std.fmt.allocPrintSentinel(allocator, "authorization: Bearer {s}", .{"supersecret-value"}, 0);
    const serving = ServingProvider{
        .allocator = allocator,
        .id = id,
        .chat_url = url,
        .auth_header_line = auth,
        .wire_format = .openai,
    };
    serving.deinit();
    try std.testing.expect(std.mem.allEqual(u8, auth[0..auth.len], 0));
}
