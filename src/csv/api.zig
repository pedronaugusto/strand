//! CSV (RFC 4180) on Strand's shared type mapping and ownership core: whole
//! documents, and rows streamed off a reader on JSON Lines' line framing.
const std = @import("std");
const limit = @import("../core/limit.zig");
const aegis = @import("aegis");
const core = @import("../core.zig");
const WireDecoder = @import("Decoder.zig");
const WireEncoder = @import("Encoder.zig");
const fields = @import("text.zig");
const LineReader = @import("../jsonl/line/reader.zig").LineReader;
const line_mod = @import("../jsonl/line.zig");
pub const Format = WireDecoder.Format;
pub const capabilities = WireDecoder.capabilities;
pub const Dialect = fields.Dialect;
pub const Parsed = core.Parsed;
pub const ParseOptions = struct {
    limits: core.Limits = .{},
    dialect: Dialect = .{},
    /// A column the type does not have is refused unless this says to skip it.
    ignore_unknown_fields: bool = false,
    diagnostics: ?*core.Diagnostics = null,
};
const valid_dialect = "the delimiter, the quote, the comment and the escape are different bytes, none a line break, nor all but the first white space that is trimmed";
fn Decode(comptime T: type) type {
    return struct {
        pub const Error = @typeInfo(@TypeOf(core.decodeAs(T, @as(core.SeedOf(T), undefined), @as(*WireDecoder, undefined), @as(*core.Context, undefined), .{}))).error_union.error_set;
        /// What a parse makes: `T`, or a seed's value.
        pub const Made = core.Out(T, WireDecoder, .{});
        fn run(c: *core.Context, input: []const u8, dialect: Dialect) Error!Made {
            return runSeeded(c, input, dialect, .{});
        }
        fn runSeeded(c: *core.Context, input: []const u8, dialect: Dialect, seed: core.SeedOf(T)) Error!Made {
            aegis.assert.invariant(dialect.valid(), valid_dialect);
            try c.input(input.len);
            var decoder: WireDecoder = undefined;
            decoder.init(c, input);
            decoder.dialect = dialect;
            defer decoder.deinit();
            return core.decodeAs(T, seed, &decoder, c, .{}) catch |err| {
                if (err == error.OutOfMemory and c.allocation_limited) return error.AllocationLimit;
                return err;
            };
        }
        /// The decoder with its dialect, as acquisition calls it.
        pub const Runner = struct {
            dialect: Dialect,
            pub fn run(self: Runner, c: *core.Context, input: []const u8) Error!Made {
                return Decode(T).run(c, input, self.dialect);
            }
        };
    };
}
/// Everything reading a `T` can fail with. `T` may be `core.Seeded(Seed)`.
pub fn ParseError(comptime T: type) type {
    return Decode(T).Error || core.DecodeError;
}
fn acceptance(options: ParseOptions) core.Acceptance {
    return .{ .reject_unknown_fields = !options.ignore_unknown_fields };
}
fn parseWith(comptime T: type, comptime ownership: core.Ownership, gpa: std.mem.Allocator, input: []const u8, options: ParseOptions) ParseError(T)!Parsed(T) {
    if (options.diagnostics) |d| {
        d.* = .{};
        d.format = "csv";
    }
    return core.acquire(T, ownership, gpa, input, .{
        .limits = options.limits,
        .acceptance = acceptance(options),
        .diagnostics = options.diagnostics,
    }, Decode(T).Runner{ .dialect = options.dialect });
}
/// The rows of a CSV document, as a slice or array of `Row`: a struct, read
/// by the header's names, or a tuple or array, read by position. Fields are
/// borrowed from `input` where no doubled quote or escape is in them; `input` outlives
/// the result, whose `deinit` releases only what it allocated.
pub fn parse(comptime T: type, gpa: std.mem.Allocator, input: []const u8, options: ParseOptions) ParseError(T)!Parsed(T) {
    return parseWith(T, .borrowed, gpa, input, options);
}
/// The rows, independent of `input`: every retained span is copied.
pub fn parseOwned(comptime T: type, gpa: std.mem.Allocator, input: []const u8, options: ParseOptions) ParseError(T)!Parsed(T) {
    return parseWith(T, .owned, gpa, input, options);
}
/// Bounds requests per operation; caller-owned arena backing and reset are external.
pub fn parseLeaky(comptime T: type, arena: std.mem.Allocator, input: []const u8, options: ParseOptions) ParseError(T)!T {
    if (options.diagnostics) |d| {
        d.* = .{};
        d.format = "csv";
    }
    if (limit.exceeds(input.len, options.limits.input_bytes)) return error.InputLimit;
    var c = core.Context.init(arena, options.limits, .borrowed);
    c.acceptance = acceptance(options);
    c.diagnostics = options.diagnostics;
    return Decode(T).run(&c, input, options.dialect);
}
/// What `seed` makes of `input`, as `parseLeaky` reads it: a seed reads with
/// state its type alone cannot carry (`core.deserializeSeeded`).
pub fn parseLeakySeeded(seed: anytype, arena: std.mem.Allocator, input: []const u8, options: ParseOptions) ParseError(core.Seeded(@TypeOf(seed)))!Decode(core.Seeded(@TypeOf(seed))).Made {
    if (options.diagnostics) |d| {
        d.* = .{};
        d.format = "csv";
    }
    if (limit.exceeds(input.len, options.limits.input_bytes)) return error.InputLimit;
    var c = core.Context.init(arena, options.limits, .borrowed);
    c.acceptance = acceptance(options);
    c.diagnostics = options.diagnostics;
    return Decode(core.Seeded(@TypeOf(seed))).runSeeded(&c, input, options.dialect, seed);
}

