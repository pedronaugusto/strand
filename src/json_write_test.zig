//! What a JSON writer escapes beyond what JSON must, and the names it sorts.
const std = @import("std");
const shakedown = @import("shakedown");
const core = @import("core.zig");
const json = @import("json.zig");

const testing = std.testing;

fn expect(want: []const u8, value: anytype, options: json.WriteOptions) !void {
    var with = options;
    with.gpa = with.gpa orelse testing.allocator;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try json.write(&out.writer, value, with);
    try testing.expectEqualStrings(want, out.written());
}

fn expectJson5(want: []const u8, raw: []const u8, options: json.WriteOptions) !void {
    var with = options;
    with.gpa = testing.allocator;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try json.json5.write(&out.writer, json.json5.Raw{ .bytes = raw }, with);
    try testing.expectEqualStrings(want, out.written());
}

const html: json.WriteOptions = .{ .escape = .{ .html = true } };
const ascii: json.WriteOptions = .{ .escape = .{ .non_ascii = true } };

test "what HTML would read is escaped, in names, texts and what is kept as its bytes" {
    const Page = struct { @"<a>": []const u8 = "</script>&\u{2028}\u{2029}\u{e9}", raw: json.Raw = .{ .bytes = "{\"<!--\":\"\\u003c>\"}" } };
    try expect("{\"\\u003ca\\u003e\":\"\\u003c/script\\u003e\\u0026\\u2028\\u2029\u{e9}\",\"raw\":{\"\\u003c!--\":\"\\u003c\\u003e\"}}", Page{}, html);
    try expect("[\n  \"\\u003c\"\n]", [_][]const u8{"<"}, .{ .escape = .{ .html = true }, .whitespace = .indent_2 });
    // As they are, unless asked.
    try expect("\"<>&\u{2028}\u{e9}\"", "<>&\u{2028}\u{e9}", .{});
}

test "a document of ASCII, a character past U+FFFF as its surrogates" {
    // U+007F is ASCII, and as it is.
    try expect("{\"k\\u00e9\":\"\\u20ac\\ud83d\\ude00<\x7f\"}", core.Pairs([]const u8, []const u8){ .items = &.{.{ .key = "k\u{e9}", .value = "\u{20ac}\u{1f600}<\x7f" }} }, ascii);
}

test "JSON5's own places for a character: a name, a space, a comment, after a backslash" {
    try expectJson5("{\\u00e9:'\\u00e9'}", "{\u{e9}:'\\\u{e9}'}", ascii);
    try expectJson5("[1, 2]", "[1,\u{a0}2]", ascii);
    try expectJson5("[1,// \\u00e9\n2]", "[1,// \u{e9}\u{2028}2]", html_ascii);
    try expectJson5("['a\\\nb',/* \\u2028 \\u003c */1]", "['a\\\u{2028}b',/* \u{2028} < */1]", html_ascii);
    try expectJson5("'\\u003c'", "'\\<'", html);
}
const html_ascii: json.WriteOptions = .{ .escape = .{ .html = true, .non_ascii = true } };

test "names are sorted by their bytes, at every depth, whoever gave them" {
    const Inner = struct { b: u8 = 1, a: u8 = 2 };
    const Record = struct { z: Inner = .{}, B: ?u8 = null, a: json.Raw = .{ .bytes = "[{\"y\":1.0, \"x\":[]}]" }, @"\u{e9}": u8 = 3 };
    try expect("{\"B\":null,\"a\":[{\"x\":[],\"y\":1.0}],\"z\":{\"a\":2,\"b\":1},\"\u{e9}\":3}", Record{}, .{ .sort_names = true });
    try expect("{\n\t\"a\": 2,\n\t\"b\": 1\n}", Inner{}, .{ .sort_names = true, .whitespace = .indent_tab });
    try expect("{\"\\u003c\":1,\"a\":2}", core.Pairs([]const u8, u8){ .items = &.{ .{ .key = "a", .value = 2 }, .{ .key = "<", .value = 1 } } }, .{ .sort_names = true, .escape = .{ .html = true } });
    // It holds the document, so it needs memory; and a name given twice has no order.
    var buffer: [64]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try testing.expectError(error.OutOfMemory, json.write(&out, Inner{}, .{ .sort_names = true }));
    try testing.expectError(error.InvalidRaw, json.write(&out, json.Raw{ .bytes = "{\"a\":1,\"a\":2}" }, .{ .sort_names = true, .raw = .syntax, .gpa = testing.allocator }));
    try testing.expectEqual(0, out.end);
}

