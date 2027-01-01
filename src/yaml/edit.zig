//! YAML edited in place: a value set, a key added, an entry inserted, a key
//! or an entry removed, each found by JSON Pointer through the reader every
//! YAML parse uses (recording where each node is written) and spelled by
//! YAML's own writer, so every byte the change does not replace stays as it
//! was: comments, blank lines, key order, quoting, anchors elsewhere.
//!
//! A value is replaced where it is written: in flow style inside a flow
//! collection or in place of one, else in block style, a collection written
//! after its key on lines of its own at two more than the key's column, or
//! on its entry's line after `- `. A key added to a block mapping goes on a
//! line after its last member's (after the empty lines too that a block
//! scalar there keeps, `|+`), at the column its members start at; an
//! entry added to a block sequence likewise, or before the entry it is
//! inserted at; in a flow collection which comma, comments and line breaks go
//! with a member is `edit.List`'s to say, for every format alike. Removing a
//! block collection's member takes its lines (a comment on the last of them
//! too), and of the lines then left right after a block scalar, those that
//! would be its text: empty ones go, and a comment is brought back to the
//! members' column. Removing a collection's only member leaves it empty
//! (`{}`, `[]`).
//! A node replaced takes its anchor and tag with it: an alias left naming no
//! anchor is refused. Each edit is read back before it is kept: a change
//! that would leave text the reader refuses is an error, and the text is as
//! it was. The stream holds one document, as `yaml.parse` reads one.
const std = @import("std");
const core = @import("../core.zig");
const edit = @import("../core/edit.zig");
const document = @import("document.zig");
const scanner = @import("scanner.zig");
const api = @import("api.zig");

pub const Error = edit.Error;
/// YAML's lines and comments.
const layout: edit.Syntax = .{ .comment = "#", .lone_returns = true };

pub const EditOptions = struct {
    limits: core.Limits = .{},
};

/// The stream read, with where each node is written.
const Read = struct {
    doc: document.Document,
    spans: document.Spans,
    /// Each node's collection; the stream's own is 0, which has none.
    parents: []u32,
    text: []const u8,

    fn node(self: *const Read, n: u32) document.Node {
        return self.doc.nodes.items[n];
    }
    fn span(self: *const Read, n: u32) document.NodeSpan {
        return self.spans.nodes.items[n];
    }
    /// The nodes of collection `n`: keys and values in turn in a mapping.
    fn children(self: *const Read, a: std.mem.Allocator, n: u32) Error![]u32 {
        var list: std.ArrayList(u32) = .empty;
        var i = n + 1;
        while (i < self.node(n).end) : (i = self.node(i).end) try list.append(a, i);
        return list.items;
    }
    /// The members of collection `n`: a mapping's key and value, or an entry.
    fn members(self: *const Read, a: std.mem.Allocator, n: u32) Error![]Member {
        const kids = try self.children(a, n);
        if (self.node(n).kind != .mapping) {
            const list = try a.alloc(Member, kids.len);
            for (kids, list) |k, *m| m.* = .{ .first = k, .last = k };
            return list;
        }
        const list = try a.alloc(Member, kids.len / 2);
        for (list, 0..) |*m, i| m.* = .{ .first = kids[2 * i], .last = kids[2 * i + 1] };
        return list;
    }
    /// Where a member starts: its `-` or `?`, or its key.
    fn entry(self: *const Read, m: Member) u32 {
        return self.span(m.first).entry;
    }
    /// Where a member's text ends: its last node's, or its key's where its
    /// value is written nowhere (`? key` with no `:`), whose empty node the
    /// reader places at the next token, past the member's own text.
    fn end(self: *const Read, m: Member) u32 {
        if (m.last != m.first and writtenNowhere(self, m.first, m.last)) return self.span(m.first).end;
        return self.span(m.last).end;
    }
    /// How the block scalar a member's text ends with does, if it does.
    fn tail(self: *const Read, m: Member) ?document.Tail {
        if (m.last != m.first and writtenNowhere(self, m.first, m.last)) return self.span(m.first).tail;
        return self.span(m.last).tail;
    }
};
/// A member of a collection: its first node (a key, or the entry) and its last.
const Member = struct { first: u32, last: u32 };

