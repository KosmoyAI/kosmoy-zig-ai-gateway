// `kosmoy-gateway-forwarding` module facade.
//
// The request-preparation pipeline: the shared model preparation logic
// (`prepare.zig` — kept narrow as the `prepare` namespace, consumed by
// `api/chat.zig` and `api/messages.zig`), the protocol-neutral failure kinds
// (`errors.zig`), the re-homed preparation outcome types (`preparation.zig` —
// `Preparation` / `LocalResponse`, moved from `upstream/messages.zig`), the
// preparation seam (`preparer.zig` — `Preparer`, moved from
// `scheduler/preparation_pool.zig`) and the routing-field extraction shared
// with the wire-format adapters (`route_fields.zig`).
//
// Per ADR 0022 the `errors`/`preparation`/`preparer`/`route_fields`
// implementation namespaces are private; the semantic types they define are
// promoted to the root (the outcome types are also reachable through the
// signatures the data plane composes).
//
// Dependency door: `forwarding → upstream` (for `PreparedRequest` /
// `PreparedOperation`). `upstream → forwarding` does not exist.
const std = @import("std");

const prepare_mod = @import("prepare.zig");
const preparation = @import("preparation.zig");
const errors = @import("errors.zig");
const preparer = @import("preparer.zig");

pub const prepare = prepare_mod;

pub const Outcome = prepare_mod.Outcome;
pub const Preparation = preparation.Preparation;
pub const LocalResponse = preparation.LocalResponse;
pub const PreparationFailure = errors.PreparationFailure;
pub const FailureKind = errors.FailureKind;
pub const outcomeOfFailure = errors.outcomeOfFailure;
pub const Preparer = preparer.Preparer;
pub const moveBody = preparer.moveBody;
pub const freeBody = preparer.freeBody;
pub const OwnedBody = preparer.OwnedBody;

test {
    _ = @import("prepare.zig");
    _ = @import("errors.zig");
    _ = @import("preparation.zig");
    _ = @import("preparer.zig");
    _ = @import("route_fields.zig");
}
