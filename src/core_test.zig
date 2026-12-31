const shakedown = @import("shakedown");
const std = @import("std");
pub const core = @import("core.zig");
const key_index = @import("core/key_index.zig");
const fixtures = @import("testing/fixtures.zig");

test "S1 admission sees rejected inactive branches and recursive data" {
    const Node = struct {
        const Self = @This();
        value: i257,
        next: ?*const Self,
    };
    try std.testing.expect(core.describe(Node, .{}).support != .unsupported);
    try std.testing.expectEqual(core.Support.unsupported, core.describe(?std.mem.Allocator, .{}).support);
    try std.testing.expectEqualStrings(".child", core.describe(struct { child: std.Io }, .{}).path);
}

test "S1 finite budgets include borrowed spans and full wire frames" {
    var c: core.Context = .init(std.testing.allocator, .{ .depth = 1, .items = 2, .string_bytes = .fromRaw(3), .work = 8 }, .borrowed);
    try c.enter();
    try std.testing.expectError(error.DepthLimit, c.enter());
    c.leave();
    try c.node();
    try c.node();
    try std.testing.expectError(error.ItemLimit, c.node());
    try std.testing.expectError(error.LengthLimit, c.span(4, false));
    try c.chargeWork(8);
    try std.testing.expectError(error.WorkLimit, c.chargeWork(1));
}

test "S1 owner transfer invalidates source and frees only result storage" {
    var input = [_]u8{ 'o', 'k' };
    var p = try core.acquire([]const u8, .borrowed, std.testing.allocator, &input, .{}, struct {
        fn decode(c: *core.Context, bytes: []const u8) core.DecodeError![]const u8 {
            return c.retain(bytes, .borrowed, .prefer);
        }
    }.decode);
    var destination = p.take();
    try std.testing.expect(!p.isLive());
    try std.testing.expect(destination.isLive());
    destination.deinit();
    try std.testing.expectEqualStrings("ok", &input);
}

pub const Reference = @import("testing/Reference.zig");
const Record = struct {
    id: u8,
    label: []const u8 = "default",
    pub const strand = .{ .fields = .{ .id = .{ .name = "i", .aliases = &.{"id"} } } };
};
const record_bytes = [_]u8{ 6, 2, 3, 2, 'i', 'd', 2, 42, 3, 5, 'l', 'a', 'b', 'e', 'l', 3, 2, 'o', 'k', 0 };
fn decodeRecord(c: *core.Context, bytes: []const u8) core.DecodeError!Record {
    var backend: Reference = .{ .input = bytes };
    return core.deserialize(Record, &backend, c, .{});
}

test "S1 reference borrowed owned and default storage" {
    var bytes = record_bytes;
    var borrowed = try core.acquire(Record, .borrowed, std.testing.allocator, &bytes, .{}, decodeRecord);
    defer borrowed.deinit();
    var owned = try core.acquire(Record, .owned, std.testing.allocator, &bytes, .{}, decodeRecord);
    defer owned.deinit();
    try std.testing.expectEqual(@intFromPtr(&bytes[17]), @intFromPtr(borrowed.value.label.ptr));
    bytes[17] = 'x';
    try std.testing.expectEqualStrings("xk", borrowed.value.label);
    try std.testing.expectEqualStrings("ok", owned.value.label);
    var defaults = try core.acquire(Record, .owned, std.testing.allocator, &.{ 6, 1, 3, 1, 'i', 2, 2, 0 }, .{}, decodeRecord);
    defer defaults.deinit();
    try std.testing.expectEqualStrings("default", defaults.value.label);
    try std.testing.expect(defaults.value.label.ptr != @as([]const u8, "default").ptr);
}

test "S1 reference traverses ignored wire values with limits and exact payload ends" {
    const nested = [_]u8{ 6, 2, 3, 1, 'i', 2, 2, 3, 1, 'x', 5, 1, 5, 1, 2, 1, 0, 0, 0 };
    try std.testing.expectError(error.DepthLimit, core.acquire(Record, .owned, std.testing.allocator, &nested, .{ .limits = .{ .depth = 2 } }, decodeRecord));
    try std.testing.expectError(error.ItemLimit, core.acquire(Record, .owned, std.testing.allocator, &nested, .{ .limits = .{ .items = 5 } }, decodeRecord));
    try std.testing.expectError(error.LengthLimit, core.acquire(Record, .owned, std.testing.allocator, &record_bytes, .{ .limits = .{ .string_bytes = .fromRaw(1) } }, decodeRecord));
    try std.testing.expectError(error.SyntaxError, core.acquire(Record, .owned, std.testing.allocator, record_bytes[0 .. record_bytes.len - 1], .{}, decodeRecord));
    try std.testing.expectError(error.SyntaxError, core.acquire(Record, .owned, std.testing.allocator, &(record_bytes ++ .{7}), .{}, decodeRecord));
    try std.testing.expectError(error.AllocationLimit, core.acquire(Record, .owned, std.testing.allocator, &record_bytes, .{ .limits = .{ .allocation_bytes = .fromRaw(1) } }, decodeRecord));
    try std.testing.expectError(error.InputLimit, core.acquire(Record, .owned, std.testing.allocator, &record_bytes, .{ .limits = .{ .input_bytes = .fromRaw(1) } }, decodeRecord));
    try std.testing.expectError(error.WorkLimit, core.acquire(Record, .owned, std.testing.allocator, &record_bytes, .{ .limits = .{ .work = 1 } }, decodeRecord));
}

test "S1 aliases are duplicate slots and optional missing differs from null" {
    const duplicate = [_]u8{ 6, 2, 3, 1, 'i', 2, 2, 3, 2, 'i', 'd', 2, 3, 0 };
    try std.testing.expectError(error.DuplicateField, core.acquire(Record, .owned, std.testing.allocator, &duplicate, .{}, decodeRecord));
    try std.testing.expectError(error.MissingField, core.acquire(Record, .owned, std.testing.allocator, &.{ 6, 0, 0 }, .{}, decodeRecord));
}

fn ownedSweep(gpa: std.mem.Allocator) !void {
    var result = try core.acquire(Record, .owned, gpa, &record_bytes, .{}, decodeRecord);
    defer result.deinit();
    try std.testing.expectEqualStrings("ok", result.value.label);
}
test "S1 result arena allocation rollback fault sweep" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, ownedSweep, .{});
}

test "S1 semantic encoder fixed buffer zero allocations and same typed round trip" {
    var memory: [64]u8 = undefined;
    var out: Reference.Encoder = .{ .buffer = &memory };
    var c: core.Context = .init(std.testing.failing_allocator, .{}, .borrowed);
    try core.serialize(Record{ .id = 42, .label = "ok" }, &out, &c);
    try std.testing.expectEqual(@as(usize, 0), c.allocationRequested());
    var result = try core.acquire(Record, .borrowed, std.testing.allocator, memory[0..out.used], .{}, decodeRecord);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 42), result.value.id);
    try std.testing.expectEqualStrings("ok", result.value.label);
    try std.testing.expectEqual(@as(usize, 0), result.requested_peak);
    c = .init(std.testing.failing_allocator, .{ .output_bytes = .fromRaw(2) }, .borrowed);
    out.used = 0;
    try std.testing.expectError(error.OutputLimit, core.serialize(Record{ .id = 1 }, &out, &c));
}

test "S1 scratch allocator settles each charge: consumed when an allocation, resize or remap succeeds, given back when it fails" {
    var buffer: [64]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    var c: core.Context = .init(std.testing.failing_allocator, .{}, .borrowed);
    var scratch = c.scratch(fixed.allocator());
    const a = scratch.allocator();
    const memory = try a.alloc(u8, 8);
    try std.testing.expect(c.allocation_budget.settled());
    try std.testing.expect(a.resize(memory, 16));
    try std.testing.expect(c.allocation_budget.settled());
    _ = a.remap(memory.ptr[0..16], 32) orelse return error.TestUnexpectedResult;
    try std.testing.expect(c.allocation_budget.settled());
    try std.testing.expectEqual(@as(usize, 32), c.allocationRequested());
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 128));
    try std.testing.expect(c.allocation_budget.settled());
    try std.testing.expectEqual(@as(usize, 32), c.allocationRequested());
}

test "S1 a list kept in a fixed scratch grows where it lies, so what it needs is its own size and no target's growth steps" {
    var buffer: [2048]u8 = @splat(0);
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    var c: core.Context = .init(fixed.allocator(), .{}, .borrowed);
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(c.allocator());
    // Each copy left behind, 1100 bytes took 3820 on x86_64 and 3283 on riscv64.
    for (0..1100) |i| try list.append(c.allocator(), @truncate(i));
    try std.testing.expectEqual(@as(usize, 1100), list.items.len);
    try std.testing.expect(c.allocation_budget.settled());
}

