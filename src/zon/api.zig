//! ZON on Strand's shared type mapping and ownership core.
const std = @import("std");
const calls = @import("../core/calls.zig");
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
/// What the shared parse calls need of this format.
const Wire = struct {
    pub const name = "zon";
    pub const Options = ParseOptions;
    pub const Decoder = WireDecoder;
    pub fn open(decoder: *WireDecoder, c: *core.Context, input: []const u8, _: *const ParseOptions, _: std.mem.Allocator) void {
        decoder.init(c, input);
    }
    pub fn locate(_: *const WireDecoder, d: *core.Diagnostics, input: []const u8) void {
        d.locate(input);
    }
};
const Calls = calls.Calls(Wire);
/// Everything reading a `T` can fail with. `T` may be `core.Seeded(Seed)`.
pub const ParseError = Calls.Error;
/// The value, with its text borrowed from `input` where a string has no escape.
/// `input` outlives the result; the result's `deinit` releases only what it allocated.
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
