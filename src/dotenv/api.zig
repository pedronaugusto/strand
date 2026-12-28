//! .env files on Strand's shared type mapping and ownership core, read as
//! python-dotenv reads them, their variables expanded where the parse says so.
const std = @import("std");
const limit = @import("../core/limit.zig");
const core = @import("../core.zig");
const WireDecoder = @import("Decoder.zig");
const WireEncoder = @import("Encoder.zig");
const syntax = @import("text.zig");
pub const Format = WireDecoder.Format;
pub const capabilities = WireDecoder.capabilities;
pub const Parsed = core.Parsed;
pub const Variables = WireDecoder.Variables;
pub const ParseOptions = struct {
    limits: core.Limits = .{},
    /// What `${NAME}` is in a value: text, or the value of a name.
    variables: Variables = .text,
    /// A key the type does not have is refused unless this says to skip it.
    ignore_unknown_fields: bool = false,
    diagnostics: ?*core.Diagnostics = null,
};
fn Decode(comptime T: type) type {
    return struct {
        pub const Error = @typeInfo(@TypeOf(core.decodeAs(T, @as(core.SeedOf(T), undefined), @as(*WireDecoder, undefined), @as(*core.Context, undefined), .{}))).error_union.error_set;
        /// What a parse makes: `T`, or a seed's value.
        pub const Made = core.Out(T, WireDecoder, .{});
        fn run(c: *core.Context, input: []const u8, variables: Variables) Error!Made {
            return runSeeded(c, input, variables, .{});
        }
        fn runSeeded(c: *core.Context, input: []const u8, variables: Variables, seed: core.SeedOf(T)) Error!Made {
            try c.input(input.len);
            var decoder: WireDecoder = undefined;
            decoder.init(c, input, variables);
            defer decoder.deinit();
            return core.decodeAs(T, seed, &decoder, c, .{}) catch |err| {
                if (c.diagnostics) |d| {
                    d.offset = decoder.offset();
                    d.locate(input);
                }
                if (err == error.OutOfMemory and c.allocation_limited) return error.AllocationLimit;
                return err;
            };
        }
        /// The decoder with its variables, as acquisition calls it.
        pub const Runner = struct {
            variables: Variables,
            pub fn run(self: Runner, c: *core.Context, input: []const u8) Error!Made {
                return Decode(T).run(c, input, self.variables);
            }
        };
    };
}
/// Everything reading a `T` can fail with. `T` may be `core.Seeded(Seed)`.
pub fn ParseError(comptime T: type) type {
    return Decode(T).Error || core.DecodeError;
}
fn acceptance(options: ParseOptions) core.Acceptance {
    return .{ .reject_unknown_fields = !options.ignore_unknown_fields };
}
fn parseWith(comptime T: type, comptime ownership: core.Ownership, gpa: std.mem.Allocator, input: []const u8, options: ParseOptions) ParseError(T)!Parsed(T) {
    if (options.diagnostics) |d| {
        d.* = .{};
        d.format = "dotenv";
    }
    return core.acquire(T, ownership, gpa, input, .{
        .limits = options.limits,
        .acceptance = acceptance(options),
        .diagnostics = options.diagnostics,
    }, Decode(T).Runner{ .variables = options.variables });
}
/// A .env file as a `T`, a struct or a map of its keys. A value with no
/// escape read is borrowed from `input`, which outlives the result; the
/// result's `deinit` releases only what it allocated.
pub fn parse(comptime T: type, gpa: std.mem.Allocator, input: []const u8, options: ParseOptions) ParseError(T)!Parsed(T) {
    return parseWith(T, .borrowed, gpa, input, options);
}
/// The file, independent of `input`: every retained span is copied.
pub fn parseOwned(comptime T: type, gpa: std.mem.Allocator, input: []const u8, options: ParseOptions) ParseError(T)!Parsed(T) {
    return parseWith(T, .owned, gpa, input, options);
}
/// Bounds requests per operation; caller-owned arena backing and reset are external.
pub fn parseLeaky(comptime T: type, arena: std.mem.Allocator, input: []const u8, options: ParseOptions) ParseError(T)!T {
    if (options.diagnostics) |d| {
        d.* = .{};
        d.format = "dotenv";
    }
    if (limit.exceeds(input.len, options.limits.input_bytes)) return error.InputLimit;
    var c = core.Context.init(arena, options.limits, .borrowed);
    c.acceptance = acceptance(options);
    c.diagnostics = options.diagnostics;
    return Decode(T).run(&c, input, options.variables);
}
/// What `seed` makes of `input`, as `parseLeaky` reads it: a seed reads with
/// state its type alone cannot carry (`core.deserializeSeeded`).
pub fn parseLeakySeeded(seed: anytype, arena: std.mem.Allocator, input: []const u8, options: ParseOptions) ParseError(core.Seeded(@TypeOf(seed)))!Decode(core.Seeded(@TypeOf(seed))).Made {
    if (options.diagnostics) |d| {
        d.* = .{};
        d.format = "dotenv";
    }
    if (limit.exceeds(input.len, options.limits.input_bytes)) return error.InputLimit;
    var c = core.Context.init(arena, options.limits, .borrowed);
    c.acceptance = acceptance(options);
    c.diagnostics = options.diagnostics;
    return Decode(core.Seeded(@TypeOf(seed))).runSeeded(&c, input, options.variables, seed);
}

pub const WriteOptions = struct {
    limits: core.Limits = .{},
    /// What a write holds past its own storage; all of it is given back before
    /// the call returns. With none, a value that needs it is refused with
    /// `error.OutOfMemory`: a map of more than 128 keys or 4 KiB of their
    /// bytes, held to refuse one given twice, and text past 1 KiB made for a
    /// field's `as`.
    gpa: ?std.mem.Allocator = null,
};
/// Everything writing a `T` can fail with.
pub fn WriteError(comptime T: type) type {
    return @typeInfo(@TypeOf(core.serialize(@as(T, undefined), @as(*WireEncoder, undefined), @as(*core.Context, undefined)))).error_union.error_set;
}
/// Streams `value`, a struct or a map, as a .env file: a `KEY=value` line
/// for each member, quoted only where it must be. A sink failure may publish
/// a prefix; write into a fixed or allocating writer first where nothing
/// must reach the sink unless all of it does. `WriteOptions.gpa` says which
/// values are refused where it is null.
pub fn write(output: *std.Io.Writer, value: anytype, options: WriteOptions) WriteError(@TypeOf(value))!void {
    var held: std.heap.ArenaAllocator = .init(options.gpa orelse std.mem.Allocator.failing);
    defer held.deinit();
    var c = core.Context.init(held.allocator(), options.limits, .borrowed);
    c.acceptance.duplicates = .reject;
    var encoder: WireEncoder = undefined;
    encoder.init(output);
    defer encoder.deinit(&c);
    try core.serialize(value, &encoder, &c);
}

pub const Decoder_module = WireDecoder;
pub const Encoder_module = WireEncoder;

test {
    _ = syntax;
}
