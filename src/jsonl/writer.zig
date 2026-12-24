//! `Writer`: values as JSON Lines on a `*std.Io.Writer`, counted, drained and
//! synced as often as it is told to.
const std = @import("std");
const aegis = @import("aegis");
const airlock = @import("airlock");
const core = @import("../core.zig");
const limit = @import("../core/limit.zig");
const json = @import("../json/api.zig");
const json_buffer = @import("Buffer.zig");

const line_mod = @import("line.zig");
const Format = line_mod.Format;
const separator = line_mod.separator;

/// The policy types of every `Writer`, whatever its record type: shared,
/// so that options and errors mean the same thing across instantiations.
const shared = struct {
    /// Encoding policy, fixed at `init`.
    pub const Options = struct {
        /// The bounds a record is written under: every byte, string and
        /// level of it is counted, and a record past one is refused.
        limits: core.Limits = .{},
        /// What writing a record holds past its own storage, given back
        /// before the record is done. With none, a record that needs it is
        /// refused with `error.OutOfMemory`: containers nested past 128
        /// levels, and more than 128 keys or 4 KiB of key
        /// bytes in open maps, as `json.WriteOptions.gpa` lists them. A
        /// struct's own fields are not held, so a record of a fixed shape
        /// needs none. `Bound.gpa` is not used for it.
        gpa: ?std.mem.Allocator = null,
        /// What a null optional field is, written or left out; see
        /// `json.WriteOptions.nulls`.
        nulls: json.WriteOptions.Nulls = .write,
        /// See `Format`. `.pretty` writes a record over several lines,
        /// which only a reader in `.pretty` mode reads back.
        format: Format = .minified,
        /// When true, every record is written with a `separator` byte in
        /// front of it, which only a reader in the matching mode reads
        /// back. One byte per record, and what it buys is on
        /// `Reader.Options.record_separator`.
        record_separator: bool = false,
        /// When the destination is asked to drain what it is holding.
        ///
        /// The default is never, because this writer does not own the
        /// stream and a flush is a decision about durability that belongs
        /// to whoever does. A log that another process tails, or that has
        /// to survive a crash between two records, is the case where the
        /// decision is "after every one", and saying so here is shorter
        /// than wrapping every `write`. `.per_records` is the one for a
        /// stream that is neither: one drain per `n` records, however
        /// they arrive.
        flush: Flush = .never,
        /// Refuse a record past a length before any of it is written; null
        /// streams.
        ///
        /// A bounded writer encodes each record once into memory of its own,
        /// then hands those same bytes on if the JSON fits
        /// `Bound.max_line_bytes`. An oversized record or a failed encoding
        /// writes nothing to the destination and does not advance `count`.
        /// The memory is reused from record to record until `deinit`.
        bound: ?Bound = null,
    };

    /// See `Options.bound`.
    pub const Bound = struct {
        /// What a record is encoded on, asked for as records need it and
        /// kept alive by the caller until the writer's `deinit`.
        gpa: std.mem.Allocator,
        /// The longest record accepted, its separator and terminator not
        /// counted. The default is the readers' own.
        max_line_bytes: aegis.units.Bytes(usize) = .literal("1MiB"),
    };

    /// What a writer over a file is given: `initFile`'s.
    pub const FileOptions = struct {
        /// How records are encoded, bounded and drained, as `init` takes it.
        writer: Options = .{},
        /// When the file is asked to put what it has been given onto the
        /// disk under it.
        ///
        /// A flush moves a record out of this program's buffer and into
        /// the operating system's. That is enough to survive the process
        /// dying — another process reading the file sees the record — and
        /// it is not enough to survive the machine losing power, because
        /// the operating system is free to hold those bytes in memory for
        /// as long as it likes. A sync is the call that says otherwise.
        ///
        /// What each level buys and costs:
        ///
        /// | | Survives the process | Survives the machine | Costs |
        /// |---|---|---|---|
        /// | `.never` | only what the caller drains | no | nothing |
        /// | `.per_record` | yes | yes, to the last record | one sync per record, which is a disk write and a wait: on a spinning disk single-digit milliseconds, on an SSD tens to hundreds of microseconds, and on either it is the slowest thing a log does |
        /// | `.per_batch` | yes | yes, to the last batch | one sync per `writeAll`, so a batch of a thousand records pays once and risks losing the batch |
        /// | `.per_records` | yes | yes, to the last `n` | one sync per `n` records, whether they came one at a time or in batches: the cost divided by `n`, against losing up to `n` |
        ///
        /// A sync drains first, whatever `Options.flush` says: bytes still in
        /// this program's buffer have not reached the file at all, so
        /// there would be nothing on it to sync.
        ///
        /// A sync is airlock's `syncFile` at level `.data`: the record and
        /// the length that finds it, without the timestamps no reader of a
        /// log consults. What the call is, platform by platform:
        ///
        /// | | |
        /// |---|---|
        /// | Linux | `fdatasync`. A file that declines the call gets `fsync` |
        /// | macOS | `fcntl(F_FULLFSYNC)`, because `fsync` there hands the bytes to the drive without making it write them down. A filesystem with no such call (SMB, exFAT) gets `fsync`, which is then the strongest thing on it |
        /// | Windows | `NtFlushBuffersFileEx` with `DATA_SYNC_ONLY` on NTFS; a filesystem that declines it (FAT, ReFS, a network share) gets the full flush |
        /// | BSDs | `fsync`, the one call there, so a file that declines it has nothing after it and the sync reached `.none`. Not tested on a BSD machine |
        ///
        /// A filesystem that declines the strong call makes the writer
        /// degrade rather than fail, and `Writer.reached` says what the
        /// last sync actually reached.
        ///
        /// A sync that fails is `error.SyncFailed`, and that writer
        /// refuses every record after it. A failed sync is not a thing to
        /// try again — the kernel may drop the error along with the data,
        /// so a second call can come back clean over a log that lost a
        /// record — and it is not a thing to write past either. Deal with
        /// the file, then build a writer over it.
        ///
        /// A sync the `std.Io` cancels is `error.Canceled`, and nothing has
        /// failed: the records are in the file, not synced, and the writer
        /// takes more. The next sync covers them too.
        ///
        /// There is no setting that drains on a timer. A writer is only
        /// ever called when there is a record, so a timer would need a
        /// task of its own, and this package does not own one — a caller
        /// that has a task has `flush` and `sync` to call from it.
        ///
        /// A writer made with `init` has no file and so no such setting, and
        /// its `sync` reports `error.SyncFailed` rather than pretending.
        ///
        /// What this does not cover is the directory entry: a file that
        /// is synced but whose directory is not may not be there under
        /// its name after a crash. Creating and syncing the directory is
        /// the caller's, as opening the file is.
        sync: Sync = .never,
    };

    /// How often the destination is asked to drain. See `Options.flush`.
    pub const Flush = union(enum) {
        /// Nothing is flushed. The caller drains its own writer.
        never,
        /// `write` flushes the destination after each record.
        per_record,
        /// `writeAll` flushes once, after the last record of the batch.
        /// A plain `write` flushes nothing.
        per_batch,
        /// Every `n`th record, counted across `write` and `writeAll`
        /// alike. This is the one a stream of records can use: it costs
        /// one drain per `n` rather than one per record, and it bounds
        /// what a crash loses at `n` records rather than at whatever the
        /// caller happened to batch. `n` must not be 0.
        per_records: u64,
    };

    /// How often the file is asked to sync. See `FileOptions.sync`.
    pub const Sync = union(enum) {
        /// Nothing is synced. A crash of the machine may lose records a
        /// reader of the file had already seen.
        never,
        /// `write` syncs the file after each record, having drained it.
        per_record,
        /// `writeAll` syncs once, after the last record of the batch,
        /// having drained it. A plain `write` syncs nothing.
        per_batch,
        /// Every `n`th record, having drained it: one sync for the `n`
        /// records that arrived since the last one, which is the trade a
        /// log that is written to continuously has to make. The slowest
        /// thing a log does, divided by `n`, against losing up to `n`
        /// records. `n` must not be 0.
        per_records: u64,
    };

    /// What `write` can report beyond what writing the value can: a sync the
    /// file refused, `SyncFailed` (ask the file for diagnostics), and this
    /// writer's own bound, `LineTooLong`, if it was given one. `OutOfMemory`
    /// is bounded record storage refusing to grow, and `Canceled` the task
    /// being canceled while the file was synced.
    pub const Failure = std.mem.Allocator.Error || std.Io.Cancelable || error{ SyncFailed, LineTooLong };
};

