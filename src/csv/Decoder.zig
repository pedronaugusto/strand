//! CSV (RFC 4180) as core events: a document is a sequence of rows, a row a
//! record named by the header or a tuple by position, a field a value. Every
//! field is text until the type asks for something else: a number in JSON's
//! spelling, `true` or `false`, the raw bytes, or a null, which an empty
//! unquoted field is where the type takes one. A quoted field with no doubled
//! quote, and every unquoted one, is borrowed from the input. A byte-order mark
//! before a document is no part of its first field. Comments, escapes, white
//! space around fields and rows not of the header's length are the dialect's
//! to allow.
const std = @import("std");
const limit = @import("../core/limit.zig");
const core = @import("../core.zig");
const text = @import("text.zig");
const numbers = @import("../json/number.zig");
pub const Format = enum { csv };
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

/// What the input is: a whole document, or one record read by a `Reader`.
pub const Mode = enum { document, row };
const Frame = enum { none, rows, record, tuple, done };

input: []const u8,
at: usize,
dialect: text.Dialect,
mode: Mode,
/// The header's names; a `Reader` hands them over for each row.
names: []const core.Span,
header_read: bool,
// a parser's frame, whose transitions are its grammar: the next byte or event decides the edge, and one no edge takes is a syntax error, held to the format's suite and fuzzed
frame: Frame,
/// The row being read: the field it is at, whether its key was read, and
/// whether its last field ended the record.
field_index: usize,
key_read: bool,
row_done: bool,
/// Where the row being read starts, for a failure's place.
row_start: usize,
root_done: bool,
const Self = @This();

/// Starts `self` over `bytes`, a whole document, which the caller has charged
/// to `c.input`.
pub fn init(self: *Self, c: *core.Context, bytes: []const u8) void {
    _ = c;
    self.* = .{
        .input = bytes,
        .at = 0,
        .dialect = .{},
        .mode = .document,
        .names = &.{},
        .header_read = false,
        .frame = .none,
        .field_index = 0,
        .key_read = false,
        .row_done = false,
        .row_start = 0,
        .root_done = false,
    };
}
pub fn deinit(self: *Self) void {
    self.* = undefined;
}
/// Where the row being read starts.
pub fn offset(self: *const Self) usize {
    return self.row_start;
}
pub fn raw(_: *const Self, _: usize, _: usize) core.Span {
    @compileError("a union that is untagged, or tagged inside its record, is read twice, which a CSV row's fields are not laid out for: declare a data codec");
}
pub fn replay(_: *const Self, _: *Self, _: usize, _: usize) void {
    @compileError("a union that is untagged, or tagged inside its record, is read twice, which a CSV row's fields are not laid out for: declare a data codec");
}

/// The header's names, read from the first record into the arena.
fn readHeader(self: *Self, c: *core.Context) Error!void {
    self.header_read = true;
    if (!self.dialect.header) return;
    self.at = text.skipBlank(self.input, self.at, self.dialect);
    if (self.at >= self.input.len) return;
    var count: usize = 0;
    var scan = self.at;
    while (true) {
        const f = try self.fieldAt(scan);
        count += 1;
        if (f.after != .delimiter) break;
        scan = f.end + 1;
    }
    if (count > c.limits.container_items) return error.ItemLimit;
    const names = try c.alloc(core.Span, count);
    for (names) |*name| {
        const f = try self.fieldAt(self.at);
        name.* = try self.span(c, f, true);
        if (!std.unicode.utf8ValidateSlice(name.bytes)) return error.InvalidUtf8;
        self.at = if (f.after == .delimiter) f.end + 1 else text.pastEnd(self.input, f.end);
    }
    self.names = names;
}

/// A field's value: borrowed, or with its doubled quotes made single and its
/// escapes taken off in the arena.
fn span(self: *Self, c: *core.Context, f: text.Field, is_key: bool) Error!core.Span {
    if (!f.escaped) {
        try c.span(f.bytes.len, is_key);
        return .{ .bytes = f.bytes, .lifetime = .borrowed };
    }
    const length = text.unescapedLength(f.bytes, self.dialect);
    try c.span(length, is_key);
    try c.chargeWork(f.bytes.len);
    const out = try c.alloc(u8, length);
    text.unescape(f.bytes, self.dialect, out);
    return .{ .bytes = out, .lifetime = .owned };
}

/// Whether the rows or the row being read has nothing more.
pub fn atEnd(self: *Self) Error!bool {
    return switch (self.frame) {
        .none, .done => false,
        .rows => text.skipBlank(self.input, self.at, self.dialect) >= self.input.len,
        .record => !self.key_read and (self.field_index == self.names.len or (self.row_done and self.dialect.uneven)),
        .tuple => self.row_done,
    };
}

