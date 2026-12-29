//! Reading a JSON Lines file backwards: the last line first, and only the
//! bytes that takes.
//!
//! A log answers most questions from its end — what happened last, what the
//! last hundred events were, when the process stopped — and a file that has
//! grown for a week should not have to be read from the start to answer them.
//! `Tail` walks a seekable file from its end towards its beginning, reading
//! one block at a time and stopping as soon as the caller does.
//!
//! It is the same line layer as `Reader`, with the same borrow rule and the
//! same treatment of `\r\n`, blank lines, control bytes and byte-order marks.
//! What it cannot do is count: a backwards read never learns how many lines
//! came before the ones it read, so `Line.number` counts back from the end,
//! 1 being the last line of the file.
//!
//! The other thing it does not do is `.pretty`. `Tail.Options` is where the
//! setting would be, and it carries the reason it is not there.
const control_module = @import("../json/control.zig");
const core = @import("../core.zig");
const json = @import("../json/api.zig");
const work = @import("../core/work.zig");

const std = @import("std");
const limit = @import("../core/limit.zig");
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const testing = std.testing;

const strand = struct {
    pub const Line = line_mod.Line;
    pub const RawLine = line_mod.RawLine;
    pub const separator = line_mod.separator;
    pub const indexOfControl = control_module.indexOfControl;
};
const line_mod = @import("line.zig");
const Fault = line_mod.Fault;
const Line = strand.Line;

