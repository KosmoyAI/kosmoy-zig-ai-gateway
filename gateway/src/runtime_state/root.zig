// `kosmoy-gateway-runtime-state` module facade.
//
// The immutable serving runtime state: catalog generation lifecycle
// (`catalog.zig` — `RuntimeManager`/`RuntimeHandle`), Virtual Gateway
// snapshots and the locked Registry (`registry.zig` — `Registry`/
// `VirtualGateway`/`Handle`/auth slots/bounds) and the RAM publish/install
// contract (`sync.zig`). Serving-only: this module never reaches the control
// plane or a database, so data-plane modules can import it freely.
//
// Per ADR 0022 the `catalog` and `sync` namespaces are kept (`sync` is
// consumed by the runtime synchronizer in `runtime_remote`); the `registry`
// implementation namespace and the unused direct identity types are private.
// The remaining registry concepts are promoted direct.
const std = @import("std");

pub const catalog = @import("catalog.zig");
pub const sync = @import("sync.zig");

pub const RuntimeManager = catalog.RuntimeManager;
pub const RuntimeHandle = catalog.RuntimeHandle;
pub const VirtualGateway = @import("registry.zig").VirtualGateway;
pub const Handle = @import("registry.zig").Handle;
pub const Registry = @import("registry.zig").Registry;
pub const GatewayBuild = @import("registry.zig").GatewayBuild;
pub const AuthSlot = @import("registry.zig").AuthSlot;
pub const AuthPublisher = @import("registry.zig").AuthPublisher;
pub const max_gateways = @import("registry.zig").max_gateways;
pub const max_models_per_gateway = @import("registry.zig").max_models_per_gateway;
pub const max_mcps_per_gateway = @import("registry.zig").max_mcps_per_gateway;
pub const max_name_bytes = @import("registry.zig").max_name_bytes;

test {
    _ = @import("catalog.zig");
    _ = @import("registry.zig");
    _ = @import("sync.zig");
}
