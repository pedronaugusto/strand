//! Comment-preserving editing: JSONC, TOML, YAML, INI and .env documents changed in
//! place by JSON Pointer, every byte the change does not replace kept,
//! members added at their siblings' indentation, removals taking their
//! lines, and every edit read back before it is kept.
const std = @import("std");
const core = @import("core.zig");
const json = @import("json.zig");
const toml = @import("toml.zig");
const yaml = @import("yaml.zig");
const ini = @import("ini.zig");
const dotenv = @import("dotenv.zig");
const work = @import("core/work.zig");

const gpa = std.testing.allocator;

test "JSONC: a value set, a member added and removed, comments kept" {
    const text =
        \\// settings
        \\{
        \\  "editor.fontSize": 12, // points
        \\  /* the theme */
        \\  "workbench.colorTheme": "Default Dark+",
        \\  "files.exclude": {
        \\    "**/.git": true
        \\  },
        \\  "list": [1, 2, 3],
        \\}
        \\
    ;
    var e = try json.jsonc.Edit.init(gpa, text, .{});
    defer e.deinit();
    try e.set("/editor.fontSize", @as(u8, 14));
    try e.set("/files.exclude/**~1node_modules", true);
    try e.set("/list/-", @as(u8, 4));
    try e.insert("/list/0", @as(u8, 0));
    try e.remove("/workbench.colorTheme");
    try e.set("/new", .{ .a = @as(u8, 1) });
    try std.testing.expectEqualStrings(
        \\// settings
        \\{
        \\  "editor.fontSize": 14, // points
        \\  /* the theme */
        \\  "files.exclude": {
        \\    "**/.git": true,
        \\    "**/node_modules": true
        \\  },
        \\  "list": [0, 1, 2, 3, 4],
        \\  "new": {
        \\    "a": 1
        \\  },
        \\}
        \\
    , e.bytes());
    try std.testing.expectError(error.PathNotFound, e.set("/nope/x", true));
    try std.testing.expectError(error.PathNotFound, e.remove("/list/9"));
    try std.testing.expectError(error.InvalidPointer, e.set("x", true));
}

test "JSONC: removals take their separators and their lines" {
    var e = try json.jsonc.Edit.init(gpa, "{\"a\": 1, \"b\": 2, \"c\": [1, 2]}", .{});
    defer e.deinit();
    try e.remove("/b");
    try std.testing.expectEqualStrings("{\"a\": 1, \"c\": [1, 2]}", e.bytes());
    try e.remove("/c/1");
    try std.testing.expectEqualStrings("{\"a\": 1, \"c\": [1]}", e.bytes());
    try e.remove("/c");
    try std.testing.expectEqualStrings("{\"a\": 1}", e.bytes());
    try e.remove("/a");
    try std.testing.expectEqualStrings("{}", e.bytes());
    try e.set("/z", "q");
    try std.testing.expectEqualStrings("{\"z\": \"q\"}", e.bytes());
    try e.set("", @as([]const u8, "whole"));
    try std.testing.expectEqualStrings("\"whole\"", e.bytes());

    var lines = try json.jsonc.Edit.init(gpa, "{\n  \"a\": 1,\n  // about b\n  \"b\": 2 // two\n}\n", .{});
    defer lines.deinit();
    try lines.remove("/b");
    try std.testing.expectEqualStrings("{\n  \"a\": 1\n  // about b\n}\n", lines.bytes());
    try lines.set("/c", @as(u8, 3));
    try std.testing.expectEqualStrings("{\n  \"a\": 1,\n  \"c\": 3\n  // about b\n}\n", lines.bytes());
}

test "JSONC: an edit reads each container on its way once, and the text it makes once" {
    var counts: work.Counts = .{};
    work.observe(&counts);
    defer work.observe(null);
    var e = try json.jsonc.Edit.init(gpa, "{\"a\": {\"b\": [1, 2]}, \"c\": 3}", .{});
    defer e.deinit();
    try std.testing.expectEqual(1, counts.edit_reads);
    // The containers read to find the place, a member there or not, and the check.
    const edits = [_]struct { enum { set, insert, remove }, []const u8, usize }{
        .{ .set, "/c", 2 },      .{ .set, "/d", 2 },        .{ .set, "/a/e", 3 },
        .{ .insert, "/f", 2 },   .{ .insert, "/a/b/0", 4 }, .{ .insert, "/a/b/-", 4 },
        .{ .remove, "/a/e", 3 }, .{ .set, "", 2 },
    };
    for (edits) |case| {
        const action, const pointer, const reads = case;
        counts = .{};
        switch (action) {
            .set => try e.set(pointer, @as(u8, 7)),
            .insert => try e.insert(pointer, @as(u8, 7)),
            .remove => try e.remove(pointer),
        }
        try std.testing.expectEqual(reads, counts.edit_reads);
        // Nothing is parsed into a value or a tape to be dropped.
        try std.testing.expectEqual(0, counts.parses);
    }
    try std.testing.expectEqualStrings("7", e.bytes());
}

test "JSONC: an edit that runs out of memory leaves the text as it was" {
    // A name with an escape in it is compared unescaped.
    const text = "{\"\\u0061/b\": 1}";
    // Past what the text's first allocation holds.
    const value: [600]u8 = @splat('v');
    const edited = "{\"\\u0061/b\": \"" ++ value ++ "\"}";
    var fails_after: usize = 0;
    while (true) : (fails_after += 1) {
        var failing: std.testing.FailingAllocator = .init(gpa, .{});
        var e = try json.jsonc.Edit.init(failing.allocator(), text, .{});
        defer e.deinit();
        failing.fail_index = failing.alloc_index + fails_after;
        failing.resize_fail_index = failing.resize_index;
        e.set("/a~1b", @as([]const u8, &value)) catch |err| {
            try std.testing.expectEqualStrings(text, e.bytes());
            if (err != error.OutOfMemory) return err;
            continue;
        };
        try std.testing.expectEqualStrings(edited, e.bytes());
        break;
    }
    // The last step to fail is keeping the text, after everything else held.
    try std.testing.expect(fails_after != 0);
}

test "TOML: values set, keys added under their table, comments kept" {
    const text =
        \\# The service.
        \\title = "api"   # shown in the dashboard
        \\
        \\[server]
        \\host = "localhost"
        \\port = 8080 # the public port
        \\
        \\# Limits, per worker.
        \\[limits]
        \\memory = "512Mi"
        \\cpus = [1, 2]
        \\
    ;
    var e = try toml.Edit.init(gpa, text, .{});
    defer e.deinit();
    try e.set("/server/port", @as(u16, 9090));
    try e.set("/server/tls", true);
    try e.set("/limits/cpus/-", @as(u8, 4));
    try e.set("/owner", .{ .name = @as([]const u8, "ops"), .email = @as([]const u8, "ops@example.com") });
    try e.set("/title", @as([]const u8, "api v2"));
    try std.testing.expectEqualStrings(
        \\# The service.
        \\title = "api v2"   # shown in the dashboard
        \\
        \\[server]
        \\host = "localhost"
        \\port = 9090 # the public port
        \\tls = true
        \\
        \\# Limits, per worker.
        \\[limits]
        \\memory = "512Mi"
        \\cpus = [1, 2, 4]
        \\
        \\[owner]
        \\name = "ops"
        \\email = "ops@example.com"
        \\
    , e.bytes());
}

test "TOML: removals take their lines and their sections; dotted keys and inline tables" {
    const text =
        \\a = 1
        \\b.c = 2 # dotted
        \\b.d = 3
        \\inline = { x = 1, y = 2 }
        \\
        \\[t]
        \\k = "v"
        \\
        \\[t.sub]
        \\z = 0
        \\
        \\[u]
        \\w = 1
        \\
    ;
    var e = try toml.Edit.init(gpa, text, .{});
    defer e.deinit();
    try e.remove("/a");
    try e.set("/b/e", @as(u8, 4));
    try e.remove("/inline/x");
    try e.set("/inline/q", @as(u8, 9));
    try e.remove("/t");
    try std.testing.expectEqualStrings(
        \\b.c = 2 # dotted
        \\b.d = 3
        \\b.e = 4
        \\inline = { y = 2, q = 9 }
        \\
        \\[u]
        \\w = 1
        \\
    , e.bytes());
    try e.remove("/b");
    try std.testing.expectEqualStrings("inline = { y = 2, q = 9 }\n\n[u]\nw = 1\n", e.bytes());
    try std.testing.expectError(error.PathNotFound, e.remove("/nope"));
}

test "TOML: arrays of tables appended and removed" {
    const text =
        \\[[server]]
        \\name = "a"
        \\
        \\[[server]]
        \\name = "b"
        \\
    ;
    var e = try toml.Edit.init(gpa, text, .{});
    defer e.deinit();
    const Server = struct { name: []const u8 };
    try e.set("/server/-", Server{ .name = "c" });
    try e.remove("/server/0");
    try std.testing.expectEqualStrings("[[server]]\nname = \"b\"\n\n[[server]]\nname = \"c\"\n", e.bytes());
}