pub const WriteOptions = struct {
    limits: core.Limits = .{},
    dialect: Dialect = .{},
    /// What a write holds past its own storage, given back before the call
    /// returns: text past 1 KiB made for a field's `as`. With none,
    /// such a value is `error.OutOfMemory`.
    gpa: ?std.mem.Allocator = null,
};
/// The header's names for rows of `Row`: a struct's fields as they are
/// written; none for a tuple or an array.
fn names(comptime Row: type) []const []const u8 {
    const info = @typeInfo(Row);
    if (info == .@"struct" and !info.@"struct".is_tuple) return comptime core.wireNames(Row);
    return &.{};
}
/// Everything writing a `T` can fail with.
pub fn WriteError(comptime T: type) type {
    return @typeInfo(@TypeOf(core.serialize(@as(T, undefined), @as(*WireEncoder, undefined), @as(*core.Context, undefined)))).error_union.error_set;
}
/// Streams a CSV document: `rows` (a slice or array of struct, tuple or array
/// rows), the header first when the dialect has one and the rows are structs.
/// A sink failure or a value refused may publish a prefix; write into a fixed or allocating
/// writer first where nothing must reach the sink unless all of it does.
pub fn write(output: *std.Io.Writer, rows: anytype, options: WriteOptions) WriteError(@TypeOf(rows))!void {
    aegis.assert.invariant(options.dialect.valid(), valid_dialect);
    const Row = std.meta.Elem(@TypeOf(rows));
    const header = names(Row);
    var c = core.Context.init(options.gpa orelse std.mem.Allocator.failing, options.limits, .borrowed);
    var encoder: WireEncoder = undefined;
    encoder.init(output, options.dialect, .document, header, options.dialect.header and header.len != 0);
    try core.serialize(rows, &encoder, &c);
}

