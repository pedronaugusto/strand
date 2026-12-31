//! YAML on Strand's shared type mapping and ownership core.
const std = @import("std");
const limit = @import("../core/limit.zig");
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
/// A stream read as a `T`: one document, or every document as a `T` each.
fn Decode(comptime T: type, comptime root: WireDecoder.Root) type {
    return struct {
        pub const Error = @typeInfo(@TypeOf(core.decodeAs(T, @as(core.SeedOf(T), undefined), @as(*WireDecoder, undefined), @as(*core.Context, undefined), .{}))).error_union.error_set;
        /// What a parse makes: `T`, or a seed's value.
        pub const Made = core.Out(T, WireDecoder, .{});
        /// Where the stream's working storage comes from: the caller's
        /// allocator, given back once the value is read, or the caller's
        /// arena in a leaky parse.
        backing: std.mem.Allocator,
        /// The seed a seeded parse reads with.
        seed: core.SeedOf(T) = core.unseeded(T),
        merge_keys: bool,
        pub fn run(self: @This(), c: *core.Context, input: []const u8) Error!Made {
            try c.input(input.len);
            var scratch = c.scratch(self.backing);
            var decoder: WireDecoder = undefined;
            decoder.init(c, input, root, scratch.allocator());
            decoder.merge_keys = self.merge_keys;
            defer decoder.deinit();
            return core.decodeAs(T, self.seed, &decoder, c, .{}) catch |err| {
                if (c.diagnostics) |d| {
                    d.offset = decoder.place(d.offset);
                    d.locate(input);
                }
                if (err == error.OutOfMemory and c.allocation_limited) return error.AllocationLimit;
                return err;
            };
        }
    };
}
/// Everything reading a `T` can fail with. `T` may be `core.Seeded(Seed)`.
pub fn ParseError(comptime T: type) type {
    return Decode(T, .document).Error || core.DecodeError;
}
fn parseWith(comptime T: type, seed: core.SeedOf(T), comptime root: WireDecoder.Root, comptime ownership: core.Ownership, gpa: std.mem.Allocator, input: []const u8, options: ParseOptions) ParseError(T)!Parsed(Decode(T, root).Made) {
    if (options.diagnostics) |d| {
        d.* = .{};
        d.format = "yaml";
    }
    return core.acquire(Decode(T, root).Made, ownership, gpa, input, .{
        .limits = options.limits,
        .acceptance = .{ .reject_unknown_fields = !options.ignore_unknown_fields },
        .diagnostics = options.diagnostics,
    }, Decode(T, root){ .backing = gpa, .seed = seed, .merge_keys = options.merge_keys });
}
fn leaky(comptime T: type, comptime root: WireDecoder.Root, arena: std.mem.Allocator, input: []const u8, options: ParseOptions) ParseError(T)!T {
    return leakyWith(T, root, .{}, arena, input, options);
}
fn leakyWith(comptime T: type, comptime root: WireDecoder.Root, seed: core.SeedOf(T), arena: std.mem.Allocator, input: []const u8, options: ParseOptions) ParseError(T)!Decode(T, root).Made {
    if (options.diagnostics) |d| {
        d.* = .{};
        d.format = "yaml";
    }
    if (limit.exceeds(input.len, options.limits.input_bytes)) return error.InputLimit;
    var c = core.Context.init(arena, options.limits, .borrowed);
    c.acceptance = .{ .reject_unknown_fields = !options.ignore_unknown_fields };
    c.diagnostics = options.diagnostics;
    return (Decode(T, root){ .backing = arena, .seed = seed, .merge_keys = options.merge_keys }).run(&c, input);
}

/// The one document of `input` as a `T` (no document is an empty one,
/// null), its strings borrowed from `input` where they hold no escape and
/// no folded line. `input` outlives the result; the result's `deinit`
/// releases only what it allocated. A second document is refused.
pub fn parse(comptime T: type, gpa: std.mem.Allocator, input: []const u8, options: ParseOptions) ParseError(T)!Parsed(T) {
    return parseWith(T, core.unseeded(T), .document, .borrowed, gpa, input, options);
}
/// The document, independent of `input`: every retained span is copied.
pub fn parseOwned(comptime T: type, gpa: std.mem.Allocator, input: []const u8, options: ParseOptions) ParseError(T)!Parsed(T) {
    return parseWith(T, core.unseeded(T), .document, .owned, gpa, input, options);
}
/// `base` with what `input` names in its place (`core.Over`): defaults, a file
/// over them, and another over both. The result is a value of its own, and
/// `base` is as it was and may be freed; `input` outlives the result, as `parse`'s does.
pub fn parseOver(comptime T: type, gpa: std.mem.Allocator, base: T, input: []const u8, options: ParseOptions) ParseError(T)!Parsed(T) {
    return parseWith(core.Seeded(core.Over(T)), .{ .base = base }, .document, .borrowed, gpa, input, options);
}
/// `parseOver`, independent of `input`: every retained span is copied.
pub fn parseOverOwned(comptime T: type, gpa: std.mem.Allocator, base: T, input: []const u8, options: ParseOptions) ParseError(T)!Parsed(T) {
    return parseWith(core.Seeded(core.Over(T)), .{ .base = base }, .document, .owned, gpa, input, options);
}
/// Bounds requests per operation; caller-owned arena backing and reset are external.
pub fn parseLeaky(comptime T: type, arena: std.mem.Allocator, input: []const u8, options: ParseOptions) ParseError(T)!T {
    return leaky(T, .document, arena, input, options);
}
/// What `seed` makes of the one document of `input`, as `parseLeaky` reads
/// it: a seed reads with state its type alone cannot carry
/// (`core.deserializeSeeded`).
pub fn parseLeakySeeded(seed: anytype, arena: std.mem.Allocator, input: []const u8, options: ParseOptions) ParseError(core.Seeded(@TypeOf(seed)))!Decode(core.Seeded(@TypeOf(seed)), .document).Made {
    return leakyWith(core.Seeded(@TypeOf(seed)), .document, seed, arena, input, options);
}
/// Every document of `input`, each a `T`, borrowed as `parse` borrows.
pub fn parseStream(comptime T: type, gpa: std.mem.Allocator, input: []const u8, options: ParseOptions) ParseError([]const T)!Parsed([]const T) {
    return parseWith([]const T, core.unseeded([]const T), .stream, .borrowed, gpa, input, options);
}
/// Every document, independent of `input`.
pub fn parseStreamOwned(comptime T: type, gpa: std.mem.Allocator, input: []const u8, options: ParseOptions) ParseError([]const T)!Parsed([]const T) {
    return parseWith([]const T, core.unseeded([]const T), .stream, .owned, gpa, input, options);
}
/// Every document, on the caller's arena.
pub fn parseStreamLeaky(comptime T: type, arena: std.mem.Allocator, input: []const u8, options: ParseOptions) ParseError([]const T)![]const T {
    return leaky([]const T, .stream, arena, input, options);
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
