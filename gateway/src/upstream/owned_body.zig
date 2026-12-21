const std = @import("std");

/// One request-body allocation and the logical bytes it currently exposes.
pub const OwnedBody = struct {
    allocation: []u8,
    bytes: []u8,

    pub const empty: OwnedBody = .{ .allocation = &.{}, .bytes = &.{} };

    pub fn fromAllocation(allocation: []u8) OwnedBody {
        return .{ .allocation = allocation, .bytes = allocation };
    }

    pub fn deinit(self: OwnedBody, allocator: std.mem.Allocator) void {
        allocator.free(self.allocation);
    }

    pub fn len(self: OwnedBody) usize {
        return self.bytes.len;
    }

    pub fn ptr(self: OwnedBody) [*]u8 {
        return self.bytes.ptr;
    }

    pub fn setLength(self: *OwnedBody, new_len: usize) void {
        std.debug.assert(new_len <= self.allocation.len);
        self.bytes = self.allocation[0..new_len];
    }
};
