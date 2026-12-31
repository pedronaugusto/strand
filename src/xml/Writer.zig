//! One XML document written to a `*std.Io.Writer` a piece at a time: its
//! elements begun and ended, their attributes, text, CDATA sections, comments
//! and processing instructions, a value written as `xml.write` writes one, and
//! the tokens an `xml.Scanner` gives of another document. Nothing is held but
//! the names of the elements open and of the attributes of the last start tag,
//! so a document may be longer than memory.
//!
//! What is written is well-formed: each piece is refused where XML has no
//! place for it, and before any of it is written. Whether a prefix is bound
//! to a namespace is not looked at.
const std = @import("std");
const core = @import("../core.zig");
const api = @import("api.zig");
const Scanner = @import("Scanner.zig");
const xml_text = @import("text.zig");

const Self = @This();

/// How the document is laid out, and what bounds it.
options: Options,

// Private from here.
gpa: std.mem.Allocator,
output: *std.Io.Writer,
place: Place = .start,
/// The elements open, outermost first.
open: std.ArrayList(Open) = .empty,
/// Their names end to end, and after those the names of the attributes of a
/// start tag still open.
names: std.ArrayList(u8) = .empty,
/// Those attributes.
attributes: Attributes = .empty,
/// The start tag of the element begun last is not closed: attributes may come.
tag_open: bool = false,
/// Whether a write failed part of the way.
broken: bool = false,

pub const Options = struct {
    /// `depth` bounds the elements open, and the rest a value at a time
    /// (`element`).
    limits: core.Limits = .{},
    /// Laid out, each element, comment and instruction is on a line of its
    /// own, but in an element that holds text, whose text the line breaks
    /// would be: there nothing is put between what is written once its text
    /// has begun. Give an element that begins with a child and has text later
    /// a `text("")` first.
    whitespace: api.Whitespace = .minified,
};

/// What of a document came last.
const Place = enum { start, prolog, after_doctype, inside, epilog };
const Open = struct { name: Span, children: bool = false, text: bool = false };
/// A name's place in `names`.
const Span = struct {
    start: usize,
    len: usize,

    fn of(span: Span, names: []const u8) []const u8 {
        return names[span.start..][0..span.len];
    }
};
/// The attributes of one tag, told apart by the names their places hold.
const Attributes = std.array_hash_map.Custom(Span, void, struct {
    names: []const u8,

    pub fn hash(context: @This(), span: Span) u32 {
        return std.array_hash_map.hashString(span.of(context.names));
    }
    pub fn eql(context: @This(), a: Span, b: Span, _: usize) bool {
        return std.mem.eql(u8, a.of(context.names), b.of(context.names));
    }
}, true);

/// What placing a piece can fail with. `Misplaced`: XML has no place for it
/// where the document is, such as text outside the root element, an attribute
/// after an element's content, a second root, or anything at all after a write
/// that failed, which leaves part of a piece behind.
pub const Error = std.Io.Writer.Error || std.mem.Allocator.Error || error{ Misplaced, DepthLimit };
/// What a piece that holds text can fail with besides: `UnsupportedValue`, a
/// character XML cannot hold, a name that is none, or what would end the piece
/// before its end.
pub const TextError = Error || error{ InvalidUtf8, UnsupportedValue };

/// A writer of one document to `output`. Writes nothing yet.
pub fn init(gpa: std.mem.Allocator, output: *std.Io.Writer, options: Options) Self {
    return .{ .options = options, .gpa = gpa, .output = output };
}

/// Releases what the writer holds. The output is the caller's, to flush too.
pub fn deinit(self: *Self) void {
    self.open.deinit(self.gpa);
    self.names.deinit(self.gpa);
    self.attributes.deinit(self.gpa);
    self.* = undefined;
}

/// Writes `<?xml version="1.0" encoding="UTF-8"?>`, which comes first where
/// there is one.
pub fn declaration(self: *Self, standalone: ?bool) Error!void {
    if (self.broken or self.place != .start) return error.Misplaced;
    self.broken = true;
    try self.output.writeAll("<?xml version=\"1.0\" encoding=\"UTF-8\"");
    if (standalone) |alone| try self.output.writeAll(if (alone) " standalone=\"yes\"" else " standalone=\"no\"");
    try self.output.writeAll("?>");
    self.broken = false;
    self.place = .prolog;
}

