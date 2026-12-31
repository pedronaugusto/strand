//! Checked resource accounting: one operation owns this state; no shared mutable
//! state or OS resources. The totals charged once (input, output, work, requested
//! allocation) are aegis budgets; the node count, which is handed back, the
//! nesting depths and the allocator's live bytes are counters of their own, for
//! the reasons written at each.
const std = @import("std");
const aegis = @import("aegis");
const limit = @import("limit.zig");
const bounded = aegis.bounded;
const err = aegis.err;
const int = aegis.int;

pub const LimitError = error{ InputLimit, OutputLimit, DepthLimit, ItemLimit, LengthLimit, AllocationLimit, WorkLimit };
pub const DecodeError = error{ InputLimit, DepthLimit, ItemLimit, LengthLimit, AllocationLimit, WorkLimit } || error{ SyntaxError, InvalidUtf8, UnexpectedType, MissingField, UnknownField, DuplicateField, UnknownVariant, NumberOutOfRange, InexactNumber, UnsupportedValue, BorrowUnavailable, CustomRejected, OutOfMemory };
pub const EncodeError = LimitError || error{ DuplicateField, InvalidRaw, InvalidUtf8, NumberOutOfRange, InexactNumber, UnsupportedValue, CycleDetected, CustomRejected, OutOfMemory };
pub const Lifetime = enum { borrowed, transient, owned };
pub const Ownership = enum { borrowed, owned };
pub const Borrow = enum { prefer, copy, require };
/// What a record member given twice does: refused, the first kept, the last
/// kept, or the later read into what the earlier left (`merge`): a record
/// member by member, an optional's value, a sequence's elements by position
/// and a map's entries, a key given again taking its later value; anything
/// else the later replaces. A map's key given twice follows the same choice.
pub const Duplicates = enum { reject, first, last, merge };
/// How a record member's name finds its field: `exact`ly, or by an exact name
/// first and then by case folding (`fold_case`): the first field, in
/// declaration order and then aliases, whose name the member's folds to under
/// Unicode's simple case folding, code point by code point (xenoglyph's
/// `case.simpleFold`), as Go's `encoding/json` matches names: `É` with `é`,
/// `ſ` and the Kelvin sign with `s` and `k`, but `ß` with no `ss`.
pub const Names = enum { exact, fold_case };
/// What `null` does where a value without a null of its own is read:
/// `refuse`d, or `keep` the value as it is. A record's field keeps what it
/// held (its default, or what a member before left), a sequence and a map are
/// emptied, and a value read fresh, an element or a map's value, is its type's
/// zero: false, 0, empty text, null, a record of its fields' defaults (a type
/// with no zero still refuses it). An optional, a raw value and a type that
/// declares `strand_nullable` (a dynamic value) read null themselves.
pub const Nulls = enum { refuse, keep };
/// How a number becomes an integer: any number whose value is whole and in
/// range (`whole`: `1.0` and `1e2` are integers), or one written as an
/// integer alone (`digits`: digits, with a minus only for a signed type).
pub const Integers = enum { whole, digits };
/// Text that is not Unicode: `refuse`d, or each byte that does not begin a
/// UTF-8 sequence and each surrogate escape without its pair `replace`d by
/// U+FFFD.
pub const InvalidUnicode = enum { refuse, replace };
/// What a value kept as its bytes (a `Raw`) is held to beyond being one value
/// of its format: `strict`, what every other value is, so a member given twice,
/// nesting past `Limits.depth` and a number past `Limits.numeric_bytes` are
/// refused in it; or `syntax`, nothing, so it is any value the format spells,
/// and whoever parses its bytes says what of that they take. The limits on the
/// whole (`input_bytes`, `items`, `work`, `allocation_bytes`) and on one
/// string or key hold either way.
///
/// Under `syntax` the bytes are checked without a call per level: what of them
/// is open is a bit a level, on the stack for the first 1024 and on the
/// operation's allocator past them. JSON and its dialects take it; the other
/// formats' raw values are read `strict`.
pub const RawCheck = enum { strict, syntax };
/// What a reading accepts beyond a type's own declarations. A format reads
/// the parts that are about its text (integers, invalid Unicode).
pub const Acceptance = struct {
    reject_unknown_fields: bool = false,
    /// `null` leaves it to each record's type (`strand.duplicates`, refused
    /// where it declares nothing).
    duplicates: ?Duplicates = null,
    names: Names = .exact,
    nulls: Nulls = .refuse,
    integers: Integers = .whole,
    invalid_unicode: InvalidUnicode = .refuse,
    raw: RawCheck = .strict,
};

