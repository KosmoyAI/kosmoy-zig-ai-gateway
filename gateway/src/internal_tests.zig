// Internal subsystem tests: scheduler, upstream transport, data plane (net),
// platform and debug.
//
// These files are part of the `kosmoy-gateway` library but not reachable from the
// `root.zig` test block, so they run in their own artifact. Every subsystem
// package is imported through its facade (architecture-facades refactor) — the
// scheduler/upstream/net/platform/debug modules below. Each package's own
// colocated tests additionally run in that module's dedicated test artifact;
// this root keeps the data-plane graphs compiled in one private place.
test {
    // Scheduler: bounded command/completion queues and worker selection.
    _ = @import("kosmoy-gateway-scheduler");

    // Upstream transport: libcurl transfer slots, cancellation and indexing.
    _ = @import("kosmoy-gateway-upstream");

    // GatewayShard and low-level socket helpers.
    _ = @import("kosmoy-gateway-net");
    _ = @import("kosmoy-gateway-platform");

    // Allocator tracking used by the debug memory endpoint.
    _ = @import("kosmoy-gateway-debug");
}
