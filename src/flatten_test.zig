//! Records whose members stand among their parent's, and maps that keep the
//! members no field names, in every format.
const std = @import("std");
const shakedown = @import("shakedown");
const strand = @import("strand.zig");
const formats = @import("testing/formats.zig");

const core = strand.core;
const json = strand.json;
const testing = std.testing;
const gpa = testing.allocator;

const Page = struct {
    limit: u16 = 20,
    after: ?[]const u8 = null,
    pub const strand = .{ .fields = .{
        .after = .{ .omit = .null_value, .aliases = &.{"cursor"} },
    } };
};
const Audit = struct {
    by: []const u8,
    page: Page,
    pub const strand = .{ .fields = .{ .page = .{ .flatten = true } } };
};
const Query = struct {
    name: []const u8,
    audit: Audit,
    exact: bool = false,
    pub const strand = .{ .fields = .{ .audit = .{ .flatten = true } } };
};

test "a flattened record's members stand in its place, at any depth" {
    const query: Query = .{ .name = "n", .audit = .{ .by = "me", .page = .{ .limit = 5, .after = "x" } }, .exact = true };
    inline for (formats.of_records) |format| try formats.expectRoundTrip(format, query);
    const text = try formats.written(json, gpa, query);
    defer gpa.free(text);
    try testing.expectEqualStrings("{\"name\":\"n\",\"by\":\"me\",\"limit\":5,\"after\":\"x\",\"exact\":true}", text);
    // In any order, by any name a field has, and with its own defaults.
    var parsed = try json.parse(Query, gpa, "{\"cursor\":\"y\",\"by\":\"you\",\"name\":\"m\"}", .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("y", parsed.value.audit.page.after.?);
    try testing.expectEqualStrings("you", parsed.value.audit.by);
    try testing.expectEqual(20, parsed.value.audit.page.limit);
}

test "flattened members are the record's: repeated, unknown and missing ones are refused as its own are" {
    try testing.expectError(error.DuplicateField, json.parse(Query, gpa, "{\"name\":\"n\",\"by\":\"a\",\"by\":\"b\"}", .{}));
    try testing.expectError(error.DuplicateField, json.parse(Query, gpa, "{\"name\":\"n\",\"by\":\"a\",\"after\":\"b\",\"cursor\":\"c\"}", .{}));
    try testing.expectError(error.UnknownField, json.parse(Query, gpa, "{\"name\":\"n\",\"by\":\"a\",\"page\":{}}", .{}));
    var diagnostics: core.Diagnostics = .{};
    try testing.expectError(error.MissingField, json.parse(Query, gpa, "{\"name\":\"n\"}", .{ .diagnostics = &diagnostics }));
    try testing.expectEqual(1, diagnostics.path.len);
    var last = try json.parse(Query, gpa, "{\"name\":\"n\",\"by\":\"a\",\"by\":\"b\"}", .{ .duplicates = .last });
    defer last.deinit();
    try testing.expectEqualStrings("b", last.value.audit.by);
}

test "a member not given has what the outermost default on its way holds, else its own" {
    const Point = struct { x: i32 = 1, y: i32, z: i32 = 3 };
    const Shape = struct {
        at: Point = .{ .x = 10, .y = 20 },
        pub const strand = .{ .fields = .{ .at = .{ .flatten = true } } };
    };
    const Outer = struct {
        shape: Shape = .{ .at = .{ .x = 100, .y = 200, .z = 300 } },
        plain: Shape,
        pub const strand = .{ .fields = .{ .shape = .{ .flatten = true } } };
    };
    var parsed = try json.parse(Outer, gpa, "{\"z\":7,\"plain\":{\"x\":5}}", .{});
    defer parsed.deinit();
    try testing.expectEqual(Point{ .x = 100, .y = 200, .z = 7 }, parsed.value.shape.at);
    try testing.expectEqual(Point{ .x = 5, .y = 20, .z = 3 }, parsed.value.plain.at);
}

test "a flattened record is checked whole once it is read, and before it is written" {
    const Range = struct {
        min: u8 = 0,
        max: u8 = 255,
        fn ordered(r: @This()) bool {
            return r.min <= r.max;
        }
    };
    const T = struct {
        range: Range = .{},
        pub const strand = .{ .fields = .{ .range = .{ .flatten = true, .validate = Range.ordered } } };
    };
    var good = try json.parse(T, gpa, "{\"min\":2}", .{});
    defer good.deinit();
    try testing.expectEqual(255, good.value.range.max);
    try testing.expectError(error.CustomRejected, json.parse(T, gpa, "{\"min\":2,\"max\":1}", .{}));
    try testing.expectError(error.CustomRejected, formats.written(json, gpa, T{ .range = .{ .min = 2, .max = 1 } }));
}

/// A record that keeps in an `M` what it does not name.
fn Open(comptime M: type) type {
    return struct {
        id: u32,
        page: Page = .{},
        rest: M,
        pub const strand = .{ .fields = .{
            .id = .{ .aliases = &.{"key"} },
            .page = .{ .flatten = true },
            .rest = .{ .flatten = true },
        } };
    };
}
const Pairs = core.Pairs([]const u8, []const u8);
const Texts = std.StringHashMapUnmanaged([]const u8);
const Ordered = std.array_hash_map.String([]const u8);

test "a flattened map keeps the members no field names, in every format that has records" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var texts: Texts = .empty;
    var ordered: Ordered = .empty;
    for ([_][2][]const u8{ .{ "color", "red" }, .{ "size", "big" } }) |entry| {
        try texts.put(arena.allocator(), entry[0], entry[1]);
        try ordered.put(arena.allocator(), entry[0], entry[1]);
    }
    inline for (formats.of_records) |format| {
        try formats.expectRoundTrip(format, Open(Pairs){ .id = 1, .rest = .{ .items = &.{ .{ .key = "color", .value = "red" }, .{ .key = "size", .value = "big" } } } });
        try formats.expectRoundTrip(format, Open(Texts){ .id = 1, .rest = texts });
        try formats.expectRoundTrip(format, Open(Ordered){ .id = 1, .rest = ordered });
        try formats.expectRoundTrip(format, Open(Pairs){ .id = 1, .rest = .{ .items = &.{} } });
    }
    const text = try formats.written(json, gpa, Open(Ordered){ .id = 1, .rest = ordered });
    defer gpa.free(text);
    try testing.expectEqualStrings("{\"id\":1,\"limit\":20,\"color\":\"red\",\"size\":\"big\"}", text);
}