test "what a parse reads through pointers is written within the same depth" {
    const json = @import("json.zig");
    const Node = struct { v: u8, next: ?*const @This() = null };
    const Kept = struct {
        at: struct { x: u8 = 0, label: []const u8 = "none", more: []const []const u8 = &.{"a"} } = .{},
        n: u8,
        pub const strand = .{ .fields = .{ .at = .{ .omit = .default_value } } };
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const depth = 100;
    var document: std.Io.Writer.Allocating = .init(arena.allocator());
    for (0..depth) |_| try document.writer.writeAll("{\"v\":1,\"next\":");
    try document.writer.writeAll("null");
    for (0..depth) |_| try document.writer.writeByte('}');
    const text = document.written();
    const limits: core.Limits = .{ .depth = depth };
    const chain = try json.parseLeaky(Node, arena.allocator(), text, .{ .limits = limits });
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    try json.write(&out.writer, chain, .{ .limits = limits });
    try std.testing.expectEqualStrings(text, out.written());
    try std.testing.expectError(error.DepthLimit, json.write(&out.writer, chain, .{ .limits = .{ .depth = depth - 1 } }));
    // A field compared to its default is not written, so it needs no level of its own.
    out.clearRetainingCapacity();
    try json.write(&out.writer, Kept{ .n = 1 }, .{ .limits = .{ .depth = 1 } });
    try std.testing.expectEqualStrings("{\"n\":1}", out.written());
}

test "S1 checked encoding rejects active cycles and invalid UTF8" {
    const Node = struct {
        const Self = @This();
        next: ?*const Self,
    };
    var node: Node = .{ .next = null };
    node.next = &node;
    var memory: [64]u8 = undefined;
    var out: Reference.Encoder = .{ .buffer = &memory };
    var c: core.Context = .init(std.testing.failing_allocator, .{}, .borrowed);
    try std.testing.expectError(error.CycleDetected, core.serialize(&node, &out, &c));
    c = .init(std.testing.failing_allocator, .{}, .borrowed);
    try std.testing.expectError(error.InvalidUtf8, core.serialize(@as([]const u8, &.{0xff}), &out, &c));
}

fn decoded(comptime T: type, c: *core.Context, input: []const u8) @TypeOf(core.deserialize(T, @as(*Reference, undefined), c, .{})) {
    var backend: Reference = .{ .input = input };
    return core.deserialize(T, &backend, c, .{});
}

test "S1 transient spans always copy and require borrow rejects scratch" {
    var c: core.Context = .init(std.testing.allocator, .{}, .borrowed);
    const input: []const u8 = "temporary";
    const copy = try c.retain(input, .transient, .prefer);
    defer std.testing.allocator.free(copy);
    try std.testing.expect(copy.ptr != input.ptr);
    try std.testing.expectError(error.BorrowUnavailable, c.retain(input, .transient, .require));
}

test "S1 mutable aligned and sentinel span storage is independently typed" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var c: core.Context = .init(arena.allocator(), .{}, .borrowed);
    const input = [_]u8{ 3, 2, 'o', 'k' };
    const mutable = try decoded([]u8, &c, &input);
    try std.testing.expect(@intFromPtr(mutable.ptr) != @intFromPtr(&input[2]));
    const aligned = try decoded([]align(32) const u8, &c, &input);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(aligned.ptr) % 32);
    const terminated = try decoded([:0]const u8, &c, &input);
    try std.testing.expectEqual(@as(u8, 0), terminated[terminated.len]);
    try std.testing.expectEqualStrings("ok", terminated);
}

test "S1 numeric conversion checks signed min and destination width without floats" {
    var c: core.Context = .init(std.testing.failing_allocator, .{}, .borrowed);
    try std.testing.expectEqual(@as(i8, -128), try decoded(i8, &c, &.{ 9, 128 }));
    try std.testing.expectError(error.NumberOutOfRange, decoded(i8, &c, &.{ 2, 128 }));
    try std.testing.expectError(error.NumberOutOfRange, decoded(u7, &c, &.{ 2, 128 }));
    try std.testing.expectError(error.NumberOutOfRange, decoded(u128, &c, &.{ 9, 1 }));
    try std.testing.expectEqual(@as(i257, 255), try decoded(i257, &c, &.{ 2, 255 }));
}

test "S1 a json.Value takes a float only where a double holds it" {
    const Value = @import("json.zig").Value;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var c: core.Context = .init(arena.allocator(), .{}, .borrowed);
    var input: [17]u8 = undefined;
    input[0] = 18;
    std.mem.writeInt(u128, input[1..], @bitCast(@as(f128, 0.25)), .little);
    try std.testing.expectEqualStrings("0.25", (try decoded(Value, &c, &input)).number);
    std.mem.writeInt(u128, input[1..], @bitCast(@as(f128, 0.1)), .little);
    try std.testing.expectError(error.InexactNumber, decoded(Value, &c, &input));
}

pub const Checked = struct {
    value: u8,
    pub fn strandDeserialize(access: anytype) core.DecodeError!Checked {
        const value = try access.read(u8);
        if (value > 100) return error.CustomRejected;
        return .{ .value = value };
    }
    pub fn strandSerialize(self: Checked, access: anytype) core.EncodeError!void {
        try access.write(self.value);
    }
};
pub const Twice = struct {
    pub fn strandDeserialize(access: anytype) core.DecodeError!Twice {
        _ = try access.read(u8);
        _ = try access.read(u8);
        return .{};
    }
};
test "S1 hooks consume exactly one bounded surrogate and reject before publication" {
    var c: core.Context = .init(std.testing.failing_allocator, .{}, .borrowed);
    try std.testing.expectEqual(@as(u8, 42), (try decoded(Checked, &c, &.{ 2, 42 })).value);
    try std.testing.expectError(error.CustomRejected, decoded(Checked, &c, &.{ 2, 200 }));
    try std.testing.expectError(error.CustomRejected, decoded(Twice, &c, &.{ 2, 1, 2, 2 }));
}

test "S1 skip validation rejects invalid ignored text and false count hints" {
    try std.testing.expectError(error.InvalidUtf8, core.acquire(Record, .borrowed, std.testing.allocator, &.{ 6, 2, 3, 1, 'i', 2, 1, 3, 1, 'x', 3, 1, 0xff, 0 }, .{}, decodeRecord));
    try std.testing.expectError(error.SyntaxError, core.acquire(Record, .borrowed, std.testing.allocator, &.{ 6, 1, 3, 1, 'i', 2, 1, 3, 1, 'x', 2, 3, 0 }, .{}, decodeRecord));
}

const AlignedRecord = struct { value: []align(32) const u8 };
test "S1 NoResize allocation fault sweep covers aligned sentinel trees" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var no_resize: shakedown.alloc.NoResize = .init(gpa);
            var result = try core.acquire(AlignedRecord, .owned, no_resize.allocator(), &.{ 6, 1, 3, 5, 'v', 'a', 'l', 'u', 'e', 3, 2, 'o', 'k', 0 }, .{}, struct {
                fn decode(c: *core.Context, bytes: []const u8) core.DecodeError!AlignedRecord {
                    return decoded(AlignedRecord, c, bytes);
                }
            }.decode);
            defer result.deinit();
            try std.testing.expectEqualStrings("ok", result.value.value);
        }
    }.run, .{});
}

/// With 24 bytes in each, std's arena alone fits the four in one node at 8
/// past a multiple of 32, and takes a second at the multiple itself.
const AlignedTexts = struct {
    a: []align(32) const u8,
    b: []align(32) const u8,
    c: []align(32) const u8,
    d: []align(32) const u8,
};
test "a record aligned to 32 takes the same memory wherever the allocator's blocks lie, parsed and copied" {
    const text = "twenty-four bytes of it.";
    const input: []const u8 = "\x06\x04" ++ "\x03\x01a\x03\x18" ++ text ++ "\x03\x01b\x03\x18" ++ text ++
        "\x03\x01c\x03\x18" ++ text ++ "\x03\x01d\x03\x18" ++ text ++ "\x00";
    const make = struct {
        fn decode(c: *core.Context, bytes: []const u8) core.DecodeError!AlignedTexts {
            return decoded(AlignedTexts, c, bytes);
        }
        fn parse(gpa: std.mem.Allocator, limits: core.Limits) !core.Parsed(AlignedTexts) {
            return core.acquire(AlignedTexts, .owned, gpa, input, .{ .limits = limits }, decode);
        }
        fn copy(gpa: std.mem.Allocator, limits: core.Limits) !core.Parsed(AlignedTexts) {
            const bytes: [text.len]u8 align(32) = text.*;
            return core.clone(gpa, AlignedTexts{ .a = &bytes, .b = &bytes, .c = &bytes, .d = &bytes }, limits);
        }
    };
    try fixtures.expectPlacedAlike(make.parse);
    try fixtures.expectPlacedAlike(make.copy);
}
test "an arena's last aligned block grows in place and is taken back, wherever the node lies" {
    for ([_]usize{ 0, 8 }) |offset| {
        var placed: fixtures.Placed = .{ .offset = offset };
        defer placed.deinit();
        var arena: core.Arena = .init(placed.allocator());
        defer arena.deinit();
        const a = arena.allocator();
        // Room for all that follows: one node.
        _ = try a.alloc(u8, 1024);
        const first = try a.alignedAlloc(u8, .@"32", 10);
        try std.testing.expect(std.mem.isAligned(@intFromPtr(first.ptr), 32));
        @memset(first, 1);
        try std.testing.expect(a.resize(first, 100));
        const grown: []align(32) u8 = first.ptr[0..100];
        @memset(grown[10..], 2);
        // A block after it is past its end, and holds it where it is.
        const after = try a.alloc(u8, 8);
        try std.testing.expect(@intFromPtr(after.ptr) >= @intFromPtr(grown.ptr) + grown.len);
        try std.testing.expect(!a.resize(grown, 101));
        try std.testing.expect(a.resize(grown, 50));
        const kept: []align(32) u8 = grown[0..50];
        for (kept, 0..) |byte, i| try std.testing.expectEqual(@as(u8, if (i < 10) 1 else 2), byte);
        // The last one is given back whole, and the next lies where it did.
        const last = try a.alignedAlloc(u8, .@"64", 24);
        const place = @intFromPtr(last.ptr);
        a.free(last);
        const next = try a.alignedAlloc(u8, .@"64", 24);
        try std.testing.expectEqual(place, @intFromPtr(next.ptr));
        // An earlier one is not the arena's to take back.
        a.free(kept);
        try std.testing.expect(a.resize(next, 25));
        // A size that room to align would carry past the largest is refused.
        try std.testing.expectEqual(@as(?[*]u8, null), a.rawAlloc(std.math.maxInt(usize) - 8, .@"32", @returnAddress()));
        try std.testing.expectEqual(@as(usize, 1), placed.sizes.items.len);
    }
}

fn generatedReference(_: void, case: *shakedown.Case) anyerror!void {
    const labels = [_][]const u8{ "plain", "a\nb", "say \"yes\"", "λ", "" };
    const value: Record = .{ .id = shakedown.gen.int(case.source, u8), .label = shakedown.gen.oneOf(case.source, []const u8, &labels) };
    var memory: [128]u8 = undefined;
    var output: Reference.Encoder = .{ .buffer = &memory };
    var c: core.Context = .init(std.testing.failing_allocator, .{}, .borrowed);
    try core.serialize(value, &output, &c);
    var parsed = try core.acquire(Record, .owned, case.gpa, memory[0..output.used], .{}, decodeRecord);
    defer parsed.deinit();
    try std.testing.expectEqualDeep(value, parsed.value);
}
test "fuzz: S1 generated 512 reference encode decode owned equality retained seed" {
    try shakedown.check(std.testing.allocator, {}, generatedReference, .{ .cases = 512, .seed = 0x737472616e645331 });
}

