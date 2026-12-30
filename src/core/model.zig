//! Semantic events, consumed immediately. This is not a format DOM or token tape.
const std = @import("std");
const context = @import("context.zig");
pub const Kind = enum { sequence, tuple, named_tuple, map, record, variant, newtype, some, named_unit };
pub const Span = struct { bytes: []const u8, lifetime: context.Lifetime };
pub const Compound = struct { kind: Kind, len: ?usize = null, name: []const u8 = "" };
/// Typed hints accompany backend requests; they never override wire grammar.
pub const Request = struct {
    expected: context.Diagnostics.Expected = .unknown,
    integer_bits: usize = 0,
    float_bits: usize = 0,
    exact: bool = false,
    borrow: context.Borrow = .prefer,
    /// The type takes a null here: an optional. A format with no null of its
    /// own (an empty CSV field) spells one only where this says so.
    nullable: bool = false,
    /// The event is only being looked at, for a value that may then be kept as
    /// its bytes, whatever its size (`RawCheck.syntax`): a backend with
    /// `passSyntax` gives a container past the depth limit and a number past
    /// the length limit, and what reads either refuses it.
    ahead: bool = false,
};
/// Unsigned little-endian magnitude. Formats can supply any Zig integer width.
/// Textual decimal/exponent normalization belongs to the format's checked kernel.
pub const Integer = struct { negative: bool = false, magnitude: []const u8 };
pub const Event = union(enum) {
    boolean: bool,
    scalar: u21,
    integer: Integer,
    floating: f128,
    /// Validated format numeric lexeme; conversion stays in its wire backend.
    number: Span,
    text: Span,
    bytes: Span,
    none,
    unit,
    begin: Compound,
    end,
    /// A semantic tag on the value that follows (a CBOR tag): a typed
    /// destination that does not ask for it refuses it.
    tag: u64,
    /// A format's simple value that is none of the above (a CBOR simple value,
    /// `undefined` among them): only a format's own `Value` takes one.
    simple: u8,
};

/// Explicit arbitrary bytes, including in type codecs and generic map keys.
pub const Bytes = struct {
    value: []const u8,
    pub const strand_bytes = true;
    pub const strand = .{ .fields = .{ .value = .{ .as = .bytes } } };
    pub fn strandDeserialize(access: anytype) @TypeOf(access.*).Error!Bytes {
        return .{ .value = try access.bytes(.prefer) };
    }
    pub fn strandSerialize(self: Bytes, access: anytype) @TypeOf(access.*).Error!void {
        try access.bytes(self.value);
    }
};

/// Format-branded raw input. Strict acquisition validates the entire value;
/// emission validates again and refuses an unnormalized canonical raw value.
pub fn Raw(comptime Format: type) type {
    return struct {
        bytes: []const u8,
        const Self = @This();
        pub const StrandRawFormat = Format;
        pub const strand = .{ .fields = .{ .bytes = .{ .as = .bytes } } };
        pub fn strandDeserialize(access: anytype) @TypeOf(access.*).Error!Self {
            return .{ .bytes = try access.raw(Format) };
        }
        pub fn strandSerialize(self: Self, access: anytype) @TypeOf(access.*).Error!void {
            try access.raw(Format, self.bytes);
        }
    };
}

/// Zig has no distinct character primitive; this wrapper carries Unicode meaning.
pub const Scalar = struct {
    value: u21,
    pub const Self = Scalar;
    pub const strand_scalar = true;
    pub fn strandDeserialize(access: anytype) @TypeOf(access.*).Error!Self {
        return .{ .value = try access.scalar() };
    }
    pub fn strandSerialize(self: Self, access: anytype) @TypeOf(access.*).Error!void {
        try access.scalar(self.value);
    }
};
pub fn Pair(comptime K: type, comptime V: type) type {
    return struct { key: K, value: V };
}
/// Whether `a` and `b`, entries of a value whose format gives them no order,
/// have the same keys with the same values: a key that is text by its bytes,
/// any other and every value by its type's `eql`. No key is twice in either.
///
/// Each key is looked for first after the last one found, and from there round
/// to it again, so two in one order, wherever in it each begins, are compared
/// in one pass, and two in unrelated orders in up to the square of their number.
pub fn sameEntries(comptime K: type, comptime V: type, a: []const Pair(K, V), b: []const Pair(K, V)) bool {
    if (a.len != b.len) return false;
    var next: usize = 0;
    for (a) |p| {
        for (0..b.len) |_| {
            const q = b[next];
            next = if (next + 1 == b.len) 0 else next + 1;
            if (!(if (K == []const u8) std.mem.eql(u8, q.key, p.key) else q.key.eql(p.key))) continue;
            if (!q.value.eql(p.value)) return false;
            break;
        } else return false;
    }
    return true;
}
/// Ordered entries retain arbitrary key types and duplicates explicitly.
pub fn Pairs(comptime K: type, comptime V: type) type {
    return struct {
        items: []const Pair(K, V),
        pub const StrandKey = K;
        pub const Self = @This();
        pub fn strandDeserialize(access: anytype) @typeInfo(@TypeOf(access.readPairs(K, V))).error_union.error_set!Self {
            return .{ .items = try access.readPairs(K, V) };
        }
        pub fn strandSerialize(self: Self, access: anytype) @typeInfo(@TypeOf(access.writePairs(self.items))).error_union.error_set!void {
            try access.writePairs(self.items);
        }
    };
}

