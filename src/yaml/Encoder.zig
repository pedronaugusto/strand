//! YAML written from core events, as it comes: block mappings and sequences
//! indented by two, a collection inside a sequence's entry started on the
//! entry's line, an empty collection as `{}` or `[]`. A string is plain where
//! it reads back as the same string, a block of its lines where it has several
//! and nothing to escape, and double-quoted otherwise (it looks like a number,
//! a boolean or null, or holds what plain text cannot), with every character
//! that is not printable escaped. A float is the
//! shortest spelling that reads back as the same binary64, `.inf`, `-.inf` or
//! `.nan`. A key that is a collection is written in flow style after `? `, as
//! is a key too long for an implicit one. A tag goes before the value it is on,
//! and a block collection under one starts on the next line. No anchors or
//! comments.
const std = @import("std");
const limit = @import("../core/limit.zig");
const core = @import("../core.zig");
const Decoder = @import("Decoder.zig");
const schema = @import("schema.zig");
const scanner = @import("scanner.zig");
const work = @import("../core/work.zig");
pub const Format = Decoder.Format;
pub const capabilities = Decoder.capabilities;
pub const canonical = false;
pub const Error = core.EncodeError || std.Io.Writer.Error;

/// Where a block collection stands: the stream's root, a mapping's value
/// (after `key:`), or a sequence's entry (after `- `), where its first member
/// goes on the same line.
const Placement = enum { root, value, entry };
const Frame = struct {
    mapping: bool,
    /// A map's keys are checked for one given twice; a record's are the
    /// type's own.
    map: bool = false,
    /// Where this map's keys start among those kept.
    key_start: usize = 0,
    flow: bool,
    /// The column a block collection's members start at.
    indent: usize,
    placement: Placement,
    count: usize = 0,
    /// A mapping waits for a key.
    key_next: bool = true,
    /// The key being written is explicit (`? `): its `:` goes on a line of its own.
    explicit: bool = false,
    /// The member being written is a union's arm under a tag of its name,
    /// which the arm's `end` ends.
    arm: bool = false,
};
/// A key longer than this is written after `? `: an implicit key is held to
/// 1024 characters.
const implicit_key_max = 1000;

writer: *std.Io.Writer,
stack: std.ArrayList(Frame),
/// Where the collections open are held past `frames`, if anywhere.
allocator: ?std.mem.Allocator,
frames: [64]Frame,
/// The scalar keys of the maps open, as what they are.
keys: Keys,
/// The string being double-quoted.
quoting: []const u8,
/// The root value is written.
done: bool,
/// The tag of the value written next, if it has one.
tag: ?Tag,
/// A union's arm is told by a tag, `!name`, and not as a mapping's one key.
arm_tags: bool,
/// The root is a union's arm under a tag.
root_arm: bool,
/// Every collection is in flow style, the root's too.
flow: bool,
/// A string of several lines is a block of them where it can be.
block_text: bool,
/// The root was a flow collection, which leaves its line without a break;
/// every other root ends its own.
line_open: bool,
const Self = @This();

pub fn init(self: *Self, writer: *std.Io.Writer, allocator: ?std.mem.Allocator, flow: bool) void {
    self.writer = writer;
    self.allocator = allocator;
    self.stack = .initBuffer(&self.frames);
    self.keys.init();
    self.quoting = "";
    self.done = false;
    self.tag = null;
    self.arm_tags = false;
    self.root_arm = false;
    self.flow = flow;
    self.block_text = true;
    self.line_open = false;
}
pub fn deinit(self: *Self) void {
    if (self.stack.items.ptr != &self.frames) self.stack.deinit(self.allocator.?);
    self.keys.deinit(self.allocator);
}

