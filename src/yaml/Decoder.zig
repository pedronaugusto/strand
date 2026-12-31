//! A YAML stream as core events. The stream is read whole into its nodes
//! when the first event is asked for (`document.zig`), then walked: a mapping
//! is a record or a map, a sequence a sequence, a quoted or block scalar text,
//! and an alias the node its anchor is on, walked again where the alias is.
//!
//! A plain scalar is resolved by where it is, as YAML lets an application
//! resolve one: what the type asks for (text, a number, a boolean, nothing)
//! when its spelling is one, and otherwise what the core schema says it is
//! (null, a boolean, an integer, a float, else a string), which is also what
//! a type that asks for nothing in particular, such as `yaml.Value`, gets.
//! So `version: 1.10` reads into a string as `1.10` and into a float as 1.1,
//! and `enabled: yes` is a boolean where a `bool` is read, as YAML 1.1 has it,
//! and else the string `yes`.
//!
//! A tag the core schema has not comes before its node to a type that asks for
//! nothing in particular, as `yaml.Value` does, and names the arm of a union
//! told by the arm's name: `!wait 3` is read as `wait: 3` is. Any other type
//! refuses it, since what it means is not known.
//!
//! A place in the walk is a node, and whether its tag was read, so a value can
//! be read twice (a union tagged inside its mapping) by walking from its place
//! again; a failure's place in the text is where its node was written
//! (`place`).
const std = @import("std");
const limit = @import("../core/limit.zig");
const core = @import("../core.zig");
const document = @import("document.zig");
const schema = @import("schema.zig");
pub const Format = enum { yaml };
pub const Error = core.DecodeError;
pub const capabilities: core.Capabilities = .{
    .map_keys = .any,
    .variant_record = true,
    .unicode_scalar = false,
    .named_shapes = false,
    .bytes = false,
    .nested_optional = false,
    .indefinite_containers = false,
    .utf8_text = true,
};

pub const parseInteger = schema.parseInteger;
pub const parseFloat = schema.parseFloat;

/// What is read: one document, or the stream as a sequence of its documents.
pub const Root = enum { document, stream };

/// A collection being walked: where its members end, and where the walk goes
/// once they have (after an alias, back to where the alias is).
const Frame = struct { end: u32, resume_at: u32 };
/// What of a node comes next: its tag, if it has one of an application's; that
/// tag as the name of an arm; or the node, its tag read.
const Step = enum(u2) { start, arm, tagged };

input: []const u8,
root: Root,
/// The stream's working storage.
allocator: std.mem.Allocator,
stream: ?document.Document,
/// Whether this walk owns the stream (a replay borrows its walk's).
owner: bool,
/// The next node, and where the part being walked ends (`null` until the
/// stream is read: the whole of it).
at: u32,
end: ?u32,
frames: [64]Frame,
extra: std.ArrayList(Frame),
depth: usize,
/// What of the next node comes next.
step: Step,
/// Where in the text the stream was refused, when it was.
failed_at: ?usize,
/// Whether a mapping's `<<` merges what it names, which whoever starts the
/// walk says before the first event.
merge_keys: bool,
const Self = @This();

/// Starts `self` over `bytes`, which the caller has charged to `c.input`.
/// The stream is read onto `allocator`, charged to `c`, and given back by
/// `deinit`.
pub fn init(self: *Self, c: *core.Context, bytes: []const u8, root: Root, allocator: std.mem.Allocator) void {
    _ = c;
    self.* = .{ .input = bytes, .root = root, .allocator = allocator, .stream = null, .owner = true, .at = first(root), .end = null, .frames = undefined, .extra = .empty, .depth = 0, .step = .start, .failed_at = null, .merge_keys = false };
}
/// Where the walk of a stream begins, known before the stream is read: a
/// union tagged inside the root's mapping is read again from there.
fn first(root: Root) u32 {
    return switch (root) {
        // The node every document is under.
        .stream => 0,
        .document => 1,
    };
}
pub fn deinit(self: *Self) void {
    self.extra.deinit(self.allocator);
    if (self.owner) if (self.stream) |*d| d.deinit(self.allocator);
    self.* = undefined;
}

