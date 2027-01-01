//! Editing held to each format's suite: in every valid document of
//! toml-test (1.1.0), yaml-test-suite and JSONTestSuite (and the
//! yaml-test-suite's JSON, as JSONC), each leaf set to 7 reads back as the
//! document's value with that leaf 7, each member removed as the value
//! without it, and a key or an entry added to each collection as the value
//! with it, every byte that was there but white space still there in its
//! order; and the text a set changes holds no comment line, so the
//! comments around a value stay (a quoted or block scalar replaced may
//! hold lines like comments, and is not held to this). In YAML a value an alias repeats changes
//! where the alias is too, and a node replaced takes its anchor: there an
//! edit may be refused, and what it makes is held only to reading back.
//! In TOML each member is set to a table too, whatever sections it was made
//! of, and an edit that is refused leaves the text as it was. INI and .env,
//! which have no suite of documents, are held to it over documents mutated
//! from examples, INI's in three dialects, and python-dotenv's own tests.
const std = @import("std");
const json = @import("../json.zig");
const toml = @import("../toml.zig");
const yaml = @import("../yaml.zig");
const ini = @import("../ini.zig");
const dotenv = @import("../dotenv.zig");
const toml_suite = @import("toml_suite.zig");
const yaml_suite = @import("yaml_suite.zig");
const json_suite = @import("json_suite.zig");
const dotenv_suite = @import("dotenv_suite.zig");
const shakedown = @import("shakedown");

const gpa = std.testing.allocator;
/// Paths tried in one document, of each kind.
const per_document = 64;

/// Paths into and changes to values of type `V`, whose sequences are its
/// `seq` arm and mappings its `map` arm.
fn Model(comptime V: type, comptime seq: []const u8, comptime map: []const u8) type {
    return struct {
        const Tag = std.meta.Tag(V);
        const Entry = @typeInfo(@FieldType(V, map)).pointer.child;

        fn isSeq(v: V) bool {
            return std.meta.activeTag(v) == @field(Tag, seq);
        }
        fn isMap(v: V) bool {
            return std.meta.activeTag(v) == @field(Tag, map);
        }
        fn keyText(e: Entry) ?[]const u8 {
            if (@TypeOf(e.key) == []const u8) return e.key;
            return switch (e.key) {
                .string => |s| s,
                else => null,
            };
        }
        /// Whether a pointer token names entry `e` of `entries` alone: its
        /// key is a string no other key is spelled as.
        fn addressable(entries: []const Entry, e: Entry) bool {
            const k = keyText(e) orelse return false;
            var seen: usize = 0;
            for (entries) |other| {
                const o = keyText(other) orelse return false;
                if (std.mem.eql(u8, o, k)) seen += 1;
            }
            return seen == 1;
        }
        /// Every path to a leaf, and to a member of a collection.
        fn paths(a: std.mem.Allocator, v: V, prefix: []const u8, leaves: *std.ArrayList([]const u8), members: *std.ArrayList([]const u8)) !void {
            if (isSeq(v)) {
                for (@field(v, seq), 0..) |x, i| {
                    var buffer: [24]u8 = undefined;
                    const p = try std.mem.concat(a, u8, &.{ prefix, "/", try std.mem.print(&buffer, "{d}", .{i}) });
                    try members.append(a, p);
                    try paths(a, x, p, leaves, members);
                }
            } else if (isMap(v)) {
                const entries = @field(v, map);
                for (entries) |e| {
                    if (!addressable(entries, e)) continue;
                    const p = try std.mem.concat(a, u8, &.{ prefix, "/", try escape(a, keyText(e).?) });
                    try members.append(a, p);
                    try paths(a, @field(e, "value"), p, leaves, members);
                }
            } else try leaves.append(a, prefix);
        }
        /// Every path to a collection, `v`'s own the first.
        fn collections(a: std.mem.Allocator, v: V, prefix: []const u8, list: *std.ArrayList([]const u8)) !void {
            if (isSeq(v)) {
                try list.append(a, prefix);
                for (@field(v, seq), 0..) |x, i| {
                    var buffer: [24]u8 = undefined;
                    try collections(a, x, try std.mem.concat(a, u8, &.{ prefix, "/", try std.mem.print(&buffer, "{d}", .{i}) }), list);
                }
            } else if (isMap(v)) {
                try list.append(a, prefix);
                const entries = @field(v, map);
                for (entries) |e| {
                    if (!addressable(entries, e)) continue;
                    try collections(a, @field(e, "value"), try std.mem.concat(a, u8, &.{ prefix, "/", try escape(a, keyText(e).?) }), list);
                }
            }
        }
        /// The value at `tokens` in `v`.
        fn reached(v: V, tokens: []const []const u8) !V {
            if (tokens.len == 0) return v;
            if (isSeq(v)) return reached(@field(v, seq)[try std.fmt.parseInt(usize, tokens[0], 10)], tokens[1..]);
            for (@field(v, map)) |e| {
                if (keyText(e)) |text| if (std.mem.eql(u8, text, tokens[0])) return reached(@field(e, "value"), tokens[1..]);
            }
            return error.TestUnexpectedResult;
        }
        /// `v` with the value at `tokens` made `new`, or taken out for null.
        fn changed(a: std.mem.Allocator, v: V, tokens: []const []const u8, new: ?V) !V {
            if (tokens.len == 0) return new.?;
            if (isSeq(v)) {
                const items = @field(v, seq);
                const i = try std.fmt.parseInt(usize, tokens[0], 10);
                if (tokens.len == 1 and new == null) return @unionInit(V, seq, try std.mem.concat(a, V, &.{ items[0..i], items[i + 1 ..] }));
                const copy = try a.dupe(V, items);
                copy[i] = try changed(a, items[i], tokens[1..], new);
                return @unionInit(V, seq, copy);
            }
            const entries = @field(v, map);
            const i = for (entries, 0..) |e, k| {
                if (keyText(e)) |text| if (std.mem.eql(u8, text, tokens[0])) break k;
            } else return error.TestUnexpectedResult;
            if (tokens.len == 1 and new == null) return @unionInit(V, map, try std.mem.concat(a, Entry, &.{ entries[0..i], entries[i + 1 ..] }));
            const copy = try a.dupe(Entry, entries);
            @field(copy[i], "value") = try changed(a, @field(entries[i], "value"), tokens[1..], new);
            return @unionInit(V, map, copy);
        }
    };
}