test "kept members may be anything the map holds, and their names are copies" {
    const T = Open(core.Pairs([]const u8, json.Value));
    const text = try gpa.dupe(u8, "{\"a\":[1,{\"b\":null}],\"id\":7,\"c\":\"\\u0064\",\"limit\":3}");
    defer gpa.free(text);
    var parsed = try json.parse(T, gpa, text, .{});
    defer parsed.deinit();
    const back = try formats.written(json, gpa, parsed.value);
    defer gpa.free(back);
    try testing.expectEqualStrings("{\"id\":7,\"limit\":3,\"a\":[1,{\"b\":null}],\"c\":\"d\"}", back);
    @memset(text, 'x');
    try testing.expectEqualStrings("a", parsed.value.rest.items[0].key);
}

test "a kept name is one given once, or its first or last value is kept" {
    inline for (.{ Pairs, Texts, Ordered }) |M| {
        const T = Open(M);
        const text = "{\"id\":1,\"a\":\"1\",\"b\":\"2\",\"\\u0061\":\"3\"}";
        try testing.expectError(error.DuplicateField, json.parse(T, gpa, text, .{}));
        inline for (.{ .{ .first, "1" }, .{ .last, "3" } }) |case| {
            var parsed = try json.parse(T, gpa, text, .{ .duplicates = case[0] });
            defer parsed.deinit();
            const back = try formats.written(json, gpa, struct { a: []const u8 }{ .a = if (M == Pairs) parsed.value.rest.items[0].value else parsed.value.rest.get("a").? });
            defer gpa.free(back);
            try testing.expectEqualStrings("{\"a\":\"" ++ case[1] ++ "\"}", back);
        }
    }
    // Past the first few, names are found by their hashes.
    var many: std.Io.Writer.Allocating = .init(gpa);
    defer many.deinit();
    try many.writer.writeAll("{\"id\":1");
    for (0..100) |i| try many.writer.print(",\"k{d}\":\"\"", .{i});
    const len = many.written().len;
    try many.writer.writeAll("}");
    var whole = try json.parse(Open(Pairs), gpa, many.written(), .{});
    defer whole.deinit();
    try testing.expectEqual(100, whole.value.rest.items.len);
    many.shrinkRetainingCapacity(len);
    try many.writer.writeAll(",\"k7\":\"\"}");
    try testing.expectError(error.DuplicateField, json.parse(Open(Pairs), gpa, many.written(), .{}));
}

