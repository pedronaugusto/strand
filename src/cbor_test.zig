//! CBOR (RFC 8949): every example of Appendix A, the deterministic profiles'
//! orderings (4.2.1, 4.2.3), what is not well-formed (Appendix F), typed
//! values both ways, and properties over generated items and bytes.
const std = @import("std");
const cbor = @import("cbor.zig");
const core = @import("core.zig");
const json = @import("json.zig");
const shakedown = @import("shakedown");
const gen = shakedown.gen;

const gpa = std.testing.allocator;
const Value = cbor.Value;

fn bytesOf(comptime hex: []const u8) [hex.len / 2]u8 {
    var out: [hex.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, hex) catch unreachable;
    return out;
}
const tagged_text: Value = .{ .text = "2013-03-21T20:04:00Z" };
const tagged_seconds: Value = .{ .unsigned = 1363896240 };
const tagged_fraction: Value = .{ .float = 1363896240.5 };
const tagged_bytes: Value = .{ .bytes = &.{ 1, 2, 3, 4 } };
const tagged_cbor: Value = .{ .bytes = &.{ 0x64, 0x49, 0x45, 0x54, 0x46 } };
const tagged_uri: Value = .{ .text = "http://www.example.com" };
const big_one: Value = .{ .bytes = &.{ 1, 0, 0, 0, 0, 0, 0, 0, 0 } };

