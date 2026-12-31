//! Reading over a value a program has already (`parseOver`).
const std = @import("std");
const shakedown = @import("shakedown");
const gen = shakedown.gen;
const strand = @import("strand.zig");
const core = strand.core;
const json = strand.json;
const testing = std.testing;

const Limits = struct { per_minute: u32, burst: u32 = 10 };
const Store = union(enum) {
    file: struct { path: []const u8, sync: bool = true },
    memory: struct { entries: u32 },
    none,
};
const Service = struct {
    name: []const u8,
    port: u16,
    limits: Limits,
    tags: []const []const u8 = &.{},
    note: ?[]const u8 = null,
    store: Store = .none,
};
const defaults: Service = .{
    .name = "relay",
    .port = 80,
    .limits = .{ .per_minute = 600, .burst = 20 },
    .tags = &.{ "a", "b" },
    .note = "as shipped",
    .store = .{ .file = .{ .path = "/var/relay", .sync = false } },
};

fn over(input: []const u8) !core.Parsed(Service) {
    return json.parseOver(Service, testing.allocator, defaults, input, .{});
}

test "what a document does not name is the base's, a required field too" {
    var none = try over("{}");
    defer none.deinit();
    try testing.expectEqualDeep(defaults, none.value);

    var some = try over(
        \\{"port": 8080, "limits": {"per_minute": 60}, "tags": ["c"]}
    );
    defer some.deinit();
    var expected = defaults;
    expected.port = 8080;
    expected.limits.per_minute = 60;
    expected.tags = &.{"c"};
    try testing.expectEqualDeep(expected, some.value);
}

test "an explicit null replaces an optional" {
    var result = try over("{\"note\": null}");
    defer result.deinit();
    try testing.expectEqual(null, result.value.note);
    try testing.expectError(error.UnexpectedType, over("{\"port\": null}"));

    // Also where a null keeps a value that has none of its own.
    const Keeping = json.Reading(.{ .nulls = .keep });
    var kept = try Keeping.parseOver(Service, testing.allocator, defaults, "{\"note\": null, \"port\": null}", .{});
    defer kept.deinit();
    try testing.expectEqual(null, kept.value.note);
    try testing.expectEqual(80, kept.value.port);
}

test "a union whose arm is named again is read into, and another arm replaces it" {
    var same = try over("{\"store\": {\"file\": {\"sync\": true}}}");
    defer same.deinit();
    try testing.expectEqualStrings("/var/relay", same.value.store.file.path);
    try testing.expect(same.value.store.file.sync);

    var other = try over("{\"store\": {\"memory\": {\"entries\": 5}}}");
    defer other.deinit();
    try testing.expectEqual(5, other.value.store.memory.entries);
    try testing.expectError(error.MissingField, over("{\"store\": {\"memory\": {}}}"));

    var unit = try over("{\"store\": {\"none\": {}}}");
    defer unit.deinit();
    try testing.expectEqual(.none, unit.value.store);
}

test "a union told by its tag is read into wherever the tag stands" {
    const Shape = union(enum) {
        circle: struct { radius: u32, colour: []const u8 },
        square: struct { side: u32 },
        pub const strand = .{ .tag = "kind" };
    };
    const base: Shape = .{ .circle = .{ .radius = 3, .colour = "red" } };
    for ([_][]const u8{ "{\"kind\":\"circle\",\"radius\":4}", "{\"radius\":4,\"kind\":\"circle\"}" }) |input| {
        var result = try json.parseOver(Shape, testing.allocator, base, input, .{});
        defer result.deinit();
        try testing.expectEqualDeep(Shape{ .circle = .{ .radius = 4, .colour = "red" } }, result.value);
    }
    var square = try json.parseOver(Shape, testing.allocator, base, "{\"kind\":\"square\",\"side\":1}", .{});
    defer square.deinit();
    try testing.expectEqualDeep(Shape{ .square = .{ .side = 1 } }, square.value);

    const Beside = union(enum) {
        circle: struct { radius: u32, colour: []const u8 },
        square: struct { side: u32 },
        pub const strand = .{ .tag = "kind", .content = "of" };
    };
    const held: Beside = .{ .circle = .{ .radius = 3, .colour = "red" } };
    var inside = try json.parseOver(Beside, testing.allocator, held, "{\"of\":{\"radius\":4},\"kind\":\"circle\"}", .{});
    defer inside.deinit();
    try testing.expectEqualDeep(Beside{ .circle = .{ .radius = 4, .colour = "red" } }, inside.value);
    var named = try json.parseOver(Beside, testing.allocator, held, "{\"kind\":\"circle\"}", .{});
    defer named.deinit();
    try testing.expectEqualDeep(held, named.value);
}