fn load(self: *Self, c: *core.Context) Error!*const document.Document {
    if (self.stream) |*d| return d;
    var failed_at: usize = 0;
    self.stream = document.read(c, self.allocator, self.input, &failed_at, self.merge_keys) catch |err| {
        self.failed_at = failed_at;
        return err;
    };
    const d = &self.stream.?;
    switch (self.root) {
        .stream => self.end = d.nodes.items[0].end,
        .document => switch (d.documents()) {
            // No document is an empty one: null.
            0 => {
                const at: u32 = @intCast(self.input.len); // safe: below 4 GiB, as `read` checked.
                d.nodes.append(self.allocator, .{ .kind = .scalar, .data = .{}, .end = 2, .at = at }) catch |err| return switch (err) {
                    error.OutOfMemory => if (c.allocation_limited) error.AllocationLimit else error.OutOfMemory,
                };
                self.end = 2;
            },
            1 => self.end = d.nodes.items[1].end,
            else => {
                // A second document where one is read.
                self.failed_at = d.nodes.items[d.nodes.items[1].end].at;
                return error.SyntaxError;
            },
        },
    }
    return d;
}

/// The place in the walk: the node, and in the two low bits what of it comes
/// next. The nodes are 20 bytes each, so a `usize` holds four times their count.
pub fn offset(self: *const Self) usize {
    return @as(usize, self.at) * 4 + @backingInt(self.step);
}
/// Where in the text a place in the walk was written.
pub fn place(self: *const Self, offset_: usize) usize {
    if (self.failed_at) |failed| return failed;
    const d = self.stream orelse return 0;
    const at = offset_ / 4;
    if (at >= d.nodes.items.len) return self.input.len;
    return d.nodes.items[at].at;
}
pub fn raw(_: *const Self, _: usize, _: usize) core.Span {
    @compileError("a YAML value is no one span of its text (an alias repeats another node): read it as a type or as yaml.Value");
}
/// Starts `into` over the part of the walk from `from` to `to`: one value,
/// read again.
pub fn replay(self: *const Self, into: *Self, from: usize, to: usize) void {
    into.* = .{ .input = self.input, .root = self.root, .allocator = self.allocator, .stream = self.stream, .owner = false, .at = @intCast(from / 4), .end = @intCast(to / 4), .frames = undefined, .extra = .empty, .depth = 0, .step = @fromBackingInt(@intCast(from % 4)), .failed_at = null, .merge_keys = false };
}

fn push(self: *Self, c: *core.Context, frame: Frame) Error!void {
    if (self.depth < self.frames.len) self.frames[self.depth] = frame else self.extra.append(self.allocator, frame) catch |err| return switch (err) {
        error.OutOfMemory => if (c.allocation_limited) error.AllocationLimit else error.OutOfMemory,
    };
    self.depth += 1;
}
fn top(self: *const Self) Frame {
    const i = self.depth - 1;
    return if (i < self.frames.len) self.frames[i] else self.extra.items[i - self.frames.len];
}
fn pop(self: *Self) void {
    if (self.depth > self.frames.len) _ = self.extra.pop();
    self.depth -= 1;
}

/// Past a `<<` and what it merged, which stand where they were written while
/// their members are at the mapping's end.
fn passMerged(self: *Self, d: *const document.Document) void {
    const nodes = d.nodes.items;
    if (self.at < self.top().end and nodes[self.at].tag == .merge) self.at = nodes[self.at + 1].end;
}

/// Whether the collection being read has no more members.
pub fn atEnd(self: *Self) Error!bool {
    if (self.depth == 0) return false;
    if (self.stream) |*d| self.passMerged(d) else return false;
    return self.at == self.top().end;
}

