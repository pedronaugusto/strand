//! YAML on Strand's shared type mapping and ownership core.
const std = @import("std");
const calls = @import("../core/calls.zig");
const core = @import("../core.zig");
const WireDecoder = @import("Decoder.zig");
const WireEncoder = @import("Encoder.zig");
pub const Format = WireDecoder.Format;
pub const capabilities = WireDecoder.capabilities;
pub const Parsed = core.Parsed;
pub const Value = @import("Value.zig").Value;
pub const Entry = @import("Value.zig").Entry;
pub const ParseOptions = struct {
    limits: core.Limits = .{},
    /// A key the type does not have is refused unless this says to skip it.
    ignore_unknown_fields: bool = false,
    /// A mapping's plain `<<` key gives it the members of the mapping it
    /// names, or of each of a sequence of them, where the mapping has no such
    /// key of its own: YAML 1.1's merge key, which YAML 1.2 dropped and
    /// Compose files and CI configurations use. Without this `<<` is a key.
    /// A merged member counts as one written out against the limits.
    merge_keys: bool = false,
    diagnostics: ?*core.Diagnostics = null,
};
/// What the shared parse calls need of this format: one document of a
/// stream, or every document as an item of a slice.
fn Wire(comptime root: WireDecoder.Root) type {
    return struct {
        pub const name = "yaml";
        pub const Options = ParseOptions;
        pub const Decoder = WireDecoder;
        pub fn open(decoder: *WireDecoder, c: *core.Context, input: []const u8, options: *const ParseOptions, scratch: std.mem.Allocator) void {
            decoder.init(c, input, root, scratch);
            decoder.merge_keys = options.merge_keys;
        }
        pub fn locate(decoder: *const WireDecoder, d: *core.Diagnostics, input: []const u8) void {
            d.offset = decoder.place(d.offset);
            d.locate(input);
        }
    };
}
const Document = calls.Calls(Wire(.document));
const Stream = calls.Calls(Wire(.stream));
/// Everything reading a `T` can fail with. `T` may be `core.Seeded(Seed)`.
pub const ParseError = Document.Error;

/// The one document of `input` as a `T` (no document is an empty one,
/// null), its strings borrowed from `input` where they hold no escape and
/// no folded line. `input` outlives the result; the result's `deinit`
/// releases only what it allocated. A second document is refused.
pub const parse = Document.parse;
/// The document, independent of `input`: every retained span is copied.
pub const parseOwned = Document.parseOwned;
pub const parseOver = Document.parseOver;
pub const parseOverOwned = Document.parseOverOwned;
pub const parseLeaky = Document.parseLeaky;
pub const parseLeakySeeded = Document.parseLeakySeeded;
/// Every document of `input`, each a `T`, borrowed as `parse` borrows.
pub fn parseStream(comptime T: type, gpa: std.mem.Allocator, input: []const u8, options: ParseOptions) ParseError([]const T)!Parsed([]const T) {
    return Stream.parse([]const T, gpa, input, options);
}
/// Every document, independent of `input`.
pub fn parseStreamOwned(comptime T: type, gpa: std.mem.Allocator, input: []const u8, options: ParseOptions) ParseError([]const T)!Parsed([]const T) {
    return Stream.parseOwned([]const T, gpa, input, options);
}
/// Every document, on the caller's arena.
pub fn parseStreamLeaky(comptime T: type, arena: std.mem.Allocator, input: []const u8, options: ParseOptions) ParseError([]const T)![]const T {
    return Stream.parseLeaky([]const T, arena, input, options);
}

pub const WriteOptions = struct {
    limits: core.Limits = .{},
    /// What a write holds past its own storage; all of it is given back before
    /// the call returns. With none, a value that needs it is refused:
    /// collections nested past 64 levels (`error.DepthLimit`), and more than
    /// 128 keys or 4 KiB of key bytes in open maps, held to refuse one given
    /// twice, and text past 1 KiB made for a field's `as`
    /// (`error.OutOfMemory`).
    gpa: ?std.mem.Allocator = null,
    /// What a null optional field is: written as `null`, or left out of its
    /// mapping.
    nulls: Nulls = .write,
    /// Every collection in flow style (`{a: 1, b: [2]}`), the document on one line.
    flow: bool = false,
    /// A string of several lines is a block of them (`|`), where YAML has
    /// one for it: in block style, with no line that ends in a blank and no
    /// character to escape. Else, and as a key, it is double-quoted on a line.
    block_text: bool = true,
    /// How a union told by its arm's name is written: as a mapping of that one
    /// key (`wait: 3`), or under a tag of the name (`!wait 3`). Either is read.
    /// An arm that holds a union itself is a mapping under the outer one's tag,
    /// and one that holds a `Value` under a tag is refused, as YAML has one tag
    /// to a value.
    unions: Unions = .mapping,
    pub const Unions = enum { mapping, tag };
    pub const Nulls = enum { write, omit };
};
/// Everything writing a `T` can fail with.
pub fn WriteError(comptime T: type) type {
    return @typeInfo(@TypeOf(core.serialize(@as(T, undefined), @as(*WireEncoder, undefined), @as(*core.Context, undefined)))).error_union.error_set;
}
/// Writes `value` as a YAML document. A sink failure may publish a prefix;
/// write into a fixed or allocating writer first where nothing must reach
/// the sink unless all of it does. `WriteOptions.gpa` says which values are
/// refused where it is null.
pub fn write(output: *std.Io.Writer, value: anytype, options: WriteOptions) WriteError(@TypeOf(value))!void {
    var c = core.Context.init(options.gpa orelse std.mem.Allocator.failing, options.limits, .borrowed);
    c.acceptance.duplicates = .reject;
    c.omit_nulls = options.nulls == .omit;
    _ = try document(output, value, options, &c);
}
/// Writes each of `values` as a document of one stream, `---` before each
/// but the first, on a line of its own.
pub fn writeStream(output: *std.Io.Writer, values: anytype, options: WriteOptions) WriteError(@TypeOf(values[0]))!void {
    var c = core.Context.init(options.gpa orelse std.mem.Allocator.failing, options.limits, .borrowed);
    c.acceptance.duplicates = .reject;
    c.omit_nulls = options.nulls == .omit;
    var line_open = false;
    for (values, 0..) |value, i| {
        if (i > 0) {
            const marker = if (line_open) "\n---\n" else "---\n";
            try c.output(marker.len);
            try output.writeAll(marker);
        }
        line_open = try document(output, value, options, &c);
    }
}
/// Writes one document, and says whether its last line has no break yet.
fn document(output: *std.Io.Writer, value: anytype, options: WriteOptions, c: *core.Context) WriteError(@TypeOf(value))!bool {
    var encoder: WireEncoder = undefined;
    encoder.init(output, options.gpa, options.flow);
    encoder.block_text = options.block_text;
    encoder.arm_tags = options.unions == .tag;
    defer encoder.deinit();
    try core.serialize(value, &encoder, c);
    try encoder.finish();
    return encoder.line_open;
}

pub const Decoder_module = WireDecoder;
pub const Encoder_module = WireEncoder;

test {
    _ = @import("schema.zig");
    _ = @import("document.zig");
}
