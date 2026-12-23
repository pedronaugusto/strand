//! Maps held until they close and then written with their entries sorted by
//! their encoded keys: the deterministic profiles of the binary formats (CBOR,
//! MessagePack), which agree on this and on nothing else. An encoder opens a
//! frame for every container, marks where each item of a held map starts, and
//! closes the frame; everything written inside a held map goes to the
//! innermost one, so nested maps are sorted inside out.
const std = @import("std");
const core = @import("../core.zig");

/// How a closed map's entries are ordered.
pub const Order = enum {
    /// By the encoded keys' bytes.
    bytewise,
    /// Shorter encoded keys first, then by their bytes.
    length_first,
};

/// Where an entry's key and value start and the value ends, in the bytes held.
const Entry = struct { key: usize, value: usize, end: usize = 0 };
/// A map being held: where its part of the bytes and of the entries starts.
const Map = struct {
    from: usize,
    first: usize,
    /// Whether the next item written is a key.
    key_next: bool = true,
    /// Where the item after a prefix that belongs to it (a CBOR tag) starts.
    prefix_start: ?usize = null,
};
/// A container: a map held for sorting, or anything else, written where it stands.
const Frame = struct { map: ?Map = null };

pub const Error = error{ OutOfMemory, OutputLimit, DuplicateField, WorkLimit, CustomRejected };

/// The containers open, innermost last. The maps held share their storage, each one's part
/// after that of the map around it, and the next map takes it over: a document of many maps
/// allocates as its largest does.
pub const Stack = struct {
    allocator: std.mem.Allocator,
    frames: std.ArrayList(Frame) = .empty,
    /// How many of the frames are maps.
    maps: usize = 0,
    /// The encoded entries of the maps held, back to back.
    bytes: std.ArrayList(u8) = .empty,
    entries: std.ArrayList(Entry) = .empty,
    /// The entries of the map closed last, in their order.
    ordered: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *Stack) void {
        self.frames.deinit(self.allocator);
        self.bytes.deinit(self.allocator);
        self.entries.deinit(self.allocator);
        self.ordered.deinit(self.allocator);
        self.* = undefined;
    }
    /// Whether a map is held: everything inside it is written to `append`.
    pub fn holds(self: *const Stack) bool {
        return self.maps != 0;
    }
    /// Appends `data` to the innermost map held. A map's bytes are all
    /// written in the end: maps that hold more than the output left are
    /// refused while they are held.
    pub fn append(self: *Stack, data: []const u8, c: *const core.Context) Error!void {
        if (data.len > c.output_budget.remaining() -| self.bytes.items.len) return error.OutputLimit;
        try self.bytes.appendSlice(self.allocator, data);
    }
    /// The map on top, if the innermost container is one.
    fn top(self: *Stack) ?*Map {
        if (self.frames.items.len == 0) return null;
        return if (self.frames.items[self.frames.items.len - 1].map) |*m| m else null;
    }
    /// Before an item: in a held map, where its entry's key or value starts.
    pub fn item(self: *Stack) Error!void {
        const m = self.top() orelse return;
        const at = m.prefix_start orelse self.bytes.items.len;
        m.prefix_start = null;
        if (m.key_next) {
            try self.entries.append(self.allocator, .{ .key = at, .value = at });
        } else self.entries.items[self.entries.items.len - 1].value = at;
        m.key_next = !m.key_next;
    }
    /// Before a prefix that is part of the item after it, such as a tag: the
    /// item's entry starts here.
    pub fn prefix(self: *Stack) void {
        const m = self.top() orelse return;
        if (m.prefix_start == null) m.prefix_start = self.bytes.items.len;
    }
    /// A container opened: a map is held until it closes.
    pub fn open(self: *Stack, map: bool) Error!void {
        if (!map) return self.frames.append(self.allocator, .{});
        // What the last map outside every other held has been written.
        if (self.maps == 0) self.bytes.clearRetainingCapacity();
        try self.frames.append(self.allocator, .{ .map = .{ .from = self.bytes.items.len, .first = self.entries.items.len } });
        self.maps += 1;
    }
    /// The container closed. A map's entries are put in their order: where
    /// they stand if it is inside another, and otherwise handed over, for the
    /// caller to write before anything else is.
    pub fn close(self: *Stack, order: Order, c: *core.Context) Error!?[]const u8 {
        const f = self.frames.pop() orelse return error.CustomRejected;
        const m = f.map orelse return null;
        self.maps -= 1;
        const all = self.bytes.items;
        const entries = self.entries.items[m.first..];
        defer self.entries.shrinkRetainingCapacity(m.first);
        for (entries, 0..) |*e, i| e.end = if (i + 1 < entries.len) entries[i + 1].key else all.len;
        const Compare = struct {
            bytes: []const u8,
            length_first: bool,
            fn less(o: @This(), x: Entry, y: Entry) bool {
                const kx = o.bytes[x.key..x.value];
                const ky = o.bytes[y.key..y.value];
                if (o.length_first and kx.len != ky.len) return kx.len < ky.len;
                return std.mem.order(u8, kx, ky) == .lt;
            }
        };
        const part = all[m.from..];
        try c.chargeWork(part.len + entries.len * 8);
        std.mem.sort(Entry, entries, Compare{ .bytes = all, .length_first = order == .length_first }, Compare.less);
        var moved = false;
        for (entries[@min(1, entries.len)..], 0..) |e, i| {
            const prior = entries[i];
            if (std.mem.eql(u8, all[prior.key..prior.value], all[e.key..e.value])) return error.DuplicateField;
            if (prior.key > e.key) moved = true;
        }
        // Entries written in their order are where they belong.
        if (!moved) return if (self.maps == 0) part else null;
        self.ordered.clearRetainingCapacity();
        try self.ordered.ensureTotalCapacity(self.allocator, part.len);
        for (entries) |e| self.ordered.appendSliceAssumeCapacity(all[e.key..e.end]);
        if (self.maps == 0) return self.ordered.items;
        @memcpy(part, self.ordered.items);
        return null;
    }
};
