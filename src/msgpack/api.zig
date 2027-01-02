//! MessagePack on Strand's shared type mapping and ownership core.
const std = @import("std");
const calls = @import("../core/calls.zig");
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
/// What the shared parse calls need of this format.
const Wire = struct {
    pub const name = "msgpack";
    pub const Options = ParseOptions;
    pub const Decoder = WireDecoder;
    pub fn open(decoder: *WireDecoder, c: *core.Context, input: []const u8, _: *const ParseOptions, _: std.mem.Allocator) void {
        decoder.init(c, input);
    }
};
const Calls = calls.Calls(Wire);
/// Everything reading a `T` can fail with. `T` may be `core.Seeded(Seed)`.
pub const ParseError = Calls.Error;
/// One MessagePack value as a `T`, its strings, binaries and extension data
/// borrowed from `input`, which outlives the result; the result's `deinit`
/// releases only what it allocated.
pub const parse = Calls.parse;
/// The value, independent of `input`: every retained span is copied.
pub const parseOwned = Calls.parseOwned;
pub const parseOver = Calls.parseOver;
pub const parseOverOwned = Calls.parseOverOwned;
pub const parseLeaky = Calls.parseLeaky;
pub const parseLeakySeeded = Calls.parseLeakySeeded;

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
