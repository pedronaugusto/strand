//! .env files: read as python-dotenv reads them, with nothing interpolated,
//! typed as INI's values are, and written to read back as themselves.
const std = @import("std");
const fixtures = @import("testing/fixtures.zig");
const strand = @import("strand.zig");
const dotenv = strand.dotenv;
const core = strand.core;
const shakedown = @import("shakedown");
const gen = shakedown.gen;

const gpa = std.testing.allocator;

const Env = core.Pairs([]const u8, ?[]const u8);

const Service = struct {
    DATABASE_URL: []const u8,
    PORT: u16,
    DEBUG: bool,
    GREETING: []const u8,
    KEY: []const u8,
    PRICE: []const u8,
    NOTE: ?[]const u8,
    EMPTY: []const u8,
};

test "a service's environment, as python-dotenv reads it" {
    const input = "\u{feff}# the service\r\n" ++
        "export DATABASE_URL=postgres://db:5432/app  # where the data is\r\n" ++
        "PORT = 8443\n" ++
        "DEBUG=yes\n" ++
        "GREETING=\"Hello,\\n\\tworld \\\"!\\\"\"\n" ++
        "KEY='-----BEGIN KEY-----\nabc\n-----END KEY-----'\n" ++
        "PRICE=${COST}$5 #not a comment#\n" ++
        "NOTE\n" ++
        "EMPTY=\n";
    var parsed = try dotenv.parse(Service, gpa, input, .{});
    defer parsed.deinit();
    const v = parsed.value;
    try std.testing.expectEqualStrings("postgres://db:5432/app", v.DATABASE_URL);
    try std.testing.expectEqual(8443, v.PORT);
    try std.testing.expect(v.DEBUG);
    try std.testing.expectEqualStrings("Hello,\n\tworld \"!\"", v.GREETING);
    try std.testing.expectEqualStrings("-----BEGIN KEY-----\nabc\n-----END KEY-----", v.KEY);
    // `$` is text unless the parse says what a variable stands for.
    try std.testing.expectEqualStrings("${COST}$5", v.PRICE);
    try std.testing.expect(v.NOTE == null);
    try std.testing.expectEqualStrings("", v.EMPTY);
}

test "python-dotenv's readings: keys, quotes, comments and escapes" {
    const cases = [_]struct { []const u8, []const u8, ?[]const u8 }{
        .{ "'a b'=c", "a b", "c" },
        .{ "[=b", "[", "b" },
        .{ "a.b-c/d=1", "a.b-c/d", "1" },
        .{ "export=1", "export", "1" },
        .{ "a= # note", "a", "" },
        .{ "a=#v", "a", "#v" },
        .{ "a=b#c", "a", "b#c" },
        .{ "a=b\t#c", "a", "b" },
        .{ "a=\"b\" # c", "a", "b" },
        .{ "a=\"b\"#c", "a", "b" },
        .{ "a=\"\\d\\$\"", "a", "\\d\\$" },
        .{ "a='it\\'s \\\\ \\n'", "a", "it's \\ \\n" },
        .{ "a=\"\\a\\b\\f\\r\\v\\'\"", "a", "\x07\x08\x0c\r\x0b'" },
        .{ "a=b c  ", "a", "b c" },
        .{ "a=\xc2\xa0b\xc2\xa0", "a", "b" },
        .{ "a  # just a key", "a", null },
        .{ "a=C:\\dir\\new", "a", "C:\\dir\\new" },
    };
    for (cases) |case| {
        var parsed = try dotenv.parse(Env, gpa, case[0], .{});
        defer parsed.deinit();
        try std.testing.expectEqual(1, parsed.value.items.len);
        try std.testing.expectEqualStrings(case[1], parsed.value.items[0].key);
        if (case[2]) |value| try std.testing.expectEqualStrings(value, parsed.value.items[0].value.?) else try std.testing.expect(parsed.value.items[0].value == null);
    }
    // A line end in quotes is a line feed, as Python reads a text file.
    var ends = try dotenv.parse(Env, gpa, "'a\r\nb\\'=\"x\r\ny\rz\\\r\"\r\nc='p\rq'", .{});
    defer ends.deinit();
    try std.testing.expectEqualStrings("a\nb\\", ends.value.items[0].key);
    try std.testing.expectEqualStrings("x\ny\nz\\\n", ends.value.items[0].value.?);
    try std.testing.expectEqualStrings("p\nq", ends.value.items[1].value.?);
    var none = try dotenv.parse(Env, gpa, "\n  # only a comment\n\r\n", .{});
    defer none.deinit();
    try std.testing.expectEqual(0, none.value.items.len);
}

