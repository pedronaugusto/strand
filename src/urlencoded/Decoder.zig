//! A form (application/x-www-form-urlencoded, WHATWG URL section 5) as core
//! events. The input is a flat list of `name=value` pairs; the names'
//! bracketed paths (`user[name]`, `tags[]`) make it a tree, which is read as
//! the type asks: the pairs that share a path are one record or sequence,
//! wherever they stand in the list. Every value is text until the type asks
//! for something else: a number in JSON's spelling, `true` or `false`, the
//! raw bytes.
//!
//! The pairs are read once into the operation's arena, and those that share a
//! path are linked in input order; a record or sequence is then read by going
//! through its own, each pair taken once. A name
//! repeated where one value belongs is a duplicate field, which the core
//! refuses unless told otherwise.
const std = @import("std");
const limit = @import("../core/limit.zig");
const core = @import("../core.zig");
const text = @import("text.zig");
const numbers = @import("../json/number.zig");
const key_index = @import("../core/key_index.zig");
pub const Format = enum { urlencoded };
pub const Error = core.DecodeError;
pub const capabilities: core.Capabilities = .{
    .map_keys = .text_only,
    .variant_record = true,
    .unicode_scalar = false,
    .named_shapes = false,
    .nonfinite_floats = false,
    .scalar_roots = false,
    .max_integer_bits = std.math.maxInt(usize),
    .utf8_text = true,
};

/// A number is spelled as JSON spells one.
pub fn parseInteger(comptime T: type, lexeme: []const u8, c: *core.Context) core.DecodeError!T {
    if (!numbers.valid(lexeme)) return error.UnexpectedType;
    return numbers.integer(T, lexeme, c);
}
pub fn parseFloat(comptime T: type, lexeme: []const u8, exact: bool, c: *core.Context) core.DecodeError!T {
    if (!numbers.valid(lexeme)) return error.UnexpectedType;
    return numbers.floating(T, lexeme, exact, c);
}

const Pair = struct {
    /// The name, decoded.
    name: []const u8,
    lifetime: core.Lifetime,
    /// The value as it is written.
    value: []const u8,
    /// Where the pair starts in the input.
    at: usize,
    /// How many segments the name's path has.
    depth: usize,
    /// Where its links to later pairs start; see `linked`.
    steps: usize = 0,
    taken: bool = false,
};
const Kind = enum { record, sequence };
const Frame = struct {
    kind: Kind,
    /// How many segments the path the frame reads has. The root's has none.
    depth: usize,
    /// The pair of that path the next member is looked for from.
    cursor: usize,
    /// A record's member whose key was read, and whose value is next.
    member: ?usize = null,
};

input: []const u8,
pairs: ?[]Pair,
later: ?[]const u32,
frames: std.ArrayList(Frame),
allocator: std.mem.Allocator,
root_done: bool,
/// The pair read last, for a failure's place.
current: usize,
const Self = @This();

/// Starts `self` over `bytes`, which the caller has charged to `c.input`.
pub fn init(self: *Self, c: *core.Context, bytes: []const u8) void {
    self.* = .{ .input = bytes, .pairs = null, .later = null, .frames = .empty, .allocator = c.allocator(), .root_done = false, .current = 0 };
}
pub fn deinit(self: *Self) void {
    self.frames.deinit(self.allocator);
    self.* = undefined;
}
/// Where the pair being read starts.
pub fn offset(self: *const Self) usize {
    return self.current;
}
pub fn raw(_: *const Self, _: usize, _: usize) core.Span {
    @compileError("a union that is untagged, or tagged inside its record, is read twice, which a form's flat pairs cannot be: declare a data codec");
}
pub fn replay(_: *const Self, _: *Self, _: usize, _: usize) void {
    @compileError("a union that is untagged, or tagged inside its record, is read twice, which a form's flat pairs cannot be: declare a data codec");
}

fn failure(c: *core.Context, err: anyerror) Error {
    return switch (err) {
        error.OutOfMemory => if (c.allocation_limited) error.AllocationLimit else error.OutOfMemory,
        error.AllocationLimit => error.AllocationLimit,
        else => error.SyntaxError,
    };
}

