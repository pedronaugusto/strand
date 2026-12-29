//! tail scenarios through the public API.
const builtin = @import("builtin");
const std = @import("std");
const strand = @import("strand.zig");
const json = strand.json;
const jsonl = strand.jsonl;
const Tail = jsonl.Tail;
const line_mod = @import("jsonl/line.zig");
const work = @import("core/work.zig");
const Line = line_mod.Line;
const testing = std.testing;
const shakedown = @import("shakedown");

const fixtures = @import("testing/fixtures.zig");
const Fixture = fixtures.Fixture;
const Event = fixtures.Event;

/// Every line of `bytes` read backwards, as one string per line.
fn backwards(bytes: []const u8, options: Tail(Event).Options) ![][]const u8 {
    var fixture = try Fixture.init(bytes, 64);
    defer fixture.deinit();

    var tail: Tail(Event) = try .init(testing.allocator, &fixture.reader, options);
    defer tail.deinit();

    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |item| testing.allocator.free(item);
        out.deinit(testing.allocator);
    }
    while (try tail.prev()) |line| {
        try out.append(testing.allocator, try testing.allocator.dupe(u8, line.line));
    }
    return out.toOwnedSlice(testing.allocator);
}

fn freeAll(items: [][]const u8) void {
    for (items) |item| testing.allocator.free(item);
    testing.allocator.free(items);
}

test "a file read backwards is the same lines in the other order" {
    const cases: []const struct { bytes: []const u8, want: []const []const u8 } = &.{
        // A final newline is a terminator, not an empty last line.
        .{ .bytes = "{\"kind\":\"a\"}\n{\"kind\":\"b\"}\n", .want = &.{ "{\"kind\":\"b\"}", "{\"kind\":\"a\"}" } },
        // A file with no final newline still ends with a line.
        .{ .bytes = "{\"kind\":\"a\"}\n{\"kind\":\"b\"}", .want = &.{ "{\"kind\":\"b\"}", "{\"kind\":\"a\"}" } },
        // CRLF, both ways.
        .{ .bytes = "{\"kind\":\"a\"}\r\n{\"kind\":\"b\"}\r\n", .want = &.{ "{\"kind\":\"b\"}", "{\"kind\":\"a\"}" } },
        .{ .bytes = "{\"kind\":\"a\"}\r\n{\"kind\":\"b\"}", .want = &.{ "{\"kind\":\"b\"}", "{\"kind\":\"a\"}" } },
        // One line, no terminator.
        .{ .bytes = "{\"kind\":\"only\"}", .want = &.{"{\"kind\":\"only\"}"} },
        // A byte-order mark belongs to the file, not to its first line.
        .{ .bytes = "\xEF\xBB\xBF{\"kind\":\"a\"}\n", .want = &.{"{\"kind\":\"a\"}"} },
    };

    for (cases) |case| {
        const got = try backwards(case.bytes, .{});
        defer freeAll(got);
        try testing.expectEqual(case.want.len, got.len);
        for (case.want, got) |want, have| try testing.expectEqualStrings(want, have);
    }
}

test "an empty file has no last line" {
    const got = try backwards("", .{});
    defer freeAll(got);
    try testing.expectEqual(@as(usize, 0), got.len);
}

test "tail snapshots the current file length rather than a reader's cached size" {
    const first = "{\"kind\":\"first\"}\n";
    const second = "{\"kind\":\"second\"}\n";
    var fixture = try Fixture.init(first, 64);
    defer fixture.deinit();

    try testing.expectEqual(@as(u64, first.len), try fixture.reader.getSize());
    try fixture.write_file.writePositionalAll(testing.io, second, first.len);

    var tail: Tail(Event) = try .init(testing.allocator, &fixture.reader, .{});
    defer tail.deinit();
    try testing.expectEqualStrings("second", (try tail.prev()).?.value.kind);
}

