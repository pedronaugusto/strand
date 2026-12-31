//! Changes to a JSON document as JSON themselves: JSON Patch (RFC 6902), a
//! list of operations on what JSON Pointers name, applied whole or not at all;
//! JSON Merge Patch (RFC 7396), an object laid over another; and the JSON
//! Patch that leads from one document to another. All of them are of
//! `json.Value`s, which a document is read as and written from.
//!
//! Ownership: a result is on the caller's arena and shares what it did not
//! change with the values it was made of, which are never written to and must
//! live as long as it.
const std = @import("std");
const core = @import("../core.zig");
const edit = @import("../core/edit.zig");
const Value = @import("Value.zig").Value;
const Member = @import("Value.zig").Member;

const Allocator = std.mem.Allocator;

/// One operation of a JSON Patch. A patch is `[]const Operation`, and is read
/// and written as one: `json.parseLeaky([]const json.patch.Operation, ...)`.
/// The RFC asks that members it does not name are passed over: read one that is
/// not your own with `.ignore_unknown_fields = true`.
pub const Operation = union(enum) {
    /// Puts `value` at `path`: a member, in place of one of its name; an
    /// element, before the one there, or last for `-`; or the whole document.
    add: Valued,
    /// Takes away what is at `path`.
    remove: struct {
        path: []const u8,
    },
    /// Puts `value` in place of what is at `path`.
    replace: Valued,
    /// Takes what is at `from` away and adds it at `path`.
    move: Moved,
    /// Adds what is at `from` at `path` too.
    copy: Moved,
    /// Refuses the patch where what is at `path` is not `value`, compared as
    /// `json.Value.eql` compares.
    @"test": Valued,

    pub const Valued = struct {
        path: []const u8,
        value: Value,
    };
    pub const Moved = struct {
        from: []const u8,
        path: []const u8,
    };
    pub const strand = .{ .tag = "op" };
};

pub const Options = struct {
    /// `depth` bounds how deep a document may nest, `items` how many values a
    /// patch puts in, compares and copies, each as often as it does, and
    /// `work` what it compares, moves and goes over. A `copy` in a `copy` doubles a document,
    /// so that what is written of a small patch has no other bound.
    limits: core.Limits = .{},
    /// Where a patch that is refused says which operation did it.
    diagnostics: ?*Diagnostics = null,

    pub const Diagnostics = struct {
        /// The operation's position in the patch.
        operation: usize = 0,
    };
};

pub const LimitError = error{ DepthLimit, ItemLimit, WorkLimit, OutOfMemory };
/// What applying a patch can fail with: a path that is no JSON Pointer; one
/// that leads to nothing, or whose parent is not there to take a value, a
/// `move` into itself among them; a `test` that does not hold; or a limit.
pub const ApplyError = LimitError || error{ InvalidPointer, PathNotFound, TestFailed };

/// `document` with every one of `operations` made to it, in their order. One
/// that fails refuses the patch, and nothing of it is made.
pub fn apply(arena: Allocator, document: Value, operations: []const Operation, options: Options) ApplyError!Value {
    var budget: Budget = .{ .limits = options.limits };
    var root: Node = .{ .value = document };
    for (operations, 0..) |operation, i| {
        errdefer if (options.diagnostics) |d| {
            d.operation = i;
        };
        switch (operation) {
            .add => |o| try add(arena, &root, o.path, .{ .value = o.value }, &budget),
            .remove => |o| _ = try remove(arena, &root, o.path, &budget),
            .replace => |o| {
                const place = try placeOf(o.path, &budget);
                try budget.take(o.value, place.depth);
                (try at(arena, &root, place.pointer, &budget)).* = .{ .value = o.value };
            },
            .move => |o| {
                _ = try placeOf(o.path, &budget);
                const node = try remove(arena, &root, o.from, &budget);
                const moved = try node.frozen(arena, &budget);
                try add(arena, &root, o.path, .{ .value = moved }, &budget);
            },
            .copy => |o| {
                const source = try at(arena, &root, (try placeOf(o.from, &budget)).pointer, &budget);
                const value = try source.frozen(arena, &budget);
                source.* = .{ .value = value };
                try add(arena, &root, o.path, .{ .value = value }, &budget);
            },
            .@"test" => |o| {
                const found = try at(arena, &root, (try placeOf(o.path, &budget)).pointer, &budget);
                const value = try found.frozen(arena, &budget);
                found.* = .{ .value = value };
                if (!try same(arena, value, o.value, &budget)) return error.TestFailed;
            },
        }
    }
    return root.frozen(arena, &budget);
}

