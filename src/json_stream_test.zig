//! JSON documents read and written a piece at a time (`json.Reader`,
//! `json.Writer`), held to what the parse of the whole says.
const std = @import("std");
const shakedown = @import("shakedown");
const strand = @import("strand.zig");
const fixtures = @import("testing/fixtures.zig");
const suite = @import("testing/json_suite.zig");

const core = strand.core;
const json = strand.json;
const testing = std.testing;
const gpa = testing.allocator;

/// Every token of the document `reader` reads, written again by `writer`.
fn copy(reader: *json.Reader, writer: *json.Writer) !void {
    while (try reader.next()) |token| switch (token) {
        .object_begin => try writer.begin(.object),
        .array_begin => try writer.begin(.array),
        .object_end, .array_end => try writer.end(),
        .key => |name| try writer.name(name),
        .string => |text| try writer.value(text),
        .number => |lexeme| try writer.value(json.Value{ .number = lexeme }),
        .boolean => |value| try writer.value(value),
        .null => try writer.value(@as(?u8, null)),
    };
    try writer.finish();
}

/// `text` read token by token off a stream that hands over `chunk` bytes at a
/// time through a buffer of `room`, written again, on `gpa`.
fn copied(text: []const u8, room: usize, chunk: usize, options: json.WriteOptions) ![]u8 {
    var buffer: [64]u8 = undefined;
    var stream: fixtures.Chunked = .init(text, buffer[0..room], chunk);
    var reader: json.Reader = .init(gpa, &stream.interface, .{});
    defer reader.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var writer: json.Writer = .init(gpa, &out.writer, options);
    defer writer.deinit();
    try copy(&reader, &writer);
    return out.toOwnedSlice();
}

const document = "{\"a\":[1,-2.50e3,\"x\\\"]\u{e9}\",[],{}],\"b\\n\":{\"c\":null,\"d\":[true,false]},\"\":\"\"}";

test "every token is read and written again, however the stream is cut" {
    const spaced = " {\r\n\t\"a\" : [ 1 , -2.50e3, \"x\\u0022]\\u00e9\" , [ ] ,{ }], \"b\\u000a\":{\"c\":null , \"d\":[true,false]} ,\"\":\"\"} \n";
    for ([_]usize{ 1, 2, 7, 64 }) |room| for ([_]usize{ 1, 3, 64 }) |chunk| {
        const text = try copied(spaced, room, chunk, .{});
        defer gpa.free(text);
        try testing.expectEqualStrings(document, text);
    };
    for ([_][]const u8{ "0", "true", "\"\"", "null" }) |scalar| {
        const text = try copied(scalar, 1, 1, .{});
        defer gpa.free(text);
        try testing.expectEqualStrings(scalar, text);
    }
}

test "a document written a piece at a time is laid out as one written whole" {
    var parsed = try json.parse(json.Value, gpa, document, .{});
    defer parsed.deinit();
    inline for (.{ .minified, .indent_2, .indent_tab }) |whitespace| {
        var whole: std.Io.Writer.Allocating = .init(gpa);
        defer whole.deinit();
        try json.write(&whole.writer, parsed.value, .{ .gpa = gpa, .whitespace = whitespace });
        const pieces = try copied(document, 64, 64, .{ .whitespace = whitespace });
        defer gpa.free(pieces);
        try testing.expectEqualStrings(whole.written(), pieces);
    }
}

test "tokens accept the documents of JSONTestSuite that a parse accepts" {
    for (suite.cases) |case| {
        errdefer std.debug.print("{s}\n", .{case.name});
        var buffer: [5]u8 = undefined;
        var stream: fixtures.Chunked = .init(case.input, &buffer, 3);
        var reader: json.Reader = .init(gpa, &stream.interface, .{});
        defer reader.deinit();
        const accepted = while (reader.next()) |token| {
            if (token == null) break true;
        } else |_| false;
        try testing.expectEqual(case.accept, accepted);
        // Read whole or passed over, it is the same document.
        var fixed: std.Io.Reader = .fixed(case.input);
        var passing: json.Reader = .init(gpa, &fixed, .{});
        defer passing.deinit();
        const passed = if (passing.skip()) |_| (if (passing.next()) |token| token == null else |_| false) else |_| false;
        try testing.expectEqual(case.accept, passed);
    }
}

const Row = struct { id: u32, name: []const u8 = "" };