test "TOML: an element of an array of tables set where it is, the others kept" {
    const Server = struct { name: []const u8 };
    const three = "[[server]]\nname = \"a\"\n\n# the second\n[[server]]\nname = \"b\" # b\n\n[[server]]\nname = \"c\"\n";
    const cases = [_]struct { text: []const u8, path: []const u8, want: []const u8 }{
        .{ .text = three, .path = "/server/0", .want = "[[server]]\nname = \"x\"\n\n# the second\n[[server]]\nname = \"b\" # b\n\n[[server]]\nname = \"c\"\n" },
        .{ .text = three, .path = "/server/1", .want = "[[server]]\nname = \"a\"\n\n# the second\n[[server]]\nname = \"x\"\n\n[[server]]\nname = \"c\"\n" },
        .{ .text = three, .path = "/server/2", .want = "[[server]]\nname = \"a\"\n\n# the second\n[[server]]\nname = \"b\" # b\n\n[[server]]\nname = \"x\"\n" },
        .{ .text = "[[server]]\nname = \"a\"", .path = "/server/0", .want = "[[server]]\nname = \"x\"\n" },
        // The sections under it go, those of another table between them stay.
        .{
            .text = "[[s]]\nn = 1\n[s.sub]\nz = 1\n\n[t]\nw = 1\n\n[s.more]\ny = 1\n\n# second\n[[s]]\nn = 2\n",
            .path = "/s/0",
            .want = "[[s]]\nname = \"x\"\n\n[t]\nw = 1\n\n# second\n[[s]]\nn = 2\n",
        },
        .{ .text = "[[a]]\n[[a.b]]\nn = 1\n[[a.b]]\nn = 2\n", .path = "/a/0/b/0", .want = "[[a]]\n[[a.b]]\nname = \"x\"\n[[a.b]]\nn = 2\n" },
    };
    for (cases) |case| {
        var e = try toml.Edit.init(gpa, case.text, .{});
        defer e.deinit();
        errdefer std.debug.print("set {s} on:\n{s}\n", .{ case.path, case.text });
        try e.set(case.path, Server{ .name = "x" });
        try std.testing.expectEqualStrings(case.want, e.bytes());
        // An element of an array of tables is a table.
        try std.testing.expectError(error.UnsupportedValue, e.set(case.path, @as(u8, 1)));
        try std.testing.expectEqualStrings(case.want, e.bytes());
    }
}

test "TOML: a table is as it was when the value set over it is refused" {
    const Deps = struct { x: u64 };
    const text = "[deps]\nx = 1\n\n[a.b]\nn = 1\n\n[[s]]\nn = 1\n";
    var e = try toml.Edit.init(gpa, text, .{});
    defer e.deinit();
    for ([_][]const u8{ "/deps", "/a", "/a/b", "/s", "/s/0" }) |path| {
        try std.testing.expectError(error.NumberOutOfRange, e.set(path, Deps{ .x = std.math.maxInt(u64) }));
        try std.testing.expectEqualStrings(text, e.bytes());
    }
    // The text is still one to edit.
    try e.set("/deps", Deps{ .x = 2 });
    try std.testing.expectEqualStrings("[a.b]\nn = 1\n\n[[s]]\nn = 1\n\n[deps]\nx = 2\n", e.bytes());
}

test "TOML: a table is as it was when memory runs out while it is set or removed" {
    const text = "[a.b]\nn = 1\n\n[c]\nn = 1\n";
    for ([_]bool{ true, false }) |setting| {
        var fail_index: usize = 0;
        while (true) : (fail_index += 1) {
            var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = fail_index });
            var e = toml.Edit.init(failing.allocator(), text, .{}) catch continue;
            defer e.deinit();
            // The table `a` is made again once `b` is taken out of it.
            const edited = if (setting) e.set("/a/b", .{ .n = @as(u8, 2) }) else e.remove("/a/b");
            edited catch {
                try std.testing.expectEqualStrings(text, e.bytes());
                continue;
            };
            break;
        }
    }
}

test "TOML: the comment above a section stays with it, whatever changes before it" {
    const Table = struct { n: u8 };
    const text = "[server]\nport = 1\n\n# Limits, per worker.\n[limits]\ncpus = 1\n";
    const Edited = enum { set, insert, remove };
    const cases = [_]struct { text: []const u8, edit: Edited, path: []const u8, want: []const u8 }{
        .{ .text = text, .edit = .remove, .path = "/server", .want = "# Limits, per worker.\n[limits]\ncpus = 1\n" },
        .{ .text = text, .edit = .set, .path = "/server", .want = "# Limits, per worker.\n[limits]\ncpus = 1\n\n[server]\nn = 7\n" },
        .{ .text = text, .edit = .set, .path = "/server/tls", .want = "[server]\nport = 1\n\n[server.tls]\nn = 7\n\n# Limits, per worker.\n[limits]\ncpus = 1\n" },
        // Comments between a table's own sections go with them; those after its last line stay.
        .{
            .text = "[t]\nk = 1\n\n# about sub\n[t.sub]\nz = 0\n# after\n\n# about u\n[u]\nw = 1\n",
            .edit = .remove,
            .path = "/t",
            .want = "# after\n\n# about u\n[u]\nw = 1\n",
        },
        .{ .text = "a = 1\n\n[t]\nk = 1\n\n# the end\n", .edit = .remove, .path = "/t", .want = "a = 1\n\n# the end\n" },
        // A line like a comment in a string is not one.
        .{ .text = "[t]\ns = \"\"\"\n# text\"\"\"\n[u]\nw = 1\n", .edit = .set, .path = "/t/sub", .want = "[t]\ns = \"\"\"\n# text\"\"\"\n\n[t.sub]\nn = 7\n\n[u]\nw = 1\n" },
        // Elements: put above the comments of the section after them, and after the sections of the element before.
        .{ .text = "[[s]]\nn = 1\n\n# second\n[[s]]\nn = 2\n", .edit = .insert, .path = "/s/1", .want = "[[s]]\nn = 1\n\n[[s]]\nn = 7\n\n# second\n[[s]]\nn = 2\n" },
        .{ .text = "[[s]]\nn = 1\n[s.sub]\nz = 1\n\n# about t\n[t]\nw = 1\n", .edit = .set, .path = "/s/-", .want = "[[s]]\nn = 1\n[s.sub]\nz = 1\n\n[[s]]\nn = 7\n\n# about t\n[t]\nw = 1\n" },
        .{ .text = "[[s]]\nn = 1\n\n# second\n[[s]]\nn = 2\n", .edit = .remove, .path = "/s/0", .want = "# second\n[[s]]\nn = 2\n" },
    };
    for (cases) |case| {
        var e = try toml.Edit.init(gpa, case.text, .{});
        defer e.deinit();
        errdefer std.debug.print("{t} {s} on:\n{s}\n", .{ case.edit, case.path, case.text });
        switch (case.edit) {
            .set => try e.set(case.path, Table{ .n = 7 }),
            .insert => try e.insert(case.path, Table{ .n = 7 }),
            .remove => try e.remove(case.path),
        }
        try std.testing.expectEqualStrings(case.want, e.bytes());
    }
    // A key added before the first section goes above its comment.
    var e = try toml.Edit.init(gpa, "# Limits.\n[limits]\ncpus = 1\n", .{});
    defer e.deinit();
    try e.set("/title", @as([]const u8, "x"));
    try std.testing.expectEqualStrings("title = \"x\"\n# Limits.\n[limits]\ncpus = 1\n", e.bytes());
}

test "TOML: dotted keys inside braces and under an element of an array of tables" {
    var braces = try toml.Edit.init(gpa, "t = {a.b.c = 1, a.b.d = 2}\n", .{});
    defer braces.deinit();
    try braces.remove("/t/a/b/c");
    try std.testing.expectEqualStrings("t = {a.b.d = 2}\n", braces.bytes());
    try braces.remove("/t/a/b");
    try std.testing.expectEqualStrings("t = { a = {} }\n", braces.bytes());

    const text =
        \\[[arr]]
        \\a.b.c = 1
        \\
        \\[[arr]]
        \\a.b.c = 3
        \\
    ;
    var e = try toml.Edit.init(gpa, text, .{});
    defer e.deinit();
    // The table `a` stays, its section named in the first element's part.
    try e.remove("/arr/0/a/b");
    try std.testing.expectEqualStrings("[[arr]]\n\n[arr.a]\n\n[[arr]]\na.b.c = 3\n", e.bytes());
    try e.set("/arr/0/a/k", @as(u8, 1));
    try std.testing.expectEqualStrings("[[arr]]\n\n[arr.a]\nk = 1\n\n[[arr]]\na.b.c = 3\n", e.bytes());
}