fn readStream(a: std.mem.Allocator, text: []const u8, options: EditOptions) Error!Read {
    var c: core.Context = .init(a, options.limits, .borrowed);
    // Everything the read holds is charged, the document's own nodes too.
    var charged = c.scratch(a);
    const memory = charged.allocator();
    try c.input(text.len);
    var failed: usize = 0;
    var spans: document.Spans = .{};
    const doc = document.readSpans(&c, memory, text, &failed, &spans) catch |err| return limited(&c, err);
    const parents = memory.alloc(u32, doc.nodes.items.len) catch |err| return limited(&c, err);
    @memset(parents, 0);
    for (doc.nodes.items, 0..) |n, i| {
        if (n.kind != .sequence and n.kind != .mapping) continue;
        var child: u32 = @intCast(i + 1);
        while (child < n.end) : (child = doc.nodes.items[child].end) parents[child] = @intCast(i);
    }
    return .{ .doc = doc, .spans = spans, .parents = parents, .text = text };
}
/// What reading on `c` failed with: the limit, where that is why memory ran out.
fn limited(c: *const core.Context, err: Error) Error {
    return if (err == error.OutOfMemory and c.allocation_limited) error.AllocationLimit else err;
}
/// `text` copied and read on an arena of its own: refused unless it is a
/// stream of at most one document, as `yaml.parse` reads one.
fn hold(gpa: std.mem.Allocator, text: []const u8, options: EditOptions) Error!edit.Held(Read) {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const r = try readStream(a, try a.dupe(u8, text), options);
    if (r.node(0).count() > 1) return error.SyntaxError;
    return .{ .arena = arena, .read = r };
}

