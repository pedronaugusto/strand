//! JSON on strand's shared type mapping and ownership core.
const std = @import("std");
const limit = @import("../core/limit.zig");
const core = @import("../core.zig");
const aegis = @import("aegis");
const std_value = @import("std_value.zig");
const decoding = @import("Decoder.zig");
const tape = @import("tape.zig");
const encoding = @import("Encoder.zig");
const indent = @import("indent.zig");
const escaping = @import("escape.zig");
const route = @import("route.zig");
const object_members = @import("members.zig");
const looking = @import("lookup.zig");
const control = @import("control.zig");
const work = @import("../core/work.zig");
/// This file, for the namespaces below that declare its names again.
const api = @This();
pub const Format = decoding.Format;
pub const capabilities = decoding.capabilities;
/// One JSON value kept as its bytes: checked when it is read, written back as
/// it came, and parsed when it is wanted. A carried payload, a request handed
/// on, the part of a record a reader only routes.
pub const Raw = struct {
    /// One complete JSON value, with nothing before or after it.
    bytes: []const u8,

    pub const StrandRawFormat = Format;
    pub const strand = .{ .fields = .{ .bytes = .{ .as = .bytes } } };
    /// JSON `null`, as a default: `data: strand.json.Raw = .null`.
    pub const @"null": Raw = .{ .bytes = "null" };

    pub fn strandDeserialize(access: anytype) @TypeOf(access.*).Error!Raw {
        return .{ .bytes = try access.raw(Format) };
    }
    pub fn strandSerialize(self: Raw, access: anytype) @TypeOf(access.*).Error!void {
        try access.raw(Format, self.bytes);
    }

    /// `value` written by `write`, as a `Raw` on `gpa`. The bytes are one
    /// allocation of exactly their length: `gpa.free(raw.bytes)` returns it.
    /// What writing holds beside them is on `options.gpa`, or on `gpa` where
    /// that is null.
    pub fn encode(gpa: std.mem.Allocator, value: anytype, options: WriteOptions) (WriteError(@TypeOf(value)) || std.mem.Allocator.Error)!Raw {
        var with = options;
        with.gpa = options.gpa orelse gpa;
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        _ = emit(false, &out.writer, value, with, false) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err;
        return .{ .bytes = try out.toOwnedSlice() };
    }

    /// The value, as a `T`: `parseLeaky` over the bytes, with its options and its
    /// ownership. Strings with no escape point into `raw.bytes`, so they live as
    /// long as those do.
    pub fn parse(raw: Raw, comptime T: type, arena: std.mem.Allocator, options: ParseOptions) ParseError(T)!T {
        return parseLeaky(T, arena, raw.bytes, options);
    }
};
pub const Parsed = core.Parsed;
pub const Value = @import("Value.zig").Value;
/// What a record's member given twice does, or an object's key read as a map's:
/// refused, the first kept, or the last. `core.Duplicates` without its `merge`,
/// which a reading is compiled for (`Shape.duplicates`).
pub const Duplicates = enum { reject, first, last };
/// How JSON is read, what bounds it and where it reports. Given at run time;
/// copied, never kept. The defaults read strictly, because a dropped field or
/// a key given twice is more often a mistake than a wish.
pub const ParseOptions = struct {
    limits: core.Limits = .{},
    /// A member no field names is passed over, where it is refused.
    ignore_unknown_fields: bool = false,
    /// A record's member, or an object's key read as a map's, given twice:
    /// refused, kept `.first`, or kept `.last`, for every record and map. A
    /// type's own `strand.duplicates` is not read here: only a `Reading` whose
    /// `Shape.duplicates` is `.by_type` reads it.
    duplicates: Duplicates = .reject,
    /// A member's name matched to a field `.exact`ly, or exactly first and
    /// then by case folding (`.fold_case`, `core.Names`).
    names: core.Names = .exact,
    /// An integer: any number whose value is whole (`1.0`, `1e2`), or
    /// `.digits` alone, a minus only for a signed type.
    integers: core.Integers = .whole,
    /// A string with a byte that is not UTF-8 or a surrogate escape without
    /// its pair: refused, or read with each as U+FFFD (`.replace`). Map keys
    /// and member names are read so too; a `Raw` keeps its bytes as written.
    invalid_unicode: core.InvalidUnicode = .refuse,
    /// What a `Raw` is held to: what every value is (`.strict`), or being JSON
    /// and nothing more (`.syntax`, `core.RawCheck`), whatever its depth, the
    /// length of its numbers and the members it gives twice. What is read into
    /// any other type is held to `limits` and `duplicates` either way.
    raw: core.RawCheck = .strict,
    /// Written during the call only.
    diagnostics: ?*core.Diagnostics = null,
};
/// `ParseOptions` of a `Reading` whose shape says what a member given twice
/// does: every field but `duplicates`, each as it is there.
const ShapedParseOptions = struct {
    limits: core.Limits = .{},
    ignore_unknown_fields: bool = false,
    names: core.Names = .exact,
    integers: core.Integers = .whole,
    invalid_unicode: core.InvalidUnicode = .refuse,
    raw: core.RawCheck = .strict,
    diagnostics: ?*core.Diagnostics = null,
};
/// The two choices that change which code is compiled.
pub const Shape = struct {
    /// What a member given twice does: `ParseOptions.duplicates` says
    /// (`.per_parse`); each record's `strand.duplicates` does, refused where
    /// it declares nothing, and a map's keys are all kept (`.by_type`); or it
    /// is read into what the first left (`.merge`, `core.Duplicates.merge`).
    duplicates: enum { per_parse, by_type, merge } = .per_parse,
    /// `null` where the type has none: refused, or `.keep` the value as it is
    /// (`core.Nulls`).
    nulls: core.Nulls = .refuse,
};
/// Which reader a parse takes: the tape where it fits and else the input
/// streamed (`either`, every parse's), or one of them, for the test that
/// holds them to the same answers.
pub const Backend = enum { either, stream, tape };
fn Dialect(comptime T: type, comptime grammar: decoding.Grammar, comptime reading: core.Reading) type {
    const Wire = decoding.Dialect(grammar);
    const Reader = tape.Reader(grammar);
    return struct {
        pub const Error = @typeInfo(@TypeOf(core.decodeAs(T, @as(core.SeedOf(T), undefined), @as(*Wire, undefined), @as(*core.Context, undefined), reading))).error_union.error_set ||
            @typeInfo(@TypeOf(core.decodeAs(T, @as(core.SeedOf(T), undefined), @as(*Reader, undefined), @as(*core.Context, undefined), reading))).error_union.error_set;
        /// What the parse makes: `T`, or a seed's value.
        pub const Made = core.Out(T, Wire, reading);
        /// The parse's value in a type of its own, as aegis's boundary marker
        /// asks of what it refines, whatever `T` is.
        const Refined = struct { value: Made };
        const RefinedPrefix = struct { value: Prefix(T) };
        /// What a parse carries past the boundary: its context and its seed.
        const Run = struct { c: *core.Context, seed: core.SeedOf(T) };
        /// Where bytes enter the JSON reader: through aegis's boundary marker
        /// (`input.Untrusted`), its one checked boundary, past which what it
        /// reads is the parse's.
        fn run(c: *core.Context, input: []const u8) Error!Made {
            return runBy(c, input, .either);
        }
        fn runBy(c: *core.Context, input: []const u8, comptime backend: Backend) Error!Made {
            return runSeeded(c, input, .{}, backend);
        }
        pub fn runSeeded(c: *core.Context, input: []const u8, seed: core.SeedOf(T), comptime backend: Backend) Error!Made {
            // `descriptor.same` and the decoder's `zero` recurse over T's own fields and children, as deep as T nests when strand compiles, never as deep as the input
            return (try aegis.input.Untrusted([]const u8).init(input).parse(Run{ .c = c, .seed = seed }, Checked(backend).checked)).value;
        }
        /// The decoder with its seed, as acquisition calls it.
        pub const Runner = struct {
            seed: core.SeedOf(T),
            pub fn run(self: Runner, c: *core.Context, input: []const u8) Error!Made {
                return runSeeded(c, input, self.seed, .either);
            }
        };
        fn Checked(comptime backend: Backend) type {
            return struct {
                fn checked(r: Run, input: []const u8) Error!Refined {
                    return .{ .value = try parsed(r.c, input, r.seed, backend) };
                }
            };
        }
        /// The value of `input`, read off its tape where the tape fits
        /// (`tape.fits`) and its regions can be reserved, else off the input.
        fn parsed(c: *core.Context, input: []const u8, seed: core.SeedOf(T), comptime backend: Backend) Error!Made {
            work.parse();
            try c.input(input.len);
            if (backend != .stream) {
                var small: tape.Small = undefined;
                if (tape.fits(c, input.len)) |sizes| if (try tape.write(grammar, c, input, sizes, &small)) |written| {
                    var held = written;
                    defer held.deinit();
                    var reader: Reader = undefined;
                    reader.init(c, &held, input);
                    defer reader.deinit();
                    return core.decodeAs(T, seed, &reader, c, reading) catch |err| {
                        if (err == error.OutOfMemory and c.allocation_limited) return error.AllocationLimit;
                        return err;
                    };
                };
                // Only the differential test asks for the tape alone.
                if (backend == .tape) return error.OutOfMemory;
            }
            var decoder: Wire = undefined;
            decoder.init(c, input);
            defer decoder.deinit();
            const result = core.decodeAs(T, seed, &decoder, c, reading) catch |err| {
                if (err == error.OutOfMemory and c.allocation_limited) return error.AllocationLimit;
                return err;
            };
            return result;
        }
        /// A value at the front of `input`, and where it ended: what comes
        /// after it is the caller's.
        fn front(c: *core.Context, input: []const u8) Error!Prefix(T) {
            return (try aegis.input.Untrusted([]const u8).init(input).parse(c, checkedFront)).value;
        }
        fn checkedFront(c: *core.Context, input: []const u8) Error!RefinedPrefix {
            return .{ .value = try parsedFront(c, input) };
        }
        fn parsedFront(c: *core.Context, input: []const u8) Error!Prefix(T) {
            work.parse();
            try c.input(input.len);
            var decoder: Wire = undefined;
            decoder.init(c, input);
            defer decoder.deinit();
            var cursor: core.Cursor(Wire, reading) = .{ .backend = &decoder, .context = c };
            const value = cursor.readFresh(T, .{}) catch |err| {
                if (err == error.OutOfMemory and c.allocation_limited) return error.AllocationLimit;
                return err;
            };
            return .{ .value = value, .end = decoder.rootEnd() orelse return error.SyntaxError };
        }
    };
}
/// Everything a parse is, in one dialect (`grammar`) and one shape: `json`,
/// `jsonc`, `json5` and every `Reading` of them name what is here. The options
/// are the context's at run time; only `reading` selects code, so the parses
/// of one `T` share one decoder whatever their options say.
pub fn Of(comptime grammar: decoding.Grammar, comptime shape: Shape) type {
    return struct {
        pub const Options = if (shape.duplicates == .per_parse) ParseOptions else ShapedParseOptions;
        /// The record paths compiled for this shape. It covers what any
        /// `Options` accept, because none of their fields can ask for merging
        /// or for a null kept.
        pub const reading: core.Reading = .of(acceptance(.{}));

        /// What `options` accept, as the core reads it.
        pub fn acceptance(options: Options) core.Acceptance {
            return .{
                .reject_unknown_fields = !options.ignore_unknown_fields,
                .duplicates = switch (shape.duplicates) {
                    .per_parse => switch (options.duplicates) {
                        .reject => .reject,
                        .first => .first,
                        .last => .last,
                    },
                    .by_type => null,
                    .merge => .merge,
                },
                .names = options.names,
                .nulls = shape.nulls,
                .integers = options.integers,
                .invalid_unicode = options.invalid_unicode,
                .raw = options.raw,
            };
        }

        /// Everything reading a `T` can fail with. `T` may be `core.Seeded(Seed)`.
        pub fn Error(comptime T: type) type {
            return Dialect(T, grammar, reading).Error || core.DecodeError;
        }

        /// Clears `diagnostics` for a new parse and names the format read:
        /// JSONC is JSON with comments.
        fn announce(diagnostics: ?*core.Diagnostics) void {
            const d = diagnostics orelse return;
            d.* = .{};
            d.format = if (grammar == .json5) "json5" else "json";
        }
        fn context(arena: std.mem.Allocator, options: Options) core.Context {
            announce(options.diagnostics);
            var c = core.Context.init(arena, options.limits, .borrowed);
            c.acceptance = acceptance(options);
            c.diagnostics = options.diagnostics;
            return c;
        }
        fn acquire(comptime T: type, seed: core.SeedOf(T), comptime ownership: core.Ownership, gpa: std.mem.Allocator, input: []const u8, options: Options) Error(T)!Parsed(Dialect(T, grammar, reading).Made) {
            announce(options.diagnostics);
            const acquisition: core.AcquisitionOptions = .{
                .limits = options.limits,
                .acceptance = acceptance(options),
                .diagnostics = options.diagnostics,
            };
            return core.acquire(Dialect(T, grammar, reading).Made, ownership, gpa, input, acquisition, Dialect(T, grammar, reading).Runner{ .seed = seed });
        }

        /// `input` as a `T`, owned by the returned `Parsed`. Strings with nothing to
        /// unescape point into `input`, which must outlive the result.
        pub fn parse(comptime T: type, gpa: std.mem.Allocator, input: []const u8, options: Options) Error(T)!Parsed(T) {
            return acquire(T, core.unseeded(T), .borrowed, gpa, input, options);
        }
        /// `parse`, with every string copied: the result is independent of `input`.
        pub fn parseOwned(comptime T: type, gpa: std.mem.Allocator, input: []const u8, options: Options) Error(T)!Parsed(T) {
            return acquire(T, core.unseeded(T), .owned, gpa, input, options);
        }
        /// `base` with what `input` names in its place (`core.Over`): defaults, a file
        /// over them, and another over both. The result is a value of its own, and
        /// `base` is as it was and may be freed; `input` outlives the result, as `parse`'s does.
        pub fn parseOver(comptime T: type, gpa: std.mem.Allocator, base: T, input: []const u8, options: Options) Error(T)!Parsed(T) {
            return acquire(core.Seeded(core.Over(T)), .{ .base = base }, .borrowed, gpa, input, options);
        }
        /// `parseOver`, independent of `input`: every retained span is copied.
        pub fn parseOverOwned(comptime T: type, gpa: std.mem.Allocator, base: T, input: []const u8, options: Options) Error(T)!Parsed(T) {
            return acquire(core.Seeded(core.Over(T)), .{ .base = base }, .owned, gpa, input, options);
        }
        /// `input` as a `T` on the caller's arena, which with `input` must
        /// outlive it. Bounds requests per operation; the arena's backing and
        /// reset are the caller's.
        pub fn parseLeaky(comptime T: type, arena: std.mem.Allocator, input: []const u8, options: Options) Error(T)!T {
            var c = context(arena, options);
            if (limit.exceeds(input.len, options.limits.input_bytes)) return error.InputLimit;
            return Dialect(T, grammar, reading).run(&c, input);
        }
        /// `parseLeaky` with every string copied onto `arena`, which alone must
        /// outlive the result: what a reader of a stream hands out, its input gone
        /// by the next value.
        pub fn parseLeakyOwned(comptime T: type, arena: std.mem.Allocator, input: []const u8, options: Options) Error(T)!T {
            var c = context(arena, options);
            c.ownership = .owned;
            if (limit.exceeds(input.len, options.limits.input_bytes)) return error.InputLimit;
            return Dialect(T, grammar, reading).run(&c, input);
        }
        /// What `seed` makes of `input`: a seed reads with state its type alone cannot
        /// carry (`core.deserializeSeeded`), and hands each nested value a seed of its own.
        pub fn parseLeakySeeded(seed: anytype, arena: std.mem.Allocator, input: []const u8, options: Options) Error(core.Seeded(@TypeOf(seed)))!Dialect(core.Seeded(@TypeOf(seed)), grammar, reading).Made {
            var c = context(arena, options);
            if (limit.exceeds(input.len, options.limits.input_bytes)) return error.InputLimit;
            return Dialect(core.Seeded(@TypeOf(seed)), grammar, reading).runSeeded(&c, input, seed, .either);
        }
        /// `parseLeaky` of the value at the front of `input`, where what follows it is
        /// the caller's, as a stream decoder reads one value and leaves the rest: a
        /// pretty JSON Lines record is read this way out of the bytes buffered behind
        /// it, across the line breaks inside it.
        pub fn parsePrefixLeaky(comptime T: type, arena: std.mem.Allocator, input: []const u8, options: Options) Error(T)!Prefix(T) {
            var c = context(arena, options);
            if (limit.exceeds(input.len, options.limits.input_bytes)) return error.InputLimit;
            return Dialect(T, grammar, reading).front(&c, input);
        }
        /// Bounded bridge with standard dynamic numeric alternatives and standard owner.
        /// Its arena holds the value and its text alone; the stable standard owner permits
        /// managed Array mutation.
        pub fn parseStdValue(gpa: std.mem.Allocator, input: []const u8, options: Options) core.DecodeError!std.json.Parsed(std.json.Value) {
            announce(options.diagnostics);
            return std_value.acquire(Dialect(core.Seeded(std_value.Read), grammar, reading), gpa, input, .{
                .limits = options.limits,
                .acceptance = acceptance(options),
                .diagnostics = options.diagnostics,
            });
        }
        /// `parseLeaky` by the reader `backend` names: the differential test's.
        pub fn parseLeakyWith(comptime T: type, comptime backend: Backend, arena: std.mem.Allocator, input: []const u8, options: Options) Error(T)!T {
            var c = context(arena, options);
            if (limit.exceeds(input.len, options.limits.input_bytes)) return error.InputLimit;
            return Dialect(T, grammar, reading).runBy(&c, input, backend);
        }
        /// Writes `input`'s tape and drops it: what the differential test asks of
        /// writing alone, the syntax and wire limits it finds.
        pub fn writeTapeOnly(arena: std.mem.Allocator, input: []const u8, options: Options) core.DecodeError!void {
            var c = context(arena, options);
            var small: tape.Small = undefined;
            var written = (try tape.write(grammar, &c, input, tape.fits(&c, input.len) orelse return error.OutOfMemory, &small)) orelse return error.OutOfMemory;
            written.deinit();
        }
    };
}
/// JSON as `ParseOptions` has it: the shape every parse here takes.
const Json = Of(.json, .{});
pub const ParseError = Json.Error;
pub const parse = Json.parse;
pub const parseOwned = Json.parseOwned;
pub const parseOver = Json.parseOver;
pub const parseOverOwned = Json.parseOverOwned;
pub const parseLeaky = Json.parseLeaky;
pub const parseLeakyOwned = Json.parseLeakyOwned;
pub const parseLeakySeeded = Json.parseLeakySeeded;
pub const parsePrefixLeaky = Json.parsePrefixLeaky;
pub const parseStdValue = Json.parseStdValue;
/// The same namespace for another shape: `Format`, `capabilities`, `Raw`,
/// `Value`, `Parsed`, `ParseOptions`, `ParseError` and the parse functions.
/// `Reading(.{})` has the namespace's own functions. Where the shape says what
/// a member given twice does, `ParseOptions` has no `duplicates`.
///
/// Go's `encoding/json` reads as `Reading(.{ .duplicates = .merge, .nulls =
/// .keep })` under `.names = .fold_case, .integers = .digits,
/// .invalid_unicode = .replace` with unknown fields ignored.
pub fn Reading(comptime shape: Shape) type {
    const Shaped = Of(.json, shape);
    return struct {
        pub const Format = api.Format;
        pub const capabilities = api.capabilities;
        pub const Raw = api.Raw;
        pub const Value = api.Value;
        pub const Parsed = api.Parsed;
        pub const ParseOptions = Shaped.Options;
        pub const ParseError = Shaped.Error;
        pub const parse = Shaped.parse;
        pub const parseOwned = Shaped.parseOwned;
        pub const parseOver = Shaped.parseOver;
        pub const parseOverOwned = Shaped.parseOverOwned;
        pub const parseLeaky = Shaped.parseLeaky;
        pub const parseLeakyOwned = Shaped.parseLeakyOwned;
        pub const parseLeakySeeded = Shaped.parseLeakySeeded;
        pub const Prefix = api.Prefix;
        pub const parsePrefixLeaky = Shaped.parsePrefixLeaky;
        pub const parseStdValue = Shaped.parseStdValue;
    };
}
/// `Reading` of JSONC or JSON5: the prefix and `std.json.Value` parses are
/// JSON's alone.
fn DialectReading(comptime grammar: decoding.Grammar, comptime shape: Shape) type {
    const Shaped = Of(grammar, shape);
    return struct {
        pub const Format = api.Format;
        pub const capabilities = api.capabilities;
        pub const Raw = api.Raw;
        pub const Value = api.Value;
        pub const Parsed = api.Parsed;
        pub const ParseOptions = Shaped.Options;
        pub const ParseError = Shaped.Error;
        pub const parse = Shaped.parse;
        pub const parseOwned = Shaped.parseOwned;
        pub const parseOver = Shaped.parseOver;
        pub const parseOverOwned = Shaped.parseOverOwned;
        pub const parseLeaky = Shaped.parseLeaky;
        pub const parseLeakyOwned = Shaped.parseLeakyOwned;
        pub const parseLeakySeeded = Shaped.parseLeakySeeded;
    };
}
/// JSONC, the JSON of editors' settings and `tsconfig.json`: `//` and
/// `/* */` comments wherever whitespace may be, and a comma after a
/// container's last member or element, read with JSON's options and promises.
/// A `Raw` read from JSONC keeps its comments, so it is JSONC too. There is no
/// JSONC writer: what is written is JSON.
pub const jsonc = struct {
    const Shaped = Of(.jsonc, .{});
    pub const Format = api.Format;
    pub const capabilities = api.capabilities;
    pub const Raw = api.Raw;
    pub const Value = api.Value;
    pub const Parsed = api.Parsed;
    pub const Duplicates = api.Duplicates;
    pub const ParseOptions = api.ParseOptions;
    /// `json.ParseError` of JSONC.
    pub const ParseError = Shaped.Error;
    /// `json.parse` of JSONC.
    pub const parse = Shaped.parse;
    /// `json.parseOwned` of JSONC.
    pub const parseOwned = Shaped.parseOwned;
    pub const parseOver = Shaped.parseOver;
    pub const parseOverOwned = Shaped.parseOverOwned;
    /// `json.parseLeaky` of JSONC.
    pub const parseLeaky = Shaped.parseLeaky;
    /// `json.parseLeakyOwned` of JSONC.
    pub const parseLeakyOwned = Shaped.parseLeakyOwned;
    /// `json.parseLeakySeeded` of JSONC.
    pub const parseLeakySeeded = Shaped.parseLeakySeeded;
    pub const Shape = api.Shape;
    /// `json.Reading` of JSONC.
    pub fn Reading(comptime shape: api.Shape) type {
        return DialectReading(.jsonc, shape);
    }
};
/// JSON5 (json5.org), JSON for people to write: JSONC's comments and final
/// commas, and keys as ECMAScript identifier names, strings in single quotes
/// and continued across lines, ECMAScript's escapes (`\v`, `\0`, `\xHH`, any
/// other character as itself), numbers in hexadecimal, with a plus, with a
/// point and no digits on one side of it, `Infinity` and `NaN`, and Unicode's
/// space separators as white space. Read with JSON's options and promises:
/// a key given twice is refused unless `duplicates` says otherwise, and a
/// string that is not Unicode refused unless `invalid_unicode` does. A number
/// stays its lexeme in a `Value`, so a JSON5 spelling of one writes as JSON5
/// and not as JSON. A `Raw` read from JSON5 keeps its text, so it is JSON5.
pub const json5 = struct {
    const Shaped = Of(.json5, .{});
    pub const Format = api.Format;
    pub const capabilities = api.capabilities;
    pub const Raw = api.Raw;
    pub const Value = api.Value;
    pub const Parsed = api.Parsed;
    pub const Duplicates = api.Duplicates;
    pub const ParseOptions = api.ParseOptions;
    /// `json.ParseError` of JSON5.
    pub const ParseError = Shaped.Error;
    /// `json.parse` of JSON5.
    pub const parse = Shaped.parse;
    /// `json.parseOwned` of JSON5.
    pub const parseOwned = Shaped.parseOwned;
    pub const parseOver = Shaped.parseOver;
    pub const parseOverOwned = Shaped.parseOverOwned;
    /// `json.parseLeaky` of JSON5.
    pub const parseLeaky = Shaped.parseLeaky;
    /// `json.parseLeakyOwned` of JSON5.
    pub const parseLeakyOwned = Shaped.parseLeakyOwned;
    /// `json.parseLeakySeeded` of JSON5.
    pub const parseLeakySeeded = Shaped.parseLeakySeeded;
    pub const Shape = api.Shape;
    /// `json.Reading` of JSON5.
    pub fn Reading(comptime shape: api.Shape) type {
        return DialectReading(.json5, shape);
    }
    pub const WriteOptions = api.WriteOptions;
    /// Everything writing a `T` as JSON5 can fail with.
    pub fn WriteError(comptime T: type) type {
        return WriteErrorOf(T, true);
    }
    /// `json.write` as JSON5: the same text, but that a float JSON has no
    /// spelling for is written `Infinity`, `-Infinity` or `NaN` and not
    /// refused, and a `Value`'s number or a `Raw` is checked as JSON5. A
    /// `Raw`'s comments are written with it, a `//` one with the line break
    /// that ends it. `WriteOptions.gpa` says which values are refused where it
    /// is null.
    pub fn write(output: *std.Io.Writer, value: anytype, options: api.WriteOptions) WriteErrorOf(@TypeOf(value), true)!void {
        return writeDialect(true, output, value, options);
    }
};
/// A value read from the front of some bytes, and where it ended.
pub fn Prefix(comptime T: type) type {
    return struct { value: T, end: usize };
}

