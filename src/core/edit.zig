//! What every format's editor shares: a document held as its text, changed
//! by splices that the format's own reader locates and its own writer
//! spells, and the paths that address a value, as JSON Pointer (RFC 6901)
//! spells them for every data model JSON's covers. A format says how its text
//! falls into lines and comments (`Syntax`), and which commas, comments, line
//! breaks and indentation go with an entry between brackets is decided once,
//! here (`List`). An editor finds the bytes a change replaces, and the text
//! keeps every other byte as it was.
const std = @import("std");
const aegis = @import("aegis");
const ctx = @import("context.zig");

/// What an edit can fail with, beside its format's reading and writing.
pub const PathError = error{
    /// The pointer is not one: not empty and not starting with `/`, or a `~`
    /// not followed by `0` or `1`.
    InvalidPointer,
    /// No value is where the pointer points, or its parent is not there to
    /// take one, or a token names no member or no element of what it is in.
    PathNotFound,
};
pub const Error = PathError || ctx.DecodeError || ctx.EncodeError || std.Io.Writer.Error;

/// A JSON Pointer's reference tokens, unescaped as they are read.
pub const Pointer = struct {
    rest: []const u8,

    /// `text`, checked: empty (the whole document) or tokens each after a `/`.
    pub fn parse(text: []const u8) PathError!Pointer {
        if (text.len != 0 and text[0] != '/') return error.InvalidPointer;
        var i: usize = 0;
        while (std.mem.findScalarPos(u8, text, i, '~')) |k| {
            if (k + 1 >= text.len or (text[k + 1] != '0' and text[k + 1] != '1')) return error.InvalidPointer;
            i = k + 2;
        }
        return .{ .rest = text };
    }
    /// Whether no token is left.
    pub fn done(self: Pointer) bool {
        return self.rest.len == 0;
    }
    /// The next token as written (escapes in it), and the pointer after it.
    pub fn next(self: *Pointer) ?Token {
        if (self.rest.len == 0) return null;
        const end = std.mem.findScalarPos(u8, self.rest, 1, '/') orelse self.rest.len;
        const token = self.rest[1..end];
        self.rest = self.rest[end..];
        return .{ .written = token };
    }
    /// The pointer without its last token, and that token.
    pub fn split(self: Pointer) ?struct { parent: Pointer, last: Token } {
        if (self.rest.len == 0) return null;
        const slash = std.mem.findScalarLast(u8, self.rest, '/').?;
        return .{ .parent = .{ .rest = self.rest[0..slash] }, .last = .{ .written = self.rest[slash + 1 ..] } };
    }
};
/// One reference token, as written in the pointer.
pub const Token = struct {
    written: []const u8,

    /// Whether the token, unescaped, is `name`.
    pub fn is(self: Token, name: []const u8) bool {
        if (std.mem.findScalar(u8, self.written, '~') == null) return std.mem.eql(u8, self.written, name);
        var rest = self;
        for (name) |b| if (rest.byte() != b) return false;
        return rest.byte() == null;
    }
    /// The token's first byte, unescaped, taken off it, or null once there is
    /// none left.
    pub fn byte(self: *Token) ?u8 {
        if (self.written.len == 0) return null;
        const first = self.written[0];
        // `Pointer.parse` checked that a `0` or a `1` is after each `~`
        const escaped = first == '~' and self.written.len > 1;
        const taken = if (!escaped) first else if (self.written[1] == '0') @as(u8, '~') else '/';
        self.written = self.written[@as(usize, 1) + @intFromBool(escaped) ..];
        return taken;
    }
    /// The token unescaped into `buffer`, which is as long as it is written.
    pub fn unescape(self: Token, buffer: []u8) []const u8 {
        var rest = self;
        var n: usize = 0;
        while (rest.byte()) |b| : (n += 1) buffer[n] = b;
        return buffer[0..n];
    }
    /// The token as an array index: decimal digits with no zero before
    /// others, or null (`-`, the end of an array, among the rest).
    pub fn index(self: Token) ?usize {
        const t = self.written;
        if (t.len == 0 or (t[0] == '0' and t.len > 1)) return null;
        for (t) |b| if (!std.ascii.isDigit(b)) return null;
        return std.fmt.parseInt(usize, t, 10) catch null;
    }
    /// Whether the token is `-`, the place past an array's last element.
    pub fn isEnd(self: Token) bool {
        return std.mem.eql(u8, self.written, "-");
    }
};

