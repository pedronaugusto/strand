//! JSON's reading choices beyond the strict defaults: names by case folding, a
//! member given twice merged, `null` keeping a value, integers by their
//! digits, text that is not Unicode as U+FFFD, and one value read off the front
//! of its input. Together they read as Go's `encoding/json` reads into the
//! matching Go type; the answers here are Go 1.27's.
const std = @import("std");
const shakedown = @import("shakedown");
const core = @import("core.zig");
const json = @import("json.zig");
const api = @import("json/api.zig");

const testing = std.testing;

/// What Go's `encoding/json` reads as.
const GoJson = json.Reading(.{ .duplicates = .merge, .nulls = .keep });
const lenient: GoJson.ParseOptions = .{
    .ignore_unknown_fields = true,
    .names = .fold_case,
    .integers = .digits,
    .invalid_unicode = .replace,
};

const ObjectError = struct {
    code: i64 = 0,
    message: []const u8 = "",
};
const Action = struct {
    href: []const u8 = "",
    header: core.Pairs([]const u8, []const u8) = .{ .items = &.{} },
    expires_in: i64 = 0,
    id: []const u8 = "",
    pub const strand = .{ .fields = .{ .id = .{ .skip_decode = true } } };
};
const Transfer = struct {
    oid: []const u8 = "",
    size: i64 = 0,
    authenticated: bool = false,
    actions: core.Pairs([]const u8, ?Action) = .{ .items = &.{} },
    @"error": ?ObjectError = null,
};
const Batch = struct {
    objects: []const ?Transfer = &.{},
    transfer: []const u8 = "",
};

fn batch(arena: std.mem.Allocator, input: []const u8) GoJson.ParseError(Batch)!Batch {
    return GoJson.parseLeaky(Batch, arena, input, lenient);
}

fn first(arena: std.mem.Allocator, input: []const u8) !Transfer {
    const b = try batch(arena, input);
    try testing.expectEqual(@as(usize, 1), b.objects.len);
    return b.objects[0].?;
}

test "json's default reading is strict and compiles no lenient path" {
    const strict: core.Reading = .{ .merge = .never, .keep_nulls = false };
    try testing.expectEqual(strict, comptime api.Of(.json, .{}).reading);
    try testing.expectEqual(strict, comptime api.Of(.jsonc, .{}).reading);
    try testing.expectEqual(strict, comptime api.Of(.json5, .{}).reading);
}

test "a parse's options never leave the reading they were compiled for" {
    inline for (.{ .json, .jsonc, .json5 }) |grammar| inline for (.{ .refuse, .keep }) |nulls| {
        const Asked = api.Of(grammar, .{ .nulls = nulls });
        inline for (comptime std.enums.values(json.Duplicates)) |duplicates| {
            try testing.expect(comptime Asked.reading.covers(Asked.acceptance(.{ .duplicates = duplicates })));
        }
        // Where the shape says what a member given twice does, no option does.
        inline for (.{ .by_type, .merge }) |duplicates| {
            const Said = api.Of(grammar, .{ .duplicates = duplicates, .nulls = nulls });
            try testing.expect(comptime Said.reading.covers(Said.acceptance(.{})));
            try testing.expect(!@hasField(Said.Options, "duplicates"));
        }
    };
}

test "JSONC and JSON5 read in another shape, as JSON does" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const P = struct { p: struct { x: u8 = 0, y: u8 = 7 } = .{} };
    const shape: json.Shape = .{ .duplicates = .merge, .nulls = .keep };
    inline for (.{ json, json.jsonc, json.json5 }) |dialect| {
        const read = try dialect.Reading(shape).parseLeaky(P, a, "{\"p\":{\"x\":1},\"p\":{\"y\":null}}", .{});
        try testing.expectEqual(@as(u8, 1), read.p.x);
        try testing.expectEqual(@as(u8, 7), read.p.y);
        // The options every shape has are honoured under it.
        try testing.expectError(error.UnknownField, dialect.Reading(shape).parseLeaky(P, a, "{\"q\":1}", .{}));
        _ = try dialect.Reading(shape).parseLeaky(P, a, "{\"q\":1}", .{ .ignore_unknown_fields = true });
        try testing.expect(dialect.Reading(.{}).ParseOptions == json.ParseOptions);
    }
}