/// Rows of `T` written one at a time, the header before the first: for a
/// table that is produced as it goes. A row refused leaves nothing in
/// `output`, and the row after it is written as if it had not been asked for.
pub fn Writer(comptime T: type) type {
    return struct {
        const Self = @This();
        /// What writing a row can fail with.
        pub const Error = WriteError(T);
        output: *std.Io.Writer,
        options: WriteOptions,
        /// Whether the header is still to be written.
        header_pending: bool,
        /// `output` failed within a row. How much of it went out is not known,
        /// so there is no line to put another on: every later row is
        /// `error.WriteFailed`.
        broken: bool = false,

        pub fn init(output: *std.Io.Writer, options: WriteOptions) Self {
            aegis.assert.invariant(options.dialect.valid(), valid_dialect);
            return .{ .output = output, .options = options, .header_pending = options.dialect.header and names(T).len != 0 };
        }
        /// One row, and the header first if it has not been written.
        ///
        /// The row is written into `output`'s free buffer first, and published
        /// there once it is whole. One that is longer is only checked by that,
        /// what does not fit dropped, and is then written again to `output`.
        pub fn write(self: *Self, row: T) Error!void {
            if (self.broken) return error.WriteFailed;
            var staged: std.Io.Writer.Discarding = .init(self.output.unusedCapacitySlice());
            var pending = self.header_pending;
            try self.encode(row, &staged.writer, &pending);
            if (staged.count == 0) {
                self.output.advance(staged.writer.end);
                self.header_pending = pending;
                return;
            }
            errdefer self.broken = true;
            try self.encode(row, self.output, &self.header_pending);
        }
        /// The row into `out`, after the header where `header` says it is
        /// pending, which it is until all of it is written.
        fn encode(self: *const Self, row: T, out: *std.Io.Writer, header: *bool) Error!void {
            var c = core.Context.init(self.options.gpa orelse std.mem.Allocator.failing, self.options.limits, .borrowed);
            var encoder: WireEncoder = undefined;
            encoder.init(out, self.options.dialect, .row, names(T), header.*);
            defer header.* = encoder.write_header;
            try core.serialize(row, &encoder, &c);
        }
    };
}

