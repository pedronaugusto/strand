//! One bounded typed mapping kernel over immediate semantic events.
const std = @import("std");
const aegis = @import("aegis");
const limit = @import("limit.zig");
const descriptor = @import("descriptor.zig");
const ctx = @import("context.zig");
const model = @import("model.zig");
const key_index = @import("key_index.zig");
const scalars = @import("scalars.zig");
const text_form = @import("text_form.zig");
const containers = @import("containers.zig");
const entries_of = @import("entries.zig");
const xenoglyph = @import("xenoglyph");

/// Backend.next(context, request) must meter wire reads/scratch through context before
/// doing that work, validate grammar, and distinguish input from scratch spans.
/// endInput verifies no trailing value. All backend errors are named.
/// `reading` is what of the context's acceptance the compiled record paths
/// take (`Reading`), and covers it.
pub fn deserialize(comptime T: type, backend: anytype, c: *ctx.Context, comptime reading: ctx.Reading) Errors(T, @TypeOf(backend.*), reading)!T {
    comptime descriptor.check(T, @TypeOf(backend.*).capabilities, true, .borrowed);
    return deserializeOver(T, null, backend, c, reading);
}
/// `deserialize` over `prior`, where there is one (`Cursor.readOver`).
fn deserializeOver(comptime T: type, prior: anytype, backend: anytype, c: *ctx.Context, comptime reading: ctx.Reading) Errors(T, @TypeOf(backend.*), reading)!T {
    aegis.assert.invariant(reading.covers(c.acceptance), "the compiled reading takes every record the acceptance asks for");
    var cursor: Cursor(@TypeOf(backend.*), reading) = .{ .backend = backend, .context = c };
    const value = try cursor.readOver(T, .{}, prior);
    try backend.endInput(c);
    return value;
}

/// A value made by `seed`: a value whose `strandDeserializeSeed(self, access)` reads
/// one value through its access, as a codec does, and returns what it makes. A seed
/// carries what the type alone cannot (serde's `DeserializeSeed`): state the reading
/// needs, handed down to each nested value by a seed of its own (`elementSeed`).
/// Its return type is written out, its errors a named set.
pub fn deserializeSeeded(seed: anytype, backend: anytype, c: *ctx.Context, comptime reading: ctx.Reading) SeedErrors(@TypeOf(seed), @TypeOf(backend.*), reading)!SeedOut(@TypeOf(seed), @TypeOf(backend.*), reading) {
    aegis.assert.invariant(reading.covers(c.acceptance), "the compiled reading takes every record the acceptance asks for");
    var cursor: Cursor(@TypeOf(backend.*), reading) = .{ .backend = backend, .context = c };
    const value = try cursor.readSeed(seed);
    try backend.endInput(c);
    return value;
}

/// What a format's runner reads: a type, or a seed's value when `T` is `Seeded`.
pub fn Seeded(comptime Seed: type) type {
    return struct {
        pub const strand_seed = Seed;
    };
}

fn isSeeded(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => @hasDecl(T, "strand_seed"),
        else => false,
    };
}

/// The runtime seed a runner of `T` holds: the seed for `Seeded`, nothing otherwise.
pub fn SeedOf(comptime T: type) type {
    return if (isSeeded(T)) T.strand_seed else struct {};
}

/// The seed a runner of a plain `T` holds, which is none; a seeded runner is
/// always given its seed.
pub fn unseeded(comptime T: type) SeedOf(T) {
    return if (isSeeded(T)) undefined else .{};
}

/// What reading `T` from `Backend` makes: `T`, or the seed's value.
pub fn Out(comptime T: type, comptime Backend: type, comptime reading: ctx.Reading) type {
    return if (isSeeded(T)) SeedOut(T.strand_seed, Backend, reading) else T;
}

fn DecodeAsErrors(comptime T: type, comptime Backend: type, comptime reading: ctx.Reading) type {
    return if (isSeeded(T)) SeedErrors(T.strand_seed, Backend, reading) else Errors(T, Backend, reading);
}

/// `deserialize`, or `deserializeSeeded` with `seed` when `T` is `Seeded`: the one
/// call every format's runner makes.
pub fn decodeAs(comptime T: type, seed: SeedOf(T), backend: anytype, c: *ctx.Context, comptime reading: ctx.Reading) DecodeAsErrors(T, @TypeOf(backend.*), reading)!Out(T, @TypeOf(backend.*), reading) {
    if (comptime isSeeded(T)) return deserializeSeeded(seed, backend, c, reading);
    return deserialize(T, backend, c, reading);
}

fn SeedResult(comptime Seed: type, comptime Backend: type, comptime reading: ctx.Reading) type {
    return @TypeOf(@as(Seed, undefined).strandDeserializeSeed(@as(*PolicyAccess(Backend, reading, .{}), undefined)));
}

/// The value a seed makes.
pub fn SeedOut(comptime Seed: type, comptime Backend: type, comptime reading: ctx.Reading) type {
    return @typeInfo(SeedResult(Seed, Backend, reading)).error_union.payload;
}

fn SeedErrors(comptime Seed: type, comptime Backend: type, comptime reading: ctx.Reading) type {
    const errors = @typeInfo(SeedResult(Seed, Backend, reading)).error_union.error_set;
    if (@typeInfo(errors).error_set.error_names == null) @compileError("seeds require a named error set");
    return ctx.DecodeError || Backend.Error || errors;
}

/// Whether `name` is `spelling`, a name the schema spells at compile time:
/// a short one is compared a byte at a time with no call.
inline fn spelled(name: []const u8, comptime spelling: []const u8) bool {
    if (name.len != spelling.len) return false;
    if (spelling.len > 32) return std.mem.eql(u8, name, spelling);
    inline for (spelling, 0..) |b, k| if (name[k] != b) return false;
    return true;
}

/// A record member's key, and the field it names.
const Member = struct { name: []const u8, field: ?usize };

/// The field of `T` a key names by case folding (`Names.fold_case`): the
/// first of its names, fields in order and then aliases, the key folds to.
fn foldedField(comptime T: type, key: []const u8, c: *ctx.Context) error{WorkLimit}!?usize {
    const names = MemberNames(T);
    inline for (names.spellings, names.fields) |spelling, field_index| {
        try c.chargeWork(@as(usize, @min(key.len, spelling.len)) + 1);
        if (foldsTo(key, spelling)) return field_index;
    }
    return null;
}

/// Whether `key`, UTF-8, folds to `spelling`: code point by code point under
/// Unicode's simple case folding (CaseFolding.txt C and S), as Go's
/// `encoding/json` matches names, so `ſ` and the Kelvin sign fold to `s` and
/// `k` and `Σ`, `σ` and `ς` to one another. A sequence that is not UTF-8
/// matches only the same bytes.
fn foldsTo(key: []const u8, spelling: []const u8) bool {
    var k: usize = 0;
    var s: usize = 0;
    while (k < key.len and s < spelling.len) {
        if (key[k] < 0x80 and spelling[s] < 0x80) {
            if (std.ascii.toLower(key[k]) != std.ascii.toLower(spelling[s])) return false;
            k += 1;
            s += 1;
            continue;
        }
        const a = xenoglyph.utf8.decode(key[k..]);
        const b = xenoglyph.utf8.decode(spelling[s..]);
        const same = if (a.code_point == xenoglyph.utf8.replacement or b.code_point == xenoglyph.utf8.replacement)
            std.mem.eql(u8, key[k..][0..a.len], spelling[s..][0..b.len])
        else
            xenoglyph.case.simpleFold(a.code_point) == xenoglyph.case.simpleFold(b.code_point);
        if (!same) return false;
        k += a.len;
        s += b.len;
    }
    return k == key.len and s == spelling.len;
}

/// Whether `T` reads `null` itself: an optional, a raw value, a type whose
/// values include null (`strand_nullable`, a dynamic value), or a pointer to
/// one. Any other value keeps what it holds under `Nulls.keep`.
fn readsNull(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .optional, .null => true,
        .pointer => |p| p.size == .one and readsNull(p.child),
        .@"union" => |i| descriptor.has(T, "strand_nullable") or (descriptor.untagged(T) and for (i.field_types) |F| {
            if (readsNull(F)) break true;
        } else false),
        else => descriptor.has(T, "StrandRawFormat") or descriptor.has(T, "strand_nullable"),
    };
}

/// Whether `T` is a map: the core's own (`Pairs`) or one of std's.
fn isMap(comptime T: type) bool {
    return isPairs(T) or containers.map(T) != null;
}
fn isPairs(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and descriptor.has(T, "StrandKey") and @hasField(T, "items");
}

/// Whether `T` is read as a record by its fields: not a tuple, nor a type with
/// a reading of its own.
fn isRecord(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => |i| !i.is_tuple and !descriptor.has(T, "strandDeserialize") and !descriptor.spelled(T, .normal) and scalars.kind(T) == null and containers.map(T) == null,
        else => false,
    };
}

/// A union's record whose first member, the tag, is read: the members its
/// head gave, that one among them, and the tag's key, which no other has.
const Routed = struct { len: ?usize, tag: []const u8 };

/// A union's record that was passed over to its end before its arm was known:
/// where it lies, how many members it has, how many of them came before the
/// tag, and its content, if the union names one.
const PassedOver = struct {
    start: usize,
    end: usize,
    count: usize,
    before: usize,
    payload: ?Region,
    again: ?usize,
    unknown: descriptor.Unknown,
};

/// Whether `null` empties `T` under `Nulls.keep`: a sequence or a map.
/// Text and bytes are values, not sequences.
fn emptiedByNull(comptime T: type) bool {
    if (comptime isMap(T)) return true;
    return switch (@typeInfo(T)) {
        .pointer => |p| p.size == .slice and p.child != u8,
        else => false,
    };
}

/// Whether reading `T` into a value merges with it (`Duplicates.merge`): a
/// record, an optional, a pointer, a sequence, an array or a map. Anything
/// else, a type with a reading of its own among them, is read afresh.
fn merges(comptime T: type, comptime policy: descriptor.Value) bool {
    if (comptime isMap(T)) return true;
    if (comptime descriptor.has(T, "strandDeserialize") or descriptor.spelled(T, policy.as) or scalars.kind(T) != null) return false;
    return switch (@typeInfo(T)) {
        .optional => true,
        .pointer => |p| p.size == .one or (p.size == .slice and p.child != u8),
        .array => |i| i.child != u8 or policy.as == .normal,
        .@"struct" => |i| !i.is_tuple,
        else => false,
    };
}

/// Whether reading `T` over a value goes into it (`Reading.over`): what merges,
/// and a union, whose arm the input may name again.
fn goesInto(comptime T: type, comptime policy: descriptor.Value) bool {
    if (comptime merges(T, policy)) return true;
    return @typeInfo(T) == .@"union" and !descriptor.has(T, "strandDeserialize") and !descriptor.spelled(T, policy.as) and scalars.kind(T) == null;
}

/// Whether `prior` is there: known when compiled, so that a reading over
/// nothing is the plain one.
fn hasPrior(comptime Prior: type) bool {
    return Prior != @TypeOf(null);
}
/// What `prior` holds in its arm `arm`; null where it is in another.
fn heldIn(comptime T: type, comptime arm: []const u8, prior: *const T) ?@FieldType(T, arm) {
    return switch (prior.*) {
        inline else => |value, tag| if (comptime std.mem.eql(u8, @tagName(tag), arm)) value else null,
    };
}

/// The names a record's keys are matched against: every member's, in
/// declaration order, then the aliases; which member each names; and, for each
/// field, the position of the name after its own, which is the one a writer
/// that keeps declaration order puts next.
fn MemberNames(comptime T: type) type {
    @setEvalBranchQuota(100_000);
    const members = descriptor.Members(T).list;
    var n = 0;
    for (members) |m| {
        n += 1 + m.policy().aliases.len;
    }
    var list: [n][]const u8 = undefined;
    var owners: [n]usize = undefined;
    var after: [members.len]usize = @splat(0);
    var k = 0;
    for (members, 0..) |m, index| {
        list[k] = m.policy().name;
        owners[k] = index;
        k += 1;
    }
    const primaries = k;
    for (0..primaries) |p| after[owners[p]] = (p + 1) % primaries;
    for (members, 0..) |m, index| {
        for (m.policy().aliases) |alias| {
            list[k] = alias;
            owners[k] = index;
            k += 1;
        }
    }
    const frozen_list = list;
    const frozen_owners = owners;
    const frozen_after = after;
    return struct {
        pub const spellings: []const []const u8 = &frozen_list;
        pub const fields: []const usize = &frozen_owners;
        pub const next = frozen_after;
    };
}

/// The keys of a record that matched no field, kept to refuse one given twice: the first few
/// compared one by one, and past them found by their hashes.
const Ignored = struct {
    first: [8][]const u8 = undefined,
    len: usize = 0,
    /// All of them, once there are more than `first` holds.
    all: key_index.Names(void) = .{},

    fn deinit(self: *Ignored, c: *ctx.Context) void {
        self.all.deinit(c.allocator());
    }
    fn add(self: *Ignored, c: *ctx.Context, name: []const u8) ctx.DecodeError!void {
        if (self.len < self.first.len) {
            for (self.first[0..self.len]) |prior| {
                try c.chargeWork(@min(name.len, prior.len));
                if (std.mem.eql(u8, name, prior)) return error.DuplicateField;
            }
            self.first[self.len] = name;
            self.len += 1;
            return;
        }
        if (self.all.count() == 0) for (self.first) |prior| {
            _ = try entries_of.indexed(void, &self.all, c, prior, {});
        };
        if (try entries_of.indexed(void, &self.all, c, name, {}) != null) return error.DuplicateField;
    }
};

/// Where a value lies in the input, to be replayed.
const Region = struct { start: usize, end: usize };

/// Where in `backend` the next value begins, which a replay of it starts at. A
/// format whose place is that of what it read last says it apart, as
/// `valueOffset`.
inline fn nextValue(backend: anytype) usize {
    return if (comptime @hasDecl(@TypeOf(backend.*), "valueOffset")) backend.valueOffset() else backend.offset();
}

/// What a backend's `replay` starts: itself, or what a wrapper wraps.
fn Replayed(comptime Backend: type) type {
    return if (@hasDecl(Backend, "Replayed")) Backend.Replayed else Backend;
}

/// Text a backend hands over is UTF-8 once one of them has checked it.
inline fn validText(comptime Backend: type, bytes: []const u8) bool {
    return Backend.capabilities.utf8_text or std.unicode.utf8ValidateSlice(bytes);
}

