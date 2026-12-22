//! Scaffolding more than one test file needs: a record to read lines into, a
//! file on disk to read them from, and a stream that is not a file.
//!
//! Nothing here is part of the package. It is imported by the test files and
//! by nothing else, so it costs a consumer nothing.

const std = @import("std");
const testing = std.testing;
const core = @import("../core.zig");

/// The smallest record worth reading: a string and a number. `strand_test.zig` and
/// `fuzz.zig` have their own, richer, because what they are about is what a
/// line can go wrong in; the readers are about the lines themselves.
pub const Event = struct {
    kind: []const u8,
    at: u64 = 0,
};

/// A file in a temporary directory, holding `bytes`, open once for reading
/// with a reader over it and once for appending to it while it is read.
///
/// Both handles are needed together often enough to be worth one struct: a
/// backwards read wants only the first, and a follower wants both, since what
/// it is being asked about is a file that grows under it.
pub const Fixture = struct {
    tmp: testing.TmpDir,
    /// Open for reading. Reading is also what asking a file's attributes
    /// needs, which is why the follower is given this one.
    file: std.Io.File,
    /// The same file, open for writing.
    write_file: std.Io.File,
    reader: std.Io.File.Reader,
    buffer: []u8,
    write_buffer: []u8,

    pub fn init(bytes: []const u8, buffer_len: usize) !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "log.jsonl", .data = bytes });

        const write_file = try tmp.dir.openFile(testing.io, "log.jsonl", .{ .mode = .write_only });
        errdefer write_file.close(testing.io);
        const file = try tmp.dir.openFile(testing.io, "log.jsonl", .{});
        errdefer file.close(testing.io);

        const buffer = try testing.allocator.alloc(u8, buffer_len);
        errdefer testing.allocator.free(buffer);
        const write_buffer = try testing.allocator.alloc(u8, buffer_len);
        return .{
            .tmp = tmp,
            .file = file,
            .write_file = write_file,
            .reader = file.reader(testing.io, buffer),
            .buffer = buffer,
            .write_buffer = write_buffer,
        };
    }

    pub fn deinit(self: *Fixture) void {
        testing.allocator.free(self.buffer);
        testing.allocator.free(self.write_buffer);
        self.file.close(testing.io);
        self.write_file.close(testing.io);
        self.tmp.cleanup();
        self.* = undefined;
    }
};

/// A `std.Io.Reader` over bytes already in memory that hands them over
/// `chunk` at a time through a buffer of the caller's size, and can neither
/// seek nor say how long it is.
///
/// A pipe, in other words. It is what a reader's own buffer being smaller
/// than a line looks like, without a file having to exist for it.
pub const Chunked = struct {
    rest: []const u8,
    chunk: usize,
    interface: std.Io.Reader,

    pub fn init(bytes: []const u8, buffer: []u8, chunk: usize) Chunked {
        return .{
            .rest = bytes,
            .chunk = chunk,
            .interface = .{
                .vtable = &.{ .stream = stream },
                .buffer = buffer,
                .seek = 0,
                .end = 0,
            },
        };
    }

    fn stream(io_reader: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *Chunked = @alignCast(@fieldParentPtr("interface", io_reader)); // safe: this vtable is installed only on a Chunked's own `interface` field
        if (self.rest.len == 0) return error.EndOfStream;
        const room = @backingInt(limit.min(.limited(self.rest.len)));
        const take = @max(@min(self.chunk, room), 1);
        const n = try w.write(self.rest[0..take]);
        self.rest = self.rest[n..];
        return n;
    }
};

/// `count` texts of ASCII letters, digits, `-` and `_`, all of one Wyhash of
/// seed 0 where `lead`, at most 40 bytes, is hashed before each: they differ
/// in 8 bytes alone, which the hash multiplies by the 8 after them made zero,
/// those being its own running state there.
pub fn collidingTexts(arena: std.mem.Allocator, lead: []const u8, count: usize) error{OutOfMemory}![]const []const u8 {
    // The hash runs three states, each over 16 bytes of a 48-byte block: the first whose last 8
    // are past `lead`, so that the rest of the first block can choose what that state is.
    const lane = (lead.len + 7) / 16;
    var buffer: [48]u8 = @splat('h');
    const head = buffer[0 .. buffer.len - lead.len];
    var state: [8]u8 = undefined;
    var attempt: u32 = 0;
    // One in 2^16 or so spells a state of those bytes too.
    search: while (true) : (attempt += 1) {
        spell(head[16 * lane + 8 - lead.len ..][0..8], attempt);
        var running: std.hash.Wyhash = .init(0);
        running.update(lead);
        running.update(head);
        running.update("."); // past the block, which goes into the state
        std.mem.writeInt(u64, &state, running.state[lane], .little);
        for (state) |b| if (!std.ascii.isAlphanumeric(b) and b != '-' and b != '_') continue :search;
        break;
    }
    // The second block: the state's own 16 bytes, and enough after them that it is a whole one.
    const before: [32]u8 = @splat('b');
    const tail: [33]u8 = @splat('t');
    const texts = try arena.alloc([]const u8, count);
    for (texts, 0..) |*text, i| {
        var number: [8]u8 = undefined;
        spell(&number, @intCast(i));
        text.* = try std.mem.concat(arena, u8, &.{ head, before[0 .. 16 * lane], &number, &state, &tail });
    }
    return texts;
}
/// `n` in 8 letters, `a` to `p`.
fn spell(out: *[8]u8, n: u32) void {
    for (out, 0..) |*letter, place| letter.* = 'a' + @as(u8, @truncate((n >> @intCast(4 * place)) & 15));
}

