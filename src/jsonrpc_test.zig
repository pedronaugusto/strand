//! JSON-RPC messages read and written: what is a message, what is refused and
//! with which code, and that a message read is written back as itself.
const std = @import("std");
const testing = std.testing;
const shakedown = @import("shakedown");
const gen = shakedown.gen;
const strand = @import("strand.zig");
const json = strand.json;
const jsonrpc = strand.jsonrpc;

fn expectRefused(bytes: []const u8, code: jsonrpc.Code, id: ?jsonrpc.Id, options: jsonrpc.DecodeOptions) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var why: jsonrpc.Diagnostics = .{};
    var with = options;
    with.diagnostics = &why;
    try testing.expectError(if (code == .parse_error) error.Malformed else error.Invalid, jsonrpc.decode(arena.allocator(), bytes, with));
    try testing.expectEqual(code, why.code);
    try testing.expectEqualDeep(id, why.id);
    try testing.expect(why.reason.len != 0);
}

test "a request's id and params are read, its params as written" {
    const m = try jsonrpc.decode(testing.failing_allocator, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"list\",\"params\":{\"cursor\": \"a\"}}", .{});
    try testing.expect(m.request.id.eql(.{ .integer = 7 }));
    try testing.expectEqualStrings("list", m.request.method);
    try testing.expectEqualStrings("{\"cursor\": \"a\"}", m.request.params.?);
}

test "members come in any order and spacing, and unknown ones are passed over" {
    const m = try jsonrpc.decode(testing.failing_allocator, " { \"method\" : \"ping\" ,\"x\":[1,{\"y\":null}], \"id\" : \"a\",\n\"jsonrpc\":\"2.0\" } ", .{});
    try testing.expectEqualStrings("a", m.request.id.string);
    try testing.expectEqualStrings("ping", m.request.method);
    try testing.expectEqual(@as(?[]const u8, null), m.request.params);
}

test "an escaped method and string id are unescaped onto the arena" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const escaped = "{\"jsonrpc\":\"2.0\",\"\\u0069d\":\"l\\u0069sten:0\",\"method\":\"tools\\/call\"}";
    const m = try jsonrpc.decode(arena.allocator(), escaped, .{});
    try testing.expectEqualStrings("tools/call", m.request.method);
    try testing.expect(m.request.id.eql(.{ .string = "listen:0" }));
    try testing.expect(!m.request.id.eql(.{ .integer = 0 }));
    try testing.expectError(error.OutOfMemory, jsonrpc.decode(testing.failing_allocator, escaped, .{}));
}

test "a notification has no id" {
    const m = try jsonrpc.decode(testing.failing_allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}", .{});
    try testing.expectEqualStrings("initialized", m.notification.method);
    try testing.expectEqual(@as(?[]const u8, null), m.notification.params);
}

test "a result is any value, and a failure's id may be null and its code any integer" {
    const r = try jsonrpc.decode(testing.failing_allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":null}", .{});
    try testing.expectEqualStrings("null", r.result.result);
    const f = try jsonrpc.decode(testing.failing_allocator, "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"Parse error\",\"data\":[1]}}", .{});
    try testing.expectEqual(@as(?jsonrpc.Id, null), f.failure.id);
    try testing.expectEqual(jsonrpc.Code.parse_error, f.failure.code);
    try testing.expectEqualStrings("Parse error", f.failure.message);
    try testing.expectEqualStrings("[1]", f.failure.data.?);
    const busy: jsonrpc.Code = @fromBackingInt(-1);
    const peer = try jsonrpc.decode(testing.failing_allocator, "{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"message\":\"x\",\"code\":-1}}", .{});
    try testing.expect(peer.failure.code == busy);
}