test "an object left open, and a document written by pieces, are escaped as one written whole" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const options: json.WriteOptions = .{ .escape = .{ .html = true, .non_ascii = true }, .sort_names = true, .gpa = testing.allocator };
    var object = try json.writeObjectOpen(&out.writer, .{ .b = "<", .a = "\u{e9}" }, options);
    try object.member("&", "\u{1f600}");
    try object.close();
    try testing.expectEqualStrings("{\"a\":\"\\u00e9\",\"b\":\"\\u003c\",\"\\u0026\":\"\\ud83d\\ude00\"}", out.written());

    out.clearRetainingCapacity();
    var writer: json.Writer = .init(testing.allocator, &out.writer, options);
    defer writer.deinit();
    try writer.begin(.object);
    try writer.member("<\u{e9}", ">");
    try writer.end();
    try writer.finish();
    try testing.expectEqualStrings("{\"\\u003c\\u00e9\":\"\\u003e\"}", out.written());
}

const characters = [_][]const u8{ "a", "<", ">", "&", "/", "*", "\u{e9}", "\u{a0}", "\u{2028}", "\u{2029}", "\u{feff}", "\u{10400}", "\u{1f600}" };

/// A few of `characters` and of `more`.
fn some(s: *shakedown.Source, w: *std.Io.Writer, more: []const []const u8) !void {
    const gen = shakedown.gen;
    for (0..gen.intRange(s, u8, 0, 4)) |_| {
        const at = gen.intRange(s, usize, 0, characters.len + more.len - 1);
        try w.writeAll(if (at < characters.len) characters[at] else more[at - characters.len]);
    }
}

/// What may stand between two tokens.
fn between(s: *shakedown.Source, w: *std.Io.Writer) !void {
    switch (shakedown.gen.intRange(s, u8, 0, 5)) {
        0 => {
            try w.writeAll("/*");
            try some(s, w, &.{ "*", "'" });
            try w.writeAll(" */");
        },
        1 => {
            try w.writeAll("//");
            try some(s, w, &.{ "\"", "[" });
            try w.writeAll("\n");
        },
        2 => try w.writeAll(shakedown.gen.oneOf(s, []const u8, &.{ "\u{a0}", "\u{2028}", "\u{feff}", " " })),
        else => {},
    }
}

fn sameValue(_: void, case: *shakedown.Case) anyerror!void {
    const gen = shakedown.gen;
    const s = case.source;
    var buffer: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try w.writeByte('{');
    for (0..gen.intRange(s, u8, 1, 4)) |i| {
        try between(s, &w);
        // A name with no quotes, then one with.
        const quote: []const u8 = gen.oneOf(s, []const u8, &.{ "'", "\"" });
        if (gen.boolean(s)) try w.print("n{d}\u{e9}\\u00e9", .{i}) else {
            try w.print("{s}{d}", .{ quote, i });
            try some(s, &w, &.{ "\\\\", "\\n", "\\\n" });
            try w.writeAll(quote);
        }
        try between(s, &w);
        try w.writeByte(':');
        try between(s, &w);
        try w.writeAll(quote);
        try some(s, &w, &.{ "\\\u{2028}", "\\\u{e9}", "\\\u{1f600}", "\\<", "\\\\", "\\\n" });
        try w.writeAll(quote);
        try between(s, &w);
        try w.writeByte(',');
    }
    try w.writeByte('}');
    try between(s, &w);
    const text = w.buffered();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const want = json.json5.parseLeaky(json.Value, a, text, .{}) catch |err| switch (err) {
        // A comment that a U+2028 in it ends.
        error.SyntaxError => return,
        else => |e| return e,
    };
    const options: json.WriteOptions = .{ .gpa = a, .escape = .{ .html = gen.boolean(s), .non_ascii = gen.boolean(s) }, .sort_names = gen.boolean(s), .whitespace = if (gen.boolean(s)) .indent_1 else .minified };
    var out: std.Io.Writer.Allocating = .init(a);
    try json.json5.write(&out.writer, json.json5.Raw{ .bytes = text }, options);
    for (out.written()) |b| try testing.expect((!options.escape.non_ascii or b < 0x80) and (!options.escape.html or (b != '<' and b != '>' and b != '&')));
    try testing.expect(want.eql(try json.json5.parseLeaky(json.Value, a, out.written(), .{})));
}

test "a JSON5 document written as ASCII is read as it was" {
    try shakedown.check(testing.allocator, {}, sameValue, .{ .cases = 4000 });
}