test "what python-dotenv skips as an error, a key given twice and bytes not UTF-8 are refused" {
    const bad = [_][]const u8{ "=v", "a b=1", "a=\"x\" y", "a='open", "a=\"open\\\"", "''=v", "export =1", "a=b\n=c" };
    for (bad) |input| try std.testing.expectError(error.SyntaxError, dotenv.parse(Env, gpa, input, .{}));
    try std.testing.expectError(error.DuplicateField, dotenv.parse(Env, gpa, "a=1\na=2\n", .{}));
    try std.testing.expectError(error.DuplicateField, dotenv.parse(Env, gpa, "a\n'a'=2\n", .{}));
    try std.testing.expectError(error.InvalidUtf8, dotenv.parse(Env, gpa, "a=\xff\n", .{}));
    try std.testing.expectError(error.UnexpectedType, dotenv.parse(struct { a: []const u8 }, gpa, "a\n", .{}));
    try std.testing.expectError(error.UnknownField, dotenv.parse(struct { a: u8 }, gpa, "a=1\nb=2\n", .{}));
    var ignored = try dotenv.parse(struct { a: u8 }, gpa, "a=1\nb=2\n", .{ .ignore_unknown_fields = true });
    defer ignored.deinit();
    var diagnostics: core.Diagnostics = .{};
    try std.testing.expectError(error.SyntaxError, dotenv.parse(Env, gpa, "a=1\nb=2\nc d\n", .{ .diagnostics = &diagnostics }));
    try std.testing.expectEqual(3, diagnostics.line);
}

test "written: quoted only where it must be, a null a key alone" {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const S = struct { A: []const u8, B: []const u8, C: []const u8, D: []const u8, E: ?[]const u8, F: u16, G: bool, H: []const u8 };
    const value: S = .{ .A = "plain #1", .B = " padded ", .C = "it's", .D = "two\nlines \\ \"q\"", .E = null, .F = 80, .G = true, .H = "" };
    try dotenv.write(&out.writer, value, .{});
    try std.testing.expectEqualStrings("A='plain #1'\nB=' padded '\nC=it's\nD=\"two\\nlines \\\\ \\\"q\\\"\"\nE\nF=80\nG=true\nH=\n", out.written());
    var back = try dotenv.parse(S, gpa, out.written(), .{});
    defer back.deinit();
    try std.testing.expectEqualStrings(value.D, back.value.D);
    try std.testing.expect(back.value.E == null);
    try std.testing.expectEqualStrings(value.B, back.value.B);
    // What would not read back as itself.
    try std.testing.expectError(error.UnsupportedValue, dotenv.write(&out.writer, struct { @"'a": u8 }{ .@"'a" = 1 }, .{}));
    try std.testing.expectError(error.UnsupportedValue, dotenv.write(&out.writer, struct { @"a b'": u8 }{ .@"a b'" = 1 }, .{}));
    // A key python-dotenv reads only in quotes is written in them.
    out.clearRetainingCapacity();
    try dotenv.write(&out.writer, struct { @"a b": u8, @"a=b": u8 }{ .@"a b" = 1, .@"a=b" = 2 }, .{});
    try std.testing.expectEqualStrings("'a b'=1\n'a=b'=2\n", out.written());
    try std.testing.expectError(error.UnsupportedValue, dotenv.write(&out.writer, struct { s: struct { a: u8 } }{ .s = .{ .a = 1 } }, .{}));
    try std.testing.expectError(error.UnsupportedValue, dotenv.write(&out.writer, struct { l: []const u16 }{ .l = &.{1} }, .{}));
    try std.testing.expectError(error.UnsupportedValue, dotenv.write(&out.writer, struct { f: f64 }{ .f = std.math.nan(f64) }, .{}));
    const twice = [_]core.Pair([]const u8, ?[]const u8){ .{ .key = "a", .value = "1" }, .{ .key = "a", .value = null } };
    try std.testing.expectError(error.DuplicateField, dotenv.write(&out.writer, Env{ .items = &twice }, .{}));
}

