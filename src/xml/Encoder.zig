//! XML written from core events, as it comes. The root is an element of the
//! name the write is given (a union's root is its arm's element); a record's
//! or a map's members are its attributes (keys `@name`, before any child),
//! its character data (`$text`) and its children (any other key), a
//! sequence repeated elements of its key's name, a union an element holding
//! its arm's. Text is escaped where XML needs it (in attributes white space
//! too, so a reader's normalization gives it back), and a character XML
//! cannot hold is refused. A null has no spelling: an optional field that is
//! null is left out, and a null anywhere else is refused.
const std = @import("std");
const limit = @import("../core/limit.zig");
const core = @import("../core.zig");
const Decoder = @import("Decoder.zig");
const xml_text = @import("text.zig");
const Keys = @import("../core/keys.zig").Keys(void);
pub const Format = Decoder.Format;
pub const capabilities = Decoder.capabilities;
pub const canonical = false;
/// Text is checked as UTF-8 where it is escaped, in the same pass.
pub const validates_text = true;
/// The key of an element's text, which the core tells of before the element
/// begins (`holdsContent`).
pub const content_key = "$text";
pub const Error = core.EncodeError || std.Io.Writer.Error;

/// How written XML is laid out: on one line, or a child element to a line,
/// indented as `json.write` indents (an element that holds text keeps its
/// children on its line, those before the text too, since white space there
/// would be content; so does a map whose keys their own type spells, which
/// may be text).
pub const Whitespace = enum { minified, indent_1, indent_2, indent_3, indent_4, indent_8, indent_tab };

/// An element's name: one the type or the write spells, or a key's, held in
/// `names` at this index.
const Name = union(enum) { static: []const u8, held: usize };
/// Where the next value goes.
const Slot = union(enum) {
    /// The document's root element, of this name.
    root: []const u8,
    /// A child element of this name.
    child: Name,
    /// An attribute of the open start tag, its name held in `names` at this index.
    attribute: usize,
    /// Character data.
    text,
    /// None: a record or map waits for a key.
    none,
};
const Frame = struct {
    kind: enum { element, sequence, wrapper, transparent },
    /// The element's name; a sequence's items' name.
    name: Name,
    /// Where the names this frame holds start in `names`: its own, if a key
    /// gave it, then its attributes'. They are let go when it ends.
    names_start: usize,
    /// The start tag is not closed: attributes may still come.
    open_tag: bool = false,
    children: bool = false,
    /// The element holds text, written already or to come.
    text: bool = false,
    /// A map's keys come as text.
    map: bool = false,
    /// Where this element's attribute names start in `names`.
    attributes_start: usize = 0,
};

writer: *std.Io.Writer,
allocator: ?std.mem.Allocator,
indent: []const u8,
stack: std.ArrayList(Frame),
frames: [64]Frame,
/// The names held for the elements open: element names that keys gave, and
/// attribute names, to refuse one given twice.
names: Keys,
slot: Slot,
/// Namespace declarations for the root's start tag.
namespaces: []const Namespace,
done: bool,
/// How many elements are open.
elements: usize,
/// The name the next element takes was checked when its type was compiled.
name_checked: bool,
/// The record or map that begins next has text among its members.
text_ahead: bool,
const Self = @This();

pub const Namespace = struct {
    /// Empty for the default namespace.
    prefix: []const u8 = "",
    uri: []const u8,
};

pub fn init(self: *Self, writer: *std.Io.Writer, root: []const u8, whitespace: Whitespace, namespaces: []const Namespace, allocator: ?std.mem.Allocator) void {
    self.writer = writer;
    self.allocator = allocator;
    self.indent = indentUnit(whitespace);
    self.stack = .initBuffer(&self.frames);
    self.names.init();
    self.slot = .{ .root = root };
    self.namespaces = namespaces;
    self.done = false;
    self.elements = 0;
    self.name_checked = false;
    self.text_ahead = false;
}
pub fn deinit(self: *Self) void {
    if (self.stack.items.ptr != &self.frames) self.stack.deinit(self.allocator.?);
    self.names.deinit(self.allocator);
}
/// `name`'s bytes, until a name is next held.
fn spell(self: *const Self, name: Name) []const u8 {
    return switch (name) {
        .static => |spelled| spelled,
        .held => |i| self.names.at(i),
    };
}
fn indentUnit(whitespace: Whitespace) []const u8 {
    return switch (whitespace) {
        .minified => "",
        .indent_1 => " ",
        .indent_2 => "  ",
        .indent_3 => "   ",
        .indent_4 => "    ",
        .indent_8 => "        ",
        .indent_tab => "\t",
    };
}

