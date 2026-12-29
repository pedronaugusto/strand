//! CSV: RFC 4180's own examples, rows as structs by the header and as tuples
//! by position, nulls as empty fields, the dialects, streaming rows, and what
//! the writer writes read back as it was.
const std = @import("std");
const csv = @import("csv.zig");
const core = @import("core.zig");
const fixtures = @import("testing/fixtures.zig");
const shakedown = @import("shakedown");
const gen = shakedown.gen;

const gpa = std.testing.allocator;

const Mode = enum { fast, careful };
const Row = struct {
    name: []const u8,
    count: u32,
    ratio: f64 = 0,
    mode: Mode = .fast,
    note: ?[]const u8 = null,
    limit: ?u16 = null,
};

test "rows by the header's names: quoted fields, doubled quotes, line breaks inside quotes" {
    const input = "count,name,limit,note\r\n" ++
        "1,plain,,\r\n" ++
        "2,\"with, comma\",7,\"\"\r\n" ++
        "3,\"quote \"\"inside\"\"\",,\"two\r\nlines\"\n";
    var parsed = try csv.parse([]const Row, gpa, input, .{});
    defer parsed.deinit();
    const rows = parsed.value;
    try std.testing.expectEqual(3, rows.len);
    try std.testing.expectEqualStrings("plain", rows[0].name);
    try std.testing.expectEqual(null, rows[0].limit);
    try std.testing.expectEqual(null, rows[0].note);
    try std.testing.expectEqualStrings("with, comma", rows[1].name);
    try std.testing.expectEqual(7, rows[1].limit);
    // A quoted empty field is the empty text, not a null.
    try std.testing.expectEqualStrings("", rows[1].note.?);
    try std.testing.expectEqualStrings("quote \"inside\"", rows[2].name);
    try std.testing.expectEqualStrings("two\r\nlines", rows[2].note.?);
    // An unquoted field with no doubled quote is a span of the input.
    try std.testing.expect(rows[0].name.ptr == input[std.mem.find(u8, input, "plain").?..].ptr);
}

test "rows by position, with no header" {
    const Pair = struct { []const u8, i32 };
    var parsed = try csv.parse([]const Pair, gpa, "a,1\nb,-2\n\nc,3", .{ .dialect = .{ .header = false } });
    defer parsed.deinit();
    try std.testing.expectEqual(3, parsed.value.len);
    try std.testing.expectEqualStrings("c", parsed.value[2][0]);
    try std.testing.expectEqual(-2, parsed.value[1][1]);
    var arrays = try csv.parse([]const [3]u8, gpa, "1,2,3\r\n4,5,6\r\n", .{ .dialect = .{ .header = false } });
    defer arrays.deinit();
    try std.testing.expectEqual(6, arrays.value[1][2]);
}

