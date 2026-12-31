//! An INI document edited in place: a value set, a key or a section added or
//! removed, each found by JSON Pointer (`/key` before any section, `/section`,
//! `/section/key`) through the reader every INI parse uses and spelled by
//! `ini.write` in the same dialect, so every byte the change does not replace
//! stays as it was: comments, blank lines, the order and spacing of the rest.
//!
//! A value is replaced where it is written, its continued lines with it and
//! the comment after it kept. A key added goes on a line after its section's
//! last key, indented as that one is; a section added, at the end of the text.
//! A section set has its keys replaced under its header. A key removed takes
//! its lines, a section its header, its keys and the blank lines after them;
//! the comments above and after them stay. Each edit is read back before it is
//! kept: a change that would leave text the reader refuses, or change another
//! key or section, is an error, and the text is as it was.
const std = @import("std");
const aegis = @import("aegis");
const core = @import("../core.zig");
const edit = @import("../core/edit.zig");
const Wire = @import("Decoder.zig");
const Value = @import("Value.zig").Value;
const syntax = @import("text.zig");
const api = @import("api.zig");

pub const Error = edit.Error;
/// INI's lines. Its comments are the dialect's to say.
const layout: edit.Syntax = .{ .comment = "#" };

pub const EditOptions = struct {
    limits: core.Limits = .{},
    /// What the document is read in, and what an edit writes. Where it names a
    /// default section, that one is no member and is not reached: edited in a
    /// dialect that names none it is a section as any other.
    dialect: syntax.Dialect = .{},
};

/// Where a key and its value lie: its first line's start and the white space
/// that indents it, past its name, its delimiter where it has a value, the
/// value with its continued lines, and past the line that ends.
const Member = struct {
    line: usize,
    indent: []const u8,
    key_end: usize,
    delimiter: ?usize,
    /// Whether nothing of the value is on the first line.
    starts_empty: bool,
    value_start: usize,
    value_end: usize,
    end: usize,
};
/// Where a section lies: its header's line, and past it, where its keys start.
/// The first is the keys before any, with no header.
const Section = struct {
    name: []const u8,
    /// The dialect's default section, which no pointer reaches.
    default: bool,
    line: usize,
    indent: []const u8,
    body: usize,
    /// Its members among the document's.
    first: usize,
    count: usize,
};
/// The document read: its sections in the order they lie, and their keys.
const Read = struct {
    text: []const u8,
    sections: []const Section,
    members: []const Member,
    /// Each header and key, in the order they lie.
    entries: []const edit.Entry,

    /// Past the last line of section `s`'s last key, or of its header.
    fn bodyEnd(self: *const Read, s: usize) usize {
        const section = self.sections[s];
        return if (section.count == 0) section.body else self.members[section.first + section.count - 1].end;
    }
    /// The entry section `s`'s header is; its keys are the ones after.
    fn headerEntry(self: *const Read, s: usize) usize {
        return s - 1 + self.sections[s].first;
    }
    /// The entry after section `s`'s last.
    fn entriesEnd(self: *const Read, s: usize) usize {
        return s + self.sections[s].first + self.sections[s].count;
    }
    /// What indents a key put last in section `s`: what indents its last one,
    /// and in an empty section what indents its header, or the next one where
    /// that is deeper, which would else go on with the key's value.
    fn indentation(self: *const Read, s: usize) []const u8 {
        const section = self.sections[s];
        if (section.count != 0) return self.members[section.first + section.count - 1].indent;
        if (s + 1 == self.sections.len) return section.indent;
        const after = self.sections[s + 1].indent;
        return if (syntax.indentation(after) > syntax.indentation(section.indent)) after else section.indent;
    }
};

