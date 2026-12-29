//! `json.schema`: what is derived for each shape, and a property holding
//! every value strand writes for a type to the schema derived for it.
const std = @import("std");
const aegis = @import("aegis");
const shake = @import("shakedown");
const json = @import("json.zig");
const checker = @import("testing/json_schema.zig");

const testing = std.testing;
const schema = json.schema;

fn expectSchema(comptime T: type, comptime options: schema.Options, expected: []const u8) !void {
    try testing.expectEqualStrings(expected, comptime schema.of(T, options));
}

const bare: schema.Options = .{ .dialect = false };

test "scalars: booleans, integers with their width's bounds, numbers, text" {
    try expectSchema(bool, bare, "{\"type\":\"boolean\"}");
    try expectSchema(u8, bare, "{\"type\":\"integer\",\"minimum\":0,\"maximum\":255}");
    try expectSchema(i64, bare, "{\"type\":\"integer\",\"minimum\":-9223372036854775808,\"maximum\":9223372036854775807}");
    try expectSchema(f64, bare, "{\"type\":\"number\"}");
    try expectSchema([]const u8, bare, "{\"type\":\"string\"}");
    try expectSchema(?[]const u8, bare, "{\"type\":[\"string\",\"null\"]}");
    try expectSchema(enum { low, high }, bare, "{\"type\":\"string\",\"enum\":[\"low\",\"high\"]}");
}

test "the root names its dialect" {
    try expectSchema(bool, .{}, "{\"$schema\":\"https://json-schema.org/draft/2020-12/schema\",\"type\":\"boolean\"}");
}

const Search = struct {
    query: []const u8,
    limit: u16 = 10,
    language: ?Language = null,
    tags: []const []const u8 = &.{},

    const Language = enum { zig, rust };
    pub const strand = .{
        .description = "Search the index",
        .fields = .{
            .query = .{ .description = "What to look for" },
            .limit = .{ .range = .{ .min = 1, .max = 100 } },
        },
    };
};

test "a record: its fields as properties, the ones without a default required, nothing else taken" {
    try expectSchema(Search, bare, "{\"type\":\"object\",\"description\":\"Search the index\",\"properties\":{" ++
        "\"query\":{\"type\":\"string\",\"description\":\"What to look for\"}," ++
        "\"limit\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":100}," ++
        "\"language\":{\"anyOf\":[{\"type\":\"string\",\"enum\":[\"zig\",\"rust\"]},{\"type\":\"null\"}]}," ++
        "\"tags\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}}," ++
        "\"required\":[\"query\"],\"additionalProperties\":false}");
}

test "written, every field that is always written is required; ignoring unknown fields opens the object" {
    try expectSchema(Search, .{ .dialect = false, .direction = .encode }, "{\"type\":\"object\",\"description\":\"Search the index\",\"properties\":{" ++
        "\"query\":{\"type\":\"string\",\"description\":\"What to look for\"}," ++
        "\"limit\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":100}," ++
        "\"language\":{\"anyOf\":[{\"type\":\"string\",\"enum\":[\"zig\",\"rust\"]},{\"type\":\"null\"}]}," ++
        "\"tags\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}}," ++
        "\"required\":[\"query\",\"limit\",\"tags\"],\"additionalProperties\":false}");
    const Point = struct { x: i8 };
    try expectSchema(Point, .{ .dialect = false, .ignore_unknown_fields = true }, "{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"integer\",\"minimum\":-128,\"maximum\":127}},\"required\":[\"x\"]}");
}

const Renamed = struct {
    user_name: []const u8,
    pub const strand = .{ .rename_all = .camel_case, .fields = .{ .user_name = .{ .aliases = &.{"login"} } } };
};

test "names as written: casing, and aliases read but never written" {
    try expectSchema(Renamed, bare, "{\"type\":\"object\",\"properties\":{\"userName\":{\"type\":\"string\"},\"login\":{\"type\":\"string\"}},\"allOf\":[{\"anyOf\":[{\"required\":[\"userName\"]},{\"required\":[\"login\"]}]}],\"additionalProperties\":false}");
    try expectSchema(Renamed, .{ .dialect = false, .direction = .encode }, "{\"type\":\"object\",\"properties\":{\"userName\":{\"type\":\"string\"}},\"required\":[\"userName\"],\"additionalProperties\":false}");
}

