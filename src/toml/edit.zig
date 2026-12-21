//! TOML edited in place: a value set, a key added, an element inserted, a
//! key or a table removed, each found by JSON Pointer through the reader
//! every TOML parse uses (recording where each part is written) and spelled
//! by TOML's own writer, so every byte the change does not replace stays as
//! it was: comments, blank lines, key order, quoting, number spelling.
//!
//! A value written `key = value`, or in an array, is replaced where it is. A
//! key added to a table goes after the last `key = value` line of its
//! section (or inside its braces, for an inline table; under its dotted
//! prefix, for a table dotted keys made), and a table or an array of tables
//! added is a new section at the end of its parent's. A table made by
//! headers is set by removing it and adding the new one; an element of an
//! array of tables, by writing its section again where it is. Removing a
//! key takes its line; removing a table takes every section and dotted key
//! it is made of. The comment lines right above a header are its section's:
//! what goes between two sections goes above them, and a section removed
//! ends at its last line, the comments after it left. Each edit is read
//! back before it is kept: a change that would leave text the reader
//! refuses is an error, and the text is as it was.
const std = @import("std");
const aegis = @import("aegis");
const core = @import("../core.zig");
const edit = @import("../core/edit.zig");
const syntax = @import("syntax.zig");
const api = @import("api.zig");
const strings = @import("text.zig");

pub const Error = edit.Error;
const none = syntax.none;

pub const EditOptions = struct {
    limits: core.Limits = .{},
    version: syntax.Version = .v1_1,
};

/// The document read, with where each part is written.
const Read = struct {
    doc: syntax.Document,
    spans: syntax.Spans,
    /// Each node's container.
    parents: []u32,
    text: []const u8,

    fn node(self: *const Read, n: u32) syntax.Node {
        return self.doc.nodes.items[n];
    }
    fn span(self: *const Read, n: u32) syntax.NodeSpan {
        return self.spans.nodes.items[n];
    }
    fn keyOf(self: *const Read, n: u32) []const u8 {
        return self.doc.bytes(self.node(n).keyRef()).bytes;
    }
    fn isUnder(self: *const Read, n: u32, ancestor: u32) bool {
        var at = n;
        while (at != none) : (at = self.parents[at]) if (at == ancestor) return true;
        return false;
    }
    /// The header whose section is table `n`'s, if any.
    fn header(self: *const Read, n: u32) ?syntax.Header {
        for (self.spans.headers.items) |h| if (h.node == n) return h;
        return null;
    }
};

fn readDocument(a: std.mem.Allocator, text: []const u8, options: EditOptions) Error!Read {
    var c: core.Context = .init(a, options.limits, .borrowed);
    try c.input(text.len);
    var failed: usize = 0;
    var spans: syntax.Spans = .{};
    const doc = try syntax.readSpans(&c, a, text, options.version, &failed, &spans);
    const parents = try a.alloc(u32, doc.nodes.items.len);
    @memset(parents, none);
    for (doc.nodes.items, 0..) |n, i| {
        if (n.kind != .table and n.kind != .array) continue;
        var child = n.first();
        while (child != none) : (child = doc.nodes.items[child].next) parents[child] = @intCast(i);
    }
    return .{ .doc = doc, .spans = spans, .parents = parents, .text = text };
}
/// `text` copied and read on an arena of its own.
fn hold(gpa: std.mem.Allocator, text: []const u8, options: EditOptions) Error!edit.Held(Read) {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    // Read before the arena is moved into the result: the read allocates on it.
    const r = try readDocument(a, try a.dupe(u8, text), options);
    return .{ .arena = arena, .read = r };
}