/// A YAML document held as its text, edited in place.
pub const Edit = struct {
    gpa: std.mem.Allocator,
    /// The text as it is now, and where each node is written in it.
    held: edit.Held(Read),
    options: EditOptions,

    /// `text` checked as a YAML stream of at most one document and copied:
    /// the edit's own.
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

    /// The value at `pointer` made `value`: replaced where it is written, or
    /// a key added where there is none, or an entry appended where the last
    /// token is `-`.
    pub fn set(self: *Edit, pointer: []const u8, value: anytype) Error!void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const r = &self.held.read;
        const path = try edit.Pointer.parse(pointer);
        const text = self.bytes();
        if (r.node(0).count() == 0) {
            // No document: the value is one, after what comments there are.
            if (!path.done()) return error.PathNotFound;
            const spelled = try self.spell(a, value, false);
            return self.commit(a, &.{.{ .start = text.len, .end = text.len, .replacement = try newlineBefore(a, text, text.len, spelled) }});
        }
        if (try find(a, r, path)) |n| {
            const parent = r.parents[n];
            const in_flow = parent != 0 and r.span(parent).flow;
            const spelled = try self.spell(a, value, r.span(n).flow or in_flow);
            if (try emptyValue(a, r, n, spelled)) |splice| return self.commit(a, &.{splice});
            if (in_flow) {
                // An empty value right after its `:` is given a space.
                const s = r.span(n);
                const gap: []const u8 = if (s.start > 0 and text[s.start - 1] == ':') " " else "";
                return self.commit(a, &.{.{ .start = s.start, .end = s.end, .replacement = try std.mem.concat(a, u8, &.{ gap, trimLine(spelled) }) }});
            }
            return self.commit(a, &.{try placed(a, r, n, spelled)});
        }
        const split = path.split() orelse return error.PathNotFound;
        const parent = (try find(a, r, split.parent)) orelse return error.PathNotFound;
        return self.add(a, r, parent, split.last, null, value);
    }
    /// `value` put into the sequence before the entry `pointer` names, or at
    /// its end for `-`; into a mapping, as `set` adds a key.
    pub fn insert(self: *Edit, pointer: []const u8, value: anytype) Error!void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const r = &self.held.read;
        if (r.node(0).count() == 0) return error.PathNotFound;
        const split = (try edit.Pointer.parse(pointer)).split() orelse return error.PathNotFound;
        const parent = (try find(a, r, split.parent)) orelse return error.PathNotFound;
        if (r.node(parent).kind != .sequence) return self.set(pointer, value);
        const count = r.node(parent).count();
        const at = if (split.last.isEnd()) count else split.last.index() orelse return error.PathNotFound;
        if (at > count) return error.PathNotFound;
        return self.add(a, r, parent, split.last, at, value);
    }
    /// The key or entry at `pointer` taken out, with its lines.
    pub fn remove(self: *Edit, pointer: []const u8) Error!void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const r = &self.held.read;
        if (r.node(0).count() == 0) return error.PathNotFound;
        const n = (try find(a, r, try edit.Pointer.parse(pointer))) orelse return error.PathNotFound;
        const parent = r.parents[n];
        if (parent == 0) return error.PathNotFound;
        const members = try r.members(a, parent);
        const i = for (members, 0..) |m, k| {
            if (m.last == n) break k;
        } else return error.PathNotFound;
        if (r.span(parent).flow) {
            // A pair in a flow sequence (`[a: b]`) is a mapping left empty.
            if (members.len == 1 and r.node(parent).kind == .mapping and !braced(r, parent)) {
                const s = r.span(parent);
                return self.commit(a, &.{.{ .start = s.start, .end = s.end, .replacement = "{}" }});
            }
            const gone = try a.alloc(bool, members.len);
            @memset(gone, false);
            gone[i] = true;
            return self.commit(a, try (try flowList(a, r, parent, members)).removed(a, gone));
        }
        if (members.len == 1) {
            // A block collection's only member: the collection made empty.
            const empty = if (r.node(parent).kind == .mapping) "{}\n" else "[]\n";
            return self.commit(a, &.{try placed(a, r, parent, empty)});
        }
        var splices: std.ArrayList(edit.Splice) = .empty;
        try blockCut(a, r, members, i, &splices);
        return self.commit(a, splices.items);
    }

    /// A key `token` (or an entry at `at`) added to collection `parent`.
    fn add(self: *Edit, a: std.mem.Allocator, r: *const Read, parent: u32, token: edit.Token, at: ?usize, value: anytype) Error!void {
        const p = r.node(parent);
        const members = try r.members(a, parent);
        const flow = r.span(parent).flow;
        const spelled = switch (p.kind) {
            .sequence => if (flow) trimLine(try self.spell(a, value, true)) else try self.spell(a, struct { @TypeOf(value) }{value}, false), // A tuple: a slice of bytes is text.
            .mapping => try self.spellPair(a, token.unescape(try a.alloc(u8, token.written.len)), value, flow),
            else => return error.PathNotFound,
        };
        const index = if (p.kind == .mapping) members.len else at orelse if (token.isEnd()) members.len else return error.PathNotFound;
        const text = self.bytes();
        if (flow) {
            if (p.kind == .mapping and !braced(r, parent)) {
                // A pair in a flow sequence: braces make it a mapping of two.
                const s = r.span(parent);
                return self.commit(a, &.{.{ .start = s.start, .end = s.end, .replacement = try std.mem.concat(a, u8, &.{ "{", text[s.start..s.end], markGap(text, s.end), ", ", spelled, "}" }) }});
            }
            const list = try flowList(a, r, parent, members);
            return self.commit(a, try list.added(a, try list.slot(a, index), spelled));
        }
        // A block collection has a member: an empty one is in flow style.
        const indent = try spaces(a, column(text, r.entry(members[0])));
        const lines = try edit.indented(a, spelled, indent);
        if (index < members.len) {
            const before = r.entry(members[index]);
            return self.commit(a, &.{.{ .start = before, .end = before, .replacement = try std.mem.concat(a, u8, &.{ lines, indent }) }});
        }
        const last = members[members.len - 1];
        const after = if (r.tail(last)) |tail| tail.end else layout.lineEnd(text, r.end(last));
        return self.commit(a, &.{.{ .start = after, .end = after, .replacement = try newlineBefore(a, text, after, try std.mem.concat(a, u8, &.{ indent, lines })) }});
    }

    /// `value` as a document, in flow style where `flow` says, each string on
    /// one line: how a block's last line breaks count depends on what follows.
    fn spell(self: *Edit, a: std.mem.Allocator, value: anytype, flow: bool) Error![]const u8 {
        var out: std.Io.Writer.Allocating = .init(a);
        try api.write(&out.writer, value, .{ .limits = self.options.limits, .gpa = a, .flow = flow, .block_text = false });
        return out.written();
    }
    /// `name: value` as a block mapping's member, or a flow mapping's.
    fn spellPair(self: *Edit, a: std.mem.Allocator, name: []const u8, value: anytype, flow: bool) Error![]const u8 {
        const entry = [1]core.Pair([]const u8, @TypeOf(value)){.{ .key = name, .value = value }};
        const written = try self.spell(a, core.Pairs([]const u8, @TypeOf(value)){ .items = &entry }, flow);
        if (!flow) return written;
        // `{name: value}`: what is between the braces.
        const line = trimLine(written);
        return line[1 .. line.len - 1];
    }
    /// The text the splices make, if it reads as YAML: that read is held for
    /// the next edit. What the edit read of the text before is gone.
    fn commit(self: *Edit, a: std.mem.Allocator, splices: []const edit.Splice) Error!void {
        const next = try hold(self.gpa, try edit.applied(a, self.bytes(), splices), self.options);
        self.held.deinit();
        self.held = next;
    }
};