pub fn Cursor(comptime Backend: type, comptime reading: ctx.Reading) type {
    return struct {
        backend: *Backend,
        context: *ctx.Context,
        pending: ?model.Event = null,
        pending_start: usize = 0,
        request: model.Request = .{},
        first_event: bool = true,
        /// Whether what is read is a member given again, which merges with what
        /// the one before it left and is not put over it.
        merging: if (reading.over) bool else void = if (reading.over) false else {},
        const Self = @This();
        const Error = ctx.DecodeError || Backend.Error;
        /// Whether a member passed over may come again: where each item of a
        /// sequence is a member, nothing read it to say it was no sequence.
        const passed_again = Backend.capabilities.repeated_members;
        /// The next event, as the backend makes it. Nothing is kept: `peek` keeps
        /// it for the caller who wants to look first.
        inline fn fetch(self: *Self) Error!model.Event {
            return self.fetchAs(self.request);
        }
        inline fn fetchAs(self: *Self, request: model.Request) Error!model.Event {
            if (self.context.diagnostics) |d| d.offset = nextValue(self.backend);
            const event = self.backend.next(self.context, request) catch |err| {
                if (self.context.diagnostics) |d| d.offset = self.backend.offset();
                return err;
            };
            if (self.first_event) {
                if (self.context.depth == 0 and !Backend.capabilities.scalar_roots and event != .begin) return error.UnsupportedValue;
                self.first_event = false;
            }
            return event;
        }
        /// Looking reads nothing yet: a limit that a value kept as its bytes
        /// need not hold to is refused by what takes the event (`take`, and
        /// `start` or `skip` by the depth it enters).
        fn peek(self: *Self) Error!model.Event {
            if (self.pending == null) {
                self.pending_start = nextValue(self.backend);
                var request = self.request;
                if (comptime passesSyntax(Backend)) request.ahead = self.context.acceptance.raw == .syntax;
                self.pending = try self.fetchAs(request);
            }
            return self.pending.?;
        }
        /// Where the next value begins.
        fn valueStart(self: *const Self) usize {
            return if (self.pending != null) self.pending_start else nextValue(self.backend);
        }
        /// Whether the container being read has no more members. A format that can
        /// tell without producing the next member's event says so, so that the
        /// member is fetched knowing the type it was asked for.
        fn atEnd(self: *Self) Error!bool {
            if (self.pending) |event| return event == .end;
            if (comptime tellsEnd(Backend)) return self.backend.atEnd();
            return try self.peek() == .end;
        }
        fn take(self: *Self) Error!model.Event {
            if (self.pending) |event| {
                self.pending = null;
                if (comptime passesSyntax(Backend)) {
                    if (event == .number and limit.exceeds(event.number.bytes.len, self.context.limits.numeric_bytes)) return error.LengthLimit;
                }
                return event;
            }
            return self.fetch();
        }
        fn end(self: *Self) Error!void {
            if (try self.take() != .end) return error.SyntaxError;
        }
        fn start(self: *Self, expected: model.Kind) Error!model.Compound {
            self.request = .{ .expected = switch (expected) {
                .sequence => .sequence,
                .tuple => .tuple,
                .named_tuple => .named_tuple,
                .map => .map,
                .record => .record,
                .variant => .variant,
                .named_unit => .named_unit,
                .newtype => .newtype,
                .some => .some,
            } };
            const header: model.Compound = opened: {
                if (comptime @hasDecl(Backend, "open")) if (self.pending == null) {
                    if (self.context.diagnostics) |d| d.offset = self.backend.offset();
                    const found = self.backend.open(self.context, self.request) catch |err| {
                        if (self.context.diagnostics) |d| d.offset = self.backend.offset();
                        return err;
                    };
                    if (found) |compound| {
                        self.first_event = false;
                        break :opened compound;
                    }
                };
                const event = try self.take();
                if (event != .begin) return error.UnexpectedType;
                break :opened event.begin;
            };
            if (header.name.len != 0) {
                try self.context.span(header.name.len, false);
                try self.context.chargeWork(header.name.len);
                if (!std.unicode.utf8ValidateSlice(header.name)) return error.InvalidUtf8;
            }
            if (header.len == null and !Backend.capabilities.indefinite_containers) return error.UnsupportedValue;
            // A format that spells a union as a record of one member is asked
            // for a union and answers with that record.
            const union_record = expected == .variant and Backend.capabilities.variant_record and (header.kind == .record or header.kind == .map);
            if (header.kind != expected and !union_record and !(expected == .tuple and header.kind == .sequence) and !(expected == .record and header.kind == .map) and !(expected == .map and header.kind == .record)) return error.UnexpectedType;
            try self.context.enter();
            errdefer self.context.leave();
            if (header.len) |n| try self.context.count(n);
            return header;
        }
        /// How many items the container just opened holds, where the backend
        /// knows before reading them (a tape): only a slice's first allocation
        /// is sized by it, so every check runs as it does without it.
        inline fn opened(self: *const Self) ?usize {
            return if (comptime @hasDecl(Backend, "opened")) self.backend.opened() else null;
        }
        /// The capacity a growing slice of `current` items takes next: what the
        /// backend said the container holds the first time, else twice as many.
        inline fn capacityAfter(current: usize, hint: ?usize, ceiling: usize) error{AllocationLimit}!usize {
            if (current == 0) if (hint) |n| return @min(@max(n, 1), ceiling);
            return ctx.Context.grownCapacity(current, ceiling);
        }
        fn equals(self: *Self, a: []const u8, b: []const u8) Error!bool {
            try self.context.chargeWork(@min(a.len, b.len));
            return std.mem.eql(u8, a, b);
        }
        /// A value of one kind read by the backend's own reader of that kind,
        /// with no event between: `null` when the next value is of another
        /// kind, which the event path then reads and refuses or takes.
        inline fn direct(self: *Self, comptime reader: []const u8) Error!@typeInfo(@typeInfo(@TypeOf(@field(Backend, reader))).@"fn".return_type.?).error_union.payload {
            if (self.pending != null) return null;
            if (self.context.diagnostics) |d| d.offset = self.backend.offset();
            const result = @field(Backend, reader)(self.backend, self.context) catch |err| {
                if (self.context.diagnostics) |d| d.offset = self.backend.offset();
                return err;
            };
            if (result != null) try self.directDone();
            return result;
        }
        /// An integer read and converted by the backend in one pass, as
        /// `direct` reads a value.
        inline fn directInteger(self: *Self, comptime T: type) Error!?T {
            if (self.pending != null) return null;
            if (self.context.diagnostics) |d| d.offset = self.backend.offset();
            const result = self.backend.integer(T, self.context) catch |err| {
                if (self.context.diagnostics) |d| d.offset = self.backend.offset();
                return err;
            };
            if (result != null) try self.directDone();
            return result;
        }
        inline fn directDone(self: *Self) Error!void {
            if (self.first_event and self.context.depth == 0 and !Backend.capabilities.scalar_roots) return error.UnsupportedValue;
            self.first_event = false;
        }
        /// The key of the next member of the record being read, or `null`
        /// where it closes, the close taken. A format that reads a key and
        /// the separators around it in one step says so with `memberKey`.
        inline fn member(self: *Self) Error!?[]const u8 {
            if (comptime @hasDecl(Backend, "memberKey")) if (self.pending == null) {
                if (self.context.diagnostics) |d| d.offset = self.backend.offset();
                const span = (self.backend.memberKey(self.context) catch |err| {
                    if (self.context.diagnostics) |d| d.offset = self.backend.offset();
                    return err;
                }) orelse return null;
                try self.context.node();
                try self.context.span(span.bytes.len, true);
                try self.context.chargeWork(span.bytes.len);
                if (!validText(Backend, span.bytes)) return error.InvalidUtf8;
                return span.bytes;
            };
            if (try self.atEnd()) {
                try self.end();
                return null;
            }
            return try self.key();
        }
        /// The next member of a record of `T`: the field its key names, or
        /// the key when it names none, or `null` where the record closes, the
        /// close taken. `hint` is the name expected next: a writer keeps
        /// declaration order. A format that can match a key against the
        /// schema's names where it lies says so with `memberOf`.
        inline fn recordMember(self: *Self, comptime T: type, hint: usize) Error!?Member {
            const names = MemberNames(T);
            if (comptime @hasDecl(Backend, "memberOf")) if (self.pending == null) {
                if (self.context.diagnostics) |d| d.offset = self.backend.offset();
                const found = (self.backend.memberOf(self.context, names.spellings, hint) catch |err| {
                    if (self.context.diagnostics) |d| d.offset = self.backend.offset();
                    return err;
                }) orelse return null;
                try self.context.node();
                try self.context.span(found.name.len, true);
                try self.context.chargeWork(found.name.len);
                if (!validText(Backend, found.name)) return error.InvalidUtf8;
                if (names.fields.len == 0) return .{ .name = found.name, .field = null };
                if (found.index) |k| return .{ .name = found.name, .field = names.fields[k] };
                return .{ .name = found.name, .field = try self.folded(T, found.name) };
            };
            const name = (try self.member()) orelse return null;
            inline for (names.spellings, names.fields) |spelling, field_index| {
                if (spelled(name, spelling)) return .{ .name = name, .field = field_index };
            }
            return .{ .name = name, .field = try self.folded(T, name) };
        }
        /// The field a key no name spells exactly finds by case folding, where
        /// the reading asks for it.
        inline fn folded(self: *Self, comptime T: type, name: []const u8) Error!?usize {
            if (self.context.acceptance.names != .fold_case) return null;
            return foldedField(T, name, self.context);
        }
        /// Whether the next value is `null`, taken if it is: by the format's
        /// own reader where it has one (`none`), else by its event.
        fn takeNull(self: *Self) Error!bool {
            if (comptime readsNone(Backend)) if (self.pending == null) {
                if (self.context.diagnostics) |d| d.offset = self.backend.offset();
                const found = self.backend.none(self.context) catch |err| {
                    if (self.context.diagnostics) |d| d.offset = self.backend.offset();
                    return err;
                };
                if (found) try self.directDone();
                return found;
            };
            if (try self.peek() != .none) return false;
            _ = try self.take();
            return true;
        }
        /// What a value read fresh holds where `null` keeps it (`Nulls.keep`):
        /// its type's zero. A type with none refuses the null.
        fn zero(self: *Self, comptime T: type) Errors(T, Backend, reading)!T {
            if (comptime isPairs(T)) return .{ .items = &.{} };
            if (comptime containers.map(T) != null) return @as(T, .empty);
            switch (@typeInfo(T)) {
                .bool => return false,
                .int, .float => return 0,
                .void => return {},
                .optional => return null,
                .pointer => |i| switch (i.size) {
                    .slice => return try self.context.allocPointer(T, 0),
                    .one => {
                        const storage = try self.context.allocPointer(T, 1);
                        storage.* = try self.zero(i.child);
                        return storage;
                    },
                    else => return error.UnexpectedType,
                },
                .array => |i| {
                    var value: T = undefined;
                    for (&value) |*element| element.* = try self.zero(i.child);
                    if (comptime i.sentinel()) |sentinel| value[i.len] = sentinel;
                    return value;
                },
                .@"struct" => |i| {
                    if (comptime descriptor.spelled(T, .normal) or descriptor.has(T, "StrandRawFormat") or descriptor.has(T, "strand_bytes") or descriptor.has(T, "strand_scalar")) return error.UnexpectedType;
                    var value: T = undefined;
                    if (i.is_tuple) {
                        inline for (i.field_names, i.field_attrs) |name, attrs| {
                            if (!attrs.@"comptime") @field(value, name) = try self.zero(@FieldType(T, name));
                        }
                        return value;
                    }
                    const members = comptime descriptor.Members(T);
                    inline for (members.list) |m| {
                        if (!m.constant) @field(m.owner(&value), m.name) = try self.missing(T, m);
                    }
                    if (comptime members.keeper) |m| @field(m.owner(&value), m.name) = try self.nothingKept(T);
                    return value;
                },
                else => return error.UnexpectedType,
            }
        }
        /// What a member of `T` that was not given holds: what a flattened field
        /// on the way to it has in its default, or its own default.
        fn missing(self: *Self, comptime T: type, comptime m: descriptor.Member) Errors(T, Backend, reading)!m.Type() {
            const outer = comptime m.outer(T);
            if (outer) |value| return cloneField(m.Type(), comptime copyPolicy(m.Owner, m.name), value, self.context);
            return self.defaultOf(m.Owner, m.name);
        }
        /// What the field that keeps `T`'s other members holds where there was
        /// none: its default, or nothing.
        fn nothingKept(self: *Self, comptime T: type) Errors(T, Backend, reading)!descriptor.Members(T).keeper.?.Type() {
            const m = comptime descriptor.Members(T).keeper.?;
            const F = m.Type();
            const literal = comptime m.literal(T);
            if (literal) |value| return cloneField(F, comptime m.policy().value(), value, self.context);
            return if (comptime isPairs(F)) .{ .items = &.{} } else .empty;
        }
        /// A field's default, as a record fills a field no member gave: its
        /// declared default made, or its literal default copied.
        fn defaultOf(self: *Self, comptime T: type, comptime name: []const u8) Errors(T, Backend, reading)!@FieldType(T, name) {
            const F = @FieldType(T, name);
            const declared = comptime descriptor.fieldOptions(T, name);
            if (@hasField(@TypeOf(declared), "default") and @typeInfo(@TypeOf(declared.default)) == .@"fn") {
                const value = try declared.default(self.context);
                if (comptime @typeInfo(F) == .pointer) {
                    const pointer = @typeInfo(F).pointer;
                    if (comptime pointer.size == .slice and pointer.child == u8 and !@hasField(@TypeOf(declared), "codec")) {
                        try self.context.span(value.len, false);
                        try self.context.chargeWork(value.len);
                        if ((comptime descriptor.field(T, name)).as.utf8() and !std.unicode.utf8ValidateSlice(value)) return error.InvalidUtf8;
                    }
                }
                return value;
            }
            const default_value = (comptime descriptor.default(T, name)) orelse return error.MissingField;
            return cloneField(F, comptime copyPolicy(T, name), default_value, self.context);
        }
        fn key(self: *Self) Error![]const u8 {
            self.request = .{ .expected = .text };
            try self.context.node();
            const event = try self.take();
            if (event != .text) return error.UnexpectedType;
            try self.context.span(event.text.bytes.len, true);
            try self.context.chargeWork(event.text.bytes.len);
            if (!validText(Backend, event.text.bytes)) return error.InvalidUtf8;
            return event.text.bytes;
        }
        fn integer(self: *Self, comptime T: type, number: model.Integer) Error!T {
            @setRuntimeSafety(true);
            const i = @typeInfo(T).int;
            const U = @Int(.unsigned, i.bits);
            if (limit.exceeds(number.magnitude.len, self.context.limits.numeric_bytes)) return error.LengthLimit;
            try self.context.chargeWork(number.magnitude.len);
            var value: U = 0;
            var n = number.magnitude.len;
            while (n > 0) {
                n -= 1;
                if (i.bits < 8) {
                    if (value != 0 or number.magnitude[n] > std.math.maxInt(U)) return error.NumberOutOfRange;
                    // safe: the byte was checked against the destination width.
                    value = @intCast(number.magnitude[n]); // safe: checked destination bounds or Zig-provided typed storage precede this conversion.
                } else {
                    if (i.bits == 8) {
                        if (value != 0) return error.NumberOutOfRange;
                        value = number.magnitude[n];
                    } else {
                        if (value > std.math.maxInt(U) >> 8) return error.NumberOutOfRange;
                        value = (value << 8) | number.magnitude[n];
                    }
                }
            }
            if (i.signedness == .unsigned) {
                if (number.negative and value != 0) return error.NumberOutOfRange;
                return value;
            }
            if (i.bits == 0) return 0;
            if (number.negative) {
                const minimum: U = @as(U, 1) << (i.bits - 1);
                if (value > minimum) return error.NumberOutOfRange;
                if (value == minimum) return std.math.minInt(T);
                // safe: value is strictly below the magnitude of the signed min.
                return -@as(T, @intCast(value)); // safe: checked destination bounds or Zig-provided typed storage precede this conversion.
            }
            if (value > std.math.maxInt(T)) return error.NumberOutOfRange;
            // safe: positive magnitude was checked against the signed maximum.
            return @intCast(value); // safe: checked destination bounds or Zig-provided typed storage precede this conversion.
        }
        fn readInteger(self: *Self, comptime T: type) Error!T {
            @setRuntimeSafety(true);
            if (comptime @hasDecl(Backend, "integer")) {
                if (try self.directInteger(T)) |value| return value;
            }
            if (comptime @hasDecl(Backend, "number") and @hasDecl(Backend, "parseInteger")) {
                if (try self.direct("number")) |lexeme| return Backend.parseInteger(T, lexeme, self.context);
            }
            const event = try self.take();
            if (event == .number) {
                if (comptime @hasDecl(Backend, "parseInteger")) return Backend.parseInteger(T, event.number.bytes, self.context);
                return error.UnexpectedType;
            }
            if (event != .integer) return error.UnexpectedType;
            return self.integer(T, event.integer);
        }
        fn readFloat(self: *Self, comptime T: type, comptime policy: descriptor.Value) Error!T {
            @setRuntimeSafety(true);
            if (comptime @hasDecl(Backend, "number") and @hasDecl(Backend, "parseFloat")) {
                if (try self.direct("number")) |lexeme| return Backend.parseFloat(T, lexeme, policy.exact, self.context);
            }
            const event = try self.take();
            if (event == .number) {
                if (comptime @hasDecl(Backend, "parseFloat")) return Backend.parseFloat(T, event.number.bytes, policy.exact, self.context);
                return error.UnexpectedType;
            }
            if (event != .floating) return error.UnexpectedType;
            // safe: float narrowing is the declared destination's rounding;
            // overflow is explicitly rejected before publishing the result.
            if (!Backend.capabilities.nonfinite_floats and !std.math.isFinite(event.floating)) return error.UnsupportedValue;
            const value = model.narrowFloat(T, event.floating);
            if (std.math.isFinite(event.floating) and !std.math.isFinite(value)) return error.NumberOutOfRange;
            if (policy.exact and std.math.isFinite(event.floating) and @as(f128, value) != event.floating) return error.InexactNumber;
            return value;
        }
        pub fn read(self: *Self, comptime T: type, comptime policy: descriptor.Value) Errors(T, Backend, reading)!T {
            @setRuntimeSafety(true);
            comptime descriptor.checkAs(T, policy.as, Backend.capabilities, true, .borrowed);
            self.request = typeRequest(T, policy);
            if (self.context.diagnostics) |d| d.expected = self.request.expected;
            try self.context.node();
            try self.context.chargeWork(1);
            if (comptime descriptor.spelled(T, policy.as)) return self.readSpelled(T, policy);
            if (comptime descriptor.has(T, "strandDeserialize")) {
                try self.context.enterHook();
                defer self.context.leaveHook();
                var access: PolicyAccess(Backend, reading, policy) = .{ .cursor = self };
                const value = try T.strandDeserialize(&access);
                if (!access.used or !access.complete) return error.CustomRejected;
                return value;
            }
            if (comptime scalars.kind(T)) |k| {
                if (k == .text) return scalars.parse(T, try self.textValue());
                return scalars.fromInteger(T, try self.readInteger(scalars.Representation(T)));
            }
            if (comptime containers.map(T) != null) return self.readMap(T, policy, .empty);
            switch (@typeInfo(T)) {
                .bool => {
                    const event = try self.take();
                    if (event != .boolean) return error.UnexpectedType;
                    return event.boolean;
                },
                .int => return self.readInteger(T),
                .float => return self.readFloat(T, policy),
                .void => {
                    if (try self.take() != .unit) return error.UnexpectedType;
                    return {};
                },
                .null => {
                    if (try self.take() != .none) return error.UnexpectedType;
                    return null;
                },
                .optional => |i| {
                    if (try self.peek() == .none) {
                        _ = try self.take();
                        return null;
                    }
                    const event = try self.peek();
                    if (event == .begin and event.begin.kind == .some) {
                        const header = try self.start(.some);
                        defer self.context.leave();
                        if (header.len) |n| if (n != 1) return error.SyntaxError;
                        const value: T = try self.read(i.child, policy);
                        try self.end();
                        return value;
                    }
                    // Optional presence is a type hint, not an extra wire node.
                    if (!self.context.replaying) self.context.items -= 1;
                    return try self.read(i.child, policy);
                },
                .pointer => |i| switch (i.size) {
                    .one => {
                        if (!self.context.replaying) self.context.items -= 1;
                        const storage = try self.context.allocPointer(T, 1);
                        storage.* = try self.read(i.child, policy);
                        return storage;
                    },
                    .slice => return self.slice(T, policy, null),
                    else => unreachable,
                },
                .array, .vector => return self.fixed(T, policy, null),
                .@"struct" => |i| {
                    if (i.is_tuple) {
                        const header = try self.start(.tuple);
                        defer self.context.leave();
                        if (header.len) |n| if (n != i.field_names.len) return error.UnexpectedType;
                        var value: T = undefined;
                        inline for (i.field_names, i.field_attrs, 0..) |name, attrs, position| {
                            const F = @FieldType(T, name);
                            const mark = self.enterElement(position);
                            if (comptime attrs.@"comptime") {
                                // A constant of the type: the element holds that
                                // value, as it is written, or the tuple is not one.
                                const found = try self.read(F, comptime descriptor.field(T, name).value());
                                if (!descriptor.same(F, found, @field(@as(T, undefined), name))) return error.UnexpectedType;
                            } else {
                                @field(value, name) = if (try self.keptByNull(F, comptime descriptor.field(T, name).value())) try self.zero(F) else try self.readField(T, name);
                            }
                            self.leaveElement(mark);
                        }
                        try self.end();
                        return value;
                    }
                    var value: T = undefined;
                    try self.recordAfresh(T, &value, null);
                    return value;
                },
                .@"enum" => return self.named(T, try self.symbolValue()),
                .@"union" => return self.readUnion(T, null),
                else => @compileError("unsupported core decode type"),
            }
        }
        /// The value of an enum that `name` names. Matched against the type's
        /// names in one pass, charged once: the names are a constant set.
        fn named(self: *Self, comptime T: type, name: []const u8) error{ WorkLimit, UnknownVariant }!T {
            try self.context.chargeWork(name.len);
            inline for (@typeInfo(T).@"enum".field_names) |variant| {
                const v = comptime descriptor.variant(T, variant);
                if (spelled(name, v.name)) return @field(T, variant);
                inline for (v.aliases) |alias| if (spelled(name, alias)) return @field(T, variant);
            }
            return error.UnknownVariant;
        }
        /// One of std's maps, its entries put into what `prior` holds.
        fn readMap(self: *Self, comptime T: type, comptime policy: descriptor.Value, prior: T) Errors(T, Backend, reading)!T {
            var access: PolicyAccess(Backend, reading, policy) = .{ .cursor = self };
            return access.mapFrom(T, prior);
        }
        /// A map's key of a type that is no text itself, from the text it has
        /// where every key is text.
        fn keyOf(self: *Self, comptime K: type, span: model.Span) Errors(K, Backend, reading)!K {
            if (comptime descriptor.spelled(K, .normal)) return self.parseSpelled(K, .{}, span);
            if (comptime scalars.kind(K)) |k| {
                if (k == .text) return scalars.parse(K, span.bytes);
                return scalars.fromInteger(K, try digits(scalars.Representation(K), span.bytes));
            }
            if (comptime @typeInfo(K) == .@"enum") return self.named(K, span.bytes);
            return digits(K, span.bytes);
        }
        /// An integer in the one spelling it is written in, so that no two
        /// keys are one number: a digit first that is no zero but for 0's own,
        /// and a sign where there is one to say.
        fn digits(comptime T: type, bytes: []const u8) error{ SyntaxError, NumberOutOfRange }!T {
            const signed = bytes.len > 1 and bytes[0] == '-';
            const magnitude = if (signed) bytes[1..] else bytes;
            if (magnitude.len == 0 or (magnitude[0] == '0' and (signed or magnitude.len != 1))) return error.SyntaxError;
            for (magnitude) |b| if (!std.ascii.isDigit(b)) return error.SyntaxError;
            return std.fmt.parseInt(T, bytes, 10) catch error.NumberOutOfRange;
        }
        /// A value read where it starts from nothing, at the root, as an
        /// element or as a map's value: a `null` that `Nulls.keep` takes for a
        /// type without one is the type's zero. A record's field is the
        /// record's to keep, and an optional's value its own.
        /// One value read by `seed` through an access, as a codec reads it.
        pub fn readSeed(self: *Self, seed: anytype) SeedErrors(@TypeOf(seed), Backend, reading)!SeedOut(@TypeOf(seed), Backend, reading) {
            self.request = .{};
            try self.context.node();
            try self.context.chargeWork(1);
            try self.context.enterHook();
            defer self.context.leaveHook();
            var access: PolicyAccess(Backend, reading, .{}) = .{ .cursor = self };
            const value = try seed.strandDeserializeSeed(&access);
            if (!access.used or !access.complete) return error.CustomRejected;
            return value;
        }
        pub inline fn readFresh(self: *Self, comptime T: type, comptime policy: descriptor.Value) Errors(T, Backend, reading)!T {
            if (try self.keptByNull(T, policy)) return self.zero(T);
            return self.read(T, policy);
        }
        /// A value read into a copy of `prior`, an optional `T`; one read
        /// afresh where that is null, or is `null` when compiled.
        inline fn readOver(self: *Self, comptime T: type, comptime policy: descriptor.Value, prior: anytype) Errors(T, Backend, reading)!T {
            if (comptime !hasPrior(@TypeOf(prior))) return self.readFresh(T, policy);
            var value: T = prior orelse return self.readFresh(T, policy);
            try self.readInto(T, policy, &value);
            return value;
        }
        /// Whether a sequence read into another takes its place whole.
        inline fn replacing(self: *const Self) bool {
            return if (comptime reading.over) !self.merging else false;
        }
        /// A value read into what `into` holds, as a member given again merges
        /// (`Duplicates.merge`): a record member by member, an optional's value,
        /// a pointer's, a sequence's elements by position, an array's, and a
        /// map's entries, a key given again taking its later value. Anything
        /// else is read afresh and replaces it. `null` under `Nulls.keep`
        /// leaves it, or empties a sequence or a map. Under `Reading.over` a
        /// sequence and an array are replaced, a map's entry is read into the
        /// one of its key, and a union into the arm it is in, named again.
        fn readInto(self: *Self, comptime T: type, comptime policy: descriptor.Value, into: *T) Errors(T, Backend, reading)!void {
            @setRuntimeSafety(true);
            if (try self.keptByNull(T, policy)) {
                if (comptime emptiedByNull(T)) into.* = try self.zero(T);
                return;
            }
            if (comptime !(if (reading.over) goesInto(T, policy) else merges(T, policy))) {
                into.* = try self.read(T, policy);
                return;
            }
            comptime descriptor.checkAs(T, policy.as, Backend.capabilities, true, .borrowed);
            self.request = typeRequest(T, policy);
            if (self.context.diagnostics) |d| d.expected = self.request.expected;
            try self.context.node();
            try self.context.chargeWork(1);
            if (comptime containers.map(T) != null) {
                if (comptime reading.over) {
                    var access: PolicyAccess(Backend, reading, policy) = .{ .cursor = self };
                    into.* = try access.mapOver(T, into.*);
                } else into.* = try self.readMap(T, policy, into.*);
                return;
            }
            if (comptime isPairs(T)) {
                const entry = @typeInfo(@FieldType(T, "items")).pointer.child;
                try self.context.enterHook();
                defer self.context.leaveHook();
                var access: PolicyAccess(Backend, reading, policy) = .{ .cursor = self };
                into.* = if (comptime reading.over) try access.mapOver(T, into.*) else .{ .items = try access.pairsFrom(@FieldType(entry, "key"), @FieldType(entry, "value"), into.items) };
                if (!access.used or !access.complete) return error.CustomRejected;
                return;
            }
            switch (@typeInfo(T)) {
                .optional => |i| {
                    const event = try self.peek();
                    // A presence is a hint, as `read` counts it.
                    if (!self.context.replaying) self.context.items -= 1;
                    if (event != .none and !(event == .begin and event.begin.kind == .some)) {
                        if (into.*) |*inner| return self.readInto(i.child, policy, inner);
                    }
                    if (comptime reading.over) if (event == .begin) if (into.*) |*inner| {
                        const header = try self.start(.some);
                        defer self.context.leave();
                        if (header.len) |n| if (n != 1) return error.SyntaxError;
                        try self.readInto(i.child, policy, inner);
                        return self.end();
                    };
                    into.* = try self.read(T, policy);
                },
                .pointer => |i| switch (i.size) {
                    .one => {
                        if (!self.context.replaying) self.context.items -= 1;
                        const storage = try self.context.allocPointer(T, 1);
                        storage.* = into.*.*;
                        try self.readInto(i.child, policy, storage);
                        into.* = storage;
                    },
                    .slice => into.* = try self.slice(T, policy, @as(T, into.*)),
                    else => unreachable,
                },
                .array => into.* = try self.fixed(T, policy, @as(*const T, into)),
                .@"struct" => try self.record(T, into, false, null),
                .@"union" => if (comptime reading.over) {
                    into.* = if (self.merging) try self.readUnion(T, null) else try self.readUnion(T, @as(*const T, into));
                } else unreachable,
                else => unreachable,
            }
        }
        // A union is read into where its caller has it, and each arm by a
        // function of its own. In a build that shares no room on the stack, a
        // function keeps some for each value it reads and, where it returns
        // one, for each way it has out: one that went over the arms and
        // returned the union would take the room of all of them. An optimiser
        // that put the arms' functions into it would do the same on systems
        // where it shares no room between them, so they stay calls.

        /// The union the next value is; one that names the arm `prior`, a
        /// `*const T` or `null` known when compiled, is in is read into it. An
        /// untagged one names none.
        fn readUnion(self: *Self, comptime T: type, prior: anytype) Errors(T, Backend, reading)!T {
            const opt = comptime descriptor.options(T);
            var value: T = undefined;
            if (@hasField(@TypeOf(opt), "tag")) {
                try self.tagged(T, &value, prior);
            } else if (comptime descriptor.untagged(T)) {
                try self.untagged(T, &value);
            } else try self.byName(T, &value, prior);
            return value;
        }
        /// The arm whose name the value begins with.
        fn byName(self: *Self, comptime T: type, into: *T, prior: anytype) Errors(T, Backend, reading)!void {
            const opt = comptime descriptor.options(T);
            const header = try self.start(.variant);
            defer self.context.leave();
            if (header.len) |n| if (n != 1) return error.SyntaxError;
            const variant_name = if (Backend.capabilities.variant_record) try self.key() else header.name;
            inline for (@typeInfo(T).@"union".field_names) |name| {
                const v = comptime descriptor.variant(T, name);
                var matches = try self.equals(variant_name, v.name);
                inline for (v.aliases) |alias| matches = matches or try self.equals(variant_name, alias);
                if (matches) {
                    return self.namedArm(T, name, into, prior);
                }
            }
            if (@hasField(@TypeOf(opt), "other")) {
                if (@FieldType(T, opt.other) != void) return self.namedArm(T, opt.other, into, null);
                try self.skip();
                try self.end();
                into.* = @unionInit(T, opt.other, {});
                return;
            }
            return error.UnknownVariant;
        }
        /// Reads the arm its name was just read of.
        noinline fn namedArm(self: *Self, comptime T: type, comptime arm: []const u8, into: *T, prior: anytype) Errors(T, Backend, reading)!void {
            const held = if (comptime hasPrior(@TypeOf(prior))) heldIn(T, arm, prior) else null;
            into.* = @unionInit(T, arm, try self.readOver(@FieldType(T, arm), .{}, held));
            try self.end();
        }
        /// The first arm of `T` that the next value is a value of. It is passed
        /// over once, checked and counted, and then read again for each arm,
        /// which is charged as work.
        fn untagged(self: *Self, comptime T: type, into: *T) Errors(T, Backend, reading)!void {
            const c = self.context;
            // The arm is read at this union's own place in the input, so one
            // whose codec reads this union again is ended by the depth.
            try c.enterHook();
            defer c.leaveHook();
            const start_at = self.valueStart();
            // `skip` counts the value this one is.
            if (!c.replaying) c.items -= 1;
            try self.skipUnread();
            const value: Region = .{ .start = start_at, .end = self.backend.offset() };
            const was_replaying = c.replaying;
            c.replaying = true;
            defer c.replaying = was_replaying;
            inline for (@typeInfo(T).@"union".field_names) |arm| {
                if (try self.trial(T, arm, value, into)) return;
            }
            if (c.diagnostics) |d| {
                d.offset = value.start;
                d.expected = .unknown;
            }
            return error.UnknownVariant;
        }
        /// Whether `value` is one of this arm of `T`'s, which it is read as.
        noinline fn trial(self: *Self, comptime T: type, comptime arm: []const u8, value: Region, into: *T) Errors(T, Backend, reading)!bool {
            const c = self.context;
            const depth = c.depth;
            const hooks = c.hook_depth;
            const mark: ctx.Diagnostics.Checkpoint = if (c.diagnostics) |d| d.checkpoint() else .none;
            const code = if (c.diagnostics) |d| d.custom_code else null;
            const read_as = self.replayed(@FieldType(T, arm), value, null, null) catch |err| switch (err) {
                // What says nothing of the arm: a budget is spent, or the value
                // is there and cannot be held as it is asked for.
                error.WorkLimit, error.AllocationLimit, error.OutOfMemory, error.BorrowUnavailable => |e| return e,
                // The input was within its limits when it was passed over, so
                // any other that speaks of one is the arm's own: its depth
                // too where that was not looked at.
                else => {
                    if (err == error.DepthLimit and c.acceptance.raw == .strict) return error.DepthLimit;
                    c.depth = depth;
                    c.hook_depth = hooks;
                    if (c.diagnostics) |d| {
                        d.restore(mark);
                        d.custom_code = code;
                    }
                    return false;
                },
            };
            into.* = @unionInit(T, arm, read_as);
            return true;
        }
        /// A record whose first member is the tag, as the writer writes one, is
        /// read in one pass, the arm's record being what is left of it. Else
        /// routing scans a bounded record once, then replays just the selected
        /// payload. This supports content-before-tag without an unbounded DOM.
        fn tagged(self: *Self, comptime T: type, into: *T, prior: anytype) Errors(T, Backend, reading)!void {
            const opt = comptime descriptor.options(T);
            const record_start = self.valueStart();
            const header = try self.start(.record);
            var entered = true;
            defer if (entered) self.context.leave();
            const unknown: descriptor.Unknown = if (self.context.acceptance.reject_unknown_fields) .reject else if (@hasField(@TypeOf(opt), "unknown_fields")) opt.unknown_fields else .ignore;
            var ignored: Ignored = .{};
            defer ignored.deinit(self.context);
            var tag: ?[]const u8 = null;
            var before: usize = 0;
            var payload: ?Region = null;
            // Where the content came again, which only a sequence's may.
            var again: ?usize = null;
            var count: usize = 0;
            while (!try self.atEnd()) {
                if (count >= self.context.limits.container_items) return error.ItemLimit;
                count += 1;
                const name = try self.key();
                if (try self.equals(name, opt.tag)) {
                    if (tag != null) return error.DuplicateField;
                    try self.context.node();
                    const span = try self.keySpan();
                    if (comptime !@hasField(@TypeOf(opt), "content")) if (count == 1) {
                        inline for (@typeInfo(T).@"union".field_names, @typeInfo(T).@"union".field_types) |arm, F| {
                            if (comptime !isRecord(F)) continue;
                            const v = comptime descriptor.variant(T, arm);
                            var matches = try self.equals(span.bytes, v.name);
                            inline for (v.aliases) |alias| matches = matches or try self.equals(span.bytes, alias);
                            if (matches) {
                                if (self.context.diagnostics) |d| d.expected = .record;
                                // The record is the arm's to leave.
                                entered = false;
                                return self.routedArm(T, arm, header.len, into, prior);
                            }
                        }
                    };
                    before = count - 1;
                    tag = if (span.lifetime == .transient) try self.context.retain(span.bytes, .transient, .copy) else span.bytes;
                } else if (@hasField(@TypeOf(opt), "content") and try self.equals(name, opt.content)) {
                    if (payload != null) {
                        if (comptime !Backend.capabilities.repeated_members) return error.DuplicateField;
                        if (again == null) again = self.backend.offset();
                        try self.skip();
                        continue;
                    }
                    const payload_start = self.valueStart();
                    try self.skipUnread();
                    payload = .{ .start = payload_start, .end = self.backend.offset() };
                } else if (try self.passFormatting()) {
                    count -= 1;
                } else {
                    // Beside a content nothing else is the arm's; without one
                    // the arm's own record says what it knows.
                    if (@hasField(@TypeOf(opt), "content")) {
                        if (unknown == .reject) {
                            if (self.context.diagnostics) |d| d.field(name);
                            return error.UnknownField;
                        }
                        if (comptime !passed_again) if (self.context.acceptance.duplicates == .reject) try ignored.add(self.context, name);
                        try self.skip();
                    } else try self.skipUnread();
                }
            }
            if (header.len) |n| if (n != count) return error.SyntaxError;
            try self.end();
            self.context.leave();
            entered = false;
            const tag_name = tag orelse return error.MissingField;
            const record_end = self.backend.offset();
            const was_replaying = self.context.replaying;
            self.context.replaying = true;
            defer self.context.replaying = was_replaying;
            const passed: PassedOver = .{ .start = record_start, .end = record_end, .count = count, .before = before, .payload = payload, .again = again, .unknown = unknown };
            inline for (@typeInfo(T).@"union".field_names) |name| {
                const v = comptime descriptor.variant(T, name);
                var matches = try self.equals(tag_name, v.name);
                inline for (v.aliases) |alias| matches = matches or try self.equals(tag_name, alias);
                if (matches) return self.passedArm(T, name, &passed, into, prior);
            }
            if (@hasField(@TypeOf(opt), "other")) {
                const F = @FieldType(T, opt.other);
                if (F == void) {
                    // What it does not know it takes as it is, but for a name
                    // given twice: beside a content that was seen above.
                    if (comptime !@hasField(@TypeOf(opt), "content")) {
                        if (count != 1) try self.besideTag(record_start, record_end, opt.tag, before);
                    } else if (payload) |span| try self.passedOver(span);
                    into.* = @unionInit(T, opt.other, {});
                    return;
                }
                return self.otherArm(T, opt.other, payload orelse .{ .start = record_start, .end = record_end }, again, into);
            }
            return error.UnknownVariant;
        }
        /// Reads the arm whose record began with the tag just read, from what is
        /// left of the record.
        noinline fn routedArm(self: *Self, comptime T: type, comptime arm: []const u8, len: ?usize, into: *T, prior: anytype) Errors(T, Backend, reading)!void {
            const F = @FieldType(T, arm);
            var value: F = undefined;
            const held = comptime hasPrior(@TypeOf(prior));
            const under = if (held) heldIn(T, arm, prior) else null;
            if (held) if (under) |v| {
                value = v;
            };
            const routed: Routed = .{ .len = len, .tag = descriptor.options(T).tag };
            if (held) try self.record(F, &value, under == null, routed) else try self.recordAfresh(F, &value, routed);
            into.* = @unionInit(T, arm, value);
        }
        /// Reads the arm whose record was passed over to its end for the tag.
        noinline fn passedArm(self: *Self, comptime T: type, comptime arm: []const u8, passed: *const PassedOver, into: *T, prior: anytype) Errors(T, Backend, reading)!void {
            const opt = comptime descriptor.options(T);
            const F = @FieldType(T, arm);
            const held = if (comptime hasPrior(@TypeOf(prior))) heldIn(T, arm, prior) else null;
            const value = if (@hasField(@TypeOf(opt), "content")) blk: {
                const span = passed.payload orelse {
                    if (comptime hasPrior(@TypeOf(prior))) if (held) |v| break :blk v;
                    // Where each item is a member, no member is no items, as
                    // such a format writes an empty slice.
                    const f = @typeInfo(F);
                    if (comptime Backend.capabilities.repeated_members and f == .pointer and f.pointer.size == .slice and f.pointer.child != u8) break :blk try self.context.allocPointer(F, 0);
                    return error.MissingField;
                };
                break :blk try self.replayed(F, span, passed.again, held);
            } else if (F == void) blk: {
                // An arm with nothing in it has no field for another member: an
                // unknown one, refused or passed over.
                if (passed.count == 1) break :blk {};
                if (passed.unknown == .reject) return error.UnknownField;
                try self.besideTag(passed.start, passed.end, opt.tag, passed.before);
                break :blk {};
            } else blk: {
                var backend: Replayed(Backend) = undefined;
                self.backend.replay(&backend, passed.start, passed.end);
                defer if (@hasDecl(Backend, "deinit")) backend.deinit();
                var filtered: Filtered(Replayed(Backend)) = .{ .backend = &backend, .context = self.context, .tag = opt.tag, .before = passed.before };
                break :blk try deserializeOver(F, held, &filtered, self.context, reading);
            };
            into.* = @unionInit(T, arm, value);
        }
        /// Reads the arm that takes what no other's name is, from `span`.
        noinline fn otherArm(self: *Self, comptime T: type, comptime arm: []const u8, span: Region, again: ?usize, into: *T) Errors(T, Backend, reading)!void {
            into.* = @unionInit(T, arm, try self.replayed(@FieldType(T, arm), span, again, null));
        }
        /// Looks at the members beside the tag of a record whose arm has nothing
        /// in it to hold them, passed over already: a name given twice is refused
        /// among them, as in any record.
        fn besideTag(self: *Self, start_at: usize, end_at: usize, tag: []const u8, before: usize) Error!void {
            const by_name = self.context.acceptance.duplicates == .reject;
            // Nothing is left to look at in what `skip` passed over.
            if (passed_again or (!by_name and self.context.acceptance.raw == .strict)) return;
            var backend: Replayed(Backend) = undefined;
            self.backend.replay(&backend, start_at, end_at);
            defer if (@hasDecl(Backend, "deinit")) backend.deinit();
            var filtered: Filtered(Replayed(Backend)) = .{ .backend = &backend, .context = self.context, .tag = tag, .before = before };
            var beside: Cursor(Filtered(Replayed(Backend)), reading) = .{ .backend = &filtered, .context = self.context };
            _ = try beside.start(.record);
            defer self.context.leave();
            var ignored: Ignored = .{};
            defer ignored.deinit(self.context);
            while (!try beside.atEnd()) {
                const name = try beside.key();
                if (try beside.passFormatting()) continue;
                if (by_name) try ignored.add(self.context, name);
                try beside.skip();
            }
            try beside.end();
        }
        /// Checks a value passed over to be read again, which nothing reads,
        /// as one nothing reads is.
        fn passedOver(self: *Self, value: Region) Error!void {
            if (self.context.acceptance.raw == .strict) return;
            var backend: Replayed(Backend) = undefined;
            self.backend.replay(&backend, value.start, value.end);
            defer if (@hasDecl(Backend, "deinit")) backend.deinit();
            var over: Cursor(Replayed(Backend), reading) = .{ .backend = &backend, .context = self.context };
            try over.skip();
        }
        /// Passes over the member whose key was just read, one no name of the
        /// type is, where the format says it is only how the text is laid out
        /// (`formatting`: XML's white space): whether it was.
        fn passFormatting(self: *Self) Error!bool {
            if (comptime !@hasDecl(Backend, "formatting")) return false;
            if (!self.backend.formatting()) return false;
            try self.skip();
            return true;
        }
        /// A union's payload, read where it lies once the tag has named its arm;
        /// `again` is where a content came again (`contentWhole`), and `prior`
        /// what it is read over (`readOver`).
        fn replayed(self: *Self, comptime F: type, payload: Region, again: ?usize, prior: anytype) Errors(F, Replayed(Backend), reading)!F {
            var backend: Replayed(Backend) = undefined;
            self.backend.replay(&backend, payload.start, payload.end);
            defer if (@hasDecl(Backend, "deinit")) backend.deinit();
            const content = try deserializeOver(F, prior, &backend, self.context, reading);
            try self.contentWhole(&backend, again);
            return content;
        }
        /// Refuses a union's content that came again, at `again`, where the
        /// payload read from `content` was no sequence for it to be another
        /// item of: known once it is read, as a codec's own reading decides it.
        fn contentWhole(self: *Self, content: *const Replayed(Backend), again: ?usize) error{DuplicateField}!void {
            const at = again orelse return;
            if (comptime Backend.capabilities.repeated_members) if (content.gathered()) return;
            if (self.context.diagnostics) |d| d.offset = at;
            return error.DuplicateField;
        }
        /// An array or a vector; an array read into `prior`, a `*const T` or
        /// `null` known when compiled, reads each element into the one there.
        fn fixed(self: *Self, comptime T: type, comptime policy: descriptor.Value, prior: anytype) Errors(T, Backend, reading)!T {
            const i = if (@typeInfo(T) == .array) @typeInfo(T).array else @typeInfo(T).vector;
            if (i.len > policy.max_len) return error.LengthLimit;

            if (comptime i.child == u8) if (comptime policy.as.encoding()) |encoding| {
                const found = try self.encodedSpan();
                var array: if (@typeInfo(T) == .array) T else [i.len]u8 = undefined;
                if (found == .bytes) {
                    if (found.bytes.bytes.len != i.len) return error.UnexpectedType;
                    @memcpy(&array, found.bytes.bytes);
                } else {
                    if (try encoding.bytesLen(found.text.bytes) != i.len) return error.UnexpectedType;
                    try encoding.decode(&array, found.text.bytes);
                }
                if (@typeInfo(T) == .array) if (i.sentinel()) |sentinel| {
                    array[i.len] = sentinel;
                };
                return array;
            };
            // Under `text_or_bytes` an array of byte values is read as any tuple is.
            if (comptime i.child == u8 and policy.as != .normal) if (!(policy.as == .text_or_bytes and try self.peek() == .begin)) {
                const event = try self.take();
                const span = switch (event) {
                    .text => |v| if (policy.as != .bytes) v else return error.UnexpectedType,
                    .bytes => |v| if (policy.as != .text) v else return error.UnexpectedType,
                    else => return error.UnexpectedType,
                };
                if (span.bytes.len != i.len) return error.UnexpectedType;
                if (span.bytes.len > policy.max_len) return error.LengthLimit;
                try self.context.span(span.bytes.len, false);
                try self.context.chargeWork(span.bytes.len);
                if (event == .text and !validText(Backend, span.bytes)) return error.InvalidUtf8;
                var array: if (@typeInfo(T) == .array) T else [i.len]i.child = undefined;
                @memcpy(&array, span.bytes);
                if (@typeInfo(T) == .array) if (i.sentinel()) |sentinel| {
                    array[i.len] = sentinel;
                };
                return array;
            };
            const header = try self.start(.tuple);
            defer self.context.leave();
            if (header.len) |n| if (n != i.len) return error.UnexpectedType;
            var array: if (@typeInfo(T) == .array) T else [i.len]i.child = undefined;
            if (@typeInfo(T) == .array) if (i.sentinel()) |sentinel| {
                array[i.len] = sentinel;
            };
            const each = comptime descriptor.item(policy, i.child);
            for (&array, 0..) |*element, index| {
                const mark = self.enterElement(index);
                if (comptime @TypeOf(prior) == *const T) {
                    element.* = if (self.replacing()) try self.readFresh(i.child, each) else try self.readOver(i.child, each, @as(?i.child, prior[index]));
                } else element.* = try self.readFresh(i.child, each);
                self.leaveElement(mark);
            }
            try self.end();
            return array;
        }
        /// The element at `position` is read next: the path the diagnostics keep
        /// goes through it until `leaveElement`, which a failure never reaches.
        inline fn enterElement(self: *Self, position: usize) ctx.Diagnostics.Checkpoint {
            const d = self.context.diagnostics orelse return .none;
            const mark = d.checkpoint();
            d.index(position);
            return mark;
        }
        inline fn leaveElement(self: *Self, mark: ctx.Diagnostics.Checkpoint) void {
            if (self.context.diagnostics) |d| d.restore(mark);
        }
        /// A type that spells itself, from its text by its own `parse`. A
        /// value that may point into its text is parsed from the text as it is
        /// kept, borrowed or copied as text is.
        fn readSpelled(self: *Self, comptime T: type, comptime policy: descriptor.Value) Error!T {
            if (comptime Backend.capabilities.tagged_text) if (try self.peek() == .tag) {
                _ = try self.take();
            };
            return self.parseSpelled(T, policy, try self.textSpan());
        }
        fn parseSpelled(self: *Self, comptime T: type, comptime policy: descriptor.Value, span: model.Span) Error!T {
            if (span.bytes.len > comptime descriptor.textMax(T)) return error.LengthLimit;
            const text = if (comptime descriptor.containsPointers(T)) try self.context.retain(span.bytes, span.lifetime, policy.borrow) else span.bytes;
            return text_form.parse(T, text);
        }
        /// A value's text, for a type that reads its own (an aegis duration or size).
        fn textValue(self: *Self) Error![]const u8 {
            return (try self.textSpan()).bytes;
        }
        fn textSpan(self: *Self) Error!model.Span {
            const direct_text = if (comptime @hasDecl(Backend, "text")) try self.direct("text") else null;
            const span = direct_text orelse switch (try self.take()) {
                .text => |s| s,
                else => return error.UnexpectedType,
            };
            try self.context.span(span.bytes.len, false);
            try self.context.chargeWork(span.bytes.len);
            if (!validText(Backend, span.bytes)) return error.InvalidUtf8;
            return span;
        }
        /// A text that stands for bytes, or, in a format that has bytes, bytes.
        fn encodedSpan(self: *Self) Error!union(enum) { text: model.Span, bytes: model.Span } {
            if (comptime !Backend.capabilities.binary) return .{ .text = try self.textSpan() };
            return switch (try self.take()) {
                .text => |span| {
                    try self.context.span(span.bytes.len, false);
                    try self.context.chargeWork(span.bytes.len);
                    return .{ .text = span };
                },
                .bytes => |span| {
                    try self.context.span(span.bytes.len, false);
                    try self.context.chargeWork(span.bytes.len);
                    return .{ .bytes = span };
                },
                else => error.UnexpectedType,
            };
        }
        /// A slice of bytes read from the text that stands for them.
        fn encodedSlice(self: *Self, comptime T: type, comptime policy: descriptor.Value, comptime encoding: text_form.Encoding) Error!T {
            const text = switch (try self.encodedSpan()) {
                .text => |span| span.bytes,
                .bytes => |span| {
                    if (span.bytes.len > policy.max_len) return error.LengthLimit;
                    return self.keptBytes(T, policy, span);
                },
            };
            const n = try encoding.bytesLen(text);
            if (n > policy.max_len) return error.LengthLimit;
            // The bytes are nowhere in the input.
            if (policy.borrow == .require) return error.BorrowUnavailable;
            try self.context.chargeWork(n);
            const storage = try self.context.allocPointer(T, n);
            try encoding.decode(storage, text);
            return storage;
        }
        /// Bytes as they lie where the type and the reading allow it, else a copy.
        fn keptBytes(self: *Self, comptime T: type, comptime policy: descriptor.Value, span: model.Span) Error!T {
            const i = @typeInfo(T).pointer;
            if (comptime i.attrs.@"const" and i.sentinel() == null and (i.attrs.@"align" orelse 1) == 1) return self.context.retain(span.bytes, span.lifetime, policy.borrow);
            if (policy.borrow == .require) return error.BorrowUnavailable;
            try self.context.chargeWork(span.bytes.len);
            const storage = try self.context.allocPointer(T, span.bytes.len);
            @memcpy(storage, span.bytes);
            return storage;
        }
        /// A name the format spells apart from text where it can: an enum's.
        fn symbolValue(self: *Self) Error![]const u8 {
            self.request = .{ .expected = .symbol };
            const direct_text = if (comptime @hasDecl(Backend, "text")) try self.direct("text") else null;
            const span = direct_text orelse switch (try self.take()) {
                .text => |s| s,
                else => return error.UnexpectedType,
            };
            try self.context.span(span.bytes.len, false);
            try self.context.chargeWork(span.bytes.len);
            if (!validText(Backend, span.bytes)) return error.InvalidUtf8;
            return span.bytes;
        }
        fn keyValue(self: *Self) Error![]const u8 {
            return (try self.keySpan()).bytes;
        }
        fn keySpan(self: *Self) Error!model.Span {
            self.request = .{ .expected = .text };
            const event = try self.take();
            if (event != .text) return error.UnexpectedType;
            try self.context.span(event.text.bytes.len, false);
            try self.context.chargeWork(event.text.bytes.len);
            if (!validText(Backend, event.text.bytes)) return error.InvalidUtf8;
            return event.text;
        }
        /// A slice: text, bytes or a sequence. A sequence read into `prior`, a
        /// `T` or `null` known when compiled, reads each element into the one
        /// at its position there, and the rest afresh.
        fn slice(self: *Self, comptime T: type, comptime policy: descriptor.Value, prior: anytype) Errors(T, Backend, reading)!T {
            const i = @typeInfo(T).pointer;
            if (comptime i.child == u8) if (comptime policy.as.encoding()) |encoding| return self.encodedSlice(T, policy, encoding);
            const direct_text = if (comptime i.child == u8 and @hasDecl(Backend, "text")) (if (policy.as != .bytes) try self.direct("text") else null) else null;
            // Under `text_or_bytes` a sequence of byte values is read as any sequence is.
            if (i.child == u8 and !(policy.as == .text_or_bytes and direct_text == null and try self.peek() == .begin)) {
                var text = direct_text != null;
                const bytes = direct_text orelse switch (try self.take()) {
                    .text => |s| if (policy.as == .bytes) return error.UnexpectedType else blk: {
                        text = true;
                        break :blk s;
                    },
                    .bytes => |s| if (policy.as == .bytes or policy.as == .text_or_bytes) s else return error.UnexpectedType,
                    else => return error.UnexpectedType,
                };
                if (bytes.bytes.len > policy.max_len) return error.LengthLimit;
                try self.context.span(bytes.bytes.len, false);
                try self.context.chargeWork(bytes.bytes.len);
                if (text and !validText(Backend, bytes.bytes)) return error.InvalidUtf8;
                return self.keptBytes(T, policy, bytes);
            }
            const header = try self.start(.sequence);
            defer self.context.leave();
            if (header.len) |n| {
                if (n > policy.max_len) return error.LengthLimit;
                const values = try self.context.allocPointer(T, n);
                for (values, 0..) |*v, k| try self.readElement(T, policy, prior, k, v);
                try self.end();
                return values;
            }
            const hint = self.opened();
            var values = try self.context.allocPointer(T, 0);
            var initialized: usize = 0;
            while (!try self.atEnd()) {
                if (initialized >= policy.max_len) return error.LengthLimit;
                if (initialized >= self.context.limits.container_items) return error.ItemLimit;
                try self.context.count(1);
                if (initialized == values.len) {
                    const capacity = try capacityAfter(values.len, hint, @min(policy.max_len, self.context.limits.container_items));
                    const grown = try self.context.allocPointer(T, capacity);
                    try self.context.chargeWork(initialized);
                    @memcpy(grown[0..initialized], values[0..initialized]);
                    values = grown;
                }
                try self.readElement(T, policy, prior, initialized, &values[initialized]);
                initialized += 1;
            }
            try self.end();
            if (i.sentinel()) |sentinel| {
                values.ptr[initialized] = sentinel;
                return values[0..initialized :sentinel];
            }
            return values[0..initialized];
        }
        /// A sequence's element at `k`: read into `prior`'s at `k` where
        /// there is one, else afresh.
        inline fn readElement(self: *Self, comptime T: type, comptime policy: descriptor.Value, prior: anytype, k: usize, slot: *@typeInfo(T).pointer.child) Errors(T, Backend, reading)!void {
            const E = @typeInfo(T).pointer.child;
            const each = comptime descriptor.item(policy, E);
            const mark = self.enterElement(k);
            if (@TypeOf(prior) == T and k < prior.len and !self.replacing()) {
                slot.* = prior[k];
                try self.readInto(E, each, slot);
            } else slot.* = try self.readFresh(E, each);
            self.leaveElement(mark);
        }
        /// A field read into what it holds; one with a codec of its own is
        /// read afresh.
        fn readFieldInto(self: *Self, comptime T: type, comptime name: []const u8, into: *@FieldType(T, name)) Errors(T, Backend, reading)!void {
            const declared = comptime descriptor.fieldOptions(T, name);
            if (@hasField(@TypeOf(declared), "codec")) {
                into.* = try self.readField(T, name);
                return;
            }
            try self.readInto(@FieldType(T, name), comptime descriptor.field(T, name).value(), into);
            try descriptor.validate(T, name, into.*);
        }
        fn readField(self: *Self, comptime T: type, comptime name: []const u8) Errors(T, Backend, reading)!@FieldType(T, name) {
            const declared = comptime descriptor.fieldOptions(T, name);
            const value = if (@hasField(@TypeOf(declared), "codec")) blk: {
                try self.context.node();
                var access: PolicyAccess(Backend, reading, descriptor.field(T, name).value()) = .{ .cursor = self };
                const result = try declared.codec.decode(&access);
                if (!access.used or !access.complete) return error.CustomRejected;
                break :blk result;
            } else try self.read(@FieldType(T, name), comptime descriptor.field(T, name).value());
            try descriptor.validate(T, name, value);
            return value;
        }
        /// A record of `T` read into `value`, which holds nothing yet: a field no
        /// member gives takes its default. `routed` is null, known when compiled,
        /// or a `Routed`: the record is open, its tag read.
        fn recordAfresh(self: *Self, comptime T: type, value: *T, routed: anytype) Errors(T, Backend, reading)!void {
            return self.recordWith(T, value, true, self.duplicatesOf(T), comptime !readsStrictly(T), routed);
        }
        /// `recordAfresh` where `fresh`; else into what `value` holds, each
        /// member merging with its field (`Duplicates.merge`), or put over it
        /// (`Reading.over`).
        fn record(self: *Self, comptime T: type, value: *T, fresh: bool, routed: anytype) Errors(T, Backend, reading)!void {
            if (comptime readsStrictly(T)) if (fresh) return self.recordAfresh(T, value, routed);
            return self.recordWith(T, value, fresh, self.duplicatesOf(T), true, routed);
        }
        /// Whether a `T` read afresh takes the path that knows nothing of merging
        /// or kept nulls, so that it pays for neither. Only the paths a reading can
        /// take are compiled: one that always merges or keeps nulls never reads
        /// strictly, and one that never does reads leniently only into a value it
        /// holds (`record`), which is compiled where something is read into one.
        fn readsStrictly(comptime T: type) bool {
            return !reading.keep_nulls and switch (reading.merge) {
                .never => true,
                .by_type => declaredDuplicates(T) != .merge,
                .always => false,
            };
        }
        fn declaredDuplicates(comptime T: type) descriptor.Duplicates {
            const opt = descriptor.options(T);
            return if (@hasField(@TypeOf(opt), "duplicates")) opt.duplicates else .reject;
        }
        fn duplicatesOf(self: *const Self, comptime T: type) descriptor.Duplicates {
            return self.context.acceptance.duplicates orelse comptime declaredDuplicates(T);
        }
        fn recordWith(self: *Self, comptime T: type, value: *T, fresh: bool, duplicates: descriptor.Duplicates, comptime lenient: bool, routed: anytype) Errors(T, Backend, reading)!void {
            const members = comptime descriptor.Members(T).list;
            const opt = comptime descriptor.options(T);
            const acceptance = self.context.acceptance;
            const unknown: descriptor.Unknown = if (acceptance.reject_unknown_fields) .reject else if (@hasField(@TypeOf(opt), "unknown_fields")) opt.unknown_fields else .ignore;
            const tagged_record = comptime @TypeOf(routed) == Routed;
            const len = if (tagged_record) routed.len else (try self.start(.record)).len;
            defer self.context.leave();
            // `given`: a member named the field in this record. `filled`: the
            // field holds a value, which a record read fresh otherwise takes
            // from its default; it is `given` but where a lenient reading
            // keeps a null or merges into a value already there.
            var given: [members.len]bool = @splat(false);
            var filled: if (lenient) [members.len]bool else void = if (lenient) @splat(!fresh) else {};
            // What each field held before the input named any: where the last
            // of two members counts, it is put over that and not the first.
            var under: if (reading.over) T else void = if (reading.over) (if (fresh) undefined else value.*) else {};
            // A record's keys are checked here, not by the format: the known
            // ones by `given`, the ignored and the kept ones by name.
            var ignored: Ignored = .{};
            defer ignored.deinit(self.context);
            const keeps = comptime descriptor.Members(T).keeper != null;
            var kept: if (keeps) Keeper(T) else void = if (keeps) try .init(self.context, if (fresh) null else value) else {};
            defer if (keeps) kept.deinit(self.context);
            var pairs: usize = if (tagged_record) 1 else 0;
            var hint: usize = 0;
            // The diagnostics an operation keeps are fixed for its length.
            const diagnostics = self.context.diagnostics;
            while (try self.recordMember(T, hint)) |entry| {
                const name = entry.name;
                // The key's node was counted as it was read; the container's
                // own bound is the pairs it holds.
                if (pairs >= self.context.limits.container_items) return error.ItemLimit;
                pairs += 1;
                if (tagged_record) if (try self.equals(name, routed.tag)) return error.DuplicateField;
                if (entry.field) |found| switch (found) {
                    inline 0...@max(members.len, 1) - 1 => |index| {
                        // unreachable: only a declared field is named, and there is none.
                        if (comptime index >= members.len) unreachable;
                        hint = comptime MemberNames(T).next[index];
                        const m = members[index];
                        const field_name = m.name;
                        const F = comptime m.Type();
                        const f = comptime m.policy();
                        const owner = m.owner(value);
                        const again = given[index];
                        if (again and duplicates == .reject and !(f.skip_decode and passed_again)) {
                            if (diagnostics) |d| d.field(field_name);
                            return error.DuplicateField;
                        }
                        if (comptime m.constant) {
                            // A constant of the type: the member, when it is
                            // there, holds that value or the record is not one.
                            const found_value = try self.read(F, comptime f.value());
                            if (!descriptor.same(F, found_value, @field(@as(m.Owner, undefined), field_name))) {
                                if (diagnostics) |d| d.field(field_name);
                                return error.UnexpectedType;
                            }
                            if (lenient) filled[index] = true;
                        } else if (f.skip_decode or (again and duplicates == .first)) {
                            try self.skip();
                        } else if (lenient and try self.keptByNull(F, comptime f.value())) {
                            // `Nulls.keep`: the field keeps what it holds, or is
                            // emptied.
                            if (comptime emptiedByNull(F)) {
                                const mark: ctx.Diagnostics.Checkpoint = if (diagnostics) |d| d.checkpoint() else .none;
                                if (diagnostics) |d| d.field(field_name);
                                @field(owner, field_name) = try self.zero(F);
                                try descriptor.validate(m.Owner, field_name, @field(owner, field_name));
                                if (diagnostics) |d| d.restore(mark);
                                filled[index] = true;
                            }
                        } else if (lenient and filled[index] and ((again and duplicates == .merge) or (!again and !fresh) or (reading.over and !fresh))) {
                            // A field that holds a value merges with it where
                            // the member comes again under `merge`, or where the
                            // record is itself read into what it holds.
                            try self.mergeField(T, m, value, if (reading.over) &under else null, again and duplicates == .merge, again);
                        } else {
                            const mark: ctx.Diagnostics.Checkpoint = if (diagnostics) |d| d.checkpoint() else .none;
                            if (diagnostics) |d| d.field(field_name);
                            @field(owner, field_name) = try self.readField(m.Owner, field_name);
                            if (diagnostics) |d| d.restore(mark);
                            if (lenient) filled[index] = true;
                        }
                        given[index] = true;
                    },
                    else => unreachable,
                } else {
                    if (try self.passFormatting()) continue;
                    if (keeps) {
                        try kept.take(self, name, duplicates);
                        continue;
                    }
                    if (unknown == .reject) {
                        if (self.context.diagnostics) |d| d.field(name);
                        return error.UnknownField;
                    }
                    if (comptime !passed_again) if (acceptance.duplicates == .reject) try ignored.add(self.context, name);
                    try self.skip();
                }
            }
            if (len) |n| if (n != pairs) return error.SyntaxError;
            if (!lenient or fresh) try self.fillMissing(T, value, if (lenient) &filled else &given);
            if (keeps) {
                const m = comptime descriptor.Members(T).keeper.?;
                @field(m.owner(value), m.name) = if (fresh and kept.len == 0) try self.nothingKept(T) else try kept.whole(self.context);
            }
            // Whole now, each after the ones inside it.
            inline for (comptime descriptor.Members(T).flattened) |m| {
                try descriptor.validate(m.Owner, m.name, @field(m.owner(value), m.name));
            }
        }
        /// The member `m` of `value` read into what it holds, through a copy: a
        /// packed record's field has no address. Under `Reading.over` one given
        /// `again` that does not merge is read into what `under` has.
        fn mergeField(self: *Self, comptime T: type, comptime m: descriptor.Member, value: *T, under: if (reading.over) *T else @TypeOf(null), merges_again: bool, again: bool) Errors(T, Backend, reading)!void {
            const diagnostics = self.context.diagnostics;
            const mark: ctx.Diagnostics.Checkpoint = if (diagnostics) |d| d.checkpoint() else .none;
            if (diagnostics) |d| d.field(m.name);
            const owner = m.owner(value);
            var held = @field(owner, m.name);
            if (comptime reading.over) {
                const was = self.merging;
                if (merges_again) self.merging = true else if (again) held = @field(m.owner(under), m.name);
                try self.readFieldInto(m.Owner, m.name, &held);
                self.merging = was;
            } else try self.readFieldInto(m.Owner, m.name, &held);
            @field(owner, m.name) = held;
            if (diagnostics) |d| d.restore(mark);
        }
        /// Gives each member of a record that has no value, by `filled`, the
        /// one it has when it is not there.
        fn fillMissing(self: *Self, comptime T: type, value: *T, filled: *const [descriptor.Members(T).list.len]bool) Errors(T, Backend, reading)!void {
            inline for (comptime descriptor.Members(T).list, 0..) |m, index| {
                if (m.constant) continue;
                // A field that is never read takes its default, given or not.
                const skipped = comptime m.policy().skip_decode;
                if (skipped or !filled[index]) {
                    const mark: ctx.Diagnostics.Checkpoint = if (self.context.diagnostics) |d| d.checkpoint() else .none;
                    if (self.context.diagnostics) |d| {
                        d.offset = self.backend.offset();
                        d.field(m.name);
                    }
                    const owner = m.owner(value);
                    @field(owner, m.name) = try self.missing(T, m);
                    try descriptor.validate(m.Owner, m.name, @field(owner, m.name));
                    if (self.context.diagnostics) |d| d.restore(mark);
                }
            }
        }
        /// The members of a record that no field names, as its flattened map
        /// takes them: each name copied, since where the format keeps a key
        /// until the next is no place to leave one.
        fn Keeper(comptime T: type) type {
            const m = descriptor.Members(T).keeper.?;
            const F = m.Type();
            const V = descriptor.Kept(F);
            const policy = m.policy().value();
            const each = descriptor.item(policy, V);
            const Pairs = PolicyAccess(Backend, reading, policy);
            const Entries = if (isPairs(F)) []model.Pair([]const u8, V) else F;
            return struct {
                entries: Entries,
                /// How many `entries` holds, where it has room for more.
                len: usize,
                index: Pairs.EntryIndex = .{},
                /// Those the record's own are put over (`Reading.over`), which
                /// then holds them all.
                over: if (reading.over) ?entries_of.Over(F) else void = if (reading.over) null else {},

                const Kept = @This();
                /// Starting from what the record `prior`, if any, keeps already.
                fn init(c: *ctx.Context, prior: ?*T) ctx.DecodeError!Kept {
                    const record_ = prior orelse return .{ .entries = if (comptime isPairs(F)) &.{} else .empty, .len = 0 };
                    const held = @field(m.owner(record_), m.name);
                    if (comptime reading.over) return .{ .entries = if (comptime isPairs(F)) &.{} else .empty, .len = 0, .over = try .init(c, held) };
                    if (comptime !isPairs(F)) return .{ .entries = held, .len = held.count() };
                    const entries = try c.alloc(model.Pair([]const u8, V), held.items.len);
                    try c.chargeWork(held.items.len);
                    @memcpy(entries, held.items);
                    return .{ .entries = entries, .len = entries.len };
                }
                fn deinit(self: *Kept, c: *ctx.Context) void {
                    self.index.deinit(c);
                    if (comptime reading.over) if (self.over) |*over| over.deinit(c);
                }
                /// The member whose key was just read, `name`. One kept already
                /// is a name given twice, as a field's is.
                fn take(self: *Kept, cursor: *Self, name: []const u8, duplicates: descriptor.Duplicates) Errors(T, Backend, reading)!void {
                    const c = cursor.context;
                    const mark: ctx.Diagnostics.Checkpoint = if (c.diagnostics) |d| d.checkpoint() else .none;
                    if (c.diagnostics) |d| d.field(name);
                    if (comptime reading.over) if (self.over) |*over| {
                        const at = try over.at(c, try c.retain(name, .transient, .copy), policy.max_len, true);
                        if (at.again and duplicates == .reject) return error.DuplicateField;
                        if (at.again and duplicates == .first) try cursor.skip() else at.value.* = try cursor.readOver(V, each, at.prior);
                        if (c.diagnostics) |d| d.restore(mark);
                        return;
                    };
                    const again = if (comptime isPairs(F)) try self.pair(c, name) else try self.slot(c, name);
                    if (again.found and duplicates == .reject) return error.DuplicateField;
                    if (again.found and duplicates == .first) try cursor.skip() else again.value.* = try cursor.readFresh(V, each);
                    if (c.diagnostics) |d| d.restore(mark);
                }
                const Slot = struct { found: bool, value: *V };
                fn slot(self: *Kept, c: *ctx.Context, name: []const u8) ctx.DecodeError!Slot {
                    if (self.len >= policy.max_len) return error.LengthLimit;
                    if (self.len >= c.limits.container_items) return error.ItemLimit;
                    const key_ = try c.retain(name, .transient, .copy);
                    const at = try containers.place(F, &self.entries, c, key_);
                    self.len = self.entries.count();
                    return .{ .found = at.found_existing, .value = at.value_ptr };
                }
                fn pair(self: *Kept, c: *ctx.Context, name: []const u8) ctx.DecodeError!Slot {
                    if (try entries_of.find([]const u8, V, c, self.entries[0..self.len], name, &self.index)) |i| return .{ .found = true, .value = &self.entries[i].value };
                    if (self.len >= policy.max_len) return error.LengthLimit;
                    if (self.len >= c.limits.container_items) return error.ItemLimit;
                    if (self.len == self.entries.len) {
                        const grown = try c.alloc(model.Pair([]const u8, V), try capacityAfter(self.len, null, @min(policy.max_len, c.limits.container_items)));
                        try c.chargeWork(self.len);
                        @memcpy(grown[0..self.len], self.entries[0..self.len]);
                        self.entries = grown;
                    }
                    const entry = &self.entries[self.len];
                    entry.key = try c.retain(name, .transient, .copy);
                    self.len += 1;
                    return .{ .found = false, .value = &entry.value };
                }
                fn whole(self: *Kept, c: *ctx.Context) ctx.DecodeError!F {
                    if (comptime reading.over) if (self.over) |*over| return over.whole(c);
                    return if (comptime isPairs(F)) .{ .items = self.entries[0..self.len] } else self.entries;
                }
            };
        }
        /// Whether the next value is a `null` that `Nulls.keep` takes for a
        /// value of `F`, which has no null of its own: taken and counted, as
        /// `read` counts a value, if so.
        fn keptByNull(self: *Self, comptime F: type, comptime policy: descriptor.Value) Error!bool {
            if (comptime readsNull(F)) return false;
            if (self.context.acceptance.nulls != .keep) return false;
            self.request = typeRequest(F, policy);
            if (!try self.takeNull()) return false;
            try self.context.node();
            try self.context.chargeWork(1);
            return true;
        }
        /// Passes over the next value where its bytes are kept, or are read
        /// again as what they turn out to be: checked as `Acceptance.raw` says,
        /// whether or not its first event was looked at, as an optional or a
        /// codec does to tell what it is. A value nobody reads again is `skip`'s.
        pub fn skipUnread(self: *Self) Error!void {
            if (comptime passesSyntax(Backend)) if (self.context.acceptance.raw == .syntax) {
                if (self.pending) |event| {
                    // A container's end is no value to go back to.
                    if (event == .end) return error.SyntaxError;
                    self.backend.unread(event, self.pending_start);
                    self.pending = null;
                }
                if (self.context.diagnostics) |d| d.offset = self.backend.offset();
                const passed = self.backend.passSyntax(self.context) catch |err| {
                    if (self.context.diagnostics) |d| d.offset = self.backend.offset();
                    return err;
                };
                if (passed) {
                    self.first_event = false;
                    return;
                }
            };
            return self.skip();
        }
        /// Every ignored value still traverses the complete wire structure.
        pub fn skip(self: *Self) Error!void {
            @setRuntimeSafety(true);
            // A format that passes over a value itself, checked and charged
            // as the events below would be, does it without them.
            if (comptime @hasDecl(Backend, "pass")) if (self.pending == null) {
                if (self.context.diagnostics) |d| d.offset = self.backend.offset();
                const passed = self.backend.pass(self.context) catch |err| {
                    if (self.context.diagnostics) |d| d.offset = self.backend.offset();
                    return err;
                };
                if (passed) {
                    self.first_event = false;
                    return;
                }
            };
            // The tags before a value belong to it and go with it. Each nests what
            // follows it and holds no container open, so it is held to the depth
            // limit as a codec that reads it is, by the hooks open.
            var tags: usize = 0;
            defer for (0..tags) |_| self.context.leaveHook();
            const event = while (true) {
                try self.context.node();
                try self.context.chargeWork(1);
                // Whatever the last request was, an ignored value may be anything.
                self.request = .{};
                const found = try self.take();
                if (found != .tag) break found;
                try self.context.enterHook();
                tags += 1;
            };
            switch (event) {
                .end => return error.SyntaxError,
                .simple => {},
                .text => |span| {
                    try self.context.span(span.bytes.len, false);
                    try self.context.chargeWork(span.bytes.len);
                    if (!validText(Backend, span.bytes)) return error.InvalidUtf8;
                },
                .bytes => |span| {
                    try self.context.span(span.bytes.len, false);
                    try self.context.chargeWork(span.bytes.len);
                },
                .scalar => |v| if (!std.unicode.utf8ValidCodepoint(v)) return error.InvalidUtf8,
                .floating => |v| if (!Backend.capabilities.nonfinite_floats and !std.math.isFinite(v)) return error.UnsupportedValue,
                .number => |n| {
                    if (limit.exceeds(n.bytes.len, self.context.limits.numeric_bytes)) return error.LengthLimit;
                    try self.context.chargeWork(n.bytes.len);
                },
                .integer => |n| {
                    if (limit.exceeds(n.magnitude.len, self.context.limits.numeric_bytes)) return error.LengthLimit;
                    try self.context.chargeWork(n.magnitude.len);
                },
                .begin => |header| {
                    if (header.len == null and !Backend.capabilities.indefinite_containers) return error.UnsupportedValue;
                    try self.context.span(header.name.len, false);
                    try self.context.chargeWork(header.name.len);
                    if (!std.unicode.utf8ValidateSlice(header.name)) return error.InvalidUtf8;
                    try self.context.enter();
                    defer self.context.leave();
                    if (header.len) |n| try self.context.count(n);
                    var count: usize = 0;
                    while (!try self.atEnd()) {
                        if (count >= self.context.limits.container_items) return error.ItemLimit;
                        count += 1;
                        if (header.kind == .record) _ = try self.key();
                        if (header.kind == .map) {
                            const key_event = try self.peek();
                            if (key_event == .text) try self.context.span(key_event.text.bytes.len, true);
                            if (key_event == .bytes) try self.context.span(key_event.bytes.bytes.len, true);
                            try self.skip();
                        }
                        try self.skip();
                    }
                    if (header.len) |n| if (count != n) return error.SyntaxError;
                    try self.end();
                },
                else => {},
            }
        }
    };
}

