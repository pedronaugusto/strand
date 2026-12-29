//! The behaviour of JSON Lines spelled out as scenarios. The short tests that
//! introduce each declaration live beside it, in the file that declares it;
//! these are the ones that need a stream, a malformed line, or a look at
//! where memory came from.
const work_module = @import("core/work.zig");

const builtin = @import("builtin");
const std = @import("std");
const aegis = @import("aegis");
const testing = std.testing;
const shakedown = @import("shakedown");
const strand = @import("strand.zig");
const core = strand.core;
const json = strand.json;
const jsonl = strand.jsonl;
const fixtures = @import("testing/fixtures.zig");
const seam = @import("airlock.testing");
const Seam = seam.Seam;

/// A line of a log: an optional field, two defaults, an enum, a nested array
/// and a nested struct.
const Event = struct {
    kind: []const u8,
    at: u64 = 0,
    level: enum { debug, info, warn, err } = .info,
    note: ?[]const u8 = null,
    tags: []const []const u8 = &.{},
    span: struct {
        id: u32,
        parent: ?u32 = null,
        pub const strand = .{ .fields = .{ .parent = .{ .omit = .null_value } } };
    } = .{ .id = 0 },
    /// A note that is not there is not written.
    pub const strand = .{ .fields = .{ .note = .{ .omit = .null_value } } };
};

/// A line of a protocol: a tagged union is written and read as a one-key
/// object naming the arm.
const Message = union(enum) {
    hello: struct { version: u8 },
    ping: u64,
    goodbye: struct { reason: []const u8 },
};

/// Reads `input` as a stream of `T` and collects what comes back, keeping
/// every value in `arena` so the whole batch outlives the reader.
fn readAll(
    comptime T: type,
    arena: std.mem.Allocator,
    input: []const u8,
    options: jsonl.Reader(T).Options,
) !std.ArrayList(T) {
    var source: std.Io.Reader = .fixed(input);
    var reader: jsonl.Reader(T) = .init(testing.allocator, &source, options);
    defer reader.deinit();

    var out: std.ArrayList(T) = .empty;
    errdefer out.deinit(testing.allocator);
    while (try reader.next()) |line| {
        // Kept in an owner on the arena, which the batch outlives with.
        try out.append(testing.allocator, (try reader.keep(arena, line)).value);
    }
    return out;
}

test "round trip: what the writer writes, the reader reads" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const events = [_]Event{
        .{ .kind = "open", .at = 1, .tags = &.{ "io", "file" } },
        .{ .kind = "warn \"quoted\"", .at = 2, .level = .warn, .note = "line\nbreak" },
        .{ .kind = "close", .at = 3, .span = .{ .id = 7, .parent = 7 } },
    };

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var writer: jsonl.Writer(Event) = .init(&out.writer, .{});
    for (events) |event| try writer.write(event);

    try testing.expectEqual(@as(u64, 3), writer.count);
    // One line per value, whatever the value holds.
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, out.written(), "\n"));
    // `note` is null on two of the three, and left out rather than written.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "\"note\""));

    var parsed = try readAll(Event, arena.allocator(), out.written(), .{});
    defer parsed.deinit(testing.allocator);

    try testing.expectEqual(events.len, parsed.items.len);
    for (events, parsed.items) |want, got| {
        try testing.expectEqualStrings(want.kind, got.kind);
        try testing.expectEqual(want.at, got.at);
        try testing.expectEqual(want.level, got.level);
        try testing.expectEqual(want.span.id, got.span.id);
        try testing.expectEqual(want.span.parent, got.span.parent);
        try testing.expectEqual(want.tags.len, got.tags.len);
        for (want.tags, got.tags) |a, b| try testing.expectEqualStrings(a, b);
        if (want.note) |note| try testing.expectEqualStrings(note, got.note.?) else try testing.expectEqual(@as(?[]const u8, null), got.note);
    }
}

test "round trip: tagged unions" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var writer: jsonl.Writer(Message) = .init(&out.writer, .{});
    try writer.write(.{ .hello = .{ .version = 3 } });
    try writer.write(.{ .ping = 99 });
    try writer.write(.{ .goodbye = .{ .reason = "done" } });

    // The tag of each line is readable without parsing it.
    var it = jsonl.lines(out.written());
    try testing.expectEqual(.hello, json.tagOf(Message, it.next().?.line).?);
    try testing.expectEqual(.ping, json.tagOf(Message, it.next().?.line).?);
    try testing.expectEqual(.goodbye, json.tagOf(Message, it.next().?.line).?);

    var parsed = try readAll(Message, arena.allocator(), out.written(), .{});
    defer parsed.deinit(testing.allocator);
    try testing.expectEqual(@as(u8, 3), parsed.items[0].hello.version);
    try testing.expectEqual(@as(u64, 99), parsed.items[1].ping);
    try testing.expectEqualStrings("done", parsed.items[2].goodbye.reason);
}

test "a recursive pointer schema is written and read back" {
    const Node = struct {
        pub const Self = @This();
        value: u8,
        next: ?*Self = null,
    };
    const node: Node = .{ .value = 7 };

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var writer: jsonl.Writer(Node) = .init(&out.writer, .{});
    try writer.write(node);

    var source: std.Io.Reader = .fixed(out.written());
    var reader: jsonl.Reader(Node) = .init(testing.allocator, &source, .{});
    defer reader.deinit();
    const decoded = (try reader.next()).?.value;
    try testing.expectEqual(@as(u8, 7), decoded.value);
    try testing.expectEqual(@as(?*Node, null), decoded.next);
}

test "unknown fields are refused unless ignored, missing fields take their defaults" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const input =
        \\{"kind":"open","at":1,"unheard_of":{"nested":[1,2,3]},"also":null}
        \\{"kind":"open"}
        \\
    ;
    var parsed = try readAll(Event, arena.allocator(), input, .{ .parse = .{ .ignore_unknown_fields = true } });
    defer parsed.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 2), parsed.items.len);
    try testing.expectEqual(@as(u64, 1), parsed.items[0].at);
    try testing.expectEqual(@as(u64, 0), parsed.items[1].at);
    try testing.expectEqual(.info, parsed.items[1].level);
    try testing.expectEqual(@as(usize, 0), parsed.items[1].tags.len);
    try testing.expectEqual(@as(u32, 0), parsed.items[1].span.id);

    // By default, the same line is a hard error.
    var strict: std.Io.Reader = .fixed(input);
    var reader: jsonl.Reader(Event) = .init(testing.allocator, &strict, .{});
    defer reader.deinit();
    try testing.expectError(error.MalformedLine, reader.next());
    try testing.expectEqual(error.UnknownField, reader.lines.fault.err.?);
}

test "a malformed line is reported by number, and the stream survives it" {
    const input =
        \\{"kind":"first"}
        \\{"kind":"second",,}
        \\{"kind":"third"}
        \\
    ;

    var source: std.Io.Reader = .fixed(input);
    var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{});
    defer reader.deinit();

    try testing.expectEqualStrings("first", (try reader.next()).?.value.kind);
    try testing.expectError(error.MalformedLine, reader.next());
    try testing.expectEqual(@as(u64, 2), reader.lines.fault.line);
    try testing.expectEqual(error.SyntaxError, reader.lines.fault.err.?);

    // The bad line was consumed whole, so reading continues past it.
    const third = (try reader.next()).?;
    try testing.expectEqualStrings("third", third.value.kind);
    try testing.expectEqual(@as(u64, 3), third.number);
    try testing.expectEqual(@as(?jsonl.Line(Event), null), try reader.next());
}

test "a malformed line says where in it the parse gave up" {
    const input =
        \\{"kind":"open",}
        \\{"kind":"open","at":}
        \\{"kind":"open"
        \\{"kind":"open"}
        \\
    ;

    var source: std.Io.Reader = .fixed(input);
    var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{});
    defer reader.deinit();

    // The brace that turned out to be where a key had to be.
    try testing.expectError(error.MalformedLine, reader.next());
    try testing.expectEqual(error.SyntaxError, reader.lines.fault.err.?);
    try testing.expectEqual(@as(?usize, 15), reader.lines.fault.offset);

    // A value that is not there at all: the brace again, further along.
    try testing.expectError(error.MalformedLine, reader.next());
    try testing.expectEqual(@as(?usize, 20), reader.lines.fault.offset);

    // A line cut off at its end has nowhere further to point than its end.
    try testing.expectError(error.MalformedLine, reader.next());
    try testing.expectEqual(error.SyntaxError, reader.lines.fault.err.?);
    try testing.expectEqual(@as(?usize, 14), reader.lines.fault.offset);

    // And a good line clears none of it and reports none of it.
    const good = (try reader.next()).?;
    try testing.expectEqualStrings("open", good.value.kind);
    try testing.expectEqual(@as(u64, 4), good.number);
}

test "an over-long line has no offset in it to report" {
    var source: std.Io.Reader = .fixed("{\"kind\":\"far too long for this\"}\n{\"kind\":\"ok\"}\n");
    var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{ .max_line_bytes = .fromRaw(8) });
    defer reader.deinit();

    // The line never reached `std.json`, so there is nothing to have a
    // place in: an invented one would be worse than none.
    try testing.expectError(error.LineTooLong, reader.next());
    try testing.expectEqual(@as(?usize, null), reader.lines.fault.offset);
    try testing.expectEqual(@as(?core.DecodeError, null), reader.lines.fault.err);
}

test "on_malformed = .skip passes over the bad line" {
    const input =
        \\{"kind":"first"}
        \\not json at all
        \\{"kind":"third"}
        \\
    ;

    var source: std.Io.Reader = .fixed(input);
    var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{ .on_malformed = .skip });
    defer reader.deinit();

    try testing.expectEqualStrings("first", (try reader.next()).?.value.kind);
    const third = (try reader.next()).?;
    try testing.expectEqualStrings("third", third.value.kind);
    try testing.expectEqual(@as(u64, 3), third.number);
    // The skip is not silent: it is on the record.
    try testing.expectEqual(@as(u64, 2), reader.lines.fault.line);
    try testing.expect(reader.lines.fault.err != null);
}

test "the last line needs no newline, and blank lines do not break numbering" {
    const input = "{\"kind\":\"first\"}\n\n   \n{\"kind\":\"last\"}";

    var source: std.Io.Reader = .fixed(input);
    var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{});
    defer reader.deinit();

    try testing.expectEqual(@as(u64, 1), (try reader.next()).?.number);
    const last = (try reader.next()).?;
    try testing.expectEqualStrings("last", last.value.kind);
    try testing.expectEqual(@as(u64, 4), last.number);
    try testing.expectEqual(@as(?jsonl.Line(Event), null), try reader.next());

    // Without skip_blank a blank line is a line, and it is not a `T`.
    var strict: std.Io.Reader = .fixed(input);
    var keeper: jsonl.Reader(Event) = .init(testing.allocator, &strict, .{ .skip_blank = false });
    defer keeper.deinit();
    _ = try keeper.next();
    try testing.expectError(error.MalformedLine, keeper.next());
    try testing.expectEqual(@as(u64, 2), keeper.lines.fault.line);
}

test "CRLF is tolerated, and the terminator is not part of the line" {
    const input = "{\"kind\":\"first\"}\r\n{\"kind\":\"second\"}\r\n";

    var source: std.Io.Reader = .fixed(input);
    var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{});
    defer reader.deinit();

    const first = (try reader.next()).?;
    try testing.expectEqualStrings("{\"kind\":\"first\"}", first.line);
    try testing.expectEqualStrings("second", (try reader.next()).?.value.kind);

    // A `\r` that is not the terminator is a control byte like any other,
    // whether it stands alone in the middle of a line or doubles up before
    // the one that does end it.
    var stray: std.Io.Reader = .fixed("{\"kind\":\"a\rb\"}\n{\"kind\":\"c\"}\r\r\n");
    var strays: jsonl.Reader(Event) = .init(testing.allocator, &stray, .{});
    defer strays.deinit();
    try testing.expectError(error.ControlByte, strays.next());
    try testing.expectEqual(@as(u64, 1), strays.lines.fault.line);
    try testing.expectEqual(@as(?usize, 10), strays.lines.fault.offset);
    try testing.expectError(error.ControlByte, strays.next());
    try testing.expectEqual(@as(u64, 2), strays.lines.fault.line);
    try testing.expectEqual(@as(?usize, 12), strays.lines.fault.offset);
}

test "max_line_bytes is enforced, and the reader continues after the long line" {
    const input =
        \\{"kind":"short"}
        \\{"kind":"an extravagantly long line that runs well past the bound"}
        \\{"kind":"short again"}
        \\
    ;

    var source: std.Io.Reader = .fixed(input);
    var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{ .max_line_bytes = .fromRaw(32) });
    defer reader.deinit();

    try testing.expectEqualStrings("short", (try reader.next()).?.value.kind);
    try testing.expectError(error.LineTooLong, reader.next());
    try testing.expectEqual(@as(u64, 2), reader.lines.fault.line);
    // No parse was attempted, so there is no parse error to report.
    try testing.expectEqual(@as(?core.DecodeError, null), reader.lines.fault.err);

    const third = (try reader.next()).?;
    try testing.expectEqualStrings("short again", third.value.kind);
    try testing.expectEqual(@as(u64, 3), third.number);

    // A line of exactly the bound is accepted; one byte more is not.
    const exact = "{\"kind\":\"0123456789012345\"}";
    try testing.expectEqual(@as(usize, 27), exact.len);
    var tight: std.Io.Reader = .fixed(exact);
    var strict: jsonl.Reader(Event) = .init(testing.allocator, &tight, .{ .max_line_bytes = .fromRaw(exact.len) });
    defer strict.deinit();
    try testing.expectEqualStrings("0123456789012345", (try strict.next()).?.value.kind);

    var tighter: std.Io.Reader = .fixed(exact);
    var too_strict: jsonl.Reader(Event) = .init(testing.allocator, &tighter, .{ .max_line_bytes = .fromRaw(exact.len - 1) });
    defer too_strict.deinit();
    try testing.expectError(error.LineTooLong, too_strict.next());
}

test "a line reader answers a line past its bound and reads on" {
    // A line protocol over a socket: the stream's buffer is 64 KiB and
    // arrives a few kilobytes at a time, and one message is a megabyte.
    const big = 1 << 20;
    var input: std.Io.Writer.Allocating = .init(testing.allocator);
    defer input.deinit();
    try input.writer.writeAll("{\"kind\":\"before\"}\n{\"permit\":\"");
    try input.writer.splatByteAll('x', big);
    try input.writer.writeAll("\"}\n{\"kind\":\"after\"}\n");
    const bytes = input.written();
    const second_at = "{\"kind\":\"before\"}\n".len;
    const third_at = std.mem.findScalarLast(u8, bytes[0 .. bytes.len - 1], '\n').? + 1;

    const buffer = try testing.allocator.alloc(u8, 64 * 1024);
    defer testing.allocator.free(buffer);

    // Bounded below the message: the message is an error naming it, the
    // stream is at the line after it, and nothing grew past the bound.
    {
        var socket: fixtures.Chunked = .init(bytes, buffer, 4096);
        const bound = 64 * 1024;
        var lines: jsonl.LineReader = .init(testing.allocator, &socket.interface, .{ .max_line_bytes = .fromRaw(bound) });
        defer lines.deinit();

        try testing.expectEqualStrings("{\"kind\":\"before\"}", (try lines.next()).?.line);
        try testing.expectError(error.LineTooLong, lines.next());
        try testing.expectEqual(@as(u64, 2), lines.fault.line);
        try testing.expectEqual(@as(u64, second_at), lines.offset);

        const after = (try lines.next()).?;
        try testing.expectEqualStrings("{\"kind\":\"after\"}", after.line);
        try testing.expectEqual(@as(u64, 3), after.number);
        try testing.expectEqual(@as(u64, third_at), after.offset);
        try testing.expectEqual(@as(?jsonl.RawLine, null), try lines.next());
        try testing.expect(lines.line_buf.writer.buffer.len <= 2 * bound);
    }

    // Bounded above it: the message comes back whole, copied out of the
    // reads it arrived in.
    {
        var socket: fixtures.Chunked = .init(bytes, buffer, 4096);
        var lines: jsonl.LineReader = .init(testing.allocator, &socket.interface, .{ .max_line_bytes = .fromRaw(16 << 20) });
        defer lines.deinit();

        _ = (try lines.next()).?;
        const permit = (try lines.next()).?;
        try testing.expectEqual(@as(usize, big + "{\"permit\":\"\"}".len), permit.line.len);
        try testing.expectEqual(@as(u64, second_at), permit.offset);
        try testing.expectEqualStrings("{\"kind\":\"after\"}", (try lines.next()).?.line);
    }
}

test "a line past the bound keeps the member it is answered under" {
    // A JSON-RPC host writes the id after the params, so neither the head of
    // a line past the bound nor a parse of it could give the id back: the
    // bytes are looked at as they are thrown away.
    const pad = @as([200]u8, @splat('x'));
    const input =
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}\n" ++
        // the SDK's order: params first, the id last, a decoy id inside
        "{\"method\":\"tools/call\",\"params\":{\"id\":99,\"s\":\"" ++ pad ++ "\"},\"jsonrpc\":\"2.0\",\"id\":\"a\\\"b\"}\n" ++
        // a notification: no id of its own, only one inside its params
        "{\"method\":\"notifications/x\",\"params\":{\"id\":5,\"s\":\"" ++ pad ++ "\"}}\n" ++
        // a key that only reads as id once unescaped is not it
        "{\"i\\\"d\":3,\"s\":\"" ++ pad ++ "\",\"id\" : -12 }\n" ++
        // over the bound by its terminator's `\r` alone is not over it; by
        // one byte, it is
        "{\"id\":8,\"s\":\"" ++ @as([113]u8, @splat('y')) ++ "\"}\r\n" ++
        "{\"id\":9,\"s\":\"" ++ @as([114]u8, @splat('y')) ++ "\"}\r\n" ++
        "{\"id\":7,\"method\":\"ping\"}\n";
    const Request = struct { id: ?json.Raw = null, method: []const u8 = "" };

    // Through a buffer the long lines straddle, and one that holds them whole.
    inline for (.{ 16, 4096 }) |buffer_len| {
        var buffer: [buffer_len]u8 = undefined;
        var stream = fixtures.Chunked.init(input, &buffer, 7);
        var requests: jsonl.Reader(Request) = .init(testing.allocator, &stream.interface, .{
            .parse = .{ .ignore_unknown_fields = true },
            .max_line_bytes = .fromRaw(128),
            .oversized_member = "id",
        });
        defer requests.deinit();

        try testing.expectEqualStrings("1", (try requests.next()).?.value.id.?.bytes);
        try testing.expectError(error.LineTooLong, requests.next());
        try testing.expectEqualStrings("\"a\\\"b\"", requests.lines.oversizedMember().?.bytes);
        try testing.expectError(error.LineTooLong, requests.next());
        try testing.expectEqual(@as(?json.Raw, null), requests.lines.oversizedMember());
        try testing.expectError(error.LineTooLong, requests.next());
        try testing.expectEqualStrings("-12", requests.lines.oversizedMember().?.bytes);
        try testing.expectEqualStrings("8", (try requests.next()).?.value.id.?.bytes);
        try testing.expectError(error.LineTooLong, requests.next());
        try testing.expectEqualStrings("9", requests.lines.oversizedMember().?.bytes);
        const last = (try requests.next()).?;
        try testing.expectEqualStrings("7", last.value.id.?.bytes);
        try testing.expectEqual(@as(u64, 7), last.number);
        try testing.expectEqual(@as(u64, input.len - "{\"id\":7,\"method\":\"ping\"}\n".len), last.offset);
        try testing.expectEqual(null, try requests.next());
    }

    // Not asked for, nothing is kept.
    var whole: std.Io.Reader = .fixed(input);
    var lines: jsonl.LineReader = .init(testing.allocator, &whole, .{ .max_line_bytes = .fromRaw(128) });
    defer lines.deinit();
    _ = try lines.next();
    try testing.expectError(error.LineTooLong, lines.next());
    try testing.expectEqual(@as(?json.Raw, null), lines.oversizedMember());
}

test "an object written open is the value's bytes, members added, then closed" {
    // A record that carries a checksum over the bytes in front of it: the
    // struct's members as `json.write` writes them, one more, and the brace.
    const Envelope = struct { seq: u64, at: i64, note: ?[]const u8, @"we\"ird": u8 = 1, ev: struct { kind: []const u8 } };
    const values = [_]Envelope{
        .{ .seq = 7, .at = -3, .note = null, .ev = .{ .kind = "open" } },
        .{ .seq = std.math.maxInt(u64), .at = std.math.minInt(i64), .note = "\u{e9}\n\"", .ev = .{ .kind = "" } },
    };
    for (values) |value| {
        var want: std.Io.Writer.Allocating = .init(testing.allocator);
        defer want.deinit();
        try json.write(&want.writer, value, .{});
        const before = want.written()[0 .. want.written().len - 1];
        // Into room to spare, and into a writer with none.
        inline for (.{ 4096, 0 }) |room| {
            var out: std.Io.Writer.Allocating = try .initCapacity(testing.allocator, room);
            defer out.deinit();
            var object = try json.writeObjectOpen(&out.writer, value, .{});
            try testing.expectEqualStrings(before, out.written());
            try testing.expect(!object.empty);
            try object.member("c", @as(u32, 4_000_000_000));
            try object.close();
            const after = try testing.allocator.print("{s},\"c\":4000000000}}", .{before});
            defer testing.allocator.free(after);
            try testing.expectEqualStrings(after, out.written());
        }
    }

    // An object with nothing written yet takes its first member bare.
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const Lean = struct {
        note: ?u8 = null,
        pub const strand = .{ .fields = .{ .note = .{ .omit = .null_value } } };
    };
    var empty = try json.writeObjectOpen(&out.writer, Lean{}, .{});
    try testing.expect(empty.empty);
    try empty.member("c", @as(u8, 1));
    try empty.member("d\"", @as([]const u8, "x"));
    try empty.close();
    try testing.expectEqualStrings("{\"c\":1,\"d\\\"\":\"x\"}", out.written());

    // And a member written after the struct's covers the bytes before it.
    out.clearRetainingCapacity();
    const Line = struct { seq: u64, at: i64, ev: []const u8 };
    var record = try json.writeObjectOpen(&out.writer, Line{ .seq = 42, .at = -1, .ev = "x" }, .{});
    const covered = out.written().len;
    try record.member("c", @as(u32, 7));
    try record.close();
    var members: json.Members = undefined;
    members.init(out.written(), .{});
    var last: ?json.Member = null;
    while (try members.next()) |each| last = each;
    try testing.expect(last.?.is("c"));
    try testing.expectEqual(covered, last.?.separator);
    try testing.expectEqual(@as(?u32, 7), json.intOf(u32, last.?.value));
}

