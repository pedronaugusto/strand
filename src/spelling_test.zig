//! How a value is spelled where not as its type has it (`as`): types by their
//! own `parse` and `format`, in every format.
const std = @import("std");
const almanac = @import("almanac");
const strand = @import("strand.zig");
const formats = @import("testing/formats.zig");

const core = strand.core;
const json = strand.json;
const testing = std.testing;
const gpa = testing.allocator;

/// A type that declares no text form and has a `parse` and a `format`:
/// `3x4`. Its `parse` says no with a null.
const Size = struct {
    width: u16,
    height: u16,

    pub fn parse(text: []const u8) ?Size {
        const cross = std.mem.findScalar(u8, text, 'x') orelse return null;
        return .{
            .width = std.fmt.parseInt(u16, text[0..cross], 10) catch return null,
            .height = std.fmt.parseInt(u16, text[cross + 1 ..], 10) catch return null,
        };
    }
    pub fn format(self: Size, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d}x{d}", .{ self.width, self.height });
    }
};

const Release = struct {
    name: []const u8,
    /// Declares its text form.
    day: almanac.Date,
    ends: ?almanac.Date = null,
    /// std's, which declares nothing.
    version: std.SemanticVersion,
    size: ?Size = null,
    pub const strand = .{ .fields = .{
        .ends = .{ .omit = .null_value },
        .version = .{ .as = .text },
        .size = .{ .as = .text, .omit = .null_value },
    } };
};
fn release() !Release {
    return .{
        .name = "launch",
        .day = try .init(2026, 12, 28),
        .version = .{ .major = 1, .minor = 2, .patch = 3, .pre = "beta.1", .build = "77" },
        .size = .{ .width = 3, .height = 4 },
    };
}

test "a type is its own text in every format" {
    inline for (formats.of_records) |format| try formats.expectRoundTrip(format, try release());
    try formats.expectRoundTrip(strand.csv, @as([]const Release, &.{ try release(), .{ .name = "", .day = try .init(1970, 1, 1), .version = .{ .major = 0, .minor = 1, .patch = 0 } } }));

    // The spelling is the type's `format`, a string of JSON.
    const text = try formats.written(json, gpa, try release());
    defer gpa.free(text);
    try testing.expectEqualStrings(
        \\{"name":"launch","day":"2026-12-28","version":"1.2.3-beta.1+77","size":"3x4"}
    , text);
}

const Tour = struct {
    /// A list's elements, a map's values, an array's and what a pointer
    /// holds are spelled as their field says.
    sizes: []const Size,
    named: core.Pairs([]const u8, Size),
    two: [2]Size,
    days: []const ?almanac.Date,
    pub const strand = .{ .fields = .{
        .sizes = .{ .as = .text },
        .named = .{ .as = .text },
        .two = .{ .as = .text },
    } };
};

test "a spelling goes through lists, maps and optionals to what they hold" {
    const tour: Tour = .{
        .sizes = &.{ .{ .width = 1, .height = 2 }, .{ .width = 5, .height = 6 } },
        .named = .{ .items = &.{.{ .key = "door", .value = .{ .width = 90, .height = 210 } }} },
        .two = .{ .{ .width = 7, .height = 8 }, .{ .width = 9, .height = 0 } },
        .days = &.{try .init(2026, 12, 27)},
    };
    inline for (formats.of_trees) |format| try formats.expectRoundTrip(format, tour);
    const text = try formats.written(json, gpa, tour);
    defer gpa.free(text);
    try testing.expectEqualStrings(
        \\{"sizes":["1x2","5x6"],"named":{"door":"90x210"},"two":["7x8","9x0"],"days":["2026-12-27"]}
    , text);
}

