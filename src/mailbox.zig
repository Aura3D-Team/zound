//! A latest-value slot from one thread to another that never waits: a triple buffer. The producer always has a free
//! slot to write and the consumer always reads the newest complete value. Values published between two reads merge,
//! and only the last is seen, which is what control state (gain, position, play and stop) wants.

const std = @import("std");

/// For one thread that writes and one that reads.
pub fn Mailbox(comptime T: type) type {
    return struct {
        const Self = @This();

        /// One slot each for the writer, the reader and the value in between.
        values: [3]T = undefined,
        /// The index of the slot in between, with `ready` set while it holds a value not yet read.
        middle: std.atomic.Value(u8) = .init(1),
        /// The producer's slot. Only the producer touches it.
        write: u8 = 2,
        /// The consumer's slot. Only the consumer touches it.
        read: u8 = 0,

        const ready: u8 = 4;
        const index: u8 = 3;

        /// Replaces the pending value, if any. Producer only.
        pub fn publish(self: *Self, value: T) void {
            self.values[self.write] = value;
            self.write = self.middle.swap(self.write | ready, .acq_rel) & index;
        }

        /// The newest published value, or null when nothing new arrived. Consumer only.
        pub fn consume(self: *Self) ?T {
            if (self.middle.load(.acquire) & ready == 0) return null;
            self.read = self.middle.swap(self.read, .acq_rel) & index;
            return self.values[self.read];
        }
    };
}

test "only the newest value arrives" {
    var mailbox: Mailbox(u32) = .{};
    try std.testing.expectEqual(null, mailbox.consume());
    mailbox.publish(1);
    mailbox.publish(2);
    try std.testing.expectEqual(2, mailbox.consume());
    try std.testing.expectEqual(null, mailbox.consume());
    mailbox.publish(3);
    try std.testing.expectEqual(3, mailbox.consume());
}