/// How written JSON is laid out: on one line, or indented as `std.json`
/// indents it, a member or an item to a line.
pub const Whitespace = enum { minified, indent_1, indent_2, indent_3, indent_4, indent_8, indent_tab };
pub const WriteOptions = struct {
    limits: core.Limits = .{},
    /// What a write holds past its own storage; all of it is given back before
    /// the call returns. With none, a value that needs it is refused with
    /// `error.OutOfMemory`, wherever in the value the need arises:
    ///
    /// - containers nested past 128 levels, in a `Raw` too, or past 1024 in a
    ///   `Raw` written under `.raw = .syntax`;
    /// - more than 128 keys, or 4 KiB of key bytes, in the maps open at once,
    ///   a `Value`'s objects among them, held to refuse one given twice;
    /// - more than 128 names in the objects open at once in a `Raw`;
    /// - text past 1 KiB made for a field's `as`.
    ///
    /// A struct's own fields are not held, so a record of a fixed shape needs
    /// none. A value whose shape its writer does not decide, such as one the
    /// writer's own caller supplies, is written with an allocator.
    gpa: ?std.mem.Allocator = null,
    whitespace: Whitespace = .minified,
    /// What a null optional field is: written as `null`, or left out of its
    /// record. A log that is read by a reader with defaults is smaller left out,
    /// and a field can say the same for itself with `.omit = .null_value`.
    nulls: Nulls = .write,
    /// What a `Raw` is held to before its bytes are written, as
    /// `ParseOptions.raw` has it: what is written under `.syntax` is read back
    /// under `.syntax`. A `Value`'s number is held to `limits` either way.
    raw: core.RawCheck = .strict,
    /// What is escaped that JSON has no need to, for a document that stands in
    /// a page of HTML or goes where only ASCII does. `limits` count the document
    /// as it is without.
    escape: Escape = .{},
    /// Every object's members in the order of their names' bytes, a record's
    /// fields, a map's entries and a `Raw`'s members alike, so that one value is
    /// one text whatever order it was made in. The document is written, read
    /// and written again, held in `gpa` between: a `Raw`'s strings are spelled
    /// as `write` spells them, its comments are gone, and a name given twice
    /// in one is refused under `raw = .syntax` too.
    sort_names: bool = false,
    pub const Nulls = enum { write, omit };
};
pub const Escape = escaping.Escape;
/// Everything writing a `T` can fail with.
pub fn WriteError(comptime T: type) type {
    return WriteErrorOf(T, false);
}
fn WriteErrorOf(comptime T: type, comptime json5_text: bool) type {
    return @typeInfo(@TypeOf(core.serialize(if (T == std.json.Value) @as(Value, undefined) else @as(T, undefined), @as(*encoding.Dialect(json5_text), undefined), @as(*core.Context, undefined)))).error_union.error_set || std.Io.Writer.Error;
}
/// Writes `value` as checked JSON. Output is published a stage at a time, so a
/// failure can leave a prefix in `output`; encode into a fixed or allocating
/// writer first where nothing must reach the sink unless all of it does.
/// `WriteOptions.gpa` says which values are refused where it is null.
pub fn write(output: *std.Io.Writer, value: anytype, options: WriteOptions) WriteError(@TypeOf(value))!void {
    return writeDialect(false, output, value, options);
}
fn writeDialect(comptime json5_text: bool, output: *std.Io.Writer, value: anytype, options: WriteOptions) WriteErrorOf(@TypeOf(value), json5_text)!void {
    if (options.whitespace == .minified) {
        _ = try emit(json5_text, output, value, options, false);
        return;
    }
    var escape_buffer: [256]u8 = undefined;
    var escaped: escaping.Escaping = .init(output, options.escape, json5_text, &escape_buffer);
    const under = if (options.escape.any()) &escaped.interface else output;
    var plain = options;
    plain.escape = .{};
    var buffer: [256]u8 = undefined;
    var laid: indent.Indent = .init(under, unit(options.whitespace), &buffer);
    _ = try emit(json5_text, &laid.interface, value, plain, false);
    try laid.interface.flush();
    if (options.escape.any()) try escaped.interface.flush();
}
/// One level of indentation.
pub fn unit(whitespace: Whitespace) []const u8 {
    return switch (whitespace) {
        .minified => "",
        .indent_1 => " ",
        .indent_2 => "  ",
        .indent_3 => "   ",
        .indent_4 => "    ",
        .indent_8 => "        ",
        .indent_tab => "\t",
    };
}
/// Writes `value`, as JSON5 where `json5_text`; with `open`, an object at the
/// top is left without its closing brace, and whether it has members is
/// returned.
fn emit(comptime json5_text: bool, output: *std.Io.Writer, value: anytype, options: WriteOptions, open: bool) WriteErrorOf(@TypeOf(value), json5_text)!bool {
    if (options.escape.any()) {
        var buffer: [256]u8 = undefined;
        var escaped: escaping.Escaping = .init(output, options.escape, json5_text, &buffer);
        var plain = options;
        plain.escape = .{};
        const members = try emit(json5_text, &escaped.interface, value, plain, open);
        try escaped.interface.flush();
        return members;
    }
    if (options.sort_names) {
        var arena: std.heap.ArenaAllocator = .init(options.gpa orelse std.mem.Allocator.failing);
        defer arena.deinit();
        var in_order = options;
        in_order.sort_names = false;
        var written: std.Io.Writer.Allocating = .init(arena.allocator());
        _ = emit(json5_text, &written.writer, value, in_order, false) catch |err| switch (err) {
            // It has no sink but memory.
            error.WriteFailed => return error.OutOfMemory,
            else => |e| return e,
        };
        var limits = options.limits;
        limits.input_bytes = .fromRaw(written.written().len);
        const dialect: decoding.Grammar = if (json5_text) .json5 else .json;
        var sorted = Of(dialect, .{}).parseLeaky(Value, arena.allocator(), written.written(), .{ .limits = limits }) catch |err| return encoding.Dialect(json5_text).encodeError(err);
        try sortNames(arena.allocator(), &sorted);
        return emit(json5_text, output, sorted, in_order, open);
    }
    var held: std.heap.ArenaAllocator = .init(options.gpa orelse std.mem.Allocator.failing);
    defer held.deinit();
    var c = core.Context.init(held.allocator(), options.limits, .borrowed);
    c.acceptance.duplicates = .reject;
    c.acceptance.raw = options.raw;
    c.omit_nulls = options.nulls == .omit;
    var encoder: encoding.Dialect(json5_text) = undefined;
    encoder.init(output);
    encoder.open_root = open;
    defer encoder.deinit(&c);
    if (comptime @TypeOf(value) == std.json.Value) try std_value.write(value, &encoder, &c) else try core.serialize(value, &encoder, &c);
    try encoder.flush(&c);
    return encoder.root_members;
}

