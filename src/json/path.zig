//! JSONPath (RFC 9535): a query that selects values in a JSON document, by
//! name, position, slice, wildcard, at any depth, and by a test of each. A
//! `Query` is parsed once and selects from any number of `json.Value`s; what
//! it selects are `Node`s, each a value and where it lies.
//!
//! Ownership: a query is on the arena it was parsed onto and points into its
//! text; nodes are on the arena they were selected onto and share the
//! document's values. Nothing here is written to again.
const std = @import("std");
const core = @import("../core.zig");
const json5_tokens = @import("json5.zig");
const Value = @import("Value.zig").Value;

const Allocator = std.mem.Allocator;

/// What a query can fail to parse with: it is no JSONPath query, as RFC 9535
/// has one well-formed and valid; `UnknownFunction`, one of another name than
/// the RFC's five; or it nests deeper than `limits.depth`.
pub const ParseError = error{ InvalidQuery, UnknownFunction, DepthLimit, InputLimit, OutOfMemory };
/// What selecting can fail with. `MatcherMissing`: the query calls `match` or
/// `search`, and `SelectOptions.matcher` is null.
pub const SelectError = error{ DepthLimit, ItemLimit, WorkLimit, OutOfMemory, MatcherMissing };

pub const ParseOptions = struct {
    /// `input_bytes` and `depth` bound the query.
    limits: core.Limits = .{},
    /// Where a query that is refused says at which byte.
    diagnostics: ?*Diagnostics = null,

    pub const Diagnostics = struct { offset: usize = 0 };
};

pub const SelectOptions = struct {
    /// `depth` bounds how deep `..` goes into the document, `items` how many
    /// values the query looks at, and `work` the bytes it compares: a query of
    /// a few bytes can look at a document once for each value in it.
    limits: core.Limits = .{},
    /// What `match` and `search` ask.
    matcher: ?Matcher = null,
};

/// A regular expression engine for `match` and `search`, whose patterns are
/// I-Regexp's (RFC 9485), a part of what most engines read: strand has none of
/// its own.
pub const Matcher = struct {
    context: ?*anyopaque = null,
    /// Whether `pattern` is found in `text`, or with `whole` whether all of
    /// `text` is it. False for a pattern that is none. A query gives one
    /// pattern many texts, so an engine that compiles keeps what it compiled.
    matches: *const fn (context: ?*anyopaque, pattern: []const u8, text: []const u8, whole: bool) error{OutOfMemory}!bool,
};

/// A value a query selected.
pub const Node = struct {
    value: Value,
    /// Where it lies: null for the document.
    place: ?*const Place,

    /// Writes the node's Normalized Path, `$['a'][0]`.
    pub fn writePath(node: Node, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeByte('$');
        if (node.place) |place| try place.writePath(w);
    }

    /// Writes the JSON Pointer to the node, `/a/0`, as `json.patch` and
    /// `json.Value.pointer` take one.
    pub fn writePointer(node: Node, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (node.place) |place| try place.writePointer(w);
    }
};

/// One step down to a node, and the steps before it.
pub const Place = struct {
    parent: ?*const Place,
    step: Step,

    pub const Step = union(enum) { name: []const u8, index: usize };

    fn writePath(place: *const Place, w: *std.Io.Writer) std.Io.Writer.Error!void {
        // As deep as a document nests, which the limits bound.
        if (place.parent) |parent| try parent.writePath(w);
        switch (place.step) {
            .index => |i| try w.print("[{d}]", .{i}),
            .name => |name| {
                try w.writeAll("['");
                for (name) |b| switch (b) {
                    '\'', '\\' => try w.writeAll(&.{ '\\', b }),
                    8 => try w.writeAll("\\b"),
                    9 => try w.writeAll("\\t"),
                    10 => try w.writeAll("\\n"),
                    12 => try w.writeAll("\\f"),
                    13 => try w.writeAll("\\r"),
                    0...7, 11, 14...31 => try w.print("\\u{x:0>4}", .{b}),
                    else => try w.writeByte(b),
                };
                try w.writeAll("']");
            },
        }
    }

    fn writePointer(place: *const Place, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (place.parent) |parent| try parent.writePointer(w);
        try w.writeByte('/');
        switch (place.step) {
            .index => |i| try w.print("{d}", .{i}),
            .name => |name| for (name) |b| switch (b) {
                '~' => try w.writeAll("~0"),
                '/' => try w.writeAll("~1"),
                else => try w.writeByte(b),
            },
        }
    }
};

