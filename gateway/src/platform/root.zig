// `kosmoy-gateway-platform` module facade.
//
// The Linux-first platform leaf: syscall wrappers (`linux.zig`), the signal
// monitor (`process_signals.zig`), and the shared primitive identity types
// (`types.zig` — `ShardId`/`SessionId`/`Fd`, moved from `net/`) plus the raw
// `SocketAddress` (`address.zig`, moved from `net/`). std-only: nothing above
// this module may be imported by a platform leaf.
//
// Per ADR 0022 the supported domain namespaces (`linux`, `process_signals`,
// `types`) stay; the `address` implementation namespace and the direct
// syscall/signal duplicates that are only ever reached through the
// `linux`/`process_signals` namespaces are private.
const std = @import("std");

pub const linux = @import("linux.zig");
pub const process_signals = @import("process_signals.zig");
pub const types = @import("types.zig");

// Promoted direct (consumed via the `types`/whole-module alias by net/shard,
// scheduler and control): the primitive identity types and the raw
// `SocketAddress`. The `address` namespace itself is private.
pub const Fd = types.Fd;
pub const ShardId = types.ShardId;
pub const SessionId = types.SessionId;
pub const SocketAddress = @import("address.zig").SocketAddress;

test {
    _ = @import("linux.zig");
    _ = @import("process_signals.zig");
    _ = @import("types.zig");
    _ = @import("address.zig");
}
