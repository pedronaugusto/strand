//! What every format has in common, held format by format: the names it
//! declares, the shapes of its calls, options that all have defaults, and an
//! error set that is named for any type.
const std = @import("std");
const testing = std.testing;
const strand = @import("strand.zig");
const core = strand.core;
const json = strand.json;

const Allocator = std.mem.Allocator;

/// A namespace that reads a format and whether it writes one. JSONC and the
/// readings of JSON have no writer: what is written for them is JSON.
const Entry = struct { name: []const u8, format: type, writes: bool = true };

const entries = [_]Entry{
    .{ .name = "json", .format = strand.json },
    .{ .name = "zon", .format = strand.zon },
    .{ .name = "urlencoded", .format = strand.urlencoded },
    .{ .name = "csv", .format = strand.csv },
    .{ .name = "cbor", .format = strand.cbor },
    .{ .name = "msgpack", .format = strand.msgpack },
    .{ .name = "toml", .format = strand.toml },
    .{ .name = "yaml", .format = strand.yaml },
    .{ .name = "xml", .format = strand.xml },
    .{ .name = "ini", .format = strand.ini },
    .{ .name = "dotenv", .format = strand.dotenv },
    // JSON's dialects, and a reading of each.
    .{ .name = "json.jsonc", .format = json.jsonc, .writes = false },
    .{ .name = "json.json5", .format = json.json5 },
    .{ .name = "json.Reading(.{})", .format = json.Reading(.{}), .writes = false },
    .{ .name = "json.Reading merging", .format = json.Reading(.{ .duplicates = .merge, .nulls = .keep }), .writes = false },
    .{ .name = "json.jsonc.Reading by type", .format = json.jsonc.Reading(.{ .duplicates = .by_type }), .writes = false },
    .{ .name = "json.json5.Reading keeping nulls", .format = json.json5.Reading(.{ .nulls = .keep }), .writes = false },
};

const entry_names = blk: {
    var names: [entries.len][]const u8 = undefined;
    for (&names, entries) |*name, entry| name.* = entry.name;
    break :blk names;
};

/// What strand declares that is no format: the core, what is framed or
/// enveloped in JSON, and the table glint reads.
const others = [_][]const u8{ "core", "jsonl", "jsonrpc", "lint_rules" };

const reads = [_][]const u8{ "Format", "capabilities", "Parsed", "ParseOptions", "ParseError", "parse", "parseOwned", "parseLeaky", "parseLeakySeeded" };
const writes = [_][]const u8{ "WriteOptions", "WriteError", "write" };

const Record = struct { name: []const u8, count: u32 = 0 };

/// A seed with an error of its own.
const One = struct {
    pub fn strandDeserializeSeed(_: One, access: anytype) (@TypeOf(access.*).Error || error{NotOne})!usize {
        _ = try access.read(json.Value);
        return 1;
    }
};

/// The type a format's document is read into and written from here: a CSV
/// document is a list of rows, any other a record.
fn Document(comptime format: type) type {
    return if (format == strand.csv) []const Record else Record;
}

/// Whether `name` is one of `names`.
fn among(name: []const u8, names: []const []const u8) bool {
    for (names) |other| if (std.mem.eql(u8, name, other)) return true;
    return false;
}

/// Whether `Options` has the fields every parse is given, and a default for
/// each field it has.
fn optional(comptime Options: type) bool {
    for (@typeInfo(Options).@"struct".field_attrs) |attrs| if (attrs.default_value_ptr == null) return false;
    return @FieldType(Options, "limits") == core.Limits and
        @FieldType(Options, "ignore_unknown_fields") == bool and
        @FieldType(Options, "diagnostics") == ?*core.Diagnostics;
}

test "every format declares the same shape" {
    @setEvalBranchQuota(100_000);
    inline for (entries) |entry| {
        errdefer std.debug.print("in {s}\n", .{entry.name});
        const format = entry.format;
        inline for (reads) |name| {
            errdefer std.debug.print("no {s}\n", .{name});
            try testing.expect(@hasDecl(format, name));
        }
        try testing.expect(@TypeOf(format.capabilities) == core.Capabilities);
        try testing.expect(comptime optional(format.ParseOptions));

        const T = Document(format);
        const gpa: Allocator = testing.failing_allocator;
        const Seeded = core.Seeded(One);
        try testing.expect(@TypeOf(format.parse(T, gpa, "", .{})) == format.ParseError(T)!format.Parsed(T));
        try testing.expect(@TypeOf(format.parseOwned(T, gpa, "", .{})) == format.ParseError(T)!format.Parsed(T));
        try testing.expect(@TypeOf(format.parseLeaky(T, gpa, "", .{})) == format.ParseError(T)!T);
        if (@hasDecl(format, "parseOver")) {
            try testing.expect(@TypeOf(format.parseOver(T, gpa, @as(T, undefined), "", .{})) == format.ParseError(T)!format.Parsed(T));
            try testing.expect(@TypeOf(format.parseOverOwned(T, gpa, @as(T, undefined), "", .{})) == format.ParseError(T)!format.Parsed(T));
        }
        try testing.expect(@TypeOf(format.parseLeakySeeded(One{}, gpa, "", .{})) == format.ParseError(Seeded)!usize);
        // The errors a seed adds are in the set its parse is named to fail with.
        try testing.expectEqual(error.NotOne, @as(format.ParseError(Seeded), error.NotOne));

        inline for (writes) |name| {
            errdefer std.debug.print("{s} is declared {}\n", .{ name, @hasDecl(format, name) });
            try testing.expectEqual(entry.writes, @hasDecl(format, name));
        }
        if (entry.writes) {
            try testing.expect(@FieldType(format.WriteOptions, "limits") == core.Limits);
            const output: *std.Io.Writer = undefined;
            const options: format.WriteOptions = undefined;
            try testing.expect(@TypeOf(format.write(output, @as(T, undefined), options)) == format.WriteError(T)!void);
        }
    }
}

test "every format of strand is held to the shape" {
    @setEvalBranchQuota(100_000);
    inline for (@typeInfo(strand).@"struct".decl_names) |name| {
        errdefer std.debug.print("{s} is in neither list\n", .{name});
        try testing.expect(among(name, &others) or among(name, &entry_names));
    }
}

test "a float is written in all its digits, however many" {
    const Row = struct { x: f128 };
    const row: Row = .{ .x = 1e4000 };
    const digits: []const u8 = "1" ++ &@as([4000]u8, @splat('0'));
    inline for (.{ strand.zon, strand.csv, strand.ini, strand.dotenv, strand.urlencoded }, .{ "zon", "csv", "ini", "dotenv", "urlencoded" }) |format, name| {
        errdefer std.debug.print("in {s}\n", .{name});
        var options: format.WriteOptions = .{ .limits = .{ .numeric_bytes = .literal("8KiB") } };
        if (@hasField(format.WriteOptions, "gpa")) options.gpa = testing.allocator;
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        if (format == strand.csv) try format.write(&out.writer, @as([]const Row, &.{row}), options) else try format.write(&out.writer, row, options);
        try testing.expect(std.mem.find(u8, out.written(), digits) != null);
    }
}