test "YAML: values set, keys added at their column, comments kept" {
    const text =
        \\# The service.
        \\name: api   # shown in the dashboard
        \\server:
        \\  host: localhost
        \\  port: 8080 # the public port
        \\
        \\# Limits, per worker.
        \\limits:
        \\  memory: 512Mi
        \\  cpus: [1, 2]
        \\tags:
        \\- a
        \\- b
        \\
    ;
    var e = try yaml.Edit.init(gpa, text, .{});
    defer e.deinit();
    try e.set("/server/port", @as(u16, 9090));
    try e.set("/server/tls", true);
    try e.set("/limits/cpus/-", @as(u8, 4));
    try e.set("/tags/-", @as([]const u8, "c"));
    try e.insert("/tags/0", @as([]const u8, "z"));
    try e.set("/owner", .{ .name = @as([]const u8, "ops"), .email = @as([]const u8, "ops@example.com") });
    try e.set("/name", @as([]const u8, "api v2"));
    try std.testing.expectEqualStrings(
        \\# The service.
        \\name: api v2   # shown in the dashboard
        \\server:
        \\  host: localhost
        \\  port: 9090 # the public port
        \\  tls: true
        \\
        \\# Limits, per worker.
        \\limits:
        \\  memory: 512Mi
        \\  cpus: [1, 2, 4]
        \\tags:
        \\- z
        \\- a
        \\- b
        \\- c
        \\owner:
        \\  name: ops
        \\  email: ops@example.com
        \\
    , e.bytes());
    try std.testing.expectError(error.PathNotFound, e.set("/nope/x", true));
    try std.testing.expectError(error.PathNotFound, e.remove("/tags/9"));
}

test "YAML: values replaced by collections and back, entries of entries" {
    var e = try yaml.Edit.init(gpa, "a: 1\nlist:\n  - x: 1\n    y: 2\n  - 3\n", .{});
    defer e.deinit();
    try e.set("/a", .{ .b = @as(u8, 2), .c = [_]u8{ 1, 2 } });
    try std.testing.expectEqualStrings("a:\n  b: 2\n  c:\n    - 1\n    - 2\nlist:\n  - x: 1\n    y: 2\n  - 3\n", e.bytes());
    try e.set("/a", @as(u8, 5));
    try std.testing.expectEqualStrings("a: 5\nlist:\n  - x: 1\n    y: 2\n  - 3\n", e.bytes());
    try e.set("/list/1", .{ .p = @as(u8, 1), .q = @as(u8, 2) });
    try std.testing.expectEqualStrings("a: 5\nlist:\n  - x: 1\n    y: 2\n  - p: 1\n    q: 2\n", e.bytes());
    try e.set("/list/0/z", @as(u8, 3));
    try std.testing.expectEqualStrings("a: 5\nlist:\n  - x: 1\n    y: 2\n    z: 3\n  - p: 1\n    q: 2\n", e.bytes());
    try e.remove("/list/0/x");
    try std.testing.expectEqualStrings("a: 5\nlist:\n  - y: 2\n    z: 3\n  - p: 1\n    q: 2\n", e.bytes());
    try e.remove("/list/1");
    try std.testing.expectEqualStrings("a: 5\nlist:\n  - y: 2\n    z: 3\n", e.bytes());
    try e.remove("/list/0");
    try std.testing.expectEqualStrings("a: 5\nlist: []\n", e.bytes());
    try e.set("/list/-", @as(u8, 7));
    try std.testing.expectEqualStrings("a: 5\nlist: [7]\n", e.bytes());
}

test "YAML: a collection of one member goes below its key, as one of several does" {
    const cases = [_][4][]const u8{
        // The document, the path, and what is there with `c: 1` and with `- 1` put in it.
        .{ "a: 1 # one\nb: 2\n", "/a", "a:\n  c: 1 # one\nb: 2\n", "a:\n  - 1 # one\nb: 2\n" },
        .{ "a:\nb: 2\n", "/a", "a:\n  c: 1\nb: 2\n", "a:\n  - 1\nb: 2\n" },
        .{ "a:\n  x: 1\n  y: 2\nb: 2\n", "/a", "a:\n  c: 1\nb: 2\n", "a:\n  - 1\nb: 2\n" },
        .{ "o:\n  a: x\n", "/o/a", "o:\n  a:\n    c: 1\n", "o:\n  a:\n    - 1\n" },
        .{ "--- x\n", "", "--- \nc: 1\n", "--- \n- 1\n" },
        .{ "---\nx\n", "", "---\nc: 1\n", "---\n- 1\n" },
        // After a `-` it starts on the line.
        .{ "- x\n- y\n", "/0", "- c: 1\n- y\n", "- - 1\n- y\n" },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s} on:\n{s}\n", .{ case[1], case[0] });
        var map = try yaml.Edit.init(gpa, case[0], .{});
        defer map.deinit();
        try map.set(case[1], .{ .c = @as(u8, 1) });
        try std.testing.expectEqualStrings(case[2], map.bytes());
        var list = try yaml.Edit.init(gpa, case[0], .{});
        defer list.deinit();
        try list.set(case[1], [_]u16{1});
        try std.testing.expectEqualStrings(case[3], list.bytes());
    }
}

test "YAML: removals take their lines; flow collections; empty values" {
    const text =
        \\a: 1
        \\# about b
        \\b: 2 # two
        \\c: {x: 1, y: 2}
        \\d:
        \\e: |
        \\  text
        \\
        \\f: [1, 2, 3]
        \\
    ;
    var e = try yaml.Edit.init(gpa, text, .{});
    defer e.deinit();
    try e.remove("/b");
    try e.remove("/c/x");
    try e.set("/c/q", @as(u8, 9));
    try e.set("/d", @as(u8, 4));
    try e.set("/e", @as([]const u8, "short"));
    try e.remove("/f/1");
    try e.insert("/f/0", @as(u8, 0));
    try std.testing.expectEqualStrings(
        \\a: 1
        \\# about b
        \\c: {y: 2, q: 9}
        \\d: 4
        \\e: short
        \\
        \\f: [0, 1, 3]
        \\
    , e.bytes());
    try e.set("", .{ .whole = true });
    try std.testing.expectEqualStrings("whole: true\n", e.bytes());
}

test "YAML: a key written with no value (`? key`) ends with its key, where a removal or an addition goes" {
    // The release tier's fuzz case (strand a49e6c5, release run 44137916154), shrunk: the empty
    // value of `? value` is placed at the next token, so the removal ended on the next line and
    // left `  - x`, which does not read.
    const cases = [_]struct { text: []const u8, edit: enum { remove, add, set }, path: []const u8, want: []const u8 }{
        .{ .text = "- ? complex\n  ? value\n- x\n", .edit = .remove, .path = "/0/value", .want = "- ? complex\n- x\n" },
        .{
            .text = "- name: a\n  tags: {k: v, w: [1]}\n- ? complex\n  ? value\n-\n  - nested\n",
            .edit = .remove,
            .path = "/1/value",
            .want = "- name: a\n  tags: {k: v, w: [1]}\n- ? complex\n-\n  - nested\n",
        },
        .{ .text = "- ? complex\n  ? value\n- x\n", .edit = .remove, .path = "/0/complex", .want = "- ? value\n- x\n" },
        .{ .text = "x:\n  ? a\n  ? b\n  ? c\ny: 1\n", .edit = .remove, .path = "/x/b", .want = "x:\n  ? a\n  ? c\ny: 1\n" },
        .{ .text = "x:\n  ? a\n  ? b\n  ? c\ny: 1\n", .edit = .remove, .path = "/x/c", .want = "x:\n  ? a\n  ? b\ny: 1\n" },
        .{ .text = "x:\n  ? a # about a\n  ? b\ny: 1\n", .edit = .remove, .path = "/x/b", .want = "x:\n  ? a # about a\ny: 1\n" },
        .{ .text = "x:\n  k: 1\n  ? b\ny: 1\n", .edit = .remove, .path = "/x/b", .want = "x:\n  k: 1\ny: 1\n" },
        // An addition after such a member goes after its line, not after the next one.
        .{ .text = "- ? complex\n  ? value\n- x\n", .edit = .add, .path = "/0/k", .want = "- ? complex\n  ? value\n  k: 1\n- x\n" },
        .{ .text = "x:\n  ? a\ny: 1\n", .edit = .add, .path = "/x/k", .want = "x:\n  ? a\n  k: 1\ny: 1\n" },
        // The collection it ends replaced: up to its key, the next line kept.
        .{ .text = "- ? complex\n  ? value\n- x\n", .edit = .set, .path = "/0", .want = "- 1\n- x\n" },
        .{ .text = "x:\n  ? a\ny: 1\n", .edit = .set, .path = "/x", .want = "x: 1\ny: 1\n" },
        // Its value set, as before: on a line of its own after the key.
        .{ .text = "- ? a\n  ? b\n- x\n", .edit = .set, .path = "/0/b", .want = "- ? a\n  ? b\n  : 1\n- x\n" },
    };
    for (cases) |case| {
        var e = try yaml.Edit.init(gpa, case.text, .{});
        defer e.deinit();
        errdefer std.debug.print("{t} {s} on:\n{s}\n", .{ case.edit, case.path, case.text });
        switch (case.edit) {
            .remove => try e.remove(case.path),
            .add, .set => try e.set(case.path, @as(u8, 1)),
        }
        try std.testing.expectEqualStrings(case.want, e.bytes());
    }
    // In flow style the member's text ends with its key too: what is left reads as the rest.
    const flows = [_][2][]const u8{ .{ "{? a, ? b}", "/a" }, .{ "{? a, ? b}", "/b" }, .{ "[{? a, ? b, c: 1}]", "/0/b" } };
    for (flows) |f| {
        var e = try yaml.Edit.init(gpa, f[0], .{});
        defer e.deinit();
        try e.remove(f[1]);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        _ = try yaml.parseLeaky(yaml.Value, arena.allocator(), e.bytes(), .{});
    }
}

