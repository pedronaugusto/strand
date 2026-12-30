//! Parts of a JSON document without a type for the whole: rows off a reader one at a time, a line's
//! members, a value by its pointer, and a parse as Go reads.
//!
//! `zig build examples` builds AND runs this; `zig build docs` takes its regions into README.md.

const std = @import("std");
const strand = @import("strand");

const Row = struct { id: u32 };

pub fn main() !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var source: std.Io.Reader = .fixed("{\"count\":2,\"rows\":[{\"id\":1},{\"id\":2}]}");
    try rowsOf(std.heap.page_allocator, &source);
    std.debug.assert(try sequence("{\"id\":\"a\",\"seq\":7}") == 7);
    try byPointer(arena, "{\"jobs\":[{\"name\":\"build\"}]}");
    const row = try asGo(Row, arena, "{\"ID\":1,\"id\":4,\"other\":null}");
    std.debug.assert(row.id == 4);
}

/// Stands for what the program does with a row while it has it.
fn store(row: Row) error{NoId}!void {
    if (row.id == 0) return error.NoId;
}

fn rowsOf(gpa: std.mem.Allocator, input: *std.Io.Reader) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    // --- README:reader ---
    var reader: strand.json.Reader = .init(gpa, input, .{});
    defer reader.deinit();
    try reader.begin(.object);
    while (try reader.member()) |name| {
        if (std.mem.eql(u8, name, "rows")) {
            try reader.begin(.array);
            while (try reader.element(Row, arena.allocator())) |row| {
                defer _ = arena.reset(.retain_capacity);
                try store(row);
            }
        } else try reader.skip();
    }
    // --- README:reader ---
}

fn sequence(line: []const u8) !?u64 {
    var seq: ?u64 = null;
    // --- README:members ---
    var members: strand.json.Members = undefined;
    members.init(line, .{});
    while (try members.next()) |member| {
        if (member.is("seq")) seq = strand.json.intOf(u64, member.value);
    }
    // --- README:members ---
    return seq;
}

fn byPointer(arena: std.mem.Allocator, bytes: []const u8) !void {
    // --- README:pointer ---
    const name = try strand.json.lookup(bytes, "/jobs/0/name", .{}) orelse return error.NoJob;
    const text = try name.parse([]const u8, arena, .{});

    const value = try strand.json.parseLeaky(strand.json.Value, arena, bytes, .{});
    const same = (try value.pointer("/jobs/0/name")).?.string;
    const jobs = value.get("jobs").?.array;
    // --- README:pointer ---
    std.debug.assert(std.mem.eql(u8, text, "build"));
    std.debug.assert(std.mem.eql(u8, same, text));
    std.debug.assert(jobs.len == 1);
}

fn asGo(comptime T: type, arena: std.mem.Allocator, bytes: []const u8) !T {
    // --- README:go ---
    // As Go's encoding/json reads into the matching Go type.
    const GoJson = strand.json.Reading(.{ .duplicates = .merge, .nulls = .keep });
    const go: GoJson.ParseOptions = .{
        .ignore_unknown_fields = true,
        .names = .fold_case,
        .integers = .digits,
        .invalid_unicode = .replace,
    };
    const value = try GoJson.parseLeaky(T, arena, bytes, go);
    // --- README:go ---
    return value;
}