/// Semantic nominal shapes; no machine-layout or memory representation is used.
pub fn NamedUnit(comptime name: []const u8) type {
    return struct {
        pub const Self = @This();
        pub const strand_named_shape = true;
        pub fn strandDeserialize(access: anytype) @TypeOf(access.*).Error!Self {
            try access.namedUnit(name);
            return .{};
        }
        pub fn strandSerialize(_: Self, access: anytype) @TypeOf(access.*).Error!void {
            try access.namedUnit(name);
        }
    };
}
pub fn Newtype(comptime T: type, comptime name: []const u8) type {
    return struct {
        value: T,
        pub const Self = @This();
        pub const strand_named_shape = true;
        pub fn strandDeserialize(access: anytype) @typeInfo(@TypeOf(access.named(T, .newtype, name))).error_union.error_set!Self {
            return .{ .value = try access.named(T, .newtype, name) };
        }
        pub fn strandSerialize(self: Self, access: anytype) @typeInfo(@TypeOf(access.named(self.value, .newtype, name))).error_union.error_set!void {
            try access.named(self.value, .newtype, name);
        }
    };
}
pub fn NamedTuple(comptime T: type, comptime name: []const u8) type {
    return struct {
        value: T,
        pub const Self = @This();
        pub const strand_named_shape = true;
        pub fn strandDeserialize(access: anytype) @typeInfo(@TypeOf(access.namedTuple(T, name))).error_union.error_set!Self {
            return .{ .value = try access.namedTuple(T, name) };
        }
        pub fn strandSerialize(self: Self, access: anytype) @typeInfo(@TypeOf(access.namedTuple(self.value, name))).error_union.error_set!void {
            try access.namedTuple(self.value, name);
        }
    };
}

/// `value` as an event holds a float: an `f128` of the same value, a NaN of
/// the same sign and payload, bit for bit, where a conversion would quiet a
/// signalling one.
pub fn widenFloat(value: anytype) f128 {
    const T = @TypeOf(value);
    if (comptime !exactNan(T)) return value;
    if (!std.math.isNan(value)) return value;
    const bits = @typeInfo(T).float.bits;
    const fraction = std.math.floatFractionalBits(T);
    const raw: u128 = @as(@Int(.unsigned, bits), @bitCast(value));
    const sign = raw >> (bits - 1);
    const payload = raw & ((@as(u128, 1) << fraction) - 1);
    return @bitCast((sign << 127) | (@as(u128, 0x7fff) << 112) | (payload << (112 - fraction)));
}
/// `value` as a `T`: a float rounded as a conversion rounds it, a NaN of the
/// same sign and the payload's high bits, or the quiet NaN where none of them
/// is set, bit for bit.
pub fn narrowFloat(comptime T: type, value: f128) T {
    if (comptime !exactNan(T)) return @floatCast(value);
    if (!std.math.isNan(value)) return @floatCast(value);
    const bits = @typeInfo(T).float.bits;
    const fraction = std.math.floatFractionalBits(T);
    const raw: u128 = @bitCast(value);
    var payload = (raw & ((@as(u128, 1) << 112) - 1)) >> (112 - fraction);
    if (payload == 0) payload = @as(u128, 1) << (fraction - 1);
    const exponent = (@as(u128, 1) << std.math.floatExponentBits(T)) - 1;
    const U = @Int(.unsigned, bits);
    return @bitCast(@as(U, @intCast(((raw >> 127) << (bits - 1)) | (exponent << fraction) | payload)));
}
/// The floats whose NaNs are moved bit for bit: those with no explicit
/// integer bit, narrower than the event's.
fn exactNan(comptime T: type) bool {
    return T == f16 or T == f32 or T == f64;
}
