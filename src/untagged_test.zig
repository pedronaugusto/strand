//! Unions written as what their arm holds alone, in every format that can read
//! a value again.
const std = @import("std");
const shakedown = @import("shakedown");
const strand = @import("strand.zig");
const formats = @import("testing/formats.zig");

const core = strand.core;
const json = strand.json;
const testing = std.testing;
const gpa = testing.allocator;

/// A build step, as such files write one: a count, a name, or a record.
const Step = union(enum) {
    times: i64,
    enabled: bool,
    timed: struct { name: []const u8, seconds: u32 },
    named: struct { name: []const u8 },
    name: []const u8,
    pub const strand = .{ .untagged = true };
};
const Plan = struct { first: Step, steps: []const Step };

test "an untagged union is written as its arm and read as the first arm that fits" {
    const plan: Plan = .{ .first = .{ .name = "clean" }, .steps = &.{ .{ .times = -3 }, .{ .enabled = true }, .{ .named = .{ .name = "a" } }, .{ .timed = .{ .name = "b", .seconds = 9 } }, .{ .name = "test" } } };
    inline for (formats.of_trees) |format| {
        try formats.expectRoundTrip(format, plan);
        for (plan.steps[2..4]) |step| try formats.expectRoundTrip(format, step);
    }
    const text = try formats.written(json, gpa, plan);
    defer gpa.free(text);
    try testing.expectEqualStrings("{\"first\":\"clean\",\"steps\":[-3,true,{\"name\":\"a\"},{\"name\":\"b\",\"seconds\":9},\"test\"]}", text);
}

test "the order of the arms decides between two that fit" {
    const Wide = union(enum) {
        any: json.Value,
        number: u8,
        pub const strand = .{ .untagged = true };
    };
    const Narrow = union(enum) {
        small: u8,
        whole: i64,
        real: f64,
        none,
        pub const strand = .{ .untagged = true };
    };
    var wide = try json.parse(Wide, gpa, "5", .{});
    defer wide.deinit();
    try testing.expect(wide.value == .any);
    var narrow = try json.parse([]const Narrow, gpa, "[255,256,0.5]", .{});
    defer narrow.deinit();
    try testing.expectEqual(255, narrow.value[0].small);
    try testing.expectEqual(256, narrow.value[1].whole);
    try testing.expectEqual(0.5, narrow.value[2].real);
}

test "a value no arm fits is refused where it is, and what follows a tried arm is read as ever" {
    var diagnostics: core.Diagnostics = .{};
    try testing.expectError(error.UnknownVariant, json.parse(Plan, gpa, "{\"first\":\"x\",\"steps\":[1,{\"name\":2}]}", .{ .diagnostics = &diagnostics }));
    // The second step's own place, not that of what an arm stopped at in it.
    try testing.expectEqual(24, diagnostics.offset);
    try testing.expectEqual(2, diagnostics.path.len);
    // Text that is no document is that, whatever the arms are.
    try testing.expectError(error.SyntaxError, json.parse(Plan, gpa, "{\"first\":{\"name\":\"x\",},\"steps\":[]}", .{}));
    try testing.expectError(error.MissingField, json.parse(Plan, gpa, "{\"first\":{\"name\":\"x\"}}", .{}));
}

