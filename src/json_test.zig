const core = @import("core.zig");
const shakedown = @import("shakedown");
const jsonl = @import("jsonl.zig");
const std = @import("std");
const fixtures = @import("testing/fixtures.zig");
const json = @import("json.zig");
const testing = std.testing;
test "S2 JSON exact decimal integers, shared field policy and lifetime" {
    const T = struct {
        n: u128,
        text: []const u8,
        pub const strand = .{ .fields = .{ .text = .{ .name = "label" } } };
    };
    var bytes = "{\"n\":340282366920938463463374607431768211455.0,\"label\":\"hi\"}".*;
    var result = try json.parse(T, std.testing.allocator, &bytes, .{});
    defer result.deinit();
    try std.testing.expectEqual(std.math.maxInt(u128), result.value.n);
    try std.testing.expectEqual(@as(usize, 0), result.retained_bytes);
    var owned = try json.parseOwned(T, std.testing.allocator, &bytes, .{});
    defer owned.deinit();
    @memset(&bytes, ' ');
    try std.testing.expectEqualStrings("hi", owned.value.text);
}
test "S2 JSON strict limits reach ignored and Raw values" {
    const T = struct {};
    try std.testing.expectError(error.DepthLimit, json.parse(T, std.testing.allocator, "{\"x\":[[]]}", .{ .ignore_unknown_fields = true, .limits = .{ .depth = 2 } }));
    try std.testing.expectError(error.DuplicateField, json.parse(T, std.testing.allocator, "{\"x\":1,\"x\":2}", .{ .ignore_unknown_fields = true }));
    try std.testing.expectError(error.LengthLimit, json.parse(json.Raw, std.testing.allocator, "[\"long\"]", .{ .limits = .{ .string_bytes = .fromRaw(3) } }));
    var raw = try json.parse(json.Raw, std.testing.allocator, "[1e99999]", .{});
    defer raw.deinit();
    try std.testing.expectEqualStrings("[1e99999]", raw.value.bytes);
}
test "S2 JSON core write and union" {
    var buffer: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    const T = struct { text: []const u8, n: u8 };
    try json.write(&writer, T{ .text = "a\nb", .n = 4 }, .{});
    try std.testing.expectEqualStrings("{\"text\":\"a\\nb\",\"n\":4}", writer.buffered());
    const U = union(enum) { a: u8, b: []const u8 };
    var result = try json.parse(U, std.testing.allocator, "{\"a\":3}", .{});
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 3), result.value.a);
    try std.testing.expectError(error.NumberOutOfRange, json.parse(u8, std.testing.allocator, "1.5", .{}));
}

test "a list past the operation's limit of items is ItemLimit, and past its field's length LengthLimit" {
    const gpa = std.testing.allocator;
    const three: core.Limits = .{ .container_items = 3 };
    const two: core.Limits = .{ .container_items = 2 };
    var fits = try json.parse([]const u32, gpa, "[1,2,3]", .{ .limits = three });
    defer fits.deinit();
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 3 }, fits.value);
    try std.testing.expectError(error.ItemLimit, json.parse([]const u32, gpa, "[1,2,3]", .{ .limits = two }));
    try std.testing.expectError(error.ItemLimit, json.parse([]const []const u8, gpa, "[\"a\",\"b\",\"c\"]", .{ .limits = two }));
    const Bounded = struct {
        ids: []const u32,
        pub const strand = .{ .fields = .{ .ids = .{ .max_len = 2 } } };
    };
    try std.testing.expectError(error.LengthLimit, json.parse(Bounded, gpa, "{\"ids\":[1,2,3]}", .{}));
    try std.testing.expectError(error.LengthLimit, json.parse(Bounded, gpa, "{\"ids\":[1,2,3]}", .{ .limits = two }));
}

test "zero is an integer whatever its exponent" {
    for ([_][]const u8{ "0e99999999999999999999", "0E-99999999999999999999", "0.00e+99999999999999999999", "-0e99999999999999999999", "0.0e-9223372036854775808", "0e400" }) |input| {
        inline for (.{ i64, u8, u128 }) |T| {
            var zero = try json.parse(T, std.testing.allocator, input, .{});
            defer zero.deinit();
            try std.testing.expectEqual(@as(T, 0), zero.value);
            var too = try json.json5.parse(T, std.testing.allocator, input, .{});
            defer too.deinit();
            try std.testing.expectEqual(@as(T, 0), too.value);
        }
    }
    for ([_][]const u8{ "1e99999999999999999999", "1e-99999999999999999999" }) |input| {
        try std.testing.expectError(error.NumberOutOfRange, json.parse(i64, std.testing.allocator, input, .{}));
    }
}

test "S2 native Value lexemes, truncations and exact policies" {
    const input = "{\"a\":[1e9999,true,null,\"x\\n\"]}";
    var value = try json.parse(json.Value, std.testing.allocator, input, .{});
    defer value.deinit();
    try std.testing.expectEqualStrings("1e9999", value.value.object[0].value.array[0].number);
    for (0..input.len) |n| {
        if (json.parse(json.Value, std.testing.allocator, input[0..n], .{})) |result| {
            var owner = result;
            owner.deinit();
            return error.TestUnexpectedResult;
        } else |_| {}
    }
}

test "a json.Value's objects nest as deep as its arrays, and as limits.depth says" {
    const gpa = std.testing.allocator;
    inline for (.{ .{ "[", "null", "]" }, .{ "{\"a\":", "null", "}" } }) |nest| {
        for ([_]usize{ 8, 128 }) |depth| {
            // The value inside the containers is a level of its own.
            for ([_]usize{ depth - 1, depth }) |containers| {
                var text: std.ArrayList(u8) = .empty;
                defer text.deinit(gpa);
                for (0..containers) |_| try text.appendSlice(gpa, nest[0]);
                try text.appendSlice(gpa, nest[1]);
                for (0..containers) |_| try text.appendSlice(gpa, nest[2]);
                const read = json.parse(json.Value, gpa, text.items, .{ .limits = .{ .depth = depth } });
                if (containers == depth) {
                    try std.testing.expectError(error.DepthLimit, read);
                } else {
                    var value = try read;
                    defer value.deinit();
                }
            }
        }
    }
}

