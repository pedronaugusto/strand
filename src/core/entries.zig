//! The entries of a map: found by their keys, and put over those of another.
const std = @import("std");
const aegis = @import("aegis");
const ctx = @import("context.zig");
const model = @import("model.zig");
const containers = @import("containers.zig");
const descriptor = @import("descriptor.zig");
const key_index = @import("key_index.zig");

/// `name` held in `names` with `value`, its hash charged; what it has where it is there already.
pub fn indexed(comptime V: type, names: *key_index.Names(V), c: *ctx.Context, name: []const u8, value: V) ctx.DecodeError!?*V {
    try c.chargeWork(name.len + 1);
    return names.add(c.allocator(), c, name, value) catch |err| switch (err) {
        error.OutOfMemory => if (c.allocation_limited) error.AllocationLimit else error.OutOfMemory,
        else => |e| e,
    };
}

/// Where the first entry of each text key is, for the first `count` entries.
pub const Index = struct {
    names: key_index.Names(usize) = .{},
    count: usize = 0,

    pub fn deinit(index: *Index, c: *ctx.Context) void {
        index.names.deinit(c.allocator());
    }
};

/// Which of `entries` has the key `key`, the first where several do, each comparison charged:
/// text keys past the first few are found by their hashes, in `index`.
pub fn find(comptime K: type, comptime V: type, c: *ctx.Context, entries: []const model.Pair(K, V), key: K, index: *Index) ctx.DecodeError!?usize {
    if (comptime K == []const u8) if (entries.len > key_index.few) {
        while (index.count < entries.len) : (index.count += 1) {
            // Of entries read with one key, the first is the one found.
            _ = try indexed(usize, &index.names, c, entries[index.count].key, index.count);
        }
        try c.chargeWork(key.len + 1);
        return index.names.get(c, key);
    };
    for (entries, 0..) |*entry, i| {
        try c.chargeWork(if (comptime @typeInfo(K) == .pointer and @typeInfo(K).pointer.size == .slice) @min(key.len, entry.key.len) + 1 else 1);
        if (descriptor.same(K, entry.key, key)) return i;
    }
    return null;
}

/// Where the value of a key goes in a map read over another (`Over`).
pub fn Place(comptime V: type) type {
    return struct {
        /// Whether the input named the key before.
        again: bool,
        /// What the map underneath has for the key.
        prior: ?V,
        /// The caller's to write, unless `again` and it keeps what is there,
        /// before another key is asked for.
        value: *V,
    };
}

/// A map being read over one that is left as it is: `Pairs`, or one of std's.
pub fn Over(comptime T: type) type {
    return if (containers.map(T) != null) Std(T) else Listed(T);
}

/// One of std's maps: every key once, `base`'s where they were.
fn Std(comptime T: type) type {
    const m = containers.map(T).?;
    return struct {
        entries: T = .empty,
        /// The keys the input named, each with what `base` has for it.
        named: Named = .empty,

        const Named = containers.With(T, ?m.Value);
        const Self = @This();
        pub fn init(c: *ctx.Context, base: T) ctx.DecodeError!Self {
            var self: Self = .{};
            if (base.count() != 0) try containers.reserve(T, &self.entries, c, base.count());
            var each = base.iterator();
            while (each.next()) |entry| {
                const slot = try containers.place(T, &self.entries, c, entry.key_ptr.*);
                slot.value_ptr.* = entry.value_ptr.*;
            }
            return self;
        }
        pub fn deinit(self: *Self, c: *ctx.Context) void {
            self.named.deinit(c.allocator());
        }
        /// The place of `key` among no more than `most` entries. A key has one,
        /// `unique` or not.
        pub fn at(self: *Self, c: *ctx.Context, key: m.Key, most: usize, unique: bool) ctx.DecodeError!Place(m.Value) {
            _ = unique;
            const named = try containers.place(Named, &self.named, c, key);
            const slot = try containers.place(T, &self.entries, c, key);
            if (!slot.found_existing) {
                if (self.entries.count() > most) return error.LengthLimit;
                if (self.entries.count() > c.limits.container_items) return error.ItemLimit;
            }
            if (!named.found_existing) named.value_ptr.* = if (slot.found_existing) slot.value_ptr.* else null;
            return .{ .again = named.found_existing, .prior = named.value_ptr.*, .value = slot.value_ptr };
        }
        pub fn whole(self: *Self, c: *ctx.Context) ctx.DecodeError!T {
            _ = c;
            return self.entries;
        }
    };
}

