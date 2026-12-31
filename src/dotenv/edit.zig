//! A .env file edited in place: a key's value set, a key added or removed,
//! each found by JSON Pointer (`/KEY`) through the reader every .env parse
//! uses and spelled by `dotenv.write`, so every byte the change does not
//! replace stays as it was: comments, blank lines, `export`, the order and
//! quoting of the rest. A value is replaced where it is written, the comment
//! after it kept; a key added goes on a line after the last key's; one removed
//! takes its lines and the comment on them. Each edit is read back before it is kept: a
//! change that would leave text the reader refuses, or change another key, is
//! an error, and the text is as it was.
const std = @import("std");
const core = @import("../core.zig");
const edit = @import("../core/edit.zig");
const Wire = @import("Decoder.zig");
const syntax = @import("text.zig");
const api = @import("api.zig");

pub const Error = edit.Error;
/// .env's lines and comments.
const layout: edit.Syntax = .{ .comment = "#", .lone_returns = true };

pub const EditOptions = struct {
    limits: core.Limits = .{},
};

/// Where a key and its value lie, quotes and all; `value` is where the value
/// lies, or null for a key with no `=`.
const Member = struct { start: usize, key_end: usize, value: ?struct { start: usize, end: usize } };
/// The file read: its keys, with where each is written.
const Read = struct {
    text: []const u8,
    members: []const Member,
    entries: []const edit.Entry,

    /// Where the line holding the end of member `i` ends.
    fn lineEnd(self: *const Read, i: usize) usize {
        const m = self.members[i];
        return layout.lineEnd(self.text, if (m.value) |v| v.end else m.key_end);
    }
};

