//! Numbers written in a power of two's digits (binary, octal, hexadecimal), as
//! floats. Every digit is a run of the value's bits, so the nearest float is a
//! rounding of those bits, decided here once and to even, for every format
//! that has such a number and however many digits it has.
const std = @import("std");

/// The nearest `T` to a number, and whether it is the number itself.
pub fn Rounded(comptime T: type) type {
    return struct { value: T, exact: bool };
}

/// The number `digits` spell, each of them `width` bits (1 binary, 3 octal, 4
/// hexadecimal), times two to the `exponent`, as the nearest `T`: a number
/// halfway between two is the one whose last bit is zero, the subnormal ones
/// included. Past `T`'s range it is infinite, and not exact. A `.` among the
/// digits is the point, and each `_` is passed over. A byte that is no digit,
/// or no digit at all, is a syntax error.
pub fn float(comptime T: type, digits: []const u8, comptime width: u3, exponent: i64) error{SyntaxError}!Rounded(T) {
    // The first 120 bits and more are kept, past what any float holds, and of
    // those after them whether one is set: all a rounding looks at.
    var kept: u128 = 0;
    var lost = false;
    // The power of two the last bit kept counts.
    var scale = exponent;
    var any = false;
    var fraction = false;
    for (digits) |byte| {
        if (byte == '_') continue;
        if (byte == '.') {
            if (fraction) return error.SyntaxError;
            fraction = true;
            continue;
        }
        const digit = std.fmt.charToDigit(byte, 1 << @as(u8, width)) catch return error.SyntaxError;
        any = true;
        if (kept >> 120 == 0) {
            kept = (kept << width) | digit;
            if (fraction) scale -|= width;
        } else {
            lost = lost or digit != 0;
            if (!fraction) scale +|= width;
        }
    }
    if (!any) return error.SyntaxError;
    if (kept == 0) return .{ .value = 0, .exact = true };
    return nearest(T, kept, lost, scale);
}

/// `kept`, which is not zero, times two to the `scale`, and a part of its last
/// bit more where `lost`, as the nearest `T`.
fn nearest(comptime T: type, kept: u128, lost: bool, scale: i64) Rounded(T) {
    const fractional = std.math.floatFractionalBits(T);
    const bits: i64 = 128 - @as(i64, @clz(kept));
    const leading = scale +| (bits - 1);
    if (leading > std.math.floatExponentMax(T)) return .{ .value = std.math.inf(T), .exact = false };
    // The power of two the last bit of a `T` this large counts: no lower than
    // the smallest subnormal.
    const lowest: i64 = @max(leading -| fractional, std.math.floatExponentMin(T) - fractional);
    const drop = lowest -| scale;
    if (drop > bits) return .{ .value = 0, .exact = false };
    var significand = kept;
    var exact = !lost;
    if (drop > 0) {
        const below: u7 = @intCast(drop); // safe: above zero, and at most the bits kept, which are fewer than 128.
        const half = @as(u128, 1) << (below - 1);
        const remainder = kept & ((half << 1) - 1);
        significand = kept >> below;
        exact = exact and remainder == 0;
        if (remainder > half or (remainder == half and (lost or significand & 1 == 1))) significand += 1;
    } else {
        significand <<= @intCast(-drop); // safe: `lowest` is within a `T`'s bits of the leading one, so the shift is less than 128.
    }
    // The significand has no more bits than a `T` keeps, or is the power of two
    // above them, and `lowest` is no lower than a `T` reaches: neither step
    // rounds, and one rounded past the largest `T` is infinite.
    return .{
        .value = std.math.ldexp(@as(T, @floatFromInt(significand)), @intCast(lowest)), // safe: between a `T`'s least exponent and its greatest.
        .exact = exact,
    };
}

fn expectFloat(comptime T: type, want: T, exact: bool, digits: []const u8, comptime width: u3, exponent: i64) !void {
    const got = try float(T, digits, width, exponent);
    const Bits = @Int(.unsigned, @typeInfo(T).float.bits);
    try std.testing.expectEqual(@as(Bits, @bitCast(want)), @as(Bits, @bitCast(got.value)));
    try std.testing.expectEqual(exact, got.exact);
}

/// `n` as a `T` by integers alone: the highest bits a `T` keeps, one more
/// where what is below them is more than half, or half and they are odd.
fn wholeAsFloat(comptime T: type, n: u256) Rounded(T) {
    const precision = std.math.floatFractionalBits(T) + 1;
    const bits: u16 = 256 - @as(u16, @clz(n));
    // safe: no float keeps more than 113 bits.
    if (bits <= precision) return .{ .value = @floatFromInt(@as(u128, @intCast(n))), .exact = true };
    const below: u8 = @intCast(bits - precision); // safe: 256 bits less eleven at the least.
    const unit = @as(u256, 1) << below;
    const under = n % unit;
    var top = n / unit;
    if (under * 2 > unit or (under * 2 == unit and top % 2 == 1)) top += 1;
    var value: T = @floatFromInt(@as(u128, @intCast(top))); // safe: the bits a `T` keeps, or the power of two above them.
    for (0..below) |_| value *= 2;
    return .{ .value = value, .exact = under == 0 and std.math.isFinite(value) };
}