/// A query, parsed.
pub const Query = struct {
    segments: []const Segment,

    /// Parses `text`.
    pub fn parse(arena: Allocator, text: []const u8, options: ParseOptions) ParseError!Query {
        if (options.limits.input_bytes.compare(.fromRaw(text.len)) == .lt) return error.InputLimit;
        var p: Parser = .{ .arena = arena, .text = text, .most = options.limits.depth };
        errdefer if (options.diagnostics) |d| {
            d.offset = p.at;
        };
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidQuery;
        try p.expect("$");
        const all = try p.segments(0);
        if (p.at != text.len) return error.InvalidQuery;
        return .{ .segments = all.list };
    }

    /// What the query selects in `document`, in the order the RFC has: a
    /// value selected twice is there twice.
    pub fn select(query: Query, arena: Allocator, document: Value, options: SelectOptions) SelectError![]const Node {
        var run: Run = .{ .arena = arena, .root = document, .options = options };
        return run.nodes(.{ .value = document, .place = null }, query.segments, true);
    }
};

const Segment = struct { descendant: bool, selectors: []const Selector };
const Selector = union(enum) {
    name: []const u8,
    wildcard,
    index: i64,
    slice: struct { start: ?i64, end: ?i64, step: i64 },
    filter: Test,
};
/// What a filter asks of a value.
const Test = union(enum) {
    any: []const Test,
    all: []const Test,
    not: *const Test,
    exists: Inner,
    compare: struct { op: Comparison, left: Operand, right: Operand },
    /// `match` where `whole`, and `search`.
    matches: struct { whole: bool, text: Operand, pattern: Operand },
};
const Comparison = enum { equal, unequal, less, at_most, greater, at_least };
/// What stands for a value, or for none.
const Operand = union(enum) {
    literal: Value,
    /// Of a query that selects one node at most.
    single: Inner,
    length: *const Operand,
    count: Inner,
    value: Inner,
};
/// A query in a filter, from the value tested or from the document.
const Inner = struct { current: bool, segments: []const Segment };

