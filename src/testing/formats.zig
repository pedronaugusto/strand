//! A value written and read back in one format or another, for what the one
//! mapping promises in all of them.
const std = @import("std");
const strand = @import("../strand.zig");
const descriptor = @import("../core/descriptor.zig");

/// The formats a record of scalars goes through. CSV is not among them: its
/// document is rows.
pub const of_records = .{ strand.json, strand.json.json5, strand.zon, strand.cbor, strand.msgpack, strand.toml, strand.yaml, strand.xml, strand.ini, strand.dotenv, strand.urlencoded };
/// The formats that hold lists and records inside a record.
pub const of_trees = .{ strand.json, strand.json.json5, strand.zon, strand.cbor, strand.msgpack, strand.toml, strand.yaml, strand.xml };

/// What `format` must be told to write anything: TOML an allocator, XML the
/// name of its root.
pub fn writing(comptime format: type) format.WriteOptions {
    if (format == strand.toml) return .{ .gpa = std.testing.allocator };
    if (format == strand.xml) return .{ .root = "root" };
    return .{};
}

/// `value` as `format` writes it, on `gpa`.
pub fn written(comptime format: type, gpa: std.mem.Allocator, value: anytype) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try format.write(&out.writer, value, writing(format));
    return out.toOwnedSlice();
}

/// `value` written by `format` and read back, borrowed and owned: the same
/// value each time.
pub fn expectRoundTrip(comptime format: type, value: anytype) !void {
    const gpa = std.testing.allocator;
    const bytes = try written(format, gpa, value);
    defer gpa.free(bytes);
    errdefer std.debug.print("written as {s}: {s}\n", .{ @typeName(format), bytes });
    var borrowed = try format.parse(@TypeOf(value), gpa, bytes, .{});
    defer borrowed.deinit();
    try expectSame(value, borrowed.value);
    var owned = try format.parseOwned(@TypeOf(value), gpa, bytes, .{});
    defer owned.deinit();
    @memset(bytes, 'x');
    try expectSame(value, owned.value);
}
/// The same data, a hash map's by its entries.
fn expectSame(expected: anytype, actual: @TypeOf(expected)) !void {
    if (!descriptor.same(@TypeOf(expected), expected, actual)) return error.TestExpectedEqual;
}
