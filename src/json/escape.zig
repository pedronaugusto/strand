//! JSON with more of its text escaped than it needs, as the bytes go by: the
//! encoder escapes what JSON must, and this what a page or a channel of ASCII
//! cannot take. JSON has such a character nowhere but in a string, where its
//! escape is the same text. In JSON5 a `Raw` may bring one between tokens or in
//! a comment, where it is written as what it is there.
const std = @import("std");
const aegis = @import("aegis");
const xenoglyph = @import("xenoglyph");
const json5_tokens = @import("json5.zig");

/// What is written as `\uXXXX` that JSON has no need to escape. What is read
/// back is the same.
pub const Escape = struct {
    /// `<`, `>` and `&`, and U+2028 and U+2029: a document so written holds
    /// neither `</script>` nor `<!--`, and stands in an HTML page's `<script>`
    /// as it is.
    html: bool = false,
    /// Every character past U+007F, one past U+FFFF as its two surrogates: the
    /// document is ASCII.
    non_ascii: bool = false,

    pub fn any(escape: Escape) bool {
        return escape.html or escape.non_ascii;
    }
};

/// A writer that takes JSON and hands `out` the same with `escape`'s characters
/// escaped. Bytes that are no UTF-8 are not written: the encoder lets none by.
pub const Escaping = struct {
    out: *std.Io.Writer,
    escape: Escape,
    json5: bool,
    /// A character whose bytes have not all come.
    character: [4]u8 = undefined,
    held: u3 = 0,
    /// What the next byte is part of, which only JSON5 needs to know.
    within: enum { between, string, escaped, slash, line_comment, block_comment, star } = .between,
    /// The quote that ends the string.
    quote: u8 = '"',
    interface: std.Io.Writer,

    pub fn init(out: *std.Io.Writer, escape: Escape, json5: bool, buffer: []u8) Escaping {
        return .{ .out = out, .escape = escape, .json5 = json5, .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer } };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Escaping = @alignCast(@fieldParentPtr("interface", w));
        try self.feed(w.buffered());
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try self.feed(bytes);
            n += bytes.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| try self.feed(last);
        return n + last.len * splat;
    }

    fn feed(self: *Escaping, bytes: []const u8) std.Io.Writer.Error!void {
        var from: usize = 0;
        for (bytes, 0..) |b, i| {
            const special = b >= 0x80 or (self.escape.html and (b == '<' or b == '>' or b == '&'));
            if (!special) {
                if (self.json5) self.step(b);
                continue;
            }
            if (from < i) try self.out.writeAll(bytes[from..i]);
            from = i + 1;
            if (b < 0x80) {
                try self.write(b);
                continue;
            }
            self.character[self.held] = b;
            self.held += 1;
            const len = std.unicode.utf8ByteSequenceLength(self.character[0]) catch aegis.assert.never("the encoder writes UTF-8 alone");
            if (self.held < len) continue;
            const whole = self.character[0..len];
            self.held = 0;
            // The encoder writes UTF-8 alone, and this is one sequence of it.
            const scalar = xenoglyph.utf8.decode(whole).code_point;
            if (self.escape.non_ascii or scalar == 0x2028 or scalar == 0x2029) try self.write(scalar) else {
                switch (self.within) {
                    .escaped => self.within = .string,
                    .star => self.within = .block_comment,
                    .between, .string, .slash, .line_comment, .block_comment => {},
                }
                try self.out.writeAll(whole);
            }
        }
        if (from < bytes.len) try self.out.writeAll(bytes[from..]);
    }

    /// Writes `scalar`, one to escape, as what it is where it stands.
    fn write(self: *Escaping, scalar: u21) std.Io.Writer.Error!void {
        const ends_line = scalar == 0x2028 or scalar == 0x2029;
        switch (self.within) {
            // Between JSON5's tokens it is space, or a letter of a name.
            .between => if (self.json5) {
                var bytes: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(scalar, &bytes) catch aegis.assert.never("it was decoded");
                if (json5_tokens.space(bytes[0..len], 0) == len) return self.out.writeByte(' ');
            },
            .line_comment => if (ends_line) {
                self.within = .between;
                return self.out.writeByte('\n');
            },
            // The backslash is written: with a line's end it is no text at all.
            .escaped => {
                self.within = .string;
                if (ends_line) return self.out.writeByte('\n');
                return self.units(scalar, "u");
            },
            .star => self.within = .block_comment,
            .string, .slash, .block_comment => {},
        }
        return self.units(scalar, "\\u");
    }

    fn units(self: *Escaping, scalar: u21, first: []const u8) std.Io.Writer.Error!void {
        if (scalar < 0x10000) return self.out.print("{s}{x:0>4}", .{ first, scalar });
        const rest = scalar - 0x10000;
        return self.out.print("{s}{x:0>4}\\u{x:0>4}", .{ first, 0xd800 + (rest >> 10), 0xdc00 + (rest & 0x3ff) });
    }

    /// Goes on past `b`, a byte written as it is.
    fn step(self: *Escaping, b: u8) void {
        self.within = switch (self.within) {
            .between => switch (b) {
                '"', '\'' => blk: {
                    self.quote = b;
                    break :blk .string;
                },
                '/' => .slash,
                else => .between,
            },
            .string => if (b == '\\') .escaped else if (b == self.quote) .between else .string,
            .escaped => .string,
            .slash => if (b == '*') .block_comment else .line_comment,
            .line_comment => if (b == '\n' or b == '\r') .between else .line_comment,
            .block_comment => if (b == '*') .star else .block_comment,
            .star => switch (b) {
                '/' => .between,
                '*' => .star,
                else => .block_comment,
            },
        };
    }
};