test "the elements of an array inside a document are read one at a time" {
    const text = "{\"meta\":{\"skipped\":[1,{\"rows\":2}]},\"rows\":[{\"id\":1,\"name\":\"a\"},{\"id\":2},{\"id\":3,\"name\":\"\\u0063\"}],\"count\":3}";
    var buffer: [16]u8 = undefined;
    var stream: fixtures.Chunked = .init(text, &buffer, 5);
    var reader: json.Reader = .init(gpa, &stream.interface, .{});
    defer reader.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var rows: std.ArrayList(Row) = .empty;
    var count: ?u32 = null;
    try reader.begin(.object);
    while (try reader.member()) |name| {
        if (std.mem.eql(u8, name, "rows")) {
            try reader.begin(.array);
            while (try reader.element(Row, arena.allocator())) |row| try rows.append(arena.allocator(), row);
        } else if (std.mem.eql(u8, name, "count")) {
            count = try reader.value(u32, arena.allocator());
        } else try reader.skip();
    }
    try testing.expectEqual(null, try reader.next());
    try testing.expectEqual(3, count);
    // The values are the arena's: the stream has gone on past them.
    @memset(&buffer, 'x');
    try testing.expectEqualDeep(@as([]const Row, &.{ .{ .id = 1, .name = "a" }, .{ .id = 2 }, .{ .id = 3, .name = "c" } }), rows.items);
}

test "an element that is no row is refused and the next one read; damage is the end" {
    var stream: std.Io.Reader = .fixed("[{\"id\":1},{\"id\":-1},{\"no\":[1]},{\"id\":2},{\"id\" 3},{\"id\":4}]");
    var diagnostics: core.Diagnostics = .{};
    var reader: json.Reader = .init(gpa, &stream, .{ .diagnostics = &diagnostics });
    defer reader.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try reader.begin(.array);
    try testing.expectEqual(1, (try reader.element(Row, a)).?.id);
    try testing.expectError(error.NumberOutOfRange, reader.element(Row, a));
    try testing.expectEqual(10, reader.start);
    try testing.expectError(error.UnknownField, reader.element(Row, a));
    try testing.expectEqual(2, (try reader.element(Row, a)).?.id);
    for (0..2) |_| try testing.expectError(error.SyntaxError, reader.element(Row, a));
    try testing.expectError(error.SyntaxError, reader.next());
}

test "what is asked for where it is not is refused, and nothing is taken" {
    var stream: std.Io.Reader = .fixed("{\"a\":[1],\"b\":2}  tail");
    var reader: json.Reader = .init(gpa, &stream, .{});
    defer reader.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.UnexpectedType, reader.leave());
    try testing.expectError(error.UnexpectedType, reader.member());
    try testing.expectError(error.UnexpectedType, reader.begin(.array));
    try reader.begin(.object);
    try testing.expectError(error.UnexpectedType, reader.value(u8, a));
    try testing.expectError(error.UnexpectedType, reader.element(u8, a));
    try testing.expectEqual(json.Reader.Kind.key, (try reader.peek()).?);
    try testing.expectEqualStrings("a", (try reader.member()).?);
    try testing.expectError(error.UnexpectedType, reader.member());
    try reader.begin(.array);
    try testing.expectError(error.UnexpectedType, reader.member());
    try testing.expectEqual(1, (try reader.element(u8, a)).?);
    try testing.expectEqual(null, try reader.element(u8, a));
    try reader.leave();
    // The document's value is over; what comes after it is the stream's.
    try testing.expectEqualStrings("  tail", stream.buffered());
    try testing.expectError(error.SyntaxError, reader.next());
}

fn toEnd(reader: *json.Reader) json.Reader.Error!void {
    while (try reader.next()) |_| {}
}

test "a value is held to the limits and the document is not" {
    const limits: core.Limits = .{ .input_bytes = .fromRaw(8), .string_bytes = .fromRaw(4), .key_bytes = .fromRaw(2), .numeric_bytes = .fromRaw(3), .depth = 2 };
    const Case = struct { text: []const u8, err: anyerror, after: bool };
    for ([_]Case{
        .{ .text = "[\"12345\",1]", .err = error.LengthLimit, .after = true },
        .{ .text = "[\"\\u0031 2\",1]", .err = error.InputLimit, .after = false },
        .{ .text = "[1234,1]", .err = error.LengthLimit, .after = true },
        .{ .text = "[[[1]]]", .err = error.DepthLimit, .after = false },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.text});
        var stream: std.Io.Reader = .fixed(case.text);
        var reader: json.Reader = .init(gpa, &stream, .{ .limits = limits });
        defer reader.deinit();
        try testing.expectError(case.err, toEnd(&reader));
        // Past a token that was taken whole the next is read, and past any other none is.
        if (case.after) {
            try testing.expectEqualStrings("1", (try reader.next()).?.number);
        } else try testing.expectError(case.err, reader.next());
    }
    var named: std.Io.Reader = .fixed("{\"abc\":1}");
    var reader: json.Reader = .init(gpa, &named, .{ .limits = limits });
    defer reader.deinit();
    try reader.begin(.object);
    try testing.expectError(error.LengthLimit, reader.member());

    // A thousand elements of eight bytes at most.
    var long: std.Io.Writer.Allocating = .init(gpa);
    defer long.deinit();
    for (0..1000) |i| try long.writer.print("{s}\"{d}\"", .{ if (i == 0) "[" else ",", i });
    try long.writer.writeByte(']');
    var stream: std.Io.Reader = .fixed(long.written());
    var elements: json.Reader = .init(gpa, &stream, .{ .limits = limits });
    defer elements.deinit();
    try elements.begin(.array);
    var n: usize = 0;
    while (true) : (n += 1) {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        _ = try elements.element([]const u8, arena.allocator()) orelse break;
    }
    try testing.expectEqual(1000, n);
}

