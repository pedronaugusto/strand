//! The tags a type asks for by name: a value of `T` under a tag of its own,
//! integers wider than 64 bits (tags 2 and 3), and the two date forms (tags 0
//! and 1). A tag nobody asked for is refused where a typed value is read.
const std = @import("std");
const almanac = @import("almanac");

/// A `T` under tag `number`, which must be there when it is read.
pub fn Tagged(comptime T: type, comptime number: u64) type {
    return struct {
        value: T,
        const Self = @This();
        pub fn strandDeserialize(access: anytype) @TypeOf(access.*).Error!Self {
            if (try access.tag() != number) return error.UnexpectedType;
            return .{ .value = try access.read(T) };
        }
        pub fn strandSerialize(self: Self, access: anytype) @TypeOf(access.*).Error!void {
            try access.tag(number);
            try access.write(self.value);
        }
    };
}

/// An integer of any width (tags 2 and 3, RFC 8949 3.4.3): its magnitude as
/// big-endian bytes, and for a negative one `-1 - magnitude`. Its bytes are
/// the shortest that hold it, as preferred serialization writes them; reading
/// takes leading zeros too.
pub const Bignum = struct {
    negative: bool,
    magnitude: []const u8,

    pub fn strandDeserialize(access: anytype) @TypeOf(access.*).Error!Bignum {
        const number = try access.tag();
        if (number != 2 and number != 3) return error.UnexpectedType;
        return .{ .negative = number == 3, .magnitude = try access.bytes(.prefer) };
    }
    pub fn strandSerialize(self: Bignum, access: anytype) @TypeOf(access.*).Error!void {
        var magnitude = self.magnitude;
        while (magnitude.len > 0 and magnitude[0] == 0) magnitude = magnitude[1..];
        try access.tag(if (self.negative) 3 else 2);
        try access.bytes(magnitude);
    }
};

/// A date and time as RFC 3339 text (tag 0), checked for its form: a date,
/// `T`, a time with optional fraction, and `Z` or an offset.
pub const DateTime = struct {
    text: []const u8,

    pub fn strandDeserialize(access: anytype) @TypeOf(access.*).Error!DateTime {
        if (try access.tag() != 0) return error.UnexpectedType;
        const text = try access.read([]const u8);
        if (!valid(text)) return error.UnsupportedValue;
        return .{ .text = text };
    }
    pub fn strandSerialize(self: DateTime, access: anytype) @TypeOf(access.*).Error!void {
        if (!valid(self.text)) return error.UnsupportedValue;
        try access.tag(0);
        try access.write(self.text);
    }

    /// Whether `text` is an RFC 3339 date-time, by its grammar exactly: the day checked against
    /// its month and year, and a leap second only at 23:59:60 UTC.
    pub fn valid(text: []const u8) bool {
        return almanac.text.strict.isDateTime(text);
    }
};

/// Seconds since 1970-01-01T00:00Z (tag 1): an integer or a float.
pub const Epoch = union(enum) {
    seconds: i64,
    fractional: f64,

    pub fn strandDeserialize(access: anytype) @TypeOf(access.*).Error!Epoch {
        if (try access.tag() != 1) return error.UnexpectedType;
        return switch (try access.peek()) {
            .integer => .{ .seconds = try access.read(i64) },
            .floating => blk: {
                const f = try access.read(f64);
                if (!std.math.isFinite(f)) return error.UnsupportedValue;
                break :blk .{ .fractional = f };
            },
            else => error.UnexpectedType,
        };
    }
    pub fn strandSerialize(self: Epoch, access: anytype) @TypeOf(access.*).Error!void {
        try access.tag(1);
        switch (self) {
            .seconds => |s| try access.write(s),
            .fractional => |f| {
                if (!std.math.isFinite(f)) return error.UnsupportedValue;
                try access.write(f);
            },
        }
    }
};

test "RFC 3339 date-times" {
    try std.testing.expect(DateTime.valid("2013-03-21T20:04:00Z"));
    try std.testing.expect(DateTime.valid("2013-03-21T20:04:00.5+01:00"));
    try std.testing.expect(!DateTime.valid("2013-13-21T20:04:00Z"));
    try std.testing.expect(!DateTime.valid("2013-03-21 20:04:00Z"));
    try std.testing.expect(!DateTime.valid("2013-03-21T20:04:00"));
    // A day past its month's length, in a leap year and out of one.
    try std.testing.expect(!DateTime.valid("2013-02-31T20:04:00Z"));
    try std.testing.expect(!DateTime.valid("2013-04-31T20:04:00Z"));
    try std.testing.expect(!DateTime.valid("2013-02-29T20:04:00Z"));
    try std.testing.expect(DateTime.valid("2012-02-29T20:04:00Z"));
    // A leap second only at 23:59:60 UTC, its offset taken off.
    try std.testing.expect(DateTime.valid("2016-12-31T23:59:60Z"));
    try std.testing.expect(DateTime.valid("2016-12-31T18:59:60-05:00"));
    try std.testing.expect(!DateTime.valid("2016-12-31T20:04:60Z"));
}