/// Writes a doctype that names the root and, where it has them, the DTD's
/// public and system identifiers. A public one alone is `UnsupportedValue`,
/// as is one with a character XML gives none.
pub fn doctype(self: *Self, root: []const u8, public_id: ?[]const u8, system_id: ?[]const u8) TextError!void {
    try self.doctypeWith(.{ .name = root, .public_id = public_id, .system_id = system_id, .internal = null, .internal_at = 0 });
}
fn doctypeWith(self: *Self, d: Scanner.Doctype) TextError!void {
    if (self.broken or (self.place != .start and self.place != .prolog)) return error.Misplaced;
    try checkName(d.name);
    if (d.public_id) |id| {
        if (d.system_id == null) return error.UnsupportedValue;
        for (id) |b| if (!Scanner.isPubidChar(b)) return error.UnsupportedValue;
    }
    if (d.system_id) |id| {
        try checkCharacters(id);
        if (std.mem.findScalar(u8, id, '"') != null and std.mem.findScalar(u8, id, '\'') != null) return error.UnsupportedValue;
    }
    const out = self.output;
    self.broken = true;
    try self.lineStart();
    try out.writeAll("<!DOCTYPE ");
    try out.writeAll(d.name);
    if (d.system_id) |id| {
        // A public identifier has no `"` in it.
        if (d.public_id) |public| try out.print(" PUBLIC \"{s}\"", .{public}) else try out.writeAll(" SYSTEM");
        const quote = if (std.mem.findScalar(u8, id, '"') == null) "\"" else "'";
        for ([_][]const u8{ " ", quote, id, quote }) |part| try out.writeAll(part);
    }
    if (d.internal) |subset| for ([_][]const u8{ " [", subset, "]" }) |part| try out.writeAll(part);
    try out.writeByte('>');
    self.broken = false;
    self.place = .after_doctype;
}

/// Begins an element: the document's root, or a child of the one begun last.
pub fn begin(self: *Self, name: []const u8) TextError!void {
    if (self.broken or self.place == .epilog) return error.Misplaced;
    try checkName(name);
    if (self.open.items.len >= self.options.limits.depth) return error.DepthLimit;
    try self.open.ensureUnusedCapacity(self.gpa, 1);
    try self.names.ensureUnusedCapacity(self.gpa, name.len);
    self.broken = true;
    try self.lineStart();
    try self.output.writeByte('<');
    try self.output.writeAll(name);
    self.broken = false;
    if (self.top()) |parent| parent.children = true;
    // The names of its parent's attributes are gone, so there is room for its own.
    self.open.appendAssumeCapacity(.{ .name = .{ .start = self.names.items.len, .len = name.len } });
    self.names.appendSliceAssumeCapacity(name);
    self.tag_open = true;
    self.place = .inside;
}

/// Gives the element begun last an attribute, before anything it holds. White
/// space other than a blank is written as a reference, so that it is read back
/// as it is. `error.DuplicateField` where the element has one of this name.
pub fn attribute(self: *Self, name: []const u8, value: []const u8) (TextError || error{DuplicateField})!void {
    if (self.broken or !self.tag_open) return error.Misplaced;
    try checkName(name);
    _ = try xml_text.escapedLength(value, true);
    try self.nameAttribute(name);
    self.broken = true;
    for ([_][]const u8{ " ", name, "=\"" }) |part| try self.output.writeAll(part);
    try xml_text.escape(self.output, value, true);
    try self.output.writeByte('"');
    self.broken = false;
}
fn nameAttribute(self: *Self, name: []const u8) error{ OutOfMemory, DuplicateField }!void {
    const held: Span = .{ .start = self.names.items.len, .len = name.len };
    try self.names.appendSlice(self.gpa, name);
    errdefer self.names.items.len = held.start;
    if ((try self.attributes.getOrPutContext(self.gpa, held, .{ .names = self.names.items })).found_existing) return error.DuplicateField;
}

/// Writes character data in the element begun last, escaped where XML needs
/// it. Text of no bytes says that the element holds text.
pub fn text(self: *Self, value: []const u8) TextError!void {
    if (self.broken or self.place != .inside) return error.Misplaced;
    _ = try xml_text.escapedLength(value, false);
    if (value.len != 0) {
        self.broken = true;
        try self.closeTag();
        try xml_text.escape(self.output, value, false);
        self.broken = false;
    }
    self.open.items[self.open.items.len - 1].text = true;
}