/// A scalar key as what it is: two keys are the same when they are the same
/// value, as a reader compares them. A string is its bytes, held as the
/// key's; any other is its kind and bits.
const Key = struct {
    kind: schema.Kind,
    bits: u128 = 0,
    text: []const u8 = "",
};
/// `tag` is how much of the key's bytes is its tag's, which come first, and
/// whether that is a local one.
const Keys = @import("../core/keys.zig").Keys(struct { kind: schema.Kind, bits: u128, tag: ?struct { len: usize, local: bool } });
/// Checks a scalar about to be written: a map's key given twice is refused.
fn checkKey(self: *Self, key_: Key, c: *core.Context) Error!void {
    const frame = self.top() orelse return;
    if (!frame.map or !frame.key_next) return;
    const tag = self.tag orelse return self.keys.add(c, self.allocator, frame.key_start, .{ .kind = key_.kind, .bits = key_.bits, .tag = null }, key_.text);
    try self.keys.keep(self.allocator, .{ .kind = key_.kind, .bits = key_.bits, .tag = .{ .len = tag.name.len, .local = tag.local } }, tag.name);
    errdefer self.keys.reset(self.keys.mark() - 1);
    try self.keys.extend(self.allocator, key_.text);
    try self.keys.checkLast(c, frame.key_start);
}

/// A tag the core schema has not.
const Tag = struct {
    /// `!name`; else `name` is a URI.
    local: bool,
    name: []const u8,

    const yaml_org = "tag:yaml.org,2002:";
    /// `!` and the name, `!!` and what follows YAML's own prefix, or `!<` and the URI.
    fn opening(tag: Tag) struct { []const u8, []const u8 } {
        if (tag.local) return .{ "!", tag.name };
        if (std.mem.startsWith(u8, tag.name, yaml_org) and tag.name.len > yaml_org.len) return .{ "!!", tag.name[yaml_org.len..] };
        return .{ "!<", tag.name };
    }
    /// Whether a tag has `b` as it is, and not as `%xx`: a flow collection ends a
    /// tag that is not in brackets at some of them, and a `!` ends a handle.
    fn itself(b: u8, bracketed: bool) bool {
        return std.ascii.isAlphanumeric(b) or switch (b) {
            '-', '#', ';', '/', '?', ':', '@', '&', '=', '+', '$', '_', '.', '~', '*', '\'', '(', ')' => true,
            ',', '[', ']', '!' => bracketed,
            else => false,
        };
    }
    /// How many bytes `put` writes: the tag, and the blank after it.
    fn length(tag: Tag) usize {
        const open, const name = tag.opening();
        const bracketed = open[open.len - 1] == '<';
        var n = open.len + name.len + 1 + @intFromBool(bracketed);
        for (name) |b| n += if (itself(b, bracketed)) 0 else 2;
        return n;
    }
    /// The tag alone, no blank after it.
    fn write(tag: Tag, out: *std.Io.Writer) std.Io.Writer.Error!void {
        const open, const name = tag.opening();
        const bracketed = open[open.len - 1] == '<';
        try out.writeAll(open);
        for (name) |b| if (itself(b, bracketed)) try out.writeByte(b) else try out.print("%{X:0>2}", .{b});
        if (bracketed) try out.writeByte('>');
    }
};
/// How long the tag of the value written next is, with the blank after it.
fn tagLength(self: *const Self) usize {
    return if (self.tag) |tag| tag.length() else 0;
}
/// Writes that tag, if there is one, and the blank.
fn putTag(self: *Self, c: *core.Context) Error!void {
    const tag = self.tag orelse return;
    try c.output(tag.length());
    try tag.write(self.writer);
    try self.writer.writeByte(' ');
    self.tag = null;
}

fn put(self: *Self, out: []const u8, c: *core.Context) Error!void {
    try c.output(out.len);
    try self.writer.writeAll(out);
}
fn spaces(self: *Self, n: usize, c: *core.Context) Error!void {
    try c.output(n);
    try self.writer.splatByteAll(' ', n);
}
fn top(self: *Self) ?*Frame {
    if (self.stack.items.len == 0) return null;
    return &self.stack.items[self.stack.items.len - 1];
}
fn pushFrame(self: *Self, frame: Frame) Error!void {
    if (self.stack.items.len == self.stack.capacity) {
        // Deeper than `frames`: held on the allocator given, if one was.
        const allocator = self.allocator orelse return error.DepthLimit;
        if (self.stack.items.ptr == &self.frames) {
            var grown: std.ArrayList(Frame) = .empty;
            try grown.ensureTotalCapacity(allocator, self.frames.len * 2);
            grown.appendSliceAssumeCapacity(self.stack.items);
            self.stack = grown;
        } else try self.stack.ensureUnusedCapacity(allocator, 1);
    }
    self.stack.appendAssumeCapacity(frame);
}