test "the members of what write writes read as its fields" {
    const Envelope = struct { seq: u64, at: i64, v: u32, p: u8 };
    var prng: std.Random.DefaultPrng = .init(0x1ead_1e7);
    const random = prng.random();
    for (0..1000) |_| {
        const want: Envelope = .{ .seq = random.int(u64), .at = random.int(i64), .v = random.int(u32), .p = random.int(u8) };
        var buffer: [256]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buffer);
        try json.write(&out, want, .{ .whitespace = if (random.boolean()) .minified else .indent_2 });
        var got: Envelope = undefined;
        var members: json.Members = undefined;
        members.init(out.buffered(), .{});
        inline for (@typeInfo(Envelope).@"struct".field_names) |name| {
            const found = (try members.next()).?;
            try testing.expect(found.is(name));
            @field(got, name) = json.intOf(@FieldType(Envelope, name), found.value).?;
        }
        try testing.expectEqual(want, got);
        try testing.expectEqual(out.buffered().len, try members.finish());
    }
}

test "a line reader puts an unfinished record back and reads it once it is finished" {
    var fixture = try fixtures.Fixture.init("{\"kind\":\"one\"}\n{\"kind\":", 64);
    defer fixture.deinit();

    var lines: jsonl.LineReader = .init(testing.allocator, &fixture.reader.interface, .{
        .require_terminator = true,
    });
    defer lines.deinit();

    try testing.expectEqualStrings("{\"kind\":\"one\"}", (try lines.next()).?.line);
    // Half a record is not a line, and where it began is where to read again.
    try testing.expectEqual(@as(?jsonl.RawLine, null), try lines.next());
    const unfinished = lines.recordStart();
    try testing.expectEqual(@as(u64, "{\"kind\":\"one\"}\n".len), unfinished.offset);
    try testing.expectEqual(@as(u64, 1), unfinished.lines_before);

    try fixture.write_file.writePositionalAll(testing.io, "\"two\"}\n", fixture.reader.logicalPos());
    try fixture.reader.seekTo(unfinished.offset);
    lines.reset(unfinished);

    const two = (try lines.next()).?;
    try testing.expectEqualStrings("{\"kind\":\"two\"}", two.line);
    try testing.expectEqual(@as(u64, 2), two.number);
    try testing.expectEqual(unfinished.offset, two.offset);
}

test "a line reader says when the stream ended inside a record" {
    // Through a buffer smaller than the lines and one larger, so that a line
    // is framed where it lies and where it straddles a refill alike.
    inline for (.{ 3, 64 }) |buffer_len| {
        var buffer: [buffer_len]u8 = undefined;

        // Unfinished: bytes and no terminator after them.
        var cut = fixtures.Chunked.init("{\"a\":1}\n{\"b\":", &buffer, 2);
        var lines: jsonl.LineReader = .init(testing.allocator, &cut.interface, .{ .require_terminator = true });
        defer lines.deinit();
        try testing.expectEqualStrings("{\"a\":1}", (try lines.next()).?.line);
        try testing.expect(!lines.unfinished);
        try testing.expectEqual(null, try lines.next());
        try testing.expect(lines.unfinished);
        try testing.expectEqual(@as(u64, 8), lines.recordStart().offset);

        // Finished: the end of the stream at a line boundary.
        var whole = fixtures.Chunked.init("{\"a\":1}\n", &buffer, 2);
        var at_end: jsonl.LineReader = .init(testing.allocator, &whole.interface, .{ .require_terminator = true });
        defer at_end.deinit();
        _ = try at_end.next();
        try testing.expectEqual(null, try at_end.next());
        try testing.expect(!at_end.unfinished);

        // Past the bound, with the stream ending inside the line and not.
        var long_cut = fixtures.Chunked.init("{}\nxxxxxxxxxxxx", &buffer, 2);
        var over: jsonl.LineReader = .init(testing.allocator, &long_cut.interface, .{ .require_terminator = true, .max_line_bytes = .fromRaw(4) });
        defer over.deinit();
        _ = try over.next();
        try testing.expectError(error.LineTooLong, over.next());
        try testing.expect(over.unfinished);
        var long_whole = fixtures.Chunked.init("xxxxxxxxxxxx\n{}\n", &buffer, 2);
        var over_whole: jsonl.LineReader = .init(testing.allocator, &long_whole.interface, .{ .require_terminator = true, .max_line_bytes = .fromRaw(4) });
        defer over_whole.deinit();
        try testing.expectError(error.LineTooLong, over_whole.next());
        try testing.expect(!over_whole.unfinished);
        try testing.expectEqualStrings("{}", (try over_whole.next()).?.line);
    }
}

test "without crlf a carriage return is a byte of the line" {
    inline for (.{ 3, 64 }) |buffer_len| {
        var buffer: [buffer_len]u8 = undefined;
        const input = "{\"a\":1}\r\n{\"b\":2}\n";

        // Kept, where a line is checked byte for byte.
        var kept = fixtures.Chunked.init(input, &buffer, 2);
        var lines: jsonl.LineReader = .init(testing.allocator, &kept.interface, .{ .crlf = false, .reject_control_bytes = false });
        defer lines.deinit();
        const first = (try lines.next()).?;
        try testing.expectEqualStrings("{\"a\":1}\r", first.line);
        const second = (try lines.next()).?;
        try testing.expectEqualStrings("{\"b\":2}", second.line);
        try testing.expectEqual(@as(u64, 9), second.offset);

        // And a raw control byte, where those are refused.
        var refused = fixtures.Chunked.init(input, &buffer, 2);
        var strict: jsonl.LineReader = .init(testing.allocator, &refused.interface, .{ .crlf = false });
        defer strict.deinit();
        try testing.expectError(error.ControlByte, strict.next());
        try testing.expectEqualStrings("{\"b\":2}", (try strict.next()).?.line);

        // The bound counts it.
        var bound = fixtures.Chunked.init(input, &buffer, 2);
        var tight: jsonl.LineReader = .init(testing.allocator, &bound.interface, .{ .crlf = false, .reject_control_bytes = false, .max_line_bytes = .fromRaw(7) });
        defer tight.deinit();
        try testing.expectError(error.LineTooLong, tight.next());
    }
}

test "a file read backwards ends where it is told to, and gives its lines as bytes" {
    // Space reserved after the records, which is not a line.
    const bytes = "{\"a\":1}\nnot json\r\n{\"c\":3}\n\x00\x00\x00\x00";
    var fixture = try fixtures.Fixture.init(bytes, 64);
    defer fixture.deinit();
    var tail: jsonl.Tail(json.Raw) = try .init(testing.allocator, &fixture.reader, .{
        .end = bytes.len - 4,
        .crlf = false,
        .reject_control_bytes = false,
    });
    defer tail.deinit();
    const c = (try tail.prevRaw()).?;
    try testing.expectEqualStrings("{\"c\":3}", c.line);
    try testing.expectEqual(@as(u64, 18), c.offset);
    // Not parsed, so a line that is not JSON is its bytes; and without
    // crlf the carriage return is one of them.
    const b = (try tail.prevRaw()).?;
    try testing.expectEqualStrings("not json\r", b.line);
    try testing.expectEqual(@as(u64, 2), b.number);
    try testing.expectEqualStrings("{\"a\":1}", (try tail.prevRaw()).?.line);
    try testing.expectEqual(null, try tail.prevRaw());

    // An end past the file is a file shorter than it was said to be.
    var past: jsonl.Tail(json.Raw) = try .init(testing.allocator, &fixture.reader, .{ .end = bytes.len + 1 });
    defer past.deinit();
    try testing.expectError(error.Truncated, past.prevRaw());
}

test "the line bound excludes a CRLF terminator" {
    {
        var source: std.Io.Reader = .fixed("{}\r\n");
        var reader: jsonl.Reader(json.Value) = .init(testing.allocator, &source, .{
            .max_line_bytes = .fromRaw(2),
        });
        defer reader.deinit();
        try testing.expect((try reader.next()).?.value == .object);
    }

    var buffer: [2]u8 = undefined;
    var chunked: fixtures.Chunked = .init("{}\r\n", &buffer, 1);
    var streamed: jsonl.Reader(json.Value) = .init(testing.allocator, &chunked.interface, .{
        .max_line_bytes = .fromRaw(2),
    });
    defer streamed.deinit();
    try testing.expect((try streamed.next()).?.value == .object);
}

test "strings borrow from the line when they can, and are copied when they cannot" {
    const input =
        \\{"kind":"plain"}
        \\{"kind":"esc\u0061ped"}
        \\
    ;

    var source: std.Io.Reader = .fixed(input);
    var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{});
    defer reader.deinit();

    const plain = (try reader.next()).?;
    try testing.expectEqualStrings("plain", plain.value.kind);
    // No copy: the field is a view into the line's own bytes.
    try testing.expect(within(plain.value.kind, plain.line));

    const escaped = (try reader.next()).?;
    try testing.expectEqualStrings("escaped", escaped.value.kind);
    // A copy: the decoded bytes are not in the line, so they are in the arena.
    try testing.expect(!within(escaped.value.kind, escaped.line));
}

test "a line already in the stream's buffer is framed where it lies" {
    const input =
        \\{"kind":"one"}
        \\{"kind":"two"}
        \\{"kind":"three"}
        \\{"kind":"four"}
        \\{"kind":"a line with more bytes on it than the stream's buffer holds"}
        \\{"kind":"five"}
        \\
    ;

    // A stream holding the whole of its input — what a `.fixed` reader is,
    // and what a reader with a buffer wider than its lines mostly is — is
    // read without a single byte being copied anywhere: the line buffer is
    // never written to at all.
    {
        var source: std.Io.Reader = .fixed(input);
        var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{});
        defer reader.deinit();

        var seen: usize = 0;
        while (try reader.next()) |line| : (seen += 1) {
            try testing.expect(within(line.line, input));
        }
        try testing.expectEqual(@as(usize, 6), seen);
        try testing.expectEqual(@as(usize, 0), reader.lines.line_buf.written().len);
    }

    // And a stream whose buffer is narrower than some of its lines reads the
    // same lines: the ones that are all there are framed where they lie, and
    // the one that straddles a refill is assembled in the line buffer.
    const buffer = try testing.allocator.alloc(u8, 32);
    defer testing.allocator.free(buffer);
    var chunked: fixtures.Chunked = .init(input, buffer, 32);
    var reader: jsonl.Reader(Event) = .init(testing.allocator, &chunked.interface, .{});
    defer reader.deinit();

    var framed: usize = 0;
    var assembled: usize = 0;
    var long: ?bool = null;
    while (try reader.next()) |line| {
        if (within(line.line, buffer)) framed += 1 else assembled += 1;
        if (line.line.len > buffer.len) long = within(line.line, reader.lines.line_buf.written());
    }
    try testing.expectEqual(@as(u64, 6), reader.lines.number);
    try testing.expect(framed > 0);
    try testing.expect(assembled > 0);
    // The line that cannot fit in the stream's buffer is the one that has to
    // be copied, and it is copied into the reader's own.
    try testing.expectEqual(@as(?bool, true), long);
}

/// True when `inner` points into `outer`.
fn within(inner: []const u8, outer: []const u8) bool {
    return @intFromPtr(inner.ptr) >= @intFromPtr(outer.ptr) and
        @intFromPtr(inner.ptr) + inner.len <= @intFromPtr(outer.ptr) + outer.len;
}

test "keep is what makes a value outlive its line" {
    const input =
        \\{"kind":"kept","note":"a\tnote"}
        \\{"kind":"overwritten and then some, to be sure the buffer is reused"}
        \\
    ;

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var owner: core.Parsed(Event) = undefined;
    defer owner.deinit();
    var kept: Event = undefined;
    {
        var source: std.Io.Reader = .fixed(input);
        var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{});
        defer reader.deinit();

        const first = (try reader.next()).?;
        owner = try reader.keep(testing.allocator, first);
        kept = owner.value;
        // The copy borrows neither the line buffer nor anything in it.
        try testing.expect(!within(kept.kind, first.line));

        // Read on: the line the value came from is gone by now.
        _ = try reader.next();
        try testing.expectEqual(@as(?jsonl.Line(Event), null), try reader.next());
    }

    // The reader is deinitialized and the kept value is still whole.
    try testing.expectEqualStrings("kept", kept.kind);
    try testing.expectEqualStrings("a\tnote", kept.note.?);
}

test "kindOf and tagOf answer null rather than guess" {
    // An escaped key is not decoded, and saying so is the contract.
    try testing.expectEqual(@as(?[]const u8, null), json.kindOf("{\"ki\\u006ed\":1}"));
    try testing.expectEqual(@as(?std.meta.Tag(Message), null), json.tagOf(Message, "{\"pi\\u006eg\":1}"));
    // Neither is anything that is not a one-key object.
    try testing.expectEqual(@as(?[]const u8, null), json.kindOf("[{\"kind\":1}]"));
    try testing.expectEqual(@as(?[]const u8, null), json.kindOf("null"));
    try testing.expectEqual(@as(?[]const u8, null), json.kindOf("42"));
    try testing.expectEqual(@as(?[]const u8, null), json.kindOf("\"kind\""));
    try testing.expectEqual(@as(?[]const u8, null), json.kindOf(""));
    try testing.expectEqual(@as(?[]const u8, null), json.kindOf("{\"unterminated"));
    try testing.expectEqual(@as(?[]const u8, null), json.kindOf("{\"kind\"}"));
    // An empty key is a key.
    try testing.expectEqualStrings("", json.kindOf("{\"\":1}").?);
}

test "a long stream costs what one line costs" {
    const line_count = 10_000;

    var input: std.Io.Writer.Allocating = .init(testing.allocator);
    defer input.deinit();
    var writer: jsonl.Writer(Event) = .init(&input.writer, .{});
    for (0..line_count) |i| {
        try writer.write(.{ .kind = "tick", .at = i, .tags = &.{"generated"} });
    }

    var source: std.Io.Reader = .fixed(input.written());
    var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{});
    defer reader.deinit();

    var seen: u64 = 0;
    while (try reader.next()) |line| : (seen += 1) {
        try testing.expectEqual(seen, line.value.at);
        try testing.expectEqualStrings("generated", line.value.tags[0]);
    }
    try testing.expectEqual(@as(u64, line_count), seen);
    try testing.expectEqual(@as(u64, line_count), reader.lines.number);

    // Bounded memory: both of the reader's buffers are sized by the longest
    // line, not by the number of lines. A line here is under 100 bytes.
    try testing.expect(reader.lines.line_buf.writer.buffer.len < 1024);
    try testing.expect(reader.arena.queryCapacity() < 64 * 1024);
}

test "parseLeaky and lines: the buffer already in memory" {
    const buffer =
        \\{"kind":"open"}
        \\{"kind":"close"}
    ;

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var count: usize = 0;
    var it = jsonl.lines(buffer);
    while (it.next()) |line| : (count += 1) {
        const event = try json.parseLeaky(Event, arena.allocator(), line.line, .{});
        try testing.expectEqual(line.number, count + 1);
        try testing.expect(event.kind.len > 0);
        // Nothing was copied: the field is a view into the original buffer.
        try testing.expect(within(event.kind, buffer));
    }
    try testing.expectEqual(@as(usize, 2), count);
}

test "parseOwned borrows nothing" {
    const line = "{\"kind\":\"open\"}";
    var event = try json.parseOwned(Event, testing.allocator, line, .{});
    defer event.deinit();
    try testing.expectEqualStrings("open", event.value.kind);
    try testing.expect(!within(event.value.kind, line));
}

test "large unsigned integers accept exponent notation" {
    const value = try json.parseLeaky(u128, testing.allocator, "2e38", .{});
    try testing.expectEqual(@as(u128, 200_000_000_000_000_000_000_000_000_000_000_000_000), value);

    var diagnostics: core.Diagnostics = .{};
    const diagnosed = try json.parseLeaky(u128, testing.allocator, "2e38", .{ .diagnostics = &diagnostics });
    try testing.expectEqual(value, diagnosed);
}

test "an empty stream is a stream" {
    var source: std.Io.Reader = .fixed("");
    var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{});
    defer reader.deinit();
    try testing.expectEqual(@as(?jsonl.Line(Event), null), try reader.next());
    try testing.expectEqual(@as(u64, 0), reader.lines.number);
}

test "a byte-order mark belongs to the file, not to its first line" {
    const input = "\xEF\xBB\xBF{\"kind\":\"first\"}\n{\"kind\":\"second\"}\n";

    var source: std.Io.Reader = .fixed(input);
    var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{});
    defer reader.deinit();

    const first = (try reader.next()).?;
    try testing.expectEqualStrings("first", first.value.kind);
    try testing.expectEqualStrings("{\"kind\":\"first\"}", first.line);
    try testing.expectEqual(@as(u64, 1), first.number);
    try testing.expectEqualStrings("second", (try reader.next()).?.value.kind);

    // With the option off, `std.json` is shown the mark and says so.
    var marked: std.Io.Reader = .fixed(input);
    var strict: jsonl.Reader(Event) = .init(testing.allocator, &marked, .{ .skip_bom = false });
    defer strict.deinit();
    try testing.expectError(error.MalformedLine, strict.next());

    // `lines` agrees with the reader about where the first line starts.
    var it = jsonl.lines(input);
    try testing.expectEqualStrings("{\"kind\":\"first\"}", it.next().?.line);
}

test "a control byte is a damaged line, named by number and offset" {
    const input = "{\"kind\":\"first\"}\n{\"kind\":\"se\x00cond\"}\n{\"kind\":\"third\"}\n";

    var source: std.Io.Reader = .fixed(input);
    var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{});
    defer reader.deinit();

    try testing.expectEqualStrings("first", (try reader.next()).?.value.kind);
    try testing.expectError(error.ControlByte, reader.next());
    try testing.expectEqual(@as(u64, 2), reader.lines.fault.line);
    try testing.expectEqual(@as(?usize, 11), reader.lines.fault.offset);
    // It never reached `std.json`, so there is nothing of `std.json`'s to say.
    try testing.expectEqual(@as(?core.DecodeError, null), reader.lines.fault.err);
    // And the stream is where it was: the next line is the next line.
    const third = (try reader.next()).?;
    try testing.expectEqualStrings("third", third.value.kind);
    try testing.expectEqual(@as(u64, 3), third.number);

    // Skipping treats it the way it treats any other line it cannot use.
    var skipping: std.Io.Reader = .fixed(input);
    var skipper: jsonl.Reader(Event) = .init(testing.allocator, &skipping, .{ .on_malformed = .skip });
    defer skipper.deinit();
    try testing.expectEqualStrings("first", (try skipper.next()).?.value.kind);
    try testing.expectEqualStrings("third", (try skipper.next()).?.value.kind);

    // With the scan off the line is still refused, but by `std.json`, which
    // has no idea what it was looking at.
    var raw: std.Io.Reader = .fixed(input);
    var tolerant: jsonl.Reader(Event) = .init(testing.allocator, &raw, .{ .reject_control_bytes = false });
    defer tolerant.deinit();
    _ = try tolerant.next();
    try testing.expectError(error.MalformedLine, tolerant.next());
    try testing.expectEqual(error.SyntaxError, tolerant.lines.fault.err.?);

    // A tab is whitespace to JSON, so it is not damage.
    var tabbed: std.Io.Reader = .fixed("{\"kind\":\t\"fine\"}\n");
    var tabs: jsonl.Reader(Event) = .init(testing.allocator, &tabbed, .{});
    defer tabs.deinit();
    try testing.expectEqualStrings("fine", (try tabs.next()).?.value.kind);
}

test "pretty: a record written over several lines is read back as one" {
    const events = [_]Event{
        .{ .kind = "open", .at = 1, .tags = &.{ "io", "file" } },
        .{ .kind = "close", .at = 2, .span = .{ .id = 7, .parent = 7 } },
    };

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var writer: jsonl.Writer(Event) = .init(&out.writer, .{ .format = .pretty });
    try writer.writeAll(&events);

    // It really is more than one line per record.
    try testing.expect(std.mem.count(u8, out.written(), "\n") > events.len);

    var source: std.Io.Reader = .fixed(out.written());
    var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{ .format = .pretty });
    defer reader.deinit();

    const first = (try reader.next()).?;
    try testing.expectEqualStrings("open", first.value.kind);
    // The record's number is the number of the line it started on.
    try testing.expectEqual(@as(u64, 1), first.number);
    // And its bytes are the whole record, newlines and all.
    try testing.expect(std.mem.findScalar(u8, first.line, '\n') != null);

    const second = (try reader.next()).?;
    try testing.expectEqualStrings("close", second.value.kind);
    try testing.expectEqual(@as(u32, 7), second.value.span.id);
    try testing.expectEqual(@as(?jsonl.Line(Event), null), try reader.next());

    // A `.pretty` reader reads a minified stream too: a record that parses on
    // its first line never asks for a second.
    var minified: std.Io.Writer.Allocating = .init(testing.allocator);
    defer minified.deinit();
    var plain: jsonl.Writer(Event) = .init(&minified.writer, .{});
    try plain.writeAll(&events);

    var flat: std.Io.Reader = .fixed(minified.written());
    var tolerant: jsonl.Reader(Event) = .init(testing.allocator, &flat, .{ .format = .pretty });
    defer tolerant.deinit();
    try testing.expectEqual(@as(u64, 1), (try tolerant.next()).?.number);
    try testing.expectEqual(@as(u64, 2), (try tolerant.next()).?.number);
    try testing.expectEqual(@as(?jsonl.Line(Event), null), try tolerant.next());
}

