//! `zon.Tree`: what it answers, what it refuses and where it says so, and that
//! it reads a document as Zig reads one.
const std = @import("std");
const strand = @import("strand.zig");
const testing = std.testing;

const Tree = strand.zon.Tree;

const manifest =
    \\.{
    \\    .name = .demo,
    \\    .@"ver\x73ion" = "0.1\x2e0",
    \\    .fingerprint = 0x1_0,
    \\    .lazy = true,
    \\    .paths = .{ "src", "build.zig" },
    \\    .none = .{},
    \\    .notes =
    \\    \\one
    \\    \\two
    \\    ,
    \\}
;

test "a tree answers for each kind of value, and null for another" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const tree: Tree = try .parse(arena.allocator(), manifest, .{});
    const all = (try tree.entries(tree.root())).?;
    try testing.expectEqual(7, all.len);
    const name = (try tree.field(all, "name")).?;
    try testing.expectEqualStrings("demo", (try tree.enumLiteral(name)).?);
    try testing.expectEqual(null, try tree.string(name));
    try testing.expectEqual(null, tree.boolean(name));
    try testing.expectEqual(null, tree.unsigned(name));
    try testing.expectEqual(null, try tree.fields(name));
    try testing.expectEqual(null, try tree.items(name));
    const version = (try tree.field(all, "version")).?;
    try testing.expectEqualStrings("0.1.0", (try tree.string(version)).?);
    try testing.expectEqual(null, try tree.enumLiteral(version));
    const span = tree.span(version);
    try testing.expectEqualStrings("\"0.1\\x2e0\"", manifest[span.start..span.end]);
    try testing.expectEqual(16, tree.unsigned((try tree.field(all, "fingerprint")).?));
    try testing.expectEqual(true, tree.boolean((try tree.field(all, "lazy")).?));
    try testing.expectEqualStrings("one\ntwo", (try tree.string((try tree.field(all, "notes")).?)).?);
    const paths = (try tree.items((try tree.field(all, "paths")).?)).?;
    try testing.expectEqual(2, paths.len);
    try testing.expectEqualStrings("build.zig", (try tree.string(paths[1])).?);
    // `.{}` is a list and a struct.
    const none = (try tree.field(all, "none")).?;
    try testing.expectEqual(0, (try tree.items(none)).?.len);
    try testing.expectEqual(0, (try tree.fields(none)).?.len);
    try testing.expectEqual(null, try tree.field(all, "absent"));
}

/// `.{ .x = ` and `times` of `open`, each closed by `close`; `1` within where there is none.
fn nested(a: std.mem.Allocator, open: []const u8, times: usize, close: []const u8) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, ".{ .x = ");
    for (0..times) |_| try text.appendSlice(a, open);
    if (close.len == 0) try text.append(a, '1');
    for (0..times) |_| try text.appendSlice(a, close);
    try text.appendSlice(a, " }");
    return text.items;
}

test "a document is refused before std's parser would recurse past the limit" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try Tree.parse(a, try nested(a, ".{", 127, "}"), .{});
    var said: Tree.Diagnostics = .{};
    try testing.expectError(error.DepthLimit, Tree.parse(a, try nested(a, ".{", 128, "}"), .{ .diagnostics = &said }));
    // The brace of the 129th.
    try testing.expectEqual(8 + 127 * 2 + 1, said.offset);
    // What ZON does not have, at the 128th within the brace; a number's first minus nests nothing.
    for ([_]struct { []const u8, usize }{ .{ "~", 127 }, .{ "(", 127 }, .{ "-", 128 }, .{ "if ", 127 } }) |case| {
        try testing.expectError(error.DepthLimit, Tree.parse(a, try nested(a, case[0], 200, ""), .{ .diagnostics = &said }));
        try testing.expectEqual(8 + case[1] * case[0].len, said.offset);
    }
    _ = try Tree.parse(a, ".{ .a = .{1} }", .{ .limits = .{ .depth = 2 } });
    try testing.expectError(error.DepthLimit, Tree.parse(a, ".{ .a = .{1} }", .{ .limits = .{ .depth = 1 } }));
    try testing.expectError(error.InputLimit, Tree.parse(a, ".{ .a = 1 }", .{ .limits = .{ .input_bytes = .fromRaw(10) } }));
}

test "what is wrong with a document is said where it is" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { []const u8, Tree.ParseError, []const u8 }{
        .{ ".{ .a = 1", error.SyntaxError, "1:10: error: expected ',' after initializer" },
        .{ ".{\n .a = '\xc3' }", error.InvalidUtf8, "2:8: error: not UTF-8" },
        .{ ".{\n .a = .{\"\"},\n .a = 1 }", error.DuplicateField, "3:7: error: a field given twice" },
        .{ ".{ .@\"\\q\" = 1 }", error.SyntaxError, "1:5: error: an invalid name" },
        .{ ".{ .@\"\" = 1 }", error.SyntaxError, "1:5: error: an invalid name" },
        .{ ".{ .a = \"\\q\" }", error.SyntaxError, "1:9: error: an invalid string" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        var said: Tree.Diagnostics = .{};
        try testing.expectError(case[1], first(a, case[0], &said));
        try testing.expectEqualStrings(case[2], try a.print("{f}", .{said}));
        // Nobody has to ask why.
        try testing.expectError(case[1], first(a, case[0], null));
    }
    var said: Tree.Diagnostics = .{};
    const tree: Tree = try .parse(a, ".{ .a = 1 }", .{ .diagnostics = &said });
    try testing.expectEqualStrings("", said.reason);
    tree.refused((try tree.fields(tree.root())).?[0].value, "expected a string");
    try testing.expectEqualStrings("1:9: error: expected a string", try a.print("{f}", .{said}));
}

/// The field `a` of `text`, which is a string.
fn first(a: std.mem.Allocator, text: []const u8, said: ?*Tree.Diagnostics) !?[]const u8 {
    const tree: Tree = try .parse(a, text, .{ .diagnostics = said });
    const value = try tree.field((try tree.fields(tree.root())).?, "a") orelse return null;
    return tree.string(value);
}

test "a field nobody asks for is parsed and no more" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // std's float reader takes neither number, and the other field is given twice.
    for ([_][]const u8{ ".x = 0x.P0", ".x = 0.0_05e94", ".x = 1, .x = 2", ".x = \"\\q\"" }) |other| {
        const text = try a.print(".{{ .a = \"kept\", {s} }}", .{other});
        try testing.expectEqualStrings("kept", (try first(a, text, null)).?);
    }
    const tree: Tree = try .parse(a, ".{ .x = 1, .x = 2 }", .{});
    try testing.expectError(error.DuplicateField, tree.entries(tree.root()));
}

fn readAll(a: std.mem.Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const tree: Tree = try .parse(arena.allocator(), manifest, .{});
    for ((try tree.entries(tree.root())).?) |each| {
        _ = try tree.string(each.value);
        _ = try tree.enumLiteral(each.value);
        _ = try tree.items(each.value);
    }
}

test "a tree fails cleanly when memory ends" {
    try testing.checkAllAllocationFailures(testing.allocator, readAll, .{});
}