fn read(a: std.mem.Allocator, text: []const u8, options: EditOptions) Error!Read {
    var c: core.Context = .init(a, options.limits, .borrowed);
    return readOn(&c, text, options.dialect) catch |err| return if (err == error.OutOfMemory and c.allocation_limited) error.AllocationLimit else err;
}
/// The sections and keys of `text`, held on `c`'s allocator, charged to it.
fn readOn(c: *core.Context, text: []const u8, dialect: syntax.Dialect) Error!Read {
    try c.input(text.len);
    var d: Wire = undefined;
    d.init(c, text, dialect);
    defer d.deinit();
    try d.load(c);
    const a = c.allocator();

    var sections: std.ArrayList(Section) = .empty;
    var defaults: ?Wire.Section = if (d.defaults.name.len == 0) null else d.defaults;
    for (d.sections.items, 0..) |s, i| {
        if (defaults) |own| if (i != 0 and own.at < s.at) {
            try sections.append(a, placed(text, own, true));
            defaults = null;
        };
        const start: usize = if (std.mem.startsWith(u8, text, "\u{feff}")) 3 else 0;
        const root: Section = .{ .name = "", .default = false, .line = start, .indent = "", .body = start, .first = 0, .count = s.count };
        try sections.append(a, if (i == 0) root else placed(text, s, false));
    }
    if (defaults) |own| try sections.append(a, placed(text, own, true));

    const members = try a.alloc(Member, d.entries.items.len);
    var entries: std.ArrayList(edit.Entry) = .empty;
    for (sections.items, 0..) |s, i| {
        if (i != 0) try entries.append(a, .{ .kind = .section, .name = s.name, .value = null });
        for (d.entries.items[s.first..][0..s.count], members[s.first..][0..s.count]) |e, *m| {
            const lines = if (e.lines) |n| withoutBlankEnd(d.pieces.items[e.first..][0..n]) else null;
            m.* = memberAt(text, e.at, if (lines) |l| l[l.len - 1] else null, dialect);
            try entries.append(a, .{ .kind = .key, .name = e.key, .value = if (lines) |l| try std.mem.join(a, "\n", l) else null });
        }
    }
    // Every value is read, what it refers to with it, as a parse of the whole would.
    _ = try core.decodeAs(Value, .{}, &d, c, .{});
    return .{ .text = text, .sections = sections.items, .members = members, .entries = entries.items };
}
/// A value's lines without the blank ones after its last.
fn withoutBlankEnd(lines: []const []const u8) []const []const u8 {
    var n = lines.len;
    while (n > 1 and lines[n - 1].len == 0) n -= 1;
    return lines[0..n];
}
fn placed(text: []const u8, s: Wire.Section, default: bool) Section {
    return .{ .name = s.name, .default = default, .line = s.at, .indent = indentOf(text, s.at), .body = layout.lineEnd(text, s.at), .first = s.first, .count = s.count };
}
/// The white space that starts the line at `at`, which holds something else.
fn indentOf(text: []const u8, at: usize) []const u8 {
    const line = syntax.line(text, at).bytes;
    return line[0 .. @intFromPtr(syntax.trim(line).ptr) - @intFromPtr(line.ptr)];
}
/// The key whose line starts at `at`, with the last line of its value where it has one.
fn memberAt(text: []const u8, at: usize, last: ?[]const u8, dialect: syntax.Dialect) Member {
    const indent = indentOf(text, at);
    const content = syntax.content(syntax.line(text, at).bytes, dialect).text;
    const start = at + indent.len;
    const value = last orelse {
        const end = start + content.len;
        return .{ .line = at, .indent = indent, .key_end = end, .delimiter = null, .starts_empty = true, .value_start = end, .value_end = end, .end = layout.lineEnd(text, end) };
    };
    const i = std.mem.findAny(u8, content, dialect.delimiters).?; // the reader found the value after one
    const after = content[i + 1 ..];
    const end = @intFromPtr(value.ptr) - @intFromPtr(text.ptr) + value.len;
    return .{
        .line = at,
        .indent = indent,
        .key_end = start + syntax.trim(content[0..i]).len,
        .delimiter = start + i,
        .starts_empty = after.len == 0,
        .value_start = @intFromPtr(syntax.trim(after).ptr) - @intFromPtr(text.ptr),
        .value_end = end,
        .end = layout.lineEnd(text, end),
    };
}
/// `text` copied and read on an arena of its own.
fn hold(gpa: std.mem.Allocator, text: []const u8, options: EditOptions) Error!edit.Held(Read) {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    // Read before the arena is moved into the result: the read allocates on it.
    const r = try read(a, try a.dupe(u8, text), options);
    return .{ .arena = arena, .read = r };
}

/// What a pointer names: a key of `section`, or a section of the root, each
/// where there is one.
const Place = struct { section: usize, name: []const u8, member: ?usize, whole: ?usize };
/// A member as the writer spells it: a section, a key's line, or no line, a
/// null's where the dialect has no key with no value.
const Spelled = union(enum) { section: []const u8, key: []const u8, nothing };