/// The value `x` is the value `y` is: floats by value, NaN as NaN.
fn eql(x: anytype, y: @TypeOf(x)) bool {
    const T = @TypeOf(x);
    switch (@typeInfo(T)) {
        .@"union" => {
            if (std.meta.activeTag(x) != std.meta.activeTag(y)) return false;
            switch (x) {
                inline else => |payload, tag| return eql(payload, @field(y, @tagName(tag))),
            }
        },
        .@"struct" => |s| {
            inline for (s.field_names) |f| if (!eql(@field(x, f), @field(y, f))) return false;
            return true;
        },
        .pointer => |p| {
            if (p.size != .slice) return eql(x.*, y.*);
            if (x.len != y.len) return false;
            if (comptime @typeInfo(p.child) == .@"struct" and @hasField(p.child, "key")) {
                // A mapping's entries, in any order: a re-made TOML table
                // goes at its parent's end.
                for (x) |a| {
                    for (y) |b| {
                        if (eql(a.key, b.key)) {
                            if (!eql(a.value, b.value)) return false;
                            break;
                        }
                    } else return false;
                }
                return true;
            }
            for (x, y) |a, b| if (!eql(a, b)) return false;
            return true;
        },
        .float => return x == y or (std.math.isNan(x) and std.math.isNan(y)),
        .void => return true,
        else => return x == y,
    }
}

fn escape(a: std.mem.Allocator, key: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (key) |b| switch (b) {
        '~' => try out.appendSlice(a, "~0"),
        '/' => try out.appendSlice(a, "~1"),
        else => try out.append(a, b),
    };
    return out.items;
}
fn tokensOf(a: std.mem.Allocator, pointer: []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    if (pointer.len == 0) return list.items;
    var parts = std.mem.splitScalar(u8, pointer[1..], '/');
    while (parts.next()) |part| {
        const out = try a.alloc(u8, part.len);
        var n: usize = 0;
        var i: usize = 0;
        while (i < part.len) : (n += 1) {
            if (part[i] == '~') {
                out[n] = if (part[i + 1] == '0') '~' else '/';
                i += 2;
            } else {
                out[n] = part[i];
                i += 1;
            }
        }
        try list.append(a, out[0..n]);
    }
    return list.items;
}