test "pretty: a record is parsed once its value ends, not once per line" {
    const work = work_module;
    var parses: [2]usize = undefined;
    for ([_]usize{ 16, 512 }, &parses) |n, *parsed| {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try out.writer.writeAll("{\n  \"kind\": \"wide\",\n  \"tags\": [\n");
        for (0..n) |i| try out.writer.print("    \"t{d}\"{s}\n", .{ i, if (i + 1 < n) "," else "" });
        try out.writer.writeAll("  ]\n}\n{\"kind\": \"after\"}\n");
        const record_len = std.mem.find(u8, out.written(), "\n}\n").? + 2;

        var source: std.Io.Reader = .fixed(out.written());
        var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{ .format = .pretty });
        defer reader.deinit();
        var counts: work.Counts = .{};
        work.observe(&counts);
        defer work.observe(null);
        const wide = (try reader.next()).?;
        try testing.expectEqual(n, wide.value.tags.len);
        try testing.expectEqual(@as(u64, 1), wide.number);
        try testing.expectEqual(record_len, wide.line.len);
        parsed.* = counts.parses;
        // Every byte is looked at a bounded number of times: framed, checked
        // for control bytes, followed to where its value ends, and parsed.
        try testing.expect(counts.scan_bytes <= 3 * record_len);
        const after = (try reader.next()).?;
        try testing.expectEqualStrings("after", after.value.kind);
        try testing.expectEqual(@as(u64, n + 6), after.number);
    }
    // The count does not grow with the record's lines.
    try testing.expectEqual(parses[0], parses[1]);
    try testing.expect(parses[1] <= 4);
}

test "a short record maps no memory to be read" {
    const work = work_module;
    const records = 1000;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    for (0..records) |_| try text.appendSlice(testing.allocator, "{\"kind\": \"a\\tb\", \"tags\": [\"x\", \"y\"]}\n");
    var source: std.Io.Reader = .fixed(text.items);
    var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{});
    defer reader.deinit();
    var counts: work.Counts = .{};
    work.observe(&counts);
    defer work.observe(null);
    for (0..records) |_| {
        const record = (try reader.next()).?;
        try testing.expectEqualStrings("a\tb", record.value.kind);
        try testing.expectEqual(2, record.value.tags.len);
    }
    try testing.expectEqual(records, counts.parses);
    try testing.expectEqual(0, counts.regions);
}

test "pretty: a record whole in the buffer is parsed where it lies, once" {
    const work = work_module;
    const input = "{\n  \"kind\": \"open\",\n  \"tags\": [\n    \"a\"\n  ]\n}\n\n{\"kind\":\"flat\"}   \n{\n\"kind\": \"last\"}\n";
    var source: std.Io.Reader = .fixed(input);
    var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{ .format = .pretty });
    defer reader.deinit();
    var counts: work.Counts = .{};
    work.observe(&counts);
    defer work.observe(null);

    const open = (try reader.next()).?;
    try testing.expectEqualStrings("open", open.value.kind);
    // A view of the input, not a copy, and parsed by one call.
    try testing.expect(open.line.ptr == input.ptr);
    try testing.expectEqualStrings(input[0 .. std.mem.find(u8, input, "\n}\n").? + 2], open.line);
    try testing.expectEqual(@as(usize, 1), counts.parses);
    try testing.expectEqual(@as(u64, 1), open.number);
    try testing.expectEqual(@as(u64, 6), reader.lines.number);

    const flat = (try reader.next()).?;
    try testing.expectEqualStrings("flat", flat.value.kind);
    try testing.expectEqual(@as(u64, 8), flat.number);
    try testing.expectEqual(@as(u64, std.mem.find(u8, input, "{\"kind\":\"flat").?), flat.offset);

    const last = (try reader.next()).?;
    try testing.expectEqualStrings("last", last.value.kind);
    try testing.expectEqual(@as(u64, 9), last.number);
    try testing.expectEqual(@as(u64, 10), reader.lines.number);
    try testing.expectEqual(@as(?jsonl.Line(Event), null), try reader.next());
    try testing.expectEqual(@as(u64, input.len), reader.lines.consumed);
}

test "pretty: a record that is JSON but not a T is one malformed record" {
    const input =
        \\{
        \\  "kind": 7,
        \\  "at": 1
        \\}
        \\{"kind": "next"}
        \\
    ;
    var source: std.Io.Reader = .fixed(input);
    var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{
        .format = .pretty,
        .on_malformed = .skip,
    });
    defer reader.deinit();

    // Refused as the four lines its value takes, not on its second line with
    // the two after it read as records of their own.
    const next = (try reader.next()).?;
    try testing.expectEqualStrings("next", next.value.kind);
    try testing.expectEqual(@as(u64, 5), next.number);
    try testing.expectEqual(@as(u64, 1), reader.lines.skipped);
    try testing.expectEqual(@as(u64, 1), reader.lines.fault.line);
    try testing.expectEqual(error.UnexpectedType, reader.lines.fault.err.?);
}

test "pretty: a record that never finishes is one malformed record" {
    const input =
        \\{
        \\  "kind": "truncated",
    ;
    var source: std.Io.Reader = .fixed(input);
    var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{ .format = .pretty });
    defer reader.deinit();

    try testing.expectError(error.MalformedLine, reader.next());
    // Blamed on the line it began on, not the one it ran out on.
    try testing.expectEqual(@as(u64, 1), reader.lines.fault.line);
    try testing.expectEqual(error.SyntaxError, reader.lines.fault.err.?);
    try testing.expectEqual(@as(?jsonl.Line(Event), null), try reader.next());
}

test "pretty: a terminated prefix remains unfinished when a terminator is required" {
    const input =
        \\{
        \\  "kind": "waiting"
        \\
    ;
    var source: std.Io.Reader = .fixed(input);
    var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{
        .format = .pretty,
        .require_terminator = true,
    });
    defer reader.deinit();

    try testing.expectEqual(@as(?jsonl.Line(Event), null), try reader.next());
}

test "pretty: a control byte on a joined line is what the reader says it is" {
    // A record whose first line is only the start of a value, whose second
    // line carries a raw NUL, and a reader told to pass damage over. The
    // record is damaged, not unfinished, and the reader has to say the one
    // that is true: the byte, where it is, and no parse error.
    const input = "{\n\"kind\":\"a\x00\"}\n{\"kind\":\"b\"}\n";

    var source: std.Io.Reader = .fixed(input);
    var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{
        .format = .pretty,
        .on_malformed = .skip,
    });
    defer reader.deinit();

    const good = (try reader.next()).?;
    try testing.expectEqualStrings("b", good.value.kind);
    try testing.expectEqual(@as(u64, 3), good.number);

    try testing.expectEqual(@as(u64, 1), reader.lines.skipped);
    try testing.expectEqual(@as(u64, 1), reader.lines.fault.line);
    // Where in the joined record the byte is: past the `{`, past the `\n`
    // that joined the two, and nine bytes into the line that carried it.
    try testing.expectEqual(@as(?usize, 11), reader.lines.fault.offset);
    try testing.expectEqual(@as(?core.DecodeError, null), reader.lines.fault.err);
}

test "pretty: the bound is on the record, not on one of its lines" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var writer: jsonl.Writer(Event) = .init(&out.writer, .{ .format = .pretty });
    try writer.write(.{ .kind = "open", .at = 1, .tags = &.{ "a", "b", "c" } });
    try writer.write(.{ .kind = "after", .at = 2 });

    var source: std.Io.Reader = .fixed(out.written());
    var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{
        .format = .pretty,
        // Every physical line of the record fits; the record does not.
        .max_line_bytes = .fromRaw(24),
    });
    defer reader.deinit();
    try testing.expectError(error.LineTooLong, reader.next());
}

test "writeAll writes the batch and counts it" {
    const events = [_]Event{
        .{ .kind = "one", .at = 1 },
        .{ .kind = "two", .at = 2 },
        .{ .kind = "three", .at = 3 },
    };

    var batched: std.Io.Writer.Allocating = .init(testing.allocator);
    defer batched.deinit();
    var batch: jsonl.Writer(Event) = .init(&batched.writer, .{});
    try batch.writeAll(&events);

    var looped: std.Io.Writer.Allocating = .init(testing.allocator);
    defer looped.deinit();
    var loop: jsonl.Writer(Event) = .init(&looped.writer, .{});
    for (events) |event| try loop.write(event);

    // The same bytes and the same count: it is the loop, not another format.
    try testing.expectEqualStrings(looped.written(), batched.written());
    try testing.expectEqual(loop.count, batch.count);
    try testing.expectEqual(@as(u64, 3), batch.count);
}

/// A field whose codec gives up partway: after `pad` bytes of string when
/// `fail` is set.
pub const Partial = struct {
    fail: bool,
    pad: usize = 0,

    const xs: [8192]u8 = @splat('x');
    pub const Ok = struct {
        fail: bool,
        pub fn strandSerialize(self: Ok, access: anytype) @TypeOf(access.*).Error!void {
            if (self.fail) return error.CustomRejected;
            try access.write(true);
        }
    };
    const Shape = struct {
        pad: ?[]const u8,
        ok: Ok,
        pub const strand = .{ .fields = .{ .pad = .{ .omit = .null_value } } };
    };

    pub fn strandSerialize(self: Partial, access: anytype) @TypeOf(access.*).Error!void {
        try access.write(Shape{ .pad = if (self.pad == 0) null else xs[0..self.pad], .ok = .{ .fail = self.fail } });
    }
};
pub const WithPartial = struct { kind: []const u8, p: Partial };

test "a record that fails partway leaves nothing behind" {
    var out: std.Io.Writer.Allocating = try .initCapacity(testing.allocator, 256);
    defer out.deinit();
    for ([_]jsonl.Format{ .minified, .pretty }) |format| {
        out.clearRetainingCapacity();
        var log: jsonl.Writer(WithPartial) = .init(&out.writer, .{ .format = format });
        try testing.expectError(error.CustomRejected, log.write(.{ .kind = "a", .p = .{ .fail = true } }));
        try testing.expectEqual(@as(usize, 0), out.written().len);
        try log.write(.{ .kind = "b", .p = .{ .fail = false } });
        try testing.expectEqual(@as(u64, 1), log.count);
        if (format == .minified)
            try testing.expectEqualStrings("{\"kind\":\"b\",\"p\":{\"ok\":true}}\n", out.written());
    }
}

test "a record torn in the destination does not take the next one with it" {
    for ([_]jsonl.Format{ .minified, .pretty }) |format| for ([_]bool{ false, true }) |separated| {
        var out: std.Io.Writer.Allocating = try .initCapacity(testing.allocator, 16);
        defer out.deinit();
        var log: jsonl.Writer(WithPartial) = .init(&out.writer, .{ .format = format, .record_separator = separated });
        // Longer than the destination's buffer, so its head is handed over
        // before it fails.
        try testing.expectError(error.CustomRejected, log.write(.{ .kind = "a", .p = .{ .fail = true, .pad = 4096 } }));
        try testing.expect(out.written().len > 0);
        try log.write(.{ .kind = "b", .p = .{ .fail = false } });

        var source: std.Io.Reader = .fixed(out.written());
        var reader: jsonl.Reader(struct { kind: []const u8 }) = .init(testing.allocator, &source, .{
            .parse = .{ .ignore_unknown_fields = true },
            .format = format,
            .record_separator = separated,
            .on_malformed = .skip,
        });
        defer reader.deinit();
        try testing.expectEqualStrings("b", (try reader.next()).?.value.kind);
        try testing.expect(try reader.next() == null);
        try testing.expectEqual(@as(u64, 1), reader.lines.skipped);
    };
}

test "write escapes every terminator that could break the framing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    // Every byte a line could be broken by, in a string field, plus the two
    // Unicode separators that some readers treat as line ends.
    const hostile = [_][]const u8{
        "\n",       "\r",            "\r\n", "\n\r",
        "a\nb\nc",  "\t",            "\x00", "\x1f",
        "\u{2028}", "\u{2029}",      "}\n{", "\\n",
        "\"\n\"",   "line\r\nbreak",
    };

    for (hostile) |raw| {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var writer: jsonl.Writer(Event) = .init(&out.writer, .{});
        try writer.write(.{ .kind = raw, .at = 1, .note = raw });

        // One record, one line: the only `\n` is the one the writer added.
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "\n"));
        try testing.expect(std.mem.endsWith(u8, out.written(), "\n"));
        // And no raw control byte survived into the line either.
        try testing.expectEqual(
            @as(?usize, null),
            json.indexOfControl(out.written()[0 .. out.written().len - 1]),
        );

        // Which means it reads back as what went in.
        var source: std.Io.Reader = .fixed(out.written());
        var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{});
        defer reader.deinit();
        const line = (try reader.next()).?;
        try testing.expectEqualStrings(raw, line.value.kind);
        try testing.expectEqualStrings(raw, line.value.note.?);
        try testing.expectEqual(@as(?jsonl.Line(Event), null), try reader.next());
    }
}

test "require_terminator: an unfinished last line is not a line" {
    const input = "{\"kind\":\"whole\"}\n{\"kind\":\"hal";

    var source: std.Io.Reader = .fixed(input);
    var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{ .require_terminator = true });
    defer reader.deinit();

    try testing.expectEqualStrings("whole", (try reader.next()).?.value.kind);
    try testing.expectEqual(@as(?jsonl.Line(Event), null), try reader.next());
    // The half-written line was not counted, so a follower can read it again.
    try testing.expectEqual(@as(u64, 1), reader.lines.number);

    // Without the option, the same bytes are a line, and a bad one.
    var again: std.Io.Reader = .fixed(input);
    var plain: jsonl.Reader(Event) = .init(testing.allocator, &again, .{});
    defer plain.deinit();
    _ = try plain.next();
    try testing.expectError(error.MalformedLine, plain.next());
    try testing.expectEqual(@as(u64, 2), plain.lines.number);
}

/// Every time an allocator was asked for memory it did not already hold:
/// an allocation, a remap, or a resize in place.
fn grown(counting: *const shakedown.alloc.Counting) u64 {
    return counting.allocations + counting.remaps + counting.resizes;
}

test "a long stream stops allocating once its buffers have grown" {
    const line_count = 20_000;

    var input: std.Io.Writer.Allocating = .init(testing.allocator);
    defer input.deinit();
    var writer: jsonl.Writer(Event) = .init(&input.writer, .{});
    for (0..line_count) |i| {
        try writer.write(.{ .kind = "tick", .at = i, .tags = &.{ "generated", "here" } });
    }

    var counting: shakedown.alloc.Counting = .init(testing.allocator);
    var source: std.Io.Reader = .fixed(input.written());
    var reader: jsonl.Reader(Event) = .init(counting.allocator(), &source, .{});
    defer reader.deinit();

    // The first thousand lines are where the line buffer and the arena reach
    // the size the longest line needs.
    var seen: usize = 0;
    while (seen < 1000) : (seen += 1) _ = (try reader.next()).?;
    const settled = grown(&counting);

    while (try reader.next()) |line| : (seen += 1) {
        try testing.expectEqual(seen, line.value.at);
    }
    try testing.expectEqual(@as(usize, line_count), seen);
    // Not one allocation for the other nineteen thousand lines: the line
    // buffer is reused and the arena is reset rather than freed.
    try testing.expectEqual(settled, grown(&counting));
}

test "a very large line is read without copying its strings" {
    const payload_len = 4 << 20;

    var input: std.Io.Writer.Allocating = .init(testing.allocator);
    defer input.deinit();
    try input.writer.writeAll("{\"kind\":\"");
    try input.writer.splatByteAll('x', payload_len);
    try input.writer.writeAll("\",\"at\":1}\n{\"kind\":\"after\"}\n");

    var source: std.Io.Reader = .fixed(input.written());
    var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{
        .max_line_bytes = .fromRaw(payload_len + 1024),
    });
    defer reader.deinit();

    const big = (try reader.next()).?;
    try testing.expectEqual(@as(usize, payload_len), big.value.kind.len);
    // Four megabytes that were never copied: the field is the line's bytes.
    try testing.expect(within(big.value.kind, big.line));
    // The arena holds nothing, because nothing needed unescaping.
    try testing.expect(reader.arena.queryCapacity() < 64 * 1024);

    try testing.expectEqualStrings("after", (try reader.next()).?.value.kind);
}

//=========================================================================
// Where a line was, and how many were lost. A line number says which line a
// person should look at; an offset says where a program should seek.
//=========================================================================

test "a line knows the byte offset it began at" {
    // A byte-order mark, CRLF, a blank line and a line with no terminator:
    // every one of them moves the offset without being a line of its own.
    const input =
        "\xEF\xBB\xBF" ++
        "{\"kind\":\"first\"}\r\n" ++
        "\n" ++
        "   \n" ++
        "{\"kind\":\"second\"}\n" ++
        "{\"kind\":\"third\"}";

    var source: std.Io.Reader = .fixed(input);
    var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{});
    defer reader.deinit();

    var seen: usize = 0;
    var first_offset: ?u64 = null;
    while (try reader.next()) |line| : (seen += 1) {
        if (first_offset == null) first_offset = line.offset;
        // The offset is the place a seek would have to land for the line to
        // be read again, so the bytes there are the line's own bytes.
        try testing.expectEqualStrings(line.line, input[@intCast(line.offset)..][0..line.line.len]);
        try testing.expectEqual(line.offset, reader.lines.offset);
    }
    try testing.expectEqual(@as(usize, 3), seen);
    // Three bytes of mark, then the first line: the mark belongs to the file.
    try testing.expectEqual(@as(?u64, 3), first_offset);
}

test "an offset names the line a reader refused" {
    const input =
        \\{"kind":"good"}
        \\not json at all
        \\{"kind":"after"}
        \\
    ;
    var source: std.Io.Reader = .fixed(input);
    var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{});
    defer reader.deinit();

    _ = (try reader.next()).?;
    try testing.expectError(error.MalformedLine, reader.next());
    try testing.expectEqual(@as(u64, 2), reader.lines.fault.line);
    try testing.expectEqualStrings(
        "not json at all",
        input[@intCast(reader.lines.offset)..][0.."not json at all".len],
    );

    // And an over-long line, which never reaches `std.json` at all.
    var long: std.Io.Reader = .fixed("{\"kind\":\"x\"}\n{\"kind\":\"" ++ @as([200]u8, @splat('y')) ++ "\"}\n{\"kind\":\"z\"}\n");
    var bounded: jsonl.Reader(Event) = .init(testing.allocator, &long, .{ .max_line_bytes = .fromRaw(64) });
    defer bounded.deinit();
    _ = (try bounded.next()).?;
    try testing.expectError(error.LineTooLong, bounded.next());
    try testing.expectEqual(@as(u64, 13), bounded.lines.offset);
    try testing.expectEqualStrings("z", (try bounded.next()).?.value.kind);
}

test "an offset is what turns a line number into a place to seek back to" {
    var input: std.Io.Writer.Allocating = .init(testing.allocator);
    defer input.deinit();
    var writer: jsonl.Writer(Event) = .init(&input.writer, .{});
    for (0..500) |i| try writer.write(.{ .kind = "tick", .at = i });

    // Read the whole stream once, remembering where every tenth line was.
    var offsets: std.ArrayList(u64) = .empty;
    defer offsets.deinit(testing.allocator);
    {
        var source: std.Io.Reader = .fixed(input.written());
        var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{});
        defer reader.deinit();
        while (try reader.next()) |line| {
            if (line.number % 10 == 0) try offsets.append(testing.allocator, line.offset);
        }
    }
    try testing.expectEqual(@as(usize, 50), offsets.items.len);

    // An index of fifty entries is enough to start a reader anywhere.
    for (offsets.items, 1..) |offset, tenth| {
        var source: std.Io.Reader = .fixed(input.written()[@intCast(offset)..]);
        var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{});
        defer reader.deinit();
        const line = (try reader.next()).?;
        try testing.expectEqual(@as(u64, tenth * 10 - 1), line.value.at);
        // A reader that starts at an offset counts from there.
        try testing.expectEqual(@as(u64, 0), line.offset);
    }
}

test "a reader resumed at an offset carries the line number with it" {
    var input: std.Io.Writer.Allocating = .init(testing.allocator);
    defer input.deinit();
    // A mark, so that the first line does not begin where the file does.
    try input.writer.writeAll("\xEF\xBB\xBF");
    var writer: jsonl.Writer(Event) = .init(&input.writer, .{});
    for (0..500) |i| try writer.write(.{ .kind = "tick", .at = i });

    // The index: every tenth line, as a place and as a number.
    const Mark = struct { offset: u64, number: u64, at: u64 };
    var index: std.ArrayList(Mark) = .empty;
    defer index.deinit(testing.allocator);
    {
        var source: std.Io.Reader = .fixed(input.written());
        var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{});
        defer reader.deinit();
        while (try reader.next()) |line| {
            if (line.number % 10 == 0) try index.append(testing.allocator, .{
                .offset = line.offset,
                .number = line.number,
                .at = line.value.at,
            });
        }
    }
    try testing.expectEqual(@as(usize, 50), index.items.len);

    // Reading back from an entry gives that line under its own number, at
    // its own offset, and every line after it under the next ones.
    for (index.items) |mark| {
        var source: std.Io.Reader = .fixed(input.written()[@intCast(mark.offset)..]);
        var reader: jsonl.Reader(Event) = .resumeAt(testing.allocator, &source, .{
            .offset = mark.offset,
            .lines_before = mark.number - 1,
        }, .{});
        defer reader.deinit();

        const first = (try reader.next()).?;
        try testing.expectEqual(mark.number, first.number);
        try testing.expectEqual(mark.offset, first.offset);
        try testing.expectEqual(mark.at, first.value.at);

        if (mark.number < 500) {
            const second = (try reader.next()).?;
            try testing.expectEqual(mark.number + 1, second.number);
            try testing.expectEqual(mark.at + 1, second.value.at);
            // The line after it is placed where it really is in the file.
            try testing.expectEqualStrings(
                second.line,
                input.written()[@intCast(second.offset)..][0..second.line.len],
            );
        }
    }

    // Resumed at the end, there is nothing left and the count still holds.
    var empty: std.Io.Reader = .fixed("");
    var done: jsonl.Reader(Event) = .resumeAt(testing.allocator, &empty, .{
        .offset = input.written().len,
        .lines_before = 500,
    }, .{});
    defer done.deinit();
    try testing.expectEqual(@as(?jsonl.Line(Event), null), try done.next());
    try testing.expectEqual(@as(u64, 500), done.lines.number);
}