/// A custom codec consumes exactly one bounded data value, commonly a surrogate
/// record/tuple/newtype. A second read or no read is rejected. It cannot obtain
/// an unmetered token source through this contract.
pub fn Access(comptime Backend: type) type {
    return PolicyAccess(Backend, .{}, .{});
}
fn PolicyAccess(comptime Backend: type, comptime reading: ctx.Reading, comptime policy: descriptor.Value) type {
    return struct {
        cursor: *Cursor(Backend, reading),
        used: bool = false,
        complete: bool = true,
        pub const Error = ctx.DecodeError || Backend.Error;
        /// The format being read: a codec whose spelling is a format's own
        /// (a TOML date, tagged in TOML and text elsewhere) asks which it is.
        pub const Format = Backend.Format;
        const Self = @This();
        /// Inspection does not consume or expose the backend. The codec must
        /// still consume exactly one value through bounded access.
        pub fn peek(self: *Self) Error!model.Event {
            return self.cursor.peek();
        }
        pub fn number(self: *Self) Error![]const u8 {
            if (self.used) return error.CustomRejected;
            self.used = true;
            const event = try self.cursor.take();
            if (event != .number) return error.UnexpectedType;
            return self.cursor.context.retain(event.number.bytes, event.number.lifetime, policy.borrow);
        }
        pub fn begin(self: *Self, kind: model.Kind) Error!PolicyCompoundAccess(Backend, reading, policy) {
            if (self.used) return error.CustomRejected;
            self.used = true;
            self.complete = false;
            const header = try self.cursor.start(kind);
            errdefer self.cursor.context.leave();
            if (header.len) |n| if (n > policy.max_len) return error.LengthLimit;
            return .{ .access = self, .header = header };
        }
        pub fn named(self: *Self, comptime T: type, kind: model.Kind, name: []const u8) Errors(T, Backend, reading)!T {
            var compound = try self.begin(kind);
            defer compound.abort();
            if (!try self.cursor.equals(compound.header.name, name)) return error.UnexpectedType;
            const value = try compound.elementPolicy(T, policy);
            try compound.finish();
            return value;
        }
        pub fn namedUnit(self: *Self, name: []const u8) Error!void {
            var compound = try self.begin(.named_unit);
            defer compound.abort();
            if (!try self.cursor.equals(compound.header.name, name)) return error.UnexpectedType;
            try compound.finish();
        }
        pub fn namedTuple(self: *Self, comptime T: type, name: []const u8) Errors(T, Backend, reading)!T {
            var compound = try self.begin(.named_tuple);
            defer compound.abort();
            if (!try self.cursor.equals(compound.header.name, name)) return error.UnexpectedType;
            const result: T = switch (@typeInfo(T)) {
                .@"struct" => |i| blk: {
                    if (!i.is_tuple) @compileError("named tuple requires a tuple shape");
                    var value: T = undefined;
                    inline for (i.field_names, i.field_types, i.field_attrs) |field_name, F, attrs| if (!attrs.@"comptime") {
                        @field(value, field_name) = try compound.element(F);
                    };
                    break :blk value;
                },
                .array => |i| blk: {
                    var value: T = undefined;
                    for (0..i.len) |j| value[j] = try compound.element(i.child);
                    if (comptime i.sentinel()) |sentinel| value[i.len] = sentinel;
                    break :blk value;
                },
                .vector => |i| blk: {
                    var value: [i.len]i.child = undefined;
                    for (&value) |*v| v.* = try compound.element(i.child);
                    break :blk value;
                },
                else => @compileError("named tuple requires a fixed tuple shape"),
            };
            try compound.finish();
            return result;
        }
        pub fn bytes(self: *Self, comptime borrow: ctx.Borrow) Error![]const u8 {
            if (!Backend.capabilities.bytes) return error.UnsupportedValue;
            if (self.used) return error.CustomRejected;
            self.used = true;
            if (!self.cursor.context.replaying) self.cursor.context.items -= 1;
            const bytes_policy = comptime blk: {
                var f = policy;
                f.as = .bytes;
                if (f.borrow == .prefer) f.borrow = borrow;
                break :blk f;
            };
            return self.cursor.read([]const u8, bytes_policy);
        }
        pub fn scalar(self: *Self) Error!u21 {
            if (self.used) return error.CustomRejected;
            self.used = true;
            self.cursor.request = .{ .expected = .scalar };
            const event = try self.cursor.take();
            if (event != .scalar) return error.UnexpectedType;
            if (!std.unicode.utf8ValidCodepoint(event.scalar)) return error.InvalidUtf8;
            return event.scalar;
        }
        pub fn sequence(self: *Self, comptime T: type) Errors(T, Backend, reading)![]T {
            var sequence_access = try self.begin(.sequence);
            defer sequence_access.abort();
            if (sequence_access.header.len) |n| {
                const result = try self.alloc(T, n);
                for (result) |*v| v.* = try sequence_access.elementPolicy(T, comptime descriptor.item(policy, T));
                try sequence_access.finish();
                return result;
            }
            const hint = self.cursor.opened();
            var result: []T = &.{};
            var n: usize = 0;
            while (try sequence_access.hasNext()) {
                if (n >= policy.max_len) return error.LengthLimit;
                if (n >= self.cursor.context.limits.container_items) return error.ItemLimit;
                if (n == result.len) {
                    const capacity = try Cursor(Backend, reading).capacityAfter(n, hint, @min(policy.max_len, self.cursor.context.limits.container_items));
                    const grown = try self.alloc(T, capacity);
                    try self.chargeWork(n);
                    @memcpy(grown[0..n], result[0..n]);
                    result = grown;
                }
                result[n] = try sequence_access.elementPolicy(T, comptime descriptor.item(policy, T));
                n += 1;
            }
            try sequence_access.finish();
            return result[0..n];
        }
        pub fn reject(self: *Self, code: u32) error{CustomRejected} {
            return self.cursor.context.reject(code);
        }
        /// The tag on the value that follows, which the codec then reads.
        /// It does not use up the access: the tagged value is the one value.
        pub fn tag(self: *Self) Error!u64 {
            if (self.used) return error.CustomRejected;
            const event = try self.cursor.take();
            if (event != .tag) return error.UnexpectedType;
            return event.tag;
        }
        /// The text of the tag `number`, which `tag` gave, in a format whose
        /// tags are text (`Backend.tagText`). It lives as a string read here does.
        pub fn tagText(self: *Self, number_: u64) Error![]const u8 {
            if (self.used) return error.CustomRejected;
            const span = self.cursor.backend.tagText(number_);
            try self.cursor.context.span(span.bytes.len, false);
            try self.cursor.context.chargeWork(span.bytes.len);
            return self.cursor.context.retain(span.bytes, span.lifetime, policy.borrow);
        }
        /// A format's simple value.
        pub fn simple(self: *Self) Error!u8 {
            if (self.used) return error.CustomRejected;
            self.used = true;
            const event = try self.cursor.take();
            if (event != .simple) return error.UnexpectedType;
            return event.simple;
        }
        pub fn readPairs(self: *Self, comptime K: type, comptime V: type) (Errors(K, Backend, reading) || Errors(V, Backend, reading))![]model.Pair(K, V) {
            return self.pairsFrom(K, V, &.{});
        }
        /// A map's entries after `prior`'s. Where the reading names a choice
        /// for a key given twice (`Acceptance.duplicates`), a key already
        /// there keeps its first value (`first`) or takes the later one read
        /// afresh (`last`, `merge`); otherwise every entry is kept, in order.
        fn pairsFrom(self: *Self, comptime K: type, comptime V: type, prior: []const model.Pair(K, V)) (Errors(K, Backend, reading) || Errors(V, Backend, reading))![]model.Pair(K, V) {
            const duplicates = self.cursor.context.acceptance.duplicates;
            const unique = duplicates != null and duplicates.? != .reject;
            var map = try self.begin(.map);
            defer map.abort();
            // A prior's entries come first, so the count sizes nothing then.
            const hint = if (prior.len == 0) map.header.len orelse self.cursor.opened() else null;
            var storage: []model.Pair(K, V) = &.{};
            var n: usize = 0;
            var index: EntryIndex = .{};
            defer index.deinit(self.cursor.context);
            if (prior.len != 0) {
                storage = try self.alloc(model.Pair(K, V), prior.len);
                try self.chargeWork(prior.len);
                @memcpy(storage, prior);
                n = prior.len;
            }
            while (try map.hasNext()) {
                if (n >= policy.max_len) return error.LengthLimit;
                if (n >= self.cursor.context.limits.container_items) return error.ItemLimit;
                const key = try map.key(K);
                const mark: ctx.Diagnostics.Checkpoint = if (self.cursor.context.diagnostics) |d| d.checkpoint() else .none;
                if (comptime K == []const u8) if (self.cursor.context.diagnostics) |d| d.field(key);
                if (unique) if (try entries_of.find(K, V, self.cursor.context, storage[0..n], key, &index)) |i| {
                    if (duplicates.? == .first) {
                        _ = try map.hold();
                    } else {
                        storage[i].value = try map.elementPolicy(V, comptime descriptor.item(policy, V));
                    }
                    self.cursor.leaveElement(mark);
                    continue;
                };
                if (n == storage.len) {
                    const capacity = try Cursor(Backend, reading).capacityAfter(n, hint, @min(policy.max_len, self.cursor.context.limits.container_items));
                    const next = try self.alloc(model.Pair(K, V), capacity);
                    try self.chargeWork(n);
                    @memcpy(next[0..n], storage[0..n]);
                    storage = next;
                }
                storage[n] = .{ .key = key, .value = try map.elementPolicy(V, comptime descriptor.item(policy, V)) };
                self.cursor.leaveElement(mark);
                n += 1;
            }
            try map.finish();
            return storage[0..n];
        }
        /// One of std's maps, its entries put into what `prior` holds. A key
        /// given twice has one place: it is refused, or keeps its first value
        /// or takes the later one, as the reading's choice for a repeated
        /// member says.
        fn mapFrom(self: *Self, comptime T: type, prior: T) Errors(T, Backend, reading)!T {
            const V = containers.map(T).?.Value;
            const c = self.cursor.context;
            const duplicates = c.acceptance.duplicates orelse .reject;
            var entries = try self.begin(.map);
            defer entries.abort();
            var into = prior;
            const ceiling = @min(policy.max_len, c.limits.container_items);
            if (entries.header.len orelse self.cursor.opened()) |n| if (n != 0) try containers.reserve(T, &into, c, @min(n, ceiling));
            while (try entries.hasNext()) {
                if (into.count() >= policy.max_len) return error.LengthLimit;
                if (into.count() >= c.limits.container_items) return error.ItemLimit;
                const key = try entries.key(containers.map(T).?.Key);
                const mark: ctx.Diagnostics.Checkpoint = if (c.diagnostics) |d| d.checkpoint() else .none;
                if (comptime @TypeOf(key) == []const u8) if (c.diagnostics) |d| d.field(key);
                const slot = try containers.place(T, &into, c, key);
                if (slot.found_existing and duplicates == .reject) return error.DuplicateField;
                if (slot.found_existing and duplicates == .first) {
                    _ = try entries.hold();
                } else {
                    slot.value_ptr.* = try entries.elementPolicy(V, comptime descriptor.item(policy, V));
                }
                self.cursor.leaveElement(mark);
            }
            try entries.finish();
            return into;
        }
        /// Where the entries of each text key are.
        const EntryIndex = entries_of.Index;
        /// A map, `Pairs` or one of std's, read over `base`, which is left as
        /// it is: `base`'s entries, each the input names read over the one it
        /// has, and the input's others after them. A key the input gives twice
        /// is as `pairsFrom` and `mapFrom` have it.
        fn mapOver(self: *Self, comptime T: type, base: T) Errors(T, Backend, reading)!T {
            const Entry = if (comptime isPairs(T)) @typeInfo(@FieldType(T, "items")).pointer.child else T.KV;
            const V = @FieldType(Entry, "value");
            const c = self.cursor.context;
            const duplicates = c.acceptance.duplicates orelse .reject;
            const listed = comptime isPairs(T);
            const unique = !listed or duplicates != .reject;
            var members = try self.begin(.map);
            defer members.abort();
            var onto: entries_of.Over(T) = try .init(c, base);
            defer onto.deinit(c);
            while (try members.hasNext()) {
                const key = try members.key(@FieldType(Entry, "key"));
                const mark: ctx.Diagnostics.Checkpoint = if (c.diagnostics) |d| d.checkpoint() else .none;
                if (comptime @TypeOf(key) == []const u8) if (c.diagnostics) |d| d.field(key);
                const at = try onto.at(c, key, policy.max_len, unique);
                if (!listed and at.again and duplicates == .reject) return error.DuplicateField;
                if (at.again and duplicates == .first) {
                    _ = try members.hold();
                } else {
                    at.value.* = try members.elementOver(V, comptime descriptor.item(policy, V), at.prior);
                }
                self.cursor.leaveElement(mark);
            }
            try members.finish();
            return onto.whole(c);
        }
        /// The value read over `base` (`Over`): into a copy of it, under
        /// `Reading.over`.
        pub fn over(self: *Self, comptime T: type, base: T) Errors(T, Backend, reading)!T {
            if (self.used) return error.CustomRejected;
            self.used = true;
            const outer = self.cursor;
            aegis.assert.invariant(outer.pending == null, "a value read over another is read from its start");
            if (!outer.context.replaying) outer.context.items -= 1;
            var value = try cloneField(T, policy, base, outer.context);
            var cursor: Cursor(Backend, reading.onto()) = .{ .backend = outer.backend, .context = outer.context, .first_event = outer.first_event };
            try cursor.readInto(T, policy, &value);
            outer.first_event = cursor.first_event;
            return value;
        }
        pub fn read(self: *Self, comptime T: type) Errors(T, Backend, reading)!T {
            if (self.used) return error.CustomRejected;
            self.used = true;
            if (!self.cursor.context.replaying) self.cursor.context.items -= 1;
            return self.cursor.read(T, policy);
        }
        pub fn alloc(self: *Self, comptime T: type, n: usize) ctx.DecodeError![]T {
            return self.cursor.context.alloc(T, n);
        }
        pub fn chargeWork(self: *Self, n: usize) ctx.DecodeError!void {
            try self.cursor.context.chargeWork(n);
        }
        pub fn raw(self: *Self, comptime Brand: type) (ctx.DecodeError || Backend.Error)![]const u8 {
            if (Backend.Format != Brand) @compileError("raw format brand does not match the backend");
            if (self.used) return error.CustomRejected;
            self.used = true;
            const start = self.cursor.valueStart();
            if (!self.cursor.context.replaying) self.cursor.context.items -= 1;
            try self.cursor.skipUnread();
            const span = self.cursor.backend.raw(start, self.cursor.backend.offset());
            if (span.bytes.len > policy.max_len) return error.LengthLimit;
            return self.cursor.context.retain(span.bytes, span.lifetime, policy.borrow);
        }
        pub fn skip(self: *Self) (ctx.DecodeError || Backend.Error)!void {
            if (self.used) return error.CustomRejected;
            self.used = true;
            if (!self.cursor.context.replaying) self.cursor.context.items -= 1;
            try self.cursor.skip();
        }
    };
}

