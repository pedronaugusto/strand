//! A ZON document as the syntax tree Zig's own parser makes of it, for a reader
//! that asks a document for what it knows and lets the rest be, as Zig reads a
//! `build.zig.zon`: a field read here is refused where it is given twice, names
//! and strings are read by `std.zig.string_literal`, and a field nobody asks
//! for is parsed and no more. `zon.parse` reads a document into a type instead,
//! in one pass and with no tree.
//!
//! std's parser recurses, so a document past the limits or that is not UTF-8 is
//! refused before it is parsed.
//!
//! Ownership: the tree, and all that is read from it, is on the arena it was
//! made on. The text it is made from is copied.
const std = @import("std");
const core = @import("../core.zig");
const limit = @import("../core/limit.zig");

const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;
const Tree = @This();

arena: Allocator,
/// The document's syntax tree and, in `source`, its text: for what the calls
/// here do not answer.
ast: Ast,
diagnostics: ?*Diagnostics,

/// One value of the document.
pub const Node = Ast.Node.Index;
pub const Field = struct { name: []const u8, value: Node };

pub const Options = struct {
    /// `input_bytes` bounds the document, and `depth` how deep it may nest.
    limits: core.Limits = .{},
    /// Where a document that is refused says what was wrong, and where. It
    /// outlives the tree, which writes to it as it is read.
    diagnostics: ?*Diagnostics = null,
};

/// What was wrong with a document, and where. `{f}` writes it as Zig's compiler
/// writes an error after a file's name: `1:14: error: expected '}', found EOF`.
pub const Diagnostics = struct {
    /// The byte of the text where it is, and that byte's line and column, both
    /// counted from 1.
    offset: usize = 0,
    line: usize = 1,
    column: usize = 1,
    /// What is wrong; empty until something is. On the tree's arena, or constant.
    reason: []const u8 = "",

    pub fn format(self: Diagnostics, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{d}:{d}: error: {s}", .{ self.line, self.column, self.reason });
    }
};

/// What asking a tree for a value can fail with.
pub const Error = error{ SyntaxError, DuplicateField, OutOfMemory };
pub const ParseError = Error || error{ InputLimit, DepthLimit, InvalidUtf8 };

/// The syntax tree of `text`, made on `arena`.
pub fn parse(arena: Allocator, text: []const u8, options: Options) ParseError!Tree {
    const told = options.diagnostics;
    if (told) |d| d.* = .{};
    // std's parser counts a document's bytes in 32 bits.
    if (limit.exceeds(text.len, options.limits.input_bytes) or text.len >= std.math.maxInt(u32)) return error.InputLimit;
    if (!std.unicode.utf8ValidateSlice(text)) {
        explain(told, text, validUtf8(text), "not UTF-8");
        return error.InvalidUtf8;
    }
    const source = try arena.dupeSentinel(u8, text, 0);
    if (past(source, options.limits.depth)) |offset| {
        explain(told, source, offset, "nested too deep");
        return error.DepthLimit;
    }
    const ast = try Ast.parse(arena, source, .{ .mode = .zon });
    if (ast.errors.len != 0) {
        const first = ast.errors[0]; // safe: there is one
        if (told != null) {
            var message: std.Io.Writer.Allocating = .init(arena);
            ast.renderError(first, &message.writer) catch return error.OutOfMemory;
            explain(told, source, ast.tokenStart(first.token) + ast.errorOffset(first), message.written());
        }
        return error.SyntaxError;
    }
    return .{ .arena = arena, .ast = ast, .diagnostics = told };
}

/// How many of the first bytes of `text` are UTF-8.
fn validUtf8(text: []const u8) usize {
    var at: usize = 0;
    while (at < text.len) {
        const length = std.unicode.utf8ByteSequenceLength(text[at]) catch return at;
        if (length > text.len - at) return at;
        if (!std.unicode.utf8ValidateSlice(text[at..][0..length])) return at;
        at += length;
    }
    return at;
}

/// The first token of `source` nested past `depth`, or null. std's parser recurses
/// once for each open brace and once for each token ZON does not have (a parenthesis,
/// an operator, a keyword, a number's second minus). They are counted together, and
/// only a brace is given back.
fn past(source: [:0]const u8, limited: usize) ?usize {
    var tokens: std.zig.Tokenizer = .init(source);
    var depth: usize = 0;
    var negated = false;
    while (true) {
        const token = tokens.next();
        const nests = switch (token.tag) {
            .eof => return null,
            .period, .comma, .equal, .identifier, .number_literal, .char_literal, .string_literal, .multiline_string_literal_line => false,
            .minus => negated,
            .r_brace => closed: {
                depth -|= 1;
                break :closed false;
            },
            else => true,
        };
        negated = token.tag == .minus;
        if (!nests) continue;
        if (depth == limited) return token.loc.start;
        depth += 1;
    }
}

pub fn root(tree: *const Tree) Node {
    return tree.ast.nodeData(.root).node;
}

