const std = @import("std");
const http = @import("kosmoy-gateway-http");
const response = http.response;
const status = @import("status.zig");
const proc = @import("kosmoy-gateway-debug").memory;

// Debug memory handler for `GET /debug/memory`.
//
// The route exists unconditionally in the table, but it serves only while
// `proc.enabled` is true (set from `Config.track_allocations`). When disabled
// it returns the same 404 as an unknown path, so a production process without
// the flag exposes nothing extra. When enabled it returns allocator counters
// from the tracking wrapper plus `/proc/self` page/RSS/heap/stack figures. It
// never returns provider credentials, catalog contents, or request bytes.
pub fn memory(allocator: std.mem.Allocator, request: http.Request, keep_alive: bool) ![]u8 {
    _ = request;
    if (!proc.enabled) return status.notFound(allocator, keep_alive);
    // response.json concatenates head and body but does not consume body; the
    // caller retains it (existing callers pass static bodies).
    const body = try proc.renderJson(allocator);
    defer allocator.free(body);
    return response.json(allocator, 200, "OK", body, keep_alive);
}