test "S2 exact IEEE numbers" {
    const T = struct {
        n: f64,
        pub const strand = .{ .fields = .{ .n = .{ .exact = true } } };
    };
    var value = try json.parse(T, std.testing.allocator, "{\"n\":0.5}", .{});
    defer value.deinit();
    try std.testing.expectEqual(@as(f64, 0.5), value.value.n);
    try std.testing.expectError(error.InexactNumber, json.parse(T, std.testing.allocator, "{\"n\":0.1}", .{}));
    try std.testing.expectError(error.NumberOutOfRange, json.parse(f64, std.testing.allocator, "1e9999", .{}));
}

test "S2 JSONL every chunk boundary and independent keep" {
    const T = struct { text: []const u8 };
    const input = "\xef\xbb\xbf{\"text\":\"a\\nç\"}\r\n\n{\"text\":\"b\"}\n";
    for (0..input.len + 1) |split| {
        var decoder = jsonl.Decoder(T).init(std.testing.allocator, .{});
        defer decoder.deinit();
        var count: usize = 0;
        for ([_][]const u8{ input[0..split], input[split..] }) |chunk| {
            var rest = chunk;
            while (rest.len != 0) {
                const result = decoder.push(rest);
                rest = rest[result.consumed..];
                switch (result.status) {
                    .failure => |err| return err,
                    .need_input => {},
                    .record => |record| {
                        count += 1;
                        try std.testing.expectEqualStrings(if (count == 1) "a\nç" else "b", record.value.text);
                        var saved = try decoder.keep(std.testing.allocator, record);
                        defer saved.deinit();
                        try std.testing.expectEqualStrings(record.value.text, saved.value.text);
                    },
                }
            }
        }
        try std.testing.expectEqual(@as(usize, 2), count);
        try std.testing.expectEqual(@as(u64, 3), decoder.number);
    }
}
test "S2 JSONL drain cap across calls and final policy" {
    var decoder = jsonl.Decoder(u8).init(std.testing.allocator, .{ .max_line_bytes = .fromRaw(2), .recovery_bytes = .fromRaw(3) });
    defer decoder.deinit();
    const input = "123456789\n7\n";
    var result = decoder.push(input);
    try std.testing.expectEqual(error.LineTooLong, result.status.failure);
    var at = result.consumed;
    while (true) {
        result = decoder.push(input[at..]);
        at += result.consumed;
        if (result.status == .record) break;
        try std.testing.expectEqual(error.RecoveryLimit, result.status.failure);
        try std.testing.expect(result.consumed <= 3);
    }
    try std.testing.expectEqual(@as(u8, 7), result.status.record.value);
    try std.testing.expectEqual(@as(u64, 2), result.status.record.number);
    // The same bytes passed over to each refusal, however they are cut.
    for (1..input.len + 1) |chunk| {
        var cut = jsonl.Decoder(u8).init(std.testing.allocator, .{ .max_line_bytes = .fromRaw(2), .recovery_bytes = .fromRaw(3) });
        defer cut.deinit();
        var begun: usize = 0;
        var refusals: usize = 0;
        at = 0;
        const record = while (at < input.len) {
            const pushed_to = cut.push(input[at..@min(input.len, at + chunk)]);
            at += pushed_to.consumed;
            switch (pushed_to.status) {
                .need_input => {},
                .record => |record| break record,
                .failure => |err| {
                    if (err == error.RecoveryLimit) {
                        try std.testing.expectEqual(begun + 3, at);
                        refusals += 1;
                    } else try std.testing.expectEqual(error.LineTooLong, err);
                    begun = at;
                },
            }
        } else return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(u8, 7), record.value);
        try std.testing.expect(refusals != 0);
    }
    var required = jsonl.Decoder(u8).init(std.testing.allocator, .{ .final_record = .require_terminator });
    defer required.deinit();
    _ = required.push("7");
    try std.testing.expectEqual(error.TruncatedRecord, required.finish().status.failure);
}

fn jsonAllocationSweep(gpa: std.mem.Allocator) !void {
    var no_resize: shakedown.alloc.NoResize = .init(gpa);
    var owner = try json.parseOwned(json.Value, no_resize.allocator(), "{\"escaped\":\"a\\nb\",\"items\":[{\"n\":1.0},null,true]}", .{});
    defer owner.deinit();
}
fn decoderAllocationSweep(gpa: std.mem.Allocator) !void {
    var no_resize: shakedown.alloc.NoResize = .init(gpa);
    var decoder = jsonl.Decoder(json.Value).init(no_resize.allocator(), .{});
    defer decoder.deinit();
    const first = decoder.push("{\"escaped\":\"a\\n");
    if (first.status == .failure) return first.status.failure;
    const last = decoder.push("b\"}\n");
    if (last.status == .failure) return last.status.failure;
    try std.testing.expect(last.status == .record);
    var saved = try decoder.keep(no_resize.allocator(), last.status.record);
    defer saved.deinit();
}
test "S2 NoResize rollback across every JSON and decoder allocation" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, jsonAllocationSweep, .{});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, decoderAllocationSweep, .{});
    try std.testing.expectError(error.AllocationLimit, json.parseOwned([]const u8, std.testing.allocator, "\"data\"", .{ .limits = .{ .allocation_bytes = .fromRaw(0) } }));
}

