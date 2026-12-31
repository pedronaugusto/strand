//! A YAML stream read into nodes: every node in document order, a collection
//! followed by its members and knowing where they end, an alias naming the
//! node its anchor is on. Aliases are why the stream is read whole before the
//! first value is handed on: an alias repeats a node that came before, and
//! the walk repeats it by going back to it, which a stream read once could
//! not. The nodes and the decoded bytes are working storage the operation is
//! charged for and gives back when the parse ends.
//!
//! A tag the core schema has not (its own are `!!str`, `!!int`, `!!float`,
//! `!!bool`, `!!null`, `!!seq` and `!!map`, and `!` on any node) is kept beside
//! its node, for whoever reads the node to take or refuse. Refused here are a
//! scalar its tag does not fit, a key given twice in one mapping, and an alias
//! to an anchor never set or set on a node still open.
const std = @import("std");
const core = @import("../core.zig");
const key_index = @import("../core/key_index.zig");
const parser = @import("parser.zig");
const schema = @import("schema.zig");

pub const Error = core.DecodeError;
pub const Style = parser.Style;

/// No node.
pub const none = std.math.maxInt(u32);

pub const Kind = enum(u2) { scalar, sequence, mapping, alias };
/// A node's tag, as the core schema knows it.
pub const Tag = enum(u4) {
    /// No tag: a plain scalar is what its spelling or the type says; a
    /// quoted or block one is a string.
    none,
    /// `!`: a string, a sequence or a mapping, as the node is.
    non_specific,
    str,
    int,
    float,
    bool,
    null,
    seq,
    map,
    /// One the core schema has not, `Document.tagOf` the text of it: the node
    /// is what it would be with none.
    application,
    /// A mapping's `<<`, once what it names is merged: it and its value are
    /// no member, and a walk passes over them.
    merge,
};

/// A node: 20 bytes.
pub const Node = struct {
    kind: Kind,
    style: Style = .plain,
    tag: Tag = .none,
    decoded: bool = false,
    /// A scalar's bytes; a collection's member count (pairs in a mapping) in
    /// `len` and how many nodes it is with its aliases repeated in `start`
    /// (at most `none`); an alias's node in `start`.
    data: Span32 = .{},
    /// A collection's end: the position after its last member's last node.
    end: u32 = 0,
    /// Where it was written, for a failure's place.
    at: u32,

    pub fn count(self: Node) u32 {
        return self.data.len;
    }
    pub fn target(self: Node) u32 {
        return self.data.start;
    }
    /// How many nodes a walk of it reads: a collection's members, with each
    /// alias repeating its node, and itself.
    pub fn weight(self: Node) u32 {
        return if (self.kind == .sequence or self.kind == .mapping) self.data.start else 1;
    }
};
pub const Span32 = struct { start: u32 = 0, len: u32 = 0 };
/// The tag of a node whose `tag` is `.application`, resolved.
pub const Application = struct {
    node: u32,
    tag: parser.Ref,

    /// That of node `index`, which has one. `all` is in the order of their nodes.
    fn of(all: []const Application, index: u32) parser.Ref {
        const at = std.sort.lowerBound(Application, all, index, struct {
            fn order(sought: u32, entry: Application) std.math.Order {
                return std.math.order(sought, entry.node);
            }
        }.order);
        return all[at].tag;
    }
};

/// A stream read: node 0 is the sequence of its documents, each document
/// one node after it.
pub const Document = struct {
    input: []const u8,
    nodes: std.ArrayList(Node),
    decoded: std.ArrayList(u8),
    applications: std.ArrayList(Application),

    pub fn bytes(self: *const Document, node: Node) core.Span {
        return self.span(.{ .start = node.data.start, .len = node.data.len, .decoded = node.decoded });
    }
    /// The tag of node `index`, one the core schema has not: `!name`, or a URI.
    pub fn tagOf(self: *const Document, index: u32) core.Span {
        return self.span(Application.of(self.applications.items, index));
    }
    fn span(self: *const Document, ref: parser.Ref) core.Span {
        const source = if (ref.decoded) self.decoded.items else self.input;
        return .{ .bytes = source[ref.start..][0..ref.len], .lifetime = if (ref.decoded) .transient else .borrowed };
    }
    /// How many documents the stream has.
    pub fn documents(self: *const Document) u32 {
        return self.nodes.items[0].count();
    }
    /// The node an alias names, or the node itself.
    pub fn resolved(self: *const Document, index: u32) u32 {
        const node = self.nodes.items[index];
        return if (node.kind == .alias) node.target() else index;
    }
    /// Gives back the stream's working storage.
    pub fn deinit(self: *Document, allocator: std.mem.Allocator) void {
        self.nodes.deinit(allocator);
        self.decoded.deinit(allocator);
        self.applications.deinit(allocator);
    }
};

