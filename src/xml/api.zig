//! XML on Strand's shared type mapping and ownership core.
const std = @import("std");
const limit = @import("../core/limit.zig");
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
fn Decode(comptime T: type) type {
    return struct {
        pub const Error = @typeInfo(@TypeOf(core.decodeAs(T, @as(core.SeedOf(T), undefined), @as(*WireDecoder, undefined), @as(*core.Context, undefined), .{}))).error_union.error_set;
        /// What a parse makes: `T`, or a seed's value.
        pub const Made = core.Out(T, WireDecoder, .{});
        /// Where the document's working storage comes from: the caller's
        /// allocator, given back once the value is read, or the caller's
        /// arena in a leaky parse.
        backing: std.mem.Allocator,
        options: ParseOptions,
        /// The seed a seeded parse reads with.
        seed: core.SeedOf(T) = core.unseeded(T),
        pub fn run(self: @This(), c: *core.Context, input: []const u8) Error!Made {
            try c.input(input.len);
            var scratch = c.scratch(self.backing);
            var decoder: WireDecoder = undefined;
            decoder.init(input, .{ .namespaces = self.options.namespaces }, self.options.root, scratch.allocator());
            defer decoder.deinit();
            return core.decodeAs(T, self.seed, &decoder, c, .{}) catch |err| {
                if (c.diagnostics) |d| decoder.locate(d);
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
        d.format = "xml";
    }
    return core.acquire(Decode(T).Made, ownership, gpa, input, .{
        .limits = options.limits,
        .acceptance = acceptance(options),
        .diagnostics = options.diagnostics,
    }, Decode(T){ .backing = gpa, .options = options, .seed = seed });
}

/// The document's root element as a `T`, its text borrowed from `input`
/// where it needs no decoding (no reference, no carriage return). `input`
/// outlives the result; the result's `deinit` releases only what it
/// allocated.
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
        d.format = "xml";
    }
    if (limit.exceeds(input.len, options.limits.input_bytes)) return error.InputLimit;
    var c = core.Context.init(arena, options.limits, .borrowed);
    c.acceptance = acceptance(options);
    c.diagnostics = options.diagnostics;
    return (Decode(T){ .backing = arena, .options = options }).run(&c, input);
}
/// What `seed` makes of `input`, as `parseLeaky` reads it: a seed reads with
/// state its type alone cannot carry (`core.deserializeSeeded`).
pub fn parseLeakySeeded(seed: anytype, arena: std.mem.Allocator, input: []const u8, options: ParseOptions) ParseError(core.Seeded(@TypeOf(seed)))!Decode(core.Seeded(@TypeOf(seed))).Made {
    if (options.diagnostics) |d| {
        d.* = .{};
        d.format = "xml";
    }
    if (limit.exceeds(input.len, options.limits.input_bytes)) return error.InputLimit;
    var c = core.Context.init(arena, options.limits, .borrowed);
    c.acceptance = acceptance(options);
    c.diagnostics = options.diagnostics;
    return (Decode(core.Seeded(@TypeOf(seed))){ .seed = seed, .backing = arena, .options = options }).run(&c, input);
}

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
