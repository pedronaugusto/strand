//! A JSON value kept as its bytes, through the public API.
const std = @import("std");
const strand = @import("strand.zig");
const json = strand.json;
const jsonl = strand.jsonl;
const Raw = json.Raw;
const testing = std.testing;

test Raw {
    const Mark = struct {
        kind: []const u8,
        data: Raw = .{ .bytes = "null" },
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const line = "{\"kind\":\"beat\",\"data\":{ \"who\" : \"ada\", \"n\": [1, 2.50] }}";
    const mark = try json.parseLeaky(Mark, a, line, .{});
    // The value's own bytes, spacing and all, borrowed from the line.
    try testing.expectEqualStrings("{ \"who\" : \"ada\", \"n\": [1, 2.50] }", mark.data.bytes);
    try testing.expect(mark.data.bytes.ptr == line.ptr + std.mem.find(u8, line, "{ ").?);

    // Decoded when it is wanted, as whatever it is wanted as.
    const Data = struct { who: []const u8, n: []const f64 };
    const data = try json.parseLeaky(Data, a, mark.data.bytes, .{});
    try testing.expectEqualStrings("ada", data.who);
    try testing.expectEqual(@as(f64, 2.5), data.n[1]);

    // Written back as it came.
    var out: std.Io.Writer.Allocating = .init(a);
    try json.write(&out.writer, mark, .{});
    try testing.expectEqualStrings(line, out.written());

    // Absent, it is its default: JSON null.
    const bare = try json.parseLeaky(Mark, a, "{\"kind\":\"beat\"}", .{});
    try testing.expectEqualStrings("null", bare.data.bytes);
}

test "a Raw refuses a key given twice however it is spelled, as reading the value does" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "{\"a\":1,\"\\u0061\":2}", "{\"\\n\":1,\"\\u000a\":2}", "{\"\\/\":1,\"/\":2}" }) |input| {
        try testing.expectError(error.DuplicateField, json.parseLeaky(json.Value, a, input, .{}));
        try testing.expectError(error.DuplicateField, json.parseLeaky(Raw, a, input, .{}));
        // An ignored member is passed over, and checked as it is.
        const wrapped = try std.mem.concat(a, u8, &.{ "{\"skip\":", input, ",\"keep\":1}" });
        try testing.expectError(error.DuplicateField, json.parseLeaky(struct { keep: u8 }, a, wrapped, .{ .ignore_unknown_fields = true }));
    }
    // Keys that differ in what they spell are two keys.
    _ = try json.parseLeaky(Raw, a, "{\"\\u0061\":1,\"\\u0062\":2,\"a\\\\\":3,\"a\\\\\\\\\":4}", .{});
}

test "parsing a Raw is the constructor that checks" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("[1, 2]", (try json.parseLeaky(Raw, a, "  [1, 2]\t", .{})).bytes);
    try testing.expectEqualStrings("\"x\"", (try json.parseLeaky(Raw, a, "\"x\"", .{})).bytes);
    try testing.expectError(error.SyntaxError, json.parseLeaky(Raw, a, "[1, 2", .{}));
    try testing.expectError(error.SyntaxError, json.parseLeaky(Raw, a, "[1] 2", .{}));
    try testing.expectError(error.SyntaxError, json.parseLeaky(Raw, a, "", .{}));
    // Owned parsing copies it with the rest.
    const line = "{\"data\":[1]}";
    var owned = try json.parseOwned(struct { data: Raw }, testing.allocator, line, .{});
    defer owned.deinit();
    try testing.expect(owned.value.data.bytes.ptr != line.ptr + 8);
    try testing.expectEqualStrings("[1]", owned.value.data.bytes);
}

test "a Raw made by hand is checked when it is written" {
    const Mark = struct { data: Raw };
    var buffer: [64]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try testing.expectError(error.InvalidRaw, json.write(&out, Mark{ .data = .{ .bytes = "[1," } }, .{}));
    try testing.expectError(error.InvalidRaw, json.write(&out, Mark{ .data = .{ .bytes = "1 2" } }, .{}));
}

test "a Raw is written on one line whatever line breaks it holds" {
    const Mark = struct { data: Raw };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var log: jsonl.Writer(Mark) = .init(&out.writer, .{});
    try log.write(.{ .data = .{ .bytes = "[1,\n2,\r\n3]" } });
    try testing.expectEqualStrings("{\"data\":[1, 2,  3]}\n", out.written());
    var source: std.Io.Reader = .fixed(out.written());
    var reader: jsonl.Reader(Mark) = .init(testing.allocator, &source, .{});
    defer reader.deinit();
    try testing.expectEqualStrings("[1, 2,  3]", (try reader.next()).?.value.data.bytes);
    try testing.expectEqual(@as(?jsonl.Line(Mark), null), try reader.next());
}