test "S2 constructed Value emission validates lexemes and duplicate keys" {
    var buffer: [128]u8 = undefined;
    for ([_][]const u8{ "true", "[1]", "01", "1 ", "-", "1e" }) |invalid| {
        var output = std.Io.Writer.fixed(&buffer);
        try std.testing.expectError(error.InvalidRaw, json.write(&output, json.Value{ .number = invalid }, .{}));
    }
    const object: json.Value = .{ .object = &.{ .{ .key = "x", .value = .null_value }, .{ .key = "x", .value = .null_value } } };
    var output = std.Io.Writer.fixed(&buffer);
    try std.testing.expectError(error.DuplicateField, json.write(&output, object, .{}));
}
test "S2 std Value bridge uses bounded context and standard numeric alternatives" {
    var owner = try json.parseStdValue(std.testing.allocator, "{\"n\":1e9999,\"a\":[1,0.5]}", .{});
    defer owner.deinit();
    try std.testing.expectEqualStrings("1e9999", owner.value.object.get("n").?.number_string);
    try owner.value.object.getPtr("a").?.array.append(.{ .integer = 2 });
    var buffer: [128]u8 = undefined;
    var output = std.Io.Writer.fixed(&buffer);
    try json.write(&output, owner.value, .{ .gpa = std.testing.allocator });
    var round = try json.parseStdValue(std.testing.allocator, output.buffered(), .{});
    defer round.deinit();
    try std.testing.expectEqual(@as(i64, 1), round.value.object.get("a").?.array.items[0].integer);
    try std.testing.expectError(error.AllocationLimit, json.parseStdValue(std.testing.allocator, "[1]", .{ .limits = .{ .allocation_bytes = .fromRaw(0) } }));
}

test "a std Value is read into its own memory alone, and written with none" {
    const gpa = std.testing.allocator;
    const n = 10_000;
    var input: std.Io.Writer.Allocating = .init(gpa);
    defer input.deinit();
    try input.writer.writeAll("[7");
    for (1..n) |_| try input.writer.writeAll(",7");
    try input.writer.writeAll("]");
    var owner = try json.parseStdValue(gpa, input.written(), .{});
    defer owner.deinit();
    try std.testing.expectEqual(n, owner.value.array.items.len);
    try std.testing.expectEqual(7, owner.value.array.items[n - 1].integer);
    // The arena asks for half as much again as it needs.
    try std.testing.expect(owner.arena.queryCapacity() < 2 * n * @sizeOf(std.json.Value));

    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    try json.write(&output.writer, owner.value, .{});
    try std.testing.expectEqualStrings(input.written(), output.written());
}
test "a std Value is written as it is read, a key given twice kept once" {
    const gpa = std.testing.allocator;
    const text = "{\"a\":[1,-2.5,\"x\\n\",null,true,[],{}],\"b\":{\"c\":123456789012345678901,\"\u{e9}\":0.5}}";
    var owner = try json.parseStdValue(gpa, text, .{});
    defer owner.deinit();
    try std.testing.expectEqualStrings("123456789012345678901", owner.value.object.get("b").?.object.get("c").?.number_string);
    var buffer: [128]u8 = undefined;
    var output = std.Io.Writer.fixed(&buffer);
    try json.write(&output, owner.value, .{});
    try std.testing.expectEqualStrings(text, output.buffered());

    const twice = "{\"k\":1,\"l\":2,\"k\":[3]}";
    try std.testing.expectError(error.DuplicateField, json.parseStdValue(gpa, twice, .{}));
    var first = try json.parseStdValue(gpa, twice, .{ .duplicates = .first });
    defer first.deinit();
    try std.testing.expectEqual(1, first.value.object.get("k").?.integer);
    var last = try json.parseStdValue(gpa, twice, .{ .duplicates = .last });
    defer last.deinit();
    try std.testing.expectEqual(3, last.value.object.get("k").?.array.items[0].integer);
    try std.testing.expectEqual(2, last.value.object.count());
    try std.testing.expectError(error.ItemLimit, json.parseStdValue(gpa, "[1,2,3]", .{ .limits = .{ .container_items = 2 } }));

    var fixed = std.Io.Writer.fixed(&buffer);
    try std.testing.expectError(error.InvalidRaw, json.write(&fixed, std.json.Value{ .number_string = "1e" }, .{}));
    try std.testing.expectError(error.InvalidUtf8, json.write(&fixed, std.json.Value{ .string = "\xff" }, .{}));
}

test "a union tagged inside its object reads its tag anywhere and writes it first" {
    const U = union(enum) {
        a: struct { n: u8 },
        b,
        other,
        pub const strand = .{ .tag = "kind", .other = "other" };
    };
    var owner = try json.parse(U, std.testing.allocator, "{\"n\":3,\"kind\":\"a\"}", .{});
    defer owner.deinit();
    try std.testing.expectEqual(@as(u8, 3), owner.value.a.n);
    var buffer: [128]u8 = undefined;
    var output = std.Io.Writer.fixed(&buffer);
    try json.write(&output, owner.value, .{});
    try std.testing.expectEqualStrings("{\"kind\":\"a\",\"n\":3}", output.buffered());
}
fn standardAllocationSweep(gpa: std.mem.Allocator) !void {
    var owner = try json.parseStdValue(gpa, "{\"x\":[1,\"a\\nb\"]}", .{});
    defer owner.deinit();
}
test "S2 standard bridge rollback every allocation" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, standardAllocationSweep, .{});
}

test "S2 push buffer and arena share the resident allocation cap" {
    var decoder = jsonl.Decoder(json.Value).init(std.testing.allocator, .{ .parse = .{ .limits = .{ .allocation_bytes = .fromRaw(128) } } });
    defer decoder.deinit();
    const result = decoder.push("[\"a\\nb\"]\n");
    try std.testing.expectEqual(error.AllocationLimit, result.status.failure);
    try std.testing.expect(decoder.buffer.len + decoder.arena_resident_bytes <= 128);
}