fn expectEnv(input: []const u8, variables: dotenv.Variables, expected: []const []const u8) !void {
    var parsed = try dotenv.parse(Env, gpa, input, .{ .variables = variables });
    defer parsed.deinit();
    try std.testing.expectEqual(expected.len, parsed.value.items.len);
    for (expected, parsed.value.items) |e, item| try std.testing.expectEqualStrings(e, item.value orelse "null");
}

test "variables: the file's own above the line, a default, empty text" {
    try expectEnv("A=1\nB=${A}2\nC=\"${B}\\n${A}\"\nD='${A}'\n", .file, &.{ "1", "12", "12\n1", "${A}" });
    // `$b` is text, a name not given is empty, a default stands for it.
    try expectEnv("a=$b\nb=${c}\nd=x${c:-y}z\ne=${a:-no}\n", .file, &.{ "$b", "", "xyz", "$b" });
    // A name given empty has no use for the default, nor has one with no value.
    try expectEnv("a=\nb\nc=[${a:-x}${b:-y}]\n", .file, &.{ "", "null", "[]" });
    // A name given below the line is not given yet, and a value is not looked through again.
    try expectEnv("a=${b:-early}\nb='${a}'\nc=${b}\n", .file, &.{ "early", "${a}", "${a}" });
    // Not a variable's form.
    try expectEnv("a=1\nb=${a\nc=${a:1}\nd=$ {a}\ne=${a:${a}}\n", .file, &.{ "1", "${a", "${a:1}", "$ {a}", "${a:1}" });
}

test "variables from an environment, which the file goes before" {
    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    try environment.put("HOME", "/home/x");
    try environment.put("PORT", "1");
    try environment.put("BAD", "\xff");
    try expectEnv("DATA=${HOME}/data\nP=${PORT}\nPORT=2\nQ=${PORT}\nR=${NONE:-r}${NONE}\n", .{ .environment = &environment }, &.{ "/home/x/data", "1", "2", "2", "r" });
    try std.testing.expectError(error.InvalidUtf8, dotenv.parse(Env, gpa, "A=${BAD}\n", .{ .variables = .{ .environment = &environment } }));

    const T = struct { PORT: u16, URL: []const u8 };
    var typed = try dotenv.parseOwned(T, gpa, "BASE=80\nPORT=${BASE}80\nURL=http://${HOST:-localhost}:${PORT}\n", .{ .variables = .file, .ignore_unknown_fields = true });
    defer typed.deinit();
    try std.testing.expectEqual(8080, typed.value.PORT);
    try std.testing.expectEqualStrings("http://localhost:8080", typed.value.URL);
}

test "lines that each repeat the one before end at a limit" {
    var input: std.Io.Writer.Allocating = .init(gpa);
    defer input.deinit();
    try input.writer.writeAll("V0=0123456789\n");
    for (1..13) |i| {
        try input.writer.print("V{d}=", .{i});
        for (0..10) |_| try input.writer.print("${{V{d}}}", .{i - 1});
        try input.writer.writeAll("\n");
    }
    try std.testing.expectError(error.LengthLimit, dotenv.parse(Env, gpa, input.written(), .{ .variables = .file, .limits = .{ .string_bytes = .fromRaw(1 << 16) } }));
    try std.testing.expectError(error.AllocationLimit, dotenv.parse(Env, gpa, input.written(), .{ .variables = .file, .limits = .{ .allocation_bytes = .fromRaw(1 << 16) } }));
    try std.testing.expectError(error.WorkLimit, dotenv.parse(Env, gpa, input.written(), .{ .variables = .file, .limits = .{ .work = 1 << 14 } }));
}

