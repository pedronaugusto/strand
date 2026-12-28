//! What a type's own text is read and written with: a `parse` and a `format`
//! the type declares for anyone, recognized by what they take and return.
//! Text made to be written goes through `Made`, on the stack while it is short.
const std = @import("std");
const context = @import("context.zig");

/// Whether `T` reads its own text: `parse(text: []const u8)`, returning a `T`
/// or an error, or a `T` or null.
pub fn parses(comptime T: type) bool {
    if (!holds(T, "parse")) return false;
    const info = @typeInfo(@TypeOf(T.parse));
    if (info != .@"fn" or info.@"fn".param_types.len != 1 or info.@"fn".param_types[0] != []const u8) return false;
    const Result = info.@"fn".return_type orelse return false;
    return switch (@typeInfo(Result)) {
        .error_union => |u| u.payload == T,
        .optional => |o| o.child == T,
        else => false,
    };
}

/// Whether `T` writes its own text: `format(self, writer: *std.Io.Writer)`,
/// returning nothing or an error, as `{f}` prints it.
pub fn formats(comptime T: type) bool {
    if (!holds(T, "format")) return false;
    const info = @typeInfo(@TypeOf(T.format));
    if (info != .@"fn" or info.@"fn".param_types.len != 2) return false;
    const Self = info.@"fn".param_types[0] orelse return false;
    if (Self != T and Self != *const T) return false;
    if (info.@"fn".param_types[1] != *std.Io.Writer) return false;
    const Result = info.@"fn".return_type orelse return false;
    return @typeInfo(Result) == .error_union and @typeInfo(Result).error_union.payload == void;
}

fn holds(comptime T: type, comptime name: []const u8) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum" => @hasDecl(T, name),
        else => false,
    };
}

/// The `T` that `text` spells. What the type's own `parse` refuses, for
/// whatever reason of its own, is text that spells none.
pub fn parse(comptime T: type, text: []const u8) error{SyntaxError}!T {
    if (comptime @typeInfo(@typeInfo(@TypeOf(T.parse)).@"fn".return_type.?) == .optional) return T.parse(text) orelse error.SyntaxError;
    return T.parse(text) catch error.SyntaxError;
}

/// Text made to be written: up to `inline_bytes` of it lie here, and more on
/// the storage the write was given, charged to it and given back by `deinit`.
/// It is not to be moved once it is made.
pub const Made = struct {
    near: [inline_bytes]u8 = undefined,
    far: []u8 = &.{},

    /// The most text made without an allocator.
    pub const inline_bytes = 1024;
    pub const Error = error{ LengthLimit, AllocationLimit, OutOfMemory };

    /// Room for `n` bytes of text, held to the limit of a string.
    pub fn room(self: *Made, c: *context.Context, n: usize) Error![]u8 {
        try c.span(n, false);
        if (n <= self.near.len) return self.near[0..n];
        self.far = c.allocator().alloc(u8, n) catch return if (c.allocation_limited) error.AllocationLimit else error.OutOfMemory;
        return self.far;
    }
    pub fn deinit(self: *Made, c: *context.Context) void {
        if (self.far.len != 0) c.allocator().free(self.far);
    }

    /// The text `value`'s own `format` writes. A `format` that fails is of a
    /// value that has no text.
    pub fn print(self: *Made, c: *context.Context, value: anytype) (Error || error{UnsupportedValue})![]const u8 {
        // The length first, so that the limit is met before the text is made.
        var counter: std.Io.Writer.Discarding = .init(&.{});
        value.format(&counter.writer) catch return error.UnsupportedValue;
        const n = std.math.cast(usize, counter.fullCount()) orelse return error.LengthLimit;
        const text = try self.room(c, n);
        var w: std.Io.Writer = .fixed(text);
        value.format(&w) catch return error.UnsupportedValue;
        return w.buffered();
    }
};