/// What of a reading's acceptance shapes the code that reads a record, fixed
/// when the reading is compiled: whether a record merges a member given again
/// (`merge`: never, as each record's type declares, or always), and whether a
/// null keeps a value. A record is read by one of two paths, a strict one
/// that knows nothing of merging or kept nulls and a lenient one; only the
/// paths a reading can take are compiled. The rest of the acceptance is the
/// context's, read where it is checked.
pub const Reading = struct {
    merge: Merge = .by_type,
    keep_nulls: bool = false,
    /// Whether a value read into another is put over it, as a document is over
    /// the values a program has already (`Over`): a sequence is replaced and
    /// not read into by position, and a union keeps an arm named again.
    over: bool = false,

    pub const Merge = enum { never, by_type, always };

    /// The reading `acceptance` asks for.
    pub fn of(comptime acceptance: Acceptance) Reading {
        return .{
            .merge = if (acceptance.duplicates) |d| (if (d == .merge) .always else .never) else .by_type,
            .keep_nulls = acceptance.nulls == .keep,
        };
    }

    /// This reading, putting what it reads over a value.
    pub fn onto(comptime reading: Reading) Reading {
        var result = reading;
        result.over = true;
        return result;
    }

    /// Whether this reading's compiled paths take every record `acceptance`
    /// can ask for: it never reads strictly what `acceptance` merges or
    /// reads with nulls kept.
    pub fn covers(reading: Reading, acceptance: Acceptance) bool {
        if (acceptance.nulls == .keep and !reading.keep_nulls) return false;
        return switch (reading.merge) {
            .always => true,
            .by_type => acceptance.duplicates != .merge,
            .never => if (acceptance.duplicates) |d| d != .merge else false,
        };
    }
};

/// A size in bytes: aegis's, read and written in its text form (`64KiB`,
/// `16MiB`, `1.5GB`) and logged with `{f}`. Every byte limit and bound strand
/// is given is one.
const Bytes = aegis.units.Bytes(usize);

/// What one operation may take: its sizes as aegis `Bytes`, the rest counts.
pub const Limits = struct {
    input_bytes: Bytes = .literal("16MiB"),
    output_bytes: Bytes = .literal("16MiB"),
    depth: usize = 128,
    items: usize = 1024 * 1024,
    container_items: usize = 1024 * 1024,
    string_bytes: Bytes = .literal("8MiB"),
    key_bytes: Bytes = .literal("64KiB"),
    /// A number's length as written, its sign included.
    numeric_bytes: Bytes = .literal("1KiB"),
    allocation_bytes: Bytes = .literal("32MiB"),
    work: usize = 128 * 1024 * 1024,

    /// The defaults, raised where a document of `bytes` needs more: for a
    /// reader that bounds what it reads by its size alone. A value is never
    /// more than its bytes can spell, and holding a string whole, and the work
    /// of reading and checking it, are a small multiple of its length.
    pub fn sized(bytes: usize) Limits {
        var result: Limits = .{};
        inline for (.{ "input_bytes", "output_bytes", "string_bytes", "key_bytes" }) |name| {
            if (limit.exceeds(bytes, @field(result, name))) @field(result, name) = .fromRaw(bytes);
        }
        result.items = @max(result.items, bytes);
        result.container_items = @max(result.container_items, bytes);
        if (limit.exceeds(bytes *| 2, result.allocation_bytes)) result.allocation_bytes = .fromRaw(bytes *| 2);
        result.work = @max(result.work, bytes *| 8);
        return result;
    }
};

/// One step of the path to a value: a field or a position.
///
/// A field's name comes from the schema or from the input, and the input
/// chooses what an unknown one says, so it is kept as aegis' public text:
/// escaped, never raw bytes, truncated with a marker at `name_bytes`.
pub const Step = struct {
    pub const aegis_public_frame = true;
    pub const Kind = enum { field, index };
    pub const name_bytes = 32;
    kind: Kind,
    /// The position of an `index` step; zero for a field.
    index: usize,
    /// The escaped name of a `field` step; empty for an index.
    name: err.PublicText(name_bytes),
};