test "a Raw has a null of its own, is made from a value, and is read as a type" {
    const Mark = struct { kind: []const u8, data: Raw = .null };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const mark = try json.parseLeaky(Mark, a, "{\"kind\":\"k\"}", .{});
    try testing.expectEqualStrings("null", mark.data.bytes);

    // Made from any value the core writes, in one allocation of exactly its length.
    const made = try Raw.encode(testing.allocator, .{ .who = @as([]const u8, "ada"), .n = @as(u8, 3), .nest = [_]u8{ 1, 2 } }, .{});
    defer testing.allocator.free(made.bytes);
    try testing.expectEqualStrings("{\"who\":\"ada\",\"n\":3,\"nest\":[1,2]}", made.bytes);

    // And read back as whatever it is wanted as.
    const Data = struct { who: []const u8, n: u8, nest: [2]u8 };
    const data = try made.parse(Data, a, .{});
    try testing.expectEqualStrings("ada", data.who);
    try testing.expectEqual(@as(u8, 3), data.n);
    try testing.expectError(error.UnexpectedType, made.parse(struct { who: u8 }, a, .{ .ignore_unknown_fields = true }));

    // A value nested past a fixed stack's frames is made on the allocator it is given.
    var deep: std.Io.Writer.Allocating = .init(testing.allocator);
    defer deep.deinit();
    try deep.writer.splatByteAll('[', 120);
    try deep.writer.splatByteAll(']', 120);
    const big = try json.parseLeaky(json.Value, a, deep.written(), .{});
    const kept = try Raw.encode(testing.allocator, big, .{});
    defer testing.allocator.free(kept.bytes);
    try testing.expectEqualStrings(deep.written(), kept.bytes);
}

test "a Raw made from a std.json.Value is the one allocation it says" {
    const text = "{\"a\":[1,2.5,\"x\"],\"b\":{\"c\":null}}";
    var tree = try std.json.parseFromSlice(std.json.Value, testing.allocator, text, .{});
    defer tree.deinit();
    const made = try Raw.encode(testing.allocator, tree.value, .{});
    defer testing.allocator.free(made.bytes);
    try testing.expectEqualStrings(text, made.bytes);
    // Refused part way, nothing is left either.
    var items = [_]std.json.Value{ .{ .integer = 1 }, .{ .float = std.math.inf(f64) } };
    const refused: std.json.Value = .{ .array = .fromOwnedSlice(testing.allocator, &items) };
    try testing.expectError(error.UnsupportedValue, Raw.encode(testing.allocator, refused, .{}));
}

/// JSON that no value may be, each for one reason: a name given twice, nesting
/// past `Limits.depth` and past what is held of it on the stack, and numbers
/// past `Limits.numeric_bytes`.
fn anyJson(a: std.mem.Allocator, levels: usize) ![3][]const u8 {
    var deep: std.Io.Writer.Allocating = .init(a);
    try deep.writer.splatBytesAll("[{\"k\":", levels / 2);
    try deep.writer.writeAll("[]");
    try deep.writer.splatBytesAll("}]", levels / 2);
    var long: std.Io.Writer.Allocating = .init(a);
    try long.writer.writeAll("[-1");
    try long.writer.splatByteAll('7', 4000);
    try long.writer.writeAll(",0.");
    try long.writer.splatByteAll('3', 4000);
    try long.writer.writeAll("e-12]");
    return .{ "{\"a\":1,\"a\":{\"b\":2,\"b\":[3]},\"\\u0061\":null}", deep.written(), long.written() };
}

