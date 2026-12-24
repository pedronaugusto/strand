//! JSONC edited in place: a value set, a member added, an element inserted
//! or removed, each found by JSON Pointer through the decoder every JSONC
//! parse uses (its member and element spans, comments and trailing commas
//! included) and spelled by `json.write`, so every byte the change does not
//! replace stays as it was: comments, blank lines, the order and spelling of
//! the rest. A container written across lines gets a new member on a line of
//! its own at its members' indentation; one written on a line keeps to it.
//! Each edit is read back before it is kept: a change that would leave text
//! the reader refuses is an error, and the text is as it was.
const std = @import("std");
const core = @import("../core.zig");
const edit = @import("../core/edit.zig");
const decoding = @import("Decoder.zig");
const strings = @import("text.zig");
const api = @import("api.zig");
const work = @import("../core/work.zig");

const Wire = decoding.Dialect(.jsonc);
pub const Error = edit.Error;

pub const EditOptions = struct {
    limits: core.Limits = .{},
};

/// One member of an object or element of an array, where it lies.
const Child = struct {
    /// A member's name as written, escapes in it; empty for an element.
    name: []const u8 = "",
    escaped: bool = false,
    /// The member's first byte (its name's quote), or the element's.
    start: usize,
    value_start: usize,
    value_end: usize,
};
/// An object or an array, where it lies, and its members or elements.
const Container = struct {
    object: bool,
    /// The opening bracket, and the position past the closing one.
    open: usize,
    end: usize,
    children: []const Child,
    /// Its members stand on lines of their own.
    lines: bool,
};

/// What a pointer reaches.
const Place = struct {
    /// The value's span.
    start: usize,
    end: usize,
    /// The container it is in and its place there; null for the root.
    parent: ?Container = null,
    index: usize = 0,
};
/// What looking for a pointer gives: a place, or, where nothing is there, the
/// container its last token names nothing in; null where the pointer does not
/// reach one.
const Reached = union(enum) { place: Place, missing: ?Container };