/// What goes before the start of a block collection's member: the line
/// break after `key:` before its first, and each member's indentation, but
/// the first of a collection that starts on its entry's line.
fn memberStart(self: *Self, frame: *Frame, c: *core.Context) Error!void {
    if (frame.count == 0 and frame.placement == .value) try self.put("\n", c);
    if (!(frame.count == 0 and frame.placement == .entry)) try self.spaces(frame.indent, c);
}

/// What a scalar or a collection is placed after: written before it, as
/// where it stands asks. `len` is the length of the scalar about to be
/// written, null for a collection.
fn before(self: *Self, len: ?usize, c: *core.Context) Error!void {
    if (self.done) return error.UnsupportedValue;
    const frame = self.top() orelse return;
    if (frame.flow) {
        if (frame.mapping and !frame.key_next) return;
        if (frame.count > 0) try self.put(", ", c);
        return;
    }
    if (!frame.mapping) {
        try self.memberStart(frame, c);
        return self.put("- ", c);
    }
    if (!frame.key_next) return;
    // A key: implicit when it is a short scalar.
    try self.memberStart(frame, c);
    const n = len orelse {
        frame.explicit = true;
        return self.put("? ", c);
    };
    if (n > implicit_key_max) {
        frame.explicit = true;
        try self.put("? ", c);
    }
}
/// After a scalar or a collection: what its place asks for next.
fn after(self: *Self, c: *core.Context) Error!void {
    const frame = self.top() orelse {
        self.done = true;
        return;
    };
    if (frame.flow) {
        if (frame.mapping and frame.key_next) {
            try self.put(": ", c);
            frame.key_next = false;
            return;
        }
        frame.count += 1;
        frame.key_next = true;
        return;
    }
    if (frame.mapping and frame.key_next) {
        if (frame.explicit) {
            try self.put("\n", c);
            try self.spaces(frame.indent, c);
        }
        try self.put(":", c);
        frame.key_next = false;
        frame.explicit = false;
        return;
    }
    frame.count += 1;
    frame.key_next = true;
}

/// A scalar's spelling, placed.
fn scalarValue(self: *Self, spelled: []const u8, c: *core.Context) Error!void {
    try self.placed(spelled.len, spelled, c);
}
/// A scalar of `len` bytes, placed: `spelled`, or `value` double-quoted.
fn placed(self: *Self, len: usize, spelled: ?[]const u8, c: *core.Context) Error!void {
    try self.before(len +| self.tagLength(), c);
    const frame = self.top();
    const in_value = if (frame) |f| !f.flow and f.mapping and !f.key_next else false;
    if (in_value) try self.put(" ", c);
    try self.putTag(c);
    try c.output(len);
    if (spelled) |bytes_| try self.writer.writeAll(bytes_) else try quote(self.writer, self.quoting);
    const ends_line = if (frame) |f| !f.flow and !(f.mapping and f.key_next) else true;
    if (ends_line) try self.put("\n", c);
    try self.after(c);
}
/// A string, plain where that reads back as itself, else a block of its lines
/// where it has several and can be one, else double-quoted.
fn string(self: *Self, value: []const u8, c: *core.Context) Error!void {
    const flow = if (self.top()) |f| f.flow else self.flow;
    if (plain(value, flow)) return self.scalarValue(value, c);
    const is_key = if (self.top()) |f| f.mapping and f.key_next else false;
    if (self.block_text and !flow and !is_key) if (Block.of(value, self.top() != null)) |block| return self.blockScalar(value, block, c);
    self.quoting = value;
    try self.placed(std.math.cast(usize, quotedLength(value)) orelse return error.OutputLimit, null, c);
}

