//! Unions tagged inside their object (`strand.tag`) and the member peek
//! (`json.memberOf`), through the public API: the parse agreeing with the
//! recorded answers, and the writer writing the one shape.

const std = @import("std");
const testdata = @import("testdata");
const testing = std.testing;
const strand_module = @import("strand.zig");
const json = strand_module.json;
const jsonl = strand_module.jsonl;

/// The union `testdata/corpus/tagged/answers.txt` was recorded against, tagged by
/// `type`, with no catch-all.
const Closed = union(enum) {
    assistant: struct { text: []const u8, n: u64 = 0 },
    ping,
    result: struct { ok: bool },
    pub const strand = .{ .tag = "type" };
};

/// The same, with a catch-all arm.
const Open = union(enum) {
    assistant: struct { text: []const u8, n: u64 = 0 },
    ping,
    result: struct { ok: bool },
    unknown,
    pub const strand = .{ .tag = "type", .other = "unknown" };
};

/// What a record a newer writer added looks like to a reader that keeps it.
const Kept = union(enum) {
    assistant: struct { text: []const u8, n: u64 = 0 },
    ping,
    other: json.Raw,
    pub const strand = .{ .tag = "type", .other = "other" };
};

const cases = testdata.file("corpus/tagged/cases.jsonl");
const recorded = testdata.file("corpus/tagged/answers.txt");

/// The class a recorded answer names, from the error this package names.
fn class(err: anyerror) []const u8 {
    return switch (err) {
        error.MissingField => "MissingField",
        error.DuplicateField => "DuplicateField",
        error.UnknownVariant => "InvalidEnumTag",
        // The recorded answers say "invalid type" and "invalid value" alike
        // for a value of the wrong kind and for one out of its type's range.
        error.UnexpectedType, error.NumberOutOfRange => "UnexpectedToken",
        else => "Syntax",
    };
}

/// Lines the recorded answers read and this package refuses, by their place in
/// the cases: they read a union tagged inside its object from a JSON array as
/// well, the tag first and the fields after it in order. No writer writes one;
/// a record here is an object.
const arrays = [_]usize{ 33, 39, 40 };

/// What `U` makes of `line`, as a recorded answer says it: `ok` and the value
/// written, or `err` and the class. Members an arm does not have are passed
/// over, as the recorded reader passes them over.
fn answer(comptime U: type, a: std.mem.Allocator, line: []const u8, diagnosed: bool) ![]const u8 {
    var where: strand_module.core.Diagnostics = .{};
    const v = json.parseLeaky(U, a, line, .{ .ignore_unknown_fields = true, .diagnostics = if (diagnosed) &where else null }) catch |err|
        return a.print("err {s}", .{class(err)});
    var out: std.Io.Writer.Allocating = .init(a);
    try json.write(&out.writer, v, .{});
    return a.print("ok {s}", .{out.written()});
}

test "a union tagged inside its object reads as the recorded answers say" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var lines = std.mem.splitScalar(u8, cases[0 .. cases.len - 1], '\n');
    var answers = std.mem.splitScalar(u8, recorded[0 .. recorded.len - 1], '\n');
    var number: usize = 0;
    while (lines.next()) |line| {
        number += 1;
        const expected = answers.next().?;
        const tab = std.mem.findScalar(u8, expected, '\t').?;
        const want = [2][]const u8{ expected[0..tab], expected[tab + 1 ..] };
        const array = std.mem.findScalar(usize, &arrays, number) != null;
        inline for (.{ Closed, Open }, 0..) |U, which| {
            for ([_]bool{ false, true }) |diagnosed| {
                const got = try answer(U, a, line, diagnosed);
                if (array) {
                    try testing.expectEqualStrings("err UnexpectedToken", got);
                } else {
                    testing.expectEqualStrings(want[which], got) catch |err| {
                        std.debug.print("case {d} {s}: {s}\n", .{ number, @typeName(U), line });
                        return err;
                    };
                }
            }
        }
    }
    try testing.expectEqual(@as(?[]const u8, null), answers.next());
}

