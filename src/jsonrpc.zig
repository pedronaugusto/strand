//! JSON-RPC 2.0 without I/O: a message read off its bytes and told apart
//! (request, notification, result, failure), a batch read message by message,
//! and a message written around bytes its caller gives.
//!
//! Reading looks only at the envelope: `jsonrpc`, `id`, `method`, `params`,
//! `result` and `error`. A member with any other name is passed over. `params`,
//! `result` and an error's `data` stay the bytes they were written as, checked
//! as JSON and handed on, for the layer that knows their shape. Nothing is
//! allocated for a message whose strings (its method, a string id, an error's
//! message) have no escapes in them; one that has them is unescaped onto the
//! arena.
const std = @import("std");
const aegis = @import("aegis");
const core = @import("core.zig");
const json = @import("json.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// A request's id: a string or an integer. JSON-RPC also allows null and a
/// number with a fraction, and advises against both. They are refused on
/// purpose: a null id is what an error answers with when it could read none,
/// and two spellings of a fraction need not compare equal. A string is held
/// unescaped, so two spellings of one id are one id.
pub const Id = union(enum) {
    integer: i64,
    string: []const u8,

    pub fn eql(a: Id, b: Id) bool {
        return switch (a) {
            .integer => |x| b == .integer and b.integer == x,
            .string => |x| b == .string and std.mem.eql(u8, x, b.string),
        };
    }

    /// The id as JSON.
    pub fn write(id: Id, w: *Writer) Writer.Error!void {
        switch (id) {
            .integer => |n| try w.print("{d}", .{n}),
            .string => |s| try writeText(w, s),
        }
    }
};

/// An error's code. Those JSON-RPC gives a meaning are named; any other
/// integer is the peer's own and passes through as it came. A protocol names
/// its own as constants (`const busy: Code = @fromBackingInt(-32001);`),
/// compared with `==`.
pub const Code = enum(i64) {
    /// The bytes are not JSON.
    parse_error = -32700,
    /// JSON, but not a message.
    invalid_request = -32600,
    method_not_found = -32601,
    invalid_params = -32602,
    internal_error = -32603,
    _,
};

/// A request: it asks for exactly one response with its `id`.
pub const Request = struct {
    id: Id,
    method: []const u8,
    /// One JSON value, an object or an array, as written; null when absent.
    params: ?[]const u8,
};

/// A notification: no id, and no response.
pub const Notification = struct {
    method: []const u8,
    /// One JSON value, an object or an array, as written; null when absent.
    params: ?[]const u8,
};

/// A successful response.
pub const Result = struct {
    id: Id,
    /// One JSON value, as written.
    result: []const u8,
};

/// An error response. Its id is null when the request it answers could not
/// be read far enough to know one.
pub const Failure = struct {
    id: ?Id,
    code: Code,
    message: []const u8,
    /// One JSON value, as written; null when absent.
    data: ?[]const u8,
};

pub const Message = union(enum) {
    request: Request,
    notification: Notification,
    result: Result,
    failure: Failure,
};

/// Why a message was refused, and what to answer it with: the code, the id
/// when one could be read (so the answer names the request it refuses), and
/// a reason for the answer's message, which is static text.
pub const Diagnostics = struct {
    code: Code = .parse_error,
    id: ?Id = null,
    reason: []const u8 = "",
};

pub const DecodeOptions = struct {
    /// What bounds the message or the batch, every value passed over included.
    limits: core.Limits = .{},
    /// `optional` also reads a message with no `jsonrpc` member, as some peers
    /// send. One that is there and is not `"2.0"` is always refused.
    version: enum { required, optional } = .required,
    /// A string with a byte that is not UTF-8 or a surrogate escape without
    /// its pair, anywhere in the message: refused as no JSON, or read
    /// (`replace`) for a peer that sends what its user's text holds. A method
    /// and an error's message then have U+FFFD in its place, and the values
    /// given as written have it as written: read them under the same
    /// `json.ParseOptions.invalid_unicode`. An id is refused either way, since
    /// an answer has to name it as it was sent.
    invalid_unicode: core.InvalidUnicode = .refuse,
    /// Cleared when a call starts and filled when it fails. Its id lives as
    /// long as a message's would.
    diagnostics: ?*Diagnostics = null,
};

/// `Malformed`: the bytes are not one JSON value (answered `parse_error`).
/// `Invalid`: not a message, or past a limit (answered `invalid_request`). A
/// value that is no object, a member given twice and a limit are refused where
/// they are found, and the bytes after them are not looked at.
pub const DecodeError = error{ Malformed, Invalid, OutOfMemory };

/// The message `bytes` holds. Its text and values point into `bytes`, or into
/// `arena` where an escape was undone: keep both as long as the message.
pub fn decode(arena: Allocator, bytes: []const u8, options: DecodeOptions) DecodeError!Message {
    var unread: Diagnostics = .{};
    const diagnostics = options.diagnostics orelse &unread;
    diagnostics.* = .{};
    return decodeInto(arena, bytes, options, diagnostics);
}

/// One element of a batch: the bytes it was written as, and the message they
/// are or why they are refused.
pub const Element = struct {
    /// The element as written, inside the batch's bytes.
    bytes: []const u8,
    read: union(enum) { message: Message, refused: Diagnostics },
};

/// The elements of a batch, a non-empty array, each read as `decode` reads one
/// message and each refused on its own (JSON-RPC 2.0, section 6). `Malformed`:
/// the bytes are not JSON. `Invalid`: JSON, but not a non-empty array, or past
/// a limit. The elements are on `arena`, and what they hold points where a
/// message of `decode` points.
pub fn decodeBatch(arena: Allocator, bytes: []const u8, options: DecodeOptions) DecodeError![]const Element {
    var unread: Diagnostics = .{};
    const diagnostics = options.diagnostics orelse &unread;
    diagnostics.* = .{};
    if (!isBatch(bytes)) {
        // Whether it is JSON at all is what the answer turns on.
        _ = json.parseLeaky(json.Raw, arena, bytes, reading(options)) catch |err| return refuseBatch(diagnostics, err);
        return refuse(diagnostics, .invalid_request, "a batch is a JSON array");
    }
    const raws = json.parseLeaky([]const json.Raw, arena, bytes, reading(options)) catch |err| return refuseBatch(diagnostics, err);
    if (raws.len == 0) return refuse(diagnostics, .invalid_request, "the batch is empty");
    const elements = try arena.alloc(Element, raws.len);
    for (raws, elements) |raw, *element| {
        var refused: Diagnostics = .{};
        element.* = .{ .bytes = raw.bytes, .read = if (decodeInto(arena, raw.bytes, options, &refused)) |message| .{ .message = message } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Malformed, error.Invalid => .{ .refused = refused },
        } };
    }
    return elements;
}

