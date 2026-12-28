//! One JSON document written to a `*std.Io.Writer` a piece at a time: its
//! containers entered and left, its members named, and each value written as
//! `json.write` writes one. Nothing is held but which containers are open,
//! so a document may be longer than memory.
const std = @import("std");
const core = @import("../core.zig");
const api = @import("api.zig");
const indent = @import("indent.zig");
const Container = @import("Reader.zig").Container;

const Self = @This();

/// How the document and each value in it is written. Its limits are for one
/// value at a time, and `depth` apart from that for the containers entered.
options: api.WriteOptions,

// Private from here.
gpa: std.mem.Allocator,
output: *std.Io.Writer,
/// What lays the document out where it is not minified. It holds no output.
laid: indent.Indent,
/// The containers entered, outermost first.
open: std.ArrayList(Open) = .empty,
/// Whether a member's name is written and its value is not.
named: bool = false,
/// Whether the document's value is written.
done: bool = false,
/// Whether a write failed part of the way.
broken: bool = false,

const Open = struct { container: Container, empty: bool = true };

/// What placing a piece can fail with. `Misplaced`: JSON has no place for it
/// where the document is, such as a value in an object with no name before
/// it, a name in an array, a second value at the top, or anything at all
/// after a write that failed, which leaves part of a value behind. Nothing is
/// written then.
pub const Error = std.Io.Writer.Error || std.mem.Allocator.Error || error{ Misplaced, DepthLimit };

/// What writing a `T` can fail with.
pub fn ValueError(comptime T: type) type {
    return api.WriteError(T) || Error;
}

/// A writer of one document to `output`. Writes nothing yet. `gpa` holds the
/// containers entered, and what `options.gpa` would where that is null.
pub fn init(gpa: std.mem.Allocator, output: *std.Io.Writer, options: api.WriteOptions) Self {
    return .{
        .options = options,
        .gpa = gpa,
        .output = output,
        .laid = .init(output, api.unit(options.whitespace), &.{}),
    };
}

/// Releases what the writer holds. The output is the caller's, to flush too.
pub fn deinit(self: *Self) void {
    self.open.deinit(self.gpa);
    self.* = undefined;
}

/// Begins a container: an element of the array entered last, the value of the
/// member named last, or the document.
pub fn begin(self: *Self, container: Container) Error!void {
    try self.valueDue();
    if (self.open.items.len >= self.options.limits.depth) return error.DepthLimit;
    try self.open.ensureUnusedCapacity(self.gpa, 1);
    self.broken = true;
    try self.separate();
    try self.sink().writeByte(if (container == .object) '{' else '[');
    self.broken = false;
    self.open.appendAssumeCapacity(.{ .container = container });
    self.named = false;
}

/// Ends the container entered last. `error.Misplaced` where a member has its
/// name written and not its value.
pub fn end(self: *Self) Error!void {
    const last = self.top() orelse return error.Misplaced;
    if (self.broken or self.named) return error.Misplaced;
    self.broken = true;
    try self.sink().writeByte(if (last.container == .object) '}' else ']');
    self.broken = false;
    self.open.items.len -= 1;
    self.wrote();
}

/// Names the next member of the object entered last; its value is what is
/// written or begun next. `text` is escaped, and `error.InvalidUtf8` where it
/// is not UTF-8. A name is not compared with those before it.
pub fn name(self: *Self, text: []const u8) (Error || error{InvalidUtf8})!void {
    const last = self.top() orelse return error.Misplaced;
    if (self.broken or self.named or last.container != .object) return error.Misplaced;
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
    const out = self.sink();
    self.broken = true;
    if (!last.empty) try out.writeByte(',');
    try api.writeString(out, text, .refuse);
    try out.writeByte(':');
    self.broken = false;
    self.named = true;
}

/// Writes `v` where a container could begin, as `json.write` writes it. A
/// value that is refused may leave part of itself behind, and the document
/// cannot go on: write one that may be refused to a buffer first.
pub fn value(self: *Self, v: anytype) ValueError(@TypeOf(v))!void {
    try self.valueDue();
    var options = self.options;
    options.whitespace = .minified;
    options.gpa = options.gpa orelse self.gpa;
    self.broken = true;
    try self.separate();
    try api.write(self.sink(), v, options);
    self.broken = false;
    self.wrote();
}

/// A name and its value: `name`, then `value`.
pub fn member(self: *Self, text: []const u8, v: anytype) (ValueError(@TypeOf(v)) || error{InvalidUtf8})!void {
    try self.name(text);
    try self.value(v);
}

/// Says that the document is whole. `error.Misplaced` where it is not: no
/// value was written, a container is still open, or a write failed.
pub fn finish(self: *const Self) error{Misplaced}!void {
    if (!self.done or self.broken) return error.Misplaced;
}

fn top(self: *const Self) ?*Open {
    const open = self.open.items;
    return if (open.len == 0) null else &open[open.len - 1];
}

/// Refuses a place where JSON has no value.
fn valueDue(self: *const Self) error{Misplaced}!void {
    if (self.broken or self.done) return error.Misplaced;
    const last = self.top() orelse return;
    if (last.container == .object and !self.named) return error.Misplaced;
}

/// Writes the comma before a value, where another came before it. A member's
/// came before its name.
fn separate(self: *Self) std.Io.Writer.Error!void {
    const last = self.top() orelse return;
    if (last.container == .array and !last.empty) try self.sink().writeByte(',');
}

/// A value was written whole.
fn wrote(self: *Self) void {
    self.named = false;
    if (self.top()) |last| last.empty = false else self.done = true;
}

fn sink(self: *Self) *std.Io.Writer {
    return if (self.options.whitespace == .minified) self.output else &self.laid.interface;
}
