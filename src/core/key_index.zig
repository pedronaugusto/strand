//! Keys found by their hashes, however the hashes fall: a digital search tree, in which a key
//! goes below its map's first key by the bits of its hash, the lowest first. Two keys of
//! different hashes part within 64 steps, and two of one hash are compared, each comparison
//! charged as work by the bytes it looks at. So a key costs those steps at most, or what the
//! work limit allows: input cannot choose keys that make it cost more, as it can where a hash
//! table's slots are probed.
const std = @import("std");
const Context = @import("context.zig").Context;

/// No key.
pub const none = std.math.maxInt(u32);

/// What a key is held with: its hash, and the keys below it by the next bit of theirs.
pub const Link = struct {
    hash: u64 = 0,
    below: [2]u32 = @splat(none),
};

/// Where a key is, or the place it takes: below key `at`, on `side`.
pub const Place = union(enum) {
    found: u32,
    free: struct { at: u32, side: u1 },
};

/// The place of a key whose hash is `hash` among those from `root`, the first key of its map.
/// `keys.link(i)` is key `i`'s `Link`, and `keys.same(i)` whether key `i` is the key looked
/// for, which charges the comparison: it is asked of keys of one hash alone.
pub fn find(keys: anytype, root: u32, hash: u64) error{WorkLimit}!Place {
    var at = root;
    var bits = hash;
    while (true) {
        const link: Link = keys.link(at);
        if (link.hash == hash and try keys.same(at)) return .{ .found = at };
        const side: u1 = @truncate(bits);
        bits >>= 1;
        const below = link.below[side];
        if (below == none) return .{ .free = .{ .at = at, .side = side } };
        at = below;
    }
}

/// Names, each with its `Value`, that a reader looks for among those before: the slices are
/// the caller's, and outlive the names.
pub fn Names(comptime Value: type) type {
    return struct {
        const Self = @This();
        const Entry = struct { link: Link, name: []const u8, value: Value };

        entries: std.ArrayList(Entry) = .empty,

        pub fn deinit(names: *Self, allocator: std.mem.Allocator) void {
            names.entries.deinit(allocator);
        }
        pub fn count(names: *const Self) usize {
            return names.entries.items.len;
        }
        pub fn clear(names: *Self) void {
            names.entries.clearRetainingCapacity();
        }

        /// The value of `name`, if it is held.
        pub fn get(names: *const Self, c: *Context, name: []const u8) error{WorkLimit}!?Value {
            if (names.entries.items.len == 0) return null;
            const sought: Sought = .{ .names = names, .c = c, .name = name };
            return switch (try find(sought, 0, std.hash.Wyhash.hash(0, name))) {
                .found => |i| names.entries.items[i].value,
                .free => null,
            };
        }

        /// Holds `name` with `value`, or, where it is held already, changes nothing and
        /// returns the value it has.
        pub fn add(names: *Self, allocator: std.mem.Allocator, c: *Context, name: []const u8, value: Value) error{ WorkLimit, ItemLimit, OutOfMemory }!?*Value {
            const i = std.math.cast(u32, names.entries.items.len) orelse return error.ItemLimit;
            if (i == none) return error.ItemLimit;
            const hash = std.hash.Wyhash.hash(0, name);
            const entry: Entry = .{ .link = .{ .hash = hash }, .name = name, .value = value };
            if (i == 0) {
                try names.entries.append(allocator, entry);
                return null;
            }
            const sought: Sought = .{ .names = names, .c = c, .name = name };
            switch (try find(sought, 0, hash)) {
                .found => |held| return &names.entries.items[held].value,
                .free => |place| {
                    try names.entries.append(allocator, entry);
                    names.entries.items[place.at].link.below[place.side] = i;
                    return null;
                },
            }
        }

        const Sought = struct {
            names: *const Self,
            c: *Context,
            name: []const u8,

            fn link(sought: Sought, i: u32) Link {
                return sought.names.entries.items[i].link;
            }
            fn same(sought: Sought, i: u32) error{WorkLimit}!bool {
                const name = sought.names.entries.items[i].name;
                try sought.c.chargeWork(@min(name.len, sought.name.len) + 1);
                return std.mem.eql(u8, name, sought.name);
            }
        };
    };
}