test "a kept name that a field has, or an alias or a union's tag, is not written" {
    for ([_][]const u8{ "id", "key", "limit", "cursor", "after" }) |name| {
        const value: Open(Pairs) = .{ .id = 1, .rest = .{ .items = &.{.{ .key = name, .value = "" }} } };
        inline for (formats.of_records) |format| try testing.expectError(error.DuplicateField, formats.written(format, gpa, value));
    }
    const twice: Open(Pairs) = .{ .id = 1, .rest = .{ .items = &.{ .{ .key = "a", .value = "" }, .{ .key = "a", .value = "" } } } };
    inline for (.{ json, strand.zon, strand.toml, strand.yaml, strand.ini, strand.dotenv }) |format| try testing.expectError(error.DuplicateField, formats.written(format, gpa, twice));
    const Event = union(enum) {
        open: Open(Pairs),
        pub const strand = .{ .tag = "type" };
    };
    try testing.expectError(error.DuplicateField, formats.written(json, gpa, Event{ .open = .{ .id = 1, .rest = .{ .items = &.{.{ .key = "type", .value = "" }} } } }));
}

test "beside a union's tag members are flattened and kept too, wherever the tag is" {
    const Event = union(enum) {
        open: Open(Pairs),
        close,
        pub const strand = .{ .tag = "type" };
    };
    const event: Event = .{ .open = .{ .id = 1, .page = .{ .limit = 2 }, .rest = .{ .items = &.{.{ .key = "a", .value = "b" }} } } };
    inline for (formats.of_trees) |format| try formats.expectRoundTrip(format, event);
    var parsed = try json.parse(Event, gpa, "{\"a\":\"b\",\"id\":1,\"type\":\"open\"}", .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("b", parsed.value.open.rest.items[0].value);
    try testing.expectEqual(1, parsed.value.open.rest.items.len);
}

test "what was kept merges with what is given again, and its default is there where nothing is kept" {
    const T = struct {
        in: struct {
            rest: Pairs = .{ .items = &.{.{ .key = "none", .value = "given" }} },
            pub const strand = .{ .fields = .{ .rest = .{ .flatten = true } } };
        },
    };
    const Merging = json.Reading(.{ .duplicates = .merge });
    var merged = try Merging.parse(T, gpa, "{\"in\":{\"a\":\"1\",\"b\":\"2\"},\"in\":{\"b\":\"3\",\"c\":\"4\"}}", .{});
    defer merged.deinit();
    const items = merged.value.in.rest.items;
    try testing.expectEqual(3, items.len);
    try testing.expectEqualStrings("3", items[1].value);
    try testing.expectEqualStrings("c", items[2].key);
    var empty = try json.parse(T, gpa, "{\"in\":{}}", .{});
    defer empty.deinit();
    try testing.expectEqualStrings("none", empty.value.in.rest.items[0].key);
}

test "CSV has a column for each flattened member and reads the columns no field names" {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const rows = [_]Query{.{ .name = "n", .audit = .{ .by = "me", .page = .{ .after = "x" } } }};
    try strand.csv.write(&out.writer, &rows, .{ .dialect = .{ .line_ending = .lf } });
    try testing.expectEqualStrings("name,by,limit,after,exact\nn,me,20,x,false\n", out.written());
    var parsed = try strand.csv.parse([]const Open(Pairs), gpa, "color,id\nred,1\nblue,2\n", .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("blue", parsed.value[1].rest.items[0].value);
    try testing.expectEqualStrings("color", parsed.value[1].rest.items[0].key);
}

test "kept members are held to the limits, and memory that runs out leaves nothing" {
    const text = "{\"id\":1,\"a\":\"\",\"b\":\"\",\"c\":\"\\u0063\",\"limit\":2,\"d\":\"\",\"e\":\"\"}";
    const Few = struct {
        rest: Pairs,
        pub const strand = .{ .fields = .{ .rest = .{ .flatten = true, .max_len = 2 } } };
    };
    try testing.expectError(error.LengthLimit, json.parse(Few, gpa, "{\"a\":\"\",\"b\":\"\",\"c\":\"\"}", .{}));
    try testing.expectError(error.LengthLimit, formats.written(json, gpa, Few{ .rest = .{ .items = &.{ .{ .key = "a", .value = "" }, .{ .key = "b", .value = "" }, .{ .key = "c", .value = "" } } } }));
    inline for (.{ Pairs, Texts, Ordered }) |M| {
        const T = Open(M);
        try testing.expectError(error.ItemLimit, json.parse(T, gpa, text, .{ .limits = .{ .container_items = 6 } }));
        try testing.expectError(error.AllocationLimit, json.parse(T, gpa, text, .{ .limits = .{ .allocation_bytes = .fromRaw(16) } }));
        const Sweep = struct {
            fn run(allocator: std.mem.Allocator) !void {
                var parsed = try json.parseOwned(T, allocator, text, .{});
                defer parsed.deinit();
                try testing.expectEqual(2, parsed.value.page.limit);
            }
        };
        var no_resize: shakedown.alloc.NoResize = .init(gpa);
        try testing.checkAllAllocationFailures(no_resize.allocator(), Sweep.run, .{});
    }
}

fn expectRefused(comptime T: type, comptime path: []const u8) !void {
    const found = comptime core.describe(T, .{});
    try testing.expectEqual(core.Support.unsupported, found.support);
    try testing.expectEqualStrings(path, found.path);
}
fn Flat(comptime F: type) type {
    return struct {
        in: F,
        pub const strand = .{ .fields = .{ .in = .{ .flatten = true } } };
    };
}

test "what cannot be flattened is refused when it is compiled" {
    const Inner = struct { x: u8 = 0 };
    try testing.expectEqual(core.Support.supported, comptime core.describe(Flat(Inner), .{}).support);
    try expectRefused(Flat(?Inner), ".in");
    try expectRefused(Flat(*const Inner), ".in");
    try expectRefused(Flat(u8), ".in");
    try expectRefused(Flat(struct { u8 }), ".in");
    try expectRefused(Flat(union(enum) { a: Inner }), ".in");
    try expectRefused(Flat(json.Value), ".in");
    try expectRefused(Flat(core.Pairs(u8, u8)), ".in");
    try expectRefused(Flat(std.AutoHashMapUnmanaged(u8, u8)), ".in");
    try expectRefused(struct {
        in: Inner,
        pub const strand = .{ .fields = .{ .in = .{ .flatten = true, .name = "inner" } } };
    }, ".in");
    try expectRefused(packed struct {
        in: packed struct { x: u8 },
        pub const strand = .{ .fields = .{ .in = .{ .flatten = true } } };
    }, ".in");
    try expectRefused(struct {
        a: Flat(Pairs),
        b: Texts,
        pub const strand = .{ .fields = .{ .a = .{ .flatten = true }, .b = .{ .flatten = true } } };
    }, "");
}

test "the schema has a flattened record's properties, and says what a kept member is" {
    const T = struct {
        page: struct { limit: bool, by: bool = true } = .{ .limit = false },
        rest: core.Pairs([]const u8, bool),
        pub const strand = .{ .fields = .{ .page = .{ .flatten = true }, .rest = .{ .flatten = true } } };
    };
    try testing.expectEqualStrings("{\"type\":\"object\",\"properties\":{\"limit\":{\"type\":\"boolean\"},\"by\":{\"type\":\"boolean\"}},\"additionalProperties\":{\"type\":\"boolean\"}}", comptime json.schema.of(T, .{ .dialect = false }));
    try testing.expectEqualStrings("{\"type\":\"object\",\"properties\":{\"limit\":{\"type\":\"boolean\"},\"by\":{\"type\":\"boolean\"}},\"required\":[\"limit\",\"by\"],\"additionalProperties\":{\"type\":\"boolean\"}}", comptime json.schema.of(T, .{ .dialect = false, .direction = .encode }));
}