test "the block size does not change what is read" {
    var input: std.Io.Writer.Allocating = .init(testing.allocator);
    defer input.deinit();
    var writer: jsonl.Writer(Event) = .init(&input.writer, .{});
    for (0..500) |i| try writer.write(.{ .kind = "tick", .at = i });

    for ([_]usize{ 1, 2, 7, 64, 4096, 1 << 20 }) |block| {
        var fixture = try Fixture.init(input.written(), 64);
        defer fixture.deinit();

        var tail: Tail(Event) = try .init(testing.allocator, &fixture.reader, .{ .block_bytes = .fromRaw(block) });
        defer tail.deinit();

        var expected: u64 = 500;
        while (try tail.prev()) |line| {
            expected -= 1;
            try testing.expectEqual(expected, line.value.at);
            try testing.expectEqual(500 - expected, line.number);
        }
        try testing.expectEqual(@as(u64, 0), expected);
    }
}

test "a zero block size uses the smallest supported block" {
    var fixture = try Fixture.init("{\"kind\":\"only\"}\n", 64);
    defer fixture.deinit();

    var tail: Tail(Event) = try .init(testing.allocator, &fixture.reader, .{ .block_bytes = .fromRaw(0) });
    defer tail.deinit();
    try testing.expectEqualStrings("only", (try tail.prev()).?.value.kind);
}

test "the tail bound excludes CRLF and a leading byte-order mark" {
    var fixture = try Fixture.init("\xEF\xBB\xBF{}\r\n", 64);
    defer fixture.deinit();

    var tail: Tail(json.Value) = try .init(testing.allocator, &fixture.reader, .{
        .max_line_bytes = .fromRaw(2),
    });
    defer tail.deinit();
    const line = (try tail.prev()).?;
    try testing.expectEqualStrings("{}", line.line);
    try testing.expectEqual(@as(u64, 3), line.offset);
}

test "last(n) reads the end of the file and nothing else" {
    var input: std.Io.Writer.Allocating = .init(testing.allocator);
    defer input.deinit();
    var writer: jsonl.Writer(Event) = .init(&input.writer, .{});
    for (0..10_000) |i| try writer.write(.{ .kind = "tick", .at = i });

    var fixture = try Fixture.init(input.written(), 64);
    defer fixture.deinit();

    var tail: Tail(Event) = try .init(testing.allocator, &fixture.reader, .{ .block_bytes = .fromRaw(512) });
    defer tail.deinit();

    var got = try tail.last(testing.allocator, 5);
    defer got.deinit();
    try testing.expectEqual(@as(usize, 5), got.value.len);
    // In file order, and the last five of them.
    for (got.value, 9995..) |event, at| {
        try testing.expectEqual(@as(u64, at), event.at);
        try testing.expectEqualStrings("tick", event.kind);
    }
    // Five lines of about thirty bytes: one block, not the whole file.
    try testing.expect(tail.lo > input.written().len - 4096);

    // Asking for more than there is gives what there is.
    var whole: Tail(Event) = try .init(testing.allocator, &fixture.reader, .{});
    defer whole.deinit();
    var all = try whole.last(testing.allocator, 20_000);
    defer all.deinit();
    try testing.expectEqual(@as(usize, 10_000), all.value.len);
}

test "last(n) holds the lines it keeps and nothing of those it passes over" {
    const kept = "{\"kind\":\"kept\\n\",\"at\":7}\n";
    // A line that is not an `Event` only at its end, its text already on the
    // arena by then.
    const passed = "{\"kind\":\"" ++ shakedown.corpus.repeat("\\n", 64) ++ "\",\"at\":\"x\"}\n";
    var held: [2]usize = undefined;
    for (&held, [_]usize{ 0, 1000 }) |*bytes, count| {
        var input: std.Io.Writer.Allocating = .init(testing.allocator);
        defer input.deinit();
        try input.writer.writeAll(kept);
        for (0..count) |_| try input.writer.writeAll(passed);
        var fixture = try Fixture.init(input.written(), 64);
        defer fixture.deinit();

        var tail: Tail(Event) = try .init(testing.allocator, &fixture.reader, .{ .on_malformed = .skip });
        defer tail.deinit();
        var got = try tail.last(testing.allocator, 2);
        defer got.deinit();
        try testing.expectEqual(@as(usize, 1), got.value.len);
        try testing.expectEqualStrings("kept\n", got.value[0].kind);
        try testing.expectEqual(@as(u64, count), tail.skipped);
        bytes.* = got.allocator_resident_bytes;
    }
    try testing.expectEqual(held[0], held[1]);
}

