//! The lexical rules of ZON, as the Zig tokenizer has them: where whitespace,
//! comments, names, numbers, strings and characters end, and the bytes none of
//! them may hold. Nothing here allocates; every scan is linear in what it reads.
const std = @import("std");
const aegis = @import("aegis");
const work = @import("../core/work.zig");
const literal = std.zig.string_literal;

/// The UTF-8 byte-order mark, which may stand before a document and is no part
/// of it, as Zig's own tokenizer reads one.
pub const mark = "\u{feff}";

pub fn isSpace(b: u8) bool {
    return b == ' ' or b == '\t' or b == '\n' or b == '\r';
}

/// A byte a comment, string or character may not contain, newline apart.
fn forbidden(b: u8) bool {
    return b < 0x20 or b == 0x7f;
}

/// One run of whitespace, or one comment, from `at`; `at` if neither. A comment
/// with a byte the tokenizer refuses, or a doc comment, is not trivia: the `/`
/// is left for the grammar to refuse.
pub fn trivia(input: []const u8, at: usize) usize {
    if (at >= input.len) return at;
    const b = input[at];
    if (isSpace(b)) {
        var i = at + 1;
        while (i < input.len and isSpace(input[i])) i += 1;
        return i;
    }
    if (b != '/' or at + 1 >= input.len or input[at + 1] != '/') return at;
    // `///` and `//!` document something; ZON has nothing to document.
    if (at + 2 < input.len and (input[at + 2] == '!' or (input[at + 2] == '/' and !(at + 3 < input.len and input[at + 3] == '/')))) return at;
    var i = at + 2;
    while (i < input.len and input[i] != '\n') : (i += 1) {
        if (forbidden(input[i]) and !(input[i] == '\r' and i + 1 < input.len and input[i + 1] == '\n')) return at;
    }
    return i;
}

pub fn skipTrivia(input: []const u8, at: usize) usize {
    var i = at;
    while (true) {
        const next = trivia(input, i);
        if (next == i) return i;
        i = next;
    }
}

pub fn identifierStart(b: u8) bool {
    return std.ascii.isAlphabetic(b) or b == '_';
}

pub fn identifierEnd(input: []const u8, at: usize) usize {
    var i = at;
    while (i < input.len and (std.ascii.isAlphanumeric(input[i]) or input[i] == '_')) i += 1;
    return i;
}

/// The end of a number literal, which `number.valid` then holds to the grammar:
/// every byte a literal can hold, and a sign only where an exponent can take one.
pub fn numberEnd(input: []const u8, at: usize) usize {
    var i = at;
    while (i < input.len) : (i += 1) switch (input[i]) {
        '0'...'9', 'a'...'z', 'A'...'Z', '_', '.' => {},
        '+', '-' => switch (input[i - 1]) {
            'e', 'E', 'p', 'P' => {},
            else => break,
        },
        else => break,
    };
    return i;
}

const lanes = 16;
/// The first byte of `bytes` that ends a literal's plain run: the quote, an
/// escape, or a byte it may not hold.
fn special(bytes: []const u8, quote: u8) usize {
    var i: usize = 0;
    const lane_vector = @Vector(lanes, u8);
    while (i + lanes <= bytes.len) : (i += lanes) {
        const chunk: lane_vector = bytes[i..][0..lanes].*;
        const hit = (chunk < @as(lane_vector, @splat(0x20))) | (chunk == @as(lane_vector, @splat(0x7f))) | (chunk == @as(lane_vector, @splat(quote))) | (chunk == @as(lane_vector, @splat('\\')));
        if (@reduce(.Or, hit)) break;
    }
    while (i < bytes.len) : (i += 1) {
        const b = bytes[i];
        if (b == quote or b == '\\' or forbidden(b)) return i;
    }
    return i;
}

/// The index of the quote that closes a literal whose body begins at `from`.
pub fn literalEnd(input: []const u8, from: usize, quote: u8) error{SyntaxError}!usize {
    var i = from;
    while (true) {
        i += special(input[i..], quote);
        if (i >= input.len) return error.SyntaxError;
        const b = input[i];
        if (b == quote) return i;
        if (b != '\\') return error.SyntaxError;
        // The byte after a backslash is the escape's own; its meaning is read later.
        i += 1;
        if (i >= input.len or forbidden(input[i])) return error.SyntaxError;
        i += 1;
    }
}