test "what CSV cannot mean is refused" {
    const cases = [_]struct { input: []const u8, err: anyerror }{
        // A row with fewer or more fields than the header.
        .{ .input = "name,count\na\n", .err = error.SyntaxError },
        .{ .input = "name,count\na,1,extra\n", .err = error.SyntaxError },
        // A quote inside an unquoted field, text after a closing quote, a
        // quote never closed, a carriage return alone.
        .{ .input = "name,count\na\"b,1\n", .err = error.SyntaxError },
        .{ .input = "name,count\n\"a\"b,1\n", .err = error.SyntaxError },
        .{ .input = "name,count\n\"a,1\n", .err = error.SyntaxError },
        .{ .input = "name,count\na\rb,1\n", .err = error.SyntaxError },
        // Numbers in JSON's spelling, an empty field where no null is taken.
        .{ .input = "name,count\na,01\n", .err = error.UnexpectedType },
        .{ .input = "name,count\na,\n", .err = error.UnexpectedType },
        .{ .input = "name,count\na,-1\n", .err = error.NumberOutOfRange },
        .{ .input = "name,count,mode\na,1,slow\n", .err = error.UnknownVariant },
        .{ .input = "name,count,extra\na,1,x\n", .err = error.UnknownField },
        .{ .input = "name,name,count\na,b,1\n", .err = error.DuplicateField },
        .{ .input = "count\n1\n", .err = error.MissingField },
        .{ .input = "name,count\n\xff,1\n", .err = error.InvalidUtf8 },
    };
    for (cases) |case| {
        try std.testing.expectError(case.err, csv.parse([]const Row, gpa, case.input, .{}));
    }
    // A struct row needs the header's names.
    try std.testing.expectError(error.UnexpectedType, csv.parse([]const Row, gpa, "a,1\n", .{ .dialect = .{ .header = false } }));
    // Unknown columns are skipped when asked.
    var parsed = try csv.parse([]const Row, gpa, "extra,name,count\nx,a,1\n", .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqualStrings("a", parsed.value[0].name);
}

test "a dialect: semicolons and single quotes, LF endings written" {
    const dialect: csv.Dialect = .{ .delimiter = ';', .quote = '\'', .line_ending = .lf };
    const rows = [_]Row{
        .{ .name = "it's; here", .count = 1, .ratio = 0.5, .mode = .careful, .note = "", .limit = 3 },
        .{ .name = "b", .count = 2 },
    };
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try csv.write(&out.writer, &rows, .{ .dialect = dialect });
    try std.testing.expectEqualStrings("name;count;ratio;mode;note;limit\n'it''s; here';1;0.5;careful;'';3\nb;2;0;fast;;\n", out.written());
    var parsed = try csv.parse([]const Row, gpa, out.written(), .{ .dialect = dialect });
    defer parsed.deinit();
    try std.testing.expectEqualStrings("it's; here", parsed.value[0].name);
    try std.testing.expectEqualStrings("", parsed.value[0].note.?);
    try std.testing.expectEqual(null, parsed.value[1].note);
    try std.testing.expectEqual(null, parsed.value[1].limit);
}

test "RFC 4180's examples write and read as the RFC writes them" {
    const Quoted = struct { aaa: []const u8, bbb: []const u8, ccc: []const u8 };
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try csv.write(&out.writer, &[_]Quoted{
        .{ .aaa = "zzz", .bbb = "yyy", .ccc = "xxx" },
        .{ .aaa = "b\r\nbb", .bbb = "b\"bb", .ccc = "ccc" },
    }, .{});
    try std.testing.expectEqualStrings("aaa,bbb,ccc\r\nzzz,yyy,xxx\r\n\"b\r\nbb\",\"b\"\"bb\",ccc\r\n", out.written());
    var parsed = try csv.parse([]const Quoted, gpa, out.written(), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("b\r\nbb", parsed.value[1].aaa);
    try std.testing.expectEqualStrings("b\"bb", parsed.value[1].bbb);
}

test "rows streamed off a reader, across line breaks in quotes, numbered and placed" {
    const input = "\xef\xbb\xbfname,count,note\r\n" ++
        "a,1,\"first\r\nsecond\"\r\n" ++
        "\r\n" ++
        "b,x,\r\n" ++
        "c,3,\r\n";
    var source: std.Io.Reader = .fixed(input);
    var rows: csv.Reader(Row) = .init(gpa, &source, .{});
    defer rows.deinit();
    const first = (try rows.next()).?;
    try std.testing.expectEqualStrings("a", first.value.name);
    try std.testing.expectEqualStrings("first\r\nsecond", first.value.note.?);
    try std.testing.expectEqual(1, first.number);
    try std.testing.expectEqual(2, first.line);
    // A row that is not a `Row` is refused, and the reader reads on.
    try std.testing.expectError(error.MalformedRow, rows.next());
    try std.testing.expectEqual(error.UnexpectedType, rows.fault.err.?);
    try std.testing.expectEqual(5, rows.fault.line);
    const third = (try rows.next()).?;
    try std.testing.expectEqualStrings("c", third.value.name);
    try std.testing.expectEqual(null, third.value.note);
    try std.testing.expectEqual(null, try rows.next());
}

test "a byte-order mark before a document is no part of it, whole and streamed" {
    const Pair = struct { name: []const u8, count: u8 };
    const Cells = struct { []const u8, u8 };
    const header: csv.ParseOptions = .{};
    const bare: csv.ParseOptions = .{ .dialect = .{ .header = false } };
    inline for (.{
        .{ Pair, "\u{feff}name,count\r\na,1\r\n", header },
        .{ Pair, "\u{feff}\"name\",count\na,1\n", header },
        .{ Pair, "\u{feff}\r\nname,count\na,1\n", header },
        .{ Cells, "\u{feff}a,1\n", bare },
        .{ Cells, "\u{feff}\"a\",1", bare },
    }) |case| {
        const T, const input, const options = case;
        const name = comptime @typeInfo(T).@"struct".field_names[0];
        var parsed = try csv.parse([]const T, gpa, input, options);
        defer parsed.deinit();
        try std.testing.expectEqual(1, parsed.value.len);
        try std.testing.expectEqualStrings("a", @field(parsed.value[0], name));
        var owned = try csv.parseOwned([]const T, gpa, input, options);
        defer owned.deinit();
        try std.testing.expectEqualStrings("a", @field(owned.value[0], name));
        var state: std.heap.ArenaAllocator = .init(gpa);
        defer state.deinit();
        const leaky = try csv.parseLeaky([]const T, state.allocator(), input, options);
        try std.testing.expectEqualStrings("a", @field(leaky[0], name));
        var source: std.Io.Reader = .fixed(input);
        var rows: csv.Reader(T) = .init(gpa, &source, .{ .parse = options });
        defer rows.deinit();
        try std.testing.expectEqualStrings("a", @field((try rows.next()).?.value, name));
        try std.testing.expectEqual(null, try rows.next());
    }
    // Only one is a mark, and only before everything else.
    var twice = try csv.parse([]const Cells, gpa, "\u{feff}\u{feff}a,1\n\u{feff}b,2\n", bare);
    defer twice.deinit();
    try std.testing.expectEqualStrings("\u{feff}a", twice.value[0][0]);
    try std.testing.expectEqualStrings("\u{feff}b", twice.value[1][0]);
    // Text that starts with one is written so that it is read back as text.
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try csv.write(&out.writer, @as([]const Cells, &.{ .{ "\u{feff}a", 1 }, .{ "b", 2 } }), .{ .dialect = bare.dialect });
    try std.testing.expectEqualStrings("\"\u{feff}a\",1\r\nb,2\r\n", out.written());
    var again = try csv.parse([]const Cells, gpa, out.written(), bare);
    defer again.deinit();
    try std.testing.expectEqualStrings("\u{feff}a", again.value[0][0]);
    var source: std.Io.Reader = .fixed(out.written());
    var rows: csv.Reader(Cells) = .init(gpa, &source, .{ .parse = bare });
    defer rows.deinit();
    try std.testing.expectEqualStrings("\u{feff}a", (try rows.next()).?.value[0]);
}

test "a row there was no memory for is not malformed, and is read by the next call" {
    const One = struct { name: []const u8, note: []const u8 };
    var at: usize = 0;
    while (true) : (at += 1) {
        var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = at });
        var source: std.Io.Reader = .fixed("\"name\",note\n\"a\"\"b\",1\n\"c\"\"d\",2\n");
        var rows: csv.Reader(One) = .init(failing.allocator(), &source, .{});
        defer rows.deinit();
        var refused = false;
        for ([_][]const u8{ "a\"b", "c\"d" }) |want| {
            const row = rows.next() catch |err| again: {
                try std.testing.expectEqual(error.OutOfMemory, err);
                try std.testing.expect(!refused);
                refused = true;
                failing.fail_index = std.math.maxInt(usize);
                break :again try rows.next();
            };
            try std.testing.expectEqualStrings(want, row.?.value.name);
        }
        try std.testing.expectEqual(null, try rows.next());
        try std.testing.expectEqual(2, rows.rows);
        if (!refused) break;
    }
    // The header's names and a row's text are each allocated.
    try std.testing.expect(at >= 2);
}