/// Names in errors are copied, escaped, into inline storage; nothing in them is
/// retained from input.
pub const Diagnostics = struct {
    offset: usize = 0,
    line: ?usize = null,
    column: ?usize = null,
    format: []const u8 = "",
    expected: Expected = .unknown,
    custom_code: ?u32 = null,
    /// Where in the value the failure is, outermost first. Past `path_steps`
    /// the path stops growing and says so (`path.truncated`).
    path: err.Context(Step, path_steps) = .{},
    pub const path_steps = 32;
    pub const Expected = enum { unknown, boolean, integer, floating, text, symbol, scalar, bytes, option, unit, sequence, tuple, record, variant, map, named_tuple, named_unit, newtype, some };
    /// How much of the path there is: what a failed alternative returns to.
    pub const Checkpoint = struct {
        steps: usize,
        truncated: bool,
        /// The mark of an operation that keeps no diagnostics.
        pub const none: Checkpoint = .{ .steps = 0, .truncated = false };
    };
    /// Sets `line` and `column` from `offset` in `input`, the text a format
    /// read: both count from 1, the column in bytes since the line's start.
    pub fn locate(self: *Diagnostics, input: []const u8) void {
        const at = @min(self.offset, input.len);
        const start = if (std.mem.findScalarLast(u8, input[0..at], '\n')) |newline| newline + 1 else 0;
        self.line = std.mem.countScalar(u8, input[0..start], '\n') + 1;
        self.column = at - start + 1;
    }
    pub fn checkpoint(self: *const Diagnostics) Checkpoint {
        return .{ .steps = self.path.len, .truncated = self.path.truncated };
    }
    pub fn restore(self: *Diagnostics, mark: Checkpoint) void {
        self.path.len = mark.steps;
        self.path.truncated = mark.truncated;
    }
    pub fn field(self: *Diagnostics, name: []const u8) void {
        self.path.push(.{
            .kind = .field,
            .index = 0,
            .name = .copy(err.PublicSource.classify("a field name of the schema or the input, escaped by the text type", name)),
        });
    }
    pub fn index(self: *Diagnostics, position: usize) void {
        self.path.push(.{ .kind = .index, .index = position, .name = .{} });
    }
};

