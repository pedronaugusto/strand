//! std's hash maps as fields and as whole documents, in every format, and the
//! keys a map may have where a format's keys are all text.
const std = @import("std");
const almanac = @import("almanac");
const aegis = @import("aegis");
const shakedown = @import("shakedown");
const strand = @import("strand.zig");
const containers = @import("core/containers.zig");
const formats = @import("testing/formats.zig");

const core = strand.core;
const json = strand.json;
const testing = std.testing;
const gpa = testing.allocator;

const Counts = std.StringHashMapUnmanaged(u32);
const Ordered = std.array_hash_map.String(u32);
const Level = enum { low, high };

fn counts(comptime M: type, arena: std.mem.Allocator) !M {
    var map: M = .empty;
    try map.put(arena, "alpha", 1);
    try map.put(arena, "beta", 2);
    try map.put(arena, "gamma", 3);
    return map;
}

test "a hash map is a whole document in every format that has records" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    inline for (.{ Counts, Ordered }) |M| {
        const map = try counts(M, arena.allocator());
        inline for (formats.of_records) |format| {
            try formats.expectRoundTrip(format, map);
            // Read back as a map that keeps no order, whatever wrote it.
            const bytes = try formats.written(format, gpa, map);
            defer gpa.free(bytes);
            var parsed = try format.parse(Counts, gpa, bytes, .{});
            defer parsed.deinit();
            try testing.expectEqual(3, parsed.value.count());
            try testing.expectEqual(1, parsed.value.get("alpha"));
            try testing.expectEqual(3, parsed.value.get("gamma"));
        }
    }
    // An array_hash_map is written in the order it was filled.
    const text = try formats.written(json, gpa, try counts(Ordered, arena.allocator()));
    defer gpa.free(text);
    try testing.expectEqualStrings("{\"alpha\":1,\"beta\":2,\"gamma\":3}", text);
}

const Shape = struct {
    name: []const u8,
    sides: []const u16,
};
const Record = struct {
    shapes: std.StringHashMapUnmanaged(Shape) = .empty,
    levels: std.AutoHashMapUnmanaged(Level, u8) = .empty,
    nested: std.array_hash_map.String(Counts) = .empty,
    sizes: std.StringHashMapUnmanaged(std.SemanticVersion) = .empty,
    last: ?Counts = null,
    pub const strand = .{ .fields = .{
        .sizes = .{ .as = .text },
        .last = .{ .omit = .null_value },
    } };
};
fn record(arena: std.mem.Allocator) !Record {
    var r: Record = .{};
    try r.shapes.put(arena, "square", .{ .name = "sq", .sides = &.{ 1, 1, 1, 1 } });
    try r.shapes.put(arena, "triangle", .{ .name = "tri", .sides = &.{ 3, 4, 5 } });
    try r.levels.put(arena, .low, 1);
    try r.levels.put(arena, .high, 9);
    try r.nested.put(arena, "one", try counts(Counts, arena));
    try r.sizes.put(arena, "zig", .{ .major = 0, .minor = 17, .patch = 1, .pre = "rc" });
    return r;
}

test "maps of records, of maps and of types that spell themselves, keyed by an enum" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const r = try record(arena.allocator());
    inline for (formats.of_trees) |format| try formats.expectRoundTrip(format, r);
}

