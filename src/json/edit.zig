//! JSONC edited in place: a value set, a member added, an element inserted
//! or removed, each found by JSON Pointer through the decoder every JSONC
//! parse uses (its member and element spans, comments and trailing commas
//! included) and spelled by `json.write`, so every byte the change does not
//! replace stays as it was: comments, blank lines, the order and spelling of
//! the rest. Which comma, comments and line breaks go with a member, and
//! where a new one goes, is `edit.List`'s to say, for every format alike.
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
/// JSONC's lines and comments.
const layout: edit.Syntax = .{ .comment = "//", .block_comments = true };

pub const EditOptions = struct {
    limits: core.Limits = .{},
};

/// A member's name and value, where they lie. Its name's quote is its first
/// byte, and the end of its value its last.
const Member = struct {
    name_end: usize,
    value_start: usize,
};
/// An object or an array, where it lies.
const Container = struct {
    object: bool,
    /// Its members or elements between its brackets.
    list: edit.List,
    /// Each member's name and value, for an object.
    members: []const Member,

    /// A member's name as written, escapes in it.
    fn name(container: Container, i: usize) []const u8 {
        // a member starts with its name's quote, before `name_end`, both positions the read found in the text
        return container.list.text[container.list.items[i].start + 1 .. container.members[i].name_end];
    }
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
                const spelled = try self.spell(a, value, layout.indentation(self.bytes(), place.start));
                return self.commit(a, &.{.{ .start = place.start, .end = place.end, .replacement = spelled }});
            },
            .missing => |within| within orelse return error.PathNotFound,
        };
        const split = path.split() orelse return error.PathNotFound;
        if (container.object) {
            var name: std.Io.Writer.Allocating = .init(a);
            api.write(&name.writer, split.last.unescape(try a.alloc(u8, split.last.written.len)), .{ .gpa = a }) catch |err| return inMemory(err);
            return self.add(a, container, container.list.items.len, name.written(), value);
        }
        if (!split.last.isEnd()) return error.PathNotFound;
        return self.add(a, container, container.list.items.len, null, value);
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
        const at = if (split.last.isEnd()) container.list.items.len else split.last.index() orelse return error.PathNotFound;
        if (at > container.list.items.len) return error.PathNotFound;
        return self.add(a, container, at, null, value);
    }
    /// The member or element at `pointer` taken out, with its comma and its
    /// lines (`edit.List`).
    pub fn remove(self: *Edit, pointer: []const u8) Error!void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const place = switch (try self.find(a, try edit.Pointer.parse(pointer))) {
            .place => |found| found,
            .missing => return error.PathNotFound,
        };
        const container = place.parent orelse return error.PathNotFound;
        const gone = try a.alloc(bool, container.list.items.len);
        @memset(gone, false);
        gone[place.index] = true;
        return self.commit(a, try container.list.removed(a, gone));
    }

    /// The place `path` reaches, each container on the way to it read once.
    fn find(self: *Edit, a: std.mem.Allocator, path: edit.Pointer) Error!Reached {
        const text = self.bytes();
        const root_start = layout.pastGap(text, 0);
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
                for (0..container.members.len) |i| if (try nameIs(a, container.name(i), token)) {
                    found = i;
                };
                break :blk found orelse return missing;
            } else token.index() orelse return missing;
            if (k >= container.list.items.len) return missing;
            const item = container.list.items[k];
            place = .{ .start = if (container.object) container.members[k].value_start else item.start, .end = item.end, .parent = container, .index = k };
        }
        return .{ .place = place };
    }

    /// A new member or element at `at` among `container`'s.
    fn add(self: *Edit, a: std.mem.Allocator, container: Container, at: usize, name: ?[]const u8, value: anytype) Error!void {
        const place = try container.list.slot(a, at);
        const spelled = try self.spell(a, value, place.indent);
        const entry = if (name) |n| try std.mem.concat(a, u8, &.{ n, ": ", spelled }) else spelled;
        return self.commit(a, try container.list.added(a, place, entry));
    }

    /// `value` as JSON, laid out over lines (two spaces a level, each line
    /// after the first after `indent`).
    fn spell(self: *Edit, a: std.mem.Allocator, value: anytype, indent: []const u8) Error![]const u8 {
        var out: std.Io.Writer.Allocating = .init(a);
        api.write(&out.writer, value, .{ .limits = self.options.limits, .gpa = a, .whitespace = .indent_2 }) catch |err| return inMemory(err);
        return edit.indented(a, out.written(), indent);
    }
    /// The text the splices make, if it reads as JSONC.
    fn commit(self: *Edit, a: std.mem.Allocator, splices: []const edit.Splice) Error!void {
        const next = try edit.applied(a, self.bytes(), splices);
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
    return containerAt(&c, text, start) catch |err| return limited(&c, err);
}
/// The object or array whose bracket is at `start`, where its members lie held
/// on `c`'s allocator, charged to it.
fn containerAt(c: *core.Context, text: []const u8, start: usize) Error!Container {
    const object = text[start] == '{';
    const a = c.allocator();
    var d: Wire = undefined;
    d.init(c, text);
    defer d.deinit();
    d.checking = true;
    d.at = start;
    _ = (try d.open(c, .{ .expected = if (object) .record else .sequence })) orelse return error.SyntaxError;
    try c.enter();
    var items: std.ArrayList(edit.Item) = .empty;
    var members: std.ArrayList(Member) = .empty;
    var count: usize = 0;
    if (object) {
        while (try d.passMember(c, &count)) |m| {
            const name = @intFromPtr(m.name.ptr) - @intFromPtr(text.ptr);
            try items.append(a, .{ .start = name - 1, .end = m.value_end });
            try members.append(a, .{ .name_end = name + m.name.len, .value_start = m.value_start });
        }
    } else {
        while (try d.passElementSpan(c, &count)) |e| try items.append(a, .{ .start = e.value_start, .end = e.value_end });
    }
    return .{
        .object = object,
        // The last token was the closing bracket.
        .list = .{ .syntax = layout, .text = text, .open = start + 1, .close = d.last_end - 1, .items = items.items },
        .members = members.items,
    };
}

/// Whether a member's name, as written, is the token's.
fn nameIs(a: std.mem.Allocator, name: []const u8, token: edit.Token) error{OutOfMemory}!bool {
    if (std.mem.findScalar(u8, name, '\\') == null) return token.is(name);
    return strings.spells(name, token.unescape(try a.alloc(u8, token.written.len)));
}
