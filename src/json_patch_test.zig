//! JSON Patch, JSON Merge Patch and the patch between two documents: the json-patch
//! organisation's suite, RFC 7396's examples, and that a patch made is one that
//! makes what it was made for.
const std = @import("std");
const shakedown = @import("shakedown");
const testdata = @import("testdata");
const json = @import("json.zig");

const testing = std.testing;
const patch = json.patch;
const Operation = patch.Operation;

fn read(a: std.mem.Allocator, text: []const u8) !json.Value {
    return json.parseLeaky(json.Value, a, text, .{});
}

fn operations(a: std.mem.Allocator, text: []const u8) json.ParseError([]const Operation)![]const Operation {
    return json.parseLeaky([]const Operation, a, text, .{ .ignore_unknown_fields = true });
}

fn expectSame(want: json.Value, got: json.Value) !void {
    if (want.eql(got)) return;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try json.write(&out.writer, .{ .want = want, .got = got }, .{ .gpa = testing.allocator });
    std.debug.print("{s}\n", .{out.written()});
    return error.TestExpectedEqual;
}

/// A case of the suite: `patch` makes `expected` of `doc`, or leaves it where
/// that is not said, or is refused as `error` says in words.
const Case = struct {
    comment: ?[]const u8 = null,
    doc: json.Value,
    patch: json.Raw,
    expected: ?json.Raw = null,
    @"error": ?[]const u8 = null,
    disabled: bool = false,
};

test "the JSON Patch suite" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var made: usize = 0;
    var refused: usize = 0;
    inline for (.{ "tests.json", "spec_tests.json" }) |file| {
        for (try json.parseLeaky([]const Case, a, testdata.file("corpus/json-patch/" ++ file), .{ .raw = .syntax })) |case| {
            errdefer std.debug.print("{s}: {s}\n", .{ file, case.comment orelse case.patch.bytes });
            const result = if (operations(a, case.patch.bytes)) |list| patch.apply(a, case.doc, list, .{}) else |err| err;
            if (case.@"error" != null) {
                refused += 1;
                if (result) |_| return error.TestExpectedError else |_| {}
                continue;
            }
            made += 1;
            try expectSame(if (case.expected) |raw| try read(a, raw.bytes) else case.doc, try result);
        }
    }
    try testing.expectEqual(76, made);
    try testing.expectEqual(36, refused);
}

fn expectRefused(want: anyerror, at: usize, document: []const u8, list: []const u8, options: patch.Options) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostics: patch.Options.Diagnostics = .{};
    var with = options;
    with.diagnostics = &diagnostics;
    try testing.expectError(want, patch.apply(a, try read(a, document), try operations(a, list), with));
    try testing.expectEqual(at, diagnostics.operation);
}

fn repeated(comptime text: []const u8, comptime times: usize) []const u8 {
    var all: []const u8 = "";
    for (0..times) |_| all = all ++ text;
    return all;
}

test "a patch refused says which operation did it, and why" {
    const ok = "{\"op\":\"add\",\"path\":\"/b\",\"value\":1},";
    try expectRefused(error.TestFailed, 1, "{}", "[" ++ ok ++ "{\"op\":\"test\",\"path\":\"/b\",\"value\":2}]", .{});
    try expectRefused(error.PathNotFound, 1, "{}", "[" ++ ok ++ "{\"op\":\"remove\",\"path\":\"/c\"}]", .{});
    try expectRefused(error.PathNotFound, 0, "[]", "[{\"op\":\"remove\",\"path\":\"\"}]", .{});
    try expectRefused(error.PathNotFound, 0, "[]", "[{\"op\":\"add\",\"path\":\"/1\",\"value\":1}]", .{});
    try expectRefused(error.InvalidPointer, 0, "{}", "[{\"op\":\"add\",\"path\":\"b\",\"value\":1}]", .{});
    // Into itself: once it is taken away nothing is there to take it.
    try expectRefused(error.PathNotFound, 0, "{\"a\":{}}", "[{\"op\":\"move\",\"from\":\"/a\",\"path\":\"/a/b\"}]", .{});
    // A document that doubles.
    try expectRefused(error.ItemLimit, 6, "{}", "[" ++ ok ++ comptime repeated("{\"op\":\"copy\",\"from\":\"\",\"path\":\"/c\"},", 5) ++ "{\"op\":\"copy\",\"from\":\"\",\"path\":\"/d\"}]", .{ .limits = .{ .items = 40 } });
    try expectRefused(error.DepthLimit, 1, "{}", "[" ++ ok ++ "{\"op\":\"add\",\"path\":\"/c\",\"value\":[[[1]]]}]", .{ .limits = .{ .depth = 3 } });
}