test "YAML: a block scalar beside what is added or removed keeps its value" {
    const cases = [_]struct { text: []const u8, edit: enum { remove, set }, path: []const u8, want: []const u8 }{
        // Added after the empty lines a scalar keeps.
        .{ .text = "a: |+\n  x\n\n", .edit = .set, .path = "/b", .want = "a: |+\n  x\n\nb: 1\n" },
        .{ .text = "a: >+\n  x\n\n\n# c\n", .edit = .set, .path = "/b", .want = "a: >+\n  x\n\n\nb: 1\n# c\n" },
        .{ .text = "- |+\n x\n\n- y\n- |+\n z\n\n", .edit = .set, .path = "/-", .want = "- |+\n x\n\n- y\n- |+\n z\n\n- 1\n" },
        .{ .text = "o:\n  a: |+\n    x\n\nz: 2\n", .edit = .set, .path = "/o/b", .want = "o:\n  a: |+\n    x\n\n  b: 1\nz: 2\n" },
        .{ .text = "o:\n  a: |+\n    x\n\n", .edit = .set, .path = "/b", .want = "o:\n  a: |+\n    x\n\nb: 1\n" },
        .{ .text = "a: |+\n  x", .edit = .set, .path = "/b", .want = "a: |+\n  x\nb: 1\n" },
        .{ .text = "? |+\n  k\n\n", .edit = .set, .path = "/k\n\n", .want = "? |+\n  k\n\n: 1\n" },
        // After its text where it keeps none, a line of white space alone with it.
        .{ .text = "a: |\n  x\n\n", .edit = .set, .path = "/b", .want = "a: |\n  x\nb: 1\n\n" },
        .{ .text = "a: |\n  x\n    \n", .edit = .set, .path = "/b", .want = "a: |\n  x\n    \nb: 1\n" },
        // Removed: the empty lines after are not the scalar's to keep.
        .{ .text = "p: |+\n  y\nq: 1\n\nr: 2\n", .edit = .remove, .path = "/q", .want = "p: |+\n  y\nr: 2\n" },
        .{ .text = "p: |+\n  y\n\nq: 1\n\n\n", .edit = .remove, .path = "/q", .want = "p: |+\n  y\n\n" },
        .{ .text = "o:\n  p: >+\n    y\nq: 1\n\nr: 2\n", .edit = .remove, .path = "/q", .want = "o:\n  p: >+\n    y\nr: 2\n" },
        .{ .text = "p: |\n  y\nq: 1\n\nr: 2\n", .edit = .remove, .path = "/q", .want = "p: |\n  y\n\nr: 2\n" },
        // A comment between parts them; one as deep as the text is no text.
        .{ .text = "p: |+\n  y\n# c\nq: 1\n\nr: 2\n", .edit = .remove, .path = "/q", .want = "p: |+\n  y\n# c\n\nr: 2\n" },
        .{ .text = "p: |\n  y\nq: 1\n\n  # c\nr: 2\n", .edit = .remove, .path = "/q", .want = "p: |\n  y\n\n# c\nr: 2\n" },
        .{ .text = "p: |\n  y\nq: 1\n     \nr: 2\n", .edit = .remove, .path = "/q", .want = "p: |\n  y\nr: 2\n" },
        // One with no text takes none.
        .{ .text = "a: > # one\nb:\n  - x\n  #\n", .edit = .remove, .path = "/b", .want = "a: > # one\n#\n" },
        .{ .text = "a: |+\nb: 1\n\n  # c\nc: 2\n", .edit = .remove, .path = "/b", .want = "a: |+\n# c\nc: 2\n" },
        // The scalar removed, the empty lines it keeps with it.
        .{ .text = "a: 1\nb: |+\n  x\n\nc: 2\n", .edit = .remove, .path = "/b", .want = "a: 1\nc: 2\n" },
        .{ .text = "a: |+\n  w\nb: |+\n  x\n\nc: 2\n", .edit = .remove, .path = "/b", .want = "a: |+\n  w\nc: 2\n" },
    };
    for (cases) |case| {
        var e = try yaml.Edit.init(gpa, case.text, .{});
        defer e.deinit();
        errdefer std.debug.print("{t} {s} on:\n{s}\n", .{ case.edit, case.path, case.text });
        switch (case.edit) {
            .remove => try e.remove(case.path),
            .set => try e.set(case.path, @as(u8, 1)),
        }
        try std.testing.expectEqualStrings(case.want, e.bytes());
    }
}

test "YAML: a byte added to a block sequence is an entry, a number as any integer is" {
    // It was written as text of one byte, with no dash: refused, or, where that byte is a letter
    // and the entry goes before one indented past its key, read back as part of one string.
    var e = try yaml.Edit.init(gpa, "b:\n  - 1\n  - 2\n", .{});
    defer e.deinit();
    try e.insert("/b/0", @as(u8, 'a'));
    try std.testing.expectEqualStrings("b:\n  - 97\n  - 1\n  - 2\n", e.bytes());
    try e.set("/b/-", @as(u8, 7));
    try e.insert("/b/1", @as(u8, 'b'));
    try std.testing.expectEqualStrings("b:\n  - 97\n  - 98\n  - 1\n  - 2\n  - 7\n", e.bytes());
}

test "YAML: a member added after a `?` with no key keeps it the mark of one" {
    // yaml-test-suite's DFF7: a comma, like a bracket, right after the `?` is no text YAML reads.
    const cases = [_][3][]const u8{
        .{ "{\n? a: 1,\n?\n}\n", "/b", "{\n? a: 1,\n? ,\nb: 1\n}\n" },
        .{ "{a: 1, ? }\n", "/b", "{a: 1, ? , b: 1 }\n" },
        .{ "[a, ? ]\n", "/-", "[a, ? , 1 ]\n" },
        .{ "[a, ? ]\n", "/1/b", "[a, {? , b: 1} ]\n" },
    };
    for (cases) |case| {
        var e = try yaml.Edit.init(gpa, case[0], .{});
        defer e.deinit();
        errdefer std.debug.print("{s} on:\n{s}\n", .{ case[1], case[0] });
        try e.set(case[1], @as(u8, 1));
        try std.testing.expectEqualStrings(case[2], e.bytes());
    }
}

test "YAML: a carriage return alone ends a line, as the reader reads it" {
    // Found by the fuzzer: the comment after `a` ends at the carriage return,
    // and `b` is the next key, not part of `a`'s line.
    var e = try yaml.Edit.init(gpa, "# top\na: 1 # one\rb:\n  c: 2\n", .{});
    defer e.deinit();
    try e.remove("/a");
    try std.testing.expectEqualStrings("# top\nb:\n  c: 2\n", e.bytes());

    var lone = try yaml.Edit.init(gpa, "a: 1\rb: 2\r", .{});
    defer lone.deinit();
    try lone.remove("/b");
    try std.testing.expectEqualStrings("a: 1\r", lone.bytes());
    try lone.set("/c", @as(u8, 3));
    try std.testing.expectEqualStrings("a: 1\rc: 3\n", lone.bytes());

    var crlf = try yaml.Edit.init(gpa, "a: 1 # one\r\nb: [1,\r\n  2]\r\n", .{});
    defer crlf.deinit();
    try crlf.remove("/a");
    try crlf.remove("/b/0");
    try std.testing.expectEqualStrings("b: [\r\n  2]\r\n", crlf.bytes());
}

test "YAML: a node replaced takes its anchor; an alias left without one is refused" {
    var e = try yaml.Edit.init(gpa, "base: &b {x: 1}\nuse: *b\n", .{});
    defer e.deinit();
    try std.testing.expectError(error.SyntaxError, e.set("/base", @as(u8, 1)));
    try std.testing.expectEqualStrings("base: &b {x: 1}\nuse: *b\n", e.bytes());
    try e.set("/use", @as(u8, 2));
    try std.testing.expectEqualStrings("base: &b {x: 1}\nuse: 2\n", e.bytes());
    try std.testing.expectError(error.PathNotFound, e.set("/use/x", true));
}

