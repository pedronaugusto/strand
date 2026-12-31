//! TOML on Strand's shared type mapping and ownership core.
const std = @import("std");
const limit = @import("../core/limit.zig");
const core = @import("../core.zig");
const WireDecoder = @import("Decoder.zig");
const WireEncoder = @import("Encoder.zig");
pub const Format = WireDecoder.Format;
pub const capabilities = WireDecoder.capabilities;
pub const Version = WireDecoder.Version;
pub const Parsed = core.Parsed;
pub const Value = @import("Value.zig").Value;
pub const Entry = @import("Value.zig").Entry;
pub const OffsetDateTime = @import("codecs.zig").OffsetDateTime;
pub const LocalDateTime = @import("codecs.zig").LocalDateTime;
pub const LocalDate = @import("codecs.zig").LocalDate;
pub const LocalTime = @import("codecs.zig").LocalTime;
pub const ParseOptions = struct {
    limits: core.Limits = .{},
    /// A key the type does not have is refused unless this says to skip it.
    ignore_unknown_fields: bool = false,
    diagnostics: ?*core.Diagnostics = null,
    /// TOML 1.1.0 by default; `.v1_0` reads as an older peer would.
    version: Version = .v1_1,
};
/// A document read as a `T`, in the TOML it is read as.
fn Decode(comptime T: type) type {
    return struct {
        pub const Error = @typeInfo(@TypeOf(core.decodeAs(T, @as(core.SeedOf(T), undefined), @as(*WireDecoder, undefined), @as(*core.Context, undefined), .{}))).error_union.error_set;
        /// What a parse makes: `T`, or a seed's value.
        pub const Made = core.Out(T, WireDecoder, .{});
        version: Version,
        /// Where the document's working storage comes from: the caller's
        /// allocator, given back once the value is read, or the caller's
        /// arena in a leaky parse.
        backing: std.mem.Allocator,
        /// The seed a seeded parse reads with.
        seed: core.SeedOf(T) = core.unseeded(T),
        pub fn run(self: @This(), c: *core.Context, input: []const u8) Error!Made {
            try c.input(input.len);
            var scratch = c.scratch(self.backing);
            var decoder: WireDecoder = undefined;
            decoder.init(c, input, self.version, scratch.allocator());
            defer decoder.deinit();
            return core.decodeAs(T, self.seed, &decoder, c, .{}) catch |err| {
                if (c.diagnostics) |d| {
                    d.offset = decoder.place(d.offset);
                    d.locate(input);
                }
                if (err == error.OutOfMemory and c.allocation_limited) return error.AllocationLimit;
                return err;
            };
        }
    };
}
/// Everything reading a `T` can fail with. `T` may be `core.Seeded(Seed)`.
pub fn ParseError(comptime T: type) type {
    return Decode(T).Error || core.DecodeError;
}
fn parseWith(comptime T: type, seed: core.SeedOf(T), comptime ownership: core.Ownership, gpa: std.mem.Allocator, input: []const u8, options: ParseOptions) ParseError(T)!Parsed(Decode(T).Made) {
    if (options.diagnostics) |d| {
        d.* = .{};
        d.format = "toml";
    }
    return core.acquire(Decode(T).Made, ownership, gpa, input, .{
        .limits = options.limits,
        .acceptance = .{ .reject_unknown_fields = !options.ignore_unknown_fields },
        .diagnostics = options.diagnostics,
    }, Decode(T){ .version = options.version, .backing = gpa, .seed = seed });
}
/// The document as a `T`, its strings borrowed from `input` where they hold
/// no escape. `input` outlives the result; the result's `deinit` releases
/// only what it allocated.
pub fn parse(comptime T: type, gpa: std.mem.Allocator, input: []const u8, options: ParseOptions) ParseError(T)!Parsed(T) {
    return parseWith(T, core.unseeded(T), .borrowed, gpa, input, options);
}
/// The document, independent of `input`: every retained span is copied.
pub fn parseOwned(comptime T: type, gpa: std.mem.Allocator, input: []const u8, options: ParseOptions) ParseError(T)!Parsed(T) {
    return parseWith(T, core.unseeded(T), .owned, gpa, input, options);
}
/// `base` with what `input` names in its place (`core.Over`): defaults, a file
/// over them, and another over both. The result is a value of its own, and
/// `base` is as it was and may be freed; `input` outlives the result, as `parse`'s does.
pub fn parseOver(comptime T: type, gpa: std.mem.Allocator, base: T, input: []const u8, options: ParseOptions) ParseError(T)!Parsed(T) {
    return parseWith(core.Seeded(core.Over(T)), .{ .base = base }, .borrowed, gpa, input, options);
}
/// `parseOver`, independent of `input`: every retained span is copied.
pub fn parseOverOwned(comptime T: type, gpa: std.mem.Allocator, base: T, input: []const u8, options: ParseOptions) ParseError(T)!Parsed(T) {
    return parseWith(core.Seeded(core.Over(T)), .{ .base = base }, .owned, gpa, input, options);
}
/// Bounds requests per operation; caller-owned arena backing and reset are external.
pub fn parseLeaky(comptime T: type, arena: std.mem.Allocator, input: []const u8, options: ParseOptions) ParseError(T)!T {
    if (options.diagnostics) |d| {
        d.* = .{};
        d.format = "toml";
    }
    if (limit.exceeds(input.len, options.limits.input_bytes)) return error.InputLimit;
    var c = core.Context.init(arena, options.limits, .borrowed);
    c.acceptance = .{ .reject_unknown_fields = !options.ignore_unknown_fields };
    c.diagnostics = options.diagnostics;
    return (Decode(T){ .version = options.version, .backing = arena }).run(&c, input);
}
/// What `seed` makes of `input`, as `parseLeaky` reads it: a seed reads with
/// state its type alone cannot carry (`core.deserializeSeeded`).
pub fn parseLeakySeeded(seed: anytype, arena: std.mem.Allocator, input: []const u8, options: ParseOptions) ParseError(core.Seeded(@TypeOf(seed)))!Decode(core.Seeded(@TypeOf(seed))).Made {
    if (options.diagnostics) |d| {
        d.* = .{};
        d.format = "toml";
    }
    if (limit.exceeds(input.len, options.limits.input_bytes)) return error.InputLimit;
    var c = core.Context.init(arena, options.limits, .borrowed);
    c.acceptance = .{ .reject_unknown_fields = !options.ignore_unknown_fields };
    c.diagnostics = options.diagnostics;
    return (Decode(core.Seeded(@TypeOf(seed))){ .seed = seed, .version = options.version, .backing = arena }).run(&c, input);
}