test "where every key is text, an integer is its digits and another key the text it has" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var numbered: std.array_hash_map.Auto(i16, bool) = .empty;
    for ([_]i16{ 0, -7, 32767, -32768 }) |n| try numbered.put(a, n, n > 0);
    var dated: std.array_hash_map.Auto(almanac.Date, u8) = .empty;
    try dated.put(a, try .init(2026, 12, 28), 1);
    const Id = aegis.id.Id(Level, u64);
    var ids: std.array_hash_map.Auto(Id, u8) = .empty;
    try ids.put(a, .fromRaw(18446744073709551615), 1);
    const pairs: core.Pairs(Level, u8) = .{ .items = &.{ .{ .key = .high, .value = 2 }, .{ .key = .low, .value = 1 } } };

    // XML has no element named by a digit.
    inline for (.{ json, json.json5, strand.zon, strand.toml, strand.yaml, strand.cbor, strand.msgpack }) |format| {
        try formats.expectRoundTrip(format, numbered);
        try formats.expectRoundTrip(format, dated);
        try formats.expectRoundTrip(format, ids);
        try formats.expectRoundTrip(format, pairs);
    }
    const cases = .{
        .{ numbered, "{\"0\":false,\"-7\":false,\"32767\":true,\"-32768\":false}" },
        .{ dated, "{\"2026-12-28\":1}" },
        .{ ids, "{\"18446744073709551615\":1}" },
        .{ pairs, "{\"high\":2,\"low\":1}" },
    };
    inline for (cases) |case| {
        const text = try formats.written(json, gpa, case[0]);
        defer gpa.free(text);
        try testing.expectEqualStrings(case[1], text);
    }
}

test "an integer key has one spelling, and a key that is none of the type's is refused" {
    const Numbered = std.AutoHashMapUnmanaged(i8, u8);
    for ([_][]const u8{ "", "-", "+1", "01", "-0", "-01", "1_0", " 1", "1.0", "0x1", "one" }) |key| {
        const text = try gpa.print("{{\"{s}\":1}}", .{key});
        defer gpa.free(text);
        errdefer std.debug.print("{s}\n", .{text});
        try testing.expectError(error.SyntaxError, json.parse(Numbered, gpa, text, .{}));
    }
    try testing.expectError(error.NumberOutOfRange, json.parse(Numbered, gpa, "{\"128\":1}", .{}));
    try testing.expectError(error.NumberOutOfRange, json.parse(Numbered, gpa, "{\"-129\":1}", .{}));
    try testing.expectError(error.NumberOutOfRange, json.parse(core.Pairs(u8, u8), gpa, "{\"-1\":1}", .{}));
    try testing.expectError(error.UnknownVariant, json.parse(std.AutoHashMapUnmanaged(Level, u8), gpa, "{\"middle\":1}", .{}));
    try testing.expectError(error.SyntaxError, json.parse(std.AutoHashMapUnmanaged(almanac.Date, u8), gpa, "{\"today\":1}", .{}));
}

test "a key given twice is refused, or its first or its last value kept" {
    const text = "{\"a\":1,\"b\":2,\"\\u0061\":3}";
    inline for (.{ Counts, Ordered }) |M| {
        try testing.expectError(error.DuplicateField, json.parse(M, gpa, text, .{}));
        var first = try json.parse(M, gpa, text, .{ .duplicates = .first });
        defer first.deinit();
        try testing.expectEqual(2, first.value.count());
        try testing.expectEqual(1, first.value.get("a"));
        var last = try json.parse(M, gpa, text, .{ .duplicates = .last });
        defer last.deinit();
        try testing.expectEqual(3, last.value.get("a"));
        // A record that leaves it to each type has no place for two either.
        try testing.expectError(error.DuplicateField, json.Reading(.{ .duplicates = .by_type }).parse(M, gpa, text, .{}));
    }
}

test "a member given again merges into its map, and null empties it where null keeps" {
    const T = struct { m: Counts = .empty };
    const Merging = json.Reading(.{ .duplicates = .merge, .nulls = .keep });
    var merged = try Merging.parse(T, gpa, "{\"m\":{\"a\":1,\"b\":2},\"m\":{\"b\":3,\"c\":4}}", .{});
    defer merged.deinit();
    try testing.expectEqual(3, merged.value.m.count());
    try testing.expectEqual(3, merged.value.m.get("b"));
    var emptied = try Merging.parse(T, gpa, "{\"m\":{\"a\":1},\"m\":null}", .{});
    defer emptied.deinit();
    try testing.expectEqual(0, emptied.value.m.count());
}

