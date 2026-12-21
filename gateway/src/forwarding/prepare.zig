const std = @import("std");
const http = @import("kosmoy-gateway-http");
const runtime = @import("kosmoy-gateway-catalog");
const virtual_gateway = @import("kosmoy-gateway-runtime-state");
const messages = @import("kosmoy-gateway-upstream").messages;
const sys = @import("kosmoy-gateway-platform").linux;
const route_fields = @import("route_fields.zig");
const preparer = @import("preparer.zig");
const forwarding_errors = @import("errors.zig");

pub const PreparationFailure = forwarding_errors.PreparationFailure;
pub const FailureKind = forwarding_errors.FailureKind;

// The protocol-independent model request-preparation pipeline shared by the
// OpenAI chat and Anthropic messages wire-format adapters.
//
// Ownership contract (identical to the previous per-adapter `prepareBody`
// implementations; preserved exactly):
//  - `body_bytes` is owned on entry and consumed on every outcome.
//  - The common no-alias fast path moves the exact allocation into the returned
//    `PreparedRequest`; there is deliberately no borrowed outcome.
//  - Alias mode calls `route_fields.spliceModel`, which consumes and returns
//    the single owned allocation (possibly reallocated).
//  - The `defer if (owns_body)` releases the body on every error.
//  - `.upstream.runtime_handle` retains the catalog generation that owns the
//    borrowed target URL/auth slices for the whole transfer.
//  - A probe reservation taken by remote selection is owned like the body:
//    released on every local error, or moved into the prepared operation.
//
// Typed protocols: the routed `client_protocol` is validated exhaustively
// against the resolved provider's `UpstreamProtocol`; a mismatch is a typed
// `invalid_request` failure, never a silent reinterpretation of the body.
pub const Outcome = union(enum) {
    upstream: messages.PreparedRequest,
    // A locally-rendered semantic error (no upstream work happened).
    local_error: PreparationFailure,
};

pub fn prepare(allocator: std.mem.Allocator, gateway: virtual_gateway.Handle, client_protocol: runtime.ClientProtocol, body_bytes: preparer.OwnedBody) !Outcome {
    var owned_body = body_bytes;
    var body_owned = true;
    defer preparer.freeBody(allocator, &owned_body, &body_owned);
    // Retain the catalog generation which owns the resolved provider URL and
    // auth line. The gateway's own catalog handle names the generation its
    // model pointers live in; a second handle here keeps it alive for the
    // whole transfer. It moves into PreparedRequest on the upstream path and
    // is released there; every terminal path releases it here.
    const generation_id = gateway.gateway.catalog_handle.generationId();
    const fields = route_fields.extractRouteFields(allocator, owned_body.bytes) catch |err| switch (err) {
        error.Malformed => return .{ .local_error = .of(.malformed_body) },
        else => return err,
    } orelse return .{ .local_error = .of(.invalid_request) };
    defer fields.deinit(allocator);
    const model_name = fields.model_name.value();
    if (model_name.len > runtime.max_model_name_bytes) return .{ .local_error = .of(.invalid_request) };
    const model = gateway.resolveModel(model_name) orelse return .{ .local_error = .of(.asset_not_found) };
    // Selection is complete before protocol validation and alias rewriting;
    // downstream transport receives only this concrete remote.
    const selection = model.selectRemote(@intCast(sys.monotonicNs() / std.time.ns_per_s));
    const remote = selection.remote;
    var probe_owned = selection.holds_probe;
    defer if (probe_owned) remote.status().releaseProbe();
    const upstream_protocol = runtime.upstreamProtocolOf(remote.provider.wire_format);
    // Exhaustive client/upstream compatibility (openai_chat -> OpenAI-family,
    // anthropic_messages -> Anthropic only). A mismatch is a prepare error.
    if (!runtime.validateCompatibility(client_protocol, upstream_protocol)) return .{ .local_error = .of(.endpoint_mismatch) };
    if (!std.mem.eql(u8, model_name, remote.upstream_model)) {
        const replacement = remote.upstream_model;
        route_fields.spliceModel(allocator, &owned_body, fields.model_span, replacement) catch |err| switch (err) {
            error.OutputTooLarge => return .{ .local_error = .of(.body_too_large) },
            else => return err,
        };
    }
    const body = preparer.moveBody(&owned_body);
    body_owned = false;
    const holds_probe = probe_owned;
    probe_owned = false;

    return .{
        .upstream = messages.PreparedRequest{
            .body = body,
            .client_protocol = client_protocol,
            .upstream_protocol = upstream_protocol,
            .operation = .{
                .model = .{
                    .target = .{
                        .url = remote.provider.chat_url,
                        .auth_header_line = remote.provider.auth_header_line,
                        .extra_header_line = remote.provider.extra_header_line,
                        .upstream_protocol = upstream_protocol,
                        .provider_ordinal = remote.provider.catalog_ordinal,
                        .model_name = model.name,
                        .provider_account_id = remote.provider.id,
                        .remote_id = remote.id,
                        .provider_kind = remote.provider.kind,
                        .api_surface = remote.api_surface,
                        .usage_dialect = remote.usage_dialect,
                        .pricing_calculator = remote.pricing_calculator,
                        .status = remote.status(),
                    },
                    .cache_key = .{
                        // Hand-built unit-test gateways may intentionally omit catalog
                        // ownership. Published production gateways always have a nonzero
                        // exact generation; reserve maxInt for those unmanaged fixtures.
                        .generation_id = if (generation_id != 0) generation_id else std.math.maxInt(u64),
                        .provider_ordinal = remote.provider.catalog_ordinal,
                    },
                    .streaming = fields.stream orelse false,
                    .holds_probe = holds_probe,
                },
            },
            .runtime_handle = gateway.gateway.catalog_handle.clone(),
        },
    };
}