/// `Pairs`: `base`'s entries where they were, each new one after them. A key
/// `base` has more than once is had as often as the input names it.
fn Listed(comptime T: type) type {
    const P = @typeInfo(@FieldType(T, "items")).pointer.child;
    const K = @FieldType(P, "key");
    const V = @FieldType(P, "value");
    return struct {
        base: []const P,
        entries: []P,
        len: usize,
        /// Which of `base`'s entries the input named.
        named: []bool,
        in_base: Index = .{},
        in_added: Index = .{},

        const Self = @This();
        pub fn init(c: *ctx.Context, base: T) ctx.DecodeError!Self {
            const entries = try c.alloc(P, base.items.len);
            const named = try c.alloc(bool, base.items.len);
            try c.chargeWork(base.items.len);
            @memcpy(entries, base.items);
            @memset(named, false);
            return .{ .base = base.items, .entries = entries, .len = entries.len, .named = named };
        }
        pub fn deinit(self: *Self, c: *ctx.Context) void {
            self.in_base.deinit(c);
            self.in_added.deinit(c);
        }
        /// The place of `key` among no more than `most` entries: with `unique`
        /// the one it has, else one for each time it is named.
        pub fn at(self: *Self, c: *ctx.Context, key: K, most: usize, unique: bool) ctx.DecodeError!Place(V) {
            const under = try find(K, V, c, self.base, key, &self.in_base);
            const prior: ?V = if (under) |i| self.base[i].value else null;
            var again = false;
            if (under) |i| {
                again = self.named[i];
                self.named[i] = true;
                if (!again or unique) return .{ .again = again, .prior = prior, .value = &self.entries[i].value };
            } else if (unique) if (try find(K, V, c, self.entries[self.base.len..self.len], key, &self.in_added)) |i| {
                return .{ .again = true, .prior = null, .value = &self.entries[self.base.len + i].value };
            };
            if (self.len >= most) return error.LengthLimit;
            if (self.len >= c.limits.container_items) return error.ItemLimit;
            if (self.len == self.entries.len) {
                const grown = try c.alloc(P, try ctx.Context.grownCapacity(self.len, @min(most, c.limits.container_items)));
                try c.chargeWork(self.len);
                @memcpy(grown[0..self.len], self.entries[0..self.len]);
                self.entries = grown;
            }
            const entry = &self.entries[self.len];
            entry.key = key;
            self.len += 1;
            return .{ .again = again, .prior = prior, .value = &entry.value };
        }
        /// Every entry but those of `base` whose key an earlier one of it has
        /// and the input named.
        pub fn whole(self: *Self, c: *ctx.Context) ctx.DecodeError!T {
            aegis.assert.invariant(self.base.len <= self.len, "the entries of a map read over another are the other's first");
            const entries = self.entries[0..self.len];
            if (std.mem.findScalar(bool, self.named, true) == null) return .{ .items = entries };
            const kept = try c.alloc(P, entries.len);
            var n: usize = 0;
            for (entries, 0..) |entry, i| {
                if (i < self.base.len) {
                    const first = try find(K, V, c, self.base, entry.key, &self.in_base) orelse i;
                    if (first != i and self.named[first]) continue;
                }
                kept[n] = entry;
                n += 1;
            }
            return .{ .items = kept[0..n] };
        }
    };
}
