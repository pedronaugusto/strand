//! Strand serialization: the format-independent core, and JSON, JSON Lines,
//! JSON-RPC messages, ZON, URL-encoded forms, CSV, CBOR, MessagePack, TOML,
//! YAML, XML, INI and .env on it.
const std = @import("std");

pub const core = @import("core.zig");
pub const json = @import("json.zig");
pub const jsonl = @import("jsonl.zig");
pub const jsonrpc = @import("jsonrpc.zig");
pub const zon = @import("zon.zig");
pub const urlencoded = @import("urlencoded.zig");
pub const csv = @import("csv.zig");
pub const cbor = @import("cbor.zig");
pub const msgpack = @import("msgpack.zig");
pub const toml = @import("toml.zig");
pub const yaml = @import("yaml.zig");
pub const xml = @import("xml.zig");
pub const ini = @import("ini.zig");
pub const dotenv = @import("dotenv.zig");

/// What glint replaces in a program that imports strand: std's JSON and ZON, which set few limits
/// on what they read and write, by strand's, held to `core.Limits`.
pub const lint_rules = .{
    .version = 2,
    .rules = .{
        .{ .id = .ST001, .name = "std's JSON and ZON", .kind = .ban, .reads = .replaces, .default = true, .purpose = "std's JSON and ZON set few limits on what they read and write: strand's hold depth, size and memory to limits and return an error past them" },
    },
    .replaces = .{
        .{ .rule = .ST001, .decl = std.json.parseFromSlice, .with = .{ json.parse, json.parseOwned }, .why = "parseFromSlice sets no limit on depth, items or memory and its error names no place; json.parse holds the input to limits and its diagnostics give the byte where it failed" },
        .{ .rule = .ST001, .decl = std.json.parseFromSliceLeaky, .with = .{ json.parseLeaky, json.parseLeakyOwned }, .why = "parseFromSliceLeaky sets no limit on depth, items or memory and its error names no place; json.parseLeaky holds the input to limits and its diagnostics give the byte where it failed" },
        .{ .rule = .ST001, .decl = std.json.parseFromTokenSource, .with = json.Reader.value, .why = "parseFromTokenSource sets no limit on depth, items or memory; json.Reader.value reads a type from a stream within limits on all three" },
        .{ .rule = .ST001, .decl = std.json.parseFromTokenSourceLeaky, .with = json.Reader.value, .why = "parseFromTokenSourceLeaky sets no limit on depth, items or memory; json.Reader.value reads a type onto an arena from a stream within limits on all three" },
        .{ .rule = .ST001, .decl = std.json.validate, .with = .{ json.parseLeaky, json.Raw }, .why = "validate answers only true or false and sets no limit; json.parseLeaky of a json.Raw checks the whole document within limits, and its error and diagnostics say what is wrong and where" },
        .{ .rule = .ST001, .decl = std.json.Scanner, .with = json.Reader, .why = "the scanner bounds nesting by memory alone; json.Reader holds nesting and the length of each value to limits, and reads tokens, members, elements or a whole value as a type" },
        .{ .rule = .ST001, .decl = std.json.Reader, .with = json.Reader, .why = "std's reader bounds nesting by memory alone; json.Reader holds nesting and the length of each value to limits, and reads tokens, members, elements or a whole value as a type" },
        .{ .rule = .ST001, .decl = std.json.Value, .with = json.Value, .why = "std's Value makes a number with a fraction an f64 by default, which may round it; json.Value keeps every number's digits as they were written" },
        .{ .rule = .ST001, .decl = std.json.Stringify, .with = .{ json.write, json.Writer, json.Raw.encode, json.writeString }, .why = "Stringify only asserts its nesting and the order of its calls, and a fast build checks neither; json.write and json.Writer return an error for nesting past their limit, and json.Writer for a call out of place" },
        .{ .rule = .ST001, .decl = std.zon.parse.fromSlice, .with = .{ zon.parse, zon.parseOwned, zon.parseLeaky }, .why = "fromSlice builds a syntax tree of the whole document, bounded by memory alone; zon.parse reads it in one pass, within limits" },
        .{ .rule = .ST001, .decl = std.zon.parse.fromSliceNoAlloc, .with = zon.parseLeaky, .why = "fromSliceNoAlloc builds a syntax tree of the whole document, bounded by memory alone; zon.parseLeaky reads it in one pass, within limits" },
        .{ .rule = .ST001, .decl = std.zon.parse.updateFromSlice, .with = .{ zon.parseOver, zon.parseOverOwned }, .why = "updateFromSlice changes the value in place and may leave it partly changed when it fails; zon.parseOver makes a value of its own and leaves the one it is given as it was" },
        .{ .rule = .ST001, .decl = std.zon.parse.updateFromSliceNoAlloc, .with = .{ zon.parseOver, zon.parseOverOwned }, .why = "updateFromSliceNoAlloc changes the value in place and may leave it partly changed when it fails; zon.parseOver makes a value of its own and leaves the one it is given as it was" },
        .{ .rule = .ST001, .decl = std.zon.stringify.serialize, .with = zon.write, .why = "serialize sets no limit on its output and refuses a recursive type; zon.write writes the same layout, takes a recursive type, and holds depth and output to limits" },
        .{ .rule = .ST001, .decl = std.zon.stringify.serializeMaxDepth, .with = zon.write, .why = "serializeMaxDepth limits depth alone; zon.write writes the same layout, holds depth and output to limits, and refuses a pointer that leads back to itself" },
        .{ .rule = .ST001, .decl = std.zon.stringify.serializeArbitraryDepth, .with = zon.write, .why = "serializeArbitraryDepth never ends on a pointer that leads back to itself; zon.write writes the same layout, refuses such a pointer, and holds depth and output to limits" },
    },
};

test "lint_rules names declarations that are there" {
    _ = lint_rules;
}