/// The policy types of every `Tail`, whatever its record type: shared,
/// so that options and errors mean the same thing across instantiations. The
/// options are one type for every record type read in one shape.
const shared = struct {
    /// Reading and parsing policy, fixed at `init`.
    ///
    /// The same policy as `Reader.Options`, minus the two settings a
    /// backwards read cannot honour.
    ///
    /// **`require_terminator`** is absent because a file being appended
    /// to is `Follower`'s job, not this one's.
    ///
    /// **`format`** is absent because joining lines needs an answer to
    /// "is this the whole of a value, or only part of one", and there is
    /// one answer only going forwards. `Reader` in `.pretty` mode joins
    /// on a scan that follows a value to its end: a definite signal of
    /// "the rest is on the next line". Backwards there is no mirror of it.
    /// JSON has no notion of a valid *tail* of a value, so a lone `}` is a
    /// syntax error exactly as `not json` is,
    /// and a backwards join would have to treat every failure as "not the
    /// beginning yet" and keep prepending lines.
    ///
    /// That is sound on a file this package wrote — no line-aligned
    /// proper suffix of an indented record is itself a complete value,
    /// because such a suffix starts inside a container and so carries
    /// unmatched closing brackets — and it is unbounded on anything else.
    /// One damaged line would prepend until `max_line_bytes`: with the
    /// default megabyte over thirty-byte lines, tens of thousands of
    /// parse attempts over ever longer slices, ending in one malformed
    /// record that has swallowed every good record inside it. Forwards, a
    /// syntax error costs exactly one line. `Tail` exists to be cheap and
    /// to survive a log damaged at its end, and a `.pretty` mode would
    /// give up both.
    ///
    /// The cheap way out would be counting brackets backwards instead of
    /// parsing, and it needs to know whether a `"` opens a string or
    /// closes one — a fact about everything to the left of it. Which is
    /// to say: finding where a multi-line record begins means parsing
    /// forwards.
    pub fn Options(comptime shape: json.Shape) type {
        return struct {
            /// See `Reader.Options.parse`.
            parse: json.Reading(shape).ParseOptions = .{},
            /// The longest line accepted, in bytes. A longer one is
            /// `error.LineTooLong`, and is discarded whole: `prev` continues
            /// with the line before it. The terminator and a leading
            /// byte-order mark are excluded. In separator mode only the JSON
            /// payload counts: the separator and discarded torn prefix do not.
            max_line_bytes: aegis.units.Bytes(usize) = .literal("1MiB"),
            /// When true, a line that is empty or all spaces and tabs is
            /// passed over. Its number is still counted.
            skip_blank: bool = true,
            /// See `Reader.Options.reject_control_bytes`.
            reject_control_bytes: bool = true,
            /// See `Reader.Options.record_separator`. A backwards read
            /// treats a line the same way a forwards one does: the record is
            /// what follows the first separator on it, and a line with none
            /// is `error.MissingSeparator`. The discarded prefix can be any
            /// length without growing the retained payload buffer.
            record_separator: bool = false,
            /// When true, a UTF-8 byte-order mark at the very start of the
            /// file is not part of the first line — which a backwards read
            /// only ever meets last.
            skip_bom: bool = true,
            /// See `Reader.Options.on_malformed`.
            on_malformed: enum { fail, skip } = .fail,
            /// See `LineReader.Options.crlf`.
            crlf: bool = true,
            /// Where the file ends for this reader: its length when `null`.
            /// A log that reserves space ahead of its records — zeros a
            /// writer has not filled yet — reads back from where its
            /// records end. Past the file's length is `error.Truncated`.
            end: ?u64 = null,
            /// How many bytes one read asks the file for. The buffer holds
            /// one of these plus the line being assembled, so this trades a
            /// syscall per block against the memory a `Tail` costs while it
            /// is open. Zero means the smallest supported block, one byte.
            block_bytes: aegis.units.Bytes(usize) = .literal("64KiB"),
        };
    }

    /// What `init` can report: the file could not be measured. A stream
    /// with no size — a pipe, a socket — is `error.Streaming`, which is
    /// this package saying "there is no end to start from".
    pub const InitError = std.Io.File.Reader.SizeError;

    /// What `prev` can report.
    ///
    /// The first four are about a line, and none of them loses the
    /// reader its place: the offending line has been passed over whole
    /// and `prev` can be called again for the one before it. The rest are
    /// about the file or the allocator, and the next `prev` goes on from
    /// where such a failure stopped, with what was read of the line: one
    /// there was no memory to parse is what it returns.
    ///
    /// | Error | Meaning |
    /// |---|---|
    /// | `MalformedLine` | This line is not a `T`; see `fault.err`. |
    /// | `ControlByte` | This line holds a raw control byte; see `fault.offset`. |
    /// | `MissingSeparator` | This line has no record on it; see `Options.record_separator`. |
    /// | `LineTooLong` | This line ran past `max_line_bytes`. |
    /// | `ReadFailed` | The file refused a read; ask `source` for diagnostics. |
    /// | `SeekFailed` | The file refused a seek; ask `source.seek_err`. |
    /// | `Truncated` | The file is shorter than when `init` measured it. |
    /// | `OutOfMemory` | The allocator failed. |
    /// | `Canceled` | The `std.Io` canceled the task while a block was being read. |
    pub const NextError = error{
        MalformedLine,
        ControlByte,
        MissingSeparator,
        LineTooLong,
        ReadFailed,
        SeekFailed,
        Truncated,
        OutOfMemory,
    } || std.Io.Cancelable;
};

/// Bytes put together from the last to the first: held at the high end of
/// `bytes`, so that what comes before them goes in below, and they are moved
/// once each time the room doubles.
const Window = struct {
    bytes: []u8 = &.{},
    start: usize = 0,
    end: usize = 0,

    fn deinit(w: *Window, gpa: Allocator) void {
        gpa.free(w.bytes);
        w.* = undefined;
    }
    fn held(w: *const Window) []u8 {
        return w.bytes[w.start..w.end];
    }
    fn clear(w: *Window) void {
        w.start = w.bytes.len;
        w.end = w.bytes.len;
    }
    /// Room for `n` bytes right before those held, which `grow` then takes
    /// in; no more than `most` is asked for ahead of need.
    fn before(w: *Window, gpa: Allocator, n: usize, most: usize) error{OutOfMemory}![]u8 {
        if (w.start < n) {
            const kept = w.held();
            const needed = std.math.add(usize, kept.len, n) catch return error.OutOfMemory;
            if (needed <= w.bytes.len) {
                @memmove(w.bytes[w.bytes.len - kept.len ..], kept);
            } else {
                const grown = try gpa.alloc(u8, @max(needed, @min(w.bytes.len *| 2, most)));
                @memcpy(grown[grown.len - kept.len ..], kept);
                gpa.free(w.bytes);
                w.bytes = grown;
            }
            work.tail(kept.len);
            w.start = w.bytes.len - kept.len;
            w.end = w.bytes.len;
        }
        return w.bytes[w.start - n .. w.start];
    }
    fn grow(w: *Window, n: usize) void {
        w.start -= n;
    }
};

