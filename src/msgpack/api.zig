//! MessagePack on Strand's shared type mapping and ownership core.
const std = @import("std");
const limit = @import("../core/limit.zig");
const core = @import("../core.zig");
const WireDecoder = @import("Decoder.zig");
const WireEncoder = @import("Encoder.zig");
pub const Format = WireDecoder.Format;
pub const capabilities = WireDecoder.capabilities;
/// One MessagePack value kept as its bytes: checked when it is read, written
/// back as it came.
pub const Raw = core.Raw(Format);
pub const Parsed = core.Parsed;
pub const Value = @import("Value.zig").Value;
pub const Entry = @import("Value.zig").Entry;
pub const Ext = @import("codecs.zig").Ext;
pub const Timestamp = @import("codecs.zig").Timestamp;
pub const Profile = WireEncoder.Profile;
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
        d.format = "msgpack";
    }
    return core.acquire(Decode(T).Made, ownership, gpa, input, .{
        .limits = options.limits,
        .acceptance = acceptance(options),
        .diagnostics = options.diagnostics,
    }, Decode(T){ .seed = seed });
}
/// One MessagePack value as a `T`, its strings, binaries and extension data
/// borrowed from `input`, which outlives the result; the result's `deinit`
/// releases only what it allocated.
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
        d.format = "msgpack";
    }
    if (limit.exceeds(input.len, options.limits.input_bytes)) return error.InputLimit;
    var c = core.Context.init(arena, options.limits, .borrowed);
    c.acceptance = acceptance(options);
    c.diagnostics = options.diagnostics;
    return (Decode(T){}).run(&c, input);
}
/// What `seed` makes of `input`, as `parseLeaky` reads it: a seed reads with
/// state its type alone cannot carry (`core.deserializeSeeded`).
pub fn parseLeakySeeded(seed: anytype, arena: std.mem.Allocator, input: []const u8, options: ParseOptions) ParseError(core.Seeded(@TypeOf(seed)))!Decode(core.Seeded(@TypeOf(seed))).Made {
    if (options.diagnostics) |d| {
        d.* = .{};
        d.format = "msgpack";
    }
    if (limit.exceeds(input.len, options.limits.input_bytes)) return error.InputLimit;
    var c = core.Context.init(arena, options.limits, .borrowed);
    c.acceptance = acceptance(options);
    c.diagnostics = options.diagnostics;
    return (Decode(core.Seeded(@TypeOf(seed))){ .seed = seed }).run(&c, input);
}

pub const WriteOptions = struct {
    limits: core.Limits = .{},
    /// How maps are ordered. `.deterministic` carries the allocator each map
    /// is held on until it closes; all of it is given back before the call
    /// returns. It refuses a `Raw` with `error.UnsupportedValue`: its bytes are
    /// written as they are. Parsed as a `Value`, it is written in the profile.
    profile: Profile = .compact,
};
/// Everything writing a `T` can fail with.
pub fn WriteError(comptime T: type) type {
    return @typeInfo(@TypeOf(core.serialize(@as(T, undefined), @as(*WireEncoder, undefined), @as(*core.Context, undefined)))).error_union.error_set;
}
/// Streams one MessagePack value, each part in its smallest format: the
/// shortest integer family, float 32 where it holds a float's bits, the
/// shortest length. A sink failure may publish a prefix; write into a fixed
/// or allocating writer first where nothing must reach the sink unless all
/// of it does. Writing allocates nothing in the compact profile.
pub fn write(output: *std.Io.Writer, value: anytype, options: WriteOptions) WriteError(@TypeOf(value))!void {
    const gpa: std.mem.Allocator = switch (options.profile) {
        .compact => .failing,
        inline else => |held| held,
    };
    var c = core.Context.init(gpa, options.limits, .borrowed);
    c.acceptance.duplicates = .reject;
    var encoder: WireEncoder = undefined;
    encoder.init(output, options.profile);
    defer encoder.deinit();
    try core.serialize(value, &encoder, &c);
    try encoder.finish();
}

pub const Decoder_module = WireDecoder;
pub const Encoder_module = WireEncoder;
pub const wire_module = @import("wire.zig");
pub const codecs_module = @import("codecs.zig");

test {
    _ = wire_module;
    _ = codecs_module;
}