/// What JSON Merge Patch makes of `target` with `patch` laid over it: each of
/// the patch's members in place of the target's, one that is null taking the
/// target's away, objects laid over objects, and anything but an object in
/// place of the whole. A null in an array stays what it is.
pub fn merge(arena: Allocator, target: Value, patch: Value, options: struct { limits: core.Limits = .{} }) LimitError!Value {
    var budget: Budget = .{ .limits = options.limits };
    return merged(arena, target, patch, 0, &budget);
}

fn merged(arena: Allocator, target: ?Value, patch: Value, depth: usize, budget: *Budget) LimitError!Value {
    if (patch != .object) {
        try budget.take(patch, depth);
        return patch;
    }
    try budget.item(depth);
    var members: Object = .empty;
    if (target) |t| if (t == .object) {
        try budget.work(t.object.len);
        for (t.object) |member| try members.put(arena, member.key, .{ .value = member.value });
    };
    for (patch.object) |member| {
        if (member.value == .null_value) {
            try budget.item(depth);
            try budget.work(members.count());
            _ = members.orderedRemove(member.key);
            continue;
        }
        const before = members.get(member.key);
        try members.put(arena, member.key, .{ .value = try merged(arena, if (before) |b| b.value else null, member.value, depth + 1, budget) });
    }
    return (Node{ .object = &members }).frozen(arena, budget);
}

/// The operations that make `to` of `from`, for `apply`: nothing where the two
/// are the same, as `json.Value.eql` has it. Members are compared by name and
/// elements by place, after those at the front and at the back that are the
/// same are set aside, so that one element put in or taken out is one
/// operation. It never moves or copies, and is not the shortest there is.
pub fn diff(arena: Allocator, from: Value, to: Value, options: struct { limits: core.Limits = .{} }) LimitError![]const Operation {
    var budget: Budget = .{ .limits = options.limits };
    var differ: Differ = .{ .arena = arena, .budget = &budget };
    try differ.between(from, to, 0);
    return differ.operations.items;
}

const Differ = struct {
    arena: Allocator,
    budget: *Budget,
    operations: std.ArrayList(Operation) = .empty,
    /// The path to the two values being compared.
    path: std.ArrayList(u8) = .empty,

    fn between(self: *Differ, from: Value, to: Value, depth: usize) LimitError!void {
        try self.budget.item(depth);
        if (from == .object and to == .object) return self.objects(from.object, to.object, depth);
        if (from == .array and to == .array) return self.arrays(from.array, to.array, depth);
        if (try same(self.arena, from, to, self.budget)) return;
        try self.operations.append(self.arena, .{ .replace = .{ .path = try self.here(), .value = to } });
    }

    fn objects(self: *Differ, from: []const Member, to: []const Member, depth: usize) LimitError!void {
        const before = try index(self.arena, from);
        const after = try index(self.arena, to);
        for (from) |member| if (!after.contains(member.key)) {
            const mark = try self.enter(member.key);
            defer self.path.shrinkRetainingCapacity(mark);
            try self.operations.append(self.arena, .{ .remove = .{ .path = try self.here() } });
        };
        for (to) |member| {
            const mark = try self.enter(member.key);
            defer self.path.shrinkRetainingCapacity(mark);
            if (before.get(member.key)) |i| try self.between(from[i].value, member.value, depth + 1) else {
                try self.budget.take(member.value, depth + 1);
                try self.operations.append(self.arena, .{ .add = .{ .path = try self.here(), .value = member.value } });
            }
        }
    }

    fn arrays(self: *Differ, from: []const Value, to: []const Value, depth: usize) LimitError!void {
        const least = @min(from.len, to.len);
        var front: usize = 0;
        while (front < least and try same(self.arena, from[front], to[front], self.budget)) front += 1;
        var back: usize = 0;
        while (back < least - front and try same(self.arena, from[from.len - 1 - back], to[to.len - 1 - back], self.budget)) back += 1;
        const kept = least - back;
        for (front..kept) |i| {
            const mark = try self.enterElement(i);
            defer self.path.shrinkRetainingCapacity(mark);
            try self.between(from[i], to[i], depth + 1);
        }
        // From the last, so that each is where it was.
        var i = from.len - back;
        while (i > kept) {
            i -= 1;
            const mark = try self.enterElement(i);
            defer self.path.shrinkRetainingCapacity(mark);
            try self.operations.append(self.arena, .{ .remove = .{ .path = try self.here() } });
        }
        for (to[kept .. to.len - back], kept..) |value, place| {
            const mark = try self.enterElement(place);
            defer self.path.shrinkRetainingCapacity(mark);
            try self.budget.take(value, depth + 1);
            try self.operations.append(self.arena, .{ .add = .{ .path = try self.here(), .value = value } });
        }
    }

    fn here(self: *Differ) LimitError![]const u8 {
        try self.budget.work(self.path.items.len);
        return self.arena.dupe(u8, self.path.items);
    }

    /// Goes into the member `name`, and returns the length to go back to.
    fn enter(self: *Differ, name: []const u8) LimitError!usize {
        const mark = self.path.items.len;
        try self.path.append(self.arena, '/');
        for (name) |b| switch (b) {
            '~' => try self.path.appendSlice(self.arena, "~0"),
            '/' => try self.path.appendSlice(self.arena, "~1"),
            else => try self.path.append(self.arena, b),
        };
        return mark;
    }

    fn enterElement(self: *Differ, i: usize) LimitError!usize {
        const mark = self.path.items.len;
        try self.path.print(self.arena, "/{d}", .{i});
        return mark;
    }
};

