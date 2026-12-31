//! An INI document as core events: a record whose members are the keys
//! before its first section, then each `[section]`, a record of its keys.
//! Lines are read as Python's configparser reads them, in the dialect
//! given: a comment line or a blank one is nothing, a line indented deeper
//! than its key's continues the key's value (a blank line within kept as an
//! empty one), a key ends at the first delimiter, and white space around a
//! key or a value is not part of it. Every value is text until the type asks
//! for something else: a number in JSON's spelling, a boolean as
//! configparser's `getboolean` reads one (`1`, `yes`, `true`, `on`, and
//! their opposites, in any case), the raw bytes, or a null, which an empty
//! value or a key with no value is where the type takes one. A section, or
//! a key in one, given twice is refused, as configparser's strict mode does.
//! A value on one line is borrowed from the input; one continued is joined
//! in the arena.
//!
//! Where the dialect names a default section, each other section has its keys
//! after its own, but for those it gives itself. Where it interpolates, a
//! value that refers to others is made in the arena, once for each value read,
//! within the limits on a string, on work and on memory: a few lines may refer
//! to more text than any reader holds. References nest as deep as
//! `limits.depth`, past which is every one that comes back to itself.
const std = @import("std");
const limit = @import("../core/limit.zig");
const core = @import("../core.zig");
const key_index = @import("../core/key_index.zig");
const text = @import("text.zig");
const numbers = @import("../json/number.zig");
pub const Format = enum { ini };
pub const Error = core.DecodeError;
pub const capabilities: core.Capabilities = .{
    .map_keys = .text_only,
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

/// A key, as the dialect folds it, and where its value's lines are in
/// `pieces`; none for a key with no value.
/// `joined` once a continued value's lines are one piece, in the arena.
const Entry = struct { key: []const u8, lifetime: core.Lifetime, at: usize, first: usize, lines: ?usize, joined: bool = false };
/// A section and where its keys are in `entries`. The first is the keys
/// before any section, with no name of its own. `keys` finds an entry by its
/// key where the dialect looks for one: for a default, or a reference.
pub const Section = struct { name: []const u8, at: usize, first: usize, count: usize, keys: Names = .{} };
const Names = key_index.Names(usize);
const Phase = enum { start, root, section, done };

input: []const u8,
dialect: text.Dialect,
loaded: bool,
sections: std.ArrayList(Section),
/// The dialect's default section, empty where the document has none.
defaults: Section,
/// The sections by name, where a reference may name one.
names: Names,
entries: std.ArrayList(Entry),
/// Each value's lines, in order; a continued value's lie together.
pieces: std.ArrayList([]const u8),
allocator: std.mem.Allocator,
phase: Phase,
/// The root's next member: a key of the first section, then a section.
member: usize,
/// The section being read, its next key, the defaults' after its own, and
/// how many of its members are left.
section: usize,
cursor: usize,
remaining: usize,
key_read: bool,
/// Where the line being read starts, for a failure's place.
current: usize,
const Self = @This();

/// Starts `self` over `bytes`, which the caller has charged to `c.input`.
pub fn init(self: *Self, c: *core.Context, bytes: []const u8, dialect: text.Dialect) void {
    self.* = .{
        .input = bytes,
        .dialect = dialect,
        .loaded = false,
        .sections = .empty,
        .defaults = .{ .name = "", .at = 0, .first = 0, .count = 0 },
        .names = .{},
        .entries = .empty,
        .pieces = .empty,
        .allocator = c.allocator(),
        .phase = .start,
        .member = 0,
        .section = 0,
        .cursor = 0,
        .remaining = 0,
        .key_read = false,
        .current = 0,
    };
}
pub fn deinit(self: *Self) void {
    for (self.sections.items) |*s| s.keys.deinit(self.allocator);
    self.sections.deinit(self.allocator);
    self.defaults.keys.deinit(self.allocator);
    self.names.deinit(self.allocator);
    self.entries.deinit(self.allocator);
    self.pieces.deinit(self.allocator);
    self.* = undefined;
}
/// Where the line being read starts.
pub fn offset(self: *const Self) usize {
    return self.current;
}
pub fn raw(_: *const Self, _: usize, _: usize) core.Span {
    @compileError("a union that is untagged, or tagged inside its record, is read twice, which an INI document's lines are not: declare a data codec");
}
pub fn replay(_: *const Self, _: *Self, _: usize, _: usize) void {
    @compileError("a union that is untagged, or tagged inside its record, is read twice, which an INI document's lines are not: declare a data codec");
}

fn failure(c: *core.Context, err: anyerror) Error {
    return switch (err) {
        error.OutOfMemory => if (c.allocation_limited) error.AllocationLimit else error.OutOfMemory,
        error.AllocationLimit => error.AllocationLimit,
        error.ItemLimit => error.ItemLimit,
        error.WorkLimit => error.WorkLimit,
        else => error.SyntaxError,
    };
}

/// Reads the document's lines into sections, keys and value lines, once,
/// as configparser's `_read` does.
pub fn load(self: *Self, c: *core.Context) Error!void {
    if (self.loaded) return;
    self.loaded = true;
    const input = self.input;
    try c.chargeWork(input.len);
    if (!std.unicode.utf8ValidateSlice(input)) return error.InvalidUtf8;
    const a = self.allocator;
    self.sections.append(a, .{ .name = "", .at = 0, .first = 0, .count = 0 }) catch |err| return failure(c, err);
    const d = self.dialect;
    // A byte-order mark, which editors on Windows put first, is not text.
    var at: usize = if (std.mem.startsWith(u8, input, "\u{feff}")) 3 else 0;
    var indent_level: usize = 0;
    var option: ?usize = null;
    // A section or a key in one given twice is refused, as configparser's strict mode does.
    // Its keys are looked for once more where the dialect resolves them, and else are not kept.
    const resolves = d.interpolation != .none or d.default_section != null;
    var in_defaults = false;
    var keys: Names = .{};
    defer keys.deinit(a);
    while (at < input.len) {
        const l = text.line(input, at);
        self.current = at;
        at = l.next;
        const content = text.content(l.bytes, d);
        if (content.text.len == 0) {
            if (!d.continuation) continue;
            // A blank line within a value is an empty line of it; a comment is nothing.
            if (!content.commented) if (option) |o| if (self.entries.items[o].lines) |*n| {
                self.pieces.append(a, "") catch |err| return failure(c, err);
                n.* += 1;
            };
            continue;
        }
        const indent = text.indentation(l.bytes);
        if (d.continuation and option != null and indent > indent_level) {
            // A key with no value has none to continue (configparser's MultilineContinuationError).
            const e = &self.entries.items[option.?];
            const n = e.lines orelse return error.SyntaxError;
            self.pieces.append(a, content.text) catch |err| return failure(c, err);
            e.lines = n + 1;
            continue;
        }
        indent_level = indent;
        if (text.sectionName(content.text)) |name| {
            if (self.sections.items.len > c.limits.container_items) return error.ItemLimit;
            try c.chargeWork(name.len);
            if ((self.names.add(a, c, name, self.sections.items.len) catch |err| return failure(c, err)) != null) return error.DuplicateField;
            keys.clear();
            option = null;
            const begun: Section = .{ .name = name, .at = self.current, .first = self.entries.items.len, .count = 0 };
            in_defaults = if (d.default_section) |default| std.mem.eql(u8, name, default) else false;
            if (in_defaults) {
                self.defaults = begun;
            } else self.sections.append(a, begun) catch |err| return failure(c, err);
            continue;
        }
        const s = if (in_defaults) &self.defaults else &self.sections.items[self.sections.items.len - 1];
        if (s.count >= c.limits.container_items) return error.ItemLimit;
        const delimiter = std.mem.findAny(u8, content.text, d.delimiters);
        const written = text.trim(if (delimiter) |i| content.text[0..i] else content.text);
        if (written.len == 0) return error.SyntaxError;
        if (delimiter == null and !d.keys_without_values) return error.SyntaxError;
        const name = try self.folded(c, written);
        const seen = if (resolves) &s.keys else &keys;
        if ((seen.add(a, c, name.bytes, self.entries.items.len) catch |err| return failure(c, err)) != null) return error.DuplicateField;
        var lines: ?usize = null;
        if (delimiter) |i| {
            self.pieces.append(a, text.trim(content.text[i + 1 ..])) catch |err| return failure(c, err);
            lines = 1;
        }
        self.entries.append(a, .{ .key = name.bytes, .lifetime = name.lifetime, .at = self.current, .first = self.pieces.items.len - @intFromBool(lines != null), .lines = lines }) catch |err| return failure(c, err);
        s.count += 1;
        option = self.entries.items.len - 1;
    }
    if (d.interpolation == .extended) return;
    self.names.deinit(a);
    self.names = .{};
}

/// How many members the root has: the first section's keys, then the sections after it.
fn rootMembers(self: *const Self) usize {
    return self.sections.items[0].count + self.sections.items.len - 1;
}
/// How many members a section has: its keys, then the defaults it gives no value for.
fn sectionMembers(self: *const Self, c: *core.Context, s: *const Section) Error!usize {
    var n = s.count;
    try c.chargeWork(self.defaults.count);
    for (self.entries.items[self.defaults.first..][0..self.defaults.count]) |e| {
        if (try s.keys.get(c, e.key) == null) n += 1;
    }
    if (n > c.limits.container_items) return error.ItemLimit;
    return n;
}
/// A section's entry at `i` of its own keys and then the defaults.
fn entryAt(self: *const Self, s: *const Section, i: usize) *Entry {
    return &self.entries.items[if (i < s.count) s.first + i else self.defaults.first + (i - s.count)];
}

/// Whether the record being read has no more members.
pub fn atEnd(self: *Self) Error!bool {
    return switch (self.phase) {
        .start, .done => false,
        .root => !self.key_read and self.member == self.rootMembers(),
        .section => !self.key_read and self.remaining == 0,
    };
}

pub fn next(self: *Self, c: *core.Context, request: core.Request) Error!core.Event {
    try self.load(c);
    switch (self.phase) {
        .done => return error.SyntaxError,
        .start => {
            switch (request.expected) {
                .record, .map, .unknown => {},
                else => return error.UnexpectedType,
            }
            self.phase = .root;
            return .{ .begin = .{ .kind = if (request.expected == .map) .map else .record, .len = self.rootMembers() } };
        },
        .root => {
            const top = &self.sections.items[0];
            if (self.key_read) {
                self.key_read = false;
                const m = self.member;
                self.member += 1;
                if (m < top.count) return self.value(c, top, self.entryAt(top, m), request);
                // A section: a record of its keys.
                switch (request.expected) {
                    .record, .map, .unknown => {},
                    else => return error.UnexpectedType,
                }
                self.phase = .section;
                self.section = m - top.count + 1;
                self.cursor = 0;
                self.remaining = try self.sectionMembers(c, &self.sections.items[self.section]);
                return .{ .begin = .{ .kind = if (request.expected == .map) .map else .record, .len = self.remaining } };
            }
            if (self.member == self.rootMembers()) {
                self.phase = .done;
                return .end;
            }
            self.key_read = true;
            try c.node();
            if (self.member < top.count) return self.key(self.entryAt(top, self.member));
            const s = self.sections.items[self.member - top.count + 1];
            self.current = s.at;
            try c.span(s.name.len, true);
            return .{ .text = .{ .bytes = s.name, .lifetime = .borrowed } };
        },
        .section => {
            const s = &self.sections.items[self.section];
            if (self.key_read) {
                self.key_read = false;
                const e = self.entryAt(s, self.cursor);
                self.cursor += 1;
                self.remaining -= 1;
                return self.value(c, s, e, request);
            }
            if (self.remaining == 0) {
                self.phase = .root;
                return .end;
            }
            // Past the defaults the section gave a value of its own: one it did not is left.
            while (self.cursor >= s.count and try s.keys.get(c, self.entryAt(s, self.cursor).key) != null) self.cursor += 1;
            self.key_read = true;
            try c.node();
            return self.key(self.entryAt(s, self.cursor));
        },
    }
}

/// A key as written, lowercased where the dialect says and that changes it.
fn folded(self: *Self, c: *core.Context, written: []const u8) Error!core.Span {
    try c.chargeWork(written.len);
    if (!self.dialect.lowercase_keys or !text.needsLower(written)) {
        try c.span(written.len, true);
        return .{ .bytes = written, .lifetime = .borrowed };
    }
    var out: std.Io.Writer.Allocating = .init(self.allocator);
    text.lower(&out.writer, written) catch return failure(c, error.OutOfMemory);
    const lowered = out.toOwnedSlice() catch |err| return failure(c, err);
    try c.span(lowered.len, true);
    return .{ .bytes = lowered, .lifetime = .owned };
}
/// An entry's key.
fn key(self: *Self, e: *const Entry) core.Event {
    self.current = e.at;
    return .{ .text = .{ .bytes = e.key, .lifetime = e.lifetime } };
}

/// An entry's value: its line, or its lines joined by line feeds with the
/// blank ones at the end left off, in the arena, once.
fn joined(self: *Self, c: *core.Context, e: *Entry) Error!core.Span {
    const lines = self.pieces.items[e.first..][0..e.lines.?];
    var n = lines.len;
    while (n > 1 and lines[n - 1].len == 0) n -= 1;
    if (n == 1) {
        try c.span(lines[0].len, false);
        return .{ .bytes = lines[0], .lifetime = if (e.joined) .owned else .borrowed };
    }
    var length: usize = n - 1;
    for (lines[0..n]) |l| length += l.len;
    try c.span(length, false);
    try c.chargeWork(length);
    const out = c.alloc(u8, length) catch |err| return failure(c, err);
    // `out` holds the lines and the line feeds between them, exactly.
    @memcpy(out[0..lines[0].len], lines[0]);
    var at = lines[0].len;
    for (lines[1..n]) |l| {
        out[at] = '\n';
        @memcpy(out[at + 1 ..][0..l.len], l);
        at += 1 + l.len;
    }
    lines[0] = out;
    e.lines = 1;
    e.joined = true;
    return .{ .bytes = out, .lifetime = .owned };
}

/// Text being gone through for its references, and the section they are read in.
const Reading = struct { rest: []const u8, section: *const Section };

/// A value of `section` with what it refers to in its place, as configparser
/// makes it: the text referred to is read for references of its own, in the
/// section it was taken from. What refers to nothing is as it was. A key that
/// is not there, or has no value, is a syntax error, as an alias of no anchor
/// is YAML's.
fn interpolated(self: *Self, c: *core.Context, section: *const Section, written: core.Span) Error!core.Span {
    const sign = self.dialect.interpolation.sign() orelse return written;
    try c.chargeWork(written.bytes.len);
    if (std.mem.findScalar(u8, written.bytes, sign) == null) return written;
    var out: std.ArrayList(u8) = .empty;
    var readings: std.ArrayList(Reading) = .empty;
    defer readings.deinit(self.allocator);
    readings.append(self.allocator, .{ .rest = written.bytes, .section = section }) catch |err| return failure(c, err);
    while (readings.items.len != 0) {
        const r = &readings.items[readings.items.len - 1];
        const at = std.mem.findScalar(u8, r.rest, sign) orelse r.rest.len;
        // A reference to nothing makes no text and is work all the same.
        try c.chargeWork(1);
        try extend(c, self.allocator, &out, r.rest[0..at]);
        if (at == r.rest.len) {
            _ = readings.pop();
            continue;
        }
        const reference = try text.reference(r.rest[at..]);
        try c.chargeWork(reference.len);
        r.rest = r.rest[at + reference.len ..];
        const from = switch (reference.to) {
            .sign => {
                try extend(c, self.allocator, &out, &.{sign});
                continue;
            },
            .key => r.section,
            .other => |o| try self.named(c, o.section),
        };
        const name = switch (reference.to) {
            .sign => unreachable, // unreachable: the switch above went on to the next.
            .key => |k| k,
            .other => |o| o.key,
        };
        const e = try self.find(c, from, name);
        if (e.lines == null) return error.SyntaxError;
        const referred = try self.joined(c, e);
        if (readings.items.len >= c.limits.depth) return error.DepthLimit;
        readings.append(self.allocator, .{ .rest = referred.bytes, .section = from }) catch |err| return failure(c, err);
    }
    return .{ .bytes = out.items, .lifetime = .owned };
}
/// The section a reference names, the default one included.
fn named(self: *const Self, c: *core.Context, name: []const u8) Error!*const Section {
    if (self.dialect.default_section) |default| if (std.mem.eql(u8, name, default)) return &self.defaults;
    const i = try self.names.get(c, name) orelse return error.SyntaxError;
    return &self.sections.items[i];
}
/// The entry `section` has for a key written `written`: its own, or the default.
fn find(self: *Self, c: *core.Context, section: *const Section, written: []const u8) Error!*Entry {
    const name = try self.folded(c, written);
    const i = try section.keys.get(c, name.bytes) orelse try self.defaults.keys.get(c, name.bytes) orelse return error.SyntaxError;
    return &self.entries.items[i];
}
/// `part` after what `out` holds of a value being made, which stays within
/// the limits on a string, on work and on memory. The .env reader makes its
/// values so too.
pub fn extend(c: *core.Context, allocator: std.mem.Allocator, out: *std.ArrayList(u8), part: []const u8) Error!void {
    if (limit.exceeds(out.items.len +| part.len, c.limits.string_bytes)) return error.LengthLimit;
    try c.chargeWork(part.len);
    out.appendSlice(allocator, part) catch |err| return failure(c, err);
}

/// An entry's value in `section`, taken: text, or what the type asked for.
fn value(self: *Self, c: *core.Context, section: *const Section, e: *Entry, request: core.Request) Error!core.Event {
    self.current = e.at;
    try c.node();
    if (e.lines == null) {
        if (request.nullable or request.expected == .unknown) return .none;
        return error.UnexpectedType;
    }
    return typed(c, try self.interpolated(c, section, try self.joined(c, e)), request);
}

/// A value written as text, as the type asks for it: a null where it is
/// empty and the type takes one, a number in JSON's spelling, a boolean as
/// configparser's `getboolean` reads one, the raw bytes, or the text. The
/// .env reader types its values so too.
pub fn typed(c: *core.Context, s: core.Span, request: core.Request) Error!core.Event {
    if (s.bytes.len == 0) {
        if (request.nullable) return .none;
        if (request.expected == .unit) return .unit;
    }
    switch (request.expected) {
        .bytes => return .{ .bytes = s },
        .integer, .floating => {
            if (limit.exceeds(s.bytes.len, c.limits.numeric_bytes)) return error.LengthLimit;
            return .{ .number = s };
        },
        .boolean => return .{ .boolean = text.boolean(s.bytes) orelse return error.UnexpectedType },
        .record, .map, .variant, .sequence, .tuple, .unit => return error.UnexpectedType,
        else => return .{ .text = s },
    }
}

pub fn endInput(self: *Self, c: *core.Context) Error!void {
    try self.load(c);
    if (self.phase != .done) return error.SyntaxError;
}