fn read(a: std.mem.Allocator, text: []const u8, options: EditOptions) Error!Read {
    var c: core.Context = .init(a, options.limits, .borrowed);
    return readOn(&c, text) catch |err| return if (err == error.OutOfMemory and c.allocation_limited) error.AllocationLimit else err;
}
/// The keys of `text`, held on `c`'s allocator, charged to it.
fn readOn(c: *core.Context, text: []const u8) Error!Read {
    try c.input(text.len);
    var d: Wire = undefined;
    d.init(c, text, .text);
    defer d.deinit();
    try d.load(c);
    const a = c.allocator();
    const members = try a.alloc(Member, d.bindings.items.len);
    const entries = try a.alloc(edit.Entry, d.bindings.items.len);
    for (d.bindings.items, members, entries) |binding, *m, *entry| {
        const b = binding.binding;
        m.* = .{ .start = b.at, .key_end = syntax.keySpanEnd(text, b.at), .value = null };
        entry.* = .{ .kind = .key, .name = b.key, .value = null };
        const v = b.value orelse continue;
        const body = @intFromPtr(v.body.ptr) - @intFromPtr(text.ptr);
        const quote = @intFromBool(v.quoting != .none);
        m.value = .{ .start = body - quote, .end = body + v.body.len + quote };
        const said = try a.alloc(u8, v.body.len);
        entry.value = said[0..syntax.unescape(v, said)];
    }
    return .{ .text = text, .members = members, .entries = entries };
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

/// A .env file held as its text, edited in place.
pub const Edit = struct {
    gpa: std.mem.Allocator,
    /// The text as it is now, and where each key is written in it.
    held: edit.Held(Read),
    options: EditOptions,

    /// `text` checked as a .env file and copied: the edit's own.
    pub fn init(gpa: std.mem.Allocator, text: []const u8, options: EditOptions) Error!Edit {
        return .{ .gpa = gpa, .held = try hold(gpa, text, options), .options = options };
    }
    pub fn deinit(self: *Edit) void {
        self.held.deinit();
    }
    /// The file as it is now.
    pub fn bytes(self: *const Edit) []const u8 {
        return self.held.read.text;
    }

    /// The value of the key `pointer` names (`/KEY`) made `value`, or the key
    /// added after the last one. A null is a key with no `=`.
    pub fn set(self: *Edit, pointer: []const u8, value: anytype) Error!void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const r = &self.held.read;
        const name = try keyOf(a, pointer);
        const line = try self.spell(a, name, value);
        const said = (try read(a, line, self.options)).entries;
        const i = find(r, name) orelse {
            const count = r.members.len;
            const at = if (count == 0) r.text.len else r.lineEnd(count - 1);
            const added: edit.Splice = .{ .start = at, .end = at, .replacement = try layout.linesAt(a, r.text, at, line) };
            return self.commit(a, .{ .splice = added, .from = count, .to = count, .entries = said });
        };
        // The line is the key, `=` and the value where it has one, and a line feed.
        const spelled = line[syntax.keySpanEnd(line, 0) .. line.len - 1];
        return self.commit(a, .{ .splice = try replaced(a, r.text, r.members[i], spelled), .from = i, .to = i + 1, .entries = said });
    }
    /// The key `pointer` names taken out, with its lines.
    pub fn remove(self: *Edit, pointer: []const u8) Error!void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const r = &self.held.read;
        const i = find(r, try keyOf(a, pointer)) orelse return error.PathNotFound;
        const cut: edit.Splice = .{ .start = layout.lineStart(r.text, r.members[i].start), .end = r.lineEnd(i), .replacement = "" };
        return self.commit(a, .{ .splice = cut, .from = i, .to = i + 1, .entries = &.{} });
    }

    /// The line of `name` with `value`.
    fn spell(self: *Edit, a: std.mem.Allocator, name: []const u8, value: anytype) Error![]const u8 {
        const pair = [1]core.Pair([]const u8, @TypeOf(value)){.{ .key = name, .value = value }};
        var out: std.Io.Writer.Allocating = .init(a);
        api.write(&out.writer, core.Pairs([]const u8, @TypeOf(value)){ .items = &pair }, .{ .limits = self.options.limits, .gpa = a }) catch |err|
            return if (err == error.WriteFailed) error.OutOfMemory else err;
        return out.written();
    }
    /// The text `change` makes, if it reads as the file with that change alone:
    /// that read is held for the next edit.
    fn commit(self: *Edit, a: std.mem.Allocator, change: edit.Change) Error!void {
        var next = try hold(self.gpa, try edit.applied(a, self.bytes(), &.{change.splice}), self.options);
        errdefer next.deinit();
        if (!edit.onlyChanged(self.held.read.entries, &.{change}, next.read.entries)) return error.UnsupportedValue;
        self.held.deinit();
        self.held = next;
    }
};

/// The key `pointer` names: its one token.
fn keyOf(a: std.mem.Allocator, pointer: []const u8) Error![]const u8 {
    var path = try edit.Pointer.parse(pointer);
    const token = path.next() orelse return error.PathNotFound;
    if (!path.done()) return error.PathNotFound;
    return token.unescape(try a.alloc(u8, token.written.len));
}
fn find(r: *const Read, name: []const u8) ?usize {
    return for (r.entries, 0..) |entry, i| {
        if (std.mem.eql(u8, entry.name, name)) break i;
    } else null;
}
/// What of `text` `spelled`, a key's `=` and value or nothing, replaces after
/// `m`'s key. The white space around the `=` stays, but where the value would
/// be read as a comment after it.
fn replaced(a: std.mem.Allocator, text: []const u8, m: Member, spelled: []const u8) error{OutOfMemory}!edit.Splice {
    const end = if (m.value) |v| v.end else m.key_end;
    var start = m.key_end;
    var written = spelled;
    if (m.value) |v| if (spelled.len != 0) {
        written = spelled[1..]; // a value's spelling starts with its `=`
        const comment = std.mem.startsWith(u8, written, "#");
        // Only white space stands between a key and its `=`.
        start = if (comment) std.mem.findScalarPos(u8, text, m.key_end, '=').? + 1 else v.start;
    };
    // A comment right after what was there would be part of an unquoted value.
    if (written.len != 0 and end < text.len and text[end] == '#') written = try std.mem.concat(a, u8, &.{ written, " " });
    return .{ .start = start, .end = end, .replacement = written };
}