test "fuzz: S1 bounded reference data with testing allocator" {
    try shakedown.check(std.testing.allocator, {}, struct {
        fn run(_: void, case: *shakedown.Case) anyerror!void {
            var input: [4096]u8 = undefined;
            const data = shakedown.gen.bytesInto(case.source, &input);
            var parsed = core.acquire(Record, .owned, std.testing.allocator, data, .{ .limits = .{ .input_bytes = .fromRaw(4096), .allocation_bytes = .fromRaw(8192), .work = 16384, .depth = 16 } }, decodeRecord) catch return;
            parsed.deinit();
        }
    }.run, .{});
}

const ReferenceRaw = core.Raw(Reference.Format);
fn decodeRaw(c: *core.Context, bytes: []const u8) core.DecodeError!ReferenceRaw {
    return decoded(ReferenceRaw, c, bytes);
}
test "S1 format branded raw validates complete nested values with ownership and limits" {
    const input = [_]u8{ 5, 1, 5, 1, 2, 42, 0, 0 };
    var parsed = try core.acquire(ReferenceRaw, .owned, std.testing.allocator, &input, .{}, decodeRaw);
    defer parsed.deinit();
    try std.testing.expectEqualSlices(u8, &input, parsed.value.bytes);
    try std.testing.expect(parsed.value.bytes.ptr != &input);
    try std.testing.expectError(error.DepthLimit, core.acquire(ReferenceRaw, .borrowed, std.testing.allocator, &input, .{ .limits = .{ .depth = 1 } }, decodeRaw));
    var buffer: [32]u8 = undefined;
    var out: Reference.Encoder = .{ .buffer = &buffer };
    var c: core.Context = .init(std.testing.failing_allocator, .{}, .borrowed);
    try core.serialize(parsed.value, &out, &c);
    try std.testing.expectEqualSlices(u8, &input, buffer[0..out.used]);
    c = .init(std.testing.failing_allocator, .{}, .borrowed);
    try std.testing.expectError(error.InvalidRaw, core.serialize(ReferenceRaw{ .bytes = &.{ 5, 1, 2, 42 } }, &out, &c));
}

test "S1 bounded indefinite sequences and generic nontext map keys skip entirely" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var c: core.Context = .init(arena.allocator(), .{}, .owned);
    const values = try decoded([]const u8, &c, &.{ 3, 2, 42, 43 });
    try std.testing.expectEqualSlices(u8, &.{ 42, 43 }, values);
    const numbers = try decoded([]const u16, &c, &.{ 10, 2, 42, 2, 43, 0 });
    try std.testing.expectEqualSlices(u16, &.{ 42, 43 }, numbers);
    var raw = try core.acquire(ReferenceRaw, .owned, std.testing.allocator, &.{ 11, 2, 1, 2, 2, 0 }, .{}, decodeRaw);
    defer raw.deinit();
    try std.testing.expectEqual(@as(usize, 6), raw.value.bytes.len);
}

test "S1 positive type shapes use installed type info and preserve exact fixed arity" {
    var c: core.Context = .init(std.testing.failing_allocator, .{}, .borrowed);
    const numbers = [_]u8{ 5, 2, 2, 1, 2, 2, 0 };
    try std.testing.expectEqualSlices(u8, &.{ 1, 2 }, &(try decoded([2]u8, &c, &numbers)));
    const terminated = try decoded([2:0]u8, &c, &numbers);
    try std.testing.expectEqual(@as(u8, 0), terminated[2]);
    try std.testing.expectEqual(@as(@Vector(2, u8), .{ 1, 2 }), try decoded(@Vector(2, u8), &c, &numbers));
    try std.testing.expectEqual(.{ @as(u8, 1), @as(u8, 2) }, try decoded(struct { u8, u8 }, &c, &numbers));
    const Enum = enum { one, two };
    try std.testing.expectEqual(Enum.two, try decoded(Enum, &c, &.{ 3, 3, 't', 'w', 'o' }));
    try std.testing.expect(core.describe(packed struct { value: u4 }, .{}).support == .supported);
    try std.testing.expect(core.describe(extern struct { value: u32 }, .{}).support == .supported);
    try std.testing.expect(core.describe(union(enum) { ready: void, value: u257 }, .{}).support != .unsupported);
    try std.testing.expect(core.describe(union { x: u8, y: u16 }, .{}).support == .unsupported);
    try std.testing.expect(core.describe(?*const std.Io.File, .{}).support == .unsupported);
}

test "S1 skip decode and duplicate first last policies remain bounded" {
    const First = struct {
        value: u8,
        pub const strand = .{ .duplicates = .first };
    };
    const Last = struct {
        value: u8,
        pub const strand = .{ .duplicates = .last };
    };
    const Skip = struct {
        value: u8 = 7,
        pub const strand = .{ .fields = .{ .value = .{ .skip_decode = true } } };
    };
    var c: core.Context = .init(std.testing.failing_allocator, .{}, .borrowed);
    const input = [_]u8{ 6, 2, 3, 5, 'v', 'a', 'l', 'u', 'e', 2, 1, 3, 5, 'v', 'a', 'l', 'u', 'e', 2, 2, 0 };
    try std.testing.expectEqual(@as(u8, 1), (try decoded(First, &c, &input)).value);
    try std.testing.expectEqual(@as(u8, 2), (try decoded(Last, &c, &input)).value);
    // A field passed over is still one key, which its record has once.
    try std.testing.expectError(error.DuplicateField, decoded(Skip, &c, &input));
    const once = [_]u8{ 6, 1, 3, 5, 'v', 'a', 'l', 'u', 'e', 2, 1, 0 };
    try std.testing.expectEqual(@as(u8, 7), (try decoded(Skip, &c, &once)).value);
}

pub const Rejected = struct {
    text: []const u8,
    pub fn strandDeserialize(access: anytype) (@TypeOf(access.*).Error || error{PolicyDenied})!Rejected {
        _ = try access.read([]const u8);
        return error.PolicyDenied;
    }
};
fn rejectionSweep(gpa: std.mem.Allocator) !void {
    var result = core.acquire(Rejected, .owned, gpa, &.{ 3, 2, 'o', 'k' }, .{}, struct {
        fn decode(c: *core.Context, bytes: []const u8) (core.DecodeError || error{PolicyDenied})!Rejected {
            return decoded(Rejected, c, bytes);
        }
    }.decode) catch |err| switch (err) {
        error.PolicyDenied => return,
        else => return err,
    };
    result.deinit();
    return error.ExpectedRejection;
}
test "S1 named custom failures compose and rollback allocated surrogate data" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, rejectionSweep, .{});
}

test "S1 one way fields never overwrite another field direction exclusion" {
    const Write = struct {
        pub const Self = @This();
        pub fn strandSerialize(_: Self, _: anytype) core.EncodeError!void {}
    };
    const Read = struct {
        pub const Self = @This();
        pub fn strandDeserialize(_: anytype) core.DecodeError!Self {
            return .{};
        }
    };
    const directions = core.describe(struct { write: Write, read: Read }, .{});
    try std.testing.expect(!directions.encode and !directions.decode);
    const missing_default = core.describe(struct {
        value: u8,
        pub const strand = .{ .fields = .{ .value = .{ .skip_decode = true } } };
    }, .{});
    try std.testing.expectEqual(core.Support.unsupported, missing_default.support);
}

test "S1 canonical raw refuses unnormalized bytes before output" {
    const Canonical = struct {
        pub const Error = core.EncodeError;
        pub const Format = Reference.Format;
        pub const canonical = true;
        pub const capabilities: core.Capabilities = .{};
    };
    var backend: Canonical = .{};
    var c: core.Context = .init(std.testing.failing_allocator, .{}, .borrowed);
    try std.testing.expectError(error.UnsupportedValue, core.serialize(ReferenceRaw{ .bytes = &.{ 2, 42 } }, &backend, &c));
    try std.testing.expectEqual(@as(usize, 0), c.outputUsed());
}

const FactoryRecord = struct {
    payload: []const u8,
    pub const strand = .{ .fields = .{ .payload = .{ .default = makeDefault } } };
    pub fn makeDefault(c: *core.Context) core.DecodeError![]const u8 {
        const bytes = try c.alloc(u8, 2);
        @memcpy(bytes, "ok");
        return bytes;
    }
};
fn factoryDecode(c: *core.Context, input: []const u8) core.DecodeError!FactoryRecord {
    return decoded(FactoryRecord, c, input);
}
fn factorySweep(gpa: std.mem.Allocator) !void {
    var value = try core.acquire(FactoryRecord, .owned, gpa, &.{ 6, 0, 0 }, .{}, factoryDecode);
    defer value.deinit();
    try std.testing.expectEqualStrings("ok", value.value.payload);
}
test "S1 missing default factory has budgeted allocation and complete failure rollback" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, factorySweep, .{});
    try std.testing.expectError(error.AllocationLimit, core.acquire(FactoryRecord, .owned, std.testing.allocator, &.{ 6, 0, 0 }, .{ .limits = .{ .allocation_bytes = .fromRaw(1) } }, factoryDecode));
    try std.testing.expectError(error.UnexpectedType, core.acquire(FactoryRecord, .owned, std.testing.allocator, &.{ 6, 1, 3, 7, 'p', 'a', 'y', 'l', 'o', 'a', 'd', 7, 0 }, .{}, factoryDecode));
}