test "a resumed reader does not eat three bytes looking for a mark" {
    // These three bytes are a byte-order mark, and they are also the middle
    // of a line: only a reader that began at offset 0 may drop them.
    const input = "{\"kind\":\"a\"}\n{\"kind\":\"\xEF\xBB\xBF\"}\n";
    const offset = std.mem.findScalar(u8, input, '\n').? + 1;

    var source: std.Io.Reader = .fixed(input[offset..]);
    var reader: jsonl.Reader(Event) = .resumeAt(testing.allocator, &source, .{
        .offset = offset,
        .lines_before = 1,
    }, .{});
    defer reader.deinit();

    const line = (try reader.next()).?;
    try testing.expectEqual(@as(u64, 2), line.number);
    try testing.expectEqual(offset, line.offset);
    try testing.expectEqualStrings("\xEF\xBB\xBF", line.value.kind);
}

test "skipped counts the lines a tolerant reader lost" {
    const input =
        \\{"kind":"one"}
        \\not json
        \\
        \\{"kind":"two"}
        \\{"kind":3}
        \\{"kind":"three"}
        \\
    ;
    var source: std.Io.Reader = .fixed(input);
    var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{ .on_malformed = .skip });
    defer reader.deinit();

    var seen: usize = 0;
    while (try reader.next()) |_| seen += 1;
    try testing.expectEqual(@as(usize, 3), seen);
    // Two lines were damaged; the blank one was not damage.
    try testing.expectEqual(@as(u64, 2), reader.lines.skipped);
    try testing.expectEqual(@as(u64, 6), reader.lines.number);

    // A control byte is counted the same way.
    var damaged: std.Io.Reader = .fixed("{\"kind\":\"a\x00\"}\n{\"kind\":\"b\"}\n");
    var tolerant: jsonl.Reader(Event) = .init(testing.allocator, &damaged, .{ .on_malformed = .skip });
    defer tolerant.deinit();
    try testing.expectEqualStrings("b", (try tolerant.next()).?.value.kind);
    try testing.expectEqual(@as(u64, 1), tolerant.lines.skipped);
}

//=========================================================================
// A key that appears twice, which is a thing other encoders write.
//=========================================================================

test "a repeated key is refused, kept first or kept last, as asked" {
    const line = "{\"kind\":\"first\",\"at\":1,\"kind\":\"second\"}\n";

    // Refused by default, whatever the type says.
    {
        var source: std.Io.Reader = .fixed(line);
        var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{});
        defer reader.deinit();
        try testing.expectError(error.MalformedLine, reader.next());
        try testing.expectEqual(error.DuplicateField, reader.lines.fault.err.?);
    }

    // A type that keeps one says which, and the reader lets it.
    inline for (.{ .{ .first, "first" }, .{ .last, "second" } }) |case| {
        const Keeping = struct {
            kind: []const u8,
            at: u64 = 0,
            pub const strand = .{ .duplicates = case[0] };
        };
        var source: std.Io.Reader = .fixed(line);
        var reader: jsonl.Reading(.{ .duplicates = .by_type }).Reader(Keeping) = .init(testing.allocator, &source, .{});
        defer reader.deinit();
        try testing.expectEqualStrings(case[1], (try reader.next()).?.value.kind);
    }
}

test "each reader of a Reading reads in its shape" {
    const line = "{\"kind\":\"first\",\"kind\":\"second\"}\n";
    const Keeping = struct {
        kind: []const u8,
        pub const strand = .{ .duplicates = .last };
    };
    const typed = jsonl.Reading(.{ .duplicates = .by_type });
    var fixture = try fixtures.Fixture.init(line, 64);
    defer fixture.deinit();

    var decoder: typed.Decoder(Keeping) = .init(testing.allocator, .{});
    defer decoder.deinit();
    try testing.expectEqualStrings("second", decoder.push(line).status.record.value.kind);

    var tail: typed.Tail(Keeping) = try .init(testing.allocator, &fixture.reader, .{});
    defer tail.deinit();
    try testing.expectEqualStrings("second", (try tail.prev()).?.value.kind);

    try fixture.reader.seekTo(0);
    var follower: typed.Follower(Keeping) = .init(testing.allocator, &fixture.reader, .{});
    defer follower.deinit(testing.io);
    try testing.expectEqualStrings("second", (try follower.next(testing.io)).value.kind);
}

//=========================================================================
// A record that says where it starts.
//=========================================================================

test "a separated stream says where every record begins" {
    const events = [_]Event{
        .{ .kind = "open", .at = 1 },
        .{ .kind = "retry", .at = 2, .level = .warn },
        .{ .kind = "close", .at = 3 },
    };

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var log: jsonl.Writer(Event) = .init(&out.writer, .{ .record_separator = true });
    try log.writeAll(&events);

    // One byte per record, in front of it, and the rest is the line it
    // would have been.
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, out.written(), &.{jsonl.separator}));
    try testing.expectEqual(@as(u8, 0x1e), out.written()[0]);
    try testing.expect(std.mem.startsWith(u8, out.written()[1..], "{\"kind\":\"open\""));

    var source: std.Io.Reader = .fixed(out.written());
    var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{
        .record_separator = true,
    });
    defer reader.deinit();

    for (events) |want| {
        const line = (try reader.next()).?;
        try testing.expectEqualStrings(want.kind, line.value.kind);
        // The line is the record and not the byte in front of it; the
        // offset is where the record begins, which is that byte.
        try testing.expectEqual(@as(u8, jsonl.separator), out.written()[@intCast(line.offset)]);
        try testing.expectEqualStrings(
            line.line,
            out.written()[@intCast(line.offset + 1)..][0..line.line.len],
        );
    }
    try testing.expectEqual(@as(?jsonl.Line(Event), null), try reader.next());
}

test "a torn record is what a separator makes visible" {
    // A line with the tail of a record on the front of it, which is what a
    // writer interrupted mid-record leaves behind, and a line with no
    // record on it at all.
    const input =
        "\x1e{\"kind\":\"first\"}\n" ++
        "\",\"at\":9}\x1e{\"kind\":\"second\"}\n" ++
        "nothing at all\n" ++
        "\x1e{\"kind\":\"third\"}\n";

    var source: std.Io.Reader = .fixed(input);
    var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{
        .record_separator = true,
    });
    defer reader.deinit();

    try testing.expectEqualStrings("first", (try reader.next()).?.value.kind);

    // The tail of the torn record is dropped and the record after it is
    // read: that is the whole of what the separator buys.
    const second = (try reader.next()).?;
    try testing.expectEqualStrings("second", second.value.kind);
    try testing.expectEqual(@as(u8, jsonl.separator), input[@intCast(second.offset)]);

    // And a line carrying no record is not a malformed record: it is a line
    // with nothing on it that this reader was promised.
    try testing.expectError(error.MissingSeparator, reader.next());
    try testing.expectEqual(@as(u64, 3), reader.lines.fault.line);
    try testing.expectEqual(@as(?core.DecodeError, null), reader.lines.fault.err);

    // The stream is not lost: the next line is read as usual.
    try testing.expectEqualStrings("third", (try reader.next()).?.value.kind);
    try testing.expectEqual(@as(?jsonl.Line(Event), null), try reader.next());
}

test "a torn record followed by a whole one on its line loses only itself" {
    // A writer died inside its record, and the next writer's record follows
    // on the same physical line: every separator starts a record.
    const input =
        "\x1e{\"kind\":\"a\"}\n" ++
        "\x1e{\"kind\":\"to\x1e{\"kind\":\"b\"}\n" ++
        "\x1e{\"kind\":\"c\"}\n";
    for ([_]@FieldType(jsonl.LineReader.Options, "on_malformed"){ .skip, .fail }) |policy| {
        for ([_]bool{ false, true }) |streamed| {
            var buffer: [5]u8 = undefined;
            var chunked: fixtures.Chunked = .init(input, &buffer, 2);
            var fixed: std.Io.Reader = .fixed(input);
            var reader: jsonl.Reader(Event) = .init(testing.allocator, if (streamed) &chunked.interface else &fixed, .{
                .record_separator = true,
                .on_malformed = policy,
                .max_line_bytes = .fromRaw(16),
            });
            defer reader.deinit();

            try testing.expectEqualStrings("a", (try reader.next()).?.value.kind);
            const b = (try reader.next()).?;
            try testing.expectEqualStrings("b", b.value.kind);
            try testing.expectEqual(@as(u64, 2), b.number);
            try testing.expectEqual(@as(u64, std.mem.findScalarLast(u8, input[0..40], jsonl.separator).?), b.offset);
            try testing.expectEqual(@as(u64, 1), reader.lines.skipped);
            try testing.expectEqual(@as(u64, 2), reader.lines.fault.line);
            try testing.expectEqualStrings("c", (try reader.next()).?.value.kind);
            try testing.expectEqual(@as(?jsonl.Line(Event), null), try reader.next());
        }
    }
}

test "a torn record longer than the bound does not refuse the record after it" {
    const input = "\x1e{\"kind\":\"" ++ @as([100]u8, @splat('x')) ++ "\x1e\x1e{\"kind\":\"b\"}\n";
    for ([_]bool{ false, true }) |streamed| {
        var buffer: [7]u8 = undefined;
        var chunked: fixtures.Chunked = .init(input, &buffer, 3);
        var fixed: std.Io.Reader = .fixed(input);
        var lines: jsonl.LineReader = .init(testing.allocator, if (streamed) &chunked.interface else &fixed, .{
            .record_separator = true,
            .max_line_bytes = .fromRaw(16),
        });
        defer lines.deinit();
        const b = (try lines.next()).?;
        try testing.expectEqualStrings("{\"kind\":\"b\"}", b.line);
        try testing.expectEqual(@as(u64, 1), b.number);
        try testing.expectEqual(@as(u64, input.len - "\x1e{\"kind\":\"b\"}\n".len), b.offset);
        // The long record and the empty one between the two separators.
        try testing.expectEqual(@as(u64, 2), lines.skipped);
        try testing.expectEqual(@as(?jsonl.RawLine, null), try lines.next());
    }
}

test "a separator ends a pretty record that is not finished, and begins the next" {
    const cases = [_]struct { input: []const u8, number: u64 }{
        // Torn at the end of a line, and in the middle of one.
        .{ .input = "\x1e{\n  \"kind\": \"a\",\n\x1e{\n  \"kind\": \"b\"\n}\n", .number = 3 },
        .{ .input = "\x1e{\n  \"ki\x1e{\n  \"kind\": \"b\"\n}\n", .number = 2 },
    };
    for (cases) |case| for ([_]@FieldType(jsonl.LineReader.Options, "on_malformed"){ .skip, .fail }) |policy| {
        for ([_]bool{ false, true }) |streamed| {
            var buffer: [5]u8 = undefined;
            var chunked: fixtures.Chunked = .init(case.input, &buffer, 2);
            var fixed: std.Io.Reader = .fixed(case.input);
            var reader: jsonl.Reader(Event) = .init(testing.allocator, if (streamed) &chunked.interface else &fixed, .{
                .format = .pretty,
                .record_separator = true,
                .on_malformed = policy,
            });
            defer reader.deinit();
            const b = (try reader.next()).?;
            try testing.expectEqualStrings("b", b.value.kind);
            try testing.expectEqualStrings("{\n  \"kind\": \"b\"\n}", b.line);
            try testing.expectEqual(case.number, b.number);
            try testing.expectEqual(@as(u64, std.mem.findScalarLast(u8, case.input, jsonl.separator).?), b.offset);
            try testing.expectEqual(@as(u64, 1), reader.lines.skipped);
            try testing.expectEqual(@as(u64, 1), reader.lines.fault.line);
            try testing.expectEqual(@as(?jsonl.Line(Event), null), try reader.next());
            try testing.expectEqual(@as(u64, 1), reader.lines.skipped);
        }
    };
}

test "a separator ends a pretty record refused as too long" {
    const input = "\x1e{\n  \"kind\": \"" ++ @as([100]u8, @splat('x')) ++ "\x1e{\"kind\":\"b\"}\r\n";
    for ([_]bool{ false, true }) |streamed| {
        var buffer: [7]u8 = undefined;
        var chunked: fixtures.Chunked = .init(input, &buffer, 3);
        var fixed: std.Io.Reader = .fixed(input);
        var reader: jsonl.Reader(Event) = .init(testing.allocator, if (streamed) &chunked.interface else &fixed, .{
            .format = .pretty,
            .record_separator = true,
            .max_line_bytes = .fromRaw(16),
        });
        defer reader.deinit();
        try testing.expectError(error.LineTooLong, reader.next());
        try testing.expectEqual(@as(u64, 0), reader.lines.offset);
        try testing.expectEqual(@as(u64, 1), reader.lines.fault.line);
        const b = (try reader.next()).?;
        try testing.expectEqualStrings("b", b.value.kind);
        try testing.expectEqual(@as(u64, 2), b.number);
        try testing.expectEqual(@as(?jsonl.Line(Event), null), try reader.next());
    }
}

test "a pretty separated record is the same lines however they arrive" {
    const input = "\x1e{\r\n\"kind\":\"a\"\r\n}\r\n";
    for ([_]bool{ false, true }) |streamed| {
        var buffer: [5]u8 = undefined;
        var chunked: fixtures.Chunked = .init(input, &buffer, 2);
        var fixed: std.Io.Reader = .fixed(input);
        var reader: jsonl.Reader(Event) = .init(testing.allocator, if (streamed) &chunked.interface else &fixed, .{
            .format = .pretty,
            .record_separator = true,
        });
        defer reader.deinit();
        try testing.expectEqualStrings("{\n\"kind\":\"a\"\n}", (try reader.next()).?.line);
        try testing.expectEqual(@as(?jsonl.Line(Event), null), try reader.next());
    }
}

test "a pretty separated record is held to its bound, its last carriage return aside" {
    const record = "{\n\"kind\":\"a\"\n}";
    for ([_][]const u8{ "\n", "\r\n", "" }) |end| for ([_]usize{ record.len, record.len - 1 }) |bound| {
        const input = try std.mem.concat(testing.allocator, u8, &.{ "\x1e", record, end });
        defer testing.allocator.free(input);
        var source: std.Io.Reader = .fixed(input);
        var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{
            .format = .pretty,
            .record_separator = true,
            .max_line_bytes = .fromRaw(bound),
        });
        defer reader.deinit();
        if (bound == record.len) {
            const line = (try reader.next()).?;
            try testing.expectEqualStrings(record, line.line);
            try testing.expectEqual(@as(u64, 3), reader.lines.number);
        } else try testing.expectError(error.LineTooLong, reader.next());
        try testing.expectEqual(@as(?jsonl.Line(Event), null), try reader.next());
    };
}

test "a line refused as too long says how many of a named byte it held" {
    const long = "x\"" ++ @as([40]u8, @splat('y')) ++ "\"z\"";
    for ([_]bool{ false, true }) |streamed| for ([_]bool{ false, true }) |separated| {
        const input: []const u8 = if (separated) "\x1e\"\x1e" ++ long ++ "\n\x1ea\n" else long ++ "\na\n";
        var buffer: [7]u8 = undefined;
        var chunked: fixtures.Chunked = .init(input, &buffer, 3);
        var fixed: std.Io.Reader = .fixed(input);
        var lines: jsonl.LineReader = .init(testing.allocator, if (streamed) &chunked.interface else &fixed, .{
            .record_separator = separated,
            .max_line_bytes = .fromRaw(16),
            .oversized_count = '"',
        });
        defer lines.deinit();
        try testing.expectError(error.LineTooLong, lines.next());
        try testing.expectEqual(@as(u64, 3), lines.oversizedCount());
        try testing.expectEqualStrings("a", (try lines.next()).?.line);
        try testing.expectEqual(@as(?jsonl.RawLine, null), try lines.next());
    };
}

test "a line refused as too long says what an escape took, what it began with and whether it ended in one" {
    // Two of the four quotes are escaped, and the escape at the end is not.
    const long = "#\"\\\"" ++ @as([40]u8, @splat('y')) ++ "\\\\\"\\\"\\";
    for ([_]bool{ false, true }) |streamed| for ([_]bool{ false, true }) |separated| {
        const input: []const u8 = if (separated) "\x1e" ++ long ++ "\n\x1e" ++ @as([20]u8, @splat('z')) ++ "\n" else long ++ "\n" ++ @as([20]u8, @splat('z')) ++ "\n";
        var buffer: [7]u8 = undefined;
        var chunked: fixtures.Chunked = .init(input, &buffer, 3);
        var fixed: std.Io.Reader = .fixed(input);
        var lines: jsonl.LineReader = .init(testing.allocator, if (streamed) &chunked.interface else &fixed, .{
            .record_separator = separated,
            .max_line_bytes = .fromRaw(16),
            .oversized_count = '"',
            .oversized_escape = '\\',
        });
        defer lines.deinit();
        try testing.expectEqual(@as(?u8, null), lines.oversizedFirst());
        try testing.expectError(error.LineTooLong, lines.next());
        try testing.expectEqual(@as(u64, 2), lines.oversizedCount());
        try testing.expectEqual(@as(?u8, '#'), lines.oversizedFirst());
        try testing.expect(lines.oversizedEscaped());
        // Each line is told of on its own.
        try testing.expectError(error.LineTooLong, lines.next());
        try testing.expectEqual(@as(u64, 0), lines.oversizedCount());
        try testing.expectEqual(@as(?u8, 'z'), lines.oversizedFirst());
        try testing.expect(!lines.oversizedEscaped());
    };
}

test "a torn prefix does not count against a separated record's bound" {
    var input: std.Io.Writer.Allocating = .init(testing.allocator);
    defer input.deinit();
    try input.writer.splatByteAll('x', 1024);
    try input.writer.writeAll("\x1e{}\n");

    {
        var source: std.Io.Reader = .fixed(input.written());
        var reader: jsonl.Reader(json.Value) = .init(testing.allocator, &source, .{
            .record_separator = true,
            .max_line_bytes = .fromRaw(2),
        });
        defer reader.deinit();
        try testing.expect((try reader.next()).?.value == .object);
    }

    var buffer: [7]u8 = undefined;
    var chunked: fixtures.Chunked = .init(input.written(), &buffer, 3);
    var streamed: jsonl.Reader(json.Value) = .init(testing.allocator, &chunked.interface, .{
        .record_separator = true,
        .max_line_bytes = .fromRaw(2),
    });
    defer streamed.deinit();
    try testing.expect((try streamed.next()).?.value == .object);
}

test "a separated framing failure keeps the record start" {
    const input = "\x1e{}\ntorn\x1e0123456789\n\x1e{}\n";
    for ([_]bool{ false, true }) |streamed| {
        var buffer: [3]u8 = undefined;
        var chunked: fixtures.Chunked = .init(input, &buffer, 1);
        var fixed: std.Io.Reader = .fixed(input);
        var lines: jsonl.LineReader = .init(testing.allocator, if (streamed) &chunked.interface else &fixed, .{
            .record_separator = true,
            .max_line_bytes = .fromRaw(2),
        });
        defer lines.deinit();
        try testing.expectEqualStrings("{}", (try lines.next()).?.line);
        try testing.expectError(error.LineTooLong, lines.next());
        try testing.expectEqual(@as(u64, 8), lines.offset);
        try testing.expectEqual(@as(u64, 8), lines.recordStart().offset);
        try testing.expectEqual(@as(u64, 1), lines.recordStart().lines_before);
        const next = (try lines.next()).?;
        try testing.expectEqualStrings("{}", next.line);
        try testing.expectEqual(@as(u64, 3), next.number);
        try testing.expectEqual(@as(u64, 20), next.offset);
    }
}

test "a stream shorter than a byte-order mark is read as the lines it holds" {
    const cases = [_]struct { input: []const u8, lines: u64 }{
        .{ .input = "\n", .lines = 1 },
        .{ .input = "\n\n", .lines = 2 },
        .{ .input = "\r\n", .lines = 1 },
        .{ .input = " \n", .lines = 1 },
    };
    for (cases) |case| for ([_]bool{ false, true }) |separated| {
        var source: std.Io.Reader = .fixed(case.input);
        var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{ .record_separator = separated });
        defer reader.deinit();
        try testing.expectEqual(@as(?jsonl.Line(Event), null), try reader.next());
        try testing.expectEqual(case.lines, reader.lines.number);
        try testing.expectEqual(@as(u64, 0), reader.lines.skipped);
    };

    // A buffer that a mark does not fit in makes no difference either.
    for ([_][]const u8{ "", "\xEF\xBB\xBF" }) |mark| for ([_]usize{ 1, 2, 3 }) |room| {
        const input = try std.mem.concat(testing.allocator, u8, &.{ mark, "\r\n{\"kind\":\"a\"}\n" });
        defer testing.allocator.free(input);
        var buffer: [3]u8 = undefined;
        var chunked: fixtures.Chunked = .init(input, buffer[0..room], 1);
        var reader: jsonl.Reader(Event) = .init(testing.allocator, &chunked.interface, .{});
        defer reader.deinit();
        const line = (try reader.next()).?;
        try testing.expectEqualStrings("a", line.value.kind);
        try testing.expectEqual(@as(u64, 2), line.number);
        try testing.expectEqual(@as(u64, mark.len + 2), line.offset);
        try testing.expectEqual(@as(?jsonl.Line(Event), null), try reader.next());
    };

    // The front of a mark that is not finished is the first line's own.
    var buffer: [1]u8 = undefined;
    var chunked: fixtures.Chunked = .init("\xEF\xBB\n", &buffer, 1);
    var lines: jsonl.LineReader = .init(testing.allocator, &chunked.interface, .{});
    defer lines.deinit();
    const line = (try lines.next()).?;
    try testing.expectEqualStrings("\xEF\xBB", line.line);
    try testing.expectEqual(@as(u64, 0), line.offset);
}

