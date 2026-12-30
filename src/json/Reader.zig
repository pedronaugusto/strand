//! One JSON document read off a `*std.Io.Reader` as it arrives: a token at a
//! time, a member or an element at a time, or a whole value read as a type,
//! in any mixture. What is held is the one value being read, so a document
//! may be longer than memory.
//!
//! The reader finds only where a token or a value ends. What is in it is
//! read by the parse every other JSON reading here is, held to the same
//! options and limits.
const std = @import("std");
const aegis = @import("aegis");
const core = @import("../core.zig");
const limit = @import("../core/limit.zig");
const api = @import("api.zig");
const numbers = @import("number.zig");
const strings = @import("text.zig");

const Self = @This();
const Json = api.Of(.json, .{});

/// The stream. Its buffer is what a value is read out of where it lies there
/// whole, and holds at least a byte. Nothing past what was read is taken from
/// it but what it has buffered.
input: *std.Io.Reader,
/// How each value and token is read. Its limits are for one of them at a
/// time: `input_bytes` is how long one may be as written, which bounds what
/// this reader holds, and nothing bounds the document. `depth` bounds a value
/// and, apart from it, the containers entered.
options: api.ParseOptions,
/// Where the token or value last read began, in bytes from where this reader
/// did. A diagnostic's `offset` counts from here.
start: u64 = 0,

// Private from here.
gpa: std.mem.Allocator,
/// A value that did not lie whole in the input's buffer.
held: std.ArrayList(u8) = .empty,
/// The text of a string token with an escape in it.
text: std.heap.ArenaAllocator,
/// The containers entered, outermost first.
open: std.ArrayList(Container) = .empty,
due: Due = .value,
/// How many bytes were taken from the input.
taken: u64 = 0,
/// What left the place in the document unknown.
broken: ?Broken = null,

/// What a document is made of.
pub const Container = enum { object, array };

/// Private: what comes next in the innermost container, or in the document.
// a parser's place, whose transitions are its grammar: the next byte decides the edge, and one no edge takes is a syntax error
pub const Due = enum {
    /// Just entered: a member or an element, or the close.
    first,
    /// After a comma: a member or an element.
    item,
    /// After a name: its colon.
    colon,
    /// After a colon, or where the document begins: a value.
    value,
    /// After a member or an element: a comma or the close.
    comma,
    /// After the document's value: nothing.
    nothing,
};

const Broken = error{ SyntaxError, InputLimit, DepthLimit, OutOfMemory, ReadFailed };

/// What reading a token can fail with.
///
/// `ReadFailed` is the stream's own failure. `SyntaxError` is also a document
/// that ends too soon. After either, and after a value longer than
/// `input_bytes`, containers deeper than `depth` or no memory to hold a value
/// in, the place in the document is lost and every later call fails as that
/// one did. After any other error the value it is about has been taken, and
/// the next call goes on behind it.
pub const Error = core.DecodeError || error{ReadFailed};

/// What reading a `T` can fail with.
pub fn ValueError(comptime T: type) type {
    return Json.Error(T) || Error;
}

/// A piece of the document. Text points into the reader and is gone at the
/// next call.
pub const Token = union(enum) {
    object_begin,
    object_end,
    array_begin,
    array_end,
    /// A member's name, its escapes read. Its value is the next token.
    key: []const u8,
    /// A string, its escapes read.
    string: []const u8,
    /// A number as it is written.
    number: []const u8,
    boolean: bool,
    null,
};

/// What `peek` says comes next.
pub const Kind = std.meta.Tag(Token);

/// A reader of the document that begins where `input` is, after any white
/// space. Reads nothing yet. `gpa` holds a value that does not lie whole in
/// `input`'s buffer, a string with an escape and the containers entered.
pub fn init(gpa: std.mem.Allocator, input: *std.Io.Reader, options: api.ParseOptions) Self {
    return .{ .input = input, .options = options, .gpa = gpa, .text = .init(gpa) };
}

/// Releases what the reader holds. The input is the caller's.
pub fn deinit(self: *Self) void {
    self.held.deinit(self.gpa);
    self.text.deinit();
    self.open.deinit(self.gpa);
    self.* = undefined;
}