pub fn stringEnd(input: []const u8, from: usize) error{SyntaxError}!usize {
    return literalEnd(input, from, '"');
}

/// The bytes the escape at `at` means, in `buffer`; `at` moves past it.
fn escaped(token: []const u8, at: *usize, buffer: *[4]u8) error{SyntaxError}![]const u8 {
    const by_number = token[at.* + 1] == 'u';
    const cp = switch (literal.parseEscapeSequence(token, at)) {
        .success => |cp| cp,
        .failure => return error.SyntaxError,
    };
    if (by_number) return buffer[0 .. std.unicode.utf8Encode(cp, buffer) catch return error.SyntaxError];
    buffer[0] = @intCast(cp); // safe: any other escape is of one byte
    return buffer[0..1];
}
/// Where the next backslash of a literal's body is, or where the body ends.
fn nextEscape(token: []const u8, from: usize) usize {
    return std.mem.findScalarPos(u8, token, from, '\\') orelse (token.len - 1);
}

/// How many bytes a string literal means, `token` being the literal with its
/// quotes, as `stringEnd` found where it ends.
pub fn unescapedLength(token: []const u8) error{SyntaxError}!usize {
    var n: usize = 0;
    var at: usize = 1;
    while (true) {
        const next = nextEscape(token, at);
        n += next - at;
        at = next;
        if (at == token.len - 1) return n;
        var buffer: [4]u8 = undefined;
        n += (try escaped(token, &at, &buffer)).len;
    }
}

/// `unescapedLength` of a literal nothing will read: its bytes are held to UTF-8 as they are
/// spelled, and none is kept.
pub fn checkedLength(token: []const u8) error{ SyntaxError, InvalidUtf8 }!usize {
    var buffer: [64]u8 = undefined;
    var checked: Checked = .{ .writer = .{ .buffer = &buffer, .vtable = &.{ .drain = Checked.drain } } };
    switch (literal.parseWrite(&checked.writer, token) catch return error.SyntaxError) {
        .success => {},
        .failure => return error.SyntaxError,
    }
    const rest = checked.writer.buffered();
    if (!checked.valid or !std.unicode.utf8ValidateSlice(rest)) return error.InvalidUtf8;
    return checked.passed + rest.len;
}
const Checked = struct {
    writer: std.Io.Writer,
    /// The bytes checked and let go.
    passed: usize = 0,
    valid: bool = true,

    fn drain(w: *std.Io.Writer, _: []const []const u8, _: usize) std.Io.Writer.Error!usize {
        const self: *Checked = @alignCast(@fieldParentPtr("writer", w));
        const whole = wholeEnd(w.buffered());
        if (!std.unicode.utf8ValidateSlice(w.buffered()[0..whole])) self.valid = false;
        self.passed += whole;
        // Room was made in the buffer, for the caller's own bytes to go there next: `parseWrite`
        // writes a character at a time, where a write longer than the buffer would never fit.
        return w.consume(whole);
    }
    /// Where `bytes` end without a sequence the end cuts, which the next bytes may complete.
    fn wholeEnd(bytes: []const u8) usize {
        var back: usize = 1;
        while (back <= 3 and back <= bytes.len) : (back += 1) {
            const lead = bytes[bytes.len - back];
            if (lead & 0xc0 == 0x80) continue;
            const length = std.unicode.utf8ByteSequenceLength(lead) catch return bytes.len;
            return if (length > back) bytes.len - back else bytes.len;
        }
        return bytes.len;
    }
};

/// The bytes a string literal means into `out`, as long as `unescapedLength`
/// measured them: each run between two escapes in one copy. An escape that is
/// none is a syntax error, as it is there.
pub fn unescape(token: []const u8, out: []u8) error{SyntaxError}!void {
    var n: usize = 0;
    var at: usize = 1;
    while (true) {
        const next = nextEscape(token, at);
        if (next > at) {
            work.scalarPiece();
            @memcpy(out[n..][0 .. next - at], token[at..next]);
            n += next - at;
            at = next;
        }
        if (at == token.len - 1) break;
        var buffer: [4]u8 = undefined;
        const meant = try escaped(token, &at, &buffer);
        work.scalarPiece();
        @memcpy(out[n..][0..meant.len], meant);
        n += meant.len;
    }
    aegis.assert.invariant(n == out.len, "the literal fills the length measured for it");
}