test "what a type's own parse refuses is a syntax error, and a value of another kind the wrong type" {
    const Day = struct { day: almanac.Date };
    const Door = struct {
        size: Size,
        pub const strand = .{ .fields = .{ .size = .{ .as = .text } } };
    };
    const days = [_]struct { []const u8, anyerror }{
        .{ "{\"day\":\"2026-02-30\"}", error.SyntaxError },
        .{ "{\"day\":\"soon\"}", error.SyntaxError },
        .{ "{\"day\":\"\"}", error.SyntaxError },
        .{ "{\"day\":20261228}", error.UnexpectedType },
        .{ "{\"day\":null}", error.UnexpectedType },
        // As its fields, which is what the type would be without its text form.
        .{ "{\"day\":{\"year\":2026,\"month\":12,\"day\":28}}", error.UnexpectedType },
        // Longer than any date: refused before `parse` sees it.
        .{ "{\"day\":\"2026-12-28T00:00:00.000000000000000000000000000000\"}", error.LengthLimit },
    };
    for (days) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try testing.expectError(case[1], json.parse(Day, gpa, case[0], .{}));
    }
    const doors = [_]struct { []const u8, anyerror }{
        .{ "{\"size\":\"3x\"}", error.SyntaxError },
        .{ "{\"size\":\"3x70000\"}", error.SyntaxError },
        .{ "{\"size\":{\"width\":3,\"height\":4}}", error.UnexpectedType },
    };
    for (doors) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try testing.expectError(case[1], json.parse(Door, gpa, case[0], .{}));
    }
    // An escape in the text is read before the type sees it.
    var parsed = try json.parse(Day, gpa, "{\"day\":\"2026\\u002d12-28\"}", .{});
    defer parsed.deinit();
    try testing.expectEqual(try almanac.Date.init(2026, 12, 28), parsed.value.day);
}

test "a date TOML writes as its own is read by a type that spells itself" {
    const Day = struct { day: almanac.Date, at: almanac.DateTime };
    var parsed = try strand.toml.parse(Day, gpa, "day = 2026-12-28\nat = 2026-12-28 07:32:00\n", .{});
    defer parsed.deinit();
    try testing.expectEqual(try almanac.Date.init(2026, 12, 28), parsed.value.day);
    try testing.expectEqual(try almanac.Date.init(2026, 12, 28), parsed.value.at.date);
}

test "a value that points into its text keeps the text: borrowed, or copied from a scratch and for an owned parse" {
    const T = struct {
        version: std.SemanticVersion,
        pub const strand = .{ .fields = .{ .version = .{ .as = .text } } };
    };
    const plain = "{\"version\":\"1.0.0-rc\"}";
    var borrowed = try json.parse(T, gpa, plain, .{});
    defer borrowed.deinit();
    const at = std.mem.find(u8, plain, "rc").?;
    try testing.expect(borrowed.value.version.pre.?.ptr == plain[at..].ptr);

    // The escape is undone in a scratch, which the value may not point into.
    var input = "{\"version\":\"1.0.0\\u002drc\"}".*;
    var owned = try json.parseOwned(T, gpa, &input, .{});
    defer owned.deinit();
    @memset(&input, 'x');
    try testing.expectEqualStrings("rc", owned.value.version.pre.?);

    const Sweep = struct {
        fn parse(allocator: std.mem.Allocator) !void {
            var parsed = try json.parseOwned(T, allocator, plain, .{});
            defer parsed.deinit();
            // A copy is one item, as the text was, and has a text of its own.
            var copy = try core.clone(allocator, parsed.value, .{ .items = 1 });
            defer copy.deinit();
            try testing.expectEqualStrings("rc", copy.value.version.pre.?);
            try testing.expect(copy.value.version.pre.?.ptr != parsed.value.version.pre.?.ptr);
        }
    };
    try testing.checkAllAllocationFailures(gpa, Sweep.parse, .{});
}

/// Text of any length.
const Long = struct {
    len: usize,
    pub fn format(self: Long, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.splatByteAll('a', self.len);
    }
};

test "text past what a write holds itself is made on its allocator, within its limits" {
    const T = struct {
        text: Long,
        pub const strand = .{ .fields = .{ .text = .{ .as = .text } } };
    };
    var buffer: [4096]u8 = undefined;
    inline for (.{ strand.json, strand.zon, strand.yaml, strand.ini, strand.dotenv, strand.urlencoded }) |format| {
        var out: std.Io.Writer = .fixed(&buffer);
        try format.write(&out, T{ .text = .{ .len = 1024 } }, .{});
        out = .fixed(&buffer);
        try testing.expectError(error.OutOfMemory, format.write(&out, T{ .text = .{ .len = 1025 } }, .{}));
        out = .fixed(&buffer);
        try format.write(&out, T{ .text = .{ .len = 2000 } }, .{ .gpa = gpa });
        const long: []const u8 = &@as([2000]u8, @splat('a'));
        try testing.expect(std.mem.find(u8, out.buffered(), long) != null);
        out = .fixed(&buffer);
        try testing.expectError(error.LengthLimit, format.write(&out, T{ .text = .{ .len = 2000 } }, .{ .gpa = gpa, .limits = .{ .string_bytes = .fromRaw(1999) } }));
        out = .fixed(&buffer);
        try testing.expectError(error.AllocationLimit, format.write(&out, T{ .text = .{ .len = 2000 } }, .{ .gpa = gpa, .limits = .{ .allocation_bytes = .fromRaw(1999) } }));
    }
}