test "a Raw checked as syntax is any JSON, read and written, wherever it stands" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Field = struct { id: u8, body: Raw, note: ?Raw = null };
    const Outer = union(enum) { took: Field, gone: u8 };
    const Named = union(enum) {
        took: Field,
        gone: struct {},

        pub const strand = .{ .tag = "kind" };
    };
    for (try anyJson(a, 3000)) |body| {
        try testing.expectEqualStrings(body, (try json.parseLeaky(Raw, a, body, .{ .raw = .syntax })).bytes);
        try testing.expect(std.meta.isError(json.parseLeaky(Raw, a, body, .{})));

        const outer = try a.print("{{\"took\":{{\"id\":1,\"body\":{s},\"note\":{s}}}}}", .{ body, body });
        const took = (try json.parseLeaky(Outer, a, outer, .{ .raw = .syntax })).took;
        try testing.expectEqualStrings(body, took.body.bytes);
        try testing.expectEqualStrings(body, took.note.?.bytes);
        // The tag after what it says how to read.
        const last = try a.print("{{\"id\":1,\"body\":{s},\"note\":{s},\"kind\":\"took\"}}", .{ body, body });
        try testing.expectEqualStrings(body, (try json.parseLeaky(Named, a, last, .{ .raw = .syntax })).took.note.?.bytes);
        const list = try a.print("[1,{s},null]", .{body});
        try testing.expectEqualStrings(body, (try json.parseLeaky([]const Raw, a, list, .{ .raw = .syntax }))[1].bytes);

        var out: std.Io.Writer.Allocating = .init(a);
        try json.write(&out.writer, Outer{ .took = took }, .{ .gpa = testing.allocator, .raw = .syntax });
        try testing.expectEqualStrings(outer, out.written());
        var refused: std.Io.Writer.Allocating = .init(a);
        try testing.expect(std.meta.isError(json.write(&refused.writer, Outer{ .took = took }, .{ .gpa = testing.allocator })));
    }
}

test "beside a Raw checked as syntax, what is read into a type stays strict" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const all = try anyJson(a, 3000);
    const Kept = struct { id: u8, body: Raw };
    try testing.expectError(error.DuplicateField, json.parseLeaky(Kept, a, "{\"id\":1,\"body\":{\"a\":1,\"a\":2},\"id\":1}", .{ .raw = .syntax }));
    try testing.expectError(error.DuplicateField, json.parseLeaky(Kept, a, "{\"id\":1,\"body\":{\"a\":1,\"a\":2},\"body\":1}", .{ .raw = .syntax }));
    for (all, [_]anyerror{ error.DuplicateField, error.DepthLimit, error.LengthLimit }) |body, expected| {
        try testing.expectError(expected, json.parseLeaky(json.Value, a, body, .{ .raw = .syntax }));
        const beside = try a.print("{{\"value\":{s},\"body\":{s}}}", .{ body, body });
        try testing.expectError(expected, json.parseLeaky(struct { value: json.Value, body: Raw }, a, beside, .{ .raw = .syntax }));
    }
}

test "a Raw checked as syntax is still JSON, and its limits on the whole hold" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const deep = (try anyJson(a, 3000))[1];
    const crossed = try a.dupe(u8, deep);
    crossed[crossed.len - 1] = '}';
    var out: std.Io.Writer.Allocating = .init(a);
    for ([_][]const u8{
        "",      "{",         "[1,]", "[,1]", "{\"a\":1,}", "{\"a\" 1}", "{1:1}",    "[1 2]", "[1}",
        "[1]]",  "{\"a\":1]", "01",   "1.",   "nul",        "\"\x01\"",  "\"\xff\"", "1 2",   "{\"a\":}",
        crossed,
    }) |bad| {
        try testing.expect(std.meta.isError(json.parseLeaky(Raw, a, bad, .{ .raw = .syntax })));
        try testing.expectError(error.InvalidRaw, json.write(&out.writer, Raw{ .bytes = bad }, .{ .gpa = testing.allocator, .raw = .syntax }));
    }
    try testing.expectError(error.ItemLimit, json.parseLeaky(Raw, a, "[1,2,3,4,5,6]", .{ .raw = .syntax, .limits = .{ .items = 4 } }));
    try testing.expectError(error.WorkLimit, json.parseLeaky(Raw, a, deep, .{ .raw = .syntax, .limits = .{ .work = 100 } }));
}

test "a Raw checked as syntax costs a bit a level and no stack" {
    // 200 000 levels: a check that called itself for each would be out of stack.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const deep = (try anyJson(a, 200_000))[1];
    try testing.expectEqualStrings(deep, (try json.parseLeaky(Raw, a, deep, .{ .raw = .syntax })).bytes);
    var out: std.Io.Writer.Allocating = .init(a);
    try json.write(&out.writer, Raw{ .bytes = deep }, .{ .gpa = testing.allocator, .raw = .syntax });
    try testing.expectEqualStrings(deep, out.written());
    // With no allocator, as deep as the stack's bits go, and no deeper.
    try testing.expectError(error.OutOfMemory, json.write(&out.writer, Raw{ .bytes = deep }, .{ .raw = .syntax }));
    out.clearRetainingCapacity();
    const held = (try anyJson(a, 1000))[1];
    try json.write(&out.writer, Raw{ .bytes = held }, .{ .raw = .syntax });
    try testing.expectEqualStrings(held, out.written());
}