test "a file expanded when memory runs out leaks nothing" {
    const Sweep = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var parsed = try dotenv.parse(Env, allocator, "A=\"a\\tb\"\nB=${A}${A}\nC=${B}${D:-d}\n", .{ .variables = .file });
            defer parsed.deinit();
            try std.testing.expectEqualStrings("a\tba\tbd", parsed.value.items[2].value.?);
        }
    };
    var no_resize: shakedown.alloc.NoResize = .init(gpa);
    try std.testing.checkAllAllocationFailures(no_resize.allocator(), Sweep.run, .{});
}

test "a $ is written in single quotes, where a reader that expands leaves it" {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const value: struct { A: []const u8, B: []const u8, C: []const u8 } = .{ .A = "$5", .B = "it's ${A}\n\\", .C = "5\r$" };
    try dotenv.write(&out.writer, value, .{});
    try std.testing.expectEqualStrings("A='$5'\nB='it\\'s ${A}\n\\\\'\nC=\"5\\r$\"\n", out.written());
    try expectEnv(out.written(), .file, &.{ value.A, value.B, value.C });
}

const alphabet = "ab_ -=#'\"\\$\t\n\r.:{}";
fn generatedText(case: *shakedown.Case, max: usize, unicode: bool) ![]const u8 {
    const n = gen.intRange(case.source, usize, 0, max);
    var out: std.ArrayList(u8) = .empty;
    for (0..n) |_| {
        if (unicode and gen.intRange(case.source, u8, 0, 9) == 0) {
            try out.appendSlice(case.gpa, gen.oneOf(case.source, []const u8, &.{ "\u{a0}", "\u{2028}", "\u{85}", "é", "\u{feff}" }));
        } else try out.append(case.gpa, alphabet[gen.intRange(case.source, usize, 0, alphabet.len - 1)]);
    }
    return out.items;
}
/// A generated file that writes reads back as itself.
fn roundTrip(_: void, case: *shakedown.Case) anyerror!void {
    const n = gen.intRange(case.source, usize, 0, 5);
    const items = try case.gpa.alloc(core.Pair([]const u8, ?[]const u8), n);
    for (items) |*item| item.* = .{
        .key = try generatedText(case, 5, true),
        .value = if (gen.weighted(case.source, &.{ 5, 1 }) == 0) try generatedText(case, 12, true) else null,
    };
    var out: std.Io.Writer.Allocating = .init(case.gpa);
    defer out.deinit();
    dotenv.write(&out.writer, Env{ .items = items }, .{}) catch |err| switch (err) {
        error.UnsupportedValue, error.DuplicateField => return,
        else => return err,
    };
    case.note("written:\n{s}", .{out.written()});
    var back = try dotenv.parse(Env, case.gpa, out.written(), .{});
    defer back.deinit();
    try std.testing.expectEqual(items.len, back.value.items.len);
    for (items, back.value.items) |w, r| {
        try std.testing.expectEqualStrings(w.key, r.key);
        if (w.value) |text| try std.testing.expectEqualStrings(text, r.value.?) else try std.testing.expect(r.value == null);
    }
    // And read by a parse that expands, but for a `${` beside a carriage return.
    for (items) |item| if (item.value) |text| {
        if (std.mem.findScalar(u8, text, '$') != null and std.mem.findScalar(u8, text, '\r') != null) return;
    };
    var expanding = try dotenv.parse(Env, case.gpa, out.written(), .{ .variables = .file });
    defer expanding.deinit();
    for (items, expanding.value.items) |w, r| {
        if (w.value) |text| try std.testing.expectEqualStrings(text, r.value.?) else try std.testing.expect(r.value == null);
    }
}

test "fuzz: generated files that write read back as themselves" {
    try shakedown.check(gpa, {}, roundTrip, .{ .cases = 2000 });
}