test "the arm a newer writer added is kept whole and written back as it came" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const line = "{\"data\":[1, 2],\"type\":\"tool_use\",\"id\":\"t1\"}";
    for ([_]bool{ false, true }) |diagnosed| {
        var where: strand_module.core.Diagnostics = .{};
        const kept = try json.parseLeaky(Kept, a, line, .{ .diagnostics = if (diagnosed) &where else null });
        try testing.expectEqualStrings(line, kept.other.bytes);
        var out: std.Io.Writer.Allocating = .init(a);
        try json.write(&out.writer, kept, .{});
        try testing.expectEqualStrings(line, out.written());
    }
    // A record it knows is read as that arm, and a duplicate tag in one it
    // does not is still a duplicate.
    try testing.expectEqual(.ping, std.meta.activeTag(try json.parseLeaky(Kept, a, "{\"type\":\"ping\"}", .{})));
    try testing.expectError(error.DuplicateField, json.parseLeaky(Kept, a, "{\"type\":\"x\",\"type\":\"y\"}", .{}));
    try testing.expectError(error.DuplicateField, json.parseLeaky(Kept, a, "{\"a\":1,\"type\":\"x\",\"type\":\"y\"}", .{}));
    // Copied rather than borrowed when the result owns its storage.
    var copied = try json.parseOwned(Kept, testing.allocator, line, .{});
    defer copied.deinit();
    try testing.expect(copied.value.other.bytes.ptr != line.ptr);
}

test "unknown members of an arm follow ignore_unknown_fields, and the tag is not one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("hi", (try json.parseLeaky(Closed, a, "{\"text\":\"hi\",\"type\":\"assistant\"}", .{})).assistant.text);
    try testing.expectError(error.UnknownField, json.parseLeaky(Closed, a, "{\"type\":\"ping\",\"extra\":1}", .{}));
    try testing.expectError(error.UnknownField, json.parseLeaky(Closed, a, "{\"extra\":1,\"type\":\"assistant\",\"text\":\"x\"}", .{}));
    try testing.expectEqualStrings("x", (try json.parseLeaky(Closed, a, "{\"extra\":1,\"type\":\"assistant\",\"text\":\"x\"}", .{ .ignore_unknown_fields = true })).assistant.text);
    // The catch-all takes a record it does not know as it is.
    try testing.expectEqual(.unknown, std.meta.activeTag(try json.parseLeaky(Open, a, "{\"type\":\"new\",\"extra\":1}", .{})));
    // A payload's own duplicate is refused.
    try testing.expectError(error.DuplicateField, json.parseLeaky(Closed, a, "{\"type\":\"assistant\",\"text\":\"a\",\"text\":\"b\"}", .{}));
    // So is one among the members an arm with nothing in it passes over.
    const passing: json.ParseOptions = .{ .ignore_unknown_fields = true };
    for ([_][]const u8{
        "{\"type\":\"ping\",\"z\":1,\"z\":2}",
        "{\"z\":1,\"type\":\"ping\",\"z\":2}",
        "{\"z\":1,\"z\":2,\"type\":\"ping\"}",
    }) |line| try testing.expectError(error.DuplicateField, json.parseLeaky(Closed, a, line, passing));
    try testing.expect(try json.parseLeaky(Closed, a, "{\"y\":1,\"type\":\"ping\",\"z\":2}", passing) == .ping);
    // And among those of a record the catch-all takes.
    try testing.expectError(error.DuplicateField, json.parseLeaky(Open, a, "{\"type\":\"new\",\"z\":1,\"z\":2}", .{}));
    try testing.expect(try json.parseLeaky(Open, a, "{\"y\":1,\"type\":\"new\",\"z\":2}", .{}) == .unknown);
}

/// An expression, each operator's operand another: what nests tagged unions.
const Expression = union(enum) {
    leaf: struct { n: u32 },
    not: struct { of: *const Expression },
    pub const strand = .{ .tag = "op" };
};

