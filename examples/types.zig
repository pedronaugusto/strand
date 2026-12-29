//! Types whose JSON is not their fields one for one: a type with a text of its own, maps, records
//! that share a part, and a union written as what its arm holds. Each is read and written back.
//!
//! `zig build examples` builds AND runs this; `zig build docs` takes its regions into README.md.

const std = @import("std");
const strand = @import("strand");

// --- README:text-form ---
const Date = struct {
    year: u16,
    month: u8,
    day: u8,

    /// `max_len`: the longest text `parse` is handed.
    pub const text_form = .{ .max_len = 10 };
    pub fn parse(text: []const u8) error{InvalidDate}!Date {
        if (text.len != 10 or text[4] != '-' or text[7] != '-') return error.InvalidDate;
        return .{
            .year = std.fmt.parseInt(u16, text[0..4], 10) catch return error.InvalidDate,
            .month = std.fmt.parseInt(u8, text[5..7], 10) catch return error.InvalidDate,
            .day = std.fmt.parseInt(u8, text[8..10], 10) catch return error.InvalidDate,
        };
    }
    pub fn format(d: Date, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d:0>4}-{d:0>2}-{d:0>2}", .{ d.year, d.month, d.day });
    }
};
const Release = struct {
    day: Date, // "2026-12-28"
    version: std.SemanticVersion, // "1.2.3"
    pub const strand = .{ .fields = .{ .version = .{ .as = .text } } };
};
// --- README:text-form ---

const Level = enum { low, high };

// --- README:maps ---
const Config = struct {
    ports: std.StringHashMapUnmanaged(u16) = .empty,
    limits: std.array_hash_map.Auto(Level, u32) = .empty, // keyed by an enum
};
// --- README:maps ---

// --- README:flatten ---
const Page = struct { limit: u16 = 20, after: ?[]const u8 = null };
const Rest = strand.core.Pairs([]const u8, strand.json.Value);
const Query = struct {
    name: []const u8,
    page: Page = .{},
    rest: Rest,
    pub const strand = .{ .fields = .{ .page = .{ .flatten = true }, .rest = .{ .flatten = true } } };
};
// {"name":"x","limit":5,"color":"red"}
// --- README:flatten ---

// --- README:untagged ---
const Port = union(enum) {
    number: u16,
    range: struct { from: u16, to: u16 },
    name: []const u8,
    pub const strand = .{ .untagged = true };
};
// [80,{"from":8000,"to":8080},"http"]
// --- README:untagged ---

pub fn main() !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try same(Release, arena, "{\"day\":\"2026-12-28\",\"version\":\"1.2.3\"}");
    try same([]const Port, arena, "[80,{\"from\":8000,\"to\":8080},\"http\"]");

    const config = try strand.json.parseLeaky(Config, arena, "{\"ports\":{\"http\":80},\"limits\":{\"high\":9}}", .{});
    std.debug.assert(config.ports.get("http").? == 80);
    std.debug.assert(config.limits.get(.high).? == 9);

    const query = try strand.json.parseLeaky(Query, arena, "{\"name\":\"x\",\"limit\":5,\"color\":\"red\"}", .{});
    std.debug.assert(query.page.limit == 5);
    std.debug.assert(query.rest.items.len == 1);
}

/// `text` read as a `T` and written again is the same text.
fn same(comptime T: type, arena: std.mem.Allocator, text: []const u8) !void {
    const value = try strand.json.parseLeaky(T, arena, text, .{});
    var out: std.Io.Writer.Allocating = .init(arena);
    try strand.json.write(&out.writer, value, .{});
    std.debug.assert(std.mem.eql(u8, out.written(), text));
}