/// The value `pointer` leads to from `root`, a format's value of any shape, or
/// null where it has none there: each token goes one step down, from a value to
/// the one in it that the token names, which `step` answers.
pub fn valueAt(comptime V: type, root: V, pointer: []const u8, comptime step: fn (V, Token) ?V) error{InvalidPointer}!?V {
    var rest = Pointer.parse(pointer) catch return error.InvalidPointer;
    var value = root;
    while (rest.next()) |token| value = step(value, token) orelse return null;
    return value;
}
/// The element of `items` at the position a token spells, or null where it
/// spells none or one past them.
pub fn elementAt(comptime V: type, items: []const V, token: Token) ?V {
    const index = token.index() orelse return null;
    return if (index < items.len) items[index] else null;
}

/// A change to the text: the bytes from `start` to `end` replaced by
/// `replacement`.
pub const Splice = struct {
    start: usize,
    end: usize,
    replacement: []const u8,
};

/// The text `splices` make of `text`, on `a`: each names bytes of `text`,
/// none overlapping another, and is made in one pass in the order they lie.
pub fn applied(a: std.mem.Allocator, text: []const u8, splices: []const Splice) error{OutOfMemory}![]u8 {
    const sorted = try a.dupe(Splice, splices);
    defer a.free(sorted);
    std.mem.sort(Splice, sorted, {}, struct {
        fn lessThan(_: void, x: Splice, y: Splice) bool {
            return x.start < y.start;
        }
    }.lessThan);
    // The contract is checked before anything is counted: each splice lies in
    // the text, after the one before it.
    var length = text.len;
    var last: usize = 0;
    for (sorted) |s| {
        aegis.assert.invariant(last <= s.start and s.start <= s.end and s.end <= text.len, "each splice lies in the text, none overlapping another");
        length = length - (s.end - s.start) + s.replacement.len; // the splice, checked on the line before, lies in the text
        last = s.end;
    }
    const out = try a.alloc(u8, length);
    var from: usize = 0;
    var to: usize = 0;
    // `out` is as long as the checked splices make the text, and `to` counts
    // what has been written of it.
    for (sorted) |s| {
        @memcpy(out[to..][0 .. s.start - from], text[from..s.start]); // from <= s.start <= text.len, checked above; out holds what the splices make
        to += s.start - from; // from <= s.start, checked above
        @memcpy(out[to..][0..s.replacement.len], s.replacement); // out holds each replacement, counted in its length above
        to += s.replacement.len;
        from = s.end;
    }
    @memcpy(out[to..], text[from..]); // from is the last splice's end, at most text.len, checked above
    return out;
}

/// A document's text and what reading it found (`Read`, which holds the
/// text), on an arena of their own: the read that checked an edit, kept to
/// find the next edit's place.
pub fn Held(comptime Read: type) type {
    return struct {
        arena: std.heap.ArenaAllocator,
        read: Read,
        pub fn deinit(self: *@This()) void {
            self.arena.deinit();
        }
    };
}

/// A document's text, which every edit changes and nothing else holds.
pub const Text = struct {
    bytes: std.ArrayList(u8) = .empty,

    pub fn init(gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}!Text {
        var bytes: std.ArrayList(u8) = .empty;
        try bytes.appendSlice(gpa, text);
        return .{ .bytes = bytes };
    }
    pub fn deinit(self: *Text, gpa: std.mem.Allocator) void {
        self.bytes.deinit(gpa);
    }
    /// The text made `next`, which an edit checked and which is no part of
    /// the text. Where there is no memory for it, the text is as it was.
    pub fn replace(self: *Text, gpa: std.mem.Allocator, next: []const u8) error{OutOfMemory}!void {
        try self.bytes.ensureTotalCapacity(gpa, next.len);
        self.bytes.clearRetainingCapacity();
        self.bytes.appendSliceAssumeCapacity(next);
    }
};

