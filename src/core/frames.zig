//! The collections an encoder has open, innermost last: the first `held` of them inline, and
//! past those in memory from the allocator a write was given. With none, a value nested
//! deeper is `DepthLimit`.
const std = @import("std");
const EncodeError = @import("context.zig").EncodeError;

/// How many frames are held inline.
pub const held = 64;

pub fn Frames(comptime Frame: type) type {
    return struct {
        const Self = @This();

        allocator: ?std.mem.Allocator,
        open: std.ArrayList(Frame),
        inline_frames: [held]Frame,

        /// Starts `frames` where it lies, which it does not leave: its first frames are held in it.
        pub fn init(frames: *Self, allocator: ?std.mem.Allocator) void {
            frames.allocator = allocator;
            frames.open = .initBuffer(&frames.inline_frames);
        }

        pub fn deinit(frames: *Self) void {
            if (frames.open.items.ptr != &frames.inline_frames) frames.open.deinit(frames.allocator.?);
            frames.* = undefined;
        }

        /// The innermost frame, until one is pushed or popped.
        pub fn top(frames: *Self) ?*Frame {
            const items = frames.open.items;
            return if (items.len == 0) null else &items[items.len - 1];
        }

        pub fn push(frames: *Self, frame: Frame) EncodeError!void {
            if (frames.open.items.len == frames.open.capacity) {
                const allocator = frames.allocator orelse return error.DepthLimit;
                if (frames.open.items.ptr == &frames.inline_frames) {
                    var grown: std.ArrayList(Frame) = .empty;
                    try grown.ensureTotalCapacity(allocator, held * 2);
                    grown.appendSliceAssumeCapacity(frames.open.items);
                    frames.open = grown;
                } else try frames.open.ensureUnusedCapacity(allocator, 1);
            }
            frames.open.appendAssumeCapacity(frame);
        }

        pub fn pop(frames: *Self) ?Frame {
            return frames.open.pop();
        }
    };
}

test "frames past the inline ones are held on the allocator, and refused without one" {
    const testing = std.testing;
    for ([_]?std.mem.Allocator{ testing.allocator, null }) |allocator| {
        var frames: Frames(usize) = undefined;
        frames.init(allocator);
        defer frames.deinit();
        try testing.expectEqual(null, frames.top());
        for (0..held) |i| try frames.push(i);
        if (allocator == null) {
            try testing.expectError(error.DepthLimit, frames.push(held));
        } else for (held..held * 3) |i| try frames.push(i);
        var left = frames.open.items.len;
        while (left > 0) : (left -= 1) {
            try testing.expectEqual(left - 1, frames.top().?.*);
            try testing.expectEqual(left - 1, frames.pop());
        }
        try testing.expectEqual(null, frames.pop());
    }
}