/// The work of reading an expression `depth` operators deep in `format`.
fn expressionWork(comptime format: type, a: std.mem.Allocator, depth: usize) !usize {
    var e: Expression = .{ .leaf = .{ .n = 7 } };
    for (0..depth) |_| {
        const operand = try a.create(Expression);
        operand.* = e;
        e = .{ .not = .{ .of = operand } };
    }
    var out: std.Io.Writer.Allocating = .init(a);
    try format.write(&out.writer, e, .{});
    var parsed = try format.parse(Expression, testing.allocator, out.written(), .{});
    defer parsed.deinit();
    var read = parsed.value;
    for (0..depth) |_| read = read.not.of.*;
    try testing.expectEqual(7, read.leaf.n);
    return parsed.work_used;
}

test "nested unions whose tag comes first are each read once" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    inline for (.{ json, strand_module.cbor, strand_module.msgpack }) |format| {
        const shallow = try expressionWork(format, a, 20);
        const middle = try expressionWork(format, a, 40);
        const deep = try expressionWork(format, a, 60);
        // Read once, a level costs the same however many are around it; a
        // record scanned for its tag and then read costs its own subtree again.
        try testing.expectEqual(middle - shallow, deep - middle);
    }
}

test "a tag that comes first and one that comes last read alike under every item limit" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = "{\"type\":\"assistant\",\"text\":\"hi\",\"n\":2}";
    const last = "{\"text\":\"hi\",\"n\":2,\"type\":\"assistant\"}";
    // The union, and a key and a value for each member.
    for (0..9) |n| for ([_][]const u8{ first, last }) |line| {
        const items = json.parseLeaky(Closed, a, line, .{ .limits = .{ .items = n } });
        if (n < 7) try testing.expectError(error.ItemLimit, items) else try testing.expectEqualStrings("hi", (try items).assistant.text);
        // The tag is one of the record's members.
        const members = json.parseLeaky(Closed, a, line, .{ .limits = .{ .container_items = n } });
        if (n < 3) try testing.expectError(error.ItemLimit, members) else try testing.expectEqual(2, (try members).assistant.n);
    };
    // A tag given again is refused wherever it is, and whatever it says.
    inline for (.{
        "{\"type\":\"assistant\",\"text\":\"a\",\"type\":\"assistant\"}",
        "{\"type\":\"assistant\",\"text\":\"a\",\"type\":7}",
        "{\"type\":\"new\",\"text\":\"a\",\"type\":\"assistant\"}",
    }) |line| {
        try testing.expectError(error.DuplicateField, json.parseLeaky(Closed, a, line, .{ .ignore_unknown_fields = true }));
        try testing.expectError(error.DuplicateField, json.parseLeaky(Closed, a, line, .{ .ignore_unknown_fields = true, .duplicates = .last }));
    }
}

/// An arm of every shape whose reading depends on what it is asked for.
const Shaped = union(enum) {
    run: struct {
        modes: []const enum { fast, careful } = &.{},
        pair: struct { u8, enum { on, off } } = .{ 0, .off },
        inner: struct { type: []const u8 = "", n: u8 = 0 } = .{},
        n: u8 = 0,
    },
    stop,
    pub const strand = .{ .tag = "type" };
};