const Parser = struct {
    arena: Allocator,
    text: []const u8,
    at: usize = 0,
    /// How deep filters, parentheses and calls may nest.
    most: usize,

    const Segments = struct { list: []const Segment, singular: bool };

    fn peek(p: *const Parser) u8 {
        // No query holds a NUL, so it stands for the end.
        return if (p.at < p.text.len) p.text[p.at] else 0;
    }
    fn take(p: *Parser, token: []const u8) bool {
        if (!std.mem.startsWith(u8, p.text[p.at..], token)) return false;
        p.at += token.len;
        return true;
    }
    fn expect(p: *Parser, token: []const u8) ParseError!void {
        if (!p.take(token)) return error.InvalidQuery;
    }
    fn blank(p: *Parser) void {
        while (p.at < p.text.len and std.mem.findScalar(u8, " \t\r\n", p.text[p.at]) != null) p.at += 1;
    }

    /// The segments from here on, and whether they are names and indices alone,
    /// written as a singular query's are.
    fn segments(p: *Parser, depth: usize) ParseError!Segments {
        var list: std.ArrayList(Segment) = .empty;
        var singular = true;
        while (true) {
            const before = p.at;
            p.blank();
            const descendant = p.take("..");
            if (descendant) singular = false;
            if (p.peek() == '[') {
                p.at += 1;
                const opened = p.at;
                var selectors: std.ArrayList(Selector) = .empty;
                p.blank();
                try selectors.append(p.arena, try p.selector(depth));
                const bare = p.peek() == ']' and std.mem.findScalar(u8, " \t\r\n", p.text[opened]) == null;
                p.blank();
                while (p.take(",")) {
                    p.blank();
                    try selectors.append(p.arena, try p.selector(depth));
                    p.blank();
                }
                try p.expect("]");
                singular = singular and bare and selectors.items.len == 1 and (selectors.items[0] == .name or selectors.items[0] == .index);
                try list.append(p.arena, .{ .descendant = descendant, .selectors = selectors.items });
                continue;
            }
            if (!descendant and !p.take(".")) {
                p.at = before;
                return .{ .list = list.items, .singular = singular };
            }
            const one = try p.arena.create(Selector);
            if (p.take("*")) {
                one.* = .wildcard;
                singular = false;
            } else one.* = .{ .name = try p.shorthand() };
            try list.append(p.arena, .{ .descendant = descendant, .selectors = one[0..1] });
        }
    }

    fn shorthand(p: *Parser) ParseError![]const u8 {
        const start = p.at;
        while (p.at < p.text.len) : (p.at += 1) switch (p.text[p.at]) {
            'a'...'z', 'A'...'Z', '_', 0x80...0xff => {},
            '0'...'9' => if (p.at == start) return error.InvalidQuery,
            else => break,
        };
        return if (p.at == start) error.InvalidQuery else p.text[start..p.at];
    }

    fn selector(p: *Parser, depth: usize) ParseError!Selector {
        switch (p.peek()) {
            '"', '\'' => return .{ .name = try p.string() },
            '*' => {
                p.at += 1;
                return .wildcard;
            },
            '?' => {
                p.at += 1;
                p.blank();
                return .{ .filter = try p.either(depth + 1) };
            },
            else => {},
        }
        const start: ?i64 = if (p.peek() == ':') null else try p.index();
        const after = p.at;
        p.blank();
        if (!p.take(":")) {
            p.at = after;
            return .{ .index = start orelse return error.InvalidQuery };
        }
        p.blank();
        const end = try p.bound();
        var step: i64 = 1;
        const ended = p.at;
        p.blank();
        if (p.take(":")) {
            const colon = p.at;
            p.blank();
            if (try p.bound()) |s| step = s else p.at = colon;
        } else p.at = ended;
        return .{ .slice = .{ .start = start, .end = end, .step = step } };
    }

    fn bound(p: *Parser) ParseError!?i64 {
        return switch (p.peek()) {
            '-', '0'...'9' => try p.index(),
            else => null,
        };
    }

    /// An integer of I-JSON: no zero before others, none negative, and of 53
    /// bits.
    fn index(p: *Parser) ParseError!i64 {
        const start = p.at;
        if (p.peek() == '-') p.at += 1;
        const digits = p.at;
        while (std.ascii.isDigit(p.peek())) p.at += 1;
        const spelled = p.text[digits..p.at];
        if (spelled.len == 0 or (spelled[0] == '0' and (spelled.len > 1 or digits != start))) return error.InvalidQuery;
        const value = std.fmt.parseInt(i64, p.text[start..p.at], 10) catch return error.InvalidQuery;
        const most = (1 << 53) - 1;
        return if (value > most or value < -most) error.InvalidQuery else value;
    }

    fn string(p: *Parser) ParseError![]const u8 {
        const quote = p.text[p.at];
        p.at += 1;
        const start = p.at;
        var out: std.ArrayList(u8) = .empty;
        // What is not copied yet, up to the byte read.
        var from = start;
        while (true) {
            const b = p.peek();
            if (b < 0x20) return error.InvalidQuery;
            if (b == quote) {
                const rest = p.text[from..p.at];
                p.at += 1;
                if (from == start) return rest;
                try out.appendSlice(p.arena, rest);
                return out.items;
            }
            p.at += 1;
            if (b != '\\') continue;
            try out.appendSlice(p.arena, p.text[from .. p.at - 1]);
            const escaped = p.peek();
            p.at += 1;
            switch (escaped) {
                'b' => try out.append(p.arena, 8),
                'f' => try out.append(p.arena, 12),
                'n' => try out.append(p.arena, '\n'),
                'r' => try out.append(p.arena, '\r'),
                't' => try out.append(p.arena, '\t'),
                '/', '\\' => try out.append(p.arena, escaped),
                'u' => {
                    var scalar: u21 = try p.unit();
                    if (scalar >= 0xdc00 and scalar < 0xe000) return error.InvalidQuery;
                    if (scalar >= 0xd800 and scalar < 0xdc00) {
                        try p.expect("\\u");
                        const low = try p.unit();
                        if (low < 0xdc00 or low >= 0xe000) return error.InvalidQuery;
                        scalar = 0x10000 + ((scalar - 0xd800) << 10) + (low - 0xdc00);
                    }
                    var bytes: [4]u8 = undefined;
                    const len = std.unicode.utf8Encode(scalar, &bytes) catch return error.InvalidQuery;
                    try out.appendSlice(p.arena, bytes[0..len]);
                },
                else => if (escaped == quote) try out.append(p.arena, quote) else {
                    p.at -= 1;
                    return error.InvalidQuery;
                },
            }
            from = p.at;
        }
    }

    fn unit(p: *Parser) ParseError!u16 {
        if (p.text.len - p.at < 4) return error.InvalidQuery;
        var value: u16 = 0;
        for (p.text[p.at..][0..4]) |b| value = (value << 4) | (std.fmt.charToDigit(b, 16) catch return error.InvalidQuery);
        p.at += 4;
        return value;
    }

    fn either(p: *Parser, depth: usize) ParseError!Test {
        if (depth > p.most) return error.DepthLimit;
        return p.joined(depth, "||", both, "any");
    }
    fn both(p: *Parser, depth: usize) ParseError!Test {
        return p.joined(depth, "&&", basic, "all");
    }
    fn joined(p: *Parser, depth: usize, token: []const u8, comptime part: fn (*Parser, usize) ParseError!Test, comptime tag: []const u8) ParseError!Test {
        const first = try part(p, depth);
        var list: std.ArrayList(Test) = .empty;
        while (true) {
            const before = p.at;
            p.blank();
            if (!p.take(token)) {
                p.at = before;
                return if (list.items.len == 0) first else @unionInit(Test, tag, list.items);
            }
            if (list.items.len == 0) try list.append(p.arena, first);
            p.blank();
            try list.append(p.arena, try part(p, depth));
        }
    }

    fn basic(p: *Parser, depth: usize) ParseError!Test {
        const not = p.take("!");
        if (not) p.blank();
        var result: Test = undefined;
        if (p.take("(")) {
            p.blank();
            result = try p.either(depth + 1);
            p.blank();
            try p.expect(")");
        } else {
            const start = p.at;
            const left = try p.term(depth);
            const before = p.at;
            p.blank();
            const op: ?Comparison = if (p.take("==")) .equal else if (p.take("!=")) .unequal else if (p.take("<=")) .at_most else if (p.take(">=")) .at_least else if (p.take("<")) .less else if (p.take(">")) .greater else null;
            if (op != null and !not) {
                p.blank();
                const middle = p.at;
                const right = try p.term(depth);
                result = .{ .compare = .{ .op = op.?, .left = try p.comparable(left, start), .right = try p.comparable(right, middle) } };
            } else {
                p.at = before;
                result = switch (left) {
                    .query => |q| .{ .exists = q.inner },
                    .logical => |t| t,
                    .operand => {
                        p.at = start;
                        return error.InvalidQuery;
                    },
                };
            }
        }
        if (!not) return result;
        const inside = try p.arena.create(Test);
        inside.* = result;
        return .{ .not = inside };
    }

    /// A literal, a query or a call: what a comparison's side, a test and an
    /// argument are each one of.
    const Term = union(enum) {
        operand: Operand,
        query: struct { inner: Inner, singular: bool },
        logical: Test,
    };

    fn comparable(p: *Parser, t: Term, start: usize) ParseError!Operand {
        switch (t) {
            .operand => |o| return o,
            .query => |q| if (q.singular) return .{ .single = q.inner },
            .logical => {},
        }
        p.at = start;
        return error.InvalidQuery;
    }

    fn term(p: *Parser, depth: usize) ParseError!Term {
        switch (p.peek()) {
            '"', '\'' => return .{ .operand = .{ .literal = .{ .string = try p.string() } } },
            '-', '0'...'9' => return .{ .operand = .{ .literal = .{ .number = try p.number() } } },
            '$', '@' => {
                const current = p.text[p.at] == '@';
                p.at += 1;
                if (depth > p.most) return error.DepthLimit;
                const all = try p.segments(depth);
                return .{ .query = .{ .inner = .{ .current = current, .segments = all.list }, .singular = all.singular } };
            },
            'a'...'z' => {},
            else => return error.InvalidQuery,
        }
        const start = p.at;
        while (p.at < p.text.len) : (p.at += 1) switch (p.text[p.at]) {
            'a'...'z', '0'...'9', '_' => {},
            else => break,
        };
        const name = p.text[start..p.at];
        if (!p.take("(")) {
            const literal: Value = if (std.mem.eql(u8, name, "true")) .{ .boolean = true } else if (std.mem.eql(u8, name, "false")) .{ .boolean = false } else if (std.mem.eql(u8, name, "null")) .null_value else {
                p.at = start;
                return error.InvalidQuery;
            };
            return .{ .operand = .{ .literal = literal } };
        }
        if (depth >= p.most) return error.DepthLimit;
        const function = std.meta.stringToEnum(enum { length, count, value, match, search }, name) orelse {
            p.at = start;
            return error.UnknownFunction;
        };
        p.blank();
        const result: Term = switch (function) {
            .length => blk: {
                const of = try p.arena.create(Operand);
                of.* = try p.argument(depth);
                break :blk .{ .operand = .{ .length = of } };
            },
            .count => .{ .operand = .{ .count = try p.nodesArgument(depth) } },
            .value => .{ .operand = .{ .value = try p.nodesArgument(depth) } },
            .match, .search => blk: {
                const text = try p.argument(depth);
                p.blank();
                try p.expect(",");
                p.blank();
                break :blk .{ .logical = .{ .matches = .{ .whole = function == .match, .text = text, .pattern = try p.argument(depth) } } };
            },
        };
        p.blank();
        try p.expect(")");
        return result;
    }

    fn argument(p: *Parser, depth: usize) ParseError!Operand {
        const start = p.at;
        return p.comparable(try p.term(depth + 1), start);
    }
    fn nodesArgument(p: *Parser, depth: usize) ParseError!Inner {
        const start = p.at;
        switch (try p.term(depth + 1)) {
            .query => |q| return q.inner,
            .operand, .logical => {
                p.at = start;
                return error.InvalidQuery;
            },
        }
    }

    fn number(p: *Parser) ParseError![]const u8 {
        const start = p.at;
        if (p.peek() == '-') p.at += 1;
        const digits = p.at;
        while (std.ascii.isDigit(p.peek())) p.at += 1;
        if (p.at == digits or (p.text[digits] == '0' and p.at > digits + 1)) return error.InvalidQuery;
        if (p.take(".")) try p.someDigits();
        if (p.take("e") or p.take("E")) {
            if (!p.take("+")) _ = p.take("-");
            try p.someDigits();
        }
        return p.text[start..p.at];
    }
    fn someDigits(p: *Parser) ParseError!void {
        const start = p.at;
        while (std.ascii.isDigit(p.peek())) p.at += 1;
        if (p.at == start) return error.InvalidQuery;
    }
};

