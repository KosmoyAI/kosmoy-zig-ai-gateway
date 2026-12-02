// Public library surface.
//
// Zig has no hidden package magic here: importing "kosmoy-gateway" gives users
// exactly the symbols re-exported from this file. This is the product/
// application surface: the supported subsystem facades plus the application
// concepts (`config`, `bootstrap`).
// Implementation files are owned by their facade modules and are never
// re-exported from here.
//
// Canonical names:
//   - `api`           routing + wire-format adapters (`kosmoy-gateway-api`)
//   - `catalog`       the immutable serving catalog (`kosmoy-gateway-catalog`)
//   - `config`        process/environment configuration (application)
//   - `bootstrap`     startup runtime loading (application)
//   - `debug`         development allocator tracker (`kosmoy-gateway-debug`)
//   - `http`          HTTP framing (`kosmoy-gateway-http`)
//   - `net`           the data plane: `Server` (production);
//                     `GatewayShard`/`ClientSession` testing-only
//                     (`kosmoy-gateway-net`)
//   - `provider`      provider parsing/ownership (`kosmoy-gateway-provider`)
//   - `runtime_state` immutable serving runtime state (`kosmoy-gateway-runtime-state`)
//   - `security`      jwt/auth/secrets/user tokens/passwords
//                     (`kosmoy-gateway-security`)
//   - `telemetry`     per-request records + staging (`kosmoy-gateway-telemetry`)
//   - `telemetry_http` the bounded usage-event publisher
//   - `upstream`      upstream contract bag, client framing, curl lifecycle
//                     (`kosmoy-gateway-upstream`)
pub const api = @import("kosmoy-gateway-api");
pub const bootstrap = @import("app/bootstrap.zig");
pub const catalog = @import("kosmoy-gateway-catalog");
pub const config = @import("app/config.zig");
pub const debug = @import("kosmoy-gateway-debug");
pub const http = @import("kosmoy-gateway-http");
pub const net = @import("kosmoy-gateway-net");
pub const provider = @import("kosmoy-gateway-provider");
pub const runtime_state = @import("kosmoy-gateway-runtime-state");
pub const runtime_remote = @import("kosmoy-gateway-runtime-remote");
pub const security = @import("kosmoy-gateway-security");
pub const telemetry = @import("kosmoy-gateway-telemetry");
pub const telemetry_http = @import("kosmoy-gateway-telemetry-http");
pub const upstream = @import("kosmoy-gateway-upstream");

test {
    // Every facade module compiles through its own package and dependency
    // doors; importing them here makes `zig build test` verify each facade root.
    // (Each package's tests run in its own module artifact — Zig 0.16 test
    // artifacts select only tests compiled into the rooted module's package.)
    _ = @import("kosmoy-gateway-platform");
    _ = @import("kosmoy-gateway-time");
    _ = @import("kosmoy-gateway-debug");
    _ = @import("kosmoy-gateway-security");
    _ = @import("kosmoy-gateway-upstream");
    _ = @import("kosmoy-gateway-forwarding");
    _ = @import("kosmoy-gateway-scheduler");
    _ = @import("kosmoy-gateway-runtime-state");
    _ = @import("kosmoy-gateway-telemetry");
    _ = @import("kosmoy-gateway-telemetry-http");
    _ = @import("kosmoy-gateway-api");
    _ = @import("kosmoy-gateway-net");
}