test "an untagged union names no arm and is replaced" {
    const Address = union(enum) {
        port: u16,
        full: struct { host: []const u8, port: u16 },
        pub const strand = .{ .untagged = true };
    };
    const base: Address = .{ .full = .{ .host = "a", .port = 1 } };
    var result = try json.parseOver(Address, testing.allocator, base, "{\"host\":\"b\",\"port\":2}", .{});
    defer result.deinit();
    try testing.expectEqualDeep(Address{ .full = .{ .host = "b", .port = 2 } }, result.value);
    try testing.expectError(error.UnknownVariant, json.parseOver(Address, testing.allocator, base, "{\"port\":2}", .{}));
}

test "nothing in the result points into the base" {
    const gpa = testing.allocator;
    var first = try json.parseOwned(Service, gpa,
        \\{"name":"first","port":1,"limits":{"per_minute":1},"tags":["x","y"],"note":"n","store":{"file":{"path":"/p"}}}
    , .{});
    var result = result: {
        defer first.deinit();
        break :result try json.parseOverOwned(Service, gpa, first.value, "{\"port\": 2}", .{});
    };
    defer result.deinit();
    try testing.expectEqualDeep(Service{
        .name = "first",
        .port = 2,
        .limits = .{ .per_minute = 1 },
        .tags = &.{ "x", "y" },
        .note = "n",
        .store = .{ .file = .{ .path = "/p" } },
    }, result.value);
}

test "a failed reading leaves the base as it was and frees everything it took" {
    const Pool = struct { size: u32, hosts: std.array_hash_map.String(Limits) };
    var hosts: std.array_hash_map.String(Limits) = .empty;
    defer hosts.deinit(testing.allocator);
    try hosts.put(testing.allocator, "a", .{ .per_minute = 1 });
    try hosts.put(testing.allocator, "b", .{ .per_minute = 2 });
    const base: Pool = .{ .size = 1, .hosts = hosts };
    for ([_]anyerror{ error.MissingField, error.UnexpectedType, error.SyntaxError }, [_][]const u8{
        "{\"size\":9,\"hosts\":{\"a\":{\"burst\":3},\"c\":{}}}",
        "{\"size\":9,\"hosts\":{\"a\":{\"per_minute\":7},\"b\":true}}",
        "{\"size\":9,\"hosts\":{\"b\":{\"per_minute\":7}}",
    }) |expected, input| {
        try testing.expectError(expected, json.parseOver(Pool, testing.allocator, base, input, .{}));
        try testing.expectEqual(1, base.size);
        try testing.expectEqual(2, base.hosts.count());
        try testing.expectEqualDeep(Limits{ .per_minute = 1 }, base.hosts.get("a").?);
        try testing.expectEqualDeep(Limits{ .per_minute = 2 }, base.hosts.get("b").?);
    }
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator, value: Pool) !void {
            var result = try json.parseOver(Pool, gpa, value, "{\"hosts\":{\"a\":{\"burst\":3},\"c\":{\"per_minute\":4}}}", .{});
            defer result.deinit();
            try testing.expectEqual(3, result.value.hosts.count());
        }
    }.run, .{base});
}