/// Whether `value` is written plain: it reads back as the same string,
/// in a flow collection when `flow` says it is in one.
pub fn plain(value: []const u8, flow: bool) bool {
    work.plainCheck();
    if (value.len == 0 or value.len > 512) return false;
    if (schema.resolve(value) != .string) return false;
    // `yes` or `off`, which is a boolean where one is asked for, as an arm of
    // an untagged union may, and to a reader of YAML 1.1 wherever it stands.
    if (value.len <= 3 and schema.asked(value) != null) return false;
    switch (value[0]) {
        '-', '?', ':', ',', '[', ']', '{', '}', '#', '&', '*', '!', '|', '>', '\'', '"', '%', '@', '`', ' ' => return false,
        else => {},
    }
    if (std.mem.startsWith(u8, value, "...")) return false;
    // A key that a reader of merge keys would merge (`merge_keys`).
    if (std.mem.eql(u8, value, "<<")) return false;
    const last = value[value.len - 1];
    if (last == ' ' or last == ':') return false;
    var i: usize = 0;
    while (i < value.len) {
        const b = value[i];
        if (b < 0x80) {
            if (b < 0x20 or b == 0x7f) return false;
            if (b == ':' and i + 1 < value.len and value[i + 1] == ' ') return false;
            if (b == ' ' and i + 1 < value.len and value[i + 1] == '#') return false;
            if (flow and (b == ',' or b == '[' or b == ']' or b == '{' or b == '}')) return false;
            i += 1;
            continue;
        }
        const char = scanner.decodeChar(value[i..]) orelse return false;
        const cp = char.cp;
        const len = char.len;
        if (!printable(cp) or cp == 0x85 or cp == 0x2028 or cp == 0x2029 or cp == 0xFEFF) return false;
        i += len;
    }
    return true;
}
/// How a string is written as a literal block scalar: `|`, the header, and its
/// lines indented by two past what it is the value or the entry of.
const Block = struct {
    /// The digit that says so, for a first line that begins with a space and
    /// would be taken to be indented further.
    indicated: bool,
    /// `-` for text that ends in no line break, `+` for more than one, and
    /// nothing for the one the last line has.
    chomping: []const u8,

    /// Null where `value` is no block's: one line, a line that ends in a
    /// blank, which editors strip, or a character a block has no escape for.
    /// `inside`: whether it is in a collection, as the digit counts from one's
    /// indentation.
    fn of(value: []const u8, inside: bool) ?Block {
        if (std.mem.findScalar(u8, value, '\n') == null) return null;
        const text_at = std.mem.findNone(u8, value, "\n") orelse return null;
        const indicated = value[text_at] == ' ';
        // A tab there is no indentation to some readers and text to others.
        if (value[text_at] == '\t' or (indicated and !inside)) return null;
        var i: usize = 0;
        var blank = false;
        while (i < value.len) {
            const b = value[i];
            if (b < 0x80) {
                if (b == '\n' and blank) return null;
                blank = b == ' ' or b == '\t';
                if ((b < 0x20 and b != '\n' and b != '\t') or b == 0x7f) return null;
                i += 1;
                continue;
            }
            blank = false;
            const char = scanner.decodeChar(value[i..]) orelse return null;
            // YAML 1.1 ends a line at the first three, and the last is a mark.
            if (!printable(char.cp) or char.cp == 0x85 or char.cp == 0x2028 or char.cp == 0x2029 or char.cp == 0xFEFF) return null;
            i += char.len;
        }
        if (blank) return null;
        return .{
            .indicated = indicated,
            .chomping = if (value[value.len - 1] != '\n') "-" else if (value[value.len - 2] == '\n') "+" else "",
        };
    }
};
/// `value` as the block `block` says, placed.
fn blockScalar(self: *Self, value: []const u8, block: Block, c: *core.Context) Error!void {
    try c.chargeWork(value.len);
    try self.before(value.len, c);
    const frame = self.top();
    if (frame) |f| if (f.mapping) try self.put(" ", c);
    try self.putTag(c);
    const indent = if (frame) |f| f.indent + 2 else 2;
    try self.put("|", c);
    if (block.indicated) try self.put("2", c);
    try self.put(block.chomping, c);
    try self.put("\n", c);
    // The last line's break is the block's own where the text has none.
    const text_end = if (value[value.len - 1] == '\n') value.len - 1 else value.len;
    var lines = std.mem.splitScalar(u8, value[0..text_end], '\n');
    while (lines.next()) |line| {
        if (line.len != 0) try self.spaces(indent, c);
        try self.put(line, c);
        try self.put("\n", c);
    }
    try self.after(c);
}
fn printable(cp: u21) bool {
    return switch (cp) {
        0x09, 0x0A, 0x0D, 0x20...0x7E, 0x85, 0xA0...0xD7FF, 0xE000...0xFFFD, 0x10000...0x10FFFF => true,
        else => false,
    };
}
/// How a double-quoted string has a character: as it is, by a name, or by its
/// number in so many hexadecimal digits.
const Spelling = union(enum) { itself, named: []const u8, hex2, hex4, hex8 };
fn spelling(cp: u21) Spelling {
    return switch (cp) {
        '"' => .{ .named = "\\\"" },
        '\\' => .{ .named = "\\\\" },
        '\n' => .{ .named = "\\n" },
        '\t' => .{ .named = "\\t" },
        '\r' => .{ .named = "\\r" },
        0 => .{ .named = "\\0" },
        0x85 => .{ .named = "\\N" },
        0x2028 => .{ .named = "\\L" },
        0x2029 => .{ .named = "\\P" },
        0xFEFF => .hex4,
        else => if (printable(cp)) .itself else if (cp < 0x80) .hex2 else if (cp <= 0xFFFF) .hex4 else .hex8,
    };
}
/// The character at `i`, which starts no run of ASCII that is itself.
fn charAt(value: []const u8, i: usize) struct { cp: u21, len: usize } {
    // The input is UTF-8, as text is checked before it is written.
    const char = scanner.decodeChar(value[i..]) orelse return .{ .cp = 0xFFFD, .len = @min(3, value.len - i) };
    return .{ .cp = char.cp, .len = char.len };
}
/// Where the run of ASCII that a double-quoted string has as it is ends.
fn quotedRun(value: []const u8, from: usize) usize {
    return scanner.asciiRun(value, from, ' ', "\"\\");
}
/// How many bytes `quote` writes of `value`.
pub fn quotedLength(value: []const u8) u64 {
    var n: u64 = 2;
    var i: usize = 0;
    while (true) {
        const run = quotedRun(value, i);
        n += run - i;
        i = run;
        if (i == value.len) return n;
        const char = charAt(value, i);
        n += switch (spelling(char.cp)) {
            .itself => char.len,
            .named => |name| name.len,
            .hex2 => 4,
            .hex4 => 6,
            .hex8 => 10,
        };
        i += char.len;
    }
}
/// `value` double-quoted, every character that is not printable, and the
/// line breaks, escaped, and what is between them in one piece.
pub fn quote(out: *std.Io.Writer, value: []const u8) std.Io.Writer.Error!void {
    try out.writeByte('"');
    var written: usize = 0;
    var i: usize = 0;
    while (true) {
        i = quotedRun(value, i);
        if (i == value.len) break;
        const char = charAt(value, i);
        const how = spelling(char.cp);
        if (how != .itself) {
            try out.writeAll(value[written..i]);
            switch (how) {
                .itself => unreachable, // unreachable: asked above
                .named => |name| try out.writeAll(name),
                .hex2 => try out.print("\\x{X:0>2}", .{char.cp}),
                .hex4 => try out.print("\\u{X:0>4}", .{char.cp}),
                .hex8 => try out.print("\\U{X:0>8}", .{char.cp}),
            }
            written = i + char.len;
        }
        i += char.len;
    }
    try out.writeAll(value[written..]);
    try out.writeByte('"');
}