/// Writes values as JSON Lines to a `*std.Io.Writer`, and counts them.
pub fn Writer(comptime T: type) type {
    return struct {
        /// The destination. Not owned: this writer never closes it, and
        /// drains it only when `Options.flush` or `FileOptions.sync` says to.
        output: *std.Io.Writer,
        /// The file under `output` and when it is synced, when made with
        /// `initFile`. `null` otherwise: there is no way to ask a
        /// `*std.Io.Writer` to put its bytes on a disk, because not every one
        /// of them has a disk.
        file: ?File = null,
        /// Read-only after `init`.
        options: Options,
        /// Owned record storage for a bounded writer; null for streaming.
        scratch: ?RecordScratch = null,
        /// Records written so far.
        count: u64 = 0,
        /// Set once a sync has failed, after which this writer refuses every
        /// record: see `FileOptions.sync`. A failed sync is not a thing to try
        /// again — the kernel may have dropped the error with the data, so a
        /// second call can come back clean over a log that lost a record —
        /// and it is not a thing to write past either, since what follows
        /// would be a log claiming a durability it does not have. Deal with
        /// the file, then build a writer over it.
        sync_failed: bool = false,
        /// What the last sync that came back reached: `.none` before the first, then
        /// `airlock.Reached.expected(.data)` where the filesystem takes the
        /// call, and less where it declines it — `.written` from a network
        /// mount on macOS, which survives the system crashing and not the
        /// power failing, and `.none` from a file on a BSD that declines its
        /// one `fsync`. `reached.atLeast(.data)` is the check.
        reached: airlock.Reached = .none,
        /// Set when a record failed after part of it had already reached the
        /// destination, which only a record longer than the destination's
        /// unused buffer can do. The next record then begins with a `\n`, so
        /// the part is a line of its own that a reader refuses, rather than
        /// the front of the next record's line; in `.pretty` with two, as a
        /// record there goes on over lines and ends at a blank one. A
        /// separated stream needs none: the next record's separator already
        /// starts a record.
        torn: bool = false,

        const Self = @This();

        pub const Options = shared.Options;

        pub const Bound = shared.Bound;

        pub const FileOptions = shared.FileOptions;

        pub const Flush = shared.Flush;

        pub const Sync = shared.Sync;

        /// Whether `policy` falls due on the record just written.
        fn due(self: *const Self, policy: anytype) bool {
            return switch (policy) {
                .never, .per_batch => false,
                .per_record => true,
                .per_records => |n| self.count % n == 0,
            };
        }

        /// Whether `policy` falls due at the end of a batch.
        fn dueForBatch(policy: anytype) bool {
            return switch (policy) {
                .per_batch => true,
                // A count is counted across a batch too, so the records in
                // one have already drained it every `n`; draining again at
                // the end would be a second policy, not this one.
                .never, .per_record, .per_records => false,
            };
        }

        /// A count of zero would fall due on every record and on none,
        /// depending on how the remainder is read; it is a mistake rather
        /// than a setting.
        fn checkPolicy(policy: anytype, comptime mistake: []const u8) void {
            switch (policy) {
                .per_records => |n| aegis.assert.invariant(n > 0, mistake),
                else => {},
            }
        }

        /// What `write` can report: what writing a `T` can (`WriteFailed`
        /// is the destination refusing the bytes, and its own error says why:
        /// a `std.Io.File.Writer`'s `err`, `error.Canceled` among them), and
        /// `shared.Failure`.
        pub const Error = json.WriteError(T) || shared.Failure;

        /// A writer over `output`, borrowed until this writer's last call.
        /// Writes nothing and allocates nothing.
        ///
        /// A writer made this way has no file to sync; `initFile` is the
        /// constructor that takes a `sync` policy.
        pub fn init(output: *std.Io.Writer, options: Options) Self {
            checkPolicy(options.flush, "a flush every zero records is a mistake");
            return .{
                .output = output,
                .options = options,
                .scratch = if (options.bound) |bound| .init(bound) else null,
            };
        }

        /// A writer over a file, which is what a `sync` policy needs. Writes
        /// nothing and allocates nothing.
        ///
        /// The file is still not owned: this writer never closes it, and
        /// drains it only when `Options.flush` or `FileOptions.sync` says to.
        pub fn initFile(dest: *std.Io.File.Writer, options: FileOptions) Self {
            checkPolicy(options.sync, "a sync every zero records is a mistake");
            var self: Self = .init(&dest.interface, options.writer);
            self.file = .{ .writer = dest, .sync = options.sync };
            return self;
        }

        /// Releases owned record storage. Does not drain, sync or close the
        /// destination. Streaming writers have no storage to release.
        /// A bounded writer must be released once; copying it shares ownership.
        pub fn deinit(self: *Self) void {
            if (self.scratch) |*scratch| scratch.deinit();
            self.* = undefined;
        }

        /// Writes `value` as one record: its JSON, then `\n`.
        ///
        /// In `.minified` the record is exactly one line, whatever `value`
        /// holds, because JSON escapes the line terminators that could appear
        /// inside a string: there is no value this writer has to refuse for
        /// its framing, and `write escapes every terminator` in the test
        /// suite is the proof. In `.pretty` the record spans lines by design.
        ///
        /// Nothing is flushed or synced unless `Options.flush` or
        /// `FileOptions.sync` says so; otherwise draining is the caller's to do,
        /// on the writer it owns.
        ///
        /// A record is built in the destination's unused buffer and published
        /// whole, so one that fails partway (a codec that gives up, a value
        /// past a limit) leaves nothing behind and `count` does not move.
        /// Only a record longer than that buffer can fail after its head has
        /// been handed on; see `torn` for what the next record does then. A
        /// drain or a sync that fails, or is canceled, comes after its record:
        /// that one is written and counted.
        pub fn write(self: *Self, value: T) Error!void {
            const before = self.count;
            defer {
                aegis.assert.invariant(self.count >= before, "a write never takes a record back");
                aegis.assert.invariant(self.count - before <= 1, "a write counts at most its one record");
            }
            if (self.sync_failed) return error.SyncFailed;
            var staged: Staged = .init(self.output);
            const out = &staged.interface;
            if (self.scratch) |*scratch| {
                scratch.buffer.reset();
                json.write(&scratch.buffer.writer, value, self.encoding()) catch |err|
                    return if (err == error.WriteFailed) scratch.buffer.diagnose(error.WriteFailed) else err;
                const bytes = scratch.buffer.writer.buffered();
                if (limit.exceeds(bytes.len, scratch.max_line_bytes)) return error.LineTooLong;
                self.stage(&staged, bytes) catch |err| return self.failed(&staged, err);
            } else {
                self.endTorn(out) catch |err| return self.failed(&staged, err);
                self.writeRecord(value, out) catch |err| {
                    self.tear(&staged);
                    return err;
                };
            }
            staged.commit();
            self.torn = false;
            self.count += 1;
            if (self.due(self.syncPolicy())) return self.drainAndSync();
            if (self.due(self.options.flush)) try self.flushOutput();
        }

        /// Ends the part of a record that is in the destination, if there is
        /// one: see `torn`.
        fn endTorn(self: *const Self, out: *std.Io.Writer) std.Io.Writer.Error!void {
            if (self.torn) try out.writeAll(switch (self.options.format) {
                .minified => "\n",
                .pretty => "\n\n",
            });
        }

        /// Stages a bounded writer's encoded record, framed.
        fn stage(self: *const Self, staged: *Staged, bytes: []const u8) std.Io.Writer.Error!void {
            const out = &staged.interface;
            try self.endTorn(out);
            if (self.options.record_separator) try out.writeByte(separator);
            try out.writeAll(bytes);
            try out.writeByte('\n');
        }

        /// What a record that failed leaves behind: nothing, unless part of
        /// it had to be handed to the destination before it was whole.
        fn failed(self: *Self, staged: *const Staged, err: std.Io.Writer.Error) std.Io.Writer.Error {
            self.tear(staged);
            return err;
        }
        fn tear(self: *Self, staged: *const Staged) void {
            if (staged.spilled and !self.options.record_separator) self.torn = true;
        }

        /// Writes every value in `values`, in order.
        ///
        /// The same bytes as a `write` per value: this exists so that a
        /// caller holding a batch hands it over once instead of writing a
        /// loop, and so that a buffered `output` sees the whole batch before
        /// it decides to drain. Under `flush = .per_batch` the batch is what
        /// a flush follows. On failure the values before the one that failed
        /// have been written and `count` says how many.
        pub fn writeAll(self: *Self, values: []const T) Error!void {
            for (values) |value| try self.write(value);
            if (dueForBatch(self.syncPolicy())) return self.drainAndSync();
            if (dueForBatch(self.options.flush)) try self.flushOutput();
        }

        /// When the file is synced: never, where there is none.
        fn syncPolicy(self: *const Self) Sync {
            return if (self.file) |file| file.sync else .never;
        }

        /// How the value is asked to be written.
        fn encoding(self: *const Self) json.WriteOptions {
            return .{
                .limits = self.options.limits,
                .gpa = self.options.gpa,
                .nulls = self.options.nulls,
                .whitespace = switch (self.options.format) {
                    .minified => .minified,
                    .pretty => .indent_2,
                },
            };
        }

        /// The record, framed, into `out`: staged in the destination's unused
        /// buffer, so a record that fails there leaves nothing.
        fn writeRecord(self: *const Self, value: T, out: *std.Io.Writer) json.WriteError(T)!void {
            if (self.options.record_separator) try out.writeByte(separator);
            try json.write(out, value, self.encoding());
            try out.writeByte('\n');
        }

        /// Drains the destination now, whatever `Options.flush` says.
        ///
        /// The policy covers the ordinary case — after every record, after
        /// every batch, never — and this is the one-off: a barrier at a
        /// checkpoint, or at the end of a run. A writer on `.never` that had
        /// to reach past itself to the stream it does not own, to do that,
        /// was the reason `Options.flush` exists at all, and this is the same
        /// reason one level further in.
        pub fn flush(self: *Self) Error!void {
            if (self.sync_failed) return error.SyncFailed;
            try self.flushOutput();
        }

        /// Drains the destination and puts what the file then holds onto the
        /// disk under it, whatever `FileOptions.sync` says.
        ///
        /// The same one-off as `flush`, one level down, and it needs a file
        /// for the same reason `FileOptions.sync` does: `error.SyncFailed` when
        /// this writer has none, and the writer takes no more records after
        /// a sync that failed.
        pub fn sync(self: *Self) Error!void {
            if (self.sync_failed) return error.SyncFailed;
            return self.drainAndSync();
        }

        /// Drains the destination and then asks the file to put what it now
        /// holds onto the disk. The order is the whole of it: a sync of a
        /// file that has not been given the bytes syncs nothing.
        fn drainAndSync(self: *Self) Error!void {
            try self.flushOutput();
            const dest = (self.file orelse return self.syncFault()).writer;
            self.reached = airlock.syncFile(dest.io, dest.file, .{ .level = .data }) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return self.syncFault(),
            };
        }

        /// `initFile` knows the concrete writer behind `output`. Calling its
        /// drain directly avoids two indirect calls on a per-record flush;
        /// `init` retains the supplied writer's own flush semantics.
        fn flushOutput(self: *Self) std.Io.Writer.Error!void {
            if (self.file != null) {
                while (self.output.end != 0)
                    _ = try std.Io.File.Writer.drain(self.output, &.{""}, 1);
                return;
            }
            return self.output.flush();
        }

        /// Records that this writer's log is not what it was asked to be, and
        /// says so. Every later call says so too; see `sync_failed`.
        fn syncFault(self: *Self) error{SyncFailed} {
            self.sync_failed = true;
            return error.SyncFailed;
        }
    };
}