/// What a decoder makes of `input`, given to it `chunk` bytes at a time and
/// carried on after each refusal: an `R` a record read, an `A` a line past the
/// allocation limit.
fn pushed(comptime T: type, input: []const u8, chunk: usize, allocation_bytes: usize, out: *std.Io.Writer) !void {
    var decoder = jsonl.Decoder(T).init(std.testing.allocator, .{ .parse = .{ .limits = .{ .allocation_bytes = .fromRaw(allocation_bytes) } } });
    defer decoder.deinit();
    var at: usize = 0;
    // Every push takes bytes or ends a line, so there are fewer than this.
    for (0..2 * input.len) |_| {
        if (at == input.len) return;
        const result = decoder.push(input[at..@min(input.len, at + chunk)]);
        at += result.consumed;
        try std.testing.expect(decoder.buffer.len + decoder.arena_resident_bytes <= allocation_bytes);
        switch (result.status) {
            .need_input => {},
            .record => try out.writeByte('R'),
            .failure => |err| if (err == error.AllocationLimit) try out.writeByte('A') else return err,
        }
    }
    return error.TestUnexpectedResult;
}
test "a pushed line past the allocation limit is refused once, and the next one is read" {
    const Text = struct { text: []const u8 = "" };
    const cases = [_]struct { input: []const u8, chunk: usize, limit: usize, made: []const u8 }{
        // The line buffer cannot grow to the line while it holds its front.
        .{ .input = "{\"text\":\"" ++ @as([2600]u8, @splat('x')) ++ "\"}\n{}\n", .chunk = 256, .limit = 4096, .made = "AR" },
        // What the first record left on the arena is not in the second's way.
        .{
            .input = "{\"text\":\"\\n" ++ @as([1500]u8, @splat('x')) ++ "\"}\n{\"text\":\"" ++ @as([5600]u8, @splat('x')) ++ "\"}\n",
            .chunk = 8192,
            .limit = 8192,
            .made = "RR",
        },
        // Nor is the buffer of a line whose text had no memory left.
        .{ .input = "{\"text\":\"\\n" ++ @as([2030]u8, @splat('x')) ++ "\"}\n{\"text\":\"a\\nb\"}\n", .chunk = 4096, .limit = 2048, .made = "AR" },
    };
    for (cases) |case| {
        var made: [8]u8 = undefined;
        var out: std.Io.Writer = .fixed(&made);
        try pushed(Text, case.input, case.chunk, case.limit, &out);
        try std.testing.expectEqualStrings(case.made, out.buffered());
    }
}
test "a push decoder without bounds reads" {
    const unlimited: core.Limits = .{ .input_bytes = .fromRaw(std.math.maxInt(usize)) };
    var decoder = jsonl.Decoder(u8).init(std.testing.allocator, .{ .max_line_bytes = .fromRaw(std.math.maxInt(usize)), .parse = .{ .limits = unlimited } });
    defer decoder.deinit();
    try std.testing.expectEqual(@as(u8, 7), decoder.push("7\n").status.record.value);
}

test "S2 scalar and vector escape boundaries match standard ordinary JSON" {
    var text: [128]u8 = undefined;
    for (&text, 0..) |*byte, i| byte.* = @intCast(i); // safe: i is in 0..128.
    for (0..text.len + 1) |length| {
        var actual: [1024]u8 = undefined;
        var expected: [1024]u8 = undefined;
        var out = std.Io.Writer.fixed(&actual);
        var standard = std.Io.Writer.fixed(&expected);
        try json.write(&out, text[0..length], .{});
        try std.json.Stringify.value(text[0..length], .{}, &standard);
        try std.testing.expectEqualStrings(standard.buffered(), out.buffered());
    }
}
test "S2 every strict limit at zero, exact boundary and one below" {
    inline for (.{ "input_bytes", "items", "numeric_bytes", "work" }) |name| {
        const boundary: usize = if (comptime std.mem.eql(u8, name, "work")) 3 else 1;
        for ([_]usize{ 0, boundary - 1, boundary }) |limit| {
            var limits: core.Limits = .{};
            const Field = @FieldType(core.Limits, name);
            @field(limits, name) = if (Field == usize) limit else Field.fromRaw(limit);
            const parsed = json.parse(u8, std.testing.allocator, "1", .{ .limits = limits });
            if (limit == boundary) {
                var owner = try parsed;
                owner.deinit();
            } else if (parsed) |result| {
                var owner = result;
                owner.deinit();
                return error.TestUnexpectedResult;
            } else |err| try std.testing.expect(err == error.InputLimit or err == error.ItemLimit or err == error.LengthLimit or err == error.WorkLimit);
        }
    }
    for ([_]usize{ 0, 1, 2 }) |limit| {
        if (limit == 2) {
            var owner = try json.parse(json.Raw, std.testing.allocator, "[[1,2]]", .{ .limits = .{ .depth = limit, .container_items = limit } });
            owner.deinit();
            var text = try json.parse([]const u8, std.testing.allocator, "\"ab\"", .{ .limits = .{ .string_bytes = .fromRaw(limit) } });
            text.deinit();
            var key = try json.parse(struct {}, std.testing.allocator, "{\"ab\":1}", .{ .ignore_unknown_fields = true, .limits = .{ .key_bytes = .fromRaw(limit) } });
            key.deinit();
        } else {
            try std.testing.expectError(error.DepthLimit, json.parse(json.Raw, std.testing.allocator, "[[1,2]]", .{ .limits = .{ .depth = limit } }));
            try std.testing.expectError(error.ItemLimit, json.parse(json.Raw, std.testing.allocator, "[1,2]", .{ .limits = .{ .container_items = limit } }));
            try std.testing.expectError(error.LengthLimit, json.parse([]const u8, std.testing.allocator, "\"ab\"", .{ .limits = .{ .string_bytes = .fromRaw(limit) } }));
            try std.testing.expectError(error.LengthLimit, json.parse(struct {}, std.testing.allocator, "{\"ab\":1}", .{ .ignore_unknown_fields = true, .limits = .{ .key_bytes = .fromRaw(limit) } }));
        }
    }
    var memory: [8]u8 = undefined;
    for ([_]usize{ 0, 2, 3 }) |limit| {
        var output = std.Io.Writer.fixed(&memory);
        if (limit == 3) try json.write(&output, @as(u8, 123), .{ .limits = .{ .output_bytes = .fromRaw(limit) } }) else try std.testing.expectError(error.OutputLimit, json.write(&output, @as(u8, 123), .{ .limits = .{ .output_bytes = .fromRaw(limit) } }));
    }
}
const Generated = struct { n: u64, text: []const u8 };
fn generatedJson(_: void, case: *shakedown.Case) anyerror!void {
    const labels = [_][]const u8{ "plain", "a\nb", "say \"yes\"", "λ", "" };
    const value: Generated = .{ .n = shakedown.gen.int(case.source, u64), .text = shakedown.gen.oneOf(case.source, []const u8, &labels) };
    var memory: [256]u8 = undefined;
    var output = std.Io.Writer.fixed(&memory);
    try json.write(&output, value, .{});
    var parsed = try json.parseOwned(Generated, std.testing.allocator, output.buffered(), .{});
    defer parsed.deinit();
    try std.testing.expectEqualDeep(value, parsed.value);
    var decoder = jsonl.Decoder(Generated).init(std.testing.allocator, .{});
    defer decoder.deinit();
    var rest = output.buffered();
    while (rest.len != 0) {
        const size = @min(rest.len, 1 + shakedown.gen.int(case.source, u8) % 7);
        const result = decoder.push(rest[0..size]);
        if (result.status == .failure) return result.status.failure;
        try std.testing.expectEqual(size, result.consumed);
        rest = rest[size..];
    }
    const record = decoder.push("\n");
    if (record.status == .failure) return record.status.failure;
    try std.testing.expectEqualDeep(value, record.status.record.value);
}
test "fuzz: S2 generated common JSON round trip and arbitrary chunk partitions" {
    try shakedown.check(std.testing.allocator, {}, generatedJson, .{ .cases = 512, .seed = 0x737472616e645332 });
}

