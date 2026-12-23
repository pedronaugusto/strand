//! `std.json.Value`, read and written as it stands, in the same bounded operation context as
//! every other value, with no `json.Value` made on the way. Precision follows
//! std.json.Value's integer/float/number_string alternatives. It holds an allocator, which
//! the core excludes from what it maps, so it is read by a seed and written event by event.
const std = @import("std");
const limit = @import("../core/limit.zig");
const core = @import("../core.zig");
const native = @import("Value.zig");

/// Reads one value.
pub const Read = struct {
    /// The allocator an array of the value keeps for growing later.
    growth: std.mem.Allocator,

    pub fn strandDeserializeSeed(seed: Read, access: anytype) @TypeOf(access.*).Error!std.json.Value {
        switch (try access.peek()) {
            .none => {
                _ = try access.read(?bool);
                return .null;
            },
            .boolean => return .{ .bool = try access.read(bool) },
            .text => return .{ .string = try access.read([]const u8) },
            .number => |lexeme| {
                const value: std.json.Value = .parseFromNumberSlice(lexeme.bytes);
                // Only one that keeps its digits holds them.
                if (value == .number_string) return .{ .number_string = try access.number() };
                try access.skip();
                return value;
            },
            .begin => |header| return if (header.kind == .sequence) seed.array(access) else seed.object(access),
            else => return error.UnexpectedType,
        }
    }
    fn array(seed: Read, access: anytype) @TypeOf(access.*).Error!std.json.Value {
        const c = access.cursor.context;
        var elements = try access.begin(.sequence);
        defer elements.abort();
        var items: []std.json.Value = &.{};
        var n: usize = 0;
        while (try elements.hasNext()) : (n += 1) {
            if (n == items.len) {
                // One past the limit has a place, and is refused before it is read into it.
                const most = c.limits.container_items +| 1;
                const known = if (n == 0) opened(access) else null;
                const grown = try c.alloc(std.json.Value, if (known) |count| @min(count, most) else try core.Context.grownCapacity(n, most));
                try c.chargeWork(n);
                @memcpy(grown[0..n], items[0..n]);
                items = grown;
            }
            items[n] = try elements.elementSeed(seed);
        }
        try elements.finish();
        return .{ .array = .{ .allocator = seed.growth, .items = items[0..n], .capacity = items.len, .pointer_stability = .{} } };
    }
    /// A key kept twice, which only `duplicates` allows, has its first value or its last.
    fn object(seed: Read, access: anytype) @TypeOf(access.*).Error!std.json.Value {
        const c = access.cursor.context;
        var members = try access.begin(.map);
        defer members.abort();
        var map: std.json.ObjectMap = .empty;
        if (opened(access)) |n| try map.ensureTotalCapacity(c.allocator(), n);
        while (try members.hasNext()) {
            const key = try members.key([]const u8);
            try c.chargeWork(key.len);
            if (c.acceptance.duplicates == .first and map.contains(key)) {
                _ = try members.hold();
                continue;
            }
            const value = try members.elementSeed(seed);
            try map.put(c.allocator(), key, value);
        }
        try members.finish();
        return .{ .object = map };
    }
    /// How many items the container just opened holds, where the reader knows.
    fn opened(access: anytype) ?usize {
        const backend = access.cursor.backend;
        return if (comptime @hasDecl(@TypeOf(backend.*), "opened")) backend.opened() else null;
    }
};

/// Writes `value` as the events of what it holds.
pub fn write(value: std.json.Value, out: anytype, c: *core.Context) (core.EncodeError || @TypeOf(out.*).Error)!void {
    // Its digits are checked as a `json.Value`'s are.
    if (value == .number_string) return core.serialize(native.Value{ .number = value.number_string }, out, c);
    try c.node();
    try c.chargeWork(1);
    switch (value) {
        .null => try out.nullValue(c),
        .bool => |v| try out.boolean(v, c),
        .integer => |v| try out.integer(v, c),
        .float => |v| {
            if (!std.math.isFinite(v)) return error.UnsupportedValue;
            var buffer: [128]u8 = undefined;
            const spelling = std.mem.print(&buffer, "{}", .{v}) catch return error.NumberOutOfRange;
            if (limit.exceeds(spelling.len, c.limits.numeric_bytes)) return error.LengthLimit;
            try c.chargeWork(spelling.len);
            try out.raw(spelling, c);
        },
        .number_string => unreachable, // unreachable: written above.
        .string => |v| {
            try c.span(v.len, false);
            try c.chargeWork(v.len);
            try out.text(v, c);
        },
        .array => |v| {
            try c.enter();
            defer c.leave();
            try c.count(v.items.len);
            try out.begin(.sequence, "", v.items.len, c);
            for (v.items) |item| try write(item, out, c);
            try out.end(c);
        },
        .object => |v| {
            try c.enter();
            defer c.leave();
            try c.count(v.count());
            // Its keys are told apart already, as a record's are.
            try out.begin(.record, "", v.count(), c);
            for (v.keys(), v.values()) |key, item| {
                try c.node();
                try c.span(key.len, true);
                try c.chargeWork(key.len + 1);
                try out.key(key, c);
                try write(item, out, c);
            }
            try out.end(c);
        },
    }
}

/// `input` read by `Runner`, the seeded reader of a dialect, into the standard dynamic owner,
/// whose arena lies where its arrays' allocators name it.
pub fn acquire(comptime Runner: type, gpa: std.mem.Allocator, input: []const u8, options: core.AcquisitionOptions) core.DecodeError!std.json.Parsed(std.json.Value) {
    const limits = options.limits;
    if (limit.exceeds(input.len, limits.input_bytes)) return error.InputLimit;
    const overhead = @sizeOf(std.heap.ArenaAllocator);
    const left = limit.left(limits.allocation_bytes, overhead) orelse return error.AllocationLimit;
    const arena = try gpa.create(std.heap.ArenaAllocator);
    errdefer gpa.destroy(arena);
    var backing: core.Backing = .{ .gpa = gpa, .limit = left.raw() };
    var held: core.Arena = .init(backing.allocator());
    errdefer held.deinit();
    var c: core.Context = .init(held.allocator(), limits, .owned);
    c.acceptance = options.acceptance;
    c.diagnostics = options.diagnostics;
    try c.adopt(0, overhead);
    const seed: Read = .{ .growth = arena.allocator() };
    const value = Runner.runSeeded(&c, input, seed, .either) catch |err| return if (backing.limited or c.allocation_limited) error.AllocationLimit else err;
    arena.* = held.inner.state.promote(gpa);
    return .{ .arena = arena, .value = value };
}