pub const Context = struct {
    storage: std.mem.Allocator,
    limits: Limits,
    ownership: Ownership,
    // Wire nesting, and callback nesting beside it: counters entered and left in
    // pairs on every level of every value, so each is a bare increment and a
    // compare. A budget's reservation per level is a second word on the stack of
    // the hottest recursion in the core for a count only this file changes.
    depth: usize = 0,
    hook_depth: usize = 0,
    // Nodes are charged when a value begins and handed back when a type turns
    // out to be a hint (an option, a pointer) that has no wire node of its own.
    // A budget only charges: it has no way to give back.
    items: usize = 0,
    // Charged once, never returned: the budget is the whole of their rule.
    work_budget: bounded.Budget(usize),
    input_budget: bounded.Budget(usize),
    output_budget: bounded.Budget(usize),
    allocation_budget: bounded.Budget(usize),
    diagnostics: ?*Diagnostics = null,
    acceptance: Acceptance = .{},
    /// Internal replay: wire nodes/bytes were already validated and charged.
    replaying: bool = false,
    allocation_limited: bool = false,
    /// Bytes charged to the allocation budget for memory a format held and
    /// gave back before the operation ended (`hold`): requested, not retained.
    held: usize = 0,
    /// Writing: an optional field that is null is left out of its record, whatever
    /// its type's own policy says.
    omit_nulls: bool = false,

    pub fn init(storage: std.mem.Allocator, limits: Limits, ownership: Ownership) Context {
        return .{
            .storage = storage,
            .limits = limits,
            .ownership = ownership,
            .work_budget = .init(limits.work),
            .input_budget = .init(limits.input_bytes.raw()),
            .output_budget = .init(limits.output_bytes.raw()),
            .allocation_budget = .init(limits.allocation_bytes.raw()),
        };
    }
    /// Units of work charged so far.
    pub fn workUsed(self: *const Context) usize {
        return self.limits.work - self.work_budget.remaining();
    }
    /// Bytes written so far.
    pub fn outputUsed(self: *const Context) usize {
        return self.output_budget.charged();
    }
    /// Bytes requested of the operation's allocator so far.
    pub fn allocationRequested(self: *const Context) usize {
        return self.allocation_budget.charged();
    }
    /// Takes over what another operation has already been charged, as the
    /// first charge of a fresh context.
    pub fn adopt(self: *Context, work: usize, allocation: usize) error{ WorkLimit, AllocationLimit }!void {
        self.work_budget.consume(work) catch return error.WorkLimit;
        self.allocation_budget.consume(allocation) catch return error.AllocationLimit;
    }
    pub inline fn enter(self: *Context) error{DepthLimit}!void {
        @setRuntimeSafety(true);
        if (self.depth >= self.limits.depth) return error.DepthLimit;
        self.depth += 1;
    }
    /// How many elements a sequence of `current` asks for next: twice as many,
    /// at least one, and never past `ceiling`.
    pub fn grownCapacity(current: usize, ceiling: usize) error{AllocationLimit}!usize {
        const doubled = int.Checked(usize).init(current).mul(2) catch return error.AllocationLimit;
        return @min(@max(1, doubled.raw()), ceiling);
    }
    pub inline fn leave(self: *Context) void {
        @setRuntimeSafety(true);
        self.depth -= 1;
    }
    /// Callback delegation has the same finite cap without altering wire depth.
    pub fn enterHook(self: *Context) error{DepthLimit}!void {
        if (self.hook_depth >= self.limits.depth) return error.DepthLimit;
        self.hook_depth += 1;
    }
    pub fn leaveHook(self: *Context) void {
        aegis.assert.invariant(self.hook_depth != 0, "a callback was left that was never entered");
        self.hook_depth -= 1;
    }
    pub inline fn node(self: *Context) error{ItemLimit}!void {
        @setRuntimeSafety(true);
        if (self.replaying) return;
        if (self.items >= self.limits.items) return error.ItemLimit;
        self.items += 1;
    }
    pub inline fn count(self: *Context, n: usize) error{ItemLimit}!void {
        @setRuntimeSafety(true);
        if (n > self.limits.container_items or (!self.replaying and n > self.limits.items - self.items)) return error.ItemLimit;
    }
    pub inline fn span(self: *Context, n: usize, key: bool) error{LengthLimit}!void {
        if (limit.exceeds(n, if (key) self.limits.key_bytes else self.limits.string_bytes)) return error.LengthLimit;
    }
    pub inline fn chargeWork(self: *Context, n: usize) error{WorkLimit}!void {
        self.work_budget.consume(n) catch return error.WorkLimit;
    }
    pub inline fn input(self: *Context, n: usize) error{ InputLimit, WorkLimit }!void {
        if (self.replaying) return self.chargeWork(n);
        self.input_budget.consume(n) catch return error.InputLimit;
        try self.chargeWork(n);
    }
    pub inline fn output(self: *Context, n: usize) error{ OutputLimit, WorkLimit }!void {
        self.output_budget.consume(n) catch return error.OutputLimit;
        try self.chargeWork(n);
    }
    /// Each request is bounded before allocation. Arena backing capacity is also
    /// independently bounded by acquire's allocator; these two caps aren't added.
    pub fn alloc(self: *Context, comptime T: type, n: usize) error{ AllocationLimit, OutOfMemory }![]T {
        const bytes = int.Checked(usize).init(@sizeOf(T)).mul(n) catch return error.AllocationLimit;
        // The charge is made before the request and given back if it fails: a
        // refused allocation costs the operation nothing.
        var charge = self.allocation_budget.reserve(bytes.raw()) catch return error.AllocationLimit;
        errdefer charge.release();
        const memory = try self.storage.alloc(T, n);
        charge.consume();
        return memory;
    }
    /// Charges `n` bytes a format holds for the operation outside its
    /// allocator, such as a tape of the input, as an allocation is charged.
    pub fn hold(self: *Context, n: usize) error{AllocationLimit}!void {
        self.allocation_budget.consume(n) catch return error.AllocationLimit;
        self.held += n;
    }
    /// The bytes the operation may still allocate or hold.
    pub fn allocationLeft(self: *const Context) usize {
        return self.allocation_budget.remaining();
    }
    /// Preserve actual pointer alignment/sentinel using typed allocation. The
    /// reservation includes sentinel storage and conservative alignment padding.
    pub fn allocPointer(self: *Context, comptime P: type, n: usize) error{ AllocationLimit, OutOfMemory }!Mutable(P) {
        const info = @typeInfo(P).pointer;
        const sentinel = if (info.size == .slice) info.sentinel() else null;
        const extra: usize = if (sentinel != null) 1 else 0;
        const alignment = info.attrs.@"align" orelse @alignOf(info.child);
        const padded = int.Checked(usize).init(n).add(extra) catch return error.AllocationLimit;
        const payload = int.Checked(usize).init(@sizeOf(info.child)).mul(padded.raw()) catch return error.AllocationLimit;
        const bytes = payload.add(alignment - 1) catch return error.AllocationLimit;
        var charge = self.allocation_budget.reserve(bytes.raw()) catch return error.AllocationLimit;
        errdefer charge.release();
        const memory = try self.storage.allocWithOptions(info.child, n, .fromByteUnits(alignment), sentinel);
        charge.consume();
        return if (info.size == .one) &memory[0] else memory;
    }
    /// Temporary adapter for format scratch. It cannot outlive the operation.
    /// Growth is charged as an allocation is, so a list kept in a fixed
    /// scratch grows where it lies instead of leaving each smaller copy
    /// behind, which made what a caller's scratch must hold depend on the
    /// target's growth steps; arena release remains the owner's.
    pub fn allocator(self: *Context) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = scratchAllocate, .resize = scratchResize, .remap = scratchRemap, .free = scratchFree } };
    }
    fn scratchAllocate(raw: *anyopaque, n: usize, alignment: std.mem.Alignment, address: usize) ?[*]u8 {
        const self: *Context = @ptrCast(@alignCast(raw)); // allocator's pointer is its live Context.
        var charge = self.allocation_budget.reserve(n) catch {
            self.allocation_limited = true;
            return null;
        };
        const memory = self.storage.rawAlloc(n, alignment, address) orelse {
            charge.release();
            return null;
        };
        charge.consume();
        return memory;
    }
    /// `n` bytes more charged to the allocation budget, or null, the context
    /// marked, past it.
    fn scratchGrowth(self: *Context, n: usize) ?bounded.Budget(usize).Reservation {
        return self.allocation_budget.reserve(n) catch {
            self.allocation_limited = true;
            return null;
        };
    }
    fn scratchResize(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, address: usize) bool {
        const self: *Context = @ptrCast(@alignCast(raw)); // allocator's pointer is its live Context.
        if (new_len <= memory.len) return self.storage.rawResize(memory, alignment, new_len, address);
        var charge = self.scratchGrowth(new_len - memory.len) orelse return false;
        if (self.storage.rawResize(memory, alignment, new_len, address)) {
            charge.consume();
            return true;
        }
        charge.release();
        return false;
    }
    fn scratchRemap(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, address: usize) ?[*]u8 {
        const self: *Context = @ptrCast(@alignCast(raw)); // allocator's pointer is its live Context.
        if (new_len <= memory.len) return self.storage.rawRemap(memory, alignment, new_len, address);
        var charge = self.scratchGrowth(new_len - memory.len) orelse return null;
        const moved = self.storage.rawRemap(memory, alignment, new_len, address) orelse {
            charge.release();
            return null;
        };
        charge.consume();
        return moved;
    }
    fn scratchFree(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, address: usize) void {
        const self: *Context = @ptrCast(@alignCast(raw)); // allocator's pointer is its live Context.
        self.storage.rawFree(memory, alignment, address);
    }
    /// An allocator for a format's working storage, which it gives back
    /// before the operation ends: taken from `backing`, never from the
    /// result's storage, and charged to this operation's allocation budget as
    /// the result's memory is. What is given back is not refunded, so the
    /// budget bounds all the memory the operation asked for.
    pub fn scratch(self: *Context, backing: std.mem.Allocator) Scratch {
        return .{ .context = self, .backing = backing };
    }
    pub fn reject(self: *Context, code: u32) error{CustomRejected} {
        if (self.diagnostics) |d| d.custom_code = code;
        return error.CustomRejected;
    }
    pub fn retain(self: *Context, bytes: []const u8, lifetime: Lifetime, borrow: Borrow) DecodeError![]const u8 {
        try self.span(bytes.len, false);
        if (borrow == .require and (self.ownership == .owned or lifetime != .borrowed)) return error.BorrowUnavailable;
        // An owned visit already belongs to this operation's result arena.
        if (lifetime == .owned and borrow != .copy) return bytes;
        if (self.ownership == .borrowed and lifetime == .borrowed and borrow != .copy) return bytes;
        try self.chargeWork(bytes.len);
        const copy = try self.alloc(u8, bytes.len);
        @memcpy(copy, bytes);
        return copy;
    }
};

