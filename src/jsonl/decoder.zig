//! Push JSON Lines decoder. One owner for its bounded record buffer and arena.
const std = @import("std");
const limit = @import("../core/limit.zig");
const aegis = @import("aegis");
const json = @import("../json.zig");
const core = @import("../core.zig");
const framing = @import("framing.zig");
const line = @import("line.zig");
/// `shape` is what each record's reading is compiled for (`json.Shape`).
pub fn Decoder(comptime T: type, comptime shape: json.Shape) type {
    const Json = json.Reading(shape);
    return struct {
        gpa: std.mem.Allocator,
        options: Options,
        arena: std.heap.ArenaAllocator,
        buffer: []u8 = &.{},
        arena_resident_bytes: usize = 0,
        used: usize = 0,
        consumed: u64 = 0,
        record_offset: u64 = 0,
        number: u64 = 0,
        skipped: u64 = 0,
        discarding: bool = false,
        /// Private: What was passed over of the line being discarded, since it
        /// was refused or since `RecoveryLimit` was last returned.
        recovered: usize = 0,
        ready: bool = false,
        /// Private: A whole line there was no memory to parse, in `buffer`:
        /// what the next `push` or `finish` goes on with.
        unparsed: ?[]const u8 = null,
        finished: bool = false,
        bom_checked: bool = false,
        fault: ?Error = null,
        const Self = @This();
        pub const Error = Json.ParseError(T) || error{ LineTooLong, RecoveryLimit, TruncatedRecord, Finished };
        pub const Options = struct {
            max_line_bytes: aegis.units.Bytes(usize) = .literal("1MiB"),
            /// How much of a line refused as too long is passed over, however
            /// it is cut into pushes, before `push` returns
            /// `error.RecoveryLimit`; a caller that pushes on has as much
            /// passed over again. At zero nothing is.
            recovery_bytes: aegis.units.Bytes(usize) = .literal("16MiB"),
            skip_blank: bool = true,
            skip_bom: bool = true,
            crlf: bool = true,
            on_malformed: enum { fail, skip } = .fail,
            final_record: enum { accept, require_terminator, drop } = .accept,
            parse: Json.ParseOptions = .{},
        };
        pub const Status = union(enum) { need_input, record: line.Line(T), failure: Error };
        pub const Result = struct { consumed: usize, status: Status };
        pub fn init(gpa: std.mem.Allocator, options: Options) Self {
            return .{ .gpa = gpa, .options = options, .arena = .init(gpa) };
        }
        pub fn deinit(self: *Self) void {
            self.arena.deinit();
            self.gpa.free(self.buffer);
            self.* = undefined;
        }
        /// A copy of a record's value and all its storage, in an owner of its
        /// own on `gpa`: a record's value and bytes expire on the next push,
        /// finish, or deinit, and this outlives them. See `Reader.keep`.
        pub fn keep(self: *Self, gpa: std.mem.Allocator, kept: line.Line(T)) core.DecodeError!core.Parsed(T) {
            return core.clone(gpa, kept.value, self.options.parse.limits);
        }
        fn advance(self: *Self, arena: *core.Arena) void {
            if (self.ready) {
                self.used = 0;
                self.ready = false;
                self.record_offset = self.consumed;
            }
            _ = arena.reset(.retain_capacity);
        }
        /// What the allocation limit leaves a record once the line buffer
        /// holds its share.
        fn allocationLeft(self: *const Self) aegis.units.Bytes(usize) {
            // unreachable: the buffer was grown only within the limit
            return limit.left(self.options.parse.limits.allocation_bytes, self.buffer.len) orelse unreachable;
        }
        const AppendError = error{ LineTooLong, AllocationLimit, OutOfMemory };
        fn append(self: *Self, bytes: []const u8, backing: *core.Backing, arena: *core.Arena) AppendError!void {
            const cap = @min(self.options.max_line_bytes.raw(), self.options.parse.limits.input_bytes.raw()) +| 4;
            const room = limit.left(.fromRaw(cap), self.used) orelse aegis.assert.never("the line holds no more than its cap");
            if (limit.exceeds(bytes.len, room)) return error.LineTooLong;
            const needed = self.used + bytes.len;
            if (needed > self.buffer.len) try self.grow(needed, @min(cap, @max(needed, @max(@as(usize, 64), self.buffer.len *| 2))), backing, arena);
            @memcpy(self.buffer[self.used..][0..bytes.len], bytes);
            self.used = needed;
        }
        /// A line buffer of `wanted` bytes, or of what the allocation limit has
        /// left where that is less and still `needed`.
        fn grow(self: *Self, needed: usize, wanted: usize, backing: *core.Backing, arena: *core.Arena) AppendError!void {
            // No record is out while a line is read: what the arena keeps from
            // earlier ones only takes from what this line may have.
            if (self.growth(backing) < wanted) _ = arena.reset(.free_all);
            const capacity = @min(wanted, self.growth(backing));
            if (capacity < needed) return error.AllocationLimit;
            const next = try self.gpa.alloc(u8, capacity);
            @memcpy(next[0..self.used], self.buffer[0..self.used]);
            self.gpa.free(self.buffer);
            self.buffer = next;
            backing.limit = self.allocationLeft().raw();
        }
        /// Gives back what lines and records before now have left held, which
        /// the allocation limit counts: a line refused for it leaves the next
        /// one all of it.
        fn release(self: *Self, arena: *core.Arena) void {
            _ = arena.reset(.free_all);
            self.gpa.free(self.buffer);
            self.buffer = &.{};
            self.used = 0;
        }
        /// What the allocation limit has left beside the arena and the line
        /// buffer, which is held until the one after it has its bytes.
        fn growth(self: *const Self, backing: *const core.Backing) usize {
            const beyond_arena = limit.left(self.options.parse.limits.allocation_bytes, backing.live) orelse return 0;
            return (limit.left(beyond_arena, self.buffer.len) orelse return 0).raw();
        }
        fn record(self: *Self, terminated: bool, backing: *const core.Backing, arena: *core.Arena) Status {
            self.number += 1;
            var bytes = self.buffer[0..self.used];
            if (terminated and self.options.crlf and bytes.len != 0 and bytes[bytes.len - 1] == '\r') bytes = bytes[0 .. bytes.len - 1];
            if (!self.bom_checked) {
                self.bom_checked = true;
                if (self.options.skip_bom and self.record_offset == 0 and std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) {
                    bytes = bytes[3..];
                    self.record_offset += 3;
                }
            }
            self.ready = true;
            if (limit.exceeds(bytes.len, self.options.max_line_bytes)) {
                self.fault = error.LineTooLong;
                return .{ .failure = error.LineTooLong };
            }
            if (self.options.skip_blank and line.isBlank(bytes)) return .need_input;
            return self.parse(bytes, backing, arena);
        }
        /// The line `bytes`, whole in `buffer`, as a record. One there is no
        /// memory for is kept for the next call, and is not at fault.
        fn parse(self: *Self, bytes: []const u8, backing: *const core.Backing, arena: *core.Arena) Status {
            self.unparsed = null;
            var options = self.options.parse;
            options.limits.allocation_bytes = self.allocationLeft();
            const value = Json.parseLeaky(T, arena.allocator(), bytes, options) catch |failure| {
                const err = if (failure == error.OutOfMemory and backing.limited) error.AllocationLimit else failure;
                if (err == error.OutOfMemory) {
                    self.unparsed = bytes;
                    return .{ .failure = err };
                }
                self.fault = err;
                if (err == error.AllocationLimit) self.release(arena);
                if (self.options.on_malformed == .skip and err != error.AllocationLimit) {
                    self.skipped += 1;
                    return .need_input;
                }
                return .{ .failure = err };
            };
            return .{ .record = .{ .value = value, .line = bytes, .number = self.number, .offset = self.record_offset } };
        }
        /// The line there was no memory to parse, parsed now, or null where
        /// there is none.
        fn again(self: *Self, backing: *const core.Backing, arena: *core.Arena) ?Status {
            const bytes = self.unparsed orelse return null;
            _ = arena.reset(.retain_capacity);
            return self.parse(bytes, backing, arena);
        }
        /// Takes bytes of `chunk` up to the end of the next record, or all of
        /// them where none ends: `consumed` says how many, whatever the status,
        /// and the next call is given what is after them. A record's value and
        /// bytes are good until the next `push`, `finish` or `deinit`.
        ///
        /// A line that is refused is passed over, and the call after goes on
        /// with the one after it, one too long by as much at a time as
        /// `Options.recovery_bytes` says. `error.OutOfMemory` refuses none: the next
        /// call, with whatever is left to give it, an empty `chunk` too, goes
        /// on with the line there was no memory for.
        pub fn push(self: *Self, chunk: []const u8) Result {
            var backing: core.Backing = .{ .gpa = self.gpa, .limit = self.allocationLeft().raw(), .live = self.arena_resident_bytes };
            // The arena for this call: its nodes are counted, and its state is
            // the decoder's again when the call ends.
            var arena: core.Arena = .{ .inner = self.arena.state.promote(backing.allocator()) };
            defer {
                self.arena.state = arena.inner.state;
                self.arena_resident_bytes = backing.live;
            }
            return self.pushWith(chunk, &backing, &arena);
        }
        fn pushWith(self: *Self, chunk: []const u8, backing: *core.Backing, arena: *core.Arena) Result {
            if (self.finished) return .{ .consumed = 0, .status = .{ .failure = error.Finished } };
            if (self.again(backing, arena)) |status| if (status != .need_input) return .{ .consumed = 0, .status = status };
            self.advance(arena);
            var at: usize = 0;
            while (at < chunk.len) {
                const part = framing.part(chunk[at..], if (self.discarding) (limit.left(self.options.recovery_bytes, self.recovered) orelse aegis.assert.never("what was passed over begins at zero again once it is all of the limit")).raw() else chunk.len - at);
                if (self.discarding) {
                    at += part.consumed;
                    self.consumed += part.consumed;
                    self.recovered += part.consumed;
                    if (part.terminated) {
                        self.discarding = false;
                        self.record_offset = self.consumed;
                    } else if (aegis.units.Bytes(usize).fromRaw(self.recovered).eql(self.options.recovery_bytes)) {
                        self.recovered = 0;
                        return .{ .consumed = at, .status = .{ .failure = error.RecoveryLimit } };
                    }
                    continue;
                }
                const payload = chunk[at..][0 .. part.consumed - @intFromBool(part.terminated)];
                self.append(payload, backing, arena) catch |err| {
                    // Memory there was none of may be there at the next push. A
                    // line past a limit is past it then too: it is refused, and
                    // passed over to its end.
                    if (err == error.OutOfMemory) return .{ .consumed = at, .status = .{ .failure = err } };
                    if (err == error.AllocationLimit) self.release(arena) else self.used = 0;
                    self.discarding = true;
                    self.recovered = 0;
                    self.number += 1;
                    self.fault = err;
                    return .{ .consumed = at, .status = .{ .failure = err } };
                };
                at += part.consumed;
                self.consumed += part.consumed;
                if (part.terminated) {
                    const status = self.record(true, backing, arena);
                    if (status != .need_input) return .{ .consumed = at, .status = status };
                    self.advance(arena);
                }
            }
            return .{ .consumed = at, .status = .need_input };
        }
        /// Ends the input: a line it left without a terminator is what
        /// `Options.final_record` says, and `push` is `error.Finished` from here
        /// on. After `error.OutOfMemory`, from the last `push` or from this,
        /// `finish` returns the record there was no memory for.
        pub fn finish(self: *Self) Result {
            if (self.finished and self.unparsed == null) return .{ .consumed = 0, .status = .need_input };
            var backing: core.Backing = .{ .gpa = self.gpa, .limit = self.allocationLeft().raw(), .live = self.arena_resident_bytes };
            // The arena for this call: its nodes are counted, and its state is
            // the decoder's again when the call ends.
            var arena: core.Arena = .{ .inner = self.arena.state.promote(backing.allocator()) };
            defer {
                self.arena.state = arena.inner.state;
                self.arena_resident_bytes = backing.live;
            }
            self.finished = true;
            // A line kept is whole, and nothing was taken after it.
            if (self.again(&backing, &arena)) |status| return .{ .consumed = 0, .status = status };
            self.advance(&arena);
            if (self.discarding or self.used == 0) return .{ .consumed = 0, .status = .need_input };
            return .{ .consumed = 0, .status = switch (self.options.final_record) {
                .accept => self.record(false, &backing, &arena),
                .require_terminator => .{ .failure = error.TruncatedRecord },
                .drop => .need_input,
            } };
        }
    };
}