const Case = struct { hex: []const u8, want: Value, roundtrip: bool };
const appendix_a = [_]Case{
    .{ .hex = "00", .want = .{ .unsigned = 0 }, .roundtrip = true },
    .{ .hex = "01", .want = .{ .unsigned = 1 }, .roundtrip = true },
    .{ .hex = "0a", .want = .{ .unsigned = 10 }, .roundtrip = true },
    .{ .hex = "17", .want = .{ .unsigned = 23 }, .roundtrip = true },
    .{ .hex = "1818", .want = .{ .unsigned = 24 }, .roundtrip = true },
    .{ .hex = "1819", .want = .{ .unsigned = 25 }, .roundtrip = true },
    .{ .hex = "1864", .want = .{ .unsigned = 100 }, .roundtrip = true },
    .{ .hex = "1903e8", .want = .{ .unsigned = 1000 }, .roundtrip = true },
    .{ .hex = "1a000f4240", .want = .{ .unsigned = 1000000 }, .roundtrip = true },
    .{ .hex = "1b000000e8d4a51000", .want = .{ .unsigned = 1000000000000 }, .roundtrip = true },
    .{ .hex = "1bffffffffffffffff", .want = .{ .unsigned = 18446744073709551615 }, .roundtrip = true },
    .{ .hex = "3bffffffffffffffff", .want = .{ .negative = 18446744073709551615 }, .roundtrip = true },
    .{ .hex = "20", .want = .{ .negative = 0 }, .roundtrip = true },
    .{ .hex = "29", .want = .{ .negative = 9 }, .roundtrip = true },
    .{ .hex = "3863", .want = .{ .negative = 99 }, .roundtrip = true },
    .{ .hex = "3903e7", .want = .{ .negative = 999 }, .roundtrip = true },
    .{ .hex = "f90000", .want = .{ .float = 0.0 }, .roundtrip = true },
    .{ .hex = "f98000", .want = .{ .float = -0.0 }, .roundtrip = true },
    .{ .hex = "f93c00", .want = .{ .float = 1.0 }, .roundtrip = true },
    .{ .hex = "fb3ff199999999999a", .want = .{ .float = 1.1 }, .roundtrip = true },
    .{ .hex = "f93e00", .want = .{ .float = 1.5 }, .roundtrip = true },
    .{ .hex = "f97bff", .want = .{ .float = 65504.0 }, .roundtrip = true },
    .{ .hex = "fa47c35000", .want = .{ .float = 100000.0 }, .roundtrip = true },
    .{ .hex = "fa7f7fffff", .want = .{ .float = 3.4028234663852886e+38 }, .roundtrip = true },
    .{ .hex = "fb7e37e43c8800759c", .want = .{ .float = 1e+300 }, .roundtrip = true },
    .{ .hex = "f90001", .want = .{ .float = 5.960464477539063e-08 }, .roundtrip = true },
    .{ .hex = "f90400", .want = .{ .float = 6.103515625e-05 }, .roundtrip = true },
    .{ .hex = "f9c400", .want = .{ .float = -4.0 }, .roundtrip = true },
    .{ .hex = "fbc010666666666666", .want = .{ .float = -4.1 }, .roundtrip = true },
    .{ .hex = "f4", .want = .{ .boolean = false }, .roundtrip = true },
    .{ .hex = "f5", .want = .{ .boolean = true }, .roundtrip = true },
    .{ .hex = "f6", .want = .null_value, .roundtrip = true },
    .{ .hex = "60", .want = .{ .text = "" }, .roundtrip = true },
    .{ .hex = "6161", .want = .{ .text = "a" }, .roundtrip = true },
    .{ .hex = "6449455446", .want = .{ .text = "IETF" }, .roundtrip = true },
    .{ .hex = "62225c", .want = .{ .text = "\"\\" }, .roundtrip = true },
    .{ .hex = "62c3bc", .want = .{ .text = "\u{fc}" }, .roundtrip = true },
    .{ .hex = "63e6b0b4", .want = .{ .text = "\u{6c34}" }, .roundtrip = true },
    .{ .hex = "64f0908591", .want = .{ .text = "\u{10151}" }, .roundtrip = true },
    .{ .hex = "80", .want = .{ .array = &.{} }, .roundtrip = true },
    .{ .hex = "83010203", .want = .{ .array = &.{ .{ .unsigned = 1 }, .{ .unsigned = 2 }, .{ .unsigned = 3 } } }, .roundtrip = true },
    .{ .hex = "8301820203820405", .want = .{ .array = &.{ .{ .unsigned = 1 }, .{ .array = &.{ .{ .unsigned = 2 }, .{ .unsigned = 3 } } }, .{ .array = &.{ .{ .unsigned = 4 }, .{ .unsigned = 5 } } } } }, .roundtrip = true },
    .{ .hex = "98190102030405060708090a0b0c0d0e0f101112131415161718181819", .want = .{ .array = &.{ .{ .unsigned = 1 }, .{ .unsigned = 2 }, .{ .unsigned = 3 }, .{ .unsigned = 4 }, .{ .unsigned = 5 }, .{ .unsigned = 6 }, .{ .unsigned = 7 }, .{ .unsigned = 8 }, .{ .unsigned = 9 }, .{ .unsigned = 10 }, .{ .unsigned = 11 }, .{ .unsigned = 12 }, .{ .unsigned = 13 }, .{ .unsigned = 14 }, .{ .unsigned = 15 }, .{ .unsigned = 16 }, .{ .unsigned = 17 }, .{ .unsigned = 18 }, .{ .unsigned = 19 }, .{ .unsigned = 20 }, .{ .unsigned = 21 }, .{ .unsigned = 22 }, .{ .unsigned = 23 }, .{ .unsigned = 24 }, .{ .unsigned = 25 } } }, .roundtrip = true },
    .{ .hex = "a0", .want = .{ .map = &.{} }, .roundtrip = true },
    .{ .hex = "a26161016162820203", .want = .{ .map = &.{ .{ .key = .{ .text = "a" }, .value = .{ .unsigned = 1 } }, .{ .key = .{ .text = "b" }, .value = .{ .array = &.{ .{ .unsigned = 2 }, .{ .unsigned = 3 } } } } } }, .roundtrip = true },
    .{ .hex = "826161a161626163", .want = .{ .array = &.{ .{ .text = "a" }, .{ .map = &.{.{ .key = .{ .text = "b" }, .value = .{ .text = "c" } }} } } }, .roundtrip = true },
    .{ .hex = "a56161614161626142616361436164614461656145", .want = .{ .map = &.{ .{ .key = .{ .text = "a" }, .value = .{ .text = "A" } }, .{ .key = .{ .text = "b" }, .value = .{ .text = "B" } }, .{ .key = .{ .text = "c" }, .value = .{ .text = "C" } }, .{ .key = .{ .text = "d" }, .value = .{ .text = "D" } }, .{ .key = .{ .text = "e" }, .value = .{ .text = "E" } } } }, .roundtrip = true },
    .{ .hex = "7f657374726561646d696e67ff", .want = .{ .text = "streaming" }, .roundtrip = false },
    .{ .hex = "9fff", .want = .{ .array = &.{} }, .roundtrip = false },
    .{ .hex = "9f018202039f0405ffff", .want = .{ .array = &.{ .{ .unsigned = 1 }, .{ .array = &.{ .{ .unsigned = 2 }, .{ .unsigned = 3 } } }, .{ .array = &.{ .{ .unsigned = 4 }, .{ .unsigned = 5 } } } } }, .roundtrip = false },
    .{ .hex = "9f01820203820405ff", .want = .{ .array = &.{ .{ .unsigned = 1 }, .{ .array = &.{ .{ .unsigned = 2 }, .{ .unsigned = 3 } } }, .{ .array = &.{ .{ .unsigned = 4 }, .{ .unsigned = 5 } } } } }, .roundtrip = false },
    .{ .hex = "83018202039f0405ff", .want = .{ .array = &.{ .{ .unsigned = 1 }, .{ .array = &.{ .{ .unsigned = 2 }, .{ .unsigned = 3 } } }, .{ .array = &.{ .{ .unsigned = 4 }, .{ .unsigned = 5 } } } } }, .roundtrip = false },
    .{ .hex = "83019f0203ff820405", .want = .{ .array = &.{ .{ .unsigned = 1 }, .{ .array = &.{ .{ .unsigned = 2 }, .{ .unsigned = 3 } } }, .{ .array = &.{ .{ .unsigned = 4 }, .{ .unsigned = 5 } } } } }, .roundtrip = false },
    .{ .hex = "9f0102030405060708090a0b0c0d0e0f101112131415161718181819ff", .want = .{ .array = &.{ .{ .unsigned = 1 }, .{ .unsigned = 2 }, .{ .unsigned = 3 }, .{ .unsigned = 4 }, .{ .unsigned = 5 }, .{ .unsigned = 6 }, .{ .unsigned = 7 }, .{ .unsigned = 8 }, .{ .unsigned = 9 }, .{ .unsigned = 10 }, .{ .unsigned = 11 }, .{ .unsigned = 12 }, .{ .unsigned = 13 }, .{ .unsigned = 14 }, .{ .unsigned = 15 }, .{ .unsigned = 16 }, .{ .unsigned = 17 }, .{ .unsigned = 18 }, .{ .unsigned = 19 }, .{ .unsigned = 20 }, .{ .unsigned = 21 }, .{ .unsigned = 22 }, .{ .unsigned = 23 }, .{ .unsigned = 24 }, .{ .unsigned = 25 } } }, .roundtrip = false },
    .{ .hex = "bf61610161629f0203ffff", .want = .{ .map = &.{ .{ .key = .{ .text = "a" }, .value = .{ .unsigned = 1 } }, .{ .key = .{ .text = "b" }, .value = .{ .array = &.{ .{ .unsigned = 2 }, .{ .unsigned = 3 } } } } } }, .roundtrip = false },
    .{ .hex = "826161bf61626163ff", .want = .{ .array = &.{ .{ .text = "a" }, .{ .map = &.{.{ .key = .{ .text = "b" }, .value = .{ .text = "c" } }} } } }, .roundtrip = false },
    .{ .hex = "bf6346756ef563416d7421ff", .want = .{ .map = &.{ .{ .key = .{ .text = "Fun" }, .value = .{ .boolean = true } }, .{ .key = .{ .text = "Amt" }, .value = .{ .negative = 1 } } } }, .roundtrip = false },

    .{ .hex = "a201020304", .want = .{ .map = &.{ .{ .key = .{ .unsigned = 1 }, .value = .{ .unsigned = 2 } }, .{ .key = .{ .unsigned = 3 }, .value = .{ .unsigned = 4 } } } }, .roundtrip = true },
    .{ .hex = "c249010000000000000000", .want = .{ .tag = .{ .number = 2, .value = &big_one } }, .roundtrip = true },
    .{ .hex = "c349010000000000000000", .want = .{ .tag = .{ .number = 3, .value = &big_one } }, .roundtrip = true },
    .{ .hex = "f97c00", .want = .{ .float = std.math.inf(f64) }, .roundtrip = true },
    .{ .hex = "f97e00", .want = .{ .float = std.math.nan(f64) }, .roundtrip = true },
    .{ .hex = "f9fc00", .want = .{ .float = -std.math.inf(f64) }, .roundtrip = true },
    .{ .hex = "fa7f800000", .want = .{ .float = std.math.inf(f64) }, .roundtrip = false },
    .{ .hex = "fa7fc00000", .want = .{ .float = std.math.nan(f64) }, .roundtrip = false },
    .{ .hex = "faff800000", .want = .{ .float = -std.math.inf(f64) }, .roundtrip = false },
    .{ .hex = "fb7ff0000000000000", .want = .{ .float = std.math.inf(f64) }, .roundtrip = false },
    .{ .hex = "fb7ff8000000000000", .want = .{ .float = std.math.nan(f64) }, .roundtrip = false },
    .{ .hex = "fbfff0000000000000", .want = .{ .float = -std.math.inf(f64) }, .roundtrip = false },
    .{ .hex = "f7", .want = .undefined, .roundtrip = true },
    .{ .hex = "f0", .want = .{ .simple = 16 }, .roundtrip = true },
    .{ .hex = "f8ff", .want = .{ .simple = 255 }, .roundtrip = true },
    .{ .hex = "c074323031332d30332d32315432303a30343a30305a", .want = .{ .tag = .{ .number = 0, .value = &tagged_text } }, .roundtrip = true },
    .{ .hex = "c11a514b67b0", .want = .{ .tag = .{ .number = 1, .value = &tagged_seconds } }, .roundtrip = true },
    .{ .hex = "c1fb41d452d9ec200000", .want = .{ .tag = .{ .number = 1, .value = &tagged_fraction } }, .roundtrip = true },
    .{ .hex = "d74401020304", .want = .{ .tag = .{ .number = 23, .value = &tagged_bytes } }, .roundtrip = true },
    .{ .hex = "d818456449455446", .want = .{ .tag = .{ .number = 24, .value = &tagged_cbor } }, .roundtrip = true },
    .{ .hex = "d82076687474703a2f2f7777772e6578616d706c652e636f6d", .want = .{ .tag = .{ .number = 32, .value = &tagged_uri } }, .roundtrip = true },
    .{ .hex = "40", .want = .{ .bytes = "" }, .roundtrip = true },
    .{ .hex = "4401020304", .want = .{ .bytes = &.{ 1, 2, 3, 4 } }, .roundtrip = true },
    .{ .hex = "5f42010243030405ff", .want = .{ .bytes = &.{ 1, 2, 3, 4, 5 } }, .roundtrip = false },
};

