// Shared primitive types.
//
// These aliases document intent at call sites without wrapping the integers in
// heavier structs.  On the hot path they compile to the same machine values.
pub const ShardId = u16;
pub const SessionId = u64;
// Owned by the platform layer: the Linux syscall wrappers define the canonical
// `Fd` and the data plane re-exports it so call sites read `types.Fd`.
pub const Fd = @import("linux.zig").Fd;