test "a member finds its field by exact name, then by case folding" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    try testing.expectEqualStrings("b", (try first(a, "{\"objects\":[{\"OID\":\"a\",\"oid\":\"b\",\"Size\":3}]}")).oid);
    try testing.expectEqual(@as(i64, 3), (try first(a, "{\"objects\":[{\"OID\":\"a\",\"oid\":\"b\",\"Size\":3}]}")).size);
    try testing.expectEqualStrings("z", (try first(a, "{\"objects\":[{\"Oid\":\"x\",\"oid\":\"y\",\"OID\":\"z\"}]}")).oid);
    // `ſ` folds with `s` and the Kelvin sign with `k`; `İ` folds with no
    // ASCII letter; `_` counts.
    const t = try first(a, "{\"Objects\":[{\"\u{17f}ize\":1,\"o\u{130}d\":\"z\",\"o_id\":\"q\"}]}");
    try testing.expectEqual(@as(i64, 1), t.size);
    try testing.expectEqualStrings("", t.oid);
    const K = struct { kind: u8 = 0 };
    try testing.expectEqual(@as(u8, 4), (try json.parseLeaky(K, a, "{\"\u{212a}IND\":4}", .{ .names = .fold_case })).kind);
    // A map's keys are its own: no folding.
    const d = try first(a, "{\"objects\":[{\"actions\":{\"Download\":{\"href\":\"x\"}}}]}");
    try testing.expectEqualStrings("Download", d.actions.items[0].key);
    // A field never read is not read under any name.
    const s = try first(a, "{\"objects\":[{\"actions\":{\"download\":{\"href\":\"x\",\"ID\":\"i\"}}}]}");
    try testing.expectEqualStrings("", s.actions.items[0].value.?.id);
    // By default a name is exact.
    try testing.expectError(error.UnknownField, json.parseLeaky(K, a, "{\"KIND\":4}", .{}));
    try testing.expectEqual(@as(u8, 0), (try json.parseLeaky(K, a, "{\"KIND\":4}", .{ .ignore_unknown_fields = true })).kind);
    // A letter outside ASCII folds as Unicode's simple folding has it, as
    // Go's `encoding/json` matches it: `É` with `é`, the three sigmas with
    // one another; `ß` folds to no `ss` (that is full folding).
    const E = struct {
        name: u8 = 0,
        sigma: u8 = 0,
        strasse: u8 = 0,
        pub const strand = .{ .fields = .{
            .name = .{ .name = "\u{e9}t\u{e9}" },
            .sigma = .{ .name = "\u{3c3}" },
            .strasse = .{ .name = "stra\u{df}e" },
        } };
    };
    try testing.expectEqual(@as(u8, 1), (try json.parseLeaky(E, a, "{\"\u{e9}T\u{e9}\":1}", .{ .names = .fold_case })).name);
    try testing.expectEqual(@as(u8, 2), (try json.parseLeaky(E, a, "{\"\u{c9}T\u{c9}\":2}", .{ .names = .fold_case })).name);
    try testing.expectEqual(@as(u8, 3), (try json.parseLeaky(E, a, "{\"\u{3a3}\":3}", .{ .names = .fold_case })).sigma);
    try testing.expectEqual(@as(u8, 4), (try json.parseLeaky(E, a, "{\"\u{3c2}\":4}", .{ .names = .fold_case })).sigma);
    try testing.expectEqual(@as(u8, 5), (try json.parseLeaky(E, a, "{\"STRA\u{df}E\":5}", .{ .names = .fold_case })).strasse);
    try testing.expectError(error.UnknownField, json.parseLeaky(E, a, "{\"STRASSE\":6}", .{ .names = .fold_case }));
}