const FieldRecord = struct {
    is_ready: u8,
    item_count: u8,
    pub const strand = .{ .rename_all = .camel_case, .fields = .{
        .is_ready = .{ .codec = BoolByte },
        .item_count = .{ .range = .{ .min = 1, .max = 8 }, .validate = even },
    } };
    pub fn even(value: u8) bool {
        return value % 2 == 0;
    }
    pub const BoolByte = struct {
        pub fn encode(value: u8, access: anytype) @TypeOf(access.*).Error!void {
            try access.write(value != 0);
        }
        pub fn decode(access: anytype) @TypeOf(access.*).Error!u8 {
            return @intFromBool(try access.read(bool));
        }
    };
};
test "S1 field codec casing range and validation share both directions" {
    var storage: [128]u8 = undefined;
    var out: Reference.Encoder = .{ .buffer = &storage };
    var c: core.Context = .init(std.testing.failing_allocator, .{}, .borrowed);
    try core.serialize(FieldRecord{ .is_ready = 1, .item_count = 4 }, &out, &c);
    c = .init(std.testing.failing_allocator, .{}, .borrowed);
    const value = try decoded(FieldRecord, &c, storage[0..out.used]);
    try std.testing.expectEqual(@as(u8, 1), value.is_ready);
    try std.testing.expectEqual(@as(u8, 4), value.item_count);
    out.used = 0;
    c = .init(std.testing.failing_allocator, .{}, .borrowed);
    try std.testing.expectError(error.NumberOutOfRange, core.serialize(FieldRecord{ .is_ready = 0, .item_count = 9 }, &out, &c));
    out.used = 0;
    c = .init(std.testing.failing_allocator, .{}, .borrowed);
    try std.testing.expectError(error.CustomRejected, core.serialize(FieldRecord{ .is_ready = 0, .item_count = 3 }, &out, &c));
}
test "S1 omit default compares slice contents rather than identity" {
    const WithDefault = struct {
        value: []const u8 = "ok",
        pub const strand = .{ .fields = .{ .value = .{ .omit = .default_value } } };
    };
    var different_storage = [_]u8{ 'o', 'k' };
    var storage: [64]u8 = undefined;
    var out: Reference.Encoder = .{ .buffer = &storage };
    var c: core.Context = .init(std.testing.failing_allocator, .{}, .borrowed);
    try core.serialize(WithDefault{ .value = &different_storage }, &out, &c);
    try std.testing.expectEqualSlices(u8, &.{ 6, 0, 0 }, storage[0..out.used]);
}

const External = union(enum) {
    count: u8,
    empty: void,
    unknown: void,
    pub const strand = .{ .other = "unknown", .variants = .{ .count = .{ .name = "c", .aliases = &.{"count"} } } };
};
const Internal = union(enum) {
    count: struct { value: u8 },
    empty: void,
    pub const strand = .{ .tag = "type" };
};
const Adjacent = union(enum) {
    count: u8,
    empty: void,
    pub const strand = .{ .tag = "t", .content = "c", .duplicates = .last };
};
test "S1 external internal adjacent tagged payloads round trip and never relax repeated tags" {
    var memory: [128]u8 = undefined;
    var out: Reference.Encoder = .{ .buffer = &memory };
    var c: core.Context = .init(std.testing.failing_allocator, .{}, .borrowed);
    try core.serialize(External{ .count = 9 }, &out, &c);
    c = .init(std.testing.failing_allocator, .{}, .borrowed);
    try std.testing.expectEqual(@as(u8, 9), (try decoded(External, &c, memory[0..out.used])).count);
    c = .init(std.testing.failing_allocator, .{}, .borrowed);
    try std.testing.expectEqual(External.unknown, try decoded(External, &c, &.{ 12, 1, 'x', 5, 1, 2, 1, 0, 0 }));
    out.used = 0;
    c = .init(std.testing.failing_allocator, .{}, .borrowed);
    try core.serialize(Internal{ .count = .{ .value = 5 } }, &out, &c);
    c = .init(std.testing.failing_allocator, .{}, .borrowed);
    try std.testing.expectEqual(@as(u8, 5), (try decoded(Internal, &c, memory[0..out.used])).count.value);
    out.used = 0;
    c = .init(std.testing.failing_allocator, .{}, .borrowed);
    try core.serialize(Adjacent{ .count = 7 }, &out, &c);
    c = .init(std.testing.failing_allocator, .{}, .borrowed);
    try std.testing.expectEqual(@as(u8, 7), (try decoded(Adjacent, &c, memory[0..out.used])).count);
    const content_first = [_]u8{ 6, 2, 3, 1, 'c', 2, 8, 3, 1, 't', 3, 5, 'c', 'o', 'u', 'n', 't', 0 };
    c = .init(std.testing.failing_allocator, .{ .items = 5, .depth = 1 }, .borrowed);
    try std.testing.expectEqual(@as(u8, 8), (try decoded(Adjacent, &c, &content_first)).count);
    const repeated = [_]u8{ 6, 3, 3, 1, 't', 3, 5, 'c', 'o', 'u', 'n', 't', 3, 1, 'c', 2, 8, 3, 1, 't', 3, 5, 'c', 'o', 'u', 'n', 't', 0 };
    c = .init(std.testing.failing_allocator, .{}, .borrowed);
    try std.testing.expectError(error.DuplicateField, decoded(Adjacent, &c, &repeated));
    c = .init(std.testing.failing_allocator, .{}, .borrowed);
    try std.testing.expectError(error.UnknownVariant, decoded(Adjacent, &c, &.{ 6, 2, 3, 1, 'c', 2, 8, 3, 1, 't', 3, 1, 'x', 0 }));
}

test "S1 ordered generic maps and unicode scalar preserve meaning and ownership" {
    const Map = core.Pairs(u8, []const u8);
    const entries = [_]core.Pair(u8, []const u8){ .{ .key = 1, .value = "one" }, .{ .key = 1, .value = "again" } };
    var memory: [128]u8 = undefined;
    var out: Reference.Encoder = .{ .buffer = &memory };
    var c: core.Context = .init(std.testing.failing_allocator, .{}, .borrowed);
    try core.serialize(Map{ .items = &entries }, &out, &c);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    c = .init(arena.allocator(), .{}, .owned);
    const result = try decoded(Map, &c, memory[0..out.used]);
    try std.testing.expectEqual(@as(usize, 2), result.items.len);
    try std.testing.expectEqualStrings("again", result.items[1].value);
    try std.testing.expect(core.describe(Map, .{ .map_keys = .text_only }).support != .unsupported);
    try std.testing.expectEqual(core.Support.unsupported, core.describe(core.Pairs([2]u8, u8), .{ .map_keys = .text_only }).support);
    out.used = 0;
    c = .init(std.testing.failing_allocator, .{}, .borrowed);
    try core.serialize(core.Scalar{ .value = 0x1f30d }, &out, &c);
    c = .init(std.testing.failing_allocator, .{}, .borrowed);
    try std.testing.expectEqual(@as(u21, 0x1f30d), (try decoded(core.Scalar, &c, memory[0..out.used])).value);
    out.used = 0;
    c = .init(std.testing.failing_allocator, .{}, .borrowed);
    try std.testing.expectError(error.InvalidUtf8, core.serialize(core.Scalar{ .value = 0xd800 }, &out, &c));
}
fn pairsSweep(gpa: std.mem.Allocator) !void {
    const Map = core.Pairs(u8, []const u8);
    var result = try core.acquire(Map, .owned, gpa, &.{ 13, 2, 2, 1, 3, 1, 'a', 2, 2, 3, 1, 'b', 0 }, .{}, struct {
        fn decode(c: *core.Context, input: []const u8) core.DecodeError!Map {
            return decoded(Map, c, input);
        }
    }.decode);
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 2), result.value.items.len);
}
test "S1 generic map backing and retained spans fault sweep" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, pairsSweep, .{});
}

fn cloneSweep(gpa: std.mem.Allocator) !void {
    var bytes = [_]u8{ 'o', 'k' };
    const value: struct { text: []const u8, sentinel: [2:0]u8, lanes: @Vector(2, u8) } = .{ .text = &bytes, .sentinel = .{ 1, 2 }, .lanes = .{ 3, 4 } };
    var result = try core.clone(gpa, value, .{});
    defer result.deinit();
    bytes[0] = 'x';
    try std.testing.expectEqualStrings("ok", result.value.text);
    try std.testing.expectEqual(@as(u8, 0), result.value.sentinel[2]);
    try std.testing.expectEqual(@as(u8, 4), result.value.lanes[1]);
    try std.testing.expect(result.allocator_resident_bytes >= result.retained_bytes);
}
test "S1 checked clone separates input lifetime preserves fixed shape and rolls back" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, cloneSweep, .{});
    try std.testing.expectError(error.AllocationLimit, core.clone(std.testing.allocator, @as([]const u8, "too long"), .{ .allocation_bytes = .fromRaw(1) }));
    try std.testing.expectError(error.LengthLimit, core.clone(std.testing.allocator, @as([]const u8, "too long"), .{ .string_bytes = .fromRaw(1) }));
}
test "a checked clone onto a caller's arena is bounded per copy and independent of its source" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var bytes = [_]u8{ 'o', 'k' };
    const value: struct { text: []const u8, items: []const u16 } = .{ .text = &bytes, .items = &.{ 1, 2, 3 } };
    const copy = try core.cloneLeaky(arena.allocator(), value, .{});
    bytes[0] = 'x';
    try std.testing.expectEqualStrings("ok", copy.text);
    try std.testing.expectEqualSlices(u16, &.{ 1, 2, 3 }, copy.items);
    try std.testing.expectError(error.LengthLimit, core.cloneLeaky(arena.allocator(), @as([]const u8, "too long"), .{ .string_bytes = .fromRaw(1) }));
    try std.testing.expectError(error.AllocationLimit, core.cloneLeaky(arena.allocator(), @as([]const u8, "too long"), .{ .allocation_bytes = .fromRaw(1) }));
}
test "an adopted arena is released by its owner" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    const items = try arena.allocator().dupe(u32, &.{ 7, 8 });
    var owner = core.adopt([]u32, std.testing.allocator, &arena, items);
    // The arena handed its storage over and holds nothing now.
    try std.testing.expectEqual(@as(usize, 0), arena.queryCapacity());
    try std.testing.expectEqualSlices(u32, &.{ 7, 8 }, owner.value);
    try std.testing.expect(owner.allocator_resident_bytes >= 8);
    owner.deinit();
}
fn leakySweep(gpa: std.mem.Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const value = try core.acquireLeaky(FactoryRecord, arena.allocator(), &.{ 6, 0, 0 }, .{}, factoryDecode);
    try std.testing.expectEqualStrings("ok", value.payload);
}
test "S1 caller arena accounting failures publish no result and reset cleans retained requests" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, leakySweep, .{});
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.AllocationLimit, core.acquireLeaky(FactoryRecord, arena.allocator(), &.{ 6, 0, 0 }, .{ .limits = .{ .allocation_bytes = .fromRaw(1) } }, factoryDecode));
}
test "S1 a caller arena acquisition reads under its acceptance and fills its diagnostics" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    // The record's own id, then a member no field names.
    const input = [_]u8{ 6, 2, 3, 1, 'i', 2, 1, 3, 1, 'x', 2, 3, 0 };
    try std.testing.expectEqual(@as(u8, 1), (try core.acquireLeaky(Record, arena.allocator(), &input, .{}, decodeRecord)).id);
    var diagnostics: core.Diagnostics = .{};
    try std.testing.expectError(error.UnknownField, core.acquireLeaky(Record, arena.allocator(), &input, .{
        .acceptance = .{ .reject_unknown_fields = true },
        .diagnostics = &diagnostics,
    }, decodeRecord));
    try std.testing.expectEqual(@as(usize, 1), diagnostics.path.len);
    try std.testing.expect(diagnostics.offset != 0);
}