/// Whether the bytes a change replaced in `before` hold a line that is a
/// comment: none where they hold a quoted or block scalar.
fn commentChanged(before: []const u8, after: []const u8, marker: []const u8) bool {
    if (marker.len == 0) return false;
    var p: usize = 0;
    while (p < before.len and p < after.len and before[p] == after[p]) p += 1;
    var q: usize = 0;
    while (q < before.len - p and q < after.len - p and before[before.len - 1 - q] == after[after.len - 1 - q]) q += 1;
    const region = before[p .. before.len - q];
    // A quoted or block scalar may hold a line like a comment.
    if (std.mem.findAny(u8, region, "\"'|>") != null) return false;
    var lines = std.mem.splitScalar(u8, region, '\n');
    _ = lines.next(); // The first is the changed value's own line.
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " \t"), marker)) return true;
    }
    return false;
}

const Tally = struct { documents: usize = 0, sets: usize = 0, removes: usize = 0, adds: usize = 0, refused: usize = 0, failures: usize = 0 };

/// The property over one document of format `F`. An edit refused leaves
/// the text as it was.
fn property(comptime F: type, name: []const u8, text: []const u8, tally: *Tally) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const old = F.read(a, text) catch return;
    var editor = F.Edit.init(gpa, text, .{}) catch |err| {
        std.log.err("{s}: {s} not edited: {t}", .{ F.name, name, err });
        tally.failures += 1;
        return;
    };
    editor.deinit();
    tally.documents += 1;
    var leaves: std.ArrayList([]const u8) = .empty;
    var members: std.ArrayList([]const u8) = .empty;
    try F.M.paths(a, old, "", &leaves, &members);
    const aliases = F.aliases(text);
    for (leaves.items[0..@min(leaves.items.len, per_document)]) |path| {
        var e = try F.Edit.init(gpa, text, .{});
        defer e.deinit();
        e.set(path, @as(u8, 7)) catch |err| {
            if (!std.mem.eql(u8, e.bytes(), text)) {
                std.log.err("{s}: {s} set {s}: refused ({t}), the text changed", .{ F.name, name, path, err });
                tally.failures += 1;
                continue;
            }
            if (aliases and (err == error.SyntaxError or err == error.PathNotFound)) {
                tally.refused += 1;
                continue;
            }
            std.log.err("{s}: {s} set {s}: {t}", .{ F.name, name, path, err });
            tally.failures += 1;
            continue;
        };
        tally.sets += 1;
        const now = F.read(a, e.bytes()) catch |err| {
            std.log.err("{s}: {s} set {s}: reads back {t}:\n{s}", .{ F.name, name, path, err, e.bytes() });
            tally.failures += 1;
            continue;
        };
        if (aliases) continue;
        const expected = try F.M.changed(a, old, try tokensOf(a, path), F.seven);
        if (!eql(expected, now) or commentChanged(text, e.bytes(), F.comment)) {
            std.log.err("{s}: {s} set {s}:\n{s}\n---\n{s}", .{ F.name, name, path, text, e.bytes() });
            tally.failures += 1;
        }
    }
    for (members.items[0..@min(members.items.len, per_document)]) |path| {
        var e = try F.Edit.init(gpa, text, .{});
        defer e.deinit();
        e.remove(path) catch |err| {
            if (!std.mem.eql(u8, e.bytes(), text)) {
                std.log.err("{s}: {s} remove {s}: refused ({t}), the text changed", .{ F.name, name, path, err });
                tally.failures += 1;
                continue;
            }
            if (aliases and (err == error.SyntaxError or err == error.PathNotFound)) {
                tally.refused += 1;
                continue;
            }
            std.log.err("{s}: {s} remove {s}: {t}", .{ F.name, name, path, err });
            tally.failures += 1;
            continue;
        };
        tally.removes += 1;
        const now = F.read(a, e.bytes()) catch |err| {
            std.log.err("{s}: {s} remove {s}: reads back {t}:\n{s}", .{ F.name, name, path, err, e.bytes() });
            tally.failures += 1;
            continue;
        };
        if (aliases) continue;
        const expected = try F.M.changed(a, old, try tokensOf(a, path), null);
        if (!eql(expected, now)) {
            std.log.err("{s}: {s} remove {s}:\n{s}\n---\n{s}", .{ F.name, name, path, text, e.bytes() });
            tally.failures += 1;
        }
    }
}