test "arrays, tuples and nothing" {
    try expectSchema([3]u8, bare, "{\"type\":\"array\",\"items\":{\"type\":\"integer\",\"minimum\":0,\"maximum\":255},\"minItems\":3,\"maxItems\":3}");
    try expectSchema(struct { bool, []const u8 }, bare, "{\"type\":\"array\",\"prefixItems\":[{\"type\":\"boolean\"},{\"type\":\"string\"}],\"items\":false,\"minItems\":2,\"maxItems\":2}");
    try expectSchema(void, bare, "{\"type\":\"object\",\"maxProperties\":0}");
}

const Shape = union(enum) {
    circle: struct { radius: f32 },
    dot,
};
const Tagged = union(enum) {
    circle: struct { radius: f32 },
    dot,
    pub const strand = .{ .tag = "kind" };
};
/// Unions with an arm for any tag the others do not have.
const Open = union(enum) {
    circle: struct { radius: f32 },
    dot,
    unknown,
    pub const strand = .{ .other = "unknown" };
};
const OpenTagged = union(enum) {
    circle: struct { radius: f32 },
    dot,
    unknown,
    pub const strand = .{ .tag = "kind", .other = "unknown", .variants = .{ .dot = .{ .aliases = &.{"point"} } } };
};
const OpenAdjacent = union(enum) {
    count: u8,
    dot,
    unknown,
    pub const strand = .{ .tag = "t", .content = "c", .other = "unknown" };
};
const Adjacent = union(enum) {
    count: u8,
    pub const strand = .{ .tag = "t", .content = "c" };
};

test "unions: external tags by default, internal and adjacent as declared" {
    try expectSchema(Shape, bare, "{\"oneOf\":[" ++
        "{\"type\":\"object\",\"properties\":{\"circle\":{\"type\":\"object\",\"properties\":{\"radius\":{\"type\":\"number\"}},\"required\":[\"radius\"],\"additionalProperties\":false}},\"required\":[\"circle\"],\"additionalProperties\":false}," ++
        "{\"type\":\"object\",\"properties\":{\"dot\":{\"type\":\"object\",\"maxProperties\":0}},\"required\":[\"dot\"],\"additionalProperties\":false}]}");
    try expectSchema(Tagged, bare, "{\"oneOf\":[" ++
        "{\"type\":\"object\",\"properties\":{\"kind\":{\"const\":\"circle\"},\"radius\":{\"type\":\"number\"}},\"required\":[\"kind\",\"radius\"],\"additionalProperties\":false}," ++
        "{\"type\":\"object\",\"properties\":{\"kind\":{\"const\":\"dot\"}},\"required\":[\"kind\"],\"additionalProperties\":false}]}");
    try expectSchema(Adjacent, bare, "{\"oneOf\":[{\"type\":\"object\",\"properties\":{\"t\":{\"const\":\"count\"},\"c\":{\"type\":\"integer\",\"minimum\":0,\"maximum\":255}},\"required\":[\"t\",\"c\"],\"additionalProperties\":false}]}");
}

const Tree = struct {
    name: []const u8,
    children: []const Tree = &.{},
};
const Forest = struct { trees: []const Tree };

test "a type that holds itself is written once and referred to" {
    try expectSchema(Tree, bare, "{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\"},\"children\":{\"type\":\"array\",\"items\":{\"$ref\":\"#\"}}},\"required\":[\"name\"],\"additionalProperties\":false}");
    try expectSchema(Forest, bare, "{\"type\":\"object\",\"properties\":{\"trees\":{\"type\":\"array\",\"items\":{\"$ref\":\"#/$defs/Tree\"}}},\"required\":[\"trees\"],\"additionalProperties\":false," ++
        "\"$defs\":{\"Tree\":{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\"},\"children\":{\"type\":\"array\",\"items\":{\"$ref\":\"#/$defs/Tree\"}}},\"required\":[\"name\"],\"additionalProperties\":false}}}");
}

const Limits = struct {
    timeout: aegis.units.Duration(.millisecond, u32),
    retries: aegis.int.Ranged(u8, 1, 5),
    payload: json.Raw = .null,
    extra: json.Value = .null_value,
};

test "aegis scalars as what they hold; Raw and Value admit anything" {
    try expectSchema(Limits, bare, "{\"type\":\"object\",\"properties\":{\"timeout\":{\"type\":\"string\"},\"retries\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":5},\"payload\":true,\"extra\":true},\"required\":[\"timeout\",\"retries\"],\"additionalProperties\":false}");
}