test "YAML: a document with an application's tags, and values under them" {
    const Value = yaml.Value;
    var e = try yaml.Edit.init(gpa, "db: !Ref main  # the one\n!k size: 1\nsize: 2\nhooks:\n  - !run\n    cmd: a\n  - !stop\n", .{});
    defer e.deinit();
    try e.set("/size", @as(u8, 3));
    try e.set("/hooks/0/cmd", @as([]const u8, "b"));
    try e.set("/hooks/0/n", @as(u8, 1));
    try std.testing.expectEqualStrings("db: !Ref main  # the one\n!k size: 1\nsize: 3\nhooks:\n  - !run\n    cmd: b\n    n: 1\n  - !stop\n", e.bytes());
    // What is replaced goes with its tag, and what is put there may have one.
    try e.set("/db", @as([]const u8, "x"));
    try e.set("/hooks/1", Value{ .tagged = .{ .tag = "!wait", .value = &.{ .integer = 4 } } });
    try std.testing.expectEqualStrings("db: x  # the one\n!k size: 1\nsize: 3\nhooks:\n  - !run\n    cmd: b\n    n: 1\n  - !wait 4\n", e.bytes());
    const under: Value = .{ .tagged = .{ .tag = "!m", .value = &.{ .mapping = &.{ .{ .key = .{ .string = "p" }, .value = .{ .integer = 1 } }, .{ .key = .{ .string = "q" }, .value = .null } } } } };
    for ([_][]const u8{ "/db", "/hooks/1", "/hooks/-", "/new" }, [_][]const u8{ "/db", "/hooks/1", "/hooks/2", "/new" }) |to, at| {
        try e.set(to, under);
        var parsed = try yaml.parse(Value, gpa, e.bytes(), .{});
        defer parsed.deinit();
        try std.testing.expect((try parsed.value.pointer(at)).?.eql(under));
    }
}

test "YAML: a pair in a flow sequence is no mapping in braces, whatever its value ends with" {
    var added = try yaml.Edit.init(gpa, "[a: {x: 1}]\n", .{});
    defer added.deinit();
    try added.set("/0/b", @as(u8, 1));
    try std.testing.expectEqualStrings("[{a: {x: 1}, b: 1}]\n", added.bytes());

    var removed = try yaml.Edit.init(gpa, "[a: {x: 1}]\n", .{});
    defer removed.deinit();
    try removed.remove("/0/a");
    try std.testing.expectEqualStrings("[{}]\n", removed.bytes());

    // A mapping whose first key is one in braces.
    var braces = try yaml.Edit.init(gpa, "[{{a: 1}: {b: 2}, c: 3}]\n", .{});
    defer braces.deinit();
    try braces.set("/0/d", @as(u8, 4));
    try braces.remove("/0/c");
    try std.testing.expectEqualStrings("[{{a: 1}: {b: 2}, d: 4}]\n", braces.bytes());
}

test "JSONC: a value of any size is written, and a document of any depth edited, on the edit's own memory" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // More names than a writer or a reader holds without an allocator.
    const members = try a.alloc(@typeInfo(@FieldType(json.Value, "object")).pointer.child, 200);
    for (members, 0..) |*m, i| m.* = .{ .key = try a.print("name{d}", .{i}), .value = .{ .number = "1" } };
    const big: json.Value = .{ .object = members };
    var e = try json.jsonc.Edit.init(gpa, "{}", .{});
    defer e.deinit();
    try e.set("/big", big);
    const read = try json.jsonc.parseLeaky(struct { big: json.Value }, a, e.bytes(), .{});
    try std.testing.expectEqualDeep(big, read.big);
    var spelled: std.Io.Writer.Allocating = .init(a);
    try json.write(&spelled.writer, big, .{ .gpa = a });
    try e.set("/big", try json.parseLeaky(json.Raw, a, spelled.written(), .{}));
    try std.testing.expectEqualDeep(big, (try json.jsonc.parseLeaky(struct { big: json.Value }, a, e.bytes(), .{})).big);

    // Deeper than a reader holds without one.
    const brackets: [200]u8 = @splat('[');
    const closing: [200]u8 = @splat(']');
    var deep = try json.jsonc.Edit.init(gpa, "{\"a\": " ++ brackets ++ closing ++ ", \"b\": 1}", .{ .limits = .{ .depth = 1000 } });
    defer deep.deinit();
    try deep.set("/b", @as(u8, 2));
    try std.testing.expectEqualStrings("{\"a\": " ++ brackets ++ closing ++ ", \"b\": 2}", deep.bytes());
    try deep.remove("/b");
    try std.testing.expectEqualStrings("{\"a\": " ++ brackets ++ closing ++ "}", deep.bytes());

    // A name given twice, which a document edited may hold, is no error in a
    // value on the way either.
    var twice = try json.jsonc.Edit.init(gpa, "{\"a\": {\"k\": 1, \"k\": 2}, \"b\": 1}", .{});
    defer twice.deinit();
    try twice.set("/b", @as(u8, 2));
    try twice.set("/a/k", @as(u8, 3));
    try std.testing.expectEqualStrings("{\"a\": {\"k\": 1, \"k\": 3}, \"b\": 2}", twice.bytes());
}

/// `list` as the value `l` of a document of each format, `#` starting its
/// comments, edited, and what is in the list's place then.
fn listEdited(comptime Edit: type, comptime before: []const u8, comptime after: []const u8, comptime slashes: bool, case: ListCase) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const texts = [2][]const u8{ case.list, case.want };
    var documents: [2][]const u8 = undefined;
    for (texts, &documents) |text, *document| {
        const list = if (slashes) try std.mem.replaceOwned(u8, a, text, "#", "//") else text;
        document.* = try std.mem.concat(a, u8, &.{ before, list, after });
    }
    var e = try Edit.init(gpa, documents[0], .{});
    defer e.deinit();
    errdefer std.debug.print("{s}: {t} {s} on:\n{s}\n", .{ @typeName(Edit), case.edit, case.path, documents[0] });
    switch (case.edit) {
        .insert => try e.insert(case.path, @as(u8, 9)),
        .remove => try e.remove(case.path),
    }
    try std.testing.expectEqualStrings(documents[1], e.bytes());
}
const ListCase = struct { list: []const u8, edit: enum { insert, remove }, path: []const u8, want: []const u8 };

test "an entry between brackets goes with its comma, its lines and the comment after it, in every format" {
    const cases = [_]ListCase{
        // Lines of its own go whole; the comma the last one leaves goes, the comment on that line not.
        .{ .list = "[\n  1, # one\n  2 # two\n]", .edit = .remove, .path = "/l/1", .want = "[\n  1 # one\n]" },
        .{ .list = "[\n  1, # one\n  2 # two\n]", .edit = .remove, .path = "/l/0", .want = "[\n  2 # two\n]" },
        .{ .list = "[\n  1, # one\n  2, # two\n]", .edit = .remove, .path = "/l/1", .want = "[\n  1, # one\n]" },
        .{ .list = "[\n  1 # one\n]", .edit = .remove, .path = "/l/0", .want = "[\n]" },
        .{ .list = "[\n  1,\n  # about two\n  2\n]", .edit = .remove, .path = "/l/1", .want = "[\n  1\n  # about two\n]" },
        // A line it shares stays, the comment and the line break too.
        .{ .list = "[\n  1, 2, # both\n  3\n]", .edit = .remove, .path = "/l/1", .want = "[\n  1, # both\n  3\n]" },
        .{ .list = "[\n  1, 2, # both\n  3\n]", .edit = .remove, .path = "/l/0", .want = "[\n  2, # both\n  3\n]" },
        .{ .list = "[\n  1, 2\n]", .edit = .remove, .path = "/l/1", .want = "[\n  1\n]" },
        .{ .list = "[1, 2, 3]", .edit = .remove, .path = "/l/1", .want = "[1, 3]" },
        .{ .list = "[1, 2, 3]", .edit = .remove, .path = "/l/2", .want = "[1, 2]" },
        // A comma on a later line, alone there or before the next entry.
        .{ .list = "[1\n, 2]", .edit = .remove, .path = "/l/0", .want = "[\n2]" },
        .{ .list = "[\n  1 # one\n  , 2\n]", .edit = .remove, .path = "/l/0", .want = "[\n  2\n]" },
        .{ .list = "[\n  1\n  ,\n  2\n]", .edit = .remove, .path = "/l/1", .want = "[\n  1\n]" },
        .{ .list = "[\n  1 # one\n  , 2 # two\n  , 3 # three\n]", .edit = .remove, .path = "/l/1", .want = "[\n  1 # one\n  , 3 # three\n]" },
        .{ .list = "[\n  1 # one\n  , 2 # two\n  , 3 # three\n]", .edit = .remove, .path = "/l/2", .want = "[\n  1 # one\n  , 2 # two\n]" },
        // One put at the end goes after the last one's comment, one before another below the comment above that.
        .{ .list = "[\n  1, # one\n  2 # two\n]", .edit = .insert, .path = "/l/-", .want = "[\n  1, # one\n  2, # two\n  9\n]" },
        .{ .list = "[\n  1, # one\n  2, # two\n]", .edit = .insert, .path = "/l/-", .want = "[\n  1, # one\n  2, # two\n  9,\n]" },
        .{ .list = "[\n  1\n  # the end\n]", .edit = .insert, .path = "/l/-", .want = "[\n  1,\n  9\n  # the end\n]" },
        .{ .list = "[\n  1,\n  # about two\n  2\n]", .edit = .insert, .path = "/l/1", .want = "[\n  1,\n  # about two\n  9,\n  2\n]" },
        .{ .list = "[\n  1, 2\n]", .edit = .insert, .path = "/l/1", .want = "[\n  1, 9, 2\n]" },
        .{ .list = "[ 1, 2 ]", .edit = .insert, .path = "/l/-", .want = "[ 1, 2, 9 ]" },
        .{ .list = "[1, 2,]", .edit = .insert, .path = "/l/-", .want = "[1, 2, 9,]" },
        // The line breaks are the text's.
        .{ .list = "[\r\n  1\r\n]", .edit = .insert, .path = "/l/-", .want = "[\r\n  1,\r\n  9\r\n]" },
        // An empty one takes it on its line, or on a line of its own after what comments there are.
        .{ .list = "[]", .edit = .insert, .path = "/l/-", .want = "[9]" },
        .{ .list = "[\n]", .edit = .insert, .path = "/l/0", .want = "[\n  9\n]" },
        .{ .list = "[\n  # none yet\n]", .edit = .insert, .path = "/l/-", .want = "[\n  # none yet\n  9\n]" },
        .{ .list = "[ # [\n  ]", .edit = .insert, .path = "/l/-", .want = "[ # [\n    9\n  ]" },
    };
    for (cases) |case| {
        try listEdited(json.jsonc.Edit, "{\"l\": ", "}\n", true, case);
        try listEdited(toml.Edit, "l = ", "\n", false, case);
        // In braces: a line inside brackets starts past the column of the block they are in.
        try listEdited(yaml.Edit, "{l: ", "}\n", false, case);
    }
}