test "RFC 8949 Appendix A: every example read, and written back where it is preferred" {
    inline for (appendix_a) |case| {
        const input = bytesOf(case.hex);
        var parsed = cbor.parse(Value, gpa, &input, .{}) catch |err| {
            std.debug.print("{s}: {t}\n", .{ case.hex, err });
            return err;
        };
        defer parsed.deinit();
        if (!parsed.value.eql(case.want)) {
            std.debug.print("{s}: read {any}\n", .{ case.hex, parsed.value });
            return error.TestUnexpectedResult;
        }
        if (case.roundtrip) {
            var out: std.Io.Writer.Allocating = .init(gpa);
            defer out.deinit();
            try cbor.write(&out.writer, parsed.value, .{});
            try std.testing.expectEqualSlices(u8, &input, out.written());
        }
    }
    // The simple value 24 has no two-byte form: not well-formed.
    try std.testing.expectError(error.SyntaxError, cbor.parse(Value, gpa, &bytesOf("f818"), .{}));
}

fn written(value: anytype, options: cbor.WriteOptions) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try cbor.write(&out.writer, value, options);
    return out.toOwnedSlice();
}

test "the deterministic profiles order a map's keys as RFC 8949 4.2.1 and 4.2.3 do" {
    const keys = [_]Value{ .{ .unsigned = 10 }, .{ .unsigned = 100 }, .{ .negative = 0 }, .{ .text = "z" }, .{ .text = "aa" }, .{ .array = &.{.{ .unsigned = 100 }} }, .{ .array = &.{.{ .negative = 0 }} }, .{ .boolean = false } };
    // Given in an order of their own, last first.
    var entries: [keys.len]cbor.Entry = undefined;
    for (&entries, 0..) |*e, i| e.* = .{ .key = keys[keys.len - 1 - i], .value = .{ .unsigned = i } };
    const map: Value = .{ .map = &entries };
    const core_order = try written(map, .{ .profile = .{ .deterministic = gpa } });
    defer gpa.free(core_order);
    var parsed = try cbor.parse(Value, gpa, core_order, .{});
    defer parsed.deinit();
    for (parsed.value.map, keys) |e, k| try std.testing.expect(e.key.eql(k));
    const length_first = try written(map, .{ .profile = .{ .length_first = gpa } });
    defer gpa.free(length_first);
    var again = try cbor.parse(Value, gpa, length_first, .{});
    defer again.deinit();
    const order = [_]usize{ 0, 2, 7, 1, 3, 6, 4, 5 };
    for (again.value.map, order) |e, k| try std.testing.expect(e.key.eql(keys[k]));
    // A key given twice has no deterministic place.
    const twice: Value = .{ .map = &.{ .{ .key = .{ .unsigned = 1 }, .value = .null_value }, .{ .key = .{ .unsigned = 1 }, .value = .null_value } } };
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try std.testing.expectError(error.DuplicateField, cbor.write(&out.writer, twice, .{ .profile = .{ .deterministic = gpa } }));
    // Nested maps and tagged keys are ordered inside out.
    const tag_key: Value = .{ .text = "t" };
    const nested: Value = .{ .map = &.{
        .{ .key = .{ .text = "b" }, .value = .{ .map = &.{ .{ .key = .{ .unsigned = 2 }, .value = .null_value }, .{ .key = .{ .unsigned = 1 }, .value = .null_value } } } },
        .{ .key = .{ .tag = .{ .number = 1, .value = &tag_key } }, .value = .{ .boolean = true } },
        .{ .key = .{ .text = "a" }, .value = .null_value },
    } };
    const nested_bytes = try written(nested, .{ .profile = .{ .deterministic = gpa } });
    defer gpa.free(nested_bytes);
    try std.testing.expectEqualSlices(u8, &bytesOf("a36161f66162a201f602f6c16174f5"), nested_bytes);
}

