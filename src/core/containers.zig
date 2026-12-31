//! std's hash maps as maps of the core's: recognized by being the type std
//! makes of a key, a value and a context, and filled and searched through its
//! public functions, each comparison of keys charged.
//!
//! std's hashes have no seed, so input can choose keys that fall together. In
//! a `HashMapUnmanaged` the keys stepped over are charged too, so the work
//! limit ends such a document. An `array_hash_map` whose keys are text steps
//! over keys of other hashes without saying so: what bounds it is how many
//! entries the limits admit. `Pairs` has no such keys.
const std = @import("std");
const ctx = @import("context.zig");

pub const Map = struct {
    Key: type,
    Value: type,
    Context: type,
    /// Whether it keeps its entries in the order they were put in.
    ordered: bool,
};

/// What `T` maps, where it is one of std's unmanaged hash maps with a context
/// that has no state, or null.
pub fn map(comptime T: type) ?Map {
    if (!declares(T, "getOrPutContext")) return null;
    const info = @typeInfo(@TypeOf(T.getOrPutContext));
    if (info != .@"fn" or info.@"fn".param_types.len != 4) return null;
    const C = info.@"fn".param_types[3] orelse return null;
    if (@sizeOf(C) != 0) return null;
    const K = @FieldType(T.KV, "key");
    const V = @FieldType(T.KV, "value");
    if (T.Hash == u64) {
        if (T != std.HashMapUnmanaged(K, V, C, std.hash_map.default_max_load_percentage)) return null;
        return .{ .Key = K, .Value = V, .Context = C, .ordered = false };
    }
    if (T != std.array_hash_map.Custom(K, V, C, T.Hash != void)) return null;
    return .{ .Key = K, .Value = V, .Context = C, .ordered = true };
}
/// The map `T` is, its values of `V`.
pub fn With(comptime T: type, comptime V: type) type {
    const m = map(T).?;
    if (m.ordered) return std.array_hash_map.Custom(m.Key, V, m.Context, T.Hash != void);
    return std.HashMapUnmanaged(m.Key, V, m.Context, std.hash_map.default_max_load_percentage);
}
/// Whether `T` is one of std's hash maps that hold their allocator.
pub fn managed(comptime T: type) bool {
    return declares(T, "Unmanaged") and @hasDecl(T, "getOrPut");
}
/// Whether `T` declares `name` beside what each of std's hash maps does.
fn declares(comptime T: type, comptime name: []const u8) bool {
    if (@typeInfo(T) != .@"struct") return false;
    for ([_][]const u8{ name, "KV", "Hash" }) |n| if (!@hasDecl(T, n)) return false;
    if (@TypeOf(T.KV) != type or @TypeOf(T.Hash) != type or @typeInfo(T.KV) != .@"struct") return false;
    return @hasField(T.KV, "key") and @hasField(T.KV, "value");
}

/// The most entries a map is given: a `HashMapUnmanaged` counts its slots in a
/// `u32`, and std stops the program past what that holds.
const most = 1 << 30;

/// Makes room for `n` entries more, or for as many as a map holds.
pub fn reserve(comptime T: type, into: *T, c: *ctx.Context, n: usize) error{ AllocationLimit, OutOfMemory }!void {
    const held: usize = into.count();
    // safe: `most` fits the `u32` one of the two maps counts in.
    const total = @min(held +| n, most);
    into.ensureTotalCapacityContext(c.allocator(), @intCast(total), stateless(T)) catch return refused(c);
}

/// The place of `key`: `found_existing`, its value there; otherwise the key is
/// put there and its value is the caller's to write before anything else is
/// asked of the map.
pub fn place(comptime T: type, into: *T, c: *ctx.Context, key: map(T).?.Key) error{ ItemLimit, WorkLimit, AllocationLimit, OutOfMemory }!T.GetOrPutResult {
    if (into.count() >= most) return error.ItemLimit;
    try c.chargeWork(size(key) + 1);
    var spent = false;
    const slot = into.getOrPutContextAdapted(c.allocator(), key, Charged(T){ .c = c, .spent = &spent }, stateless(T)) catch return refused(c);
    if (spent) return error.WorkLimit;
    if (!slot.found_existing) slot.key_ptr.* = key;
    try c.chargeWork(stepped(T, into, key, slot.key_ptr));
    return slot;
}

/// The value of `key`, or null.
pub fn get(comptime T: type, from: T, key: map(T).?.Key) ?map(T).?.Value {
    return from.getContext(key, stateless(T));
}

/// How many bytes of a key a hash or a comparison looks at.
pub fn size(key: anytype) usize {
    const K = @TypeOf(key);
    return if (comptime @typeInfo(K) == .pointer and @typeInfo(K).pointer.size == .slice) key.len *| @sizeOf(@typeInfo(K).pointer.child) else @sizeOf(K);
}

fn stateless(comptime T: type) map(T).?.Context {
    return undefined; // a context of no size has nothing in it to read
}
fn refused(c: *const ctx.Context) error{ AllocationLimit, OutOfMemory } {
    return if (c.allocation_limited) error.AllocationLimit else error.OutOfMemory;
}

/// How many slots lie between the one a key's hash names and the one it took:
/// each was looked at on the way.
fn stepped(comptime T: type, held: *const T, key: map(T).?.Key, at: *const map(T).?.Key) usize {
    const K = map(T).?.Key;
    if (comptime map(T).?.ordered or @sizeOf(K) == 0) return 0;
    const slots = held.keyIterator();
    const index = (@intFromPtr(at) - @intFromPtr(slots.items)) / @sizeOf(K);
    const mask: usize = slots.len - 1; // a power of two, not 0 where a key is held
    const home: usize = @truncate(stateless(T).hash(key) & mask);
    return (index -% home) & mask;
}

/// A map's context with each comparison charged. One past the work limit says
/// the keys are the same, which ends the search, and marks it spent.
fn Charged(comptime T: type) type {
    const m = map(T).?;
    return struct {
        c: *ctx.Context,
        spent: *bool,

        const Self = @This();
        pub fn hash(_: Self, key: m.Key) if (m.ordered) u32 else u64 {
            return stateless(T).hash(key);
        }
        pub const eql = if (m.ordered) eqlAt else eqlPair;

        fn eqlPair(self: Self, a: m.Key, b: m.Key) bool {
            return self.charge(a, b) orelse stateless(T).eql(a, b);
        }
        fn eqlAt(self: Self, a: m.Key, b: m.Key, index: usize) bool {
            return self.charge(a, b) orelse stateless(T).eql(a, b, index);
        }
        fn charge(self: Self, a: m.Key, b: m.Key) ?bool {
            self.c.chargeWork(@min(size(a), size(b)) + 1) catch {
                self.spent.* = true;
                return true;
            };
            return null;
        }
    };
}