test "null keeps a value as it is and empties an optional, a sequence and a map" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const t = try first(a, "{\"objects\":[{\"oid\":\"a\",\"oid\":null,\"size\":null,\"authenticated\":null}]}");
    try testing.expectEqualStrings("a", t.oid);
    try testing.expectEqual(@as(i64, 0), t.size);
    const n = try first(a, "{\"objects\":[{\"actions\":{\"download\":null}}]}");
    try testing.expect(n.actions.items[0].value == null);
    try testing.expect((try batch(a, "{\"objects\":[null]}")).objects[0] == null);
    try testing.expectEqual(@as(usize, 0), (try batch(a, "{\"objects\":[{}],\"objects\":null}")).objects.len);
    // A map's value read fresh is its type's zero.
    const h = try first(a, "{\"objects\":[{\"actions\":{\"download\":{\"header\":{\"B\":\"1\",\"B\":null}}}}]}");
    try testing.expectEqualStrings("", h.actions.items[0].value.?.header.items[0].value);
    // A record's field keeps its default; an element read fresh is its zero.
    const D = struct { port: u16 = 22, list: []const u32 = &.{7}, codes: []const u32 = &.{} };
    const kept = try json.Reading(.{ .nulls = .keep }).parseLeaky(D, a, "{\"port\":null,\"list\":null,\"codes\":[null,1]}", .{});
    try testing.expectEqual(@as(u16, 22), kept.port);
    try testing.expectEqual(@as(usize, 0), kept.list.len);
    try testing.expectEqualSlices(u32, &.{ 0, 1 }, kept.codes);
    // At the root, a type's zero; a type with none still refuses null.
    try testing.expectEqualStrings("", (try GoJson.parseLeaky(Batch, a, "null", lenient)).transfer);
    const Mode = enum { on, off };
    try testing.expectError(error.UnexpectedType, json.Reading(.{ .nulls = .keep }).parseLeaky([]const Mode, a, "[null]", .{}));
    // By default null is no value of a type without one.
    try testing.expectError(error.UnexpectedType, json.parseLeaky(D, a, "{\"port\":null}", .{}));
}

test "a sequence or a map that null empties is held to its field's policy" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const Order = struct {
        items: []const u32 = &.{1},
        fn some(items: []const u32) bool {
            return items.len != 0;
        }
        pub const strand = .{ .fields = .{ .items = .{ .validate = some } } };
    };
    var diagnostics: core.Diagnostics = .{};
    for ([_][]const u8{ "{\"items\":[]}", "{\"items\":null}" }) |input| {
        diagnostics = .{};
        try testing.expectError(error.CustomRejected, json.Reading(.{ .nulls = .keep }).parseLeaky(Order, a, input, .{ .diagnostics = &diagnostics }));
        try testing.expectEqualStrings("items", diagnostics.path.frames()[0].name.view());
    }
}

test "a type that holds null itself reads it; one with its own reading keeps its value" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const T = struct {
        raw: json.Raw = .null,
        value: json.Value = .{ .boolean = true },
        stamp: Stamp = .{},
    };
    const t = try json.Reading(.{ .nulls = .keep }).parseLeaky(T, a, "{\"raw\":null,\"value\":null,\"stamp\":null}", .{});
    try testing.expectEqualStrings("null", t.raw.bytes);
    try testing.expect(t.value == .null_value);
    try testing.expectEqualStrings("zero", t.stamp.text);
    const merged = try GoJson.parseLeaky(T, a, "{\"stamp\":\"then\",\"stamp\":null}", lenient);
    try testing.expectEqualStrings("then", merged.stamp.text);
    // A type of its own is read afresh when its member comes again.
    const again = try GoJson.parseLeaky(T, a, "{\"stamp\":\"then\",\"STAMP\":\"now\"}", lenient);
    try testing.expectEqualStrings("now", again.stamp.text);
}

/// A type with a reading of its own: a non-empty string.
pub const Stamp = struct {
    text: []const u8 = "zero",
    pub fn strandDeserialize(access: anytype) (@TypeOf(access.*).Error || error{EmptyStamp})!Stamp {
        const text = try access.read([]const u8);
        if (text.len == 0) return error.EmptyStamp;
        return .{ .text = text };
    }
};