test "RFC 8949 Appendix F: what is not well-formed is refused" {
    const malformed = [_][]const u8{
        // Truncated heads, arguments and content.
        "18",           "19",                     "1a",       "1b",                 "1901",         "1a0102",   "1b01020304050607", "38",       "58",       "78",
        "98",           "9a01ff00",               "b8",       "d8",                 "f8",           "f900",     "fa0000",           "fb000000", "41",       "61",
        "5affffffff00", "5bffffffffffffffff0102", "81",       "818181818181818181", "8200",         "a1",       "a20102",           "a100",     "a2000000", "c0",
        // Reserved additional information.
        "1c",           "1d",                     "1e",       "3c",                 "5c",           "7c",       "9c",               "bc",       "dc",       "fc",
        // Indefinite lengths where none can be, a break with nothing open.
        "1f",           "3f",                     "df",       "ff",                 "81ff",         "8200ff",   "a1ff",             "a1ff00",   "a100ff",   "9f81ff",
        // A chunk of another type, or chunked itself, in a chunked string.
        "5f00ff",       "5f21ff",                 "5f6100ff", "5f80ff",             "5f5f4100ffff", "7f4100ff", "7f7f6100ffff",
        // A simple value under 32 in two bytes; an odd indefinite map; an open one.
            "f800",     "f817",     "bf00ff",
        "bf000000ff",   "9f",                     "9f01",     "bf",                 "5f4100",       "7f6100",
    };
    for (malformed) |hex| {
        var buffer: [16]u8 = undefined;
        const input = try std.fmt.hexToBytes(&buffer, hex);
        if (cbor.parse(Value, gpa, input, .{})) |p| {
            var parsed = p;
            parsed.deinit();
            std.debug.print("{s} was read\n", .{hex});
            return error.TestUnexpectedResult;
        } else |err| switch (err) {
            error.SyntaxError, error.InvalidUtf8 => {},
            else => {
                std.debug.print("{s}: {t}\n", .{ hex, err });
                return err;
            },
        }
    }
    // Text that is not UTF-8, in one piece or chunked.
    try std.testing.expectError(error.InvalidUtf8, cbor.parse(Value, gpa, &bytesOf("61ff"), .{}));
    try std.testing.expectError(error.InvalidUtf8, cbor.parse(Value, gpa, &bytesOf("7f61c361a9ff"), .{}));
}

const Shape = union(enum) { circle: f32, square: struct { side: u16 }, empty };
const Record = struct {
    id: u64,
    name: []const u8,
    blob: []const u8,
    delta: i32,
    ratio: f64,
    tags: []const []const u8,
    shape: Shape,
    note: ?[]const u8 = null,
    mode: enum { fast, careful },
    pub const strand = .{ .fields = .{ .blob = .{ .as = .bytes } } };
};