test "a member between braces goes as an element does, in every format" {
    var jsonc = try json.jsonc.Edit.init(gpa, "{\n  \"a\": 1, \"b\": 2, // both\n  \"c\": 3 /* three */\n}", .{});
    defer jsonc.deinit();
    try jsonc.remove("/b");
    try std.testing.expectEqualStrings("{\n  \"a\": 1, // both\n  \"c\": 3 /* three */\n}", jsonc.bytes());
    try jsonc.set("/d", @as(u8, 4));
    try std.testing.expectEqualStrings("{\n  \"a\": 1, // both\n  \"c\": 3, /* three */\n  \"d\": 4\n}", jsonc.bytes());

    var tables = try toml.Edit.init(gpa, "t = {\n  a = 1, # a\n  b.c = 2, # c\n  b.d = 3 # d\n}\n", .{});
    defer tables.deinit();
    try tables.set("/t/e", @as(u8, 4));
    try std.testing.expectEqualStrings("t = {\n  a = 1, # a\n  b.c = 2, # c\n  b.d = 3, # d\n  e = 4\n}\n", tables.bytes());
    try tables.remove("/t/b");
    try std.testing.expectEqualStrings("t = {\n  a = 1, # a\n  e = 4\n}\n", tables.bytes());
    try tables.remove("/t/a");
    try std.testing.expectEqualStrings("t = {\n  e = 4\n}\n", tables.bytes());

    var flow = try yaml.Edit.init(gpa, "m: {\n  a: 1, # a\n  ? b # b\n  }\n", .{});
    defer flow.deinit();
    try flow.set("/m/c", @as(u8, 3));
    try std.testing.expectEqualStrings("m: {\n  a: 1, # a\n  ? b, # b\n  c: 3\n  }\n", flow.bytes());
    try flow.remove("/m/b");
    try std.testing.expectEqualStrings("m: {\n  a: 1, # a\n  c: 3\n  }\n", flow.bytes());
}

test "an entry after a comment that ends the only line of a list goes below it, under the first" {
    var jsonc = try json.jsonc.Edit.init(gpa, "{\"l\": [1 // one\n]}", .{});
    defer jsonc.deinit();
    try jsonc.set("/l/-", @as(u8, 2));
    try std.testing.expectEqualStrings("{\"l\": [1, // one\n       2\n]}", jsonc.bytes());
    var tables = try toml.Edit.init(gpa, "l = [1 # one\n]\n", .{});
    defer tables.deinit();
    try tables.set("/l/-", @as(u8, 2));
    try std.testing.expectEqualStrings("l = [1, # one\n     2\n]\n", tables.bytes());
    var flow = try yaml.Edit.init(gpa, "l: [1 # one\r ]\r", .{});
    defer flow.deinit();
    try flow.set("/l/-", @as(u8, 2));
    try std.testing.expectEqualStrings("l: [1, # one\r    2\r ]\r", flow.bytes());
}

test "TOML: a key under a dotted table takes the prefix of one written beside it, not of one inside a value" {
    const cases = [_][2][]const u8{
        .{ "a.b = { c = 1 }\n", "a.b = { c = 1 }\na.d = 2\n" },
        .{ "a.b = [1, { c = 1 }]\n", "a.b = [1, { c = 1 }]\na.d = 2\n" },
        .{ "[package]\nname = \"x\"\na.docs = { all = true } # docs\n", "[package]\nname = \"x\"\na.docs = { all = true } # docs\na.d = 2\n" },
    };
    for (cases, [_][]const u8{ "/a/d", "/a/d", "/package/a/d" }) |case, path| {
        var e = try toml.Edit.init(gpa, case[0], .{});
        defer e.deinit();
        try e.set(path, @as(u8, 2));
        try std.testing.expectEqualStrings(case[1], e.bytes());
    }
    // The table a removal leaves empty is made again so.
    var e = try toml.Edit.init(gpa, "a.b.c = 1\na.x = { k = 1 }\n", .{});
    defer e.deinit();
    try e.remove("/a/b/c");
    try std.testing.expectEqualStrings("a.x = { k = 1 }\na.b = {}\n", e.bytes());
}

test "an edit holds what it reads to the limits it is given, as a parse is" {
    const small: core.Limits = .{ .allocation_bytes = .fromRaw(64) };
    try std.testing.expectError(error.AllocationLimit, toml.Edit.init(gpa, "a = [1, 2, 3, 4]", .{ .limits = small }));
    try std.testing.expectError(error.AllocationLimit, yaml.Edit.init(gpa, "a: [1, 2, 3, 4]", .{ .limits = small }));
    const few: core.Limits = .{ .items = 4 };
    try std.testing.expectError(error.ItemLimit, toml.Edit.init(gpa, "a = [1, 2, 3, 4]", .{ .limits = few }));
    try std.testing.expectError(error.ItemLimit, yaml.Edit.init(gpa, "a: [1, 2, 3, 4]", .{ .limits = few }));
    try std.testing.expectError(error.ItemLimit, json.jsonc.Edit.init(gpa, "{\"a\": [1, 2, 3, 4]}", .{ .limits = few }));

    // JSONC's is read with nothing held, and a container's members held to make a change.
    var e = try json.jsonc.Edit.init(gpa, "[1, 2, 3, 4, 5, 6, 7, 8]", .{ .limits = small });
    defer e.deinit();
    try std.testing.expectError(error.AllocationLimit, e.set("/0", @as(u8, 9)));
    try std.testing.expectEqualStrings("[1, 2, 3, 4, 5, 6, 7, 8]", e.bytes());
}

test "YAML: a byte-order mark takes no column" {
    const mark = "\u{FEFF}";
    var list = try yaml.Edit.init(gpa, mark ++ "- a\n", .{});
    defer list.deinit();
    try list.insert("/-", @as([]const u8, "b"));
    try std.testing.expectEqualStrings(mark ++ "- a\n- b\n", list.bytes());
    try list.insert("/0", @as([]const u8, "c"));
    try std.testing.expectEqualStrings(mark ++ "- c\n- a\n- b\n", list.bytes());
    try list.remove("/0");
    try std.testing.expectEqualStrings(mark ++ "- a\n- b\n", list.bytes());

    var map = try yaml.Edit.init(gpa, mark ++ "a: |\n  x\n", .{});
    defer map.deinit();
    try map.set("/b", @as(u8, 2));
    try std.testing.expectEqualStrings(mark ++ "a: |\n  x\nb: 2\n", map.bytes());
    try map.set("/a", .{ .c = @as(u8, 1) });
    try std.testing.expectEqualStrings(mark ++ "a:\n  c: 1\nb: 2\n", map.bytes());
}

test "TOML: keys of a dotted table inside braces go between them" {
    var beside = try toml.Edit.init(gpa, "x = { a.b = 1 }\n", .{});
    defer beside.deinit();
    try beside.set("/x/c", @as(u8, 2));
    try std.testing.expectEqualStrings("x = { a.b = 1, c = 2 }\n", beside.bytes());
    try beside.set("/x/a/c", @as(u8, 3));
    try std.testing.expectEqualStrings("x = { a.b = 1, c = 2, a.c = 3 }\n", beside.bytes());

    var emptied = try toml.Edit.init(gpa, "x = { c.d = 1, a.b = 2 }\n", .{});
    defer emptied.deinit();
    try emptied.remove("/x/a/b");
    try std.testing.expectEqualStrings("x = { c.d = 1, a = {} }\n", emptied.bytes());
}