test "a stream that fails or ends inside a value says so" {
    for ([_][]const u8{ "", " ", "[", "[1", "[1,", "{\"a\"", "{\"a\":", "\"a", "tru", "{\"a\":1" }) |text| {
        errdefer std.debug.print("{s}\n", .{text});
        var stream: std.Io.Reader = .fixed(text);
        var reader: json.Reader = .init(gpa, &stream, .{});
        defer reader.deinit();
        try testing.expectError(error.SyntaxError, reader.skip());
    }
    var failing: std.Io.Reader = .failing;
    var room: [1]u8 = undefined;
    failing.buffer = &room;
    var reader: json.Reader = .init(gpa, &failing, .{});
    defer reader.deinit();
    for (0..2) |_| try testing.expectError(error.ReadFailed, reader.next());
}

test "a piece JSON has no place for is refused before anything is written" {
    var buffer: [64]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    var writer: json.Writer = .init(gpa, &out, .{});
    defer writer.deinit();
    try testing.expectError(error.Misplaced, writer.finish());
    try testing.expectError(error.Misplaced, writer.end());
    try testing.expectError(error.Misplaced, writer.name("a"));
    try writer.begin(.object);
    try testing.expectError(error.Misplaced, writer.value(@as(u8, 1)));
    try testing.expectError(error.Misplaced, writer.begin(.array));
    try testing.expectError(error.InvalidUtf8, writer.name("\xff"));
    try writer.name("a\n");
    try testing.expectError(error.Misplaced, writer.name("b"));
    try testing.expectError(error.Misplaced, writer.end());
    try writer.begin(.array);
    try testing.expectError(error.Misplaced, writer.name("b"));
    try writer.value(Row{ .id = 1 });
    try writer.value(@as(?u8, null));
    try writer.end();
    try testing.expectError(error.Misplaced, writer.finish());
    try writer.member("b", .{ @as(u8, 1), true });
    try writer.end();
    try writer.finish();
    try testing.expectError(error.Misplaced, writer.value(@as(u8, 1)));
    try testing.expectError(error.Misplaced, writer.begin(.object));
    try testing.expectEqualStrings("{\"a\\n\":[{\"id\":1,\"name\":\"\"},null],\"b\":[1,true]}", out.buffered());
}

test "after a write that failed the document is not whole, and containers are held to the depth" {
    var buffer: [64]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    var writer: json.Writer = .init(gpa, &out, .{ .limits = .{ .depth = 2 } });
    defer writer.deinit();
    try writer.begin(.array);
    try writer.begin(.array);
    try testing.expectError(error.DepthLimit, writer.begin(.array));
    try testing.expectError(error.UnsupportedValue, writer.value(std.math.inf(f64)));
    try testing.expectError(error.Misplaced, writer.value(@as(u8, 1)));
    try testing.expectError(error.Misplaced, writer.end());
    try testing.expectError(error.Misplaced, writer.finish());

    var short: [1]u8 = undefined;
    var full: std.Io.Writer = .fixed(&short);
    var cut: json.Writer = .init(gpa, &full, .{});
    defer cut.deinit();
    try cut.begin(.array);
    try testing.expectError(error.WriteFailed, cut.end());
    try testing.expectError(error.Misplaced, cut.finish());
}

test "memory that runs out reading or writing leaves nothing" {
    const Sweep = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var buffer: [4]u8 = undefined;
            var stream: fixtures.Chunked = .init("[{\"\\u0061\":[\"\\u0062 and more\"]},{\"id\":7,\"name\":\"a name\"}]", &buffer, 4);
            var reader: json.Reader = .init(allocator, &stream.interface, .{});
            defer reader.deinit();
            var out: std.Io.Writer.Discarding = .init(&.{});
            var writer: json.Writer = .init(allocator, &out.writer, .{});
            defer writer.deinit();
            var arena: std.heap.ArenaAllocator = .init(allocator);
            defer arena.deinit();
            try reader.begin(.array);
            try writer.begin(.array);
            try reader.begin(.object);
            try writer.begin(.object);
            try writer.name((try reader.member()).?);
            try writer.value(try reader.value(json.Value, arena.allocator()));
            try reader.leave();
            try writer.end();
            const row = (try reader.element(Row, arena.allocator())).?;
            try testing.expectEqualStrings("a name", row.name);
            try writer.value(row);
            try writer.end();
            try writer.finish();
        }
    };
    var no_resize: shakedown.alloc.NoResize = .init(gpa);
    try testing.checkAllAllocationFailures(no_resize.allocator(), Sweep.run, .{});
}