test "typed values both ways: text apart from bytes, tags and undefined refused" {
    const value: Record = .{ .id = 7, .name = "ada", .blob = &.{ 0, 255 }, .delta = -3, .ratio = 0.5, .tags = &.{ "a", "b" }, .shape = .{ .square = .{ .side = 3 } }, .mode = .careful };
    const bytes = try written(value, .{});
    defer gpa.free(bytes);
    var parsed = try cbor.parse(Record, gpa, bytes, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("ada", parsed.value.name);
    try std.testing.expectEqualSlices(u8, value.blob, parsed.value.blob);
    try std.testing.expectEqual(3, parsed.value.shape.square.side);
    try std.testing.expectEqual(null, parsed.value.note);
    // A string is borrowed from the input.
    try std.testing.expect(@intFromPtr(parsed.value.name.ptr) >= @intFromPtr(bytes.ptr) and @intFromPtr(parsed.value.name.ptr) < @intFromPtr(bytes.ptr) + bytes.len);
    // A tag where a value was asked for, undefined where a null was, bytes for text.
    try std.testing.expectError(error.UnexpectedType, cbor.parse(u64, gpa, &bytesOf("c11a514b67b0"), .{}));
    try std.testing.expectError(error.UnexpectedType, cbor.parse(?u8, gpa, &bytesOf("f7"), .{}));
    try std.testing.expectError(error.UnexpectedType, cbor.parse([]const u8, gpa, &bytesOf("4161"), .{}));
    try std.testing.expectError(error.NumberOutOfRange, cbor.parse(i8, gpa, &bytesOf("3880"), .{}));
    var widest = try cbor.parse(i65, gpa, &bytesOf("3bffffffffffffffff"), .{});
    defer widest.deinit();
    try std.testing.expectEqual(-(1 << 64), widest.value);
    // Wider integers need a bignum.
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try std.testing.expectError(error.NumberOutOfRange, cbor.write(&out.writer, @as(u128, 1 << 64), .{}));
}

test "a json.Value takes CBOR's numbers as JSON spells them, and is written back with the same values" {
    // The item, its number in JSON, and what that is written as where it is not the item.
    inline for ([_]struct { []const u8, []const u8, ?[]const u8 }{
        .{ "00", "0", null },
        .{ "20", "-1", null },
        .{ "1bffffffffffffffff", "18446744073709551615", null },
        .{ "3bffffffffffffffff", "-18446744073709551616", null },
        .{ "f93e00", "1.5", null },
        .{ "fb3ff199999999999a", "1.1", null },
        .{ "f98000", "-0", null },
        .{ "f90001", "5.960464477539063e-8", null },
        .{ "f90400", "0.00006103515625", null },
        .{ "fb7e37e43c8800759c", "1e300", null },
        // A whole float below 2^53 is spelled, and written, as the integer it is.
        .{ "f90000", "0", "00" },
        .{ "fa47c35000", "100000", "1a000186a0" },
        .{ "fb433fffffffffffff", "9007199254740991", "1b001fffffffffffff" },
        // From 2^53 its shortest digits are not its own, and it stays a float.
        .{ "fa5a000000", "9.007199254740992e15", null },
        .{ "fa5f000000", "9.223372036854776e18", null },
    }) |case| {
        const input = bytesOf(case[0]);
        var parsed = try cbor.parse(json.Value, gpa, &input, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(case[1], parsed.value.number);
        const back = try written(parsed.value, .{});
        defer gpa.free(back);
        try std.testing.expectEqualSlices(u8, &bytesOf(case[2] orelse case[0]), back);
    }
    // JSON has no NaN and no infinity.
    inline for (.{ "f97e00", "f97c00", "f9fc00" }) |hex|
        try std.testing.expectError(error.UnsupportedValue, cbor.parse(json.Value, gpa, &bytesOf(hex), .{}));
    // Nor has it bytes, tags or keys that are not text.
    inline for (.{ "4161", "c11a514b67b0", "a10102" }) |hex|
        try std.testing.expectError(error.UnexpectedType, cbor.parse(json.Value, gpa, &bytesOf(hex), .{}));
    // Numbers inside containers, written as JSON and as CBOR.
    const nested = bytesOf("a261618401f93e00f6f561626178");
    var parsed = try cbor.parse(json.Value, gpa, &nested, .{});
    defer parsed.deinit();
    var text: std.Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    try json.write(&text.writer, parsed.value, .{});
    try std.testing.expectEqualStrings("{\"a\":[1,1.5,null,true],\"b\":\"x\"}", text.written());
    const back = try written(parsed.value, .{});
    defer gpa.free(back);
    try std.testing.expectEqualSlices(u8, &nested, back);
}

test "a json.Value's number is written to CBOR as an integer where it is spelled as one, and as a float otherwise" {
    inline for (.{
        .{ "5", "05" },
        .{ "+5", "05" },
        .{ "0x1F", "181f" },
        .{ "5.0", "f94500" },
        .{ "1e2", "f95640" },
        .{ "0.1", "fb3fb999999999999a" },
        .{ "-0x0", "f98000" },
        .{ "-Infinity", "f9fc00" },
        .{ "NaN", "f97e00" },
    }) |case| {
        const bytes = try written(json.Value{ .number = case[0] }, .{});
        defer gpa.free(bytes);
        try std.testing.expectEqualSlices(u8, &bytesOf(case[1]), bytes);
    }
    // An integer is never rounded, and a float past a double's range has no value here.
    for ([_][]const u8{ "18446744073709551616", "-18446744073709551617", "1000000000000000000000000000000000000000000000000000000000000", "1e400" }) |number|
        try std.testing.expectError(error.NumberOutOfRange, written(json.Value{ .number = number }, .{}));
    for ([_][]const u8{ "", "-", "01", "1 " }) |number|
        try std.testing.expectError(error.InvalidRaw, written(json.Value{ .number = number }, .{}));
}

test "tags by name: a value under its own, bignums, date-times and epoch seconds" {
    const Stamp = struct { at: cbor.DateTime, epoch: cbor.Epoch, big: cbor.Bignum, uri: cbor.Tagged([]const u8, 32) };
    const value: Stamp = .{ .at = .{ .text = "2013-03-21T20:04:00Z" }, .epoch = .{ .seconds = 1363896240 }, .big = .{ .negative = false, .magnitude = &.{ 0, 1, 0, 0, 0, 0, 0, 0, 0, 0 } }, .uri = .{ .value = "http://www.example.com" } };
    const bytes = try written(value, .{});
    defer gpa.free(bytes);
    var parsed = try cbor.parse(Stamp, gpa, bytes, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(value.at.text, parsed.value.at.text);
    try std.testing.expectEqual(value.epoch.seconds, parsed.value.epoch.seconds);
    // The bignum's leading zero is not written.
    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 0, 0, 0, 0, 0, 0, 0 }, parsed.value.big.magnitude);
    try std.testing.expectEqualStrings(value.uri.value, parsed.value.uri.value);
    var big = try cbor.parse(cbor.Bignum, gpa, &bytesOf("c349010000000000000000"), .{});
    defer big.deinit();
    try std.testing.expect(big.value.negative);
    try std.testing.expectError(error.UnexpectedType, cbor.parse(cbor.Tagged(u8, 2), gpa, &bytesOf("c101"), .{}));
    try std.testing.expectError(error.UnsupportedValue, cbor.parse(cbor.DateTime, gpa, &bytesOf("c06474657374"), .{}));
}

test "a Bignum is a CBOR integer where one holds it" {
    // The item, whether it is negative, its magnitude, and the item read where it is not that one.
    inline for ([_]struct { []const u8, bool, []const u8, ?[]const u8 }{
        .{ "00", false, "", "c240" },
        .{ "05", false, "05", "c2420005" },
        .{ "20", true, "", "c340" },
        .{ "3903e7", true, "03e7", "c34203e7" },
        .{ "1bffffffffffffffff", false, "ffffffffffffffff", "c248ffffffffffffffff" },
        .{ "3bffffffffffffffff", true, "ffffffffffffffff", "c348ffffffffffffffff" },
        .{ "c249010000000000000000", false, "010000000000000000", "c24a00010000000000000000" },
        .{ "c349010000000000000000", true, "010000000000000000", null },
    }) |case| {
        const spelled, const negative, const magnitude, const other = case;
        const bytes = try written(cbor.Bignum{ .negative = negative, .magnitude = &bytesOf(magnitude) }, .{});
        defer gpa.free(bytes);
        try std.testing.expectEqualSlices(u8, &bytesOf(spelled), bytes);
        var parsed = try cbor.parse(cbor.Bignum, gpa, &bytesOf(spelled), .{});
        defer parsed.deinit();
        try std.testing.expectEqual(negative, parsed.value.negative);
        try std.testing.expectEqualSlices(u8, &bytesOf(magnitude), parsed.value.magnitude);
        if (other) |spelling| {
            var read = try cbor.parse(cbor.Bignum, gpa, &bytesOf(spelling), .{});
            defer read.deinit();
            const again = try written(read.value, .{});
            defer gpa.free(again);
            try std.testing.expectEqualSlices(u8, &bytesOf(spelled), again);
        }
    }
    try std.testing.expectError(error.UnexpectedType, cbor.parse(cbor.Bignum, gpa, &bytesOf("c105"), .{}));
    try std.testing.expectError(error.UnexpectedType, cbor.parse(cbor.Bignum, gpa, &bytesOf("6135"), .{}));
}

test "a length past the input is refused before anything is counted for it" {
    try std.testing.expectError(error.SyntaxError, cbor.parse([]const u8, gpa, &bytesOf("5bffffffffffffffff"), .{}));
    try std.testing.expectError(error.SyntaxError, cbor.parse([]const u64, gpa, &bytesOf("9bffffffffffffffff00"), .{}));
    try std.testing.expectError(error.SyntaxError, cbor.parse(Value, gpa, &bytesOf("bb7fffffffffffffff0000"), .{}));
    try std.testing.expectError(error.DepthLimit, cbor.parse(Value, gpa, &bytesOf("8181818100"), .{ .limits = .{ .depth = 3 } }));
    try std.testing.expectError(error.LengthLimit, cbor.parse(Value, gpa, &bytesOf("6461626364"), .{ .limits = .{ .string_bytes = .fromRaw(3) } }));
}

/// A generated item: every kind, nested a few levels.
fn item(case: *shakedown.Case, depth: u8) !Value {
    const s = case.source;
    const a = case.gpa;
    const kinds: u8 = if (depth == 0) 10 else 13;
    return switch (gen.intRange(s, u8, 0, kinds)) {
        0 => .{ .unsigned = gen.int(s, u64) },
        1 => .{ .negative = gen.int(s, u64) },
        2 => .{ .bytes = try gen.string(s, a, .{ .kind = .bytes, .max_len = 12 }) },
        3 => .{ .text = try gen.string(s, a, .{ .max_len = 12 }) },
        4 => .{ .boolean = gen.boolean(s) },
        5 => .null_value,
        6 => .undefined,
        7 => .{ .simple = gen.oneOf(s, u8, &.{ 0, 16, 19, 32, 200, 255 }) },
        8 => .{ .float = @bitCast(gen.int(s, u64)) },
        9 => .{ .float = gen.oneOf(s, f64, &.{ 0.0, -0.0, 1.5, 65504.0, 100000.0, 1.1, std.math.inf(f64) }) },
        10 => .{ .unsigned = gen.intRange(s, u64, 0, 30) },
        11 => blk: {
            const items = try a.alloc(Value, gen.intRange(s, usize, 0, 3));
            for (items) |*v| v.* = try item(case, depth - 1);
            break :blk .{ .array = items };
        },
        12 => blk: {
            const entries = try a.alloc(cbor.Entry, gen.intRange(s, usize, 0, 3));
            for (entries) |*e| e.* = .{ .key = try item(case, depth - 1), .value = try item(case, depth - 1) };
            break :blk .{ .map = entries };
        },
        else => blk: {
            const inner = try a.create(Value);
            inner.* = try item(case, depth - 1);
            break :blk .{ .tag = .{ .number = gen.oneOf(s, u64, &.{ 0, 24, 255, 1 << 40 }), .value = inner } };
        },
    };
}

fn roundTrip(_: void, case: *shakedown.Case) anyerror!void {
    const value = try item(case, 3);
    var out: std.Io.Writer.Allocating = .init(case.gpa);
    try cbor.write(&out.writer, value, .{});
    case.note("cbor: {x}", .{out.written()});
    var parsed = try cbor.parse(Value, case.gpa, out.written(), .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.eql(value));
    // Truncated anywhere, it is refused, never read as something else.
    for (0..out.written().len) |end| {
        if (cbor.parse(Value, case.gpa, out.written()[0..end], .{})) |p| {
            var cut = p;
            cut.deinit();
            return error.TestUnexpectedResult;
        } else |_| {}
    }
    // In a deterministic profile, written again it is the same bytes.
    var det: std.Io.Writer.Allocating = .init(case.gpa);
    if (cbor.write(&det.writer, value, .{ .profile = .{ .deterministic = case.gpa } })) {
        var again = try cbor.parse(Value, case.gpa, det.written(), .{});
        defer again.deinit();
        var twice: std.Io.Writer.Allocating = .init(case.gpa);
        try cbor.write(&twice.writer, again.value, .{ .profile = .{ .deterministic = case.gpa } });
        try std.testing.expectEqualSlices(u8, det.written(), twice.written());
    } else |err| try std.testing.expectEqual(error.DuplicateField, err);
}

test "fuzz: generated items read back as they were, truncated nowhere, deterministic twice the same" {
    try shakedown.check(gpa, {}, roundTrip, .{ .cases = 600 });
}

fn anyBytes(_: void, case: *shakedown.Case) anyerror!void {
    const input = try gen.string(case.source, case.gpa, .{ .kind = .bytes, .max_len = 64 });
    case.note("input: {x}", .{input});
    const options: cbor.ParseOptions = .{ .limits = .{ .work = 1 << 16, .depth = 32 } };
    var parsed = cbor.parse(Value, case.gpa, input, options) catch return;
    defer parsed.deinit();
    // An item is one passed over too, and written back as it came.
    var raw = try cbor.parse(cbor.Raw, case.gpa, input, options);
    defer raw.deinit();
    var kept: std.Io.Writer.Allocating = .init(case.gpa);
    try cbor.write(&kept.writer, raw.value, .{});
    try std.testing.expectEqualSlices(u8, input, kept.written());
    // What was read, written and read again, is the same item.
    var out: std.Io.Writer.Allocating = .init(case.gpa);
    try cbor.write(&out.writer, parsed.value, .{});
    var again = try cbor.parse(Value, case.gpa, out.written(), .{});
    defer again.deinit();
    try std.testing.expect(again.value.eql(parsed.value));
}

test "fuzz: any bytes are an item or refused, and an item read is written as itself" {
    try shakedown.check(gpa, {}, anyBytes, .{ .cases = 3000 });
}

test "text_or_bytes is a text string when the bytes are UTF-8 and a byte string otherwise" {
    const OsName = struct {
        name: []const u8,
        pub const strand = .{ .fields = .{ .name = .{ .as = .text_or_bytes } } };
    };
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    for ([_][]const u8{ "caf\u{e9}", "", "a\xffb" }) |name| {
        var buffer: [64]u8 = undefined;
        var out = std.Io.Writer.fixed(&buffer);
        try cbor.write(&out, OsName{ .name = name }, .{});
        // The map's one entry: the key "name", then the value's major type.
        const major = out.buffered()[6] >> 5;
        try std.testing.expectEqual(@as(u8, if (std.unicode.utf8ValidateSlice(name)) 3 else 2), major);
        try std.testing.expectEqualSlices(u8, name, (try cbor.parseLeaky(OsName, a, out.buffered(), .{})).name);
    }
}

test "a value passed over nests its tags no deeper than the depth limit, and no call a tag" {
    const Named = struct { n: u8 = 0 };
    const million = try gpa.alloc(u8, 1_000_000 + 4);
    defer gpa.free(million);
    // {"x": 0(0(0(... 0))))}
    @memset(million, 0xc0);
    million[0..3].* = .{ 0xa1, 0x61, 'x' };
    million[million.len - 1] = 0;
    try std.testing.expectError(error.DepthLimit, cbor.parse(cbor.Raw, gpa, million[3..], .{}));
    try std.testing.expectError(error.DepthLimit, cbor.parse(Named, gpa, million, .{ .ignore_unknown_fields = true }));
    var sink: std.Io.Writer.Discarding = .init(&.{});
    try std.testing.expectError(error.DepthLimit, cbor.write(&sink.writer, cbor.Raw{ .bytes = million[3..] }, .{}));
    try std.testing.expectEqual(@as(u64, 0), sink.fullCount());

    // A tag costs the same depth whatever takes the value: at the limit all do, past it none.
    const tags = million[million.len - 8 ..];
    inline for (.{ Value, cbor.Raw }) |T| {
        var at = try cbor.parse(T, gpa, tags, .{ .limits = .{ .depth = 8 } });
        at.deinit();
        try std.testing.expectError(error.DepthLimit, cbor.parse(T, gpa, tags, .{ .limits = .{ .depth = 7 } }));
    }
    // One read as an event first, then passed over.
    const Peeked = struct {
        pub fn strandDeserialize(access: anytype) @TypeOf(access.*).Error!@This() {
            _ = try access.peek();
            try access.skip();
            return .{};
        }
    };
    var peeked = try cbor.parse(Peeked, gpa, tags, .{ .limits = .{ .depth = 8 } });
    peeked.deinit();
    try std.testing.expectError(error.DepthLimit, cbor.parse(Peeked, gpa, million[3..], .{}));
}

test "a raw item is written back whatever its encoding, with no memory" {
    // Chunked strings, one empty, one in a key; an indefinite array and map; a tagged chunked string.
    inline for (.{ "7f61616162ff", "5f42010243030405ff", "7fff", "bf7f6161ff01ff", "9f7f6161ffff", "c07f6161ff", "a15f4101ff5f4102ff" }) |hex| {
        const input = bytesOf(hex);
        const read = try cbor.parseLeaky(cbor.Raw, std.testing.failing_allocator, &input, .{});
        try std.testing.expectEqualSlices(u8, &input, read.bytes);
        var buffer: [32]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buffer);
        try cbor.write(&out, read, .{});
        try std.testing.expectEqualSlices(u8, &input, out.buffered());
    }
    // Deeper than the decoder keeps frames without memory.
    const levels = 200;
    const limits: core.Limits = .{ .depth = levels };
    const deep: [levels + 1]u8 = @as([levels]u8, @splat(0x81)) ++ [_]u8{0};
    var buffer: [levels + 1]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try cbor.write(&out, cbor.Raw{ .bytes = &deep }, .{ .limits = limits });
    try std.testing.expectEqualSlices(u8, &deep, out.buffered());
    // What is not one well-formed item is refused: chunks of another type, a chunk
    // that is chunked, no break, a key with no value, an item too many, one too few.
    inline for (.{ "7f4161ff", "7f7f6161ffff", "7f6161", "bf6161ff", "0000", "8201", "9f01", "ff", "a1", "c0" }) |hex| {
        try std.testing.expectError(error.InvalidRaw, cbor.write(&out, cbor.Raw{ .bytes = &bytesOf(hex) }, .{}));
        try std.testing.expectError(error.SyntaxError, cbor.parse(cbor.Raw, gpa, &bytesOf(hex), .{}));
    }
}

