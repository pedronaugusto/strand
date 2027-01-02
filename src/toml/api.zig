//! TOML on Strand's shared type mapping and ownership core.
const std = @import("std");
const calls = @import("../core/calls.zig");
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
/// What the shared parse calls need of this format.
const Wire = struct {
    pub const name = "toml";
    pub const Options = ParseOptions;
    pub const Decoder = WireDecoder;
    pub fn open(decoder: *WireDecoder, c: *core.Context, input: []const u8, options: *const ParseOptions, scratch: std.mem.Allocator) void {
        decoder.init(c, input, options.version, scratch);
    }
    pub fn locate(decoder: *const WireDecoder, d: *core.Diagnostics, input: []const u8) void {
        d.offset = decoder.place(d.offset);
        d.locate(input);
    }
};
const Calls = calls.Calls(Wire);
/// Everything reading a `T` can fail with. `T` may be `core.Seeded(Seed)`.
pub const ParseError = Calls.Error;
/// The document as a `T`, its strings borrowed from `input` where they hold
/// no escape. `input` outlives the result; the result's `deinit` releases
/// only what it allocated.
pub const parse = Calls.parse;
/// The document, independent of `input`: every retained span is copied.
pub const parseOwned = Calls.parseOwned;
pub const parseOver = Calls.parseOver;
pub const parseOverOwned = Calls.parseOverOwned;
pub const parseLeaky = Calls.parseLeaky;
pub const parseLeakySeeded = Calls.parseLeakySeeded;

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