/// How a format's text falls into lines, white space and comments. Every
/// position given is one in the text, as the format's reader found it, or the
/// text's end.
pub const Syntax = struct {
    /// What starts a comment that its line ends.
    comment: []const u8,
    /// Whether `/* */` is a comment too.
    block_comments: bool = false,
    /// Whether a carriage return ends a line with no line feed after it.
    lone_returns: bool = false,

    /// Past the line break at `at`, or null where none is there.
    pub fn pastBreak(syntax: Syntax, text: []const u8, at: usize) ?usize {
        if (at >= text.len) return null;
        if (text[at] == '\n') return at + 1;
        if (text[at] != '\r') return null;
        if (at + 1 < text.len and text[at + 1] == '\n') return at + 2;
        return if (syntax.lone_returns) at + 1 else null;
    }
    /// Whether `text` holds a line break.
    pub fn broken(syntax: Syntax, text: []const u8) bool {
        return std.mem.findScalar(u8, text, '\n') != null or (syntax.lone_returns and std.mem.findScalar(u8, text, '\r') != null);
    }
    /// Where the line holding `at` starts. A byte-order mark before `at` is no
    /// part of its line: it takes no column.
    pub fn lineStart(syntax: Syntax, text: []const u8, at: usize) usize {
        var start = if (std.mem.findScalarLast(u8, text[0..at], '\n')) |k| k + 1 else 0;
        if (syntax.lone_returns) {
            // The carriage return of a CRLF ends no line on its own.
            const split = at > start and text[at - 1] == '\r' and at < text.len and text[at] == '\n';
            const end = if (split) at - 1 else at;
            if (std.mem.findScalarLast(u8, text[start..end], '\r')) |k| start += k + 1; // `end` is at most `at` and not before `start`, checked above
        }
        const mark = "\u{FEFF}";
        if (at - start >= mark.len and std.mem.startsWith(u8, text[start..], mark)) start += mark.len;
        return start;
    }
    /// Where the line break that ends the line holding `at` is, or the text's end.
    fn breakAfter(syntax: Syntax, text: []const u8, at: usize) usize {
        var i = at;
        while (std.mem.findAnyPos(u8, text, i, "\r\n")) |k| : (i = k + 1) if (syntax.pastBreak(text, k) != null) return k;
        return text.len;
    }
    /// Past the line break that ends the line holding `at`, or the text's end.
    pub fn lineEnd(syntax: Syntax, text: []const u8, at: usize) usize {
        return syntax.pastBreak(text, syntax.breakAfter(text, at)) orelse text.len;
    }
    /// The first line break from `at` on, a line feed where there is none.
    pub fn lineBreak(syntax: Syntax, text: []const u8, at: usize) []const u8 {
        const end = syntax.breakAfter(text, at);
        return if (syntax.pastBreak(text, end)) |past| text[end..past] else "\n";
    }
    /// `lines`, each ended by a line feed, as they go at `at` in `text`: after
    /// a line break where `at` starts no line, each ended as `text`'s first is.
    pub fn linesAt(syntax: Syntax, a: std.mem.Allocator, text: []const u8, at: usize, lines: []const u8) error{OutOfMemory}![]const u8 {
        const written = if (lines.len == 0 or syntax.lineStart(text, at) == at) lines else try std.mem.concat(a, u8, &.{ "\n", lines });
        return syntax.brokenAs(a, text, written);
    }
    /// `lines` with each line feed the line break `text`'s first line has.
    pub fn brokenAs(syntax: Syntax, a: std.mem.Allocator, text: []const u8, lines: []const u8) error{OutOfMemory}![]const u8 {
        const line_break = syntax.lineBreak(text, 0);
        return if (line_break.len == 1 and line_break[0] == '\n') lines else std.mem.replaceOwned(u8, a, lines, "\n", line_break);
    }
    /// The spaces and tabs that start the line holding `at`.
    pub fn indentation(syntax: Syntax, text: []const u8, at: usize) []const u8 {
        const start = syntax.lineStart(text, at);
        return text[start..pastBlanks(text, start)];
    }
    /// Past the comment that starts at `at`, the line break after it not
    /// taken; null where none starts, or one is not closed.
    fn pastComment(syntax: Syntax, text: []const u8, at: usize) ?usize {
        if (std.mem.startsWith(u8, text[at..], syntax.comment)) return syntax.breakAfter(text, at);
        if (!syntax.block_comments or !std.mem.startsWith(u8, text[at..], "/*")) return null;
        return if (std.mem.findPos(u8, text, at + 2, "*/")) |k| k + 2 else null;
    }
    /// Past the white space, line breaks and comments from `at`.
    pub fn pastGap(syntax: Syntax, text: []const u8, at: usize) usize {
        var i = at;
        while (i < text.len) switch (text[i]) {
            ' ', '\t', '\r', '\n' => i += 1,
            else => i = syntax.pastComment(text, i) orelse return i,
        };
        return i;
    }
    /// Past the comments that start after `at` on its line; `at` where none does.
    pub fn pastNotes(syntax: Syntax, text: []const u8, at: usize) usize {
        var past = at;
        while (true) past = syntax.pastComment(text, pastBlanks(text, past)) orelse return past;
    }
    /// Past the line break after `at`, where nothing but white space and
    /// comments stand before it; null where something else does.
    pub fn restOfLine(syntax: Syntax, text: []const u8, at: usize) ?usize {
        const end = pastBlanks(text, syntax.pastNotes(text, at));
        return if (end == text.len) end else syntax.pastBreak(text, end);
    }
};

