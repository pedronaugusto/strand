//! ZON on Strand's shared type mapping and ownership core.
const std = @import("std");
const limit = @import("../core/limit.zig");
const core = @import("../core.zig");
const WireDecoder = @import("Decoder.zig");
const WireEncoder = @import("Encoder.zig");
pub const Format = WireDecoder.Format;
pub const capabilities = WireDecoder.capabilities;
/// A value kept as the ZON text it was written as, checked as a whole.
pub const Raw = core.Raw(Format);
pub const Parsed = core.Parsed;
pub const ParseOptions = struct {
    limits: core.Limits = .{},
    /// A field the type does not have is refused unless this says to skip it.
    ignore_unknown_fields: bool = false,
    diagnostics: ?*core.Diagnostics = null,
};
fn Decode(comptime T: type) type {
    return struct {
        pub const Error = @typeInfo(@TypeOf(core.decodeAs(T, @as(core.SeedOf(T), undefined), @as(*WireDecoder, undefined), @as(*core.Context, undefined), .{}))).error_union.error_set;
        /// What a parse makes: `T`, or a seed's value.
        pub const Made = core.Out(T, WireDecoder, .{});
        /// The seed a seeded parse reads with.
        seed: core.SeedOf(T) = core.unseeded(T),
        pub fn run(self: @This(), c: *core.Context, input: []const u8) Error!Made {
            try c.input(input.len);
            var decoder: WireDecoder = undefined;
            decoder.init(c, input);
            defer decoder.deinit();
            return core.decodeAs(T, self.seed, &decoder, c, .{}) catch |err| {
                if (c.diagnostics) |d| d.locate(input);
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
        d.format = "zon";
    }
    return core.acquire(Decode(T).Made, ownership, gpa, input, .{
        .limits = options.limits,
        .acceptance = .{ .reject_unknown_fields = !options.ignore_unknown_fields },
        .diagnostics = options.diagnostics,
    }, Decode(T){ .seed = seed });
}
/// The value, with its text borrowed from `input` where a string has no escape.
/// `input` outlives the result; the result's `deinit` releases only what it allocated.
pub fn parse(comptime T: type, gpa: std.mem.Allocator, input: []const u8, options: ParseOptions) ParseError(T)!Parsed(T) {
    return parseWith(T, core.unseeded(T), .borrowed, gpa, input, options);
}
/// The value, independent of `input`: every retained span is copied.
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
        d.format = "zon";
    }
    if (limit.exceeds(input.len, options.limits.input_bytes)) return error.InputLimit;
    var c = core.Context.init(arena, options.limits, .borrowed);
    c.acceptance = .{ .reject_unknown_fields = !options.ignore_unknown_fields };
    c.diagnostics = options.diagnostics;
    return (Decode(T){}).run(&c, input);
}
/// What `seed` makes of `input`, as `parseLeaky` reads it: a seed reads with
/// state its type alone cannot carry (`core.deserializeSeeded`).
pub fn parseLeakySeeded(seed: anytype, arena: std.mem.Allocator, input: []const u8, options: ParseOptions) ParseError(core.Seeded(@TypeOf(seed)))!Decode(core.Seeded(@TypeOf(seed))).Made {
    if (options.diagnostics) |d| {
        d.* = .{};
        d.format = "zon";
    }
    if (limit.exceeds(input.len, options.limits.input_bytes)) return error.InputLimit;
    var c = core.Context.init(arena, options.limits, .borrowed);
    c.acceptance = .{ .reject_unknown_fields = !options.ignore_unknown_fields };
    c.diagnostics = options.diagnostics;
    return (Decode(core.Seeded(@TypeOf(seed))){ .seed = seed }).run(&c, input);
}
pub const WriteOptions = struct {
    limits: core.Limits = .{},
    /// What a write holds past its own storage; all of it is given back before
    /// the call returns. With none, a value that needs it is refused with
    /// `error.OutOfMemory`: nesting past 128 levels, more than 128 keys or
    /// 4 KiB of key bytes in open maps, held to refuse one given twice, text
    /// past 1 KiB made for a field's `as`, and a
    /// `Raw` with more than 128 names in the structs open at once, or with a
    /// name spelled with an escape. A struct's own fields are not held.
    gpa: ?std.mem.Allocator = null,
    /// std's layout, or only the whitespace the syntax needs.
    whitespace: bool = true,
};
/// Everything writing a `T` can fail with.
pub fn WriteError(comptime T: type) type {
    return @typeInfo(@TypeOf(core.serialize(@as(T, undefined), @as(*WireEncoder, undefined), @as(*core.Context, undefined)))).error_union.error_set;
}
/// Streams ZON. A sink failure may publish a prefix. For transactional
/// publication write into a fixed or allocating writer before the sink.
/// `WriteOptions.gpa` says which values are refused where it is null.
pub fn write(output: *std.Io.Writer, value: anytype, options: WriteOptions) WriteError(@TypeOf(value))!void {
    var held: std.heap.ArenaAllocator = .init(options.gpa orelse std.mem.Allocator.failing);
    defer held.deinit();
    var c = core.Context.init(held.allocator(), options.limits, .borrowed);
    c.acceptance.duplicates = .reject;
    var encoder: WireEncoder = undefined;
    encoder.init(output, options.whitespace);
    defer encoder.extra.deinit(c.allocator());
    defer encoder.keys.deinit(c.allocator());
    try core.serialize(value, &encoder, &c);
    try encoder.flush(&c);
}

pub const Decoder_module = WireDecoder;
pub const Encoder_module = WireEncoder;
pub const number_module = @import("number.zig");
pub const text_module = @import("text.zig");

test {
    _ = number_module;
    _ = text_module;
}