/// A JSONC document held as its text, edited in place.
pub const Edit = struct {
    gpa: std.mem.Allocator,
    text: edit.Text,
    options: EditOptions,

    /// `text` checked as JSONC and copied: the edit's own.
    pub fn init(gpa: std.mem.Allocator, text: []const u8, options: EditOptions) Error!Edit {
        try check(gpa, text, options);
        return .{ .gpa = gpa, .text = try edit.Text.init(gpa, text), .options = options };
    }
    pub fn deinit(self: *Edit) void {
        self.text.deinit(self.gpa);
    }
    /// The document as it is now.
    pub fn bytes(self: *const Edit) []const u8 {
        return self.text.bytes.items;
    }

    /// The value at `pointer` made `value`: replaced where there is one, or
    /// added as the object's new last member, or appended to the array where
    /// the last token is `-`.
    pub fn set(self: *Edit, pointer: []const u8, value: anytype) Error!void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const path = try edit.Pointer.parse(pointer);
        return self.put(a, path, try self.find(a, path), value);
    }
    /// `set`, once `path` is looked for.
    fn put(self: *Edit, a: std.mem.Allocator, path: edit.Pointer, reached: Reached, value: anytype) Error!void {
        const container = switch (reached) {
            .place => |place| {
                const spelled = try self.spell(a, value, edit.indentation(self.bytes(), place.start));
                return self.commit(a, .{ .start = place.start, .end = place.end, .replacement = spelled });
            },
            .missing => |within| within orelse return error.PathNotFound,
        };
        const split = path.split() orelse return error.PathNotFound;
        if (container.object) {
            var name: std.Io.Writer.Allocating = .init(a);
            api.write(&name.writer, split.last.unescape(try a.alloc(u8, split.last.written.len)), .{ .gpa = a }) catch |err| return inMemory(err);
            return self.add(a, container, container.children.len, name.written(), value);
        }
        if (!split.last.isEnd()) return error.PathNotFound;
        return self.add(a, container, container.children.len, null, value);
    }
    /// `value` put into the array before the element `pointer` names, or at
    /// its end for `-`; into an object, as `set` adds a member.
    pub fn insert(self: *Edit, pointer: []const u8, value: anytype) Error!void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const path = try edit.Pointer.parse(pointer);
        const split = path.split() orelse return error.PathNotFound;
        const reached = try self.find(a, path);
        const container = switch (reached) {
            .place => |place| place.parent,
            .missing => |within| within,
        } orelse return error.PathNotFound;
        if (container.object) return self.put(a, path, reached, value);
        const at = if (split.last.isEnd()) container.children.len else split.last.index() orelse return error.PathNotFound;
        if (at > container.children.len) return error.PathNotFound;
        return self.add(a, container, at, null, value);
    }
    /// The member or element at `pointer` taken out, with its separator and,
    /// where it stands on lines of its own, those lines.
    pub fn remove(self: *Edit, pointer: []const u8) Error!void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const text = self.bytes();
        const place = switch (try self.find(a, try edit.Pointer.parse(pointer))) {
            .place => |found| found,
            .missing => return error.PathNotFound,
        };
        const container = place.parent orelse return error.PathNotFound;
        const child = container.children[place.index];
        const after = space(text, child.value_end);
        const comma_after = after < text.len and text[after] == ',';
        // The comma before it, where it is the last of several and has none after.
        const comma_before: ?usize = if (!comma_after and place.index > 0) space(text, container.children[place.index - 1].value_end) else null;
        if (!container.lines) {
            var start = child.start;
            var end = child.value_end;
            if (comma_after) {
                // A comma after it goes with it, and the spaces after that.
                end = after + 1;
                while (end < text.len and (text[end] == ' ' or text[end] == '\t')) end += 1;
            } else if (comma_before) |k| start = k;
            return self.commit(a, .{ .start = start, .end = end, .replacement = "" });
        }
        // On lines of its own: its lines go, a comment after it on its last
        // line too; a comment on the lines above it stays.
        const line = edit.lineStart(text, child.start);
        const own_start = if (edit.blankBetween(text, line, child.start)) line else child.start;
        const tail = if (comma_after) after + 1 else child.value_end;
        const own_end = lineRest(text, tail) orelse tail;
        if (comma_before) |k| {
            // The comma before goes too, and what stands between it and the
            // member stays.
            // the comma at `k` stands before the member, so `k + 1 <= own_start`, both positions the edit's read found in `text`
            return self.commit(a, .{ .start = k, .end = own_end, .replacement = text[k + 1 .. own_start] });
        }
        try self.commit(a, .{ .start = own_start, .end = own_end, .replacement = "" });
    }

    /// The place `path` reaches, each container on the way to it read once.
    fn find(self: *Edit, a: std.mem.Allocator, path: edit.Pointer) Error!Reached {
        const text = self.bytes();
        const root_start = space(text, 0);
        if (path.done()) return .{ .place = .{ .start = root_start, .end = try valueEnd(a, text, root_start, self.options) } };
        var place: Place = .{ .start = root_start, .end = undefined }; // `end` is set by the first token
        var rest = path;
        while (rest.next()) |token| {
            const container = try readContainer(a, text, place.start, self.options) orelse return .{ .missing = null };
            // Where the token is not the last, nothing is added for it.
            const missing: Reached = .{ .missing = if (rest.done()) container else null };
            const k: usize = if (container.object) blk: {
                // The last member of a name, as a reader keeping the last does.
                var found: ?usize = null;
                for (container.children, 0..) |child, i| if (try nameIs(a, child, token)) {
                    found = i;
                };
                break :blk found orelse return missing;
            } else token.index() orelse return missing;
            if (k >= container.children.len) return missing;
            const child = container.children[k];
            place = .{ .start = child.value_start, .end = child.value_end, .parent = container, .index = k };
        }
        return .{ .place = place };
    }

    /// A new member or element at `at` among `container`'s: on a line of its
    /// own where its members are, else on theirs.
    fn add(self: *Edit, a: std.mem.Allocator, container: Container, at: usize, name: ?[]const u8, value: anytype) Error!void {
        const text = self.bytes();
        var member: std.ArrayList(u8) = .empty;
        const indent = memberIndent(a, text, container) catch return error.OutOfMemory;
        if (name) |n| {
            try member.appendSlice(a, n);
            try member.appendSlice(a, ": ");
        }
        try member.appendSlice(a, try self.spell(a, value, if (container.lines) indent else ""));
        const kids = container.children;
        if (kids.len == 0) {
            // Inside the brackets, after any comment there.
            const open = container.open + 1;
            // `open` is one past the container's bracket and `end - 1` its closing bracket, positions the edit's read found in `text`
            const replacement = if (container.lines or std.mem.findScalar(u8, text[open .. container.end - 1], '\n') != null)
                try std.mem.concat(a, u8, &.{ "\n", indent, member.items, "\n", edit.indentation(text, container.open) })
            else
                member.items;
            return self.commit(a, .{ .start = open, .end = open, .replacement = replacement });
        }
        if (at < kids.len) {
            // Before an element: the new one, then its separator.
            const before = kids[at].start;
            const replacement = if (container.lines)
                try std.mem.concat(a, u8, &.{ member.items, ",\n", indent })
            else
                try std.mem.concat(a, u8, &.{ member.items, ", " });
            return self.commit(a, .{ .start = before, .end = before, .replacement = replacement });
        }
        // After the last: a comma after it (unless it has one already), the
        // new member after its line's comment where members stand on lines.
        const last = kids[kids.len - 1];
        const after = space(text, last.value_end);
        if (after < text.len and text[after] == ',') {
            const insert_at = if (container.lines) (lineRest(text, after + 1) orelse (after + 1)) else after + 1;
            const replacement = if (container.lines)
                try std.mem.concat(a, u8, &.{ "\n", indent, member.items, "," })
            else
                try std.mem.concat(a, u8, &.{ " ", member.items, "," });
            const at_line_end = if (container.lines and insert_at > 0 and text[insert_at - 1] == '\n') insert_at - 1 else insert_at;
            return self.commit(a, .{ .start = at_line_end, .end = at_line_end, .replacement = replacement });
        }
        if (container.lines) {
            const line_end = lineRest(text, last.value_end) orelse last.value_end;
            const end = if (line_end > 0 and text[line_end - 1] == '\n') line_end - 1 else line_end;
            // `end` is at or past the last value's end, on its line, positions the edit's read found in `text`
            const replacement = try std.mem.concat(a, u8, &.{ ",", text[last.value_end..end], "\n", indent, member.items });
            return self.commit(a, .{ .start = last.value_end, .end = end, .replacement = replacement });
        }
        const replacement = try std.mem.concat(a, u8, &.{ ", ", member.items });
        return self.commit(a, .{ .start = last.value_end, .end = last.value_end, .replacement = replacement });
    }

    /// `value` as JSON, indented as a container across lines is (two spaces a
    /// level, each line after the first after `indent`), or on one line.
    fn spell(self: *Edit, a: std.mem.Allocator, value: anytype, indent: []const u8) Error![]const u8 {
        var out: std.Io.Writer.Allocating = .init(a);
        api.write(&out.writer, value, .{ .limits = self.options.limits, .gpa = a, .whitespace = .indent_2 }) catch |err| return inMemory(err);
        return edit.indented(a, out.written(), indent);
    }
    /// `splice` made, if the text it makes reads as JSONC.
    fn commit(self: *Edit, a: std.mem.Allocator, splice: edit.Splice) Error!void {
        const next = try self.text.spliced(a, splice);
        try check(a, next, self.options);
        try self.text.replace(self.gpa, next);
    }
};

