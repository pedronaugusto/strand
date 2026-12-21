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

test "names held, found again and told apart, however many" {
    const gpa = std.testing.allocator;
    var c: Context = .init(gpa, .{}, .borrowed);
    var names: Names(usize) = .{};
    defer names.deinit(gpa);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try std.testing.expectEqual(null, try names.get(&c, "0"));
    for (0..2000) |i| {
        const name = try std.fmt.allocPrint(arena.allocator(), "{d}", .{i});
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