const examples = [_][]const u8{
    "# c\nexport A=1 # n\nB = 'x\ny'\nC=\"a\\nb\\\"\" # d\nD\nE=\n",
    "'k k'=v\r\nF=G=H\r\nI=  #j\r\nK=\"\\d\\'\"\n",
    "A=1\nB=${A}\nC=\"${B:-${A}}\"\nD=${E:-e}${A\n",
    "\u{feff}L='it\\'s'\n  M=\u{a0}n o\u{2028}\nexport=x\n",
};
fn anyBytes(_: void, case: *shakedown.Case) anyerror!void {
    var buffer: [160]u8 = undefined;
    const input = gen.mutated(case.source, &buffer, &examples);
    case.note("input: {f}", .{std.zig.fmtString(input)});
    // Expanded, it is a file or refused.
    if (dotenv.parse(Env, case.gpa, input, .{ .variables = .file, .limits = .{ .work = 1 << 16 } })) |expanded| {
        var file = expanded;
        file.deinit();
    } else |_| {}
    var parsed = dotenv.parse(Env, case.gpa, input, .{ .limits = .{ .work = 1 << 16 } }) catch return;
    defer parsed.deinit();
    // What is read writes, and reads back as itself.
    var out: std.Io.Writer.Allocating = .init(case.gpa);
    defer out.deinit();
    try dotenv.write(&out.writer, parsed.value, .{});
    var back = try dotenv.parse(Env, case.gpa, out.written(), .{});
    defer back.deinit();
    try std.testing.expectEqual(parsed.value.items.len, back.value.items.len);
    for (parsed.value.items, back.value.items) |w, r| {
        try std.testing.expectEqualStrings(w.key, r.key);
        if (w.value) |text| try std.testing.expectEqualStrings(text, r.value.?) else try std.testing.expect(r.value == null);
    }
}

test "fuzz: any bytes are a .env file or refused, and a file read writes and reads back as itself" {
    try shakedown.check(gpa, {}, anyBytes, .{ .cases = 3000 });
}

test "a map's keys spelled on their serializer's stack are held past the call that spelled them" {
    const maps = fixtures.stackKeyed("");
    var buffer: [64]u8 = undefined;
    var output = std.Io.Writer.fixed(&buffer);
    try dotenv.write(&output, maps[0], .{});
    try std.testing.expectEqualStrings("a=1\nb=2\n", output.buffered());
    output = std.Io.Writer.fixed(&buffer);
    try std.testing.expectError(error.DuplicateField, dotenv.write(&output, maps[1], .{}));
}

fn mapSweep(a: std.mem.Allocator, items: @FieldType(Env, "items")) !void {
    var buffer: [4096]u8 = undefined;
    var output = std.Io.Writer.fixed(&buffer);
    try dotenv.write(&output, Env{ .items = items }, .{ .gpa = a });
}
test "a map's first 128 keys are held inline, past which a write needs an allocator, which is given it all back" {
    var names: [129][4]u8 = undefined;
    var items: [129]core.Pair([]const u8, ?[]const u8) = undefined;
    for (&names, &items, 0..) |*name, *item, i| {
        _ = try std.mem.print(name, "K{d:0>3}", .{i});
        item.* = .{ .key = name, .value = "v" };
    }
    var sink: std.Io.Writer.Discarding = .init(&.{});
    try dotenv.write(&sink.writer, Env{ .items = items[0..128] }, .{});
    try std.testing.expectError(error.OutOfMemory, dotenv.write(&sink.writer, Env{ .items = &items }, .{}));
    try std.testing.checkAllAllocationFailures(gpa, mapSweep, .{@as(@FieldType(Env, "items"), &items)});
    // The names held are compared, wherever they are held.
    items[128].key = "K000";
    try std.testing.expectError(error.DuplicateField, dotenv.write(&sink.writer, Env{ .items = &items }, .{ .gpa = gpa }));
}

test "keys are told apart in work charged, whatever their hashes" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const texts = try fixtures.collidingTexts(arena.allocator(), "", 200);
    var input: std.Io.Writer.Allocating = .init(gpa);
    defer input.deinit();
    for (texts) |text| try input.writer.print("{s}=1\n", .{text});
    try std.testing.expectError(error.WorkLimit, dotenv.parse(Env, gpa, input.written(), .{ .limits = .{ .work = 1 << 20 } }));
    var parsed = try dotenv.parse(Env, gpa, input.written(), .{});
    defer parsed.deinit();
    try std.testing.expectEqual(200, parsed.value.items.len);
}