/// A map's key that its own serializer spells into a buffer on its stack,
/// gone once that call returns: what an encoder holds of a key past the call
/// must be a copy. Two keys spelled one after the other share the buffer's
/// place, so a key held by its slice reads as the next.
pub const StackKey = struct {
    name: []const u8,
    pub fn strandSerialize(self: StackKey, access: anytype) @TypeOf(access.*).Error!void {
        var spelled: [16]u8 = undefined;
        @memcpy(spelled[0..self.name.len], self.name);
        try access.write(@as([]const u8, spelled[0..self.name.len]));
    }
};
/// A map keyed by `StackKey`s.
pub fn StackKeyed(comptime V: type) type {
    return struct {
        pairs: []const core.Pair(StackKey, V),
        pub fn strandSerialize(self: @This(), access: anytype) @TypeOf(access.*).Error!void {
            try access.writePairs(self.pairs);
        }
    };
}
/// `{a: 1, b: 2}`, then `{a: 1, a: 2}`, keyed by `StackKey`s named `prefix ++ "a"` and so on.
pub fn stackKeyed(comptime prefix: []const u8) [2]StackKeyed(u8) {
    return .{
        .{ .pairs = &.{ .{ .key = .{ .name = prefix ++ "a" }, .value = 1 }, .{ .key = .{ .name = prefix ++ "b" }, .value = 2 } } },
        .{ .pairs = &.{ .{ .key = .{ .name = prefix ++ "a" }, .value = 1 }, .{ .key = .{ .name = prefix ++ "a" }, .value = 2 } } },
    };
}

/// An allocator whose blocks start `offset` bytes past a multiple of 64, for
/// what must come out the same wherever memory lies. A block asked for at an
/// alignment `offset` does not give starts at the multiple itself. Nothing
/// grows in place, and the size of every request is kept, in order.
pub const Placed = struct {
    offset: usize,
    sizes: std.ArrayList(usize) = .empty,

    const base: std.mem.Alignment = .@"64";

    pub fn deinit(self: *Placed) void {
        self.sizes.deinit(testing.allocator);
    }
    pub fn allocator(self: *Placed) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = allocate, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = release } };
    }
    fn skipped(self: *const Placed, alignment: std.mem.Alignment) usize {
        return if (alignment.check(self.offset)) self.offset else 0;
    }
    fn allocate(raw: *anyopaque, n: usize, alignment: std.mem.Alignment, address: usize) ?[*]u8 {
        const self: *Placed = @ptrCast(@alignCast(raw)); // allocator's pointer is its live Placed.
        self.sizes.append(testing.allocator, n) catch return null;
        const skip = self.skipped(alignment);
        const whole = testing.allocator.rawAlloc(n + skip, alignment.max(base), address) orelse return null;
        return whole + skip;
    }
    fn release(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, address: usize) void {
        const self: *Placed = @ptrCast(@alignCast(raw)); // allocator's pointer is its live Placed.
        const skip = self.skipped(alignment);
        testing.allocator.rawFree((memory.ptr - skip)[0 .. memory.len + skip], alignment.max(base), address);
    }
};

/// What an owner reports of the memory it took.
const Use = struct { requested_peak: usize, retained_bytes: usize, allocator_resident_bytes: usize };

fn useOf(comptime make: anytype, placed: *Placed, limits: core.Limits) !Use {
    var owner = try make(placed.allocator(), limits);
    defer owner.deinit();
    return .{ .requested_peak = owner.requested_peak, .retained_bytes = owner.retained_bytes, .allocator_resident_bytes = owner.allocator_resident_bytes };
}

/// Holds `make`, which gives an owner on the allocator under the limits, to
/// the same requests and the same report over blocks at 0 and at 8 past a
/// multiple of 16; and to an allocation limit of exactly what it used passing
/// over both, and one byte less refused over both.
pub fn expectPlacedAlike(comptime make: anytype) !void {
    var even: Placed = .{ .offset = 0 };
    defer even.deinit();
    var odd: Placed = .{ .offset = 8 };
    defer odd.deinit();
    const used = try useOf(make, &even, .{});
    try testing.expectEqual(used, try useOf(make, &odd, .{}));
    try testing.expectEqualSlices(usize, even.sizes.items, odd.sizes.items);
    const most = @max(used.requested_peak, used.allocator_resident_bytes);
    for ([_]*Placed{ &even, &odd }) |placed| {
        try testing.expectEqual(used, try useOf(make, placed, .{ .allocation_bytes = .fromRaw(most) }));
        try testing.expectError(error.AllocationLimit, useOf(make, placed, .{ .allocation_bytes = .fromRaw(most - 1) }));
    }
}