pub fn boolean(self: *Self, value: bool, c: *core.Context) Error!void {
    try self.checkKey(.{ .kind = .boolean, .bits = @intFromBool(value) }, c);
    try self.scalarValue(if (value) "true" else "false", c);
}
pub fn integer(self: *Self, value: anytype, c: *core.Context) Error!void {
    // An integer past 128 bits is no key a reader of this format compares.
    if (std.math.cast(i128, value)) |n| try self.checkKey(.{ .kind = .integer, .bits = @bitCast(n) }, c);
    var buffer: [48]u8 = undefined;
    const spelled = std.mem.print(&buffer, "{d}", .{value}) catch return error.NumberOutOfRange;
    if (limit.exceeds(spelled.len, c.limits.numeric_bytes)) return error.LengthLimit;
    try self.scalarValue(spelled, c);
}
/// A float key's bits: zero is one number, and so is NaN.
fn floatBits(v: f64) u128 {
    return if (std.math.isNan(v)) 1 else if (v == 0) 0 else @as(u64, @bitCast(v));
}
/// The shortest spelling that reads back as the same binary64, with a
/// fraction or an exponent so that it reads as a float.
pub fn floating(self: *Self, value: anytype, c: *core.Context) Error!void {
    const v: f64 = @floatCast(value);
    try self.checkKey(.{ .kind = .float, .bits = floatBits(v) }, c);
    if (std.math.isFinite(value) and @as(@TypeOf(value), @floatCast(v)) != value) return error.NumberOutOfRange;
    if (std.math.isNan(v)) return self.scalarValue(".nan", c);
    if (std.math.isInf(v)) return self.scalarValue(if (v < 0) "-.inf" else ".inf", c);
    var buffer: [64]u8 = undefined;
    const magnitude = @abs(v);
    const decimals = magnitude == 0 or (magnitude >= 1e-5 and magnitude < 1e16);
    const spelled = (if (decimals) std.mem.print(&buffer, "{d}", .{v}) else std.mem.print(&buffer, "{e}", .{v})) catch return error.NumberOutOfRange;
    if (limit.exceeds(spelled.len, c.limits.numeric_bytes)) return error.LengthLimit;
    if (std.mem.findAny(u8, spelled, ".e") != null) return self.scalarValue(spelled, c);
    var with_fraction: [66]u8 = undefined;
    @memcpy(with_fraction[0..spelled.len], spelled);
    @memcpy(with_fraction[spelled.len..][0..2], ".0");
    try self.scalarValue(with_fraction[0 .. spelled.len + 2], c);
}
pub fn text(self: *Self, value: []const u8, c: *core.Context) Error!void {
    try self.checkKey(.{ .kind = .string, .text = value }, c);
    try self.string(value, c);
}
pub fn bytes(_: *Self, _: []const u8, _: *core.Context) Error!void {
    return error.UnsupportedValue;
}
pub fn scalar(_: *Self, _: u21, _: *core.Context) Error!void {
    return error.UnsupportedValue;
}
pub fn nullValue(self: *Self, c: *core.Context) Error!void {
    try self.checkKey(.{ .kind = .null }, c);
    try self.scalarValue("null", c);
}
/// Nothing, such as a union's arm with no payload: null.
pub fn unit(self: *Self, c: *core.Context) Error!void {
    try self.checkKey(.{ .kind = .null }, c);
    try self.scalarValue("null", c);
}
/// A record's field, whose name is a constant: whether it is plain is known
/// when it is compiled.
pub fn field(self: *Self, comptime name: []const u8, c: *core.Context) Error!void {
    const plain_block, const plain_flow = comptime found: {
        @setEvalBranchQuota(10_000 + 1000 * name.len);
        break :found .{ plain(name, false), plain(name, true) };
    };
    const frame = self.top() orelse return error.UnsupportedValue;
    if (!frame.mapping or !frame.key_next) return error.UnsupportedValue;
    if (if (frame.flow) plain_flow else plain_block) return self.scalarValue(name, c);
    try self.string(name, c);
}
/// A record's field name: a key.
pub fn key(self: *Self, value: []const u8, c: *core.Context) Error!void {
    const frame = self.top() orelse return error.UnsupportedValue;
    if (!frame.mapping or !frame.key_next) return error.UnsupportedValue;
    try self.string(value, c);
}
/// The tag of the value written next (`yaml.Value`'s `tagged`): one the core
/// schema has not, `!name` or a URI, and no more than one to a value.
pub fn tagText(self: *Self, tag: []const u8, _: *core.Context) Error!void {
    if (self.tag != null or tag.len == 0) return error.UnsupportedValue;
    const local = tag[0] == '!';
    if (local and tag.len == 1) return error.UnsupportedValue;
    if (std.mem.startsWith(u8, tag, Tag.yaml_org)) for ([_][]const u8{ "str", "int", "float", "bool", "null", "seq", "map" }) |own| {
        if (std.mem.eql(u8, tag[Tag.yaml_org.len..], own)) return error.UnsupportedValue;
    };
    self.tag = .{ .local = local, .name = if (local) tag[1..] else tag };
}
pub fn begin(self: *Self, kind: core.Kind, name: []const u8, _: usize, c: *core.Context) Error!void {
    // An arm in an arm has a tag before it already, and is a mapping under it.
    if (kind == .variant and self.arm_tags and self.tag == null and name.len != 0) {
        self.tag = .{ .local = !std.mem.startsWith(u8, name, "tag:"), .name = name };
        if (self.top()) |frame| frame.arm = true else self.root_arm = true;
        return;
    }
    const mapping = switch (kind) {
        .record, .map, .variant => true,
        .sequence, .tuple => false,
        else => return error.UnsupportedValue,
    };
    try self.before(null, c);
    const parent = self.top();
    // A collection inside a flow collection, or as a key, is in flow style.
    const flow = if (parent) |p| p.flow or (p.mapping and p.key_next) else self.flow;
    const map = kind == .map;
    const key_start = self.keys.mark();
    const under_tag = self.tag != null;
    if (flow) {
        try self.putTag(c);
        try self.put(if (mapping) "{" else "[", c);
        try self.pushFrame(.{ .mapping = mapping, .map = map, .key_start = key_start, .flow = true, .indent = 0, .placement = .root });
    } else {
        if (self.tag) |tag| {
            const in_value = parent != null and parent.?.mapping;
            try c.output(tag.length() - @intFromBool(!in_value));
            if (in_value) try self.writer.writeByte(' ');
            try tag.write(self.writer);
            self.tag = null;
        }
        // Under a tag its first member goes on the next line, as a value's does.
        const placement: Placement = if (under_tag) .value else if (parent == null) .root else if (parent.?.mapping) .value else .entry;
        const indent: usize = if (parent) |p| p.indent + 2 else 0;
        try self.pushFrame(.{ .mapping = mapping, .map = map, .key_start = key_start, .flow = false, .indent = indent, .placement = placement });
    }
    // A union is a mapping of its one arm.
    if (kind == .variant) try self.string(name, c);
}
pub fn end(self: *Self, c: *core.Context) Error!void {
    // An arm's collections have ended by now, so this is its own end, or that
    // of what it is a member of.
    const arm = if (self.top()) |frame| &frame.arm else &self.root_arm;
    if (arm.*) {
        arm.* = false;
        return;
    }
    const frame = self.stack.pop() orelse return error.UnsupportedValue;
    if (frame.mapping and !frame.key_next) return error.UnsupportedValue;
    self.keys.reset(frame.key_start);
    if (frame.flow) {
        try self.put(if (frame.mapping) "}" else "]", c);
        self.line_open = self.stack.items.len == 0;
    } else if (frame.count == 0) {
        // An empty collection, in flow style where it stands.
        if (frame.placement == .value) try self.put(" ", c);
        try self.put(if (frame.mapping) "{}\n" else "[]\n", c);
    }
    try self.after(c);
}
/// What is written as it stands in YAML is a number alone, one no type of
/// Zig's need hold (`yaml.Value`'s `number`): any other text could end what it
/// stands in.
pub fn validateRaw(_: *Self, payload: []const u8, c: *core.Context) Error!void {
    try c.node();
    if (limit.exceeds(payload.len, c.limits.numeric_bytes)) return error.LengthLimit;
    try c.chargeWork(payload.len);
    if (schema.number(payload) == null) return error.InvalidRaw;
}
pub fn raw(self: *Self, payload: []const u8, c: *core.Context) Error!void {
    // As a key it is what a reader takes it for: its value, or its spelling
    // where that is past what a value holds.
    try self.checkKey(switch (schema.number(payload).?) { // `validateRaw` checked it
        .integer => if (schema.integer(i128, payload)) |n| .{ .kind = .integer, .bits = @bitCast(n) } else .{ .kind = .integer, .text = payload },
        else => if (schema.float(payload)) |f| .{ .kind = .float, .bits = floatBits(f) } else .{ .kind = .float, .text = payload },
    }, c);
    try self.scalarValue(payload, c);
}

/// After the value: the document is whole.
pub fn finish(self: *Self) Error!void {
    if (!self.done or self.stack.items.len != 0) return error.UnsupportedValue;
}