test "a map's entry is read into the one of its key, the others kept" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const input = "{\"b\": {\"burst\": 5}, \"c\": {\"per_minute\": 3}}";

    inline for (.{ std.array_hash_map.String(Limits), std.StringHashMapUnmanaged(Limits) }) |Map| {
        var base: Map = .empty;
        try base.put(arena.allocator(), "a", .{ .per_minute = 1 });
        try base.put(arena.allocator(), "b", .{ .per_minute = 2 });
        var result = try json.parseOver(Map, gpa, base, input, .{});
        defer result.deinit();
        try testing.expectEqual(3, result.value.count());
        try testing.expectEqualDeep(Limits{ .per_minute = 1 }, result.value.get("a").?);
        try testing.expectEqualDeep(Limits{ .per_minute = 2, .burst = 5 }, result.value.get("b").?);
        try testing.expectEqualDeep(Limits{ .per_minute = 3 }, result.value.get("c").?);
        try testing.expectEqual(2, base.count());
        // Twice in the document is still twice.
        try testing.expectError(error.DuplicateField, json.parseOver(Map, gpa, base, "{\"a\":{\"burst\":1},\"a\":{\"burst\":2}}", .{}));
        var tight: json.ParseOptions = .{};
        tight.limits.container_items = 2;
        try testing.expectError(error.ItemLimit, json.parseOver(Map, gpa, base, "{\"c\":{\"per_minute\":2}}", tight));
    }

    const Listed = core.Pairs([]const u8, Limits);
    const base: Listed = .{ .items = &.{ .{ .key = "a", .value = .{ .per_minute = 1 } }, .{ .key = "b", .value = .{ .per_minute = 2 } } } };
    var result = try json.parseOver(Listed, gpa, base, input, .{});
    defer result.deinit();
    try testing.expectEqualDeep(Listed{ .items = &.{
        .{ .key = "a", .value = .{ .per_minute = 1 } },
        .{ .key = "b", .value = .{ .per_minute = 2, .burst = 5 } },
        .{ .key = "c", .value = .{ .per_minute = 3 } },
    } }, result.value);
}

test "a key a list of pairs has more than once is had as often as the document names it" {
    const Query = core.Pairs([]const u8, []const u8);
    const base: Query = .{ .items = &.{
        .{ .key = "tag", .value = "a" }, .{ .key = "page", .value = "1" }, .{ .key = "tag", .value = "b" },
    } };
    var one = try strand.urlencoded.parseOver(Query, testing.allocator, base, "tag=c", .{});
    defer one.deinit();
    try testing.expectEqualDeep(Query{ .items = &.{ .{ .key = "tag", .value = "c" }, .{ .key = "page", .value = "1" } } }, one.value);
    var three = try strand.urlencoded.parseOver(Query, testing.allocator, base, "tag=c&tag=d&new=1&tag=e", .{});
    defer three.deinit();
    try testing.expectEqualDeep(Query{ .items = &.{
        .{ .key = "tag", .value = "c" }, .{ .key = "page", .value = "1" },
        .{ .key = "tag", .value = "d" }, .{ .key = "new", .value = "1" },
        .{ .key = "tag", .value = "e" },
    } }, three.value);
}

test "members no field names are put over those kept" {
    const Open = struct {
        id: u32,
        rest: core.Pairs([]const u8, Limits),
        pub const strand = .{ .fields = .{ .rest = .{ .flatten = true } } };
    };
    const base: Open = .{ .id = 1, .rest = .{ .items = &.{ .{ .key = "a", .value = .{ .per_minute = 1 } }, .{ .key = "b", .value = .{ .per_minute = 2 } } } } };
    var result = try json.parseOver(Open, testing.allocator, base, "{\"c\":{\"per_minute\":3},\"a\":{\"burst\":4}}", .{});
    defer result.deinit();
    try testing.expectEqualDeep(Open{ .id = 1, .rest = .{ .items = &.{
        .{ .key = "a", .value = .{ .per_minute = 1, .burst = 4 } },
        .{ .key = "b", .value = .{ .per_minute = 2 } },
        .{ .key = "c", .value = .{ .per_minute = 3 } },
    } } }, result.value);
    try testing.expectError(error.DuplicateField, json.parseOver(Open, testing.allocator, base, "{\"a\":{\"burst\":4},\"a\":{\"burst\":4}}", .{}));
}