test "what is not JSON is a parse error, and what is not a message is invalid and names its id" {
    const invalid = jsonrpc.Code.invalid_request;
    for ([_]struct { []const u8, jsonrpc.Code, ?jsonrpc.Id }{
        .{ "", .parse_error, null },
        .{ "{\"jsonrpc\":\"2.0\",", .parse_error, null },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"a\"} x", .parse_error, null },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"a\",\"params\":[01]}", .parse_error, null },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"\xff\"}", .parse_error, null },
        .{ "\"hello\"", invalid, null },
        .{ "{\"id\":1,\"method\":\"a\"}", invalid, .{ .integer = 1 } },
        .{ "{\"jsonrpc\":\"1.0\",\"id\":\"q\",\"method\":\"a\"}", invalid, .{ .string = "q" } },
        .{ "{\"jsonrpc\":2.0,\"id\":\"q\",\"method\":\"a\"}", invalid, .{ .string = "q" } },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"a\"}", invalid, null },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1.5,\"method\":\"a\"}", invalid, null },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":true,\"method\":\"a\"}", invalid, null },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":9223372036854775808,\"method\":\"a\"}", invalid, null },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":7}", invalid, .{ .integer = 3 } },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"a\",\"params\":5}", invalid, .{ .integer = 3 } },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"a\",\"result\":5}", invalid, .{ .integer = 3 } },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"a\",\"method\":\"b\"}", invalid, null },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{},\"error\":{\"code\":1,\"message\":\"\"}}", invalid, .{ .integer = 3 } },
        .{ "{\"jsonrpc\":\"2.0\",\"result\":{}}", invalid, null },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":null,\"result\":{}}", invalid, null },
        .{ "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":1,\"message\":\"\"}}", invalid, null },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":4,\"error\":{\"code\":\"x\",\"message\":\"\"}}", invalid, .{ .integer = 4 } },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":4,\"error\":{\"code\":1}}", invalid, .{ .integer = 4 } },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":4,\"error\":7}", invalid, .{ .integer = 4 } },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":4,\"error\":{\"message\":\"\"}}", invalid, .{ .integer = 4 } },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":4}", invalid, .{ .integer = 4 } },
        .{ "{\"jsonrpc\":\"2.0\",\"params\":{}}", invalid, null },
    }) |case| try expectRefused(case[0], case[1], case[2], .{});
}

test "a member of an error given twice is refused, however it is spelled" {
    for ([_][]const u8{
        "\"code\":1,\"message\":\"a\",\"code\":1",
        "\"code\":1,\"message\":\"a\",\"message\":\"b\"",
        "\"code\":1,\"message\":\"a\",\"data\":null,\"data\":2",
        "\"code\":1,\"message\":\"a\",\"c\\u006fde\":2",
    }) |members| {
        var buffer: [128]u8 = undefined;
        const bytes = try std.mem.print(&buffer, "{{\"jsonrpc\":\"2.0\",\"id\":4,\"error\":{{{s}}}}}", .{members});
        var why: jsonrpc.Diagnostics = .{};
        try testing.expectError(error.Invalid, jsonrpc.decode(testing.failing_allocator, bytes, .{ .diagnostics = &why }));
        try testing.expectEqual(jsonrpc.Code.invalid_request, why.code);
        try testing.expectEqualStrings("a member of the error is given twice", why.reason);
        try testing.expect(why.id.?.eql(.{ .integer = 4 }));
    }
    // A name JSON-RPC does not give an error is passed over, twice too.
    const m = try jsonrpc.decode(testing.failing_allocator, "{\"jsonrpc\":\"2.0\",\"id\":4,\"error\":{\"x\":1,\"code\":1,\"x\":2,\"message\":\"a\"}}", .{});
    try testing.expectEqualStrings("a", m.failure.message);
}

test "an optional version still refuses 1.0" {
    const bare = "{\"id\":1,\"method\":\"a\"}";
    const m = try jsonrpc.decode(testing.failing_allocator, bare, .{ .version = .optional });
    try testing.expectEqualStrings("a", m.request.method);
    try expectRefused(bare, .invalid_request, .{ .integer = 1 }, .{});
    for ([_][]const u8{ "\"1.0\"", "\"2\"", "2.0", "null" }) |version| {
        var buffer: [64]u8 = undefined;
        const bytes = try std.mem.print(&buffer, "{{\"jsonrpc\":{s},\"id\":1,\"method\":\"a\"}}", .{version});
        try expectRefused(bytes, .invalid_request, .{ .integer = 1 }, .{ .version = .optional });
    }
}

/// A user's text cut between the halves of a surrogate pair, and a byte that is
/// not UTF-8.
const not_unicode = [_][]const u8{ "\\ud83d", "\xff" };