test "untagged inside tagged, optional and inside itself" {
    const Message = union(enum) {
        run: struct { step: ?Step = null, last: bool },
        pub const strand = .{ .tag = "type" };
    };
    // The tag last, so that the arm is read again and the step again in it.
    var parsed = try json.parse([]const Message, gpa, "[{\"step\":{\"name\":\"a\"},\"last\":true,\"type\":\"run\"},{\"step\":null,\"last\":false,\"type\":\"run\"}]", .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("a", parsed.value[0].run.step.?.named.name);
    try testing.expectEqual(null, parsed.value[1].run.step);
    inline for (.{ json, strand.zon, strand.cbor, strand.msgpack, strand.yaml }) |format| {
        try formats.expectRoundTrip(format, Tree{ .many = &.{ .{ .leaf = 1 }, .{ .many = &.{ .{ .leaf = 2 }, .{ .many = &.{} } } } } });
    }
}
const Tree = union(enum) {
    leaf: u32,
    many: []const Tree,
    pub const strand = .{ .untagged = true };
};

/// Read twice at each level, as the first arm is known not to fit at its end.
const Nest = union(enum) {
    both: struct { v: *const Nest, x: u8 },
    one: struct { v: *const Nest },
    leaf: u8,
    pub const strand = .{ .untagged = true };
};

/// A `Nest` of `depth` records around a number.
fn nested(comptime depth: usize) []const u8 {
    var text: []const u8 = "1";
    for (0..depth) |_| text = "{\"v\":" ++ text ++ "}";
    return text;
}

test "arms tried inside arms end at the work limit, items are counted once, and spent limits are errors" {
    try testing.expectError(error.WorkLimit, json.parse(Nest, gpa, comptime nested(40), .{ .limits = .{ .work = 1_000_000 } }));
    var shallow = try json.parse(Nest, gpa, comptime nested(4), .{});
    defer shallow.deinit();
    try testing.expectEqual(1, shallow.value.one.v.one.v.one.v.one.v.leaf);

    // A list of four and its items: five, however many arms were tried.
    var five = try json.parse([]const Step, gpa, "[\"a\",\"b\",\"c\",\"d\"]", .{ .limits = .{ .items = 5 } });
    defer five.deinit();
    try testing.expectError(error.ItemLimit, json.parse([]const Step, gpa, "[\"a\",\"b\",\"c\",\"d\"]", .{ .limits = .{ .items = 4 } }));
    try testing.expectError(error.AllocationLimit, json.parse(Tree, gpa, "[1,2,3,4,5,6,7,8]", .{ .limits = .{ .allocation_bytes = .fromRaw(16) } }));
}

test "an arm tried when memory runs out is no arm that does not fit" {
    const Sweep = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var parsed = try json.parseOwned(Plan, allocator, "{\"first\":\"\\u0061\",\"steps\":[1,{\"name\":\"\\u0062\"},{\"seconds\":1,\"name\":\"\\u0063\"}]}", .{});
            defer parsed.deinit();
            try testing.expectEqualStrings("a", parsed.value.first.name);
            try testing.expectEqualStrings("c", parsed.value.steps[2].timed.name);
        }
    };
    var no_resize: shakedown.alloc.NoResize = .init(gpa);
    try testing.checkAllAllocationFailures(no_resize.allocator(), Sweep.run, .{});
}

test "what names an arm is refused beside untagged, and untagged is a union's" {
    const Both = union(enum) {
        a: u8,
        pub const strand = .{ .untagged = true, .tag = "type" };
    };
    const Cased = union(enum) {
        a: u8,
        pub const strand = .{ .untagged = true, .rename_all = .camel_case };
    };
    const Record = struct {
        a: u8,
        pub const strand = .{ .untagged = true };
    };
    const Bare = union {
        a: u8,
        pub const strand = .{ .untagged = true };
    };
    inline for (.{ Both, Cased, Record, Bare }) |T| try testing.expectEqual(core.Support.unsupported, comptime core.describe(T, .{}).support);
    try testing.expect(comptime core.describe(Step, .{}).support != .unsupported);
}

const Negated = union(enum) {
    leaf: i64,
    not: *const Negated,
    pub const strand = .{ .untagged = true };
};
const Here = union(enum) {
    n: u8,
    there: ?*const There,
    pub const strand = .{ .untagged = true };
};
const There = union(enum) {
    b: bool,
    here: *const Here,
    pub const strand = .{ .untagged = true };
};

test "an arm that is the union again is refused when it is compiled, and one that holds it is not" {
    inline for (.{ .{ Negated, ".not" }, .{ Here, ".there" } }) |case| {
        const found = comptime core.describe(case[0], .{});
        try testing.expectEqual(core.Support.unsupported, found.support);
        try testing.expectEqualStrings(case[1], found.path);
    }
    inline for (.{ Tree, Nest }) |T| try testing.expect(comptime core.describe(T, .{}).support != .unsupported);
}

test "the schema of an untagged union is any of its arms'" {
    const Either = union(enum) {
        on: bool,
        text: []const u8,
        pub const strand = .{ .untagged = true, .description = "A switch or its name" };
    };
    try testing.expectEqualStrings("{\"anyOf\":[{\"type\":\"boolean\"},{\"type\":\"string\"}],\"description\":\"A switch or its name\"}", comptime json.schema.of(Either, .{ .dialect = false }));
}