test "a member given twice is read into what the first left" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const e = try first(a, "{\"objects\":[{\"error\":{\"code\":1},\"error\":{\"message\":\"m\"}}]}");
    try testing.expectEqual(@as(i64, 1), e.@"error".?.code);
    try testing.expectEqualStrings("m", e.@"error".?.message);
    const m = try first(a, "{\"objects\":[{\"actions\":{\"download\":{\"href\":\"x\"}},\"actions\":{\"upload\":{\"href\":\"y\"}}}]}");
    try testing.expectEqual(@as(usize, 2), m.actions.items.len);
    // A map's key given again takes its later value, read afresh.
    const z = try first(a, "{\"objects\":[{\"actions\":{\"download\":{\"href\":\"x\",\"expires_in\":5},\"download\":{\"href\":\"y\"}}}]}");
    try testing.expectEqual(@as(usize, 1), z.actions.items.len);
    try testing.expectEqual(@as(i64, 0), z.actions.items[0].value.?.expires_in);
    // A sequence's elements are read into by position.
    const s = try batch(a, "{\"objects\":[{\"oid\":\"1\",\"size\":2},{\"oid\":\"3\"}],\"objects\":[{\"oid\":\"2\"}]}");
    try testing.expectEqual(@as(usize, 1), s.objects.len);
    try testing.expectEqualStrings("2", s.objects[0].?.oid);
    try testing.expectEqual(@as(i64, 2), s.objects[0].?.size);
    // An array's too.
    const A = struct { pair: [2]struct { x: u8 = 0, y: u8 = 0 } = .{ .{}, .{} } };
    const p = try json.Reading(.{ .duplicates = .merge }).parseLeaky(A, a, "{\"pair\":[{\"x\":1},{\"y\":2}],\"pair\":[{\"y\":3},{}]}", .{});
    try testing.expectEqual(@as(u8, 1), p.pair[0].x);
    try testing.expectEqual(@as(u8, 3), p.pair[0].y);
    try testing.expectEqual(@as(u8, 2), p.pair[1].y);
}

test "a member given twice: refused by default, or the first, the last, or as its type declares" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const P = struct { p: struct { x: u8 = 0, y: u8 = 0 } = .{} };
    const input = "{\"p\":{\"x\":1},\"p\":{\"y\":2}}";
    try testing.expectError(error.DuplicateField, json.parseLeaky(P, a, input, .{}));
    try testing.expectEqual(@as(u8, 1), (try json.parseLeaky(P, a, input, .{ .duplicates = .first })).p.x);
    const last = try json.parseLeaky(P, a, input, .{ .duplicates = .last });
    try testing.expectEqual(@as(u8, 0), last.p.x);
    try testing.expectEqual(@as(u8, 2), last.p.y);
    const Merging = struct {
        p: struct { x: u8 = 0, y: u8 = 0 } = .{},
        pub const strand = .{ .duplicates = .merge };
    };
    const declared = try json.Reading(.{ .duplicates = .by_type }).parseLeaky(Merging, a, input, .{});
    try testing.expectEqual(@as(u8, 1), declared.p.x);
    try testing.expectEqual(@as(u8, 2), declared.p.y);
    // A map's keys: refused, or the first or the last.
    const M = core.Pairs([]const u8, u8);
    try testing.expectError(error.DuplicateField, json.parseLeaky(M, a, "{\"k\":1,\"k\":2}", .{}));
    try testing.expectEqual(@as(u8, 1), (try json.parseLeaky(M, a, "{\"k\":1,\"k\":2}", .{ .duplicates = .first })).items[0].value);
    try testing.expectEqual(@as(u8, 2), (try json.parseLeaky(M, a, "{\"k\":1,\"k\":2}", .{ .duplicates = .last })).items[0].value);
    try testing.expectEqual(@as(usize, 2), (try json.Reading(.{ .duplicates = .by_type }).parseLeaky(M, a, "{\"k\":1,\"k\":2}", .{})).items.len);
}