/// How many names a map has before they are found by their hashes: fewer are compared one by
/// one, which costs less than hashing them.
pub const few = 16;

/// The names of the maps a reader has open, one map's after another's, each map's told apart.
/// The slices are the caller's, and outlive the map. The first `held` are held inline.
pub const OpenNames = struct {
    names: [held][]const u8,
    /// Set for a map's names once it has more than `few`, all of them at once.
    links: [held]Link,
    more: std.ArrayList(Entry),
    count: usize,

    const held = 128;
    const Entry = struct { name: []const u8, link: Link };

    /// Starts `open` where it lies: its arrays are kilobytes a struct literal would build
    /// elsewhere and copy.
    pub fn init(open: *OpenNames) void {
        open.more = .empty;
        open.count = 0;
    }
    pub fn deinit(open: *OpenNames, allocator: std.mem.Allocator) void {
        open.more.deinit(allocator);
        open.* = undefined;
    }
    /// How many names are held: what a map opened now passes to `add` as `from`, and to
    /// `reset` when it ends.
    pub fn mark(open: *const OpenNames) usize {
        return open.count;
    }
    /// Forgets the names from `to` on: the mark a map took when it opened.
    pub fn reset(open: *OpenNames, to: usize) void {
        open.count = to;
        open.more.shrinkRetainingCapacity(to - @min(to, held));
    }

    /// Holds `name` for the map whose names start at `from`: `error.DuplicateField` when that
    /// map holds it already. `spelling.same(a, b)` is whether two names are one, and
    /// `spelling.hash(name)` a hash that names which are one share.
    pub fn add(open: *OpenNames, allocator: std.mem.Allocator, c: *Context, from: usize, name: []const u8, spelling: anytype) error{ WorkLimit, ItemLimit, DuplicateField, OutOfMemory }!void {
        const before = open.count - from;
        if (before < few) {
            for (from..open.count) |i| {
                const prior = open.at(i);
                try c.chargeWork(@max(name.len, prior.len));
                if (spelling.same(name, prior)) return error.DuplicateField;
            }
            return open.keep(allocator, name, undefined);
        }
        if (open.count >= none) return error.ItemLimit;
        const root: u32 = @intCast(from); // safe: at most `count`, which is below `none`
        if (before == few) for (from..open.count) |i| {
            const prior = open.at(i);
            try c.chargeWork(prior.len + 1);
            open.linkOf(i).* = .{ .hash = spelling.hash(prior) };
            if (i != from) try open.place(c, root, i, prior, open.linkOf(i).hash, spelling);
        };
        try c.chargeWork(name.len + 1);
        const hash = spelling.hash(name);
        // Its place names it by its position, so there is room for it before it has one.
        if (open.count >= held) try open.more.ensureUnusedCapacity(allocator, 1);
        try open.place(c, root, open.count, name, hash, spelling);
        try open.keep(allocator, name, .{ .hash = hash });
    }

    /// Puts name `i` below the one it goes under, among those of the map from `root`.
    fn place(open: *OpenNames, c: *Context, root: u32, i: usize, name: []const u8, hash: u64, spelling: anytype) error{ WorkLimit, DuplicateField }!void {
        const sought: Sought(@TypeOf(spelling)) = .{ .open = open, .c = c, .name = name, .spelling = spelling };
        switch (try find(sought, root, hash)) {
            .found => return error.DuplicateField,
            .free => |free| open.linkOf(free.at).below[free.side] = @intCast(i), // safe: at most `count`, which is below `none`
        }
    }
    fn keep(open: *OpenNames, allocator: std.mem.Allocator, name: []const u8, link: Link) error{OutOfMemory}!void {
        if (open.count < held) {
            open.names[open.count] = name;
            open.links[open.count] = link;
        } else try open.more.append(allocator, .{ .name = name, .link = link });
        open.count += 1;
    }
    fn at(open: *const OpenNames, i: usize) []const u8 {
        return if (i < held) open.names[i] else open.more.items[i - held].name;
    }
    fn linkOf(open: *OpenNames, i: usize) *Link {
        return if (i < held) &open.links[i] else &open.more.items[i - held].link;
    }
    fn Sought(comptime Spelling: type) type {
        return struct {
            open: *OpenNames,
            c: *Context,
            name: []const u8,
            spelling: Spelling,

            pub fn link(sought: @This(), i: u32) Link {
                return sought.open.linkOf(i).*;
            }
            pub fn same(sought: @This(), i: u32) error{WorkLimit}!bool {
                const prior = sought.open.at(i);
                try sought.c.chargeWork(@max(prior.len, sought.name.len) + 1);
                return sought.spelling.same(sought.name, prior);
            }
        };
    }
};
/// Names that are one where their bytes are the same.
pub const Bytes = struct {
    pub fn hash(_: Bytes, name: []const u8) u64 {
        return std.hash.Wyhash.hash(0, name);
    }
    pub fn same(_: Bytes, a: []const u8, b: []const u8) bool {
        return std.mem.eql(u8, a, b);
    }
};