test "a separator is a decision both ends make" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var log: jsonl.Writer(Event) = .init(&out.writer, .{ .record_separator = true });
    try log.write(.{ .kind = "open", .at = 1 });

    // To a reader that was not told, the separator is a raw control byte,
    // which is what it is.
    var source: std.Io.Reader = .fixed(out.written());
    var plain: jsonl.Reader(Event) = .init(testing.allocator, &source, .{});
    defer plain.deinit();
    try testing.expectError(error.ControlByte, plain.next());
    try testing.expectEqual(@as(?usize, 0), plain.lines.fault.offset);

    // And a stream with no separators on it is nothing but torn records to
    // a reader that was told there would be.
    var unseparated: std.Io.Reader = .fixed("{\"kind\":\"open\"}\n");
    var expectant: jsonl.Reader(Event) = .init(testing.allocator, &unseparated, .{
        .record_separator = true,
    });
    defer expectant.deinit();
    try testing.expectError(error.MissingSeparator, expectant.next());
}

//=========================================================================
// The bound on what a writer will emit, which is the reader's bound seen
// from the other end.
//=========================================================================

test "a writer can be held to the bound its readers are held to" {
    const bound = 64;
    const small: Event = .{ .kind = "open", .at = 1 };
    const large: Event = .{ .kind = &@as([bound]u8, @splat('x')), .at = 2 };

    // With no bound, a writer will happily emit a record no reader with the
    // matching bound will read back.
    {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var log: jsonl.Writer(Event) = .init(&out.writer, .{});
        try log.write(large);

        var source: std.Io.Reader = .fixed(out.written());
        var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{
            .max_line_bytes = .fromRaw(bound),
        });
        defer reader.deinit();
        try testing.expectError(error.LineTooLong, reader.next());
    }

    // With one, the record is refused where it is written, and none of it
    // is written: the log is left where the record before it left it.
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var log: jsonl.Writer(Event) = .init(&out.writer, .{
        .bound = .{ .gpa = testing.allocator, .max_line_bytes = .fromRaw(bound) },
    });
    defer log.deinit();

    try log.write(small);
    const after_small = out.written().len;
    try testing.expect(after_small <= bound + 1);

    try testing.expectError(error.LineTooLong, log.write(large));
    try testing.expectEqual(after_small, out.written().len);
    try testing.expectEqual(@as(u64, 1), log.count);

    // And the writer is still a writer: the record after the refused one
    // goes on the end as if nothing had happened.
    try log.write(.{ .kind = "close", .at = 3 });
    try testing.expectEqual(@as(u64, 2), log.count);

    var source: std.Io.Reader = .fixed(out.written());
    var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{ .max_line_bytes = .fromRaw(bound) });
    defer reader.deinit();
    try testing.expectEqualStrings("open", (try reader.next()).?.value.kind);
    try testing.expectEqualStrings("close", (try reader.next()).?.value.kind);
    try testing.expectEqual(@as(?jsonl.Line(Event), null), try reader.next());
}

test "the bound is on the record, whatever shape it is written in" {
    // A record indented over several lines is longer than the same record
    // minified, and the bound is on the bytes either way.
    const event: Event = .{ .kind = "open", .at = 1, .tags = &.{ "a", "b" } };

    var minified: std.Io.Writer.Allocating = .init(testing.allocator);
    defer minified.deinit();
    var lean: jsonl.Writer(Event) = .init(&minified.writer, .{ .bound = .{ .gpa = testing.allocator } });
    defer lean.deinit();
    try lean.write(event);

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var wide: jsonl.Writer(Event) = .init(&out.writer, .{
        .bound = .{ .gpa = testing.allocator, .max_line_bytes = .fromRaw(minified.written().len) },
        .format = .pretty,
    });
    defer wide.deinit();
    try testing.expectError(error.LineTooLong, wide.write(event));
    try testing.expectEqual(@as(usize, 0), out.written().len);
}

//=========================================================================
// How a record spells its fields.
//=========================================================================

test "quoted Zig field names use JSON escaping" {
    const Odd = struct { @"quote\"slash\\é": u8 };
    const value: Odd = .{ .@"quote\"slash\\é" = 7 };

    var actual: std.Io.Writer.Allocating = .init(testing.allocator);
    defer actual.deinit();
    var writer: jsonl.Writer(Odd) = .init(&actual.writer, .{});
    try writer.write(value);
    try testing.expectEqualStrings("{\"quote\\\"slash\\\\é\":7}\n", actual.written());

    var source: std.Io.Reader = .fixed(actual.written());
    var reader: jsonl.Reader(Odd) = .init(testing.allocator, &source, .{});
    defer reader.deinit();
    try testing.expectEqual(@as(u8, 7), (try reader.next()).?.value.@"quote\"slash\\é");
}

test "a null optional is written as null unless its field leaves it out" {
    const Full = struct { kind: []const u8, note: ?[]const u8 = null };

    var left_out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer left_out.deinit();
    var lean: jsonl.Writer(Event) = .init(&left_out.writer, .{});
    try lean.write(.{ .kind = "open", .at = 1 });
    try testing.expectEqual(@as(?usize, null), std.mem.find(u8, left_out.written(), "note"));

    var written_out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer written_out.deinit();
    var full: jsonl.Writer(Full) = .init(&written_out.writer, .{});
    try full.write(.{ .kind = "open" });
    try testing.expectEqualStrings("{\"kind\":\"open\",\"note\":null}\n", written_out.written());

    // A reader that defaults its missing fields reads both as the same
    // value.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ left_out.written(), written_out.written() }) |bytes| {
        var parsed = try readAll(Event, arena.allocator(), bytes, .{ .parse = .{ .ignore_unknown_fields = true } });
        defer parsed.deinit(testing.allocator);
        try testing.expectEqual(@as(?[]const u8, null), parsed.items[0].note);
        try testing.expectEqualStrings("open", parsed.items[0].kind);
    }
}

test "null tuple elements keep their positions" {
    const Pair = struct { ?u8, u8 };
    const pair: Pair = .{ null, 1 };

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var writer: jsonl.Writer(Pair) = .init(&out.writer, .{});
    try writer.write(pair);
    try testing.expectEqualStrings("[null,1]\n", out.written());

    var source: std.Io.Reader = .fixed(out.written());
    var reader: jsonl.Reader(Pair) = .init(testing.allocator, &source, .{});
    defer reader.deinit();
    const decoded = (try reader.next()).?.value;
    try testing.expectEqual(@as(?u8, null), decoded[0]);
    try testing.expectEqual(@as(u8, 1), decoded[1]);
}

//=========================================================================
// Flushing, which is a decision about durability rather than about bytes.
//=========================================================================

/// A writer that counts the drains it is asked for and keeps what it was
/// given, so that a flush is observable.
const Draining = struct {
    interface: std.Io.Writer,
    flushes: usize = 0,
    written: std.ArrayList(u8) = .empty,

    fn init(buffer: []u8) Draining {
        return .{ .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer, .end = 0 } };
    }

    fn deinit(self: *Draining) void {
        self.written.deinit(testing.allocator);
        self.* = undefined;
    }

    fn drain(io_writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Draining = @alignCast(@fieldParentPtr("interface", io_writer));
        self.flushes += 1;
        self.written.appendSlice(testing.allocator, io_writer.buffered()) catch return error.WriteFailed;
        io_writer.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            self.written.appendSlice(testing.allocator, bytes) catch return error.WriteFailed;
            n += bytes.len;
        }
        for (0..splat) |_| {
            self.written.appendSlice(testing.allocator, data[data.len - 1]) catch return error.WriteFailed;
            n += data[data.len - 1].len;
        }
        return n;
    }
};

test "a flush policy is how often the destination is asked to drain" {
    const events = [_]Event{
        .{ .kind = "one", .at = 1 },
        .{ .kind = "two", .at = 2 },
        .{ .kind = "three", .at = 3 },
    };

    for ([_]struct { @FieldType(jsonl.Writer(Event).Options, "flush"), usize }{
        .{ .never, 0 },
        .{ .per_record, 3 },
        .{ .per_batch, 1 },
    }) |case| {
        var buffer: [4096]u8 = undefined;
        var sink: Draining = .init(&buffer);
        defer sink.deinit();

        var log: jsonl.Writer(Event) = .init(&sink.interface, .{ .flush = case[0] });
        try log.writeAll(&events);
        try testing.expectEqual(case[1], sink.flushes);

        // Whatever the policy, the bytes are the same bytes once drained.
        try sink.interface.flush();
        try testing.expectEqual(@as(usize, 3), std.mem.count(u8, sink.written.items, "\n"));
        try testing.expect(std.mem.startsWith(u8, sink.written.items, "{\"kind\":\"one\""));
    }
}

//=========================================================================
// Syncing, which is the other half of that decision: a flush survives the
// process, and only a sync survives the machine.
//=========================================================================

test "a count is how often a stream of records drains" {
    const events = [_]Event{
        .{ .kind = "one", .at = 1 },   .{ .kind = "two", .at = 2 },
        .{ .kind = "three", .at = 3 }, .{ .kind = "four", .at = 4 },
        .{ .kind = "five", .at = 5 },  .{ .kind = "six", .at = 6 },
        .{ .kind = "seven", .at = 7 },
    };

    var buffer: [4096]u8 = undefined;
    var sink: Draining = .init(&buffer);
    defer sink.deinit();

    // Three at a time, whether they arrive one at a time or in a batch: the
    // third and the sixth records drain, and the seventh is still in the
    // buffer afterwards.
    var log: jsonl.Writer(Event) = .init(&sink.interface, .{ .flush = .{ .per_records = 3 } });
    try log.write(events[0]);
    try log.write(events[1]);
    try testing.expectEqual(@as(usize, 0), sink.flushes);
    try log.write(events[2]);
    try testing.expectEqual(@as(usize, 1), sink.flushes);

    try log.writeAll(events[3..]);
    try testing.expectEqual(@as(usize, 2), sink.flushes);
    try testing.expectEqual(@as(u64, 7), log.count);

    // And the drains were drains: what they wrote is the records, in order.
    try log.flush();
    try testing.expectEqual(@as(usize, 7), std.mem.count(u8, sink.written.items, "\n"));
    try testing.expect(std.mem.startsWith(u8, sink.written.items, "{\"kind\":\"one\""));
}

test "a count is how often a stream of records reaches the disk" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(testing.io, "log.jsonl", .{ .read = true });
    defer file.close(testing.io);

    var buffer: [4096]u8 = undefined;
    var file_writer = file.writer(testing.io, &buffer);
    var log: jsonl.Writer(Event) = .initFile(&file_writer, .{ .sync = .{ .per_records = 2 } });

    // A sync drains first, so the file's length moves at every second
    // record and at no other.
    try log.write(.{ .kind = "one", .at = 1 });
    try testing.expectEqual(@as(u64, 0), try file.length(testing.io));
    try log.write(.{ .kind = "two", .at = 2 });
    const after_two = try file.length(testing.io);
    try testing.expect(after_two > 0);

    try log.write(.{ .kind = "three", .at = 3 });
    try testing.expectEqual(after_two, try file.length(testing.io));
    try log.write(.{ .kind = "four", .at = 4 });
    try testing.expect(try file.length(testing.io) > after_two);

    var read_buffer: [4096]u8 = undefined;
    var file_reader = file.reader(testing.io, &read_buffer);
    try file_reader.seekTo(0);
    var reader: jsonl.Reader(Event) = .init(testing.allocator, &file_reader.interface, .{});
    defer reader.deinit();
    var seen: usize = 0;
    while (try reader.next()) |_| seen += 1;
    try testing.expectEqual(@as(usize, 4), seen);
}

test "a sync policy drains the destination before it asks the file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // Read access as well as write: this test measures the file as it goes,
    // and asking for a file's length is read access — Windows refuses it on a
    // handle opened only for writing.
    const file = try tmp.dir.createFile(testing.io, "log.jsonl", .{ .read = true });
    defer file.close(testing.io);

    var buffer: [4096]u8 = undefined;
    var file_writer = file.writer(testing.io, &buffer);

    // `.flush` is never, so nothing but the sync can have drained it — and
    // a sync of a file that has not been given the bytes syncs nothing.
    var log: jsonl.Writer(Event) = .initFile(&file_writer, .{ .sync = .per_record });
    const record = "{\"kind\":\"one\",\"at\":1,\"level\":\"info\",\"tags\":[],\"span\":{\"id\":0}}\n".len;
    try log.write(.{ .kind = "one", .at = 1 });
    try testing.expectEqual(@as(u64, record), try file.length(testing.io));
    try log.write(.{ .kind = "two", .at = 2 });
    try testing.expectEqual(@as(u64, 2 * record), try file.length(testing.io));
    try testing.expectEqual(@as(u64, 2), log.count);

    // And the bytes on the file are the records, read back as records.
    var read_buffer: [4096]u8 = undefined;
    var file_reader = file.reader(testing.io, &read_buffer);
    try file_reader.seekTo(0);
    var reader: jsonl.Reader(Event) = .init(testing.allocator, &file_reader.interface, .{});
    defer reader.deinit();
    try testing.expectEqualStrings("one", (try reader.next()).?.value.kind);
    try testing.expectEqualStrings("two", (try reader.next()).?.value.kind);
    try testing.expectEqual(@as(?jsonl.Line(Event), null), try reader.next());
}

test "a flush and a sync are also things to ask for one at a time" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(testing.io, "log.jsonl", .{ .read = true });
    defer file.close(testing.io);

    var buffer: [4096]u8 = undefined;
    var file_writer = file.writer(testing.io, &buffer);

    // Nothing is drained by policy here, so the only thing that can move
    // the end of the file is the call that says to.
    var log: jsonl.Writer(Event) = .initFile(&file_writer, .{});
    try log.write(.{ .kind = "one", .at = 1 });
    try log.write(.{ .kind = "two", .at = 2 });
    try testing.expectEqual(@as(u64, 0), try file.length(testing.io));

    try log.flush();
    const after_flush = try file.length(testing.io);
    try testing.expect(after_flush > 0);

    try log.write(.{ .kind = "three", .at = 3 });
    try testing.expectEqual(after_flush, try file.length(testing.io));

    // A sync drains first, so the third record reaches the file here and
    // not at the write that made it.
    try log.sync();
    try testing.expect(try file.length(testing.io) > after_flush);
    try testing.expectEqual(@as(u64, 3), log.count);

    var read_buffer: [4096]u8 = undefined;
    var file_reader = file.reader(testing.io, &read_buffer);
    try file_reader.seekTo(0);
    var reader: jsonl.Reader(Event) = .init(testing.allocator, &file_reader.interface, .{});
    defer reader.deinit();
    var seen: usize = 0;
    while (try reader.next()) |_| seen += 1;
    try testing.expectEqual(@as(usize, 3), seen);
}

test "a sync asked for by hand still needs a file" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    var log: jsonl.Writer(Event) = .init(&out.writer, .{});
    // A flush of a destination that is not a file is an ordinary drain.
    try log.write(.{ .kind = "one", .at = 1 });
    try log.flush();
    try testing.expect(out.written().len > 0);

    // A sync of one is not.
    try testing.expectError(error.SyncFailed, log.sync());
    try testing.expect(log.sync_failed);
}

test "a per-batch sync is once for the batch and not once for the record" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(testing.io, "log.jsonl", .{ .read = true });
    defer file.close(testing.io);

    var buffer: [4096]u8 = undefined;
    var file_writer = file.writer(testing.io, &buffer);
    var log: jsonl.Writer(Event) = .initFile(&file_writer, .{ .sync = .per_batch });

    // A plain `write` under `.per_batch` neither drains nor syncs, so the
    // record is still in this program's buffer and the file is empty.
    try log.write(.{ .kind = "loose", .at = 0 });
    try testing.expectEqual(@as(u64, 0), try file.length(testing.io));

    // The batch is what a sync follows, and it takes the loose record with
    // it: what is drained is everything the buffer holds.
    try log.writeAll(&.{
        .{ .kind = "one", .at = 1 },
        .{ .kind = "two", .at = 2 },
    });
    try testing.expect(try file.length(testing.io) > 0);
    try testing.expectEqual(@as(u64, 3), log.count);

    var read_buffer: [4096]u8 = undefined;
    var file_reader = file.reader(testing.io, &read_buffer);
    try file_reader.seekTo(0);
    var reader: jsonl.Reader(Event) = .init(testing.allocator, &file_reader.interface, .{});
    defer reader.deinit();
    var seen: usize = 0;
    while (try reader.next()) |_| seen += 1;
    try testing.expectEqual(@as(usize, 3), seen);
}

test "a record synced per record costs one data sync, and a batch one for the batch" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const hooked = try Seam.create(testing.allocator, testing.io, .{});
    defer hooked.destroy();
    const io = hooked.io();
    const file = try tmp.dir.createFile(io, "log.jsonl", .{});
    defer file.close(io);

    // Every sync is the platform's data sync, made once: no barrier, no
    // second call for the directory, nothing the level does not need.
    var buffer: [4096]u8 = undefined;
    var file_writer = file.writer(io, &buffer);
    var log: jsonl.Writer(Event) = .initFile(&file_writer, .{ .sync = .per_record });
    try log.write(.{ .kind = "one", .at = 1 });
    try log.write(.{ .kind = "two", .at = 2 });
    try log.write(.{ .kind = "three", .at = 3 });
    try testing.expectEqual(@as(u32, 3), hooked.syncs());
    try testing.expectEqual(@as(u32, 3), hooked.count(seam.data_sync));

    var batched: jsonl.Writer(Event) = .initFile(&file_writer, .{ .sync = .per_batch });
    try batched.writeAll(&.{ .{ .kind = "four", .at = 4 }, .{ .kind = "five", .at = 5 } });
    try testing.expectEqual(@as(u32, 4), hooked.syncs());
}

test "a writer says what its syncs reached, and a filesystem that declines the call is not hidden" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // The second sync's first call is declined, as a network mount declines
    // `F_FULLFSYNC` or a filesystem `fdatasync`.
    const hooked = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.fail(seam.data_sync, 2, seam.refused)} });
    defer hooked.destroy();
    const io = hooked.io();
    const file = try tmp.dir.createFile(io, "log.jsonl", .{});
    defer file.close(io);

    var buffer: [4096]u8 = undefined;
    var file_writer = file.writer(io, &buffer);
    var log: jsonl.Writer(Event) = .initFile(&file_writer, .{ .sync = .per_record });
    try testing.expectEqual(jsonl.Reached.none, log.reached);
    try log.write(.{ .kind = "one", .at = 1 });
    try testing.expectEqual(jsonl.Reached.expected(.data), log.reached);
    try testing.expect(log.reached.atLeast(.data));

    // Declined is not failed: the writer carries on, on the strongest call
    // left, and says what that reached — on macOS the plain `fsync`, which
    // the drive may still hold in its cache; on Linux and Windows the full
    // sync; on the BSDs, whose data sync is already the one plain `fsync`,
    // nothing is left after it.
    try log.write(.{ .kind = "two", .at = 2 });
    const os = builtin.target.os.tag;
    const degraded: jsonl.Reached = if (os.isDarwin()) .written else if (os == .linux or os == .windows) .full else .none;
    try testing.expectEqual(degraded, log.reached);
    try testing.expect(!log.sync_failed);

    try log.write(.{ .kind = "three", .at = 3 });
    try testing.expectEqual(jsonl.Reached.expected(.data), log.reached);
}

test "a sync that fails stops the writer, and nothing is synced after it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const hooked = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.fail(seam.data_sync, 2, seam.io_error)} });
    defer hooked.destroy();
    const io = hooked.io();
    const file = try tmp.dir.createFile(io, "log.jsonl", .{});
    defer file.close(io);

    var buffer: [4096]u8 = undefined;
    var file_writer = file.writer(io, &buffer);
    var log: jsonl.Writer(Event) = .initFile(&file_writer, .{ .sync = .per_record });
    try log.write(.{ .kind = "one", .at = 1 });
    // The disk lost the second record: that is the writer's last word.
    try testing.expectError(error.SyncFailed, log.write(.{ .kind = "two", .at = 2 }));
    try testing.expect(log.sync_failed);
    // A sync after a failed one could come back clean over the lost record,
    // so there is none: not by policy, and not by hand.
    try testing.expectError(error.SyncFailed, log.write(.{ .kind = "three", .at = 3 }));
    try testing.expectError(error.SyncFailed, log.sync());
    try testing.expectEqual(@as(u32, 2), hooked.syncs());
}

test "a sync the task's cancel stops is no fault of the file's" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const hooked = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{.{
        .at = .{ .nth = .{ .call = seam.data_sync, .n = 1 } },
        .fault = .canceled,
    }} });
    defer hooked.destroy();
    const io = hooked.io();
    const file = try tmp.dir.createFile(io, "log.jsonl", .{});
    defer file.close(io);

    var buffer: [4096]u8 = undefined;
    var file_writer = file.writer(io, &buffer);
    var log: jsonl.Writer(Event) = .initFile(&file_writer, .{ .sync = .per_record });
    try testing.expectError(error.Canceled, log.write(.{ .kind = "one", .at = 1 }));
    // The record is in the file, unsynced, and the next sync takes it along.
    try testing.expect(!log.sync_failed);
    try testing.expectEqual(@as(u64, 1), log.count);
    try testing.expect(try file.length(io) > 0);
    try testing.expectEqual(jsonl.Reached.none, log.reached);
    try log.sync();
    try testing.expectEqual(jsonl.Reached.expected(.data), log.reached);
}

test "only a file writer takes a sync policy" {
    const Log = jsonl.Writer(Event);
    // Asking a writer with no file for syncs does not compile: the setting
    // is `initFile`'s alone.
    try testing.expect(!@hasField(Log.Options, "sync"));
    try testing.expect(@hasField(Log.FileOptions, "sync"));
    try testing.expect(@typeInfo(@TypeOf(Log.init)).@"fn".param_types[1].? == Log.Options);
    try testing.expect(@typeInfo(@TypeOf(Log.initFile)).@"fn".param_types[1].? == Log.FileOptions);
}

