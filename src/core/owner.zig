//! An arena result owns storage, never the caller's input or an Io.
const std = @import("std");
const limit = @import("limit.zig");
const aegis = @import("aegis");
const context = @import("context.zig");
const containers = @import("containers.zig");
const descriptor = @import("descriptor.zig");
const mapping = @import("decode.zig");

pub fn Parsed(comptime T: type) type {
    return struct {
        value: T,
        gpa: std.mem.Allocator,
        state: ?std.heap.ArenaAllocator.State,
        requested_peak: usize,
        retained_bytes: usize,
        allocator_resident_bytes: usize,
        work_used: usize = 0,
        const Self = @This();
        pub fn isLive(self: *const Self) bool {
            return self.state != null;
        }
        /// Consumes the owner. A value copy alone never transfers storage.
        pub fn take(self: *Self) Self {
            aegis.assert.invariant(self.isLive(), "a parsed owner was used after it was taken or released");
            const destination = self.*;
            self.state = null;
            self.value = undefined;
            return destination;
        }
        /// Exactly once, infallible; the transferred-from owner is invalid.
        pub fn deinit(self: *Self) void {
            aegis.assert.invariant(self.isLive(), "a parsed owner was used after it was taken or released");
            var arena = self.state.?.promote(self.gpa);
            arena.deinit();
            self.state = null;
            self.value = undefined;
        }
    };
}

pub const AcquisitionOptions = struct {
    limits: context.Limits = .{},
    acceptance: context.Acceptance = .{},
    diagnostics: ?*context.Diagnostics = null,
};
/// The callback only receives budgeted context access. No raw backing allocator
/// or result owner escapes. Caller-arena decoders have their own leaky contract.
/// `options` bounds the decode (`.{}` for the defaults) and adds caller acceptance and
/// diagnostics, neither retained in the owner. `decode` is a function of the context and
/// the bytes, or a value whose `run` is, for a decoder that carries settings of its own
/// (a CSV dialect).
pub fn acquire(comptime T: type, comptime ownership: context.Ownership, gpa: std.mem.Allocator, bytes: []const u8, options: AcquisitionOptions, decode: anytype) (context.DecodeError || CallbackError(@TypeOf(decode)))!Parsed(T) {
    const limits = options.limits;
    @setRuntimeSafety(true);
    comptime descriptor.check(T, descriptor.schema_capabilities, true, ownership);
    if (limit.exceeds(bytes.len, limits.input_bytes)) return error.InputLimit;
    var backing: context.Backing = .{ .gpa = gpa, .limit = limits.allocation_bytes.raw() };
    var arena: context.Arena = .init(backing.allocator());
    errdefer arena.deinit();
    var c: context.Context = .init(arena.allocator(), limits, ownership);
    c.acceptance = options.acceptance;
    c.diagnostics = options.diagnostics;
    const result = if (comptime @typeInfo(@TypeOf(decode)) == .@"fn") decode(&c, bytes) else decode.run(&c, bytes);
    const value = result catch |err| return if (backing.limited) error.AllocationLimit else err;
    // Only the linked arena state survives. No pointer into stack-local backing
    // or arena/context survives publication; deinit promotes with the original gpa.
    return .{ .value = value, .gpa = gpa, .state = arena.inner.state, .requested_peak = c.allocationRequested(), .retained_bytes = c.allocationRequested() - c.held, .allocator_resident_bytes = backing.live, .work_used = c.workUsed() };
}

fn CallbackError(comptime D: type) type {
    const result = @typeInfo(if (@typeInfo(D) == .@"fn") D else @TypeOf(D.run)).@"fn".return_type.?;
    const errors = @typeInfo(result).error_union.error_set;
    if (@typeInfo(errors).error_set.error_names == null) @compileError("acquisition callbacks require a named error set");
    return errors;
}