/// Checked copying for defaults; result storage belongs to the same arena.
pub fn clone(comptime T: type, value: T, c: *ctx.Context) ctx.DecodeError!T {
    return cloneField(T, .{}, value, c);
}
/// Items and depth are counted no higher than a parse counts them, so what was
/// parsed is copied under the same limits: a string is one item however long,
/// a list one beside its items, and what holds other values without a place of
/// its own on the wire (an option, a pointer, a union, a record) none.
fn cloneField(comptime T: type, comptime policy: descriptor.Value, value: T, c: *ctx.Context) ctx.DecodeError!T {
    try c.chargeWork(1);
    if (comptime !descriptor.spelled(T, policy.as)) return cloneParts(T, policy, value, c);
    // What is one text on the wire is one item, whatever it is made of.
    try c.node();
    if (comptime !descriptor.containsPointers(T)) return value;
    const was_replaying = c.replaying;
    c.replaying = true;
    defer c.replaying = was_replaying;
    return cloneParts(T, policy, value, c);
}
fn cloneParts(comptime T: type, comptime policy: descriptor.Value, value: T, c: *ctx.Context) ctx.DecodeError!T {
    @setRuntimeSafety(true);
    if (comptime containers.map(T) != null) return cloneMap(T, policy, value, c);
    switch (@typeInfo(T)) {
        .pointer => |i| switch (i.size) {
            .one => {
                // No wire depth, as in a parse, and the same cap: a cycle
                // goes through a pointer or a list.
                try c.enterHook();
                defer c.leaveHook();
                const result = try c.allocPointer(T, 1);
                result.* = try cloneField(i.child, policy, value.*, c);
                return result;
            },
            .slice => {
                try c.node();
                if (value.len > policy.max_len) return error.LengthLimit;
                if (i.child == u8) {
                    try c.span(value.len, false);
                    try c.chargeWork(value.len);
                    if (policy.as.utf8() and !std.unicode.utf8ValidateSlice(value)) return error.InvalidUtf8;
                    const result = try c.allocPointer(T, value.len);
                    @memcpy(result, value);
                    return result;
                }
                try c.enter();
                defer c.leave();
                try c.count(value.len);
                const result = try c.allocPointer(T, value.len);
                for (result, value) |*to, from| to.* = try cloneField(i.child, comptime descriptor.item(policy, i.child), from, c);
                return result;
            },
            .many, .c => @compileError("strand: " ++ @typeName(T) ++ " points at values without saying how many, so it has no copy"),
        },
        .optional => |i| {
            if (value) |v| return try cloneField(i.child, policy, v, c);
            try c.node();
            return null;
        },
        .@"struct" => |i| {
            // Each field's policy is found here, more than the default
            // thousand steps for a record of many fields.
            @setEvalBranchQuota(1_000_000);
            var result = value;
            inline for (i.field_names, i.field_types, i.field_attrs) |name, F, attrs| if (!attrs.@"comptime") {
                @field(result, name) = try cloneField(F, comptime copyPolicy(T, name), @field(value, name), c);
                try descriptor.validate(T, name, @field(result, name));
            };
            return result;
        },
        inline .array, .vector => |i| {
            if (i.child == u8 and policy.as != .normal) {
                try c.node();
                try c.chargeWork(i.len);
                return value;
            }
            var result: if (@typeInfo(T) == .array) T else [i.len]i.child = value;
            for (&result) |*v| v.* = try cloneField(i.child, comptime descriptor.item(policy, i.child), v.*, c);
            return result;
        },
        .@"union" => return switch (value) {
            inline else => |v, tag| @unionInit(T, @tagName(tag), try clone(@TypeOf(v), v, c)),
        },
        else => {
            try c.node();
            return value;
        },
    }
}
fn cloneMap(comptime T: type, comptime policy: descriptor.Value, value: T, c: *ctx.Context) ctx.DecodeError!T {
    const m = containers.map(T).?;
    const n = value.count();
    try c.node();
    if (n > policy.max_len) return error.LengthLimit;
    try c.enter();
    defer c.leave();
    try c.count(n);
    var result: T = .empty;
    if (n != 0) try containers.reserve(T, &result, c, n);
    var entries = value.iterator();
    while (entries.next()) |entry| {
        const key = try cloneField(m.Key, .{}, entry.key_ptr.*, c);
        // Found again only where the caller's map has a key twice.
        const slot = try containers.place(T, &result, c, key);
        slot.value_ptr.* = try cloneField(m.Value, comptime descriptor.item(policy, m.Value), entry.value_ptr.*, c);
    }
    return result;
}
/// The policy a field's value is copied under: the field's own, but that what
/// a codec of its own made is taken as it is, UTF-8 or not, and its length left
/// to `descriptor.validate`, which holds it to the field's as a parse does.
fn copyPolicy(comptime T: type, comptime name: []const u8) descriptor.Value {
    if (@hasField(@TypeOf(descriptor.fieldOptions(T, name)), "codec")) return .{ .as = .bytes };
    return descriptor.field(T, name).value();
}