fn reading(options: DecodeOptions) json.ParseOptions {
    return .{ .limits = options.limits, .invalid_unicode = options.invalid_unicode };
}

/// Whether `bytes` is written as a batch: a JSON array, the one shape no
/// single message has.
pub fn isBatch(bytes: []const u8) bool {
    return firstByte(bytes) == '[';
}

/// The envelope's members, each given at most once.
const envelope = [_][]const u8{ "jsonrpc", "id", "method", "params", "result", "error" };

fn decodeInto(arena: Allocator, bytes: []const u8, options: DecodeOptions, diagnostics: *Diagnostics) DecodeError!Message {
    var seen: [envelope.len]?[]const u8 = @splat(null);
    var members: json.Members = undefined;
    members.init(bytes, .{ .limits = options.limits, .invalid_unicode = options.invalid_unicode });
    while (members.next() catch |err| return refuseMembers(diagnostics, err, bytes)) |member| {
        const index = member.which(&envelope) orelse continue;
        if (seen[index] != null) return refuse(diagnostics, .invalid_request, "a member is given twice");
        seen[index] = member.value;
    }
    _ = members.finish() catch |err| return refuseMembers(diagnostics, err, bytes);
    const raw_version, const raw_id, const raw_method, const params, const raw_result, const raw_error = seen;

    // The id first, so that any refusal after it names the request.
    var id: ?Id = null;
    errdefer diagnostics.id = id;
    const null_id = if (raw_id) |raw| std.mem.eql(u8, raw, "null") else false;
    if (raw_id) |raw| if (!null_id) {
        id = idFrom(arena, raw, options.limits) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => return refuse(diagnostics, .invalid_request, "the id is not a string or an integer"),
        };
    };
    if (raw_version) |raw| {
        if (!std.mem.eql(u8, raw, "\"2.0\"")) return refuse(diagnostics, .invalid_request, "jsonrpc is not \"2.0\"");
    } else if (options.version == .required) return refuse(diagnostics, .invalid_request, "jsonrpc is missing");

    if (raw_method) |raw| {
        if (raw_result != null or raw_error != null) return refuse(diagnostics, .invalid_request, "a request has a result or an error");
        const method = readString(arena, raw, reading(options)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => return refuse(diagnostics, .invalid_request, "the method is not a string"),
        };
        if (params) |p| if (p[0] != '{' and p[0] != '[') return refuse(diagnostics, .invalid_request, "params is not an object or an array");
        if (null_id) return refuse(diagnostics, .invalid_request, "a request's id is null");
        return if (id) |known| .{ .request = .{ .id = known, .method = method, .params = params } } else .{ .notification = .{ .method = method, .params = params } };
    }
    if (params != null) return refuse(diagnostics, .invalid_request, "params without a method");
    if (raw_result) |result| {
        if (raw_error != null) return refuse(diagnostics, .invalid_request, "both a result and an error");
        return .{ .result = .{ .id = id orelse return refuse(diagnostics, .invalid_request, "a result without a string or integer id"), .result = result } };
    }
    if (raw_error) |raw| {
        // An error may answer a request whose id could not be read: null.
        if (raw_id == null) return refuse(diagnostics, .invalid_request, "an error without an id");
        return .{ .failure = readFailure(arena, id, raw, options) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => return refuse(diagnostics, .invalid_request, "the error is not an object with a code and a message"),
            error.Twice => return refuse(diagnostics, .invalid_request, "a member of the error is given twice"),
        } };
    }
    return refuse(diagnostics, .invalid_request, "neither a method, a result nor an error");
}