/// What a line of a document of `key = value` lines says, INI's and .env's: a
/// key, with its value's text or none, or a section's name.
pub const Entry = struct { kind: enum { section, key }, name: []const u8, value: ?[]const u8 };
/// A change to such a document: its splice, and the entries it puts where
/// those from `from` to `to` are.
pub const Change = struct { splice: Splice, from: usize, to: usize, entries: []const Entry };
/// Whether `after` is `before` with `changes` made, in the order they lie, and
/// nothing else: such a line may mean something else for what stands before
/// it, a value going on in it among them.
pub fn onlyChanged(before: []const Entry, changes: []const Change, after: []const Entry) bool {
    var kept: usize = 0;
    var at: usize = 0;
    for (changes) |change| {
        at = pastSame(before[kept..change.from], after, at) orelse return false; // changes name entries of `before`, in order
        at = pastSame(change.entries, after, at) orelse return false;
        kept = change.to;
    }
    at = pastSame(before[kept..], after, at) orelse return false; // the last change's end, at most `before.len`
    return at == after.len;
}
/// Past `entries` in `all` from `at`, or null where others stand there.
fn pastSame(entries: []const Entry, all: []const Entry, at: usize) ?usize {
    if (all.len - at < entries.len) return null;
    for (entries, all[at..][0..entries.len]) |x, y| {
        if (x.kind != y.kind or !std.mem.eql(u8, x.name, y.name)) return null;
        if ((x.value == null) != (y.value == null)) return null;
        if (x.value) |value| if (!std.mem.eql(u8, value, y.value.?)) return null; // both have one, checked above
    }
    return at + entries.len;
}

/// An entry of a list, from its first byte to past its last.
pub const Item = struct { start: usize, end: usize };

