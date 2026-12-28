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