test "a malformed line names itself and does not cost the reader its place" {
    const input =
        \\{"kind":"first"}
        \\not json at all
        \\{"kind":"third"}
        \\
    ;
    var fixture = try Fixture.init(input, 64);
    defer fixture.deinit();

    var tail: Tail(Event) = try .init(testing.allocator, &fixture.reader, .{});
    defer tail.deinit();

    try testing.expectEqualStrings("third", (try tail.prev()).?.value.kind);
    try testing.expectError(error.MalformedLine, tail.prev());
    // Numbered from the end: the bad line is the second from last.
    try testing.expectEqual(@as(u64, 2), tail.fault.line);
    // And placed within itself, the same way a forwards read places it: at
    // the token the parse could not read.
    try testing.expectEqual(@as(?usize, 0), tail.fault.offset);
    try testing.expectEqual(error.SyntaxError, tail.fault.err.?);
    try testing.expectEqualStrings("first", (try tail.prev()).?.value.kind);
    try testing.expectEqual(@as(?Line(Event), null), try tail.prev());
}

test "a control byte is reported with the line and the offset" {
    var fixture = try Fixture.init("{\"kind\":\"a\"}\n{\"kind\":\"b\x00\"}\n", 64);
    defer fixture.deinit();

    var tail: Tail(Event) = try .init(testing.allocator, &fixture.reader, .{});
    defer tail.deinit();

    try testing.expectError(error.ControlByte, tail.prev());
    try testing.expectEqual(@as(u64, 1), tail.fault.line);
    try testing.expectEqual(@as(?usize, 10), tail.fault.offset);
    try testing.expectEqualStrings("a", (try tail.prev()).?.value.kind);
}

test "an over-long line is discarded whole and the one before it is still read" {
    var input: std.Io.Writer.Allocating = .init(testing.allocator);
    defer input.deinit();
    var writer: jsonl.Writer(Event) = .init(&input.writer, .{});
    try writer.write(.{ .kind = "short", .at = 1 });
    try writer.write(.{ .kind = &@as([300]u8, @splat('x')), .at = 2 });
    try writer.write(.{ .kind = "last", .at = 3 });

    for ([_]usize{ 8, 64, 4096 }) |block| {
        var fixture = try Fixture.init(input.written(), 64);
        defer fixture.deinit();

        var tail: Tail(Event) = try .init(testing.allocator, &fixture.reader, .{
            .max_line_bytes = .fromRaw(64),
            .block_bytes = .fromRaw(block),
        });
        defer tail.deinit();

        try testing.expectEqualStrings("last", (try tail.prev()).?.value.kind);
        try testing.expectError(error.LineTooLong, tail.prev());
        try testing.expectEqual(@as(u64, 2), tail.fault.line);
        try testing.expectEqualStrings("short", (try tail.prev()).?.value.kind);
        try testing.expectEqual(@as(?Line(Event), null), try tail.prev());
    }
}

test "blank lines are passed over and still counted" {
    const got = try backwards("{\"kind\":\"a\"}\n\n   \n{\"kind\":\"b\"}\n", .{});
    defer freeAll(got);
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqualStrings("{\"kind\":\"b\"}", got[0]);

    var fixture = try Fixture.init("{\"kind\":\"a\"}\n\n   \n{\"kind\":\"b\"}\n", 64);
    defer fixture.deinit();
    var tail: Tail(Event) = try .init(testing.allocator, &fixture.reader, .{});
    defer tail.deinit();
    try testing.expectEqual(@as(u64, 1), (try tail.prev()).?.number);
    // Two blank lines lie between them, and they are counted.
    try testing.expectEqual(@as(u64, 4), (try tail.prev()).?.number);
}