/// What writing to memory failed with: the one failure a writer over an
/// allocator has of its own is the allocator's.
fn inMemory(err: Error) Error {
    return if (err == error.WriteFailed) error.OutOfMemory else err;
}

/// Whether `text` reads as JSONC: passed over as a value no one asks for is,
/// with nothing made of it.
fn check(gpa: std.mem.Allocator, text: []const u8, options: EditOptions) Error!void {
    work.editRead();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var c = reading(arena.allocator(), options);
    checked(&c, text) catch |err| return limited(&c, err);
}
fn checked(c: *core.Context, text: []const u8) Error!void {
    try c.input(text.len);
    var d: Wire = undefined;
    d.init(c, text);
    d.checking = true;
    defer d.deinit();
    if (!try d.pass(c)) return error.SyntaxError;
    try d.endInput(c);
}

/// Where the white space and comments after `at` end.
fn space(text: []const u8, at: usize) usize {
    var i = at;
    while (i < text.len) {
        switch (text[i]) {
            ' ', '\t', '\n', '\r' => i += 1,
            '/' => {
                if (i + 1 >= text.len) return i;
                if (text[i + 1] == '/') {
                    i = std.mem.findScalarPos(u8, text, i, '\n') orelse text.len;
                } else if (text[i + 1] == '*') {
                    i = if (std.mem.findPos(u8, text, i + 2, "*/")) |k| k + 2 else return i;
                } else return i;
            },
            else => return i,
        }
    }
    return i;
}
/// Where the line after `at` ends, past its line feed, when nothing but
/// spaces and a comment stand there; null when something else does.
fn lineRest(text: []const u8, at: usize) ?usize {
    var i = at;
    while (i < text.len and (text[i] == ' ' or text[i] == '\t' or text[i] == '\r')) i += 1;
    if (i == text.len) return i;
    if (text[i] == '\n') return i + 1;
    if (std.mem.startsWith(u8, text[i..], "//")) return edit.lineEnd(text, i);
    return null;
}