/// An INI document held as its text, edited in place.
pub const Edit = struct {
    gpa: std.mem.Allocator,
    /// The text as it is now, and where each part is written in it.
    held: edit.Held(Read),
    options: EditOptions,

    /// `text` checked as INI and copied: the edit's own.
    pub fn init(gpa: std.mem.Allocator, text: []const u8, options: EditOptions) Error!Edit {
        aegis.assert.invariant(options.dialect.valid(), api.valid_dialect);
        return .{ .gpa = gpa, .held = try hold(gpa, text, options), .options = options };
    }
    pub fn deinit(self: *Edit) void {
        self.held.deinit();
    }
    /// The document as it is now.
    pub fn bytes(self: *const Edit) []const u8 {
        return self.held.read.text;
    }

    /// The value at `pointer` made `value`: replaced where it is written, or
    /// added. A struct or a map is a section, the root's alone; a null is a
    /// key with no value where the dialect has such keys, and else none, one
    /// that is there removed.
    pub fn set(self: *Edit, pointer: []const u8, value: anytype) Error!void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const r = &self.held.read;
        const path = try edit.Pointer.parse(pointer);
        const at = try place(a, r, path);
        switch (try self.spell(a, at.name, value)) {
            .nothing => return if (at.member != null or at.whole != null) self.remove(pointer),
            .key => |line| {
                const said = (try read(a, line, self.options)).entries;
                if (at.member) |m| {
                    const i = at.section + m;
                    const splice = try replaced(a, r, r.members[m], keyless(line, at.name));
                    return self.commit(a, &.{.{ .splice = splice, .from = i, .to = i + 1, .entries = said }});
                }
                const added = try addedKey(a, r, at.section, line, said, self.options.dialect);
                // A section of the name is the key now.
                return self.commit(a, if (at.whole) |s| &.{ added, cutSection(r, s) } else &.{added});
            },
            .section => |lines| {
                if (at.section != 0) return error.UnsupportedValue;
                const said = (try read(a, lines, self.options)).entries;
                if (at.whole) |s| {
                    const keys = lines[std.mem.findScalar(u8, lines, '\n').? + 1 ..]; // the header's line, which the writer ends
                    const body = r.sections[s].body;
                    const splice: edit.Splice = .{ .start = body, .end = r.bodyEnd(s), .replacement = try layout.linesAt(a, r.text, body, try under(a, r.indentation(s), keys)) };
                    return self.commit(a, &.{.{ .splice = splice, .from = r.headerEntry(s) + 1, .to = r.entriesEnd(s), .entries = said[1..] }});
                }
                const end = r.text.len;
                // A blank line before it, as the writer puts one.
                const alone = end == r.sections[0].line;
                const spaced = if (alone or blankLineEnds(r.text)) lines else try std.mem.concat(a, u8, &.{ "\n", lines });
                const added: edit.Change = .{ .splice = .{ .start = end, .end = end, .replacement = try layout.linesAt(a, r.text, end, spaced) }, .from = r.entries.len, .to = r.entries.len, .entries = said };
                return self.commit(a, if (at.member) |m| &.{ cutKey(r, 0, m), added } else &.{added});
            },
        }
    }
    /// The key or section at `pointer` taken out.
    pub fn remove(self: *Edit, pointer: []const u8) Error!void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const r = &self.held.read;
        const at = try place(a, r, try edit.Pointer.parse(pointer));
        if (at.whole) |s| return self.commit(a, &.{cutSection(r, s)});
        return self.commit(a, &.{cutKey(r, at.section, at.member orelse return error.PathNotFound)});
    }

    /// A member `name` that holds `value`.
    fn spell(self: *Edit, a: std.mem.Allocator, name: []const u8, value: anytype) Error!Spelled {
        const pair = [1]core.Pair([]const u8, @TypeOf(value)){.{ .key = name, .value = value }};
        var out: std.Io.Writer.Allocating = .init(a);
        api.write(&out.writer, core.Pairs([]const u8, @TypeOf(value)){ .items = &pair }, .{ .limits = self.options.limits, .dialect = self.options.dialect, .gpa = a }) catch |err|
            return if (err == error.WriteFailed) error.OutOfMemory else err;
        const written = out.written();
        if (written.len == 0) return .nothing;
        // No key is written that its line would make a header.
        const header = syntax.sectionName(written[0..std.mem.findScalar(u8, written, '\n').?]) != null; // the writer ends each line
        return if (header) .{ .section = written } else .{ .key = written };
    }
    /// The text `changes` make, if it reads as the document with those changes
    /// alone: that read is held for the next edit.
    fn commit(self: *Edit, a: std.mem.Allocator, changes: []const edit.Change) Error!void {
        const splices = try a.alloc(edit.Splice, changes.len);
        for (splices, changes) |*splice, change| splice.* = change.splice;
        var next = try hold(self.gpa, try edit.applied(a, self.bytes(), splices), self.options);
        errdefer next.deinit();
        if (!edit.onlyChanged(self.held.read.entries, changes, next.read.entries)) return error.UnsupportedValue;
        self.held.deinit();
        self.held = next;
    }
};