pub fn next(self: *Self, c: *core.Context, request: core.Request) Error!core.Event {
    const d = try self.load(c);
    if (self.depth > 0) {
        self.passMerged(d);
        const frame = self.top();
        if (self.at == frame.end) {
            self.pop();
            self.at = frame.resume_at;
            return .end;
        }
    } else if (self.at == self.end.?) return error.SyntaxError;
    const step = self.step;
    self.step = .start;
    if (step == .arm) {
        self.step = .tagged;
        return .{ .text = armName(d.tagOf(self.at)) };
    }
    var index = self.at;
    var resume_at = d.nodes.items[index].end;
    if (d.nodes.items[index].kind == .alias) {
        // An alias is its anchor's node, walked again, and charged again
        // before it is: the whole of what it repeats.
        resume_at = index + 1;
        index = d.nodes.items[index].target();
        if (step == .start) try c.chargeWork(d.nodes.items[index].weight());
    }
    const node = d.nodes.items[index];
    if (node.tag == .application and step == .start) switch (request.expected) {
        .unknown => {
            self.step = .tagged;
            return .{ .tag = index };
        },
        .variant => {
            try self.push(c, .{ .end = node.end, .resume_at = resume_at });
            self.at = index;
            self.step = .arm;
            return .{ .begin = .{ .kind = .record, .len = 1 } };
        },
        // Read without it the value might be something it is not.
        else => return error.UnsupportedValue,
    };
    switch (node.kind) {
        .alias => unreachable, // unreachable: an alias names a node that is no alias.
        .sequence, .mapping => {
            // A unit is an empty mapping.
            if (node.kind == .mapping and request.expected == .unit and node.count() == 0) {
                self.at = resume_at;
                return .unit;
            }
            try self.push(c, .{ .end = node.end, .resume_at = resume_at });
            self.at = index + 1;
            if (node.kind == .sequence) return .{ .begin = .{ .kind = .sequence, .len = node.count() } };
            const kind: core.Kind = if (request.expected == .record or request.expected == .variant) .record else .map;
            return .{ .begin = .{ .kind = kind, .len = node.count() } };
        },
        .scalar => {
            self.at = resume_at;
            return scalar(d, node, request, c);
        },
    }
}

/// The tag that came as the event `number`.
pub fn tagText(self: *const Self, number_: u64) core.Span {
    // The stream is read, since a tag came of it, whose nodes have 32-bit places.
    return self.stream.?.tagOf(@intCast(number_));
}
/// The name of the arm a tag names: a local tag's without its `!`, and else the
/// whole of it.
fn armName(tag: core.Span) core.Span {
    return if (tag.bytes[0] == '!') .{ .bytes = tag.bytes[1..], .lifetime = tag.lifetime } else tag;
}

/// A scalar as the event its tag, or the type and its spelling, make it.
fn scalar(d: *const document.Document, node: document.Node, request: core.Request, c: *core.Context) Error!core.Event {
    const span = d.bytes(node);
    const text = span.bytes;
    switch (node.tag) {
        .none, .application => if (node.style != .plain) return .{ .text = span },
        // A `<<` that merged is passed over, and its text to an alias of it.
        .non_specific, .str, .merge => return .{ .text = span },
        .null => return if (request.expected == .unit) .unit else .none,
        .bool => return .{ .boolean = schema.boolean(text).? },
        .int, .float => return number(span, c),
        .seq, .map => unreachable, // unreachable: refused on a scalar when read.
    }
    // A plain scalar: what the type asks for, where its spelling is one.
    if (request.nullable and schema.isNull(text)) return .none;
    switch (request.expected) {
        .text, .symbol => return .{ .text = span },
        .boolean => if (schema.asked(text)) |b| return .{ .boolean = b },
        .integer, .floating => if (schema.number(text) != null) return number(span, c),
        .unit => if (schema.isNull(text)) return .unit,
        else => {},
    }
    return switch (schema.resolve(text)) {
        .null => .none,
        .boolean => .{ .boolean = schema.boolean(text).? },
        .integer, .float => number(span, c),
        .string => .{ .text = span },
    };
}
fn number(span: core.Span, c: *core.Context) Error!core.Event {
    if (limit.exceeds(span.bytes.len, c.limits.numeric_bytes)) return error.LengthLimit;
    return .{ .number = span };
}

pub fn endInput(self: *Self, c: *core.Context) Error!void {
    _ = try self.load(c);
    if (self.depth != 0 or self.at != self.end.?) return error.SyntaxError;
}
