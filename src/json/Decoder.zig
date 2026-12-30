//! JSON text as immediate core events, read in one pass straight off the
//! input: no token tape, no tokenizer state machine between the bytes and the
//! event. A container's frame says what may come next in it; a string is found
//! a vector at a time and borrowed from the input unless it has an escape.
const std = @import("std");
const aegis = @import("aegis");
const limit = @import("../core/limit.zig");
const core = @import("../core.zig");
const key_index = @import("../core/key_index.zig");
const numbers = @import("number.zig");
const strings = @import("text.zig");
const json5_tokens = @import("json5.zig");
/// JSON's three dialects are one format: a `Raw` read from JSONC or JSON5
/// holds the text as it was written.
pub const Format = enum { json };
/// What JSON can hold. JSON5 holds the floats that are not finite as well.
pub const capabilities: core.Capabilities = .{ .map_keys = .text_only, .bytes = false, .named_shapes = false, .nonfinite_floats = false, .variant_record = true, .max_integer_bits = std.math.maxInt(usize), .utf8_text = true };
const json_format = Format;
const json_capabilities = capabilities;
const json5_capabilities: core.Capabilities = blk: {
    var with_nonfinite = capabilities;
    with_nonfinite.nonfinite_floats = true;
    break :blk with_nonfinite;
};

/// The JSON a decoder reads: JSON; JSONC, whose comments (`//`, `/* */`) are
/// whitespace and whose containers may end in a comma; or JSON5, which is
/// JSONC with keys as identifiers, strings in single quotes and across lines,
/// more escapes, more numbers and more white space (`json5.zig`).
pub const Grammar = enum { json, jsonc, json5 };

/// Which of the containers open are objects, a bit each: what checking a value
/// by its grammar alone holds of a level, so a value nested as deep as its
/// bytes can spell costs a bit for every two of them, and no stack.
const Nested = struct {
    first: [words]u64 = undefined,
    more: std.ArrayList(u64) = .empty,
    depth: usize = 0,

    const words = 16;

    fn deinit(nested: *Nested, allocator: std.mem.Allocator) void {
        nested.more.deinit(allocator);
        nested.* = undefined;
    }
    fn push(nested: *Nested, allocator: std.mem.Allocator, object: bool) error{OutOfMemory}!void {
        const at = nested.depth / 64;
        if (at >= words and at - words == nested.more.items.len) try nested.more.append(allocator, 0);
        const word = nested.wordOf(at);
        const bit = @as(u64, 1) << @intCast(nested.depth % 64); // safe: under 64.
        if (object) word.* |= bit else word.* &= ~bit;
        nested.depth += 1;
    }
    fn pop(nested: *Nested) void {
        nested.depth -= 1;
    }
    /// Whether the innermost container open is an object.
    fn inObject(nested: *Nested) bool {
        const last = nested.depth - 1;
        const bit = @as(u64, 1) << @intCast(last % 64); // safe: under 64.
        return nested.wordOf(last / 64).* & bit != 0;
    }
    fn wordOf(nested: *Nested, at: usize) *u64 {
        return if (at < words) &nested.first[at] else &nested.more.items[at - words];
    }
};

