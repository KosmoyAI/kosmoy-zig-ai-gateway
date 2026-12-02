// `kosmoy-gateway-scheduler` module facade.
//
// The preparation scheduler: the bounded cross-thread queues
// (`bounded_queues.zig`), the request directory and worker pool
// (`preparation_pool.zig`) and the stale-identity directory
// (`preparation_scheduler.zig`). Per ADR 0022 the facade root exposes the
// cross-thread contract types directly — the pool, the completion lanes and the
// promoted queue primitives net consumes (`PreparedStart`, `PreparedInbox`,
// `completionOwnedBytes`). The implementation namespaces are private.
const std = @import("std");

const preparation_pool = @import("preparation_pool.zig");
const bounded_queues = @import("bounded_queues.zig");

pub const PreparationPool = preparation_pool.PreparationPool;
pub const RequestContext = preparation_pool.RequestContext;
pub const Completion = bounded_queues.Completion;
pub const CompletionQueue = bounded_queues.CompletionQueue;
pub const max_lane_pairs = bounded_queues.max_lane_pairs;
pub const max_pending_admissions = preparation_pool.max_pending_admissions;
pub const max_pending_admission_bytes = preparation_pool.max_pending_admission_bytes;

// Cross-thread queue primitives consumed by `net/shard/*` (promoted from
// `bounded_queues.zig`, which is private).
pub const PreparedStart = bounded_queues.PreparedStart;
pub const PreparedInbox = bounded_queues.PreparedInbox;
pub const completionOwnedBytes = bounded_queues.completionOwnedBytes;

test {
    _ = @import("preparation_pool.zig");
    _ = @import("bounded_queues.zig");
    _ = @import("preparation_scheduler.zig");
}