fn HundredFields() type {
    @setEvalBranchQuota(1_000_000);
    var names: [100][]const u8 = undefined;
    var types: [100]type = @splat(u8);
    const attrs: [100]std.lang.Type.Struct.FieldAttributes = @splat(.{});
    for (&names, 0..) |*name, i| name.* = std.fmt.comptimePrint("f{d}", .{i});
    _ = &types;
    return @Struct(.auto, null, &names, &types, &attrs);
}
test "S2 fixed hundred-field schema needs no heap, reading or writing" {
    const T = HundredFields();
    var value: T = undefined;
    inline for (@typeInfo(T).@"struct".field_names) |name| @field(value, name) = 1;
    var memory: [4096]u8 = undefined;
    var output = std.Io.Writer.fixed(&memory);
    try json.write(&output, value, .{});
    var owner = try json.parse(T, std.testing.failing_allocator, output.buffered(), .{});
    defer owner.deinit();
    try std.testing.expectEqualDeep(value, owner.value);
    try std.testing.expectEqual(@as(usize, 0), owner.retained_bytes);
}

test "S2 wide integers, exponents and direct IEEE destination rounding" {
    var minimum = try json.parse(i128, std.testing.allocator, "-170141183460469231731687303715884105728.0", .{});
    defer minimum.deinit();
    try std.testing.expectEqual(std.math.minInt(i128), minimum.value);
    var exponent = try json.parse(u128, std.testing.allocator, "3402823669209384634633746074317682114550e-1", .{});
    defer exponent.deinit();
    try std.testing.expectEqual(std.math.maxInt(u128), exponent.value);
    var wide = try json.parse(f128, std.testing.allocator, "1267650600228229401496703205377", .{});
    defer wide.deinit();
    try std.testing.expectEqual(@as(f128, 0x10000000000000000000000001), wide.value);
    const above_half: f128 = 1 + 0x1p-24 + 0x1p-54;
    var memory: [256]u8 = undefined;
    const spelling = try std.mem.print(&memory, "{d:.80}", .{above_half});
    var rounded = try json.parse(f32, std.testing.allocator, spelling, .{});
    defer rounded.deinit();
    try std.testing.expectEqual(@as(f32, 1 + 0x1p-23), rounded.value);
    try std.testing.expectEqual(@as(f32, 1), @as(f32, @floatCast(try std.fmt.parseFloat(f64, spelling))));
    inline for (.{ f16, f32, f64, f128 }) |F| {
        const Exact = struct {
            n: F,
            pub const strand = .{ .fields = .{ .n = .{ .exact = true } } };
        };
        var owner = try json.parse(Exact, std.testing.allocator, "{\"n\":0.5}", .{});
        defer owner.deinit();
        try std.testing.expectEqual(@as(F, 0.5), owner.value.n);
        try std.testing.expectError(error.InexactNumber, json.parse(Exact, std.testing.allocator, "{\"n\":0.1}", .{}));
    }
}
test "S2 push final and skip policies at every byte boundary" {
    const input = "1\nnope\n2";
    for (0..input.len + 1) |split| {
        var decoder = jsonl.Decoder(u8).init(std.testing.allocator, .{ .on_malformed = .skip });
        defer decoder.deinit();
        var count: usize = 0;
        for ([_][]const u8{ input[0..split], input[split..] }) |chunk| {
            var rest = chunk;
            while (rest.len != 0) {
                const result = decoder.push(rest);
                if (result.status == .failure) return result.status.failure;
                if (result.status == .record) count += 1;
                rest = rest[result.consumed..];
            }
        }
        try std.testing.expectEqual(@as(usize, 1), count);
        try std.testing.expectEqual(@as(u8, 2), decoder.finish().status.record.value);
        try std.testing.expectEqual(@as(u64, 1), decoder.skipped);
        try std.testing.expectEqual(error.Finished, decoder.push("3\n").status.failure);
    }
    var drop = jsonl.Decoder(u8).init(std.testing.allocator, .{ .final_record = .drop });
    defer drop.deinit();
    _ = drop.push("2");
    try std.testing.expect(drop.finish().status == .need_input);
}
test "S2 warmed fixed push decoder makes no backing allocation" {
    var counting: shakedown.alloc.Counting = .init(std.testing.allocator);
    var no_resize: shakedown.alloc.NoResize = .init(counting.allocator());
    var decoder = jsonl.Decoder(Generated).init(no_resize.allocator(), .{});
    defer decoder.deinit();
    const record = "{\"n\":9,\"text\":\"plain\"}\n";
    try std.testing.expect(decoder.push(record).status == .record);
    const allocations = counting.allocations;
    const live = counting.live_bytes;
    for (0..1000) |_| try std.testing.expect(decoder.push(record).status == .record);
    try std.testing.expectEqual(allocations, counting.allocations);
    try std.testing.expectEqual(live, counting.live_bytes);
}
test "S2 push BOM stays at stream start after oversized recovery" {
    const input = "222222222222222222222\n\xef\xbb\xbf2\n";
    for (0..input.len + 1) |split| {
        var no_resize: shakedown.alloc.NoResize = .init(std.testing.allocator);
        var decoder = jsonl.Decoder(u8).init(no_resize.allocator(), .{ .max_line_bytes = .fromRaw(16) });
        defer decoder.deinit();
        var oversized: usize = 0;
        var malformed: usize = 0;
        for ([_][]const u8{ input[0..split], input[split..] }) |chunk| {
            var rest = chunk;
            while (rest.len != 0) {
                const result = decoder.push(rest);
                switch (result.status) {
                    .failure => |err| switch (err) {
                        error.LineTooLong => oversized += 1,
                        error.SyntaxError => malformed += 1,
                        else => return err,
                    },
                    .record => return error.UnexpectedRecord,
                    .need_input => try std.testing.expect(result.consumed != 0),
                }
                rest = rest[result.consumed..];
            }
        }
        try std.testing.expectEqual(@as(usize, 1), oversized);
        try std.testing.expectEqual(@as(usize, 1), malformed);
        try std.testing.expectEqual(@as(u64, 2), decoder.number);
        try std.testing.expectEqual(@as(u64, 22), decoder.record_offset);
        try std.testing.expectEqual(@as(u64, input.len), decoder.consumed);
    }
}
test "S2 caller-arena JSON diagnostics reset across operations and early limits" {
    const T = struct { id: u8 };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var diagnostics: core.Diagnostics = .{ .format = "stale" };
    const options: json.ParseOptions = .{ .diagnostics = &diagnostics };
    try std.testing.expectError(error.UnknownField, json.parseLeaky(T, arena.allocator(), "{\"old\":1}", options));
    try std.testing.expectEqualStrings("json", diagnostics.format);
    try std.testing.expectEqual(@as(usize, 1), diagnostics.path.len);
    const value = try json.parseLeaky(T, arena.allocator(), "{\"id\":2}", options);
    try std.testing.expectEqual(@as(u8, 2), value.id);
    try std.testing.expectEqual(@as(usize, 0), diagnostics.path.len);
    try std.testing.expectError(error.UnknownField, json.parseLeaky(T, arena.allocator(), "{\"again\":1}", options));
    var limited = options;
    limited.limits.input_bytes = .fromRaw(0);
    try std.testing.expectError(error.InputLimit, json.parseLeaky(T, arena.allocator(), "{}", limited));
    try std.testing.expectEqualStrings("json", diagnostics.format);
    try std.testing.expectEqual(@as(usize, 0), diagnostics.path.len);
    try std.testing.expectEqual(@as(usize, 0), diagnostics.offset);
}
test "a struct's comptime fields are written, and read back only as the constants they are" {
    var buffer: [128]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    const seq: u64 = 7;
    try json.write(&out, .{ .fmt = @as(u32, 1), .kind = "open", .seq = seq }, .{});
    try std.testing.expectEqualStrings("{\"fmt\":1,\"kind\":\"open\",\"seq\":7}", out.buffered());
    out = std.Io.Writer.fixed(&buffer);
    try json.write(&out, .{ 1, "two" }, .{});
    try std.testing.expectEqualStrings("[1,\"two\"]", out.buffered());

    const Document = struct { comptime fmt: u32 = 1, seq: u64 };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqual(@as(u64, 7), (try json.parseLeaky(Document, arena.allocator(), "{\"fmt\":1,\"seq\":7}", .{})).seq);
    try std.testing.expectEqual(@as(u64, 7), (try json.parseLeaky(Document, arena.allocator(), "{\"seq\":7}", .{})).seq);
    try std.testing.expectError(error.UnexpectedType, json.parseLeaky(Document, arena.allocator(), "{\"fmt\":2,\"seq\":7}", .{}));
}