/// An addition to each collection of one document: a new key set in a
/// mapping, an entry appended to a sequence and one put before its first,
/// read back as the value with it there and every other as it was.
fn additions(comptime F: type, name: []const u8, text: []const u8, tally: *Tally) !void {
    // What an alias repeats changes where the alias is too.
    if (F.aliases(text)) return;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const old = F.read(a, text) catch return;
    var list: std.ArrayList([]const u8) = .empty;
    try F.M.collections(a, old, "", &list);
    for (list.items[0..@min(list.items.len, per_document)]) |path| {
        const tokens = try tokensOf(a, path);
        const collection = try F.M.reached(old, tokens);
        const V = @TypeOf(old);
        if (F.M.isSeq(collection)) {
            const items = @field(collection, F.list);
            const last = @unionInit(V, F.list, try std.mem.concat(a, V, &.{ items, &.{F.seven} }));
            try addition(F, a, name, text, try std.mem.concat(a, u8, &.{ path, "/-" }), try F.M.changed(a, old, tokens, last), tally);
            const first = @unionInit(V, F.list, try std.mem.concat(a, V, &.{ &.{F.seven}, items }));
            try addition(F, a, name, text, try std.mem.concat(a, u8, &.{ path, "/0" }), try F.M.changed(a, old, tokens, first), tally);
        } else {
            const more = @unionInit(V, F.map, try std.mem.concat(a, F.M.Entry, &.{ @field(collection, F.map), &.{.{ .key = F.new_key, .value = F.seven }} }));
            try addition(F, a, name, text, try std.mem.concat(a, u8, &.{ path, "/a new key" }), try F.M.changed(a, old, tokens, more), tally);
        }
    }
}
/// 7 put into `text` at `path`, which then reads as `expected`.
fn addition(comptime F: type, a: std.mem.Allocator, name: []const u8, text: []const u8, path: []const u8, expected: anytype, tally: *Tally) !void {
    var e = try F.Edit.init(gpa, text, .{});
    defer e.deinit();
    (if (@hasDecl(F.Edit, "insert")) e.insert(path, @as(u8, 7)) else e.set(path, @as(u8, 7))) catch |err| {
        // An array of tables takes tables alone.
        if (F == Toml and err == error.UnsupportedValue and std.mem.eql(u8, e.bytes(), text)) {
            tally.refused += 1;
            return;
        }
        std.log.err("{s}: {s} add {s}: {t}:\n{s}", .{ F.name, name, path, err, text });
        tally.failures += 1;
        return;
    };
    tally.adds += 1;
    const now = F.read(a, e.bytes()) catch |err| {
        std.log.err("{s}: {s} add {s}: reads back {t}:\n{s}", .{ F.name, name, path, err, e.bytes() });
        tally.failures += 1;
        return;
    };
    if (!eql(expected, now) or !holds(e.bytes(), text)) {
        std.log.err("{s}: {s} add {s}:\n{s}\n---\n{s}", .{ F.name, name, path, text, e.bytes() });
        tally.failures += 1;
    }
}
/// Whether `after` has every byte of `before` but white space, in its order.
fn holds(after: []const u8, before: []const u8) bool {
    var i: usize = 0;
    for (before) |b| {
        if (std.ascii.isWhitespace(b)) continue;
        i = (std.mem.findScalarPos(u8, after, i, b) orelse return false) + 1;
    }
    return true;
}