test "the derived schema is JSON" {
    inline for (.{ Search, Renamed, Shape, Tagged, Adjacent, Tree, Forest, Limits, Call, json.Raw, json.Value, ?json.Raw, Nothing }) |T| {
        var parsed = try json.parse(json.Value, testing.allocator, comptime schema.of(T, .{}), .{});
        defer parsed.deinit();
    }
}

/// Fields with descriptions, of types whose schemas are no object or say their own.
const Call = struct {
    args: json.Raw,
    meta: ?json.Value = null,
    search: Search,
    never: Nothing = .{},
    pub const strand = .{ .fields = .{
        .args = .{ .description = "The arguments" },
        .meta = .{ .description = "Anything" },
        .search = .{ .description = "The search made" },
        .never = .{ .description = "Not given" },
    } };
};
const Nothing = struct {
    pub const strand_json_schema = " false ";
};

test "a description goes with a schema that is a word, and around one that has its own" {
    try expectSchema(json.Raw, bare, "true");
    try expectSchema(json.Raw, .{}, "{\"$schema\":\"https://json-schema.org/draft/2020-12/schema\"}");
    const text = comptime schema.of(Call, bare);
    for ([_][]const u8{
        "\"args\":{\"description\":\"The arguments\"}",
        "\"meta\":{\"description\":\"Anything\"}",
        "\"search\":{\"description\":\"The search made\",\"allOf\":[{\"type\":\"object\",\"description\":\"Search the index\",",
        "\"never\":{\"not\":{},\"description\":\"Not given\"}",
    }) |part| try testing.expect(std.mem.find(u8, text, part) != null);
}

/// A number written as its hexadecimal digits.
const HexDigits = struct {
    pub const strand_json_schema = "{\"type\":\"string\",\"pattern\":\"^[0-9a-f]+$\"}";
};

test "a field with a codec has the codec's schema, with its description and whatever its range" {
    const Coded = struct {
        id: u32,
        size: u32,
        pub const strand = .{ .fields = .{
            .id = .{ .codec = HexDigits, .description = "Which one" },
            .size = .{ .codec = HexDigits, .range = .{ .min = 1, .max = 9 } },
        } };
    };
    try expectSchema(Coded, bare, "{\"type\":\"object\",\"properties\":{\"id\":{\"type\":\"string\",\"pattern\":\"^[0-9a-f]+$\",\"description\":\"Which one\"},\"size\":{\"type\":\"string\",\"pattern\":\"^[0-9a-f]+$\"}},\"required\":[\"id\",\"size\"],\"additionalProperties\":false}");
}

/// `T` reads `document`, or refuses it, as the schema of what it reads says.
fn agree(comptime T: type, document: []const u8, accepted: bool) !void {
    try agreeUnder(T, false, document, accepted);
}
/// `agree`, with unknown fields ignored or not.
fn agreeUnder(comptime T: type, comptime ignore: bool, document: []const u8, accepted: bool) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    errdefer std.debug.print("{s} as {s}\n", .{ document, @typeName(T) });
    const root = try json.parseLeaky(json.Value, a, comptime schema.of(T, .{ .ignore_unknown_fields = ignore }), .{});
    const instance = try json.parseLeaky(json.Value, a, document, .{});
    const read = if (json.parseLeaky(T, a, document, .{ .ignore_unknown_fields = ignore })) |_| true else |_| false;
    const matched = if (checker.check(root, root, instance)) |_| true else |err| if (err == error.Mismatch) false else return err;
    try testing.expectEqual(accepted, read);
    try testing.expectEqual(accepted, matched);
}

test "a union with an arm for any other tag: one arm's schema is matched by what one arm reads" {
    const Kept = union(enum) {
        text: struct { s: []const u8 },
        ping,
        unknown: json.Raw,
        pub const strand = .{ .tag = "type", .other = "unknown" };
    };
    try agree(Kept, "{\"type\":\"ping\"}", true);
    try agree(Kept, "{\"type\":\"text\",\"s\":\"x\"}", true);
    try agree(Kept, "{\"type\":\"new\",\"x\":[1]}", true);
    try agree(Kept, "{\"type\":\"text\"}", false);
    try agree(Kept, "{\"type\":1}", false);
    try agree(Kept, "{\"x\":1}", false);
    try agree(OpenTagged, "{\"kind\":\"point\"}", true);

    try agree(Open, "{\"dot\":{}}", true);
    try agree(Open, "{\"new\":[1]}", true);
    try agree(Open, "{\"circle\":{}}", false);
    try agree(Open, "{}", false);

    try agree(OpenAdjacent, "{\"t\":\"count\",\"c\":1}", true);
    try agree(OpenAdjacent, "{\"t\":\"dot\",\"c\":{}}", true);
    try agree(OpenAdjacent, "{\"t\":\"dot\"}", false);
    try agree(OpenAdjacent, "{\"t\":\"new\",\"c\":[1]}", true);
    try agree(OpenAdjacent, "{\"t\":\"new\"}", true);
    try agree(OpenAdjacent, "{\"t\":\"new\",\"x\":1}", false);
}