pub fn next(self: *Self, c: *core.Context, request: core.Request) Error!core.Event {
    switch (self.frame) {
        .done => return error.SyntaxError,
        .none => switch (self.mode) {
            .document => {
                switch (request.expected) {
                    .sequence, .tuple, .unknown => {},
                    else => return error.UnexpectedType,
                }
                if (std.mem.startsWith(u8, self.input, text.mark)) self.at = text.mark.len;
                if (!self.header_read) try self.readHeader(c);
                self.frame = .rows;
                return .{ .begin = .{ .kind = .sequence } };
            },
            .row => return self.beginRow(request),
        },
        .rows => {
            self.at = text.skipBlank(self.input, self.at, self.dialect);
            if (self.at >= self.input.len) {
                self.frame = .done;
                return .end;
            }
            return self.beginRow(request);
        },
        .record => {
            if (self.key_read) {
                self.key_read = false;
                return self.value(c, request);
            }
            if (self.field_index == self.names.len) {
                try self.passUnnamed(c);
                return self.endRow();
            }
            // A record that ended before the header did.
            if (self.row_done) return if (self.dialect.uneven) self.endRow() else error.SyntaxError;
            self.key_read = true;
            try c.node();
            return .{ .text = self.names[self.field_index] };
        },
        .tuple => {
            if (self.row_done) return self.endRow();
            return self.value(c, request);
        },
    }
}

fn beginRow(self: *Self, request: core.Request) Error!core.Event {
    self.row_start = self.at;
    self.field_index = 0;
    self.key_read = false;
    self.row_done = false;
    switch (request.expected) {
        .record, .map => {
            if (!self.dialect.header) return error.UnexpectedType;
            self.frame = .record;
            const len = if (self.dialect.uneven) null else self.names.len;
            return .{ .begin = .{ .kind = if (request.expected == .map) .map else .record, .len = len } };
        },
        .tuple, .sequence, .unknown => {
            self.frame = .tuple;
            return .{ .begin = .{ .kind = .sequence } };
        },
        else => return error.UnexpectedType,
    }
}

/// Past the fields an uneven row has after those the header names, which are
/// unknown fields as any a type does not have.
fn passUnnamed(self: *Self, c: *core.Context) Error!void {
    if (self.row_done or !self.dialect.uneven) return;
    if (c.acceptance.reject_unknown_fields) return error.UnknownField;
    while (!self.row_done) {
        try c.node();
        _ = try self.take();
    }
}

/// The row's end: its last field ended the record, or a field more than the
/// header names follows.
fn endRow(self: *Self) Error!core.Event {
    if (!self.row_done) return error.SyntaxError;
    self.at = text.pastEnd(self.input, self.at);
    self.frame = if (self.mode == .document) .rows else .done;
    return .end;
}

/// The field at `at`. An escape that takes the document's last line break
/// says its record goes on, and nothing does: that is a record cut short, as
/// it is to a `Reader`, which cannot tell it from a stream that ended there.
fn fieldAt(self: *const Self, at: usize) Error!text.Field {
    const f = text.field(self.input, at, self.dialect) catch return error.SyntaxError;
    // A line break the field ends at would have ended the record.
    if (self.mode == .document and f.after == .input_end and std.mem.endsWith(u8, self.input, "\n")) return error.SyntaxError;
    return f;
}
/// The row's next field, as it is written.
fn take(self: *Self) Error!text.Field {
    const f = try self.fieldAt(self.at);
    if (f.after == .delimiter) {
        self.at = f.end + 1;
    } else {
        self.at = f.end;
        self.row_done = true;
    }
    return f;
}
/// The next field of the row, taken: text, or what the type asked for.
fn value(self: *Self, c: *core.Context, request: core.Request) Error!core.Event {
    if (self.row_done) return error.SyntaxError;
    try c.node();
    const f = try self.take();
    self.field_index += 1;
    if (f.bytes.len == 0 and !f.quoted) {
        if (request.nullable) return .none;
        if (request.expected == .unit) return .unit;
    }
    const s = try self.span(c, f, false);
    switch (request.expected) {
        .bytes => return .{ .bytes = s },
        .integer, .floating => {
            if (limit.exceeds(s.bytes.len, c.limits.numeric_bytes)) return error.LengthLimit;
            return .{ .number = s };
        },
        .boolean => {
            if (std.mem.eql(u8, s.bytes, "true")) return .{ .boolean = true };
            if (std.mem.eql(u8, s.bytes, "false")) return .{ .boolean = false };
            return error.UnexpectedType;
        },
        .record, .map, .variant, .sequence, .tuple, .unit => return error.UnexpectedType,
        else => {
            if (!std.unicode.utf8ValidateSlice(s.bytes)) return error.InvalidUtf8;
            return .{ .text = s };
        },
    }
}

pub fn endInput(self: *Self, c: *core.Context) Error!void {
    _ = c;
    if (self.frame != .done) return error.SyntaxError;
    if (text.skipBlank(self.input, self.at, self.dialect) != self.input.len) return error.SyntaxError;
}
