//! INI on Strand's shared type mapping and ownership core, in Python
//! configparser's dialect unless another is given.
const std = @import("std");
const limit = @import("../core/limit.zig");
const aegis = @import("aegis");
const core = @import("../core.zig");
const WireDecoder = @import("Decoder.zig");
const WireEncoder = @import("Encoder.zig");
const syntax = @import("text.zig");
pub const Format = WireDecoder.Format;
pub const capabilities = WireDecoder.capabilities;
pub const Dialect = syntax.Dialect;
pub const Interpolation = syntax.Interpolation;
pub const Value = @import("Value.zig").Value;
pub const Member = @import("Value.zig").Member;
pub const Part = @import("Value.zig").Part;
pub const Parsed = core.Parsed;
pub const ParseOptions = struct {
    limits: core.Limits = .{},
    dialect: Dialect = .{},
    /// A key or section the type does not have is refused unless this says to skip it.
    ignore_unknown_fields: bool = false,
    diagnostics: ?*core.Diagnostics = null,
};
pub const valid_dialect = "a delimiter, each an ASCII byte that is not white space or `[`, and comment prefixes of some bytes and no line break, none with the interpolation's sign, and a default section's name of some bytes on one line";
fn Decode(comptime T: type) type {
    return struct {
        pub const Error = @typeInfo(@TypeOf(core.decodeAs(T, @as(core.SeedOf(T), undefined), @as(*WireDecoder, undefined), @as(*core.Context, undefined), .{}))).error_union.error_set;
        /// What a parse makes: `T`, or a seed's value.
        pub const Made = core.Out(T, WireDecoder, .{});
        dialect: Dialect,
        /// The seed a seeded parse reads with.
        seed: core.SeedOf(T) = core.unseeded(T),
        pub fn run(self: @This(), c: *core.Context, input: []const u8) Error!Made {
            aegis.assert.invariant(self.dialect.valid(), valid_dialect);
            try c.input(input.len);
            var decoder: WireDecoder = undefined;
            decoder.init(c, input, self.dialect);
            defer decoder.deinit();
            return core.decodeAs(T, self.seed, &decoder, c, .{}) catch |err| {
                if (c.diagnostics) |d| {
                    d.offset = decoder.offset();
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
fn acceptance(options: ParseOptions) core.Acceptance {
    return .{ .reject_unknown_fields = !options.ignore_unknown_fields };
}
fn parseWith(comptime T: type, seed: core.SeedOf(T), comptime ownership: core.Ownership, gpa: std.mem.Allocator, input: []const u8, options: ParseOptions) ParseError(T)!Parsed(Decode(T).Made) {
    if (options.diagnostics) |d| {
        d.* = .{};
        d.format = "ini";
    }
    return core.acquire(Decode(T).Made, ownership, gpa, input, .{
        .limits = options.limits,
        .acceptance = acceptance(options),
        .diagnostics = options.diagnostics,
    }, Decode(T){ .dialect = options.dialect, .seed = seed });
}
/// An INI document as a `T`, a struct or a map: the keys before its first
/// section are its members, and each section a member that is a struct or a
/// map of its keys. A value on one line is borrowed from `input`, which
/// outlives the result; the result's `deinit` releases only what it allocated.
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
        d.format = "ini";
    }
    if (limit.exceeds(input.len, options.limits.input_bytes)) return error.InputLimit;
    var c = core.Context.init(arena, options.limits, .borrowed);
    c.acceptance = acceptance(options);
    c.diagnostics = options.diagnostics;
    return (Decode(T){ .dialect = options.dialect }).run(&c, input);
}
/// What `seed` makes of `input`, as `parseLeaky` reads it: a seed reads with
/// state its type alone cannot carry (`core.deserializeSeeded`).
pub fn parseLeakySeeded(seed: anytype, arena: std.mem.Allocator, input: []const u8, options: ParseOptions) ParseError(core.Seeded(@TypeOf(seed)))!Decode(core.Seeded(@TypeOf(seed))).Made {
    if (options.diagnostics) |d| {
        d.* = .{};
        d.format = "ini";
    }
    if (limit.exceeds(input.len, options.limits.input_bytes)) return error.InputLimit;
    var c = core.Context.init(arena, options.limits, .borrowed);
    c.acceptance = acceptance(options);
    c.diagnostics = options.diagnostics;
    return (Decode(core.Seeded(@TypeOf(seed))){ .dialect = options.dialect, .seed = seed }).run(&c, input);
}

pub const WriteOptions = struct {
    limits: core.Limits = .{},
    dialect: Dialect = .{},
    /// What a write holds past its own storage; all of it is given back before
    /// the call returns. With none, a value that needs it is refused with
    /// `error.OutOfMemory`: a map of more than 128 keys or sections, or
    /// 4 KiB of their bytes, held to refuse one given twice, and text past
    /// 1 KiB made for a field's `as`.
    gpa: ?std.mem.Allocator = null,
};
/// Everything writing a `T` can fail with.
pub fn WriteError(comptime T: type) type {
    return @typeInfo(@TypeOf(core.serialize(@as(T, undefined), @as(*WireEncoder, undefined), @as(*core.Context, undefined)))).error_union.error_set;
}
/// Streams `value`, a struct or a map, as an INI document: its members that
/// hold a value first, then each struct or map member as a section. A sink
/// failure may publish a prefix; write into a fixed or allocating writer
/// first where nothing must reach the sink unless all of it does.
/// `WriteOptions.gpa` says which values are refused where it is null.
pub fn write(output: *std.Io.Writer, value: anytype, options: WriteOptions) WriteError(@TypeOf(value))!void {
    aegis.assert.invariant(options.dialect.valid(), valid_dialect);
    var held: std.heap.ArenaAllocator = .init(options.gpa orelse std.mem.Allocator.failing);
    defer held.deinit();
    var c = core.Context.init(held.allocator(), options.limits, .borrowed);
    c.acceptance.duplicates = .reject;
    var encoder: WireEncoder = undefined;
    encoder.init(output, options.dialect);
    defer encoder.deinit(&c);
    try core.serialize(value, &encoder, &c);
}

pub const Decoder_module = WireDecoder;
pub const Encoder_module = WireEncoder;

test {
    _ = syntax;
}