fn Errors(comptime T: type, comptime Backend: type, comptime reading: ctx.Reading) type {
    @setEvalBranchQuota(descriptor.walk_quota);
    comptime {
        var met: []const type = &.{};
        return ctx.DecodeError || Backend.Error || HookErrors(T, Backend, reading, &met);
    }
}
fn HookErrors(comptime T: type, comptime Backend: type, comptime reading: ctx.Reading, comptime met: *[]const type) type {
    if (!descriptor.isFirst(T, met)) return error{};
    if (descriptor.has(T, "strandDeserialize")) {
        const result = @TypeOf(T.strandDeserialize(@as(*PolicyAccess(Backend, reading, .{}), undefined)));
        const errors = @typeInfo(result).error_union.error_set;
        if (@typeInfo(errors).error_set.error_names == null) @compileError("data codecs require a named error set");
        return errors;
    }
    if (descriptor.spelled(T, .normal)) return error{};
    if (containers.map(T)) |m| return HookErrors(m.Key, Backend, reading, met) || HookErrors(m.Value, Backend, reading, met);
    return switch (@typeInfo(T)) {
        inline .pointer, .optional, .array, .vector => |i| HookErrors(i.child, Backend, reading, met),
        inline .@"struct", .@"union" => |i| blk: {
            var Set: type = error{};
            for (i.field_types, i.field_names) |F, name| {
                const opt = descriptor.fieldOptions(T, name);
                if (@hasField(@TypeOf(opt), "codec") and @hasDecl(opt.codec, "decode")) Set = Set || @typeInfo(@TypeOf(opt.codec.decode(@as(*PolicyAccess(Backend, reading, .{}), undefined)))).error_union.error_set else Set = Set || HookErrors(F, Backend, reading, met);
                if (@hasField(@TypeOf(opt), "default") and @typeInfo(@TypeOf(opt.default)) == .@"fn") Set = Set || @typeInfo(@TypeOf(opt.default(@as(*ctx.Context, undefined)))).error_union.error_set;
            }
            if (@typeInfo(Set).error_set.error_names == null) @compileError("field codecs and defaults require named errors");
            break :blk Set;
        },
        else => error{},
    };
}