test "the names of open maps are told apart, each map's its own, across few and many" {
    const gpa = std.testing.allocator;
    var c: Context = .init(gpa, .{}, .borrowed);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var names: [300][]const u8 = undefined;
    for (&names, 0..) |*name, i| name.* = try arena.allocator().print("{d}", .{i});
    var open: OpenNames = undefined;
    open.init();
    defer open.deinit(gpa);
    // A map of each size inside one of each size: past `few`, and past what is held inline.
    for ([_]usize{ 0, 1, few - 1, few, few + 1, 120, 140 }) |outer| {
        const from = open.mark();
        for (names[0..outer]) |name| try open.add(gpa, &c, from, name, Bytes{});
        for ([_]usize{ 1, few, few + 1, 200 }) |inner| {
            const start = open.mark();
            for (names[0..inner]) |name| try open.add(gpa, &c, start, name, Bytes{});
            for (names[0..inner]) |name| try std.testing.expectError(error.DuplicateField, open.add(gpa, &c, start, name, Bytes{}));
            open.reset(start);
        }
        for (names[outer..]) |name| try open.add(gpa, &c, from, name, Bytes{});
        for (names) |name| try std.testing.expectError(error.DuplicateField, open.add(gpa, &c, from, name, Bytes{}));
        open.reset(from);
    }
}

test "names held, found again and told apart, however many" {
    const gpa = std.testing.allocator;
    var c: Context = .init(gpa, .{}, .borrowed);
    var names: Names(usize) = .{};
    defer names.deinit(gpa);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try std.testing.expectEqual(null, try names.get(&c, "0"));
    for (0..2000) |i| {
        const name = try arena.allocator().print("{d}", .{i});
        try std.testing.expectEqual(null, try names.add(gpa, &c, name, i));
    }
    try std.testing.expectEqual(2000, names.count());
    const held = (try names.add(gpa, &c, "1999", 7)).?;
    try std.testing.expectEqual(1999, held.*);
    held.* = 5;
    try std.testing.expectEqual(5, (try names.get(&c, "1999")).?);
    try std.testing.expectEqual(1234, (try names.get(&c, "1234")).?);
    try std.testing.expectEqual(null, try names.get(&c, "2000"));
    names.clear();
    try std.testing.expectEqual(null, try names.get(&c, "1234"));
}

test "keys whose hashes share their low bits part within 64 steps" {
    const gpa = std.testing.allocator;
    const Tree = struct {
        links: std.ArrayList(Link) = .empty,
        steps: usize = 0,
        fn link(tree: *@This(), i: u32) Link {
            tree.steps += 1;
            return tree.links.items[i];
        }
        fn same(_: *@This(), _: u32) error{WorkLimit}!bool {
            return true;
        }
    };
    var tree: Tree = .{};
    defer tree.links.deinit(gpa);
    for (0..4096) |i| {
        const hash = @as(u64, i) << 52;
        try tree.links.append(gpa, .{ .hash = hash });
        if (i == 0) continue;
        tree.steps = 0;
        const place = (try find(&tree, 0, hash)).free;
        try std.testing.expect(tree.steps <= 64);
        tree.links.items[place.at].below[place.side] = @intCast(i);
    }
    try std.testing.expectEqual(Place{ .found = 4095 }, try find(&tree, 0, @as(u64, 4095) << 52));
}