/// Working storage charged to an operation (`Context.scratch`). A request
/// past the budget fails as the backing allocator's own failure does, and
/// marks the context, so that the operation reports `AllocationLimit`.
pub const Scratch = struct {
    context: *Context,
    backing: std.mem.Allocator,
    pub fn allocator(self: *Scratch) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = allocate, .resize = resize, .remap = remap, .free = release } };
    }
    fn charge(self: *Scratch, n: usize) ?bounded.Budget(usize).Reservation {
        return self.context.scratchGrowth(n);
    }
    fn allocate(raw: *anyopaque, n: usize, alignment: std.mem.Alignment, address: usize) ?[*]u8 {
        const self: *Scratch = @ptrCast(@alignCast(raw)); // allocator's pointer is its live Scratch.
        var reservation = self.charge(n) orelse return null;
        const memory = self.backing.rawAlloc(n, alignment, address) orelse {
            reservation.release();
            return null;
        };
        reservation.consume();
        return memory;
    }
    fn resize(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, address: usize) bool {
        const self: *Scratch = @ptrCast(@alignCast(raw)); // allocator's pointer is its live Scratch.
        if (new_len <= memory.len) return self.backing.rawResize(memory, alignment, new_len, address);
        var reservation = self.charge(new_len - memory.len) orelse return false;
        if (self.backing.rawResize(memory, alignment, new_len, address)) {
            reservation.consume();
            return true;
        }
        reservation.release();
        return false;
    }
    fn remap(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, address: usize) ?[*]u8 {
        const self: *Scratch = @ptrCast(@alignCast(raw)); // allocator's pointer is its live Scratch.
        if (new_len <= memory.len) return self.backing.rawRemap(memory, alignment, new_len, address);
        var reservation = self.charge(new_len - memory.len) orelse return null;
        const moved = self.backing.rawRemap(memory, alignment, new_len, address) orelse {
            reservation.release();
            return null;
        };
        reservation.consume();
        return moved;
    }
    fn release(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, address: usize) void {
        const self: *Scratch = @ptrCast(@alignCast(raw)); // allocator's pointer is its live Scratch.
        self.backing.rawFree(memory, alignment, address);
    }
};