/// What a call may still do.
const Budget = struct {
    limits: core.Limits,
    items: usize = 0,
    worked: usize = 0,

    fn item(budget: *Budget, depth: usize) LimitError!void {
        if (depth > budget.limits.depth) return error.DepthLimit;
        if (budget.items >= budget.limits.items) return error.ItemLimit;
        budget.items += 1;
    }

    fn work(budget: *Budget, bytes: usize) LimitError!void {
        if (bytes > budget.limits.work - budget.worked) return error.WorkLimit;
        budget.worked += bytes;
    }

    /// Counts `value` and all in it, `depth` containers down.
    fn take(budget: *Budget, value: Value, depth: usize) LimitError!void {
        try budget.item(depth);
        switch (value) {
            .array => |items| for (items) |v| try budget.take(v, depth + 1),
            .object => |members| for (members) |m| try budget.take(m.value, depth + 1),
            .null_value, .boolean, .number, .string => {},
        }
    }
};

const Object = std.array_hash_map.String(Node);

/// A value being changed: as it was given, or a container of its own once
/// something in it changed, made of the given one's when first gone into.
const Node = union(enum) {
    value: Value,
    array: *std.ArrayList(Node),
    object: *Object,

    /// The value it is now. What was made of it stays, for no one to change.
    fn frozen(node: Node, arena: Allocator, budget: *Budget) LimitError!Value {
        switch (node) {
            .value => |value| return value,
            .array => |list| {
                try budget.work(list.items.len);
                const items = try arena.alloc(Value, list.items.len);
                for (items, list.items) |*item, child| item.* = try child.frozen(arena, budget);
                return .{ .array = items };
            },
            .object => |map| {
                try budget.work(map.count());
                const members = try arena.alloc(Member, map.count());
                for (members, map.keys(), map.values()) |*member, key, child| member.* = .{ .key = key, .value = try child.frozen(arena, budget) };
                return .{ .object = members };
            },
        }
    }

    /// Makes a container it holds as it was given one of its own.
    fn thaw(node: *Node, arena: Allocator, budget: *Budget) LimitError!void {
        if (node.* != .value) return;
        switch (node.value) {
            .array => |items| {
                try budget.work(items.len);
                const list = try arena.create(std.ArrayList(Node));
                list.* = try .initCapacity(arena, items.len);
                for (items) |item| list.appendAssumeCapacity(.{ .value = item });
                node.* = .{ .array = list };
            },
            .object => |members| {
                try budget.work(members.len);
                const map = try arena.create(Object);
                map.* = .empty;
                try map.ensureTotalCapacity(arena, members.len);
                for (members) |member| map.putAssumeCapacity(member.key, .{ .value = member.value });
                node.* = .{ .object = map };
            },
            .null_value, .boolean, .number, .string => {},
        }
    }
};

/// `path`, and how many containers what is at it is in.
fn placeOf(path: []const u8, budget: *Budget) ApplyError!struct { pointer: edit.Pointer, depth: usize } {
    try budget.work(path.len);
    const pointer = edit.Pointer.parse(path) catch return error.InvalidPointer;
    const depth = std.mem.countScalar(u8, path, '/');
    return if (depth > budget.limits.depth) error.DepthLimit else .{ .pointer = pointer, .depth = depth };
}