const Toml = struct {
    const name = "TOML";
    const Edit = toml.Edit;
    const M = Model(toml.Value, "array", "table");
    const list = "array";
    const map = "table";
    const new_key = "a new key";
    const seven: toml.Value = .{ .integer = 7 };
    const comment = "#";
    fn read(a: std.mem.Allocator, text: []const u8) !toml.Value {
        return toml.parseLeaky(toml.Value, a, text, .{});
    }
    fn aliases(_: []const u8) bool {
        return false;
    }
    const examples = [_][]const u8{
        "# top\na = 1 # one\nb.c = [1, 2] # dotted\n\n[t]\nk = \"v\"\n\n[t.sub]\nz = { x = 1, y.w = 2 }\n",
        "[[arr]]\n# first\nn = 1\na.b.c = 2\n\n[[arr]]\nn = 3\n[arr.s]\nq = [\n  1, # one\n  2,\n]\n",
        "a.b = { c = 1 }\nx = {\n  a.b = 1, # one\n  c = [1\n  , 2] # two\n}\n",
        "s = \"\"\"\nx\"\"\"\nl = 'raw'\nt = { a = { b = [true, 07:32:00] } }\n",
    };
};
const Yaml = struct {
    const name = "YAML";
    const Edit = yaml.Edit;
    const M = Model(yaml.Value, "sequence", "mapping");
    const list = "sequence";
    const map = "mapping";
    const new_key: yaml.Value = .{ .string = "a new key" };
    const seven: yaml.Value = .{ .integer = 7 };
    const comment = "#";
    fn read(a: std.mem.Allocator, text: []const u8) !yaml.Value {
        return yaml.parseLeaky(yaml.Value, a, text, .{});
    }
    fn aliases(text: []const u8) bool {
        return std.mem.findScalar(u8, text, '*') != null;
    }
    const examples = [_][]const u8{
        "# top\na: 1 # one\nb:\n  c: [1, 2] # flow\n  d:\n    - x\n    # between\n    - y\n",
        "- name: a\n  tags: {k: v, w: [1]}\n- ? complex\n  : value\n-\n  - nested\n",
        "s: |\n  block\n  text\nq: 'quoted'\nanchor: &a {x: 1}\nalias: *a\n---\nsecond: 2\n",
        "p: |+\n  kept\n\nq: 1\n\n  # deep\nl:\n  - >+\n    folded\n\n  - |-\n    x\n",
        "l: [\n  a: {x: 1}, # one\n  b # two\n  ]\nm: {\n  a: 1 # a\n  , ? b\n  }\n",
    };
};
const Jsonc = struct {
    const name = "JSONC";
    const Edit = json.jsonc.Edit;
    const M = Model(json.Value, "array", "object");
    const list = "array";
    const map = "object";
    const new_key = "a new key";
    const seven: json.Value = .{ .number = "7" };
    const comment = "//";
    fn read(a: std.mem.Allocator, text: []const u8) !json.Value {
        return json.jsonc.parseLeaky(json.Value, a, text, .{});
    }
    fn aliases(_: []const u8) bool {
        return false;
    }
    const examples = [_][]const u8{
        "{\n  // top\n  \"a\": 1, // one\n  \"b\": {\"c\": [1, 2,], /* inline */ \"d\": null},\n}\n",
        "[\n  {\"n\": 1},\n  // between\n  [true, \"s\\\"q\"],\n  {}\n]\n",
        "/* head */ {\"x\": {\"y\": {\"z\": []}}, \"e\": \"\"}",
    };
};

/// INI in a dialect, whose sections are objects and whose values are text.
fn Ini(comptime dialect: ini.Dialect, comptime documents: []const []const u8) type {
    return struct {
        const name = "INI";
        const Edit = struct {
            of: ini.Edit,
            fn init(a: std.mem.Allocator, text: []const u8, _: struct {}) !Edit {
                return .{ .of = try .init(a, text, .{ .dialect = dialect }) };
            }
            fn deinit(e: *Edit) void {
                e.of.deinit();
            }
            fn bytes(e: *const Edit) []const u8 {
                return e.of.bytes();
            }
            fn set(e: *Edit, pointer: []const u8, value: anytype) !void {
                return e.of.set(pointer, value);
            }
            fn remove(e: *Edit, pointer: []const u8) !void {
                return e.of.remove(pointer);
            }
        };
        const M = Model(json.Value, "array", "object");
        const list = "array";
        const map = "object";
        const new_key = "a new key";
        const seven: json.Value = .{ .string = "7" };
        /// None: a continued value replaced may hold comments, as a quoted one may.
        const comment = "";
        fn read(a: std.mem.Allocator, text: []const u8) !json.Value {
            return ini.parseLeaky(json.Value, a, text, .{ .dialect = dialect });
        }
        fn aliases(_: []const u8) bool {
            return false;
        }
        const examples = documents[0..documents.len].*;
    };
}
const ini_examples = [_][]const u8{
    "# top\na = 1\nb: two\n\n; server\n[server]\nport=80\nhosts = one,\n    two\n\n    three\n\n[log]\nlevel =\n",
    "[a]\n  k = 1\n    more\n  # note\n  l = 2\n  [b]\n  m = 3\n",
    "[a/b]\r\nk~1 = 1\r\n\r\n[empty]\r\n[c]\r\nx = y ; z\r\n",
};
const IniPlain = Ini(.{}, &ini_examples);
const IniNotes = Ini(.{ .inline_comment_prefixes = &.{ ";", "#" }, .keys_without_values = true }, &(ini_examples ++ .{"flag ; on\n[s]\nk = 1 ; one\n  2 # two\nl =;x\nbare\n"}));
const IniLines = Ini(.{ .continuation = false, .lowercase_keys = false, .delimiters = "=" }, &(ini_examples ++ .{"Key=1\n   Other = 2\n[S]\n  K:x=3\n"}));