/// Puts the members of every object in `value` in the order of their names'
/// bytes. `a` is the arena what it makes goes onto, and holds what is still to do.
fn sortNames(a: std.mem.Allocator, value: *Value) error{OutOfMemory}!void {
    var due: std.ArrayList(*Value) = .empty;
    try due.append(a, value);
    while (due.pop()) |next| switch (next.*) {
        .array => |items| {
            const copies = try a.dupe(Value, items);
            next.* = .{ .array = copies };
            for (copies) |*item| try due.append(a, item);
        },
        .object => |members| {
            const copies = try a.dupe(core.Pair([]const u8, Value), members);
            next.* = .{ .object = copies };
            std.mem.sortUnstable(core.Pair([]const u8, Value), copies, {}, struct {
                fn less(_: void, x: core.Pair([]const u8, Value), y: core.Pair([]const u8, Value)) bool {
                    return std.mem.order(u8, x.key, y.key) == .lt;
                }
            }.less);
            for (copies) |*member| try due.append(a, &member.value);
        },
        .null_value, .boolean, .number, .string => {},
    };
}

/// An object `writeObjectOpen` began: the members written so far, and no
/// closing brace yet.
pub const OpenObject = struct {
    output: *std.Io.Writer,
    options: WriteOptions,
    /// Whether no member has been written, so the next needs no comma.
    empty: bool,

    /// Writes one more member: `name`, known at run time, escaped as
    /// `writeString` escapes it, and `value` as `write` writes a struct's
    /// field, after a comma where a member came before it. A name that is not
    /// UTF-8 is refused before anything is written. Nothing checks that `name`
    /// is not one already written. The options are `writeObjectOpen`'s, its
    /// `gpa` among them.
    pub fn member(object: *OpenObject, name: []const u8, value: anytype) (WriteError(@TypeOf(value)) || error{InvalidUtf8})!void {
        if (!std.unicode.utf8ValidateSlice(name)) return error.InvalidUtf8;
        if (!object.empty) try object.output.writeByte(',');
        try writeName(object.output, name, object.options.escape);
        try object.output.writeByte(':');
        object.empty = false;
        try write(object.output, value, object.options);
    }

    /// Writes the closing brace. The object is finished.
    pub fn close(object: OpenObject) std.Io.Writer.Error!void {
        try object.output.writeByte('}');
    }
};