/// A TOML document held as its text, edited in place.
pub const Edit = struct {
    gpa: std.mem.Allocator,
    /// The text as it is now, and where each part is written in it.
    held: edit.Held(Read),
    options: EditOptions,
    /// The next commit leaves the text it replaces to the caller: an edit of
    /// several commits keeps the text it started from until it is done.
    keep_held: bool = false,

    /// `text` checked as TOML and copied: the edit's own.
    pub fn init(gpa: std.mem.Allocator, text: []const u8, options: EditOptions) Error!Edit {
        return .{ .gpa = gpa, .held = try hold(gpa, text, options), .options = options };
    }
    pub fn deinit(self: *Edit) void {
        self.held.deinit();
    }
    /// The document as it is now.
    pub fn bytes(self: *const Edit) []const u8 {
        return self.held.read.text;
    }

    /// The value at `pointer` made `value`: replaced where it is written as a
    /// value or as an element's section, or a table remade, or a key added
    /// where there is none, or an element appended where the last token is `-`.
    pub fn set(self: *Edit, pointer: []const u8, value: anytype) Error!void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const r = &self.held.read;
        const path = try edit.Pointer.parse(pointer);
        if (try find(a, r, path)) |n| {
            if (inlineValue(r, n)) {
                const s = r.span(n);
                return self.commit(a, &.{.{ .start = s.start, .end = s.end, .replacement = try self.spellInline(a, value) }});
            }
            // An element of an array of tables: the one after it would be at
            // its index once it is removed.
            if (r.parents[n] != none and r.node(r.parents[n]).kind == .array) return self.setTable(a, r, path, n, value);
            // Removed and added in its place: one edit, undone if either fails.
            var steps = self.begin();
            errdefer self.undo(steps);
            try self.remove(pointer);
            try self.set(pointer, value);
            return self.done(&steps);
        }
        const split = path.split() orelse return error.PathNotFound;
        const parent = (try find(a, r, split.parent)) orelse return error.PathNotFound;
        return self.add(a, r, split.parent, parent, split.last, null, value);
    }
    /// `value` put into the array before the element `pointer` names, or at
    /// its end for `-`; into a table, as `set` adds a key.
    pub fn insert(self: *Edit, pointer: []const u8, value: anytype) Error!void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const r = &self.held.read;
        const split = (try edit.Pointer.parse(pointer)).split() orelse return error.PathNotFound;
        const parent = (try find(a, r, split.parent)) orelse return error.PathNotFound;
        if (r.node(parent).kind == .table) return self.set(pointer, value);
        const at = if (split.last.isEnd()) r.node(parent).count() else split.last.index() orelse return error.PathNotFound;
        if (at > r.node(parent).count()) return error.PathNotFound;
        return self.add(a, r, split.parent, parent, split.last, at, value);
    }
    /// The key, element or table at `pointer` taken out, with its line, or
    /// every section and dotted key a table is made of. A table that only
    /// what was taken out made (`[a.b.c]` for `a.b`, `a.b = 1` for `a`)
    /// stays, empty, as a removal leaves the rest.
    pub fn remove(self: *Edit, pointer: []const u8) Error!void {
        const parent = ((try edit.Pointer.parse(pointer)).split() orelse return error.PathNotFound).parent;
        // A table remade is part of the one edit.
        var steps = self.begin();
        errdefer self.undo(steps);
        try self.keep(parent, try self.cut(pointer));
        self.done(&steps);
    }
    /// An edit made of several commits: the text it starts from is held
    /// until it is done, and is the text again if one of them fails.
    const Steps = struct {
        before: edit.Held(Read),
        /// Whether these are steps of another such edit that has made no
        /// commit yet, which then holds the text they start from.
        inner: bool,
    };
    fn begin(self: *Edit) Steps {
        const steps: Steps = .{ .before = self.held, .inner = self.keep_held };
        self.keep_held = true;
        return steps;
    }
    /// The text as it was before `steps`.
    fn undo(self: *Edit, steps: Steps) void {
        if (!self.keep_held) self.held.deinit();
        self.held = steps.before;
        self.keep_held = steps.inner;
    }
    /// The end of `steps`, one commit at least among them.
    fn done(self: *Edit, steps: *Steps) void {
        aegis.assert.invariant(!self.keep_held, "a step was committed, so the text held is not the one the steps began with");
        if (!steps.inner) steps.before.deinit();
    }
    /// The container `path` reached before a removal, of `kind`, made again
    /// empty where nothing defines it now, and its own the same way.
    fn keep(self: *Edit, path: edit.Pointer, kind: syntax.Kind) Error!void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const r = &self.held.read;
        if (try find(a, r, path) != null) return;
        const split = path.split() orelse return;
        try self.keep(split.parent, .table);
        if (kind == .array) return self.set(path.rest, [0]u8{});
        return self.set(path.rest, struct {}{});
    }
    /// The removal itself, giving the kind of container it was in.
    fn cut(self: *Edit, pointer: []const u8) Error!syntax.Kind {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const r = &self.held.read;
        const n = (try find(a, r, try edit.Pointer.parse(pointer))) orelse return error.PathNotFound;
        const parent = r.parents[n];
        if (parent == none) return error.PathNotFound;
        const kind = r.node(parent).kind;
        const text = self.bytes();
        var splices: std.ArrayList(edit.Splice) = .empty;
        if (inlineValue(r, n)) {
            const s = r.span(n);
            const start = if (s.entry != none) s.entry else s.start;
            if (inlineContainer(r, parent)) {
                try splices.append(a, memberCut(r, parent, n, start, s.end));
            } else if (inlineAround(r, n)) |container| {
                // A dotted key's value inside braces: a member of them.
                try splices.append(a, memberCut(r, container, n, start, s.end));
            } else {
                try splices.append(a, lineCut(text, start, s.end));
            }
            try self.commit(a, splices.items);
            return kind;
        }
        if (inlineAround(r, n)) |container| {
            // A table dotted keys make inside braces: the braces' members
            // but those under it, written again between them.
            var kept: std.ArrayList([]const u8) = .empty;
            for (r.spans.nodes.items, 0..) |s, i| {
                const at: u32 = @intCast(i);
                if (s.entry == none or (inlineAround(r, at) orelse none) != container or r.isUnder(at, n)) continue;
                try kept.append(a, text[s.entry..s.end]);
            }
            const inner = try std.mem.join(a, ", ", kept.items);
            const c = r.span(container);
            const replacement = if (kept.items.len == 0) "{}" else try std.mem.concat(a, u8, &.{ "{ ", inner, " }" });
            try self.commit(a, &.{.{ .start = c.start, .end = c.end, .replacement = replacement }});
            return kind;
        }
        // A table: every section it or a table under it is, and every dotted
        // key under it outside them.
        for (try sectionsOf(a, r, n)) |run| {
            try splices.append(a, .{ .start = run.start, .end = blankEnd(text, run.body_end, run.end), .replacement = "" });
        }
        for (r.spans.nodes.items, 0..) |s, i| {
            if (s.entry == none or !r.isUnder(@intCast(i), n)) continue;
            const inside = for (splices.items) |splice| {
                if (s.entry >= splice.start and s.entry < splice.end) break true;
            } else false;
            if (!inside) try splices.append(a, lineCut(text, s.entry, s.end));
        }
        if (splices.items.len == 0) return error.PathNotFound;
        try self.commit(a, splices.items);
        return kind;
    }

    /// A key `token` (or an element at `at`) added to container `parent`,
    /// which `parent_path` reaches.
    fn add(self: *Edit, a: std.mem.Allocator, r: *const Read, parent_path: edit.Pointer, parent: u32, token: edit.Token, at: ?usize, value: anytype) Error!void {
        const text = self.bytes();
        const p = r.node(parent);
        if (p.kind == .array) {
            if (p.state == .of_tables) return self.addTable(a, r, parent_path, parent, at, value);
            const index = at orelse if (token.isEnd()) p.count() else return error.PathNotFound;
            return self.addElement(a, r, parent, index, try self.spellInline(a, value));
        }
        const name = token.unescape(try a.alloc(u8, token.written.len));
        const keys = try tableKeys(a, r, parent_path);
        if (inlineContainer(r, parent)) {
            const member = try std.mem.concat(a, u8, &.{ try spellKey(a, name), " = ", try self.spellInline(a, value) });
            return self.addMember(a, r, parent, member);
        }
        if (p.state == .dotted) {
            // Under the dotted prefix of a key already there.
            const sibling = lastEntry(r, parent) orelse return error.PathNotFound;
            const s = r.span(sibling);
            const prefix = try dottedPrefix(a, text[s.entry..s.end], depthBetween(r, sibling, parent));
            const line = try std.mem.concat(a, u8, &.{ edit.indentation(text, s.entry), prefix, try spellKey(a, name), " = ", try self.spellInline(a, value), "\n" });
            const after = edit.lineEnd(text, s.end);
            return self.commit(a, &.{.{ .start = after, .end = after, .replacement = try newlineBefore(a, text, after, line) }});
        }
        // A table with a section of its own, or none yet.
        const written = try self.spellUnder(a, keys, name, value);
        const sections = written.len != 0 and written[0] == '[';
        if (r.header(parent)) |h| {
            if (sections) {
                // After the last section under the table, its own among them.
                const end = sectionEnd(r, parent);
                return self.commit(a, &.{.{ .start = end, .end = end, .replacement = try separated(a, text, end, written) }});
            }
            const insert_at = if (h.body_end != 0) h.body_end else sectionStart(r, h.end);
            return self.commit(a, &.{.{ .start = insert_at, .end = insert_at, .replacement = try newlineBefore(a, text, insert_at, written) }});
        }
        // A table made only on the way to others: a section of its own at the
        // end of the nearest table with one (an element of an array of
        // tables, whose sections name it only in its own part), or of the text.
        const section = if (sections) written else try std.mem.concat(a, u8, &.{ "[", try spellPath(a, keys), "]\n", written });
        const end = sectionEnd(r, parent);
        return self.commit(a, &.{.{ .start = end, .end = end, .replacement = try separated(a, text, end, section) }});
    }
    /// A table added to an array of tables: its `[[...]]` section after the
    /// last element's and those under it, or before element `at`'s.
    fn addTable(self: *Edit, a: std.mem.Allocator, r: *const Read, parent_path: edit.Pointer, parent: u32, at: ?usize, value: anytype) Error!void {
        const text = self.bytes();
        const written = try self.spellElement(a, r, parent_path, value);
        var element = r.node(parent).first();
        var k: usize = 0;
        var last: u32 = none;
        while (element != none) : (element = r.node(element).next) {
            if (at != null and k == at.?) {
                const h = r.header(element) orelse return error.PathNotFound;
                const start = sectionStart(r, h.start);
                return self.commit(a, &.{.{ .start = start, .end = start, .replacement = try std.mem.concat(a, u8, &.{ written, "\n" }) }});
            }
            last = element;
            k += 1;
        }
        const end = if (last != none) sectionEnd(r, last) else text.len;
        return self.commit(a, &.{.{ .start = end, .end = end, .replacement = try separated(a, text, end, written) }});
    }
    /// Element `n` of an array of tables, which `path` reaches, written again
    /// where it is: its first section is the new value's, and any other it
    /// was made of is cut.
    fn setTable(self: *Edit, a: std.mem.Allocator, r: *const Read, path: edit.Pointer, n: u32, value: anytype) Error!void {
        const text = self.bytes();
        const split = path.split() orelse return error.PathNotFound;
        const written = try self.spellElement(a, r, split.parent, value);
        var splices: std.ArrayList(edit.Splice) = .empty;
        for (try sectionsOf(a, r, n), 0..) |run, i| {
            const end = if (i == 0) run.body_end else blankEnd(text, run.body_end, run.end);
            try splices.append(a, .{ .start = run.start, .end = end, .replacement = if (i == 0) written else "" });
        }
        return self.commit(a, splices.items);
    }
    fn addElement(self: *Edit, a: std.mem.Allocator, r: *const Read, parent: u32, at: usize, spelled: []const u8) Error!void {
        const text = self.bytes();
        const s = r.span(parent);
        var kids: std.ArrayList(u32) = .empty;
        var child = r.node(parent).first();
        while (child != none) : (child = r.node(child).next) try kids.append(a, child);
        if (kids.items.len == 0) return self.commit(a, &.{.{ .start = s.start + 1, .end = s.start + 1, .replacement = spelled }});
        const lines = std.mem.findScalar(u8, text[s.start..r.span(kids.items[0]).start], '\n') != null;
        const indent = edit.indentation(text, r.span(kids.items[0]).start);
        if (at < kids.items.len) {
            const before = r.span(kids.items[at]).start;
            const replacement = if (lines) try std.mem.concat(a, u8, &.{ spelled, ",\n", indent }) else try std.mem.concat(a, u8, &.{ spelled, ", " });
            return self.commit(a, &.{.{ .start = before, .end = before, .replacement = replacement }});
        }
        const last_end = r.span(kids.items[kids.items.len - 1]).end;
        const replacement = if (lines) try std.mem.concat(a, u8, &.{ ",\n", indent, spelled }) else try std.mem.concat(a, u8, &.{ ", ", spelled });
        return self.commit(a, &.{.{ .start = last_end, .end = last_end, .replacement = replacement }});
    }
    fn addMember(self: *Edit, a: std.mem.Allocator, r: *const Read, parent: u32, member: []const u8) Error!void {
        const s = r.span(parent);
        const last = lastChild(r, parent);
        if (last == none) {
            // `{}`, or `{ }`: the member between the braces.
            return self.commit(a, &.{.{ .start = s.start, .end = s.end, .replacement = try std.mem.concat(a, u8, &.{ "{ ", member, " }" }) }});
        }
        const end = r.span(last).end;
        return self.commit(a, &.{.{ .start = end, .end = end, .replacement = try std.mem.concat(a, u8, &.{ ", ", member }) }});
    }

    fn spellInline(self: *Edit, a: std.mem.Allocator, value: anytype) Error![]const u8 {
        var out: std.Io.Writer.Allocating = .init(a);
        try api.writeValue(&out.writer, value, .{ .limits = self.options.limits, .allocator = a });
        return out.written();
    }
    /// `name = value` as a line of the table `keys` names, or the sections
    /// `value` is under it.
    fn spellUnder(self: *Edit, a: std.mem.Allocator, keys: []const []const u8, name: []const u8, value: anytype) Error![]const u8 {
        var out: std.Io.Writer.Allocating = .init(a);
        const entry = [1]core.Pair([]const u8, @TypeOf(value)){.{ .key = name, .value = value }};
        try api.write(&out.writer, core.Pairs([]const u8, @TypeOf(value)){ .items = &entry }, .{ .limits = self.options.limits, .allocator = a, .path = keys });
        const written = out.written();
        // A section starts after the line break the writer puts between sections.
        return std.mem.trimStart(u8, written, "\n");
    }
    /// `value` as an element's `[[...]]` section, and those under it, of the
    /// array of tables `array` reaches.
    fn spellElement(self: *Edit, a: std.mem.Allocator, r: *const Read, array: edit.Pointer, value: anytype) Error![]const u8 {
        const split = array.split() orelse return error.PathNotFound;
        const keys = try tableKeys(a, r, split.parent);
        const name = split.last.unescape(try a.alloc(u8, split.last.written.len));
        const one = [1]@TypeOf(value){value};
        const written = try self.spellUnder(a, keys, name, @as([]const @TypeOf(value), &one));
        if (!std.mem.startsWith(u8, written, "[[")) return error.UnsupportedValue;
        return written;
    }
    /// The text the splices make, if it reads as TOML: that read is held for
    /// the next edit. What the edit read of the text before is gone, unless
    /// the caller holds it.
    fn commit(self: *Edit, a: std.mem.Allocator, splices: []const edit.Splice) Error!void {
        const next = try hold(self.gpa, try edit.applied(a, self.bytes(), splices), self.options);
        if (self.keep_held) self.keep_held = false else self.held.deinit();
        self.held = next;
    }
};