test "a row or a header of several lines there was no memory for is read whole by the next call" {
    const One = struct { name: []const u8, note: u8 };
    // Longer than the line buffer is at first, so that it grows inside the row.
    const text = "multi\nq,z\n" ++ @as([300]u8, @splat('x')) ++ "\nend";
    const input = "\"passed\nover\",name,note\n0,\"" ++ text ++ "\",1\n0,b,2\n";
    for ([_]bool{ false, true }) |streamed| {
        var at: usize = 0;
        while (true) : (at += 1) {
            var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = at, .resize_fail_index = 0 });
            var buffer: [5]u8 = undefined;
            var chunked: fixtures.Chunked = .init(input, &buffer, 3);
            var fixed: std.Io.Reader = .fixed(input);
            var rows: csv.Reader(One) = .init(failing.allocator(), if (streamed) &chunked.interface else &fixed, .{
                .parse = .{ .ignore_unknown_fields = true },
            });
            defer rows.deinit();
            var refused = false;
            for ([_][]const u8{ text, "b" }, 1.., [_]u64{ 3, 7 }) |name, number, line| {
                const row = rows.next() catch |err| again: {
                    try std.testing.expectEqual(error.OutOfMemory, err);
                    try std.testing.expect(!refused);
                    refused = true;
                    failing.fail_index = std.math.maxInt(usize);
                    break :again try rows.next();
                };
                try std.testing.expectEqualStrings(name, row.?.value.name);
                try std.testing.expectEqual(number, row.?.value.note);
                try std.testing.expectEqual(line, row.?.line);
                const first = std.mem.find(u8, input, "0,").?;
                try std.testing.expectEqual(@as(u64, if (number == 1) first else first + "0,\"\",1\n".len + text.len), row.?.offset);
            }
            try std.testing.expectEqual(null, try rows.next());
            if (!refused) break;
        }
        // The line buffer and the header's names are each allocated.
        try std.testing.expect(at >= 2);
    }
}

test "a row past the allocation limit is refused, and the reader reads on" {
    // Whether the field is exactly its digits is worked out in scratch, which
    // the limit counts and this many digits are past.
    const Exact = struct {
        x: f64,
        pub const strand = .{ .fields = .{ .x = .{ .exact = true } } };
    };
    var source: std.Io.Reader = .fixed("x\n0.5" ++ @as([100]u8, @splat('0')) ++ "\n0\n");
    var rows: csv.Reader(Exact) = .init(gpa, &source, .{ .parse = .{ .limits = .{ .allocation_bytes = .fromRaw(200) } } });
    defer rows.deinit();
    try std.testing.expectError(error.MalformedRow, rows.next());
    try std.testing.expectEqual(error.AllocationLimit, rows.fault.err.?);
    try std.testing.expectEqual(@as(f64, 0), (try rows.next()).?.value.x);
    try std.testing.expectEqual(null, try rows.next());
}

test "a reader's diagnostics are of the row it refused, or of the header" {
    const Pair = struct { name: []const u8, count: u8 };
    var diagnostics: core.Diagnostics = .{};
    const options: csv.Reader(Pair).Options = .{ .parse = .{ .diagnostics = &diagnostics } };
    var source: std.Io.Reader = .fixed("name,count\na,x\nb,2\nc,300\n");
    var rows: csv.Reader(Pair) = .init(gpa, &source, options);
    defer rows.deinit();
    for ([_]bool{ false, true, false }) |good| {
        if (good) {
            _ = try rows.next();
            try std.testing.expectEqual(0, diagnostics.path.len);
        } else {
            try std.testing.expectError(error.MalformedRow, rows.next());
            try std.testing.expectEqual(1, diagnostics.path.len);
            try std.testing.expectEqualStrings("count", diagnostics.path.frames()[0].name.view());
        }
        try std.testing.expectEqualStrings("csv", diagnostics.format);
    }
    // What an earlier use left is not the header's.
    var bad: std.Io.Reader = .fixed("na\"me,count\n");
    var refused: csv.Reader(Pair) = .init(gpa, &bad, options);
    defer refused.deinit();
    diagnostics.format = "json";
    diagnostics.field("other");
    try std.testing.expectError(error.MalformedRow, refused.next());
    try std.testing.expectEqualStrings("csv", diagnostics.format);
    try std.testing.expect(diagnostics.path.len == 0 or !std.mem.eql(u8, "other", diagnostics.path.frames()[0].name.view()));
}

test "a row a codec refuses with an error of its own is malformed, and the reader reads on" {
    const Even = struct {
        value: u8,
        pub fn strandDeserialize(access: anytype) (@TypeOf(access.*).Error || error{Odd})!@This() {
            const value = try access.read(u8);
            return if (value % 2 == 0) .{ .value = value } else error.Odd;
        }
    };
    var source: std.Io.Reader = .fixed("n\n1\n2\n");
    var rows: csv.Reader(struct { n: Even }) = .init(gpa, &source, .{});
    defer rows.deinit();
    try std.testing.expectError(error.MalformedRow, rows.next());
    try std.testing.expectEqual(error.CustomRejected, rows.fault.err.?);
    try std.testing.expectEqual(2, rows.fault.line);
    try std.testing.expectEqual(2, (try rows.next()).?.value.n.value);
}

test "a line of tabs or spaces is a row, whole and streamed" {
    const Three = struct { a: ?u8, b: ?u8, c: ?u8 };
    const One = struct { note: []const u8 };
    const tabs = "a\tb\tc\n1\t2\t3\n\t\t\n\n4\t5\t6\n";
    const options: csv.ParseOptions = .{ .dialect = .{ .delimiter = '\t' } };
    var parsed = try csv.parse([]const Three, gpa, tabs, options);
    defer parsed.deinit();
    const want = [_]Three{ .{ .a = 1, .b = 2, .c = 3 }, .{ .a = null, .b = null, .c = null }, .{ .a = 4, .b = 5, .c = 6 } };
    try std.testing.expectEqualSlices(Three, &want, parsed.value);
    var source: std.Io.Reader = .fixed(tabs);
    var rows: csv.Reader(Three) = .init(gpa, &source, .{ .parse = options });
    defer rows.deinit();
    for (want) |row| try std.testing.expectEqual(row, (try rows.next()).?.value);
    try std.testing.expectEqual(null, try rows.next());

    var blank: std.Io.Reader = .fixed("note\n  \n\r\nx\n");
    var notes: csv.Reader(One) = .init(gpa, &blank, .{});
    defer notes.deinit();
    try std.testing.expectEqualStrings("  ", (try notes.next()).?.value.note);
    try std.testing.expectEqualStrings("x", (try notes.next()).?.value.note);
    try std.testing.expectEqual(null, try notes.next());
}

