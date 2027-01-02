//! The parse calls of a format, over the decoder that reads it: what each
//! call borrows, copies and releases is written once, for every format.
const std = @import("std");
const limit = @import("limit.zig");
const context = @import("context.zig");
const mapping = @import("decode.zig");
const owner = @import("owner.zig");

/// The calls of the format `Wire` describes:
///
/// - `name`: what `Diagnostics.format` says.
/// - `Options`: the calls' options, with at least `limits`,
///   `ignore_unknown_fields` and `diagnostics`.
/// - `Decoder`: what reads the format, released by its `deinit`.
/// - `open(decoder, c, input, options, scratch)`: makes the decoder ready at
///   the front of `input`. `scratch` is for its working storage, charged to
///   the parse and given back by the decoder's `deinit`.
/// - `locate(decoder, diagnostics, input)`, where the format has lines: says
///   where in `input` a failed parse stopped.
pub fn Calls(comptime Wire: type) type {
    return struct {
        const Decoder = Wire.Decoder;
        const Options = Wire.Options;

        /// One parse of a `T`, as `owner.acquire` runs it.
        fn Decode(comptime T: type) type {
            return struct {
                const Failure = @typeInfo(@TypeOf(mapping.decodeAs(T, @as(mapping.SeedOf(T), undefined), @as(*Decoder, undefined), @as(*context.Context, undefined), .{}))).error_union.error_set;
                /// What a parse makes: `T`, or a seed's value.
                const Made = mapping.Out(T, Decoder, .{});

                options: *const Options,
                /// Where the decoder's working storage comes from: the caller's
                /// allocator, or the caller's arena in a leaky parse.
                backing: std.mem.Allocator,
                seed: mapping.SeedOf(T),

                pub fn run(self: @This(), c: *context.Context, input: []const u8) Failure!Made {
                    try c.input(input.len);
                    var scratch = c.scratch(self.backing);
                    var decoder: Decoder = undefined;
                    Wire.open(&decoder, c, input, self.options, scratch.allocator());
                    defer decoder.deinit();
                    return mapping.decodeAs(T, self.seed, &decoder, c, .{}) catch |err| {
                        if (comptime @hasDecl(Wire, "locate")) {
                            if (c.diagnostics) |d| Wire.locate(&decoder, d, input);
                        }
                        if (err == error.OutOfMemory and c.allocation_limited) return error.AllocationLimit;
                        return err;
                    };
                }
            };
        }

        /// Everything reading a `T` can fail with. `T` may be `core.Seeded(Seed)`.
        pub fn Error(comptime T: type) type {
            return Decode(T).Failure || context.DecodeError;
        }

        /// The reading policy `options` ask for.
        pub fn acceptance(options: *const Options) context.Acceptance {
            return .{ .reject_unknown_fields = !options.ignore_unknown_fields };
        }
        /// Clears the caller's diagnostics for a new parse and names the format.
        fn announce(options: *const Options) void {
            const d = options.diagnostics orelse return;
            d.* = .{};
            d.format = Wire.name;
        }
        fn acquire(comptime T: type, seed: mapping.SeedOf(T), comptime ownership: context.Ownership, gpa: std.mem.Allocator, input: []const u8, options: *const Options) Error(T)!owner.Parsed(Decode(T).Made) {
            announce(options);
            return owner.acquire(Decode(T).Made, ownership, gpa, input, .{
                .limits = options.limits,
                .acceptance = acceptance(options),
                .diagnostics = options.diagnostics,
            }, Decode(T){ .options = options, .backing = gpa, .seed = seed });
        }
        fn leaky(comptime T: type, seed: mapping.SeedOf(T), arena: std.mem.Allocator, input: []const u8, options: *const Options) Error(T)!Decode(T).Made {
            announce(options);
            if (limit.exceeds(input.len, options.limits.input_bytes)) return error.InputLimit;
            var c: context.Context = .init(arena, options.limits, .borrowed);
            c.acceptance = acceptance(options);
            c.diagnostics = options.diagnostics;
            return (Decode(T){ .options = options, .backing = arena, .seed = seed }).run(&c, input);
        }

        /// `input` as a `T`, its text borrowed from `input` where decoding
        /// changes nothing. `input` outlives the result; the result's `deinit`
        /// releases only what it allocated.
        pub fn parse(comptime T: type, gpa: std.mem.Allocator, input: []const u8, options: Options) Error(T)!owner.Parsed(T) {
            return acquire(T, mapping.unseeded(T), .borrowed, gpa, input, &options);
        }
        /// `parse`, independent of `input`: every retained span is copied.
        pub fn parseOwned(comptime T: type, gpa: std.mem.Allocator, input: []const u8, options: Options) Error(T)!owner.Parsed(T) {
            return acquire(T, mapping.unseeded(T), .owned, gpa, input, &options);
        }
        /// `base` with what `input` names in its place (`core.Over`): defaults, a file
        /// over them, and another over both. The result is a value of its own, and
        /// `base` is as it was and may be freed; `input` outlives the result, as `parse`'s does.
        pub fn parseOver(comptime T: type, gpa: std.mem.Allocator, base: T, input: []const u8, options: Options) Error(T)!owner.Parsed(T) {
            return acquire(mapping.Seeded(owner.Over(T)), .{ .base = base }, .borrowed, gpa, input, &options);
        }
        /// `parseOver`, independent of `input`: every retained span is copied.
        pub fn parseOverOwned(comptime T: type, gpa: std.mem.Allocator, base: T, input: []const u8, options: Options) Error(T)!owner.Parsed(T) {
            return acquire(mapping.Seeded(owner.Over(T)), .{ .base = base }, .owned, gpa, input, &options);
        }
        /// `parse` onto the caller's arena, which with `input` outlives the
        /// result. Bounds requests per operation; the arena's backing and
        /// reset are the caller's.
        pub fn parseLeaky(comptime T: type, arena: std.mem.Allocator, input: []const u8, options: Options) Error(T)!T {
            return leaky(T, mapping.unseeded(T), arena, input, &options);
        }
        /// What `seed` makes of `input`, as `parseLeaky` reads it: a seed reads with
        /// state its type alone cannot carry (`core.deserializeSeeded`).
        pub fn parseLeakySeeded(seed: anytype, arena: std.mem.Allocator, input: []const u8, options: Options) Error(mapping.Seeded(@TypeOf(seed)))!Decode(mapping.Seeded(@TypeOf(seed))).Made {
            return leaky(mapping.Seeded(@TypeOf(seed)), seed, arena, input, &options);
        }
    };
}
