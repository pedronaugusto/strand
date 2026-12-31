//! JSONPath: the RFC's compliance suite, what a query is refused with and
//! where, and what bounds a selection.
const std = @import("std");
const shakedown = @import("shakedown");
const testdata = @import("testdata");
const json = @import("json.zig");
const iregexp = @import("testing/iregexp.zig");

const testing = std.testing;
const Query = json.path.Query;
const matcher: json.path.Matcher = .{ .matches = iregexp.matches };

const Case = struct {
    name: []const u8,
    selector: []const u8,
    document: ?json.Raw = null,
    result: ?json.Raw = null,
    result_paths: []const []const u8 = &.{},
    /// Where an object's members have no order, each that is right.
    results: []const json.Raw = &.{},
    results_paths: []const []const []const u8 = &.{},
    invalid_selector: bool = false,
    tags: []const []const u8 = &.{},
};

test "the JSONPath compliance suite" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const suite = try json.parseLeaky(struct { description: []const u8, tests: []const Case }, a, testdata.file("corpus/jsonpath/cts.json"), .{});
    try testing.expectEqual(753, suite.tests.len);
    var failed: usize = 0;
    for (suite.tests) |case| holds(a, case) catch |err| {
        std.debug.print("{s}: {s}: {t}\n", .{ case.name, case.selector, err });
        failed += 1;
    };
    try testing.expectEqual(0, failed);
}

fn holds(a: std.mem.Allocator, case: Case) !void {
    const query = Query.parse(a, case.selector, .{}) catch |err| return if (case.invalid_selector) {} else err;
    if (case.invalid_selector) return error.TestExpectedError;
    const document = try json.parseLeaky(json.Value, a, case.document.?.bytes, .{});
    const nodes = try query.select(a, document, .{ .matcher = matcher });
    const values = try a.alloc(json.Value, nodes.len);
    const paths = try a.alloc([]const u8, nodes.len);
    for (nodes, values, paths) |node, *value, *path| {
        value.* = node.value;
        var out: std.Io.Writer.Allocating = .init(a);
        try node.writePath(&out.writer);
        path.* = out.written();
        // The pointer leads to the same value, and the path is a query for it.
        var pointer: std.Io.Writer.Allocating = .init(a);
        try node.writePointer(&pointer.writer);
        try testing.expect((try document.pointer(pointer.written())).?.eql(node.value));
        const back = try (try Query.parse(a, path.*, .{})).select(a, document, .{});
        try testing.expect(back.len == 1 and back[0].value.eql(node.value));
    }
    const got: json.Value = .{ .array = values };
    if (case.result) |want| {
        try testing.expect(got.eql(try json.parseLeaky(json.Value, a, want.bytes, .{})));
        return expectPaths(case.result_paths, paths);
    }
    for (case.results, case.results_paths) |want, want_paths| {
        if (!got.eql(try json.parseLeaky(json.Value, a, want.bytes, .{}))) continue;
        return expectPaths(want_paths, paths);
    }
    return error.TestExpectedEqual;
}

fn expectPaths(want: []const []const u8, got: []const []const u8) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g);
}

fn expectRefused(want: anyerror, offset: usize, text: []const u8, options: json.path.ParseOptions) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diagnostics: json.path.ParseOptions.Diagnostics = .{};
    var with = options;
    with.diagnostics = &diagnostics;
    try testing.expectError(want, Query.parse(arena.allocator(), text, with));
    try testing.expectEqual(offset, diagnostics.offset);
}

test "a query refused says at which byte" {
    try expectRefused(error.InvalidQuery, 0, "a.b", .{});
    try expectRefused(error.InvalidQuery, 1, "$ ", .{});
    try expectRefused(error.InvalidQuery, 4, "$[01]", .{});
    try expectRefused(error.InvalidQuery, 6, "$[?@.a=1]", .{});
    try expectRefused(error.UnknownFunction, 3, "$[?first(@)]", .{});
    // A query of many nodes has no value to compare, and a length is no test.
    try expectRefused(error.InvalidQuery, 3, "$[?@.*==1]", .{});
    try expectRefused(error.InvalidQuery, 3, "$[?length(@)]", .{});
    try expectRefused(error.DepthLimit, 6, "$[?((((@.a))))]", .{ .limits = .{ .depth = 3 } });
    try expectRefused(error.DepthLimit, 12, "$[?@[?@[?@[?@.a]]]]", .{ .limits = .{ .depth = 3 } });
    try expectRefused(error.InputLimit, 0, "$.abc", .{ .limits = .{ .input_bytes = .fromRaw(4) } });
}

