//! The bytes of CSV (RFC 4180): a record's fields, quoted or not, and the
//! dialect that names its delimiter and quote, and what else a file has that
//! RFC 4180 does not: comments, escapes, white space around fields.
const std = @import("std");

/// The UTF-8 byte-order mark, which may stand before a document and is no part
/// of it.
pub const mark = "\u{feff}";

/// How a CSV document is spelled. RFC 4180's is the default: a comma, a
/// double quote, a header record, CRLF after each record written. Either CRLF
/// or LF ends a record read.
pub const Dialect = struct {
    delimiter: u8 = ',',
    quote: u8 = '"',
    /// Whether the first record names the columns. A row read into a struct
    /// takes its fields by those names; without them a row is read into a
    /// tuple or an array, by position.
    header: bool = true,
    /// What ends a record written.
    line_ending: LineEnding = .crlf,
    /// Whether a row may have fewer fields than the header, or more. A field
    /// a row ends before is not given, so its default stands, and one the
    /// header has no name for is an unknown field. Off, either is refused. A
    /// row written has every column all the same.
    uneven: bool = false,
    /// A byte that makes a line it begins a comment, passed over whole, its
    /// quotes too. A first field that begins with it is written quoted.
    comment: ?u8 = null,
    /// Whether spaces and tabs around a field are no part of it: outside its
    /// quotes where it has them, since what is inside them is kept. A tab or a
    /// space that is the delimiter is that. A field that begins or ends with
    /// one is written quoted.
    trim: bool = false,
    /// A byte that takes the one after it as itself, in quotes and out of
    /// them: with a backslash `\"` is a quote, `\,` a comma and `\n` an n. A
    /// doubled quote is read as one still; a quote is written after the escape,
    /// not doubled. A line break it takes is the field's, and the record goes on
    /// behind it: a document that ends there is refused as cut short.
    escape: ?u8 = null,
    /// Whether every field written is quoted, and not only one that must be.
    /// A null is an empty field with no quotes still, or it would read back as
    /// empty text.
    quote_all: bool = false,

    pub const LineEnding = enum { crlf, lf };

    /// A dialect a document can be read in: the delimiter, the quote, the
    /// comment and the escape are different bytes, none of them ends a line,
    /// and none but the delimiter is one `trim` takes off.
    pub fn valid(d: Dialect) bool {
        const bytes = [_]?u8{ d.delimiter, d.quote, d.comment, d.escape };
        for (bytes, 0..) |byte, i| {
            const b = byte orelse continue;
            if (b == '\r' or b == '\n') return false;
            if (i > 0 and d.trim and (b == ' ' or b == '\t')) return false;
            for (bytes[0..i]) |other| if (other == b) return false;
        }
        return true;
    }
    /// Whether `b` is white space that is no part of a field it is beside.
    fn padding(d: Dialect, b: u8) bool {
        return d.trim and (b == ' ' or b == '\t') and b != d.delimiter;
    }

    pub fn ending(d: Dialect) []const u8 {
        return if (d.line_ending == .crlf) "\r\n" else "\n";
    }
};

/// One field of a record, as it is written.
pub const Field = struct {
    /// The field's bytes: unquoted, the field itself; quoted, what is between
    /// the quotes. Doubled quotes are still doubled, and escapes there.
    bytes: []const u8,
    quoted: bool,
    /// Whether it holds a doubled quote or an escape, so reading it changes
    /// its bytes.
    escaped: bool,
    /// Where the field ends: at a delimiter, at the record's end, or at the
    /// input's end.
    end: usize,
    /// What follows it.
    after: After,

    pub const After = enum { delimiter, record_end, input_end };
};