/// What stands in front of a separated line's first separator: the tail of a
/// record that was torn, or nothing.
const Front = struct {
    /// Whether anything but white space and bytes of a mark is in it.
    content: bool = false,
    /// Bytes of a byte-order mark, each at its place at the start of the file.
    marked: u2 = 0,

    fn add(front: *Front, bytes: []const u8, offset: u64, skip_bom: bool) void {
        if (front.content) return;
        for (bytes, 0..) |byte, at| {
            if (byte == ' ' or byte == '\t' or byte == '\r') continue;
            if (skip_bom and isMarkByte(offset + at, byte)) {
                front.marked += 1;
                continue;
            }
            front.content = true;
            return;
        }
    }
    /// A whole mark is no part of the line; the front of one is content.
    fn isTorn(front: *const Front) bool {
        return front.content or (front.marked != 0 and front.marked != line_mod.bom.len);
    }
};
/// Whether `byte` is what a byte-order mark has at `position` in the file.
fn isMarkByte(position: u64, byte: u8) bool {
    return position < line_mod.bom.len and byte == line_mod.bom[@intCast(position)];
}

/// A line of a separated stream as it is put together from its last chunk to its
/// first: where its record is, and what else is on it.
const Separated = struct {
    /// How many of its bytes have been looked at.
    suffix_bytes: u64 = 0,
    /// The record's length, once the separator that starts it is found.
    payload_bytes: ?u64 = null,
    separator_offset: u64 = 0,
    blank: bool = true,
    /// Bytes of a byte-order mark at the start of the file.
    marked_bytes: u2 = 0,
    trailing_cr: bool = false,
    /// Every separator starts a record, so each one before the last on the
    /// line starts a torn record, and so does what is in `front` of the first.
    torn: u64 = 0,
    front: Front = .{},

    /// Looks at the bytes before those looked at, which start at `offset` in
    /// the file.
    fn add(line: *Separated, chunk: []const u8, offset: u64, options: anytype) void {
        if (line.suffix_bytes == 0 and chunk.len != 0)
            line.trailing_cr = options.crlf and chunk[chunk.len - 1] == '\r';

        if (line.payload_bytes == null) {
            if (std.mem.findScalarLast(u8, chunk, strand.separator)) |at| {
                line.payload_bytes = line.suffix_bytes + chunk.len - at - 1 - @intFromBool(line.trailing_cr);
                line.separator_offset = offset + at;
                line.torn += std.mem.countScalar(u8, chunk[0..at], strand.separator);
                const first = std.mem.findScalar(u8, chunk, strand.separator).?;
                line.front.add(chunk[0..first], offset, options.skip_bom);
            }
        } else if (std.mem.findScalar(u8, chunk, strand.separator)) |first| {
            line.torn += std.mem.countScalar(u8, chunk, strand.separator);
            line.front = .{};
            line.front.add(chunk[0..first], offset, options.skip_bom);
        } else line.front.add(chunk, offset, options.skip_bom);
        if (line.blank) for (chunk, 0..) |byte, at| {
            if (byte == ' ' or byte == '\t') continue;
            if (line.suffix_bytes == 0 and at + 1 == chunk.len and line.trailing_cr) continue;
            if (options.skip_bom and isMarkByte(offset + at, byte)) {
                line.marked_bytes += 1;
                continue;
            }
            line.blank = false;
            break;
        };
        line.suffix_bytes += chunk.len;
    }
    /// Whether it holds nothing but white space and a whole mark.
    fn isBlank(line: *const Separated) bool {
        return line.blank and (line.marked_bytes == 0 or line.marked_bytes == line_mod.bom.len);
    }
};