/// The node `path` reaches, or null.
fn find(a: std.mem.Allocator, r: *const Read, path: edit.Pointer) Error!?u32 {
    var n: u32 = 0;
    var rest = path;
    while (rest.next()) |token| n = (try step(a, r, n, token)) orelse return null;
    return n;
}
/// The member of container `n` that `token` names, or null.
fn step(a: std.mem.Allocator, r: *const Read, n: u32, token: edit.Token) Error!?u32 {
    const node = r.node(n);
    var child = node.first();
    if (node.kind == .table) {
        const name = token.unescape(try a.alloc(u8, token.written.len));
        while (child != none) : (child = r.node(child).next) if (std.mem.eql(u8, r.keyOf(child), name)) return child;
        return null;
    }
    if (node.kind != .array) return null;
    const index = token.index() orelse return null;
    var k: usize = 0;
    while (child != none) : ({
        child = r.node(child).next;
        k += 1;
    }) if (k == index) return child;
    return null;
}

/// Whether node `n` is written as one value: after a key's `=`, or in an array.
fn inlineValue(r: *const Read, n: u32) bool {
    if (r.span(n).entry != none) return true;
    const parent = r.parents[n];
    return parent != none and r.node(parent).kind == .array and r.node(parent).state == .value;
}
/// Whether container `n` is written between its brackets.
fn inlineContainer(r: *const Read, n: u32) bool {
    const node = r.node(n);
    if (node.kind == .array) return node.state == .value;
    const s = r.span(n);
    return node.state == .closed and s.start < r.text.len and r.text[s.start] == '{';
}
fn lastChild(r: *const Read, parent: u32) u32 {
    var last: u32 = none;
    var child = r.node(parent).first();
    while (child != none) : (child = r.node(child).next) last = child;
    return last;
}
/// The last node under `table` written as `key = value`.
fn lastEntry(r: *const Read, table: u32) ?u32 {
    var best: ?u32 = null;
    for (r.spans.nodes.items, 0..) |s, i| {
        if (s.entry != none and r.isUnder(@intCast(i), table) and i != table and !sectionBetween(r, @intCast(i), table)) {
            if (best == null or s.entry > r.span(best.?).entry) best = @intCast(i);
        }
    }
    return best;
}
/// Whether a table between node `n` and `ancestor` has a section of its
/// own, which `n` is written in.
fn sectionBetween(r: *const Read, n: u32, ancestor: u32) bool {
    var at = r.parents[n];
    while (at != ancestor) : (at = r.parents[at]) if (r.header(at) != null) return true;
    return false;
}
/// The inline table node `n` is written inside, if any.
fn inlineAround(r: *const Read, n: u32) ?u32 {
    var at = r.parents[n];
    while (at != none) : (at = r.parents[at]) if (r.node(at).kind == .table and inlineContainer(r, at)) return at;
    return null;
}
fn depthBetween(r: *const Read, n: u32, ancestor: u32) usize {
    var d: usize = 0;
    var at = n;
    while (at != ancestor) : (at = r.parents[at]) d += 1;
    return d;
}