test "keep is what makes a value outlive its line" {
    var kept: strand.core.Parsed(Event) = undefined;
    {
        var fixture = try Fixture.init("{\"kind\":\"a\"}\n{\"kind\":\"b\\u0063\"}\n", 64);
        defer fixture.deinit();

        var tail: Tail(Event) = try .init(testing.allocator, &fixture.reader, .{ .block_bytes = .fromRaw(4) });
        defer tail.deinit();

        kept = try tail.keep(testing.allocator, (try tail.prev()).?);
        // Read on, so the block buffer is shuffled under it.
        while (try tail.prev()) |_| {}
    }
    defer kept.deinit();
    try testing.expectEqualStrings("bc", kept.value.kind);
}

test "a file with no end cannot be tailed" {
    // `Io.File.Reader` in streaming mode has no size to start from.
    var fixture = try Fixture.init("{\"kind\":\"a\"}\n", 64);
    defer fixture.deinit();

    var streaming = fixture.file.readerStreaming(testing.io, fixture.buffer);
    streaming.size = null;
    streaming.size_err = error.Streaming;
    try testing.expectError(error.Streaming, Tail(Event).init(testing.allocator, &streaming, .{}));
}

test "a line read backwards knows the offset it began at" {
    const input =
        "\xEF\xBB\xBF" ++
        "{\"kind\":\"a\"}\n" ++
        "\n" ++
        "{\"kind\":\"b\"}\r\n" ++
        "{\"kind\":\"c\"}";

    for ([_]usize{ 1, 5, 64, 4096 }) |block| {
        var fixture = try Fixture.init(input, 64);
        defer fixture.deinit();

        var tail: Tail(Event) = try .init(testing.allocator, &fixture.reader, .{ .block_bytes = .fromRaw(block) });
        defer tail.deinit();

        while (try tail.prev()) |line| {
            // The offset a seek needs: the bytes there are the line's bytes.
            // The mark is not one of them, so the last line's offset is 3.
            try testing.expectEqualStrings(
                line.line,
                input[@intCast(line.offset)..][0..line.line.len],
            );
            try testing.expectEqual(tail.offset, line.offset);
        }
    }
}

test "skipped counts what a tolerant backwards read lost" {
    var fixture = try Fixture.init(
        \\{"kind":"a"}
        \\not json
        \\
        \\{"kind":"b"}
        \\
    , 64);
    defer fixture.deinit();

    var tail: Tail(Event) = try .init(testing.allocator, &fixture.reader, .{ .on_malformed = .skip });
    defer tail.deinit();

    var seen: usize = 0;
    while (try tail.prev()) |_| seen += 1;
    try testing.expectEqual(@as(usize, 2), seen);
    try testing.expectEqual(@as(u64, 1), tail.skipped);
}

test "a separated file is read backwards the same way" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var writer: jsonl.Writer(Event) = .init(&out.writer, .{ .record_separator = true });
    try writer.writeAll(&.{
        .{ .kind = "a", .at = 1 },
        .{ .kind = "b", .at = 2 },
        .{ .kind = "c", .at = 3 },
    });

    var fixture = try Fixture.init(out.written(), 64);
    defer fixture.deinit();

    var tail: Tail(Event) = try .init(testing.allocator, &fixture.reader, .{
        .record_separator = true,
        .block_bytes = .fromRaw(8),
    });
    defer tail.deinit();

    for ([_][]const u8{ "c", "b", "a" }) |want| {
        const line = (try tail.prev()).?;
        try testing.expectEqualStrings(want, line.value.kind);
        // The separator is where the record begins, backwards as forwards.
        try testing.expectEqual(
            @as(u8, jsonl.separator),
            out.written()[@intCast(line.offset)],
        );
    }
    try testing.expectEqual(@as(?Line(Event), null), try tail.prev());
}

test "a line with no record on it is not a malformed record" {
    var fixture = try Fixture.init("\x1e{\"kind\":\"a\"}\nnothing\n\x1e{\"kind\":\"c\"}\n", 64);
    defer fixture.deinit();

    var tail: Tail(Event) = try .init(testing.allocator, &fixture.reader, .{
        .record_separator = true,
    });
    defer tail.deinit();

    try testing.expectEqualStrings("c", (try tail.prev()).?.value.kind);
    try testing.expectError(error.MissingSeparator, tail.prev());
    try testing.expectEqual(@as(u64, 2), tail.fault.line);
    try testing.expectEqualStrings("a", (try tail.prev()).?.value.kind);
}