test "a map keeps to the limits and gives everything back when memory runs out" {
    const text = "{\"one\":1,\"two\":2,\"three\":3,\"four\":4,\"five\":5,\"six\":6,\"seven\":7,\"eight\":8,\"nine\":9,\"\\u0074en\":10}";
    const Held = struct {
        m: Counts,
        pub const strand = .{ .fields = .{ .m = .{ .max_len = 9 } } };
    };
    inline for (.{ Counts, Ordered }) |M| {
        try testing.expectError(error.ItemLimit, json.parse(M, gpa, text, .{ .limits = .{ .container_items = 9 } }));
        try testing.expectError(error.AllocationLimit, json.parse(M, gpa, text, .{ .limits = .{ .allocation_bytes = .fromRaw(64) } }));
        const Sweep = struct {
            fn run(allocator: std.mem.Allocator) !void {
                var parsed = try json.parseOwned(M, allocator, text, .{});
                defer parsed.deinit();
                var copy = try core.clone(allocator, parsed.value, .{});
                defer copy.deinit();
                try testing.expectEqual(10, copy.value.count());
                try testing.expectEqual(10, copy.value.get("ten"));
                // A copy of the keys, not the keys.
                try testing.expect(copy.value.getKey("ten").?.ptr != parsed.value.getKey("ten").?.ptr);
            }
        };
        var no_resize: shakedown.alloc.NoResize = .init(gpa);
        try testing.checkAllAllocationFailures(no_resize.allocator(), Sweep.run, .{});
    }
    try testing.expectError(error.LengthLimit, json.parse(Held, gpa, "{\"m\":" ++ text ++ "}", .{}));
}

/// Keys that all fall in one place, as input may choose them to.
fn Colliding(comptime Hash: type) type {
    return struct {
        pub fn hash(_: @This(), _: u32) Hash {
            return 0;
        }
        pub const eql = if (Hash == u64) same else sameAt;
        fn same(_: @This(), a: u32, b: u32) bool {
            return a == b;
        }
        fn sameAt(_: @This(), a: u32, b: u32, _: usize) bool {
            return a == b;
        }
    };
}

test "keys that collide end at the work limit, which as many keys apart do not reach" {
    var text: std.Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    for (0..1000) |i| try text.writer.print("{s}\"{d}\":1", .{ if (i == 0) "{" else ",", i });
    try text.writer.writeByte('}');
    // A thousand keys are half a million comparisons where all collide.
    const options: json.ParseOptions = .{ .limits = .{ .work = 200_000 } };
    var apart = try json.parse(std.AutoHashMapUnmanaged(u32, u8), gpa, text.written(), options);
    defer apart.deinit();
    try testing.expectEqual(1000, apart.value.count());
    try testing.expectError(error.WorkLimit, json.parse(std.HashMapUnmanaged(u32, u8, Colliding(u64), std.hash_map.default_max_load_percentage), gpa, text.written(), options));
    try testing.expectError(error.WorkLimit, json.parse(std.array_hash_map.Custom(u32, u8, Colliding(u32), false), gpa, text.written(), options));
}

test "keys stepped over without a comparison are charged as the slots they are" {
    // std compares two keys only where seven high bits of their hashes agree.
    const Apart = struct {
        pub fn hash(_: @This(), key: u7) u64 {
            return @as(u64, key) << 57;
        }
        pub fn eql(_: @This(), a: u7, b: u7) bool {
            return a == b;
        }
    };
    const M = std.HashMapUnmanaged(u7, u8, Apart, std.hash_map.default_max_load_percentage);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var c: core.Context = .init(arena.allocator(), .{}, .owned);
    var map: M = .empty;
    try containers.reserve(M, &map, &c, 100);
    for (0..100) |i| {
        const slot = try containers.place(M, &map, &c, @intCast(i));
        slot.value_ptr.* = 0;
    }
    // Key n goes to slot n, past the n before it: 0 + 1 + ... + 99.
    try testing.expect(c.workUsed() >= 4950);
}