test "a writer whose sync has failed is not written to again" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    // A sync asked for by hand fails where there is no file.
    var log: jsonl.Writer(Event) = .init(&out.writer, .{});
    try log.write(.{ .kind = "one", .at = 1 });
    try testing.expectError(error.SyncFailed, log.sync());
    try testing.expect(log.sync_failed);

    // A log whose sync has failed is a log that is not what it was asked to
    // be, and the records after it would be claiming a durability the file
    // does not have. The bytes of the first one are all there is.
    const after = out.written().len;
    try testing.expectError(error.SyncFailed, log.write(.{ .kind = "two", .at = 2 }));
    try testing.expectError(error.SyncFailed, log.writeAll(&.{.{ .kind = "three", .at = 3 }}));
    try testing.expectEqual(after, out.written().len);
    try testing.expectEqual(@as(u64, 1), log.count);
}

//=========================================================================
// Bytes that are not UTF-8. The format is UTF-8 by definition, so the
// question is only what happens when the bytes are not, and the answer has
// to be the same one every time.
//=========================================================================

test "invalid UTF-8 in a line is a malformed line, and the stream survives it" {
    const cases: []const []const u8 = &.{
        "{\"kind\":\"\xff\"}", // a byte no UTF-8 sequence starts with
        "{\"kind\":\"\xc3\"}", // a sequence that stops half way
        "{\"kind\":\"\xc0\xaf\"}", // an overlong encoding of '/'
        "{\"kind\":\"\xed\xa0\x80\"}", // a lone surrogate half
        "\xff{\"kind\":\"ok\"}", // not inside a string at all
    };

    for (cases) |bad| {
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();
        try buf.writer.writeAll(bad);
        try buf.writer.writeAll("\n{\"kind\":\"after\"}\n");

        var source: std.Io.Reader = .fixed(buf.written());
        var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{});
        defer reader.deinit();

        try testing.expectError(error.MalformedLine, reader.next());
        try testing.expectEqual(@as(u64, 1), reader.lines.fault.line);
        // The decoder checks UTF-8 as it finds a string's end, so this is a
        // syntax error of the text, not a second opinion afterwards.
        try testing.expectEqual(error.SyntaxError, reader.lines.fault.err.?);
        // And the line after it is read, because a bad line is one line.
        try testing.expectEqualStrings("after", (try reader.next()).?.value.kind);
    }
}

test "a Zig string that is not UTF-8 is refused, not written" {
    // A JSON string is UTF-8 by definition, so bytes that are not are no
    // string: the record is refused before any of it is written, and a log
    // of arbitrary bytes declares the field `.as = .bytes` with a codec.
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var writer: jsonl.Writer(struct { kind: []const u8, at: u64 }) = .init(&out.writer, .{});
    try testing.expectError(error.InvalidUtf8, writer.write(.{ .kind = "\xff\xfe", .at = 1 }));
    try testing.expectEqual(@as(usize, 0), out.written().len);
    try testing.expectEqual(@as(u64, 0), writer.count);
    // And the writer is still a writer.
    try writer.write(.{ .kind = "ok", .at = 2 });
    try testing.expectEqualStrings("{\"kind\":\"ok\",\"at\":2}\n", out.written());
}

//=========================================================================
// A record with an encoder of its own, and a line with no schema at all.
//=========================================================================

/// A record that writes itself: two fields flattened into one string, which
/// is the shape a codec of its own usually exists for.
pub const Packed = struct {
    host: []const u8,
    port: u16,

    pub fn strandSerialize(self: Packed, access: anytype) @TypeOf(access.*).Error!void {
        var buffer: [128]u8 = undefined;
        const addr = std.mem.print(&buffer, "{s}:{d}", .{ self.host, self.port }) catch return error.CustomRejected;
        try access.write(struct { addr: []const u8 }{ .addr = addr });
    }
};

test "a record with a codec of its own is written through it, one line per record" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    var log: jsonl.Writer(Packed) = .init(&out.writer, .{});
    try log.writeAll(&.{
        .{ .host = "localhost", .port = 8080 },
        .{ .host = "example", .port = 443 },
    });
    try testing.expectEqualStrings(
        \\{"addr":"localhost:8080"}
        \\{"addr":"example:443"}
        \\
    , out.written());
    try testing.expectEqual(@as(u64, 2), log.count);

    // One line per record, and the lines read back.
    const Addr = struct { addr: []const u8 };
    var source: std.Io.Reader = .fixed(out.written());
    var reader: jsonl.Reader(Addr) = .init(testing.allocator, &source, .{});
    defer reader.deinit();
    try testing.expectEqualStrings("localhost:8080", (try reader.next()).?.value.addr);
    try testing.expectEqualStrings("example:443", (try reader.next()).?.value.addr);
}

/// The value of `name` in a dynamic object, or `null`.
fn member(value: json.Value, name: []const u8) ?json.Value {
    for (value.object) |m| if (std.mem.eql(u8, m.key, name)) return m.value;
    return null;
}

test "a schemaless line is a json.Value like any other type" {
    const input =
        \\{"kind":"open","at":1}
        \\[1,2,3]
        \\{"deep":{"nested":{"thing":true}}}
        \\
    ;
    var source: std.Io.Reader = .fixed(input);
    var reader: jsonl.Reader(json.Value) = .init(testing.allocator, &source, .{});
    defer reader.deinit();

    try testing.expectEqualStrings("open", member((try reader.next()).?.value, "kind").?.string);
    try testing.expectEqual(@as(usize, 3), (try reader.next()).?.value.array.len);
    const deep = (try reader.next()).?;
    try testing.expect(member(member(member(deep.value, "deep").?, "nested").?, "thing").?.boolean);
    try testing.expectEqual(@as(?jsonl.Line(json.Value), null), try reader.next());
}

test "a schemaless line nested past the depth limit is one refused line, not a crash" {
    // A dynamic value is read by recursion, so how deep a line may nest is
    // the parse's depth limit, checked before each level is entered.
    const depth = 50_000;

    var input: std.Io.Writer.Allocating = .init(testing.allocator);
    defer input.deinit();
    try input.writer.splatByteAll('[', depth);
    try input.writer.splatByteAll(']', depth);
    try input.writer.writeAll("\n{\"after\":1}\n");

    var source: std.Io.Reader = .fixed(input.written());
    var reader: jsonl.Reader(json.Value) = .init(testing.allocator, &source, .{
        .max_line_bytes = .fromRaw(4 * depth),
    });
    defer reader.deinit();
    try testing.expectError(error.MalformedLine, reader.next());
    try testing.expectEqual(error.DepthLimit, reader.lines.fault.err.?);
    // Refused, not fatal: the line after the deep one is still read.
    try testing.expectEqual(@as(usize, 1), (try reader.next()).?.value.object.len);
    try testing.expectEqual(@as(?jsonl.Line(json.Value), null), try reader.next());

    // Within the limit, the same nesting is read whole.
    var shallow: std.Io.Writer.Allocating = .init(testing.allocator);
    defer shallow.deinit();
    try shallow.writer.splatByteAll('[', 100);
    try shallow.writer.splatByteAll(']', 100);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var value = try json.parseLeaky(json.Value, arena.allocator(), shallow.written(), .{});
    var measured: usize = 0;
    while (value == .array and value.array.len == 1) : (measured += 1) value = value.array[0];
    try testing.expectEqual(@as(usize, 99), measured);
}

test "a deeply nested unknown field is refused at the depth limit, not by the call stack" {
    const depth = 50_000;
    var input: std.Io.Writer.Allocating = .init(testing.allocator);
    defer input.deinit();
    try input.writer.writeAll("{\"kind\":\"x\",\"ignored\":");
    try input.writer.splatByteAll('[', depth);
    try input.writer.writeByte('0');
    try input.writer.splatByteAll(']', depth);
    try input.writer.writeByte('}');

    const Kind = struct { kind: []const u8 };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.DepthLimit, json.parseLeaky(Kind, arena.allocator(), input.written(), .{ .ignore_unknown_fields = true }));
}

//=========================================================================
// Routing: what kind of line is this, answered before it is a value.
//=========================================================================

test "a reader that routes its own lines parses only the ones it wants" {
    const input =
        \\{"hello":{"version":1}}
        \\{"ping":2}
        \\
        \\{"ping":3}
        \\{"hello":{"version":4}}
        \\{"ping":5}
        \\
    ;

    // What every line is, according to a reader that parses all of them.
    const Seen = struct { line: []const u8, number: u64, offset: u64 };
    var all: std.ArrayList(Seen) = .empty;
    defer {
        for (all.items) |item| testing.allocator.free(item.line);
        all.deinit(testing.allocator);
    }
    {
        var source: std.Io.Reader = .fixed(input);
        var reader: jsonl.Reader(json.Value) = .init(testing.allocator, &source, .{});
        defer reader.deinit();
        while (try reader.next()) |line| try all.append(testing.allocator, .{
            .line = try testing.allocator.dupe(u8, line.line),
            .number = line.number,
            .offset = line.offset,
        });
    }
    try testing.expectEqual(@as(usize, 5), all.items.len);

    // And the same stream routed by the arm its first key names, parsing
    // the two lines that are worth parsing and nothing else.
    var counting: shakedown.alloc.Counting = .init(testing.allocator);
    var source: std.Io.Reader = .fixed(input);
    var reader: jsonl.Reader(Message) = .init(counting.allocator(), &source, .{});
    defer reader.deinit();

    var seen: usize = 0;
    var greetings: usize = 0;
    var after_first: ?u64 = null;
    while (try reader.nextRaw()) |raw| : (seen += 1) {
        const want = all.items[seen];
        try testing.expectEqualStrings(want.line, raw.line);
        try testing.expectEqual(want.number, raw.number);
        try testing.expectEqual(want.offset, raw.offset);

        if (json.tagOf(Message, raw.line) != .hello) {
            // A line that is only looked at costs nothing at all: the
            // allocator is not touched between one parse and the next.
            if (after_first) |count| try testing.expectEqual(count, grown(&counting));
            continue;
        }
        const line = (try reader.parse(raw)).?;
        try testing.expectEqual(want.number, line.number);
        try testing.expectEqual(want.offset, line.offset);
        try testing.expectEqual(([_]u8{ 1, 4 })[greetings], line.value.hello.version);
        greetings += 1;
        after_first = grown(&counting);
    }
    try testing.expectEqual(@as(usize, 5), seen);
    try testing.expectEqual(@as(usize, 2), greetings);
    // Five lines framed, two parsed: the arena grew once, and the line
    // buffer was never written to at all.
    try testing.expect(grown(&counting) <= 2);
}

test "lines and nextRaw place a line in the same way" {
    const input = "\xEF\xBB\xBF{\"kind\":\"a\"}\r\n{\"kind\":\"b\"}\n{\"kind\":\"c\"}";

    var source: std.Io.Reader = .fixed(input);
    var reader: jsonl.Reader(Event) = .init(testing.allocator, &source, .{});
    defer reader.deinit();

    var it = jsonl.lines(input);
    while (it.next()) |want| {
        const raw = (try reader.nextRaw()).?;
        try testing.expectEqualStrings(want.line, raw.line);
        try testing.expectEqual(want.number, raw.number);
        // The offset a seek needs, from either side, mark and all.
        try testing.expectEqual(want.offset, raw.offset);
        try testing.expectEqualStrings(
            want.line,
            input[@intCast(want.offset)..][0..want.line.len],
        );
    }
    try testing.expectEqual(@as(?jsonl.RawLine, null), try reader.nextRaw());
}

//=========================================================================
// A stream that is not a file: no size, no seek, and a byte at a time.
//=========================================================================

test "a non-seekable stream is read under the same guarantees as a file" {
    const input =
        "\xEF\xBB\xBF" ++
        "{\"kind\":\"one\"}\r\n" ++
        "\n" ++
        "broken\n" ++
        "{\"kind\":\"two\",\"at\":2}\n" ++
        "{\"kind\":\"three\"}";

    // Recognition is independent of the reader's own buffer capacity, so
    // this runs from smaller than a BOM to comfortably large.
    for ([_]usize{ 1, 2, 3, 4, 16, 512 }) |buffer_len| {
        for ([_]usize{ 1, 3, 64 }) |chunk| {
            const buffer = try testing.allocator.alloc(u8, buffer_len);
            defer testing.allocator.free(buffer);

            var trickle: fixtures.Chunked = .init(input, buffer, chunk);
            var reader: jsonl.Reader(Event) = .init(testing.allocator, &trickle.interface, .{
                .on_malformed = .skip,
            });
            defer reader.deinit();

            var kinds: [3][]const u8 = undefined;
            var seen: usize = 0;
            while (try reader.next()) |line| : (seen += 1) {
                kinds[seen] = try testing.allocator.dupe(u8, line.value.kind);
            }
            defer for (kinds[0..seen]) |kind| testing.allocator.free(kind);

            try testing.expectEqual(@as(usize, 3), seen);
            try testing.expectEqualStrings("one", kinds[0]);
            try testing.expectEqualStrings("two", kinds[1]);
            try testing.expectEqualStrings("three", kinds[2]);
            try testing.expectEqual(@as(u64, 1), reader.lines.skipped);
            // Every physical line was counted, blank and broken alike.
            try testing.expectEqual(@as(u64, 5), reader.lines.number);
        }
    }
}

//=========================================================================
// A value kept as its bytes: `Raw`.
//=========================================================================

/// A line that carries values it does not read: a plugin's own record, a
/// list of them, one that may be absent, and one inside a union arm.
const Carried = struct {
    kind: []const u8,
    data: json.Raw = null_raw,
    rest: []const json.Raw = &.{},
    maybe: ?json.Raw = null,
    inner: struct { at: u64 = 0, payload: json.Raw = null_raw } = .{},
    route: union(enum) { local: u32, onward: json.Raw } = .{ .local = 0 },
    pub const strand = .{ .fields = .{ .maybe = .{ .omit = .null_value } } };
};
const null_raw: json.Raw = .{ .bytes = "null" };

test "a raw value is read and written back byte for byte" {
    // Whitespace inside a value is the value's; a line written by this
    // package has none outside one, so the whole line comes back.
    const input =
        \\{"kind":"a","data":{ "who" : "ada",  "n": [1, 2.50, -0e+1] },"rest":[true,"x\u0041",[ ]],"maybe":{"k":null},"inner":{"at":3,"payload":"\u00e9\n"},"route":{"onward":{"to":  [ {} ]}}}
        \\{"kind":"b","data":null,"route":{"local":7}}
        \\{"kind":"c","data":12345678901234567890123,"inner":{"payload":[[[[]]]]},"route":{"onward":"far"}}
        \\
    ;
    var source: std.Io.Reader = .fixed(input);
    var reader: jsonl.Reader(Carried) = .init(testing.allocator, &source, .{});
    defer reader.deinit();

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var writer: jsonl.Writer(Carried) = .init(&out.writer, .{});

    const first = (try reader.next()).?;
    try testing.expectEqualStrings("{ \"who\" : \"ada\",  \"n\": [1, 2.50, -0e+1] }", first.value.data.bytes);
    try testing.expectEqual(@as(usize, 3), first.value.rest.len);
    try testing.expectEqualStrings("\"x\\u0041\"", first.value.rest[1].bytes);
    try testing.expectEqualStrings("[ ]", first.value.rest[2].bytes);
    try testing.expectEqualStrings("{\"k\":null}", first.value.maybe.?.bytes);
    try testing.expectEqualStrings("\"\\u00e9\\n\"", first.value.inner.payload.bytes);
    try testing.expectEqualStrings("{\"to\":  [ {} ]}", first.value.route.onward.bytes);
    try writer.write(first.value);

    // A JSON null is a value like any other; for an optional it is absent.
    const second = (try reader.next()).?;
    try testing.expectEqualStrings("null", second.value.data.bytes);
    try testing.expectEqual(@as(?json.Raw, null), second.value.maybe);
    try writer.write(second.value);

    // A number is its digits, however many there are.
    const third = (try reader.next()).?;
    try testing.expectEqualStrings("12345678901234567890123", third.value.data.bytes);
    try writer.write(third.value);

    // What was written is what was read, less the defaults the writer
    // spells out: an absent `inner` and `rest` read back as their
    // defaults, so write the same records from the same defaults.
    var expected: std.Io.Writer.Allocating = .init(testing.allocator);
    defer expected.deinit();
    var expected_writer: jsonl.Writer(Carried) = .init(&expected.writer, .{});
    var it = jsonl.lines(input);
    while (it.next()) |line| {
        if (line.line.len == 0) continue;
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        try expected_writer.write(try json.parseLeaky(Carried, arena.allocator(), line.line, .{}));
    }
    try testing.expectEqualStrings(expected.written(), out.written());
    // The first line has every field, so it is its own bytes exactly.
    try testing.expectEqualStrings(input[0 .. std.mem.findScalar(u8, input, '\n').? + 1], out.written()[0 .. std.mem.findScalar(u8, out.written(), '\n').? + 1]);
}

test "a raw value borrows from its line as a string does, and keep copies it" {
    const input =
        \\{"kind":"a","data":{"x":[1,2,3]},"rest":["y"]}
        \\
    ;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var source: std.Io.Reader = .fixed(input);
    var reader: jsonl.Reader(Carried) = .init(testing.allocator, &source, .{});
    defer reader.deinit();
    const line = (try reader.next()).?;
    try testing.expect(within(line.value.data.bytes, line.line));
    try testing.expect(within(line.value.rest[0].bytes, line.line));

    var owner = try reader.keep(testing.allocator, line);
    defer owner.deinit();
    const kept = owner.value;
    try testing.expect(!within(kept.data.bytes, line.line));
    try testing.expectEqualStrings("{\"x\":[1,2,3]}", kept.data.bytes);
    try testing.expectEqualStrings("\"y\"", kept.rest[0].bytes);

    var copied = try json.parseOwned(Carried, testing.allocator, input[0 .. input.len - 1], .{});
    defer copied.deinit();
    try testing.expect(!within(copied.value.data.bytes, input));

    // Read later, as whatever the reader wants it to be, borrowing from the
    // raw bytes rather than the line.
    const X = struct { x: bool };
    try testing.expectError(error.UnexpectedType, json.parseLeaky(X, arena.allocator(), kept.data.bytes, .{}));
    const Xs = struct { x: []const u32 };
    try testing.expectEqual(@as(u32, 3), (try json.parseLeaky(Xs, arena.allocator(), kept.data.bytes, .{})).x[2]);
}