test "a file that shrinks under a tail is reported rather than misread" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "log.jsonl",
        .data = shakedown.corpus.repeat("{\"kind\":\"a\"}\n", 400),
    });

    const file = try tmp.dir.openFile(testing.io, "log.jsonl", .{});
    defer file.close(testing.io);
    var buffer: [64]u8 = undefined;
    var reader = file.reader(testing.io, &buffer);

    // A tail is a view of the file as it was when it opened, so a rotation
    // that empties the file under it is a fact it can state rather than a
    // block of some other file spliced onto the last one read.
    // One line per block, so that every `prev` has to go back to the file.
    var tail: Tail(Event) = try .init(testing.allocator, &reader, .{ .block_bytes = .fromRaw(13) });
    defer tail.deinit();
    try testing.expectEqualStrings("a", (try tail.prev()).?.value.kind);

    const writer = try tmp.dir.openFile(testing.io, "log.jsonl", .{ .mode = .read_write });
    defer writer.close(testing.io);
    try writer.setLength(testing.io, 0);

    try testing.expectError(error.Truncated, tail.prev());
}

test "a line of many blocks is read backwards in work its length asks for" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const block = 4096;
    for ([_]bool{ false, true }) |separated| for ([_]usize{ 16 * block, 64 * block }) |length| {
        const mark = if (separated) "\x1e" else "";
        const long = try testing.allocator.alloc(u8, length);
        defer testing.allocator.free(long);
        // Each byte says where it is, so that one out of its place shows.
        for (long, 0..) |*b, i| b.* = 'a' + @as(u8, @intCast((i / 7) % 26));
        const data = try std.mem.concat(testing.allocator, u8, &.{ mark, "1\n", mark, long, "\n", mark, "2\n" });
        defer testing.allocator.free(data);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "log", .data = data });
        const file = try tmp.dir.openFile(testing.io, "log", .{});
        defer file.close(testing.io);
        var source = file.reader(testing.io, &.{});
        var tail: Tail(Event) = try .init(testing.allocator, &source, .{ .record_separator = separated, .block_bytes = .fromRaw(block) });
        defer tail.deinit();
        try testing.expectEqualStrings("2", (try tail.prevRaw()).?.line);
        var counts: work.Counts = .{};
        work.observe(&counts);
        defer work.observe(null);
        try testing.expectEqualStrings(long, (try tail.prevRaw()).?.line);
        // Each block looked at once, and moved as the room doubles: 1 + 2.
        try testing.expect(counts.tail_bytes < 3 * length + 2 * block);
        try testing.expectEqualStrings("1", (try tail.prevRaw()).?.line);
        try testing.expect(try tail.prevRaw() == null);
    };
}

test "a separated tail bounds only its JSON payload" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data = line_mod.bom ++ "\x1e{}\r\n" ++ shakedown.corpus.repeat("torn", 512) ++ "\x1e{}\r\n";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "log", .data = data });
    const file = try tmp.dir.openFile(testing.io, "log", .{});
    defer file.close(testing.io);
    for ([_]usize{ 1, 2, 3, 7, 64, data.len }) |block_bytes| {
        var source = file.reader(testing.io, &.{});
        var tail = try Tail(struct {}).init(testing.allocator, &source, .{
            .record_separator = true,
            .max_line_bytes = .fromRaw(2),
            .block_bytes = .fromRaw(block_bytes),
        });
        defer tail.deinit();
        const last = (try tail.prev()).?;
        try testing.expectEqualStrings("{}", last.line);
        try testing.expectEqual(@as(u64, data.len - 5), last.offset);
        try testing.expectEqual(@as(u64, 1), last.number);
        const first = (try tail.prev()).?;
        try testing.expectEqualStrings("{}", first.line);
        try testing.expectEqual(@as(u64, line_mod.bom.len), first.offset);
        try testing.expectEqual(@as(u64, 2), first.number);
        try testing.expect(try tail.prev() == null);
        // A torn prefix cannot make the retained line grow with it.
        try testing.expect(tail.buf.bytes.len < 128 or block_bytes == data.len);
    }
}