test "of a member given twice the one that counts is read over the base's" {
    const Pair = struct { x: u32, y: u32, z: []const u32 = &.{} };
    const Outer = struct { at: Pair, by: std.array_hash_map.String(Pair) = .empty };
    var by: std.array_hash_map.String(Pair) = .empty;
    defer by.deinit(testing.allocator);
    try by.put(testing.allocator, "k", .{ .x = 1, .y = 2 });
    const base: Outer = .{ .at = .{ .x = 1, .y = 2, .z = &.{ 1, 2, 3 } }, .by = by };
    const input = "{\"at\":{\"x\":5,\"z\":[7,8]},\"by\":{\"k\":{\"x\":5}},\"at\":{\"y\":6,\"z\":[9]},\"by\":{\"k\":{\"y\":6}}}";

    var last = try json.parseOver(Outer, testing.allocator, base, input, .{ .duplicates = .last });
    defer last.deinit();
    try testing.expectEqualDeep(Pair{ .x = 1, .y = 6, .z = &.{9} }, last.value.at);
    try testing.expectEqualDeep(Pair{ .x = 1, .y = 6 }, last.value.by.get("k").?);

    var first = try json.parseOver(Outer, testing.allocator, base, input, .{ .duplicates = .first });
    defer first.deinit();
    try testing.expectEqualDeep(Pair{ .x = 5, .y = 2, .z = &.{ 7, 8 } }, first.value.at);

    const Merging = json.Reading(.{ .duplicates = .merge });
    var merged = try Merging.parseOver(Outer, testing.allocator, base, input, .{});
    defer merged.deinit();
    try testing.expectEqualDeep(Pair{ .x = 5, .y = 6, .z = &.{9} }, merged.value.at);

    try testing.expectError(error.DuplicateField, json.parseOver(Outer, testing.allocator, base, input, .{}));
}

test "arrays and tuples are replaced whole, a pointer's value is read into" {
    const Point = struct { x: u32, y: u32 };
    const Held = struct { ends: [2]Point, pair: struct { u32, Point }, under: *const Point };
    const base: Held = .{ .ends = @splat(.{ .x = 1, .y = 1 }), .pair = .{ 1, .{ .x = 1, .y = 1 } }, .under = &.{ .x = 1, .y = 1 } };
    var result = try json.parseOver(Held, testing.allocator, base, "{\"under\":{\"x\":2}}", .{});
    defer result.deinit();
    try testing.expectEqualDeep(Point{ .x = 2, .y = 1 }, result.value.under.*);
    try testing.expectEqualDeep(Point{ .x = 1, .y = 1 }, base.under.*);
    try testing.expectError(error.MissingField, json.parseOver(Held, testing.allocator, base, "{\"ends\":[{\"x\":2},{\"x\":2}]}", .{}));
    try testing.expectError(error.MissingField, json.parseOver(Held, testing.allocator, base, "{\"pair\":[2,{\"x\":2}]}", .{}));
}