const Dotenv = struct {
    const name = ".env";
    const Edit = dotenv.Edit;
    const M = Model(json.Value, "array", "object");
    const list = "array";
    const map = "object";
    const new_key = "a new key";
    const seven: json.Value = .{ .string = "7" };
    const comment = "#";
    fn read(a: std.mem.Allocator, text: []const u8) !json.Value {
        return dotenv.parseLeaky(json.Value, a, text, .{});
    }
    fn aliases(_: []const u8) bool {
        return false;
    }
    const examples = [_][]const u8{
        "# top\nexport A=1 # one\nB = two words # note\nC='it\\'s'# tight\nD\n\nE=\n",
        "A=\"x\n# y\n\" # after\n'b c' = 'z'\r\nF= # none\r\n  G=#8\r\n",
    };
};

fn expectNone(comptime F: type, tally: Tally) !void {
    if (tally.failures != 0) {
        std.log.err("{s}: {d} failures ({d} documents, {d} sets, {d} removals)", .{ F.name, tally.failures, tally.documents, tally.sets, tally.removes });
        return error.TestUnexpectedResult;
    }
}

/// Each member of a TOML document, tables and elements of arrays of tables
/// among them, set to a table: it reads back as the document with that member
/// so, or is refused; and to a table with an integer TOML has no room for,
/// which is always refused. An edit refused leaves the text as it was.
fn tableSet(name: []const u8, text: []const u8, tally: *Tally) !void {
    const Table = struct { k: u64 };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const old = Toml.read(a, text) catch return;
    tally.documents += 1;
    var leaves: std.ArrayList([]const u8) = .empty;
    var members: std.ArrayList([]const u8) = .empty;
    try Toml.M.paths(a, old, "", &leaves, &members);
    for (members.items[0..@min(members.items.len, per_document)]) |path| {
        var e = try toml.Edit.init(gpa, text, .{});
        defer e.deinit();
        const refused = if (e.set(path, Table{ .k = std.math.maxInt(u64) })) |_| false else |_| true;
        if (!refused or !std.mem.eql(u8, e.bytes(), text)) {
            std.log.err("TOML: {s} set {s} to what is refused:\n{s}\n---\n{s}", .{ name, path, text, e.bytes() });
            tally.failures += 1;
            continue;
        }
        e.set(path, Table{ .k = 7 }) catch |err| {
            tally.refused += 1;
            if (std.mem.eql(u8, e.bytes(), text)) continue;
            std.log.err("TOML: {s} set {s} to a table: refused ({t}), the text changed", .{ name, path, err });
            tally.failures += 1;
            continue;
        };
        tally.sets += 1;
        const now = Toml.read(a, e.bytes()) catch |err| {
            std.log.err("TOML: {s} set {s} to a table: reads back {t}:\n{s}", .{ name, path, err, e.bytes() });
            tally.failures += 1;
            continue;
        };
        const table: toml.Value = .{ .table = &.{.{ .key = "k", .value = Toml.seven }} };
        const expected = try Toml.M.changed(a, old, try tokensOf(a, path), table);
        if (!eql(expected, now)) {
            std.log.err("TOML: {s} set {s} to a table:\n{s}\n---\n{s}", .{ name, path, text, e.bytes() });
            tally.failures += 1;
        }
    }
}