/// A stream of `T` read from the end of a seekable file towards its start.
///
/// The reverse of `Reader`, and its mirror image in every way that matters:
/// buffers holding one block and the current line, one arena holding what
/// parsing it allocated, all recycled by `prev`, and a value that must be
/// copied out (`keep`) to outlive the line it came from.
///
/// The buffers hold one block plus the line being assembled, so the cost of a
/// backwards read is the cost of the lines it actually returns — a `last(10)`
/// over a gigabyte reads one block.
/// `shape` is what each record's reading is compiled for (`json.Shape`).
pub fn Tail(comptime T: type, comptime shape: json.Shape) type {
    return struct {
        /// The file. Not owned: this reader never closes it. It seeks it, and
        /// leaves it wherever the last block read left it, so a caller that
        /// also reads the file forwards must seek it back itself.
        source: *std.Io.File.Reader,
        /// Read-only after `init`.
        options: Options,
        /// How many lines `prev` has returned or refused, blank and skipped
        /// lines included. Also the number of the line `prev` last returned,
        /// counting back from the end of the file: 1 is the last line.
        number: u64 = 0,
        /// The byte offset in the file of the first byte of the line `prev`
        /// last returned.
        offset: u64 = 0,
        /// How many records `prev` passed over under
        /// `on_malformed = .skip`. See `LineReader.skipped`.
        skipped: u64 = 0,
        /// What this reader would not hand over, and why, in the same
        /// backwards numbering. See `Fault`.
        fault: Fault = .{},

        /// Private: The allocator behind `buf` and `arena`.
        gpa: Allocator,
        /// Private: The file's bytes from `lo`, up to where the lines not yet
        /// returned end; what is past them has been handed out already and is
        /// what the next `prev` overwrites.
        buf: Window = .{},
        /// Private: The bounded suffix of a separated physical line. The
        /// block buffer is reused while its torn prefix is scanned and dropped.
        record: Window = .{},
        /// Private: See `buf`.
        lo: u64 = 0,
        /// Private: The line in `buf` ran past the bound: its end is dropped
        /// and its start not yet found.
        over: bool = false,
        /// Private: What is known of a separated line whose start is not yet
        /// found.
        separated: ?Separated = null,
        /// Private: Set when the line beginning at offset 0 has been
        /// returned: there is nothing before it.
        exhausted: bool = false,
        /// Private: Set once the file's own last byte has been looked at,
        /// which is where a final newline is dropped.
        trimmed: bool = false,
        /// Private: A line read whole there was no memory to parse, which the
        /// next call reads. Nothing is read over it until then.
        unparsed: ?strand.RawLine = null,
        /// Private: What parsing the current line allocated, reset per line.
        arena: std.heap.ArenaAllocator,

        const Self = @This();

        pub const Options = shared.Options(shape);

        pub const InitError = shared.InitError;

        pub const NextError = shared.NextError;

        /// A backwards reader over `source`, positioned at its end.
        ///
        /// Measures the file once, from the file handle's current length, and
        /// works within that size for the rest of its life: a file that grows
        /// afterwards is not read, and a file that shrinks is
        /// `error.Truncated`. That is the contract that makes a backwards
        /// read meaningful at all — it is a view of the file as it was when
        /// the tail opened.
        pub fn init(gpa: Allocator, source: *std.Io.File.Reader, options: Options) InitError!Self {
            var normalized = options;
            if (normalized.block_bytes.eql(.fromRaw(0))) normalized.block_bytes = .fromRaw(1);
            if (source.size_err) |err| return err;
            const stat = try source.file.stat(source.io);
            // A pipe or a socket has no end to start from, whatever size the
            // system reports for it: on some, what is buffered; on others, 0.
            switch (stat.kind) {
                .file, .block_device => {},
                else => return error.Streaming,
            }
            const length = stat.size;
            source.size = length;
            const size = normalized.end orelse length;
            return .{
                .source = source,
                .options = normalized,
                .gpa = gpa,
                .arena = .init(gpa),
                .lo = size,
                // A file ending in a newline does not end in an empty line:
                // that byte is the terminator of the last line, not a line of
                // its own. An empty file has no lines at all.
                .exhausted = size == 0,
            };
        }

        /// Releases the block buffer and the arena. Every `Line` this reader
        /// returned, and every string borrowed from one, dangles afterwards.
        pub fn deinit(self: *Self) void {
            self.buf.deinit(self.gpa);
            self.record.deinit(self.gpa);
            self.arena.deinit();
            self.* = undefined;
        }

        /// The line before the last one returned, or `null` once the line at
        /// offset 0 has been given out.
        ///
        /// Ownership: exactly `Reader.next`'s. The returned `Line` borrows the
        /// reader's block buffer and its arena, and the next call to `prev`
        /// takes both back. `keep` is how a value outlives its line.
        pub fn prev(self: *Self) NextError!?Line(T) {
            while (true) {
                const raw = (try self.prevRaw()) orelse return null;
                _ = self.arena.reset(.retain_capacity);
                const value = (self.parseRaw(self.arena.allocator(), raw) catch |err| return self.unread(raw, err)) orelse continue;
                return .{ .value = value, .line = raw.line, .number = raw.number, .offset = raw.offset };
            }
        }

        /// What a call ends with that has not read `raw`: where that is for
        /// want of memory, the next call reads it.
        fn unread(self: *Self, raw: strand.RawLine, err: NextError) NextError {
            if (err == error.OutOfMemory) self.unparsed = raw;
            return err;
        }

        /// The value on `raw`, allocated on `arena`, or `null` for a line
        /// passed over under `on_malformed = .skip`.
        fn parseRaw(self: *Self, arena: Allocator, raw: strand.RawLine) NextError!?T {
            return json.Reading(shape).parseLeaky(T, arena, raw.line, self.options.parse) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                self.fault.parse(raw.number, line_mod.decodeError(err), line_mod.whereItFailed(T, arena, raw.line, shape, self.options.parse));
                switch (self.options.on_malformed) {
                    .fail => return error.MalformedLine,
                    .skip => {
                        self.skipped += 1;
                        return null;
                    },
                }
            };
        }

        /// The line before the last one returned, as its bytes: framed,
        /// held to the bound and checked for damage as `prev` does, and not
        /// parsed. `LineReader.next` read backwards, for a caller with its
        /// own reading of a line — a log whose record is more than a value.
        ///
        /// Ownership: the bytes borrow the reader's block buffer, and the
        /// next `prev` or `prevRaw` takes them back.
        pub fn prevRaw(self: *Self) NextError!?strand.RawLine {
            aegis.assert.invariant(self.buf.start <= self.buf.end and self.buf.end <= self.buf.bytes.len, "the window is inside the buffer");
            defer aegis.assert.invariant(self.buf.start <= self.buf.end and self.buf.end <= self.buf.bytes.len, "the window is inside the buffer");
            if (self.unparsed) |raw| {
                self.unparsed = null;
                return raw;
            }
            while (true) {
                var raw = if (self.options.record_separator)
                    (self.prevSeparated() catch |err| switch (err) {
                        error.MissingSeparator => switch (self.options.on_malformed) {
                            .fail => return err,
                            .skip => {
                                self.skipped += 1;
                                continue;
                            },
                        },
                        else => return err,
                    }) orelse return null
                else
                    (try self.prevPhysical()) orelse return null;
                const number = self.number;

                // The terminator is not part of the line, and neither is a
                // mark at the very start of the file.
                if (self.options.crlf) raw = line_mod.trimCr(raw);
                if (!self.options.record_separator and self.options.skip_bom and self.offset == 0 and
                    std.mem.startsWith(u8, raw, line_mod.bom))
                {
                    raw = raw[line_mod.bom.len..];
                    // The mark is not part of the line, so it is not where
                    // the line begins either.
                    self.offset = line_mod.bom.len;
                }

                if (!self.options.record_separator and self.options.skip_blank and line_mod.isBlank(raw)) continue;
                if (self.options.reject_control_bytes) {
                    if (strand.indexOfControl(raw)) |at| {
                        self.fault.control(number, at);
                        switch (self.options.on_malformed) {
                            .fail => return error.ControlByte,
                            .skip => {
                                self.skipped += 1;
                                continue;
                            },
                        }
                    }
                }
                return .{ .line = raw, .number = number, .offset = self.offset };
            }
        }

        /// A copy of `line.value` that outlives the reader, owned on `gpa`.
        /// See `Reader.keep`, whose contract this is.
        pub fn keep(self: *Self, gpa: Allocator, line: Line(T)) core.DecodeError!core.Parsed(T) {
            return core.clone(gpa, line.value, self.options.parse.limits);
        }

        /// The last `n` values of the file, in file order, in one owner on
        /// `gpa`.
        ///
        /// Ownership: the lines' bytes are copied into the owner and parsed
        /// there, so nothing in the result borrows the reader; `deinit`
        /// releases all of it, and a failure releases the partial batch: the
        /// next call goes on where that one stopped, as after `prev`.
        /// Fewer than `n` values means the file ran out; under
        /// `on_malformed = .skip` a skipped line is not one of the `n`.
        ///
        /// This is the whole reason to read a file backwards, so it is worth
        /// saying what it costs: one block read per block the last `n` lines
        /// span, one copy of each line, and nothing at all for the rest of
        /// the file. Under `.skip` a line is parsed on this reader's own
        /// memory first and again once it is kept, so that a line passed over
        /// takes nothing in the owner, however many there are.
        pub fn last(self: *Self, gpa: Allocator, n: usize) NextError!core.Parsed([]T) {
            // Its nodes are what the owner reports it holds.
            var arena: core.Arena = .init(gpa);
            errdefer arena.deinit();
            var values: std.ArrayList(T) = .empty;
            defer values.deinit(gpa);
            try values.ensureTotalCapacity(gpa, @min(n, 1024));
            while (values.items.len < n) {
                const raw = (try self.prevRaw()) orelse break;
                const value = (self.parseKept(arena.allocator(), raw) catch |err| return self.unread(raw, err)) orelse continue;
                values.append(gpa, value) catch |err| return self.unread(raw, err);
            }
            std.mem.reverse(T, values.items);
            const owned = try arena.allocator().dupe(T, values.items);
            return core.adopt([]T, gpa, &arena.inner, owned);
        }
        /// The value on `raw`, with the line it borrows from copied into
        /// `arena`, or `null` for a line passed over, of which `arena` then
        /// holds nothing.
        fn parseKept(self: *Self, arena: Allocator, raw: strand.RawLine) NextError!?T {
            if (self.options.on_malformed == .skip) {
                _ = self.arena.reset(.retain_capacity);
                if (try self.parseRaw(self.arena.allocator(), raw) == null) return null;
            }
            var kept = raw;
            kept.line = try arena.dupe(u8, raw.line);
            return self.parseRaw(arena, kept);
        }

        /// Frames a separated line while scanning back to its beginning.
        /// Keep only its bounded rightmost bytes, but look for the first
        /// separator across the whole physical line. An earlier separator
        /// can turn a short candidate into an overlong payload; a torn
        /// prefix with no separator cannot.
        fn prevSeparated(self: *Self) NextError!?[]const u8 {
            while (!self.exhausted) {
                if (self.separated == null) {
                    self.record.clear();
                    self.separated = .{};
                }
                const line = &self.separated.?;
                while (true) {
                    if (self.buf.held().len == 0 and self.lo > 0) try self.fillBefore();
                    const window = self.buf.held();
                    const newline = lastNewline(window);
                    const start = if (newline) |at| at + 1 else 0;
                    const chunk = window[start..];
                    const chunk_offset = self.lo + start;

                    // At most the bound plus the possible CR is retained.
                    // Once that suffix is full, all earlier bytes are only
                    // scanned; they cannot be part of an accepted payload.
                    // Kept before anything is counted, so that a chunk there
                    // was no memory for is looked at once.
                    const most = limit.withOne(self.options.max_line_bytes);
                    const take = @min(most - self.record.held().len, chunk.len);
                    if (take != 0) {
                        @memcpy(try self.record.before(self.gpa, take, most), chunk[chunk.len - take ..]);
                        self.record.grow(take);
                    }
                    line.add(chunk, chunk_offset, self.options);
                    self.buf.end = self.buf.start + (newline orelse 0);
                    if (newline != null or self.lo == 0) {
                        self.exhausted = newline == null;
                        self.number += 1;
                        self.offset = if (line.payload_bytes != null) line.separator_offset else chunk_offset;
                        break;
                    }
                }
                const whole = line.*;
                self.separated = null;
                const length = whole.payload_bytes orelse {
                    if (whole.isBlank() and self.options.skip_blank) continue;
                    self.fault.framing(self.number);
                    return error.MissingSeparator;
                };
                const torn = whole.torn + @intFromBool(whole.front.isTorn());
                if (torn != 0) {
                    self.skipped += torn;
                    self.fault.framing(self.number);
                }
                // A length past what a `usize` holds is past any limit.
                const payload = std.math.cast(usize, length);
                if (payload == null or limit.exceeds(payload.?, self.options.max_line_bytes)) {
                    self.fault.framing(self.number);
                    return error.LineTooLong;
                }
                const physical = payload.? + @intFromBool(whole.trailing_cr);
                const record = self.record.held();
                return record[record.len - physical ..];
            }
            return null;
        }

        /// The bytes of the line before the last one returned, terminator
        /// excluded, or `null` at the start of the file. Counts the line.
        fn prevPhysical(self: *Self) NextError!?[]const u8 {
            if (self.exhausted) return null;
            // How many of the last bytes held are known to have no newline.
            var searched: usize = 0;
            while (true) {
                const window = self.buf.held();
                if (lastNewline(window[0 .. window.len - searched])) |i| {
                    const line = window[i + 1 ..];
                    self.offset = self.lo + i + 1;
                    // The newline at `i` terminates the line before this one.
                    self.buf.end = self.buf.start + i;
                    self.number += 1;
                    return self.emit(line);
                }
                if (self.lo == 0) {
                    const line = window;
                    self.offset = 0;
                    self.buf.end = self.buf.start;
                    self.exhausted = true;
                    self.number += 1;
                    return self.emit(line);
                }
                if (!self.over and window.len > limit.withOne(self.options.max_line_bytes) +| line_mod.bom.len) {
                    // Longer than the bound allows to be held: drop what has
                    // been read of it and keep scanning back for where it
                    // began, so that the line before it is still reachable.
                    self.over = true;
                }
                if (self.over) self.buf.clear();
                searched = self.buf.held().len;
                try self.fillBefore();
            }
        }

        /// Hands over a line, or refuses it for its length. Where the line was
        /// already too long to hold (`over`), its bytes have been dropped and
        /// only its extent is known.
        fn emit(self: *Self, line: []const u8) NextError!?[]const u8 {
            const over = self.over;
            self.over = false;
            if (!over) {
                var record = if (self.options.crlf) line_mod.trimCr(line) else line;
                if (self.options.skip_bom and self.offset == 0 and
                    std.mem.startsWith(u8, record, line_mod.bom))
                {
                    record = record[line_mod.bom.len..];
                }
                if (!limit.exceeds(record.len, self.options.max_line_bytes)) return line;
            }
            self.fault.framing(self.number);
            return error.LineTooLong;
        }

        /// Prepends the block of file bytes that ends where the buffer begins.
        fn fillBefore(self: *Self) NextError!void {
            aegis.assert.invariant(self.lo > 0, "there is file before the buffer");
            const old_lo = self.lo;
            const take: usize = @intCast(@min(self.options.block_bytes.raw(), self.lo));
            // A line is held to its bound and its mark, and one block past it.
            const most = limit.withOne(self.options.max_line_bytes) +| line_mod.bom.len +| self.options.block_bytes.raw();
            const block = try self.buf.before(self.gpa, take, most);

            self.source.seekTo(self.lo - take) catch return error.SeekFailed;
            self.source.interface.readSliceAll(block) catch |err| switch (err) {
                error.ReadFailed => return self.readFault(),
                // The file was this long when `init` measured it.
                error.EndOfStream => return error.Truncated,
            };
            self.lo -= take;
            self.buf.grow(take);
            aegis.assert.invariant(self.lo < old_lo, "the block moved the start back");
            aegis.assert.invariant(self.lo + take == old_lo, "the block ends where the buffer began");

            if (!self.trimmed) {
                self.trimmed = true;
                // A file ending in a newline ends with a terminator, not with
                // an empty line, so that byte is not part of any line.
                const window = self.buf.held();
                if (window.len > 0 and window[window.len - 1] == '\n') self.buf.end -= 1;
            }
        }

        /// What a failed block read really was. A cancellation inside a read
        /// reaches the `Io.Reader` interface as `error.ReadFailed`; the real
        /// error is on the file reader, as `Follower.readFault` reads it.
        fn readFault(self: *Self) NextError {
            const err = self.source.err orelse return error.ReadFailed;
            return switch (err) {
                error.Canceled => error.Canceled,
                else => error.ReadFailed,
            };
        }
    };
}