/// A member of an inline table or array cut with its comma.
fn memberCut(r: *const Read, parent: u32, n: u32, start: u32, end: u32) edit.Splice {
    const text = r.text;
    var after = end;
    while (after < text.len and (text[after] == ' ' or text[after] == '\t')) after += 1;
    if (after < text.len and text[after] == ',') {
        var stop = after + 1;
        while (stop < text.len and (text[stop] == ' ' or text[stop] == '\t')) stop += 1;
        return .{ .start = start, .end = stop, .replacement = "" };
    }
    // The last: the comma before it goes, unless it is the only one.
    var previous: u32 = none;
    if (r.node(parent).kind == .array) {
        var child = r.node(parent).first();
        while (child != n) : (child = r.node(child).next) previous = child;
    } else {
        // The member written before it, dotted keys among them.
        for (r.spans.nodes.items, 0..) |s, i| {
            const at: u32 = @intCast(i);
            if (s.entry == none or s.end > start or (inlineAround(r, at) orelse none) != parent) continue;
            if (previous == none or s.end > r.span(previous).end) previous = at;
        }
    }
    if (previous == none) return .{ .start = start, .end = end, .replacement = "" };
    return .{ .start = r.span(previous).end, .end = end, .replacement = "" };
}
/// A `key = value` cut with its line, where nothing else stands on it but a
/// comment.
fn lineCut(text: []const u8, start: usize, end: usize) edit.Splice {
    const line = edit.lineStart(text, start);
    var stop = end;
    while (stop < text.len and (text[stop] == ' ' or text[stop] == '\t')) stop += 1;
    if (stop < text.len and text[stop] == '#') stop = std.mem.findScalarPos(u8, text, stop, '\n') orelse text.len;
    if (stop < text.len and text[stop] == '\r') stop += 1;
    const alone = edit.blankBetween(text, line, start) and (stop == text.len or text[stop] == '\n');
    if (!alone) return .{ .start = start, .end = end, .replacement = "" };
    return .{ .start = line, .end = if (stop < text.len) stop + 1 else stop, .replacement = "" };
}
/// Where the blank lines from `from`, a line's start, end: at a line that
/// holds something, or at `to`.
fn blankEnd(text: []const u8, from: usize, to: usize) usize {
    var at = from;
    while (at < to) {
        const line_end = edit.lineEnd(text, at);
        if (std.mem.trim(u8, text[at..line_end], " \t\r\n").len != 0) return at;
        at = line_end;
    }
    return to;
}
fn newlineBefore(a: std.mem.Allocator, text: []const u8, at: usize, line: []const u8) Error![]const u8 {
    if (at == 0 or text[at - 1] == '\n') return line;
    return std.mem.concat(a, u8, &.{ "\n", line });
}
/// A section placed at `at`: a blank line before it, as the writer spaces them.
fn separated(a: std.mem.Allocator, text: []const u8, at: usize, section: []const u8) Error![]const u8 {
    if (at == 0) return section;
    const before: []const u8 = if (text[at - 1] != '\n') "\n\n" else if (at >= 2 and text[at - 2] == '\n') "" else "\n";
    const after: []const u8 = if (at < text.len) "\n" else "";
    return std.mem.concat(a, u8, &.{ before, section, after });
}