test "text that is not Unicode is refused, and read where the caller says so" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const replacing: jsonrpc.DecodeOptions = .{ .invalid_unicode = .replace };
    for (not_unicode) |text| {
        const change = try a.print("{{\"jsonrpc\":\"2.0\",\"method\":\"didChange\",\"params\":{{\"text\":\"{s}\"}}}}", .{text});
        try expectRefused(change, .parse_error, null, .{});
        const notification = (try jsonrpc.decode(testing.failing_allocator, change, replacing)).notification;
        // As it was written: whoever reads it says what of it they take.
        try testing.expectEqualStrings(try a.print("{{\"text\":\"{s}\"}}", .{text}), notification.params.?);
        const Change = struct { text: []const u8 };
        try testing.expectEqualStrings("\u{fffd}", (try json.parseLeaky(Change, a, notification.params.?, .{ .invalid_unicode = .replace })).text);

        const named = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"m{s}\"}}", .{text});
        try testing.expectEqualStrings("m\u{fffd}", (try jsonrpc.decode(a, named, replacing)).request.method);
        const failed = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{{\"code\":1,\"message\":\"{s}\",\"data\":\"{s}\"}}}}", .{ text, text });
        try testing.expectEqualStrings("\u{fffd}", (try jsonrpc.decode(a, failed, replacing)).failure.message);
        // An answer to it would name another id.
        const unnamed = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":\"{s}\",\"method\":\"m\"}}", .{text});
        try expectRefused(unnamed, .invalid_request, null, replacing);

        const batch = try a.print("[{s},{s}]", .{ change, unnamed });
        try testing.expectError(error.Malformed, jsonrpc.decodeBatch(a, batch, .{}));
        const elements = try jsonrpc.decodeBatch(a, batch, replacing);
        try testing.expectEqualStrings("didChange", elements[0].read.message.notification.method);
        try testing.expectEqual(jsonrpc.Code.invalid_request, elements[1].read.refused.code);
    }
}

test "a batch where one message was asked for is refused as one" {
    var why: jsonrpc.Diagnostics = .{};
    try testing.expectError(error.Invalid, jsonrpc.decode(testing.failing_allocator, " [{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"a\"}]", .{ .diagnostics = &why }));
    try testing.expectEqual(jsonrpc.Code.invalid_request, why.code);
    try testing.expectEqualStrings("a batch, where one message was asked for", why.reason);
}

test "a batch's elements are read each on its own" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const batch =
        \\[{"jsonrpc":"2.0","id":1,"method":"list"},
        \\ {"jsonrpc":"2.0","method":"cancelled","params":{"id":0}},
        \\ {"jsonrpc":"2.0","id":2,"result":{}},
        \\ {"jsonrpc":"1.0","id":"q","method":"ping"},
        \\ 7]
    ;
    const elements = try jsonrpc.decodeBatch(arena.allocator(), batch, .{});
    try testing.expectEqual(@as(usize, 5), elements.len);
    try testing.expectEqualStrings("list", elements[0].read.message.request.method);
    try testing.expectEqualStrings("cancelled", elements[1].read.message.notification.method);
    try testing.expect(elements[2].read.message.result.id.eql(.{ .integer = 2 }));
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{}}", elements[2].bytes);
    try testing.expectEqual(jsonrpc.Code.invalid_request, elements[3].read.refused.code);
    try testing.expect(elements[3].read.refused.id.?.eql(.{ .string = "q" }));
    try testing.expectEqual(jsonrpc.Code.invalid_request, elements[4].read.refused.code);
    try testing.expectEqual(@as(?jsonrpc.Id, null), elements[4].read.refused.id);
}

test "a batch that is not JSON, empty, past a limit or not an array is refused whole" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]struct { []const u8, jsonrpc.DecodeError, jsonrpc.Code }{
        .{ "[{\"jsonrpc\":\"2.0\",", error.Malformed, .parse_error },
        .{ "[01]", error.Malformed, .parse_error },
        .{ "", error.Malformed, .parse_error },
        .{ " \n", error.Malformed, .parse_error },
        .{ "garbage", error.Malformed, .parse_error },
        .{ "{\"jsonrpc\":", error.Malformed, .parse_error },
        .{ "{} {}", error.Malformed, .parse_error },
        .{ "7", error.Invalid, .invalid_request },
        .{ "[]", error.Invalid, .invalid_request },
        .{ "[1,2,3,4,5]", error.Invalid, .invalid_request },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}", error.Invalid, .invalid_request },
    }) |case| {
        var why: jsonrpc.Diagnostics = .{};
        try testing.expectError(case[1], jsonrpc.decodeBatch(arena.allocator(), case[0], .{ .limits = .{ .container_items = 4 }, .diagnostics = &why }));
        try testing.expectEqual(case[2], why.code);
        try testing.expect(why.reason.len != 0);
    }
    try testing.expect(jsonrpc.isBatch(" \n[{}]"));
    try testing.expect(!jsonrpc.isBatch("{}"));
    try testing.expect(!jsonrpc.isBatch(""));
}

