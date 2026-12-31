//! A YAML value of any shape, as the core schema resolves it: null, a
//! boolean, an integer, a float, a string, a sequence, or a mapping whose
//! keys are values too, in the order they were read.
const std = @import("std");
const core = @import("../core.zig");
const edit = @import("../core/edit.zig");
const schema = @import("schema.zig");
const Format = @import("Decoder.zig").Format;
/// A mapping's entry: the core's key and value pair, so the pairs a mapping is
/// read as are its entries, with no copy.
pub const Entry = core.Pair(Value, Value);
pub const Value = union(enum) {
    /// Null is one of its values: it reads null itself.
    pub const strand_nullable = true;
    null,
    boolean: bool,
    integer: i128,
    float: f64,
    /// A number neither of the two holds, an integer past 128 bits or a float
    /// past a binary64's range, as it is spelled. Two are the same when they are
    /// spelled alike, as a mapping's keys are told apart.
    number: []const u8,
    string: []const u8,
    sequence: []const Value,
    mapping: []const Entry,
    /// A value under a tag the core schema has not.
    tagged: Tagged,

    pub const Tagged = struct {
        /// `!name`, or a URI (`tag:example.com,2000:name`, and `!!name` as
        /// `tag:yaml.org,2002:name`).
        tag: []const u8,
        /// What it would be with no tag. YAML has one tag to a value, so it is
        /// none of these itself.
        value: *const Value,
    };

    pub fn strandDeserialize(access: anytype) @TypeOf(access.*).Error!Value {
        return switch (try access.peek()) {
            .none => blk: {
                _ = try access.read(?bool);
                break :blk .null;
            },
            .boolean => .{ .boolean = try access.read(bool) },
            .number => |spelling| if (!held(spelling.bytes))
                .{ .number = try access.number() }
            else if (schema.number(spelling.bytes) == .integer)
                .{ .integer = try access.read(i128) }
            else
                .{ .float = try access.read(f64) },
            .text => .{ .string = try access.read([]const u8) },
            .begin => |header| if (header.kind == .sequence)
                .{ .sequence = try access.read([]const Value) }
            else
                .{ .mapping = try access.readPairs(Value, Value) },
            .tag => blk: {
                const tag = try access.tagText(try access.tag());
                const inner = try access.alloc(Value, 1);
                inner[0] = try access.read(Value);
                break :blk .{ .tagged = .{ .tag = tag, .value = &inner[0] } };
            },
            else => error.UnexpectedType,
        };
    }
    pub fn strandSerialize(self: Value, access: anytype) @TypeOf(access.*).Error!void {
        switch (self) {
            .null => try access.write(@as(?bool, null)),
            .boolean => |b| try access.write(b),
            .integer => |n| try access.write(n),
            .float => |f| try access.write(f),
            .number => |spelling| if (comptime @TypeOf(access.*).Format == Format) try access.raw(Format, spelling) else return error.NumberOutOfRange,
            .string => |s| try access.write(s),
            .sequence => |items| try access.writeSequence(items),
            .mapping => |entries| try access.writePairs(entries),
            .tagged => |t| {
                if (comptime @TypeOf(access.*).Format == Format) try access.tagText(t.tag) else return error.UnsupportedValue;
                try access.write(t.value.*);
            },
        }
    }

    /// Whether two values are the same: a float by its value, any NaN the
    /// NaN; a mapping by its keys and their values in any order, as YAML
    /// gives a mapping's keys no order.
    ///
    /// Allocates nothing. Two mappings whose keys come in one order are
    /// compared in one pass; two in unrelated orders cost up to the square of
    /// their keys, which nothing here limits: a caller that compares large
    /// mappings out of order sorts their entries first, or indexes one of them.
    pub fn eql(a: Value, b: Value) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .null => true,
            .boolean => |x| x == b.boolean,
            .integer => |x| x == b.integer,
            .float => |f| f == b.float or (std.math.isNan(f) and std.math.isNan(b.float)),
            .number => |x| std.mem.eql(u8, x, b.number),
            .string => |x| std.mem.eql(u8, x, b.string),
            .sequence => |x| x.len == b.sequence.len and for (x, b.sequence) |p, q| {
                if (!p.eql(q)) break false;
            } else true,
            .mapping => |x| core.sameEntries(Value, Value, x, b.mapping),
            .tagged => |x| std.mem.eql(u8, x.tag, b.tagged.tag) and x.value.eql(b.tagged.value.*),
        };
    }
    /// The value with no tag. `get`, `field` and `pointer` look through one.
    pub fn untagged(self: Value) Value {
        return if (self == .tagged) self.tagged.value.* else self;
    }
    /// The value of a mapping under `key`, if the value is a mapping that has one.
    pub fn get(self: Value, key: Value) ?Value {
        const value = self.untagged();
        if (value != .mapping) return null;
        for (value.mapping) |entry| if (entry.key.eql(key)) return entry.value;
        return null;
    }
    /// The value of a mapping under the string `key`.
    pub fn field(self: Value, key: []const u8) ?Value {
        return self.get(.{ .string = key });
    }
    /// The value at `text`, a JSON Pointer (RFC 6901): empty for this value,
    /// else each token after a `/`, a key that is a string in a mapping
    /// and a position in a sequence, with `~1` for a `/` and `~0` for a `~`. Null
    /// where there is none.
    pub fn pointer(self: Value, text: []const u8) error{InvalidPointer}!?Value {
        return edit.valueAt(Value, self, text, step);
    }
    fn step(self: Value, token: edit.Token) ?Value {
        switch (self.untagged()) {
            .mapping => |entries| for (entries) |entry| if (entry.key == .string and token.is(entry.key.string)) return entry.value,
            .sequence => |items| return edit.elementAt(Value, items, token),
            else => {},
        }
        return null;
    }
};

/// Whether an `i128` or an `f64` holds the number `spelling` spells, or it
/// spells none, which reading it as one then says.
fn held(spelling: []const u8) bool {
    // 128 bits hold any integer this short, and a binary64 the range of any
    // float with fewer digits than 300 and no exponent.
    return switch (schema.number(spelling) orelse return true) {
        .integer => spelling.len <= 32 or schema.integer(i128, spelling) != null,
        else => (spelling.len < 300 and std.mem.findAny(u8, spelling, "eE") == null) or schema.float(spelling) != null,
    };
}