test "a member beside a union's tag and content is the schema's where it is the reader's" {
    const Strict = union(enum) {
        count: u8,
        unknown,
        pub const strand = .{ .tag = "t", .content = "c", .other = "unknown", .unknown_fields = .reject };
    };
    for ([_][]const u8{ "{\"t\":\"count\",\"c\":1,\"x\":2}", "{\"t\":\"new\",\"c\":1,\"x\":2}" }) |document| {
        try agreeUnder(OpenAdjacent, true, document, true);
        try agreeUnder(OpenAdjacent, false, document, false);
        try agreeUnder(Strict, true, document, false);
    }
    try agreeUnder(Tagged, true, "{\"kind\":\"dot\",\"x\":2}", true);
    try agreeUnder(Tagged, false, "{\"kind\":\"dot\",\"x\":2}", false);
}

test "a field that is passed over when it is read may be anything" {
    const Stamped = struct {
        id: u32,
        size: u8 = 0,
        pub const strand = .{ .fields = .{ .size = .{ .skip_decode = true, .description = "Set by the store" } } };
    };
    try expectSchema(Stamped, bare, "{\"type\":\"object\",\"properties\":{\"id\":{\"type\":\"integer\",\"minimum\":0,\"maximum\":4294967295},\"size\":{\"description\":\"Set by the store\"}},\"required\":[\"id\"],\"additionalProperties\":false}");
    try agree(Stamped, "{\"id\":1}", true);
    try agree(Stamped, "{\"id\":1,\"size\":\"large\"}", true);
    try agree(Stamped, "{\"id\":1,\"width\":1}", false);
}

test "an enum constant is read by each of its names and written by one" {
    const Kind = enum {
        log,
        metric,
        pub const strand = .{ .variants = .{ .log = .{ .aliases = &.{"journal"} } } };
    };
    const Line = struct {
        comptime kind: Kind = .log,
        seq: u32,
    };
    try agree(Line, "{\"kind\":\"log\",\"seq\":1}", true);
    try agree(Line, "{\"kind\":\"journal\",\"seq\":1}", true);
    try agree(Line, "{\"kind\":\"metric\",\"seq\":1}", false);
    try expectSchema(Line, .{ .dialect = false, .direction = .encode }, "{\"type\":\"object\",\"properties\":{\"kind\":{\"const\":\"log\"},\"seq\":{\"type\":\"integer\",\"minimum\":0,\"maximum\":4294967295}},\"required\":[\"kind\",\"seq\"],\"additionalProperties\":false}");
}

test "a tuple's constant is an element with its one value, read as it is written" {
    const Kind = enum {
        log,
        metric,
        pub const strand = .{ .variants = .{ .log = .{ .aliases = &.{"journal"} } } };
    };
    const Line = struct { comptime Kind = .log, bool, comptime u8 = 3 };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try json.write(&out.writer, Line{ .log, true, 3 }, .{});
    try testing.expectEqualStrings("[\"log\",true,3]", out.written());
    try agree(Line, out.written(), true);
    try agree(Line, "[\"journal\",false,3]", true);
    try agree(Line, "[\"metric\",true,3]", false);
    try agree(Line, "[\"log\",true,4]", false);
    try agree(Line, "[true]", false);
    var back = try json.parse(Line, testing.allocator, out.written(), .{});
    defer back.deinit();
    try testing.expectEqual(true, back.value[1]);
}