test "TOML: a key under a value that is no table is a path to nothing" {
    var e = try toml.Edit.init(gpa, "a = 1\nb = \"s\"\nc = [1]\n", .{});
    defer e.deinit();
    for ([_][]const u8{ "/a/b", "/b/b", "/c/b", "/c/0/b" }) |path| try std.testing.expectError(error.PathNotFound, e.set(path, @as(u8, 2)));
}

test "YAML: the root of a document with nothing written in it is set on a line of its own" {
    const cases = [_][2][]const u8{
        .{ "---", "---\n5\n" },
        .{ "---\n...\n", "---\n5\n...\n" },
        .{ "---\n# note", "---\n# note\n5\n" },
        .{ "--- # note\n", "--- # note\n5\n" },
    };
    for (cases) |case| {
        var e = try yaml.Edit.init(gpa, case[0], .{});
        defer e.deinit();
        try e.set("", @as(u8, 5));
        try std.testing.expectEqualStrings(case[1], e.bytes());
    }
}

test "YAML: a root that is indented is set at its column" {
    const Pair = struct { a: u16, b: u16 };
    const Nested = struct { a: struct { b: u16 } };
    for ([_][]const u8{ "foo\n", "  foo\n", "  a: 1\n  b: 2\n", "---\n  - 1\n  - 2\n", "# note\n   {a: 1}\n" }) |input| {
        inline for (.{ Pair{ .a = 3, .b = 4 }, Nested{ .a = .{ .b = 5 } }, [1][2]u16{.{ 6, 7 }} }) |value| {
            errdefer std.debug.print("{s}\n", .{input});
            var e = try yaml.Edit.init(gpa, input, .{});
            defer e.deinit();
            try e.set("", value);
            var back = try yaml.parse(@TypeOf(value), gpa, e.bytes(), .{});
            defer back.deinit();
            try std.testing.expectEqualDeep(value, back.value);
        }
    }
    var e = try yaml.Edit.init(gpa, "# note\n  foo # end\n", .{});
    defer e.deinit();
    try e.set("", Pair{ .a = 1, .b = 2 });
    try std.testing.expectEqualStrings("# note\n  a: 1\n  b: 2 # end\n", e.bytes());
    try e.set("", Nested{ .a = .{ .b = 1 } });
    try std.testing.expectEqualStrings("# note\n  a:\n    b: 1 # end\n", e.bytes());
}

test "YAML: a value given to a `?` with no key keeps it the mark of one" {
    var e = try yaml.Edit.init(gpa, "{a: 1, ? }\n", .{});
    defer e.deinit();
    try e.set("/", @as(u8, 5));
    try std.testing.expectEqualStrings("{a: 1, ? : 5 }\n", e.bytes());
}

test "YAML: a value given to a key that ends with a tag's, an anchor's or an alias's name is no part of the name" {
    const cases = [_][3][]const u8{
        .{ "{a: 1, ? !}\n", "/", "{a: 1, ? ! : 5}\n" },
        .{ "{a: 1, ? !!str }\n", "/", "{a: 1, ? !!str : 5 }\n" },
        .{ "{!, b: 1}\n", "/", "{! : 5, b: 1}\n" },
        .{ "{&x , b: 1}\n", "/", "{&x : 5 , b: 1}\n" },
        .{ "{&x a: 1, c: {*x , d: 2}}\n", "/c/a", "{&x a: 1, c: {*x : 5 , d: 2}}\n" },
        // A key's own text takes the colon right after it.
        .{ "{!!str a, b: 1}\n", "/a", "{!!str a: 5, b: 1}\n" },
        .{ "{! '', b: 1}\n", "/", "{! '': 5, b: 1}\n" },
    };
    for (cases) |case| {
        var e = try yaml.Edit.init(gpa, case[0], .{});
        defer e.deinit();
        errdefer std.debug.print("{s} on:\n{s}\n", .{ case[1], case[0] });
        try e.set(case[1], @as(u8, 5));
        try std.testing.expectEqualStrings(case[2], e.bytes());
        // Read again, it is the value of that key.
        var again = try yaml.Edit.init(gpa, e.bytes(), .{});
        defer again.deinit();
        try again.set(case[1], @as(u8, 6));
        const want = try std.mem.replaceOwned(u8, gpa, case[2], "5", "6");
        defer gpa.free(want);
        try std.testing.expectEqualStrings(want, again.bytes());
    }
}

/// `change` made by an editor of `format` to `before` gives `after`, or fails
/// with it, the text as it was.
fn lineEdit(comptime format: type, options: format.EditOptions, before: []const u8, pointer: []const u8, value: anytype, after: anyerror![]const u8) !void {
    errdefer std.debug.print("{s} in:\n{s}\n", .{ pointer, before });
    var e: format.Edit = try .init(gpa, before, options);
    defer e.deinit();
    const outcome = if (@TypeOf(value) == @TypeOf(.remove)) e.remove(pointer) else e.set(pointer, value);
    if (after) |expected| {
        try outcome;
        try std.testing.expectEqualStrings(expected, e.bytes());
    } else |expected| {
        try std.testing.expectError(expected, outcome);
        try std.testing.expectEqualStrings(before, e.bytes());
    }
}