/// What `writeString` does with bytes that are not UTF-8.
pub const InvalidUtf8 = enum {
    /// `error.InvalidUtf8`, as `write` refuses such a string.
    refuse,
    /// U+FFFD in place of each byte no valid sequence holds: for text that
    /// must be written whatever it holds, such as a log line's.
    replace,
};

/// Writes `bytes` as one JSON string, its quotes included, escaped as `write`
/// escapes a string: `"` and `\` with a backslash, control characters as
/// `\b`, `\f`, `\n`, `\r`, `\t` or `\u00XX`, everything else as it is.
/// Bytes that are not UTF-8 are refused or replaced, as `invalid` says; a
/// refusal comes before anything is written.
pub fn writeString(output: *std.Io.Writer, bytes: []const u8, invalid: InvalidUtf8) (std.Io.Writer.Error || error{InvalidUtf8})!void {
    if (invalid == .refuse and !std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
    try output.writeByte('"');
    var start: usize = 0;
    var i: usize = 0;
    while (i < bytes.len) {
        const byte = bytes[i];
        if (byte >= 0x80) {
            const len = std.unicode.utf8ByteSequenceLength(byte) catch 0;
            if (len != 0 and i + len <= bytes.len and std.unicode.utf8ValidateSlice(bytes[i..][0..len])) {
                i += len;
                continue;
            }
            try output.writeAll(bytes[start..i]);
            try output.writeAll("\u{fffd}");
            i += 1;
            start = i;
            continue;
        }
        const escape: ?[]const u8 = switch (byte) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            8 => "\\b",
            12 => "\\f",
            0...7, 11, 14...31 => null,
            else => {
                i += 1;
                continue;
            },
        };
        try output.writeAll(bytes[start..i]);
        if (escape) |e| try output.writeAll(e) else try output.print("\\u00{x:0>2}", .{byte});
        i += 1;
        start = i;
    }
    try output.writeAll(bytes[start..]);
    try output.writeByte('"');
}