test "a float is written in its shortest spelling, an exponent where decimals would run long" {
    var buffer: [64]u8 = undefined;
    const cases = [_]struct { f64, []const u8 }{
        .{ 1.5, "1.5" },
        .{ 0.1, "0.1" },
        .{ 1e300, "1e300" },
        .{ 5e-324, "5e-324" },
        .{ -2.5e-8, "-2.5e-8" },
        .{ 123456789, "123456789" },
        .{ 0, "0" },
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for (cases) |case| {
        var out = std.Io.Writer.fixed(&buffer);
        try json.write(&out, case[0], .{});
        try std.testing.expectEqualStrings(case[1], out.buffered());
        try std.testing.expectEqual(case[0], try json.parseLeaky(f64, arena.allocator(), out.buffered(), .{}));
    }
}

test "a write can leave every null optional off its record" {
    const Event = struct { kind: []const u8, note: ?[]const u8 = null, inner: struct { n: ?u8 = null, m: u8 = 1 } = .{} };
    var buffer: [128]u8 = undefined;
    var output = std.Io.Writer.fixed(&buffer);
    try json.write(&output, Event{ .kind = "k" }, .{});
    try std.testing.expectEqualStrings("{\"kind\":\"k\",\"note\":null,\"inner\":{\"n\":null,\"m\":1}}", output.buffered());
    output = std.Io.Writer.fixed(&buffer);
    try json.write(&output, Event{ .kind = "k" }, .{ .nulls = .omit });
    try std.testing.expectEqualStrings("{\"kind\":\"k\",\"inner\":{\"m\":1}}", output.buffered());
    output = std.Io.Writer.fixed(&buffer);
    try json.write(&output, Event{ .kind = "k", .note = "x" }, .{ .nulls = .omit });
    try std.testing.expectEqualStrings("{\"kind\":\"k\",\"note\":\"x\",\"inner\":{\"m\":1}}", output.buffered());
    // A tuple keeps its positions, which a null in it holds.
    const Pair = struct { ?u8, u8 };
    output = std.Io.Writer.fixed(&buffer);
    try json.write(&output, Pair{ null, 1 }, .{ .nulls = .omit });
    try std.testing.expectEqualStrings("[null,1]", output.buffered());
}
test "fuzz: a value read from the front of any bytes ends inside them, and alone reads again" {
    const examples = [_][]const u8{ "{\"a\":1} tail", "[1,2,3]\n{\"b\":2}", "\"text\" more", "12.5e3,", "{\"a\":", "true false" };
    const property = struct {
        fn holds(input: []const u8) !void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const prefix = @import("json/api.zig").parsePrefixLeaky(json.Value, a, input, .{}) catch return;
            try std.testing.expect(prefix.end <= input.len);
            _ = try json.parseLeaky(json.Value, a, input[0..prefix.end], .{});
        }
        fn body(_: void, c: *shakedown.Case) !void {
            var buffer: [128]u8 = undefined;
            try holds(shakedown.gen.mutated(c.source, &buffer, &examples));
        }
    };
    for (examples) |example| try property.holds(example);
    try shakedown.check(std.testing.allocator, {}, property.body, .{});
}
test "fuzz: std's value of any bytes is read exactly when strand's is" {
    const examples = [_][]const u8{ "{\"a\":[1,2.5,\"x\",null,true]}", "[]", "18446744073709551616", "-0.0e-400", "{\"a\":1,\"a\":2}" };
    const property = struct {
        fn holds(input: []const u8) !void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const own = if (json.parseLeaky(json.Value, arena.allocator(), input, .{})) |_| true else |_| false;
            const standard = json.parseStdValue(std.testing.allocator, input, .{}) catch {
                try std.testing.expect(!own);
                return;
            };
            defer standard.deinit();
            try std.testing.expect(own);
        }
        fn body(_: void, c: *shakedown.Case) !void {
            var buffer: [128]u8 = undefined;
            try holds(shakedown.gen.mutated(c.source, &buffer, &examples));
        }
    };
    for (examples) |example| try property.holds(example);
    try shakedown.check(std.testing.allocator, {}, property.body, .{});
}

