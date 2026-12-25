//! ZON number literals as the Zig language spells them, read into any integer
//! or float width. The grammar is std's own `parseNumberLiteral`, so what is a
//! number here is what is a number to `std.zon`; the value is read here, with
//! checked arithmetic, because std reads integers to 64 bits and floats to
//! `f128` and this core promises the destination's width.
const std = @import("std");
const aegis = @import("aegis");
const core = @import("../core.zig");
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
/// A literal's exponent, its `e` first; none is zero.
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

fn integralHex(comptime W: type, body: []const u8) core.DecodeError!W {
    const value = std.fmt.parseFloat(f128, body) catch return error.SyntaxError;
    if (!std.math.isFinite(value) or value != @floor(value)) return error.InexactNumber;
    if (value >= std.math.ldexp(@as(f128, 1), @typeInfo(W).int.bits)) return error.NumberOutOfRange;
    return @intFromFloat(value);
}

/// A float from a literal, correctly rounded to `T` once. An integer literal is
/// a float, as in std. `exact` refuses a value `T` cannot hold; it is decided
/// in `f128`, so a decimal with more digits than `f128` keeps is refused.
pub fn floating(comptime T: type, spelling: []const u8, exact: bool, c: *core.Context) core.DecodeError!T {
    try c.chargeWork(spelling.len);
    const negative = spelling.len != 0 and spelling[0] == '-';
    const body = if (negative) spelling[1..] else spelling;
    if (body.len == 0 or !std.ascii.isDigit(body[0])) return error.SyntaxError;
    const kind = literal.parseNumberLiteral(body);
    if (negative and kind == .int and kind.int == 0) return error.SyntaxError;
    // std's float reader overflows on some literals with an underscore (`0.0_05e94`) and
    // misreads others (`1.0_05e94` as 1.00e94), so it is given the digits alone.
    var buffer: [1024]u8 = undefined;
    var room: std.heap.BufferFirstAllocator = .init(&buffer, c.allocator());
    const plain = if (kind == .float or (kind == .big_int and kind.big_int == .decimal)) try withoutUnderscores(room.allocator(), body, c) else body;
    defer if (plain.ptr != body.ptr) room.allocator().free(plain);
    const value: T = switch (kind) {
        .failure => return error.SyntaxError,
        .float => std.fmt.parseFloat(T, plain) catch return error.SyntaxError,
        .int, .big_int => try wholeAsFloat(T, kind, plain),
    };
    if (!std.math.isFinite(value)) return error.NumberOutOfRange;
    if (exact and !try isExact(T, value, kind, plain)) return error.InexactNumber;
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

/// A whole number's literal as the nearest `T`, rounded once; a decimal one
/// past 64 bits without its underscores.
fn wholeAsFloat(comptime T: type, kind: literal.Result, body: []const u8) core.DecodeError!T {
    return switch (kind) {
        .int => |small| @floatFromInt(small),
        .big_int => |base| switch (base) {
            .decimal => std.fmt.parseFloat(T, body) catch error.SyntaxError,
            .binary => bitsAsFloat(T, body[2..], 1),
            .octal => bitsAsFloat(T, body[2..], 3),
            .hex => bitsAsFloat(T, body[2..], 4),
        },
        else => unreachable,
    };
}

/// Digits of `width` bits each. The first 120 bits or more are kept, past what
/// any float holds, and the lowest of them says whether any after them was
/// set: what a rounding looks at, however long the number is.
fn bitsAsFloat(comptime T: type, spelled: []const u8, comptime width: u3) core.DecodeError!T {
    var kept: u128 = 0;
    var dropped: i32 = 0;
    for (spelled) |byte| {
        if (byte == '_') continue;
        const digit = std.fmt.charToDigit(byte, 1 << @as(u8, width)) catch return error.SyntaxError;
        if (kept >> 120 == 0) {
            kept = (kept << width) | digit;
        } else {
            if (digit != 0) kept |= 1;
            dropped +|= width;
        }
    }
    return std.math.ldexp(@as(T, @floatFromInt(kept)), dropped);
}

fn isExact(comptime T: type, value: T, kind: literal.Result, body: []const u8) core.DecodeError!bool {
    const reference: f128 = switch (kind) {
        .float => std.fmt.parseFloat(f128, body) catch return error.SyntaxError,
        .int => |small| @floatFromInt(small),
        .big_int => @as(f128, try wholeAsFloat(f128, kind, body)),
        .failure => unreachable,
    };
    return @as(f128, value) == reference;
}