test unescape {
    const letters: [4096]u8 = @splat('a');
    const Case = struct { []const u8, usize };
    for ([_]Case{
        .{ "\"\\n\"", 1 },
        .{ "\"a\\tb\\\\\\\"c\\'\"", 7 },
        .{ "\"\\x41\\u{e9}\\u{1F600}\\r z\"", 5 },
        .{ "\"" ++ letters ++ "\\n" ++ letters ++ "\"", 3 },
    }) |case| {
        const want = try literal.parseAlloc(std.testing.allocator, case[0]);
        defer std.testing.allocator.free(want);
        const out = try std.testing.allocator.alloc(u8, try unescapedLength(case[0]));
        defer std.testing.allocator.free(out);
        var counts: work.Counts = .{};
        work.observe(&counts);
        defer work.observe(null);
        try unescape(case[0], out);
        try std.testing.expectEqualStrings(want, out);
        try std.testing.expectEqual(case[1], counts.scalar_pieces);
    }
    for ([_][]const u8{ "\"\\q\"", "\"\\x4\"", "\"\\u{\"", "\"\\u{}\"", "\"\\u{d800}\"", "\"\\u{110000}\"", "\"a\\u\"" }) |token| {
        try std.testing.expectError(error.InvalidLiteral, literal.parseAlloc(std.testing.allocator, token));
        try std.testing.expectError(error.SyntaxError, unescapedLength(token));
    }
}

pub const Character = struct { value: u21, end: usize };

/// The character literal at `at`, an opening quote.
pub fn character(input: []const u8, at: usize) error{SyntaxError}!Character {
    const end = try literalEnd(input, at + 1, '\'');
    // std indexes the whole UTF-8 sequence a lead byte announces, and does
    // not look that the literal holds it: `'\xe2'` is out of bounds there.
    const inner = input[at + 1 .. end];
    if (inner.len != 0 and inner[0] != '\\') {
        const length = std.unicode.utf8ByteSequenceLength(inner[0]) catch return error.SyntaxError;
        if (inner.len < length) return error.SyntaxError;
    }
    return switch (literal.parseCharLiteral(input[at .. end + 1])) {
        .success => |value| .{ .value = value, .end = end + 1 },
        .failure => error.SyntaxError,
    };
}

pub const Line = struct {
    /// What follows the two backslashes, without its line ending.
    content: []const u8,
    /// Where the content ends, which is where the literal ends if this is its last line.
    content_end: usize,
    /// The start of the next line.
    next: usize,
};

/// The multiline string line at `at`, which begins `\\`.
pub fn multilineLine(input: []const u8, at: usize) ?Line {
    if (at + 1 >= input.len or input[at] != '\\' or input[at + 1] != '\\') return null;
    var i = at + 2;
    while (i < input.len and input[i] != '\n') : (i += 1) {
        const b = input[i];
        if (b == '\r' and i + 1 < input.len and input[i + 1] == '\n') break;
        if (forbidden(b)) return null;
    }
    const content_end = i;
    var next = i;
    if (next < input.len and input[next] == '\r') next += 1;
    if (next < input.len) next += 1;
    return .{ .content = input[at + 2 .. content_end], .content_end = content_end, .next = next };
}

/// Whether checked `source` ends in a line that only a line break ends: a
/// `//` comment, or a multiline string's.
pub fn endsOpen(source: []const u8) bool {
    // Nothing else goes on past the line it starts on.
    var at = if (std.mem.findScalarLast(u8, source, '\n')) |k| k + 1 else 0;
    while (at < source.len) : (at += 1) switch (source[at]) {
        '"', '\'' => |quote| {
            at += 1;
            while (at < source.len and source[at] != quote) : (at += 1) {
                if (source[at] == '\\') at += 1;
            }
        },
        // Outside quotes a slash begins a comment and a backslash a string's line.
        '/', '\\' => return true,
        else => {},
    };
    return false;
}

test endsOpen {
    for ([_][]const u8{ "\\\\a", "\\\\a\n  \\\\b // c", "1 // c", ".{ 1, // c\n 2 } // d" }) |source| try std.testing.expect(endsOpen(source));
    for ([_][]const u8{ "", "1", "\\\\a\n", ".{ // c\n }", "\"a // \\\" \\\\ b\"", ".{ '\\'', '\"', \"//\" }" }) |source| try std.testing.expect(!endsOpen(source));
}