/// What `path` names: one token a key before any section or a section, two a
/// section and a key of it.
fn place(a: std.mem.Allocator, r: *const Read, path: edit.Pointer) Error!Place {
    var rest = path;
    const first = rest.next() orelse return error.PathNotFound;
    const whole = for (r.sections[1..], 1..) |s, i| {
        if (!s.default and first.is(s.name)) break i;
    } else null;
    const last = rest.next() orelse return .{ .section = 0, .name = try unescaped(a, first), .member = member(r, 0, first), .whole = whole };
    if (!rest.done()) return error.PathNotFound;
    const section = whole orelse return error.PathNotFound;
    return .{ .section = section, .name = try unescaped(a, last), .member = member(r, section, last), .whole = null };
}
fn unescaped(a: std.mem.Allocator, token: edit.Token) error{OutOfMemory}![]const u8 {
    return token.unescape(try a.alloc(u8, token.written.len));
}
/// The key of section `s` that `token` names, among the document's.
fn member(r: *const Read, s: usize, token: edit.Token) ?usize {
    const section = r.sections[s];
    return for (section.first..section.first + section.count) |m| {
        if (token.is(r.entries[s + m].name)) break m;
    } else null;
}
/// A key's line as written without the key: its delimiter and value, or nothing.
fn keyless(line: []const u8, name: []const u8) []const u8 {
    const start = std.mem.findPos(u8, line, 0, name).?; // the line is the key's, an empty one before it at most
    return line[start + name.len .. line.len - 1]; // the writer ends the line
}
/// What of the text `spelled`, a delimiter and a value or nothing, replaces
/// after `m`'s key. The text's own delimiter and white space stay.
fn replaced(a: std.mem.Allocator, r: *const Read, m: Member, spelled: []const u8) Error!edit.Splice {
    const lines = try layout.brokenAs(a, r.text, try edit.indented(a, spelled, m.indent));
    const delimiter = m.delimiter orelse return .{ .start = m.key_end, .end = m.key_end, .replacement = lines };
    if (spelled.len == 0) return .{ .start = m.key_end, .end = m.value_end, .replacement = "" };
    // ` =` and the value, after a space but where a comment would start with it.
    const value = lines[2..];
    if (value.len == 0 or value[0] != ' ') return .{ .start = delimiter + 1, .end = m.value_end, .replacement = value };
    // Where there was no value to stand after white space, one does as the delimiter does.
    const spaced = m.starts_empty and m.key_end != delimiter;
    return .{ .start = m.value_start, .end = m.value_end, .replacement = if (spaced) value else value[1..] };
}
/// `line`, a key's, put last in section `s`.
fn addedKey(a: std.mem.Allocator, r: *const Read, s: usize, line: []const u8, said: []const edit.Entry, dialect: syntax.Dialect) Error!edit.Change {
    const from = r.entriesEnd(s);
    var at = r.bodyEnd(s);
    var lines = try under(a, r.indentation(s), line);
    if (s == 0 and r.sections[0].count == 0) {
        // The document's first key before any section: above the first header
        // and the comments right above that, or after what comments there are.
        at = if (r.sections.len == 1) r.text.len else aboveHeader(r.text, r.sections[0].line, r.sections[1].line, dialect);
        if (r.sections.len != 1) lines = try std.mem.concat(a, u8, &.{ lines, "\n" });
    }
    return .{ .splice = .{ .start = at, .end = at, .replacement = try layout.linesAt(a, r.text, at, lines) }, .from = from, .to = from, .entries = said };
}
/// `lines` each after `indent`.
fn under(a: std.mem.Allocator, indent: []const u8, lines: []const u8) error{OutOfMemory}![]const u8 {
    if (indent.len == 0 or lines.len == 0) return lines;
    return std.mem.concat(a, u8, &.{ indent, try edit.indented(a, lines, indent) });
}
/// Where the comment lines right above the header at `header` start, from
/// `from` on; at the header where there are none.
fn aboveHeader(text: []const u8, from: usize, header: usize, dialect: syntax.Dialect) usize {
    var start: ?usize = null;
    var at = from;
    while (at < header) {
        const line = syntax.line(text, at);
        if (!syntax.content(line.bytes, dialect).commented) start = null else if (start == null) start = at;
        at = line.next;
    }
    return start orelse header;
}
/// Whether the text's last line is a blank one, ended.
fn blankLineEnds(text: []const u8) bool {
    if (!std.mem.endsWith(u8, text, "\n")) return false;
    const line = layout.lineStart(text, text.len - 1);
    return syntax.trim(text[line..]).len == 0;
}
fn cutKey(r: *const Read, s: usize, m: usize) edit.Change {
    return .{ .splice = .{ .start = r.members[m].line, .end = r.members[m].end, .replacement = "" }, .from = s + m, .to = s + m + 1, .entries = &.{} };
}
/// A section taken out: its header, its keys, what is between them, and the
/// blank lines after.
fn cutSection(r: *const Read, s: usize) edit.Change {
    var end = r.bodyEnd(s);
    while (end < r.text.len) {
        const line = syntax.line(r.text, end);
        if (syntax.trim(line.bytes).len != 0) break;
        end = @min(line.next, r.text.len);
    }
    return .{ .splice = .{ .start = r.sections[s].line, .end = end, .replacement = "" }, .from = r.headerEntry(s), .to = r.entriesEnd(s), .entries = &.{} };
}
