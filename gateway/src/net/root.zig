// `kosmoy-gateway-net` module facade (the data plane).
//
// The fused execution data plane: the coordinator (`server.zig`), the fused
// shard (`shard.zig` — `GatewayShard` + `GatewayShard.Limits`), the connection
// state machine (`client_session.zig`) and the epoll/output heap helpers. The
// `net/shard/*` implementation files (`read_path`, `write_path`, `admission`,
// `upstream_bridge`, `metrics`) are internal to this package and never exported,
// as are the epoll/output-heap helpers (`epoll.zig`, `output_heap.zig`).
//
// `Server` owns the shards and the preparation pool and is the production data
// plane surface. `GatewayShard` and `ClientSession` are exposed at the facade
// root ONLY for the public test surface (`tests/all.zig`) — they are testing-only
// surface, not a general application API (FUTURE SPLIT candidate: move them to
// an internal test-only surface).
const std = @import("std");

pub const Server = @import("server.zig").Server;

// Testing-only surface: the fused shard and the connection state machine are
// referenced by the public test suite (tests/all.zig). Not general application
// APIs; a future pass may split them to an internal test-only surface.
pub const GatewayShard = @import("shard.zig").GatewayShard;
pub const ClientSession = @import("client_session.zig").ClientSession;

test {
    _ = @import("server.zig");
    _ = @import("shard.zig");
    _ = @import("client_session.zig");
    _ = @import("epoll.zig");
    _ = @import("output_heap.zig");
    _ = @import("tombstones.zig");
}