test "a quoted field of many lines is one row" {
    const One = struct { note: []const u8 };
    const breaks: [1 << 16]u8 = @splat('\n');
    var source: std.Io.Reader = .fixed("note\n\"" ++ breaks ++ "\"\nx\n");
    var rows: csv.Reader(One) = .init(gpa, &source, .{});
    defer rows.deinit();
    try std.testing.expectEqualStrings(&breaks, (try rows.next()).?.value.note);
    const last = (try rows.next()).?;
    try std.testing.expectEqualStrings("x", last.value.note);
    try std.testing.expectEqual(breaks.len + 3, last.line);
}

test "a row past the bound is refused whole, the rest of its quoted field with it" {
    const Small = struct { name: []const u8, count: u8 };
    const inputs = [_][]const u8{
        // Too long on its first line, and once joined; a line of the rest too long as well.
        "name,count\n\"aaaaaaaaaaaaaaaaaaaaaaaa\nadmin,1\nmore\",2\nbob,3\n",
        "name,count\n\"aaaaaaaaaa\nbbbbbbbbbb\nadmin,1\n\"\"\nmore\",2\nbob,3\n",
        "name,count\n\"aaaaaaaaaa\nbbbbbbbbbb\nadmin,1\n\"\"cccccccccccccccccccc\nmore\",2\nbob,3\n",
        "name,count\n\"aaaaaaaaaa\nbbbbbbbbbb\nadmin,1\ncccccccccccccccccccc\",2\nbob,3\n",
        // Its field ended on the line refused: the next line is the next row.
        "name,count\n\"aaaaaaaaaaaaaaaaaaaaaaaa\",1\nbob,3\n",
    };
    for (inputs) |input| for ([_]bool{ false, true }) |streamed| {
        var buffer: [7]u8 = undefined;
        var chunked: fixtures.Chunked = .init(input, &buffer, 3);
        var fixed: std.Io.Reader = .fixed(input);
        var rows: csv.Reader(Small) = .init(gpa, if (streamed) &chunked.interface else &fixed, .{ .max_row_bytes = .fromRaw(16) });
        defer rows.deinit();
        try std.testing.expectError(error.LineTooLong, rows.next());
        const bob = (try rows.next()).?;
        try std.testing.expectEqualStrings("bob", bob.value.name);
        try std.testing.expectEqual(3, bob.value.count);
        try std.testing.expectEqual(null, try rows.next());
    };
    // A field the stream ends in is refused once, and is the end.
    var open: std.Io.Reader = .fixed("name,count\n\"aaaaaaaaaaaaaaaaaaaaaaaa\nadmin,1\nmore,2\n");
    var rows: csv.Reader(Small) = .init(gpa, &open, .{ .max_row_bytes = .fromRaw(16) });
    defer rows.deinit();
    try std.testing.expectError(error.LineTooLong, rows.next());
    try std.testing.expectEqual(null, try rows.next());
    // The row after a header refused is a row still.
    const Pair = struct { []const u8, u8 };
    var headed: std.Io.Reader = .fixed("a_long_name,a_long_count\namy,1\nbob,3\n");
    var pairs: csv.Reader(Pair) = .init(gpa, &headed, .{ .max_row_bytes = .fromRaw(16) });
    defer pairs.deinit();
    try std.testing.expectError(error.LineTooLong, pairs.next());
    try std.testing.expectEqualStrings("amy", (try pairs.next()).?.value[0]);
    try std.testing.expectEqualStrings("bob", (try pairs.next()).?.value[0]);
    try std.testing.expectEqual(null, try pairs.next());
}

/// `input` read whole and streamed off a reader, some bytes at a time: the same rows.
fn expectRows(comptime T: type, input: []const u8, options: csv.ParseOptions, expected: []const T) !void {
    var parsed = try csv.parse([]const T, gpa, input, options);
    defer parsed.deinit();
    try std.testing.expectEqualDeep(expected, parsed.value);
    for ([_]bool{ false, true }) |streamed| {
        var buffer: [7]u8 = undefined;
        var chunked: fixtures.Chunked = .init(input, &buffer, 3);
        var fixed: std.Io.Reader = .fixed(input);
        var rows: csv.Reader(T) = .init(gpa, if (streamed) &chunked.interface else &fixed, .{ .parse = options });
        defer rows.deinit();
        for (expected) |want| try std.testing.expectEqualDeep(want, (try rows.next()).?.value);
        try std.testing.expectEqual(null, try rows.next());
    }
}

const Entry = struct { name: []const u8, count: u8 = 9, note: ?[]const u8 = null };

test "uneven rows: a field not given is its default, one with no name is unknown" {
    const input = "name,count,note\na\nb,2\nc,3,x\nd,,\n";
    // The last row gives its count, and an empty one is no number.
    try std.testing.expectError(error.UnexpectedType, csv.parse([]const Entry, gpa, input, .{ .dialect = .{ .uneven = true } }));
    const short = "name,count,note\na\nb,2\nc,3,x\n";
    try expectRows(Entry, short, .{ .dialect = .{ .uneven = true } }, &.{ .{ .name = "a" }, .{ .name = "b", .count = 2 }, .{ .name = "c", .count = 3, .note = "x" } });
    try std.testing.expectError(error.SyntaxError, csv.parse([]const Entry, gpa, short, .{}));
    // A field with no default is missing.
    try std.testing.expectError(error.MissingField, csv.parse([]const Entry, gpa, "count,name\n1\n", .{ .dialect = .{ .uneven = true } }));

    const long = "name,count\na,1,\"x,\ny\",z\nb,2\n";
    try std.testing.expectError(error.UnknownField, csv.parse([]const Entry, gpa, long, .{ .dialect = .{ .uneven = true } }));
    try expectRows(Entry, long, .{ .dialect = .{ .uneven = true }, .ignore_unknown_fields = true }, &.{ .{ .name = "a", .count = 1 }, .{ .name = "b", .count = 2 } });
    // What is passed over is read all the same, and counted.
    try std.testing.expectError(error.SyntaxError, csv.parse([]const Entry, gpa, "name\na,b\"\n", .{ .dialect = .{ .uneven = true }, .ignore_unknown_fields = true }));
    try std.testing.expectError(error.ItemLimit, csv.parse([]const Entry, gpa, "name\na,,,,,,,,,,\n", .{ .dialect = .{ .uneven = true }, .ignore_unknown_fields = true, .limits = .{ .items = 8 } }));
    // A map holds the columns its row has.
    const Map = core.Pairs([]const u8, []const u8);
    var maps = try csv.parse([]const Map, gpa, "a,b\n1\n1,2\n", .{ .dialect = .{ .uneven = true } });
    defer maps.deinit();
    try std.testing.expectEqual(1, maps.value[0].items.len);
    try std.testing.expectEqual(2, maps.value[1].items.len);
}