test "a tag reads alike first, last and between" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    inline for (.{
        .{ json, [_][]const u8{
            "{\"type\":\"run\",\"modes\":[\"fast\",\"careful\"],\"pair\":[1,\"on\"],\"inner\":{\"type\":\"x\",\"n\":2},\"n\":3}",
            "{\"modes\":[\"fast\",\"careful\"],\"type\":\"run\",\"pair\":[1,\"on\"],\"inner\":{\"type\":\"x\",\"n\":2},\"n\":3}",
            "{\"modes\":[\"fast\",\"careful\"],\"pair\":[1,\"on\"],\"inner\":{\"type\":\"x\",\"n\":2},\"n\":3,\"type\":\"run\"}",
        } },
        .{ strand_module.zon, [_][]const u8{
            ".{ .type = \"run\", .modes = .{ .fast, .careful }, .pair = .{ 1, .on }, .inner = .{ .type = \"x\", .n = 2 }, .n = 3 }",
            ".{ .modes = .{ .fast, .careful }, .type = \"run\", .pair = .{ 1, .on }, .inner = .{ .type = \"x\", .n = 2 }, .n = 3 }",
            ".{ .modes = .{ .fast, .careful }, .pair = .{ 1, .on }, .inner = .{ .type = \"x\", .n = 2 }, .n = 3, .type = \"run\" }",
        } },
        .{ strand_module.yaml, [_][]const u8{
            "{type: run, modes: [fast, careful], pair: [1, on], inner: {type: x, n: 2}, n: 3}",
            "{modes: [fast, careful], type: run, pair: [1, on], inner: {type: x, n: 2}, n: 3}",
            "{modes: [fast, careful], pair: [1, on], inner: {type: x, n: 2}, n: 3, type: run}",
        } },
        .{ strand_module.toml, [_][]const u8{
            "type = 'run'\nmodes = ['fast', 'careful']\npair = [1, 'on']\ninner = { type = 'x', n = 2 }\nn = 3\n",
            "modes = ['fast', 'careful']\ntype = 'run'\npair = [1, 'on']\ninner = { type = 'x', n = 2 }\nn = 3\n",
            "modes = ['fast', 'careful']\npair = [1, 'on']\ninner = { type = 'x', n = 2 }\nn = 3\ntype = 'run'\n",
        } },
    }) |case| {
        const format, const documents = case;
        for (documents) |document| {
            errdefer std.debug.print("\n{s}\n", .{document});
            const run = (try format.parseLeaky(Shaped, a, document, .{})).run;
            try testing.expectEqual(2, run.modes.len);
            try testing.expect(run.modes[0] == .fast and run.modes[1] == .careful);
            try testing.expectEqual(1, run.pair[0]);
            try testing.expect(run.pair[1] == .on);
            try testing.expectEqualStrings("x", run.inner.type);
            try testing.expectEqual(2, run.inner.n);
            try testing.expectEqual(3, run.n);
        }
    }
    // An arm of nothing but the tag, and one whose only other member is unknown.
    try testing.expect(try strand_module.zon.parseLeaky(Shaped, a, ".{ .type = \"stop\" }", .{}) == .stop);
    try testing.expectError(error.UnknownField, strand_module.zon.parseLeaky(Shaped, a, ".{ .other = .x, .type = \"run\" }", .{}));
    _ = (try strand_module.zon.parseLeaky(Shaped, a, ".{ .other = .{ .x }, .type = \"run\" }", .{ .ignore_unknown_fields = true })).run;
    // A key YAML would read as a number, taken for what the arm asks.
    const yaml = strand_module.yaml;
    const Pages = union(enum) {
        named: strand_module.core.Pairs([]const u8, []const u8),
        numbered: strand_module.core.Pairs(u32, []const u8),
        nested: struct { status: strand_module.core.Pairs([]const u8, []const u8) },
        pub const strand = .{ .tag = "kind" };
    };
    inline for (.{ "{404: gone, 200: fine, kind: ", "{404: gone, kind: " }, .{ "}", ", 200: fine}" }) |head, tail| {
        const named = (try yaml.parseLeaky(Pages, a, head ++ "named" ++ tail, .{})).named;
        try testing.expectEqual(2, named.items.len);
        try testing.expectEqualStrings("404", named.items[0].key);
        try testing.expectEqualStrings("fine", named.items[1].value);
        const numbered = (try yaml.parseLeaky(Pages, a, head ++ "numbered" ++ tail, .{})).numbered;
        try testing.expectEqual(2, numbered.items.len);
        try testing.expectEqual(200, numbered.items[1].key);
    }
    const nested = (try yaml.parseLeaky(Pages, a, "{status: {404: gone}, kind: nested}", .{})).nested;
    try testing.expectEqualStrings("404", nested.status.items[0].key);
}