/// A record on its way into `output`, staged in `output`'s own unused buffer
/// and published whole by `commit`, so a record that fails partway leaves
/// nothing in the destination. A record that outgrows that buffer cannot be
/// held back: what is staged is handed to `output` to make room, and
/// `spilled` says that part of the record may be out of reach.
const Staged = struct {
    output: *std.Io.Writer,
    spilled: bool = false,
    interface: std.Io.Writer,

    fn init(output: *std.Io.Writer) Staged {
        return .{ .output = output, .interface = .{
            .vtable = &vtable,
            .buffer = output.unusedCapacitySlice(),
        } };
    }

    const vtable: std.Io.Writer.VTable = .{ .drain = drain, .rebase = rebase };

    /// Publishes what is staged as `output`'s own buffered bytes.
    fn commit(self: *Staged) void {
        aegis.assert.invariant(self.interface.end <= self.output.buffer.len - self.output.end, "what is staged fits the output's free buffer");
        self.output.end += self.interface.end;
        self.interface.buffer = self.output.unusedCapacitySlice();
        self.interface.end = 0;
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Staged = @fieldParentPtr("interface", w);
        self.spilled = true;
        self.commit();
        const n = try self.output.writeSplat(data, splat);
        w.buffer = self.output.unusedCapacitySlice();
        return n;
    }

    fn rebase(w: *std.Io.Writer, preserve: usize, capacity: usize) std.Io.Writer.Error!void {
        const self: *Staged = @fieldParentPtr("interface", w);
        aegis.assert.invariant(preserve <= w.end, "a rebase preserves only buffered bytes");
        self.spilled = true;
        self.commit();
        try self.output.rebase(preserve, capacity);
        // The preserved bytes stay staged, at the end of what `output` holds.
        self.output.end -= preserve;
        w.buffer = self.output.unusedCapacitySlice();
        w.end = preserve;
    }
};

/// The file under a writer, borrowed, and when it is synced.
const File = struct {
    writer: *std.Io.File.Writer,
    sync: shared.Sync,
};

// A bounded record keeps its bound beside the storage used to measure it.
const RecordScratch = struct {
    buffer: json_buffer,
    max_line_bytes: limit.Bytes,

    fn init(bound: shared.Bound) RecordScratch {
        return .{ .buffer = .init(bound.gpa), .max_line_bytes = bound.max_line_bytes };
    }

    fn deinit(self: *RecordScratch) void {
        self.buffer.deinit();
        self.* = undefined;
    }
};