test "comments: before the header, between rows and at the end, whatever is in them" {
    const d: csv.Dialect = .{ .comment = '#' };
    const input = "\u{feff}# it's \"half\nname,count\r\n#\r\na,1\n# \"\n\n\"#b\n#c\",2\nd #e,3\n#";
    try expectRows(Entry, input, .{ .dialect = d }, &.{ .{ .name = "a", .count = 1 }, .{ .name = "#b\n#c", .count = 2 }, .{ .name = "d #e", .count = 3 } });
    // One is no comment where the dialect has none.
    try std.testing.expectError(error.SyntaxError, csv.parse([]const Entry, gpa, "name,count\n# note\n", .{}));
    // A comment is passed over however long it is, before the header too.
    const long: [40]u8 = @splat('"');
    var source: std.Io.Reader = .fixed("#" ++ long ++ "\"\nname,count\n#" ++ long ++ "\"\na,1\n");
    var rows: csv.Reader(Entry) = .init(gpa, &source, .{ .parse = .{ .dialect = d }, .max_row_bytes = .fromRaw(16) });
    defer rows.deinit();
    const a = (try rows.next()).?;
    try std.testing.expectEqualStrings("a", a.value.name);
    try std.testing.expectEqual(4, a.line);
    try std.testing.expectEqual(null, try rows.next());

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try csv.write(&out.writer, &[_]struct { []const u8, []const u8 }{.{ "#a", "#b" }}, .{ .dialect = .{ .comment = '#', .header = false } });
    try std.testing.expectEqualStrings("\"#a\",#b\r\n", out.written());
}

test "white space around fields taken off, and kept inside their quotes" {
    const d: csv.Dialect = .{ .trim = true };
    const input = " name , count,\tnote\n a b , 1 , \" x \" \r\n  \nc,\t2,  \n";
    try expectRows(Entry, input, .{ .dialect = d }, &.{ .{ .name = "a b", .count = 1, .note = " x " }, .{ .name = "c", .count = 2 } });
    try std.testing.expectError(error.SyntaxError, csv.parse([]const Entry, gpa, "name\n \"a\" b\n", .{ .dialect = d }));

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const rows = [_]Entry{ .{ .name = " a", .count = 1, .note = "b\t" }, .{ .name = "c d", .count = 2, .note = " " } };
    try csv.write(&out.writer, &rows, .{ .dialect = .{ .trim = true, .line_ending = .lf } });
    try std.testing.expectEqualStrings("name,count,note\n\" a\",1,\"b\t\"\nc d,2,\" \"\n", out.written());
    try expectRows(Entry, out.written(), .{ .dialect = d }, &rows);
}

test "escapes: a byte taken as itself, in quotes and out of them" {
    const d: csv.Dialect = .{ .escape = '\\', .line_ending = .lf };
    const input = "name,count,note\na\\,b,1,\\\"\n\"say \\\"hi\\\"\",2,\"\\\\\"\none\\\ntwo,3,\"\"\"\\n\"\n";
    const rows = [_]Entry{
        .{ .name = "a,b", .count = 1, .note = "\"" },
        .{ .name = "say \"hi\"", .count = 2, .note = "\\" },
        .{ .name = "one\ntwo", .count = 3, .note = "\"n" },
    };
    try expectRows(Entry, input, .{ .dialect = d }, &rows);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try csv.write(&out.writer, &rows, .{ .dialect = d });
    try std.testing.expectEqualStrings("name,count,note\n\"a,b\",1,\"\\\"\"\n\"say \\\"hi\\\"\",2,\"\\\\\"\n\"one\ntwo\",3,\"\\\"n\"\n", out.written());
    try expectRows(Entry, out.written(), .{ .dialect = d }, &rows);

    // Nothing after it: the document ends, or the stream does.
    try std.testing.expectError(error.SyntaxError, csv.parse([]const Entry, gpa, "name\na\\", .{ .dialect = d }));
    var source: std.Io.Reader = .fixed("name\na\\");
    var ended: csv.Reader(Entry) = .init(gpa, &source, .{ .parse = .{ .dialect = d } });
    defer ended.deinit();
    try std.testing.expectError(error.MalformedRow, ended.next());

    // Nor is a record over whose last line break is escaped, in a row or the header.
    inline for (.{ "name\na\\\n", "name\\\n" }) |cut| {
        try std.testing.expectError(error.SyntaxError, csv.parse([]const Entry, gpa, cut, .{ .dialect = d }));
        var stream: std.Io.Reader = .fixed(cut);
        var reader: csv.Reader(Entry) = .init(gpa, &stream, .{ .parse = .{ .dialect = d } });
        defer reader.deinit();
        try std.testing.expectError(error.MalformedRow, reader.next());
    }
    // With an empty line behind it, it is.
    try expectRows(Entry, "name\na\\\n\n", .{ .dialect = d }, &.{.{ .name = "a\n" }});
    try expectRows(Entry, "name\na\\\n ", .{ .dialect = .{ .escape = '\\', .trim = true } }, &.{.{ .name = "a\n" }});
}