/// The node `path` reaches in the document, or null. An alias is a value
/// that may be replaced or removed, never gone through. A key under a tag the
/// core schema has not is no text's, as `Value.pointer` has it.
fn find(a: std.mem.Allocator, r: *const Read, path: edit.Pointer) Error!?u32 {
    var n: u32 = 1;
    var rest = path;
    while (rest.next()) |token| {
        const node = r.node(n);
        const kids = try r.children(a, n);
        switch (node.kind) {
            .mapping => {
                const name = token.unescape(try a.alloc(u8, token.written.len));
                var i: usize = 0;
                n = while (i < kids.len) : (i += 2) {
                    const key = r.node(r.doc.resolved(kids[i]));
                    if (key.kind == .scalar and key.tag != .application and std.mem.eql(u8, r.doc.bytes(key).bytes, name)) break kids[i + 1];
                } else return null;
            },
            .sequence => {
                const index = token.index() orelse return null;
                if (index >= kids.len) return null;
                n = kids[index];
            },
            .scalar, .alias => return null,
        }
    }
    return n;
}

/// Node `n` of a block collection, or the document's, replaced by `spelled`
/// (a document, its line break last): on its line where it is one line and
/// no block collection, else a block at its column, or two past its key's.
fn placed(a: std.mem.Allocator, r: *const Read, n: u32, spelled: []const u8) Error!edit.Splice {
    const text = r.text;
    const s = r.span(n);
    const body = trimLine(spelled);
    const one_line = std.mem.findScalar(u8, body, '\n') == null and !try isBlock(a, body);
    const parent = r.parents[n];
    if (parent == 0) {
        // Nothing written after `---` and its comments, or before `...`: the
        // value goes on a line of its own.
        if (s.start == s.end) return .{ .start = s.start, .end = s.end, .replacement = try newlineBefore(a, text, s.start, spelled) };
        if (one_line or edit.blankBetween(text, layout.lineStart(text, s.start), s.start)) {
            // In place at its column, which every line of a block starts at.
            return .{ .start = s.start, .end = s.end, .replacement = try edit.indented(a, body, try spaces(a, column(text, s.start))) };
        }
        // After `---` on its line: a block starts on the next.
        return .{ .start = s.start, .end = s.end, .replacement = try std.mem.concat(a, u8, &.{ "\n", body }) };
    }
    // An empty node right after its `-` or `:` is given a space.
    const gap: []const u8 = if (s.start > 0 and text[s.start - 1] != ' ' and layout.lineStart(text, s.start) != s.start) " " else "";
    if (r.node(parent).kind == .mapping) {
        const k = keyBefore(r, parent, n);
        if (colonAfter(text, r.span(k).end)) |colon| {
            const same_line = std.mem.findAny(u8, text[colon..s.start], "\r\n") == null;
            const key_column = column(text, r.span(k).entry);
            // On a line after its key's, deeper: replaced there where
            // comments stand before it, to keep them.
            const deeper = !same_line and column(text, s.start) > key_column;
            const commented = std.mem.findScalar(u8, text[colon..s.start], '#') != null;
            if (one_line) {
                if (same_line or (deeper and commented)) return .{ .start = s.start, .end = s.end, .replacement = try std.mem.concat(a, u8, &.{ gap, body }) };
                return .{ .start = colon + 1, .end = s.end, .replacement = try std.mem.concat(a, u8, &.{ " ", body }) };
            }
            if (deeper) {
                return .{ .start = s.start, .end = s.end, .replacement = try edit.indented(a, body, try spaces(a, column(text, s.start))) };
            }
            const indent = try spaces(a, key_column + 2);
            return .{ .start = colon + 1, .end = s.end, .replacement = try std.mem.concat(a, u8, &.{ "\n", indent, try edit.indented(a, body, indent) }) };
        }
    }
    // An entry, or the value of an explicit key: in place at its column.
    if (one_line) return .{ .start = s.start, .end = s.end, .replacement = try std.mem.concat(a, u8, &.{ gap, body }) };
    const indent = try spaces(a, column(text, s.start) + gap.len);
    return .{ .start = s.start, .end = s.end, .replacement = try std.mem.concat(a, u8, &.{ gap, try edit.indented(a, body, indent) }) };
}
/// Whether `body` is a block collection, which may not start on its key's
/// line or on `---`'s, one line though it may be (`c: 1`, `- 1`).
fn isBlock(a: std.mem.Allocator, body: []const u8) Error!bool {
    var decoded: std.ArrayList(u8) = .empty;
    var tokens: scanner.Scanner = .init(body, a, &decoded);
    _ = try tokens.peek(); // the stream's start
    tokens.skip();
    return switch ((try tokens.peek()).kind) {
        .block_mapping_start, .block_sequence_start => true,
        else => false,
    };
}
/// A mapping's value left empty with no `:` written for it (`{a, b: 1}`,
/// `? a` alone), made `spelled`: `: value` after its key, on the key's line
/// in a flow mapping, on a line of its own after an explicit key.
fn emptyValue(a: std.mem.Allocator, r: *const Read, n: u32, spelled: []const u8) Error!?edit.Splice {
    const text = r.text;
    const parent = r.parents[n];
    if (parent == 0 or r.node(parent).kind != .mapping) return null;
    const k = keyBefore(r, parent, n);
    if (!writtenNowhere(r, k, n)) return null;
    const key_end = r.span(k).end;
    const body = trimLine(spelled);
    if (r.span(parent).flow) return .{ .start = key_end, .end = key_end, .replacement = try std.mem.concat(a, u8, &.{ colonGap(r, k), ": ", body }) };
    const key_column = column(text, r.span(k).entry);
    const after = if (r.span(k).tail) |tail| tail.end else layout.lineEnd(text, key_end);
    const line = try std.mem.concat(a, u8, &.{ try spaces(a, key_column), ": ", try edit.indented(a, body, try spaces(a, key_column + 2)), "\n" });
    return .{ .start = after, .end = after, .replacement = try newlineBefore(a, text, after, line) };
}
/// Whether value `n` of key `k` is written nowhere: empty, plain, untagged,
/// with no `:` after its key or before it (`? key` alone). The reader places
/// such a node at the next token.
fn writtenNowhere(r: *const Read, k: u32, n: u32) bool {
    const node = r.node(n);
    const s = r.span(n);
    if (node.kind != .scalar or node.style != .plain or node.data.len != 0 or node.tag != .none or s.start != s.end) return false;
    return colonAfter(r.text, r.span(k).end) == null and !(s.start > 0 and r.text[s.start - 1] == ':');
}
/// Whether flow mapping `n` is written in braces: not a pair in a flow sequence.
fn braced(r: *const Read, n: u32) bool {
    return r.span(n).bracket != null;
}
/// The key value `n` of `mapping` is after.
fn keyBefore(r: *const Read, mapping: u32, n: u32) u32 {
    var key = mapping + 1;
    while (r.node(key).end != n) key = r.node(r.node(key).end).end;
    return key;
}
/// The `:` after an implicit key ending at `at`, on its line.
fn colonAfter(text: []const u8, at: usize) ?usize {
    const i = edit.pastBlanks(text, at);
    return if (i < text.len and text[i] == ':') i else null;
}