/// What every reading of the text is held to: the edit's limits, on `a`, and a
/// name given twice let be.
fn reading(a: std.mem.Allocator, options: EditOptions) core.Context {
    var c: core.Context = .init(a, options.limits, .borrowed);
    c.acceptance.duplicates = .last;
    return c;
}
/// What reading on `c` failed with: the limit, where that is why memory ran out.
fn limited(c: *const core.Context, err: Error) Error {
    return if (err == error.OutOfMemory and c.allocation_limited) error.AllocationLimit else err;
}

/// Where the value at `start` ends.
fn valueEnd(a: std.mem.Allocator, text: []const u8, start: usize, options: EditOptions) Error!usize {
    work.editRead();
    var c = reading(a, options);
    var d: Wire = undefined;
    d.init(&c, text);
    defer d.deinit();
    d.checking = true;
    d.at = start;
    if (!(d.pass(&c) catch |err| return limited(&c, err))) return error.SyntaxError;
    return d.last_end;
}

/// The object or array at `start`, or null where the value is neither.
fn readContainer(a: std.mem.Allocator, text: []const u8, start: usize, options: EditOptions) Error!?Container {
    if (start >= text.len or (text[start] != '{' and text[start] != '[')) return null;
    work.editRead();
    var c = reading(a, options);
    return containerAt(&c, a, text, start) catch |err| return limited(&c, err);
}
/// The object or array whose bracket is at `start`, its members on `a`.
fn containerAt(c: *core.Context, a: std.mem.Allocator, text: []const u8, start: usize) Error!Container {
    const object = text[start] == '{';
    var d: Wire = undefined;
    d.init(c, text);
    defer d.deinit();
    d.checking = true;
    d.at = start;
    _ = (try d.open(c, .{ .expected = if (object) .record else .sequence })) orelse return error.SyntaxError;
    try c.enter();
    var children: std.ArrayList(Child) = .empty;
    var count: usize = 0;
    if (object) {
        while (try d.passMember(c, &count)) |m| try children.append(a, .{
            .name = m.name,
            .escaped = m.escaped,
            .start = @intFromPtr(m.name.ptr) - @intFromPtr(text.ptr) - 1,
            .value_start = m.value_start,
            .value_end = m.value_end,
        });
    } else {
        while (try d.passElementSpan(c, &count)) |e| try children.append(a, .{ .start = e.value_start, .value_start = e.value_start, .value_end = e.value_end });
    }
    const end = d.last_end;
    // `start` is the container's bracket and its first child starts after it, positions the read found in `text`
    const lines = children.items.len != 0 and std.mem.findScalar(u8, text[start..children.items[0].start], '\n') != null;
    return .{ .object = object, .open = start, .end = end, .children = children.items, .lines = lines };
}

/// Whether a member's name, as written, is the token's.
fn nameIs(a: std.mem.Allocator, child: Child, token: edit.Token) error{OutOfMemory}!bool {
    if (!child.escaped) return token.is(child.name);
    return strings.spells(child.name, token.unescape(try a.alloc(u8, token.written.len)));
}

/// The indentation a new member of `container` takes: its members', or one
/// level past its own line's.
fn memberIndent(a: std.mem.Allocator, text: []const u8, container: Container) ![]const u8 {
    if (container.children.len != 0 and container.lines) return edit.indentation(text, container.children[0].start);
    return std.mem.concat(a, u8, &.{ edit.indentation(text, container.open), "  " });
}