test "a row past the bound is refused whole where quotes are escaped" {
    const d: csv.Dialect = .{ .escape = '\\' };
    const inputs = [_][]const u8{
        // An escaped quote on the line refused leaves the field open, and one on the next.
        "name,count\n\"aaaaaaaaaaaaaaaaaaaaa\\\"\nadmin,1\n\\\"\nmore\",2\nbob,3\n",
        // Its field ends on it, an escaped quote and all.
        "name,count\n\"aaaaaaaaaaaaaaaaaaaaa\\\"\",1\nbob,3\n",
        // With no quotes, an escape at the end takes the break, twice.
        "name,count\naaaaaaaaaaaaaaaaaaaaaaaa\\\nadmin,1\\\nmore,2\nbob,3\n",
    };
    for (inputs) |input| for ([_]bool{ false, true }) |streamed| {
        var buffer: [7]u8 = undefined;
        var chunked: fixtures.Chunked = .init(input, &buffer, 3);
        var fixed: std.Io.Reader = .fixed(input);
        var rows: csv.Reader(Entry) = .init(gpa, if (streamed) &chunked.interface else &fixed, .{ .parse = .{ .dialect = d }, .max_row_bytes = .fromRaw(16) });
        defer rows.deinit();
        try std.testing.expectError(error.LineTooLong, rows.next());
        const bob = (try rows.next()).?;
        try std.testing.expectEqualStrings("bob", bob.value.name);
        try std.testing.expectEqual(3, bob.value.count);
        try std.testing.expectEqual(null, try rows.next());
    };
}

test "every field quoted but a null" {
    const d: csv.Dialect = .{ .quote_all = true, .line_ending = .lf };
    const rows = [_]Entry{ .{ .name = "a\"b", .count = 1 }, .{ .name = "", .count = 2, .note = "" } };
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try csv.write(&out.writer, &rows, .{ .dialect = d });
    try std.testing.expectEqualStrings("\"name\",\"count\",\"note\"\n\"a\"\"b\",\"1\",\n\"\",\"2\",\"\"\n", out.written());
    try expectRows(Entry, out.written(), .{ .dialect = d }, &rows);
}

fn dialectSweep(allocator: std.mem.Allocator) !void {
    const d: csv.Dialect = .{ .escape = '\\', .comment = '#', .trim = true, .uneven = true };
    const input = "# c\nna\\me, note\na\\,b\n\"c\\\"\", d\\ \n";
    var parsed = try csv.parse([]const Entry, allocator, input, .{ .dialect = d });
    defer parsed.deinit();
    try std.testing.expectEqualStrings("d ", parsed.value[1].note.?);
    var source: std.Io.Reader = .fixed(input);
    var rows: csv.Reader(Entry) = .init(allocator, &source, .{ .parse = .{ .dialect = d } });
    defer rows.deinit();
    try std.testing.expectEqualStrings("a,b", (try rows.next()).?.value.name);
    try std.testing.expectEqualStrings("c\"", (try rows.next()).?.value.name);
}

test "a dialect of everything when memory runs out leaks nothing" {
    var no_resize: shakedown.alloc.NoResize = .init(gpa);
    try std.testing.checkAllAllocationFailures(no_resize.allocator(), dialectSweep, .{});
}

test "rows written one at a time, the header first" {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var rows: csv.Writer(Row) = .init(&out.writer, .{});
    try rows.write(.{ .name = "a", .count = 1 });
    try rows.write(.{ .name = "b,c", .count = 2, .note = "n" });
    try std.testing.expectEqualStrings("name,count,ratio,mode,note,limit\r\na,1,0,fast,,\r\n\"b,c\",2,0,fast,n,\r\n", out.written());
    // A field holds a value alone.
    const Nested = struct { inner: struct { a: u8 } };
    var nested: csv.Writer(Nested) = .init(&out.writer, .{});
    try std.testing.expectError(error.UnsupportedValue, nested.write(.{ .inner = .{ .a = 1 } }));
}

test "a row refused partway leaves nothing, whatever the destination holds back" {
    const Pair = struct { a: u8, b: f64 };
    const Text = struct { a: []const u8, b: []const u8 };
    const nan = std.math.nan(f64);
    const long: [300]u8 = @splat('x');
    // Room for every row, for some, and for none.
    inline for (.{ 1024, 9, 0 }) |size| {
        var out = try std.Io.Writer.Allocating.initCapacity(gpa, size);
        defer out.deinit();
        var rows: csv.Writer(Pair) = .init(&out.writer, .{});
        try std.testing.expectError(error.UnsupportedValue, rows.write(.{ .a = 1, .b = nan }));
        try std.testing.expectEqualStrings("", out.written());
        try rows.write(.{ .a = 2, .b = 3 });
        try std.testing.expectError(error.UnsupportedValue, rows.write(.{ .a = 4, .b = nan }));
        try rows.write(.{ .a = 5, .b = 6 });
        try std.testing.expectEqualStrings("a,b\r\n2,3\r\n5,6\r\n", out.written());

        // Refused after a field longer than the room there is.
        var texts: csv.Writer(Text) = .init(&out.writer, .{ .dialect = .{ .header = false } });
        out.clearRetainingCapacity();
        try std.testing.expectError(error.InvalidUtf8, texts.write(.{ .a = &long, .b = "\xff" }));
        try texts.write(.{ .a = "a,", .b = &long });
        try std.testing.expectEqualStrings("\"a,\"," ++ long ++ "\r\n", out.written());
    }
    // A destination that failed within a row takes no other: there is no
    // saying where on a line it is.
    var small: [8]u8 = undefined;
    var sink: std.Io.Writer = .fixed(&small);
    var short: csv.Writer(Pair) = .init(&sink, .{});
    try std.testing.expectError(error.WriteFailed, short.write(.{ .a = 200, .b = 0.125 }));
    _ = sink.consumeAll();
    try std.testing.expectError(error.WriteFailed, short.write(.{ .a = 2, .b = 3 }));
    try std.testing.expectEqualStrings("", sink.buffered());
}

