const std = @import("std");
const messages = @import("kosmoy-gateway-upstream").messages;
const virtual_gateway = @import("kosmoy-gateway-runtime-state");
const preparation = @import("preparation.zig");

pub const OwnedBody = @import("kosmoy-gateway-upstream").OwnedBody;

// The preparation seam: the API layer supplies behavior, the scheduler's
// preparation workers consume it. This is the *only* function-pointer
// indirection on the preparation hot path and it already existed before the
// facade refactor (`scheduler.RequestPreparer`); it is re-homed here so the
// routing layer does not depend on the scheduler to supply the scheduler's own
// contract.
//
// The current `prepareFn` takes no context pointer. Adding one would require
// every producer to carry an owned context and is a deliberate future change;
// no current producer has such a need.
pub const Preparer = struct {
    prepareFn: *const fn (std.mem.Allocator, virtual_gateway.Handle, messages.ClientProtocol, ?messages.RouteMeta, OwnedBody, bool) anyerror!preparation.Preparation,

    pub fn prepare(self: Preparer, allocator: std.mem.Allocator, gateway: virtual_gateway.Handle, client_protocol: messages.ClientProtocol, route_meta: ?messages.RouteMeta, body: OwnedBody, keep_alive: bool) !preparation.Preparation {
        return self.prepareFn(allocator, gateway, client_protocol, route_meta, body, keep_alive);
    }
};

/// A named ownership handoff for request bodies. The returned slice is the
/// same allocation; this helper documents that the caller must not free or
/// retain `body` after the handoff. It deliberately performs no copy.
pub fn moveBody(body: *OwnedBody) OwnedBody {
    const owned = body.*;
    body.* = .empty;
    return owned;
}

/// Release the current owned body and leave an empty sentinel behind. The
/// separate ownership bit is intentional: a valid allocator allocation may
/// have zero length, so slice length cannot be used as an ownership sentinel.
pub fn freeBody(allocator: std.mem.Allocator, body: *OwnedBody, owned: *bool) void {
    if (!owned.*) return;
    const allocation = body.*;
    body.* = .empty;
    owned.* = false;
    allocation.deinit(allocator);
}