/// Whether a backend says that a container is over without producing the next
/// member's event, which `Cursor.atEnd` then needs not ask for before it knows
/// what the member is read as. A wrapper says what the backend it wraps does.
fn tellsEnd(comptime Backend: type) bool {
    return if (@hasDecl(Backend, "tells_end")) Backend.tells_end else @hasDecl(Backend, "atEnd");
}

/// Whether a backend passes over a value checked by its grammar alone
/// (`passSyntax`), and goes back to one whose first event it gave (`unread`).
/// A wrapper does where the backend it wraps does.
fn passesSyntax(comptime Backend: type) bool {
    return if (@hasDecl(Backend, "passes_syntax")) Backend.passes_syntax else @hasDecl(Backend, "passSyntax");
}

/// Whether a backend reads a `null` with no event (`none`). A wrapper does
/// where the backend it wraps does.
fn readsNone(comptime Backend: type) bool {
    return if (@hasDecl(Backend, "reads_none")) Backend.reads_none else @hasDecl(Backend, "none");
}

/// A record already scanned for its tag, read again without it.
fn Filtered(comptime Backend: type) type {
    return struct {
        backend: *Backend,
        context: *ctx.Context,
        /// The tag's name, and how many members came before it.
        tag: []const u8,
        before: usize,
        dropped: bool = false,
        /// A key read to see whether it was the tag's, for the next `next`.
        held: ?model.Event = null,
        held_at: usize = 0,
        /// How many containers are open, the record first; which of its members
        /// is next, and whether its key or its value is.
        level: usize = 0,
        member: usize = 0,
        key_turn: bool = true,
        pub const tells_end = tellsEnd(Backend);
        pub const passes_syntax = passesSyntax(Backend);
        pub const reads_none = readsNone(Backend);
        /// A format whose keys are of any kind may read one by what is asked for,
        /// which is not known here, so there the tag is the member at its place.
        /// Text is text whoever asks, and there it is the member of its name: a
        /// place would not do, as XML's elements of one name are one member when
        /// they are read and many when they are passed over.
        const by_place = Backend.capabilities.map_keys != .text_only;
        pub const Error = Backend.Error;
        pub const Format = Backend.Format;
        pub const capabilities = Backend.capabilities;
        const Self = @This();
        pub fn parseInteger(comptime T: type, spelling: []const u8, c: *ctx.Context) ctx.DecodeError!T {
            if (comptime @hasDecl(Backend, "parseInteger")) return Backend.parseInteger(T, spelling, c);
            return error.UnexpectedType;
        }
        pub fn parseFloat(comptime T: type, spelling: []const u8, exact: bool, c: *ctx.Context) ctx.DecodeError!T {
            if (comptime @hasDecl(Backend, "parseFloat")) return Backend.parseFloat(T, spelling, exact, c);
            return error.UnexpectedType;
        }
        pub fn offset(self: *const Self) usize {
            return if (self.held != null) self.held_at else self.backend.offset();
        }
        pub fn valueOffset(self: *const Self) usize {
            return if (self.held != null) self.held_at else nextValue(self.backend);
        }
        pub fn endInput(self: *Self, c: *ctx.Context) Error!void {
            try self.backend.endInput(c);
        }
        pub fn raw(self: *const Self, start: usize, end: usize) model.Span {
            return self.backend.raw(start, end);
        }
        pub fn tagText(self: *const Self, number: u64) model.Span {
            return self.backend.tagText(number);
        }
        /// What the backend says the container just opened holds, the tag not
        /// counted in the record itself.
        pub fn opened(self: *const Self) ?usize {
            if (comptime !@hasDecl(Backend, "opened")) return null;
            const n = self.backend.opened() orelse return null;
            return if (self.level == 1) n - 1 else n;
        }
        pub fn formatting(self: *const Self) bool {
            if (comptime !@hasDecl(Backend, "formatting")) return false;
            return self.backend.formatting();
        }
        pub const Replayed = Backend;
        pub fn replay(self: *const Self, into: *Backend, start: usize, end: usize) void {
            self.backend.replay(into, start, end);
        }
        /// Reads the tag and its value where they are the record's next member.
        fn passTag(self: *Self) (ctx.DecodeError || Error)!void {
            if (self.level != 1 or !self.key_turn or self.dropped or self.held != null) return;
            if (by_place and self.member != self.before) return;
            self.held_at = nextValue(self.backend);
            const key = try self.backend.next(self.context, .{ .expected = .text });
            if (!by_place) {
                if (key == .text) try self.context.chargeWork(@min(key.text.bytes.len, self.tag.len));
                if (key != .text or !std.mem.eql(u8, key.text.bytes, self.tag)) {
                    self.held = key;
                    return;
                }
            }
            _ = try self.backend.next(self.context, .{ .expected = .text });
            self.dropped = true;
        }
        /// The backend's `passSyntax`, of the record whole or of a value in it.
        pub fn passSyntax(self: *Self, c: *ctx.Context) (ctx.DecodeError || Error)!bool {
            if (comptime !passes_syntax) return false;
            try self.passTag();
            if (self.held != null or !try self.backend.passSyntax(c)) return false;
            self.turn();
            return true;
        }
        /// The backend's `unread`, and what `next` made of the event undone.
        pub fn unread(self: *Self, event: model.Event, start: usize) void {
            if (event == .begin) self.level -= 1;
            if (self.level == 1) {
                self.key_turn = !self.key_turn;
                if (!self.key_turn) self.member -= 1;
            }
            self.backend.unread(event, start);
        }
        /// The backend's `none`.
        pub fn none(self: *Self, c: *ctx.Context) (ctx.DecodeError || Error)!bool {
            if (comptime !reads_none) return false;
            try self.passTag();
            if (self.held != null or !try self.backend.none(c)) return false;
            self.turn();
            return true;
        }
        /// Whether the container being read has no more members but the tag.
        pub fn atEnd(self: *Self) (ctx.DecodeError || Error)!bool {
            try self.passTag();
            if (self.held) |event| return event == .end;
            return self.backend.atEnd();
        }
        pub fn next(self: *Self, c: *ctx.Context, request: model.Request) (ctx.DecodeError || Error)!model.Event {
            try self.passTag();
            var event = self.held orelse try self.backend.next(c, request);
            self.held = null;
            switch (event) {
                // Of the value after it: no key or value of its own.
                .tag => {},
                .end => self.level -= 1,
                .begin => |*header| {
                    if (self.level == 0) {
                        if (header.len) |n| header.len = n - 1;
                    } else self.turn();
                    self.level += 1;
                },
                else => self.turn(),
            }
            return event;
        }
        /// A whole key or value was read, or begun, which is one of the record's
        /// where only the record is open.
        fn turn(self: *Self) void {
            if (self.level != 1) return;
            if (!self.key_turn) self.member += 1;
            self.key_turn = !self.key_turn;
        }
    };
}