/// Writes character data as a CDATA section: more than one where it holds a
/// `]]>`, and a carriage return as a reference between two, as a section has no
/// escape for either.
pub fn cdata(self: *Self, value: []const u8) TextError!void {
    if (self.broken or self.place != .inside) return error.Misplaced;
    try checkCharacters(value);
    const out = self.output;
    self.broken = true;
    try self.closeTag();
    try out.writeAll("<![CDATA[");
    var written: usize = 0;
    var at: usize = 0;
    while (std.mem.findAnyPos(u8, value, at, "]\r")) |i| {
        at = i + 1;
        if (value[i] == '\r') {
            try out.writeAll(value[written..i]);
            try out.writeAll("]]>&#13;<![CDATA[");
            written = at;
        } else if (std.mem.startsWith(u8, value[i..], "]]>")) {
            at = i + 2;
            try out.writeAll(value[written..at]);
            try out.writeAll("]]><![CDATA[");
            written = at;
        }
    }
    try out.writeAll(value[written..]);
    try out.writeAll("]]>");
    self.broken = false;
    self.open.items[self.open.items.len - 1].text = true;
}

/// Writes a comment, anywhere but before the declaration. `UnsupportedValue`
/// where it holds `--` or ends in `-`. A reader has a carriage return in one as
/// a line feed.
pub fn comment(self: *Self, value: []const u8) TextError!void {
    if (self.broken) return error.Misplaced;
    try checkCharacters(value);
    if (std.mem.find(u8, value, "--") != null or std.mem.endsWith(u8, value, "-")) return error.UnsupportedValue;
    try self.aside(&.{ "<!--", value, "-->" });
}

/// Writes a processing instruction, anywhere but before the declaration.
/// `UnsupportedValue` where its target is `xml`, in any case, or its data holds
/// `?>` or begins with white space, which is what separates the two.
pub fn instruction(self: *Self, target: []const u8, data: []const u8) TextError!void {
    if (self.broken) return error.Misplaced;
    try checkName(target);
    try checkCharacters(data);
    if (std.ascii.eqlIgnoreCase(target, "xml") or std.mem.find(u8, data, "?>") != null) return error.UnsupportedValue;
    if (data.len != 0 and xml_text.isSpace(data[0])) return error.UnsupportedValue;
    try self.aside(&.{ "<?", target, if (data.len == 0) "" else " ", data, "?>" });
}
fn aside(self: *Self, parts: []const []const u8) Error!void {
    self.broken = true;
    try self.lineStart();
    for (parts) |part| try self.output.writeAll(part);
    self.broken = false;
    if (self.top()) |parent| parent.children = true;
    if (self.place == .start) self.place = .prolog;
}

/// Ends the element begun last.
pub fn end(self: *Self) Error!void {
    if (self.broken) return error.Misplaced;
    const last = (self.top() orelse return error.Misplaced).*;
    const out = self.output;
    self.broken = true;
    if (self.tag_open) {
        try out.writeAll("/>");
    } else {
        if (last.children and !last.text) try self.newline(self.open.items.len - 1);
        for ([_][]const u8{ "</", last.name.of(self.names.items), ">" }) |part| try out.writeAll(part);
    }
    self.broken = false;
    self.attributes.clearRetainingCapacity();
    self.tag_open = false;
    self.open.items.len -= 1;
    self.names.items.len = last.name.start;
    if (self.open.items.len == 0) self.place = .epilog;
}

/// Writes `v` as an element named `name`, as `xml.write` writes a document
/// whose root that is: on one line, and a union as its arm's element. A value
/// that is refused may leave part of itself behind, and the document cannot go
/// on: write one that may be refused to a buffer first.
pub fn element(self: *Self, name: []const u8, v: anytype) (api.WriteError(@TypeOf(v)) || TextError)!void {
    if (self.broken or self.place == .epilog) return error.Misplaced;
    if (self.open.items.len >= self.options.limits.depth) return error.DepthLimit;
    self.broken = true;
    try self.lineStart();
    try api.write(self.output, v, .{ .root = name, .declaration = false, .limits = self.options.limits, .gpa = self.gpa });
    self.broken = false;
    if (self.top()) |parent| parent.children = true else self.place = .epilog;
}