/// The next token, or null once the document's value is over and nothing but
/// white space came after it to the end of the stream. A reader of a stream
/// that goes on behind the document stops asking when its value is over.
///
/// The names of an object entered this way are not compared with one another,
/// since they would all have to be held: one given twice comes twice, where a
/// `value` refuses it as `options.duplicates` says.
pub fn next(self: *Self) Error!?Token {
    const kind = try self.peek() orelse return null;
    switch (kind) {
        .object_begin => {
            try self.enter(.object);
            return .object_begin;
        },
        .array_begin => {
            try self.enter(.array);
            return .array_begin;
        },
        .object_end => {
            self.close();
            return .object_end;
        },
        .array_end => {
            self.close();
            return .array_end;
        },
        .key => return .{ .key = try self.name() },
        .string => {
            const lexeme = try self.take();
            self.passed();
            return .{ .string = try self.string(lexeme, self.options.limits.string_bytes) };
        },
        .number => {
            const lexeme = try self.take();
            self.passed();
            if (!numbers.valid(lexeme)) return self.fail(error.SyntaxError);
            if (limit.exceeds(lexeme.len, self.options.limits.numeric_bytes)) return error.LengthLimit;
            return .{ .number = lexeme };
        },
        .boolean => {
            const lexeme = try self.take();
            self.passed();
            if (std.mem.eql(u8, lexeme, "true")) return .{ .boolean = true };
            if (std.mem.eql(u8, lexeme, "false")) return .{ .boolean = false };
            return self.fail(error.SyntaxError);
        },
        .null => {
            const lexeme = try self.take();
            self.passed();
            if (!std.mem.eql(u8, lexeme, "null")) return self.fail(error.SyntaxError);
            return .null;
        },
    }
}

/// What the next token is, left where it is, or null as `next` says.
pub fn peek(self: *Self) Error!?Kind {
    const byte = try self.arrive() orelse return null;
    if (self.closes(byte)) return if (byte == '}') .object_end else .array_end;
    if (self.nameDue()) return if (byte == '"') .key else self.fail(error.SyntaxError);
    return switch (byte) {
        '{' => .object_begin,
        '[' => .array_begin,
        '"' => .string,
        '-', '0'...'9' => .number,
        't', 'f' => .boolean,
        'n' => .null,
        else => self.fail(error.SyntaxError),
    };
}

/// The next value, whole, as a `T` on `arena`, which holds all of it: the
/// value stays when the reader goes on. Read as `json.parseOwned` reads one.
///
/// `error.UnexpectedType` where no value comes next, a container's end or a
/// member's name, and nothing is taken.
pub fn value(self: *Self, comptime T: type, arena: std.mem.Allocator) ValueError(T)!T {
    try self.valueDue();
    const lexeme = try self.take();
    self.passed();
    return Json.parseLeakyOwned(T, arena, lexeme, self.options) catch |err| {
        if (err == error.SyntaxError) self.broken = error.SyntaxError;
        return err;
    };
}

/// Enters the next value, which is to be a `container`. With another,
/// `error.UnexpectedType`, and nothing is taken.
pub fn begin(self: *Self, container: Container) Error!void {
    try self.valueDue();
    const wanted: Kind = switch (container) {
        .object => .object_begin,
        .array => .array_begin,
    };
    if ((try self.peek() orelse return error.UnexpectedType) != wanted) return error.UnexpectedType;
    try self.enter(container);
}

/// The next element of the array entered last, as `value` reads one, or null
/// once there is none, the array then left.
///
/// `error.UnexpectedType` where the container entered last is no array.
pub fn element(self: *Self, comptime T: type, arena: std.mem.Allocator) ValueError(T)!?T {
    if (!self.within(.array)) return error.UnexpectedType;
    const kind = try self.peek() orelse return error.UnexpectedType;
    if (kind == .array_end) {
        self.close();
        return null;
    }
    const read: T = try self.value(T, arena);
    return read;
}