/// An operation's arena: std's, asked for the same sizes wherever its nodes
/// lie. std's arena finds a block aligned above a node by the node's address,
/// so whether the block fits what is left of one would depend on where the
/// caller's allocator put it. Such a block is asked for here at a node's own
/// alignment, with room to align it, and aligned inside. Every other request
/// is std's as it is. For one thread at a time: std's arena may be shared
/// between threads, and `last` may not.
pub const Arena = struct {
    /// Holds the memory: its state alone releases it.
    inner: std.heap.ArenaAllocator,
    /// The last block another is aligned inside, whole: the only one of them
    /// that can still grow in place or be taken back. Empty for none.
    last: []u8 = &.{},

    /// A node's alignment: its fields are words.
    const node_alignment: std.mem.Alignment = .of(usize);

    pub fn init(child: std.mem.Allocator) Arena {
        return .{ .inner = .init(child) };
    }
    pub fn deinit(self: *Arena) void {
        self.inner.deinit();
    }
    pub fn reset(self: *Arena, mode: std.heap.ArenaAllocator.ResetMode) bool {
        self.last = &.{};
        return self.inner.reset(mode);
    }
    pub fn allocator(self: *Arena) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = allocate, .resize = resize, .remap = remap, .free = release } };
    }
    /// What a block of `n` bytes at `alignment`, above a node's, is asked
    /// for as, or null past what a size can say.
    fn padded(n: usize, alignment: std.mem.Alignment) ?usize {
        const room = alignment.toByteUnits() - node_alignment.toByteUnits();
        const size = int.Checked(usize).init(n).add(room) catch return null;
        return size.raw();
    }
    fn allocate(raw: *anyopaque, n: usize, alignment: std.mem.Alignment, address: usize) ?[*]u8 {
        const self: *Arena = @ptrCast(@alignCast(raw)); // allocator's pointer is its live Arena.
        const inner = self.inner.allocator();
        if (alignment.compare(.lte, node_alignment)) return inner.rawAlloc(n, alignment, address);
        const size = padded(n, alignment) orelse return null;
        const whole = inner.alignedAlloc(u8, node_alignment, size) catch |e| switch (e) {
            error.OutOfMemory => return null,
        };
        self.last = whole;
        const skipped = alignment.forward(@intFromPtr(whole.ptr)) - @intFromPtr(whole.ptr);
        return whole[skipped..][0..n].ptr;
    }
    /// Whether `memory` is the block aligned inside the last one.
    fn isLast(self: *const Arena, memory: []u8, alignment: std.mem.Alignment) bool {
        return self.last.len != 0 and alignment.forward(@intFromPtr(self.last.ptr)) == @intFromPtr(memory.ptr);
    }
    fn resize(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, address: usize) bool {
        const self: *Arena = @ptrCast(@alignCast(raw)); // allocator's pointer is its live Arena.
        const inner = self.inner.allocator();
        if (alignment.compare(.lte, node_alignment)) return inner.rawResize(memory, alignment, new_len, address);
        // A block that is not the last stays where it is, as in std's arena:
        // it may be made smaller and never larger.
        if (!self.isLast(memory, alignment)) return new_len <= memory.len;
        const size = padded(new_len, alignment) orelse return false;
        if (!inner.rawResize(self.last, node_alignment, size, address)) return false;
        self.last.len = size;
        return true;
    }
    fn remap(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, address: usize) ?[*]u8 {
        return if (resize(raw, memory, alignment, new_len, address)) memory.ptr else null;
    }
    fn release(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, address: usize) void {
        const self: *Arena = @ptrCast(@alignCast(raw)); // allocator's pointer is its live Arena.
        const inner = self.inner.allocator();
        if (alignment.compare(.lte, node_alignment)) return inner.rawFree(memory, alignment, address);
        if (!self.isLast(memory, alignment)) return;
        const whole = self.last;
        self.last = &.{};
        inner.rawFree(whole, node_alignment, address);
    }
};

