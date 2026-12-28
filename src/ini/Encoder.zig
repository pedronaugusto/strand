//! An INI document written from a record: its members that hold a value as
//! `key = value` lines, then each member that is a record as a `[section]`
//! of its own such lines, a blank line before it. A value of more lines than
//! one is continued on lines indented by a tab, as configparser writes one.
//! A null is a key with no value where the dialect takes one, and else
//! left out, so an optional reads back through its default. What
//! would not read back as itself is refused, `UnsupportedValue`: a key with
//! a delimiter or white space at an end, a value with white space at a
//! line's end, a comment's start, or a blank last line, a section in a
//! section or by the name of the dialect's default one, a sequence, a key written after the first section, which INI
//! would read as the section's (declare a type's keys before its sections),
//! and a map's key or section given twice, `DuplicateField`.
const std = @import("std");
const limit = @import("../core/limit.zig");
const Keys = @import("../core/keys.zig").Keys(void);
const core = @import("../core.zig");
const Decoder = @import("Decoder.zig");
const syntax = @import("text.zig");
pub const Format = Decoder.Format;
pub const capabilities = Decoder.capabilities;
pub const canonical = false;
pub const Error = core.EncodeError || std.Io.Writer.Error;

writer: *std.Io.Writer,
dialect: syntax.Dialect,
/// 0 before the root, 1 in the root, 2 in a section.
depth: u8,
/// A member's key was written and its value is next: the last of `keys`.
pending: bool,
/// Whether a section has begun, after which no key of the root may follow.
sectioned: bool,
/// Whether a line has been written, so a section needs the blank line before it.
written: bool,
/// Whether the root, and the section being written, are maps, whose names
/// are checked for one given twice; a record's are its type's own.
root_map: bool,
section_map: bool,
/// The keys written in the root or the section being written, a map's
/// checked for one given twice, then the key whose value is next; and the
/// sections written: the reader keeps the two apart.
keys: Keys,
sections: Keys,
const Self = @This();

pub fn init(self: *Self, writer: *std.Io.Writer, dialect: syntax.Dialect) void {
    self.writer = writer;
    self.dialect = dialect;
    self.depth = 0;
    self.pending = false;
    self.sectioned = false;
    self.written = false;
    self.root_map = false;
    self.section_map = false;
    self.keys.init();
    self.sections.init();
}
pub fn deinit(self: *Self, c: *core.Context) void {
    self.keys.deinit(c.allocator());
    self.sections.deinit(c.allocator());
    self.* = undefined;
}
/// Whether the record being written is a map, whose keys are checked.
fn inMap(self: *const Self) bool {
    return if (self.depth == 1) self.root_map else self.section_map;
}

fn put(self: *Self, data: []const u8, c: *core.Context) Error!void {
    try c.output(data.len);
    try self.writer.writeAll(data);
}
/// A line of a value, each of the interpolation's signs in it doubled.
fn putValue(self: *Self, data: []const u8, c: *core.Context) Error!void {
    const sign = self.dialect.interpolation.sign() orelse return self.put(data, c);
    var parts = std.mem.splitScalar(u8, data, sign);
    try self.put(parts.first(), c);
    while (parts.next()) |part| {
        try self.put(&.{ sign, sign }, c);
        try self.put(part, c);
    }
}
/// Whether `key` written before `value` reads back as itself, lowercasing included.
fn checkKey(self: *Self, name: []const u8, value: []const u8, c: *core.Context) Error!void {
    try c.chargeWork(name.len);
    if (!std.unicode.utf8ValidateSlice(name) or !syntax.writableKey(name, value, self.dialect)) return error.UnsupportedValue;
}
/// A key at the start of its line. Where that is the document's, a byte-order
/// mark is not text: a key that begins with one has an empty line before it,
/// which is nothing.
fn putKey(self: *Self, name: []const u8, c: *core.Context) Error!void {
    if (!self.written and std.mem.startsWith(u8, name, "\u{feff}")) try self.put("\n", c);
    try self.put(name, c);
}
/// `key = value` for the member whose key was written, in the root before
/// any section or in a section.
fn line(self: *Self, value: []const u8, c: *core.Context) Error!void {
    const name = try self.takeKey();
    if (self.depth == 1 and self.sectioned) return error.UnsupportedValue;
    if (!std.unicode.utf8ValidateSlice(value)) return error.UnsupportedValue;
    try self.checkKey(name, value, c);
    try c.chargeWork(value.len);
    if (!syntax.writableValue(value, self.dialect)) return error.UnsupportedValue;
    if (self.inMap()) try self.keys.checkLast(c, 0);
    try self.putKey(name, c);
    try self.put(" ", c);
    try self.put(self.dialect.delimiters[0..1], c);
    if (syntax.spaced(value, self.dialect)) try self.put(" ", c);
    var lines = std.mem.splitScalar(u8, value, '\n');
    try self.putValue(lines.first(), c);
    while (lines.next()) |l| {
        try self.put("\n\t", c);
        try self.putValue(l, c);
    }
    try self.put("\n", c);
    self.written = true;
    self.release();
}

