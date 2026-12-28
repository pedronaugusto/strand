//! What a parsed value of each format answers: whether it is another, what is
//! under a key, and what a JSON Pointer leads to, in it and in JSON's bytes.

const std = @import("std");
const testing = std.testing;
const strand = @import("strand.zig");
const json = strand.json;

fn expectSame(want: bool, a: []const u8, b: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const x = try json.json5.parseLeaky(json.Value, arena.allocator(), a, .{});
    const y = try json.json5.parseLeaky(json.Value, arena.allocator(), b, .{});
    errdefer std.debug.print("{s} and {s}\n", .{ a, b });
    try testing.expectEqual(want, x.eql(y));
    try testing.expectEqual(want, y.eql(x));
    try testing.expect(x.eql(x));
}

test "a JSON value is another by what it says, not how it is spelled" {
    for ([_][2][]const u8{
        .{ "null", " null " },
        .{ "true", "true" },
        .{ "\"a\\u0062\"", "\"ab\"" },
        .{ "[1, [2]]", "[1,[2]]" },
        .{ "{\"a\": 1, \"b\": {\"c\": 2, \"d\": 3}}", "{\"b\": {\"d\": 3, \"c\": 2}, \"a\": 1}" },
        .{ "{}", "{ }" },
    }) |case| try expectSame(true, case[0], case[1]);
    for ([_][2][]const u8{
        .{ "null", "false" },
        .{ "true", "false" },
        .{ "\"1\"", "1" },
        .{ "\"a\"", "\"b\"" },
        .{ "[1, 2]", "[2, 1]" },
        .{ "[1]", "[1, 1]" },
        .{ "[]", "{}" },
        .{ "{\"a\": 1}", "{\"a\": 2}" },
        .{ "{\"a\": 1}", "{\"b\": 1}" },
        .{ "{\"a\": 1}", "{\"a\": 1, \"b\": 1}" },
    }) |case| try expectSame(false, case[0], case[1]);
}

test "a JSON number is another by its value, nothing rounded" {
    for ([_][2][]const u8{
        .{ "1", "1.0" },
        .{ "1", "10e-1" },
        .{ "100", "1E+2" },
        .{ "0.05", "5e-2" },
        .{ "12.50", "1.25e1" },
        .{ "0", "-0" },
        .{ "0", "0.0e999999999999999999999999" },
        .{ "-1.5", "-15e-1" },
        .{ "9007199254740993", "9007199254740993.0" },
        // JSON5's spellings, of the same numbers.
        .{ "0x1F", "31" },
        .{ "0x1F", "0x001f" },
        .{ "-0x10", "-16.0" },
        .{ "0x0", "-0x0" },
        .{ "+1", "1" },
        .{ ".5", "0.5" },
        .{ "5.", "5" },
        .{ "Infinity", "+Infinity" },
        .{ "NaN", "-NaN" },
        // 2^128 - 1, the most that is brought to decimal, and past it.
        .{ "0xffffffffffffffffffffffffffffffff", "340282366920938463463374607431768211455" },
        .{ "0x1FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF", "0x01ffffffffffffffffffffffffffffffff" },
        .{ "1e99999999999999999999", "1e99999999999999999999" },
    }) |case| try expectSame(true, case[0], case[1]);
    for ([_][2][]const u8{
        .{ "1", "-1" },
        .{ "1", "10" },
        .{ "12", "1.2" },
        .{ "101", "11" },
        .{ "0.1", "0.10000000000000000001" },
        // A double holds neither, and reads both as 9007199254740992.
        .{ "9007199254740993", "9007199254740992" },
        .{ "1e400", "1e401" },
        .{ "1e400", "Infinity" },
        .{ "Infinity", "-Infinity" },
        .{ "NaN", "Infinity" },
        .{ "0", "1" },
        .{ "0x10", "10" },
        .{ "0x10", "-0x10" },
    }) |case| try expectSame(false, case[0], case[1]);
}

test "a value a caller made of text that is no number is compared as text" {
    const Value = json.Value;
    for ([_][]const u8{ "", "-", "+", "0x", "1e", "abc" }) |text| {
        const value: Value = .{ .number = text };
        try testing.expect(value.eql(value));
        try testing.expect(!value.eql(.{ .number = "1" }));
        try testing.expect(!(Value{ .number = "1" }).eql(value));
    }
}