/// The name of the next member of the object entered last, or null once
/// there is none, the object then left. The member's value is what comes
/// next: read it, enter it or `skip` it. The name is gone at the next call.
///
/// `error.UnexpectedType` where the container entered last is no object, or
/// the member before has its value unread.
pub fn member(self: *Self) Error!?[]const u8 {
    if (!self.within(.object)) return error.UnexpectedType;
    const kind = try self.peek() orelse return error.UnexpectedType;
    if (kind == .object_end) {
        self.close();
        return null;
    }
    if (kind != .key) return error.UnexpectedType;
    return try self.name();
}

/// Passes over the next value, however long: checked a token at a time, and
/// not held.
pub fn skip(self: *Self) Error!void {
    try self.valueDue();
    const outside = self.open.items.len;
    _ = try self.next();
    while (self.open.items.len > outside) _ = try self.next();
}

/// Passes over what is left of the container entered last, and leaves it.
pub fn leave(self: *Self) Error!void {
    const inside = self.open.items.len;
    if (inside == 0) return error.UnexpectedType;
    while (self.open.items.len >= inside) _ = try self.next();
}

fn within(self: *const Self, container: Container) bool {
    const open = self.open.items;
    return open.len != 0 and open[open.len - 1] == container;
}

/// Whether `byte` closes the container entered last.
fn closes(self: *const Self, byte: u8) bool {
    return (byte == '}' and self.within(.object)) or (byte == ']' and self.within(.array));
}

/// Whether what comes next in an object is a name. Asked once `arrive` has
/// found that it is no close.
fn nameDue(self: *const Self) bool {
    return self.due != .value and self.within(.object);
}

/// Refuses a place where no value comes next.
fn valueDue(self: *Self) Error!void {
    const byte = try self.arrive() orelse return error.UnexpectedType;
    if (self.closes(byte) or self.nameDue()) return error.UnexpectedType;
}

fn fail(self: *Self, err: Broken) Broken {
    self.broken = err;
    // Said at `start`: what the last value's parse wrote is not about this.
    if (self.options.diagnostics) |d| {
        d.* = .{};
        d.format = "json";
    }
    return err;
}

/// Goes to the first byte of the next token, past the white space, colon or
/// comma before it, and leaves it there: called again it stays. Null after
/// the document, at the end of the stream.
fn arrive(self: *Self) Broken!?u8 {
    if (self.broken) |err| return err;
    while (true) {
        const byte = try self.blank() orelse return if (self.due == .nothing) null else self.fail(error.SyntaxError);
        self.start = self.taken;
        const closing = byte == '}' or byte == ']';
        switch (self.due) {
            .first => return if (closing and !self.closes(byte)) self.fail(error.SyntaxError) else byte,
            .item, .value => return if (closing) self.fail(error.SyntaxError) else byte,
            .comma => {
                if (self.closes(byte)) return byte;
                if (byte != ',') return self.fail(error.SyntaxError);
                self.due = .item;
            },
            .colon => {
                if (byte != ':') return self.fail(error.SyntaxError);
                self.due = .value;
            },
            .nothing => return self.fail(error.SyntaxError),
        }
        self.pass(1);
    }
}

/// The next byte that is no white space, left unread, or null where the
/// stream ends.
fn blank(self: *Self) Broken!?u8 {
    while (true) {
        const byte = self.input.peekByte() catch |err| return switch (err) {
            error.EndOfStream => null,
            error.ReadFailed => self.fail(error.ReadFailed),
        };
        switch (byte) {
            ' ', '\t', '\r', '\n' => self.pass(1),
            else => return byte,
        }
    }
}

/// Takes `n` bytes the input has buffered. They stay where they are until
/// more are asked for.
fn pass(self: *Self, n: usize) void {
    self.input.toss(n);
    self.taken += n;
}

/// A value was taken whole.
fn passed(self: *Self) void {
    self.due = if (self.open.items.len == 0) .nothing else .comma;
}

fn enter(self: *Self, container: Container) Broken!void {
    if (self.open.items.len >= self.options.limits.depth) return self.fail(error.DepthLimit);
    self.open.append(self.gpa, container) catch return self.fail(error.OutOfMemory);
    self.pass(1);
    self.due = .first;
}

/// Takes the close of the container entered last, which comes next.
fn close(self: *Self) void {
    aegis.assert.invariant(self.open.items.len != 0, "a container is closed that was entered");
    self.open.items.len -= 1;
    self.pass(1);
    self.passed();
}