/// Splits the input into its pairs, once. Empty pairs (`a=1&&b=2`) are none.
fn load(self: *Self, c: *core.Context) Error![]Pair {
    if (self.pairs) |pairs| return pairs;
    const most = std.mem.countScalar(u8, self.input, '&') + 1;
    try c.chargeWork(self.input.len);
    const pairs = c.alloc(Pair, @min(most, self.input.len)) catch |err| return failure(c, err);
    var n: usize = 0;
    var at: usize = 0;
    while (at < self.input.len) {
        const end = std.mem.findScalarPos(u8, self.input, at, '&') orelse self.input.len;
        defer at = end + 1;
        if (end == at) continue;
        self.current = at;
        const whole = self.input[at..end];
        const equals = std.mem.findScalar(u8, whole, '=') orelse whole.len;
        const name = try self.decoded(c, whole[0..equals], true);
        if (!std.unicode.utf8ValidateSlice(name.bytes)) return error.InvalidUtf8;
        if (!text.validName(name.bytes)) return error.SyntaxError;
        if (n >= c.limits.container_items) return error.ItemLimit;
        pairs[n] = .{
            .name = name.bytes,
            .lifetime = name.lifetime,
            .value = if (equals == whole.len) "" else whole[equals + 1 ..],
            .at = at,
            .depth = text.segments(name.bytes),
        };
        n += 1;
    }
    self.pairs = pairs[0..n];
    return pairs[0..n];
}

/// `raw` decoded: borrowed when decoding changes nothing, else in the arena.
fn decoded(_: *Self, c: *core.Context, raw_bytes: []const u8, is_key: bool) Error!core.Span {
    const d = text.decodedLength(raw_bytes) catch return error.SyntaxError;
    try c.span(d.len, is_key);
    try c.chargeWork(raw_bytes.len);
    if (!d.changes) return .{ .bytes = raw_bytes, .lifetime = .borrowed };
    const out = c.alloc(u8, d.len) catch |err| return failure(c, err);
    text.decode(raw_bytes, out);
    return .{ .bytes = out, .lifetime = .owned };
}

fn frame(self: *Self) *Frame {
    return &self.frames.items[self.frames.items.len - 1];
}

/// The pairs that share a path, linked: `later[p.steps + n]` is the pair after
/// `p` whose name begins with the first `n + 1` segments of `p`'s, or
/// `key_index.none`. Found once, when the first record or sequence inside the
/// root is read, so each is then read by going through its own pairs. A form
/// of plain names never asks for them.
fn linked(self: *Self, c: *core.Context) Error![]const u32 {
    if (self.later) |later| return later;
    const pairs = self.pairs.?;
    if (pairs.len >= key_index.none) return error.ItemLimit;
    var steps: usize = 0;
    for (pairs) |*p| {
        p.steps = steps;
        // No frame is deeper than the depth limit lets one be.
        steps += @min(p.depth, c.limits.depth);
    }
    const later = c.alloc(u32, steps) catch |err| return failure(c, err);
    @memset(later, key_index.none);
    var paths: Paths = .{ .c = c };
    defer paths.nodes.deinit(self.allocator);
    for (pairs, 0..) |p, i| {
        var parent: u32 = key_index.none;
        var names = text.segmentsOf(p.name);
        for (0..@min(p.depth, c.limits.depth)) |n| {
            const name = names.next().?;
            const last: u32 = @intCast(i); // safe: below `key_index.none`, checked above
            const at = paths.at(self.allocator, parent, name, last) catch |err| return switch (err) {
                error.WorkLimit => error.WorkLimit,
                error.ItemLimit => error.ItemLimit,
                error.OutOfMemory => failure(c, err),
            };
            const node = &paths.nodes.items[at];
            if (node.last != last) {
                later[pairs[node.last].steps + n] = last;
                node.last = last;
            }
            parent = at;
        }
    }
    self.later = later;
    return later;
}