test "a member beside a tag and its content is unknown, as in any record" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Counted = union(enum) {
        count: u8,
        none,
        pub const strand = .{ .tag = "t", .content = "c" };
    };
    const Strict = union(enum) {
        count: u8,
        pub const strand = .{ .tag = "t", .content = "c", .unknown_fields = .reject };
    };
    for ([_][]const u8{
        "{\"t\":\"count\",\"c\":1,\"trace\":\"x\"}",
        "{\"trace\":{\"t\":2},\"c\":1,\"t\":\"count\"}",
    }) |line| {
        try testing.expectEqual(1, (try json.parseLeaky(Counted, a, line, .{ .ignore_unknown_fields = true })).count);
        var diagnostics: strand_module.core.Diagnostics = .{};
        try testing.expectError(error.UnknownField, json.parseLeaky(Counted, a, line, .{ .diagnostics = &diagnostics }));
        try testing.expectEqualStrings("trace", diagnostics.path.frames()[0].name.view());
        try testing.expectError(error.UnknownField, json.parseLeaky(Strict, a, line, .{ .ignore_unknown_fields = true }));
    }
    // An arm with nothing in it has its content too, as it is written with it.
    try testing.expect(try json.parseLeaky(Counted, a, "{\"t\":\"none\",\"c\":{},\"trace\":1}", .{ .ignore_unknown_fields = true }) == .none);
    try testing.expectError(error.MissingField, json.parseLeaky(Counted, a, "{\"t\":\"none\",\"trace\":1}", .{ .ignore_unknown_fields = true }));
}

test "a value under a tag of its format, before the union's, is one value" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cbor = strand_module.cbor;
    const Entry = union(enum) {
        seen: struct { at: cbor.Epoch, type: u8 = 0, n: u8 },
        other: strand_module.core.Pairs([]const u8, cbor.Value),
        pub const strand = .{ .tag = "kind" };
    };
    // {"at": 1(5), "kind": "seen", "n": 7}, and the tag last.
    for ([_][]const u8{
        "\xa3\x62at\xc1\x05\x64kind\x64seen\x61n\x07",
        "\xa3\x62at\xc1\x05\x61n\x07\x64kind\x64seen",
        "\xbf\x62at\xc1\x05\x61n\x07\x64kind\x64seen\xff",
    }) |input| {
        const seen = (try cbor.parseLeaky(Entry, a, input, .{})).seen;
        try testing.expectEqual(5, seen.at.seconds);
        try testing.expectEqual(7, seen.n);
    }
    // {"a": 1(2), "kind": "other", "b": "kind"}: a value that spells the tag's name is no tag.
    const other = (try cbor.parseLeaky(Entry, a, "\xa3\x61a\xc1\x02\x64kind\x65other\x61b\x64kind", .{})).other;
    try testing.expectEqual(2, other.items.len);
    try testing.expectEqualStrings("kind", other.items[1].value.text);
}

test "an optional union tagged inside its record is asked for as the record it is" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const zon = strand_module.zon;
    for ([_][]const u8{ ".{ .type = \"result\", .ok = true }", ".{ .ok = true, .type = \"result\" }" }) |input| {
        try testing.expect((try zon.parseLeaky(?Closed, a, input, .{})).?.result.ok);
    }
    const Last = struct { last: ?Closed = null, count: u8 };
    const last = try zon.parseLeaky(Last, a, ".{ .last = .{ .type = \"assistant\", .text = \"t\" }, .count = 1 }", .{});
    try testing.expectEqualStrings("t", last.last.?.assistant.text);
    try testing.expect((try zon.parseLeaky(Last, a, ".{ .last = null, .count = 1 }", .{})).last == null);
    // The root of an XML document, whose name is an arm's only where the tag is not inside.
    for ([_][]const u8{ "<r><type>result</type><ok>true</ok></r>", "<r><ok>true</ok><type>result</type></r>" }) |input| {
        try testing.expect((try strand_module.xml.parseLeaky(?Closed, a, input, .{})).?.result.ok);
    }
}

