//! One value of a JSON document, found by its JSON Pointer in the document's
//! bytes: read to its end and no further, with nothing allocated and nothing
//! made of what is passed over.

const std = @import("std");
const core = @import("../core.zig");
const edit = @import("../core/edit.zig");
const decoding = @import("Decoder.zig");
const members = @import("members.zig");
const strings = @import("text.zig");

const Wire = decoding.Dialect(.json);

/// What a lookup can fail with: the pointer is not one (`InvalidPointer`),
/// what is read is not JSON (`SyntaxError`), or a limit was reached.
pub const LookupError = error{InvalidPointer} || members.Refusal;

pub const LookupOptions = struct {
    /// The limits of every strand read. Nesting is held to
    /// `Members.max_depth` whatever `limits.depth` says.
    limits: core.Limits = .{},
};

/// The bytes of the value at `pointer` in the document `bytes`, or null where
/// it has none there: `json.lookup`, which says what is checked and what is not.
pub fn lookup(bytes: []const u8, pointer: []const u8, options: LookupOptions) LookupError!?[]const u8 {
    var path = edit.Pointer.parse(pointer) catch return error.InvalidPointer;
    var limits = options.limits;
    limits.depth = @min(limits.depth, members.Members.max_depth);
    // Nothing is allocated: what is read is checked where it lies, keys are
    // not remembered, and nesting stays in the decoder's frames.
    var c: core.Context = .init(.failing, limits, .borrowed);
    try c.input(bytes.len);
    var d: Wire = undefined;
    d.init(&c, bytes);
    d.checking = true;
    return walk(&d, &c, &path) catch |err| return members.refused(err);
}

/// The value `path` leads to from the one `d` is about to read.
fn walk(d: *Wire, c: *core.Context, path: *edit.Pointer) core.DecodeError!?[]const u8 {
    while (path.next()) |token| {
        const there = if (try d.open(c, .{ .expected = .record }) != null)
            try toMember(d, c, token)
        else if (try d.open(c, .{ .expected = .sequence }) != null)
            try toElement(d, c, token)
        else {
            // A scalar holds nothing, once it is known to be one.
            if (!try d.pass(c)) return error.SyntaxError;
            return null;
        };
        if (!there) return null;
    }
    const start = d.offset();
    if (!try d.pass(c)) return error.SyntaxError;
    // `pass` moved the cursor over one value from `start`, inside the input
    return d.input[start..d.last_end];
}

/// Moves to the value of the member `token` names in the object just opened,
/// or past the object where there is none.
fn toMember(d: *Wire, c: *core.Context, token: edit.Token) core.DecodeError!bool {
    try opened(c);
    var count: usize = 0;
    while (try d.memberKey(c)) |name| {
        try one(c, &count);
        try c.chargeWork(name.bytes.len);
        if (spells(name.bytes, token)) return true;
        if (!try d.pass(c)) return error.SyntaxError;
    }
    return false;
}

/// Moves to the element at `token`'s position in the array just opened, or
/// past the array where it has none. A token that is no position ends the
/// search where it is.
fn toElement(d: *Wire, c: *core.Context, token: edit.Token) core.DecodeError!bool {
    try opened(c);
    const index = token.index() orelse return false;
    var count: usize = 0;
    while (!try d.atEnd()) {
        if (count == index) {
            if (count >= c.limits.container_items) return error.ItemLimit;
            return true;
        }
        try one(c, &count);
        if (!try d.pass(c)) return error.SyntaxError;
    }
    return false;
}

/// Counts a container opened, which is never left: a lookup ends inside it.
fn opened(c: *core.Context) core.DecodeError!void {
    try c.node();
    try c.chargeWork(1);
    try c.enter();
}
/// Counts one more member or element of a container.
fn one(c: *core.Context, count: *usize) core.DecodeError!void {
    if (count.* >= c.limits.container_items) return error.ItemLimit;
    count.* += 1;
}

/// Whether a name, its escapes as written, is the one a token spells, its own
/// escapes as written too.
fn spells(name: []const u8, token: edit.Token) bool {
    if (std.mem.findScalar(u8, name, '\\') == null) return token.is(name);
    var text: strings.Unescaped = .{ .rest = name };
    var rest = token;
    while (text.next()) |byte| if (rest.byte() != byte) return false;
    return rest.byte() == null;
}

const testing = std.testing;

