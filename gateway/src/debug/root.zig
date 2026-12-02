// `kosmoy-gateway-debug` module facade.
//
// The development memory observability leaf (`memory.zig`: allocator tracking +
// /proc readers). std-only. Per ADR 0022 the `memory` namespace is the
// supported domain concept (consumed by main, api/debug and the test suite);
// `Tracking` is additionally promoted direct for the colocated transport test.
const std = @import("std");

pub const memory = @import("memory.zig");

pub const Tracking = memory.Tracking;

test {
    _ = @import("memory.zig");
}
