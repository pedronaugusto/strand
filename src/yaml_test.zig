//! YAML: streams read as types and as values, plain scalars resolved by the
//! type that reads them and otherwise by the core schema (and no YAML 1.1
//! forms), anchors and aliases and their expansion held to the limits, tags
//! outside the core schema kept by a value and a union's arm and refused by
//! any other type, keys given twice refused, documents of a
//! stream, a union tagged inside its mapping (read twice, through an alias
//! too), documents written as they are spelled and read back, failures placed
//! in the text, limits at their edges, allocation failures, and properties
//! over generated values and over any bytes. yaml-test-suite runs in
//! `testing/yaml_suite.zig`.
const std = @import("std");
const fixtures = @import("testing/fixtures.zig");
const yaml = @import("yaml.zig");
const json = @import("json.zig");
const core = @import("core.zig");
const schema = @import("yaml/schema.zig");
const Encoder = @import("yaml/Encoder.zig");
const work = @import("core/work.zig");
const shakedown = @import("shakedown");
const gen = shakedown.gen;

const gpa = std.testing.allocator;
const Value = yaml.Value;

const Server = struct {
    host: []const u8,
    port: u16,
    tags: []const []const u8 = &.{},
    ratio: f64 = 1,
    note: ?[]const u8 = null,
};
const Config = struct {
    title: []const u8,
    server: Server,
    replicas: []const Server = &.{},
    mode: enum { fast, careful } = .fast,
};

fn written(value: anytype) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try yaml.write(&out.writer, value, .{});
    return out.toOwnedSlice();
}

test "a document read as a type: block and flow collections, every scalar style, comments" {
    const input =
        \\# a configuration
        \\title: example   # a comment
        \\mode: careful
        \\server: &main
        \\  host: localhost
        \\  port: 8080
        \\  tags: [a, 'b', "c\td"]
        \\  note: |
        \\    two
        \\    lines
        \\replicas:
        \\- host: >-
        \\    folded
        \\    text
        \\  port: 0x10
        \\  ratio: .5
        \\- *main
    ;
    var parsed = try yaml.parse(Config, gpa, input, .{});
    defer parsed.deinit();
    const config = parsed.value;
    try std.testing.expectEqualStrings("example", config.title);
    try std.testing.expectEqual(.careful, config.mode);
    try std.testing.expectEqual(@as(u16, 8080), config.server.port);
    try std.testing.expectEqualStrings("c\td", config.server.tags[2]);
    try std.testing.expectEqualStrings("two\nlines\n", config.server.note.?);
    try std.testing.expectEqualStrings("folded text", config.replicas[0].host);
    try std.testing.expectEqual(@as(u16, 16), config.replicas[0].port);
    try std.testing.expectEqual(@as(f64, 0.5), config.replicas[0].ratio);
    // The alias is its anchor's node again.
    try std.testing.expectEqualStrings("localhost", config.replicas[1].host);
    try std.testing.expectEqualStrings("two\nlines\n", config.replicas[1].note.?);
    // Nothing is kept from the input in an owned parse.
    const copy = try gpa.dupe(u8, input);
    var owned = try yaml.parseOwned(Config, gpa, copy, .{});
    defer owned.deinit();
    @memset(copy, 'x');
    gpa.free(copy);
    try std.testing.expectEqualStrings("localhost", owned.value.replicas[1].host);
}

test "a plain scalar is what the type asks for, else what the core schema says, and never YAML 1.1's" {
    const Typed = struct { version: []const u8, float: f64, flag: bool, nothing: ?u8, text: ?[]const u8, word: []const u8 };
    var typed = try yaml.parse(Typed, gpa, "version: 1.10\nfloat: 1.10\nflag: TRUE\nnothing: ~\ntext: null\nword: true", .{});
    defer typed.deinit();
    try std.testing.expectEqualStrings("1.10", typed.value.version);
    try std.testing.expectEqual(@as(f64, 1.1), typed.value.float);
    try std.testing.expect(typed.value.flag);
    try std.testing.expectEqual(@as(?u8, null), typed.value.nothing);
    try std.testing.expectEqual(@as(?[]const u8, null), typed.value.text);
    try std.testing.expectEqualStrings("true", typed.value.word);
    // A quoted scalar is a string, and a string is no number nor boolean.
    try std.testing.expectError(error.UnexpectedType, yaml.parse(struct { n: u8 }, gpa, "n: \"1\"", .{}));
    // No YAML 1.1 forms: these are strings, never booleans or numbers.
    for ([_][]const u8{ "yes", "No", "on", "OFF", "y", "0b101", "1_000", "1:30", "0777x" }) |spelling| {
        var buffer: [32]u8 = undefined;
        const input = try std.mem.print(&buffer, "v: {s}", .{spelling});
        try std.testing.expectError(error.UnexpectedType, yaml.parse(struct { v: u8 }, gpa, input, .{}));
        var value = try yaml.parse(Value, gpa, input, .{});
        defer value.deinit();
        try std.testing.expectEqualStrings(spelling, value.value.field("v").?.string);
    }
    // The core schema, for a type that asks for nothing in particular.
    var value = try yaml.parse(Value, gpa, "[~, null, '', True, 0o17, -0x1, .5, -.INF, .NaN, 1e3, 12, \"12\", !!str 12, !!float 12, ]", .{});
    defer value.deinit();
    const items = value.value.sequence;
    try std.testing.expectEqual(.null, std.meta.activeTag(items[0]));
    try std.testing.expectEqual(.null, std.meta.activeTag(items[1]));
    try std.testing.expectEqualStrings("", items[2].string);
    try std.testing.expect(items[3].boolean);
    try std.testing.expectEqual(@as(i128, 15), items[4].integer);
    try std.testing.expectEqualStrings("-0x1", items[5].string);
    try std.testing.expectEqual(@as(f64, 0.5), items[6].float);
    try std.testing.expect(std.math.isNegativeInf(items[7].float));
    try std.testing.expect(std.math.isNan(items[8].float));
    try std.testing.expectEqual(@as(f64, 1000), items[9].float);
    try std.testing.expectEqual(@as(i128, 12), items[10].integer);
    try std.testing.expectEqualStrings("12", items[11].string);
    try std.testing.expectEqualStrings("12", items[12].string);
    try std.testing.expectEqual(@as(f64, 12), items[13].float);
    // A tagged scalar is what its tag says, and one its tag does not fit is refused.
    try std.testing.expectError(error.SyntaxError, yaml.parse(Value, gpa, "!!int 1.5", .{}));
    try std.testing.expectError(error.SyntaxError, yaml.parse(Value, gpa, "!!bool yes", .{}));
    try std.testing.expectError(error.UnexpectedType, yaml.parse(Value, gpa, "!!map [a]", .{}));
}