/// Bounded compound visitor: every member is read through the same kernel;
/// finishing validates the declared arity and consumes the explicit end marker.
pub fn CompoundAccess(comptime Backend: type) type {
    return PolicyCompoundAccess(Backend, .{}, .{});
}
fn PolicyCompoundAccess(comptime Backend: type, comptime reading: ctx.Reading, comptime policy: descriptor.Value) type {
    return struct {
        access: *PolicyAccess(Backend, reading, policy),
        header: model.Compound,
        count: usize = 0,
        key_pending: bool = false,
        live: bool = true,
        pub const Error = ctx.DecodeError || Backend.Error;
        const Self = @This();
        pub fn hasNext(self: *Self) Error!bool {
            if (!self.live or self.key_pending) return error.CustomRejected;
            return !try self.access.cursor.atEnd();
        }
        pub fn key(self: *Self, comptime T: type) Errors(T, Backend, reading)!T {
            if (!self.live or self.key_pending or (self.header.kind != .map and self.header.kind != .record)) return error.CustomRejected;
            if (self.count >= policy.max_len) return error.LengthLimit;
            if (self.count >= self.access.cursor.context.limits.container_items) return error.ItemLimit;
            self.key_pending = true;
            if (comptime Backend.capabilities.map_keys == .text_only and !descriptor.isBytes(T)) {
                const cursor = self.access.cursor;
                try cursor.context.node();
                try cursor.context.chargeWork(1);
                const span = try cursor.keySpan();
                try cursor.context.span(span.bytes.len, true);
                return cursor.keyOf(T, span);
            }
            // The key is looked at as what it is read as: a format whose
            // events follow the type (YAML's plain scalars) makes it that.
            if (self.access.cursor.pending == null) self.access.cursor.request = typeRequest(T, .{});
            const event = try self.access.cursor.peek();
            if (event == .text) try self.access.cursor.context.span(event.text.bytes.len, true);
            if (event == .bytes) try self.access.cursor.context.span(event.bytes.bytes.len, true);
            return self.access.cursor.read(T, .{});
        }
        pub fn element(self: *Self, comptime T: type) Errors(T, Backend, reading)!T {
            return self.elementPolicy(T, .{});
        }
        /// The next member's value or item, read by `seed`, which may be of any seed
        /// type: each nested position its own.
        pub fn elementSeed(self: *Self, seed: anytype) SeedErrors(@TypeOf(seed), Backend, reading)!SeedOut(@TypeOf(seed), Backend, reading) {
            if (!self.live or ((self.header.kind == .map or self.header.kind == .record) and !self.key_pending)) return error.CustomRejected;
            if (self.count >= policy.max_len) return error.LengthLimit;
            if (self.count >= self.access.cursor.context.limits.container_items) return error.ItemLimit;
            self.key_pending = false;
            const mark = self.enterElement();
            self.count += 1;
            const value = try self.access.cursor.readSeed(seed);
            self.access.cursor.leaveElement(mark);
            return value;
        }
        /// A sequence's or a tuple's element is a step of the path by its
        /// position. A map's is one by its key, which whoever read it knows.
        fn enterElement(self: *Self) ctx.Diagnostics.Checkpoint {
            return switch (self.header.kind) {
                .sequence, .tuple, .named_tuple => self.access.cursor.enterElement(self.count),
                else => if (self.access.cursor.context.diagnostics) |d| d.checkpoint() else .none,
            };
        }
        fn elementPolicy(self: *Self, comptime T: type, comptime field_policy: descriptor.Value) Errors(T, Backend, reading)!T {
            return self.elementOver(T, field_policy, null);
        }
        /// The next member's value or item, read over `prior` (`Cursor.readOver`).
        fn elementOver(self: *Self, comptime T: type, comptime field_policy: descriptor.Value, prior: anytype) Errors(T, Backend, reading)!T {
            if (!self.live or ((self.header.kind == .map or self.header.kind == .record) and !self.key_pending)) return error.CustomRejected;
            if (self.count >= policy.max_len) return error.LengthLimit;
            if (self.count >= self.access.cursor.context.limits.container_items) return error.ItemLimit;
            self.key_pending = false;
            const mark = self.enterElement();
            self.count += 1;
            const value = try self.access.cursor.readOver(T, field_policy, prior);
            self.access.cursor.leaveElement(mark);
            return value;
        }
        /// Where a member's value lies, checked and passed over, to be read
        /// later by `readHeld`: a value whose type depends on a member that
        /// comes after it.
        pub const Held = struct { start: usize, end: usize };
        /// Passes over the next member's value, checked as a raw value is
        /// (`Acceptance.raw`) and counted as any is, and says where it lies.
        pub fn hold(self: *Self) Error!Held {
            if (!self.live or ((self.header.kind == .map or self.header.kind == .record) and !self.key_pending)) return error.CustomRejected;
            if (self.count >= policy.max_len) return error.LengthLimit;
            if (self.count >= self.access.cursor.context.limits.container_items) return error.ItemLimit;
            self.key_pending = false;
            self.count += 1;
            const cursor = self.access.cursor;
            const start = cursor.valueStart();
            try cursor.skipUnread();
            return .{ .start = start, .end = cursor.backend.offset() };
        }
        /// A held value, read as a `T`. Its bytes and nodes were counted when
        /// it was held; reading it again costs work and allocation only.
        pub fn readHeld(self: *Self, comptime T: type, held: Held) Errors(T, Backend, reading)!T {
            const cursor = self.access.cursor;
            const was_replaying = cursor.context.replaying;
            cursor.context.replaying = true;
            defer cursor.context.replaying = was_replaying;
            var backend: Replayed(Backend) = undefined;
            cursor.backend.replay(&backend, held.start, held.end);
            defer if (@hasDecl(Replayed(Backend), "deinit")) backend.deinit();
            return deserialize(T, &backend, cursor.context, reading);
        }
        /// A held value, read by `seed`.
        pub fn readHeldSeed(self: *Self, seed: anytype, held: Held) SeedErrors(@TypeOf(seed), Replayed(Backend), reading)!SeedOut(@TypeOf(seed), Replayed(Backend), reading) {
            const cursor = self.access.cursor;
            const was_replaying = cursor.context.replaying;
            cursor.context.replaying = true;
            defer cursor.context.replaying = was_replaying;
            var backend: Replayed(Backend) = undefined;
            cursor.backend.replay(&backend, held.start, held.end);
            defer if (@hasDecl(Replayed(Backend), "deinit")) backend.deinit();
            return deserializeSeeded(seed, &backend, cursor.context, reading);
        }
        pub fn finish(self: *Self) Error!void {
            if (!self.live or self.key_pending) return error.CustomRejected;
            if (self.header.len) |n| if (n != self.count) return error.SyntaxError;
            try self.access.cursor.end();
            self.access.complete = true;
            self.abort();
        }
        pub fn abort(self: *Self) void {
            if (self.live) {
                self.access.cursor.context.leave();
                self.live = false;
            }
        }
    };
}

