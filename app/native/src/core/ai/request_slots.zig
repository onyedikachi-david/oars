//! Shared provider-request quota across tests, turns, summaries, and Exa calls.

const std = @import("std");
const types = @import("types.zig");

pub const Limiter = struct {
    active: std.atomic.Value(usize) = .init(0),
    max_slots: usize = types.max_provider_requests,

    pub fn tryAcquire(self: *Limiter) bool {
        var current = self.active.load(.acquire);
        while (current < self.max_slots) {
            if (self.active.cmpxchgWeak(current, current + 1, .acq_rel, .acquire)) |observed| {
                current = observed;
                continue;
            }
            return true;
        }
        return false;
    }

    pub fn release(self: *Limiter) void {
        const previous = self.active.fetchSub(1, .acq_rel);
        std.debug.assert(previous > 0);
    }

    pub fn count(self: *const Limiter) usize {
        return self.active.load(.acquire);
    }
};

test "provider request limiter admits exactly two slots" {
    var limiter = Limiter{};
    try std.testing.expect(limiter.tryAcquire());
    try std.testing.expect(limiter.tryAcquire());
    try std.testing.expect(!limiter.tryAcquire());
    limiter.release();
    try std.testing.expect(limiter.tryAcquire());
    limiter.release();
    limiter.release();
    try std.testing.expectEqual(@as(usize, 0), limiter.count());
}