test "a malformed raw value is a malformed line, and the stream carries on" {
    // A raw value is checked as any value is: each of these is refused, as
    // a parse of the same value into a dynamic `json.Value` refuses it.
    const Held = struct {
        kind: []const u8,
        data: json.Raw = null_raw,
    };
    const bad = [_][]const u8{
        "{\"kind\":\"a\",\"data\":}",
        "{\"kind\":\"a\",\"data\":[1,}",
        "{\"kind\":\"a\",\"data\":[1 2]}",
        "{\"kind\":\"a\",\"data\":tru}",
        "{\"kind\":\"a\",\"data\":{\"k\"}}",
        "{\"kind\":\"a\",\"data\":{\"k\":1,}}",
        "{\"kind\":\"a\",\"data\":\"\\q\"}",
        "{\"kind\":\"a\",\"data\":\"\\ud800\"}",
        "{\"kind\":\"a\",\"data\":\"\xff\"}",
        "{\"kind\":\"a\",\"data\":01}",
        "{\"kind\":\"a\",\"data\":-}",
        "{\"kind\":\"a\",\"data\":[[[",
        "{\"kind\":\"a\",\"data\":1",
    };
    const Mirror = struct {
        kind: []const u8,
        data: json.Value = .null_value,
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var input: std.ArrayList(u8) = .empty;
    for (bad) |line| {
        const want = json.parseLeaky(Mirror, arena.allocator(), line, .{});
        try testing.expect(std.meta.isError(want));
        const want_err = if (want) |_| unreachable else |err| err;
        try testing.expectError(want_err, json.parseLeaky(Held, arena.allocator(), line, .{}));
        try input.appendSlice(arena.allocator(), line);
        try input.appendSlice(arena.allocator(), "\n{\"kind\":\"good\"}\n");
    }

    var source: std.Io.Reader = .fixed(input.items);
    var reader: jsonl.Reader(Held) = .init(testing.allocator, &source, .{});
    defer reader.deinit();
    for (bad, 0..) |_, i| {
        try testing.expectError(error.MalformedLine, reader.next());
        try testing.expectEqual(@as(u64, 2 * i + 1), reader.lines.fault.line);
        try testing.expect(reader.lines.fault.err != null);
        try testing.expectEqualStrings("good", (try reader.next()).?.value.kind);
    }
    try testing.expectEqual(@as(?jsonl.Line(Held), null), try reader.next());
}

test "a raw value is written as one line whatever its bytes hold" {
    const Held = struct { data: json.Raw };
    const value: Held = .{ .data = .{ .bytes = "{\n  \"who\": \"\u{e9}\u{1f600}\",\r\n  \"n\": 1\n}" } };

    // Minified: a line break is a space, and the value means what it meant.
    const line = "{\"data\":{   \"who\": \"\u{e9}\u{1f600}\",    \"n\": 1 }}\n";
    try expectWritten(Held, value, .{}, line);
    // A value with nothing to change is its bytes.
    try expectWritten(Held, .{ .data = .{ .bytes = "[1,  \"x\"]" } }, .{}, "{\"data\":[1,  \"x\"]}\n");

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    // The minified line reads back to the same value.
    const back = try json.parseLeaky(Held, arena.allocator(), line[0 .. line.len - 1], .{});
    const Who = struct { who: []const u8, n: u8 };
    try testing.expectEqualStrings("\u{e9}\u{1f600}", (try json.parseLeaky(Who, arena.allocator(), back.data.bytes, .{})).who);

    // Pretty: laid out with the rest of the record, and read back by a
    // pretty reader as the same value.
    var pretty: std.Io.Writer.Allocating = .init(arena.allocator());
    var pretty_writer: jsonl.Writer(Held) = .init(&pretty.writer, .{ .format = .pretty });
    try pretty_writer.write(value);
    var source: std.Io.Reader = .fixed(pretty.written());
    var reader: jsonl.Reader(Held) = .init(testing.allocator, &source, .{ .format = .pretty });
    defer reader.deinit();
    const read = (try reader.next()).?.value.data.bytes;
    try testing.expectEqualStrings("\u{e9}\u{1f600}", (try json.parseLeaky(Who, arena.allocator(), read, .{})).who);
}

test "a raw value comes through a versioned record and its migration" {
    const Now = struct {
        pub const Self = @This();
        kind: []const u8,
        data: json.Raw = null_raw,
        pub const jsonl_version: u32 = 2;
        pub fn jsonlMigrate(from: u32, payload: anytype) @TypeOf(payload.*).Error!Self {
            _ = from;
            return payload.read(Self);
        }
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The current version is read straight into the record: bytes kept.
    const now = try json.parseLeaky(jsonl.Versioned(Now), a, "{\"v\":2,\"data\":{\"kind\":\"k\",\"data\":[1, 2]}}", .{});
    try testing.expectEqualStrings("[1, 2]", now.value.data.bytes);
    // An older one is read where it lies on the line, so its bytes are kept
    // too.
    const old = try json.parseLeaky(jsonl.Versioned(Now), a, "{\"v\":1,\"data\":{\"kind\":\"k\",\"data\":[1, 2]}}", .{});
    try testing.expectEqualStrings("[1, 2]", old.value.data.bytes);
    try testing.expect(old.migrated());
}

test "a raw value comes off the end of a file owned" {
    const input = "{\"kind\":\"a\",\"data\":[1]}\n{\"kind\":\"b\",\"data\":{\"z\":2}}\n";
    var fixture: fixtures.Fixture = try .init(input, 64);
    defer fixture.deinit();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var tail: jsonl.Tail(Carried) = try .init(testing.allocator, &fixture.reader, .{});
    defer tail.deinit();
    var last = try tail.last(testing.allocator, 2);
    defer last.deinit();
    try testing.expectEqualStrings("[1]", last.value[0].data.bytes);
    try testing.expectEqualStrings("{\"z\":2}", last.value[1].data.bytes);
}

// The line layer does one framing scan and one parse per complete record.
// Read-ahead within the last SIMD block is counted too; elapsed time belongs
// in the benchmark, where the machine's load can be controlled.
test "a buffered record is scanned once parsed once and borrowed without allocation" {
    const work = work_module;
    const Row = struct {
        text: []const u8,
        note: ?[]const u8 = null,
        pub const strand = .{ .fields = .{ .note = .{ .omit = .null_value } } };
    };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var writer: jsonl.Writer(Row) = .init(&out.writer, .{});
    for (0..128) |i| try writer.write(.{
        .text = &@as([512]u8, @splat('x')),
        .note = if (i % 7 == 0) "escaped\tnote" else null,
    });
    inline for (.{Row}) |T| {
        var counting: shakedown.alloc.Counting = .init(testing.allocator);
        var input: std.Io.Reader = .fixed(out.written());
        var reader: jsonl.Reader(T) = .init(counting.allocator(), &input, .{ .skip_bom = false });
        defer reader.deinit();
        var counts: work.Counts = .{};
        work.observe(&counts);
        defer work.observe(null);
        var settled: u64 = 0;
        for (0..128) |i| {
            counts = .{};
            const line = (try reader.next()).?;
            const row = line.value;
            try testing.expect(within(line.line, out.written()));
            try testing.expect(within(row.text, line.line));
            try testing.expectEqual(@as(usize, 0), reader.lines.line_buf.written().len);
            try testing.expectEqual(@as(usize, 1), counts.parses);
            const read_ahead = (std.simd.suggestVectorLength(u8) orelse 1) - 1;
            try testing.expect(counts.scan_bytes >= line.line.len + 1);
            try testing.expect(counts.scan_bytes <= line.line.len + 1 + read_ahead);
            if (i == 31) settled = grown(&counting);
            if (i >= 32) try testing.expectEqual(settled, grown(&counting));
        }
        try testing.expectEqual(@as(?jsonl.Line(T), null), try reader.next());
    }
}

/// A tagged union of `arms` arms, each a struct of `fields` integer fields:
/// the shape of a line protocol with many requests, built at comptime.
fn Wide(comptime arms: usize, comptime fields: usize) type {
    // for the names this builds, not for anything strand does
    @setEvalBranchQuota(100_000);
    var field_names: [fields][]const u8 = undefined;
    for (&field_names, 0..) |*name, i| name.* = std.fmt.comptimePrint("f{d}", .{i});
    const arm_type = @Struct(.auto, null, &field_names, &@splat(u32), &@splat(.{}));
    var arm_names: [arms][]const u8 = undefined;
    for (&arm_names, 0..) |*name, i| name.* = std.fmt.comptimePrint("arm{d}", .{i});
    const tag_type = @Enum(u8, .exhaustive, &arm_names, &std.simd.iota(u8, arms));
    return @Union(.auto, tag_type, &arm_names, &@splat(arm_type), &@splat(.{}));
}

test "a protocol of many arms decodes and encodes without raising a comptime quota" {
    // Sixty arms of eight fields: the reflection that decides which path
    // a type takes walks every field, and a schema this size is ordinary.
    const Request = Wide(60, 8);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const line = "{\"arm59\":{\"f0\":1,\"f1\":2,\"f2\":3,\"f3\":4,\"f4\":5,\"f5\":6,\"f6\":7,\"f7\":8}}";
    const request = try json.parseLeaky(Request, arena.allocator(), line, .{});
    try std.testing.expectEqual(@as(u32, 8), request.arm59.f7);
    try std.testing.expectEqual(std.meta.Tag(Request).arm59, json.tagOf(Request, line).?);

    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    var writer: jsonl.Writer(Request) = .init(&out.writer, .{});
    try writer.write(request);
    try std.testing.expectEqualStrings(line ++ "\n", out.written());
}

test "an integer a few bits wide is held to its range on every path" {
    // A type whose largest value is a single digit overflows on the first
    // digit, which is the case a check stated for longer numbers missed.
    const Small = struct { a: u3 = 0, b: u1 = 0, c: i3 = 0 };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(Small{ .a = 7, .b = 1, .c = 3 }, try json.parseLeaky(Small, a, "{\"a\":7,\"b\":1,\"c\":3}", .{}));
    for ([_][]const u8{ "{\"a\":8}", "{\"a\":9}", "{\"a\":10}", "{\"b\":2}", "{\"c\":4}" }) |line| {
        try testing.expectError(error.NumberOutOfRange, json.parseLeaky(Small, a, line, .{}));
        // and where the reader asks where it failed, which is the other path
        var where: core.Diagnostics = .{};
        try testing.expectError(error.NumberOutOfRange, json.parseLeaky(Small, a, line, .{ .diagnostics = &where }));
    }
    try testing.expectError(error.NumberOutOfRange, json.parseLeaky(Small, a, "{\"c\":-5}", .{}));
}

/// Writes `value` twice with `options`: once into a destination with room
/// in its buffer, which is where the writer encodes a record whole, and
/// once into one with none, where it streams. Both must be `want`.
fn expectWritten(comptime T: type, value: T, options: jsonl.Writer(T).Options, want: []const u8) !void {
    var room: [512]u8 = undefined;
    var fixed: std.Io.Writer = .fixed(&room);
    var buffered: jsonl.Writer(T) = .init(&fixed, options);
    try buffered.write(value);
    try testing.expectEqualStrings(want, fixed.buffered());

    var sink: std.Io.Writer.Allocating = .init(testing.allocator);
    defer sink.deinit();
    var streamed: jsonl.Writer(T) = .init(&sink.writer, options);
    try streamed.write(value);
    try testing.expectEqualStrings(want, sink.written());
}

test "an integer of any width is written as its digits" {
    // One, three, seven, fifteen, thirty-one and sixty-three bits are each
    // one short of a power of two, where the length of the digit buffer
    // was worked out in a type too narrow to hold it.
    const Widths = struct { a: u3, b: u7, c: i7, d: u15, e: i31, f: u63, g: u1, h: i2 };
    const value: Widths = .{ .a = 7, .b = 127, .c = -64, .d = 32767, .e = -1073741824, .f = std.math.maxInt(u63), .g = 1, .h = -2 };
    const line = "{\"a\":7,\"b\":127,\"c\":-64,\"d\":32767,\"e\":-1073741824,\"f\":9223372036854775807,\"g\":1,\"h\":-2}\n";
    try expectWritten(Widths, value, .{}, line);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const back = try json.parseLeaky(Widths, arena.allocator(), line[0 .. line.len - 1], .{});
    try testing.expectEqual(value, back);
}

test "a packed struct is read and written as any struct is" {
    // Its fields are bits of one integer, with no address to decode into
    // one at a time; the value is the same object on the line either way.
    const Caps = packed struct { plan: bool = false, stream: bool = false, level: u3 = 0 };
    const Row = struct { name: []const u8, caps: Caps = .{} };
    const line = "{\"name\":\"claude\",\"caps\":{\"plan\":true,\"stream\":false,\"level\":5}}";

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const row = try json.parseLeaky(Row, arena.allocator(), line, .{});
    try testing.expect(row.caps.plan and !row.caps.stream);
    try testing.expectEqual(@as(u3, 5), row.caps.level);
    const partial = try json.parseLeaky(Row, arena.allocator(), "{\"name\":\"x\",\"caps\":{\"stream\":true}}", .{});
    try testing.expect(!partial.caps.plan and partial.caps.stream);
    try testing.expectError(error.NumberOutOfRange, json.parseLeaky(Row, arena.allocator(), "{\"name\":\"x\",\"caps\":{\"level\":8}}", .{}));

    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    var writer: jsonl.Writer(Row) = .init(&out.writer, .{});
    try writer.write(row);
    try testing.expectEqualStrings(line ++ "\n", out.written());
}

test "a separated writer bounds only its JSON payload" {
    for ([_]jsonl.Format{ .minified, .pretty }) |format| {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var writer: jsonl.Writer(struct {}) = .init(&out.writer, .{
            .bound = .{ .gpa = testing.allocator, .max_line_bytes = .fromRaw(2) },
            .format = format,
            .record_separator = true,
        });
        defer writer.deinit();
        try writer.write(.{});
        try testing.expectEqualStrings("\x1e{}\n", out.written());
        var tighter: jsonl.Writer(struct {}) = .init(&out.writer, .{
            .bound = .{ .gpa = testing.allocator, .max_line_bytes = .fromRaw(1) },
            .format = format,
            .record_separator = true,
        });
        defer tighter.deinit();
        try testing.expectError(error.LineTooLong, tighter.write(.{}));
        try testing.expectEqual(@as(u64, 0), tighter.count);
        try testing.expectEqual(@as(u64, 1), writer.count);
        try testing.expectEqualStrings("\x1e{}\n", out.written());
    }
}

test "a separated blank line honors the carriage-return policy" {
    for ([_][]const u8{ " \t\r\n", "\r\n", "\r" }) |input| {
        var source: std.Io.Reader = .fixed(input);
        var lines: jsonl.LineReader = .init(testing.allocator, &source, .{
            .record_separator = true,
            .crlf = false,
        });
        defer lines.deinit();
        try testing.expectError(error.MissingSeparator, lines.next());
        try testing.expectEqual(@as(u64, 1), lines.fault.line);
    }
}

test "a separated blank line discards only one carriage return" {
    for ([_][]const u8{ "\r\r\n", "\r\r" }) |input| {
        var source: std.Io.Reader = .fixed(input);
        var lines: jsonl.LineReader = .init(testing.allocator, &source, .{ .record_separator = true });
        defer lines.deinit();
        try testing.expectError(error.MissingSeparator, lines.next());
    }
}

test "a bounded writer emits the encoding it measured once" {
    const Changing = struct {
        pub const Self = @This();
        calls: *usize,

        pub fn strandSerialize(self: Self, access: anytype) @TypeOf(access.*).Error!void {
            self.calls.* += 1;
            try access.write(@as([]const u8, if (self.calls.* == 1) "x" else "too long"));
        }
    };
    for ([_]jsonl.Format{ .minified, .pretty }) |format| {
        for ([_]bool{ false, true }) |separated| {
            var output: std.Io.Writer.Allocating = .init(testing.allocator);
            defer output.deinit();
            var calls: usize = 0;
            var writer: jsonl.Writer(Changing) = .init(&output.writer, .{
                .bound = .{ .gpa = testing.allocator, .max_line_bytes = .fromRaw(3) },
                .format = format,
                .record_separator = separated,
            });
            defer writer.deinit();
            try writer.write(.{ .calls = &calls });
            try testing.expectEqualStrings(if (separated) "\x1e\"x\"\n" else "\"x\"\n", output.written());
            try testing.expectEqual(@as(usize, 1), calls);
            try testing.expectEqual(@as(u64, 1), writer.count);
            try testing.expectError(error.LineTooLong, writer.write(.{ .calls = &calls }));
            try testing.expectEqual(@as(usize, 2), calls);
            try testing.expectEqual(@as(u64, 1), writer.count);
            try testing.expectEqualStrings(if (separated) "\x1e\"x\"\n" else "\"x\"\n", output.written());
        }
    }
}

test "bounded writer scratch survives allocation failures and reuses capacity" {
    const Case = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var output: std.Io.Writer.Allocating = .init(testing.allocator);
            defer output.deinit();
            var writer: jsonl.Writer([]const u8) = .init(&output.writer, .{
                .bound = .{ .gpa = allocator, .max_line_bytes = .fromRaw(4096) },
                .record_separator = true,
            });
            defer writer.deinit();
            writer.write("x") catch |err| {
                try testing.expectEqual(@as(usize, 0), output.written().len);
                try testing.expectEqual(@as(u64, 0), writer.count);
                return err;
            };
            const before = output.written().len;
            writer.write(&@as([2048]u8, @splat('y'))) catch |err| {
                try testing.expectEqual(before, output.written().len);
                try testing.expectEqual(@as(u64, 1), writer.count);
                return err;
            };
            try writer.write("z");
            try testing.expectEqual(@as(u64, 3), writer.count);
            try testing.expect(std.mem.endsWith(u8, output.written(), "\x1e\"z\"\n"));
        }
    };
    var no_resize: shakedown.alloc.NoResize = .init(testing.allocator);
    try testing.checkAllAllocationFailures(no_resize.allocator(), Case.run, .{});

    var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var writer: jsonl.Writer([]const u8) = .init(&output.writer, .{
        .bound = .{ .gpa = failing.allocator(), .max_line_bytes = .fromRaw(64) },
    });
    defer writer.deinit();
    try testing.expectError(error.OutOfMemory, writer.write("first"));
    try testing.expectEqual(@as(usize, 0), output.written().len);
    failing.fail_index = std.math.maxInt(usize);
    try writer.write("second");
    const allocations = failing.alloc_index;
    failing.fail_index = allocations;
    try writer.write("third");
    try testing.expectEqual(allocations, failing.alloc_index);
    try testing.expectEqualStrings("\"second\"\n\"third\"\n", output.written());
    try testing.expectEqual(@as(u64, 2), writer.count);
}

test "bounded writer keeps a codec's refusal distinct from allocation failure" {
    const Refusing = struct {
        pub const Self = @This();
        pub fn strandSerialize(_: Self, access: anytype) @TypeOf(access.*).Error!void {
            return access.reject(1);
        }
    };
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var writer: jsonl.Writer(Refusing) = .init(&output.writer, .{
        .bound = .{ .gpa = testing.allocator, .max_line_bytes = .fromRaw(64) },
        .record_separator = true,
    });
    defer writer.deinit();
    try testing.expectError(error.CustomRejected, writer.write(.{}));
    try testing.expectEqual(@as(usize, 0), output.written().len);
    try testing.expectEqual(@as(u64, 0), writer.count);
    var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    var starved: jsonl.Writer([]const u8) = .init(&output.writer, .{
        .bound = .{ .gpa = failing.allocator(), .max_line_bytes = .fromRaw(64) },
    });
    defer starved.deinit();
    try testing.expectError(error.OutOfMemory, starved.write("x"));
    try testing.expectEqual(@as(usize, 0), output.written().len);
}

test "bounded writer on a file preserves batch and sync policies" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "bounded.jsonl", .{ .read = true });
    defer file.close(io);
    var buffer: [128]u8 = undefined;
    var dest = file.writer(io, &buffer);
    var writer: jsonl.Writer([]const u8) = .initFile(&dest, .{
        .writer = .{ .bound = .{ .gpa = testing.allocator, .max_line_bytes = .fromRaw(3) } },
        .sync = .per_batch,
    });
    defer writer.deinit();
    try testing.expectError(error.LineTooLong, writer.writeAll(&.{ "x", "too long", "y" }));
    try testing.expectEqual(@as(u64, 1), writer.count);
    try testing.expectEqual(@as(u64, 0), try file.length(io));
    try writer.writeAll(&.{"y"});
    try testing.expectEqual(@as(u64, 2), writer.count);
    var read_buffer: [128]u8 = undefined;
    var reader = file.reader(io, &read_buffer);
    try testing.expectEqualStrings("\"x\"\n\"y\"\n", try reader.interface.take(8));
}

test "a pretty prefix at its byte bound ends without inventing a joined line" {
    for ([_]bool{ false, true }) |separated| {
        const input = if (separated) "\x1e[\n" else "[\n";
        for ([_]bool{ false, true }) |require_terminator| {
            for ([_]bool{ false, true }) |streamed| {
                var fixed: std.Io.Reader = .fixed(input);
                var buffer: [2]u8 = undefined;
                var chunks: fixtures.Chunked = .init(input, &buffer, 1);
                var reader: jsonl.Reader(json.Value) = .init(testing.allocator, if (streamed) &chunks.interface else &fixed, .{
                    .format = .pretty,
                    .record_separator = separated,
                    .max_line_bytes = .fromRaw(1),
                    .require_terminator = require_terminator,
                });
                defer reader.deinit();
                if (require_terminator) {
                    try testing.expectEqual(null, try reader.next());
                    try testing.expect(reader.lines.unfinished);
                } else {
                    try testing.expectError(error.MalformedLine, reader.next());
                    try testing.expectEqual(error.SyntaxError, reader.lines.fault.err.?);
                }
                try testing.expectEqual(@as(u64, 1), reader.lines.number);
                try testing.expectEqual(@as(u64, 0), reader.lines.recordStart().offset);
                try testing.expectEqual(@as(u64, 0), reader.lines.recordStart().lines_before);
                try testing.expectEqual(@as(u64, input.len), reader.lines.consumed);
            }
        }
    }
}

test "a pretty join past its byte bound counts the discarded physical line" {
    for ([_]bool{ false, true }) |streamed| {
        const input = "[\n]\n0\n";
        var fixed: std.Io.Reader = .fixed(input);
        var buffer: [2]u8 = undefined;
        var chunks: fixtures.Chunked = .init(input, &buffer, 1);
        var reader: jsonl.Reader(json.Value) = .init(testing.allocator, if (streamed) &chunks.interface else &fixed, .{
            .format = .pretty,
            .max_line_bytes = .fromRaw(1),
        });
        defer reader.deinit();
        try testing.expectError(error.LineTooLong, reader.next());
        try testing.expectEqual(@as(u64, 1), reader.lines.fault.line);
        try testing.expectEqual(@as(u64, 0), reader.lines.offset);
        const after = (try reader.next()).?;
        try testing.expectEqual(@as(u64, 3), after.number);
        try testing.expectEqual(@as(u64, 4), after.offset);
        try testing.expectEqualStrings("0", after.line);
    }
}

test "an unfinished pretty record keeps its rewind point after complete records" {
    var fixture = try fixtures.Fixture.init("{}\n[\n", 64);
    defer fixture.deinit();
    var reader: jsonl.Reader(json.Value) = .init(testing.allocator, &fixture.reader.interface, .{
        .format = .pretty,
        .max_line_bytes = .fromRaw(3),
        .require_terminator = true,
    });
    defer reader.deinit();
    try testing.expectEqualStrings("{}", (try reader.next()).?.line);
    try testing.expectEqual(null, try reader.next());
    const start = reader.lines.recordStart();
    try testing.expectEqual(@as(u64, 3), start.offset);
    try testing.expectEqual(@as(u64, 1), start.lines_before);
    try testing.expect(reader.lines.unfinished);
    try fixture.write_file.writePositionalAll(testing.io, "]\n", 5);
    try fixture.reader.seekTo(start.offset);
    reader.lines.reset(start);
    const completed = (try reader.next()).?;
    try testing.expectEqualStrings("[\n]", completed.line);
    try testing.expectEqual(@as(u64, 2), completed.number);
    try testing.expectEqual(@as(u64, 3), completed.offset);
    try testing.expectEqual(@as(usize, 0), completed.value.array.len);
}

/// A schema that reaches itself: decoded by recursion, one level per level
/// of the line.
pub const Nested = struct { kids: []const Nested = &.{} };

/// `levels` nested `Nested`s as one line.
fn nestedNesteds(allocator: std.mem.Allocator, levels: usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    for (0..levels) |_| try out.writer.writeAll("{\"kids\":[");
    try out.writer.writeAll("{}");
    for (0..levels) |_| try out.writer.writeAll("]}");
    try out.writer.writeByte('\n');
    return out.toOwnedSlice();
}

test "a recursive schema nested past the depth limit is a malformed line, not a crash" {
    // Deep enough to overflow the stack were it decoded by recursion without
    // a bound, and well inside the default line bound.
    const deep = try nestedNesteds(testing.allocator, 50_000);
    defer testing.allocator.free(deep);
    const fits = try nestedNesteds(testing.allocator, 200);
    defer testing.allocator.free(fits);
    const input = try std.mem.concat(testing.allocator, u8, &.{ deep, fits });
    defer testing.allocator.free(input);

    // Each level is an object and an array, and the innermost is an object.
    // A field left out takes its default, which is copied a level deeper.
    const parse: json.ParseOptions = .{ .limits = .{ .depth = 402 } };
    for ([_]jsonl.Format{ .minified, .pretty }) |format| {
        var source: std.Io.Reader = .fixed(input);
        var reader: jsonl.Reader(Nested) = .init(testing.allocator, &source, .{ .format = format, .parse = parse });
        defer reader.deinit();
        try testing.expectError(error.MalformedLine, reader.next());
        try testing.expectEqual(@as(?core.DecodeError, error.DepthLimit), reader.lines.fault.err);
        try testing.expectEqual(@as(usize, 1), (try reader.next()).?.value.kids.len);
        try testing.expect(try reader.next() == null);
    }

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const line = fits[0 .. fits.len - 1];
    try testing.expectError(error.DepthLimit, json.parseLeaky(Nested, arena.allocator(), line, .{ .limits = .{ .depth = 401 } }));
    _ = try json.parseLeaky(Nested, arena.allocator(), line, parse);
}