/// Writes a token an `xml.Scanner` gave, as its document has it: references
/// stay as they are, so the names they refer to are that document's. What a
/// caller leaves out or puts between two tokens makes another document of it.
/// Its white space comes as text, so a document copied whole is laid out as it
/// was where this one is `.minified`. A declaration says UTF-8, which the
/// scanner's input is.
pub fn copy(self: *Self, token: Scanner.Token) (TextError || error{DuplicateField})!void {
    switch (token) {
        .declaration => |d| try self.declaration(d.standalone),
        .doctype => |d| try self.doctypeWith(d),
        .start => |tag| {
            try self.begin(tag.name);
            var attributes = tag.attributes();
            while (attributes.next()) |a| try self.nameAttribute(a.name);
            self.broken = true;
            try self.output.writeAll(std.mem.trimEnd(u8, tag.raw, " \t\r\n"));
            self.broken = false;
        },
        // An element with nothing in it is written `<a/>`, however it was.
        .end => |name| {
            const last = self.top() orelse return error.Misplaced;
            if (!std.mem.eql(u8, name, last.name.of(self.names.items))) return error.Misplaced;
            try self.end();
        },
        .text => |written| {
            if (self.broken) return error.Misplaced;
            if (self.place != .inside and !xml_text.allSpace(written)) return error.Misplaced;
            // White space before the declaration would be text before it.
            if (self.place == .start and written.len != 0) self.place = .prolog;
            self.broken = true;
            try self.closeTag();
            try self.output.writeAll(written);
            self.broken = false;
            if (self.top()) |parent| parent.text = true;
        },
        .cdata => |written| {
            if (self.broken or self.place != .inside) return error.Misplaced;
            self.broken = true;
            try self.closeTag();
            for ([_][]const u8{ "<![CDATA[", written, "]]>" }) |part| try self.output.writeAll(part);
            self.broken = false;
            self.open.items[self.open.items.len - 1].text = true;
        },
        .comment => |written| {
            if (self.broken) return error.Misplaced;
            try self.aside(&.{ "<!--", written, "-->" });
        },
        .pi => |pi| {
            if (self.broken) return error.Misplaced;
            try self.aside(&.{ "<?", pi.target, if (pi.data.len == 0) "" else " ", pi.data, "?>" });
        },
    }
}

/// Says that the document is whole. `error.Misplaced` where it is not: it has
/// no root, an element is still open, or a write failed.
pub fn finish(self: *const Self) error{Misplaced}!void {
    if (self.place != .epilog or self.broken) return error.Misplaced;
}

fn top(self: *const Self) ?*Open {
    const open = self.open.items;
    return if (open.len == 0) null else &open[open.len - 1];
}
/// Closes the start tag of the element begun last, where it is open, and lets
/// go of its attributes' names.
fn closeTag(self: *Self) std.Io.Writer.Error!void {
    if (!self.tag_open) return;
    try self.output.writeByte('>');
    self.tag_open = false;
    self.attributes.clearRetainingCapacity();
    const last = self.open.items[self.open.items.len - 1].name;
    self.names.items.len = last.start + last.len;
}
/// Closes the start tag before what comes next, which goes on a line of its
/// own where the document is laid out so and its element holds no text.
fn lineStart(self: *Self) std.Io.Writer.Error!void {
    try self.closeTag();
    if (self.place == .start) return;
    if (self.top()) |parent| if (parent.text) return;
    try self.newline(self.open.items.len);
}
fn newline(self: *Self, depth: usize) std.Io.Writer.Error!void {
    const unit = self.options.whitespace.unit();
    if (unit.len == 0) return;
    try self.output.writeByte('\n');
    for (0..depth) |_| try self.output.writeAll(unit);
}
fn checkName(name: []const u8) error{UnsupportedValue}!void {
    if (!xml_text.isWholeName(name)) return error.UnsupportedValue;
}
fn checkCharacters(value: []const u8) error{ InvalidUtf8, UnsupportedValue }!void {
    const view = try std.unicode.Utf8View.init(value);
    var characters = view.iterator();
    while (characters.nextCodepoint()) |c| if (!xml_text.isChar(c)) return error.UnsupportedValue;
}
