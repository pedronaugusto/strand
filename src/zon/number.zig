//! ZON number literals as the Zig language spells them, read into any integer
//! or float width. The grammar is std's own `parseNumberLiteral`, so what is a
//! number here is what is a number to `std.zon`; the value is read here, with
//! checked arithmetic, because std reads integers to 64 bits and floats to
//! `f128` and this core promises the destination's width.
const std = @import("std");
const aegis = @import("aegis");
const core = @import("../core.zig");
const radix = @import("../core/radix.zig");
const json = @import("../json/number.zig");
const literal = std.zig.number_literal;

/// Whether `body`, which begins with a digit, is a number literal Zig reads,
/// after a minus where `negative`. A negative zero is `-0.0`, never `-0`.
pub fn valid(body: []const u8, negative: bool) bool {
    return switch (literal.parseNumberLiteral(body)) {
        .failure => false,
        .int => |small| !negative or small != 0,
        .big_int => true,
        .float => |base| switch (base) {
            .decimal => true,
            // std's grammar passes `0x.p1`, which has no digit and so no value.
            .hex => std.ascii.isHex(body[2]) or std.ascii.isHex(body[3]),
        },
    };
}

/// An integer from a literal, with its sign if it has one. An integral float
/// literal (`1.0`, `2e3`) is an integer, as in std.
pub fn integer(comptime T: type, spelling: []const u8, c: *core.Context) core.DecodeError!T {
    try c.chargeWork(spelling.len);
    // Wide enough for a digit and a radix, whatever the destination holds.
    return wide(T, @Int(.unsigned, @max(@typeInfo(T).int.bits, 8)), spelling);
}

fn wide(comptime T: type, comptime W: type, spelling: []const u8) core.DecodeError!T {
    const negative = spelling.len != 0 and spelling[0] == '-';
    const body = if (negative) spelling[1..] else spelling;
    if (body.len == 0 or !std.ascii.isDigit(body[0])) return error.SyntaxError;
    const value: W = switch (literal.parseNumberLiteral(body)) {
        .failure => return error.SyntaxError,
        // Zig's own refusal: a negative zero is `-0.0`, never `-0`.
        .int => |small| if (negative and small == 0) return error.SyntaxError else std.math.cast(W, small) orelse return error.NumberOutOfRange,
        .big_int => |base| try digits(W, body, @backingInt(base)),
        .float => |base| switch (base) {
            .decimal => try integralDecimal(W, body),
            .hex => try integralHex(W, body),
        },
    };
    return signed(T, W, value, negative);
}

/// A magnitude and a sign as the destination: nothing is truncated.
fn signed(comptime T: type, comptime W: type, value: W, negative: bool) core.DecodeError!T {
    const info = @typeInfo(T).int;
    if (info.signedness == .unsigned) {
        if (negative and value != 0) return error.NumberOutOfRange;
        return std.math.cast(T, value) orelse error.NumberOutOfRange;
    }
    if (negative) {
        // The magnitude of the minimum is one past the maximum.
        const limit: W = if (info.bits == 0) 0 else @as(W, 1) << (info.bits - 1);
        if (value > limit) return error.NumberOutOfRange;
        if (value == limit) return std.math.minInt(T);
        return -@as(T, @intCast(value)); // safe: below the minimum's magnitude, so within the destination.
    }
    return std.math.cast(T, value) orelse error.NumberOutOfRange;
}

/// The digits of an integer literal that does not fit 64 bits, `_` skipped.
fn digits(comptime W: type, body: []const u8, base: u8) core.DecodeError!W {
    var at: usize = if (base == 10) 0 else 2;
    var value: W = 0;
    while (at < body.len) : (at += 1) {
        const byte = body[at];
        if (byte == '_') continue;
        const digit = std.fmt.charToDigit(byte, base) catch return error.SyntaxError;
        value = (aegis.int.Checked(W).init(value).mul(base) catch return error.NumberOutOfRange).raw();
        value = (aegis.int.Checked(W).init(value).add(digit) catch return error.NumberOutOfRange).raw();
    }
    return value;
}

/// A decimal literal with a fraction or an exponent, if its value is whole:
/// digits and a power of ten, never a rounded float.
fn integralDecimal(comptime W: type, body: []const u8) core.DecodeError!W {
    const end = std.mem.findAny(u8, body, "eE") orelse body.len;
    var count: i64 = 0;
    var fraction: i64 = 0;
    var in_fraction = false;
    for (body[0..end]) |byte| switch (byte) {
        '_' => {},
        '.' => in_fraction = true,
        else => {
            count += 1;
            if (in_fraction) fraction += 1;
        },
    };
    // The point stands `scale` digits after the last one, or before the last
    // `-scale`: those are a fraction, zeros in a whole number, and no part of
    // the value, so they are not held to its width.
    const scale = exponentOf(body[end..]) - fraction;
    var whole = count + @min(scale, 0);
    var value: W = 0;
    for (body[0..end]) |byte| {
        if (byte == '_' or byte == '.') continue;
        const digit = byte - '0';
        if (whole <= 0) {
            if (digit != 0) return error.InexactNumber;
            continue;
        }
        whole -= 1;
        value = (aegis.int.Checked(W).init(value).mul(10) catch return error.NumberOutOfRange).raw();
        value = (aegis.int.Checked(W).init(value).add(digit) catch return error.NumberOutOfRange).raw();
    }
    if (value == 0) return 0;
    // Each factor of ten is a digit: past the width of W there is no value.
    if (scale > @typeInfo(W).int.bits) return error.NumberOutOfRange;
    var factors = scale;
    while (factors > 0) : (factors -= 1) value = (aegis.int.Checked(W).init(value).mul(10) catch return error.NumberOutOfRange).raw();
    return value;
}
/// A literal's exponent, its `e` or `p` first; none is zero.
fn exponentOf(spelled: []const u8) i64 {
    if (spelled.len == 0) return 0;
    const signed_at_one = spelled[1] == '+' or spelled[1] == '-'; // an exponent has a digit, so a byte after its `e`
    var magnitude: i64 = 0;
    for (spelled[if (signed_at_one) 2 else 1..]) |byte| {
        if (byte == '_') continue;
        // Past this the value is out of range or zero whatever the digits say.
        if (magnitude < 1 << 40) magnitude = magnitude * 10 + (byte - '0');
    }
    return if (spelled[1] == '-') -magnitude else magnitude;
}