test "an integer is a whole number, or under .digits one written as an integer" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    try testing.expectEqual(@as(i64, 0), (try first(a, "{\"objects\":[{\"size\":-0}]}")).size);
    for ([_][]const u8{ "1.0", "1e2", "\"3\"", "true" }) |bad| {
        const input = try a.print("{{\"objects\":[{{\"size\":{s}}}]}}", .{bad});
        try testing.expectError(error.UnexpectedType, batch(a, input));
    }
    try testing.expectError(error.NumberOutOfRange, batch(a, "{\"objects\":[{\"size\":9223372036854775808}]}"));
    try testing.expectError(error.UnexpectedType, batch(a, "{\"objects\":[{\"authenticated\":1}]}"));
    try testing.expectError(error.UnexpectedType, batch(a, "{\"transfer\":5}"));
    const N = struct { n: u8 = 0 };
    try testing.expectError(error.UnexpectedType, GoJson.parseLeaky(N, a, "{\"n\":-0}", lenient));
    try testing.expectError(error.UnexpectedType, GoJson.parseLeaky(struct { n: u128 = 0 }, a, "{\"n\":-0}", lenient));
    try testing.expectError(error.UnexpectedType, GoJson.parseLeaky(struct { n: i128 = 0 }, a, "{\"n\":1e2}", lenient));
    try testing.expectEqual(@as(f64, 1.5), (try GoJson.parseLeaky(struct { f: f64 = 0 }, a, "{\"f\":1.5}", lenient)).f);
    try testing.expectError(error.NumberOutOfRange, GoJson.parseLeaky(struct { f: f64 = 0 }, a, "{\"f\":1e400}", lenient));
    // By default a whole number in any spelling is an integer.
    try testing.expectEqual(@as(u8, 100), (try json.parseLeaky(N, a, "{\"n\":1e2}", .{})).n);
    try testing.expectEqual(@as(u8, 0), (try json.parseLeaky(N, a, "{\"n\":-0}", .{})).n);
}

test "text that is not Unicode is refused, or read with U+FFFD" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    try testing.expectEqualStrings("\u{ff}\u{fffd}x", (try first(a, "{\"objects\":[{\"oid\":\"\\u00ff\\ud800x\"}]}")).oid);
    try testing.expectEqualStrings("bad\u{fffd}", (try first(a, "{\"objects\":[{\"oid\":\"bad\xff\"}]}")).oid);
    const M = struct { m: []const u8 = "" };
    try testing.expectEqualStrings("\u{10000}\u{fffd}\u{fffd}A\x00", (try GoJson.parseLeaky(M, a, "{\"m\":\"\\ud800\\udc00\\udc00\\ud800A\\u0000\"}", lenient)).m);
    try testing.expectEqualStrings("\u{fffd}\u{fffd}\u{fffd}", (try GoJson.parseLeaky(M, a, "{\"m\":\"\xed\xa0\x80\"}", lenient)).m);
    // Keys too: a map's, and a member's, which then names no field.
    const keys = try GoJson.parseLeaky(core.Pairs([]const u8, u8), a, "{\"k\xff\":1,\"\\udc00\":2}", lenient);
    try testing.expectEqualStrings("k\u{fffd}", keys.items[0].key);
    try testing.expectEqualStrings("\u{fffd}", keys.items[1].key);
    try testing.expectEqualStrings("", (try GoJson.parseLeaky(M, a, "{\"m\xff\":\"x\",\"skipped\":\"\xff\\udc00\",\"n\":{\"\xff\":[\"\xff\"]}}", lenient)).m);
    // Outside a string a stray byte is still not JSON.
    try testing.expectError(error.SyntaxError, batch(a, "{\"objects\":[]}\xff"));
    // By default each is refused.
    try testing.expectError(error.SyntaxError, json.parseLeaky(M, a, "{\"m\":\"bad\xff\"}", .{}));
    try testing.expectError(error.SyntaxError, json.parseLeaky(M, a, "{\"m\":\"\\ud800\"}", .{}));
}

test "one value read off the front, the rest left" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const input = "{\"objects\":[]} trailing garbage";
    try testing.expectError(error.SyntaxError, batch(a, input));
    const read = try GoJson.parsePrefixLeaky(Batch, a, input, lenient);
    try testing.expectEqual(@as(usize, 0), read.value.objects.len);
    try testing.expectEqualStrings(" trailing garbage", input[read.end..]);
}