test "S1 nominal semantic wrappers retain unit newtype and fixed tuple distinctions" {
    var memory: [128]u8 = undefined;
    inline for (.{ core.NamedUnit("unit"){}, core.Newtype(u8, "id"){ .value = 7 }, core.NamedTuple(struct { u8, u8 }, "point"){ .value = .{ 1, 2 } } }) |value| {
        var out: Reference.Encoder = .{ .buffer = &memory };
        var c: core.Context = .init(std.testing.failing_allocator, .{}, .borrowed);
        try core.serialize(value, &out, &c);
        c = .init(std.testing.failing_allocator, .{}, .borrowed);
        const result = try decoded(@TypeOf(value), &c, memory[0..out.used]);
        try std.testing.expectEqualDeep(value, result);
        try std.testing.expectEqual(core.Support.unsupported, core.describe(@TypeOf(value), .{ .named_shapes = false }).support);
    }
}

test "S1 strict caller policy tightens schema and diagnostics survive input mutation" {
    const Loose = struct {
        id: u8,
        pub const strand = .{ .unknown_fields = .ignore, .duplicates = .last };
    };
    var diagnostics: core.Diagnostics = .{};
    var c: core.Context = .init(std.testing.failing_allocator, .{}, .borrowed);
    c.acceptance = .{ .duplicates = .reject, .reject_unknown_fields = true };
    c.diagnostics = &diagnostics;
    try std.testing.expectError(error.DuplicateField, decoded(Loose, &c, &.{ 6, 2, 3, 2, 'i', 'd', 2, 1, 3, 2, 'i', 'd', 2, 2, 0 }));
    try std.testing.expectEqual(@as(usize, 1), diagnostics.path.len);
    diagnostics = .{};
    var input = [_]u8{ 6, 1, 3, 1, 'x', 2, 1, 0 };
    c = .init(std.testing.failing_allocator, .{}, .borrowed);
    c.acceptance.reject_unknown_fields = true;
    c.diagnostics = &diagnostics;
    try std.testing.expectError(error.UnknownField, decoded(Loose, &c, &input));
    input[4] = 'z';
    try std.testing.expectEqualStrings("x", diagnostics.path.frames()[0].name.view());
}
test "S1 diagnostics hold no raw control byte from a hostile unknown field name" {
    const Loose = struct { id: u8 };
    var diagnostics: core.Diagnostics = .{};
    var c: core.Context = .init(std.testing.failing_allocator, .{}, .borrowed);
    c.diagnostics = &diagnostics;
    c.acceptance.reject_unknown_fields = true;
    // An unknown field named "a\n\x1b[2Jb": a newline and a terminal escape.
    const input = [_]u8{ 6, 1, 3, 6, 'a', '\n', 0x1b, '[', '2', 'J', 2, 1, 0 };
    try std.testing.expectError(error.UnknownField, decoded(Loose, &c, &input));
    try std.testing.expect(diagnostics.path.len != 0);
    for (diagnostics.path.frames()) |step| for (step.name.view()) |byte| try std.testing.expect(byte >= 0x20 and byte != 0x7f);
    try std.testing.expectEqualStrings("a\\x0a\\x1b[2J", diagnostics.path.frames()[0].name.view());
}
test "S1 a refused or failed request is not charged and the totals report what was" {
    var c: core.Context = .init(std.testing.failing_allocator, .{ .allocation_bytes = .fromRaw(64) }, .borrowed);
    try std.testing.expectError(error.OutOfMemory, c.alloc(u8, 16));
    try std.testing.expectEqual(@as(usize, 0), c.allocationRequested());
    try std.testing.expectError(error.AllocationLimit, c.alloc(u8, 65));
    try std.testing.expectError(error.AllocationLimit, c.alloc(u64, std.math.maxInt(usize)));
    try std.testing.expectEqual(@as(usize, 0), c.allocationRequested());
    var ok: core.Context = .init(std.testing.allocator, .{ .allocation_bytes = .fromRaw(64), .work = 10 }, .borrowed);
    const memory = try ok.alloc(u8, 40);
    defer std.testing.allocator.free(memory);
    try std.testing.expectEqual(@as(usize, 40), ok.allocationRequested());
    try std.testing.expectError(error.AllocationLimit, ok.alloc(u8, 25));
    try std.testing.expectEqual(@as(usize, 40), ok.allocationRequested());
    try ok.chargeWork(10);
    try std.testing.expectError(error.WorkLimit, ok.chargeWork(1));
    try std.testing.expectEqual(@as(usize, 10), ok.workUsed());
    var fresh: core.Context = .init(std.testing.allocator, .{ .allocation_bytes = .fromRaw(8), .work = 3 }, .borrowed);
    try fresh.adopt(3, 8);
    try std.testing.expectError(error.WorkLimit, fresh.adopt(1, 0));
    try std.testing.expectError(error.AllocationLimit, fresh.adopt(0, 1));
}

test "the path to a failure names every list and map it goes through" {
    const json = @import("json.zig");
    const Row = struct { id: u8 };
    const Listed = struct {
        values: []Row,
        pub fn strandDeserialize(access: anytype) @TypeOf(access.*).Error!@This() {
            return .{ .values = try access.sequence(Row) };
        }
    };
    const T = struct {
        before: []const Row = &.{},
        rows: []const Row = &.{},
        pair: struct { bool, Row } = .{ true, .{ .id = 0 } },
        named: core.Pairs([]const u8, []const Row) = .{ .items = &.{} },
        listed: ?Listed = null,
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{
        "{\"before\":[{\"id\":0}],\"rows\":[{\"id\":1},{\"id\":2},{\"id\":999}]}",
        "{\"pair\":[true,{\"id\":999}]}",
        "{\"named\":{\"x\":[{\"id\":1}],\"y\":[{\"id\":1},{\"id\":999}]}}",
        "{\"listed\":[{\"id\":1},{\"id\":999}]}",
    }, [_][]const []const u8{
        &.{ "rows", "2", "id" },
        &.{ "pair", "1", "id" },
        &.{ "named", "y", "1", "id" },
        &.{ "listed", "1", "id" },
    }) |document, path| {
        var diagnostics: core.Diagnostics = .{};
        try std.testing.expectError(error.NumberOutOfRange, json.parseLeaky(T, arena.allocator(), document, .{ .diagnostics = &diagnostics }));
        try std.testing.expectEqual(path.len, diagnostics.path.len);
        for (path, diagnostics.path.frames()) |expected, step| switch (step.kind) {
            .field => try std.testing.expectEqualStrings(expected, step.name.view()),
            .index => try std.testing.expectEqual(try std.fmt.parseInt(usize, expected, 10), step.index),
        };
    }
}

test "S1 diagnostics paths and names are bounded and say when they were cut" {
    var diagnostics: core.Diagnostics = .{};
    for (0..core.Diagnostics.path_steps + 3) |n| diagnostics.index(n);
    try std.testing.expectEqual(core.Diagnostics.path_steps, diagnostics.path.len);
    try std.testing.expect(diagnostics.path.truncated);
    diagnostics = .{};
    diagnostics.field("a_field_name_that_is_longer_than_the_step_can_hold");
    const step = diagnostics.path.frames()[0];
    try std.testing.expect(step.name.truncated);
    try std.testing.expectEqual(@as(usize, core.Step.name_bytes), step.name.view().len);
    const mark = diagnostics.checkpoint();
    diagnostics.field("inner");
    diagnostics.restore(mark);
    try std.testing.expectEqual(@as(usize, 1), diagnostics.path.len);
}

test "S1 internal tagging composes field codecs and typed tuples reject false arity hints" {
    const Wrapped = union(enum) {
        data: FieldRecord,
        pub const strand = .{ .tag = "t" };
    };
    var memory: [128]u8 = undefined;
    var out: Reference.Encoder = .{ .buffer = &memory };
    var c: core.Context = .init(std.testing.failing_allocator, .{}, .borrowed);
    try core.serialize(Wrapped{ .data = .{ .is_ready = 1, .item_count = 4 } }, &out, &c);
    c = .init(std.testing.failing_allocator, .{}, .borrowed);
    try std.testing.expectEqual(@as(u8, 1), (try decoded(Wrapped, &c, memory[0..out.used])).data.is_ready);
    c = .init(std.testing.failing_allocator, .{}, .borrowed);
    try std.testing.expectError(error.UnexpectedType, decoded(struct { u8, u8 }, &c, &.{ 5, 0, 2, 1, 2, 2, 0 }));
}

test "S1 backend receives destination width and exactness before consuming a scalar" {
    const WidthBackend = struct {
        used: bool = false,
        pub const capabilities: core.Capabilities = .{};
        pub const Error = core.DecodeError;
        const Self = @This();
        pub fn offset(_: *const Self) usize {
            return 0;
        }
        pub fn next(self: *Self, _: *core.Context, request: core.Request) Error!core.Event {
            if (self.used or request.integer_bits != 9 or request.expected != .integer) return error.CustomRejected;
            self.used = true;
            return .{ .integer = .{ .magnitude = &.{ 0, 1 } } };
        }
        pub fn endInput(self: *Self, _: *core.Context) Error!void {
            if (!self.used) return error.SyntaxError;
        }
    };
    var backend: WidthBackend = .{};
    var c: core.Context = .init(std.testing.failing_allocator, .{}, .borrowed);
    try std.testing.expectEqual(@as(u9, 256), try core.deserialize(u9, &backend, &c, .{}));
}

test "S1 a capable semantic backend preserves none and present none separately" {
    var memory: [128]u8 = undefined;
    const values = [_]??u8{ null, @as(?u8, null), @as(?u8, 7) };
    for (values, 0..) |value, index| {
        var out: Reference.Encoder = .{ .buffer = &memory };
        var c: core.Context = .init(std.testing.failing_allocator, .{}, .borrowed);
        try core.serialize(value, &out, &c);
        c = .init(std.testing.failing_allocator, .{}, .borrowed);
        const result = try decoded(??u8, &c, memory[0..out.used]);
        if (index == 0) try std.testing.expect(result == null) else {
            try std.testing.expect(result != null);
            try std.testing.expectEqual(value.?, result.?);
        }
    }
    try std.testing.expectEqual(core.Support.unsupported, core.describe(??u8, .{}).support);
}