test "a row whose line would be empty is refused" {
    const Note = struct { note: ?[]const u8 };
    const Count = struct { count: ?u8 = null };
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try std.testing.expectError(error.UnsupportedValue, csv.write(&out.writer, &[_]Note{ .{ .note = "a" }, .{ .note = null }, .{ .note = "b" } }, .{}));
    try std.testing.expectError(error.UnsupportedValue, csv.write(&out.writer, &[_]Count{.{}}, .{}));
    try std.testing.expectError(error.UnsupportedValue, csv.write(&out.writer, &[_]struct { ?u8 }{.{null}}, .{}));
    try std.testing.expectError(error.UnsupportedValue, csv.write(&out.writer, &[_][]const []const u8{&.{}}, .{}));
    // Rows written one at a time go on past it, and the header is written once.
    out.clearRetainingCapacity();
    var rows: csv.Writer(Note) = .init(&out.writer, .{});
    try std.testing.expectError(error.UnsupportedValue, rows.write(.{ .note = null }));
    try rows.write(.{ .note = "" });
    try rows.write(.{ .note = "b" });
    try std.testing.expectEqualStrings("note\r\n\"\"\r\nb\r\n", out.written());
    // A header the sink had no room for is not one written.
    var small: [4]u8 = undefined;
    var sink: std.Io.Writer = .fixed(&small);
    var short: csv.Writer(Note) = .init(&sink, .{});
    try std.testing.expectError(error.WriteFailed, short.write(.{ .note = "a" }));
    try std.testing.expect(short.header_pending);
    // Two nulls are a delimiter between them.
    out.clearRetainingCapacity();
    try csv.write(&out.writer, &[_]struct { a: ?u8, b: ?u8 }{.{ .a = null, .b = null }}, .{});
    try std.testing.expectEqualStrings("a,b\r\n,\r\n", out.written());
}

test "a field its type leaves out elsewhere is in its column" {
    const Setting = struct {
        mode: Mode = .fast,
        level: u8 = 3,
        name: []const u8 = "main",
        cap: ?u8 = 7,
        port: u16 = 0,
        pub const strand = .{ .fields = .{
            .mode = .{ .omit = .default_value },
            .level = .{ .omit = .default_value },
            .name = .{ .omit = .default_value },
            .cap = .{ .omit = .null_value },
            .port = .{ .omit_if = isZero },
        } };
        fn isZero(port: u16) bool {
            return port == 0;
        }
    };
    const settings = [_]Setting{ .{}, .{ .mode = .careful, .cap = null, .port = 80 }, .{ .name = "" } };
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try csv.write(&out.writer, &settings, .{});
    try std.testing.expectEqualStrings("mode,level,name,cap,port\r\nfast,3,main,7,0\r\ncareful,3,main,,80\r\nfast,3,\"\",7,0\r\n", out.written());
    var parsed = try csv.parse([]const Setting, gpa, out.written(), .{});
    defer parsed.deinit();
    for (settings, parsed.value) |want, got| {
        try std.testing.expectEqual(want.mode, got.mode);
        try std.testing.expectEqual(want.level, got.level);
        try std.testing.expectEqualStrings(want.name, got.name);
        try std.testing.expectEqual(want.cap, got.cap);
        try std.testing.expectEqual(want.port, got.port);
    }
    // A row of one default is a row, not an empty line.
    const Alone = struct {
        level: u8 = 3,
        pub const strand = .{ .fields = .{ .level = .{ .omit = .default_value } } };
    };
    out.clearRetainingCapacity();
    try csv.write(&out.writer, &[_]Alone{.{}}, .{});
    try std.testing.expectEqualStrings("level\r\n3\r\n", out.written());
}

const Generated = struct {
    text: []const u8,
    raw: []const u8,
    number: i64,
    real: f64,
    flag: bool,
    mode: Mode,
    maybe: ?u32 = null,
    maybe_text: ?[]const u8 = null,
    pub const strand = .{ .fields = .{ .raw = .{ .as = .bytes } } };
};

fn generated(case: *shakedown.Case) !Generated {
    const s = case.source;
    const real = gen.float(s, f64);
    return .{
        .text = try gen.string(s, case.gpa, .{ .max_len = 16 }),
        .raw = try gen.string(s, case.gpa, .{ .kind = .bytes, .max_len = 16 }),
        .number = gen.int(s, i64),
        .real = if (std.math.isFinite(real)) real else 1,
        .flag = gen.boolean(s),
        .mode = gen.enumValue(s, Mode),
        .maybe = if (gen.boolean(s)) gen.int(s, u32) else null,
        .maybe_text = if (gen.boolean(s)) try gen.string(s, case.gpa, .{ .max_len = 6 }) else null,
    };
}

fn expectSame(want: Generated, got: Generated) !void {
    try std.testing.expectEqualStrings(want.text, got.text);
    try std.testing.expectEqualStrings(want.raw, got.raw);
    try std.testing.expectEqual(want.number, got.number);
    try std.testing.expectEqual(want.real, got.real);
    try std.testing.expectEqual(want.flag, got.flag);
    try std.testing.expectEqual(want.mode, got.mode);
    try std.testing.expectEqual(want.maybe, got.maybe);
    if (want.maybe_text) |t| try std.testing.expectEqualStrings(t, got.maybe_text.?) else try std.testing.expectEqual(null, got.maybe_text);
}

fn roundTrip(_: void, case: *shakedown.Case) anyerror!void {
    const rows = try case.gpa.alloc(Generated, gen.intRange(case.source, usize, 0, 4));
    for (rows) |*r| r.* = try generated(case);
    const dialect: csv.Dialect = .{
        .delimiter = gen.oneOf(case.source, u8, &.{ ',', ';', '\t', '|' }),
        .quote = gen.oneOf(case.source, u8, &.{ '"', '\'' }),
        .line_ending = if (gen.boolean(case.source)) .crlf else .lf,
        .uneven = gen.boolean(case.source),
        .comment = gen.oneOf(case.source, ?u8, &.{ null, '#', 't' }),
        .trim = gen.boolean(case.source),
        .escape = gen.oneOf(case.source, ?u8, &.{ null, '\\', 'e' }),
        .quote_all = gen.boolean(case.source),
    };
    var out: std.Io.Writer.Allocating = .init(case.gpa);
    try csv.write(&out.writer, rows, .{ .dialect = dialect });
    case.note("csv: {any}", .{out.written()});
    var parsed = try csv.parse([]const Generated, case.gpa, out.written(), .{ .dialect = dialect });
    defer parsed.deinit();
    try std.testing.expectEqual(rows.len, parsed.value.len);
    for (rows, parsed.value) |want, got| try expectSame(want, got);
    // The same rows streamed off a reader.
    var source: std.Io.Reader = .fixed(out.written());
    var reader: csv.Reader(Generated) = .init(case.gpa, &source, .{ .parse = .{ .dialect = dialect } });
    defer reader.deinit();
    for (rows) |want| try expectSame(want, (try reader.next()).?.value);
    try std.testing.expectEqual(null, try reader.next());
    // Held to a bound the header fits: each row read as it was or refused, none in its place.
    var short: std.Io.Reader = .fixed(out.written());
    var bounded: csv.Reader(Generated) = .init(case.gpa, &short, .{
        .parse = .{ .dialect = dialect },
        .max_row_bytes = .fromRaw(gen.intRange(case.source, usize, 96, 224)),
    });
    defer bounded.deinit();
    for (rows) |want| {
        const row = bounded.next() catch |err| switch (err) {
            error.LineTooLong => continue,
            else => return err,
        };
        try expectSame(want, row.?.value);
    }
    try std.testing.expectEqual(null, try bounded.next());
}