test "a message past a limit is invalid, and is read under a larger one" {
    const bytes = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"m\",\"params\":[1,2,3,4,5,6,7]}";
    var why: jsonrpc.Diagnostics = .{};
    try testing.expectError(error.Invalid, jsonrpc.decode(testing.failing_allocator, bytes, .{ .limits = .{ .input_bytes = .fromRaw(bytes.len - 1) }, .diagnostics = &why }));
    try testing.expectEqualStrings("the message is past a limit", why.reason);
    _ = try jsonrpc.decode(testing.failing_allocator, bytes, .{ .limits = .{ .input_bytes = .fromRaw(bytes.len) }, .diagnostics = &why });
    // What an earlier call left is cleared by the next.
    try testing.expectEqualStrings("", why.reason);
    // The message's own id is in the message, and not in what says why one failed.
    try testing.expectEqual(@as(?jsonrpc.Id, null), why.id);
}

test "an id outside an envelope is read as one inside it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect((try jsonrpc.idFrom(a, "-3", .{})).eql(.{ .integer = -3 }));
    try testing.expect((try jsonrpc.idFrom(a, "\"\\u0061\"", .{})).eql(.{ .string = "a" }));
    for ([_][]const u8{ "", "null", "1.0", "true", "[1]", "\"" }) |other|
        try testing.expectError(error.Invalid, jsonrpc.idFrom(a, other, .{}));
}

/// `message` as its writer writes it.
fn write(w: *std.Io.Writer, message: jsonrpc.Message, options: jsonrpc.WriteOptions) std.Io.Writer.Error!void {
    switch (message) {
        .request => |m| try jsonrpc.writeRequest(w, m, options),
        .notification => |m| try jsonrpc.writeNotification(w, m, options),
        .result => |m| try jsonrpc.writeResult(w, m, options),
        .failure => |m| try jsonrpc.writeFailure(w, m, options),
    }
}

test "each message is written on one line, its version left out where that is asked" {
    for ([_]struct { jsonrpc.Message, []const u8 }{
        .{ .{ .request = .{ .id = .{ .string = "a\"b" }, .method = "call", .params = "{\"name\":\"x\"}" } }, "\"id\":\"a\\\"b\",\"method\":\"call\",\"params\":{\"name\":\"x\"}}" },
        .{ .{ .notification = .{ .method = "progress", .params = null } }, "\"method\":\"progress\"}" },
        .{ .{ .result = .{ .id = .{ .integer = -3 }, .result = "{}" } }, "\"id\":-3,\"result\":{}}" },
        .{ .{ .failure = .{ .id = null, .code = .invalid_request, .message = "bad\nline", .data = "[1]" } }, "\"id\":null,\"error\":{\"code\":-32600,\"message\":\"bad\\nline\",\"data\":[1]}}" },
    }) |case| {
        var buffer: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buffer);
        try write(&w, case[0], .{});
        try testing.expect(std.mem.startsWith(u8, w.buffered(), "{\"jsonrpc\":\"2.0\","));
        try testing.expectEqualStrings(case[1], w.buffered()["{\"jsonrpc\":\"2.0\",".len..]);
        w = .fixed(&buffer);
        try write(&w, case[0], .{ .version = .omit });
        try testing.expectEqualStrings("{", w.buffered()[0..1]);
        try testing.expectEqualStrings(case[1], w.buffered()[1..]);
    }
}

test "text that is not UTF-8 is written as JSON, its bad bytes replaced" {
    var buffer: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try jsonrpc.writeNotification(&w, .{ .method = "a\x01\xff", .params = null }, .{ .version = .omit });
    try testing.expectEqualStrings("{\"method\":\"a\\u0001\u{FFFD}\"}", w.buffered());
}

test "a result written in place is the response writeResult writes" {
    var buffers: [2][128]u8 = undefined;
    var in_place: std.Io.Writer = .fixed(&buffers[0]);
    try jsonrpc.beginResult(&in_place, .{ .integer = 9 }, .{});
    const Answer = struct { ok: bool };
    try json.write(&in_place, Answer{ .ok = true }, .{});
    try jsonrpc.endResult(&in_place);
    var whole: std.Io.Writer = .fixed(&buffers[1]);
    try jsonrpc.writeResult(&whole, .{ .id = .{ .integer = 9 }, .result = "{\"ok\":true}" }, .{});
    try testing.expectEqualStrings(whole.buffered(), in_place.buffered());
}