pub const WriteOptions = struct {
    limits: core.Limits = .{},
    /// What the document is held on until its root closes; all of it is given
    /// back before the call returns. Every document is held, so there is no
    /// default.
    gpa: std.mem.Allocator,
    /// The table the document is written as, a part of a larger one: its
    /// sections' headers start with this path (`server`, `port` writes a
    /// table under it as `[server.port.x]`). Its own values come first, as a
    /// table's do, for the caller to place after that table's header.
    path: []const []const u8 = &.{},
    /// TOML has no null: one is refused, unless optional fields that are
    /// null are left out of their tables.
    nulls: Nulls = .refuse,
    pub const Nulls = enum { refuse, omit };
};
/// Everything writing a `T` can fail with.
pub fn WriteError(comptime T: type) type {
    return @typeInfo(@TypeOf(core.serialize(@as(T, undefined), @as(*WireEncoder, undefined), @as(*core.Context, undefined)))).error_union.error_set;
}
/// Writes `value`, a struct, a map or a union, as a TOML document. A sink
/// failure may publish a prefix; write into a fixed or allocating writer
/// first where nothing must reach the sink unless all of it does.
pub fn write(output: *std.Io.Writer, value: anytype, options: WriteOptions) WriteError(@TypeOf(value))!void {
    var c = core.Context.init(options.gpa, options.limits, .borrowed);
    c.acceptance.duplicates = .reject;
    c.omit_nulls = options.nulls == .omit;
    var encoder: WireEncoder = undefined;
    encoder.init(output, options.gpa, .document, options.path);
    defer encoder.deinit();
    try core.serialize(value, &encoder, &c);
    try encoder.finish();
}
/// Writes `value`, of any kind, as TOML spells a value inline: a scalar, an
/// array, or a table as `{ key = value, ... }`, on one line. What follows a
/// key's `=`, or stands in an array.
pub fn writeValue(output: *std.Io.Writer, value: anytype, options: WriteOptions) WriteError(@TypeOf(value))!void {
    var c = core.Context.init(options.gpa, options.limits, .borrowed);
    c.acceptance.duplicates = .reject;
    c.omit_nulls = options.nulls == .omit;
    var encoder: WireEncoder = undefined;
    encoder.init(output, options.gpa, .inline_value, &.{});
    defer encoder.deinit();
    try core.serialize(value, &encoder, &c);
    try encoder.finish();
}

pub const Decoder_module = WireDecoder;
pub const Encoder_module = WireEncoder;

test {
    _ = @import("temporal.zig");
    _ = @import("number.zig");
    _ = @import("text.zig");
    _ = @import("codecs.zig");
    _ = @import("syntax.zig");
    _ = @import("Encoder.zig");
}