test "a separated tail accepts the exact payload bound and refuses the next byte" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "log", .data = "\x1e{}\n" ++ shakedown.corpus.repeat("prefix", 24) ++ "\x1e{} \r\n" });
    const file = try tmp.dir.openFile(testing.io, "log", .{});
    defer file.close(testing.io);
    for ([_]usize{ 1, 2, 7, 4096 }) |block_bytes| {
        var source = file.reader(testing.io, &.{});
        var tail = try Tail(struct {}).init(testing.allocator, &source, .{
            .record_separator = true,
            .max_line_bytes = .fromRaw(2),
            .block_bytes = .fromRaw(block_bytes),
        });
        defer tail.deinit();
        try testing.expectError(error.LineTooLong, tail.prev());
        try testing.expectEqual(@as(u64, 4 + 6 * 24), tail.offset);
        const first = (try tail.prev()).?;
        try testing.expectEqualStrings("{}", first.line);
        try testing.expect(try tail.prev() == null);
    }
}

test "a backward read takes the record after a torn one on its line" {
    const input = "\x1e{\"kind\":\"a\"}\n\x1e{\"kind\":\"to\x1e{\"kind\":\"b\"}\n";
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "log", .data = input });
    const file = try tmp.dir.openFile(testing.io, "log", .{});
    defer file.close(testing.io);
    for ([_]usize{ 1, 3, 4096 }) |block_bytes| {
        var source = file.reader(testing.io, &.{});
        var tail = try Tail(Event).init(testing.allocator, &source, .{
            .record_separator = true,
            .block_bytes = .fromRaw(block_bytes),
        });
        defer tail.deinit();
        const b = (try tail.prev()).?;
        try testing.expectEqualStrings("b", b.value.kind);
        try testing.expectEqual(@as(u64, std.mem.findScalarLast(u8, input, 0x1e).?), b.offset);
        try testing.expectEqual(@as(u64, 1), tail.skipped);
        try testing.expectEqualStrings("a", (try tail.prev()).?.value.kind);
        try testing.expectEqual(@as(?jsonl.Line(Event), null), try tail.prev());
    }
}

test "separated forward and backward framing agree at every payload boundary" {
    for ([_][]const u8{
        "",                      "\n",                                              " \t\r\n",                 line_mod.bom ++ " \t\n",   "\xef\xbb \n",
        "no separator at all\n", "torn\x1e{}\r\n",                                  "\x1e{}",                  "\x1e\n",                  "torn\x1e \r\n",
        "\x1e{}\x1e{}\n",        "\x1e" ++ @as([512]u8, @splat('x')) ++ "\x1e{}\n", "\x1e{\"k\":\"to\x1e{}\n", "torn\x1e{\x1e\x1e{}\r\n",
    } ++ [_][]const u8{
        // A whole mark is no part of the line, the front of one is.
        line_mod.bom ++ "\x1e{}\n",     line_mod.bom ++ " \x1e{\x1e{}\n",
        line_mod.bom ++ "torn\x1e{}\n", " " ++ line_mod.bom ++ "\x1e{}\n",
        "\xef\xbb\x1e{}\n",
    }) |input| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "log", .data = input });
        const file = try tmp.dir.openFile(testing.io, "log", .{});
        defer file.close(testing.io);
        for ([_]usize{ 1, 2, 7, 4096 }) |block_bytes| {
            for (0..9) |max| {
                for ([_]bool{ false, true }) |crlf| {
                    for ([_]bool{ false, true }) |skip_blank| {
                        var passed = false;
                        defer if (!passed) std.debug.print("input={any}, block={d}, max={d}, crlf={}, blank={}\n", .{ input, block_bytes, max, crlf, skip_blank });
                        var forward_source: std.Io.Reader = .fixed(input);
                        var forward: jsonl.LineReader = .init(testing.allocator, &forward_source, .{
                            .record_separator = true,
                            .max_line_bytes = .fromRaw(max),
                            .crlf = crlf,
                            .skip_blank = skip_blank,
                        });
                        defer forward.deinit();
                        var source = file.reader(testing.io, &.{});
                        var tail = try Tail(struct {}).init(testing.allocator, &source, .{
                            .record_separator = true,
                            .max_line_bytes = .fromRaw(max),
                            .block_bytes = .fromRaw(block_bytes),
                            .crlf = crlf,
                            .skip_blank = skip_blank,
                        });
                        defer tail.deinit();
                        const backward = tail.prevRaw();
                        if (forward.next()) |expected| {
                            const actual = try backward;
                            if (expected) |line| {
                                try testing.expect(actual != null);
                                try testing.expectEqualStrings(line.line, actual.?.line);
                                try testing.expectEqual(line.offset, actual.?.offset);
                            } else try testing.expect(actual == null);
                        } else |err| try testing.expectError(err, backward);
                        // Each input is one line, so both number it alike.
                        try testing.expectEqual(forward.skipped, tail.skipped);
                        try testing.expectEqual(forward.fault, tail.fault);
                        passed = true;
                    }
                }
            }
        }
    }
}

