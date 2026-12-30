//! JSON-native dynamic values retain validated numeric lexemes and object order.
//! A format whose numbers are binary (CBOR, MessagePack) has no lexemes: its
//! numbers are spelled here as they are read, and written to it as numbers.
const std = @import("std");
const aegis = @import("aegis");
const json5_tokens = @import("json5.zig");
const strings = @import("text.zig");
const WireDecoder = @import("Decoder.zig").Dialect(.json);
const core = @import("../core.zig");
const edit = @import("../core/edit.zig");
/// An object's member: the core's key and value pair, so the pairs an object
/// is read as are its members, with no copy.
pub const Member = core.Pair([]const u8, Value);
pub const Value = union(enum) {
    /// Null is one of its values: it reads null itself.
    pub const strand_nullable = true;
    /// Any JSON value: its schema admits everything.
    pub const strand_json_schema = "true";
    null_value,
    boolean: bool,
    /// As it was written; from a format whose numbers are binary, an integer's
    /// decimal digits, or the shortest spelling that reads back as a float.
    number: []const u8,
    string: []const u8,
    array: []const Value,
    object: []const Member,
    pub fn strandDeserialize(access: anytype) @TypeOf(access.*).Error!Value {
        // Every number of JSON's own is a lexeme: its decoder compiles no
        // spelling of one.
        const as_written = @TypeOf(access.*).Format == WireDecoder.Format;
        return switch (try access.peek()) {
            .none => blk: {
                _ = try access.read(?bool);
                break :blk .null_value;
            },
            .boolean => .{ .boolean = try access.read(bool) },
            .number => .{ .number = try access.number() },
            .integer => if (comptime as_written) error.UnexpectedType else .{ .number = try integerSpelling(access) },
            .floating => |exact| if (comptime as_written) error.UnexpectedType else .{ .number = try floatSpelling(exact, access) },
            .text => .{ .string = try access.read([]const u8) },
            .begin => |header| if (header.kind == .sequence)
                .{ .array = try access.read([]const Value) }
            else
                .{ .object = try access.readPairs([]const u8, Value) },
            else => error.UnexpectedType,
        };
    }
    pub fn strandSerialize(self: Value, access: anytype) @TypeOf(access.*).Error!void {
        switch (self) {
            .null_value => try access.write(@as(?bool, null)),
            .boolean => |v| try access.write(v),
            .string => |v| try access.write(v),
            .array => |v| try access.writeSequence(v),
            .object => |v| try access.writePairs(v),
            .number => |v| {
                // One number, as JSON5 spells one, which takes in JSON's: the
                // writer checks it as its dialect reads it, so a JSON5 spelling
                // is refused as JSON.
                try access.chargeWork(v.len);
                if (!json5_tokens.validNumber(v)) return error.InvalidRaw;
                if (comptime @TypeOf(access.*).Format == WireDecoder.Format) try access.lexeme(WireDecoder.Format, v) else try writeNumber(v, access);
            },
        }
    }

    /// Whether two values are the same: a number by its value, however it is
    /// spelled (`1`, `1.0` and `10e-1`), nothing rounded; text by what it says,
    /// escapes read; an object by its members' names and values in any order,
    /// as JSON gives a member no place among the others.
    ///
    /// Allocates nothing. Two objects whose names come in one order are compared
    /// in one pass; two in unrelated orders cost up to the square of their
    /// members, which nothing here limits: a caller that compares large objects
    /// out of order sorts their members first, or indexes one of them.
    pub fn eql(a: Value, b: Value) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .null_value => true,
            .boolean => |x| x == b.boolean,
            .number => |x| json5_tokens.sameNumber(x, b.number),
            .string => |x| std.mem.eql(u8, x, b.string),
            .array => |x| x.len == b.array.len and for (x, b.array) |p, q| {
                if (!p.eql(q)) break false;
            } else true,
            .object => |x| core.sameEntries([]const u8, Value, x, b.object),
        };
    }
    /// The value of an object's member `name`, if the value is an object that
    /// has one.
    pub fn get(self: Value, name: []const u8) ?Value {
        if (self != .object) return null;
        for (self.object) |member| if (std.mem.eql(u8, member.key, name)) return member.value;
        return null;
    }
    /// The value at `text`, a JSON Pointer (RFC 6901): empty for this value,
    /// else each token after a `/`, a member's name in an object
    /// and a position in an array, with `~1` for a `/` and `~0` for a `~`. Null
    /// where there is none.
    pub fn pointer(self: Value, text: []const u8) error{InvalidPointer}!?Value {
        return edit.valueAt(Value, self, text, step);
    }
    fn step(self: Value, token: edit.Token) ?Value {
        switch (self) {
            .object => |members| for (members) |member| if (token.is(member.key)) return member.value,
            .array => |items| return edit.elementAt(Value, items, token),
            else => {},
        }
        return null;
    }
};