/// The decoder of a dialect. The dialect is fixed when the type is made, so
/// JSON pays nothing for the others.
pub fn Dialect(comptime grammar: Grammar) type {
    const jsonc = grammar != .json;
    const json5 = grammar == .json5;
    return struct {
        pub const Format = json_format;
        pub const Error = core.DecodeError;
        pub const capabilities = if (json5) json5_capabilities else json_capabilities;
        pub const parseInteger = if (json5) json5_tokens.integer else numbers.integer;
        pub const parseFloat = if (json5) json5_tokens.floating else numbers.floating;
        /// Where a container is: what its next byte may be.
        const State = enum(u8) {
            /// Just opened: a member, or the close.
            first,
            /// After a comma: a member.
            member,
            /// After a key and its colon: the value.
            value,
            /// After a member: a comma or the close.
            after,
        };
        /// `check_keys`: whether this object's keys are remembered to refuse one given
        /// twice. An object read as a typed record is not: mapping checks its keys.
        // a parser's frame, whose transitions are its grammar: the next byte or event decides the edge, and one no edge takes is a syntax error, held to the format's suite and fuzzed
        const Frame = struct { object: bool, check_keys: bool, state: State, key_start: usize };

        input: []const u8,
        /// The next unread byte, whitespace already passed over.
        at: usize,
        /// Where the last token ended, before the whitespace after it.
        last_end: usize,
        allocator: std.mem.Allocator,
        frames: [128]Frame,
        extra: std.ArrayList(Frame),
        depth: usize,
        /// The names of the objects open, to refuse one given twice.
        names: key_index.OpenNames,
        /// What the reading accepts of the text: whether an object's keys are
        /// checked for one given twice, and what text that is not Unicode is.
        accepting: Accepting,
        root_done: bool,
        /// Whether the input is only being checked, as a value about to be written
        /// as it is: a string with an escape in it is checked and its length
        /// counted, and not unescaped, since nothing will read it; keys are told
        /// apart by what they spell, escapes read as they go.
        checking: bool,
        /// Where a tape's writer has strings unescaped (`initTape`), and not
        /// into the operation's storage.
        unescaped: ?*aegis.Region.Tail(u8),
        const Self = @This();
        const Accepting = struct { reject_duplicates: bool, unicode: strings.Unicode };

        /// Starts `self` over `bytes`, which the caller has charged to `c.input`. It
        /// is built where it lies, field by field: its frames and keys are kilobytes
        /// that a struct literal would build elsewhere and copy, unread.
        pub fn init(self: *Self, c: *core.Context, bytes: []const u8) void {
            self.begin(bytes, 0, c.allocator(), .{
                .reject_duplicates = c.acceptance.duplicates == .reject,
                .unicode = c.acceptance.invalid_unicode,
            });
        }
        /// Starts `self` over `bytes` as a tape's writer reads it: a string with
        /// an escape in it, or under `.replace` a byte that is not UTF-8, is
        /// unescaped onto the end of `unescaped` and handed over `.transient`.
        pub fn initTape(self: *Self, c: *core.Context, bytes: []const u8, unescaped: *aegis.Region.Tail(u8)) void {
            self.init(c, bytes);
            self.unescaped = unescaped;
        }
        /// Starts over `bytes`, reading from where the whitespace after `from` ends.
        fn begin(self: *Self, bytes: []const u8, from: usize, allocator: std.mem.Allocator, accepting: Accepting) void {
            self.input = bytes;
            self.at = self.space(from);
            self.last_end = self.at;
            self.allocator = allocator;
            self.extra = .empty;
            self.depth = 0;
            self.names.init();
            self.accepting = accepting;
            self.root_done = false;
            self.checking = false;
            self.unescaped = null;
        }
        pub fn deinit(self: *Self) void {
            self.extra.deinit(self.allocator);
            self.names.deinit(self.allocator);
            self.* = undefined;
        }
        /// Where the next token begins, or the comma before it.
        pub fn offset(self: *const Self) usize {
            return self.at;
        }
        /// A value's bytes, without the separator and whitespace before it or the
        /// whitespace after it. `end` is where the next token begins; the value ended
        /// where the last one did.
        pub fn raw(self: *const Self, start: usize, end: usize) core.Span {
            const from = self.leading(start);
            const to = if (end == self.at) self.last_end else end;
            // `from` and `to` are positions the decoder reached in its own input (past the separator, and the last token's end), each at most its length
            return .{ .bytes = self.input[from..@max(from, to)], .lifetime = .borrowed };
        }
        /// Starts `into` over a value already read, as the root of its own input.
        pub fn replay(self: *const Self, into: *Self, from: usize, end: usize) void {
            const bounded = self.input[0..end];
            into.begin(bounded, from, self.allocator, self.accepting);
            into.at = into.leading(from);
            into.last_end = into.at;
        }
        /// Where the root value ended, for a reader that takes a value from the front
        /// of its input and leaves the rest.
        pub fn rootEnd(self: *const Self) ?usize {
            return if (self.root_done) self.last_end else null;
        }

        fn blank(bytes: []const u8, from: usize) usize {
            var at = from;
            while (at < bytes.len) : (at += 1) switch (bytes[at]) {
                ' ', '\t', '\r', '\n' => {},
                else => break,
            };
            return at;
        }
        /// Past the whitespace from `from`, and in JSONC and JSON5 the comments in
        /// it. A comment that does not end stops it at its `/`, where the next
        /// token is then a syntax error.
        inline fn space(self: *const Self, from: usize) usize {
            return spaceIn(self.input, from);
        }
        /// `space` in `bytes`.
        pub inline fn spaceIn(bytes: []const u8, from: usize) usize {
            if (json5) return json5_tokens.space(bytes, from);
            const at = blank(bytes, from);
            return if (jsonc) comments(bytes, at) else at;
        }
        fn comments(bytes: []const u8, from: usize) usize {
            var at = from;
            while (at + 1 < bytes.len and bytes[at] == '/') {
                switch (bytes[at + 1]) {
                    '/' => at = blank(bytes, std.mem.findScalarPos(u8, bytes, at + 2, '\n') orelse bytes.len),
                    '*' => at = blank(bytes, (std.mem.findPos(u8, bytes, at + 2, "*/") orelse return at) + 2),
                    else => return at,
                }
            }
            return at;
        }
        /// Past the whitespace and one comma or colon before a value.
        fn leading(self: *const Self, from: usize) usize {
            return leadingIn(self.input, from);
        }
        /// `leading` in `bytes`.
        pub fn leadingIn(bytes: []const u8, from: usize) usize {
            var at = spaceIn(bytes, from);
            if (at < bytes.len and (bytes[at] == ',' or bytes[at] == ':')) at = spaceIn(bytes, at + 1);
            return at;
        }
        /// After a comma, whether a JSONC or JSON5 container ends there instead of
        /// going on.
        inline fn trailing(self: *const Self, object: bool) bool {
            return jsonc and self.at < self.input.len and self.input[self.at] == closer(object);
        }
        fn failure(c: *core.Context, err: anyerror) Error {
            return switch (err) {
                error.OutOfMemory => if (c.allocation_limited) error.AllocationLimit else error.OutOfMemory,
                else => error.SyntaxError,
            };
        }
        inline fn frame(self: *Self) *Frame {
            const i = self.depth - 1;
            return if (i < self.frames.len) &self.frames[i] else &self.extra.items[i - self.frames.len];
        }
        inline fn push(self: *Self, c: *core.Context, object: bool, check_keys: bool) Error!void {
            if (self.depth >= c.limits.depth) return error.DepthLimit;
            return self.nest(c, object, check_keys);
        }
        inline fn nest(self: *Self, c: *core.Context, object: bool, check_keys: bool) Error!void {
            const entry: Frame = .{ .object = object, .check_keys = check_keys, .state = .first, .key_start = self.names.mark() };
            if (self.depth < self.frames.len) self.frames[self.depth] = entry else self.extra.append(self.allocator, entry) catch |err| return failure(c, err);
            self.depth += 1;
        }
        /// Ends a token at `to`: the whitespace after it is passed over.
        inline fn finish(self: *Self, to: usize) void {
            self.last_end = to;
            self.at = self.space(to);
        }
        fn close(self: *Self) core.Event {
            const entry = self.frame().*;
            if (self.depth > self.frames.len) _ = self.extra.pop();
            self.depth -= 1;
            self.names.reset(entry.key_start);
            if (self.depth == 0) self.root_done = true;
            self.finish(self.at + 1);
            return .end;
        }
        /// Refuses `name` where the object on top has it already, and else keeps
        /// it. `written`: whether its names are as written, escapes and all, as
        /// a value passed over or checked has them, and not unescaped.
        /// One object's are all one or the other: `key` reads each of them, under a
        /// `checking` set before the first, or `passContainer` passes it over whole.
        fn remember(self: *Self, c: *core.Context, name: []const u8, written: bool) Error!void {
            const kept = if (written)
                self.names.add(self.allocator, c, self.frame().key_start, name, Written{ .unicode = self.accepting.unicode })
            else
                self.names.add(self.allocator, c, self.frame().key_start, name, key_index.Bytes{});
            kept catch |err| return switch (err) {
                error.OutOfMemory => failure(c, err),
                else => |e| e,
            };
        }
        /// Names as written, which are one where they spell the same text.
        const Written = struct {
            unicode: strings.Unicode,

            /// Different bytes spell different text unless an escape is in one, or
            /// under `.replace` a byte that is not UTF-8.
            pub fn same(w: Written, a: []const u8, b: []const u8) bool {
                if (std.mem.eql(u8, a, b)) return true;
                if (w.plain(a) and w.plain(b)) return false;
                return if (json5) json5_tokens.sameText(a, b, w.unicode) else strings.sameText(a, b, w.unicode);
            }
            /// The hash of the text a name spells.
            pub fn hash(w: Written, name: []const u8) u64 {
                if (w.plain(name)) return std.hash.Wyhash.hash(0, name);
                const Unescaped = if (json5) json5_tokens.Unescaped else strings.Unescaped;
                var spelled: Unescaped = .{ .rest = name, .unicode = w.unicode };
                var h: std.hash.Wyhash = .init(0);
                var buffer: [64]u8 = undefined;
                var n: usize = 0;
                while (spelled.next()) |b| {
                    buffer[n] = b;
                    n += 1;
                    if (n < buffer.len) continue;
                    h.update(&buffer);
                    n = 0;
                }
                h.update(buffer[0..n]);
                return h.final();
            }
            /// Whether a name is certain to spell its own bytes.
            fn plain(w: Written, name: []const u8) bool {
                return w.unicode == .refuse and std.mem.findScalar(u8, name, '\\') == null;
            }
        };
        inline fn byte(self: *const Self) Error!u8 {
            return if (self.at < self.input.len) self.input[self.at] else error.SyntaxError;
        }

        /// Whether the container being read is over, without reading a member of it.
        pub fn atEnd(self: *Self) Error!bool {
            if (self.depth == 0) return false;
            const f = self.frame();
            switch (f.state) {
                .first => return try self.byte() == closer(f.object),
                .member, .value => return false,
                .after => {
                    const b = try self.byte();
                    if (b == closer(f.object)) return true;
                    if (b != ',') return error.SyntaxError;
                    self.at = self.space(self.at + 1);
                    if (self.trailing(f.object)) {
                        f.state = .first;
                        return true;
                    }
                    f.state = .member;
                    return false;
                },
            }
        }
        inline fn closer(object: bool) u8 {
            return if (object) '}' else ']';
        }

        pub fn next(self: *Self, c: *core.Context, request: core.Request) Error!core.Event {
            if (self.depth == 0) {
                if (self.root_done) return error.SyntaxError;
                return self.value(c, request);
            }
            const f = self.frame();
            switch (f.state) {
                .first => if (try self.byte() == closer(f.object)) return self.close(),
                .member => {},
                .value => {
                    f.state = .after;
                    return self.value(c, request);
                },
                .after => {
                    const b = try self.byte();
                    if (b == closer(f.object)) return self.close();
                    if (b != ',') return error.SyntaxError;
                    self.at = self.space(self.at + 1);
                    if (self.trailing(f.object)) return self.close();
                },
            }
            if (f.object) {
                f.state = .value;
                return self.key(c, f.check_keys);
            }
            f.state = .after;
            return self.value(c, request);
        }

        /// The next key of the object on top, the comma before it and the colon after
        /// it taken, or `null` where the object closes, the close taken.
        pub inline fn memberKey(self: *Self, c: *core.Context) Error!?core.Span {
            const f = self.frame();
            switch (f.state) {
                .first => if (try self.byte() == '}') {
                    _ = self.close();
                    return null;
                },
                .member => {},
                .after => {
                    const b = try self.byte();
                    if (b == '}') {
                        _ = self.close();
                        return null;
                    }
                    if (b != ',') return error.SyntaxError;
                    self.at = self.space(self.at + 1);
                    if (self.trailing(true)) {
                        _ = self.close();
                        return null;
                    }
                },
                .value => return error.SyntaxError,
            }
            f.state = .value;
            return (try self.key(c, f.check_keys)).text;
        }

        /// Where one member of the object on top lies: what `memberKey` and
        /// `pass` find of it, read in one step.
        pub const MemberSpan = struct {
            /// The name's body, escapes as written.
            name: []const u8,
            /// Whether there is an escape in it.
            escaped: bool,
            /// The `,` before the member, or where the object's first member
            /// begins.
            separator: usize,
            value_start: usize,
            value_end: usize,
        };

        /// The next member of the object on top, its value passed over as
        /// `pass` passes over one, or `null` where the object closes, the close
        /// taken: `memberKey` then `pass`, checked and charged as they are, in
        /// one step whose position stays in a register for keys, numbers and
        /// words, the common members of a record.
        /// `count` is the members read so far, held to `container_items`.
        pub inline fn passMember(self: *Self, c: *core.Context, count: *usize) Error!?MemberSpan {
            return self.passMemberChecked(c, count, .strict);
        }
        /// `passMember`, its value checked as `check` says.
        pub inline fn passMemberChecked(self: *Self, c: *core.Context, count: *usize, comptime check: core.RawCheck) Error!?MemberSpan {
            const f = self.frame();
            const bytes = self.input;
            var at = self.at;
            var separator = at;
            switch (f.state) {
                .first => if (at < bytes.len and bytes[at] == '}') {
                    _ = self.close();
                    return null;
                },
                .member => {},
                .after => {
                    if (at >= bytes.len) return error.SyntaxError;
                    if (bytes[at] == '}') {
                        _ = self.close();
                        return null;
                    }
                    if (bytes[at] != ',') return error.SyntaxError;
                    separator = at;
                    at = self.space(at + 1);
                    if (jsonc and at < bytes.len and bytes[at] == '}') {
                        self.at = at;
                        _ = self.close();
                        return null;
                    }
                },
                .value => return error.SyntaxError,
            }
            // The key.
            if (json5) return self.passMember5(c, count, at, separator, check);
            if (at >= bytes.len or bytes[at] != '"') return error.SyntaxError;
            const body = bytes[at + 1 ..];
            const found = strings.specialNear(body) orelse strings.special(body);
            var name_len = found.at;
            var escaped = !(found.at < body.len and body[found.at] == '"');
            if (!escaped and found.non_ascii and !std.unicode.utf8ValidateSlice(body[0..found.at])) {
                if (self.accepting.unicode == .refuse) return error.SyntaxError;
                // Read again below, its bad bytes as U+FFFD.
                escaped = true;
            }
            if (!escaped) {
                try c.span(found.at, true);
            } else {
                name_len = (try strings.end(body, self.accepting.unicode)).at;
                try c.span(strings.unescapedLength(body[0..name_len], self.accepting.unicode), true);
            }
            const name = body[0..name_len];
            if (f.check_keys) try self.remember(c, name, true);
            if (count.* >= c.limits.container_items) return error.ItemLimit;
            count.* += 1;
            try c.node();
            try c.chargeWork(name_len);
            at = self.space(at + name_len + 2);
            if (at >= bytes.len or bytes[at] != ':') return error.SyntaxError;
            at = self.space(at + 1);
            // The value.
            f.state = .after;
            switch (check) {
                .strict => try self.passAt(c, at),
                .syntax => {
                    self.at = at;
                    try self.passNested(c);
                },
            }
            return .{ .name = name, .escaped = escaped, .separator = separator, .value_start = at, .value_end = self.last_end };
        }
        /// `passMember` in JSON5 from its key at `at` on: a key in either quote,
        /// or an identifier name, whose escapes are only ever `\u`.
        fn passMember5(self: *Self, c: *core.Context, count: *usize, key_at: usize, separator: usize, comptime check: core.RawCheck) Error!?MemberSpan {
            const f = self.frame();
            const bytes = self.input;
            const unicode = self.accepting.unicode;
            if (key_at >= bytes.len) return error.SyntaxError;
            const quoted = bytes[key_at] == '"' or bytes[key_at] == '\'';
            const from = key_at + @intFromBool(quoted);
            var name_end: usize = undefined;
            var escaped: bool = undefined;
            if (quoted) {
                // `from` is one past the quote at `key_at`, which the line above checked is inside the input
                const found = try json5_tokens.end(bytes[from..], bytes[key_at], unicode);
                name_end = from + found.at;
                escaped = found.escaped;
            } else {
                const found = try json5_tokens.identifier(bytes, from);
                name_end = found.end;
                escaped = found.escaped;
            }
            // `name_end` is where `end` or `identifier` found the name to end, inside the input and past `from`
            const name = bytes[from..name_end];
            try c.span(if (escaped) json5_tokens.unescapedLength(name, unicode) else name.len, true);
            if (f.check_keys) try self.remember(c, name, true);
            if (count.* >= c.limits.container_items) return error.ItemLimit;
            count.* += 1;
            try c.node();
            try c.chargeWork(name.len);
            var at = self.space(name_end + @intFromBool(quoted));
            if (at >= bytes.len or bytes[at] != ':') return error.SyntaxError;
            at = self.space(at + 1);
            f.state = .after;
            switch (check) {
                .strict => try self.passAt(c, at),
                .syntax => {
                    self.at = at;
                    try self.passNested(c);
                },
            }
            return .{ .name = name, .escaped = escaped, .separator = separator, .value_start = at, .value_end = self.last_end };
        }

        /// A key matched against names a schema spells: which of them it is, if any,
        /// and the key itself.
        pub const Match = struct { index: ?usize, name: []const u8 };

        /// `memberKey`, matched against `names`. The one at `hint` is looked for
        /// first where the key lies, quotes and all, as a writer that keeps the
        /// schema's order puts it: when it is there, no string is read.
        pub inline fn memberOf(self: *Self, c: *core.Context, comptime names: []const []const u8, hint: usize) Error!?Match {
            const f = self.frame();
            switch (f.state) {
                .first => if (try self.byte() == '}') {
                    _ = self.close();
                    return null;
                },
                .member => {},
                .after => {
                    const b = try self.byte();
                    if (b == '}') {
                        _ = self.close();
                        return null;
                    }
                    if (b != ',') return error.SyntaxError;
                    self.at = self.space(self.at + 1);
                    if (self.trailing(true)) {
                        _ = self.close();
                        return null;
                    }
                },
                .value => return error.SyntaxError,
            }
            f.state = .value;
            if (!json5 and !f.check_keys and names.len != 0) switch (hint) {
                inline 0...names.len - 1 => |h| if (comptime literal(names[h])) |quoted| {
                    // the cursor never passes the input's end: it moves only through `finish`, to where a token ended
                    const rest = self.input[self.at..];
                    if (rest.len > quoted.len and startsWith(rest, quoted)) {
                        // Held to the key limit as a key read below is.
                        try c.span(names[h].len, true);
                        self.finish(self.at + quoted.len);
                        if (self.at >= self.input.len or self.input[self.at] != ':') return error.SyntaxError;
                        self.at = self.space(self.at + 1);
                        return .{ .index = h, .name = names[h] };
                    }
                },
                else => {},
            };
            const name = (try self.key(c, f.check_keys)).text.bytes;
            inline for (names, 0..) |spelling, k| {
                if (name.len == spelling.len and std.mem.eql(u8, name, spelling)) return .{ .index = k, .name = name };
            }
            return .{ .index = null, .name = name };
        }
        /// Whether `bytes`, at least as long, begin with `prefix`, spelled at compile
        /// time: a short one is compared a byte at a time with no call.
        inline fn startsWith(bytes: []const u8, comptime prefix: []const u8) bool {
            if (prefix.len > 24) return std.mem.eql(u8, bytes[0..prefix.len], prefix);
            // A word at a time where the bytes run that far, masked to the prefix.
            if (bytes.len >= 8 and prefix.len <= 16) {
                const head = comptime wordOf(prefix[0..@min(prefix.len, 8)]);
                if (std.mem.readInt(u64, bytes[0..8], .little) & head.mask != head.bits) return false;
                if (prefix.len <= 8) return true;
                if (bytes.len >= 16) {
                    const tail = comptime wordOf(prefix[8..]);
                    return std.mem.readInt(u64, bytes[8..16], .little) & tail.mask == tail.bits;
                }
                inline for (prefix[8..], 8..) |b, k| if (bytes[k] != b) return false;
                return true;
            }
            inline for (prefix, 0..) |b, k| if (bytes[k] != b) return false;
            return true;
        }
        /// Up to eight bytes as a little-endian word, and the mask of the bytes there.
        fn wordOf(comptime bytes: []const u8) struct { bits: u64, mask: u64 } {
            var bits: u64 = 0;
            for (bytes, 0..) |b, k| bits |= @as(u64, b) << @intCast(k * 8);
            const mask: u64 = if (bytes.len == 8) ~@as(u64, 0) else (@as(u64, 1) << @intCast(bytes.len * 8)) - 1;
            return .{ .bits = bits, .mask = mask };
        }

        /// A name as a key spelled with no escape, quotes included; `null` for one
        /// that needs an escape, which is matched once read.
        fn literal(comptime name: []const u8) ?[]const u8 {
            for (name) |b| if (b < 0x20 or b == '"' or b == '\\') return null;
            return "\"" ++ name ++ "\"";
        }

        /// A key and the colon after it.
        inline fn key(self: *Self, c: *core.Context, check: bool) Error!core.Event {
            const name = if (json5) try self.name5(c) else name: {
                if (try self.byte() != '"') return error.SyntaxError;
                break :name try self.string(c, true);
            };
            if (self.at >= self.input.len or self.input[self.at] != ':') return error.SyntaxError;
            self.at = self.space(self.at + 1);
            if (check) try self.remember(c, name.bytes, self.checking);
            return .{ .text = name };
        }

        /// Moves to where the next value of the container on top begins, the comma
        /// before it taken, when that is a value and not the container's end: what
        /// `next` does before it reads a value, done for the readers below that read
        /// one kind of value without an event. False leaves `next` to say what is there.
        inline fn toValue(self: *Self) Error!bool {
            if (self.depth == 0) return !self.root_done;
            const f = self.frame();
            switch (f.state) {
                .value => {},
                .first => if (f.object or try self.byte() == ']') return false,
                .member => if (f.object) return false,
                .after => {
                    if (f.object or try self.byte() != ',') return false;
                    self.at = self.space(self.at + 1);
                    if (self.trailing(false)) {
                        f.state = .first;
                        return false;
                    }
                    f.state = .member;
                },
            }
            return true;
        }
        /// The value at the cursor is now being read.
        inline fn reading(self: *Self) void {
            if (self.depth == 0) self.root_done = true else self.frame().state = .after;
        }

        /// Opens the next value if it is the container `request` expects: an object
        /// for a record, a map or a variant, an array for a sequence or a tuple.
        /// `null`, with nothing read, for anything else.
        pub inline fn open(self: *Self, c: *core.Context, request: core.Request) Error!?@FieldType(core.Event, "begin") {
            const object = switch (request.expected) {
                .record, .map, .variant => true,
                .sequence, .tuple => false,
                else => return null,
            };
            if (!try self.toValue()) return null;
            if (try self.byte() != @as(u8, if (object) '{' else '[')) return null;
            self.reading();
            try self.push(c, object, object and self.accepting.reject_duplicates and request.expected != .record);
            self.finish(self.at + 1);
            return .{ .kind = if (!object) .sequence else if (request.expected == .map) .map else .record };
        }

        /// Whether the next value is `null`, read if it is; false, with nothing
        /// read, for anything else.
        pub inline fn none(self: *Self, c: *core.Context) Error!bool {
            _ = c;
            if (!try self.toValue()) return false;
            if (try self.byte() != 'n') return false;
            self.reading();
            _ = try self.word("null", .none);
            return true;
        }

        /// The next value's lexeme if it is a number, read; `null`, with nothing read,
        /// if it is anything else.
        pub inline fn number(self: *Self, c: *core.Context) Error!?[]const u8 {
            if (!try self.toValue()) return null;
            if (!startsNumber(try self.byte())) return null;
            self.reading();
            const from = self.at;
            const end = try numberEnd(self.input, from);
            // `numberEnd` returns a position past `from` and inside the input
            if (limit.exceeds(end - from, c.limits.numeric_bytes)) return error.LengthLimit;
            self.finish(end);
            // `numberEnd` returns a position past `from` and inside the input
            return self.input[from..end];
        }

        /// The next value if it is an integer spelled with digits alone that fits
        /// `T`, read and converted in the one pass; `null`, with nothing read, for any
        /// other value, which the lexeme path reads and converts or refuses.
        pub inline fn integer(self: *Self, comptime T: type, c: *core.Context) Error!?T {
            const bits = @typeInfo(T).int.bits;
            if (bits == 0 or bits > 64) return null;
            if (!try self.toValue()) return null;
            const found = (try integerAt(T, self.input, self.at, c)) orelse return null;
            self.reading();
            self.finish(found.end);
            return found.value;
        }
        /// An integer that `integer` reads, and where it ends.
        pub fn Whole(comptime T: type) type {
            return struct { value: T, end: usize };
        }
        /// The integer spelled with digits alone at `from` in `bytes`, converted
        /// and its digits charged, if it fits `T` of at most 64 bits and the
        /// numeric length limit; `null` for anything else, nothing charged.
        pub inline fn integerAt(comptime T: type, bytes: []const u8, from: usize, c: *core.Context) Error!?Whole(T) {
            const bits = @typeInfo(T).int.bits;
            var at = from;
            const negative = at < bytes.len and bytes[at] == '-';
            if (negative) at += 1;
            const first = at;
            var magnitude: u64 = 0;
            // Nineteen digits always fit the accumulator.
            // `at` starts at `first` and only grows
            while (at < bytes.len and at - first < 19) : (at += 1) {
                const digit = bytes[at] -% '0';
                if (digit > 9) break;
                // at most nineteen decimal digits, which u64 holds
                magnitude = magnitude * 10 + digit;
            }
            // `at` starts at `first` and only grows
            const digits = at - first;
            // `digits == 0` is refused first, so `first` is before `at`, inside the input
            if (digits == 0 or (bytes[first] == '0' and digits > 1)) return null;
            if (at < bytes.len) switch (bytes[at]) {
                '0'...'9', '.', 'e', 'E' => return null,
                // JSON5's hexadecimal digits, after their `0`.
                'x', 'X' => if (json5) return null,
                else => {},
            };
            // A number's length is its token's, the minus included, as the
            // lexeme path and the tape measure it.
            // `at` starts at `from` and only grows
            if (limit.exceeds(at - from, c.limits.numeric_bytes)) return null;
            const result: T = if (@typeInfo(T).int.signedness == .unsigned) result: {
                // `-0` is an unsigned zero unless integers are to be written as
                // one, which the lexeme path then refuses.
                if (negative and (magnitude != 0 or c.acceptance.integers == .digits)) return null;
                break :result std.math.cast(T, magnitude) orelse return null;
            } else result: {
                if (negative) {
                    if (magnitude > @as(u64, 1) << (bits - 1)) return null;
                    break :result @intCast(-@as(i65, magnitude)); // at most the magnitude of the signed minimum.
                }
                break :result std.math.cast(T, magnitude) orelse return null;
            };
            // `at` starts at `from` and only grows
            try c.chargeWork(at - from);
            return .{ .value = result, .end = at };
        }

        /// The next value if it is a string, read; `null`, with nothing read, if it is
        /// anything else.
        pub inline fn text(self: *Self, c: *core.Context) Error!?core.Span {
            if (!try self.toValue()) return null;
            if (!startsString(try self.byte())) return null;
            self.reading();
            return try self.string(c, false);
        }

        /// Passes over the next value, checked and charged exactly as
        /// `core.Cursor.skip` checks and charges it through events, without
        /// making one: an ignored field, a `Raw` and a member of an object
        /// read on demand go by at the speed of the bytes. Nothing is
        /// unescaped, so nothing is allocated but the frames past the first
        /// 128 and the keys remembered to refuse one given twice. False, with
        /// nothing read, where there is no value to pass, which the event
        /// path then refuses.
        pub fn pass(self: *Self, c: *core.Context) Error!bool {
            if (!try self.toValue()) return false;
            self.reading();
            try self.passValue(c);
            return true;
        }
        inline fn passValue(self: *Self, c: *core.Context) Error!void {
            return self.passAt(c, self.at);
        }
        /// The value at `at`, where the cursor is or is about to be: a number or
        /// a word read with the position in a register, the rest from the cursor.
        inline fn passAt(self: *Self, c: *core.Context, at: usize) Error!void {
            const bytes = self.input;
            try c.node();
            try c.chargeWork(1);
            if (at >= bytes.len) return error.SyntaxError;
            switch (bytes[at]) {
                '-', '0'...'9', '+', '.', 'I', 'N' => {
                    if (!startsNumber(bytes[at])) return error.SyntaxError;
                    const end = try numberEnd(bytes, at);
                    // `numberEnd` returns a position past `at` and inside the input
                    if (limit.exceeds(end - at, c.limits.numeric_bytes)) return error.LengthLimit;
                    // `numberEnd` returns a position past `at` and inside the input
                    try c.chargeWork(end - at);
                    self.last_end = end;
                    self.at = self.space(end);
                },
                't', 'f', 'n' => {
                    const spelling: []const u8 = switch (bytes[at]) {
                        't' => "true",
                        'f' => "false",
                        else => "null",
                    };
                    if (bytes.len - at < spelling.len or !std.mem.eql(u8, bytes[at..][0..spelling.len], spelling)) return error.SyntaxError;
                    self.last_end = at + spelling.len;
                    self.at = self.space(at + spelling.len);
                },
                '"', '\'' => {
                    if (!startsString(bytes[at])) return error.SyntaxError;
                    self.at = at;
                    try self.passString(c, false);
                },
                '{' => {
                    self.at = at;
                    try self.passContainer(c, true);
                },
                '[' => {
                    self.at = at;
                    try self.passContainer(c, false);
                },
                else => return error.SyntaxError,
            }
        }
        /// A string passed over, its quote at the cursor: out of line, so that
        /// the vector registers its search takes are saved only around it.
        noinline fn passString(self: *Self, c: *core.Context, is_key: bool) Error!void {
            const start = self.at + 1;
            // the cursor is on the string's quote, inside the input, so one past it is at most its length
            const body = self.input[start..];
            if (json5) {
                // the cursor is on the string's quote, the byte the caller switched on
                const found = try json5_tokens.end(body, self.input[self.at], self.accepting.unicode);
                const len = if (found.escaped) json5_tokens.unescapedLength(body[0..found.at], self.accepting.unicode) else found.at;
                try c.span(len, is_key);
                try c.chargeWork(len);
                return self.finish(start + found.at + 1);
            }
            const found = strings.specialNear(body) orelse strings.special(body);
            var len = found.at;
            var end = found.at;
            const plain = found.at < body.len and body[found.at] == '"';
            const valid = !plain or !found.non_ascii or std.unicode.utf8ValidateSlice(body[0..found.at]);
            if (!valid and self.accepting.unicode == .refuse) return error.SyntaxError;
            if (!plain or !valid) {
                end = (try strings.end(body, self.accepting.unicode)).at;
                len = strings.unescapedLength(body[0..end], self.accepting.unicode);
            }
            try c.span(len, is_key);
            try c.chargeWork(len);
            self.finish(start + end + 1);
        }
        /// Passes over the next value checked to be one value of the grammar
        /// and nothing more (`core.RawCheck.syntax`): no depth, no length of a
        /// number and no name given twice is refused. False, with nothing
        /// read, where there is no value to pass.
        pub fn passSyntax(self: *Self, c: *core.Context) Error!bool {
            if (!try self.toValue()) return false;
            self.reading();
            try self.passNested(c);
            return true;
        }
        /// Goes back to the value at `start`, or after the separator there,
        /// whose first event, `event`, `next` just gave: it is the next again.
        pub fn unread(self: *Self, event: core.Event, start: usize) void {
            if (event == .begin) {
                // Just opened, it has no name kept.
                if (self.depth > self.frames.len) _ = self.extra.pop();
                self.depth -= 1;
            }
            if (self.depth == 0) self.root_done = false else {
                const f = self.frame();
                f.state = if (f.object) .value else .member;
            }
            self.at = self.leading(start);
        }
        /// The value at the cursor passed over by its grammar in one loop,
        /// whatever its depth: what is open is `Nested`. Each value, each key
        /// among them, is a node and its length in work, so the limits on the
        /// whole hold.
        fn passNested(self: *Self, c: *core.Context) Error!void {
            var open_now: Nested = .{};
            defer open_now.deinit(self.allocator);
            while (true) {
                // A value begins here.
                const b = try self.byte();
                var opened = false;
                if (b == '{' or b == '[') {
                    try c.node();
                    try c.chargeWork(1);
                    open_now.push(self.allocator, b == '{') catch |err| return failure(c, err);
                    self.finish(self.at + 1);
                    opened = true;
                } else try self.passScalar(c, b);
                // It ended, or a container did: on to where the next begins.
                while (true) {
                    if (open_now.depth == 0) return;
                    const object = open_now.inObject();
                    var closes = try self.byte() == closer(object);
                    if (!closes and !opened) {
                        if (try self.byte() != ',') return error.SyntaxError;
                        self.at = self.space(self.at + 1);
                        closes = self.trailing(object);
                    }
                    if (!closes) {
                        if (object) try self.passName(c);
                        break;
                    }
                    open_now.pop();
                    self.finish(self.at + 1);
                    opened = false;
                }
            }
        }
        /// A value that holds no other, which begins with `b`, for `passNested`.
        fn passScalar(self: *Self, c: *core.Context, b: u8) Error!void {
            try c.node();
            try c.chargeWork(1);
            if (startsString(b)) return self.passString(c, false);
            if (startsNumber(b)) {
                const end = try numberEnd(self.input, self.at);
                // `numberEnd` returns a position past the cursor and inside the input
                try c.chargeWork(end - self.at);
                return self.finish(end);
            }
            _ = switch (b) {
                't' => try self.word("true", .none),
                'f' => try self.word("false", .none),
                'n' => try self.word("null", .none),
                else => return error.SyntaxError,
            };
        }
        /// A member's name and the colon after it, for `passNested`.
        fn passName(self: *Self, c: *core.Context) Error!void {
            try c.node();
            try c.chargeWork(1);
            if (startsString(try self.byte())) {
                try self.passString(c, true);
            } else if (json5) {
                const found = try json5_tokens.identifier(self.input, self.at);
                // `identifier` returns an end at or past the cursor, inside the input
                const name = self.input[self.at..found.end];
                const len = if (found.escaped) json5_tokens.unescapedLength(name, self.accepting.unicode) else name.len;
                try c.span(len, true);
                try c.chargeWork(len);
                self.finish(found.end);
            } else return error.SyntaxError;
            if (try self.byte() != ':') return error.SyntaxError;
            self.at = self.space(self.at + 1);
        }
        /// An object or an array passed over, the bracket at the cursor.
        fn passContainer(self: *Self, c: *core.Context, object: bool) Error!void {
            try c.enter();
            defer c.leave();
            try self.push(c, object, object and self.accepting.reject_duplicates);
            self.finish(self.at + 1);
            var count: usize = 0;
            if (object) {
                while (try self.passMember(c, &count)) |_| {}
            } else {
                while (try self.passElement(c, &count)) {}
            }
        }
        /// The next element of the array on top passed over, or false where the
        /// array closes, the close taken.
        inline fn passElement(self: *Self, c: *core.Context, count: *usize) Error!bool {
            return try self.passElementSpan(c, count) != null;
        }
        /// Where one element of the array on top lies.
        pub const ElementSpan = struct {
            /// The `,` before the element, or where the array's first element
            /// begins.
            separator: usize,
            value_start: usize,
            value_end: usize,
        };
        /// The next element of the array on top, passed over as `pass`
        /// passes over one, and where it lies; null where the array closes,
        /// the close taken.
        pub inline fn passElementSpan(self: *Self, c: *core.Context, count: *usize) Error!?ElementSpan {
            const f = self.frame();
            const bytes = self.input;
            var at = self.at;
            var separator = at;
            switch (f.state) {
                .first => if (at < bytes.len and bytes[at] == ']') {
                    _ = self.close();
                    return null;
                },
                .member => {},
                .after => {
                    if (at >= bytes.len) return error.SyntaxError;
                    if (bytes[at] == ']') {
                        _ = self.close();
                        return null;
                    }
                    if (bytes[at] != ',') return error.SyntaxError;
                    separator = at;
                    at = self.space(at + 1);
                    if (jsonc and at < bytes.len and bytes[at] == ']') {
                        self.at = at;
                        _ = self.close();
                        return null;
                    }
                },
                .value => return error.SyntaxError,
            }
            if (count.* >= c.limits.container_items) return error.ItemLimit;
            count.* += 1;
            f.state = .after;
            try self.passAt(c, at);
            return .{ .separator = separator, .value_start = at, .value_end = self.last_end };
        }

        fn value(self: *Self, c: *core.Context, request: core.Request) Error!core.Event {
            switch (try self.byte()) {
                '{' => {
                    // Nothing, such as an arm of a union that holds nothing, is an
                    // empty object.
                    if (request.expected == .unit) {
                        const inside = self.space(self.at + 1);
                        if (inside < self.input.len and self.input[inside] == '}') {
                            self.finish(inside + 1);
                            self.ended();
                            return .unit;
                        }
                    }
                    if (self.depth >= c.limits.depth and !request.ahead) return error.DepthLimit;
                    try self.nest(c, true, self.accepting.reject_duplicates and request.expected != .record);
                    self.finish(self.at + 1);
                    return .{ .begin = .{ .kind = if (request.expected == .map) .map else .record } };
                },
                '[' => {
                    if (self.depth >= c.limits.depth and !request.ahead) return error.DepthLimit;
                    try self.nest(c, false, false);
                    self.finish(self.at + 1);
                    return .{ .begin = .{ .kind = .sequence } };
                },
                '"', '\'' => {
                    if (!startsString(self.input[self.at])) return error.SyntaxError;
                    const span = try self.string(c, false);
                    self.ended();
                    return .{ .text = span };
                },
                't' => return self.word("true", .{ .boolean = true }),
                'f' => return self.word("false", .{ .boolean = false }),
                'n' => return self.word("null", .none),
                '-', '0'...'9', '+', '.', 'I', 'N' => {
                    if (!startsNumber(self.input[self.at])) return error.SyntaxError;
                    const start = self.at;
                    const end = try numberEnd(self.input, start);
                    // `numberEnd` returns a position past `start` and inside the input
                    if (limit.exceeds(end - start, c.limits.numeric_bytes) and !request.ahead) return error.LengthLimit;
                    self.finish(end);
                    self.ended();
                    // `numberEnd` returns a position past `start` and inside the input
                    return .{ .number = .{ .bytes = self.input[start..end], .lifetime = .borrowed } };
                },
                else => return error.SyntaxError,
            }
        }
        inline fn ended(self: *Self) void {
            if (self.depth == 0) self.root_done = true;
        }
        fn word(self: *Self, comptime spelling: []const u8, event: core.Event) Error!core.Event {
            // the cursor is at most the input's length, so the difference holds, and the slice is taken only once it is long enough
            if (self.input.len - self.at < spelling.len or !std.mem.eql(u8, self.input[self.at..][0..spelling.len], spelling)) return error.SyntaxError;
            self.finish(self.at + spelling.len);
            self.ended();
            return event;
        }

        /// The string at the cursor: borrowed from the input when it has no escape,
        /// unescaped into the operation's storage when it has one.
        inline fn string(self: *Self, c: *core.Context, is_key: bool) Error!core.Span {
            if (json5) return self.string5(c, is_key);
            const start = self.at + 1;
            // the cursor is on the string's quote, inside the input, so one past it is at most its length
            const body = self.input[start..];
            // The common case, a string with no escape, takes one look.
            const found = strings.specialNear(body) orelse strings.special(body);
            if (found.at < body.len and body[found.at] == '"') plain: {
                if (found.non_ascii and !std.unicode.utf8ValidateSlice(body[0..found.at])) {
                    if (self.accepting.unicode == .refuse) return error.SyntaxError;
                    // Rewritten below, its bad bytes as U+FFFD.
                    break :plain;
                }
                try c.span(found.at, is_key);
                self.finish(start + found.at + 1);
                return .{ .bytes = body[0..found.at], .lifetime = .borrowed };
            }
            const unicode = self.accepting.unicode;
            const end = try strings.end(body, unicode);
            const escaped = body[0..end.at];
            if (self.checking) {
                try c.span(strings.unescapedLength(escaped, unicode), is_key);
                self.finish(start + end.at + 1);
                return .{ .bytes = escaped, .lifetime = .borrowed };
            }
            if (self.unescaped) |tail| {
                const span = try onTape(c, tail, escaped, unicode, is_key);
                self.finish(start + end.at + 1);
                return span;
            }
            // Nothing is shorter unescaped, so the escaped length bounds the
            // copy; a bad byte made U+FFFD is longer, so then it is counted.
            const storage = try c.alloc(u8, if (unicode == .refuse) escaped.len else strings.unescapedLength(escaped, unicode));
            const n = strings.unescape(escaped, storage, unicode);
            try c.span(n, is_key);
            self.finish(start + end.at + 1);
            // `unescape` returns the length it wrote into `storage`, which was sized for it
            return .{ .bytes = storage[0..n], .lifetime = .owned };
        }

        /// The string in either quote at the cursor, in JSON5: borrowed or unescaped
        /// as JSON's is.
        fn string5(self: *Self, c: *core.Context, is_key: bool) Error!core.Span {
            const start = self.at + 1;
            // the cursor is on the string's quote, inside the input, so one past it is at most its length
            const body = self.input[start..];
            const unicode = self.accepting.unicode;
            // the cursor is on the string's quote, the byte the caller switched on
            const found = try json5_tokens.end(body, self.input[self.at], unicode);
            self.finish(start + found.at + 1);
            return self.text5(c, body[0..found.at], found.escaped, is_key);
        }
        /// A JSON5 key at the cursor: in either quote, or an identifier name.
        fn name5(self: *Self, c: *core.Context) Error!core.Span {
            if (startsString(try self.byte())) return self.string5(c, true);
            const found = try json5_tokens.identifier(self.input, self.at);
            // `identifier` returns an end at or past the cursor, inside the input
            const body = self.input[self.at..found.end];
            self.finish(found.end);
            return self.text5(c, body, found.escaped, true);
        }
        /// A JSON5 string's or name's body, borrowed where nothing in it is to be
        /// rewritten, and else unescaped into the operation's storage, or under
        /// `checking` counted and borrowed as it is.
        fn text5(self: *Self, c: *core.Context, body: []const u8, escaped: bool, is_key: bool) Error!core.Span {
            const unicode = self.accepting.unicode;
            if (!escaped) {
                try c.span(body.len, is_key);
                return .{ .bytes = body, .lifetime = .borrowed };
            }
            if (self.checking) {
                try c.span(json5_tokens.unescapedLength(body, unicode), is_key);
                return .{ .bytes = body, .lifetime = .borrowed };
            }
            if (self.unescaped) |tail| return onTape(c, tail, body, unicode, is_key);
            // As in JSON, the escaped length bounds the copy but under `.replace`.
            const storage = try c.alloc(u8, if (unicode == .refuse) body.len else json5_tokens.unescapedLength(body, unicode));
            const n = json5_tokens.unescape(body, storage, unicode);
            try c.span(n, is_key);
            // `unescape` returns the length it wrote into `storage`, which was sized for it
            return .{ .bytes = storage[0..n], .lifetime = .owned };
        }

        /// `escaped`, a string's body as written, unescaped onto the end of a
        /// tape writer's strings: the escaped length bounds it but under
        /// `.replace`, as it bounds the copy into the operation's storage.
        fn onTape(c: *core.Context, tail: *aegis.Region.Tail(u8), escaped: []const u8, unicode: strings.Unicode, is_key: bool) Error!core.Span {
            const tokens = if (json5) json5_tokens else strings;
            const room = tail.addMany(if (unicode == .refuse) escaped.len else tokens.unescapedLength(escaped, unicode)) catch return error.OutOfMemory;
            const n = tokens.unescape(escaped, room, unicode);
            // `unescape` wrote `n` bytes into `room`, which was sized for them, at the tail's end
            tail.shrink(tail.len() - (room.len - n));
            try c.span(n, is_key);
            // `unescape` returns the length it wrote into `room`
            return .{ .bytes = room[0..n], .lifetime = .transient };
        }

        /// Whether a value that begins with `b` is a number: in JSON5, also one
        /// with a plus, a bare point, `Infinity` or `NaN`.
        inline fn startsNumber(b: u8) bool {
            return switch (b) {
                '-', '0'...'9' => true,
                '+', '.', 'I', 'N' => json5,
                else => false,
            };
        }
        /// Whether a value that begins with `b` is a string: in JSON5, also one
        /// in single quotes.
        inline fn startsString(b: u8) bool {
            return b == '"' or (json5 and b == '\'');
        }

        /// Where the number that starts at `start` ends; its grammar is checked.
        inline fn numberEnd(bytes: []const u8, start: usize) Error!usize {
            if (json5) return json5_tokens.numberEnd(bytes, start);
            var at = start;
            if (at < bytes.len and bytes[at] == '-') at += 1;
            if (at >= bytes.len) return error.SyntaxError;
            if (bytes[at] == '0') {
                at += 1;
            } else if (bytes[at] >= '1' and bytes[at] <= '9') {
                at = digitsEnd(bytes, at + 1);
            } else return error.SyntaxError;
            if (at < bytes.len and bytes[at] == '.') {
                const digits = at + 1;
                at = digitsEnd(bytes, digits);
                if (at == digits) return error.SyntaxError;
            }
            if (at < bytes.len and (bytes[at] == 'e' or bytes[at] == 'E')) {
                at += 1;
                if (at < bytes.len and (bytes[at] == '+' or bytes[at] == '-')) at += 1;
                const digits = at;
                at = digitsEnd(bytes, digits);
                if (at == digits) return error.SyntaxError;
            }
            return at;
        }

        /// Where the run of decimal digits from `from` ends, eight bytes at a
        /// time where eight are there.
        inline fn digitsEnd(bytes: []const u8, from: usize) usize {
            var at = from;
            while (at + 8 <= bytes.len) : (at += 8) {
                const x = std.mem.readInt(u64, bytes[at..][0..8], .little) ^ 0x3030303030303030;
                // A digit is a byte of 0 to 9 now: adding 0x76 leaves its high bit
                // clear, and sets it in any other (or it was set already). A
                // carry out of a byte that is no digit only reaches bytes after it.
                const stops = ((x +% 0x7676767676767676) | x) & 0x8080808080808080;
                if (stops != 0) return at + @ctz(stops) / 8;
            }
            while (at < bytes.len and std.ascii.isDigit(bytes[at])) at += 1;
            return at;
        }

        pub fn endInput(self: *Self, c: *core.Context) Error!void {
            _ = c;
            if (!self.root_done or self.at != self.input.len) return error.SyntaxError;
        }
    };
}