const ListRecord = struct {
    items: std.ArrayList(u8),
    pub const strand = .{ .fields = .{ .items = .{ .codec = core.codecs.ArrayList(u8) } } };
};
fn listDecode(c: *core.Context, input: []const u8) core.DecodeError!ListRecord {
    return decoded(ListRecord, c, input);
}
fn listSweep(gpa: std.mem.Allocator) !void {
    var result = try core.acquire(ListRecord, .owned, gpa, &.{ 6, 1, 3, 5, 'i', 't', 'e', 'm', 's', 5, 2, 2, 0xff, 2, 0, 0, 0 }, .{}, listDecode);
    defer result.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 0xff, 0 }, result.value.items.items);
}
test "S1 maintained ArrayList codec uses public owned slice API and numeric u8 sequence" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, listSweep, .{});
    var list = std.ArrayList(u8).empty;
    defer list.deinit(std.testing.allocator);
    try list.appendSlice(std.testing.allocator, &.{ 0xff, 0 });
    var memory: [128]u8 = undefined;
    var out: Reference.Encoder = .{ .buffer = &memory };
    var c: core.Context = .init(std.testing.failing_allocator, .{}, .borrowed);
    try core.serialize(ListRecord{ .items = list }, &out, &c);
    var result = try core.acquire(ListRecord, .owned, std.testing.allocator, memory[0..out.used], .{}, listDecode);
    defer result.deinit();
    try std.testing.expectEqualSlices(u8, list.items, result.value.items.items);
}
test "S1 acquisition publishes bounded diagnostics and rejects allocated default validation" {
    const InvalidDefault = struct {
        payload: []const u8,
        pub const strand = .{ .fields = .{ .payload = .{ .default = FactoryRecord.makeDefault, .validate = reject } } };
        pub fn reject(_: []const u8) bool {
            return false;
        }
    };
    var diagnostics: core.Diagnostics = .{};
    try std.testing.expectError(error.CustomRejected, core.acquire(InvalidDefault, .owned, std.testing.allocator, &.{ 6, 0, 0 }, .{ .diagnostics = &diagnostics }, struct {
        fn decode(c: *core.Context, input: []const u8) core.DecodeError!InvalidDefault {
            return decoded(InvalidDefault, c, input);
        }
    }.decode));
    try std.testing.expectEqual(@as(usize, 3), diagnostics.offset);
}

test "S1 zero container limit rejects indefinite visitors before indexed storage" {
    var c: core.Context = .init(std.testing.allocator, .{ .container_items = 0 }, .owned);
    try std.testing.expectError(error.ItemLimit, decoded(ListRecord, &c, &.{ 6, 1, 3, 5, 'i', 't', 'e', 'm', 's', 10, 2, 1, 0, 0 }));
    c = .init(std.testing.allocator, .{ .container_items = 0 }, .owned);
    try std.testing.expectError(error.ItemLimit, decoded(core.Pairs(u8, u8), &c, &.{ 11, 2, 1, 2, 2, 0 }));
}

test "S1 reference numeric semantics preserve wide signed minima floats and sentinels" {
    var memory: [256]u8 = undefined;
    inline for (.{ @as(i257, std.math.minInt(i257)), @as(u257, std.math.maxInt(u257)), @as(f128, 1.25), @as(f128, -0.0) }) |value| {
        var out: Reference.Encoder = .{ .buffer = &memory };
        var c: core.Context = .init(std.testing.failing_allocator, .{}, .borrowed);
        try core.serialize(value, &out, &c);
        c = .init(std.testing.failing_allocator, .{}, .borrowed);
        const result = try decoded(@TypeOf(value), &c, memory[0..out.used]);
        try std.testing.expectEqual(value, result);
        if (@typeInfo(@TypeOf(value)) == .float and value == 0) try std.testing.expect(std.math.signbit(result));
        c = .init(std.testing.failing_allocator, .{ .numeric_bytes = .fromRaw(0) }, .borrowed);
        try std.testing.expectError(error.LengthLimit, decoded(@TypeOf(value), &c, memory[0..out.used]));
    }
    const Shape = core.NamedTuple([2:9]u8, "pair");
    var out: Reference.Encoder = .{ .buffer = &memory };
    var c: core.Context = .init(std.testing.failing_allocator, .{}, .borrowed);
    try core.serialize(Shape{ .value = .{ 1, 2 } }, &out, &c);
    c = .init(std.testing.failing_allocator, .{}, .borrowed);
    const result = try decoded(Shape, &c, memory[0..out.used]);
    try std.testing.expectEqual(@as(u8, 9), result.value[2]);
}
test "S1 float narrowing rejects overflow and exact fields reject rounding" {
    const FloatRecord = struct {
        f: f32,
        pub const strand = .{ .fields = .{ .f = .{ .exact = true } } };
    };
    var memory: [128]u8 = undefined;
    var out: Reference.Encoder = .{ .buffer = &memory };
    var c: core.Context = .init(std.testing.failing_allocator, .{}, .borrowed);
    try core.serialize(struct { f: f128 }{ .f = 1.0000000000000001 }, &out, &c);
    c = .init(std.testing.failing_allocator, .{}, .borrowed);
    try std.testing.expectError(error.InexactNumber, decoded(FloatRecord, &c, memory[0..out.used]));
    out.used = 0;
    c = .init(std.testing.failing_allocator, .{}, .borrowed);
    try core.serialize(@as(f128, 1e100), &out, &c);
    c = .init(std.testing.failing_allocator, .{}, .borrowed);
    try std.testing.expectError(error.NumberOutOfRange, decoded(f32, &c, memory[0..out.used]));
    c = .init(std.testing.failing_allocator, .{}, .borrowed);
    try std.testing.expectError(error.NumberOutOfRange, decoded(u8, &c, &.{ 15, 2, 0, 1 }));
    c = .init(std.testing.failing_allocator, .{}, .borrowed);
    try std.testing.expectError(error.NumberOutOfRange, decoded(u8, &c, &.{ 9, 1 }));
}

test "S1 malformed policy inspection reports exclusions without instantiating operations" {
    const BadPolicy = struct {
        pub const strand = true;
    };
    const BadCodec = struct {
        x: u8,
        pub const strand = .{ .fields = .{ .x = .{ .codec = 1 } } };
    };
    const BadRange = struct {
        x: bool,
        pub const strand = .{ .fields = .{ .x = .{ .range = .{ .min = 0, .max = 1 } } } };
    };
    const BadPredicate = struct {
        x: u8,
        pub const strand = .{ .fields = .{ .x = .{ .validate = invalid } } };
        fn invalid(_: u8) u8 {
            return 0;
        }
    };
    inline for (.{ BadPolicy, BadCodec, BadRange, BadPredicate }) |T| try std.testing.expectEqual(core.Support.unsupported, core.describe(T, .{}).support);
    try std.testing.expectEqualStrings(".x", core.describe(BadPredicate, .{}).path);
}

test "an option there is none of is named, with those there are" {
    const Type = struct {
        x: u8,
        pub const strand = .{ .rename = .camel_case };
    };
    const Member = struct {
        x: u8,
        pub const strand = .{ .fields = .{ .x = .{ .alias = "y" } } };
    };
    const of_type = comptime core.describe(Type, .{});
    try std.testing.expectEqual(core.Support.unsupported, of_type.support);
    try std.testing.expectEqualStrings("`rename` is no option of a type: the options are fields, unknown_fields, duplicates, rename_all, variants, tag, content, other, untagged and description", of_type.reason);
    const of_field = comptime core.describe(Member, .{});
    try std.testing.expectEqual(core.Support.unsupported, of_field.support);
    try std.testing.expectEqualStrings(".x", of_field.path);
    try std.testing.expect(std.mem.startsWith(u8, of_field.reason, "`alias` is no option of a field: the options are name, aliases, "));
}
test "S1 format exclusions also apply to skipped nonfinite and indefinite wire values" {
    const Restricted = struct {
        source: Reference,
        pub const capabilities: core.Capabilities = .{ .scalar_roots = false, .nonfinite_floats = false, .indefinite_containers = false };
        pub const Error = Reference.Error;
        const Self = @This();
        pub fn next(self: *Self, c: *core.Context, request: core.Request) core.DecodeError!core.Event {
            return self.source.next(c, request);
        }
        pub fn offset(self: *const Self) usize {
            return self.source.offset();
        }
        pub fn endInput(self: *Self, c: *core.Context) Error!void {
            return self.source.endInput(c);
        }
    };
    var backend: Restricted = .{ .source = .{ .input = &.{ 2, 1 } } };
    var c: core.Context = .init(std.testing.failing_allocator, .{}, .borrowed);
    try std.testing.expectError(error.UnsupportedValue, core.deserialize(u8, &backend, &c, .{}));
    backend = .{ .source = .{ .input = &.{ 6, 1, 3, 1, 'x', 10, 0, 0 } } };
    c = .init(std.testing.failing_allocator, .{}, .borrowed);
    try std.testing.expectError(error.UnsupportedValue, core.deserialize(struct {}, &backend, &c, .{}));
    var memory: [64]u8 = undefined;
    var out: Reference.Encoder = .{ .buffer = &memory };
    c = .init(std.testing.failing_allocator, .{}, .borrowed);
    try core.serialize(struct { x: f128 }{ .x = std.math.inf(f128) }, &out, &c);
    backend = .{ .source = .{ .input = memory[0..out.used] } };
    c = .init(std.testing.failing_allocator, .{}, .borrowed);
    try std.testing.expectError(error.UnsupportedValue, core.deserialize(struct {}, &backend, &c, .{}));
}

test "S1 Raw validation refuses impossible nominal compound arity" {
    var memory: [64]u8 = undefined;
    var out: Reference.Encoder = .{ .buffer = &memory };
    var c: core.Context = .init(std.testing.failing_allocator, .{}, .borrowed);
    const raw: core.Raw(Reference.Format) = .{ .bytes = &.{ 16, @backingInt(core.Kind.some), 0, 0, 0 } };
    try std.testing.expectError(error.InvalidRaw, core.serialize(raw, &out, &c));
    c = .init(std.testing.failing_allocator, .{}, .borrowed);
    try std.testing.expectError(error.SyntaxError, decoded(core.Raw(Reference.Format), &c, raw.bytes));
}