test "digits longer than a float are the nearest one, as the integer they spell is" {
    var prng: std.Random.DefaultPrng = .init(0x7261_6469_78);
    const random = prng.random();
    inline for (.{ f16, f32, f64, f80, f128 }) |T| {
        const precision = std.math.floatFractionalBits(T) + 1;
        for (0..2000) |round| {
            var n = random.int(u256) >> random.int(u8);
            // Half of them stand at a tie or one beside it.
            if (round % 2 == 0) {
                const top = (random.int(u256) >> (256 - precision)) | (@as(u256, 1) << (precision - 1));
                const below = random.uintLessThan(u8, 255 - precision) + 1;
                n = ((top << 1) | 1) << (below - 1);
                switch (random.uintLessThan(u8, 3)) {
                    0 => n += 1,
                    1 => n -= 1,
                    else => {},
                }
            }
            const want = wholeAsFloat(T, n);
            var buffer: [256]u8 = undefined;
            try expectFloat(T, want.value, want.exact, try std.mem.print(&buffer, "{x}", .{n}), 4, 0);
            try expectFloat(T, want.value, want.exact, try std.mem.print(&buffer, "{o}", .{n}), 3, 0);
            try expectFloat(T, want.value, want.exact, try std.mem.print(&buffer, "{b}", .{n}), 1, 0);
        }
    }
}

test "a number halfway between two floats is the even one, wherever it is" {
    inline for (.{ f16, f32, f64, f80, f128 }) |T| {
        const fractional = std.math.floatFractionalBits(T);
        const least = std.math.floatExponentMin(T) - fractional;
        const most = std.math.floatExponentMax(T);
        const tiny = std.math.floatTrueMin(T);
        const largest = std.math.floatMax(T);
        const infinite = std.math.inf(T);
        // 1 + half of its last bit, and the odd float after it with half of its own.
        const next = 1 + std.math.floatEps(T);
        try expectFloat(T, 1, false, "1." ++ zeros[0..fractional] ++ "1", 1, 0);
        try expectFloat(T, next, false, "1." ++ zeros[0..fractional] ++ "1" ++ zeros[0..300] ++ "1", 1, 0);
        try expectFloat(T, next + std.math.floatEps(T), false, "1." ++ zeros[0 .. fractional - 1] ++ "11", 1, 0);
        try expectFloat(T, next, true, "1." ++ zeros[0 .. fractional - 1] ++ "1", 1, 0);
        // About the smallest one.
        try expectFloat(T, tiny, true, "1", 1, least);
        try expectFloat(T, 0, false, "1", 1, least - 1);
        try expectFloat(T, 0, false, "1", 1, least - 2);
        try expectFloat(T, tiny, false, "1." ++ zeros[0..300] ++ "1", 1, least - 1);
        try expectFloat(T, 2 * tiny, false, "1.1", 1, least);
        try expectFloat(T, 2 * tiny, false, "10.1", 1, least);
        // The largest subnormal and half of a bit is the smallest normal one.
        try expectFloat(T, std.math.floatMin(T) - tiny, true, ones[0..fractional], 1, least);
        try expectFloat(T, std.math.floatMin(T), false, ones[0..fractional] ++ ".1", 1, least);
        // About the largest one.
        try expectFloat(T, largest, true, ones[0 .. fractional + 1], 1, most - fractional);
        try expectFloat(T, largest, false, ones[0 .. fractional + 1] ++ ".0" ++ ones[0..200], 1, most - fractional);
        try expectFloat(T, infinite, false, ones[0 .. fractional + 1] ++ ".1", 1, most - fractional);
        try expectFloat(T, infinite, false, "1", 1, most + 1);
    }
}
const zeros: [400]u8 = @splat('0');
const ones: [400]u8 = @splat('1');

test "a point, an exponent and digits far from it" {
    try expectFloat(f64, 0x1.8p1, true, "1.8", 4, 1);
    try expectFloat(f64, 0x1.8p1, true, "0_000.0_18", 4, 9);
    try expectFloat(f64, 15.875, true, "17.7", 3, 0);
    try expectFloat(f64, 1, true, "1" ++ zeros[0..400], 4, -1600);
    try expectFloat(f64, 1, true, "." ++ zeros[0..399] ++ "1", 4, 1600);
    try expectFloat(f64, 0, true, "000.000", 4, std.math.maxInt(i64));
    try expectFloat(f64, 0, false, "0.1", 4, std.math.minInt(i64));
    try expectFloat(f64, std.math.inf(f64), false, "10", 4, std.math.maxInt(i64));
    for ([_][]const u8{ "", ".", "_", "1g", "1.2.3", "-1" }) |digits| try std.testing.expectError(error.SyntaxError, float(f64, digits, 4, 0));
    try std.testing.expectError(error.SyntaxError, float(f64, "12", 1, 0));
}