test "a deterministic profile refuses a raw item, whatever its bytes" {
    const Envelope = struct { body: cbor.Raw };
    // {_ "b": 1, "a": 2}, which no deterministic profile writes, and 0, which each does.
    inline for (.{ "bf616201616102ff", "00" }) |hex| {
        const payload = bytesOf(hex);
        const envelope: Envelope = .{ .body = .{ .bytes = &payload } };
        for ([_]cbor.Profile{ .{ .deterministic = gpa }, .{ .length_first = gpa } }) |profile| {
            var sink: std.Io.Writer.Allocating = .init(gpa);
            defer sink.deinit();
            try std.testing.expectError(error.UnsupportedValue, cbor.write(&sink.writer, envelope.body, .{ .profile = profile }));
            try std.testing.expectEqualSlices(u8, "", sink.written());
            // The map around it has begun, and nothing of the raw item follows.
            try std.testing.expectError(error.UnsupportedValue, cbor.write(&sink.writer, envelope, .{ .profile = profile }));
            try std.testing.expectEqualSlices(u8, &bytesOf("a1"), sink.written());
        }
    }
    // Read as a value, it is written in the profile.
    var value = try cbor.parse(Value, gpa, &bytesOf("bf616201616102ff"), .{});
    defer value.deinit();
    const out = try written(value.value, .{ .profile = .{ .deterministic = gpa } });
    defer gpa.free(out);
    try std.testing.expectEqualSlices(u8, &bytesOf("a2616102616201"), out);
}