/// The offset of the last `\n` in `bytes`, or `null`.
///
/// Every line a backwards read returns is found by this, and the block it is
/// looking in is as large as the caller made `block_bytes`, so it reads a
/// register's worth of bytes at a time from the end rather than one. Nothing
/// in `std` vectorises a scan that runs backwards; the forwards one is
/// `std.mem.findScalarPos`, and this is its mirror.
fn lastNewline(bytes: []const u8) ?usize {
    const found = findLastNewline(bytes);
    work.tail(bytes.len - (found orelse 0));
    return found;
}
fn findLastNewline(bytes: []const u8) ?usize {
    var i = bytes.len;
    if (!@inComptime() and !std.debug.inValgrind()) {
        if (std.simd.suggestVectorLength(u8)) |block_len| {
            const block_type = @Vector(block_len, u8);
            const wanted: block_type = @splat('\n');
            while (i >= block_len) : (i -= block_len) {
                const block: block_type = bytes[i - block_len ..][0..block_len].*;
                const matches = block == wanted;
                // The last line of a block is the first thing a backwards
                // read wants, so the usual case is one block and one answer.
                if (@reduce(.Or, matches)) {
                    return i - block_len + std.simd.lastTrue(matches).?;
                }
            }
        }
    }
    return std.mem.findScalarLast(u8, bytes[0..i], '\n');
}

test lastNewline {
    // The same answer as the loop it replaces, for a terminator at every
    // offset of every length up to four vectors, and for a buffer with none.
    const block_len = std.simd.suggestVectorLength(u8) orelse 16;
    var buf: [4 * 64 + 3]u8 = undefined;
    const longest = @min(4 * block_len + 3, buf.len);

    for (0..longest) |len| {
        const bytes = buf[0..len];
        @memset(bytes, 'x');
        try testing.expectEqual(std.mem.findScalarLast(u8, bytes, '\n'), lastNewline(bytes));
        for (0..len) |at| {
            @memset(bytes, 'x');
            bytes[at] = '\n';
            try testing.expectEqual(@as(?usize, at), lastNewline(bytes));
            // And with a second one before it, the later of the two.
            if (at > 0) {
                bytes[at - 1] = '\n';
                try testing.expectEqual(@as(?usize, at), lastNewline(bytes));
            }
        }
    }
}