test "TOML editing over toml-test: each member set to a table, each refused edit undone" {
    var tally: Tally = .{};
    for (toml_suite.v1_1) |case| if (case.json != null) try tableSet(case.name, case.toml, &tally);
    try expectNone(Toml, tally);
    try std.testing.expect(tally.documents > 200 and tally.sets > 1300);
}
test "TOML editing over toml-test: each leaf set, each member removed" {
    var tally: Tally = .{};
    for (toml_suite.v1_1) |case| if (case.json != null) try property(Toml, case.name, case.toml, &tally);
    try expectNone(Toml, tally);
    try std.testing.expect(tally.documents > 200 and tally.sets > 800 and tally.removes > 1300);
}
test "YAML editing over yaml-test-suite: each leaf set, each member removed" {
    var tally: Tally = .{};
    for (yaml_suite.cases) |case| if (!case.invalid) try property(Yaml, case.path, case.yaml, &tally);
    try expectNone(Yaml, tally);
    try std.testing.expect(tally.documents > 200 and tally.sets > 500 and tally.removes > 500);
}
test "YAML editing over yaml-test-suite: a member added to each collection" {
    var tally: Tally = .{};
    for (yaml_suite.cases) |case| if (!case.invalid) try additions(Yaml, case.path, case.yaml, &tally);
    try expectNone(Yaml, tally);
    try std.testing.expect(tally.adds > 450);
}
test "TOML editing over toml-test: a member added to each collection" {
    var tally: Tally = .{};
    for (toml_suite.v1_1) |case| if (case.json != null) try additions(Toml, case.name, case.toml, &tally);
    try expectNone(Toml, tally);
    try std.testing.expect(tally.adds > 200);
}
test "JSONC editing over JSONTestSuite and yaml-test-suite's JSON: a member added to each collection" {
    var tally: Tally = .{};
    for (json_suite.cases) |case| if (case.accept) try additions(Jsonc, case.name, case.input, &tally);
    for (yaml_suite.cases) |case| if (case.json) |text| try additions(Jsonc, case.path, text, &tally);
    try expectNone(Jsonc, tally);
    try std.testing.expect(tally.adds > 200);
}
test "JSONC editing over JSONTestSuite and yaml-test-suite's JSON: each leaf set, each member removed" {
    var tally: Tally = .{};
    for (json_suite.cases) |case| if (case.accept) try property(Jsonc, case.name, case.input, &tally);
    for (yaml_suite.cases) |case| if (case.json) |text| try property(Jsonc, case.path, text, &tally);
    try expectNone(Jsonc, tally);
    try std.testing.expect(tally.documents > 200 and tally.sets > 500 and tally.removes > 500);
}

/// An entry added to the list `l` of each of `texts`, at its end and before
/// its first, reads as that value does in a list written whole.
fn entryAdded(comptime F: type, comptime format: type, texts: []const []const u8, value: anytype) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var whole: std.Io.Writer.Allocating = .init(a);
    try format.write(&whole.writer, .{ .l = .{value} }, if (comptime F == Jsonc) .{} else .{ .gpa = a });
    const expected = try F.M.reached(try F.read(a, whole.written()), &.{ "l", "0" });
    for (texts) |text| for ([_][]const u8{ "/l/-", "/l/0" }) |path| {
        errdefer std.debug.print("{s}: {s} added at {s} of:\n{s}\n", .{ F.name, @typeName(@TypeOf(value)), path, text });
        const before = @field(try F.M.reached(try F.read(a, text), &.{"l"}), F.list);
        var e = try F.Edit.init(gpa, text, .{});
        defer e.deinit();
        try e.insert(path, value);
        const after = @field(try F.M.reached(try F.read(a, e.bytes()), &.{"l"}), F.list);
        try std.testing.expectEqual(before.len + 1, after.len);
        const at_end = std.mem.endsWith(u8, path, "-");
        try std.testing.expect(eql(expected, after[if (at_end) before.len else 0]));
        try std.testing.expect(eql(before, if (at_end) after[0..before.len] else after[1..]));
    };
}
test "an entry added to a list reads back as itself, a u8 as a number, in every format edited" {
    const Point = struct { x: u8, name: []const u8 };
    const values = .{
        @as(u8, 'a'),                 @as(u8, 7),                                 @as(i8, -3),
        @as(u16, 300),                @as(?u8, 'b'),                              true,
        @as(f64, 1.5),                @as([]const u8, "a"),                       [2]u8{ 'a', 'b' },
        @as([]const u16, &.{ 1, 2 }), @as([]const []const u8, &.{ "a", "b: c" }), Point{ .x = 'a', .name = "p" },
    };
    inline for (values) |value| {
        try entryAdded(Yaml, yaml, &.{ "l:\n  - x\n  - y\n", "l:\n- x\n- y\nm: 1\n", "l: [x, y]\n", "l: []\n" }, value);
        try entryAdded(Toml, toml, &.{ "l = [1, 2]\n", "l = [\n  1, # one\n  2,\n]\n", "l = []\n" }, value);
        try entryAdded(Jsonc, json, &.{ "{\"l\": [1, 2]}", "{\n  \"l\": [\n    1, // one\n    2\n  ]\n}\n", "{\"l\": []}" }, value);
    }
}

/// Documents mutated from each format's examples, commented and nested, are
/// held to the property: whatever reads is edited without a crash, a leak or
/// a change the property refuses.
fn anyDocument(comptime F: type) fn (void, *shakedown.Case) anyerror!void {
    return struct {
        fn run(_: void, case: *shakedown.Case) anyerror!void {
            var buffer: [160]u8 = undefined;
            const input = shakedown.gen.mutated(case.source, &buffer, &F.examples);
            case.note("input: {s}", .{input});
            var tally: Tally = .{};
            try property(F, "a mutated document", input, &tally);
            try additions(F, "a mutated document", input, &tally);
            try std.testing.expectEqual(0, tally.failures);
        }
    }.run;
}