/// Bounds arena capacity, not merely the lengths of values stored in that arena.
/// The allocator is used only during acquisition, while its address is stable.
/// `live` rises on allocation and falls by the size of whatever is freed, not by
/// a reservation held: plain counters, because a budget gives back a charge only
/// through the reservation that made it.
pub const Backing = struct {
    gpa: std.mem.Allocator,
    limit: usize,
    live: usize = 0,
    peak: usize = 0,
    limited: bool = false,
    pub fn allocator(self: *Backing) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = allocate, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = release } };
    }
    fn allocate(raw: *anyopaque, n: usize, alignment: std.mem.Alignment, address: usize) ?[*]u8 {
        @setRuntimeSafety(true);
        // the vtable is paired only with a live, aligned Backing pointer.
        const self: *Backing = @ptrCast(@alignCast(raw)); // safe: checked destination bounds or Zig-provided typed storage precede this conversion.
        if (n > self.limit - self.live) {
            self.limited = true;
            return null;
        }
        const memory = self.gpa.rawAlloc(n, alignment, address) orelse return null;
        self.live += n;
        self.peak = @max(self.peak, self.live);
        return memory;
    }
    fn release(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, address: usize) void {
        @setRuntimeSafety(true);
        // the vtable is paired only with a live, aligned Backing pointer.
        const self: *Backing = @ptrCast(@alignCast(raw)); // safe: checked destination bounds or Zig-provided typed storage precede this conversion.
        self.gpa.rawFree(memory, alignment, address);
        self.live -= memory.len;
    }
};

fn Mutable(comptime P: type) type {
    const i = @typeInfo(P).pointer;
    var attrs = i.attrs;
    attrs.@"const" = false;
    return @Pointer(i.size, attrs, i.child, if (i.size == .slice) i.sentinel() else null);
}