test "an array of no stated length past the limit of items is ItemLimit, as one that states it is" {
    for ([_][]const u8{ &bytesOf("83010203"), &bytesOf("9f010203ff") }) |bytes| {
        try std.testing.expectError(error.ItemLimit, cbor.parse([]const u32, gpa, bytes, .{ .limits = .{ .container_items = 2 } }));
        var fits = try cbor.parse([]const u32, gpa, bytes, .{ .limits = .{ .container_items = 3 } });
        defer fits.deinit();
        try std.testing.expectEqualSlices(u32, &.{ 1, 2, 3 }, fits.value);
    }
}

test "a value passed over is held to the limits a value read is" {
    const Named = struct { n: u8 = 0 };
    inline for (.{
        .{ "a1617863616263", core.Limits{ .string_bytes = .fromRaw(2) }, error.LengthLimit },
        .{ "a161787f6161626263ff", core.Limits{ .string_bytes = .fromRaw(2) }, error.LengthLimit },
        .{ "a16178a16361626300", core.Limits{ .key_bytes = .fromRaw(2) }, error.LengthLimit },
        .{ "a16178a17f6161626263ff00", core.Limits{ .key_bytes = .fromRaw(2) }, error.LengthLimit },
        .{ "a161781903e8", core.Limits{ .numeric_bytes = .fromRaw(1) }, error.LengthLimit },
        .{ "a161789f000000ff", core.Limits{ .container_items = 2 }, error.ItemLimit },
        .{ "a16178bf000000000000ff", core.Limits{ .container_items = 2 }, error.ItemLimit },
        .{ "a1617883000000", core.Limits{ .items = 4 }, error.ItemLimit },
        .{ "a16178818100", core.Limits{ .depth = 2 }, error.DepthLimit },
    }) |case| {
        const bytes = bytesOf(case[0]);
        const limits: core.Limits = case[1];
        try std.testing.expectError(case[2], cbor.parse(Named, gpa, &bytes, .{ .ignore_unknown_fields = true, .limits = limits }));
        var parsed = try cbor.parse(Named, gpa, &bytes, .{ .ignore_unknown_fields = true });
        parsed.deinit();
    }
}