/// Entries between brackets with a comma after each but the last, where one
/// may be: JSONC's objects and arrays, TOML's arrays and inline tables, YAML's
/// flow collections. What of the text around an entry is the entry's is
/// decided here for all of them:
///
/// - its lines, where nothing but its comma and comments stand on them beside
///   it: a removal takes them whole;
/// - the comma after it, on whatever line, or the one before it, where that
///   starts the entry's line (`, entry`) or no entry is left after it;
/// - the comments after it on its last line, where its lines are its own.
///
/// Every other comment stays where it stands: one above an entry, one between
/// it and a comma on a later line, one on a line it shares. A new entry goes
/// right before the one it is put before, below any comment above that; put
/// at the end it goes after the last one's comments and before those on the
/// lines below, on a line of its own where the first entry starts one or a
/// comment ends the last one's line.
pub const List = struct {
    syntax: Syntax,
    text: []const u8,
    /// Where the text between the brackets starts: past the opening one.
    open: usize,
    /// Where the closing bracket is.
    close: usize,
    items: []const Item,
    /// What stands between the brackets and an only entry on their line.
    pad: []const u8 = "",
    /// What parts the last entry's text from a comma put after it.
    before_comma: []const u8 = "",

    /// Where an entry is put: before the one at `index`, or at the end.
    pub const Slot = struct {
        index: usize,
        /// It has a line of its own.
        line: bool,
        /// What starts its line: the indentation of an entry of several.
        indent: []const u8,
    };

    /// The comma after entry `i`.
    fn comma(list: List, i: usize) ?usize {
        const at = list.syntax.pastGap(list.text, list.items[i].end);
        return if (at < list.close and list.text[at] == ',') at else null;
    }
    /// Whether an entry is the first thing on its line.
    fn startsLine(list: List, item: Item) bool {
        return blankBetween(list.text, list.syntax.lineStart(list.text, item.start), item.start);
    }

    /// The place of a new entry at `index`, at most the entries there are.
    pub fn slot(list: List, a: std.mem.Allocator, index: usize) error{OutOfMemory}!Slot {
        const s = list.syntax;
        const text = list.text;
        if (list.items.len == 0) {
            if (!s.broken(text[list.open..list.close])) return .{ .index = index, .line = false, .indent = s.indentation(text, list.open) }; // the brackets' own positions, the opening one first
            return .{ .index = index, .line = true, .indent = try std.mem.concat(a, u8, &.{ s.indentation(text, list.close), "  " }) };
        }
        const first = list.items[0].start;
        if (index < list.items.len) {
            const item = list.items[index];
            return .{ .index = index, .line = list.startsLine(item), .indent = s.indentation(text, item.start) };
        }
        if (s.broken(text[list.open..first])) return .{ .index = index, .line = true, .indent = s.indentation(text, first) }; // an entry starts after its list's bracket
        const last = list.items.len - 1;
        const after = if (list.comma(last)) |k| k + 1 else list.items[last].end;
        if (s.pastNotes(text, after) == after or s.restOfLine(text, after) == null)
            return .{ .index = index, .line = false, .indent = s.indentation(text, first) };
        // A comment ends the last one's line: the new one goes on the next,
        // under the first.
        const indent = s.indentation(text, first);
        const under = first - s.lineStart(text, first); // a line starts at or before what is on it
        const column = try a.alloc(u8, under);
        @memset(column, ' ');
        @memcpy(column[0..indent.len], indent); // the indentation ends where the line's first text does, at most at `first`
        return .{ .index = index, .line = true, .indent = column };
    }

    /// The changes that put `entry` in `place`.
    pub fn added(list: List, a: std.mem.Allocator, place: Slot, entry: []const u8) error{OutOfMemory}![]const Splice {
        const s = list.syntax;
        const text = list.text;
        const newline = list.syntax.lineBreak(list.text, list.open);
        var splices: std.ArrayList(Splice) = .empty;
        if (list.items.len == 0) {
            // After what comments the brackets hold.
            var past = list.open;
            while (true) {
                const at = std.mem.findNonePos(u8, text, past, " \t\r\n") orelse break;
                if (at >= list.close) break;
                past = s.pastComment(text, at) orelse break;
            }
            const replacement = if (place.line)
                try std.mem.concat(a, u8, &.{ newline, place.indent, entry, newline, s.indentation(text, list.close) })
            else
                try std.mem.concat(a, u8, &.{ if (past == list.open) list.pad else " ", entry, list.pad });
            try splices.append(a, .{ .start = past, .end = list.close, .replacement = replacement });
            return splices.items;
        }
        if (place.index < list.items.len) {
            const before = list.items[place.index].start;
            const replacement = if (place.line)
                try std.mem.concat(a, u8, &.{ entry, ",", newline, place.indent })
            else
                try std.mem.concat(a, u8, &.{ entry, ", " });
            try splices.append(a, .{ .start = before, .end = before, .replacement = replacement });
            return splices.items;
        }
        const last = list.items.len - 1;
        const end = list.items[last].end;
        const trailing = list.comma(last);
        if (trailing == null) try splices.append(a, .{ .start = end, .end = end, .replacement = try std.mem.concat(a, u8, &.{ list.before_comma, "," }) });
        const after = if (trailing) |k| k + 1 else end;
        const noted = s.pastNotes(text, after);
        const at = if (place.line and s.restOfLine(text, after) != null) pastBlanks(text, noted) else noted;
        const start = if (place.line) try std.mem.concat(a, u8, &.{ newline, place.indent }) else " ";
        try splices.append(a, .{ .start = at, .end = at, .replacement = try std.mem.concat(a, u8, &.{ start, entry, if (trailing == null) "" else "," }) });
        return splices.items;
    }

    /// The changes that take out the entries `gone` marks, each with what is its own.
    pub fn removed(list: List, a: std.mem.Allocator, gone: []const bool) error{OutOfMemory}![]const Splice {
        const s = list.syntax;
        const text = list.text;
        const count = list.items.len;
        aegis.assert.invariant(gone.len == count, "each entry is marked, or not");
        var splices: std.ArrayList(Splice) = .empty;
        // The comma that would be left after the last entry kept, where the
        // list has none after its last. It goes with the entry after it.
        const kept = std.mem.findScalarLast(bool, gone, false);
        var left: ?usize = if (kept) |k| (if (k + 1 < count and list.comma(count - 1) == null) list.comma(k) else null) else null;
        // The comma before the entry, where it stays.
        var before: ?usize = null;
        for (list.items, gone, 0..) |item, out, i| {
            const after = list.comma(i);
            if (!out) {
                before = after;
                continue;
            }
            if (before) |k| {
                const line = s.lineStart(text, k);
                if (blankBetween(text, line, k) and blankBetween(text, k + 1, item.start)) if (s.restOfLine(text, item.end)) |rest| {
                    // `, entry` on its line: the comma before it is its own,
                    // and the one after it parts what is left.
                    try splices.append(a, .{ .start = line, .end = rest, .replacement = "" });
                    if (left == k) left = after;
                    before = after;
                    continue;
                };
                if (left == k) {
                    try splices.append(a, list.commaCut(k));
                    left = null;
                }
            }
            before = null;
            try list.entryCut(a, item, after, &splices);
        }
        return splices.items;
    }
    /// An entry cut with the comma `after` it and its lines, or what of them
    /// is its own.
    fn entryCut(list: List, a: std.mem.Allocator, item: Item, after: ?usize, splices: *std.ArrayList(Splice)) error{OutOfMemory}!void {
        const s = list.syntax;
        const text = list.text;
        const near = if (after) |k| (if (s.broken(text[item.end..k])) null else after) else null; // a comma after the entry is past its end
        const end = if (near) |k| k + 1 else item.end;
        const alone = list.startsLine(item);
        const rest = s.restOfLine(text, end);
        if (alone and rest != null) {
            try splices.append(a, .{ .start = s.lineStart(text, item.start), .end = rest.?, .replacement = "" });
        } else {
            var cut: Splice = .{ .start = item.start, .end = end, .replacement = "" };
            const next = pastBlanks(text, end);
            if (near != null and next < list.close and s.pastBreak(text, next) == null) {
                // What follows takes its place; a comment stays set apart from
                // the text before it.
                if (s.pastComment(text, next) == null or isBlank(text[item.start - 1])) cut.end = next; // a bracket stands before every entry
            } else if (!alone) {
                const floor = if (splices.items.len == 0) list.open else splices.items[splices.items.len - 1].end;
                while (cut.start > floor and isBlank(text[cut.start - 1])) cut.start -= 1;
            }
            try splices.append(a, cut);
        }
        if (near == null) if (after) |k| try splices.append(a, list.commaCut(k));
    }
    /// The comma at `at` cut: its line where it stands alone on it, else with
    /// the spaces after it where text follows them.
    fn commaCut(list: List, at: usize) Splice {
        const s = list.syntax;
        const next = pastBlanks(list.text, at + 1);
        const line = s.lineStart(list.text, at);
        if (s.pastBreak(list.text, next)) |past| {
            if (blankBetween(list.text, line, at)) return .{ .start = line, .end = past, .replacement = "" };
            return .{ .start = at, .end = at + 1, .replacement = "" };
        }
        return .{ .start = at, .end = if (s.pastComment(list.text, next) == null) next else at + 1, .replacement = "" };
    }
};