test "a pipe has no end to start a backward read from" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const fds = try std.Io.Threaded.pipe2(.{});
    const read_end: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    const write_end: std.Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    defer read_end.close(testing.io);
    defer write_end.close(testing.io);
    // Something is buffered in it, which is what a size of the pipe reports
    // on some systems.
    try write_end.writeStreamingAll(testing.io, "{\"kind\":\"a\"}\n");
    var source = read_end.reader(testing.io, &.{});
    try testing.expectError(error.Streaming, Tail(Event).init(testing.allocator, &source, .{}));
}

test "a cancellation inside a block read is reported as itself" {
    var fixture = try Fixture.init("{\"kind\":\"a\"}\n{\"kind\":\"b\"}\n", 64);
    defer fixture.deinit();

    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{ .plan = &.{.{
        .at = .{ .nth = .{ .call = .fileReadPositional, .n = 1 } },
        .fault = .cancel,
    }} });
    defer fio.deinit();
    var source = fixture.file.reader(fio.io(), fixture.buffer);
    var tail: Tail(Event) = try .init(testing.allocator, &source, .{});
    defer tail.deinit();
    try testing.expectError(error.Canceled, tail.prev());
}

test "a block read that failed is taken up where it stopped" {
    const Record = struct {};
    const Seen = struct {
        lines: [8][]const u8 = undefined,
        offsets: [8]u64 = undefined,
        len: usize = 0,

        /// Every line `tail` returns, one it refuses for its length as
        /// `refused`, asking again after a read that failed.
        fn all(arena: std.mem.Allocator, tail: *Tail(Record), failed: *usize) !@This() {
            var seen: @This() = .{};
            while (true) {
                const line = (tail.prevRaw() catch |err| switch (err) {
                    error.ReadFailed, error.Canceled => {
                        failed.* += 1;
                        continue;
                    },
                    error.LineTooLong => {
                        seen.add("refused", tail.offset);
                        continue;
                    },
                    else => |e| return e,
                }) orelse return seen;
                seen.add(try arena.dupe(u8, line.line), line.offset);
            }
        }
        fn add(seen: *@This(), line: []const u8, offset: u64) void {
            seen.lines[seen.len] = line;
            seen.offsets[seen.len] = offset;
            seen.len += 1;
        }
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]struct { separated: bool, input: []const u8 }{
        .{ .separated = false, .input = "{\"a\":1}\n{\"a\":123456789012345}\n{\"a\":2}\n" },
        .{ .separated = true, .input = "\x1e{\"a\":1}\n\x1e{\"a\":123456789012345}\nto\x1e{\"a\":2}\r\n" },
    }) |case| {
        var fixture = try Fixture.init(case.input, 64);
        defer fixture.deinit();
        const options: Tail(Record).Options = .{
            .record_separator = case.separated,
            .max_line_bytes = .fromRaw(9),
            .block_bytes = .fromRaw(4),
        };
        var whole_source = fixture.file.reader(testing.io, &.{});
        var whole: Tail(Record) = try .init(testing.allocator, &whole_source, options);
        defer whole.deinit();
        var none: usize = 0;
        const want = try Seen.all(arena.allocator(), &whole, &none);
        try testing.expectEqual(3, want.len);
        try testing.expectEqualStrings("refused", want.lines[1]);
        // Each read of a block in its turn, until there is none so far in.
        var n: u32 = 1;
        while (true) : (n += 1) {
            const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{ .plan = &.{.{
                .at = .{ .nth = .{ .call = .fileReadPositional, .n = n } },
                .fault = .{ .fail = error.InputOutput },
            }} });
            defer fio.deinit();
            var source = fixture.file.reader(fio.io(), &.{});
            var tail: Tail(Record) = try .init(testing.allocator, &source, options);
            defer tail.deinit();
            var failed: usize = 0;
            const got = try Seen.all(arena.allocator(), &tail, &failed);
            if (failed == 0) break;
            try testing.expectEqual(want.len, got.len);
            for (want.lines[0..want.len], got.lines[0..got.len]) |line, again| try testing.expectEqualStrings(line, again);
            try testing.expectEqualSlices(u64, want.offsets[0..want.len], got.offsets[0..got.len]);
            try testing.expectEqual(whole.skipped, tail.skipped);
            try testing.expectEqual(whole.number, tail.number);
        }
        try testing.expect(n > case.input.len / 4);
    }
}