/// Every path the names have, found by the path before it and its last segment.
const Paths = struct {
    c: *core.Context,
    nodes: std.ArrayList(Node) = .empty,

    const Node = struct {
        link: key_index.Link,
        parent: u32,
        name: []const u8,
        /// The last pair met whose name begins with the path.
        last: u32,
    };
    const Sought = struct {
        paths: *const Paths,
        parent: u32,
        name: []const u8,

        pub fn link(sought: Sought, i: u32) key_index.Link {
            return sought.paths.nodes.items[i].link;
        }
        pub fn same(sought: Sought, i: u32) error{WorkLimit}!bool {
            const node = &sought.paths.nodes.items[i];
            try sought.paths.c.chargeWork(@min(node.name.len, sought.name.len) + 1);
            return node.parent == sought.parent and std.mem.eql(u8, node.name, sought.name);
        }
    };

    /// The path `name` under `parent`, held from here on with pair `last` when it is new.
    fn at(paths: *Paths, allocator: std.mem.Allocator, parent: u32, name: []const u8, last: u32) error{ WorkLimit, ItemLimit, OutOfMemory }!u32 {
        try paths.c.chargeWork(name.len + 1);
        const hash = std.hash.Wyhash.hash(parent, name);
        const i = std.math.cast(u32, paths.nodes.items.len) orelse return error.ItemLimit;
        if (i == key_index.none) return error.ItemLimit;
        const node: Node = .{ .link = .{ .hash = hash }, .parent = parent, .name = name, .last = last };
        if (i == 0) {
            try paths.nodes.append(allocator, node);
            return i;
        }
        const sought: Sought = .{ .paths = paths, .parent = parent, .name = name };
        switch (try key_index.find(sought, 0, hash)) {
            .found => |held| return held,
            .free => |place| {
                try paths.nodes.append(allocator, node);
                paths.nodes.items[place.at].link.below[place.side] = i;
                return i;
            },
        }
    }
};

/// The pair after `i` among the frame's, or the number of pairs.
fn after(self: *const Self, f: Frame, i: usize) usize {
    const pairs = self.pairs.?;
    if (f.depth == 0) return i + 1;
    const later = self.later.?[pairs[i].steps + f.depth - 1];
    return if (later == key_index.none) pairs.len else later;
}

/// Whether pair `p`, one of the frame's, is a member of it: a record's members
/// lie under its path; a sequence's elements are `path=value` and `path[]=value`.
fn isMember(f: Frame, p: Pair) error{UnexpectedType}!bool {
    return switch (f.kind) {
        .record => p.depth > f.depth,
        // Anything deeper (`path[x]`, `path[][x]`) is no element.
        .sequence => if (p.depth == f.depth or (p.depth == f.depth + 1 and std.mem.endsWith(u8, p.name, "[]"))) true else error.UnexpectedType,
    };
}

/// The next pair the frame takes, from its cursor, which moves to it, or null.
/// So each pair is passed over once in every record and sequence it lies in,
/// which `load` and `linked` charged for.
fn nextMember(self: *Self) Error!?usize {
    const pairs = self.pairs.?;
    const f = self.frame();
    while (f.cursor < pairs.len) : (f.cursor = self.after(f.*, f.cursor)) {
        const p = pairs[f.cursor];
        if (p.taken) continue;
        self.current = p.at;
        if (try isMember(f.*, p)) return f.cursor;
    }
    return null;
}

/// Whether the record or sequence being read has no more members.
pub fn atEnd(self: *Self) Error!bool {
    if (self.frames.items.len == 0) return false;
    if (self.frame().member != null) return false;
    return try self.nextMember() == null;
}

pub fn next(self: *Self, c: *core.Context, request: core.Request) Error!core.Event {
    const pairs = try self.load(c);
    if (self.frames.items.len == 0) {
        if (self.root_done) return error.SyntaxError;
        switch (request.expected) {
            // A union is the one member named for its arm.
            .record, .map, .variant, .unknown => {},
            else => return error.UnexpectedType,
        }
        self.root_done = true;
        try self.push(c, .{ .kind = .record, .depth = 0, .cursor = 0 });
        return .{ .begin = .{ .kind = if (request.expected == .map) .map else .record } };
    }
    const f = self.frame();
    switch (f.kind) {
        .sequence => {
            const i = try self.nextMember() orelse return self.pop();
            f.cursor = self.after(f.*, i);
            return self.value(c, i, request);
        },
        .record => if (f.member) |i| {
            f.member = null;
            f.cursor = self.after(f.*, i);
            return self.memberValue(c, i, request);
        } else {
            const i = try self.nextMember() orelse return self.pop();
            const key = text.segment(pairs[i].name, f.depth);
            // A record's members are named; `[]` belongs to a sequence.
            if (key.len == 0) return error.UnexpectedType;
            f.member = i;
            return .{ .text = .{ .bytes = key, .lifetime = pairs[i].lifetime } };
        },
    }
}