test "a type is written only, read only, or neither, as it has a format and a parse" {
    const WriteOnly = struct {
        text: Long,
        pub const strand = .{ .fields = .{ .text = .{ .as = .text } } };
    };
    const written = core.describe(WriteOnly, .{});
    try testing.expect(written.encode and !written.decode);
    try testing.expectEqualStrings(".text", written.path);

    const Reads = struct {
        n: u8,
        pub fn parse(text: []const u8) error{Empty}!@This() {
            return if (text.len == 0) error.Empty else .{ .n = text[0] };
        }
    };
    const read = core.describe(struct {
        r: Reads,
        pub const strand = .{ .fields = .{ .r = .{ .as = .text } } };
    }, .{});
    try testing.expect(read.decode and !read.encode);

    // An `as` that a type cannot have is refused, never passed over.
    inline for (.{ u32, f64, bool, struct { x: u8 }, []const u16, ?u8 }) |T| {
        const refused = core.describe(struct {
            v: T,
            pub const strand = .{ .fields = .{ .v = .{ .as = .text } } };
        }, .{});
        try testing.expectEqual(core.Support.unsupported, refused.support);
        try testing.expectEqualStrings(".v", refused.path);
    }
    const Misnamed = struct {
        x: u8,
        pub const text_form = .{ .max_len = 8, .longest = 8 };
        pub const parse = Reads.parse;
    };
    try testing.expectEqual(core.Support.unsupported, core.describe(Misnamed, .{}).support);
    // One that declares its text form needs nothing said where it stands.
    try testing.expectEqual(core.Support.supported, core.describe(almanac.Date, .{}).support);
}

test "the schema of a type that spells itself is a string's, with its format where it names one" {
    const Stamp = struct {
        n: u64,
        pub const text_form = .{ .max_len = 20, .schema_format = "date-time" };
        pub fn parse(text: []const u8) ?@This() {
            return .{ .n = std.fmt.parseInt(u64, text, 10) catch return null };
        }
        pub fn format(self: @This(), w: *std.Io.Writer) std.Io.Writer.Error!void {
            try w.print("{d}", .{self.n});
        }
    };
    try testing.expectEqualStrings("{\"type\":\"string\"}", comptime json.schema.of(almanac.Date, .{ .dialect = false }));
    try testing.expectEqualStrings("{\"type\":\"string\",\"format\":\"date-time\"}", comptime json.schema.of(Stamp, .{ .dialect = false }));
    try testing.expectEqualStrings(
        \\{"type":"object","properties":{"sizes":{"type":"array","items":{"type":"string"}}},"required":["sizes"],"additionalProperties":false}
    , comptime json.schema.of(struct {
        sizes: []const Size,
        pub const strand = .{ .fields = .{ .sizes = .{ .as = .text } } };
    }, .{ .dialect = false }));
}

test "a field that spells its type as text has a string's schema, whatever the type declares" {
    const Coded = struct {
        size: Size,
        pub const strand_json_schema = "{\"type\":\"object\"}";
        pub fn strandDeserialize(access: anytype) @TypeOf(access.*).Error!@This() {
            return .{ .size = try access.read(Size) };
        }
        pub fn strandSerialize(self: @This(), access: anytype) @TypeOf(access.*).Error!void {
            try access.write(self.size);
        }
        pub fn parse(text: []const u8) ?@This() {
            return .{ .size = Size.parse(text) orelse return null };
        }
        pub fn format(self: @This(), w: *std.Io.Writer) std.Io.Writer.Error!void {
            try self.size.format(w);
        }
    };
    const T = struct {
        a: Coded,
        b: Coded,
        pub const strand = .{ .fields = .{ .a = .{ .as = .text } } };
    };
    try testing.expectEqualStrings(
        \\{"type":"object","properties":{"a":{"type":"string"},"b":{"type":"object"}},"required":["a","b"],"additionalProperties":false}
    , comptime json.schema.of(T, .{ .dialect = false }));
    const text = try formats.written(json, gpa, T{ .a = .{ .size = .{ .width = 1, .height = 2 } }, .b = .{ .size = .{ .width = 3, .height = 4 } } });
    defer gpa.free(text);
    try testing.expectEqualStrings("{\"a\":\"1x2\",\"b\":{\"width\":3,\"height\":4}}", text);
}