test "every value in a JSON document is where its pointer says, read or not" {
    const document =
        \\{"a": [1, {"b/c": [true, null]}, []], "~": {"": "x", "n\u0065w": {}}, "0": 2.50, "é": "\n"}
    ;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try json.parseLeaky(json.Value, a, document, .{});
    // The root, its four members, and the eight values inside those.
    try testing.expectEqual(@as(usize, 13), try expectWithin(a, document, root, root, ""));
    try testing.expectEqual(@as(?json.Value, null), root.get("b"));
    try testing.expectEqual(@as(?json.Value, null), root.get("a").?.get("0"));
    try testing.expectEqual(@as(?json.Value, null), try root.pointer("/a/3"));
    try testing.expectEqual(@as(?json.Value, null), try root.pointer("/a/-"));
    try testing.expectEqual(@as(?json.Value, null), try root.pointer("/0/0"));
    try testing.expectError(error.InvalidPointer, root.pointer("a"));
    try testing.expectError(error.InvalidPointer, root.pointer("/~"));
}

/// Checks that `pointer` leads to `value` in `root` and in `document`, and so
/// for each value in it, and returns how many there are.
fn expectWithin(a: std.mem.Allocator, document: []const u8, root: json.Value, value: json.Value, pointer: []const u8) anyerror!usize {
    try testing.expect((try root.pointer(pointer)).?.eql(value));
    const raw = (try json.lookup(document, pointer, .{})).?;
    try testing.expect((try raw.parse(json.Value, a, .{})).eql(value));
    var count: usize = 1;
    switch (value) {
        .array => |items| for (items, 0..) |item, i| {
            count += try expectWithin(a, document, root, item, try a.print("{s}/{d}", .{ pointer, i }));
        },
        .object => |members| for (members) |member| {
            var token: std.Io.Writer.Allocating = .init(a);
            for (member.key) |b| switch (b) {
                '~' => try token.writer.writeAll("~0"),
                '/' => try token.writer.writeAll("~1"),
                else => try token.writer.writeByte(b),
            };
            try testing.expect(value.get(member.key).?.eql(member.value));
            count += try expectWithin(a, document, root, member.value, try a.print("{s}/{s}", .{ pointer, token.written() }));
        },
        else => {},
    }
    return count;
}

test "a pointer leads through each format's own value" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const toml = try strand.toml.parseLeaky(strand.toml.Value, a, "[[jobs]]\nname = \"a/b\"\n[[jobs]]\n\"x/y\" = 2\n", .{});
    try testing.expectEqualStrings("a/b", (try toml.pointer("/jobs/0/name")).?.string);
    try testing.expectEqual(@as(i64, 2), (try toml.pointer("/jobs/1/x~1y")).?.integer);
    try testing.expectEqual(@as(?strand.toml.Value, null), try toml.pointer("/jobs/2"));
    try testing.expectError(error.InvalidPointer, toml.pointer("jobs"));

    // Only a key that is a string has a name a pointer can spell.
    const yaml = try strand.yaml.parseLeaky(strand.yaml.Value, a, "jobs:\n- name: x\n1: number\n'2': text\n", .{});
    try testing.expectEqualStrings("x", (try yaml.pointer("/jobs/0/name")).?.string);
    try testing.expectEqual(@as(?strand.yaml.Value, null), try yaml.pointer("/1"));
    try testing.expectEqualStrings("text", (try yaml.pointer("/2")).?.string);

    // RFC 8949, appendix A: {"a": 1, "b": [2, 3]}.
    const cbor = try strand.cbor.parseLeaky(strand.cbor.Value, a, "\xa2\x61\x61\x01\x61\x62\x82\x02\x03", .{});
    try testing.expectEqual(@as(u64, 3), (try cbor.pointer("/b/1")).?.unsigned);
    try testing.expectEqual(@as(u64, 1), cbor.get(.{ .text = "a" }).?.unsigned);
    try testing.expectEqual(@as(?strand.cbor.Value, null), cbor.get(.{ .bytes = "a" }));
    try testing.expectEqual(@as(?strand.cbor.Value, null), try cbor.pointer("/a/0"));

    // The same in MessagePack: fixmap 2, fixstr 1, fixarray 2.
    const msgpack = try strand.msgpack.parseLeaky(strand.msgpack.Value, a, "\x82\xa1\x61\x01\xa1\x62\x92\x02\x03", .{});
    try testing.expectEqual(@as(u64, 3), (try msgpack.pointer("/b/1")).?.unsigned);
    try testing.expectEqual(@as(u64, 1), msgpack.get(.{ .str = "a" }).?.unsigned);
    try testing.expectEqual(@as(?strand.msgpack.Value, null), try msgpack.pointer("/c"));
}