test "text is checked once, by the decoder, wherever it stands" {
    // What the core asks before it checks a text itself.
    comptime std.debug.assert(cbor.capabilities.utf8_text);
    const Named = struct { n: u8 = 0 };
    // 0xff alone: a text, a chunk of one, a key, a member passed over and its key.
    inline for (.{ "61ff", "7f61ffff", "a161ff00", "a1616161ff", "a17f61ffff00" }) |hex| {
        try std.testing.expectError(error.InvalidUtf8, cbor.parse(Value, gpa, &bytesOf(hex), .{}));
        try std.testing.expectError(error.InvalidUtf8, cbor.parse(cbor.Raw, gpa, &bytesOf(hex), .{}));
    }
    inline for (.{ "a161ff00", "a1616161ff", "a16161a161ff00" }) |hex| {
        try std.testing.expectError(error.InvalidUtf8, cbor.parse(Named, gpa, &bytesOf(hex), .{ .ignore_unknown_fields = true }));
    }
    // A character cut in two by its chunks is not text (RFC 8949, 3.2.3).
    try std.testing.expectError(error.InvalidUtf8, cbor.parse([]const u8, gpa, &bytesOf("7f61c361a9ff"), .{}));
}

test "a map's entries are allocated once, at the count its head gives" {
    const n = 1000;
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(gpa);
    try input.appendSlice(gpa, &.{ 0xb9, n >> 8, n & 0xff });
    for (0..n) |i| try input.appendSlice(gpa, &.{ 0x19, @intCast(i >> 8), @intCast(i & 0xff), 0x07 });

    var typed = try cbor.parse(core.Pairs(u32, u32), gpa, input.items, .{});
    defer typed.deinit();
    try std.testing.expectEqual(n, typed.value.items.len);
    try std.testing.expectEqual(n * @sizeOf(core.Pair(u32, u32)), typed.requested_peak);
    // And a dynamic value's are the pairs read, with no copy.
    var dynamic = try cbor.parse(Value, gpa, input.items, .{});
    defer dynamic.deinit();
    try std.testing.expectEqual(n, dynamic.value.map.len);
    try std.testing.expectEqual(n * @sizeOf(cbor.Entry), dynamic.requested_peak);
}

test "a sorted document of many maps allocates as its largest does" {
    const Row = struct { zeta: u32, alpha: struct { y: u8, x: u8 }, mid: bool };
    const rows = try gpa.alloc(Row, 1000);
    defer gpa.free(rows);
    for (rows, 0..) |*row, i| row.* = .{ .zeta = @intCast(i), .alpha = .{ .y = 1, .x = 2 }, .mid = i % 2 == 0 };
    var counted: std.testing.FailingAllocator = .init(gpa, .{});
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try cbor.write(&out.writer, @as([]const Row, rows), .{ .profile = .{ .deterministic = counted.allocator() } });
    try std.testing.expect(counted.allocations < 50);
    var back = try cbor.parse([]const Row, gpa, out.written(), .{});
    defer back.deinit();
    try std.testing.expectEqualSlices(Row, rows, back.value);
    // Each map's own keys are in order, inside another and out.
    const first = out.written()[0..40];
    const places = [_]?usize{ std.mem.find(u8, first, "mid"), std.mem.find(u8, first, "zeta"), std.mem.find(u8, first, "alpha") };
    try std.testing.expect(places[0].? < places[1].? and places[1].? < places[2].?);
    try std.testing.expect(std.mem.findScalar(u8, first, 'x').? < std.mem.findScalar(u8, first, 'y').?);
}