/// The decimal digits of the integer read next, of 128 bits at most.
fn integerSpelling(access: anytype) @TypeOf(access.*).Error![]const u8 {
    // The longest, the least i128: a minus and 39 digits.
    var buffer: [40]u8 = undefined;
    return kept(strings.decimal(&buffer, try access.read(i128)), access);
}

/// The shortest spelling that reads back as `exact`, the float read next.
/// JSON has none for one that is not finite, which is `UnsupportedValue`.
fn floatSpelling(exact: f128, access: anytype) @TypeOf(access.*).Error![]const u8 {
    if (!std.math.isFinite(exact)) return error.UnsupportedValue;
    const value = try access.read(f64);
    if (@as(f128, value) != exact) return error.InexactNumber;
    var buffer: [64]u8 = undefined;
    const magnitude = @abs(value);
    // Below 2^53 the digits of a whole float are the integer it is. From there
    // the shortest can be those of another integer near it, so they are spelled
    // with an exponent, as a float alone is.
    const decimals = magnitude == 0 or (magnitude >= 1e-7 and magnitude < 1 << 53);
    const spelling = (if (decimals) std.mem.print(&buffer, "{}", .{value}) else std.mem.print(&buffer, "{e}", .{value})) catch aegis.assert.never("64 bytes hold a double's shortest form in either layout");
    return kept(spelling, access);
}

/// `spelling` in the result's storage.
fn kept(spelling: []const u8, access: anytype) @TypeOf(access.*).Error![]const u8 {
    try access.chargeWork(spelling.len);
    const copy = try access.alloc(u8, spelling.len);
    @memcpy(copy, spelling);
    return copy;
}

/// `lexeme`, one number as JSON5 spells one, written as a number of a format
/// that is not JSON: an integer where it is spelled as one, never rounded, and
/// otherwise the nearest double. `NumberOutOfRange` where the format's
/// integers or a double do not reach it.
fn writeNumber(lexeme: []const u8, access: anytype) @TypeOf(access.*).Error!void {
    if (integral(lexeme)) return access.write(json5_tokens.integer(i128, lexeme, access.context) catch |err| return refusal(err));
    return access.write(json5_tokens.floating(f64, lexeme, false, access.context) catch |err| return refusal(err));
}

/// Whether `lexeme` is spelled as an integer: digits alone, decimal or
/// hexadecimal. `-0` is not one: only a float has a negative zero.
fn integral(lexeme: []const u8) bool {
    const negative = lexeme[0] == '-';
    const unsigned = lexeme[@intFromBool(negative or lexeme[0] == '+')..];
    const hexadecimal = unsigned.len > 1 and (unsigned[1] == 'x' or unsigned[1] == 'X');
    const digits = if (hexadecimal) unsigned[2..] else unsigned;
    if (negative and std.mem.allEqual(u8, digits, '0')) return false;
    return hexadecimal or std.mem.findNone(u8, digits, "0123456789") == null;
}

/// Why a number that is checked is not written.
fn refusal(err: core.DecodeError) error{ WorkLimit, NumberOutOfRange } {
    return switch (err) {
        error.WorkLimit => error.WorkLimit,
        else => error.NumberOutOfRange,
    };
}