fn drawText(case: *shakedown.Case) ![]const u8 {
    return try gen.string(case.source, case.gpa, .{ .kind = .utf8 });
}

fn drawId(case: *shakedown.Case) !jsonrpc.Id {
    return if (gen.boolean(case.source)) .{ .integer = gen.int(case.source, i64) } else .{ .string = try drawText(case) };
}

fn drawMessage(case: *shakedown.Case) !jsonrpc.Message {
    const s = case.source;
    const params: ?[]const u8 = gen.oneOf(s, ?[]const u8, &.{ null, "[]", "{\"a\": [1,2,{\"b\":null}]}" });
    const value = gen.oneOf(s, []const u8, &.{ "null", "7", "\"x\\n\"", "{}", "[1, 2.50]" });
    return switch (gen.intRange(s, u8, 0, 3)) {
        0 => .{ .request = .{ .id = try drawId(case), .method = try drawText(case), .params = params } },
        1 => .{ .notification = .{ .method = try drawText(case), .params = params } },
        2 => .{ .result = .{ .id = try drawId(case), .result = value } },
        else => .{ .failure = .{
            .id = if (gen.boolean(s)) try drawId(case) else null,
            .code = @fromBackingInt(gen.int(s, i64)),
            .message = try drawText(case),
            .data = if (gen.boolean(s)) value else null,
        } },
    };
}

/// `text` as a JSON string, a byte of ASCII escaped where JSON says it must be
/// and otherwise where the case draws it.
fn spellText(case: *shakedown.Case, w: *std.Io.Writer, text: []const u8) !void {
    try w.writeByte('"');
    for (text) |b| {
        const must = b < 0x20 or b == '"' or b == '\\';
        if (must or (b < 0x80 and gen.intRange(case.source, u8, 0, 3) == 0)) try w.print("\\u{x:0>4}", .{b}) else try w.writeByte(b);
    }
    try w.writeByte('"');
}

fn spellId(case: *shakedown.Case, w: *std.Io.Writer, id: ?jsonrpc.Id) !void {
    switch (id orelse return w.writeAll("null")) {
        .integer => |n| try w.print("{d}", .{n}),
        .string => |text| try spellText(case, w, text),
    }
}

/// `message` as a peer may write it: its members in any order, its strings
/// escaped anywhere, a member of the peer's own among them, and no version
/// where `version` is false.
fn spell(case: *shakedown.Case, message: jsonrpc.Message, version: bool) ![]const u8 {
    const Part = enum { version, id, method, params, result, failure, unknown };
    var parts: std.ArrayList(Part) = .empty;
    try parts.append(case.gpa, .unknown);
    if (version) try parts.append(case.gpa, .version);
    try parts.appendSlice(case.gpa, switch (message) {
        .request => |m| if (m.params == null) &.{ .id, .method } else &.{ .id, .method, .params },
        .notification => |m| if (m.params == null) &.{.method} else &.{ .method, .params },
        .result => &.{ .id, .result },
        .failure => &.{ .id, .failure },
    });
    var out: std.Io.Writer.Allocating = .init(case.gpa);
    const w = &out.writer;
    try w.writeAll("{ ");
    while (parts.items.len != 0) {
        const part = parts.orderedRemove(gen.intRange(case.source, usize, 0, parts.items.len - 1));
        switch (part) {
            .version => try w.writeAll("\"jsonrpc\" : \"2.0\""),
            .unknown => try w.writeAll("\"trace\":{\"id\":1}"),
            .id => {
                try w.writeAll("\"id\":");
                try spellId(case, w, switch (message) {
                    .request => |m| m.id,
                    .notification => null,
                    .result => |m| m.id,
                    .failure => |m| m.id,
                });
            },
            .method => {
                try w.writeAll("\"m\\u0065thod\":");
                try spellText(case, w, switch (message) {
                    .request => |m| m.method,
                    .notification => |m| m.method,
                    .result, .failure => unreachable,
                });
            },
            .params => {
                try w.writeAll("\"params\": ");
                try w.writeAll(switch (message) {
                    .request => |m| m.params.?,
                    .notification => |m| m.params.?,
                    .result, .failure => unreachable,
                });
            },
            .result => {
                try w.writeAll("\"result\":\t");
                try w.writeAll(message.result.result);
            },
            .failure => {
                try w.writeAll("\"error\":{");
                if (message.failure.data) |data| try w.print("\"data\":{s},", .{data});
                try w.writeAll("\"message\":");
                try spellText(case, w, message.failure.message);
                try w.print(",\"code\":{d}}}", .{@backingInt(message.failure.code)});
            },
        }
        if (parts.items.len != 0) try w.writeAll(" ,");
    }
    try w.writeAll("}\n");
    return out.written();
}