/// A scalar key in a mapping, as what it is: two keys are the same when
/// they are the same value (`a` and `"a"`, `1` and `0x1`, `~` and `null`),
/// as `yaml.Value` compares them, and two values spelled alike may differ (`1`
/// and `"1"`, `!a x` and `x`).
const Key = struct {
    kind: schema.Kind,
    /// A tag the core schema has not.
    tag: ?[]const u8 = null,
    /// An integer's value, a float's bits (zero and NaN made one), a boolean.
    bits: u128 = 0,
    /// A string's bytes, or a number's spelling where no `bits` hold it.
    text: ?[]const u8 = null,

    fn hash(key: Key) u64 {
        var h: std.hash.Wyhash = .init(0);
        h.update(&.{@backingInt(key.kind)});
        h.update(std.mem.asBytes(&key.bits));
        if (key.tag) |tag| h.update(tag);
        if (key.text) |text| h.update(text);
        return h.final();
    }
    fn eql(a: Key, b: Key) bool {
        if (a.kind != b.kind or a.bits != b.bits or (a.text == null) != (b.text == null)) return false;
        if ((a.tag == null) != (b.tag == null) or (a.tag != null and !std.mem.eql(u8, a.tag.?, b.tag.?))) return false;
        return a.text == null or std.mem.eql(u8, a.text.?, b.text.?);
    }
};
/// What a scalar key is, as a value: `text` is what `node` spells, and `tag`
/// its tag where that is an application's.
fn keyOf(node: Node, text: []const u8, tag: ?[]const u8) Key {
    const kind: schema.Kind = switch (node.tag) {
        .none, .application => if (node.style == .plain) schema.resolve(text) else .string,
        // A `<<` that merged is its text to an alias of it.
        .non_specific, .str, .seq, .map, .merge => .string,
        .int => .integer,
        .float => .float,
        .bool => .boolean,
        .null => .null,
    };
    var key: Key = .{ .kind = kind, .tag = tag };
    switch (kind) {
        .null => {},
        .boolean => key.bits = @intFromBool(schema.boolean(text).?),
        .integer => {
            if (schema.integer(i128, text)) |n| key.bits = @bitCast(n) else key.text = text;
        },
        .float => {
            // Past a binary64's range, a float is its spelling.
            if (schema.float(text)) |f| {
                key.bits = if (std.math.isNan(f)) 1 else if (f == 0) 0 else @as(u64, @bitCast(f));
            } else key.text = text;
        },
        .string => key.text = text,
    }
    return key;
}
/// A scalar key of a mapping open: the node that spells it.
const HeldKey = struct { link: key_index.Link, node: u32 };

/// A collection open: its position, its members so far, how many nodes the
/// stream was, aliases repeated, when it opened, and where its keys start
/// among those held; and the `<<` among its keys, or `none`.
const Open = struct { node: u32, members: u32, expanded: u64, keys: u32, merge: u32 = none };

/// Where each node is written, which `readSpans` records for an editor.
pub const Spans = struct {
    nodes: std.ArrayList(NodeSpan) = .empty,
};
pub const NodeSpan = struct {
    /// Its first byte: its anchor's or tag's, when it has one.
    start: u32,
    /// Past its last byte: a block scalar's last line without its line break.
    end: u32 = 0,
    /// The `-` it is a block sequence's entry after, or the `?` it is an
    /// explicit key after; else its start.
    entry: u32,
    /// A collection is written in flow style.
    flow: bool = false,
    /// Where the bracket that opens it is: none for a pair in a flow sequence.
    bracket: ?u32 = null,
    /// Its last text is a block scalar, which ends so.
    tail: ?Tail = null,
};
/// How a block scalar ends.
pub const Tail = parser.Tail;

