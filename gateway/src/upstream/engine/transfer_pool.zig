const std = @import("std");
const curl = @import("../curl.zig");
const c = curl.c;
const transport_mod = @import("transport.zig");
const UpstreamTransport = transport_mod.UpstreamTransport;
const UpstreamTransfer = @import("transfer.zig").UpstreamTransfer;

// Reusable CURL easy-handle slot pool: acquire/recycle/destroy transfers and
// the active-array/request-map indexing. All functions operate on the
// shard-local `*UpstreamTransport` and run on the owning shard thread.

pub fn findRequest(engine: *UpstreamTransport, request_id: u64) ?*UpstreamTransfer {
    return engine.requests.get(request_id);
}

pub fn destroyTransfer(engine: *UpstreamTransport, transfer: *UpstreamTransfer) void {
    _ = engine.requests.remove(transfer.context.?.token.request_id);
    _ = c.curl_multi_remove_handle(engine.multi, transfer.easy);
    recycleTransfer(engine, transfer);
}

// swapRemove fills the hole with the old last element. Repair its direct
// index immediately; completion and cancellation trust this field for
// O(1) removal and must never observe the stale former-last position.
pub fn removeActive(engine: *UpstreamTransport, index: usize) *UpstreamTransfer {
    std.debug.assert(index < engine.active.items.len);
    const removed = engine.active.swapRemove(index);
    if (index < engine.active.items.len) engine.active.items[index].active_index = index;
    // Per-target isolation counter mirrors active membership.
    engine.releaseTarget(removed);
    return removed;
}

pub fn acquireTransfer(engine: *UpstreamTransport) !*UpstreamTransfer {
    if (engine.idle_transfers.pop()) |transfer| {
        engine.transfer_pool_stats.reused += 1;
        return transfer;
    }
    const transfer = try engine.allocator.create(UpstreamTransfer);
    errdefer engine.allocator.destroy(transfer);
    const easy = c.curl_easy_init() orelse return error.CurlEasyInitFailed;
    errdefer c.curl_easy_cleanup(easy);
    if (engine.lifecycle_probe) |probe| {
        _ = probe.easy_handles_created.fetchAdd(1, .monotonic);
        _ = probe.live_easy_handles.fetchAdd(1, .release);
    }
    errdefer if (engine.lifecycle_probe) |probe| {
        _ = probe.live_easy_handles.fetchSub(1, .acq_rel);
    };
    transfer.* = .{ .allocator = engine.allocator, .easy = easy, .sink = engine.sink, .engine = engine };
    try transfer.configureInvariant();
    engine.transfer_pool_stats.initialized += 1;
    engine.transfer_pool_stats.invariant_configurations += 1;
    return transfer;
}

pub fn recycleTransfer(engine: *UpstreamTransport, transfer: *UpstreamTransfer) void {
    // POSTFIELDS is borrowed and PRIVATE/userdata point into this slot. Clear
    // every such association while the body and slot are still alive. If any
    // clear fails, cleanup the easy handle instead of admitting an unknown
    // state to the pool.
    const clean = transfer.clearRequestOptions();
    transfer.releaseRequest();
    // Return the lazy MCP sidecar (if one was acquired) to the engine's bounded
    // idle pool; an over-cap return frees it. The sidecar is zeroed/reset
    // between requests here, so a recycled sidecar never leaks the previous
    // request's headers or captured session id.
    transfer.returnSidecar();
    if (!clean) return destroySlot(engine, transfer);
    if (engine.idle_transfers.items.len < transport_mod.max_idle_transfers) {
        engine.idle_transfers.append(engine.allocator, transfer) catch destroySlot(engine, transfer);
    } else {
        destroySlot(engine, transfer);
    }
}

pub fn destroySlot(engine: *UpstreamTransport, transfer: *UpstreamTransfer) void {
    // A destroyed slot is normally already recycled (prepared/context null),
    // but teardown and tests may destroy a live slot directly. Detach every
    // request-varying option while the body is alive, then free request-owned
    // memory before the easy handle, mirroring the recycle ordering.
    if (transfer.prepared != null or transfer.context != null) {
        _ = transfer.clearRequestOptions();
        transfer.releaseRequest();
    }
    // cleanup ends every remaining libcurl reference. This order also keeps
    // the slist alive if clearing HTTPHEADER itself was the operation which
    // failed and forced destruction instead of pooling.
    c.curl_easy_cleanup(transfer.easy);
    if (engine.lifecycle_probe) |probe| {
        _ = probe.live_easy_handles.fetchSub(1, .acq_rel);
    }
    if (transfer.headers) |headers| {
        // Only heap-owned slists (chat/messages cache) are freed here; the
        // inline MCP node pool lives in the lazy sidecar and is freed below.
        if (transfer.headers_owned) {
            c.curl_slist_free_all(headers);
            engine.transfer_pool_stats.header_lists_freed += 1;
        }
    }
    // Free a sidecar still held by a destroyed slot (the recycle path normally
    // returned it to the idle pool before reaching here).
    if (transfer.sidecar) |sidecar| {
        transfer.sidecar = null;
        engine.allocator.destroy(sidecar);
    }
    engine.allocator.destroy(transfer);
    engine.transfer_pool_stats.destroyed += 1;
}