/// Caller-arena acquisition has no individual owner. Requests are charged per
/// operation; failed scratch/result allocations remain until the caller resets.
/// `options` are `acquire`'s: the diagnostics are written during the call only.
pub fn acquireLeaky(comptime T: type, arena: std.mem.Allocator, bytes: []const u8, options: AcquisitionOptions, comptime decode: anytype) (context.DecodeError || CallbackError(@TypeOf(decode)))!T {
    comptime descriptor.check(T, descriptor.schema_capabilities, true, .borrowed);
    if (limit.exceeds(bytes.len, options.limits.input_bytes)) return error.InputLimit;
    var c: context.Context = .init(arena, options.limits, .borrowed);
    c.acceptance = options.acceptance;
    c.diagnostics = options.diagnostics;
    return decode(&c, bytes);
}
/// An owner for `value`, which was built on `arena`: the owner takes the
/// arena, whose child allocator must be `gpa`, and `deinit` releases it. The
/// arena is left empty. Nothing about the value is checked: this is for a
/// caller that built it through the bounded operations here, one at a time.
pub fn adopt(comptime T: type, gpa: std.mem.Allocator, arena: *std.heap.ArenaAllocator, value: T) Parsed(T) {
    aegis.assert.invariant(arena.child_allocator.ptr == gpa.ptr and arena.child_allocator.vtable == gpa.vtable, "an arena is adopted only with the allocator under it");
    const resident = arena.queryCapacity();
    const state = arena.state;
    arena.state = .init;
    return .{ .value = value, .gpa = gpa, .state = state, .requested_peak = resident, .retained_bytes = resident, .allocator_resident_bytes = resident };
}
/// A checked deep copy into a new owner. Cycles are bounded by the depth limit;
/// resources are excluded even when their serialization has an explicit codec.
pub fn clone(gpa: std.mem.Allocator, value: anytype, limits: context.Limits) context.DecodeError!Parsed(@TypeOf(value)) {
    const T = @TypeOf(value);
    comptime cloneCheck(T, &.{});
    comptime descriptor.check(T, descriptor.schema_capabilities, true, .owned);
    var backing: context.Backing = .{ .gpa = gpa, .limit = limits.allocation_bytes.raw() };
    var arena: context.Arena = .init(backing.allocator());
    errdefer arena.deinit();
    var c: context.Context = .init(arena.allocator(), limits, .owned);
    const copied = mapping.clone(T, value, &c) catch |err| return if (backing.limited) error.AllocationLimit else err;
    return .{ .value = copied, .gpa = gpa, .state = arena.inner.state, .requested_peak = c.allocationRequested(), .retained_bytes = c.allocationRequested() - c.held, .allocator_resident_bytes = backing.live, .work_used = c.workUsed() };
}
/// The seed that reads a `T` over `base` (`parseOver` of each format, and any
/// format's `parseLeakySeeded`): a value of its own, `base` copied, with what
/// the input names in its place. A record is read into the one there, member by
/// member, an optional's value and a pointer's with it, and a map's entry into
/// the one of its key; a union into the arm it is in, where the input names that
/// arm again, which an untagged union never does. Anything else named is
/// replaced whole: a sequence, an array, a tuple, a value with a reading of its
/// own, and an optional by a null. What is not named is `base`'s, a required
/// field too, and a field that is never read. A member given twice is as the
/// reading has it; where the last counts it is read over `base`'s.
///
/// `base` is held to `descriptor.validate` and counted against the limits as the
/// input is, and nothing in the result points into it. What makes the copy is
/// `clone`, which takes no resource.
pub fn Over(comptime T: type) type {
    comptime cloneCheck(T, &.{});
    return struct {
        base: T,
        pub fn strandDeserializeSeed(self: @This(), access: anytype) @TypeOf(access.over(T, self.base)) {
            return access.over(T, self.base);
        }
    };
}
/// `clone` onto an arena the caller owns and resets, as `acquireLeaky` parses
/// onto one: requests are charged per operation, and a failed copy's storage
/// stays on the arena until the caller resets it.
pub fn cloneLeaky(arena: std.mem.Allocator, value: anytype, limits: context.Limits) context.DecodeError!@TypeOf(value) {
    const T = @TypeOf(value);
    comptime cloneCheck(T, &.{});
    comptime descriptor.check(T, descriptor.schema_capabilities, true, .owned);
    var c: context.Context = .init(arena, limits, .owned);
    return mapping.clone(T, value, &c);
}
fn cloneCheck(comptime T: type, comptime seen: []const type) void {
    // A whole protocol is more than the default thousand steps; the walk
    // stops at a type it is already inside.
    @setEvalBranchQuota(1_000_000);
    for (seen) |prior| if (T == prior) return;
    const next = seen ++ .{T};
    if (containers.map(T)) |m| {
        cloneCheck(m.Key, next);
        cloneCheck(m.Value, next);
        return;
    }
    if (T == std.mem.Allocator or T == std.Io or T == std.Io.File or T == std.Io.Mutex or descriptor.has(T, "deinit")) @compileError("checked clone excludes resources");
    switch (@typeInfo(T)) {
        inline .pointer, .optional, .array, .vector => |i| cloneCheck(i.child, next),
        inline .@"struct", .@"union" => |i| for (i.field_types) |F| cloneCheck(F, next),
        else => {},
    }
}