/// What `pointer` leads to, everything on the way made to change.
fn at(arena: Allocator, root: *Node, pointer: edit.Pointer, budget: *Budget) ApplyError!*Node {
    var rest = pointer;
    var node = root;
    while (rest.next()) |token| {
        try node.thaw(arena, budget);
        node = switch (node.*) {
            .value => return error.PathNotFound,
            .array => |list| blk: {
                const i = token.index() orelse return error.PathNotFound;
                if (i >= list.items.len) return error.PathNotFound;
                break :blk &list.items[i];
            },
            .object => |map| map.getPtr(try nameOf(arena, token)) orelse return error.PathNotFound,
        };
    }
    return node;
}

/// The token as the name it is.
fn nameOf(arena: Allocator, token: edit.Token) error{OutOfMemory}![]const u8 {
    if (std.mem.findScalar(u8, token.written, '~') == null) return token.written;
    return token.unescape(try arena.alloc(u8, token.written.len));
}

fn add(arena: Allocator, root: *Node, path: []const u8, node: Node, budget: *Budget) ApplyError!void {
    const place = try placeOf(path, budget);
    try budget.take(node.value, place.depth);
    const split = place.pointer.split() orelse {
        root.* = node;
        return;
    };
    const parent = try at(arena, root, split.parent, budget);
    try parent.thaw(arena, budget);
    switch (parent.*) {
        .value => return error.PathNotFound,
        .array => |list| {
            const i = if (split.last.isEnd()) list.items.len else split.last.index() orelse return error.PathNotFound;
            if (i > list.items.len) return error.PathNotFound;
            try budget.work(list.items.len - i);
            try list.insert(arena, i, node);
        },
        .object => |map| try map.put(arena, try nameOf(arena, split.last), node),
    }
}

fn remove(arena: Allocator, root: *Node, path: []const u8, budget: *Budget) ApplyError!Node {
    const pointer = (try placeOf(path, budget)).pointer;
    // The document is a value, and there is one always.
    const split = pointer.split() orelse return error.PathNotFound;
    const parent = try at(arena, root, split.parent, budget);
    try parent.thaw(arena, budget);
    switch (parent.*) {
        .value => return error.PathNotFound,
        .array => |list| {
            const i = split.last.index() orelse return error.PathNotFound;
            if (i >= list.items.len) return error.PathNotFound;
            try budget.work(list.items.len - i);
            return list.orderedRemove(i);
        },
        .object => |map| {
            const key = try nameOf(arena, split.last);
            const node = map.get(key) orelse return error.PathNotFound;
            try budget.work(map.count());
            _ = map.orderedRemove(key);
            return node;
        },
    }
}

/// Where each name of `members` is.
fn index(arena: Allocator, members: []const Member) error{OutOfMemory}!std.StringHashMapUnmanaged(usize) {
    var places: std.StringHashMapUnmanaged(usize) = .empty;
    try places.ensureTotalCapacity(arena, @intCast(members.len));
    for (members, 0..) |member, i| places.putAssumeCapacity(member.key, i);
    return places;
}

/// `json.Value.eql`, counted against `budget`, and in a time that follows the
/// two whatever order an object's members are in.
fn same(arena: Allocator, a: Value, b: Value, budget: *Budget) LimitError!bool {
    try budget.item(0);
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    switch (a) {
        .null_value, .boolean => return a.eql(b),
        .number, .string => |x| {
            const y = if (a == .number) b.number else b.string;
            try budget.work(x.len +| y.len);
            return a.eql(b);
        },
        .array => |x| {
            if (x.len != b.array.len) return false;
            for (x, b.array) |p, q| if (!try same(arena, p, q, budget)) return false;
            return true;
        },
        .object => |x| {
            const y = b.object;
            if (x.len != y.len) return false;
            var places: ?std.StringHashMapUnmanaged(usize) = null;
            for (x, 0..) |p, i| {
                try budget.work(p.key.len);
                const q = if (std.mem.eql(u8, p.key, y[i].key)) i else blk: {
                    if (places == null) places = try index(arena, y);
                    break :blk places.?.get(p.key) orelse return false;
                };
                if (!try same(arena, p.value, y[q].value, budget)) return false;
            }
            return true;
        },
    }
}