test "S1 unfinished visitor refuses publication and float ranges exclude NaN" {
    const Unfinished = struct {
        pub const Self = @This();
        pub fn strandDeserialize(access: anytype) core.DecodeError!Self {
            var seq = try access.begin(.sequence);
            defer seq.abort();
            _ = try seq.element(u8);
            return .{};
        }
    };
    var c: core.Context = .init(std.testing.failing_allocator, .{}, .borrowed);
    try std.testing.expectError(error.CustomRejected, decoded(Unfinished, &c, &.{ 5, 1, 2, 1, 0 }));
    const RangeRecord = struct {
        n: f32,
        pub const strand = .{ .fields = .{ .n = .{ .range = .{ .min = 0, .max = 1 } } } };
    };
    var memory: [64]u8 = undefined;
    var out: Reference.Encoder = .{ .buffer = &memory };
    c = .init(std.testing.failing_allocator, .{}, .borrowed);
    try std.testing.expectError(error.NumberOutOfRange, core.serialize(RangeRecord{ .n = std.math.nan(f32) }, &out, &c));
}
pub const NumericSequence = struct {
    items: []u8,
    pub fn strandDeserialize(access: anytype) core.DecodeError!NumericSequence {
        return .{ .items = try access.sequence(u8) };
    }
};
fn decodeSequence(c: *core.Context, bytes: []const u8) core.DecodeError!NumericSequence {
    return decoded(NumericSequence, c, bytes);
}
const indefinite_sequence = [_]u8{ 10, 2, 1, 2, 2, 2, 3, 2, 4, 2, 5, 0 };
fn indefiniteSweep(gpa: std.mem.Allocator) !void {
    var no_resize: shakedown.alloc.NoResize = .init(gpa);
    var parsed = try core.acquire(NumericSequence, .owned, no_resize.allocator(), &indefinite_sequence, .{}, decodeSequence);
    defer parsed.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5 }, parsed.value.items);
}
test "S1 indefinite numeric sequence grows without resize and rolls back on limits" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, indefiniteSweep, .{});
    inline for (.{ @as(usize, 0), @as(usize, 1), @as(usize, 4) }) |limit| try std.testing.expectError(error.ItemLimit, core.acquire(NumericSequence, .owned, std.testing.allocator, &indefinite_sequence, .{ .limits = .{ .container_items = limit } }, decodeSequence));
    try std.testing.expectError(error.AllocationLimit, core.acquire(NumericSequence, .owned, std.testing.allocator, &indefinite_sequence, .{ .limits = .{ .allocation_bytes = .fromRaw(4) } }, decodeSequence));
}

pub const DelegatingLoop = struct {
    pub fn strandSerialize(self: DelegatingLoop, access: anytype) core.EncodeError!void {
        try access.write(self);
    }
    pub fn strandDeserialize(access: anytype) core.DecodeError!DelegatingLoop {
        return access.read(DelegatingLoop);
    }
};
/// Forty records, each of which holds the next one twice: there are 2^40 ways
/// to the last.
fn Ladder(comptime rungs: usize, comptime Last: type) type {
    if (rungs == 0) return Last;
    const Next = Ladder(rungs - 1, Last);
    return struct {
        left: []const Next,
        right: []const Next,
        last: ?*const Next = null,
    };
}

test "a type that many others hold is gone over once, whatever is asked of it" {
    const json = @import("json.zig");
    const Word = struct {
        text: []const u8,
        pub fn strandDeserialize(access: anytype) (@TypeOf(access.*).Error || error{NoWord})!@This() {
            const text = try access.read([]const u8);
            return if (text.len == 0) error.NoWord else .{ .text = text };
        }
        pub fn strandSerialize(value: @This(), access: anytype) @TypeOf(access.*).Error!void {
            try access.write(value.text);
        }
    };
    const T = Ladder(40, Word);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "{\"left\":[{\"left\":[],\"right\":[]}],\"right\":[]}";
    const value = try core.cloneLeaky(a, try json.parseLeaky(T, a, text, .{}), .{});
    var out: std.Io.Writer.Allocating = .init(a);
    try json.write(&out.writer, value, .{ .nulls = .omit });
    try std.testing.expectEqualStrings(text, out.written());
    // What the last of them refuses is found, and what it fails with is named.
    try std.testing.expectError(error.NoWord, json.parseLeaky(Ladder(1, Word), a, "{\"left\":[],\"right\":[\"\"]}", .{}));
    try std.testing.expect(core.describe(Ladder(40, struct { io: std.Io }), .{}).support == .unsupported);
}

/// The same of untagged unions, each read where the one that holds it is.
fn Choice(comptime rungs: usize, comptime Last: type) type {
    if (rungs == 0) return Last;
    const Next = Choice(rungs - 1, Last);
    return union(enum) {
        left: *const Next,
        right: *const Next,
        pub const strand = .{ .untagged = true };
    };
}

test "an untagged union is looked for in the ones it holds once, and found however far" {
    const Loop = union(enum) {
        const Self = @This();
        number: u8,
        again: *const union(enum) {
            text: []const u8,
            back: *const Self,
            pub const strand = .{ .untagged = true };
        },
        pub const strand = .{ .untagged = true };
    };
    try std.testing.expect(core.describe(Choice(40, u8), .{}).support != .unsupported);
    const found = comptime core.describe(Loop, .{});
    try std.testing.expectEqual(core.Support.unsupported, found.support);
    try std.testing.expectEqualStrings(".again", found.path);
}

test "a type is held to how each place spells it, though it was met before" {
    const Plain = struct { n: u8 };
    const Spelled = struct {
        first: []const Plain,
        second: []const Plain,
        pub const strand = .{ .fields = .{ .second = .{ .as = .hex } } };
    };
    try std.testing.expectEqualStrings(".second", comptime core.describe(Spelled, .{}).path);
}

test "S1 recursive hook delegation reaches depth limit before work exhaustion" {
    var memory: [64]u8 = undefined;
    var out: Reference.Encoder = .{ .buffer = &memory };
    var c: core.Context = .init(std.testing.failing_allocator, .{ .depth = 2, .work = 10 }, .borrowed);
    try std.testing.expectError(error.DepthLimit, core.serialize(DelegatingLoop{}, &out, &c));
    c = .init(std.testing.failing_allocator, .{ .depth = 2, .work = 10 }, .borrowed);
    try std.testing.expectError(error.DepthLimit, decoded(DelegatingLoop, &c, ""));
    try std.testing.expectEqual(@as(usize, 0), c.depth);
    try std.testing.expectEqual(@as(usize, 0), c.hook_depth);
    try std.testing.expectEqual(@as(usize, 0), out.used);
}

test "S1 checked clone preserves binary Raw instead of treating it as text" {
    var wire = [_]u8{ 4, 1, 0xff };
    var cloned = try core.clone(std.testing.allocator, core.Raw(Reference.Format){ .bytes = &wire }, .{});
    defer cloned.deinit();
    wire[2] = 0;
    try std.testing.expectEqualSlices(u8, &.{ 4, 1, 0xff }, cloned.value.bytes);
}

fn decodeBytes(c: *core.Context, bytes: []const u8) core.DecodeError!core.Bytes {
    return decoded(core.Bytes, c, bytes);
}
fn bytesSweep(gpa: std.mem.Allocator) !void {
    var no_resize: shakedown.alloc.NoResize = .init(gpa);
    var parsed = try core.acquire(core.Bytes, .owned, no_resize.allocator(), &.{ 4, 2, 0xff, 0 }, .{}, decodeBytes);
    defer parsed.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 0xff, 0 }, parsed.value.value);
}
test "S1 explicit byte visits compose with codecs ownership and scalar key limits" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, bytesSweep, .{});
    try std.testing.expectEqual(core.Support.unsupported, core.describe(core.Bytes, .{ .bytes = false }).support);
    try std.testing.expectEqual(core.Support.unsupported, core.describe(core.Pairs([]const u16, u8), .{ .map_keys = .scalar }).support);
    try std.testing.expect(core.describe(core.Pairs(core.Bytes, u8), .{ .map_keys = .scalar }).support != .unsupported);
    var input = [_]u8{ 4, 2, 0xff, 0 };
    var borrowed = try core.acquire(core.Bytes, .borrowed, std.testing.allocator, &input, .{}, decodeBytes);
    defer borrowed.deinit();
    try std.testing.expectEqual(@intFromPtr(&input[2]), @intFromPtr(borrowed.value.value.ptr));
    var memory: [64]u8 = undefined;
    var out: Reference.Encoder = .{ .buffer = &memory };
    var c: core.Context = .init(std.testing.failing_allocator, .{}, .borrowed);
    try core.serialize(borrowed.value, &out, &c);
    try std.testing.expectEqualSlices(u8, &input, memory[0..out.used]);
    c = .init(std.testing.failing_allocator, .{ .key_bytes = .fromRaw(1) }, .borrowed);
    const values = [_]core.Pair(core.Bytes, u8){.{ .key = .{ .value = &.{ 0xff, 0 } }, .value = 1 }};
    out.used = 0;
    try std.testing.expectError(error.LengthLimit, core.serialize(core.Pairs(core.Bytes, u8){ .items = &values }, &out, &c));
    c = .init(std.testing.failing_allocator, .{ .key_bytes = .fromRaw(1) }, .borrowed);
    try std.testing.expectError(error.LengthLimit, core.acquire(core.Pairs(core.Bytes, u8), .owned, std.testing.allocator, &.{ 13, 1, 4, 2, 0xff, 0, 2, 1, 0 }, .{ .limits = .{ .key_bytes = .fromRaw(1) } }, struct {
        fn decode(context: *core.Context, bytes: []const u8) core.DecodeError!core.Pairs(core.Bytes, u8) {
            return decoded(core.Pairs(core.Bytes, u8), context, bytes);
        }
    }.decode));
}