test "INI: values set, keys and sections added and removed, comments kept" {
    const text =
        \\# the service's settings
        \\name = relay
        \\
        \\; where it listens
        \\[server]
        \\# the port
        \\port=8080
        \\hosts = one,
        \\    two
        \\
        \\; what it writes
        \\[log]
        \\level : info
        \\
    ;
    var e: ini.Edit = try .init(gpa, text, .{});
    defer e.deinit();
    try e.set("/server/port", @as(u16, 9090));
    try e.set("/server/hosts", "three");
    try e.set("/server/tls", true);
    try e.set("/log/level", "one\ntwo");
    try e.set("/version", @as(u8, 2));
    try e.set("/limits", .{ .open = @as(u16, 512), .idle = "30s" });
    try std.testing.expectEqualStrings(
        \\# the service's settings
        \\name = relay
        \\version = 2
        \\
        \\; where it listens
        \\[server]
        \\# the port
        \\port=9090
        \\hosts = three
        \\tls = true
        \\
        \\; what it writes
        \\[log]
        \\level : one
        \\
    ++ "\ttwo\n\n[limits]\nopen = 512\nidle = 30s\n", e.bytes());
    try e.remove("/server/hosts");
    try e.remove("/log");
    try e.remove("/name");
    try e.set("/limits", .{ .idle = "1m" });
    try std.testing.expectEqualStrings(
        \\# the service's settings
        \\version = 2
        \\
        \\; where it listens
        \\[server]
        \\# the port
        \\port=9090
        \\tls = true
        \\
        \\; what it writes
        \\[limits]
        \\idle = 1m
        \\
    , e.bytes());
}
test "INI: an edit goes where the document's layout has it" {
    const s = ini;
    try lineEdit(s, .{}, "", "/a", "1", "a = 1\n");
    try lineEdit(s, .{}, "", "/a", .{ .b = "1" }, "[a]\nb = 1\n");
    try lineEdit(s, .{}, "\u{feff}", "/a", .{ .b = "1" }, "\u{feff}[a]\nb = 1\n");
    // The first key before any section stands above the first one's comments.
    try lineEdit(s, .{}, "# file\n\n# about a\n[a]\n", "/k", "v", "# file\n\nk = v\n\n# about a\n[a]\n");
    try lineEdit(s, .{}, "# file\n", "/k", "v", "# file\nk = v\n");
    // No line end at the text's: one is given.
    try lineEdit(s, .{}, "a = 1", "/b", "2", "a = 1\nb = 2\n");
    try lineEdit(s, .{}, "[a]", "/a/k", "v", "[a]\nk = v\n");
    try lineEdit(s, .{}, "[a]\nk = v", "/b", .{ .k = "w" }, "[a]\nk = v\n\n[b]\nk = w\n");
    // The text's own line break.
    try lineEdit(s, .{}, "[a]\r\nk = v\r\n", "/a/l", "1\n2", "[a]\r\nk = v\r\nl = 1\r\n\t2\r\n");
    // A key is indented as its section's others are, a value's lines deeper than it.
    try lineEdit(s, .{}, "[a]\n    k = v\n", "/a/l", "w", "[a]\n    k = v\n    l = w\n");
    try lineEdit(s, .{}, "[a]\n    k = v\n", "/a/k", "1\n2", "[a]\n    k = 1\n    \t2\n");
    // A header indented under an empty section would go on with a key above it.
    try lineEdit(s, .{}, "[a]\n  [b]\n", "/a/k", "v", "[a]\n  k = v\n  [b]\n");
    // Whether white space stands around the delimiter is the text's to say.
    try lineEdit(s, .{}, "a=\nb =\nc:1\n", "/a", "1", "a=1\nb =\nc:1\n");
    try lineEdit(s, .{}, "a=\nb =\nc:1\n", "/b", "1", "a=\nb = 1\nc:1\n");
    try lineEdit(s, .{}, "a=\nb =\nc:1\n", "/c", "", "a=\nb =\nc:\n");
    // A section emptied, and one filled again.
    try lineEdit(s, .{}, "[a]\nk = 1\n# note\n\n[b]\n", "/a", struct {}{}, "[a]\n# note\n\n[b]\n");
    // A key that becomes a section, and a section that becomes a key.
    try lineEdit(s, .{}, "a = 1\nb = 2\n", "/a", .{ .c = "3" }, "b = 2\n\n[a]\nc = 3\n");
    try lineEdit(s, .{}, "b = 2\n\n[a]\nc = 3\n", "/a", "1", "b = 2\na = 1\n\n");
    // A name with a `/`.
    try lineEdit(s, .{}, "[a/b]\nk = 1\n", "/a~1b/k", "2", "[a/b]\nk = 2\n");
}
test "INI: an edit is written in the document's dialect" {
    const notes: ini.EditOptions = .{ .dialect = .{ .inline_comment_prefixes = &.{";"}, .keys_without_values = true } };
    try lineEdit(ini, notes, "a = 1 ; one\n", "/a", "2", "a = 2 ; one\n");
    try lineEdit(ini, notes, "a = 1 ; one\n", "/a", "", "a = ; one\n");
    try lineEdit(ini, notes, "a = ; one\n", "/a", "2", "a = 2 ; one\n");
    try lineEdit(ini, notes, "a = 1 ; one\n", "/a", ";2", "a =;2 ; one\n");
    try lineEdit(ini, notes, "a = 1 ; one\n", "/a", @as(?u8, null), "a ; one\n");
    try lineEdit(ini, notes, "a ; one\n", "/a", "1", "a = 1 ; one\n");
    try lineEdit(ini, notes, "", "/a", @as(?u8, null), "a\n");
    // A null is no key where the dialect has none without a value.
    try lineEdit(ini, .{}, "a = 1\nb = 2\n", "/a", @as(?u8, null), "b = 2\n");
    try lineEdit(ini, .{}, "b = 2\n", "/a", @as(?u8, null), "b = 2\n");
    const basic: ini.EditOptions = .{ .dialect = .{ .interpolation = .basic, .default_section = "DEFAULT" } };
    try lineEdit(ini, basic, "[a]\nk = 1\n", "/a/k", "5%", "[a]\nk = 5%%\n");
    // What another value refers to is not taken away, nor made to name itself.
    try lineEdit(ini, basic, "[a]\nk = 1\nl = %(k)s\n", "/a/k", .remove, error.SyntaxError);
    try lineEdit(ini, basic, "[DEFAULT]\nk = 0\n[a]\nk = 1\nl = %(k)s\n", "/a/k", .remove, "[DEFAULT]\nk = 0\n[a]\nl = %(k)s\n");
    // The default section is every section's, and no member.
    try lineEdit(ini, basic, "[DEFAULT]\nk = 0\n[a]\n", "/a/k", "1", "[DEFAULT]\nk = 0\n[a]\nk = 1\n");
    try lineEdit(ini, basic, "[DEFAULT]\nk = 0\n[a]\n", "/a/k", .remove, error.PathNotFound);
    try lineEdit(ini, basic, "[DEFAULT]\nk = 0\n[a]\n", "/DEFAULT/k", "1", error.PathNotFound);
    try lineEdit(ini, basic, "[a]\n", "/DEFAULT", .{ .k = "1" }, error.UnsupportedValue);
    try lineEdit(ini, .{}, "[DEFAULT]\nk = 0\n[a]\n", "/DEFAULT/k", "1", "[DEFAULT]\nk = 1\n[a]\n");
}
test "INI: an edit refused leaves the text" {
    const text = "a = 1\n[s]\nk = v\n";
    try lineEdit(ini, .{}, text, "/t/k", "1", error.PathNotFound);
    try lineEdit(ini, .{}, text, "/a/k", "1", error.PathNotFound);
    try lineEdit(ini, .{}, text, "/s/k/x", "1", error.PathNotFound);
    try lineEdit(ini, .{}, text, "", "1", error.PathNotFound);
    try lineEdit(ini, .{}, text, "/b", .remove, error.PathNotFound);
    try lineEdit(ini, .{}, text, "b", "1", error.InvalidPointer);
    try lineEdit(ini, .{}, text, "/s/k", .{ .x = "1" }, error.UnsupportedValue);
    try lineEdit(ini, .{}, text, "/s/K", "1", error.UnsupportedValue);
    try lineEdit(ini, .{}, text, "/s/k", " v", error.UnsupportedValue);
    try lineEdit(ini, .{}, text, "/s/k", [2]u16{ 1, 2 }, error.UnsupportedValue);
    try lineEdit(ini, .{}, text, "/#k", "1", error.UnsupportedValue);
    try std.testing.expectError(error.DuplicateField, ini.Edit.init(gpa, "a = 1\na = 2\n", .{}));
    try std.testing.expectError(error.InputLimit, ini.Edit.init(gpa, text, .{ .limits = .{ .input_bytes = .fromRaw(4) } }));
}

test ".env: values set, keys added and removed, comments kept" {
    var e: dotenv.Edit = try .init(gpa,
        \\# where it listens
        \\export HOST=localhost # not in production
        \\PORT = 8080
        \\MOTD="hello
        \\there" # shown first
        \\DEBUG
        \\# the end
        \\
    , .{});
    defer e.deinit();
    try e.set("/HOST", "example.org");
    try e.set("/PORT", @as(u16, 9090));
    try e.set("/MOTD", "it's $5");
    try e.set("/DEBUG", true);
    try e.set("/TOKEN", "a b");
    try std.testing.expectEqualStrings(
        \\# where it listens
        \\export HOST=example.org # not in production
        \\PORT = 9090
        \\MOTD='it\'s $5' # shown first
        \\DEBUG=true
        \\TOKEN=a b
        \\# the end
        \\
    , e.bytes());
    try e.remove("/MOTD");
    try e.remove("/HOST");
    try e.set("/DEBUG", @as(?bool, null));
    try std.testing.expectEqualStrings("# where it listens\nPORT = 9090\nDEBUG\nTOKEN=a b\n# the end\n", e.bytes());
}
test ".env: a value set keeps its comment one, and is none itself" {
    try lineEdit(dotenv, .{}, "A='x'# note\n", "/A", "y", "A=y # note\n");
    try lineEdit(dotenv, .{}, "A= # note\n", "/A", "y", "A= y # note\n");
    try lineEdit(dotenv, .{}, "A# note\n", "/A", "y", "A=y # note\n");
    try lineEdit(dotenv, .{}, "A = x # note\n", "/A", "", "A =  # note\n");
    try lineEdit(dotenv, .{}, "A = x # note\n", "/A", @as(?u8, null), "A # note\n");
    try lineEdit(dotenv, .{}, "'a b' = x\n", "/a b", "y", "'a b' = y\n");
    var e: dotenv.Edit = try .init(gpa, "A = x # note\n", .{});
    defer e.deinit();
    try e.set("/A", "#1");
    var read = try dotenv.parse(struct { A: []const u8 }, gpa, e.bytes(), .{});
    defer read.deinit();
    try std.testing.expectEqualStrings("#1", read.value.A);
    try std.testing.expect(std.mem.endsWith(u8, e.bytes(), " # note\n"));
}
test ".env: an edit goes where the file's layout has it, or is refused" {
    try lineEdit(dotenv, .{}, "", "/A", "1", "A=1\n");
    try lineEdit(dotenv, .{}, "# only a note", "/A", "1", "# only a note\nA=1\n");
    try lineEdit(dotenv, .{}, "A=1", "/B", "2", "A=1\nB=2\n");
    try lineEdit(dotenv, .{}, "A=1\r\nC=3\r\n", "/B", "2", "A=1\r\nC=3\r\nB=2\r\n");
    try lineEdit(dotenv, .{}, "\u{feff}A=1\nB=2\n", "/A", .remove, "\u{feff}B=2\n");
    // Without its `=`, `export` before white space is no key.
    try lineEdit(dotenv, .{}, "export=1 # x\n", "/export", @as(?u8, null), error.UnsupportedValue);
    try lineEdit(dotenv, .{}, "A=1\n", "/B", .remove, error.PathNotFound);
    try lineEdit(dotenv, .{}, "A=1\n", "/A/b", "1", error.PathNotFound);
    try lineEdit(dotenv, .{}, "A=1\n", "", "1", error.PathNotFound);
    try lineEdit(dotenv, .{}, "A=1\n", "/", "1", error.UnsupportedValue);
    try lineEdit(dotenv, .{}, "A=1\n", "/A", .{ .b = "1" }, error.UnsupportedValue);
    try std.testing.expectError(error.DuplicateField, dotenv.Edit.init(gpa, "A=1\nA=2\n", .{}));
}
