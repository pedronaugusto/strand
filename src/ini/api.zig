//! INI on Strand's shared type mapping and ownership core, in Python
//! configparser's dialect unless another is given.
const std = @import("std");
const calls = @import("../core/calls.zig");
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
/// What the shared parse calls need of this format.
const Wire = struct {
    pub const name = "ini";
    pub const Options = ParseOptions;
    pub const Decoder = WireDecoder;
    pub fn open(decoder: *WireDecoder, c: *core.Context, input: []const u8, options: *const ParseOptions, _: std.mem.Allocator) void {
        aegis.assert.invariant(options.dialect.valid(), valid_dialect);
        decoder.init(c, input, options.dialect);
    }
    pub fn locate(decoder: *const WireDecoder, d: *core.Diagnostics, input: []const u8) void {
        d.offset = decoder.offset();
        d.locate(input);
    }
};
const Calls = calls.Calls(Wire);
/// Everything reading a `T` can fail with. `T` may be `core.Seeded(Seed)`.
pub const ParseError = Calls.Error;
/// An INI document as a `T`, a struct or a map: the keys before its first
/// section are its members, and each section a member that is a struct or a
/// map of its keys. A value on one line is borrowed from `input`, which
/// outlives the result; the result's `deinit` releases only what it allocated.
pub const parse = Calls.parse;
/// The document, independent of `input`: every retained span is copied.
pub const parseOwned = Calls.parseOwned;
pub const parseOver = Calls.parseOver;
pub const parseOverOwned = Calls.parseOverOwned;
pub const parseLeaky = Calls.parseLeaky;
pub const parseLeakySeeded = Calls.parseLeakySeeded;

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