const LimitedListRecord = struct {
    items: std.ArrayList(u8),
    pub const strand = .{ .fields = .{ .items = .{ .codec = core.codecs.ArrayList(u8), .max_len = 1, .default = makeDefault } } };
    pub fn makeDefault(c: *core.Context) core.DecodeError!std.ArrayList(u8) {
        const values = try c.alloc(u8, 2);
        @memcpy(values, &[_]u8{ 1, 2 });
        return .fromOwnedSlice(values);
    }
};
fn expectOwnedError(comptime T: type, expected: core.DecodeError, input: []const u8) !void {
    const result = core.acquire(T, .owned, std.testing.allocator, input, .{}, struct {
        fn decode(c: *core.Context, wire: []const u8) core.DecodeError!T {
            return decoded(T, c, wire);
        }
    }.decode);
    if (result) |value| {
        var owner = value;
        defer owner.deinit();
        return error.TestUnexpectedResult;
    } else |actual| try std.testing.expectEqual(expected, actual);
}
test "S1 field codecs preserve length limits for definite indefinite and default sequences" {
    try expectOwnedError(LimitedListRecord, error.LengthLimit, &.{ 6, 1, 3, 5, 'i', 't', 'e', 'm', 's', 5, 2, 2, 1, 2, 2, 0, 0 });
    try expectOwnedError(LimitedListRecord, error.LengthLimit, &.{ 6, 1, 3, 5, 'i', 't', 'e', 'm', 's', 10, 2, 1, 2, 2, 0, 0 });
    try expectOwnedError(LimitedListRecord, error.LengthLimit, &.{ 6, 0, 0 });
    var values = [_]u8{ 1, 2 };
    var memory: [64]u8 = undefined;
    var out: Reference.Encoder = .{ .buffer = &memory };
    var c: core.Context = .init(std.testing.failing_allocator, .{}, .borrowed);
    try std.testing.expectError(error.LengthLimit, core.serialize(LimitedListRecord{ .items = .fromOwnedSlice(&values) }, &out, &c));
}
const CopiedBytesRecord = struct {
    blob: core.Bytes,
    pub const strand = .{ .fields = .{ .blob = .{ .borrow = .copy, .max_len = 1 } } };
};
fn copiedBytesDecode(c: *core.Context, wire: []const u8) core.DecodeError!CopiedBytesRecord {
    return decoded(CopiedBytesRecord, c, wire);
}
test "S1 type hooks preserve enclosing field byte ownership and length policy" {
    var wire = [_]u8{ 6, 1, 3, 4, 'b', 'l', 'o', 'b', 4, 1, 0xff, 0 };
    var value = try core.acquire(CopiedBytesRecord, .borrowed, std.testing.allocator, &wire, .{}, copiedBytesDecode);
    defer value.deinit();
    try std.testing.expect(value.value.blob.value.ptr != wire[10..].ptr);
    wire[10] = 0;
    try std.testing.expectEqual(@as(u8, 0xff), value.value.blob.value[0]);
    try expectOwnedError(CopiedBytesRecord, error.LengthLimit, &.{ 6, 1, 3, 4, 'b', 'l', 'o', 'b', 4, 2, 0xff, 0, 0 });
    var memory: [64]u8 = undefined;
    var out: Reference.Encoder = .{ .buffer = &memory };
    var c: core.Context = .init(std.testing.failing_allocator, .{}, .borrowed);
    try std.testing.expectError(error.LengthLimit, core.serialize(CopiedBytesRecord{ .blob = .{ .value = &.{ 0xff, 0 } } }, &out, &c));
}
const ExactCodecRecord = struct {
    number: f32,
    pub const strand = .{ .fields = .{ .number = .{ .exact = true, .codec = FloatCodec } } };
    pub const FloatCodec = struct {
        pub fn decode(access: anytype) core.DecodeError!f32 {
            return access.read(f32);
        }
        pub fn encode(value: f32, access: anytype) core.EncodeError!void {
            try access.write(value);
        }
    };
};
test "S1 field codec reads preserve exact numeric requests" {
    var memory: [128]u8 = undefined;
    var out: Reference.Encoder = .{ .buffer = &memory };
    var c: core.Context = .init(std.testing.failing_allocator, .{}, .borrowed);
    try core.serialize(struct { number: f128 }{ .number = 1.0000000000000001 }, &out, &c);
    try expectOwnedError(ExactCodecRecord, error.InexactNumber, memory[0..out.used]);
}

test "S1 raw named and map visits preserve enclosing codec policy" {
    const RawRecord = struct {
        raw: ReferenceRaw,
        pub const strand = .{ .fields = .{ .raw = .{ .borrow = .copy, .max_len = 2 } } };
    };
    var wire = [_]u8{ 6, 1, 3, 3, 'r', 'a', 'w', 2, 9, 0 };
    var parsed = try core.acquire(RawRecord, .borrowed, std.testing.allocator, &wire, .{}, struct {
        fn decode(c: *core.Context, input: []const u8) core.DecodeError!RawRecord {
            return decoded(RawRecord, c, input);
        }
    }.decode);
    defer parsed.deinit();
    try std.testing.expect(parsed.value.raw.bytes.ptr != wire[7..].ptr);
    wire[8] = 0;
    try std.testing.expectEqualSlices(u8, &.{ 2, 9 }, parsed.value.raw.bytes);
    try expectOwnedError(RawRecord, error.LengthLimit, &.{ 6, 1, 3, 3, 'r', 'a', 'w', 3, 2, 'o', 'k', 0 });
    const MapRecord = struct {
        map: core.Pairs(u8, u8),
        pub const strand = .{ .fields = .{ .map = .{ .max_len = 0 } } };
    };
    try expectOwnedError(MapRecord, error.LengthLimit, &.{ 6, 1, 3, 3, 'm', 'a', 'p', 11, 2, 1, 2, 2, 0, 0 });
    const ExactNamed = struct {
        n: core.Newtype(f32, "n"),
        pub const strand = .{ .fields = .{ .n = .{ .exact = true } } };
    };
    var memory: [128]u8 = undefined;
    var out: Reference.Encoder = .{ .buffer = &memory };
    var c: core.Context = .init(std.testing.failing_allocator, .{}, .borrowed);
    try core.serialize(struct { n: core.Newtype(f128, "n") }{ .n = .{ .value = 1.0000000000000001 } }, &out, &c);
    try expectOwnedError(ExactNamed, error.InexactNumber, memory[0..out.used]);
}

const InvalidTextFactory = struct {
    payload: []const u8,
    pub const strand = .{ .fields = .{ .payload = .{ .default = makeDefault } } };
    pub fn makeDefault(c: *core.Context) core.DecodeError![]const u8 {
        const bytes = try c.alloc(u8, 1);
        bytes[0] = 0xff;
        return bytes;
    }
};
fn invalidTextFactorySweep(gpa: std.mem.Allocator) !void {
    var no_resize: shakedown.alloc.NoResize = .init(gpa);
    var result = core.acquire(InvalidTextFactory, .owned, no_resize.allocator(), &.{ 6, 0, 0 }, .{}, struct {
        fn decode(c: *core.Context, wire: []const u8) core.DecodeError!InvalidTextFactory {
            return decoded(InvalidTextFactory, c, wire);
        }
    }.decode) catch |err| {
        if (err == error.InvalidUtf8) return;
        return err;
    };
    defer result.deinit();
    return error.TestUnexpectedResult;
}
test "S1 factory text validates before publication and rolls back every allocation" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, invalidTextFactorySweep, .{});
    try std.testing.expectError(error.LengthLimit, core.acquire(FactoryRecord, .owned, std.testing.allocator, &.{ 6, 0, 0 }, .{ .limits = .{ .string_bytes = .fromRaw(1) } }, factoryDecode));
}

test "a NaN's sign and payload survive an event, signalling ones included" {
    const signalling: f64 = @bitCast(@as(u64, 0xfff1_cb00_0000_0001));
    try std.testing.expectEqual(@as(u64, 0xfff1_cb00_0000_0001), @as(u64, @bitCast(core.narrowFloat(f64, core.widenFloat(signalling)))));
    const single: f32 = @bitCast(@as(u32, 0x7f80_0001));
    try std.testing.expectEqual(@as(u32, 0x7f80_0001), @as(u32, @bitCast(core.narrowFloat(f32, core.widenFloat(single)))));
    // A single's payload as a double's high bits, as a widening by bits gives it.
    try std.testing.expectEqual(@as(u64, 0x7ff0_0000_2000_0000), @as(u64, @bitCast(core.narrowFloat(f64, core.widenFloat(single)))));
    // The payload's high bits in a half; one only below its precision is the quiet NaN there.
    try std.testing.expectEqual(@as(u16, 0xfc72), @as(u16, @bitCast(core.narrowFloat(f16, core.widenFloat(signalling)))));
    const low: f64 = @bitCast(@as(u64, 0x7ff0_0000_0000_0001));
    try std.testing.expectEqual(@as(u16, 0x7e00), @as(u16, @bitCast(core.narrowFloat(f16, core.widenFloat(low)))));
    try std.testing.expectEqual(@as(f64, 1.5), core.narrowFloat(f64, core.widenFloat(@as(f32, 1.5))));
}

test "limits sized for a document raise the defaults to its size and keep them above it" {
    const small: core.Limits = .sized(10);
    try std.testing.expectEqual(core.Limits{}, small);
    const big: core.Limits = .sized(100 << 20);
    try std.testing.expectEqual(@as(usize, 100 << 20), big.input_bytes.raw());
    try std.testing.expectEqual(@as(usize, 100 << 20), big.key_bytes.raw());
    try std.testing.expectEqual(@as(usize, 200 << 20), big.allocation_bytes.raw());
    try std.testing.expectEqual(@as(usize, 800 << 20), big.work);
    try std.testing.expectEqual(@as(usize, 1024), big.numeric_bytes.raw());
    try std.testing.expectEqual(@as(usize, 128), big.depth);
}

test "names of one hash are compared, and each comparison is charged" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const texts = try fixtures.collidingTexts(arena.allocator(), "", 200);
    for (texts) |text| try std.testing.expectEqual(std.hash.Wyhash.hash(0, texts[0]), std.hash.Wyhash.hash(0, text));
    // Each of 200 names is compared with all before it.
    const compared = 200 * 199 / 2 * (texts[0].len + 1);
    var c: core.Context = .init(gpa, .{ .work = compared }, .borrowed);
    var names: key_index.Names(void) = .{};
    defer names.deinit(gpa);
    for (texts) |text| try std.testing.expectEqual(null, try names.add(gpa, &c, text, {}));
    try std.testing.expectEqual(compared, c.workUsed());
    try std.testing.expectError(error.WorkLimit, names.get(&c, texts[199]));
}