/// A hexadecimal literal with a point or an exponent, if its value is whole:
/// digits and a power of two, never a rounded float.
fn integralHex(comptime W: type, body: []const u8) core.DecodeError!W {
    const end = std.mem.findAny(u8, body, "pP") orelse body.len;
    var count: i64 = 0;
    var fraction: i64 = 0;
    var in_fraction = false;
    for (body[2..end]) |byte| switch (byte) {
        '_' => {},
        '.' => in_fraction = true,
        else => {
            count += 1;
            if (in_fraction) fraction += 1;
        },
    };
    if (count == 0) return error.SyntaxError;
    // The power of two the last digit counts, and then the one each does.
    const scale = exponentOf(body[end..]) - 4 * fraction;
    var power = scale + 4 * count;
    var value: W = 0;
    for (body[2..end]) |byte| {
        if (byte == '_' or byte == '.') continue;
        const digit = std.fmt.charToDigit(byte, 16) catch return error.SyntaxError;
        power -= 4;
        // The bits of this digit that are a fraction: zeros in a whole number.
        const below: u3 = @intCast(std.math.clamp(-power, 0, 4)); // safe: clamped to the four bits of a digit.
        const under = @as(u8, 1) << below;
        if (digit % under != 0) return error.InexactNumber;
        value = (aegis.int.Checked(W).init(value).mul(16 / under) catch return error.NumberOutOfRange).raw();
        value = (aegis.int.Checked(W).init(value).add(digit / under) catch return error.NumberOutOfRange).raw();
    }
    if (value == 0) return 0;
    if (scale <= 0) return value;
    if (scale > @clz(value)) return error.NumberOutOfRange;
    return value << @intCast(scale); // safe: no more than the zeros above a value that is not zero.
}

/// A float from a literal, correctly rounded to `T` once. An integer literal is
/// a float, as in std. `exact` refuses a value `T` cannot hold, however many
/// digits it has.
pub fn floating(comptime T: type, spelling: []const u8, exact: bool, c: *core.Context) core.DecodeError!T {
    const negative = spelling.len != 0 and spelling[0] == '-';
    const body = if (negative) spelling[1..] else spelling;
    if (body.len == 0 or !std.ascii.isDigit(body[0])) return error.SyntaxError;
    const nearest: radix.Rounded(T) = switch (literal.parseNumberLiteral(body)) {
        .failure => return error.SyntaxError,
        .int => |small| whole: {
            if (negative and small == 0) return error.SyntaxError;
            const value: T = @floatFromInt(small);
            break :whole .{ .value = value, .exact = @as(f128, value) == @as(f128, @floatFromInt(small)) };
        },
        .big_int => |base| switch (base) {
            .decimal => return decimal(T, body, negative, exact, c),
            .binary => try radix.float(T, body[2..], 1, 0),
            .octal => try radix.float(T, body[2..], 3, 0),
            .hex => try radix.float(T, body[2..], 4, 0),
        },
        .float => |base| switch (base) {
            .decimal => return decimal(T, body, negative, exact, c),
            .hex => hex: {
                const end = std.mem.findAny(u8, body, "pP") orelse body.len;
                break :hex try radix.float(T, body[2..end], 4, exponentOf(body[end..]));
            },
        },
    };
    try c.chargeWork(spelling.len);
    if (!std.math.isFinite(nearest.value)) return error.NumberOutOfRange;
    if (exact and !nearest.exact) return error.InexactNumber;
    return if (negative) -nearest.value else nearest.value;
}

/// A decimal literal as a float: its digits are JSON's, once its `_`s are out.
fn decimal(comptime T: type, body: []const u8, negative: bool, exact: bool, c: *core.Context) core.DecodeError!T {
    // std's float reader overflows on some literals with an underscore (`0.0_05e94`) and
    // misreads others (`1.0_05e94` as 1.00e94), so it is given the digits alone.
    var buffer: [1024]u8 = undefined;
    var room: std.heap.BufferFirstAllocator = .init(&buffer, c.allocator());
    const plain = try withoutUnderscores(room.allocator(), body, c);
    defer if (plain.ptr != body.ptr) room.allocator().free(plain);
    const value = try json.floating(T, plain, exact, c);
    return if (negative) -value else value;
}

/// `body` without its `_`s: itself where it has none.
fn withoutUnderscores(allocator: std.mem.Allocator, body: []const u8, c: *const core.Context) core.DecodeError![]const u8 {
    const count = std.mem.countScalar(u8, body, '_');
    if (count == 0) return body;
    const out = allocator.alloc(u8, body.len - count) catch return if (c.allocation_limited) error.AllocationLimit else error.OutOfMemory;
    var at: usize = 0;
    for (body) |byte| if (byte != '_') {
        out[at] = byte;
        at += 1;
    };
    return out;
}