/// Writes `name`, which is UTF-8, as a member's name, with `escape`'s
/// characters escaped.
pub fn writeName(output: *std.Io.Writer, name: []const u8, escape: Escape) (std.Io.Writer.Error || error{InvalidUtf8})!void {
    if (!escape.any()) return writeString(output, name, .refuse);
    var escaped: escaping.Escaping = .init(output, escape, false, &.{});
    return writeString(&escaped.interface, name, .refuse);
}

/// Writes a struct as `write` writes it but for the closing brace, and hands
/// back the object to go on with: members the struct does not have, such as
/// a checksum over the bytes before it, written by `OpenObject.member`, then
/// `close`. What `output` holds after this is exactly the object so far, so a
/// checksum taken over it covers what a reader sees in front of the member
/// that carries it. Written minified, whatever `options.whitespace` says.
/// `options.sort_names` sorts the struct's own members, and those of each value
/// `member` writes: what `member` adds stays after them.
/// `WriteOptions.gpa` says which values are refused where it is null, here and
/// in each `OpenObject.member`.
pub fn writeObjectOpen(output: *std.Io.Writer, value: anytype, options: WriteOptions) WriteError(@TypeOf(value))!OpenObject {
    const T = @TypeOf(value);
    comptime {
        const info = @typeInfo(T);
        if (info != .@"struct" or info.@"struct".is_tuple or @hasDecl(T, "strandSerialize"))
            @compileError("writeObjectOpen takes a struct that writes as its fields, not '" ++ @typeName(T) ++ "'");
    }
    var minified = options;
    minified.whitespace = .minified;
    const members = try emit(false, output, value, minified, true);
    return .{ .output = output, .options = minified, .empty = !members };
}