test "every format of documents reads over a value" {
    const Conf = struct { name: []const u8, limits: Limits, on: bool = false };
    const base: Conf = .{ .name = "relay", .limits = .{ .per_minute = 600, .burst = 20 }, .on = true };
    const expected: Conf = .{ .name = "relay", .limits = .{ .per_minute = 60, .burst = 20 }, .on = true };
    inline for (.{
        .{ json, "{\"limits\":{\"per_minute\":60}}" },
        .{ json.jsonc, "{/* */\"limits\":{\"per_minute\":60,}}" },
        .{ json.json5, "{limits:{per_minute:60}}" },
        .{ strand.zon, ".{ .limits = .{ .per_minute = 60 } }" },
        .{ strand.toml, "limits.per_minute = 60" },
        .{ strand.yaml, "limits:\n  per_minute: 60\n" },
        .{ strand.xml, "<c><limits><per_minute>60</per_minute></limits></c>" },
        .{ strand.ini, "[limits]\nper_minute = 60\n" },
        .{ strand.cbor, "\xa1\x66limits\xa1\x6aper_minute\x18\x3c" },
        .{ strand.msgpack, "\x81\xa6limits\x81\xaaper_minute\x3c" },
    }) |case| {
        var result = try case[0].parseOver(Conf, testing.allocator, base, case[1], .{});
        defer result.deinit();
        try testing.expectEqualDeep(expected, result.value);
        var owned = try case[0].parseOverOwned(Conf, testing.allocator, base, case[1], .{});
        defer owned.deinit();
        try testing.expectEqualDeep(expected, owned.value);
    }
    const Env = struct { HOST: []const u8, PORT: u16 };
    var env = try strand.dotenv.parseOver(Env, testing.allocator, .{ .HOST = "a", .PORT = 80 }, "PORT=81\n", .{});
    defer env.deinit();
    try testing.expectEqualDeep(Env{ .HOST = "a", .PORT = 81 }, env.value);
}

test "a document read over a value is its merge patch applied and read" {
    const gpa = testing.allocator;
    try shakedown.check(gpa, {}, readAsPatched, .{ .cases = 2000 });
}

const Node = struct {
    a: u8,
    b: ?u8 = null,
    c: []const u8 = &.{},
    d: struct { a: u8, b: ?u8 = null },
    e: std.array_hash_map.String(struct { a: u8, b: ?u8 = null }) = .empty,
};
fn readAsPatched(_: void, case: *shakedown.Case) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const whole = try node(a, case.source, true);
    const part = try node(a, case.source, false);
    case.note("{s} over {s}", .{ part, whole });

    const target = try json.parseLeaky(json.Value, a, whole, .{});
    const patched = try json.patch.merge(a, target, try json.parseLeaky(json.Value, a, part, .{}), .{});
    const expected = json.parseLeaky(Node, a, try written(a, patched), .{});
    var result = json.parseOver(Node, testing.allocator, try json.parseLeaky(Node, a, whole, .{}), part, .{}) catch |err| {
        try testing.expectError(err, expected);
        return;
    };
    defer result.deinit();
    try testing.expectEqualStrings(try written(a, try expected), try written(a, result.value));
}
fn written(a: std.mem.Allocator, value: anytype) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    try json.write(&out.writer, value, .{});
    return out.written();
}
/// A `Node` as JSON: every member, or some of them.
fn node(a: std.mem.Allocator, source: *shakedown.Source, whole: bool) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.writeByte('{');
    try leaf(w, source, true);
    if (whole or gen.boolean(source)) try w.print(",\"c\":\"{s}\"", .{([_][]const u8{ "", "x", "long" })[gen.int(source, u8) % 3]});
    if (whole or gen.boolean(source)) {
        try w.writeAll(",\"d\":{");
        try leaf(w, source, whole);
        try w.writeByte('}');
    }
    if (gen.boolean(source)) {
        try w.writeAll(",\"e\":{");
        var first = true;
        for ("pqrs") |name| if (gen.boolean(source)) {
            if (!first) try w.writeByte(',');
            first = false;
            try w.print("\"{c}\":{{", .{name});
            try leaf(w, source, whole);
            try w.writeByte('}');
        };
        try w.writeByte('}');
    }
    try w.writeByte('}');
    return out.written();
}
fn leaf(w: *std.Io.Writer, source: *shakedown.Source, whole: bool) !void {
    const named = whole or gen.boolean(source);
    if (named) try w.print("\"a\":{d}", .{gen.int(source, u8) % 9});
    switch (gen.int(source, u8) % 3) {
        0 => {},
        1 => try w.print("{s}\"b\":{d}", .{ if (named) "," else "", gen.int(source, u8) % 9 }),
        else => try w.print("{s}\"b\":null", .{if (named) "," else ""}),
    }
}