test "fuzz: any bytes are read or refused under every reading choice" {
    const examples = [_][]const u8{
        "{\"objects\":[{\"OID\":\"a\",\"size\":-0,\"actions\":{\"download\":{\"href\":\"x\",\"header\":{\"A\":null}}}}]}",
        "{\"objects\":[null],\"objects\":[{\"error\":{\"code\":1}}]} tail",
        "{\"transfer\":\"\\ud800\\udc00\\udc00\xff\xed\xa0\x80\",\"\u{17f}\":[1,null]}",
    };
    const property = struct {
        fn holds(input: []const u8) !void {
            var state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer state.deinit();
            const a = state.allocator();
            if (batch(a, input)) |_| {} else |_| {}
            if (GoJson.parsePrefixLeaky(Batch, a, input, lenient)) |_| {} else |_| {}
            if (GoJson.parseLeaky(json.Value, a, input, lenient)) |_| {} else |_| {}
            // What the reading took is text: it reads again as it was read.
            if (GoJson.parseLeaky(Batch, a, input, lenient)) |b| {
                var out: std.Io.Writer.Allocating = .init(a);
                try json.write(&out.writer, b, .{});
                const again = try json.parseLeaky(Batch, a, out.written(), .{});
                var twice: std.Io.Writer.Allocating = .init(a);
                try json.write(&twice.writer, again, .{});
                try testing.expectEqualStrings(out.written(), twice.written());
            } else |_| {}
        }
        fn body(_: void, case: *shakedown.Case) !void {
            var buffer: [160]u8 = undefined;
            try holds(shakedown.gen.mutated(case.source, &buffer, &examples));
        }
    };
    for (examples) |example| try property.holds(example);
    try shakedown.check(testing.allocator, {}, property.body, .{});
}

/// An object of `n` members, and `again` after them.
fn wide(a: std.mem.Allocator, n: usize, again: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    try out.writer.writeAll("{");
    for (0..n) |i| try out.writer.print("{s}\"k{d:0>7}\":1", .{ if (i == 0) "" else ",", i });
    try out.writer.print("{s}}}", .{again});
    return out.written();
}

test "an object as wide as the item limit takes is read, in work that grows as it does" {
    const Known = struct { a: u8 = 0 };
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const narrow = try wide(a, 1000, "");
    const text = try wide(a, 10_000, "");
    inline for (.{
        .{ json, json.ParseOptions{} },
        .{ json, json.ParseOptions{ .duplicates = .first } },
        .{ json, json.ParseOptions{ .duplicates = .last } },
        .{ json.Reading(.{ .duplicates = .merge }), json.Reading(.{ .duplicates = .merge }).ParseOptions{} },
    }) |case| {
        const reading = case[0];
        const options = case[1];
        var few = try reading.parse(json.Value, testing.allocator, narrow, options);
        defer few.deinit();
        var many = try reading.parse(json.Value, testing.allocator, text, options);
        defer many.deinit();
        try testing.expectEqual(10_000, many.value.object.len);
        try testing.expectEqualStrings("k0009999", many.value.object[9999].key);
        // Ten times the members: about ten times the work, where it was a hundred.
        try testing.expect(many.work_used < 15 * few.work_used);
    }
    // Members of a record that no field names, read past.
    var few = try json.parse(Known, testing.allocator, narrow, .{ .ignore_unknown_fields = true });
    defer few.deinit();
    var many = try json.parse(Known, testing.allocator, text, .{ .ignore_unknown_fields = true });
    defer many.deinit();
    try testing.expect(many.work_used < 15 * few.work_used);
    // An object passed over whole, and one checked as it is written.
    const inside = try std.mem.concat(a, u8, &.{ "{\"x\":", text, "}" });
    inline for (.{ .stream, .tape }) |backend| {
        _ = try api.Of(.json, .{}).parseLeakyWith(Known, backend, a, inside, .{ .ignore_unknown_fields = true });
        _ = try api.Of(.json, .{}).parseLeakyWith(json.Value, backend, a, text, .{});
        _ = try api.Of(.json, .{}).parseLeakyWith(struct { x: json.Raw }, backend, a, inside, .{});
    }
}