pub fn boolean(self: *Self, value: bool, c: *core.Context) Error!void {
    try self.line(if (value) "true" else "false", c);
}
pub fn integer(self: *Self, value: anytype, c: *core.Context) Error!void {
    const bits = @typeInfo(@TypeOf(value)).int.bits;
    var buffer: [bits / 3 + 3]u8 = undefined;
    const spelling = buffer[0..std.fmt.printInt(&buffer, value, 10, .lower, .{})];
    if (limit.exceeds(spelling.len, c.limits.numeric_bytes)) return error.LengthLimit;
    try self.line(spelling, c);
}
pub fn floating(self: *Self, value: anytype, c: *core.Context) Error!void {
    if (!std.math.isFinite(value)) return error.UnsupportedValue;
    // The decimals of any float: printing has room for an `f64`'s alone.
    var buffer: [std.fmt.float.bufferSize(.decimal, f128)]u8 = undefined;
    const spelling = std.fmt.float.render(&buffer, value, .{ .mode = .decimal }) catch return error.NumberOutOfRange;
    if (limit.exceeds(spelling.len, c.limits.numeric_bytes)) return error.LengthLimit;
    try self.line(spelling, c);
}
pub fn text(self: *Self, value: []const u8, c: *core.Context) Error!void {
    // A map's key comes as text.
    if (self.depth != 0 and !self.pending) return self.key(value, c);
    try self.line(value, c);
}
pub fn bytes(self: *Self, value: []const u8, c: *core.Context) Error!void {
    try self.line(value, c);
}
pub fn scalar(_: *Self, _: u21, _: *core.Context) Error!void {
    return error.UnsupportedValue;
}
/// A null is a key with no value where the dialect takes one, and else no line.
pub fn nullValue(self: *Self, c: *core.Context) Error!void {
    if (!self.pending) return error.UnsupportedValue;
    const name = try self.takeKey();
    if (!self.dialect.keys_without_values) return self.keys.reset(self.keys.mark() - 1);
    if (self.depth == 1 and self.sectioned) return error.UnsupportedValue;
    try self.checkKey(name, "", c);
    if (self.inMap()) try self.keys.checkLast(c, 0);
    try self.putKey(name, c);
    try self.put("\n", c);
    self.written = true;
    self.release();
}
/// A union's arm with no payload: its key with an empty value.
pub fn unit(self: *Self, c: *core.Context) Error!void {
    try self.line("", c);
}
pub fn key(self: *Self, name: []const u8, c: *core.Context) Error!void {
    if (self.depth == 0 or self.pending) return error.CustomRejected;
    // A section's name is checked as one when it begins.
    try self.keys.keep(c.allocator(), {}, name);
    self.pending = true;
}
/// The key whose value is next, until a key is next held.
fn takeKey(self: *Self) Error![]const u8 {
    if (!self.pending) return error.CustomRejected;
    self.pending = false;
    return self.keys.last();
}
/// Once its line is written, the key taken stays held where a map's keys
/// are checked, and else is let go.
fn release(self: *Self) void {
    if (!self.inMap()) self.keys.reset(self.keys.mark() - 1);
}
pub fn begin(self: *Self, kind: core.Kind, name: []const u8, len: usize, c: *core.Context) Error!void {
    _ = name;
    _ = len;
    switch (kind) {
        .record, .map => {},
        else => return error.UnsupportedValue,
    }
    switch (self.depth) {
        0 => {
            self.depth = 1;
            self.root_map = kind == .map;
        },
        1 => {
            const section = try self.takeKey();
            try c.chargeWork(section.len);
            if (!std.unicode.utf8ValidateSlice(section) or !syntax.writableSection(section, self.dialect)) return error.UnsupportedValue;
            if (self.root_map) try self.sections.add(c, c.allocator(), 0, {}, section);
            if (self.written) try self.put("\n", c);
            try self.put("[", c);
            try self.put(section, c);
            try self.put("]\n", c);
            // The root's keys are over: none may follow a section.
            self.keys.reset(0);
            self.section_map = kind == .map;
            self.written = true;
            self.sectioned = true;
            self.depth = 2;
        },
        else => return error.UnsupportedValue,
    }
}
pub fn end(self: *Self, c: *core.Context) Error!void {
    _ = c;
    self.depth -= 1;
}
pub fn validateRaw(_: *Self, _: []const u8, _: *core.Context) Error!void {
    return error.UnsupportedValue;
}
pub fn raw(_: *Self, _: []const u8, _: *core.Context) Error!void {
    return error.UnsupportedValue;
}
