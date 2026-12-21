//! Minified JSON laid out as `std.json` lays a value out under an indenting
//! `whitespace` option, as the bytes go by: the encoder writes one layout, and
//! this is every other. JSON5's comments and either of its quotes, which a
//! `Raw` may bring, are laid out too.

const std = @import("std");

/// A writer that takes one minified JSON value and hands `out` the same
/// value indented, byte for byte as `std.json.Stringify` writes it with
/// `whitespace`: a line per member and per item, `": "` after a key, and an
/// empty object or array as `{}` or `[]`.
///
/// Whitespace outside strings is dropped first, so a value whose bytes were
/// already spaced — a `Raw` — is laid out with the rest rather than left as
/// it was written. A comment is kept as it is: a `/* */` one in the line it
/// comes in, a `//` one with a line break after it.
pub const Indent = struct {
    out: *std.Io.Writer,
    unit: []const u8,
    depth: usize = 0,
    /// What the next byte is part of: a token between strings and comments,
    /// a string or the byte after a backslash in one, or a comment, from the
    /// slash that begins it; `star` is after a `*` in a `/* */` one.
    within: enum { between, string, escape, slash, line_comment, block_comment, star } = .between,
    /// The quote that ends the string.
    quote: u8 = '"',
    /// How many bytes of U+2028 or U+2029, which end a `//` comment as a line
    /// feed does, the last ones of the comment are.
    separator: u2 = 0,
    /// What stands before the next token, written once it is known which it
    /// is. `opened` is a line break too, after a bracket: a closing one there
    /// makes an empty pair with nothing between. `indentation` is what is left
    /// of a line break after a `//` comment.
    owed: enum { nothing, space, line, opened, indentation } = .nothing,
    interface: std.Io.Writer,

    /// `unit` is one level of indentation; empty passes the bytes through.
    pub fn init(out: *std.Io.Writer, unit: []const u8, buffer: []u8) Indent {
        return .{
            .out = out,
            .unit = unit,
            .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer },
        };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Indent = @alignCast(@fieldParentPtr("interface", w));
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

    fn feed(self: *Indent, bytes: []const u8) std.Io.Writer.Error!void {
        if (self.unit.len == 0) return self.out.writeAll(bytes);
        for (bytes) |b| try self.byte(b);
    }

    fn byte(self: *Indent, b: u8) std.Io.Writer.Error!void {
        const out = self.out;
        switch (self.within) {
            .between => return self.token(b),
            .string => if (b == '\\') {
                self.within = .escape;
            } else if (b == self.quote) {
                self.within = .between;
            },
            .escape => self.within = .string,
            .slash => {
                self.within = if (b == '*') .block_comment else .line_comment;
                self.separator = 0;
            },
            .block_comment => if (b == '*') {
                self.within = .star;
            },
            .star => if (b == '/') {
                self.within = .between;
                self.owed = .space;
            } else if (b != '*') {
                self.within = .block_comment;
            },
            .line_comment => {
                if (b == '\n' or b == '\r') return self.endComment();
                const separated = self.separator == 2 and (b == 0xa8 or b == 0xa9);
                self.separator = if (b == 0xe2) 1 else if (self.separator == 1 and b == 0x80) 2 else 0;
                try out.writeByte(b);
                if (separated) return self.endComment();
                return;
            },
        }
        try out.writeByte(b);
    }

    /// A byte outside strings and comments: one of a token, or the slash that
    /// begins a comment.
    fn token(self: *Indent, b: u8) std.Io.Writer.Error!void {
        const out = self.out;
        const owed = self.owed;
        switch (b) {
            ' ', '\t', '\r', '\n', 0x0b, 0x0c => return,
            '}', ']' => {
                self.depth -= 1;
                switch (owed) {
                    .opened => {},
                    .indentation => try self.indentation(),
                    .nothing, .space, .line => try self.newline(),
                }
                self.owed = .nothing;
                return out.writeByte(b);
            },
            ',', ':' => {
                if (owed == .indentation) try self.indentation();
                self.owed = if (b == ',') .line else .space;
                return out.writeByte(b);
            },
            else => {},
        }
        switch (owed) {
            .nothing => if (b == '/') try out.writeByte(' '),
            .space => try out.writeByte(' '),
            .line, .opened => try self.newline(),
            .indentation => try self.indentation(),
        }
        self.owed = .nothing;
        switch (b) {
            '{', '[' => {
                self.depth += 1;
                self.owed = .opened;
            },
            '"', '\'' => {
                self.quote = b;
                self.within = .string;
            },
            '/' => self.within = .slash,
            else => {},
        }
        try out.writeByte(b);
    }

    /// Ends a `//` comment, whose line nothing may follow on.
    fn endComment(self: *Indent) std.Io.Writer.Error!void {
        self.within = .between;
        self.owed = .indentation;
        try self.out.writeByte('\n');
    }

    fn newline(self: *Indent) std.Io.Writer.Error!void {
        try self.out.writeByte('\n');
        try self.indentation();
    }

    fn indentation(self: *Indent) std.Io.Writer.Error!void {
        for (0..self.depth) |_| try self.out.writeAll(self.unit);
    }
};

test Indent {
    const V = struct {
        a: u8 = 1,
        e: struct {} = .{},
        l: []const u8 = "a\"{,:}",
        n: []const []const u8 = &.{ "x", "y" },
        o: struct { p: ?u8 = null, q: []const u8 = &.{}, r: []const u32 = &.{} } = .{},
    };
    inline for (.{ .{ .indent_2, "  " }, .{ .indent_tab, "\t" }, .{ .indent_1, " " }, .{ .minified, "" } }) |case| {
        const whitespace = case[0];
        var expected: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer expected.deinit();
        try std.json.Stringify.value(V{}, .{ .whitespace = whitespace }, &expected.writer);

        var minified: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer minified.deinit();
        try std.json.Stringify.value(V{}, .{}, &minified.writer);

        var got: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer got.deinit();
        var buffer: [3]u8 = undefined;
        var indent: Indent = .init(&got.writer, case[1], &buffer);
        try indent.interface.writeAll(minified.written());
        try indent.interface.flush();
        try std.testing.expectEqualStrings(expected.written(), got.written());
    }
}

test "comments, either quote and a final comma are laid out as JSON5 has them" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "{a:'x y, z: {',\"b\":'it\\'s'}", "{\n  a: 'x y, z: {',\n  \"b\": 'it\\'s'\n}" },
        .{ "{a:1 // it's, one\r\n, b:2}", "{\n  a: 1 // it's, one\n  ,\n  b: 2\n}" },
        .{ "[1,// one\n]", "[\n  1,\n  // one\n]" },
        .{ "[/*/ 'c' **/1/*d*/,/*e*/ ]", "[\n  /*/ 'c' **/ 1 /*d*/,\n  /*e*/\n]" },
        .{ "[1,2,]", "[\n  1,\n  2,\n]" },
        .{ "[// c\xe2\x80\xa8\xe2\x80\xa91]", "[\n  // c\xe2\x80\xa8\n  \xe2\x80\xa91\n]" },
        .{ "{ }// c\n", "{} // c\n" },
    };
    for (cases) |case| {
        var got: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer got.deinit();
        var buffer: [3]u8 = undefined;
        var indent: Indent = .init(&got.writer, "  ", &buffer);
        try indent.interface.writeAll(case[0]);
        try indent.interface.flush();
        try std.testing.expectEqualStrings(case[1], got.written());
    }
}