/// The fields of the struct at `node`, in their order; null where it is no struct.
/// One given twice is there twice: `field` and `entries` refuse it.
pub fn fields(tree: *const Tree, node: Node) Error!?[]const Field {
    var buffer: [2]Node = undefined;
    const literal = tree.ast.fullStructInit(&buffer, node) orelse return null;
    const found = try tree.arena.alloc(Field, literal.ast.fields.len);
    // `.name = value`: the name is two tokens before the value.
    for (literal.ast.fields, found) |value, *each| each.* = .{ .name = try tree.identifier(tree.ast.firstToken(value) - 2), .value = value };
    return found;
}

/// `fields` of a struct whose every field is read: one given twice is refused.
pub fn entries(tree: *const Tree, node: Node) Error!?[]const Field {
    const all = try tree.fields(node) orelse return null;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (all) |each| if ((try seen.getOrPut(tree.arena, each.name)).found_existing) return tree.twice(each);
    return all;
}

/// The value of the field `wanted` of `all`, or null. Given twice it is refused.
pub fn field(tree: *const Tree, all: []const Field, wanted: []const u8) Error!?Node {
    var found: ?Node = null;
    for (all) |each| if (std.mem.eql(u8, each.name, wanted)) {
        if (found != null) return tree.twice(each);
        found = each.value;
    };
    return found;
}

fn twice(tree: *const Tree, again: Field) error{DuplicateField} {
    tree.refused(again.value, "a field given twice");
    return error.DuplicateField;
}

/// The items of the list at `node`, in their order; null where it is no list.
pub fn items(tree: *const Tree, node: Node) Error!?[]const Node {
    var buffer: [2]Node = undefined;
    if (tree.ast.fullArrayInit(&buffer, node)) |literal| return try tree.arena.dupe(Node, literal.ast.elements);
    // `.{}` is a list as well as a struct.
    const literal = tree.ast.fullStructInit(&buffer, node) orelse return null;
    return if (literal.ast.fields.len == 0) &.{} else null;
}

/// The text of the string at `node`; null where it is no string.
pub fn string(tree: *const Tree, node: Node) Error!?[]const u8 {
    switch (tree.ast.nodeTag(node)) {
        .string_literal, .multiline_string_literal => {},
        else => return null,
    }
    var text: std.Io.Writer.Allocating = .init(tree.arena);
    // It reads a literal's text with `std.zig.string_literal`, and lowers nothing.
    const result = std.zig.ZonGen.parseStrLit(&tree.ast, node, &text.writer) catch return error.OutOfMemory;
    if (result != .success) {
        tree.refused(node, "an invalid string");
        return error.SyntaxError;
    }
    return text.written();
}

/// The name in the enum literal at `node` (`.name`); null where it is none.
pub fn enumLiteral(tree: *const Tree, node: Node) Error!?[]const u8 {
    if (tree.ast.nodeTag(node) != .enum_literal) return null;
    return try tree.identifier(tree.ast.nodeMainToken(node));
}

/// The boolean at `node`; null where it is none.
pub fn boolean(tree: *const Tree, node: Node) ?bool {
    if (tree.ast.nodeTag(node) != .identifier) return null;
    const written = tree.ast.tokenSlice(tree.ast.nodeMainToken(node));
    if (std.mem.eql(u8, written, "true")) return true;
    return if (std.mem.eql(u8, written, "false")) false else null;
}

/// The whole number at `node`; null where it is none or past a `u64`.
pub fn unsigned(tree: *const Tree, node: Node) ?u64 {
    if (tree.ast.nodeTag(node) != .number_literal) return null;
    return switch (std.zig.parseNumberLiteral(tree.ast.tokenSlice(tree.ast.nodeMainToken(node)))) {
        .int => |whole| whole,
        .big_int, .float, .failure => null,
    };
}

/// The name the identifier at `token` spells, `@"..."` as its text.
fn identifier(tree: *const Tree, token: Ast.TokenIndex) Error![]const u8 {
    const written = tree.ast.tokenSlice(token);
    if (!std.mem.startsWith(u8, written, "@")) return written;
    const text = std.zig.string_literal.parseAlloc(tree.arena, written[1..]) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.InvalidLiteral => "",
    };
    if (text.len == 0 or std.mem.findScalar(u8, text, 0) != null) {
        explain(tree.diagnostics, tree.ast.source, tree.ast.tokenStart(token), "an invalid name");
        return error.SyntaxError;
    }
    return text;
}

/// The bytes of the text `node` is written in.
pub fn span(tree: *const Tree, node: Node) struct { start: usize, end: usize } {
    const last = tree.ast.lastToken(node);
    return .{ .start = tree.ast.tokenStart(tree.ast.firstToken(node)), .end = tree.ast.tokenStart(last) + tree.ast.tokenSlice(last).len };
}

/// Says in the tree's diagnostics that `reason`, which outlives them, is what is
/// wrong at `node`: for a caller that refuses a value by a rule of its own.
pub fn refused(tree: *const Tree, node: Node, reason: []const u8) void {
    explain(tree.diagnostics, tree.ast.source, tree.span(node).start, reason);
}

fn explain(told: ?*Diagnostics, source: []const u8, offset: usize, reason: []const u8) void {
    const d = told orelse return;
    const at = std.zig.findLineColumn(source, offset);
    d.* = .{ .offset = offset, .line = at.line + 1, .column = at.column + 1, .reason = reason };
}