/// The field that starts at `at`, which a record or a delimiter just began.
/// A quote inside an unquoted field, a carriage return that no line feed
/// follows outside quotes, anything but a delimiter or the record's end after
/// a closing quote, a quote never closed, and an escape with nothing after it
/// are `error.SyntaxError`.
pub fn field(bytes: []const u8, at: usize, d: Dialect) error{SyntaxError}!Field {
    const start = pastPadding(bytes, at, d);
    if (start < bytes.len and bytes[start] == d.quote) return quotedField(bytes, start, d);
    // Past the last escaped byte, which is kept whatever it is.
    var kept = start;
    var i = start;
    const after: Field.After = while (i < bytes.len) : (i += 1) {
        const b = bytes[i];
        if (b == d.delimiter) break .delimiter;
        if (b == '\n' or b == '\r') {
            _ = (try boundary(bytes, i)) orelse return error.SyntaxError;
            break .record_end;
        }
        if (b == d.quote) return error.SyntaxError;
        if (b == d.escape) {
            i += 1;
            if (i == bytes.len) return error.SyntaxError;
            kept = i + 1;
        }
    } else .input_end;
    var stop = i;
    while (stop > kept and d.padding(bytes[stop - 1])) stop -= 1;
    return .{ .bytes = bytes[start..stop], .quoted = false, .escaped = kept != start, .end = i, .after = after };
}
/// The field whose opening quote is at `start`.
fn quotedField(bytes: []const u8, start: usize, d: Dialect) error{SyntaxError}!Field {
    var escaped = false;
    var i = start + 1;
    while (true) {
        const q = special(bytes, i, d) orelse return error.SyntaxError;
        const escape = bytes[q] != d.quote;
        if (escape and q + 1 == bytes.len) return error.SyntaxError;
        if (escape or (q + 1 < bytes.len and bytes[q + 1] == d.quote)) {
            escaped = true;
            i = q + 2;
            continue;
        }
        const end = pastPadding(bytes, q + 1, d);
        const after: Field.After = if (end < bytes.len and bytes[end] == d.delimiter) .delimiter else (try boundary(bytes, end)) orelse return error.SyntaxError;
        return .{ .bytes = bytes[start + 1 .. q], .quoted = true, .escaped = escaped, .end = end, .after = after };
    }
}
/// The first byte from `at` on that is not itself inside quotes: a quote, or
/// the dialect's escape.
pub fn special(bytes: []const u8, at: usize, d: Dialect) ?usize {
    const escape = d.escape orelse return std.mem.findScalarPos(u8, bytes, at, d.quote);
    return std.mem.findAnyPos(u8, bytes, at, &.{ d.quote, escape });
}
fn pastPadding(bytes: []const u8, from: usize, d: Dialect) usize {
    if (!d.trim) return from;
    var at = from;
    while (at < bytes.len and d.padding(bytes[at])) at += 1;
    return at;
}

/// What is at `at` after a field: a delimiter, a record's end (`\r\n` or
/// `\n`), the input's end, or (null) anything else. A `\r` alone is an error.
fn boundary(bytes: []const u8, at: usize) error{SyntaxError}!?Field.After {
    if (at == bytes.len) return .input_end;
    return switch (bytes[at]) {
        '\n' => .record_end,
        '\r' => if (at + 1 < bytes.len and bytes[at + 1] == '\n') .record_end else error.SyntaxError,
        else => null,
    };
}

/// Where the record after a field that ended it begins: past its `\r\n` or `\n`.
pub fn pastEnd(bytes: []const u8, end: usize) usize {
    if (end >= bytes.len) return bytes.len;
    return end + @as(usize, if (bytes[end] == '\r') 2 else 1);
}

/// Where the next record begins from `at`, past any blank lines, which where
/// the dialect trims may have white space on them, and any comments.
pub fn skipBlank(bytes: []const u8, from: usize, d: Dialect) usize {
    var at = from;
    while (at < bytes.len) {
        if (bytes[at] == d.comment) {
            at = pastEnd(bytes, std.mem.findScalarPos(u8, bytes, at, '\n') orelse bytes.len);
            continue;
        }
        const end = pastPadding(bytes, at, d);
        if (end == bytes.len) return end;
        if (bytes[end] == '\n') {
            at = end + 1;
        } else if (bytes[end] == '\r' and end + 1 < bytes.len and bytes[end + 1] == '\n') {
            at = end + 2;
        } else break;
    }
    return at;
}