/// A message read off any spelling of it is that message; written, and read
/// again, it still is, with a version and without.
fn readAndWritten(_: void, case: *shakedown.Case) anyerror!void {
    const message = try drawMessage(case);
    const version = gen.boolean(case.source);
    const spelled = try spell(case, message, version);
    case.note("spelled: {s}", .{spelled});
    const read = try jsonrpc.decode(case.gpa, spelled, .{ .version = if (version) .required else .optional });
    try testing.expectEqualDeep(message, read);

    var out: std.Io.Writer.Allocating = .init(case.gpa);
    try write(&out.writer, read, .{ .version = if (version) .write else .omit });
    const again = try jsonrpc.decode(case.gpa, out.written(), .{ .version = if (version) .required else .optional });
    try testing.expectEqualDeep(message, again);
}

test "fuzz: what decode reads, write writes back" {
    try shakedown.check(testing.allocator, {}, readAndWritten, .{ .cases = 1000 });
}

const examples = [_][]const u8{
    "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"call\",\"params\":{\"name\":\"echo\",\"arguments\":{\"text\":\"hi\"}}}",
    "{\"jsonrpc\":\"2.0\",\"id\":\"listen:0\",\"method\":\"li\\u0073ten\",\"params\":[true]}",
    "{\"method\":\"cancelled\",\"params\":{\"id\":\"123\"}}",
    "{\"id\":0,\"result\":{\"tools\":[]}}",
    "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"Parse error\"}}",
    "{\"jsonrpc\":\"2.0\",\"method\":\"a\\ud800\",\"params\":[\"\xff\",\"\\udc00\"]}",
    "[{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"},7,{\"id\":2,\"result\":null}]",
};

/// One message's reading: refused with the code its error says, or a message
/// that is written back as itself.
fn checkRead(gpa: std.mem.Allocator, read: jsonrpc.DecodeError!jsonrpc.Message, why: jsonrpc.Diagnostics, unicode: strand.core.InvalidUnicode) !void {
    const message = read catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.Malformed => return testing.expectEqual(jsonrpc.Code.parse_error, why.code),
        error.Invalid => return testing.expectEqual(jsonrpc.Code.invalid_request, why.code),
    };
    var out: std.Io.Writer.Allocating = .init(gpa);
    try write(&out.writer, message, .{});
    try testing.expectEqualDeep(message, try jsonrpc.decode(gpa, out.written(), .{ .invalid_unicode = unicode }));
}

fn anyBytes(_: void, case: *shakedown.Case) anyerror!void {
    var buffer: [512]u8 = undefined;
    const input = gen.mutated(case.source, &buffer, &examples);
    var why: jsonrpc.Diagnostics = .{};
    const unicode = gen.oneOf(case.source, strand.core.InvalidUnicode, &.{ .refuse, .replace });
    const options: jsonrpc.DecodeOptions = .{ .version = .optional, .diagnostics = &why, .invalid_unicode = unicode };
    const read = jsonrpc.decode(case.gpa, input, options);
    try checkRead(case.gpa, read, why, unicode);

    const elements = jsonrpc.decodeBatch(case.gpa, input, options) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.Malformed => return testing.expectEqual(jsonrpc.Code.parse_error, why.code),
        error.Invalid => return testing.expectEqual(jsonrpc.Code.invalid_request, why.code),
    };
    try testing.expect(elements.len != 0);
    for (elements) |element| switch (element.read) {
        .message => |message| try checkRead(case.gpa, message, .{}, unicode),
        // The batch was read as JSON, so its elements are.
        .refused => |refused| try testing.expectEqual(jsonrpc.Code.invalid_request, refused.code),
    };
}

test "fuzz: any bytes are a message, a batch or refused with the code their error says" {
    try shakedown.check(testing.allocator, {}, anyBytes, .{ .cases = 2000 });
}
