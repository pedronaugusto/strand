//! Forms and query strings (application/x-www-form-urlencoded) on Strand's
//! shared type mapping and ownership core.
const std = @import("std");
const calls = @import("../core/calls.zig");
const core = @import("../core.zig");
const WireDecoder = @import("Decoder.zig");
const WireEncoder = @import("Encoder.zig");
pub const Format = WireDecoder.Format;
pub const capabilities = WireDecoder.capabilities;
pub const Parsed = core.Parsed;
pub const ParseOptions = struct {
    limits: core.Limits = .{},
    /// A field the type does not have is refused unless this says to skip it.
    ignore_unknown_fields: bool = false,
    diagnostics: ?*core.Diagnostics = null,
};
/// What the shared parse calls need of this format.
const Wire = struct {
    pub const name = "urlencoded";
    pub const Options = ParseOptions;
    pub const Decoder = WireDecoder;
    pub fn open(decoder: *WireDecoder, c: *core.Context, input: []const u8, _: *const ParseOptions, _: std.mem.Allocator) void {
        decoder.init(c, input);
    }
};
const Calls = calls.Calls(Wire);
/// Everything reading a `T` can fail with. `T` may be `core.Seeded(Seed)`.
pub const ParseError = Calls.Error;
/// The value of a form or query string (`a=1&b=x`, without the `?`), its
/// text borrowed from `input` where decoding changes nothing. `input`
/// outlives the result; the result's `deinit` releases only what it allocated.
pub const parse = Calls.parse;
/// The value, independent of `input`: every retained span is copied.
pub const parseOwned = Calls.parseOwned;
pub const parseOver = Calls.parseOver;
pub const parseOverOwned = Calls.parseOverOwned;
pub const parseLeaky = Calls.parseLeaky;
pub const parseLeakySeeded = Calls.parseLeakySeeded;
pub const WriteOptions = struct {
    limits: core.Limits = .{},
    /// What a write holds past its own storage; all of it is given back before
    /// the call returns. With none, a value that needs it is refused with
    /// `error.OutOfMemory`: a name's path past 4 KiB encoded, nesting past
    /// 128 levels, and text past 1 KiB made for a field's `as`.
    /// Ordinary values need none.
    gpa: ?std.mem.Allocator = null,
};
/// Everything writing a `T` can fail with.
pub fn WriteError(comptime T: type) type {
    return @typeInfo(@TypeOf(core.serialize(@as(T, undefined), @as(*WireEncoder, undefined), @as(*core.Context, undefined)))).error_union.error_set;
}
/// Streams a form. A sink failure may publish a prefix. For transactional
/// publication write into a fixed or allocating writer before the sink.
/// `WriteOptions.gpa` says which values are refused where it is null.
pub fn write(output: *std.Io.Writer, value: anytype, options: WriteOptions) WriteError(@TypeOf(value))!void {
    var held: std.heap.ArenaAllocator = .init(options.gpa orelse std.mem.Allocator.failing);
    defer held.deinit();
    var c = core.Context.init(held.allocator(), options.limits, .borrowed);
    c.acceptance.duplicates = .reject;
    var encoder: WireEncoder = undefined;
    encoder.init(output, c.allocator());
    defer encoder.deinit();
    core.serialize(value, &encoder, &c) catch |err| {
        if (err == error.OutOfMemory and c.allocation_limited) return error.AllocationLimit;
        return err;
    };
}

pub const Decoder_module = WireDecoder;
pub const Encoder_module = WireEncoder;
pub const text_module = @import("text.zig");

test {
    _ = text_module;
}