test "fuzz: what the writer writes of generated rows reads back as it was, whole and streamed" {
    try shakedown.check(gpa, {}, roundTrip, .{ .cases = 400 });
}

/// What a document in the widest dialect holds, a reader gives row by row.
fn sameRows(case: *shakedown.Case, input: []const u8) !void {
    const Cells = []const []const u8;
    const options: csv.ParseOptions = .{ .dialect = .{ .header = false, .comment = '#', .trim = true, .escape = '\\' } };
    // A carriage return the stream ends in is a line's end to a reader.
    if (std.mem.endsWith(u8, input, "\r")) return;
    var parsed = csv.parse([]const Cells, case.gpa, input, options) catch return;
    defer parsed.deinit();
    var source: std.Io.Reader = .fixed(input);
    var reader: csv.Reader(Cells) = .init(case.gpa, &source, .{ .parse = options });
    defer reader.deinit();
    for (parsed.value) |want| try std.testing.expectEqualDeep(want, (try reader.next()).?.value);
    try std.testing.expectEqual(null, try reader.next());
}

fn anyDialect(_: void, case: *shakedown.Case) anyerror!void {
    const alphabet = "ab,\"\\# \t\r\n";
    const input = try case.gpa.alloc(u8, gen.intRange(case.source, usize, 0, 48));
    for (input) |*b| b.* = alphabet[gen.intRange(case.source, usize, 0, alphabet.len - 1)];
    case.note("input: {f}", .{std.zig.fmtString(input)});
    try sameRows(case, input);
}

test "fuzz: a document of comments, escapes and white space reads the same whole and streamed" {
    try shakedown.check(gpa, {}, anyDialect, .{ .cases = 4000 });
}

fn anyBytes(_: void, case: *shakedown.Case) anyerror!void {
    const input = try gen.string(case.source, case.gpa, .{ .kind = .bytes, .max_len = 96 });
    case.note("input: {any}", .{input});
    const options: csv.ParseOptions = .{ .ignore_unknown_fields = true, .limits = .{ .work = 1 << 16 } };
    if (csv.parse([]const Generated, case.gpa, input, options)) |p| {
        var parsed = p;
        parsed.deinit();
    } else |_| {}
    if (csv.parse([]const []const []const u8, case.gpa, input, .{ .dialect = .{ .header = false } })) |p| {
        var parsed = p;
        // A table of text, written again, reads back as the same table.
        var out: std.Io.Writer.Allocating = .init(case.gpa);
        try csv.write(&out.writer, parsed.value, .{ .dialect = .{ .header = false } });
        var again = try csv.parse([]const []const []const u8, case.gpa, out.written(), .{ .dialect = .{ .header = false } });
        defer again.deinit();
        try std.testing.expectEqual(parsed.value.len, again.value.len);
        for (parsed.value, again.value) |a, b| {
            try std.testing.expectEqual(a.len, b.len);
            for (a, b) |x, y| try std.testing.expectEqualStrings(x, y);
        }
        parsed.deinit();
    } else |_| {}
    try sameRows(case, input);
    var source: std.Io.Reader = .fixed(input);
    var reader: csv.Reader(Generated) = .init(case.gpa, &source, .{ .max_row_bytes = .fromRaw(64) });
    defer reader.deinit();
    var budget: usize = 64;
    while (budget > 0) : (budget -= 1) {
        const row = reader.next() catch |err| switch (err) {
            error.MalformedRow, error.LineTooLong => continue,
            else => return err,
        };
        if (row == null) break;
    }
}

test "fuzz: any bytes are rows or refused, within the limits, whole and streamed" {
    try shakedown.check(gpa, {}, anyBytes, .{ .cases = 2000 });
}

test "fuzz: a number in a CSV field or a form value reads as its JSON spelling says" {
    const examples = [_][]const u8{ "0", "-12", "9223372036854775807", "-9223372036854775808", "1.5e1", "2e3", "1.0", "01", "+1", "1e400", "-0" };
    const property = struct {
        fn holds(input: []const u8) !void {
            try agrees(@import("csv/Decoder.zig"), input);
            try agrees(@import("urlencoded/Decoder.zig"), input);
        }
        fn agrees(comptime Decoder: type, input: []const u8) !void {
            var c: @import("core.zig").Context = .init(gpa, .{}, .borrowed);
            const value = Decoder.parseInteger(i64, input, &c) catch {
                // Refused: a plain decimal in range, spelled as JSON spells it, never is.
                const digits = if (input.len > 0 and input[0] == '-') input[1..] else input;
                const plain = digits.len > 0 and (digits[0] != '0' or digits.len == 1) and for (digits) |byte| {
                    if (!std.ascii.isDigit(byte)) break false;
                } else true;
                if (plain) if (std.fmt.parseInt(i64, input, 10)) |_| return error.TestUnexpectedResult else |_| {};
                return;
            };
            // Read: the spelling is a JSON number, and it is this integer exactly.
            try std.testing.expectEqual(@as(f128, @floatFromInt(value)), try std.fmt.parseFloat(f128, input));
            if (std.fmt.parseInt(i64, input, 10)) |plain| try std.testing.expectEqual(plain, value) else |_| {}
        }
        fn body(_: void, case: *shakedown.Case) !void {
            var buffer: [48]u8 = undefined;
            try holds(gen.mutated(case.source, &buffer, &examples));
        }
    };
    for (examples) |example| try property.holds(example);
    try shakedown.check(gpa, {}, property.body, .{});
}