test "a range that is open at an end has no bound there" {
    const infinity = std.math.inf(f64);
    const Weights = struct {
        least: f64,
        most: f32,
        any: f64,
        both: f64,
        pub const strand = .{ .fields = .{
            .least = .{ .range = .{ .min = 0, .max = infinity } },
            .most = .{ .range = .{ .min = -std.math.inf(f32), .max = 1.5 } },
            .any = .{ .range = .{ .min = -infinity, .max = infinity } },
            .both = .{ .range = .{ .min = -1, .max = 1 } },
        } };
    };
    try expectSchema(Weights, bare, "{\"type\":\"object\",\"properties\":{" ++
        "\"least\":{\"type\":\"number\",\"minimum\":0}," ++
        "\"most\":{\"type\":\"number\",\"maximum\":1.5}," ++
        "\"any\":{\"type\":\"number\"}," ++
        "\"both\":{\"type\":\"number\",\"minimum\":-1,\"maximum\":1}}," ++
        "\"required\":[\"least\",\"most\",\"any\",\"both\"],\"additionalProperties\":false}");
    try agree(Weights, "{\"least\":0,\"most\":1.5,\"any\":-1e300,\"both\":1}", true);
    try agree(Weights, "{\"least\":-1,\"most\":1.5,\"any\":0,\"both\":1}", false);
    try agree(Weights, "{\"least\":0,\"most\":2,\"any\":0,\"both\":1}", false);
}

/// Every value strand writes for `T` matches both schemas derived for it:
/// what is written, and what is read (what is written is read back).
fn written(comptime T: type) fn (void, *shake.Case) anyerror!void {
    return struct {
        fn body(_: void, c: *shake.Case) anyerror!void {
            const value = try shake.gen.any(c.source, T, c.gpa);
            var out: std.Io.Writer.Allocating = .init(c.gpa);
            json.write(&out.writer, value, .{}) catch |err| switch (err) {
                // Values JSON cannot hold: bytes that are not UTF-8, NaN.
                error.InvalidUtf8, error.UnsupportedValue, error.NumberOutOfRange => return,
                else => return err,
            };
            const instance = try json.parseLeaky(json.Value, c.gpa, out.written(), .{});
            inline for (.{ schema.Direction.encode, schema.Direction.decode }) |direction| {
                const text = comptime schema.of(T, .{ .direction = direction });
                const root = try json.parseLeaky(json.Value, c.gpa, text, .{});
                checker.check(root, root, instance) catch |err| {
                    c.note("{t}: {s} against {s}", .{ direction, out.written(), text });
                    return err;
                };
            }
        }
    }.body;
}

test "fuzz: every value written for a type matches the schema derived for it" {
    inline for (.{ Search, Shape, Tagged, Adjacent, Tree, Forest, Open, OpenTagged, OpenAdjacent, struct { bool, ?i32, [2]f64 } }) |T| {
        try shake.check(testing.allocator, {}, written(T), .{ .cases = 300 });
    }
}

test "what the schema refuses, the parser refuses" {
    const text = comptime schema.of(Search, .{});
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try json.parseLeaky(json.Value, a, text, .{});
    for ([_][]const u8{ "{}", "{\"query\":1}", "{\"query\":\"x\",\"other\":1}", "{\"query\":\"x\",\"limit\":0}", "{\"query\":\"x\",\"language\":\"go\"}" }) |bad| {
        const instance = try json.parseLeaky(json.Value, a, bad, .{});
        try testing.expectError(error.Mismatch, checker.check(s, s, instance));
        if (json.parseLeaky(Search, a, bad, .{})) |_| return error.TestUnexpectedResult else |_| {}
    }
}

test "a comptime field is a member with its one value: always written, read where it is there" {
    const Document = struct { comptime fmt: u32 = 1, comptime kind: enum { log } = .log, seq: u64 };
    try expectSchema(Document, bare, "{\"type\":\"object\",\"properties\":{\"fmt\":{\"const\":1},\"kind\":{\"const\":\"log\"},\"seq\":{\"type\":\"integer\",\"minimum\":0,\"maximum\":18446744073709551615}},\"required\":[\"seq\"],\"additionalProperties\":false}");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.Io.Writer.Allocating = .init(a);
    try json.write(&out.writer, Document{ .seq = 7 }, .{});
    const instance = try json.parseLeaky(json.Value, a, out.written(), .{});
    inline for (.{ schema.Direction.encode, schema.Direction.decode }) |direction| {
        const root = try json.parseLeaky(json.Value, a, comptime schema.of(Document, .{ .direction = direction }), .{});
        try checker.check(root, root, instance);
        try testing.expectEqual(direction == .encode, if (checker.check(root, root, try json.parseLeaky(json.Value, a, "{\"seq\":7}", .{}))) |_| false else |_| true);
    }
    try agree(Document, "{\"seq\":7}", true);
    try agree(Document, "{\"fmt\":2,\"seq\":7}", false);
}