/// A name an operating system gives: text when it is UTF-8, else bytes.
const OsName = struct {
    name: []const u8,
    id: [4]u8 = "none".*,
    others: []const []const u8 = &.{},
    pub const strand = .{ .fields = .{ .name = .{ .as = .text_or_bytes }, .id = .{ .as = .text_or_bytes }, .others = .{ .as = .text_or_bytes } } };
};

test "text_or_bytes writes text when the bytes are UTF-8 and their byte values otherwise, as std.json does, and reads both back" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const cases = [_]OsName{
        .{ .name = "caf\u{e9}" },
        .{ .name = "" },
        .{ .name = "a\xffb", .id = "\x00\xc3\x28\x7f".*, .others = &.{ "ok", "\xc0\x80", "" } },
        .{ .name = "\xed\xa0\x80" },
    };
    for (cases) |case| {
        var buffer: [256]u8 = undefined;
        var out = std.Io.Writer.fixed(&buffer);
        try json.write(&out, case, .{});
        // One spelling for given bytes: std.json's.
        const standard = try std.json.Stringify.valueAlloc(a, case, .{});
        try std.testing.expectEqualStrings(standard, out.buffered());
        var again = std.Io.Writer.fixed(buffer[out.end..]);
        try json.write(&again, case, .{});
        try std.testing.expectEqualStrings(out.buffered(), again.buffered());
        const read = try json.parseLeaky(OsName, a, out.buffered(), .{});
        try std.testing.expectEqualSlices(u8, case.name, read.name);
        try std.testing.expectEqualSlices(u8, &case.id, &read.id);
        try std.testing.expectEqual(case.others.len, read.others.len);
        for (case.others, read.others) |want, got| try std.testing.expectEqualSlices(u8, want, got);
    }
    // Either spelling reads; text that is not UTF-8 never does.
    const spelled = try json.parseLeaky(OsName, a, "{\"name\":[104,105],\"id\":\"abcd\"}", .{});
    try std.testing.expectEqualStrings("hi", spelled.name);
    try std.testing.expectError(error.SyntaxError, json.parseLeaky(OsName, a, "{\"name\":\"\xff\"}", .{}));
    try std.testing.expectError(error.UnexpectedType, json.parseLeaky(OsName, a, "{\"name\":\"x\",\"id\":[1,2,3]}", .{}));
    try std.testing.expectError(error.NumberOutOfRange, json.parseLeaky(OsName, a, "{\"name\":[256]}", .{}));
}

test "writeString writes a string as write writes it, for any UTF-8" {
    var prng: std.Random.DefaultPrng = .init(0x57a1);
    const r = prng.random();
    const pieces = [_][]const u8{ "a", "\"", "\\", "\n", "\r", "\t", "\x08", "\x0c", "\x00", "\x1f", "\x7f", "/", "é", "€", "𝄞", "z9 " };
    for (0..2000) |_| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(testing.allocator);
        for (0..r.uintLessThan(usize, 12)) |_| try text.appendSlice(testing.allocator, pieces[r.uintLessThan(usize, pieces.len)]);
        var by_write: std.Io.Writer.Allocating = .init(testing.allocator);
        defer by_write.deinit();
        try json.write(&by_write.writer, @as([]const u8, text.items), .{});
        var by_string: std.Io.Writer.Allocating = .init(testing.allocator);
        defer by_string.deinit();
        try json.writeString(&by_string.writer, text.items, .refuse);
        try testing.expectEqualStrings(by_write.written(), by_string.written());
    }
}

test "writeString refuses bytes that are not UTF-8 before writing, or replaces each" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectError(error.InvalidUtf8, json.writeString(&out.writer, "ok\xffno", .refuse));
    try testing.expectEqualStrings("", out.written());
    try json.writeString(&out.writer, "ok\xff\xc3(\xe2\x82", .replace);
    try testing.expectEqualStrings("\"ok\u{fffd}\u{fffd}(\u{fffd}\u{fffd}\"", out.written());
}

test "an open object's member takes a name known at run time" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var object = try json.writeObjectOpen(&out.writer, struct { a: u8 = 1 }{}, .{});
    var name_buffer: [8]u8 = undefined;
    var w: std.Io.Writer = .fixed(&name_buffer);
    try w.print("f{d}\n", .{2});
    const name = w.buffered();
    try object.member(name, @as(u8, 2));
    try testing.expectError(error.InvalidUtf8, object.member("\xff", @as(u8, 3)));
    try object.close();
    try testing.expectEqualStrings("{\"a\":1,\"f2\\n\":2}", out.written());
}