test "a line there was no memory to read or to parse is what the next backward read returns" {
    // Escaped, so that each value takes memory of its own, and more each line.
    const long: [5000]u8 = @splat('c');
    const kinds = [_][]const u8{ "a", "bb" ++ @as([700]u8, @splat('b')), "c" ++ long };
    for ([_]bool{ false, true }) |separated| {
        var written: std.Io.Writer.Allocating = .init(testing.allocator);
        defer written.deinit();
        for (0..kinds.len) |i| {
            const kind = kinds[kinds.len - 1 - i];
            if (separated) try written.writer.writeByte(line_mod.separator);
            try written.writer.print("{{\"kind\":\"\\u{x:0>4}{s}\"}}\n", .{ kind[0], kind[1..] });
        }
        var fixture = try Fixture.init(written.written(), 64);
        defer fixture.deinit();
        const options: Tail(Event).Options = .{ .record_separator = separated, .block_bytes = .fromRaw(256) };

        var stopped: usize = 0;
        var at: usize = 0;
        while (true) : (at += 1) {
            var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = at, .resize_fail_index = 0 });
            var source = fixture.file.reader(testing.io, &.{});
            var tail: Tail(Event) = try .init(failing.allocator(), &source, options);
            defer tail.deinit();
            var refused = false;
            for (kinds, 1..) |kind, number| {
                const line = (tail.prev() catch |err| again: {
                    try testing.expectEqual(error.OutOfMemory, err);
                    refused = true;
                    if (tail.unparsed != null) stopped += 1;
                    failing.fail_index = std.math.maxInt(usize);
                    break :again try tail.prev();
                }).?;
                try testing.expectEqualStrings(kind, line.value.kind);
                try testing.expectEqual(@as(u64, number), line.number);
                try testing.expectEqual(tail.offset, line.offset);
            }
            try testing.expect(try tail.prev() == null);
            if (!refused) break;
        }
        try testing.expect(stopped > 0);

        // A batch there is no memory for is given up, and not the line it
        // stopped at.
        at = 0;
        while (true) : (at += 1) {
            var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = at, .resize_fail_index = 0 });
            var source = fixture.file.reader(testing.io, &.{});
            var tail: Tail(Event) = try .init(testing.allocator, &source, options);
            defer tail.deinit();
            if (tail.last(failing.allocator(), kinds.len)) |batch| {
                var owned = batch;
                defer owned.deinit();
                try testing.expectEqual(kinds.len, owned.value.len);
                break;
            } else |err| try testing.expectEqual(error.OutOfMemory, err);
            const reached = tail.number;
            if (try tail.prev()) |line| {
                try testing.expectEqual(@max(reached, 1), line.number);
                try testing.expectEqualStrings(kinds[@intCast(line.number - 1)], line.value.kind);
            } else try testing.expectEqual(@as(u64, kinds.len), reached);
        }
        try testing.expect(at > 0);
    }
}
