//! A service's settings from three places, each read over the one before:
//! the values the program ships with, a TOML file, and the environment's
//! names from a .env file.
//!
//! `zig build examples` builds AND runs this; `zig build docs -- layers`
//! extracts the region between the layers markers into README.md.

const std = @import("std");
const strand = @import("strand");

const Settings = struct {
    host: []const u8,
    port: u16,
    limits: struct { per_minute: u32, burst: u32 },
    origins: []const []const u8,

    /// The names a .env file has for the fields it may set.
    pub const strand = .{ .fields = .{
        .host = .{ .aliases = &.{"RELAY_HOST"} },
        .port = .{ .aliases = &.{"RELAY_PORT"} },
    } };
};

pub fn main() !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();

    // --- README:layers ---
    const shipped: Settings = .{
        .host = "localhost",
        .port = 80,
        .limits = .{ .per_minute = 600, .burst = 20 },
        .origins = &.{"http://localhost"},
    };
    // The file names some of it: what it leaves out is as shipped.
    var file = try strand.toml.parseOver(Settings, gpa, shipped,
        \\port = 8080
        \\origins = ["https://relay.example"]
        \\limits.per_minute = 60
    , .{});
    defer file.deinit();
    // And over both, what this machine says.
    var settings = try strand.dotenv.parseOver(Settings, gpa, file.value, "RELAY_HOST=0.0.0.0\n", .{});
    defer settings.deinit();
    std.debug.assert(std.mem.eql(u8, settings.value.host, "0.0.0.0"));
    std.debug.assert(settings.value.port == 8080);
    std.debug.assert(settings.value.limits.per_minute == 60);
    std.debug.assert(settings.value.limits.burst == 20);
    std.debug.assert(settings.value.origins.len == 1);
    // --- README:layers ---

    std.log.info("layers: {s}:{d}", .{ settings.value.host, settings.value.port });
}
