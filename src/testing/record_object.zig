//! A program that reads one record with another inside it, and nothing else:
//! what its object holds is what a strict reader of a record compiles.
const std = @import("std");
const json = @import("strand").json;

const Inner = struct { a: u32, b: u32 = 0 };
const Outer = struct { first: Inner, second: u32 = 0 };

export fn readRecord(bytes: [*]const u8, len: usize) u32 {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const outer = json.parseLeaky(Outer, arena.allocator(), bytes[0..len], .{}) catch return 0;
    return outer.first.a + outer.second;
}