const Blob = struct {
    base64: []const u8,
    url: []const u8,
    hex: [4]u8,
    parts: []const []const u8 = &.{},
    none: ?[]const u8 = null,
    pub const strand = .{ .fields = .{
        .base64 = .{ .as = .base64 },
        .url = .{ .as = .base64url },
        .hex = .{ .as = .hex },
        .parts = .{ .as = .hex, .omit = .default_value },
        .none = .{ .as = .hex, .omit = .null_value },
    } };
};

test "bytes are written as base64 or hexadecimal, and as bytes where a format has them" {
    // 0xfb 0xff is "+/8=" in base64 and "-_8" in its URL safe form.
    const blob: Blob = .{ .base64 = "\xfb\xff", .url = "\xfb\xff", .hex = .{ 0xde, 0xad, 0xbe, 0xef } };
    inline for (formats.of_records) |format| try formats.expectRoundTrip(format, blob);
    const text = try formats.written(json, gpa, blob);
    defer gpa.free(text);
    try testing.expectEqualStrings("{\"base64\":\"+/8=\",\"url\":\"-_8\",\"hex\":\"deadbeef\"}", text);

    const parts: Blob = .{ .base64 = "", .url = "", .hex = @splat(0), .parts = &.{ "\x00\xff", "" }, .none = "\x01" };
    inline for (formats.of_trees) |format| try formats.expectRoundTrip(format, parts);

    // RFC 8949 section 3.1: a byte string of n is 0x40 + n, a text string 0x60 + n, a map 0xa0 + n.
    const One = struct {
        b: []const u8,
        pub const strand = .{ .fields = .{ .b = .{ .as = .base64 } } };
    };
    const packed_bytes = try formats.written(strand.cbor, gpa, One{ .b = "\xfb\xff" });
    defer gpa.free(packed_bytes);
    try testing.expectEqualStrings("\xa1\x61b\x42\xfb\xff", packed_bytes);
    // Its text, "+/8=", is read there too.
    var spelled = try strand.cbor.parse(One, gpa, "\xa1\x61b\x64+/8=", .{});
    defer spelled.deinit();
    try testing.expectEqualStrings("\xfb\xff", spelled.value.b);
}

test "base64 and hexadecimal by RFC 4648's own examples" {
    const One = struct {
        b: []const u8,
        h: []const u8,
        pub const strand = .{ .fields = .{ .b = .{ .as = .base64 }, .h = .{ .as = .hex } } };
    };
    // Section 10.
    const vectors = [_][3][]const u8{
        .{ "", "", "" },
        .{ "f", "Zg==", "66" },
        .{ "fo", "Zm8=", "666f" },
        .{ "foo", "Zm9v", "666f6f" },
        .{ "foob", "Zm9vYg==", "666f6f62" },
        .{ "fooba", "Zm9vYmE=", "666f6f6261" },
        .{ "foobar", "Zm9vYmFy", "666f6f626172" },
    };
    for (vectors) |vector| {
        const expected = try gpa.print("{{\"b\":\"{s}\",\"h\":\"{s}\"}}", .{ vector[1], vector[2] });
        defer gpa.free(expected);
        const written = try formats.written(json, gpa, One{ .b = vector[0], .h = vector[0] });
        defer gpa.free(written);
        try testing.expectEqualStrings(expected, written);
        // Without its padding, and in the other case, it says the same.
        const upper = try std.ascii.allocUpperString(gpa, vector[2]);
        defer gpa.free(upper);
        const loose = try gpa.print("{{\"b\":\"{s}\",\"h\":\"{s}\"}}", .{ std.mem.trimEnd(u8, vector[1], "="), upper });
        defer gpa.free(loose);
        for ([_][]const u8{ expected, loose }) |text| {
            var parsed = try json.parse(One, gpa, text, .{});
            defer parsed.deinit();
            try testing.expectEqualStrings(vector[0], parsed.value.b);
            try testing.expectEqualStrings(vector[0], parsed.value.h);
        }
    }
}

