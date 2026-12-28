//! INI read and written: configparser's dialect and others, types and
//! `ini.Value`, what is refused, and properties over generated documents and
//! any bytes.
const std = @import("std");
const fixtures = @import("testing/fixtures.zig");
const ini = @import("ini.zig");
const core = @import("core.zig");
const shakedown = @import("shakedown");
const gen = shakedown.gen;

const gpa = std.testing.allocator;

const Service = struct {
    name: []const u8,
    port: u16,
    debug: bool = false,
    note: ?[]const u8 = null,
    database: struct { url: []const u8, pool: u8 },
    paths: struct { root: []const u8, motd: []const u8 = "" },
};

test "a configuration read as configparser reads it: comments, continued values, folded keys, booleans" {
    const text =
        \\# The service.
        \\name = relay
        \\Port: 8443
        \\debug = Yes
        \\note =
        \\
        \\[database]
        \\; where the data is
        \\url = postgres://db/relay
        \\pool=  4
        \\
        \\[paths]
        \\root = /srv/relay
        \\motd = Welcome
        \\    to relay
        \\
        \\    mind the gap
        \\
    ;
    var parsed = try ini.parse(Service, gpa, text, .{});
    defer parsed.deinit();
    const v = parsed.value;
    try std.testing.expectEqualStrings("relay", v.name);
    try std.testing.expectEqual(8443, v.port);
    try std.testing.expect(v.debug);
    // An empty value is null where the type takes one.
    try std.testing.expect(v.note == null);
    try std.testing.expectEqualStrings("postgres://db/relay", v.database.url);
    try std.testing.expectEqual(4, v.database.pool);
    try std.testing.expectEqualStrings("Welcome\nto relay\n\nmind the gap", v.paths.motd);
}