fn refuse(diagnostics: *Diagnostics, code: Code, reason: []const u8) DecodeError {
    diagnostics.code = code;
    diagnostics.reason = reason;
    return if (code == .parse_error) error.Malformed else error.Invalid;
}

fn refuseBatch(diagnostics: *Diagnostics, err: json.ParseError([]const json.Raw)) DecodeError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.SyntaxError, error.InvalidUtf8 => refuse(diagnostics, .parse_error, "the batch is not JSON"),
        error.InputLimit, error.DepthLimit, error.ItemLimit, error.LengthLimit, error.AllocationLimit, error.WorkLimit => refuse(diagnostics, .invalid_request, "the batch is past a limit"),
        else => refuse(diagnostics, .invalid_request, "the batch is not an array of messages"),
    };
}

fn refuseMembers(diagnostics: *Diagnostics, err: json.MembersError, bytes: []const u8) DecodeError {
    return switch (err) {
        // JSON, but not an object: a batch, a scalar.
        error.UnexpectedType => refuse(diagnostics, .invalid_request, if (isBatch(bytes)) "a batch, where one message was asked for" else "the message is not an object"),
        error.SyntaxError => refuse(diagnostics, .parse_error, "the message is not JSON"),
        error.InputLimit, error.DepthLimit, error.ItemLimit, error.LengthLimit, error.WorkLimit => refuse(diagnostics, .invalid_request, "the message is past a limit"),
        error.OutOfMemory, error.AllocationLimit => aegis.assert.never("a member's value held to the limits is passed over with nothing allocated"),
    };
}

fn firstByte(bytes: []const u8) u8 {
    for (bytes) |b| switch (b) {
        ' ', '\t', '\r', '\n' => continue,
        else => return b,
    };
    return 0;
}

/// The id `raw` is, for one that lies outside an envelope, as in the params of
/// a cancellation. `raw` must be one JSON value with nothing around it, as
/// `json.Members` gives a member's; anything but a string or an integer is
/// `Invalid`, and so is a string that is not Unicode. One that is points into
/// `raw`, or into `arena` where an escape was undone.
pub fn idFrom(arena: Allocator, raw: []const u8, limits: core.Limits) error{ Invalid, OutOfMemory }!Id {
    if (std.mem.startsWith(u8, raw, "\"")) return .{ .string = try readString(arena, raw, .{ .limits = limits }) };
    return .{ .integer = json.intOf(i64, raw) orelse return error.Invalid };
}

/// A JSON string value, unescaped: a view into `raw` when it has no escape.
fn readString(arena: Allocator, raw: []const u8, options: json.ParseOptions) error{ Invalid, OutOfMemory }![]const u8 {
    if (raw.len < 2 or raw[0] != '"') return error.Invalid;
    const body = raw[1 .. raw.len - 1];
    if (std.mem.findScalar(u8, body, '\\') == null and std.unicode.utf8ValidateSlice(body)) return body;
    return json.parseLeaky([]const u8, arena, raw, options) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Invalid,
    };
}