test "text that stands for no bytes is refused, and a length is of the bytes" {
    const B = struct {
        v: []const u8,
        pub const strand = .{ .fields = .{ .v = .{ .as = .base64, .max_len = 4 } } };
    };
    const U = struct {
        v: []const u8,
        pub const strand = .{ .fields = .{ .v = .{ .as = .base64url } } };
    };
    const H = struct {
        v: [2]u8,
        pub const strand = .{ .fields = .{ .v = .{ .as = .hex } } };
    };
    // One character over, a bit past the last byte, padding too long, short
    // or in the middle, the other alphabet, a space.
    for ([_][]const u8{ "Z", "Zm9vY", "Zh==", "Zm9=", "Zg=", "Z===", "====", "=", "Zg==Zg==", "-_8=", "Zm 9" }) |text| {
        const input = try gpa.print("{{\"v\":\"{s}\"}}", .{text});
        defer gpa.free(input);
        errdefer std.debug.print("{s}\n", .{input});
        try testing.expectError(error.SyntaxError, json.parse(B, gpa, input, .{}));
    }
    try testing.expectError(error.SyntaxError, json.parse(U, gpa, "{\"v\":\"+/8=\"}", .{}));
    try testing.expectError(error.LengthLimit, json.parse(B, gpa, "{\"v\":\"Zm9vYmE=\"}", .{}));
    try testing.expectError(error.UnexpectedType, json.parse(B, gpa, "{\"v\":[1]}", .{}));
    try testing.expectError(error.SyntaxError, json.parse(H, gpa, "{\"v\":\"abc\"}", .{}));
    try testing.expectError(error.SyntaxError, json.parse(H, gpa, "{\"v\":\"0x12\"}", .{}));
    try testing.expectError(error.UnexpectedType, json.parse(H, gpa, "{\"v\":\"abcdef\"}", .{}));
    // Hexadecimal of digits alone is text in YAML all the same.
    var digits = try strand.yaml.parse(H, gpa, "v: 1234", .{});
    defer digits.deinit();
    try testing.expectEqual([2]u8{ 0x12, 0x34 }, digits.value.v);

    const Borrowed = struct {
        v: []const u8,
        pub const strand = .{ .fields = .{ .v = .{ .as = .hex, .borrow = .require } } };
    };
    try testing.expectError(error.BorrowUnavailable, json.parse(Borrowed, gpa, "{\"v\":\"00\"}", .{}));
    inline for (.{ []const u16, u8, []const u64 }) |T| {
        const refused = core.describe(struct {
            v: T,
            pub const strand = .{ .fields = .{ .v = .{ .as = .hex } } };
        }, .{});
        try testing.expectEqual(core.Support.unsupported, refused.support);
    }
}

test "bytes past what a write holds itself are spelled on its allocator" {
    const H = struct {
        v: []const u8,
        pub const strand = .{ .fields = .{ .v = .{ .as = .hex } } };
    };
    const zeros: [513]u8 = @splat(0);
    var buffer: [2048]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try json.write(&out, H{ .v = zeros[0..512] }, .{});
    out = .fixed(&buffer);
    try testing.expectError(error.OutOfMemory, json.write(&out, H{ .v = &zeros }, .{}));
    out = .fixed(&buffer);
    try json.write(&out, H{ .v = &zeros }, .{ .gpa = gpa });
    try testing.expectEqual("{\"v\":\"\"}".len + 1026, out.buffered().len);
}

test "an array of bytes spelled as text is asked for as text in a format that goes by the type" {
    const Code = struct {
        code: [2]u8,
        pub const strand = .{ .fields = .{ .code = .{ .as = .text } } };
    };
    var ini = try strand.ini.parse(Code, gpa, "code = pt\n", .{});
    defer ini.deinit();
    try testing.expectEqualStrings("pt", &ini.value.code);
    var rows = try strand.csv.parse([]const Code, gpa, "code\npt\n", .{});
    defer rows.deinit();
    try testing.expectEqualStrings("pt", &rows.value[0].code);
}

test "the schema of encoded bytes names the encoding" {
    try testing.expectEqualStrings(
        \\{"type":"object","properties":{"v":{"type":"string","contentEncoding":"base16"}},"required":["v"],"additionalProperties":false}
    , comptime json.schema.of(struct {
        v: []const u8,
        pub const strand = .{ .fields = .{ .v = .{ .as = .hex } } };
    }, .{ .dialect = false }));
}