test "a map that holds its allocator, or whose context has a state, is refused" {
    const managed = core.describe(struct { m: std.StringHashMap(u8) }, .{});
    try testing.expectEqual(core.Support.unsupported, managed.support);
    try testing.expectEqualStrings(".m", managed.path);
    const Seeded = struct {
        seed: u64,
        pub fn hash(self: @This(), key: u32) u64 {
            return std.hash.int(key ^ self.seed);
        }
        pub fn eql(_: @This(), a: u32, b: u32) bool {
            return a == b;
        }
    };
    try testing.expectEqual(core.Support.unsupported, core.describe(std.HashMapUnmanaged(u32, u8, Seeded, 80), .{}).support);
    // A record is no key of a format whose keys are text.
    const Point = struct { x: u8 };
    try testing.expectEqual(core.Support.unsupported, core.describe(std.AutoHashMapUnmanaged(Point, u8), .{ .map_keys = .text_only }).support);
    try testing.expectEqual(core.Support.supported, core.describe(std.AutoHashMapUnmanaged(Point, u8), .{ .map_keys = .any }).support);
}

test "a map that holds what its default does is left out where the default is" {
    const T = struct {
        m: Counts = .empty,
        pub const strand = .{ .fields = .{ .m = .{ .omit = .default_value } } };
    };
    const empty = try formats.written(json, gpa, T{});
    defer gpa.free(empty);
    try testing.expectEqualStrings("{}", empty);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var one: Counts = .empty;
    try one.put(arena.allocator(), "k", 1);
    const kept = try formats.written(json, gpa, T{ .m = one });
    defer gpa.free(kept);
    try testing.expectEqualStrings("{\"m\":{\"k\":1}}", kept);
}

test "the schema of a map names what its values are and, where not every text is one, its keys" {
    const bare: json.schema.Options = .{ .dialect = false };
    try testing.expectEqualStrings("{\"type\":\"object\",\"additionalProperties\":{\"type\":\"boolean\"}}", comptime json.schema.of(std.StringHashMapUnmanaged(bool), bare));
    try testing.expectEqualStrings("{\"type\":\"object\",\"propertyNames\":{\"type\":\"string\",\"enum\":[\"low\",\"high\"]},\"additionalProperties\":{\"type\":\"boolean\"}}", comptime json.schema.of(core.Pairs(Level, bool), bare));
    try testing.expectEqualStrings("{\"type\":\"object\",\"propertyNames\":{\"pattern\":\"^(0|[1-9][0-9]*)$\"},\"additionalProperties\":{\"type\":\"boolean\"}}", comptime json.schema.of(std.array_hash_map.Auto(u8, bool), bare));
    // A tree whose branches are a map refers to itself.
    const Tree = struct { below: std.StringHashMapUnmanaged(@This()) = .empty };
    try testing.expectEqualStrings("{\"type\":\"object\",\"properties\":{\"below\":{\"type\":\"object\",\"additionalProperties\":{\"$ref\":\"#\"}}},\"additionalProperties\":false}", comptime json.schema.of(Tree, bare));
}

test "a tree of maps is read, copied and written" {
    const Tree = struct { below: std.array_hash_map.String(@This()) = .empty };
    const text = "{\"below\":{\"a\":{\"below\":{\"b\":{\"below\":{}}}},\"c\":{\"below\":{}}}}";
    var parsed = try json.parse(Tree, gpa, text, .{});
    defer parsed.deinit();
    var copy = try core.clone(gpa, parsed.value, .{});
    defer copy.deinit();
    const back = try formats.written(json, gpa, copy.value);
    defer gpa.free(back);
    try testing.expectEqualStrings(text, back);
}