fn expectedKind(comptime T: type, comptime policy: descriptor.Value) ctx.Diagnostics.Expected {
    if (comptime descriptor.spelled(T, policy.as)) return .text;
    if (comptime scalars.kind(T)) |k| return if (k == .text) .text else .integer;
    // A type with a codec of its own has no shape the core can name: what
    // its codec reads says what it asks for.
    if (comptime descriptor.has(T, "strandDeserialize")) return .unknown;
    if (comptime containers.map(T) != null) return .map;
    return switch (@typeInfo(T)) {
        .bool => .boolean,
        .int => .integer,
        .float => .floating,
        // A presence hint asks for what the value is, unless the value is a presence itself.
        .optional => |i| if (@typeInfo(i.child) == .optional) .option else expectedKind(i.child, policy),
        .void, .null => .unit,
        .pointer => |i| if (i.size == .one) expectedKind(i.child, policy) else if (i.child == u8) (if (policy.as == .bytes) .bytes else .text) else .sequence,
        inline .array, .vector => |i| if (i.child == u8 and policy.as != .normal) (if (policy.as == .bytes) .bytes else .text) else .tuple,
        .@"struct" => |i| if (i.is_tuple) .tuple else .record,
        .@"enum" => .symbol,
        // One tagged inside its record is that record, not an arm's name and
        // what is under it.
        // An untagged one is any of its arms.
        .@"union" => if (comptime descriptor.untagged(T)) .unknown else if (comptime @hasField(@TypeOf(descriptor.options(T)), "tag")) .record else .variant,
        else => .unknown,
    };
}

fn typeRequest(comptime T: type, comptime policy: descriptor.Value) model.Request {
    var result: model.Request = .{ .expected = expectedKind(T, policy), .exact = policy.exact, .borrow = policy.borrow };
    if (comptime descriptor.spelled(T, policy.as)) return result;
    if (comptime scalars.kind(T)) |k| {
        if (k != .text) result.integer_bits = @typeInfo(scalars.Representation(T)).int.bits;
        return result;
    }
    switch (@typeInfo(T)) {
        .int => |i| result.integer_bits = i.bits,
        .float => |i| result.float_bits = i.bits,
        .optional => |i| {
            const child = typeRequest(i.child, policy);
            result.integer_bits = child.integer_bits;
            result.float_bits = child.float_bits;
            result.nullable = true;
        },
        .pointer => |i| if (i.size == .one) {
            const child = typeRequest(i.child, policy);
            result.integer_bits = child.integer_bits;
            result.float_bits = child.float_bits;
        },
        else => {},
    }
    return result;
}