const ScalarKeyed = struct {
    pairs: []const core.Pair(core.Scalar, u8),
    pub fn strandSerialize(self: ScalarKeyed, access: anytype) @TypeOf(access.*).Error!void {
        try access.writePairs(self.pairs);
    }
};
test "a map's keys spelled from characters are kept by the encoder past the call that spelled them" {
    var buffer: [64]u8 = undefined;
    var output = std.Io.Writer.fixed(&buffer);
    try json.write(&output, ScalarKeyed{ .pairs = &.{ .{ .key = .{ .value = 'a' }, .value = 1 }, .{ .key = .{ .value = 'b' }, .value = 2 } } }, .{});
    try testing.expectEqualStrings("{\"a\":1,\"b\":2}", output.buffered());
    output = std.Io.Writer.fixed(&buffer);
    try testing.expectError(error.DuplicateField, json.write(&output, ScalarKeyed{ .pairs = &.{ .{ .key = .{ .value = 'a' }, .value = 1 }, .{ .key = .{ .value = 'a' }, .value = 2 } } }, .{}));
}

test "a map's keys spelled on their serializer's stack are held past the call that spelled them" {
    const maps = fixtures.stackKeyed("");
    var buffer: [64]u8 = undefined;
    var output = std.Io.Writer.fixed(&buffer);
    try json.write(&output, maps[0], .{});
    try std.testing.expectEqualStrings("{\"a\":1,\"b\":2}", output.buffered());
    output = std.Io.Writer.fixed(&buffer);
    try std.testing.expectError(error.DuplicateField, json.write(&output, maps[1], .{}));
}

const TextKeyed = struct {
    pairs: []const core.Pair([]const u8, u8),
    pub fn strandSerialize(self: TextKeyed, access: anytype) @TypeOf(access.*).Error!void {
        try access.writePairs(self.pairs);
    }
};
test "a map's keys are held inline to 4 KiB of their bytes, past which a write needs an allocator" {
    const a: [2048]u8 = @splat('a');
    const b: [2049]u8 = @splat('b');
    var sink: std.Io.Writer.Allocating = .init(testing.allocator);
    defer sink.deinit();
    try json.write(&sink.writer, TextKeyed{ .pairs = &.{ .{ .key = &a, .value = 1 }, .{ .key = b[0..2048], .value = 2 } } }, .{});
    const over: TextKeyed = .{ .pairs = &.{ .{ .key = &a, .value = 1 }, .{ .key = &b, .value = 2 } } };
    try testing.expectError(error.OutOfMemory, json.write(&sink.writer, over, .{}));
    try json.write(&sink.writer, over, .{ .gpa = testing.allocator });
}
test "a map's first 128 keys are held inline, past which a write needs an allocator" {
    var names: [129][3]u8 = undefined;
    var pairs: [129]core.Pair([]const u8, u8) = undefined;
    for (&names, &pairs, 0..) |*name, *pair, i| {
        _ = try std.mem.print(name, "{d:0>3}", .{i});
        pair.* = .{ .key = name, .value = 0 };
    }
    var sink: std.Io.Writer.Allocating = .init(testing.allocator);
    defer sink.deinit();
    try json.write(&sink.writer, TextKeyed{ .pairs = pairs[0..128] }, .{});
    try testing.expectError(error.OutOfMemory, json.write(&sink.writer, TextKeyed{ .pairs = &pairs }, .{}));
    try json.write(&sink.writer, TextKeyed{ .pairs = &pairs }, .{ .gpa = testing.allocator });
}
test "containers nested 128 deep are held inline, past which a write needs an allocator" {
    var levels: [129]json.Value = undefined;
    levels[0] = .{ .array = &.{} };
    for (levels[1..], 0..) |*level, i| level.* = .{ .array = levels[i..][0..1] };
    var sink: std.Io.Writer.Allocating = .init(testing.allocator);
    defer sink.deinit();
    const limits: core.Limits = .{ .depth = 256 };
    try json.write(&sink.writer, levels[127], .{ .limits = limits });
    try testing.expectEqual(2 * 128, sink.written().len);
    try testing.expectError(error.OutOfMemory, json.write(&sink.writer, levels[128], .{ .limits = limits }));
    sink.clearRetainingCapacity();
    try json.write(&sink.writer, levels[128], .{ .limits = limits, .gpa = testing.allocator });
    try testing.expectEqual(2 * 129, sink.written().len);
}

test "a float of a std.json.Value is written as an f64 is, at any size" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "1e200", "-1e200", "1e-200", "5e-324", "1.7976931348623157e308", "0.5", "1.5e21" }) |spelling| {
        var read = try json.parseStdValue(std.testing.allocator, spelling, .{});
        defer read.deinit();
        var dynamic: std.Io.Writer.Allocating = .init(a);
        try json.write(&dynamic.writer, read.value, .{});
        var typed: std.Io.Writer.Allocating = .init(a);
        try json.write(&typed.writer, try std.fmt.parseFloat(f64, spelling), .{});
        try std.testing.expectEqualStrings(typed.written(), dynamic.written());
    }
    // Not finite, it is refused in JSON and written in JSON5.
    var buffer: [16]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    const infinite: std.json.Value = .{ .float = -std.math.inf(f64) };
    try std.testing.expectError(error.UnsupportedValue, json.write(&out, infinite, .{}));
    try json.json5.write(&out, infinite, .{});
    try std.testing.expectEqualStrings("-Infinity", out.buffered());
}

test "parseLeakyOwned keeps nothing of its input: JSON, JSONC and JSON5" {
    const Line = struct { plain: []const u8, escaped: []const u8, raw: json.Raw };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ json, json.jsonc, json.json5 }) |dialect| {
        var line = "{\"plain\":\"text\",\"escaped\":\"a\\nb\",\"raw\":[1,2]}".*;
        const owned = try dialect.parseLeakyOwned(Line, arena.allocator(), &line, .{});
        @memset(&line, 'x');
        try std.testing.expectEqualStrings("text", owned.plain);
        try std.testing.expectEqualStrings("a\nb", owned.escaped);
        try std.testing.expectEqualStrings("[1,2]", owned.raw.bytes);
    }
    try std.testing.expectError(error.InputLimit, json.parseLeakyOwned(u8, arena.allocator(), "1234", .{ .limits = .{ .input_bytes = .fromRaw(3) } }));
}