test "line endings, a byte-order mark and white space around keys and values" {
    const T = struct { a: []const u8, b: []const u8 };
    var parsed = try ini.parse(T, gpa, "\u{feff}  a   =  one two  \r\nb:x\r\n", .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("one two", parsed.value.a);
    try std.testing.expectEqualStrings("x", parsed.value.b);
}

test "what configparser's strict reading refuses" {
    const T = struct { a: []const u8 = "", s: struct { b: []const u8 = "" } = .{ .b = "" } };
    try std.testing.expectError(error.DuplicateField, ini.parse(T, gpa, "a = 1\na = 2\n", .{}));
    try std.testing.expectError(error.DuplicateField, ini.parse(T, gpa, "[s]\nb = 1\n[s]\nb = 2\n", .{}));
    // A key folded onto another is that key again.
    try std.testing.expectError(error.DuplicateField, ini.parse(T, gpa, "a = 1\nA = 2\n", .{}));
    try std.testing.expectError(error.SyntaxError, ini.parse(T, gpa, "a\n", .{}));
    try std.testing.expectError(error.SyntaxError, ini.parse(T, gpa, " = 1\n", .{}));
    try std.testing.expectError(error.SyntaxError, ini.parse(T, gpa, "[]\n", .{}));
    try std.testing.expectError(error.UnexpectedType, ini.parse(T, gpa, "[a]\n", .{}));
    try std.testing.expectError(error.InvalidUtf8, ini.parse(T, gpa, "a = \xff\n", .{}));
}

test "section names as configparser reads them; [DEFAULT] is a section like any other and % and $ are text, unless asked" {
    var value = try ini.parse(ini.Value, gpa, "[a]b] tail\nx = 1\n[DEFAULT]\ny = %(x)s ${x}\n[ spaced ]\n", .{});
    defer value.deinit();
    const v = value.value;
    try std.testing.expectEqual(3, v.members.len);
    try std.testing.expectEqualStrings("1", ini.Value.text(v.section("a]b").?, "x").?);
    try std.testing.expectEqualStrings("%(x)s ${x}", ini.Value.text(v.section("DEFAULT").?, "y").?);
    try std.testing.expectEqual(0, v.section(" spaced ").?.len);
}

/// configparser's own: `ConfigParser()`, and one with `ExtendedInterpolation()`.
const basic: ini.Dialect = .{ .interpolation = .basic, .default_section = "DEFAULT" };
const extended: ini.Dialect = .{ .interpolation = .extended, .default_section = "DEFAULT" };

test "basic interpolation and the default section, as configparser's documentation has them" {
    // docs.python.org/3/library/configparser.html, "Interpolation of values".
    var paths = try ini.parse(ini.Value, gpa,
        \\[Paths]
        \\home_dir: /Users
        \\my_dir: %(home_dir)s/lumberjack
        \\my_pictures: %(my_dir)s/Pictures
        \\
        \\[Escape]
        \\# use a %% to escape the % sign (% is the only character that needs to be escaped):
        \\gain: 80%%
        \\
    , .{ .dialect = basic });
    defer paths.deinit();
    const p = paths.value.section("Paths").?;
    try std.testing.expectEqualStrings("/Users/lumberjack", ini.Value.text(p, "my_dir").?);
    try std.testing.expectEqualStrings("/Users/lumberjack/Pictures", ini.Value.text(p, "my_pictures").?);
    try std.testing.expectEqualStrings("80%", ini.Value.text(paths.value.section("Escape").?, "gain").?);

    // The same page's quick start: a default a section gives itself is its own.
    var forge = try ini.parse(ini.Value, gpa,
        \\[DEFAULT]
        \\ServerAliveInterval = 45
        \\ForwardX11 = yes
        \\
        \\[forge.example]
        \\User = hg
        \\
        \\[topsecret.server.example]
        \\Port = 50022
        \\ForwardX11 = no
        \\
    , .{ .dialect = basic });
    defer forge.deinit();
    try std.testing.expectEqual(2, forge.value.members.len);
    const first = forge.value.section("forge.example").?;
    try std.testing.expectEqual(3, first.len);
    try std.testing.expectEqualStrings("user", first[0].key);
    try std.testing.expectEqualStrings("45", ini.Value.text(first, "serveraliveinterval").?);
    try std.testing.expectEqualStrings("yes", ini.Value.text(first, "forwardx11").?);
    const second = forge.value.section("topsecret.server.example").?;
    try std.testing.expectEqual(3, second.len);
    try std.testing.expectEqualStrings("no", ini.Value.text(second, "forwardx11").?);
}

test "extended interpolation: another section's key, read in that section" {
    // docs.python.org/3/library/configparser.html, `ExtendedInterpolation`.
    var parsed = try ini.parse(ini.Value, gpa,
        \\[Common]
        \\home_dir: /Users
        \\library_dir: /Library
        \\system_dir: /System
        \\macports_dir: /opt/local
        \\
        \\[Frameworks]
        \\Python: 3.2
        \\path: ${Common:system_dir}/Library/Frameworks/
        \\
        \\[Arthur]
        \\nickname: Two Sheds
        \\last_name: Jackson
        \\my_dir: ${Common:home_dir}/twosheds
        \\my_pictures: ${my_dir}/Pictures
        \\python_dir: ${Frameworks:path}/Python/Versions/${Frameworks:Python}
        \\cost: $$5
        \\
    , .{ .dialect = extended });
    defer parsed.deinit();
    const arthur = parsed.value.section("Arthur").?;
    try std.testing.expectEqualStrings("/Users/twosheds/Pictures", ini.Value.text(arthur, "my_pictures").?);
    try std.testing.expectEqualStrings("/System/Library/Frameworks//Python/Versions/3.2", ini.Value.text(arthur, "python_dir").?);
    try std.testing.expectEqualStrings("$5", ini.Value.text(arthur, "cost").?);

    // A default is read in the section it is taken for, and by its section's own name alone.
    var defaults = try ini.parse(ini.Value, gpa,
        \\top = ${who}
        \\[a]
        \\who = a
        \\from = ${DEFAULT:greeting} ${b:greeting}
        \\[DEFAULT]
        \\who = all
        \\greeting = to
        \\  ${who}
        \\[b]
        \\who = b
        \\
    , .{ .dialect = extended });
    defer defaults.deinit();
    try std.testing.expectEqualStrings("all", defaults.value.get("top").?);
    const a = defaults.value.section("a").?;
    try std.testing.expectEqualStrings("to\nall to\nb", ini.Value.text(a, "from").?);
    try std.testing.expectEqualStrings("to\na", ini.Value.text(a, "greeting").?);
    try std.testing.expectEqualStrings("to\nb", ini.Value.text(defaults.value.section("b").?, "greeting").?);
}

test "a section as a type: a number made of others, and a default it has no field for" {
    const Server = struct { host: []const u8, port: u16, url: []const u8 };
    const text = "[DEFAULT]\nhost = localhost\nbase = 80\n[server]\nport = %(base)s80\nurl = http://%(HOST)s:%(port)s\n";
    const T = struct { server: Server };
    var parsed = try ini.parse(T, gpa, text, .{ .dialect = basic, .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqual(8080, parsed.value.server.port);
    try std.testing.expectEqualStrings("http://localhost:8080", parsed.value.server.url);
    // `base` is the section's as if it stood in it.
    try std.testing.expectError(error.UnknownField, ini.parse(T, gpa, text, .{ .dialect = basic }));
}

test "references that are refused: malformed, to no key, to no value, in a circle" {
    for ([_][]const u8{ "a = 5%\n", "a = %x\n", "a = %(b)\n", "a = %()s\n", "a = %(b)s\n", "[s]\nb = 1\n[t]\na = %(b)s\n" }) |bad| {
        try std.testing.expectError(error.SyntaxError, ini.parse(ini.Value, gpa, bad, .{ .dialect = basic }));
    }
    for ([_][]const u8{ "a = $5\n", "a = ${b\n", "a = ${s:b}\n", "a = ${s:b:c}\n[s]\nb = 1\n", "[s]\nb = 1\n[t]\na = ${s:c}\n", "a = ${DEFAULT:b}\n" }) |bad| {
        try std.testing.expectError(error.SyntaxError, ini.parse(ini.Value, gpa, bad, .{ .dialect = extended }));
    }
    try std.testing.expectError(error.SyntaxError, ini.parse(ini.Value, gpa, "a = %(b)s\nb\n", .{ .dialect = .{ .interpolation = .basic, .keys_without_values = true } }));
    try std.testing.expectError(error.DepthLimit, ini.parse(ini.Value, gpa, "a = %(a)s\n", .{ .dialect = basic }));
    try std.testing.expectError(error.DepthLimit, ini.parse(ini.Value, gpa, "a = %(b)s%(b)s\nb = %(a)s%(a)s\n", .{ .dialect = basic }));
    try std.testing.expectError(error.DepthLimit, ini.parse(ini.Value, gpa, "[s]\na = ${t:b}\n[t]\nb = ${s:a}\n", .{ .dialect = extended }));
    var diagnostics: core.Diagnostics = .{};
    try std.testing.expectError(error.SyntaxError, ini.parse(ini.Value, gpa, "a = 1\nb = %(c)s\n", .{ .dialect = basic, .diagnostics = &diagnostics }));
    try std.testing.expectEqual(2, diagnostics.line);
    // The default section is given once, as any other.
    try std.testing.expectError(error.DuplicateField, ini.parse(ini.Value, gpa, "[DEFAULT]\na = 1\n[DEFAULT]\nb = 1\n", .{ .dialect = basic }));
}

test "a few lines that refer to more than any limit end at one" {
    // Twelve values, each ten of the one before: 10^12 bytes, or none and as much work.
    for ([_]struct { []const u8, anyerror }{ .{ "0123456789", error.LengthLimit }, .{ "", error.WorkLimit } }) |case| {
        var input: std.Io.Writer.Allocating = .init(gpa);
        defer input.deinit();
        try input.writer.print("[DEFAULT]\nv0 = {s}\n", .{case[0]});
        for (1..13) |i| {
            try input.writer.print("v{d} = ", .{i});
            for (0..10) |_| try input.writer.print("%(v{d})s", .{i - 1});
            try input.writer.writeAll("\n");
        }
        try input.writer.writeAll("[s]\na = %(v12)s\n");
        const T = struct { s: struct { a: []const u8 } };
        try std.testing.expectError(case[1], ini.parse(T, gpa, input.written(), .{ .dialect = basic, .ignore_unknown_fields = true, .limits = .{ .string_bytes = .fromRaw(1 << 16), .work = 1 << 22 } }));
    }
    // Defaults are counted in each section that has them.
    const many = "[DEFAULT]\na = 1\nb = 1\n[s]\nc = 1\n";
    try std.testing.expectError(error.ItemLimit, ini.parse(ini.Value, gpa, many, .{ .dialect = basic, .limits = .{ .container_items = 2 } }));
    var fits = try ini.parse(ini.Value, gpa, many, .{ .dialect = basic, .limits = .{ .container_items = 3 } });
    fits.deinit();
}

test "written in a dialect that interpolates: each sign doubled, and no default section" {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const Section = struct { lines: []const u8 };
    const value: struct { gain: []const u8, s: Section } = .{ .gain = "80% $5", .s = .{ .lines = "%(a)s\n%%" } };
    try ini.write(&out.writer, value, .{ .dialect = basic });
    try std.testing.expectEqualStrings("gain = 80%% $5\n\n[s]\nlines = %%(a)s\n\t%%%%\n", out.written());
    out.clearRetainingCapacity();
    try ini.write(&out.writer, value, .{ .dialect = extended });
    try std.testing.expectEqualStrings("gain = 80% $$5\n\n[s]\nlines = %(a)s\n\t%%\n", out.written());
    try std.testing.expectError(error.UnsupportedValue, ini.write(&out.writer, struct { DEFAULT: Section }{ .DEFAULT = .{ .lines = "" } }, .{ .dialect = basic }));
}

test "a document resolved when memory runs out leaks nothing" {
    const Sweep = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var parsed = try ini.parse(ini.Value, allocator, "[DEFAULT]\nA = one\n  two\nb = ${a}/${s:c}\n[s]\nc = ${a}$$\n[t]\nd = ${b}${b}\n", .{ .dialect = extended });
            defer parsed.deinit();
            try std.testing.expectEqualStrings("one\ntwo/one\ntwo$one\ntwo/one\ntwo$", ini.Value.text(parsed.value.section("t").?, "d").?);
        }
    };
    var no_resize: shakedown.alloc.NoResize = .init(gpa);
    try std.testing.checkAllAllocationFailures(no_resize.allocator(), Sweep.run, .{});
}

test "other dialects: inline comments, keys without values, no continuation, keys as written" {
    const inline_comments: ini.Dialect = .{ .inline_comment_prefixes = &.{ ";", "#" } };
    var a = try ini.parse(ini.Value, gpa, "k = v ; note\nl = a;b # c\n", .{ .dialect = inline_comments });
    defer a.deinit();
    try std.testing.expectEqualStrings("v", a.value.get("k").?);
    try std.testing.expectEqualStrings("a;b", a.value.get("l").?);

    const no_values: ini.Dialect = .{ .keys_without_values = true };
    const Flags = struct { verbose: ?[]const u8 = "unset", level: []const u8 };
    var b = try ini.parse(Flags, gpa, "verbose\nlevel = 2\n", .{ .dialect = no_values });
    defer b.deinit();
    try std.testing.expect(b.value.verbose == null);
    // A key with no value has none to continue.
    try std.testing.expectError(error.SyntaxError, ini.parse(ini.Value, gpa, "verbose\n  more\n", .{ .dialect = no_values }));

    const flat: ini.Dialect = .{ .continuation = false, .lowercase_keys = false };
    var c = try ini.parse(ini.Value, gpa, "Key = a\n  Other = b\n", .{ .dialect = flat });
    defer c.deinit();
    try std.testing.expectEqualStrings("a", c.value.get("Key").?);
    try std.testing.expectEqualStrings("b", c.value.get("Other").?);
}

test "keys lowercased by Unicode's full mapping, as Python's str.lower" {
    var value = try ini.parse(ini.Value, gpa, "ÉTÉ = summer\nΣΟΦΟΣ = wise\n", .{});
    defer value.deinit();
    try std.testing.expectEqualStrings("summer", value.value.get("été").?);
    // Final sigma.
    try std.testing.expectEqualStrings("wise", value.value.get("σοφος").?);
}

test "a value as the type asks: numbers in JSON's spelling, configparser's booleans, bytes" {
    const T = struct { i: i32, f: f64, b: bool, raw: []const u8 };
    var parsed = try ini.parse(T, gpa, "i = -12\nf = 2.5e3\nb = off\nraw = x\n", .{});
    defer parsed.deinit();
    try std.testing.expectEqual(-12, parsed.value.i);
    try std.testing.expectEqual(2500, parsed.value.f);
    try std.testing.expect(!parsed.value.b);
    try std.testing.expectError(error.UnexpectedType, ini.parse(T, gpa, "i = 0x10\nf = 1\nb = on\nraw = x\n", .{}));
    try std.testing.expectError(error.UnexpectedType, ini.parse(T, gpa, "i = 1\nf = 1\nb = maybe\nraw = x\n", .{}));
}

test "written: keys, then sections; continued values on tab-indented lines; nulls left out" {
    const value: Service = .{
        .name = "relay",
        .port = 8443,
        .database = .{ .url = "postgres://db/relay", .pool = 4 },
        .paths = .{ .root = "/srv", .motd = "Welcome\n\nto relay" },
    };
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try ini.write(&out.writer, value, .{});
    try std.testing.expectEqualStrings("name = relay\nport = 8443\ndebug = false\n\n[database]\nurl = postgres://db/relay\npool = 4\n\n[paths]\nroot = /srv\nmotd = Welcome\n\t\n\tto relay\n", out.written());
    var back = try ini.parse(Service, gpa, out.written(), .{});
    defer back.deinit();
    try std.testing.expectEqualStrings("Welcome\n\nto relay", back.value.paths.motd);
    try std.testing.expect(back.value.note == null);
}

test "what is not written, since it would not read back as itself" {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    // A key after a section would be read as the section's.
    try std.testing.expectError(error.UnsupportedValue, ini.write(&out.writer, struct { s: struct { a: u8 }, k: u8 }{ .s = .{ .a = 1 }, .k = 2 }, .{}));
    try std.testing.expectError(error.UnsupportedValue, ini.write(&out.writer, struct { s: struct { t: struct { a: u8 } } }{ .s = .{ .t = .{ .a = 1 } } }, .{}));
    try std.testing.expectError(error.UnsupportedValue, ini.write(&out.writer, struct { l: []const u8 = "x", s: []const u16 }{ .s = &.{ 1, 2 } }, .{}));
    try std.testing.expectError(error.UnsupportedValue, ini.write(&out.writer, struct { k: []const u8 }{ .k = "trailing " }, .{}));
    try std.testing.expectError(error.UnsupportedValue, ini.write(&out.writer, struct { k: []const u8 }{ .k = "a\n# b" }, .{}));
    try std.testing.expectError(error.UnsupportedValue, ini.write(&out.writer, struct { k: []const u8 }{ .k = "a\n" }, .{}));
    try std.testing.expectError(error.UnsupportedValue, ini.write(&out.writer, struct { k: []const u8 }{ .k = "a\nb" }, .{ .dialect = .{ .continuation = false } }));
    try std.testing.expectError(error.UnsupportedValue, ini.write(&out.writer, struct { Key: u8 }{ .Key = 1 }, .{}));
    try std.testing.expectError(error.UnsupportedValue, ini.write(&out.writer, struct { @"a=b": u8 }{ .@"a=b" = 1 }, .{}));
    try std.testing.expectError(error.UnsupportedValue, ini.write(&out.writer, struct { @"[a": []const u8 }{ .@"[a" = "b]" }, .{}));
    try std.testing.expectError(error.UnsupportedValue, ini.write(&out.writer, struct { k: f64 }{ .k = std.math.inf(f64) }, .{}));
    try std.testing.expectError(error.UnsupportedValue, ini.write(&out.writer, struct { k: []const u8 }{ .k = "a ;b" }, .{ .dialect = .{ .inline_comment_prefixes = &.{";"} } }));
    // As written where the dialect keeps keys.
    out.clearRetainingCapacity();
    try ini.write(&out.writer, struct { Key: u8 }{ .Key = 1 }, .{ .dialect = .{ .lowercase_keys = false } });
    try std.testing.expectEqualStrings("Key = 1\n", out.written());
}

test "a first key that begins with a byte-order mark is read back with it" {
    const value: ini.Value = .{ .members = &.{
        .{ .key = "\u{feff}a", .value = .{ .text = "1" } },
        .{ .key = "\u{feff}b", .value = .{ .text = "2" } },
    } };
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try ini.write(&out.writer, value, .{});
    try std.testing.expectEqualStrings("\n\u{feff}a = 1\n\u{feff}b = 2\n", out.written());
    var back = try ini.parse(ini.Value, gpa, out.written(), .{});
    defer back.deinit();
    try std.testing.expect(back.value.eql(value));
    // One with no value, where the dialect takes one.
    const bare: ini.Value = .{ .members = &.{.{ .key = "\u{feff}a", .value = .none }} };
    out.clearRetainingCapacity();
    try ini.write(&out.writer, bare, .{ .dialect = .{ .keys_without_values = true } });
    var again = try ini.parse(ini.Value, gpa, out.written(), .{ .dialect = .{ .keys_without_values = true } });
    defer again.deinit();
    try std.testing.expect(again.value.eql(bare));
}

test "a map's key or section given twice is not written, as it would not read back" {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const twice = [_]ini.Member{ .{ .key = "a", .value = .{ .text = "1" } }, .{ .key = "a", .value = .none } };
    try std.testing.expectError(error.DuplicateField, ini.write(&out.writer, ini.Value{ .members = &twice }, .{ .dialect = .{ .keys_without_values = true } }));
    const in_section = [_]ini.Member{.{ .key = "s", .value = .{ .section = &twice } }};
    try std.testing.expectError(error.DuplicateField, ini.write(&out.writer, ini.Value{ .members = &in_section }, .{ .dialect = .{ .keys_without_values = true } }));
    const sections = [_]ini.Member{ .{ .key = "s", .value = .{ .section = &.{} } }, .{ .key = "s", .value = .{ .section = &.{} } } };
    try std.testing.expectError(error.DuplicateField, ini.write(&out.writer, ini.Value{ .members = &sections }, .{}));
    // A key and a section of one name are two names, as the reader reads them;
    // a key in two sections is one in each; a key left out is not written.
    out.clearRetainingCapacity();
    const apart = [_]ini.Member{
        .{ .key = "a", .value = .none },
        .{ .key = "a", .value = .{ .text = "1" } },
        .{ .key = "s", .value = .{ .section = &.{.{ .key = "a", .value = .{ .text = "2" } }} } },
        .{ .key = "a", .value = .{ .section = &.{.{ .key = "a", .value = .{ .text = "3" } }} } },
    };
    try ini.write(&out.writer, ini.Value{ .members = &apart }, .{});
    try std.testing.expectEqualStrings("a = 1\n\n[s]\na = 2\n\n[a]\na = 3\n", out.written());
    var back = try ini.parse(ini.Value, gpa, out.written(), .{});
    defer back.deinit();
    try std.testing.expectEqual(3, back.value.members.len);
    // Past the 128th, a map's names are held on the allocator it is given.
    var many: [200]ini.Member = undefined;
    var names: [200][4]u8 = undefined;
    for (&many, &names, 0..) |*m, *name, i| {
        name.* = .{ 'k', '0' + @as(u8, @intCast(i / 100)), '0' + @as(u8, @intCast((i / 10) % 10)), '0' + @as(u8, @intCast(i % 10)) }; // safe: i under 200.
        m.* = .{ .key = name, .value = .{ .text = "v" } };
    }
    out.clearRetainingCapacity();
    try std.testing.expectError(error.OutOfMemory, ini.write(&out.writer, ini.Value{ .members = &many }, .{}));
    out.clearRetainingCapacity();
    try ini.write(&out.writer, ini.Value{ .members = &many }, .{ .gpa = gpa });
    many[199].key = "k000";
    try std.testing.expectError(error.DuplicateField, ini.write(&out.writer, ini.Value{ .members = &many }, .{ .gpa = gpa }));
}

test "ini.Value written and read back, keys with no value where the dialect takes them" {
    const d: ini.Dialect = .{ .keys_without_values = true };
    var value = try ini.parse(ini.Value, gpa, "top = 1\nflag\n\n[s]\nk = a\n  b\nempty =\n", .{ .dialect = d });
    defer value.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try ini.write(&out.writer, value.value, .{ .dialect = d });
    try std.testing.expectEqualStrings("top = 1\nflag\n\n[s]\nk = a\n\tb\nempty =\n", out.written());
    var back = try ini.parse(ini.Value, gpa, out.written(), .{ .dialect = d });
    defer back.deinit();
    try std.testing.expect(back.value.eql(value.value));
}

test "a failure's place: its line and column" {
    var diagnostics: core.Diagnostics = .{};
    try std.testing.expectError(error.SyntaxError, ini.parse(ini.Value, gpa, "a = 1\n[s]\nnot a pair\n", .{ .diagnostics = &diagnostics }));
    try std.testing.expectEqual(3, diagnostics.line);
}

//=========================================================================
// Properties.
//=========================================================================

const dialects = [_]ini.Dialect{
    .{},
    .{ .inline_comment_prefixes = &.{ ";", "#" }, .keys_without_values = true },
    .{ .continuation = false, .lowercase_keys = false, .delimiters = ":" },
};
/// Dialects that resolve: what one reads may be text that no value is written as.
const resolving = [_]ini.Dialect{
    .{ .interpolation = .basic, .default_section = "a" },
    .{ .interpolation = .extended, .default_section = "b", .keys_without_values = true },
};
const alphabet = "ab_ -[]=:;#\t\nÉé.%$";

fn generatedText(case: *shakedown.Case, max: usize) ![]const u8 {
    const n = gen.intRange(case.source, usize, 0, max);
    const out = try case.gpa.alloc(u8, n * 2);
    var len: usize = 0;
    for (0..n) |_| {
        const c = alphabet[gen.intRange(case.source, usize, 0, alphabet.len - 1)];
        // É and é are two bytes each: a byte of either is a whole one of them.
        if (c >= 0x80) {
            const ch: []const u8 = if (gen.boolean(case.source)) "É" else "é";
            @memcpy(out[len..][0..ch.len], ch);
            len += ch.len;
        } else {
            out[len] = c;
            len += 1;
        }
    }
    return out[0..len];
}
fn generatedMembers(case: *shakedown.Case, sections: bool) ![]const ini.Member {
    const n = gen.intRange(case.source, usize, 0, 4);
    const members = try case.gpa.alloc(ini.Member, n);
    for (members) |*m| {
        m.key = try generatedText(case, 6);
        m.value = switch (gen.weighted(case.source, if (sections) &.{ 4, 1, 2 } else &.{ 4, 1, 0 })) {
            0 => .{ .text = try generatedText(case, 12) },
            1 => .none,
            else => .{ .section = try generatedMembers(case, false) },
        };
    }
    return members;
}

/// A generated document that writes reads back as itself, in each dialect.
fn roundTrip(_: void, case: *shakedown.Case) anyerror!void {
    const value: ini.Value = .{ .members = try generatedMembers(case, true) };
    for (dialects ++ resolving) |d| {
        var out: std.Io.Writer.Allocating = .init(case.gpa);
        defer out.deinit();
        ini.write(&out.writer, value, .{ .dialect = d }) catch |err| switch (err) {
            error.UnsupportedValue, error.DuplicateField => continue,
            else => return err,
        };
        case.note("written:\n{s}", .{out.written()});
        var back = try ini.parse(ini.Value, case.gpa, out.written(), .{ .dialect = d });
        defer back.deinit();
        var expected = value;
        if (!d.keys_without_values) expected = try withoutNones(case.gpa, value);
        try std.testing.expect(back.value.eql(expected));
    }
}
/// `value` without its keys with no value, which a dialect without them leaves out.
fn withoutNones(a: std.mem.Allocator, value: ini.Value) !ini.Value {
    return .{ .members = try keep(a, value.members) };
}
fn keep(a: std.mem.Allocator, members: []const ini.Member) ![]const ini.Member {
    var kept: std.ArrayList(ini.Member) = .empty;
    for (members) |m| switch (m.value) {
        .none => {},
        .section => |s| try kept.append(a, .{ .key = m.key, .value = .{ .section = try keep(a, s) } }),
        .text => try kept.append(a, m),
    };
    return kept.items;
}

test "fuzz: generated documents that write read back as themselves, in each dialect" {
    try shakedown.check(gpa, {}, roundTrip, .{ .cases = 1500 });
}

const examples = [_][]const u8{
    "# c\na = 1\nB: two\n\n[s]\nk = v\n  more\n\n  after blank\n; c\n[t]\n",
    "[a]b]\nx = %(y)s\n[DEFAULT]\nflag\n",
    "k = v ; not a comment\n\t[x]\n  y = z\n",
};
fn anyBytes(_: void, case: *shakedown.Case) anyerror!void {
    var buffer: [200]u8 = undefined;
    const input = gen.mutated(case.source, &buffer, &examples);
    case.note("input: {s}", .{input});
    case.note("bytes: {x}", .{input});
    for (dialects) |d| {
        var parsed = ini.parse(ini.Value, case.gpa, input, .{ .dialect = d, .limits = .{ .work = 1 << 16 } }) catch continue;
        defer parsed.deinit();
        // What is read writes, and reads back as itself.
        var out: std.Io.Writer.Allocating = .init(case.gpa);
        defer out.deinit();
        try ini.write(&out.writer, parsed.value, .{ .dialect = d });
        var back = try ini.parse(ini.Value, case.gpa, out.written(), .{ .dialect = d });
        defer back.deinit();
        try std.testing.expect(back.value.eql(parsed.value));
    }
}
const referring = [_][]const u8{
    "a = %(b)s!\nb = 1%%\n[s]\nc = %(a)s\n[a]\nd = %(c)s\nb = 2\n",
    "a = ${b}!\nb = 1$$\n[s]\nc = ${b:d}\nflag\n[b]\nd = ${a}\na = 2\n",
};
fn anyReferences(_: void, case: *shakedown.Case) anyerror!void {
    var buffer: [200]u8 = undefined;
    const input = gen.mutated(case.source, &buffer, &referring);
    case.note("input: {s}", .{input});
    case.note("bytes: {x}", .{input});
    for (resolving) |d| {
        var parsed = ini.parse(ini.Value, case.gpa, input, .{ .dialect = d, .limits = .{ .work = 1 << 16 } }) catch continue;
        defer parsed.deinit();
        var out: std.Io.Writer.Allocating = .init(case.gpa);
        defer out.deinit();
        // What is put together of others may have white space at a line's end, say.
        ini.write(&out.writer, parsed.value, .{ .dialect = d }) catch |err| switch (err) {
            error.UnsupportedValue => continue,
            else => return err,
        };
        var back = try ini.parse(ini.Value, case.gpa, out.written(), .{ .dialect = d });
        defer back.deinit();
        try std.testing.expect(back.value.eql(parsed.value));
    }
}

test "fuzz: any bytes are a document or refused, and a document read writes and reads back as itself" {
    try shakedown.check(gpa, {}, anyBytes, .{
        .cases = 3000,
        .regressions = &.{
            // `[]`, too short to be a section header, read as a key with no value, which the
            // writer refused as one.
            "0:1:2:4:11:5:1:5d",
        },
    });
}

test "fuzz: any bytes are resolved or refused, and what is written of them reads back as itself" {
    try shakedown.check(gpa, {}, anyReferences, .{ .cases = 3000 });
}

test "a map's keys spelled on their serializer's stack are held past the call that spelled them" {
    const maps = fixtures.stackKeyed("");
    var buffer: [64]u8 = undefined;
    var output = std.Io.Writer.fixed(&buffer);
    try ini.write(&output, maps[0], .{});
    try std.testing.expectEqualStrings("a = 1\nb = 2\n", output.buffered());
    output = std.Io.Writer.fixed(&buffer);
    try std.testing.expectError(error.DuplicateField, ini.write(&output, maps[1], .{}));
}

test "names are told apart in work charged, whatever their hashes" {
    const dialect: ini.Dialect = .{ .lowercase_keys = false };
    const limits: core.Limits = .{ .work = 1 << 20 };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const texts = try fixtures.collidingTexts(arena.allocator(), "", 200);
    var input: std.Io.Writer.Allocating = .init(gpa);
    defer input.deinit();
    for (texts) |text| try input.writer.print("{s} = 1\n", .{text});
    try std.testing.expectError(error.WorkLimit, ini.parse(ini.Value, gpa, input.written(), .{ .dialect = dialect, .limits = limits }));
    var parsed = try ini.parse(ini.Value, gpa, input.written(), .{ .dialect = dialect });
    defer parsed.deinit();
    try std.testing.expectEqual(200, parsed.value.members.len);
    input.clearRetainingCapacity();
    for (texts) |text| try input.writer.print("[{s}]\n", .{text});
    try std.testing.expectError(error.WorkLimit, ini.parse(ini.Value, gpa, input.written(), .{ .dialect = dialect, .limits = limits }));
}