test "an XML union's tag is found after elements read as a list" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const List = union(enum) {
        list: struct { a: []const u8, b: []const u16 },
        pub const strand = .{ .tag = "type" };
    };
    const list = (try strand_module.xml.parseLeaky(List, arena.allocator(), "<r><b>1</b><b>2</b><a>x</a><b>3</b><type>list</type></r>", .{})).list;
    try testing.expectEqualStrings("x", list.a);
    try testing.expectEqualSlices(u16, &.{ 1, 2, 3 }, list.b);
}

test "a slice in an arm is allocated once, as it is in a plain record" {
    const n = 1000;
    const Items = struct { items: []const u32 };
    const Tagged = union(enum) {
        list: Items,
        pub const strand = .{ .tag = "type" };
    };
    const Counted = strand_module.core.Pairs([]const u8, u32);
    const Map = union(enum) {
        map: Counted,
        pub const strand = .{ .tag = "type" };
    };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try out.writer.writeAll("{\"items\":[0");
    for (1..n) |i| try out.writer.print(",{d}", .{i});
    try out.writer.writeAll("]}");
    var plain = try json.parse(Items, testing.allocator, out.written(), .{});
    defer plain.deinit();
    inline for (.{ true, false }) |tag_first| {
        out.clearRetainingCapacity();
        try out.writer.writeAll(if (tag_first) "{\"type\":\"list\",\"items\":[0" else "{\"items\":[0");
        for (1..n) |i| try out.writer.print(",{d}", .{i});
        try out.writer.writeAll(if (tag_first) "]}" else "],\"type\":\"list\"}");
        var parsed = try json.parse(Tagged, testing.allocator, out.written(), .{});
        defer parsed.deinit();
        try testing.expectEqual(n, parsed.value.list.items.len);
        try testing.expectEqual(plain.retained_bytes, parsed.retained_bytes);
    }
    // A map's entries too: the members its record holds but the tag.
    out.clearRetainingCapacity();
    try out.writer.writeAll("{\"k0\":0");
    for (1..n) |i| try out.writer.print(",\"k{d}\":{d}", .{ i, i });
    try out.writer.writeAll("}");
    var alone = try json.parse(Counted, testing.allocator, out.written(), .{});
    defer alone.deinit();
    out.clearRetainingCapacity();
    try out.writer.writeAll("{\"type\":\"map\"");
    for (0..n) |i| try out.writer.print(",\"k{d}\":{d}", .{ i, i });
    try out.writer.writeAll("}");
    var parsed = try json.parse(Map, testing.allocator, out.written(), .{});
    defer parsed.deinit();
    try testing.expectEqual(n, parsed.value.map.items.len);
    try testing.expectEqual(alone.retained_bytes, parsed.retained_bytes);
}

test "a union tagged inside its object inside other values" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Batch = struct { id: u32, messages: []const Closed, last: ?Closed = null };
    const line = "{\"id\":7,\"messages\":[{\"type\":\"ping\"},{\"text\":\"t\",\"type\":\"assistant\",\"n\":2}],\"last\":{\"type\":\"result\",\"ok\":true}}";
    const batch = try json.parseLeaky(Batch, a, line, .{});
    try testing.expectEqual(@as(usize, 2), batch.messages.len);
    try testing.expectEqual(@as(u64, 2), batch.messages[1].assistant.n);
    try testing.expect(batch.last.?.result.ok);

    var out: std.Io.Writer.Allocating = .init(a);
    try json.write(&out.writer, batch, .{});
    try testing.expectEqualStrings(
        "{\"id\":7,\"messages\":[{\"type\":\"ping\"},{\"type\":\"assistant\",\"text\":\"t\",\"n\":2}],\"last\":{\"type\":\"result\",\"ok\":true}}",
        out.written(),
    );
}