/// Takes a member's name, which comes next.
fn name(self: *Self) Error![]const u8 {
    const lexeme = try self.take();
    self.due = .colon;
    return self.string(lexeme, self.options.limits.key_bytes);
}

/// The value that begins here, taken from the input: where it lies when it is
/// there whole, else gathered in `held`. Only its end is known of it.
fn take(self: *Self) Broken![]const u8 {
    self.held.clearRetainingCapacity();
    var extent: Extent = .{};
    while (true) {
        const bytes = self.input.buffered();
        const end = extent.follow(bytes);
        const more = end orelse bytes.len;
        if (limit.exceeds(self.held.items.len + more, self.options.limits.input_bytes)) return self.fail(error.InputLimit);
        self.pass(more);
        if (end != null and self.held.items.len == 0) return bytes[0..more];
        self.held.appendSlice(self.gpa, bytes[0..more]) catch return self.fail(error.OutOfMemory);
        if (end != null) return self.held.items;
        self.input.fillMore() catch |err| switch (err) {
            // Only a number or a word ends where the stream does.
            error.EndOfStream => return if (extent.place == .word) self.held.items else self.fail(error.SyntaxError),
            error.ReadFailed => return self.fail(error.ReadFailed),
        };
    }
}

/// What the string `lexeme` spells: its own bytes where it has no escape.
fn string(self: *Self, lexeme: []const u8, bound: limit.Bytes) Error![]const u8 {
    aegis.assert.invariant(lexeme.len >= 2, "a string has its two quotes");
    const body = lexeme[1 .. lexeme.len - 1];
    const found = strings.special(body);
    if (found.at == body.len and (!found.non_ascii or std.unicode.utf8ValidateSlice(body))) {
        if (limit.exceeds(body.len, bound)) return error.LengthLimit;
        return body;
    }
    _ = self.text.reset(.retain_capacity);
    var options = self.options;
    options.limits.string_bytes = bound;
    return Json.parseLeaky([]const u8, self.text.allocator(), lexeme, options) catch |err| {
        if (err == error.SyntaxError) self.broken = error.SyntaxError;
        return err;
    };
}

/// Where a value ends, followed through its bytes as they come: at the quote
/// that ends a string, at the bracket that closes the first one opened, or
/// before what can be no part of a number or a word. Brackets are counted and
/// not matched: a value whose brackets do not match is refused when it is
/// read.
const Extent = struct {
    depth: usize = 0,
    place: enum { start, word, between, string, escape } = .start,

    /// How many of `bytes` are the value's, where it ends in them.
    fn follow(self: *Extent, bytes: []const u8) ?usize {
        var at: usize = 0;
        while (at < bytes.len) : (at += 1) switch (self.place) {
            .string => {
                at = std.mem.findAnyPos(u8, bytes, at, "\"\\") orelse return null;
                if (bytes[at] == '\\') {
                    self.place = .escape;
                    continue;
                }
                self.place = .between;
                if (self.depth == 0) return at + 1;
            },
            .escape => self.place = .string,
            .word => switch (bytes[at]) {
                ' ', '\t', '\r', '\n', ',', ':', '"', '[', ']', '{', '}' => return at,
                else => {},
            },
            .start, .between => switch (bytes[at]) {
                '"' => self.place = .string,
                '{', '[' => {
                    self.place = .between;
                    self.depth += 1;
                },
                '}', ']' => {
                    if (self.depth == 0) return at;
                    self.depth -= 1;
                    if (self.depth == 0) return at + 1;
                },
                else => if (self.place == .start) {
                    self.place = .word;
                },
            },
        };
        return null;
    }
};

test Extent {
    // Each value is followed by a byte that is not its own, and cut in two everywhere.
    for ([_][]const u8{ "17,", "true}", "\"a\\\"]\" ", "[1,{\"]\":\"\\\\\"}]]", "{} ", "-1.5e3\n" }) |text| {
        for (0..text.len) |cut| {
            var extent: Extent = .{};
            const end = extent.follow(text[0..cut]) orelse (cut + extent.follow(text[cut..]).?);
            try std.testing.expectEqual(text.len - 1, end);
        }
    }
}