fn count(text: []const u8, document: []const u8, options: json.path.SelectOptions) !usize {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const query = try Query.parse(a, text, .{});
    return (try query.select(a, try json.parseLeaky(json.Value, a, document, .{}), options)).len;
}

test "numbers are compared by their digits, whatever a double holds" {
    const document = "[9007199254740993, 9007199254740992, 9.007199254740993e15, -1, 0.0, 1e400, 1e-400, 1E99999999999999999999]";
    try testing.expectEqual(2, try count("$[?@ == 9007199254740993]", document, .{}));
    try testing.expectEqual(4, try count("$[?@ < 9007199254740993]", document, .{}));
    try testing.expectEqual(2, try count("$[?@ > 1e300]", document, .{}));
    try testing.expectEqual(1, try count("$[?@ > 1e401]", document, .{}));
    try testing.expectEqual(2, try count("$[?@ > 0 && @ < 9007199254740993]", document, .{}));
    try testing.expectEqual(1, try count("$[?@ < -0]", document, .{}));
}

test "a selection is bounded in what it looks at, and says that it has no matcher" {
    const document = "[[[[1]]],{\"a\":\"b\"}]";
    try testing.expectError(error.MatcherMissing, count("$[?match(@.a, 'b')]", document, .{}));
    try testing.expectEqual(1, try count("$[?match(@.a, 'b')]", document, .{ .matcher = matcher }));
    try testing.expectEqual(6, try count("$..*", document, .{}));
    try testing.expectError(error.ItemLimit, count("$..*", document, .{ .limits = .{ .items = 11 } }));
    try testing.expectError(error.DepthLimit, count("$..*", document, .{ .limits = .{ .depth = 3 } }));
    // Each value looked at once for each value there is.
    try testing.expectError(error.ItemLimit, count("$..[?count($..*) > 0]", document, .{ .limits = .{ .items = 60 } }));
    try testing.expectError(error.WorkLimit, count("$[?@ == $]", document, .{ .limits = .{ .work = 10 } }));
    const long = "[[\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"]]";
    try testing.expectError(error.WorkLimit, count("$[?@ == @]", long, .{ .limits = .{ .work = 40 } }));
    try testing.expectEqual(1, try count("$[?@ == @]", long, .{ .limits = .{ .work = 100 } }));
}

const pieces = [_][]const u8{
    "$",   "@",  ".",  "..",  "*",       "[",      "]",      "?",      "(",    ")",   "!",    "&&",   "||", "==", "!=", "<", "<=", ",", ":", " ", "a", "b1", "'a'", "\"b\"", "'\\u0061'", "0", "-1", "2", "1.5e0", "true", "null",
    "[0]", ".a", "[?", "@.a", "length(", "count(", "value(", "match(", "$..*", "[*]", "[1:]", "::-1", "'",  "\\",
};

fn never(_: void, case: *shakedown.Case) anyerror!void {
    const gen = shakedown.gen;
    const s = case.source;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var text: std.ArrayList(u8) = .empty;
    try text.append(a, '$');
    if (gen.boolean(s)) try text.appendSlice(a, "[?@");
    for (0..gen.intRange(s, u8, 0, 12)) |_| try text.appendSlice(a, gen.oneOf(s, []const u8, &pieces));
    if (gen.boolean(s)) try text.append(a, ']');
    var diagnostics: json.path.ParseOptions.Diagnostics = .{};
    const query = Query.parse(a, text.items, .{ .limits = .{ .depth = 8 }, .diagnostics = &diagnostics }) catch {
        try testing.expect(diagnostics.offset <= text.items.len);
        return;
    };
    const document = try json.parseLeaky(json.Value, a, "{\"a\":[1,{\"a\":\"b\",\"b1\":[0,null]},-1.5],\"b\":{\"a\":true},\"b1\":[]}", .{});
    const nodes = query.select(a, document, .{ .matcher = matcher, .limits = .{ .items = 20_000 } }) catch |err| switch (err) {
        error.ItemLimit => return,
        else => |e| return e,
    };
    for (nodes) |node| {
        var pointer: std.Io.Writer.Allocating = .init(a);
        try node.writePointer(&pointer.writer);
        try testing.expect((try document.pointer(pointer.written())).?.eql(node.value));
    }
}

test "any text is a query or refused, and what a query selects lies where it says" {
    try shakedown.check(testing.allocator, {}, never, .{ .cases = 20000 });
}