fn expectAt(document: []const u8, pointer: []const u8, want: ?[]const u8) !void {
    const found = try lookup(document, pointer, .{});
    if (want) |bytes| return testing.expectEqualStrings(bytes, found.?);
    try testing.expectEqual(@as(?[]const u8, null), found);
}

test lookup {
    const document = "{\"jobs\": [{\"id\": 7}, {\"id\": 8, \"tags\": [ \"a\", \"b\" ]}], \"at\" : null}";
    try expectAt(document, "/jobs/1/id", "8");
    try expectAt(document, "/jobs/1/tags", "[ \"a\", \"b\" ]");
    try expectAt(document, "/at", "null");
    try expectAt(document, "/jobs/2", null);
    try expectAt(document, "/jobs/-", null);
    try expectAt(document, "/jobs/01", null);
    try expectAt(document, "/jobs/id", null);
    try expectAt(document, "/at/x", null);
    try expectAt(document, "/none", null);
    try expectAt("{}", "/a", null);
    try expectAt("[]", "/0", null);
    try testing.expectError(error.InvalidPointer, lookup(document, "jobs", .{}));
    try testing.expectError(error.InvalidPointer, lookup(document, "/a~2", .{}));
}

test "a pointer finds what RFC 6901, section 5, says it does" {
    const document =
        \\{
        \\   "foo": ["bar", "baz"],
        \\   "": 0,
        \\   "a/b": 1,
        \\   "c%d": 2,
        \\   "e^f": 3,
        \\   "g|h": 4,
        \\   "i\\j": 5,
        \\   "k\"l": 6,
        \\   " ": 7,
        \\   "m~n": 8
        \\}
    ;
    try expectAt(document, "", document);
    try expectAt(document, "/foo", "[\"bar\", \"baz\"]");
    try expectAt(document, "/foo/0", "\"bar\"");
    try expectAt(document, "/", "0");
    try expectAt(document, "/a~1b", "1");
    try expectAt(document, "/c%d", "2");
    try expectAt(document, "/e^f", "3");
    try expectAt(document, "/g|h", "4");
    try expectAt(document, "/i\\j", "5");
    try expectAt(document, "/k\"l", "6");
    try expectAt(document, "/ ", "7");
    try expectAt(document, "/m~0n", "8");
}

test "names are compared once unescaped, on both sides" {
    try expectAt("{\"\\u0061\\/b\": 1}", "/a~1b", "1");
    try expectAt("{\"\\u007e\": 1}", "/~0", "1");
    try expectAt("{\"\\u0061\": 1, \"ab\": 2}", "/ab", "2");
    try expectAt("{\"\\u0061b\": 1}", "/a", null);
}

test "a lookup reads up to the value and checks what it reads" {
    // Nothing after the value is read, a second member of its name included.
    try expectAt("{\"a\": 1, nonsense", "/a", "1");
    try expectAt("{\"a\": 1, \"a\": 2}", "/a", "1");
    for ([_][2][]const u8{
        .{ "{\"a\": nonsense, \"b\": 1}", "/b" },
        .{ "{\"a\": nonsense}", "/a" },
        .{ "{\"a\": nonsense}", "/a/b" },
        .{ "{\"a\": 1", "/b" },
        .{ "{\"a\": 1,}", "/b" },
        .{ "[1 2]", "/1" },
        .{ "[1,]", "/1" },
        .{ "[", "/0" },
        .{ "{\"a\":", "/a" },
        .{ "", "" },
        .{ "", "/a" },
        .{ "{\"\xff\": 1}", "/a" },
    }) |case| try testing.expectError(error.SyntaxError, lookup(case[0], case[1], .{}));
}

test "a lookup is held to its limits" {
    try testing.expectError(error.InputLimit, lookup("[1]", "/0", .{ .limits = .{ .input_bytes = .literal("2B") } }));
    try testing.expectError(error.DepthLimit, lookup("[[1]]", "/0/0", .{ .limits = .{ .depth = 1 } }));
    try testing.expectError(error.ItemLimit, lookup("[1, 2]", "/1", .{ .limits = .{ .container_items = 1 } }));
    try testing.expectError(error.WorkLimit, lookup("[1, 2]", "/1", .{ .limits = .{ .work = 6 } }));
    const deep: [members.Members.max_depth + 1]u8 = @splat('[');
    try testing.expectError(error.DepthLimit, lookup(&deep, "", .{ .limits = .{ .depth = 1000 } }));
}