fn BuilderOf(comptime recording: bool) type {
    return struct {
        c: *core.Context,
        allocator: std.mem.Allocator,
        p: *parser.Parser,
        nodes: std.ArrayList(Node) = .empty,
        applications: std.ArrayList(Application) = .empty,
        open: std.ArrayList(Open) = .empty,
        /// Each anchor's node, the last it is on.
        anchors: key_index.Names(u32) = .{},
        /// The scalar keys of the mappings open, an inner one's after its outer's.
        keys: std.ArrayList(HeldKey) = .empty,
        /// How many nodes a walk of the stream reads, each alias repeating its
        /// node: held to the item limit before anything is walked, so that
        /// aliases of aliases cannot multiply past it.
        expanded: u64 = 0,
        failed_at: u32 = 0,
        /// Whether a `<<` merges what it names, or is a key as any other.
        merge_keys: bool,
        spans: if (recording) *Spans else void,

        const Builder = @This();

        fn fail(self: *Builder, at: u32, err: Error) Error {
            self.failed_at = at;
            return err;
        }
        fn oom(self: *Builder, err: anyerror) Error {
            return switch (err) {
                error.OutOfMemory => if (self.c.allocation_limited) error.AllocationLimit else error.OutOfMemory,
                error.InputLimit => error.InputLimit,
                error.ItemLimit => error.ItemLimit,
                error.WorkLimit => error.WorkLimit,
                else => error.SyntaxError,
            };
        }
        fn textOf(self: *const Builder, node: Node) []const u8 {
            const source = if (node.decoded) self.p.scanner.decoded.items else self.p.scanner.input;
            return source[node.data.start..][0..node.data.len];
        }
        /// A collection opened at `position`, its keys after those held.
        fn enter(self: *Builder, position: u32, expanded: u64) Error!void {
            const keys: u32 = @intCast(self.keys.items.len); // safe: fewer than the nodes, whose positions are below `none`
            self.open.append(self.allocator, .{ .node = position, .members = 0, .expanded = expanded, .keys = keys }) catch |err| return self.oom(err);
        }

        /// The tag of the node `event` begins, which is the next one added.
        fn tagOf(self: *Builder, event: parser.Event) Error!Tag {
            if (!event.tagged) return .none;
            const tag = self.p.text(event.tag);
            if (std.mem.eql(u8, tag, "!")) return .non_specific;
            const prefix = "tag:yaml.org,2002:";
            if (std.mem.startsWith(u8, tag, prefix)) {
                const name = tag[prefix.len..];
                inline for (.{ "str", "int", "float", "bool", "null", "seq", "map" }) |known| {
                    if (std.mem.eql(u8, name, known)) return @field(Tag, known);
                }
            }
            if (!std.unicode.utf8ValidateSlice(tag)) return self.fail(event.start.index, error.InvalidUtf8);
            const node = std.math.cast(u32, self.nodes.items.len) orelse return error.ItemLimit;
            self.applications.append(self.allocator, .{ .node = node, .tag = event.tag }) catch |err| return self.oom(err);
            return .application;
        }
        /// The tag of node `index` where it is an application's.
        fn applicationOf(self: *const Builder, index: u32) ?[]const u8 {
            if (self.nodes.items[index].tag != .application) return null;
            return self.p.text(Application.of(self.applications.items, index));
        }

        /// Appends `node` as the next member of the collection open, if any: a
        /// mapping's key given once.
        fn add(self: *Builder, node: Node) Error!u32 {
            const position = try self.append(node);
            if (self.open.items.len == 0) return position;
            const top = &self.open.items[self.open.items.len - 1];
            if (self.nodes.items[top.node].kind != .mapping or top.members % 2 == 0) return position;
            // A `<<` that merges is no key of the mapping's: a string `<<` may
            // stand beside it.
            if (self.merge_keys and node.kind == .scalar and node.style == .plain and node.tag == .none and
                std.mem.eql(u8, self.textOf(node), "<<"))
            {
                if (top.merge != none) return self.fail(node.at, error.DuplicateField);
                top.merge = position;
            } else if (try self.holds(top.keys, position)) return self.fail(node.at, error.DuplicateField);
            return position;
        }
        /// Appends `node` as the next member, whatever the members before it.
        fn append(self: *Builder, node: Node) Error!u32 {
            const position = std.math.cast(u32, self.nodes.items.len) orelse return error.ItemLimit;
            if (position == none) return error.ItemLimit;
            var placed = node;
            // A scalar or an alias ends where it is.
            if (node.kind == .scalar or node.kind == .alias) placed.end = position + 1;
            self.expanded +|= if (node.kind == .alias) self.nodes.items[node.target()].weight() else 1;
            if (self.expanded > self.c.limits.items) return self.fail(node.at, error.ItemLimit);
            self.nodes.append(self.allocator, placed) catch |err| return self.oom(err);
            if (recording) {
                const entry = self.p.indicator orelse node.at;
                self.p.indicator = null;
                self.spans.nodes.append(self.allocator, .{ .start = node.at, .entry = entry }) catch |err| return self.oom(err);
            }
            if (self.open.items.len > 0) {
                const top = &self.open.items[self.open.items.len - 1];
                const container = self.nodes.items[top.node];
                top.members += 1;
                const members = if (container.kind == .mapping) (top.members + 1) / 2 else top.members;
                if (members > self.c.limits.container_items) return self.fail(node.at, error.ItemLimit);
            }
            return position;
        }
        /// Whether the mapping whose keys start at `first` has the key at
        /// `position` already; it has it from now on. A key that is a
        /// collection is not compared.
        fn holds(self: *Builder, first: u32, position: u32) Error!bool {
            const key_node = self.resolvedIndex(position);
            const node = self.nodes.items[key_node];
            if (node.kind != .scalar) return false;
            const text = self.textOf(node);
            const tag = self.applicationOf(key_node);
            try self.c.chargeWork(text.len + 1 + if (tag) |t| t.len else 0);
            const key = keyOf(node, text, tag);
            const entry: HeldKey = .{ .link = .{ .hash = key.hash() }, .node = key_node };
            const i: u32 = @intCast(self.keys.items.len); // safe: fewer than the nodes, whose positions are below `none`
            if (i == first) {
                self.keys.append(self.allocator, entry) catch |err| return self.oom(err);
                return false;
            }
            const sought: Sought = .{ .builder = self, .key = key };
            switch (try key_index.find(sought, first, entry.link.hash)) {
                .found => return true,
                .free => |place| {
                    self.keys.append(self.allocator, entry) catch |err| return self.oom(err);
                    self.keys.items[place.at].link.below[place.side] = i;
                    return false;
                },
            }
        }
        /// Gives the mapping open the members its `<<` names, now that its own
        /// are known: those of one mapping, or of each of a sequence of them
        /// (YAML 1.1's merge key). A key it has stays as it is, so its own come
        /// before any merged and an earlier mapping's before a later's.
        ///
        /// A merged member is two aliases, of a key and of its value: nodes
        /// charged and held to the item limits as written ones are, and as
        /// many more in the stream's expansion as what they name.
        fn merge(self: *Builder, key: u32) Error!void {
            const source = self.resolvedIndex(key + 1);
            const node = self.nodes.items[source];
            // What a tag of an application's stands on may be no mapping to it.
            if (node.tag == .application) return self.fail(self.nodes.items[key + 1].at, error.UnexpectedType);
            switch (node.kind) {
                .mapping => try self.mergeFrom(source),
                .sequence => {
                    var at = source + 1;
                    while (at < node.end) : (at = self.nodes.items[at].end) {
                        try self.c.chargeWork(1);
                        const item = self.resolvedIndex(at);
                        if (self.nodes.items[item].kind != .mapping or self.nodes.items[item].tag == .application) return self.fail(self.nodes.items[at].at, error.UnexpectedType);
                        try self.mergeFrom(item);
                    }
                },
                else => return self.fail(self.nodes.items[key + 1].at, error.UnexpectedType),
            }
            self.nodes.items[key].tag = .merge;
        }
        /// The members of the mapping at `source` that the mapping open lacks.
        fn mergeFrom(self: *Builder, source: u32) Error!void {
            const first = self.open.items[self.open.items.len - 1].keys;
            const written_at = self.nodes.items[self.open.items[self.open.items.len - 1].merge].at;
            const end = self.nodes.items[source].end;
            var key = source + 1;
            while (key < end) {
                try self.c.chargeWork(1);
                const value = self.nodes.items[key].end;
                const after = self.nodes.items[value].end;
                // What it merged itself is among its members.
                const wanted = self.nodes.items[key].tag != .merge and !try self.holds(first, key);
                if (wanted) for ([_]u32{ key, value }) |member| {
                    _ = try self.append(.{ .kind = .alias, .data = .{ .start = self.resolvedIndex(member) }, .at = written_at });
                };
                key = after;
            }
        }
        /// A key looked for among those held.
        const Sought = struct {
            builder: *const Builder,
            key: Key,

            pub fn link(sought: Sought, i: u32) key_index.Link {
                return sought.builder.keys.items[i].link;
            }
            pub fn same(sought: Sought, i: u32) error{WorkLimit}!bool {
                const index = sought.builder.keys.items[i].node;
                const node = sought.builder.nodes.items[index];
                const text = sought.builder.textOf(node);
                const tag = sought.builder.applicationOf(index);
                try sought.builder.c.chargeWork(text.len + 1 + if (tag) |t| t.len else 0);
                return sought.key.eql(keyOf(node, text, tag));
            }
        };
        fn resolvedIndex(self: *const Builder, position: u32) u32 {
            const node = self.nodes.items[position];
            return if (node.kind == .alias) node.target() else position;
        }
        fn anchor(self: *Builder, event: parser.Event, position: u32) Error!void {
            if (event.anchor.len == 0) return;
            const name = self.p.text(event.anchor);
            const held = self.anchors.add(self.allocator, self.c, name, position) catch |err| return self.oom(err);
            // An anchor set again is the node it is on last.
            if (held) |earlier| earlier.* = position;
        }

        fn run(self: *Builder) Error!void {
            // The stream: a sequence of its documents.
            const stream = try self.add(.{ .kind = .sequence, .at = 0 });
            try self.enter(stream, 0);
            while (true) {
                const event = self.p.next() catch |err| {
                    self.failed_at = self.p.failedAt();
                    return self.oom(err);
                };
                const at = event.start.index;
                switch (event.kind) {
                    .stream_start, .document_end => {},
                    .document_start => {
                        // Anchors are a document's own.
                        self.anchors.clear();
                    },
                    .stream_end => break,
                    .sequence_start, .mapping_start => {
                        if (self.open.items.len > self.c.limits.depth) return self.fail(at, error.DepthLimit);
                        const kind: Kind = if (event.kind == .sequence_start) .sequence else .mapping;
                        const tag = try self.tagOf(event);
                        switch (tag) {
                            .none, .non_specific, .application => {},
                            .seq => if (kind != .sequence) return self.fail(at, error.UnexpectedType),
                            .map => if (kind != .mapping) return self.fail(at, error.UnexpectedType),
                            else => return self.fail(at, error.UnexpectedType),
                        }
                        const position = try self.add(.{ .kind = kind, .tag = tag, .at = at });
                        if (recording) {
                            const span = &self.spans.nodes.items[position];
                            span.flow = event.flow;
                            span.bracket = event.bracket;
                        }
                        try self.anchor(event, position);
                        try self.enter(position, self.expanded - 1);
                    },
                    .sequence_end, .mapping_end => {
                        const merging = self.open.items[self.open.items.len - 1].merge;
                        if (merging != none) try self.merge(merging);
                        const top = self.open.pop().?;
                        self.keys.shrinkRetainingCapacity(top.keys);
                        const node = &self.nodes.items[top.node];
                        node.data.len = if (node.kind == .mapping) top.members / 2 - @intFromBool(merging != none) else top.members;
                        node.data.start = std.math.cast(u32, self.expanded - top.expanded) orelse none;
                        node.end = @intCast(self.nodes.items.len); // safe: below `none`, as every position is.
                        if (recording) self.ended(top.node);
                    },
                    .scalar => {
                        const tag = try self.tagOf(event);
                        var node: Node = .{ .kind = .scalar, .style = event.style, .tag = tag, .decoded = event.value.decoded, .data = .{ .start = event.value.start, .len = event.value.len }, .at = at };
                        try self.check(&node, event);
                        const position = try self.add(node);
                        if (recording) self.ended(position);
                        try self.anchor(event, position);
                    },
                    .alias => {
                        const name = self.p.text(event.anchor);
                        const target = try self.anchors.get(self.c, name) orelse return self.fail(at, error.SyntaxError);
                        // An alias inside the node its anchor is on would repeat
                        // itself without end.
                        if (self.nodes.items[target].end == 0) return self.fail(at, error.SyntaxError);
                        const position = try self.add(.{ .kind = .alias, .data = .{ .start = target }, .at = at });
                        if (recording) self.ended(position);
                    },
                }
            }
            const top = self.open.pop().?;
            self.nodes.items[stream].data.len = top.members;
            self.nodes.items[stream].end = @intCast(self.nodes.items.len); // safe: below `none`.
            if (recording) self.spans.nodes.items[stream].end = @intCast(self.p.scanner.input.len); // safe: below `none`, as `read` checks.
        }
        /// Node `position` ends where the event just read does; a block
        /// scalar's trailing line breaks are not its own here, nor its
        /// collection's.
        fn ended(self: *Builder, position: u32) void {
            const span = &self.spans.nodes.items[position];
            const input = self.p.scanner.input;
            if (self.p.last_end > span.start) span.tail = self.p.last_tail;
            var end = @max(span.start, self.p.last_end);
            while (end > span.start and (input[end - 1] == '\n' or input[end - 1] == '\r' or input[end - 1] == ' ')) end -= 1;
            span.end = end;
        }
        /// A tagged scalar is what its tag says. A float spelled as an integer
        /// (`!!float 12`) is given a float's spelling, so that what reads it
        /// knows it from an integer.
        fn check(self: *Builder, node: *Node, event: parser.Event) Error!void {
            const text = self.p.text(event.value);
            const at = event.start.index;
            const fits = switch (node.tag) {
                .none, .non_specific, .str, .application => true,
                .null => schema.isNull(text),
                .bool => schema.boolean(text) != null,
                .int => schema.number(text) == .integer,
                .float => schema.number(text) != null,
                .seq, .map => false,
                .merge => unreachable, // unreachable: no tag is written so.
            };
            if (!fits) return self.fail(at, if (node.tag == .seq or node.tag == .map) error.UnexpectedType else error.SyntaxError);
            if (node.tag != .float or schema.number(text) != .integer) return;
            // In decimal, then `.0`: `-0x1` is no spelling, so a sign is decimal's.
            const negative = text[0] == '-';
            const magnitude = schema.integer(u128, if (negative or text[0] == '+') text[1..] else text) orelse return self.fail(at, error.NumberOutOfRange);
            const decoded = self.p.scanner.decoded;
            const start = std.math.cast(u32, decoded.items.len) orelse return error.InputLimit;
            decoded.print(self.allocator, "{s}{d}.0", .{ if (negative) "-" else "", magnitude }) catch |err| return self.oom(err);
            node.decoded = true;
            node.data = .{ .start = start, .len = @intCast(decoded.items.len - start) }; // safe: a spelling of a u128, short.
        }
    };
}

