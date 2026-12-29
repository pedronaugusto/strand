//! One JSON-RPC message answered: a request by its result, and what is no message by the error that
//! says why.
//!
//! `zig build examples` builds AND runs this; `zig build docs` takes its region into README.md.

const std = @import("std");
const strand = @import("strand");

pub fn main() !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var out: std.Io.Writer.Allocating = .init(arena);
    try answer(arena, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"add\",\"params\":[2,3]}", &out.writer);
    std.debug.assert(std.mem.eql(u8, out.written(), "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":5}"));

    out.clearRetainingCapacity();
    try answer(arena, "{\"jsonrpc\":", &out.writer);
    std.debug.assert(std.mem.startsWith(u8, out.written(), "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":"));
}

fn add(arena: std.mem.Allocator, params: ?[]const u8) !i64 {
    var sum: i64 = 0;
    for (try strand.json.parseLeaky([]const i32, arena, params orelse "[]", .{})) |n| sum += n;
    return sum;
}

fn answer(arena: std.mem.Allocator, line: []const u8, output: *std.Io.Writer) !void {
    // --- README:jsonrpc ---
    const jsonrpc = strand.jsonrpc;

    var why: jsonrpc.Diagnostics = .{};
    const message = jsonrpc.decode(arena, line, .{ .diagnostics = &why }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.Malformed, error.Invalid => return jsonrpc.writeFailure(output, .{
            .id = why.id,
            .code = why.code,
            .message = why.reason,
            .data = null,
        }, .{}),
    };
    switch (message) {
        .request => |request| {
            const sum = try add(arena, request.params);
            try jsonrpc.beginResult(output, request.id, .{});
            try strand.json.write(output, sum, .{});
            try jsonrpc.endResult(output);
        },
        .notification, .result, .failure => {},
    }
    // --- README:jsonrpc ---
}