fn put(self: *Self, out: []const u8, c: *core.Context) Error!void {
    try c.output(out.len);
    try self.writer.writeAll(out);
}
const lanes = 16;
const Lane = @Vector(lanes, u8);
/// `value` escaped as character data or an attribute's value, in one pass
/// where it needs no escape and is ASCII: the common case. A character XML
/// cannot hold, or bytes that are not UTF-8, are refused.
fn escaped(self: *Self, value: []const u8, attribute: bool, c: *core.Context) Error!void {
    var i: usize = 0;
    while (i + lanes <= value.len) : (i += lanes) {
        const v: Lane = value[i..][0..lanes].*;
        var special = (v < @as(Lane, @splat(0x20))) | (v >= @as(Lane, @splat(0x80))) | (v == @as(Lane, @splat('&'))) | (v == @as(Lane, @splat('<'))) | (v == @as(Lane, @splat('>')));
        if (attribute) special |= v == @as(Lane, @splat('"'));
        if (@reduce(.Or, special)) break;
    }
    while (i < value.len) : (i += 1) {
        const b = value[i];
        if (b < 0x20 or b >= 0x80 or b == '&' or b == '<' or b == '>' or (attribute and b == '"')) break;
    }
    if (i == value.len) return self.put(value, c);
    if (!std.unicode.utf8ValidateSlice(value[i..])) return error.InvalidUtf8;
    if (xml_text.forbidden(value[i..]) != null) return error.UnsupportedValue;
    try c.output(i + xml_text.escapedLength(value[i..], attribute));
    try self.writer.writeAll(value[0..i]);
    try xml_text.escape(self.writer, value[i..], attribute);
}
fn top(self: *Self) ?*Frame {
    if (self.stack.items.len == 0) return null;
    return &self.stack.items[self.stack.items.len - 1];
}
/// The element frame innermost, which holds what is written now.
fn element(self: *Self) ?*Frame {
    var i = self.stack.items.len;
    while (i > 0) {
        i -= 1;
        const f = &self.stack.items[i];
        if (f.kind == .element or f.kind == .wrapper) return f;
    }
    return null;
}
fn pushFrame(self: *Self, frame: Frame) Error!void {
    if (self.stack.items.len == self.stack.capacity) {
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
/// How many element frames are open: the depth of an indented line.
fn level(self: *Self) usize {
    return self.elements;
}
fn newline(self: *Self, depth: usize, c: *core.Context) Error!void {
    if (self.indent.len == 0) return;
    try c.output(1 + depth * self.indent.len);
    try self.writer.writeByte('\n');
    if (self.indent.len == 1) return self.writer.splatByteAll(self.indent[0], depth);
    for (0..depth) |_| try self.writer.writeAll(self.indent);
}
/// Closes the innermost element's start tag, if it is open.
fn closeTag(self: *Self, c: *core.Context) Error!void {
    const f = self.element() orelse return;
    if (!f.open_tag) return;
    f.open_tag = false;
    try self.put(">", c);
}
/// A slot taken, and the index of the name it brings to hold, if a key gave it.
const Taken = struct { slot: Slot, held: ?usize = null };
/// Where the next value goes, taken: a record's slot is used once.
fn take(self: *Self) Error!Taken {
    if (self.done) return error.UnsupportedValue;
    const slot = self.slot;
    if (self.top()) |f| {
        switch (f.kind) {
            // Every item of a sequence is an element of its name.
            .sequence => return .{ .slot = .{ .child = f.name } },
            else => {},
        }
    }
    self.slot = .none;
    return .{ .slot = slot, .held = switch (slot) {
        .child => |name| if (name == .held) name.held else null,
        else => null,
    } };
}
/// Lets go of the name a slot brought, once its value is written whole.
fn release(self: *Self, taken: Taken) void {
    if (taken.held) |i| self.names.reset(i);
}
/// Whether an attribute of this name declares the prefix `ns` does.
fn declares(attribute: []const u8, ns: Namespace) bool {
    if (!std.mem.startsWith(u8, attribute, "xmlns")) return false;
    const rest = attribute["xmlns".len..];
    if (ns.prefix.len == 0) return rest.len == 0;
    return rest.len > 0 and rest[0] == ':' and std.mem.eql(u8, rest[1..], ns.prefix);
}
fn checkName(name: []const u8) Error!void {
    if (!xml_text.isWholeName(name)) return error.UnsupportedValue;
}
/// The start of an element named `name`, as a child of what is open: a
/// name checked already (a field's, at compile time) or here.
fn startTag(self: *Self, name: []const u8, c: *core.Context) Error!void {
    if (!self.name_checked) try checkName(name);
    self.name_checked = false;
    try self.closeTag(c);
    const depth = self.level();
    if (self.element()) |parent| {
        if (!parent.text) try self.newline(depth, c);
        parent.children = true;
    }
    try self.put("<", c);
    try self.put(name, c);
    // The root, whatever frame a union or an `xml.Element` opened around it.
    if (depth == 0) {
        for (self.namespaces) |ns| {
            try self.put(if (ns.prefix.len == 0) " xmlns" else " xmlns:", c);
            if (ns.prefix.len != 0) {
                try checkName(ns.prefix);
                try self.put(ns.prefix, c);
            }
            try self.put("=\"", c);
            try self.escaped(ns.uri, true, c);
            try self.put("\"", c);
        }
    }
}
/// A whole element holding `value` as its text.
fn textElement(self: *Self, name: []const u8, value: []const u8, c: *core.Context) Error!void {
    try self.startTag(name, c);
    try self.put(">", c);
    try self.escaped(value, false, c);
    try self.put("</", c);
    try self.put(name, c);
    try self.put(">", c);
}
fn endTag(self: *Self, f: Frame, c: *core.Context) Error!void {
    if (f.open_tag) return self.put("/>", c);
    if (f.children and !f.text) try self.newline(self.level(), c);
    try self.put("</", c);
    try self.put(self.spell(f.name), c);
    try self.put(">", c);
}
fn finishRoot(self: *Self) void {
    if (self.stack.items.len == 0) self.done = true;
}

/// A scalar's spelling where the next value goes.
fn scalarValue(self: *Self, value: []const u8, c: *core.Context) Error!void {
    // A map's key comes as text.
    if (self.top()) |f| if (f.map and self.slot == .none) return self.key(value, c);
    const taken = try self.take();
    switch (taken.slot) {
        .root => |name| try self.textElement(name, value, c),
        .child => |name| try self.textElement(self.spell(name), value, c),
        .attribute => |i| {
            const f = self.element() orelse return error.UnsupportedValue;
            if (!f.open_tag) return error.UnsupportedValue;
            try self.put(" ", c);
            try self.put(self.names.at(i), c);
            try self.put("=\"", c);
            try self.escaped(value, true, c);
            try self.put("\"", c);
        },
        .text => {
            try self.closeTag(c);
            if (self.element()) |f| f.text = true;
            try self.escaped(value, false, c);
        },
        .none => return error.UnsupportedValue,
    }
    self.release(taken);
    self.finishRoot();
}

pub fn boolean(self: *Self, value: bool, c: *core.Context) Error!void {
    try self.scalarValue(if (value) "true" else "false", c);
}
pub fn integer(self: *Self, value: anytype, c: *core.Context) Error!void {
    var buffer: [160]u8 = undefined;
    const spelled = std.mem.print(&buffer, "{d}", .{value}) catch return error.NumberOutOfRange;
    if (limit.exceeds(spelled.len, c.limits.numeric_bytes)) return error.LengthLimit;
    try self.scalarValue(spelled, c);
}
/// The shortest spelling that reads back as the same value, or XML Schema's
/// `INF`, `-INF` and `NaN`.
pub fn floating(self: *Self, value: anytype, c: *core.Context) Error!void {
    if (std.math.isNan(value)) return self.scalarValue("NaN", c);
    if (std.math.isInf(value)) return self.scalarValue(if (value < 0) "-INF" else "INF", c);
    var buffer: [128]u8 = undefined;
    const magnitude = @abs(value);
    const decimals = magnitude == 0 or (magnitude >= 1e-5 and magnitude < 1e16);
    const spelled = (if (decimals) std.mem.print(&buffer, "{d}", .{value}) else std.mem.print(&buffer, "{e}", .{value})) catch return error.NumberOutOfRange;
    if (limit.exceeds(spelled.len, c.limits.numeric_bytes)) return error.LengthLimit;
    try self.scalarValue(spelled, c);
}
pub fn text(self: *Self, value: []const u8, c: *core.Context) Error!void {
    try self.scalarValue(value, c);
}
pub fn bytes(_: *Self, _: []const u8, _: *core.Context) Error!void {
    return error.UnsupportedValue;
}
pub fn scalar(_: *Self, _: u21, _: *core.Context) Error!void {
    return error.UnsupportedValue;
}
pub fn nullValue(_: *Self, _: *core.Context) Error!void {
    return error.UnsupportedValue;
}
/// Nothing, such as a union's arm with no payload: an empty element.
pub fn unit(self: *Self, c: *core.Context) Error!void {
    const taken = try self.take();
    switch (taken.slot) {
        .root, .child => {
            const name = switch (taken.slot) {
                .root => |name| name,
                .child => |name| self.spell(name),
                else => unreachable,
            };
            try self.startTag(name, c);
            try self.put("/>", c);
        },
        .attribute => |i| {
            const f = self.element() orelse return error.UnsupportedValue;
            if (!f.open_tag) return error.UnsupportedValue;
            try self.put(" ", c);
            try self.put(self.names.at(i), c);
            try self.put("=\"\"", c);
        },
        .text => {},
        .none => return error.UnsupportedValue,
    }
    self.release(taken);
    self.finishRoot();
}
/// A member's key: where its value goes.
/// A record's field: a name the type spells, so checked when it compiles.
pub fn field(self: *Self, comptime name: []const u8, c: *core.Context) Error!void {
    const plain = comptime name.len > 0 and name[0] != '@' and !std.mem.eql(u8, name, content_key) and xml_text.isWholeName(name);
    if (!plain) return self.key(name, c);
    if (self.slot != .none) return error.UnsupportedValue;
    self.slot = .{ .child = .{ .static = name } };
    self.name_checked = true;
}
pub fn key(self: *Self, name: []const u8, c: *core.Context) Error!void {
    if (self.slot != .none) return error.UnsupportedValue;
    if (name.len > 0 and name[0] == '@') {
        const attribute = name[1..];
        try checkName(attribute);
        const f = self.element() orelse return error.UnsupportedValue;
        if (!f.open_tag) return error.UnsupportedValue;
        // The root's start tag holds the declarations the write was given.
        if (self.elements == 1) for (self.namespaces) |ns| if (declares(attribute, ns)) return error.DuplicateField;
        try self.names.add(c, self.allocator, f.attributes_start, {}, attribute);
        self.slot = .{ .attribute = self.names.mark() - 1 };
    } else if (std.mem.eql(u8, name, content_key)) {
        self.slot = .text;
    } else {
        try checkName(name);
        try self.names.keep(self.allocator, {}, name);
        self.slot = .{ .child = .{ .held = self.names.mark() - 1 } };
    }
}

/// Whether the record or map that begins next has text among its members.
pub fn holdsContent(self: *Self, held: bool) void {
    self.text_ahead = held;
}
pub fn begin(self: *Self, kind: core.Kind, name: []const u8, len: usize, c: *core.Context) Error!void {
    _ = len;
    if (self.top()) |f| if (f.map and self.slot == .none) return error.UnsupportedValue;
    const taken = try self.take();
    // The frame holds the name a key gave until it ends.
    const names_start = taken.held orelse self.names.mark();
    switch (kind) {
        .record, .map => {
            const element_name: Name = switch (taken.slot) {
                .root => |root| .{ .static = root },
                .child => |child| child,
                else => return error.UnsupportedValue,
            };
            try self.startTag(self.spell(element_name), c);
            try self.pushFrame(.{ .kind = .element, .name = element_name, .names_start = names_start, .open_tag = true, .text = self.text_ahead, .map = kind == .map, .attributes_start = self.names.mark() });
            self.elements += 1;
        },
        .sequence, .tuple => switch (taken.slot) {
            // A sequence repeats its key's element; a sequence's item or the
            // root has no name to repeat.
            .child => |element_name| {
                if (self.top()) |f| if (f.kind == .sequence) return error.UnsupportedValue;
                try self.pushFrame(.{ .kind = .sequence, .name = element_name, .names_start = names_start });
            },
            else => return error.UnsupportedValue,
        },
        .variant => switch (taken.slot) {
            // The root is the arm's element; anywhere else an element
            // holds it.
            .root => {
                try self.pushFrame(.{ .kind = .transparent, .name = .{ .static = "" }, .names_start = names_start });
                self.slot = .{ .child = .{ .static = name } };
            },
            .child => |element_name| {
                try self.startTag(self.spell(element_name), c);
                try self.put(">", c);
                try self.pushFrame(.{ .kind = .wrapper, .name = element_name, .names_start = names_start, .attributes_start = self.names.mark() });
                self.elements += 1;
                self.slot = .{ .child = .{ .static = name } };
            },
            else => return error.UnsupportedValue,
        },
        else => return error.UnsupportedValue,
    }
}
pub fn end(self: *Self, c: *core.Context) Error!void {
    const f = self.stack.pop() orelse return error.UnsupportedValue;
    self.slot = .none;
    switch (f.kind) {
        .element, .wrapper => {
            self.elements -= 1;
            try self.endTag(f, c);
        },
        .sequence, .transparent => {},
    }
    self.names.reset(f.names_start);
    self.finishRoot();
}
/// After the value: nothing is left open.
pub fn finish(self: *Self) Error!void {
    if (!self.done or self.stack.items.len != 0) return error.UnsupportedValue;
}