pub const kindOf = route.kindOf;
pub const tagOf = route.tagOf;
pub const memberOf = route.memberOf;
pub const memberStringOf = route.memberStringOf;
pub const Members = object_members.Members;
pub const Member = object_members.Member;
pub const MembersOptions = object_members.MembersOptions;
pub const MembersError = object_members.MembersError;
pub const intOf = object_members.intOf;
pub const LookupOptions = looking.LookupOptions;
pub const LookupError = looking.LookupError;
/// The value at `pointer` in the JSON document `bytes`, as the bytes it is
/// written as, or null where the document has none there. `pointer` is a JSON
/// Pointer (RFC 6901): empty for the whole document, else each token after a
/// `/`, with `~1` for a `/` in a name and `~0` for a `~`. A token is a
/// member's name in an object and a position in an array; `-`, the place
/// after an array's last element, holds no value.
///
/// Ownership: the result points into `bytes`.
///
/// What comes before the value and the value itself are checked with the
/// parser's grammar and limits, and what comes after is never looked at: an
/// answer is not a claim that the whole of `bytes` is valid JSON. A name
/// given twice is found where it is first, since what follows is not read; a
/// parse refuses such a document.
pub fn lookup(bytes: []const u8, pointer: []const u8, options: LookupOptions) LookupError!?Raw {
    return .{ .bytes = try looking.lookup(bytes, pointer, options) orelse return null };
}
pub const indexOfControl = control.indexOfControl;

// This root is reached by the test assembly. Name every embedded
// test namespace explicitly so coverage survives changes in consumers.
test {
    _ = control;
    _ = indent;
    _ = escaping;
    _ = object_members;
    _ = looking;
    _ = route;
    _ = @import("member_scan.zig");
    _ = @import("text.zig");
    _ = @import("json5.zig");
}