/// The keys of the tables `path` reaches, unescaped, as a section header
/// names them: an index into an array of tables is not one, a header under
/// an element naming the element its part of the text is in.
fn tableKeys(a: std.mem.Allocator, r: *const Read, path: edit.Pointer) Error![]const []const u8 {
    var keys: std.ArrayList([]const u8) = .empty;
    var n: u32 = 0;
    var rest = path;
    while (rest.next()) |token| {
        if (r.node(n).kind == .table) try keys.append(a, token.unescape(try a.alloc(u8, token.written.len)));
        n = (try step(a, r, n, token)) orelse return error.PathNotFound;
    }
    return keys.items;
}
/// Sections one after another in the text: where the first one's header line
/// starts, the end of the last one's last line, and where the header after
/// them starts its line.
const Run = struct { start: usize, body_end: usize, end: usize };
/// The sections table `n` is made of, its own and those under it, in the
/// order they lie.
fn sectionsOf(a: std.mem.Allocator, r: *const Read, n: u32) Error![]const Run {
    var runs: std.ArrayList(Run) = .empty;
    for (r.spans.headers.items) |h| {
        if (h.node == 0 or !r.isUnder(h.node, n)) continue;
        if (runs.items.len != 0) {
            const last = &runs.items[runs.items.len - 1];
            if (last.end == h.start) {
                last.body_end = h.body_end;
                last.end = h.end;
                continue;
            }
        }
        try runs.append(a, .{ .start = h.start, .body_end = h.body_end, .end = h.end });
    }
    return runs.items;
}
/// Where the section whose header's line starts at `at` begins: at the
/// comment lines right above the header, if any, which are about it. The
/// text's end, where no header is, is itself.
fn sectionStart(r: *const Read, at: usize) usize {
    if (at == r.text.len) return at;
    const before = for (r.spans.headers.items) |h| {
        if (h.end == at) break h;
    } else return at;
    var start: ?usize = null;
    var line: usize = before.body_end;
    while (line < at) {
        const line_end = edit.lineEnd(r.text, line);
        const comment = std.mem.startsWith(u8, std.mem.trimStart(u8, r.text[line..line_end], " \t"), "#");
        if (!comment) start = null else if (start == null) start = line;
        line = line_end;
    }
    return start orelse at;
}
/// Where the part of the text the nearest table at or above `n` with a
/// section of its own ends: after its last section and those under it, and
/// above the comments of the section that follows.
fn sectionEnd(r: *const Read, n: u32) usize {
    var at = n;
    while (at != 0 and at != none) : (at = r.parents[at]) if (r.header(at)) |own| {
        var end = own.end;
        for (r.spans.headers.items) |h| if (r.isUnder(h.node, at)) {
            end = @max(end, h.end);
        };
        return sectionStart(r, end);
    };
    return r.text.len;
}
fn spellKey(a: std.mem.Allocator, name: []const u8) Error![]const u8 {
    if (strings.bare(name)) return name;
    var out: std.Io.Writer.Allocating = .init(a);
    _ = strings.quoted(&out.writer, name) catch return error.OutOfMemory;
    return out.written();
}
fn spellPath(a: std.mem.Allocator, keys: []const []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (keys, 0..) |k, i| {
        if (i > 0) try out.append(a, '.');
        try out.appendSlice(a, try spellKey(a, k));
    }
    return out.items;
}
/// The prefix of a dotted key `entry` (`a.b.c = 1`) without its last `drop`
/// parts, each ending in its dot, as written.
fn dottedPrefix(a: std.mem.Allocator, entry: []const u8, drop: usize) Error![]const u8 {
    var dots: std.ArrayList(usize) = .empty;
    var i: usize = 0;
    while (i < entry.len and entry[i] != '=') {
        switch (entry[i]) {
            '"' => {
                i += 1;
                while (i < entry.len and entry[i] != '"') : (i += 1) if (entry[i] == '\\') {
                    i += 1;
                };
                i += 1;
            },
            '\'' => i = (std.mem.findScalarPos(u8, entry, i + 1, '\'') orelse entry.len) + 1,
            '.' => {
                try dots.append(a, i);
                i += 1;
            },
            else => i += 1,
        }
    }
    if (drop > dots.items.len + 1 or drop == 0) return error.PathNotFound;
    if (drop == dots.items.len + 1) return "";
    const cut = dots.items[dots.items.len - drop];
    var end = cut + 1;
    while (end < entry.len and (entry[end] == ' ' or entry[end] == '\t')) end += 1;
    return entry[0..end];
}