/// The members of flow collection `n`, which is written in brackets, between them.
fn flowList(a: std.mem.Allocator, r: *const Read, n: u32, members: []const Member) error{OutOfMemory}!edit.List {
    const items = try a.alloc(edit.Item, members.len);
    for (items, members) |*item, m| item.* = .{ .start = r.entry(m), .end = r.end(m) };
    const s = r.span(n);
    return .{
        .syntax = layout,
        .text = r.text,
        .open = s.bracket.? + 1, // a flow collection that is no pair has one: `braced`, or a sequence
        .close = s.end - 1, // it ends past the closing one
        .items = items,
        .before_comma = if (items.len == 0) "" else markGap(r.text, items[items.len - 1].end),
    };
}
/// What goes between text ending at `at` and a comma or a colon: a space after
/// a `?`, which marks a key only where white space follows it (`{a: 1, ?}`).
fn markGap(text: []const u8, at: usize) []const u8 {
    return if (at > 0 and text[at - 1] == '?') " " else "";
}
/// What goes between key `k` and the colon written after it: a space also where
/// its text ends with a tag's, an anchor's or an alias's name, which a colon is
/// part of (`{? !}`, `{&x}`, `{*x}`).
fn colonGap(r: *const Read, k: u32) []const u8 {
    const key = r.node(k);
    const s = r.span(k);
    const is_name = key.kind == .alias or (key.kind == .scalar and key.style == .plain and key.data.len == 0 and s.start != s.end);
    return if (is_name) " " else markGap(r.text, s.end);
}
/// Member `i` of a block collection cut with its lines, where nothing else
/// stands on the first before it; else up to the next member.
fn blockCut(a: std.mem.Allocator, r: *const Read, members: []const Member, i: usize, splices: *std.ArrayList(edit.Splice)) Error!void {
    const text = r.text;
    const start = r.entry(members[i]);
    const end = r.end(members[i]);
    const line = layout.lineStart(text, start);
    if (edit.blankBetween(text, line, start)) {
        if (linesEnd(r, members[i])) |past| {
            try splices.append(a, .{ .start = line, .end = past, .replacement = "" });
            if (i == 0) return;
            const tail = r.tail(members[i - 1]) orelse return;
            // The lines left are right after it where nothing else is between.
            if (std.mem.findNone(u8, text[tail.end..line], " \t\r\n") != null) return;
            return detach(a, text, past, tail, try spaces(a, column(text, r.entry(members[0]))), splices);
        }
    }
    // After `- ` on its line (`- a: 1`): the next member takes its place.
    if (i + 1 < members.len) return splices.append(a, .{ .start = start, .end = r.entry(members[i + 1]), .replacement = "" });
    return splices.append(a, .{ .start = r.end(members[i - 1]), .end = end, .replacement = "" });
}
/// Past the lines of a member that starts on a line of its own, a comment on
/// the last too; null where something else follows it there.
fn linesEnd(r: *const Read, m: Member) ?usize {
    if (r.tail(m)) |tail| return tail.end;
    return layout.restOfLine(r.text, r.end(m));
}
/// The lines from `from` kept from being text of the block scalar that
/// `tail` ends, which nothing now parts them from: an empty line that would
/// be part of its value is cut, and a comment as deep as its text starts at
/// `indent`, which ends the scalar.
fn detach(a: std.mem.Allocator, text: []const u8, from: usize, tail: document.Tail, indent: []const u8, splices: *std.ArrayList(edit.Splice)) Error!void {
    var at = from;
    while (at < text.len) {
        var deep = at;
        while (deep < text.len and text[deep] == ' ') deep += 1;
        const stop = edit.pastBlanks(text, deep);
        const past = if (stop == text.len) stop else layout.pastBreak(text, stop) orelse {
            if (text[stop] == '#' and deep - at >= tail.indent) try splices.append(a, .{ .start = at, .end = deep, .replacement = indent });
            return;
        };
        // White space past its indentation is text, on a line of it alone too.
        if (tail.keep or (deep - at >= tail.indent and stop - at > tail.indent)) try splices.append(a, .{ .start = at, .end = past, .replacement = "" });
        at = past;
    }
}

/// A document's one line, or its block, without the line break that ends it.
fn trimLine(spelled: []const u8) []const u8 {
    return std.mem.trimEnd(u8, spelled, "\n");
}
fn column(text: []const u8, at: usize) usize {
    return at - layout.lineStart(text, at);
}
fn spaces(a: std.mem.Allocator, n: usize) Error![]const u8 {
    const s = try a.alloc(u8, n);
    @memset(s, ' ');
    return s;
}
fn newlineBefore(a: std.mem.Allocator, text: []const u8, at: usize, line: []const u8) Error![]const u8 {
    if (layout.lineStart(text, at) == at) return line;
    return std.mem.concat(a, u8, &.{ "\n", line });
}