/// The stream `input`, its nodes and decoded bytes on `allocator`, which
/// `Document.deinit` gives back. `failed_at` is where in the text it was
/// refused, when it was. `merge_keys` says whether a mapping's `<<` merges
/// what it names.
pub fn read(c: *core.Context, allocator: std.mem.Allocator, input: []const u8, failed_at: *usize, merge_keys: bool) Error!Document {
    return readWith(false, c, allocator, input, failed_at, merge_keys, {});
}
/// The stream as `read` reads it, a `<<` a key as any other, and in `spans` where each node is written,
/// on `allocator` too.
pub fn readSpans(c: *core.Context, allocator: std.mem.Allocator, input: []const u8, failed_at: *usize, spans: *Spans) Error!Document {
    return readWith(true, c, allocator, input, failed_at, false, spans);
}
fn readWith(comptime recording: bool, c: *core.Context, allocator: std.mem.Allocator, input: []const u8, failed_at: *usize, merge_keys: bool, spans: if (recording) *Spans else void) Error!Document {
    // A node's place in the text is 32 bits.
    if (input.len >= none) return error.InputLimit;
    try c.chargeWork(input.len);
    if (!std.unicode.utf8ValidateSlice(input)) return error.InvalidUtf8;
    var decoded: std.ArrayList(u8) = .empty;
    var p: parser.Parser = .init(c, input, allocator, &decoded);
    defer p.deinit();
    var builder: BuilderOf(recording) = .{ .c = c, .allocator = allocator, .p = &p, .merge_keys = merge_keys, .spans = spans };
    defer {
        builder.open.deinit(allocator);
        builder.anchors.deinit(allocator);
        builder.keys.deinit(allocator);
    }
    builder.run() catch |err| {
        failed_at.* = builder.failed_at;
        builder.nodes.deinit(allocator);
        builder.applications.deinit(allocator);
        decoded.deinit(allocator);
        return err;
    };
    return .{ .input = input, .nodes = builder.nodes, .decoded = decoded, .applications = builder.applications };
}

test "a node is 20 bytes" {
    try std.testing.expectEqual(20, @sizeOf(Node));
}