/// A field's bytes as they are read, its doubled quotes made single and its
/// escapes taken off, into `out`, which holds `unescapedLength`. An escape is
/// never `inner`'s last byte, and a quote with none before it is doubled:
/// `field` saw to both.
pub fn unescape(inner: []const u8, d: Dialect, out: []u8) void {
    var n: usize = 0;
    var i: usize = 0;
    while (i < inner.len) : (n += 1) {
        const paired = inner[i] == d.quote or inner[i] == d.escape;
        // Of two quotes either is the quote; of an escape and a byte the byte is.
        out[n] = inner[i + @intFromBool(paired)];
        i += if (paired) 2 else 1;
    }
}
pub fn unescapedLength(inner: []const u8, d: Dialect) usize {
    if (d.escape == null) return inner.len - std.mem.countScalar(u8, inner, d.quote) / 2;
    var n: usize = 0;
    var i: usize = 0;
    while (special(inner, i, d)) |at| {
        n += at - i + 1;
        i = at + 2;
    }
    return n + (inner.len - i);
}

/// Whether a value must be quoted to be read back as itself: it holds the
/// delimiter, the quote, the escape or a line break, or white space at an end
/// that a reader would trim. (An empty one is the writer's call: unquoted it is
/// a null where one is taken.)
pub fn needsQuotes(value: []const u8, d: Dialect) bool {
    if (value.len != 0 and (d.padding(value[0]) or d.padding(value[value.len - 1]))) return true;
    for (value) |b| if (b == d.delimiter or b == d.quote or b == '\n' or b == '\r' or b == d.escape) return true;
    return false;
}

/// The quotes of a record that grows a line at a time: an odd number of them
/// leaves a quoted field open, so the line break after them is inside it, and
/// so does an escape at a line's end, which takes the break. An escaped quote is
/// not one of them. Each byte is looked at once, however many lines the
/// record has.
pub const Quotes = struct {
    quote: u8,
    escape: ?u8 = null,
    /// How many of the record's bytes have been looked at.
    counted: usize = 0,
    odd: bool = false,
    /// Whether the last byte is an escape, and whether it is one escaped.
    escaping: bool = false,
    escaped: bool = false,

    /// Whether `record`, the one asked about before and what has been joined
    /// to it since, goes on past its last line break.
    pub fn open(self: *Quotes, record: []const u8) bool {
        const added = record[self.counted..]; // the record only grows, so `counted` is within it
        self.counted = record.len;
        const escape = self.escape orelse {
            if (std.mem.countScalar(u8, added, self.quote) % 2 == 1) self.odd = !self.odd;
            return self.odd;
        };
        for (added) |b| {
            self.escaped = self.escaping;
            self.escaping = !self.escaped and b == escape;
            if (!self.escaped and b == self.quote) self.odd = !self.odd;
        }
        return self.odd or self.escaping;
    }
};

test "a growing record's quotes are counted once" {
    var record = "a,\"b\nc\nd\",e".*;
    var quotes: Quotes = .{ .quote = '"' };
    try std.testing.expect(quotes.open(record[0..4]));
    // What was counted is not read again: another quote there changes nothing.
    record[0] = '"';
    try std.testing.expect(quotes.open(record[0..6]));
    record[5] = '"';
    try std.testing.expect(!quotes.open(&record));
}

test "fields as RFC 4180 writes them" {
    const d: Dialect = .{};
    const row = "a,\"b,\"\"c\"\"\",,\"\"\r\nnext";
    var f = try field(row, 0, d);
    try std.testing.expectEqualStrings("a", f.bytes);
    f = try field(row, f.end + 1, d);
    try std.testing.expect(f.quoted and f.escaped);
    try std.testing.expectEqualStrings("b,\"\"c\"\"", f.bytes);
    var out: [16]u8 = undefined;
    unescape(f.bytes, d, out[0..unescapedLength(f.bytes, d)]);
    try std.testing.expectEqualStrings("b,\"c\"", out[0..unescapedLength(f.bytes, d)]);
    f = try field(row, f.end + 1, d);
    try std.testing.expectEqualStrings("", f.bytes);
    try std.testing.expect(!f.quoted);
    f = try field(row, f.end + 1, d);
    try std.testing.expect(f.quoted);
    try std.testing.expectEqual(Field.After.record_end, f.after);
    try std.testing.expectEqualStrings("next", row[pastEnd(row, f.end)..]);
    try std.testing.expectError(error.SyntaxError, field("a\"b", 0, d));
    try std.testing.expectError(error.SyntaxError, field("\"a\"b", 0, d));
    try std.testing.expectError(error.SyntaxError, field("\"a", 0, d));
    try std.testing.expectError(error.SyntaxError, field("a\rb", 0, d));
}

