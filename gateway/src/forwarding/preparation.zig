const messages = @import("kosmoy-gateway-upstream").messages;
const errors = @import("errors.zig");

// The outcome of one prepared request, owned by the forwarding pipeline.
//
// Re-homed from `src/upstream/messages.zig` so the transport contract bag never
// depends on the forwarding pipeline (`upstream → forwarding` must not exist).
// `forwarding` produces both arms, the scheduler and the shard transport
// consume them, and a locally-rendered error body (`LocalResponse`) never
// reaches the transport.
pub const Preparation = union(enum) {
    upstream: messages.PreparedRequest,
    // A locally-rendered semantic error: the owned error body plus the typed
    // failure that produced it (the worker stamps outcome/attribution from the
    // failure before only the body crosses the completion queue).
    response: LocalResponse,
};

pub const LocalResponse = struct {
    body: []u8,
    failure: errors.PreparationFailure,
};