test "a backward read holds a recursive schema to the depth limit" {
    const deep = try nestedNesteds(testing.allocator, 50_000);
    defer testing.allocator.free(deep);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "log", .data = deep });
    const file = try tmp.dir.openFile(testing.io, "log", .{});
    defer file.close(testing.io);
    var source = file.reader(testing.io, &.{});
    var tail = try jsonl.Tail(Nested).init(testing.allocator, &source, .{});
    defer tail.deinit();
    try testing.expectError(error.MalformedLine, tail.prev());
    try testing.expectEqual(@as(?core.DecodeError, error.DepthLimit), tail.fault.err);
}

test "policy types are the same for every record type" {
    const A = struct { a: u8 };
    const B = struct { b: []const u8 };
    comptime {
        aegis.assert.invariant(jsonl.Reader(A).Options == jsonl.Reader(B).Options, "Reader's options");
        aegis.assert.invariant(jsonl.Reader(A) == jsonl.Reading(.{}).Reader(A), "The default shape's reader");
        aegis.assert.invariant(jsonl.Reader(A).NextError == jsonl.Reader(B).NextError, "Reader's errors");
        aegis.assert.invariant(jsonl.Writer(A).Options == jsonl.Writer(B).Options, "Writer's options");
        aegis.assert.invariant(jsonl.Writer(A).FileOptions == jsonl.Writer(B).FileOptions, "Writer's options over a file");
        aegis.assert.invariant(jsonl.Tail(A).Options == jsonl.Tail(B).Options, "Tail's options");
        aegis.assert.invariant(jsonl.Follower(A).Options == jsonl.Follower(B).Options, "Follower's options");
        aegis.assert.invariant(jsonl.Follower(A).Checkpoint == jsonl.Follower(B).Checkpoint, "Follower's checkpoint");
    }
}

/// Lines that are each a record of four texts aligned to 32.
const aligned_lines = struct {
    const T = struct {
        a: []align(32) const u8,
        b: []align(32) const u8,
        c: []align(32) const u8,
        d: []align(32) const u8,
    };
    const text = "twenty-four bytes of it.";
    const record = "{\"a\":\"" ++ text ++ "\",\"b\":\"" ++ text ++ "\",\"c\":\"" ++ text ++ "\",\"d\":\"" ++ text ++ "\"}\n";

    /// What the decoder holds for two lines, or why it refused one.
    fn decode(gpa: std.mem.Allocator, limit: usize) !usize {
        const input: []const u8 = record ++ record;
        var decoder: jsonl.Decoder(T) = .init(gpa, .{ .parse = .{ .limits = .{ .allocation_bytes = .fromRaw(limit) } } });
        defer decoder.deinit();
        var at: usize = 0;
        for (0..2) |_| {
            const pushed = decoder.push(input[at..]);
            at += pushed.consumed;
            switch (pushed.status) {
                .record => |line| try testing.expectEqualStrings(text, line.value.d),
                .failure => |err| return err,
                .need_input => return error.TestUnexpectedResult,
            }
        }
        return decoder.buffer.len + decoder.arena_resident_bytes;
    }
    /// What the owner of the last `n` lines of a file of them holds.
    fn last(gpa: std.mem.Allocator, n: usize) !usize {
        var lines: std.ArrayList(u8) = .empty;
        defer lines.deinit(testing.allocator);
        for (0..n) |_| try lines.appendSlice(testing.allocator, record);
        var fixture = try fixtures.Fixture.init(lines.items, 64);
        defer fixture.deinit();
        var tail: jsonl.Tail(T) = try .init(testing.allocator, &fixture.reader, .{});
        defer tail.deinit();
        var batch = try tail.last(gpa, n);
        defer batch.deinit();
        try testing.expectEqual(n, batch.value.len);
        for (batch.value) |value| try testing.expectEqualStrings(text, value.d);
        return batch.allocator_resident_bytes;
    }
};
test "a Decoder holds the same and is refused the same wherever the allocator's blocks lie" {
    var even: fixtures.Placed = .{ .offset = 0 };
    defer even.deinit();
    var odd: fixtures.Placed = .{ .offset = 8 };
    defer odd.deinit();
    var refused: usize = 0;
    var read: usize = 0;
    for (0..2048) |limit| {
        const held = aligned_lines.decode(even.allocator(), limit) catch |err| {
            try testing.expectEqual(error.AllocationLimit, err);
            try testing.expectError(err, aligned_lines.decode(odd.allocator(), limit));
            refused += 1;
            continue;
        };
        try testing.expectEqual(held, try aligned_lines.decode(odd.allocator(), limit));
        read += 1;
    }
    try testing.expect(refused != 0 and read != 0);
    try testing.expectEqualSlices(usize, even.sizes.items, odd.sizes.items);
}
test "Tail.last holds the same wherever the allocator's blocks lie" {
    var even: fixtures.Placed = .{ .offset = 0 };
    defer even.deinit();
    var odd: fixtures.Placed = .{ .offset = 8 };
    defer odd.deinit();
    // How many records it takes for an address to matter is the arena's to say.
    for (1..17) |n| try testing.expectEqual(try aligned_lines.last(even.allocator(), n), try aligned_lines.last(odd.allocator(), n));
    try testing.expectEqualSlices(usize, even.sizes.items, odd.sizes.items);
}

test "a line there was no memory for is returned whole and in its place by the next call" {
    const long = "{\"a\":\"" ++ @as([300]u8, @splat('x')) ++ "\"}";
    for ([_]bool{ false, true }) |separated| {
        // Before its separator a record that was torn, which is counted once.
        const input: []const u8 = if (separated) "\x1e{\"to\x1e" ++ long ++ "\n\x1e{}\n" else long ++ "\n{}\n";
        const place: u64 = if (separated) "\x1e{\"to".len else 0;
        var at: usize = 0;
        while (true) : (at += 1) {
            var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = at, .resize_fail_index = 0 });
            var buffer: [7]u8 = undefined;
            var chunked: fixtures.Chunked = .init(input, &buffer, 3);
            var lines: jsonl.LineReader = .init(failing.allocator(), &chunked.interface, .{ .record_separator = separated });
            defer lines.deinit();
            var refused = false;
            const first = (lines.next() catch |err| again: {
                try testing.expectEqual(error.OutOfMemory, err);
                refused = true;
                failing.fail_index = std.math.maxInt(usize);
                break :again try lines.next();
            }).?;
            try testing.expectEqualStrings(long, first.line);
            try testing.expectEqual(@as(u64, 1), first.number);
            try testing.expectEqual(place, first.offset);
            try testing.expectEqual(@as(u64, @intFromBool(separated)), lines.skipped);
            const second = (try lines.next()).?;
            try testing.expectEqualStrings("{}", second.line);
            try testing.expectEqual(@as(u64, 2), second.number);
            try testing.expectEqual(@as(?jsonl.RawLine, null), try lines.next());
            if (!refused) break;
        }
        // The line buffer is allocated, and grown.
        try testing.expect(at >= 2);
    }
}

test "a line there was no memory to join is joined by the same call, or read by next" {
    const long = "\"a\":\"" ++ @as([300]u8, @splat('x')) ++ "\"";
    const input = "{\n" ++ long ++ "\n}\n";
    for ([_]bool{ false, true }) |again| {
        var stopped: usize = 0;
        var at: usize = 0;
        while (true) : (at += 1) {
            var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = at, .resize_fail_index = 0 });
            var buffer: [7]u8 = undefined;
            var chunked: fixtures.Chunked = .init(input, &buffer, 3);
            var lines: jsonl.LineReader = .init(failing.allocator(), &chunked.interface, .{});
            defer lines.deinit();
            var refused = false;
            const first = (lines.next() catch |err| retry: {
                try testing.expectEqual(error.OutOfMemory, err);
                refused = true;
                failing.fail_index = std.math.maxInt(usize);
                break :retry try lines.next();
            }).?;
            try testing.expectEqualStrings("{", first.line);
            if (lines.join(first.number, first.line)) |joined| {
                try testing.expectEqualStrings("{\n" ++ long, joined.grown);
            } else |err| {
                try testing.expectEqual(error.OutOfMemory, err);
                stopped += 1;
                refused = true;
                failing.fail_index = std.math.maxInt(usize);
                if (again) {
                    const joined = try lines.join(first.number, first.line);
                    try testing.expectEqualStrings("{\n" ++ long, joined.grown);
                } else {
                    const second = (try lines.next()).?;
                    try testing.expectEqualStrings(long, second.line);
                    try testing.expectEqual(@as(u64, 2), second.number);
                    try testing.expectEqual(@as(u64, "{\n".len), second.offset);
                }
            }
            const last = (try lines.next()).?;
            try testing.expectEqualStrings("}", last.line);
            try testing.expectEqual(@as(u64, 3), last.number);
            try testing.expectEqual(@as(u64, input.len - "}\n".len), last.offset);
            if (!refused) break;
        }
        try testing.expect(stopped > 0);
    }
}

test "a pretty record there was no memory to join or to parse is read whole by the next call" {
    const note: [300]u8 = @splat('x');
    const input = "{\n\"kind\": \"a\",\n\"note\": \"\\t" ++ note ++ "\",\n\"span\":\n{\"id\": 7}\n}\n{\"kind\": \"\\tb\"}\n";
    var stopped: usize = 0;
    var unparsed: usize = 0;
    var at: usize = 0;
    while (true) : (at += 1) {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = at, .resize_fail_index = 0 });
        var buffer: [7]u8 = undefined;
        var chunked: fixtures.Chunked = .init(input, &buffer, 3);
        var reader: jsonl.Reader(Event) = .init(failing.allocator(), &chunked.interface, .{ .format = .pretty });
        defer reader.deinit();
        var refused = false;
        for ([_]struct { kind: []const u8, note: ?[]const u8, span: u32, number: u64, offset: u64 }{
            .{ .kind = "a", .note = "\t" ++ note, .span = 7, .number = 1, .offset = 0 },
            .{ .kind = "\tb", .note = null, .span = 0, .number = 7, .offset = input.len - "{\"kind\": \"\\tb\"}\n".len },
        }) |want| {
            const record = (reader.next() catch |err| again: {
                try testing.expectEqual(error.OutOfMemory, err);
                try testing.expect(!refused);
                refused = true;
                failing.fail_index = std.math.maxInt(usize);
                if (reader.lines.begun == .joined) stopped += 1;
                if (reader.lines.begun == .whole) unparsed += 1;
                break :again try reader.next();
            }).?;
            try testing.expectEqualStrings(want.kind, record.value.kind);
            try testing.expectEqualDeep(want.note, record.value.note);
            try testing.expectEqual(want.span, record.value.span.id);
            try testing.expectEqual(want.number, record.number);
            try testing.expectEqual(want.offset, record.offset);
        }
        try testing.expect((try reader.next()) == null);
        try testing.expectEqual(@as(u64, 0), reader.lines.skipped);
        if (!refused) break;
    }
    try testing.expect(stopped > 0);
    try testing.expect(unparsed > 0);
}

test "a record there was no memory to parse is returned by next, by nextRaw and by parse" {
    // With text that is unescaped, so that every record needs memory.
    const Text = struct { a: []const u8 };
    const Way = enum { next, next_raw, parse };
    for ([_]struct { input: []const u8, options: jsonl.Reader(Text).Options, whole: []const u8 }{
        .{ .input = "{\"a\":\"\\tb\"}\n{\"a\":\"\\tc\"}\n", .options = .{}, .whole = "{\"a\":\"\\tb\"}" },
        .{ .input = "\x1e{\"a\":\"\\tb\"}\n\x1e{\"a\":\"\\tc\"}\n", .options = .{ .record_separator = true }, .whole = "{\"a\":\"\\tb\"}" },
        .{ .input = "{\"a\":\"\\tb\"}\n{\"a\":\"\\tc\"}\n", .options = .{ .format = .pretty }, .whole = "{\"a\":\"\\tb\"}" },
        .{ .input = "{\n\"a\":\"\\tb\"}\n{\"a\":\"\\tc\"}\n", .options = .{ .format = .pretty }, .whole = "{\n\"a\":\"\\tb\"}" },
    }) |case| for ([_]usize{ 1, 64 }) |size| for ([_]Way{ .next, .next_raw, .parse }) |way| {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .resize_fail_index = 0 });
        var buffer: [64]u8 = undefined;
        var chunked: fixtures.Chunked = .init(case.input, buffer[0..size], size);
        var reader: jsonl.Reader(Text) = .init(failing.allocator(), &chunked.interface, case.options);
        defer reader.deinit();
        // The line buffer has room, so that the parse is what is refused.
        try reader.lines.line_buf.ensureTotalCapacity(256);
        failing.fail_index = failing.alloc_index;
        const raw = (try reader.nextRaw()).?;
        for (0..2) |_| try testing.expectError(error.OutOfMemory, reader.parse(raw));
        try testing.expectError(error.OutOfMemory, reader.next());
        failing.fail_index = std.math.maxInt(usize);
        const line = (switch (way) {
            .next => try reader.next(),
            .next_raw => again: {
                const whole = (try reader.nextRaw()).?;
                try testing.expectEqualStrings(case.whole, whole.line);
                break :again try reader.parse(whole);
            },
            .parse => try reader.parse(raw),
        }).?;
        try testing.expectEqualStrings("\tb", line.value.a);
        try testing.expectEqualStrings(case.whole, line.line);
        try testing.expectEqual(@as(u64, 1), line.number);
        try testing.expectEqual(@as(u64, 0), line.offset);
        try testing.expectEqualStrings("\tc", (try reader.next()).?.value.a);
        try testing.expect((try reader.next()) == null);
    };
}

test "a pretty record a blank line ended is refused once, over a parse there was no memory for" {
    const input = "{\"a\":\"\\tb\",\n\n{\"a\":\"\\tc\"}\n";
    const Text = struct { a: []const u8 };
    var at: usize = 0;
    while (true) : (at += 1) {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = at, .resize_fail_index = 0 });
        var buffer: [1]u8 = undefined;
        var chunked: fixtures.Chunked = .init(input, &buffer, 1);
        var reader: jsonl.Reader(Text) = .init(failing.allocator(), &chunked.interface, .{ .format = .pretty, .on_malformed = .skip });
        defer reader.deinit();
        var refused = false;
        const line = (reader.next() catch |err| again: {
            try testing.expectEqual(error.OutOfMemory, err);
            refused = true;
            failing.fail_index = std.math.maxInt(usize);
            break :again try reader.next();
        }).?;
        try testing.expectEqualStrings("\tc", line.value.a);
        try testing.expectEqual(@as(u64, 3), line.number);
        try testing.expectEqual(@as(u64, 1), reader.lines.skipped);
        try testing.expectEqual(@as(u64, 1), reader.lines.fault.line);
        if (!refused) break;
    }
}

test "a line given back is what next returns, and gone after a reset" {
    const input = "one\ntwo\nthree\n";
    var source: std.Io.Reader = .fixed(input);
    var lines: jsonl.LineReader = .init(testing.allocator, &source, .{});
    defer lines.deinit();
    const one = (try lines.next()).?;
    lines.giveBack(one);
    try testing.expectEqualDeep(one, (try lines.next()).?);
    try testing.expectEqual(null, lines.takeBack());
    lines.giveBack(one);
    try testing.expectEqualDeep(one, lines.takeBack().?);
    const two = (try lines.next()).?;
    try testing.expectEqualStrings("two", two.line);
    lines.giveBack(two);
    source.seek = 0;
    lines.reset(.{});
    try testing.expectEqualStrings("one", (try lines.next()).?.line);
}

test "a line there was no memory to push or to parse is what the next push or finish goes on with" {
    const Text = struct { a: []const u8 };
    const long = "{\"a\":\"\\n" ++ @as([300]u8, @splat('x')) ++ "\"}";
    const lines = "\xef\xbb\xbf" ++ long ++ "\n\n[\n{\"a\":\"\\tb\"}\n{\"a\":\"\\tc\"}";
    const expected = [_]struct { text: []const u8, number: u64, offset: u64 }{
        .{ .text = "\n" ++ @as([300]u8, @splat('x')), .number = 1, .offset = 3 },
        .{ .text = "\tb", .number = 4, .offset = 3 + long.len + "\n\n[\n".len },
        .{ .text = "\tc", .number = 5, .offset = 3 + long.len + "\n\n[\n{\"a\":\"\\tb\"}\n".len },
    };
    // The last line with its terminator, held by a push, and without, by finish.
    for ([_][]const u8{ lines, lines ++ "\n" }) |input| for ([_]usize{ 1, 7, 100, input.len }) |chunk| {
        var at: usize = 0;
        while (true) : (at += 1) {
            var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = at, .resize_fail_index = 0 });
            var decoder: jsonl.Decoder(Text) = .init(failing.allocator(), .{ .on_malformed = .skip });
            defer decoder.deinit();
            var refused = false;
            var read: usize = 0;
            var taken: usize = 0;
            while (true) {
                const ending = taken == input.len;
                const result = if (ending) decoder.finish() else decoder.push(input[taken..@min(input.len, taken + chunk)]);
                taken += result.consumed;
                switch (result.status) {
                    .need_input => if (ending) break,
                    .failure => |err| {
                        try testing.expectEqual(error.OutOfMemory, err);
                        try testing.expect(!refused);
                        refused = true;
                        failing.fail_index = std.math.maxInt(usize);
                    },
                    .record => |record| {
                        try testing.expect(read < expected.len);
                        try testing.expectEqualStrings(expected[read].text, record.value.a);
                        try testing.expectEqual(expected[read].number, record.number);
                        try testing.expectEqual(expected[read].offset, record.offset);
                        read += 1;
                    },
                }
            }
            try testing.expectEqual(expected.len, read);
            try testing.expectEqual(@as(u64, 1), decoder.skipped);
            try testing.expectEqual(error.Finished, decoder.push("{}").status.failure);
            if (!refused) break;
        }
        // The line buffer, and what each line's text is unescaped into.
        try testing.expect(at >= 2);
    };
}

test "a pushed line there is never memory for is held through every call" {
    const Text = struct { a: []const u8 };
    var failing: testing.FailingAllocator = .init(testing.allocator, .{ .resize_fail_index = 0 });
    var decoder: jsonl.Decoder(Text) = .init(failing.allocator(), .{});
    defer decoder.deinit();
    const input = "{\"a\":\"\\nb\"}\n";
    for (input[0 .. input.len - 1]) |*byte| try testing.expect(decoder.push(byte[0..1]).status == .need_input);
    failing.fail_index = failing.alloc_index;
    const first = decoder.push("\n{}\n");
    try testing.expectEqual(@as(usize, 1), first.consumed);
    try testing.expectEqual(error.OutOfMemory, first.status.failure);
    for ([_][]const u8{ "{}\n", "" }) |more| {
        const result = decoder.push(more);
        try testing.expectEqual(@as(usize, 0), result.consumed);
        try testing.expectEqual(error.OutOfMemory, result.status.failure);
    }
    for (0..2) |_| try testing.expectEqual(error.OutOfMemory, decoder.finish().status.failure);
    failing.fail_index = std.math.maxInt(usize);
    try testing.expectEqualStrings("\nb", decoder.finish().status.record.value.a);
    try testing.expect(decoder.finish().status == .need_input);
}

test "a read that fails while a byte-order mark is looked for leaves the mark for the next call" {
    const mark = "\xef\xbb\xbf";
    for ([_]bool{ false, true }) |separated| {
        const input: []const u8 = if (separated) mark ++ "\x1e{\"kind\":\"a\"}\n" else mark ++ "{\"kind\":\"a\"}\n";
        // How many reads there are up to the first past the mark, by the buffer.
        for ([_]struct { buffer: usize, reads: u32 }{
            .{ .buffer = 1, .reads = 4 },
            .{ .buffer = 2, .reads = 2 },
            .{ .buffer = 4, .reads = 1 },
            .{ .buffer = 64, .reads = 1 },
        }) |case| {
            var n: u32 = 1;
            while (n <= case.reads) : (n += 1) {
                var fixture = try fixtures.Fixture.init(input, case.buffer);
                defer fixture.deinit();
                const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{ .plan = &.{.{
                    .at = .{ .nth = .{ .call = .fileReadPositional, .n = n } },
                    .fault = .{ .fail = error.InputOutput },
                }} });
                defer fio.deinit();
                var source = fixture.file.reader(fio.io(), fixture.buffer);
                var reader: jsonl.Reader(Event) = .init(testing.allocator, &source.interface, .{ .record_separator = separated });
                defer reader.deinit();
                try testing.expectError(error.ReadFailed, reader.next());
                const line = (try reader.next()).?;
                try testing.expectEqualStrings("a", line.value.kind);
                try testing.expectEqual(@as(u64, 1), line.number);
                try testing.expectEqual(@as(u64, mark.len), line.offset);
                try testing.expectEqual(@as(u64, 0), reader.lines.skipped);
                try testing.expect(try reader.next() == null);
            }
        }
    }
    // The front of a mark that is not one begins the line, taken before the
    // read that fails or not.
    var fixture = try fixtures.Fixture.init("\xef\xbb{}\n", 1);
    defer fixture.deinit();
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{ .plan = &.{.{
        .at = .{ .nth = .{ .call = .fileReadPositional, .n = 3 } },
        .fault = .{ .fail = error.InputOutput },
    }} });
    defer fio.deinit();
    var source = fixture.file.reader(fio.io(), fixture.buffer);
    var lines: jsonl.LineReader = .init(testing.allocator, &source.interface, .{});
    defer lines.deinit();
    try testing.expectError(error.ReadFailed, lines.next());
    const line = (try lines.next()).?;
    try testing.expectEqualStrings("\xef\xbb{}", line.line);
    try testing.expectEqual(@as(u64, 0), line.offset);
}