test "a number past 128 bits or a binary64 is a value as it is spelled, written so and told apart as a key" {
    const text = "commit: 1234567e890\nid: 1234567890123456789012345678901234567890\nlow: -1e999\nhex: 0x123456789abcdef0123456789abcdef01\n1e999: a\n2e999: b\n";
    var parsed = try yaml.parse(Value, gpa, text, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("1234567e890", parsed.value.field("commit").?.number);
    try std.testing.expectEqualStrings("1234567890123456789012345678901234567890", parsed.value.field("id").?.number);
    try std.testing.expectEqualStrings("b", parsed.value.get(.{ .number = "2e999" }).?.string);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try yaml.write(&out.writer, parsed.value, .{});
    try std.testing.expectEqualStrings(text, out.written());

    // One either type holds is that type's.
    var edges = try yaml.parse(Value, gpa, "[170141183460469231731687303715884105727, -170141183460469231731687303715884105728, 170141183460469231731687303715884105728, 1.7976931348623157e308, 1e309, 1e-999]", .{});
    defer edges.deinit();
    const items = edges.value.sequence;
    try std.testing.expectEqual(std.math.maxInt(i128), items[0].integer);
    try std.testing.expectEqual(std.math.minInt(i128), items[1].integer);
    try std.testing.expectEqualStrings("170141183460469231731687303715884105728", items[2].number);
    try std.testing.expectEqual(std.math.floatMax(f64), items[3].float);
    try std.testing.expectEqualStrings("1e309", items[4].number);
    try std.testing.expectEqual(@as(f64, 0), items[5].float);

    // Only a number is written as it stands, a key once, and a type that asks for one is still refused.
    var buffer: [128]u8 = undefined;
    var fixed: std.Io.Writer = .fixed(&buffer);
    for ([_][]const u8{ "x", "", "1: 2", "1 # c", "1\n2" }) |bad| try std.testing.expectError(error.InvalidRaw, yaml.write(&fixed, Value{ .number = bad }, .{}));
    const twice: Value = .{ .mapping = &.{ .{ .key = .{ .number = "0x1" }, .value = .null }, .{ .key = .{ .integer = 1 }, .value = .null } } };
    try std.testing.expectError(error.DuplicateField, yaml.write(&fixed, twice, .{}));
    try std.testing.expectError(error.NumberOutOfRange, yaml.parse(f64, gpa, "1e999", .{}));
}

fn expectTagged(tag: []const u8, input: []const u8, back: []const u8) !void {
    var parsed = try yaml.parse(Value, gpa, input, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(tag, parsed.value.tagged.tag);
    const out = try written(parsed.value);
    defer gpa.free(out);
    try std.testing.expectEqualStrings(back, out);
    var again = try yaml.parse(Value, gpa, out, .{});
    defer again.deinit();
    try std.testing.expect(again.value.eql(parsed.value));
}

test "a tag the core schema lacks is kept with its value, and written as it was" {
    try expectTagged("!foo", "!foo bar", "!foo bar\n");
    try expectTagged("tag:yaml.org,2002:binary", "!!binary aGk=", "!!binary aGk=\n");
    try expectTagged("tag:yaml.org,2002:set", "--- !!set\n? a", "!!set\na: null\n");
    try expectTagged("tag:example.com,2000:x", "%TAG !e! tag:example.com,2000:\n--- !e!x 1", "!<tag:example.com,2000:x> 1\n");
    try expectTagged("tag:yaml.org,2002:python/object", "!<tag:yaml.org,2002:python/object> {}", "!!python/object {}\n");
    try expectTagged("!a,b!%é", "!a%2Cb%21%25%C3%A9 |\n  x\n  y\n", "!a%2Cb%21%25%C3%A9 |\n  x\n  y\n");
    // A tag alone is on nothing.
    try expectTagged("!foo", "!foo", "!foo null\n");
    // On each kind of member, a key among them, in block style and in flow.
    const text =
        \\a: !Ref b
        \\!k c: !Sub
        \\  - !x 1
        \\  - !y
        \\    n: 2
        \\  - !z
        \\    - 3
        \\  - !w []
        \\? !q {r: !s "4"}
        \\: !t |-
        \\  l
        \\  m
        \\
    ;
    var parsed = try yaml.parse(Value, gpa, text, .{});
    defer parsed.deinit();
    const out = try written(parsed.value);
    defer gpa.free(out);
    try std.testing.expectEqualStrings(text, out);
    var flow: std.Io.Writer.Allocating = .init(gpa);
    defer flow.deinit();
    try yaml.write(&flow.writer, parsed.value, .{ .flow = true });
    try std.testing.expectEqualStrings(
        \\{a: !Ref b, !k c: !Sub [!x 1, !y {n: 2}, !z [3], !w []], !q {r: !s "4"}: !t "l\nm"}
    , flow.written());
    // `field`, `get` and `pointer` look through a tag; `eql` does not.
    try std.testing.expectEqualStrings("b", parsed.value.field("a").?.untagged().string);
    const key: Value = .{ .tagged = .{ .tag = "!k", .value = &.{ .string = "c" } } };
    try std.testing.expectEqual(4, parsed.value.get(key).?.untagged().sequence.len);
    try std.testing.expectEqual(null, parsed.value.field("c"));
    var small = try yaml.parse(Value, gpa, "a: !x {b: !y [1, !z 2]}", .{});
    defer small.deinit();
    try std.testing.expectEqualStrings("!z", (try small.value.pointer("/a/b/1")).?.tagged.tag);
}

test "a tag is a key's own, and one that names no value or a second one is refused" {
    // The same key under two tags is two keys; under one it is given twice.
    var keys = try yaml.parse(Value, gpa, "!a x: 1\nx: 2\n!b x: 3\n!a 1: 4\n!a \"1\": 5\n", .{});
    defer keys.deinit();
    try std.testing.expectEqual(5, keys.value.mapping.len);
    const out = try written(keys.value);
    defer gpa.free(out);
    try std.testing.expectError(error.DuplicateField, yaml.parse(Value, gpa, "!a x: 1\n!a \"x\": 2\n", .{}));
    const x: Value = .{ .string = "x" };
    const one: Value = .{ .tagged = .{ .tag = "!a", .value = &x } };
    var sink: std.Io.Writer.Discarding = .init(&.{});
    try std.testing.expectError(error.DuplicateField, yaml.write(&sink.writer, Value{ .mapping = &.{ .{ .key = one, .value = x }, .{ .key = one, .value = x } } }, .{}));
    // `!ab c` and `!a bc` share their bytes and are two keys.
    const near: Value = .{ .mapping = &.{ .{ .key = .{ .tagged = .{ .tag = "!ab", .value = &.{ .string = "c" } } }, .value = x }, .{ .key = .{ .tagged = .{ .tag = "!a", .value = &.{ .string = "bc" } } }, .value = x } } };
    try yaml.write(&sink.writer, near, .{});

    for ([_][]const u8{ "", "!", "tag:yaml.org,2002:int", "!\xff" }) |bad| {
        const want: anyerror = if (bad.len == 2) error.InvalidUtf8 else error.UnsupportedValue;
        try std.testing.expectError(want, yaml.write(&sink.writer, Value{ .tagged = .{ .tag = bad, .value = &x } }, .{}));
    }
    try std.testing.expectError(error.UnsupportedValue, yaml.write(&sink.writer, Value{ .tagged = .{ .tag = "!b", .value = &one } }, .{}));
    try std.testing.expectError(error.InvalidUtf8, yaml.parse(Value, gpa, "!a%FF x", .{}));
    // A mapping under one is none to a merge.
    try std.testing.expectError(error.UnexpectedType, yaml.parse(Value, gpa, "<<: !m {a: 1}", .{ .merge_keys = true }));
    try std.testing.expectError(error.UnexpectedType, yaml.parse(Value, gpa, "<<: [!m {a: 1}]", .{ .merge_keys = true }));
}

test "a type that asks for no tag refuses one, and skips a member it does not know" {
    const Doc = struct { a: u8 = 0, b: []const u8 = "", c: []const u8 = "", d: ?struct { e: u8 } = null };
    for ([_][]const u8{ "a: !n 1", "b: !Ref x", "d: !r {e: 1}", "d: !r", "!r {a: 1}", "!k a: 1" }) |input| {
        var diagnostics: core.Diagnostics = .{};
        try std.testing.expectError(error.UnsupportedValue, yaml.parse(Doc, gpa, input, .{ .diagnostics = &diagnostics }));
        try std.testing.expectEqual(std.mem.findScalar(u8, input, '!').?, diagnostics.offset);
    }
    // A `json.Value` reads itself, and JSON has no tag.
    for ([_][]const u8{ "!n 1", "a: !Ref x", "[!r {e: 1}]" }) |input|
        try std.testing.expectError(error.UnexpectedType, yaml.parse(json.Value, gpa, input, .{}));
    var parsed = try yaml.parse(Doc, gpa, "a: 1\nz: !r {y: [!q 1, !p {}]}\nc: x\n", .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqualStrings("x", parsed.value.c);
}

test "a tag names a union's arm, on every kind of value, and is written so where asked" {
    const Told = union(enum) {
        wait: u32,
        run: struct { cmd: []const u8, then: ?*const Step = null },
        all: []const Step,
        stop,
        any: Value,
        colour: enum { red, blue },
        const Step = @This();
        pub const strand = .{ .variants = .{ .wait = .{ .aliases = &.{"tag:example.com,2000:wait"} } } };
    };
    const text =
        \\- !wait 3
        \\- !run
        \\  cmd: make
        \\  then: !stop null
        \\- !all
        \\  - !wait 4
        \\  - !all []
        \\- !stop null
        \\- !any
        \\  x: !y 1
        \\- !colour red
        \\
    ;
    var parsed = try yaml.parse([]const Told, gpa, text, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(3, parsed.value[0].wait);
    try std.testing.expectEqual(.stop, std.meta.activeTag(parsed.value[1].run.then.?.*));
    try std.testing.expectEqual(4, parsed.value[2].all[0].wait);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try yaml.write(&out.writer, parsed.value, .{ .unions = .tag });
    try std.testing.expectEqualStrings(text, out.written());
    out.clearRetainingCapacity();
    try yaml.write(&out.writer, parsed.value, .{ .unions = .tag, .flow = true });
    try std.testing.expectEqualStrings("[!wait 3, !run {cmd: make, then: !stop null}, !all [!wait 4, !all []], !stop null, !any {x: !y 1}, !colour red]", out.written());

    // An arm by its alias, through an anchor, and beside one told by a key.
    var mixed = try yaml.parse([]const Told, gpa, "[&w !<tag:example.com,2000:wait> 5, *w, {wait: 6}, !stop , !any &v {a: 1}]", .{});
    defer mixed.deinit();
    try std.testing.expectEqual(5, mixed.value[1].wait);
    try std.testing.expectEqual(6, mixed.value[2].wait);
    try std.testing.expectEqual(1, mixed.value[4].any.field("a").?.integer);
    try std.testing.expectError(error.UnknownVariant, yaml.parse(Told, gpa, "!go 1", .{}));
    try std.testing.expectError(error.UnexpectedType, yaml.parse(Told, gpa, "!wait [1]", .{}));

    // At the root; an arm that holds a union is a mapping under the tag; and
    // one that holds a tagged value has no place for it.
    const Outer = union(enum) { step: Told, note: Value };
    const outer: Outer = .{ .step = .{ .run = .{ .cmd = "x" } } };
    out.clearRetainingCapacity();
    try yaml.write(&out.writer, outer, .{ .unions = .tag, .nulls = .omit });
    try std.testing.expectEqualStrings("!step\nrun:\n  cmd: x\n", out.written());
    var back = try yaml.parse(Outer, gpa, out.written(), .{});
    defer back.deinit();
    try std.testing.expectEqualStrings("x", back.value.step.run.cmd);
    try std.testing.expectError(error.UnsupportedValue, yaml.write(&out.writer, Outer{ .note = .{ .tagged = .{ .tag = "!a", .value = &.null } } }, .{ .unions = .tag }));
}

test "a union read twice finds its arm's tag again, and one told by a member has none" {
    const Inner = union(enum) { wait: u32, stop };
    const Loose = union(enum) {
        inner: Inner,
        list: []const Inner,
        value: Value,
        pub const strand = .{ .untagged = true };
    };
    var parsed = try yaml.parse([]const Loose, gpa, "- !wait 3\n- [!stop , !wait 4]\n- !other 5\n- &a !wait 6\n- *a\n", .{});
    defer parsed.deinit();
    try std.testing.expectEqual(3, parsed.value[0].inner.wait);
    try std.testing.expectEqual(4, parsed.value[1].list[1].wait);
    try std.testing.expectEqualStrings("!other", parsed.value[2].value.tagged.tag);
    try std.testing.expectEqual(6, parsed.value[4].inner.wait);
    const Kind = union(enum) {
        run: struct { step: Inner, note: Value },
        pub const strand = .{ .tag = "kind" };
    };
    var kinds = try yaml.parse(Kind, gpa, "{step: !wait 7, note: !n 1, kind: run}", .{});
    defer kinds.deinit();
    try std.testing.expectEqual(7, kinds.value.run.step.wait);
    try std.testing.expectEqualStrings("!n", kinds.value.run.note.tagged.tag);
    try std.testing.expectError(error.UnsupportedValue, yaml.parse(Kind, gpa, "!run {step: !wait 7, note: 1}", .{}));
}

test "the core schema's tags are its own in any spelling of them" {
    // The core schema's own tags, in any spelling of them.
    var parsed = try yaml.parse(Value, gpa, "%TAG !y! tag:yaml.org,2002:\n--- !y!seq [!<tag:yaml.org,2002:int> 1, ! a]", .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i128, 1), parsed.value.sequence[0].integer);
    try std.testing.expectEqualStrings("a", parsed.value.sequence[1].string);
}

test "a document's TAG directives are looked at as work, given once and for each tag" {
    const limits: core.Limits = .{ .work = 1 << 20 };
    var many: std.Io.Writer.Allocating = .init(gpa);
    defer many.deinit();
    for (0..1000) |i| try many.writer.print("%TAG !{d:0>4}! x\n", .{i});
    try many.writer.writeAll("--- x\n");
    try std.testing.expectError(error.WorkLimit, yaml.parse(Value, gpa, many.written(), .{ .limits = limits }));
    var read = try yaml.parse(Value, gpa, many.written(), .{});
    defer read.deinit();
    try std.testing.expectEqualStrings("x", read.value.string);
    // A tag looks for its handle among them, the last here.
    var tagged: std.Io.Writer.Allocating = .init(gpa);
    defer tagged.deinit();
    for (0..200) |i| try tagged.writer.print("%TAG !{d:0>3}! tag:yaml.org,2002:\n", .{i});
    try tagged.writer.writeAll("---\n");
    for (0..2000) |_| try tagged.writer.writeAll("- !199!int 1\n");
    try std.testing.expectError(error.WorkLimit, yaml.parse(Value, gpa, tagged.written(), .{ .limits = limits }));
    var ints = try yaml.parse(Value, gpa, tagged.written(), .{});
    defer ints.deinit();
    try std.testing.expectEqual(@as(i128, 1), ints.value.sequence[1999].integer);
    try std.testing.expectError(error.SyntaxError, yaml.parse(Value, gpa, "%TAG !a! x\n%TAG !a! y\n--- x\n", .{}));
}

test "a mapping's keys are given once, and a key may be any node" {
    for ([_][]const u8{ "a: 1\na: 2", "a: 1\n'a': 2", "{a: 1, \"a\": 2}", "&k a: 1\n*k : 2", "1: x\n0x1: y", "~: x\nnull: y", "1.0: x\n1e0: y", "true: x\nTrue: y" }) |input| {
        try std.testing.expectError(error.DuplicateField, yaml.parse(Value, gpa, input, .{}));
    }
    // An integer and a string spelled alike are two keys.
    var parsed = try yaml.parse(Value, gpa, "1: int\n'1': str\n? [a, b]\n: seq\n? {c: d}\n: map\n", .{});
    defer parsed.deinit();
    const m = parsed.value.mapping;
    try std.testing.expectEqual(4, m.len);
    try std.testing.expectEqualStrings("int", parsed.value.get(.{ .integer = 1 }).?.string);
    try std.testing.expectEqualStrings("str", parsed.value.field("1").?.string);
    try std.testing.expectEqualStrings("a", m[2].key.sequence[0].string);
    try std.testing.expectEqualStrings("map", m[3].value.string);
    // A typed map reads keys as the type asks.
    var numbered = try yaml.parse(core.Pairs(u16, []const u8), gpa, "1: a\n0x10: b", .{});
    defer numbered.deinit();
    try std.testing.expectEqual(@as(u16, 16), numbered.value.items[1].key);
    // A record's keys are text: a collection is none.
    try std.testing.expectError(error.UnexpectedType, yaml.parse(struct { a: u8 }, gpa, "? [a]\n: 1", .{}));
}

test "a mapping's keys are told apart in work charged, whatever their hashes" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    // A key is hashed as its kind, its bits (a string's are zero) and its text.
    const lead = [_]u8{@backingInt(schema.Kind.string)} ++ @as([16]u8, @splat(0));
    const keys = try fixtures.collidingTexts(arena.allocator(), &lead, 200);
    var input: std.Io.Writer.Allocating = .init(gpa);
    defer input.deinit();
    for (keys) |key| try input.writer.print("{s}: 1\n", .{key});
    try std.testing.expectError(error.WorkLimit, yaml.parse(Value, gpa, input.written(), .{ .limits = .{ .work = 1 << 20 } }));
    var parsed = try yaml.parse(Value, gpa, input.written(), .{});
    defer parsed.deinit();
    try std.testing.expectEqual(200, parsed.value.mapping.len);
    // The same keys in mappings beside and inside one another are each its own.
    var nested = try yaml.parse(Value, gpa, "a: {a: {a: 1, b: 2}, b: 3}\nb: {a: 4}\n", .{});
    nested.deinit();
    for ([_][]const u8{ "a: {b: {c: 1}, b: 2}", "a: 1\nb: {a: 1}\na: 2", "a: {b: 1}\nc: {b: 1, d: 2, b: 3}" }) |twice| {
        try std.testing.expectError(error.DuplicateField, yaml.parse(Value, gpa, twice, .{}));
    }
}

test "anchors and aliases: repeated where they are, never inside themselves, and their expansion bounded" {
    var parsed = try yaml.parse(Value, gpa, "base: &b {x: 1, list: &l [1, 2]}\ncopy: *b\nlist: *l\nscalar: &s text\nagain: *s\n", .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.field("copy").?.eql(parsed.value.field("base").?));
    try std.testing.expectEqual(@as(i128, 2), parsed.value.field("list").?.sequence[1].integer);
    try std.testing.expectEqualStrings("text", parsed.value.field("again").?.string);
    // An anchor may be set again: an alias is the last one before it.
    var last = try yaml.parse([]const []const u8, gpa, "[&a x, &a y, *a]", .{});
    defer last.deinit();
    try std.testing.expectEqualStrings("y", last.value[2]);
    // An alias to no anchor, or to the node it is inside, is refused.
    try std.testing.expectError(error.SyntaxError, yaml.parse(Value, gpa, "a: *nothing", .{}));
    try std.testing.expectError(error.SyntaxError, yaml.parse(Value, gpa, "&a [1, *a]", .{}));
    // Anchors are a document's own.
    try std.testing.expectError(error.SyntaxError, yaml.parseStream(Value, gpa, "--- &a 1\n--- *a\n", .{}));
    // Aliases of aliases: nine levels of nine would be 387 million nodes.
    var bomb: std.Io.Writer.Allocating = .init(gpa);
    defer bomb.deinit();
    try bomb.writer.writeAll("a0: &a0 [x, x, x, x, x, x, x, x, x]\n");
    for (1..9) |level| {
        try bomb.writer.print("a{d}: &a{d} [", .{ level, level });
        for (0..9) |i| try bomb.writer.print("{s}*a{d}", .{ if (i == 0) "" else ", ", level - 1 });
        try bomb.writer.writeAll("]\n");
    }
    try std.testing.expectError(error.ItemLimit, yaml.parse(Value, gpa, bomb.written(), .{}));
    // Refused as read, before a value is made: also where the type skips it.
    try std.testing.expectError(error.ItemLimit, yaml.parse(struct {}, gpa, bomb.written(), .{ .ignore_unknown_fields = true }));
    // Three levels are 820 nodes: within a limit of 820, past one of 819.
    const small = "a0: &a0 [x, x, x, x, x, x, x, x, x]\na1: &a1 [*a0, *a0, *a0, *a0, *a0, *a0, *a0, *a0, *a0]\na2: [*a1, *a1, *a1, *a1, *a1, *a1, *a1, *a1, *a1]\n";
    var within = try yaml.parse(Value, gpa, small, .{ .limits = .{ .items = 4096 } });
    defer within.deinit();
    try std.testing.expectEqual(9, within.value.field("a2").?.sequence[8].sequence.len);
    try std.testing.expectError(error.ItemLimit, yaml.parse(Value, gpa, small, .{ .limits = .{ .items = 100 } }));
}

test "a stream's documents: one read by parse, all by parseStream" {
    const stream = "%YAML 1.2\n---\na: 1\n...\n--- [2]\n---\n# empty\n...\nbare: 3\n";
    var all = try yaml.parseStream(Value, gpa, stream, .{});
    defer all.deinit();
    try std.testing.expectEqual(4, all.value.len);
    try std.testing.expectEqual(@as(i128, 2), all.value[1].sequence[0].integer);
    try std.testing.expectEqual(.null, std.meta.activeTag(all.value[2]));
    try std.testing.expectEqual(@as(i128, 3), all.value[3].field("bare").?.integer);
    // A second document where one is read is refused.
    try std.testing.expectError(error.SyntaxError, yaml.parse(Value, gpa, stream, .{}));
    // No document at all is one empty document, null; a stream of none.
    var empty = try yaml.parse(?u8, gpa, "# nothing\n", .{});
    defer empty.deinit();
    try std.testing.expectEqual(@as(?u8, null), empty.value);
    var none = try yaml.parseStream(Value, gpa, "", .{});
    defer none.deinit();
    try std.testing.expectEqual(0, none.value.len);
    // Written, a stream reads back as its documents.
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try yaml.writeStream(&out.writer, all.value, .{});
    try std.testing.expectEqualStrings("a: 1\n---\n- 2\n---\nnull\n---\nbare: 3\n", out.written());
}

test "a stream written in block or in flow style reads back as its documents" {
    // Each kind of root, and each before another: a mapping, a list, the
    // empty ones, a scalar and a mapping again.
    var made = try yaml.parseStream(Value, gpa, "a: 1\n---\n- 2\n- b: x\n---\n{}\n---\n[]\n---\nword\n---\nc: 3\n", .{});
    defer made.deinit();
    try std.testing.expectEqual(6, made.value.len);
    for ([_]struct { flow: bool, text: []const u8 }{
        .{ .flow = false, .text = "a: 1\n---\n- 2\n- b: x\n---\n{}\n---\n[]\n---\nword\n---\nc: 3\n" },
        .{ .flow = true, .text = "{a: 1}\n---\n[2, {b: x}]\n---\n{}\n---\n[]\n---\nword\n---\n{c: 3}" },
    }) |style| {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try yaml.writeStream(&out.writer, made.value, .{ .flow = style.flow });
        try std.testing.expectEqualStrings(style.text, out.written());
        var again = try yaml.parseStream(Value, gpa, out.written(), .{});
        defer again.deinit();
        try std.testing.expectEqual(made.value.len, again.value.len);
        for (made.value, again.value) |document, back| try std.testing.expect(document.eql(back));
    }
}

test "a union tagged inside its mapping is read by walking its part again, through an alias too" {
    const Step = union(enum) {
        run: struct { cmd: []const u8, retries: u8 = 0 },
        wait: struct { seconds: u32 },
        stop,
        pub const strand = .{ .tag = "kind" };
    };
    const Pipeline = struct { steps: []const Step };
    const input =
        \\steps:
        \\- cmd: make
        \\  kind: run
        \\- &w
        \\  seconds: 3
        \\  kind: wait
        \\- kind: stop
        \\- *w
    ;
    var parsed = try yaml.parse(Pipeline, gpa, input, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("make", parsed.value.steps[0].run.cmd);
    try std.testing.expectEqual(@as(u32, 3), parsed.value.steps[1].wait.seconds);
    try std.testing.expectEqual(.stop, std.meta.activeTag(parsed.value.steps[2]));
    try std.testing.expectEqual(@as(u32, 3), parsed.value.steps[3].wait.seconds);
    const out = try written(parsed.value);
    defer gpa.free(out);
    try std.testing.expectEqualStrings(
        \\steps:
        \\  - kind: run
        \\    cmd: make
        \\    retries: 0
        \\  - kind: wait
        \\    seconds: 3
        \\  - kind: stop
        \\  - kind: wait
        \\    seconds: 3
        \\
    , out);
    // A union tagged outside is a mapping of its one arm; an arm with
    // nothing in it holds null.
    const Outer = struct { step: union(enum) { wait: struct { seconds: u32 }, stop } };
    var outer = try yaml.parse(Outer, gpa, "step: {wait: {seconds: 2}}", .{});
    defer outer.deinit();
    try std.testing.expectEqual(@as(u32, 2), outer.value.step.wait.seconds);
    var unit = try yaml.parse(Outer, gpa, "step:\n  stop:\n", .{});
    defer unit.deinit();
    try std.testing.expectEqual(.stop, std.meta.activeTag(unit.value.step));
    const stop = try written(Outer{ .step = .stop });
    defer gpa.free(stop);
    try std.testing.expectEqualStrings("step:\n  stop: null\n", stop);
}

test "a document written: block style, strings plain only where they read back as themselves" {
    const Doc = struct {
        title: []const u8 = "plain text",
        quoted: []const []const u8 = &.{ "", "true", "null", "12", "1.5", "- dash", "a: b", "a #b", "tab\there", "line\nbreak", "é ok", "\u{85}", "~", "x:", "...", "[x]", " lead" },
        numbers: struct { i: i64 = -3, f: f64 = 1, g: f32 = 0.1, inf: f64 = -std.math.inf(f64), nan: f64 = std.math.nan(f64) } = .{},
        empty_map: struct {} = .{},
        empty_list: []const u16 = &.{},
        nested: []const []const u16 = &.{ &.{ 1, 2 }, &.{} },
        maybe: ?u8 = null,
        mixed: []const Value = &.{ .{ .integer = 1 }, .{ .mapping = &.{.{ .key = .{ .sequence = &.{ .{ .string = "k" }, .{ .integer = 2 } } }, .value = .{ .string = "v" } }} } },
    };
    const out = try written(Doc{});
    defer gpa.free(out);
    try std.testing.expectEqualStrings(
        \\title: plain text
        \\quoted:
        \\  - ""
        \\  - "true"
        \\  - "null"
        \\  - "12"
        \\  - "1.5"
        \\  - "- dash"
        \\  - "a: b"
        \\  - "a #b"
        \\  - "tab\there"
        \\  - |-
        \\    line
        \\    break
        \\  - é ok
        \\  - "\N"
        \\  - "~"
        \\  - "x:"
        \\  - "..."
        \\  - "[x]"
        \\  - " lead"
        \\numbers:
        \\  i: -3
        \\  f: 1.0
        \\  g: 0.10000000149011612
        \\  inf: -.inf
        \\  nan: .nan
        \\empty_map: {}
        \\empty_list: []
        \\nested:
        \\  - - 1
        \\    - 2
        \\  - []
        \\maybe: null
        \\mixed:
        \\  - 1
        \\  - ? [k, 2]
        \\    : v
        \\
    , out);
    var back = try yaml.parse(Doc, gpa, out, .{});
    defer back.deinit();
    const quoted = (Doc{}).quoted;
    for (quoted, back.value.quoted) |a, b| try std.testing.expectEqualStrings(a, b);
    try std.testing.expectEqual(@as(f32, 0.1), back.value.numbers.g);
    var value = try yaml.parse(Value, gpa, out, .{});
    defer value.deinit();
    try std.testing.expectEqualStrings("v", value.value.field("mixed").?.sequence[1].mapping[0].value.string);
    // A root scalar is a document too.
    const root = try written(@as([]const u8, "x"));
    defer gpa.free(root);
    try std.testing.expectEqualStrings("x\n", root);
    // A map's key given twice has no spelling.
    const Pair = core.Pairs([]const u8, u8);
    try std.testing.expectError(error.DuplicateField, written(Pair{ .items = &.{ .{ .key = "a", .value = 1 }, .{ .key = "a", .value = 2 } } }));
}

test "unknown keys are refused unless skipped, and a failure says where it is" {
    const Small = struct { a: u8 };
    var d: core.Diagnostics = .{};
    try std.testing.expectError(error.UnknownField, yaml.parse(Small, gpa, "a: 1\nb:\n  c: 2", .{ .diagnostics = &d }));
    try std.testing.expectEqual(@as(?usize, 2), d.line);
    var skipped = try yaml.parse(Small, gpa, "a: 1\nb:\n  c: 2", .{ .ignore_unknown_fields = true });
    skipped.deinit();
    try std.testing.expectError(error.SyntaxError, yaml.parse(Small, gpa, "a: 1\nb: [1,\n  2,,]", .{ .diagnostics = &d }));
    try std.testing.expectEqual(@as(?usize, 3), d.line);
    try std.testing.expectEqual(@as(?usize, 5), d.column);
    try std.testing.expectEqualStrings("yaml", d.format);
    try std.testing.expectError(error.NumberOutOfRange, yaml.parse(Small, gpa, "\n\na: 256", .{ .diagnostics = &d }));
    try std.testing.expectEqual(@as(?usize, 3), d.line);
    try std.testing.expectEqual(@as(?usize, 4), d.column);
    try std.testing.expectError(error.MissingField, yaml.parse(Small, gpa, "{}", .{ .diagnostics = &d }));
    try std.testing.expectError(error.InvalidUtf8, yaml.parse(Small, gpa, "a: \"\xff\"", .{}));
}

test "limits at their edges: a stream exactly at a limit is read, one past it refused" {
    const nested = "a: [[[1]]]";
    const Nested = struct { a: []const []const []const u16 };
    try std.testing.expectError(error.DepthLimit, yaml.parse(Nested, gpa, nested, .{ .limits = .{ .depth = 3 } }));
    var at_nested = try yaml.parse(Nested, gpa, nested, .{ .limits = .{ .depth = 4 } });
    at_nested.deinit();
    const text = "s: \"abc\\t\"";
    try std.testing.expectError(error.LengthLimit, yaml.parse(Value, gpa, text, .{ .limits = .{ .string_bytes = .fromRaw(3) } }));
    var at_text = try yaml.parse(Value, gpa, text, .{ .limits = .{ .string_bytes = .fromRaw(4) } });
    at_text.deinit();
    try std.testing.expectError(error.LengthLimit, yaml.parse(struct { abcd: u8 }, gpa, "abcd: 1", .{ .limits = .{ .key_bytes = .fromRaw(3) } }));
    var at_key = try yaml.parse(struct { abc: u8 }, gpa, "abc: 1", .{ .limits = .{ .key_bytes = .fromRaw(3) } });
    at_key.deinit();
    const four = "a: [1, 2, 3, 4]";
    try std.testing.expectError(error.ItemLimit, yaml.parse(Value, gpa, four, .{ .limits = .{ .container_items = 3 } }));
    var at_items = try yaml.parse(Value, gpa, four, .{ .limits = .{ .container_items = 4 } });
    at_items.deinit();
    try std.testing.expectError(error.ItemLimit, yaml.parse(Value, gpa, "a: 1\nb: 2\nc: 3\nd: 4", .{ .limits = .{ .container_items = 3 } }));
    try std.testing.expectError(error.LengthLimit, yaml.parse(Value, gpa, "n: 1000", .{ .limits = .{ .numeric_bytes = .fromRaw(3) } }));
    var at_number = try yaml.parse(Value, gpa, "n: 1000", .{ .limits = .{ .numeric_bytes = .fromRaw(4) } });
    at_number.deinit();
    try std.testing.expectError(error.InputLimit, yaml.parse(Value, gpa, four, .{ .limits = .{ .input_bytes = .fromRaw(four.len - 1) } }));
    var at_input = try yaml.parse(Value, gpa, four, .{ .limits = .{ .input_bytes = .fromRaw(four.len) } });
    at_input.deinit();
    try std.testing.expectError(error.WorkLimit, yaml.parse(Value, gpa, four, .{ .limits = .{ .work = 20 } }));
    try std.testing.expectError(error.AllocationLimit, yaml.parse(Value, gpa, four, .{ .limits = .{ .allocation_bytes = .fromRaw(64) } }));
    var buffer: [16]u8 = undefined;
    var fixed: std.Io.Writer = .fixed(&buffer);
    try std.testing.expectError(error.OutputLimit, yaml.write(&fixed, .{ .a = 1 }, .{ .limits = .{ .output_bytes = .fromRaw(4) } }));
    fixed = .fixed(&buffer);
    try yaml.write(&fixed, .{ .a = 1 }, .{ .limits = .{ .output_bytes = .fromRaw(5) } });
    try std.testing.expectEqualStrings("a: 1\n", fixed.buffered());
    // Past 64 levels a write holds its collections on the allocator given.
    const deep = try deepValue(gpa, 70);
    defer freeDeep(gpa, deep);
    var sink: std.Io.Writer.Discarding = .init(&.{});
    try std.testing.expectError(error.DepthLimit, yaml.write(&sink.writer, deep, .{}));
    try yaml.write(&sink.writer, deep, .{ .gpa = gpa });
}
fn deepValue(a: std.mem.Allocator, depth: usize) !Value {
    var value: Value = .{ .integer = 1 };
    for (0..depth) |_| {
        const items = try a.alloc(Value, 1);
        items[0] = value;
        value = .{ .sequence = items };
    }
    return value;
}
fn freeDeep(a: std.mem.Allocator, value: Value) void {
    var at = value;
    while (at == .sequence) {
        const next = at.sequence[0];
        a.free(at.sequence);
        at = next;
    }
}

fn sweep(a: std.mem.Allocator) !void {
    const input = "t: \"x\\ty\"\na: &a {b: [1, 2.5, {d: null}]}\nc: *a\n? [k]\n: |\n  text\n";
    var parsed = try yaml.parseOwned(Value, a, input, .{});
    defer parsed.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    // The writer's own allocation failing is its write failing.
    yaml.write(&out.writer, parsed.value, .{}) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err;
}

test "every allocation failure while reading and writing is an error, never a leak" {
    try std.testing.checkAllAllocationFailures(gpa, sweep, .{});
}

/// The input `sweep` reads: values aligned to 16 among text.
const placed_input = "t: \"x\\ty\"\na: &a {b: [1, 2.5, {d: null}]}\nc: *a\n? [k]\n: |\n  text\n";
test "a value takes the same memory wherever the allocator's blocks lie, parsed and copied" {
    try fixtures.expectPlacedAlike(struct {
        fn parse(a: std.mem.Allocator, limits: core.Limits) !core.Parsed(Value) {
            return yaml.parseOwned(Value, a, placed_input, .{ .limits = limits });
        }
    }.parse);
    try fixtures.expectPlacedAlike(struct {
        fn copy(a: std.mem.Allocator, limits: core.Limits) !core.Parsed(Value) {
            var source = try yaml.parse(Value, gpa, placed_input, .{});
            defer source.deinit();
            return core.clone(a, source.value, limits);
        }
    }.copy);
}

/// A generated value: every kind, nested a few levels, mappings with keys of
/// any kind.
fn item(case: *shakedown.Case, depth: u8) error{OutOfMemory}!Value {
    const s = case.source;
    const a = case.gpa;
    if (gen.intRange(s, u8, 0, 9) == 0) {
        const inner = try a.create(Value);
        inner.* = try plain(case, depth);
        const tag = try a.print("{s}{s}", .{ gen.oneOf(s, []const u8, &.{ "!t", "!", "tag:yaml.org,2002:x", "u:" }), try gen.string(s, a, .{ .max_len = 6 }) });
        if (tag.len > 1) return .{ .tagged = .{ .tag = tag, .value = inner } };
    }
    return plain(case, depth);
}
/// A generated value without a tag of its own: what a tag holds, so that the
/// depth bounds every draw.
fn plain(case: *shakedown.Case, depth: u8) error{OutOfMemory}!Value {
    const s = case.source;
    const a = case.gpa;
    const kinds: u8 = if (depth == 0) 7 else 9;
    return switch (gen.intRange(s, u8, 0, kinds)) {
        0 => .{ .integer = if (gen.boolean(s)) gen.int(s, i64) else gen.int(s, u64) },
        1 => .{ .integer = gen.intRange(s, i16, -300, 300) },
        2, 3 => .{ .string = try gen.string(s, a, .{ .max_len = 24 }) },
        4 => .{ .boolean = gen.boolean(s) },
        5 => .{ .float = @bitCast(gen.int(s, u64)) },
        6 => .{ .float = gen.oneOf(s, f64, &.{ 0.0, -0.0, 1.5, 0.1, 1e300, 5e-324, std.math.inf(f64), -std.math.inf(f64) }) },
        7 => .null,
        8 => blk: {
            const items = try a.alloc(Value, gen.intRange(s, usize, 0, 4));
            for (items) |*v| v.* = try item(case, depth - 1);
            break :blk .{ .sequence = items };
        },
        else => try mapping(case, depth - 1),
    };
}
fn mapping(case: *shakedown.Case, depth: u8) error{OutOfMemory}!Value {
    const s = case.source;
    const a = case.gpa;
    const entries = try a.alloc(yaml.Entry, gen.intRange(s, usize, 0, 4));
    var n: usize = 0;
    for (entries) |_| {
        const key: Value = if (gen.intRange(s, u8, 0, 4) == 0) try item(case, depth) else .{ .string = try gen.string(s, a, .{ .max_len = 8 }) };
        // A mapping's keys are its own: a repeat is left out.
        for (entries[0..n]) |e| {
            if (e.key.eql(key)) break;
        } else {
            entries[n] = .{ .key = key, .value = try item(case, depth) };
            n += 1;
        }
    }
    return .{ .mapping = entries[0..n] };
}

fn roundTrip(_: void, case: *shakedown.Case) anyerror!void {
    const value = try item(case, 3);
    var out: std.Io.Writer.Allocating = .init(case.gpa);
    try yaml.write(&out.writer, value, .{});
    case.note("yaml:\n{s}", .{out.written()});
    var parsed = try yaml.parse(Value, case.gpa, out.written(), .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.eql(value));
    // Cut anywhere, it is refused or read as some document, never a crash;
    // a document read is written and read back as itself.
    for (0..out.written().len) |end| {
        var cut = yaml.parse(Value, case.gpa, out.written()[0..end], .{}) catch continue;
        defer cut.deinit();
        try rewritten(case, cut.value);
    }
}
fn rewritten(case: *shakedown.Case, value: Value) !void {
    var again: std.Io.Writer.Allocating = .init(case.gpa);
    defer again.deinit();
    try yaml.write(&again.writer, value, .{});
    var back = try yaml.parse(Value, case.gpa, again.written(), .{});
    defer back.deinit();
    try std.testing.expect(back.value.eql(value));
}

test "fuzz: generated documents read back as they were, truncated anywhere" {
    try shakedown.check(gpa, {}, roundTrip, .{ .cases = 400 });
}

const examples = [_][]const u8{
    "a: 1\nb: \"x\"\nt:\n  c: [1, 2]\n",
    "- &a {b: c}\n- *a\n- ? [k]\n  : v\n",
    "s: |+\n  line\n\n  end\nl: >-\n  folded\n  text\n",
    "--- !!str x\n...\n%YAML 1.2\n--- [true, ~, .inf]\n",
    "{\"json\": [1, 2.5e3, null], plain: 'quo''te'}\n",
    "- !a {b: !c 1}\n- &x !d\n  !e f: |\n    g\n- *x\n- !!set [!<u:h> , !i%20 j]\n",
};
fn anyBytes(_: void, case: *shakedown.Case) anyerror!void {
    var buffer: [160]u8 = undefined;
    const input = gen.mutated(case.source, &buffer, &examples);
    case.note("input: {s}", .{input});
    const options: yaml.ParseOptions = .{ .limits = .{ .work = 1 << 16, .depth = 32, .items = 1 << 12 } };
    var parsed = yaml.parseStream(Value, case.gpa, input, options) catch |err| {
        // Refused borrowed, refused owned and on an arena, alike.
        try std.testing.expectError(err, yaml.parseStreamOwned(Value, case.gpa, input, options));
        return;
    };
    defer parsed.deinit();
    // Read owned, and on an arena, the documents are the same.
    var owned = try yaml.parseStreamOwned(Value, case.gpa, input, options);
    defer owned.deinit();
    var arena: std.heap.ArenaAllocator = .init(case.gpa);
    defer arena.deinit();
    const leaky = try yaml.parseStreamLeaky(Value, arena.allocator(), input, options);
    try std.testing.expectEqual(parsed.value.len, owned.value.len);
    try std.testing.expectEqual(parsed.value.len, leaky.len);
    for (parsed.value, owned.value, leaky) |a, b, c| {
        try std.testing.expect(a.eql(b));
        try std.testing.expect(a.eql(c));
    }
    // A document read is a document a write spells, and reads back as itself.
    for (parsed.value) |document| try rewritten(case, document);
}

test "fuzz: any bytes are a stream or refused, and a document read is written and read back as itself" {
    try shakedown.check(gpa, {}, anyBytes, .{ .cases = 3000 });
}

test "a map's keys spelled on their serializer's stack are held past the call that spelled them" {
    const maps = fixtures.stackKeyed("");
    var buffer: [64]u8 = undefined;
    var output = std.Io.Writer.fixed(&buffer);
    try yaml.write(&output, maps[0], .{});
    try std.testing.expectEqualStrings("a: 1\nb: 2\n", output.buffered());
    output = std.Io.Writer.fixed(&buffer);
    try std.testing.expectError(error.DuplicateField, yaml.write(&output, maps[1], .{}));
}

const TextKeyed = struct {
    pairs: []const core.Pair([]const u8, u8),
    pub fn strandSerialize(self: TextKeyed, access: anytype) @TypeOf(access.*).Error!void {
        try access.writePairs(self.pairs);
    }
};
test "a mapping of thousands of keys is written, and reads back as itself" {
    var names: [8000][16]u8 = undefined;
    const pairs = try gpa.alloc(core.Pair([]const u8, u8), names.len);
    defer gpa.free(pairs);
    for (&names, pairs, 0..) |*name, *pair, i| {
        _ = try std.mem.print(name, "key-{d:0>12}", .{i});
        pair.* = .{ .key = name, .value = @truncate(i) };
    }
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try yaml.write(&out.writer, TextKeyed{ .pairs = pairs }, .{ .gpa = gpa });
    var back = try yaml.parse(core.Pairs([]const u8, u8), gpa, out.written(), .{});
    defer back.deinit();
    try std.testing.expectEqual(pairs.len, back.value.items.len);
    for (pairs, back.value.items) |wrote, read| {
        try std.testing.expectEqualStrings(wrote.key, read.key);
        try std.testing.expectEqual(wrote.value, read.value);
    }
}
test "a map's keys are held inline to 4 KiB of their bytes, past which a write needs an allocator" {
    const a: [2048]u8 = @splat('a');
    const b: [2049]u8 = @splat('b');
    var sink: std.Io.Writer.Allocating = .init(gpa);
    defer sink.deinit();
    try yaml.write(&sink.writer, TextKeyed{ .pairs = &.{ .{ .key = &a, .value = 1 }, .{ .key = b[0..2048], .value = 2 } } }, .{});
    const over: TextKeyed = .{ .pairs = &.{ .{ .key = &a, .value = 1 }, .{ .key = &b, .value = 2 } } };
    try std.testing.expectError(error.OutOfMemory, yaml.write(&sink.writer, over, .{}));
    try yaml.write(&sink.writer, over, .{ .gpa = gpa });
}

test "a dynamic mapping's entries are the pairs read, with no copy" {
    const n = 1000;
    var input: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer input.deinit();
    for (0..n) |i| try input.writer.print("k{d}: {d}\n", .{ i, i });
    // Growing in place charges less than moving, and depends on what lies after
    // the block: here nothing grows in place.
    var placed: fixtures.Placed = .{ .offset = 0 };
    defer placed.deinit();
    var typed = try yaml.parse(core.Pairs([]const u8, i64), placed.allocator(), input.written(), .{});
    defer typed.deinit();
    var dynamic = try yaml.parse(yaml.Value, placed.allocator(), input.written(), .{});
    defer dynamic.deinit();
    try std.testing.expectEqual(n, dynamic.value.mapping.len);
    // The document's own memory is the same for both.
    const wider = @sizeOf(yaml.Entry) - @sizeOf(core.Pair([]const u8, i64));
    try std.testing.expectEqual(typed.requested_peak + n * wider, dynamic.requested_peak);
}

test "a scalar is put together from the runs of its text, not a character at a time" {
    const letters: [4096]u8 = @splat('a');
    const Case = struct { input: []const u8, want: []const u8, pieces: usize };
    inline for ([_]Case{
        .{ .input = "a word of a scalar", .want = "a word of a scalar", .pieces = 9 },
        .{ .input = &letters, .want = &letters, .pieces = 1 },
        .{ .input = "\"\\n" ++ letters ++ "\"", .want = "\n" ++ letters, .pieces = 2 },
        .{ .input = "'" ++ letters ++ "'", .want = &letters, .pieces = 1 },
        .{ .input = "|-\n  " ++ letters ++ "\n  # " ++ letters, .want = letters ++ "\n# " ++ letters, .pieces = 3 },
        .{ .input = "https://example.com/a?b=[c]", .want = "https://example.com/a?b=[c]", .pieces = 6 },
    }) |case| {
        var counts: work.Counts = .{};
        work.observe(&counts);
        defer work.observe(null);
        var parsed = try yaml.parse([]const u8, gpa, case.input, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(case.want, parsed.value);
        try std.testing.expectEqual(case.pieces, counts.scalar_pieces);
    }
}

test "every byte ends a run of a scalar's text where it did a character" {
    // Each byte at each place in and past a vector of plain letters.
    var text: [40]u8 = undefined;
    for (1..0x80) |b| for ([_]usize{ 1, 15, 16, 17, 38 }) |at| {
        text = @splat('a');
        text[at] = @intCast(b);
        const printable = (b >= 0x20 and b != 0x7f) or b == '\t';
        // In a double-quoted scalar what is printable is itself but a quote and
        // a backslash, which are not whole here, and a line break folds.
        const input = try std.mem.concat(gpa, u8, &.{ "\"", &text, "\"" });
        defer gpa.free(input);
        if (yaml.parse([]const u8, gpa, input, .{})) |parsed_| {
            var parsed = parsed_;
            defer parsed.deinit();
            if (b != '\n' and b != '\r') {
                try std.testing.expect(printable and b != '"');
                if (b != '\\') try std.testing.expectEqualStrings(&text, parsed.value);
            }
        } else |_| try std.testing.expect(!printable or b == '"' or b == '\\');
        if (!printable) continue;
        const literal = try std.mem.concat(gpa, u8, &.{ "|-\n ", &text });
        defer gpa.free(literal);
        var parsed = try yaml.parse([]const u8, gpa, literal, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(&text, parsed.value);
    };
}

/// A writer with no room of its own, which counts what it is given.
const Pieces = struct {
    writer: std.Io.Writer = .{ .buffer = &.{}, .vtable = &.{ .drain = drain } },
    calls: usize = 0,
    bytes: u64 = 0,

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Pieces = @alignCast(@fieldParentPtr("writer", w));
        const n = std.Io.Writer.countSplat(data, splat);
        self.calls += 1;
        self.bytes += n;
        return n;
    }
};

fn quotedAsLongAsSaid(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    // Whole characters of every kind, those escaped among them.
    var value: std.ArrayList(u8) = .empty;
    for (0..gen.intRange(s, usize, 0, 12)) |_| {
        const odd = [_][]const u8{ "\"", "\\", "\n", "\t", "\r", "\x00", "\x01", "\x1f", "\x7f", "\u{80}", "\u{85}", "\u{a0}", "\u{2028}", "\u{2029}", "\u{feff}", "\u{ffff}", "\u{1f600}", "a run of plain ASCII" };
        try value.appendSlice(case.gpa, if (gen.boolean(s)) odd[gen.intRange(s, usize, 0, odd.len - 1)] else try gen.string(s, case.gpa, .{ .max_len = 24 }));
    }
    var out: Pieces = .{};
    try Encoder.quote(&out.writer, value.items);
    try std.testing.expectEqual(out.bytes, Encoder.quotedLength(value.items));
    // And it reads back.
    var sink: std.Io.Writer.Allocating = .init(case.gpa);
    try Encoder.quote(&sink.writer, value.items);
    try std.testing.expectEqualStrings(value.items, try yaml.parseLeaky([]const u8, case.gpa, sink.written(), .{}));
}

test "an escaped line break joins its lines, and each empty line after it is a line feed" {
    const cases = [_][2][]const u8{
        .{ "\"a\\\nb\"", "ab" },
        .{ "\"a\\\n  \\ b\"", "a b" },
        .{ "\"a\\\n\nb\"", "a\nb" },
        .{ "\"a\\\n\n  \n  b\"", "a\n\nb" },
        .{ "\"a\\\r\n\r\nb\"", "a\nb" },
        .{ "\"a\\\n\n\"", "a\n" },
        // Not escaped, the first break is the fold.
        .{ "\"a\n\nb\"", "a\nb" },
    };
    for (cases) |case| {
        var parsed = try yaml.parse([]const u8, gpa, case[0], .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(case[1], parsed.value);
    }
}

test "a double-quoted string is as long as it is said to be, and written in the pieces between its escapes" {
    try shakedown.check(gpa, {}, quotedAsLongAsSaid, .{ .cases = 2000 });
    const letters: [4096]u8 = @splat('a');
    var out: Pieces = .{};
    try Encoder.quote(&out.writer, &letters);
    // The quotes, and the text between them.
    try std.testing.expectEqual(3, out.calls);
    out.calls = 0;
    try Encoder.quote(&out.writer, letters ++ "\n" ++ letters);
    try std.testing.expectEqual(5, out.calls);
}

test "whether a record's field name is plain is asked once, when it is compiled" {
    const Record = struct { id: u32 = 1, port: u16 = 2, true: u8 = 3, @"a: b": u8 = 4, @"x,y": u8 = 5 };
    var counts: work.Counts = .{};
    work.observe(&counts);
    defer work.observe(null);
    const records: [100]Record = @splat(.{});
    const text = try written(@as([]const Record, &records));
    defer gpa.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "- id: 1\n  port: 2\n  \"true\": 3\n  \"a: b\": 4\n  x,y: 5\n"));
    // The two that are quoted alone.
    try std.testing.expectEqual(2 * records.len, counts.plain_checks);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try yaml.write(&out.writer, Record{}, .{ .flow = true });
    try std.testing.expectEqualStrings("{id: 1, port: 2, \"true\": 3, \"a: b\": 4, \"x,y\": 5}", out.written());
}

test "mappings are the same in any order, and two in one order are compared in one pass" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const n = 200_000;
    const entries = try a.alloc(yaml.Entry, n);
    for (entries, 0..) |*e, i| e.* = .{ .key = .{ .integer = i }, .value = .null };
    const one: Value = .{ .mapping = entries };
    try std.testing.expect(one.eql(.{ .mapping = try a.dupe(yaml.Entry, entries) }));
    const few = entries[0..3];
    try std.testing.expect((Value{ .mapping = few }).eql(.{ .mapping = &.{ few[2], few[1], few[0] } }));
    try std.testing.expect(!(Value{ .mapping = few }).eql(.{ .mapping = entries[1..4] }));
}

test "yes, no, on and off are a boolean where the type is one, and text anywhere else" {
    // The bool type of YAML 1.1 (yaml.org/type/bool.html) without its y and n.
    const Flags = struct { flags: []const bool };
    var flags = try yaml.parse(Flags, gpa, "flags: [yes, Yes, YES, on, On, ON, no, No, NO, off, Off, OFF, true, FALSE]", .{});
    defer flags.deinit();
    try std.testing.expectEqualSlices(bool, &.{ true, true, true, true, true, true, false, false, false, false, false, false, true, false }, flags.value.flags);
    for ([_][]const u8{ "y", "n", "yEs", "\"yes\"", "'on'", "!!str no", "1" }) |spelled| {
        const input = try gpa.print("v: {s}", .{spelled});
        defer gpa.free(input);
        errdefer std.debug.print("{s}\n", .{input});
        try std.testing.expectError(error.UnexpectedType, yaml.parse(struct { v: bool }, gpa, input, .{}));
    }
    // Norway stays a country.
    var country = try yaml.parse(struct { country: []const u8 }, gpa, "country: NO", .{});
    defer country.deinit();
    try std.testing.expectEqualStrings("NO", country.value.country);
}

test "text that is a boolean where one is asked for is written quoted, and read back as text" {
    const Setting = union(enum) {
        on: bool,
        text: []const u8,
        pub const strand = .{ .untagged = true };
    };
    const settings = [_]Setting{ .{ .text = "yes" }, .{ .text = "NO" }, .{ .text = "Off" }, .{ .text = "y" }, .{ .text = "only" }, .{ .on = true } };
    const out = try written(@as([]const Setting, &settings));
    defer gpa.free(out);
    try std.testing.expectEqualStrings("- \"yes\"\n- \"NO\"\n- \"Off\"\n- y\n- only\n- true\n", out);
    var back = try yaml.parse([]const Setting, gpa, out, .{});
    defer back.deinit();
    try std.testing.expectEqualDeep(@as([]const Setting, &settings), back.value);
}

/// `input` read with its merge keys and written again as flow YAML.
fn merged(input: []const u8) ![]u8 {
    var value = try yaml.parse(Value, gpa, input, .{ .merge_keys = true });
    defer value.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try yaml.write(&out.writer, value.value, .{ .flow = true });
    return out.toOwnedSlice();
}

test "a merge key gives a mapping the members it lacks" {
    // The example of yaml.org/type/merge.html: each of the last four is the same mapping.
    const example =
        \\- &CENTER { x: 1, y: 2 }
        \\- &LEFT { x: 0, y: 2 }
        \\- &BIG { r: 10 }
        \\- &SMALL { r: 1 }
        \\- { x: 1, y: 2, r: 10, label: center/big }
        \\- { <<: *CENTER, r: 10, label: center/big }
        \\- { <<: [ *CENTER, *BIG ], label: center/big }
        \\- { <<: [ *BIG, *LEFT, *SMALL ], x: 1, label: center/big }
    ;
    const Shape = struct { x: ?u8 = null, y: ?u8 = null, r: ?u8 = null, label: []const u8 = "" };
    var shapes = try yaml.parse([]const Shape, gpa, example, .{ .merge_keys = true });
    defer shapes.deinit();
    for (shapes.value[4..]) |shape| try std.testing.expectEqualDeep(Shape{ .x = 1, .y = 2, .r = 10, .label = "center/big" }, shape);

    const cases = [_][2][]const u8{
        // Its own keys first, wherever the `<<` is, then what is merged; a key is one by its value.
        .{ "base: &b {a: 1, 0x2: two}\nuse: {c: 3, <<: *b, 2: own}", "{base: {a: 1, 2: two}, use: {c: 3, 2: own, a: 1}}" },
        // What a merged mapping merged itself is its own.
        .{ "- &a {x: 1}\n- &b {<<: *a, y: 2}\n- {<<: *b, z: 3}", "[{x: 1}, {y: 2, x: 1}, {z: 3, y: 2, x: 1}]" },
        // A mapping written in place, an empty one, and none left over.
        .{ "{<<: {a: [1, {b: 2}]}, c: 3}", "{c: 3, a: [1, {b: 2}]}" },
        .{ "- {<<: {}, c: 3}\n- {<<: {}}\n- {<<: []}", "[{c: 3}, {}, {}]" },
        // Quoted or tagged a string it is a key, and an alias of one that merged is its text.
        .{ "{\"<<\": 1, a: {!!str <<: 2}, b: {&k <<: {c: 3}}, d: *k}", "{\"<<\": 1, a: {\"<<\": 2}, b: {c: 3}, d: \"<<\"}" },
        // A string `<<` is a member beside the `<<` that merges, its own or a merged one.
        .{ "- &a {\"<<\": 1, x: 2}\n- {<<: *a, y: 3}\n- {<<: *a, \"<<\": 4}\n- {'<<': 5, <<: {x: 6}}", "[{\"<<\": 1, x: 2}, {y: 3, \"<<\": 1, x: 2}, {\"<<\": 4, x: 2}, {\"<<\": 5, x: 6}]" },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const text = try merged(case[0]);
        defer gpa.free(text);
        try std.testing.expectEqualStrings(case[1], text);
    }
    // Without the option it is a key, as YAML 1.2 has it.
    var value = try yaml.parse(Value, gpa, cases[1][0], .{});
    defer value.deinit();
    try std.testing.expectEqual(1, value.value.sequence[1].field("<<").?.field("x").?.integer);
}

test "what is merged is a union's and an unknown field's as if it were written there" {
    const Step = union(enum) {
        run: struct { cmd: []const u8, dir: []const u8 },
        wait: struct { seconds: u8 },
        pub const strand = .{ .tag = "kind" };
    };
    const input = "- &r {kind: run, dir: /src, cmd: make}\n- {<<: *r, cmd: test}\n- {cmd: lint, <<: [*r]}\n";
    var steps = try yaml.parse([]const Step, gpa, input, .{ .merge_keys = true });
    defer steps.deinit();
    try std.testing.expectEqualStrings("test", steps.value[1].run.cmd);
    try std.testing.expectEqualStrings("/src", steps.value[2].run.dir);
    try std.testing.expectError(error.UnknownField, yaml.parse([]const Step, gpa, "- {kind: wait, seconds: 1}\n- {<<: {kind: wait, cmd: x}, seconds: 1}", .{ .merge_keys = true }));
}

test "a merge key names mappings, once, and what it makes is held to the limits" {
    for ([_]struct { []const u8, anyerror }{
        .{ "{<<: 1}", error.UnexpectedType },
        .{ "{<<: }", error.UnexpectedType },
        .{ "{<<: [{a: 1}, 2]}", error.UnexpectedType },
        .{ "{<<: {a: 1}, <<: {b: 1}}", error.DuplicateField },
        .{ "{<<: {a: 1}, '<<': 1, \"<<\": 2}", error.DuplicateField },
        // Inside the mapping it names, which would hold itself.
        .{ "&a {<<: *a}", error.SyntaxError },
        .{ "&a {b: {<<: *a}}", error.SyntaxError },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try std.testing.expectError(case[1], yaml.parse(Value, gpa, case[0], .{ .merge_keys = true }));
    }
    // A hundred members merged a hundred times: ten thousand from two thousand bytes.
    var input: std.Io.Writer.Allocating = .init(gpa);
    defer input.deinit();
    try input.writer.writeAll("- &a {");
    for (0..100) |i| try input.writer.print("k{d}: 1, ", .{i});
    try input.writer.writeAll("}\n");
    for (0..100) |_| try input.writer.writeAll("- {<<: *a}\n");
    var all = try yaml.parse(Value, gpa, input.written(), .{ .merge_keys = true });
    defer all.deinit();
    try std.testing.expectEqual(100, all.value.sequence[100].mapping.len);
    try std.testing.expectError(error.ItemLimit, yaml.parse(Value, gpa, input.written(), .{ .merge_keys = true, .limits = .{ .items = 10_000 } }));
    try std.testing.expectError(error.ItemLimit, yaml.parse(Value, gpa, "{<<: {a: 1, b: 2}, c: 3}", .{ .merge_keys = true, .limits = .{ .container_items = 2 } }));
    try std.testing.expectError(error.AllocationLimit, yaml.parse(Value, gpa, input.written(), .{ .merge_keys = true, .limits = .{ .allocation_bytes = .fromRaw(100_000) } }));
}

test "memory that runs out while members are merged leaves nothing" {
    const Sweep = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var value = try yaml.parse(Value, allocator, "- &a {x: 1, y: [2]}\n- {<<: [*a, {z: 3}], w: 4}", .{ .merge_keys = true });
            defer value.deinit();
            try std.testing.expectEqual(4, value.value.sequence[1].mapping.len);
        }
    };
    try std.testing.checkAllAllocationFailures(gpa, Sweep.run, .{});
}

test "a string of several lines is written as a block of them where a block reads back as it" {
    const Doc = struct {
        clip: []const u8 = "one\ntwo\n",
        strip: []const u8 = "one\n\ntwo",
        keep: []const u8 = "one\n\n\n",
        indented: []const u8 = "\n  - a\n b: # c\n",
        list: []const []const u8 = &.{ "a\nb", "---\n...\n\u{e9}\tx" },
        // A line that ends in a blank, a break that is not a line feed, a control character, no text, a tab first.
        quoted: []const []const u8 = &.{ "a \nb", "a\nb\t", "a\r\nb", "a\nb\u{85}", "a\n\x07", "\n\n", "\n\ta" },
        last: u8 = 1,
    };
    const out = try written(Doc{});
    defer gpa.free(out);
    try std.testing.expectEqualStrings(
        \\clip: |
        \\  one
        \\  two
        \\strip: |-
        \\  one
        \\
        \\  two
        \\keep: |+
        \\  one
        \\
        \\
        \\indented: |2
        \\
        \\    - a
        \\   b: # c
        \\list:
        \\  - |-
        \\    a
        \\    b
        \\  - |-
        \\    ---
        \\    ...
    ++ "\n    \u{e9}\tx\n" ++
        \\quoted:
        \\  - "a \nb"
        \\  - "a\nb\t"
        \\  - "a\r\nb"
        \\  - "a\nb\N"
        \\  - "a\n\x07"
        \\  - "\n\n"
        \\  - "\n\ta"
        \\last: 1
        \\
    , out);
    var back = try yaml.parse(Doc, gpa, out, .{});
    defer back.deinit();
    try std.testing.expectEqualDeep(Doc{}, back.value);

    // At the root, where no digit says what the indentation is; and as a key, which is one line.
    for ([_][2][]const u8{ .{ "a\n\nb\n\n", "|+\n  a\n\n  b\n\n" }, .{ " a\nb", "\" a\\nb\"\n" } }) |case| {
        const root = try written(case[0]);
        defer gpa.free(root);
        try std.testing.expectEqualStrings(case[1], root);
        var again = try yaml.parse([]const u8, gpa, root, .{});
        defer again.deinit();
        try std.testing.expectEqualStrings(case[0], again.value);
    }
    const keyed = try written(core.Pairs([]const u8, []const u8){ .items = &.{.{ .key = "a\nb", .value = "c\nd" }} });
    defer gpa.free(keyed);
    try std.testing.expectEqualStrings("\"a\\nb\": |-\n  c\n  d\n", keyed);

    // On one line where that is asked for, or where everything is.
    var line: std.Io.Writer.Allocating = .init(gpa);
    defer line.deinit();
    try yaml.write(&line.writer, .{ .a = "b\nc" }, .{ .block_text = false });
    try yaml.write(&line.writer, .{ .a = "b\nc" }, .{ .flow = true });
    try std.testing.expectEqualStrings("a: \"b\\nc\"\n{a: \"b\\nc\"}", line.written());
}

test "text of lines and blanks is the same text read back, wherever it stands" {
    // Every string of up to five of these is a root, a value, an entry and one before another.
    const pieces = [_]u8{ 'a', '\n', ' ', '\t', '#' };
    var buffer: [5]u8 = undefined;
    for (1..buffer.len + 1) |len| {
        var n: usize = 0;
        const all = std.math.pow(usize, pieces.len, len);
        while (n < all) : (n += 1) {
            var rest = n;
            for (buffer[0..len]) |*b| {
                b.* = pieces[rest % pieces.len];
                rest /= pieces.len;
            }
            const text: []const u8 = buffer[0..len];
            if (std.mem.findScalar(u8, text, '\n') == null) continue;
            var memory: [4096]u8 = undefined;
            var out: std.Io.Writer = .fixed(&memory);
            try yaml.writeStream(&out, &[_][]const u8{ text, text }, .{});
            var stream = try yaml.parseStream([]const u8, gpa, out.buffered(), .{});
            defer stream.deinit();
            for (stream.value) |back| try std.testing.expectEqualStrings(text, back);
            const Holder = struct { a: []const u8, b: []const []const u8, c: []const struct { d: []const u8 } };
            out = .fixed(&memory);
            const value: Holder = .{ .a = text, .b = &.{ text, text }, .c = &.{ .{ .d = text }, .{ .d = text } } };
            try yaml.write(&out, value, .{});
            var held = try yaml.parse(Holder, gpa, out.buffered(), .{});
            defer held.deinit();
            try std.testing.expectEqualDeep(value, held.value);
        }
    }
}