/// Rows of `T` read one at a time off a `*std.Io.Reader`, on JSON Lines' line
/// framing: a row is a line, joined with the lines after it while a quoted
/// field is open, and held to `max_row_bytes`. The header, when the dialect
/// has one, is the first row and is read for the names; empty lines, and the
/// dialect's comments, are passed over. A row is parsed on an arena kept for it alone, so a value
/// lives until the next `next` unless it is copied out.
pub fn Reader(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const Options = struct {
            parse: ParseOptions = .{},
            /// The longest row accepted, its line breaks included. A longer
            /// one is `error.LineTooLong`, and the reader moves on past it,
            /// the rest of its quoted field included.
            max_row_bytes: aegis.units.Bytes(usize) = .literal("1MiB"),
        };
        pub const Row = struct {
            value: T,
            /// The row's number, the header not counted: 1 for the first.
            number: u64,
            /// The number of the line the row starts on, and where it starts.
            line: u64,
            offset: u64,
        };
        /// `LineReader`'s errors, and `MalformedRow` for a row that is not a
        /// `T` (its error in `fault`) or a quoted field the stream ended in.
        /// A row, or a header, there was no memory to read or to parse is
        /// `OutOfMemory`, and is what the next call reads.
        pub const NextError = LineReader.NextError || error{MalformedRow};

        lines: LineReader,
        options: Options,
        arena: std.heap.ArenaAllocator,
        /// The header's names, owned here.
        header: std.heap.ArenaAllocator,
        names: []const core.Span = &.{},
        header_done: bool,
        /// The last row refused as too long goes on past the line refused:
        /// the lines up to its quoted field's end are the rest of that row.
        refused_open: bool = false,
        /// Whether the quotes of it passed so far leave that field open.
        refused_odd: bool = false,
        rows: u64 = 0,
        /// A record there was no memory to parse, which the next call reads.
        held: ?Record = null,
        /// A record there was no memory to join the next line to, good while
        /// `lines` is stopped at that join: the next call goes on with it.
        joining: ?Joining = null,
        /// What the last malformed row was refused for, and its line: an error
        /// of a codec's own is `CustomRejected`.
        fault: struct { line: u64 = 0, err: ?core.DecodeError = null } = .{},

        pub fn init(gpa: std.mem.Allocator, input: *std.Io.Reader, options: Options) Self {
            aegis.assert.invariant(options.parse.dialect.valid(), valid_dialect);
            return .{
                .lines = .init(gpa, input, .{
                    .max_line_bytes = options.max_row_bytes,
                    // A line of tabs or spaces is a row of fields: `record`
                    // passes over the empty ones alone.
                    .skip_blank = false,
                    // A row keeps its `\r` and its raw bytes: a quoted field
                    // may hold either, and the row's grammar says what they are.
                    .crlf = false,
                    .reject_control_bytes = false,
                    .oversized_count = options.parse.dialect.quote,
                    .oversized_escape = options.parse.dialect.escape,
                }),
                .options = options,
                .arena = .init(gpa),
                .header = .init(gpa),
                .header_done = !options.parse.dialect.header,
            };
        }
        pub fn deinit(self: *Self) void {
            self.lines.deinit();
            self.arena.deinit();
            self.header.deinit();
            self.* = undefined;
        }

        /// The next row's bytes, joined across the line breaks inside its
        /// quoted fields, without its own line ending.
        const Record = struct { bytes: []const u8, line: u64, offset: u64 };
        /// A record as far as it is joined, and its quotes so far.
        const Joining = struct { record: Record, quotes: fields.Quotes };
        fn record(self: *Self) NextError!?Record {
            if (self.held) |held| {
                self.held = null;
                return held;
            }
            while (true) {
                const r = (try self.recordOrBlank()) orelse return null;
                // An empty line is no row, its `\r` all it held, nor is a comment.
                if (fields.skipBlank(r.bytes, 0, self.options.parse.dialect) != r.bytes.len) return r;
            }
        }
        fn recordOrBlank(self: *Self) NextError!?Record {
            if (!try self.passRefused()) return null;
            return self.joined() catch |err| {
                if (err == error.LineTooLong) {
                    // A comment is passed over however long it is.
                    if (self.isComment(self.lines.oversizedFirst())) return .{ .bytes = "", .line = self.lines.number, .offset = self.lines.offset };
                    self.refused_odd = false;
                    self.refused_open = self.goesOn(self.lines.oversizedCount(), self.lines.oversizedEscaped());
                }
                return err;
            };
        }
        /// Whether a record that begins with `first` is a comment.
        fn isComment(self: *const Self, first: ?u8) bool {
            const comment = self.options.parse.dialect.comment orelse return false;
            return first == comment;
        }
        /// Whether the row refused goes on past a line of it with so many
        /// quotes, and an escape at its end or not.
        fn goesOn(self: *Self, quotes: u64, escaping: bool) bool {
            if (quotes % 2 == 1) self.refused_odd = !self.refused_odd;
            return self.refused_odd or escaping;
        }
        fn newQuotes(self: *const Self) fields.Quotes {
            const d = self.options.parse.dialect;
            return .{ .quote = d.quote, .escape = d.escape };
        }
        /// Passes over what is left of a row refused as too long, a line at a
        /// time to the quote that ends its field. False when the stream ends
        /// before one does.
        fn passRefused(self: *Self) NextError!bool {
            while (self.refused_open) {
                self.refused_open = if (self.lines.next()) |line| on: {
                    var quotes = self.newQuotes();
                    _ = quotes.open((line orelse return false).line);
                    break :on self.goesOn(@intFromBool(quotes.odd), quotes.escaping);
                } else |err| switch (err) {
                    error.LineTooLong => self.goesOn(self.lines.oversizedCount(), self.lines.oversizedEscaped()),
                    else => return err,
                };
            }
            return true;
        }
        fn joined(self: *Self) NextError!?Record {
            const stopped = if (self.lines.begun == .joined) self.joining else null;
            self.joining = null;
            var row: Joining = stopped orelse begun: {
                const first = (try self.lines.next()) orelse return null;
                // A comment is its line, whatever quotes are in it.
                if (first.line.len != 0 and self.isComment(first.line[0])) return .{ .bytes = "", .line = first.number, .offset = first.offset };
                break :begun .{
                    .record = .{ .bytes = first.line, .line = first.number, .offset = first.offset },
                    .quotes = self.newQuotes(),
                };
            };
            // Asked again about a record it was asked about, `open` says the same.
            while (row.quotes.open(row.record.bytes)) {
                const outcome = self.lines.join(row.record.line, row.record.bytes) catch |err| {
                    if (err == error.OutOfMemory) self.joining = row;
                    return err;
                };
                switch (outcome) {
                    .grown => |grown| row.record.bytes = grown,
                    .ended => {
                        self.fault = .{ .line = row.record.line, .err = error.SyntaxError };
                        return error.MalformedRow;
                    },
                    .damaged => unreachable, // unreachable: control bytes are not refused here
                }
            }
            const bytes = row.record.bytes;
            if (bytes.len > 0 and bytes[bytes.len - 1] == '\r' and !row.quotes.escaped) row.record.bytes = bytes[0 .. bytes.len - 1];
            return row.record;
        }

        /// The next row, or null at the end of the stream.
        pub fn next(self: *Self) NextError!?Row {
            _ = self.arena.reset(.retain_capacity);
            // A record refused before it is parsed has diagnostics too.
            self.startDiagnostics();
            if (!self.header_done) {
                const head = (self.record() catch |err| {
                    // The row after a header refused is a row, not the header.
                    if (err == error.LineTooLong) self.header_done = true;
                    return err;
                }) orelse return null;
                self.names = self.readNames(head.bytes) catch |err| {
                    self.header_done = err != error.OutOfMemory;
                    return self.refused(head, err);
                };
                self.header_done = true;
            }
            const row = (try self.record()) orelse return null;
            var c = self.context(self.arena.allocator(), .borrowed);
            const value = self.parseRow(&c, row.bytes) catch |err| return self.refused(row, err);
            self.rows += 1;
            return .{ .value = value, .number = self.rows, .line = row.line, .offset = row.offset };
        }

        /// What a call ends with whose record was not read.
        fn refused(self: *Self, from: Record, err: anytype) error{ OutOfMemory, MalformedRow } {
            if (err == error.OutOfMemory) {
                self.held = from;
                return error.OutOfMemory;
            }
            self.fault = .{ .line = from.line, .err = line_mod.decodeError(err) };
            return error.MalformedRow;
        }

        /// The caller's diagnostics as a record starts them: they say nothing
        /// of the record before.
        fn startDiagnostics(self: *const Self) void {
            const d = self.options.parse.diagnostics orelse return;
            d.* = .{};
            d.format = "csv";
        }

        /// One record's context, its diagnostics started.
        fn context(self: *const Self, storage: std.mem.Allocator, ownership: core.Ownership) core.Context {
            const options = self.options.parse;
            self.startDiagnostics();
            var c = core.Context.init(storage, options.limits, ownership);
            c.acceptance = acceptance(options);
            c.diagnostics = options.diagnostics;
            return c;
        }

        fn parseRow(self: *Self, c: *core.Context, bytes: []const u8) Decode(T).Error!T {
            try c.input(bytes.len);
            var decoder: WireDecoder = undefined;
            decoder.init(c, bytes);
            decoder.dialect = self.options.parse.dialect;
            decoder.mode = .row;
            decoder.names = self.names;
            decoder.header_read = true;
            defer decoder.deinit();
            return core.deserialize(T, &decoder, c, .{}) catch |err| {
                // The row's own limit, which no later call would find room in.
                if (err == error.OutOfMemory and c.allocation_limited) return error.AllocationLimit;
                return err;
            };
        }

        /// The header's names, copied into the reader's own arena.
        fn readNames(self: *Self, bytes: []const u8) core.DecodeError![]const core.Span {
            _ = self.header.reset(.retain_capacity);
            var c = self.context(self.header.allocator(), .owned);
            const Names = []const []const u8;
            var decoder: WireDecoder = undefined;
            decoder.init(&c, bytes);
            decoder.dialect = self.options.parse.dialect;
            decoder.dialect.header = false;
            decoder.mode = .row;
            decoder.header_read = true;
            defer decoder.deinit();
            const list = try core.deserialize(Names, &decoder, &c, .{});
            const spans = try c.alloc(core.Span, list.len);
            for (spans, list) |*span, name| span.* = .{ .bytes = name, .lifetime = .owned };
            return spans;
        }
    };
}