/// Passes over the member whose key was read last: every pair under its path,
/// whatever shapes they give it together, each value checked as text. A type
/// that reads a value of any kind asks `next`, which needs them to be one.
pub fn pass(self: *Self, c: *core.Context) Error!bool {
    if (self.frames.items.len == 0) return false;
    const f = self.frame();
    const i = f.member orelse return false;
    const pairs = self.pairs.?;
    const under: Frame = .{ .kind = .record, .depth = f.depth + 1, .cursor = i };
    f.member = null;
    f.cursor = self.after(f.*, i);
    // A name repeated is a member again, and its key with it.
    if (pairs[i].depth == under.depth) {
        _ = try self.value(c, i, .{});
        return true;
    }
    _ = try self.linked(c);
    var k = i;
    while (k < pairs.len) : (k = self.after(under, k)) {
        if (pairs[k].taken) continue;
        self.current = pairs[k].at;
        // As deep as the records it would be read as.
        if (pairs[k].depth > c.limits.depth) return error.DepthLimit;
        _ = try self.value(c, k, .{});
    }
    return true;
}

/// The value of a record's member whose key was pair `i`'s next segment.
fn memberValue(self: *Self, c: *core.Context, i: usize, request: core.Request) Error!core.Event {
    const pairs = self.pairs.?;
    const depth = self.frame().depth + 1;
    switch (request.expected) {
        .sequence, .tuple => {
            try self.push(c, .{ .kind = .sequence, .depth = depth, .cursor = i });
            return .{ .begin = .{ .kind = .sequence } };
        },
        .record, .map, .variant => {
            if (pairs[i].depth == depth) return error.UnexpectedType;
            try self.push(c, .{ .kind = .record, .depth = depth, .cursor = i });
            return .{ .begin = .{ .kind = if (request.expected == .map) .map else .record } };
        },
        // A value of any kind is whatever its first pair makes it.
        .unknown => if (pairs[i].depth > depth) {
            const elements = text.segment(pairs[i].name, depth).len == 0;
            try self.push(c, .{ .kind = if (elements) .sequence else .record, .depth = depth, .cursor = i });
            return .{ .begin = .{ .kind = if (elements) .sequence else .record } };
        },
        else => {},
    }
    if (pairs[i].depth != depth) return error.UnexpectedType;
    return self.value(c, i, request);
}

/// Pair `i`'s value, taken: text, or what the type asked for spelled as text.
fn value(self: *Self, c: *core.Context, i: usize, request: core.Request) Error!core.Event {
    const pairs = self.pairs.?;
    pairs[i].taken = true;
    self.current = pairs[i].at;
    try c.node();
    const span = try self.decoded(c, pairs[i].value, false);
    switch (request.expected) {
        .bytes => return .{ .bytes = span },
        .integer, .floating => {
            if (limit.exceeds(span.bytes.len, c.limits.numeric_bytes)) return error.LengthLimit;
            return .{ .number = span };
        },
        .boolean => {
            if (std.mem.eql(u8, span.bytes, "true")) return .{ .boolean = true };
            if (std.mem.eql(u8, span.bytes, "false")) return .{ .boolean = false };
            return error.UnexpectedType;
        },
        .unit => return if (span.bytes.len == 0) .unit else error.UnexpectedType,
        .record, .map, .variant, .sequence, .tuple => return error.UnexpectedType,
        else => {
            if (!std.unicode.utf8ValidateSlice(span.bytes)) return error.InvalidUtf8;
            return .{ .text = span };
        },
    }
}

fn push(self: *Self, c: *core.Context, f: Frame) Error!void {
    if (self.frames.items.len >= c.limits.depth) return error.DepthLimit;
    if (f.depth != 0) _ = try self.linked(c);
    self.frames.append(self.allocator, f) catch |err| return failure(c, err);
}
fn pop(self: *Self) core.Event {
    _ = self.frames.pop();
    return .end;
}

pub fn endInput(self: *Self, c: *core.Context) Error!void {
    const pairs = try self.load(c);
    if (self.frames.items.len != 0) return error.SyntaxError;
    for (pairs) |p| if (!p.taken) {
        self.current = p.at;
        return error.SyntaxError;
    };
}