/// An error object's members, each given at most once.
const failure_members = [_][]const u8{ "code", "message", "data" };

fn readFailure(arena: Allocator, id: ?Id, raw: []const u8, options: DecodeOptions) error{ Invalid, Twice, OutOfMemory }!Failure {
    var seen: [failure_members.len]?[]const u8 = @splat(null);
    var members: json.Members = undefined;
    members.init(raw, .{ .limits = options.limits, .invalid_unicode = options.invalid_unicode });
    while (members.next() catch return error.Invalid) |member| {
        const index = member.which(&failure_members) orelse continue;
        if (seen[index] != null) return error.Twice;
        seen[index] = member.value;
    }
    const raw_code, const raw_message, const data = seen;
    const code = json.intOf(i64, raw_code orelse return error.Invalid) orelse return error.Invalid;
    const message = try readString(arena, raw_message orelse return error.Invalid, reading(options));
    return .{ .id = id, .code = @fromBackingInt(code), .message = message, .data = data };
}

// Writing. Each call writes one whole message and nothing after it: framing (a
// line, an event) is the transport's. `params`, `result` and `data` are written
// as given.

pub const WriteOptions = struct {
    /// `omit` leaves the `jsonrpc` member out, for a peer that does.
    version: enum { write, omit } = .write,
};

/// A request. `params` must be one JSON object or array, or null.
pub fn writeRequest(w: *Writer, request: Request, options: WriteOptions) Writer.Error!void {
    try open(w, options);
    try w.writeAll("\"id\":");
    try request.id.write(w);
    try w.writeByte(',');
    try writeCall(w, request.method, request.params);
}

/// A notification. `params` must be one JSON object or array, or null.
pub fn writeNotification(w: *Writer, notification: Notification, options: WriteOptions) Writer.Error!void {
    try open(w, options);
    try writeCall(w, notification.method, notification.params);
}

/// A successful response. `result` must be one JSON value.
pub fn writeResult(w: *Writer, result: Result, options: WriteOptions) Writer.Error!void {
    try beginResult(w, result.id, options);
    try w.writeAll(result.result);
    try endResult(w);
}

/// An error response. `data` must be one JSON value, or null.
pub fn writeFailure(w: *Writer, failure: Failure, options: WriteOptions) Writer.Error!void {
    try open(w, options);
    try w.writeAll("\"id\":");
    if (failure.id) |id| try id.write(w) else try w.writeAll("null");
    try w.print(",\"error\":{{\"code\":{d},\"message\":", .{@backingInt(failure.code)});
    try writeText(w, failure.message);
    if (failure.data) |data| {
        try w.writeAll(",\"data\":");
        try w.writeAll(data);
    }
    try w.writeAll("}}");
}

/// A successful response up to its result: the caller writes one JSON value,
/// then calls `endResult`.
pub fn beginResult(w: *Writer, id: Id, options: WriteOptions) Writer.Error!void {
    try open(w, options);
    try w.writeAll("\"id\":");
    try id.write(w);
    try w.writeAll(",\"result\":");
}

/// Ends the response `beginResult` began.
pub fn endResult(w: *Writer) Writer.Error!void {
    try w.writeByte('}');
}

/// The brace that opens a message, and its version where `options` write one.
fn open(w: *Writer, options: WriteOptions) Writer.Error!void {
    try w.writeAll(switch (options.version) {
        .write => "{\"jsonrpc\":\"2.0\",",
        .omit => "{",
    });
}

/// The method, the params where there are any, and the closing brace.
fn writeCall(w: *Writer, method: []const u8, params: ?[]const u8) Writer.Error!void {
    try w.writeAll("\"method\":");
    try writeText(w, method);
    if (params) |p| {
        try w.writeAll(",\"params\":");
        try w.writeAll(p);
    }
    try w.writeByte('}');
}

/// `text` as a JSON string. Each byte that is not UTF-8 is written as U+FFFD,
/// so the message stays JSON whatever a caller gives.
fn writeText(w: *Writer, text: []const u8) Writer.Error!void {
    json.writeString(w, text, .replace) catch |err| switch (err) {
        error.WriteFailed => return error.WriteFailed,
        error.InvalidUtf8 => aegis.assert.never("a bad byte is replaced, never refused"),
    };
}