test "a patch is written as it is read, and the documents it is made to stay as they are" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "[{\"op\":\"add\",\"path\":\"/a/-\",\"value\":null},{\"op\":\"move\",\"from\":\"/b\",\"path\":\"/a/0\"},{\"op\":\"copy\",\"from\":\"/a\",\"path\":\"/c~1d\"},{\"op\":\"remove\",\"path\":\"/a/1\"},{\"op\":\"replace\",\"path\":\"/c~1d/2\",\"value\":{\"n\":1.0}},{\"op\":\"test\",\"path\":\"/a\",\"value\":[{},null]}]";
    const list = try operations(a, text);
    var out: std.Io.Writer.Allocating = .init(a);
    try json.write(&out.writer, list, .{ .gpa = a });
    try testing.expectEqualStrings(text, out.written());

    const document = try read(a, "{\"a\":[1],\"b\":{}}");
    const got = try patch.apply(a, document, list, .{});
    out.clearRetainingCapacity();
    try json.write(&out.writer, got, .{ .gpa = a });
    try testing.expectEqualStrings("{\"a\":[{},null],\"c/d\":[{},1,{\"n\":1.0}]}", out.written());
    try expectSame(try read(a, "{\"a\":[1],\"b\":{}}"), document);
}

test "RFC 7396's examples" {
    const cases = [_][3][]const u8{
        .{ "{\"a\":\"b\"}", "{\"a\":\"c\"}", "{\"a\":\"c\"}" },
        .{ "{\"a\":\"b\"}", "{\"b\":\"c\"}", "{\"a\":\"b\",\"b\":\"c\"}" },
        .{ "{\"a\":\"b\"}", "{\"a\":null}", "{}" },
        .{ "{\"a\":\"b\",\"b\":\"c\"}", "{\"a\":null}", "{\"b\":\"c\"}" },
        .{ "{\"a\":[\"b\"]}", "{\"a\":\"c\"}", "{\"a\":\"c\"}" },
        .{ "{\"a\":\"c\"}", "{\"a\":[\"b\"]}", "{\"a\":[\"b\"]}" },
        .{ "{\"a\":{\"b\":\"c\"}}", "{\"a\":{\"b\":\"d\",\"c\":null}}", "{\"a\":{\"b\":\"d\"}}" },
        .{ "{\"a\":[{\"b\":\"c\"}]}", "{\"a\":[1]}", "{\"a\":[1]}" },
        .{ "[\"a\",\"b\"]", "[\"c\",\"d\"]", "[\"c\",\"d\"]" },
        .{ "{\"a\":\"b\"}", "[\"c\"]", "[\"c\"]" },
        .{ "{\"a\":\"foo\"}", "null", "null" },
        .{ "{\"a\":\"foo\"}", "\"bar\"", "\"bar\"" },
        .{ "{\"e\":null}", "{\"a\":1}", "{\"e\":null,\"a\":1}" },
        .{ "[1,2]", "{\"a\":\"b\",\"c\":null}", "{\"a\":\"b\"}" },
        .{ "{}", "{\"a\":{\"bb\":{\"ccc\":null}}}", "{\"a\":{\"bb\":{}}}" },
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (cases) |case| {
        const got = try patch.merge(a, try read(a, case[0]), try read(a, case[1]), .{});
        var out: std.Io.Writer.Allocating = .init(a);
        try json.write(&out.writer, got, .{ .gpa = a });
        try testing.expectEqualStrings(case[2], out.written());
    }
    try testing.expectError(error.DepthLimit, patch.merge(a, .null_value, try read(a, "{\"a\":{\"b\":{}}}"), .{ .limits = .{ .depth = 1 } }));
    try testing.expectError(error.ItemLimit, patch.merge(a, .null_value, try read(a, "[1,2,3]"), .{ .limits = .{ .items = 3 } }));
}

fn expectDiff(want: []const u8, from: []const u8, to: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.Io.Writer.Allocating = .init(a);
    try json.write(&out.writer, try patch.diff(a, try read(a, from), try read(a, to), .{}), .{ .gpa = a });
    try testing.expectEqualStrings(want, out.written());
}

test "the patch between two documents names what differs and no more" {
    try expectDiff("[]", "{\"a\":1,\"b\":[1.0]}", "{\"b\":[1],\"a\":1}");
    try expectDiff("[{\"op\":\"replace\",\"path\":\"\",\"value\":2}]", "1", "2");
    try expectDiff("[{\"op\":\"remove\",\"path\":\"/a~1~0\"},{\"op\":\"add\",\"path\":\"/c\",\"value\":null}]", "{\"a/~\":1,\"b\":2}", "{\"b\":2,\"c\":null}");
    // One element put in, one taken out, and one changed deep down.
    try expectDiff("[{\"op\":\"add\",\"path\":\"/1\",\"value\":9}]", "[1,2,3]", "[1,9,2,3]");
    try expectDiff("[{\"op\":\"remove\",\"path\":\"/2\"},{\"op\":\"remove\",\"path\":\"/1\"}]", "[1,2,3,4]", "[1,4]");
    try expectDiff("[{\"op\":\"replace\",\"path\":\"/1/x/0\",\"value\":3}]", "[0,{\"x\":[2]},5]", "[0,{\"x\":[3]},5]");
}

/// A document of a few names and numbers, so that two often have parts alike.
fn arbitrary(s: *shakedown.Source, a: std.mem.Allocator, depth: u8) !json.Value {
    const gen = shakedown.gen;
    switch (gen.intRange(s, u8, 0, if (depth == 0) 3 else 7)) {
        0 => return .null_value,
        1 => return .{ .boolean = gen.boolean(s) },
        2 => return .{ .number = gen.oneOf(s, []const u8, &.{ "0", "1", "1.0", "-2e3" }) },
        3 => return .{ .string = gen.oneOf(s, []const u8, &.{ "", "a", "~/" }) },
        4, 5 => {
            const items = try a.alloc(json.Value, gen.intRange(s, u8, 0, 5));
            for (items) |*item| item.* = try arbitrary(s, a, depth - 1);
            return .{ .array = items };
        },
        else => {
            var members: std.ArrayList(@typeInfo(@FieldType(json.Value, "object")).pointer.child) = .empty;
            for ([_][]const u8{ "a", "b/", "~c", "", "0" }) |name| if (gen.boolean(s)) try members.append(a, .{ .key = name, .value = try arbitrary(s, a, depth - 1) });
            if (gen.boolean(s)) std.mem.reverse(@TypeOf(members.items[0]), members.items);
            return .{ .object = members.items };
        },
    }
}

fn leads(_: void, case: *shakedown.Case) anyerror!void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const from = try arbitrary(case.source, a, 3);
    const to = try arbitrary(case.source, a, 3);
    const list = try patch.diff(a, from, to, .{});
    try testing.expectEqual(from.eql(to), list.len == 0);
    try expectSame(to, try patch.apply(a, from, list, .{}));
    // As it goes over a wire.
    var out: std.Io.Writer.Allocating = .init(a);
    try json.write(&out.writer, list, .{ .gpa = a });
    try expectSame(to, try patch.apply(a, from, try operations(a, out.written()), .{}));
}

test "the patch from one document to another makes the other" {
    try shakedown.check(testing.allocator, {}, leads, .{ .cases = 5000 });
}