/// One selection.
const Run = struct {
    arena: Allocator,
    root: Value,
    options: SelectOptions,
    seen: usize = 0,
    worked: usize = 0,

    fn see(run: *Run) SelectError!void {
        if (run.seen >= run.options.limits.items) return error.ItemLimit;
        run.seen += 1;
    }
    fn work(run: *Run, bytes: usize) SelectError!void {
        if (bytes > run.options.limits.work - run.worked) return error.WorkLimit;
        run.worked += bytes;
    }

    /// What `segments` select from `start`, each with its place where `placed`.
    fn nodes(run: *Run, start: Node, segments: []const Segment, placed: bool) SelectError![]const Node {
        var from: []const Node = try run.arena.dupe(Node, &.{start});
        for (segments) |segment| {
            var next: std.ArrayList(Node) = .empty;
            for (from) |node| try run.segmentOf(segment, node, placed, &next, 0);
            from = next.items;
        }
        return from;
    }

    fn segmentOf(run: *Run, segment: Segment, node: Node, placed: bool, out: *std.ArrayList(Node), depth: usize) SelectError!void {
        for (segment.selectors) |selector| try run.selected(selector, node, placed, out);
        if (!segment.descendant) return;
        if (depth >= run.options.limits.depth) switch (node.value) {
            .array, .object => return error.DepthLimit,
            .null_value, .boolean, .number, .string => return,
        };
        switch (node.value) {
            .array => |items| for (items, 0..) |item, i| {
                try run.see();
                try run.segmentOf(segment, try run.child(node, item, .{ .index = i }, placed), placed, out, depth + 1);
            },
            .object => |members| for (members) |member| {
                try run.see();
                try run.segmentOf(segment, try run.child(node, member.value, .{ .name = member.key }, placed), placed, out, depth + 1);
            },
            .null_value, .boolean, .number, .string => {},
        }
    }

    fn child(run: *Run, node: Node, value: Value, step: Place.Step, placed: bool) SelectError!Node {
        if (!placed) return .{ .value = value, .place = null };
        const place = try run.arena.create(Place);
        place.* = .{ .parent = node.place, .step = step };
        return .{ .value = value, .place = place };
    }

    fn selected(run: *Run, selector: Selector, node: Node, placed: bool, out: *std.ArrayList(Node)) SelectError!void {
        switch (selector) {
            .name => |name| {
                const value = try run.memberOf(node.value, name) orelse return;
                try out.append(run.arena, try run.child(node, value, .{ .name = name }, placed));
            },
            .index => |i| {
                const at = elementOf(node.value, i) orelse return;
                try run.see();
                try out.append(run.arena, try run.child(node, node.value.array[at], .{ .index = at }, placed));
            },
            .slice => |s| {
                if (node.value != .array or s.step == 0) return;
                const items = node.value.array;
                const len: i64 = @intCast(items.len);
                const up = s.step > 0;
                const start = s.start orelse if (up) 0 else len - 1;
                const end = s.end orelse if (up) len else -len - 1;
                const first = if (start >= 0) start else len + start;
                const last = if (end >= 0) end else len + end;
                const lower = if (up) std.math.clamp(first, 0, len) else std.math.clamp(last, -1, len - 1);
                const upper = if (up) std.math.clamp(last, 0, len) else std.math.clamp(first, -1, len - 1);
                var i = if (up) lower else upper;
                while (if (up) i < upper else lower < i) : (i += s.step) {
                    try run.see();
                    const at: usize = @intCast(i);
                    try out.append(run.arena, try run.child(node, items[at], .{ .index = at }, placed));
                }
            },
            .wildcard => try run.children(node, null, placed, out),
            .filter => |asked| try run.children(node, asked, placed, out),
        }
    }

    /// The values right in `node`, those `asked` holds of.
    fn children(run: *Run, node: Node, asked: ?Test, placed: bool, out: *std.ArrayList(Node)) SelectError!void {
        switch (node.value) {
            .array => |items| for (items, 0..) |item, i| {
                try run.see();
                if (asked) |t| if (!try run.holds(t, item)) continue;
                try out.append(run.arena, try run.child(node, item, .{ .index = i }, placed));
            },
            .object => |members| for (members) |member| {
                try run.see();
                if (asked) |t| if (!try run.holds(t, member.value)) continue;
                try out.append(run.arena, try run.child(node, member.value, .{ .name = member.key }, placed));
            },
            .null_value, .boolean, .number, .string => {},
        }
    }

    fn memberOf(run: *Run, value: Value, name: []const u8) SelectError!?Value {
        try run.see();
        if (value != .object) return null;
        try run.work(value.object.len);
        return value.get(name);
    }

    fn holds(run: *Run, asked: Test, current: Value) SelectError!bool {
        switch (asked) {
            .any => |list| {
                for (list) |t| if (try run.holds(t, current)) return true;
                return false;
            },
            .all => |list| {
                for (list) |t| if (!try run.holds(t, current)) return false;
                return true;
            },
            .not => |t| return !try run.holds(t.*, current),
            .exists => |inner| return (try run.innerNodes(inner, current)).len != 0,
            .compare => |c| {
                const left = try run.valueOf(c.left, current);
                const right = try run.valueOf(c.right, current);
                return switch (c.op) {
                    .equal => run.equal(left, right),
                    .unequal => !try run.equal(left, right),
                    .less => run.less(left, right),
                    .greater => run.less(right, left),
                    .at_most => try run.less(left, right) or try run.equal(left, right),
                    .at_least => try run.less(right, left) or try run.equal(left, right),
                };
            },
            .matches => |m| {
                const matcher = run.options.matcher orelse return error.MatcherMissing;
                const text = try run.valueOf(m.text, current) orelse return false;
                const pattern = try run.valueOf(m.pattern, current) orelse return false;
                if (text != .string or pattern != .string) return false;
                try run.work(text.string.len);
                return matcher.matches(matcher.context, pattern.string, text.string, m.whole);
            },
        }
    }

    fn innerNodes(run: *Run, inner: Inner, current: Value) SelectError![]const Node {
        return run.nodes(.{ .value = if (inner.current) current else run.root, .place = null }, inner.segments, false);
    }

    /// The value `operand` stands for, or null for none.
    fn valueOf(run: *Run, operand: Operand, current: Value) SelectError!?Value {
        switch (operand) {
            .literal => |value| return value,
            .single => |inner| {
                var value = if (inner.current) current else run.root;
                for (inner.segments) |segment| switch (segment.selectors[0]) {
                    .name => |name| value = try run.memberOf(value, name) orelse return null,
                    .index => |i| {
                        const at = elementOf(value, i) orelse return null;
                        value = value.array[at];
                    },
                    // The parser takes a query of names and indices alone here.
                    .wildcard, .slice, .filter => return null,
                };
                return value;
            },
            .length => |of| {
                const length = switch (try run.valueOf(of.*, current) orelse return null) {
                    .string => |s| blk: {
                        try run.work(s.len);
                        // A `Value`'s text is UTF-8: a character starts at each byte that continues none.
                        var n: usize = 0;
                        for (s) |b| n += @intFromBool(b & 0xc0 != 0x80);
                        break :blk n;
                    },
                    .array => |items| items.len,
                    .object => |members| members.len,
                    .null_value, .boolean, .number => return null,
                };
                return try run.integer(length);
            },
            .count => |inner| return try run.integer((try run.innerNodes(inner, current)).len),
            .value => |inner| {
                const list = try run.innerNodes(inner, current);
                return if (list.len == 1) list[0].value else null;
            },
        }
    }

    fn integer(run: *Run, n: usize) SelectError!Value {
        return .{ .number = try run.arena.print("{d}", .{n}) };
    }

    fn equal(run: *Run, left: ?Value, right: ?Value) SelectError!bool {
        const a = left orelse return right == null;
        const b = right orelse return false;
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        switch (a) {
            .null_value, .boolean => {},
            .number => |x| try run.work(x.len +| b.number.len),
            .string => |x| try run.work(x.len),
            .array, .object => {
                // Whatever the two are, `eql` goes over the smaller at most
                // once for each member of an object: it is charged as that,
                // and `size` charges the bytes.
                const most = @min(try run.size(a, 0), try run.size(b, 0));
                try run.work(most *| most);
            },
        }
        return a.eql(b);
    }

    /// How many values are in `value`, each counted as looked at.
    fn size(run: *Run, value: Value, depth: usize) SelectError!usize {
        if (depth > run.options.limits.depth) return error.DepthLimit;
        try run.see();
        var n: usize = 1;
        switch (value) {
            .array => |items| for (items) |item| {
                n += try run.size(item, depth + 1);
            },
            .object => |members| for (members) |member| {
                try run.work(member.key.len);
                n += try run.size(member.value, depth + 1);
            },
            .number, .string => |bytes| try run.work(bytes.len),
            .null_value, .boolean => {},
        }
        return n;
    }

    /// Whether `left` is less than `right`, which only two numbers or two
    /// strings can be: strings by their characters.
    fn less(run: *Run, left: ?Value, right: ?Value) SelectError!bool {
        const a = left orelse return false;
        const b = right orelse return false;
        if (a == .number and b == .number) {
            try run.work(a.number.len +| b.number.len);
            return json5_tokens.lessNumber(a.number, b.number);
        }
        if (a != .string or b != .string) return false;
        try run.work(@min(a.string.len, b.string.len));
        return std.mem.order(u8, a.string, b.string) == .lt;
    }
};

/// The place in `value` that `i` names, from the end where it is negative.
fn elementOf(value: Value, i: i64) ?usize {
    if (value != .array) return null;
    const at = if (i >= 0) i else i + @as(i64, @intCast(value.array.len));
    return if (at >= 0 and at < value.array.len) @intCast(at) else null;
}