test "a Writer writes the tag inside the object in both formats, and reads it back" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const records = [_]Kept{
        .{ .assistant = .{ .text = "quote \" and\nbreak", .n = 3 } },
        .ping,
        .{ .other = .{ .bytes = "{\"type\":\"new\",\"x\":[]}" } },
    };
    inline for (.{ .minified, .pretty }) |format| {
        // A destination too small for a record and one with room write the
        // same bytes.
        for ([_]usize{ 4, 4096 }) |room| {
            var direct: std.Io.Writer.Allocating = try .initCapacity(a, room);
            var log: jsonl.Writer(Kept) = .init(&direct.writer, .{ .format = format });
            for (records) |record| try log.write(record);

            var source: std.Io.Reader = .fixed(direct.written());
            var reader: jsonl.Reader(Kept) = .init(a, &source, .{ .format = format });
            defer reader.deinit();
            for (records) |record| {
                const line = (try reader.next()).?;
                try testing.expectEqual(std.meta.activeTag(record), std.meta.activeTag(line.value));
            }
            try testing.expectEqual(@as(?jsonl.Line(Kept), null), try reader.next());
            if (format == .pretty) {
                try testing.expect(std.mem.find(u8, direct.written(), "{\n  \"type\": \"assistant\",\n  \"text\": ") != null);
            } else {
                try testing.expect(std.mem.startsWith(u8, direct.written(), "{\"type\":\"assistant\",\"text\":"));
            }
        }
    }
}

/// A field that writes and reads itself, inside an arm: seconds as `"9s"`.
pub const Stamp = struct {
    seconds: u32,
    pub fn strandSerialize(self: Stamp, access: anytype) @typeInfo(@TypeOf(access.write(@as([]const u8, "")))).error_union.error_set!void {
        var buffer: [16]u8 = undefined;
        const text = std.mem.print(&buffer, "{d}s", .{self.seconds}) catch unreachable; // unreachable: a u32 and a unit fit in sixteen bytes.
        try access.write(@as([]const u8, text));
    }
    pub fn strandDeserialize(access: anytype) @typeInfo(@TypeOf(access.read([]const u8))).error_union.error_set!Stamp {
        const text = try access.read([]const u8);
        if (text.len == 0 or text[text.len - 1] != 's') return access.reject(1);
        return .{ .seconds = std.fmt.parseInt(u32, text[0 .. text.len - 1], 10) catch return access.reject(2) };
    }
};

test "an arm holding a type with its own codec is written and read by it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Timed = union(enum) {
        tick: struct { at: Stamp },
        pub const strand = .{ .tag = "type" };
    };
    var out: std.Io.Writer.Allocating = .init(a);
    try json.write(&out.writer, Timed{ .tick = .{ .at = .{ .seconds = 9 } } }, .{});
    try testing.expectEqualStrings("{\"type\":\"tick\",\"at\":\"9s\"}", out.written());
    const back = try json.parseLeaky(Timed, a, "{\"at\":\"12s\",\"type\":\"tick\"}", .{});
    try testing.expectEqual(@as(u32, 12), back.tick.at.seconds);
}

test "tagOf reads the arm from the tag member of a union tagged inside its object" {
    try testing.expectEqual(.assistant, json.tagOf(Closed, "{\"text\":\"x\",\"type\":\"assistant\"}").?);
    try testing.expectEqual(.ping, json.tagOf(Closed, "{\"type\":\"ping\"}").?);
    try testing.expectEqual(@as(?std.meta.Tag(Closed), null), json.tagOf(Closed, "{\"type\":\"nope\"}"));
    try testing.expectEqual(@as(?std.meta.Tag(Closed), null), json.tagOf(Closed, "{\"ping\":{}}"));
    try testing.expectEqual(.unknown, json.tagOf(Open, "{\"type\":\"nope\"}").?);
    try testing.expectEqual(@as(?std.meta.Tag(Open), null), json.tagOf(Open, "{\"type\":7}"));
}