test "fields with white space around them, and with escapes" {
    const trimmed: Dialect = .{ .trim = true };
    const row = " a b\t, \" c \" ,  \r\n";
    var f = try field(row, 0, trimmed);
    try std.testing.expectEqualStrings("a b", f.bytes);
    f = try field(row, f.end + 1, trimmed);
    try std.testing.expectEqualStrings(" c ", f.bytes);
    try std.testing.expectEqual(Field.After.delimiter, f.after);
    f = try field(row, f.end + 1, trimmed);
    try std.testing.expectEqualStrings("", f.bytes);
    try std.testing.expectEqual(Field.After.record_end, f.after);
    // A delimiter is one, white space or not.
    const tabs: Dialect = .{ .trim = true, .delimiter = '\t' };
    f = try field("a \t\tb", 0, tabs);
    try std.testing.expectEqualStrings("a", f.bytes);
    f = try field("a \t\tb", f.end + 1, tabs);
    try std.testing.expectEqualStrings("", f.bytes);

    const d: Dialect = .{ .escape = '\\', .trim = true };
    var out: [16]u8 = undefined;
    const cases = [_][2][]const u8{
        .{ "a\\,b", "a,b" },
        .{ "\"a\\\"b\\\\\"", "a\"b\\" },
        .{ "\"a\"\"\\n\"", "a\"n" },
        .{ "a\\ ", "a " },
        .{ "\\\"a", "\"a" },
        .{ "a\\\nb", "a\nb" },
        .{ "\"\\,\\\r\"", ",\r" },
        .{ "\\ \\  ", "  " },
    };
    for (cases) |case| {
        f = try field(case[0], 0, d);
        try std.testing.expect(f.escaped);
        try std.testing.expectEqual(Field.After.input_end, f.after);
        const length = unescapedLength(f.bytes, d);
        unescape(f.bytes, d, out[0..length]);
        try std.testing.expectEqualStrings(case[1], out[0..length]);
    }
    for ([_][]const u8{ "a\\", "\"a\\", "\"a\\\"", "\"a\\\\\"b" }) |bad| try std.testing.expectError(error.SyntaxError, field(bad, 0, d));
}

test "blank lines and comments before a record" {
    const d: Dialect = .{ .comment = '#', .trim = true };
    try std.testing.expectEqual(0, skipBlank("a", 0, d));
    try std.testing.expectEqual(12, skipBlank("\n# \"x\r\n \t\n\r\n a", 0, d));
    // White space before it, and it is a field.
    try std.testing.expectEqual(0, skipBlank(" # x", 0, d));
    try std.testing.expectEqual(3, skipBlank("# x", 0, d));
    try std.testing.expectEqual(2, skipBlank("  ", 0, d));
    try std.testing.expectEqual(0, skipBlank("  \n", 0, .{}));
}

test "a dialect's bytes are different ones, and none a line break" {
    try std.testing.expect((Dialect{ .comment = '#', .escape = '\\', .trim = true }).valid());
    try std.testing.expect((Dialect{ .delimiter = '\t', .trim = true }).valid());
    try std.testing.expect((Dialect{ .quote = ' ' }).valid());
    try std.testing.expect(!(Dialect{ .quote = ' ', .trim = true }).valid());
    try std.testing.expect(!(Dialect{ .comment = ',' }).valid());
    try std.testing.expect(!(Dialect{ .escape = '"' }).valid());
    try std.testing.expect(!(Dialect{ .comment = '#', .escape = '#' }).valid());
    try std.testing.expect(!(Dialect{ .comment = '\n' }).valid());
    try std.testing.expect(!(Dialect{ .delimiter = '\r' }).valid());
}