test "a member given twice is refused among any number, however it is spelled" {
    const Known = struct { a: u8 = 0 };
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const passed: json.ParseOptions = .{ .ignore_unknown_fields = true };
    const replacing: json.ParseOptions = .{ .ignore_unknown_fields = true, .invalid_unicode = .replace };
    // Each side of where names are found by their hashes, and of what is held inline.
    for ([_]usize{ 1, 8, 9, 15, 16, 17, 18, 128, 129, 300 }) |n| {
        const last = try a.print("k{d:0>7}", .{n - 1});
        for ([_][]const u8{
            ",\"k0000000\":2",
            ",\"\\u006b0000000\":2",
            try a.print(",\"{s}\":2", .{last}),
            try a.print(",\"\\u006b{s}\":2", .{last[1..]}),
            // Two that come after them all.
            ",\"\\u0061\":1,\"a\":2",
        }) |again| {
            const text = try wide(a, n, again);
            const inside = try std.mem.concat(a, u8, &.{ "{\"x\":", text, "}" });
            inline for (.{ .stream, .tape }) |backend| {
                try testing.expectError(error.DuplicateField, api.Of(.json, .{}).parseLeakyWith(json.Value, backend, a, text, .{}));
                try testing.expectError(error.DuplicateField, api.Of(.json, .{}).parseLeakyWith(Known, backend, a, inside, passed));
                try testing.expectError(error.DuplicateField, api.Of(.json, .{}).parseLeakyWith(Known, backend, a, inside, replacing));
                try testing.expectError(error.DuplicateField, api.Of(.json5, .{}).parseLeakyWith(Known, backend, a, inside, passed));
            }
        }
        const replaced = try std.mem.concat(a, u8, &.{ "{\"x\":", try wide(a, n, ",\"\xff\":1,\"\\ufffd\":2"), "}" });
        inline for (.{ .stream, .tape }) |backend| {
            try testing.expectError(error.DuplicateField, api.Of(.json, .{}).parseLeakyWith(Known, backend, a, replaced, replacing));
            _ = try api.Of(.json, .{}).parseLeakyWith(Known, backend, a, try wide(a, n, ",\"\\u006c\":2"), passed);
        }
        // The last given, and the first kept, among as many.
        const again = try wide(a, n, ",\"k0000000\":2");
        const kept = try json.parseLeaky(json.Value, a, again, .{ .duplicates = .last });
        try testing.expectEqual(n, kept.object.len);
        try testing.expectEqualStrings("2", kept.object[0].value.number);
        try testing.expectEqualStrings("1", (try json.parseLeaky(json.Value, a, again, .{ .duplicates = .first })).object[0].value.number);
    }
}

test "a wide object inside a wide object leaves the outer one's names told apart" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const inner = try wide(a, 200, "");
    // The outer goes past 128 names before the inner opens, and on after it closes.
    const more = ",\"l1\":1,\"l2\":2";
    const good = try wide(a, 200, try std.mem.concat(a, u8, &.{ ",\"x\":", inner, more }));
    inline for (.{ .stream, .tape }) |backend| {
        const read = try api.Of(.json, .{}).parseLeakyWith(json.Value, backend, a, good, .{});
        try testing.expectEqual(203, read.object.len);
        try testing.expectEqual(200, read.object[200].value.object.len);
        for ([_][]const u8{ ",\"k0000000\":2", ",\"k0000150\":2", ",\"\\u006b0000003\":2", ",\"x\":2", ",\"l1\":2" }) |again| {
            const text = try wide(a, 200, try std.mem.concat(a, u8, &.{ ",\"x\":", inner, more, again }));
            try testing.expectError(error.DuplicateField, api.Of(.json, .{}).parseLeakyWith(json.Value, backend, a, text, .{}));
            const inside = try std.mem.concat(a, u8, &.{ "{\"y\":", text, "}" });
            try testing.expectError(error.DuplicateField, api.Of(.json, .{}).parseLeakyWith(struct { a: u8 = 0 }, backend, a, inside, .{ .ignore_unknown_fields = true }));
        }
    }
}