test "memberOf peeks at a member wherever it is in the object" {
    const line = "{\"message\":{\"type\":\"inner\",\"content\":[{\"type\":\"text\"}]},\"session_id\":\"s-1\",\"type\":\"assistant\"}";
    try testing.expectEqualStrings("\"assistant\"", json.memberOf(line, "type").?);
    try testing.expectEqualStrings("assistant", json.memberStringOf(line, "type").?);
    try testing.expectEqualStrings("s-1", json.memberStringOf(line, "session_id").?);
    // The value is a view into the line.
    const at = std.mem.findLast(u8, line, "\"assistant\"").?;
    try testing.expect(json.memberOf(line, "type").?.ptr == line.ptr + at);
    // A structured member is not something to route on.
    try testing.expectEqual(@as(?[]const u8, null), json.memberOf(line, "message"));
    // A long string value has no bound: the line is in hand.
    const long = "{\"type\":\"" ++ @as([300]u8, @splat('x')) ++ "\"}";
    try testing.expectEqual(@as(usize, 302), json.memberOf(long, "type").?.len);
}

/// Where on the stack it was read.
const Deep = struct {
    at: usize,

    pub fn strandDeserialize(access: anytype) @TypeOf(access.*).Error!Deep {
        _ = try access.read(u8);
        return .{ .at = @frameAddress() };
    }
};

const Wide = struct { n: Deep, room: [4096]u8 = @splat(0) };

const Spelling = enum { member, tag, content, untagged };

fn options(comptime spelling: Spelling) type {
    return switch (spelling) {
        .member => struct {},
        .tag => struct { tag: []const u8 = "type" },
        .content => struct { tag: []const u8 = "type", content: []const u8 = "is" },
        .untagged => struct { untagged: bool = true },
    };
}

fn One(comptime spelling: Spelling) type {
    return union(enum) {
        p: Wide,
        pub const strand: options(spelling) = .{};
    };
}

fn ThirtyTwo(comptime spelling: Spelling) type {
    return union(enum) {
        a: Wide,
        b: Wide,
        c: Wide,
        d: Wide,
        e: Wide,
        f: Wide,
        g: Wide,
        h: Wide,
        i: Wide,
        j: Wide,
        k: Wide,
        l: Wide,
        m: Wide,
        n: Wide,
        o: Wide,
        a2: Wide,
        a3: Wide,
        a4: Wide,
        a5: Wide,
        a6: Wide,
        a7: Wide,
        a8: Wide,
        a9: Wide,
        a10: Wide,
        a11: Wide,
        a12: Wide,
        a13: Wide,
        a14: Wide,
        a15: Wide,
        a16: Wide,
        a17: Wide,
        p: Wide,
        pub const strand: options(spelling) = .{};
    };
}

/// How much stack lies between this function and where `text` is read.
fn stackOf(comptime T: type, text: []const u8) !usize {
    var parsed = try json.parse(T, testing.allocator, text, .{});
    defer parsed.deinit();
    return switch (parsed.value) {
        inline else => |*arm| @frameAddress() - arm.n.at,
    };
}

test "a union takes the stack of the arm that is read, not of every arm it has" {
    if (@import("builtin").target.cpu.arch.isWasm()) return error.SkipZigTest;
    inline for (.{
        .{ Spelling.member, "{\"p\":{\"n\":1}}" },
        .{ Spelling.tag, "{\"type\":\"p\",\"n\":1}" },
        .{ Spelling.tag, "{\"n\":1,\"type\":\"p\"}" },
        .{ Spelling.content, "{\"type\":\"p\",\"is\":{\"n\":1}}" },
        .{ Spelling.untagged, "{\"n\":1}" },
    }) |case| {
        const one = try stackOf(One(case[0]), case[1]);
        const many = try stackOf(ThirtyTwo(case[0]), case[1]);
        errdefer std.debug.print("{s}: {d} bytes for one of 32, {d} for one alone\n", .{ case[1], many, one });
        // Less for each arm than a copy of its value takes. An optimised build makes one function of what reads a lone arm,
        // and several of what reads one of many: some copies more, as many for four arms as for sixteen.
        try testing.expect(many < one + 31 * @sizeOf(Wide));
    }
}