fn isBlank(byte: u8) bool {
    return byte == ' ' or byte == '\t';
}
/// Past the spaces and tabs from `at`.
pub fn pastBlanks(text: []const u8, at: usize) usize {
    return std.mem.findNonePos(u8, text, at, " \t") orelse text.len;
}
/// Whether only spaces and tabs stand between `from` and `to`.
pub fn blankBetween(text: []const u8, from: usize, to: usize) bool {
    for (text[from..to]) |b| if (!isBlank(b)) return false; // positions in `text` the caller's read found, `from` the start of the line `to` is on
    return true;
}
/// `text` with `indent` after each of its line feeds but a last one.
pub fn indented(gpa: std.mem.Allocator, text: []const u8, indent: []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (text, 0..) |b, i| {
        try out.append(gpa, b);
        if (b == '\n' and i + 1 < text.len) try out.appendSlice(gpa, indent);
    }
    return out.toOwnedSlice(gpa);
}

test "pointers and their tokens" {
    var p = try Pointer.parse("/a~1b/m~0n/0/-");
    try std.testing.expect(p.next().?.is("a/b"));
    try std.testing.expect(p.next().?.is("m~n"));
    try std.testing.expectEqual(@as(?usize, 0), p.next().?.index());
    try std.testing.expect(p.next().?.isEnd());
    try std.testing.expect(p.done());
    try std.testing.expectError(error.InvalidPointer, Pointer.parse("a"));
    try std.testing.expectError(error.InvalidPointer, Pointer.parse("/a~2"));
    const s = (try Pointer.parse("/x/y")).split().?;
    try std.testing.expectEqualStrings("/x", s.parent.rest);
    try std.testing.expect(s.last.is("y"));
    try std.testing.expectEqual(@as(?usize, null), (Token{ .written = "01" }).index());
    var buffer: [8]u8 = undefined;
    try std.testing.expectEqualStrings("a/~", (Token{ .written = "a~1~0" }).unescape(&buffer));
}