test "fuzz: TOML editing of any document read" {
    try shakedown.check(gpa, {}, anyDocument(Toml), .{ .cases = 600 });
}
test "fuzz: a table set in any TOML document read" {
    const body = struct {
        fn run(_: void, case: *shakedown.Case) anyerror!void {
            var buffer: [160]u8 = undefined;
            const input = shakedown.gen.mutated(case.source, &buffer, &Toml.examples);
            case.note("input: {s}", .{input});
            var tally: Tally = .{};
            try tableSet("a mutated document", input, &tally);
            try std.testing.expectEqual(0, tally.failures);
        }
    };
    try shakedown.check(gpa, {}, body.run, .{ .cases = 600 });
}
test "fuzz: YAML editing of any document read" {
    try shakedown.check(gpa, {}, anyDocument(Yaml), .{
        .cases = 600,
        .regressions = &.{
            // `b` removed from between `a: >`, which has no text, and a comment indented past it.
            "0:0:2:0:9:3e:4:39",
            // A value given to `? !`, whose tag would take the colon.
            "2:4:1:1:3c:21",
        },
    });
}
/// A YAML mapping or sequence of block scalars, with text or none, and plain
/// values, empty lines and comments of any depth after each. Its indentation
/// and its chomping alone say which of those lines are a block scalar's, so
/// an edit beside one can give it a line or take one.
fn besideBlockScalars(_: void, case: *shakedown.Case) anyerror!void {
    const gen = shakedown.gen;
    const s = case.source;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    const indent: usize = if (gen.boolean(s)) 2 else 0;
    if (indent != 0) try w.writeAll("o:\n");
    const entries = gen.boolean(s);
    var followed = false;
    for ("abcd"[0..gen.intRange(s, usize, 2, 4)]) |name| {
        try w.splatByteAll(' ', indent);
        if (entries) try w.writeAll("-") else try w.print("{c}:", .{name});
        const block = gen.weighted(s, &.{ 2, 1 }) == 0;
        if (block) {
            try w.print(" {s}{s}\n", .{ gen.oneOf(s, []const u8, &.{ "|", ">" }), gen.oneOf(s, []const u8, &.{ "", "+", "-" }) });
            for (0..gen.intRange(s, usize, 0, 2)) |_| {
                try w.splatByteAll(' ', indent + 2);
                try w.writeAll("text\n");
            }
        } else try w.writeAll(" 1\n");
        for (0..gen.intRange(s, usize, 0, 2)) |_| {
            try w.splatByteAll(' ', gen.intRange(s, usize, 0, 5));
            try w.writeAll(if (gen.boolean(s)) "# c\n" else "\n");
            followed = followed or block;
        }
    }
    case.note("input: {s}", .{out.written()});
    var tally: Tally = .{};
    try property(Yaml, "block scalars", out.written(), &tally);
    try additions(Yaml, "block scalars", out.written(), &tally);
    try std.testing.expectEqual(0, tally.failures);
    if (followed and tally.removes != 0) case.reached("a line after a block scalar");
}
test "fuzz: YAML editing beside block scalars" {
    try shakedown.check(gpa, {}, besideBlockScalars, .{ .cases = 2000, .reach = &.{"a line after a block scalar"} });
}
test "fuzz: INI editing of any document read, in each dialect" {
    inline for (.{ IniPlain, IniNotes, IniLines }) |F| try shakedown.check(gpa, {}, anyDocument(F), .{ .cases = 600 });
}
test "fuzz: .env editing of any file read" {
    try shakedown.check(gpa, {}, anyDocument(Dotenv), .{ .cases = 600 });
}
test ".env editing over python-dotenv's tests: each key set, each removed, one added" {
    var tally: Tally = .{};
    for (dotenv_suite.cases) |case| {
        try property(Dotenv, "a python-dotenv test", case.input, &tally);
        try additions(Dotenv, "a python-dotenv test", case.input, &tally);
    }
    try expectNone(Dotenv, tally);
    try std.testing.expect(tally.documents > 50 and tally.sets > 50 and tally.removes > 50 and tally.adds > 50);
}
test "fuzz: JSONC editing of any document read" {
    try shakedown.check(gpa, {}, anyDocument(Jsonc), .{ .cases = 600 });
}
