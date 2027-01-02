//! XML on Strand's shared type mapping and ownership core.
const std = @import("std");
const calls = @import("../core/calls.zig");
const core = @import("../core.zig");
const WireDecoder = @import("Decoder.zig");
const WireEncoder = @import("Encoder.zig");
pub const Format = WireDecoder.Format;
pub const capabilities = WireDecoder.capabilities;
pub const Parsed = core.Parsed;
pub const Element = @import("Value.zig").Element;
pub const Entry = @import("Value.zig").Entry;
pub const Part = @import("Value.zig").Part;
pub const Scanner = @import("Scanner.zig");
pub const Whitespace = WireEncoder.Whitespace;
pub const Namespace = WireEncoder.Namespace;

pub const ParseOptions = struct {
    limits: core.Limits = .{},
    /// A member the type does not have (an attribute or a child element) is
    /// refused unless this says to skip it.
    ignore_unknown_fields: bool = false,
    /// The name the root element must have; any name when null.
    root: ?[]const u8 = null,
    /// Check names against Namespaces in XML 1.0: qualified names, every
    /// prefix bound. Off for a document that is well-formed XML and not
    /// namespace-well-formed.
    namespaces: bool = true,
    diagnostics: ?*core.Diagnostics = null,
};
/// What the shared parse calls need of this format.
const Wire = struct {
    pub const name = "xml";
    pub const Options = ParseOptions;
    pub const Decoder = WireDecoder;
    pub fn open(decoder: *WireDecoder, _: *core.Context, input: []const u8, options: *const ParseOptions, scratch: std.mem.Allocator) void {
        decoder.init(input, .{ .namespaces = options.namespaces }, options.root, scratch);
    }
    pub fn locate(decoder: *const WireDecoder, d: *core.Diagnostics, _: []const u8) void {
        decoder.locate(d);
    }
};
const Calls = calls.Calls(Wire);
/// Everything reading a `T` can fail with. `T` may be `core.Seeded(Seed)`.
pub const ParseError = Calls.Error;
/// The document's root element as a `T`, its text borrowed from `input`
/// where it needs no decoding (no reference, no carriage return). `input`
/// outlives the result; the result's `deinit` releases only what it
/// allocated.
pub const parse = Calls.parse;
/// The document, independent of `input`: every retained span is copied.
pub const parseOwned = Calls.parseOwned;
pub const parseOver = Calls.parseOver;
pub const parseOverOwned = Calls.parseOverOwned;
pub const parseLeaky = Calls.parseLeaky;
pub const parseLeakySeeded = Calls.parseLeakySeeded;

pub const WriteOptions = struct {
    limits: core.Limits = .{},
    /// The root element's name. A union written at the root is its arm's
    /// element instead, as a union's root is read.
    root: []const u8,
    /// `<?xml version="1.0" encoding="UTF-8"?>` before the root.
    declaration: bool = true,
    whitespace: Whitespace = .minified,
    /// Namespace declarations on the root's start tag, whatever the root is
    /// written from. A value that has an attribute declaring one of these
    /// prefixes itself is refused, as an attribute given twice.
    namespaces: []const Namespace = &.{},
    /// What a write holds past its own storage; all of it is given back before
    /// the call returns. With none, a value that needs it is refused: elements
    /// nested past 64 levels (`error.DepthLimit`), and more than 128 names or
    /// 4 KiB of name bytes held for the elements open, an element's name a key
    /// gave and its attribute names, kept to refuse one given twice, and text
    /// past 1 KiB made for a field's `as` (`error.OutOfMemory`).
    gpa: ?std.mem.Allocator = null,
};
/// Everything writing a `T` can fail with.
pub fn WriteError(comptime T: type) type {
    return @typeInfo(@TypeOf(core.serialize(@as(T, undefined), @as(*WireEncoder, undefined), @as(*core.Context, undefined)))).error_union.error_set;
}
/// Writes `value` as an XML document. A null optional field is left out. A
/// sink failure may publish a prefix; write into a fixed or allocating
/// writer first where nothing must reach the sink unless all of it does.
/// `WriteOptions.gpa` says which values are refused where it is null.
pub fn write(output: *std.Io.Writer, value: anytype, options: WriteOptions) WriteError(@TypeOf(value))!void {
    var c = core.Context.init(options.gpa orelse std.mem.Allocator.failing, options.limits, .borrowed);
    c.acceptance.duplicates = .reject;
    c.omit_nulls = true;
    if (options.declaration) {
        const declaration = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>";
        try c.output(declaration.len);
        try output.writeAll(declaration);
        if (options.whitespace != .minified) {
            try c.output(1);
            try output.writeAll("\n");
        }
    }
    var encoder: WireEncoder = undefined;
    encoder.init(output, options.root, options.whitespace, options.namespaces, options.gpa);
    defer encoder.deinit();
    try core.serialize(value, &encoder, &c);
    try encoder.finish();
}

pub const Decoder_module = WireDecoder;
pub const Encoder_module = WireEncoder;
pub const text_module = @import("text.zig");
pub const dtd_module = @import("dtd.zig");
pub const document_module = @import("document.zig");

test {
    _ = text_module;
    _ = dtd_module;
    _ = Scanner;
}
