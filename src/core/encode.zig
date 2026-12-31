//! Specialized semantic emission. Backends meter wire bytes before output.
const std = @import("std");
const aegis = @import("aegis");
const descriptor = @import("descriptor.zig");
const ctx = @import("context.zig");
const model = @import("model.zig");
const scalars = @import("scalars.zig");
const text_form = @import("text_form.zig");
const containers = @import("containers.zig");

pub fn serialize(value: anytype, serializer: anytype, c: *ctx.Context) Errors(@TypeOf(value), @TypeOf(serializer.*))!void {
    comptime descriptor.check(@TypeOf(value), @TypeOf(serializer.*).capabilities, false, .borrowed);
    try emit(.{}, value, serializer, c, null);
}
const Active = struct { address: usize, previous: ?*const Active };
/// An aegis scalar: the integer it holds, or a duration's or size's text.
fn emitScalar(comptime policy: descriptor.Value, value: anytype, out: anytype, c: *ctx.Context, active: ?*const Active) Errors(@TypeOf(value), @TypeOf(out.*))!void {
    const T = @TypeOf(value);
    if (comptime scalars.kind(T) == .text) {
        var buffer: [T.max_text_len]u8 = undefined;
        const text = scalars.text(value, &buffer);
        try c.span(text.len, false);
        try c.chargeWork(text.len);
        return out.text(text, c);
    }
    // The integer it holds is this node.
    c.items -= 1;
    return emit(policy, scalars.integer(value), out, c, active);
}
/// A type that spells itself, as the text its own `format` writes. Never part
/// of `emit`'s frame, which one value inside another repeats.
noinline fn emitSpelled(value: anytype, out: anytype, c: *ctx.Context, comptime key: bool) (ctx.EncodeError || @TypeOf(out.*).Error)!void {
    var made: text_form.Made = .{};
    defer made.deinit(c);
    const text = try made.print(c, value);
    if (key) try c.span(text.len, true);
    try c.chargeWork(text.len);
    if (!checksText(@TypeOf(out.*)) and !std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
    try out.text(text, c);
}
/// Bytes as the text that stands for them, or as they are where the format
/// has bytes. Out of `emit`'s frame, as `emitSpelled` is.
noinline fn emitEncoded(encoding: text_form.Encoding, bytes: []const u8, out: anytype, c: *ctx.Context) (ctx.EncodeError || @TypeOf(out.*).Error)!void {
    try c.span(bytes.len, false);
    try c.chargeWork(bytes.len);
    if (comptime @TypeOf(out.*).capabilities.binary) return out.bytes(bytes, c);
    var made: text_form.Made = .{};
    defer made.deinit(c);
    const text = try made.encode(c, encoding, bytes);
    try c.chargeWork(text.len);
    try out.text(text, c);
}
/// A format that checks text for UTF-8 as it writes it says so: the bytes are
/// then looked at once.
fn checksText(comptime Out: type) bool {
    return @hasDecl(Out, "validates_text") and Out.validates_text;
}
/// Bytes that are not UTF-8, under `.text_or_bytes`: bytes where the format
/// has them, and otherwise the sequence of their byte values.
fn octets(value: []const u8, out: anytype, c: *ctx.Context, active: ?*const Active) Errors([]const u8, @TypeOf(out.*))!void {
    if (comptime @TypeOf(out.*).capabilities.bytes) return out.bytes(value, c);
    try begin(out, c, .sequence, "", value.len);
    defer c.leave();
    for (value) |b| try emit(.{}, b, out, c, active);
    try out.end(c);
}
/// A slice or an array of bytes, as its field says: the text that stands for
/// them, the bytes, or the text they are.
fn emitBytes(comptime policy: descriptor.Value, value: []const u8, out: anytype, c: *ctx.Context, active: ?*const Active) Errors([]const u8, @TypeOf(out.*))!void {
    if (comptime policy.as.encoding()) |encoding| return emitEncoded(encoding, value, out, c);
    try c.span(value.len, false);
    try c.chargeWork(value.len);
    if (policy.as == .bytes) return out.bytes(value, c);
    // A format that checks its text itself is spared a second look.
    const checked = checksText(@TypeOf(out.*)) and policy.as != .text_or_bytes;
    if (checked or std.unicode.utf8ValidateSlice(value)) return out.text(value, c);
    if (policy.as != .text_or_bytes) return error.InvalidUtf8;
    try octets(value, out, c, active);
}
fn emit(comptime policy: descriptor.Value, value: anytype, out: anytype, c: *ctx.Context, active: ?*const Active) Errors(@TypeOf(value), @TypeOf(out.*))!void {
    @setRuntimeSafety(true);
    const T = @TypeOf(value);
    try c.node();
    try c.chargeWork(1);
    if (comptime descriptor.spelled(T, policy.as)) return emitSpelled(value, out, c, false);
    if (comptime containers.map(T) != null) return emitMap(policy, value, out, c, active);
    if (comptime descriptor.has(T, "strandSerialize")) {
        try c.enterHook();
        defer c.leaveHook();
        var access: PolicyAccess(@TypeOf(out.*), policy) = .{ .out = out, .context = c, .active = active };
        try value.strandSerialize(&access);
        if (!access.used) return error.CustomRejected;
        return;
    }
    if (comptime scalars.kind(T) != null) return emitScalar(policy, value, out, c, active);
    switch (@typeInfo(T)) {
        .bool => try out.boolean(value, c),
        .comptime_int => {
            c.items -= 1;
            return emit(policy, @as(std.math.IntFittingRange(value, value), value), out, c, active);
        },
        .comptime_float => {
            c.items -= 1;
            return emit(policy, @as(f64, value), out, c, active);
        },
        .int => try out.integer(value, c),
        .float => {
            if (!@TypeOf(out.*).capabilities.nonfinite_floats and !std.math.isFinite(value)) return error.UnsupportedValue;
            try out.floating(value, c);
        },
        .void => try out.unit(c),
        .null => try out.nullValue(c),
        .@"enum" => switch (value) {
            inline else => |tag| {
                const name = (comptime descriptor.variant(T, @tagName(tag))).name;
                try c.span(name.len, false);
                try c.chargeWork(name.len);
                // A format that spells a name apart from text takes it as one.
                if (comptime @hasDecl(@TypeOf(out.*), "symbol")) try out.symbol(name, c) else try out.text(name, c);
            },
        },
        .optional => return emitOptional(T, policy, value, out, c, active),
        .pointer => |i| switch (i.size) {
            .one => {
                // A string literal is a pointer to an array of bytes, and is
                // the text it spells, as a slice of those bytes is.
                if (comptime @typeInfo(i.child) == .array and @typeInfo(i.child).array.child == u8) {
                    c.items -= 1;
                    return emit(policy, @as([]const u8, value), out, c, active);
                }
                var ancestor = active;
                while (ancestor) |a| : (ancestor = a.previous) {
                    try c.chargeWork(1);
                    if (a.address == @intFromPtr(value)) return error.CycleDetected;
                }
                // No depth, as in a parse: what it points to has a level of its
                // own wherever it holds more, and a cycle has just been refused.
                const frame: Active = .{ .address = @intFromPtr(value), .previous = active };
                c.items -= 1;
                try emit(policy, value.*, out, c, &frame);
            },
            .slice => {
                if (value.len > policy.max_len) return error.LengthLimit;
                if (i.child == u8) return emitBytes(policy, value, out, c, active);
                try begin(out, c, .sequence, "", value.len);
                defer c.leave();
                for (value) |v| try emit(comptime descriptor.item(policy, i.child), v, out, c, active);
                try out.end(c);
            },
            else => unreachable,
        },
        inline .array, .vector => |i| {
            const values: [i.len]i.child = value;
            if (i.len > policy.max_len) return error.LengthLimit;
            if (comptime i.child == u8 and policy.as != .normal) return emitBytes(policy, &values, out, c, active);
            try begin(out, c, .tuple, "", i.len);
            defer c.leave();
            for (values) |v| try emit(comptime descriptor.item(policy, i.child), v, out, c, active);
            try out.end(c);
        },
        .@"struct" => return emitStruct(T, value, out, c, active),
        .@"union" => switch (value) {
            inline else => |v, tag| {
                const opt = comptime descriptor.options(T);
                if (@hasField(@TypeOf(opt), "tag")) return tagged(T, value, out, c, active);
                if (comptime descriptor.untagged(T)) {
                    c.items -= 1;
                    return emit(.{}, v, out, c, active);
                }
                try begin(out, c, .variant, (comptime descriptor.variant(T, @tagName(tag))).name, 1);
                defer c.leave();
                try emit(.{}, v, out, c, active);
                try out.end(c);
            },
        },
        else => @compileError("unsupported core encode type"),
    }
}
/// A struct's members, a record's keyed and a tuple's in order.
fn emitStruct(comptime T: type, value: T, out: anytype, c: *ctx.Context, active: ?*const Active) Errors(T, @TypeOf(out.*))!void {
    const Backend = @TypeOf(out.*);
    // A comptime field is part of the value as any other is: an
    // anonymous literal's constants are written as its members.
    const count = try memberCount(Backend, T, value, true, c);
    if (comptime separatesContent(Backend)) out.holdsContent(try recordContent(Backend, T, value, c));
    try begin(out, c, if (@typeInfo(T).@"struct".is_tuple) .tuple else comptime recordKind(T), @typeName(T), count);
    defer c.leave();
    try emitMembers(T, value, true, &.{}, out, c, active);
    try out.end(c);
}
/// How a record of `T` begins: as a map where some of its names are not known
/// when it is compiled, so that a format takes its keys as it takes a map's.
fn recordKind(comptime T: type) model.Kind {
    return if (descriptor.Members(T).keeper == null) .record else .map;
}
/// How many members of a record are written, those it keeps among them;
/// `constants`: its comptime fields too.
fn memberCount(comptime Out: type, comptime T: type, value: T, comptime constants: bool, c: *ctx.Context) ctx.EncodeError!usize {
    const members = comptime descriptor.Members(T);
    var n: usize = 0;
    inline for (members.list) |m| {
        if (m.constant and !constants) continue;
        if (!try omit(Out, m.Owner, m.name, m.held(value), c)) n += 1;
    }
    if (comptime members.keeper) |m| {
        if (comptime @hasDecl(Out, "columns") and Out.columns) @compileError(@typeName(T) ++ "." ++ m.name ++ ": this format's columns are the row type's fields, so what a flattened map keeps has none to be written in");
        const kept = @field(m.held(value), m.name);
        const len: usize = if (comptime containers.map(m.Type()) != null) kept.count() else kept.items.len;
        if (len > (comptime m.policy()).max_len) return error.LengthLimit;
        n += len;
    }
    return n;
}
/// A record's members, or a tuple's items: what `memberCount` counted. `taken`
/// are names the record has beside its fields', a union's tag.
fn emitMembers(comptime T: type, value: T, comptime constants: bool, comptime taken: []const []const u8, out: anytype, c: *ctx.Context, active: ?*const Active) Errors(T, @TypeOf(out.*))!void {
    const members = comptime descriptor.Members(T);
    inline for (members.flattened) |m| try descriptor.validate(m.Owner, m.name, @field(m.held(value), m.name));
    inline for (members.list) |m| {
        if (m.constant and !constants) continue;
        const owner = m.held(value);
        if (!try omit(@TypeOf(out.*), m.Owner, m.name, owner, c)) {
            if (!@typeInfo(T).@"struct".is_tuple) try memberName(T, (comptime m.policy()).name, out, c);
            try emitField(m.Owner, m.name, owner, out, c, active);
        }
    }
    if (comptime members.keeper == null) return;
    const m = comptime members.keeper.?;
    const kept = @field(m.held(value), m.name);
    const each = comptime descriptor.item(m.policy().value(), descriptor.Kept(m.Type()));
    if (comptime containers.map(m.Type()) != null) {
        var entries = kept.iterator();
        while (entries.next()) |entry| {
            try unnamed(T, taken, entry.key_ptr.*, c);
            try emitKey(entry.key_ptr.*, out, c, active);
            try emit(each, entry.value_ptr.*, out, c, active);
        }
    } else for (kept.items) |entry| {
        try unnamed(T, taken, entry.key, c);
        try emitKey(entry.key, out, c, active);
        try emit(each, entry.value, out, c, active);
    }
}
/// A member's key, whose name the type knows when it is compiled.
fn memberName(comptime T: type, comptime name: []const u8, out: anytype, c: *ctx.Context) (ctx.EncodeError || @TypeOf(out.*).Error)!void {
    if (comptime recordKind(T) == .map) return textKey(name, out, c);
    try c.node();
    try c.span(name.len, true);
    try c.chargeWork(name.len);
    try keyed(name, out, c);
}
/// Refuses a kept member whose name a field of its record has, written or not:
/// read back it would be the field's.
fn unnamed(comptime T: type, comptime taken: []const []const u8, name: []const u8, c: *ctx.Context) error{ WorkLimit, DuplicateField }!void {
    try c.chargeWork(name.len + 1);
    inline for (taken) |other| if (std.mem.eql(u8, name, other)) return error.DuplicateField;
    inline for (comptime descriptor.Members(T).list) |m| {
        const f = comptime m.policy();
        if (std.mem.eql(u8, name, f.name)) return error.DuplicateField;
        inline for (f.aliases) |alias| if (std.mem.eql(u8, name, alias)) return error.DuplicateField;
    }
}
/// A field's name, which the type knows when it is compiled: a format that
/// can spell it then takes it as a constant.
fn keyed(comptime name: []const u8, out: anytype, c: *ctx.Context) (ctx.EncodeError || @TypeOf(out.*).Error)!void {
    if (comptime @hasDecl(@TypeOf(out.*), "field")) try out.field(name, c) else try out.key(name, c);
}
/// Whether a format keeps the text in a record or map apart from its other
/// members, under the key `content_key`: it is told by `holdsContent`, before
/// each one begins, whether it has any, since text later on bears on how the
/// members before it are laid out.
fn separatesContent(comptime Out: type) bool {
    return @hasDecl(Out, "content_key");
}
/// Whether a record's members, as they are written, have a format's text.
fn recordContent(comptime Out: type, comptime T: type, value: T, c: *ctx.Context) ctx.EncodeError!bool {
    if (comptime @typeInfo(T).@"struct".is_tuple) return false;
    const members = comptime descriptor.Members(T);
    inline for (members.list) |m| {
        if (comptime std.mem.eql(u8, m.policy().name, Out.content_key)) return !try omit(Out, m.Owner, m.name, m.held(value), c);
    }
    if (comptime members.keeper == null) return false;
    const m = comptime members.keeper.?;
    const kept = @field(m.held(value), m.name);
    return if (comptime containers.map(m.Type()) != null) mapContent(Out, kept) else pairsContent(Out, kept.items);
}
/// Whether a map's keys have a format's text, taken as so where a key is
/// spelled by its own type and is not known before it is written.
fn pairsContent(comptime Out: type, values: anytype) bool {
    if (comptime !descriptor.isBytes(@TypeOf(values[0].key))) return true;
    return for (values) |v| {
        if (std.mem.eql(u8, v.key, Out.content_key)) break true;
    } else false;
}
/// `pairsContent` for one of std's maps.
fn mapContent(comptime Out: type, value: anytype) bool {
    if (comptime !descriptor.isBytes(containers.map(@TypeOf(value)).?.Key)) return true;
    var entries = value.iterator();
    return while (entries.next()) |entry| {
        if (std.mem.eql(u8, entry.key_ptr.*, Out.content_key)) break true;
    } else false;
}
/// One of std's maps, its entries in the order it has them.
fn emitMap(comptime policy: descriptor.Value, value: anytype, out: anytype, c: *ctx.Context, active: ?*const Active) Errors(@TypeOf(value), @TypeOf(out.*))!void {
    const n: usize = value.count();
    if (n > policy.max_len) return error.LengthLimit;
    if (comptime separatesContent(@TypeOf(out.*))) out.holdsContent(mapContent(@TypeOf(out.*), value));
    try begin(out, c, .map, "", n);
    defer c.leave();
    var entries = value.iterator();
    while (entries.next()) |entry| {
        try emitKey(entry.key_ptr.*, out, c, active);
        try emit(comptime descriptor.item(policy, @TypeOf(entry.value_ptr.*)), entry.value_ptr.*, out, c, active);
    }
    try out.end(c);
}
/// A map's key: as its type has it, or, where every key is text, as the text
/// the type has, an enum's name or an integer's digits.
fn emitKey(key: anytype, out: anytype, c: *ctx.Context, active: ?*const Active) Errors(@TypeOf(key), @TypeOf(out.*))!void {
    const K = @TypeOf(key);
    if (comptime descriptor.isBytes(K)) try c.span(key.len, true);
    if (comptime descriptor.has(K, "strand_bytes")) try c.span(key.value.len, true);
    if (comptime descriptor.spelled(K, .normal)) {
        try c.node();
        try c.chargeWork(1);
        return emitSpelled(key, out, c, true);
    }
    // A key with a serializer of its own says itself what text it is.
    if (comptime @TypeOf(out.*).capabilities.map_keys != .text_only or descriptor.isBytes(K) or scalars.kind(K) == .text or descriptor.has(K, "strandSerialize")) return emit(.{}, key, out, c, active);
    if (comptime scalars.kind(K) != null) return emitKey(scalars.integer(key), out, c, active);
    if (comptime @typeInfo(K) == .@"enum") return switch (key) {
        inline else => |tag| textKey((comptime descriptor.variant(K, @tagName(tag))).name, out, c),
    };
    return integerKey(@typeInfo(K).int, key, out, c);
}
/// An integer's decimal digits as a key.
fn integerKey(comptime int: std.lang.Type.Int, key: @Int(int.signedness, int.bits), out: anytype, c: *ctx.Context) (ctx.EncodeError || @TypeOf(out.*).Error)!void {
    // A decimal digit is more than three bits: its digits, one more, and a sign.
    var buffer: [(int.bits / 3) + 2]u8 = undefined;
    const text = std.mem.print(&buffer, "{d}", .{key}) catch aegis.assert.never("the buffer holds the longest of its type");
    return textKey(text, out, c);
}
fn textKey(text: []const u8, out: anytype, c: *ctx.Context) (ctx.EncodeError || @TypeOf(out.*).Error)!void {
    try c.node();
    try c.span(text.len, true);
    try c.chargeWork(text.len + 1);
    try out.text(text, c);
}
fn begin(out: anytype, c: *ctx.Context, kind: model.Kind, name: []const u8, n: usize) (ctx.EncodeError || @TypeOf(out.*).Error)!void {
    try c.enter();
    errdefer c.leave();
    try c.count(n);
    try out.begin(kind, name, n, c);
}
/// Whether a field is left out of its record. In a format whose record has a
/// place for every field (`columns`) leaving one out names nothing: the place
/// is still there, empty, and reads back as an empty value and not as a member
/// that was not given. So a value goes in its place, whatever its type would
/// leave out where members are named.
fn omit(comptime Out: type, comptime T: type, comptime name: []const u8, value: T, c: *ctx.Context) ctx.EncodeError!bool {
    const policy = comptime descriptor.field(T, name);
    if (policy.skip_encode) return true;
    if (comptime @hasDecl(Out, "columns") and Out.columns) return false;
    const declared = comptime descriptor.fieldOptions(T, name);
    // A tuple keeps its positions, a null in it included.
    if (c.omit_nulls and comptime !@typeInfo(T).@"struct".is_tuple and @typeInfo(@FieldType(T, name)) == .optional and !@hasField(@TypeOf(declared), "codec")) {
        if (@field(value, name) == null) return true;
    }
    if (@hasField(@TypeOf(declared), "omit_if")) return declared.omit_if(@field(value, name));
    return switch (policy.omit) {
        .never => false,
        .null_value => if (@typeInfo(@FieldType(T, name)) == .optional) @field(value, name) == null else @compileError("omit.null_value requires an optional"),
        .default_value => blk: {
            const expected = comptime descriptor.default(T, name) orelse @compileError("omit.default_value requires a default");
            break :blk if (@hasField(@TypeOf(declared), "equal")) declared.equal(@field(value, name), expected) else try equal(@FieldType(T, name), @field(value, name), expected, 0, c);
        },
    };
}

/// Custom codecs emit one surrogate value through the same checked kernel.
pub fn Access(comptime Backend: type) type {
    return PolicyAccess(Backend, .{});
}
fn PolicyAccess(comptime Backend: type, comptime policy: descriptor.Value) type {
    return struct {
        out: *Backend,
        context: *ctx.Context,
        active: ?*const Active,
        used: bool = false,
        pub const Error = ctx.EncodeError || Backend.Error;
        /// The format being written, as the decoding access names it.
        pub const Format = Backend.Format;
        const Self = @This();
        pub fn named(self: *Self, value: anytype, kind: model.Kind, name: []const u8) Errors(@TypeOf(value), Backend)!void {
            if (self.used) return error.CustomRejected;
            self.used = true;
            try self.context.span(name.len, false);
            try begin(self.out, self.context, kind, name, 1);
            defer self.context.leave();
            try emit(policy, value, self.out, self.context, self.active);
            try self.out.end(self.context);
        }
        pub fn namedUnit(self: *Self, name: []const u8) Error!void {
            if (self.used) return error.CustomRejected;
            self.used = true;
            try self.context.span(name.len, false);
            try begin(self.out, self.context, .named_unit, name, 0);
            defer self.context.leave();
            try self.out.end(self.context);
        }
        pub fn namedTuple(self: *Self, value: anytype, name: []const u8) Errors(@TypeOf(value), Backend)!void {
            const T = @TypeOf(value);
            if (self.used) return error.CustomRejected;
            self.used = true;
            try self.context.span(name.len, false);
            switch (@typeInfo(T)) {
                .@"struct" => |i| {
                    if (!i.is_tuple) @compileError("named tuple requires a tuple shape");
                    var count: usize = 0;
                    inline for (i.field_attrs) |attrs| if (!attrs.@"comptime") {
                        count += 1;
                    };
                    if (count > policy.max_len) return error.LengthLimit;
                    try begin(self.out, self.context, .named_tuple, name, count);
                    defer self.context.leave();
                    inline for (i.field_names, i.field_attrs) |field_name, attrs| if (!attrs.@"comptime") {
                        try emit(.{}, @field(value, field_name), self.out, self.context, self.active);
                    };
                },
                inline .array, .vector => |i| {
                    if (i.len > policy.max_len) return error.LengthLimit;
                    try begin(self.out, self.context, .named_tuple, name, i.len);
                    defer self.context.leave();
                    const lanes: [i.len]i.child = value;
                    for (lanes) |v| try emit(.{}, v, self.out, self.context, self.active);
                },
                else => @compileError("named tuple requires a fixed tuple shape"),
            }
            try self.out.end(self.context);
        }
        pub fn bytes(self: *Self, value: []const u8) Error!void {
            if (!Backend.capabilities.bytes) return error.UnsupportedValue;
            if (self.used) return error.CustomRejected;
            self.used = true;
            if (value.len > policy.max_len) return error.LengthLimit;
            try self.context.span(value.len, false);
            try self.context.chargeWork(value.len);
            try self.out.bytes(value, self.context);
        }
        pub fn scalar(self: *Self, value: u21) Error!void {
            if (self.used) return error.CustomRejected;
            self.used = true;
            if (!std.unicode.utf8ValidCodepoint(value)) return error.InvalidUtf8;
            try self.out.scalar(value, self.context);
        }
        pub fn writeSequence(self: *Self, values: anytype) Errors(@TypeOf(values[0]), Backend)!void {
            const each = comptime descriptor.item(policy, @TypeOf(values[0]));
            comptime descriptor.checkAs(@TypeOf(values[0]), each.as, Backend.capabilities, false, .borrowed);
            if (self.used) return error.CustomRejected;
            self.used = true;
            if (values.len > policy.max_len) return error.LengthLimit;
            try begin(self.out, self.context, .sequence, "", values.len);
            defer self.context.leave();
            for (values) |v| try emit(each, v, self.out, self.context, self.active);
            try self.out.end(self.context);
        }
        /// A tag on the value written next, by the same access: for a format
        /// with tags (`Backend.tag`), which any other refuses when it is compiled.
        pub fn tag(self: *Self, number: u64) Error!void {
            if (comptime !@hasDecl(Backend, "tag")) @compileError("this format has no tags");
            if (self.used) return error.CustomRejected;
            try self.out.tag(number, self.context);
        }
        /// A tag that is text, on the value written next, as `tag` is one that
        /// is a number (`Backend.tagText`).
        pub fn tagText(self: *Self, text: []const u8) Error!void {
            if (comptime !@hasDecl(Backend, "tagText")) @compileError("this format has no tags of text");
            if (self.used) return error.CustomRejected;
            try self.context.span(text.len, false);
            try self.context.chargeWork(text.len);
            if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
            try self.out.tagText(text, self.context);
        }
        /// A format's simple value (`Backend.simple`).
        pub fn simple(self: *Self, value: u8) Error!void {
            if (comptime !@hasDecl(Backend, "simple")) @compileError("this format has no simple values");
            if (self.used) return error.CustomRejected;
            self.used = true;
            try self.out.simple(value, self.context);
        }
        pub fn chargeWork(self: *Self, n: usize) error{WorkLimit}!void {
            return self.context.chargeWork(n);
        }
        pub fn reject(self: *Self, code: u32) error{CustomRejected} {
            return self.context.reject(code);
        }
        pub fn writePairs(self: *Self, values: anytype) (Errors(@TypeOf(values[0].key), Backend) || Errors(@TypeOf(values[0].value), Backend))!void {
            comptime descriptor.check(@TypeOf(values[0].key), Backend.capabilities, false, .borrowed);
            comptime descriptor.checkAs(@TypeOf(values[0].value), policy.as, Backend.capabilities, false, .borrowed);
            if (self.used) return error.CustomRejected;
            self.used = true;
            if (values.len > policy.max_len) return error.LengthLimit;
            if (comptime separatesContent(Backend)) self.out.holdsContent(pairsContent(Backend, values));
            try begin(self.out, self.context, .map, "", values.len);
            defer self.context.leave();
            for (values) |v| {
                try emitKey(v.key, self.out, self.context, self.active);
                try emit(comptime descriptor.item(policy, @TypeOf(v.value)), v.value, self.out, self.context, self.active);
            }
            try self.out.end(self.context);
        }
        /// `raw` of one scalar's spelling, held to the limits whatever
        /// `Acceptance.raw` says: a number read as a value is held to them.
        pub fn lexeme(self: *Self, comptime Brand: type, payload: []const u8) (ctx.EncodeError || Backend.Error)!void {
            const check = self.context.acceptance.raw;
            self.context.acceptance.raw = .strict;
            defer self.context.acceptance.raw = check;
            return self.raw(Brand, payload);
        }
        pub fn raw(self: *Self, comptime Brand: type, payload: []const u8) (ctx.EncodeError || Backend.Error)!void {
            if (Backend.Format != Brand) @compileError("raw format brand does not match the backend");
            if (self.used) return error.CustomRejected;
            self.used = true;
            if (Backend.canonical) return error.UnsupportedValue;
            if (payload.len > policy.max_len) return error.LengthLimit;
            self.context.items -= 1;
            try self.out.validateRaw(payload, self.context);
            try self.out.raw(payload, self.context);
        }
        pub fn write(self: *Self, value: anytype) Errors(@TypeOf(value), Backend)!void {
            comptime descriptor.checkAs(@TypeOf(value), policy.as, Backend.capabilities, false, .borrowed);
            if (self.used) return error.CustomRejected;
            self.used = true;
            self.context.items -= 1;
            try emit(policy, value, self.out, self.context, self.active);
        }
    };
}

fn Errors(comptime T: type, comptime Backend: type) type {
    @setEvalBranchQuota(descriptor.walk_quota);
    comptime {
        var met: []const type = &.{};
        return ctx.EncodeError || Backend.Error || HookErrors(T, Backend, &met);
    }
}
fn HookErrors(comptime T: type, comptime Backend: type, comptime met: *[]const type) type {
    if (!descriptor.isFirst(T, met)) return error{};
    if (descriptor.has(T, "strandSerialize")) {
        const result = @TypeOf(@as(T, undefined).strandSerialize(@as(*Access(Backend), undefined)));
        const errors = @typeInfo(result).error_union.error_set;
        if (@typeInfo(errors).error_set.error_names == null) @compileError("data codecs require a named error set");
        return errors;
    }
    if (descriptor.spelled(T, .normal)) return error{};
    if (containers.map(T)) |m| return HookErrors(m.Key, Backend, met) || HookErrors(m.Value, Backend, met);
    return switch (@typeInfo(T)) {
        inline .pointer, .optional, .array, .vector => |i| HookErrors(i.child, Backend, met),
        inline .@"struct", .@"union" => |i| blk: {
            var Set: type = error{};
            for (i.field_types, i.field_names) |F, name| {
                const opt = descriptor.fieldOptions(T, name);
                if (@hasField(@TypeOf(opt), "codec") and @hasDecl(opt.codec, "encode")) Set = Set || @typeInfo(@TypeOf(opt.codec.encode(@as(F, undefined), @as(*Access(Backend), undefined)))).error_union.error_set else Set = Set || HookErrors(F, Backend, met);
            }
            if (@typeInfo(Set).error_set.error_names == null) @compileError("field codecs require named errors");
            break :blk Set;
        },
        else => error{},
    };
}

/// The pointers and lists a comparison goes under when the limits allow fewer.
const compared_depth = (ctx.Limits{}).depth;

/// Structural default equality never compares padding or pointer addresses.
/// `depth` counts the pointers and lists it is under, which a cycle goes
/// through. Nothing is written here, so a limit on the depth of the output
/// below the ordinary one does not end it.
fn equal(comptime T: type, a: T, b: T, depth: usize, c: *ctx.Context) ctx.EncodeError!bool {
    try c.chargeWork(1);
    if ((@typeInfo(T) == .pointer or comptime containers.map(T) != null) and depth >= @max(c.limits.depth, compared_depth)) return error.DepthLimit;
    if (comptime containers.map(T)) |m| {
        if (a.count() != b.count()) return false;
        var entries = a.iterator();
        while (entries.next()) |entry| {
            try c.chargeWork(containers.size(entry.key_ptr.*));
            const other = containers.get(T, b, entry.key_ptr.*) orelse return false;
            if (!try equal(m.Value, entry.value_ptr.*, other, depth + 1, c)) return false;
        }
        return true;
    }
    return switch (@typeInfo(T)) {
        .pointer => |i| switch (i.size) {
            .one => try equal(i.child, a.*, b.*, depth + 1, c),
            .slice => blk: {
                if (a.len != b.len) break :blk false;
                for (a, b) |x, y| if (!try equal(i.child, x, y, depth + 1, c)) break :blk false;
                break :blk true;
            },
            else => unreachable,
        },
        .optional => |i| if (a) |x| if (b) |y| try equal(i.child, x, y, depth, c) else false else b == null,
        .@"struct" => |i| blk: {
            inline for (i.field_names, i.field_types) |name, F| if (!try equal(F, @field(a, name), @field(b, name), depth, c)) break :blk false;
            break :blk true;
        },
        .array, .vector => |i| blk: {
            for (0..i.len) |index| if (!try equal(i.child, a[index], b[index], depth, c)) break :blk false;
            break :blk true;
        },
        .@"union" => blk: {
            if (std.meta.activeTag(a) != std.meta.activeTag(b)) break :blk false;
            break :blk switch (a) {
                inline else => |v, tag| try equal(@TypeOf(v), v, @field(b, @tagName(tag)), depth, c),
            };
        },
        .void, .null => true,
        else => a == b,
    };
}

fn tagged(comptime T: type, value: T, out: anytype, c: *ctx.Context, active: ?*const Active) Errors(T, @TypeOf(out.*))!void {
    const opt = comptime descriptor.options(T);
    switch (value) {
        inline else => |v, tag| {
            const F = @TypeOf(v);
            // The arm a name no other arm has is read as holds the whole
            // record, tag and all, and is written back as that record.
            if (comptime @hasField(@TypeOf(opt), "other") and !@hasField(@TypeOf(opt), "content") and F != void and std.mem.eql(u8, @tagName(tag), opt.other)) {
                c.items -= 1;
                return emit(.{}, v, out, c, active);
            }
            const beside = comptime !@hasField(@TypeOf(opt), "content") and F != void;
            const count = if (beside) 1 + try memberCount(@TypeOf(out.*), F, v, false, c) else if (F == void and !@hasField(@TypeOf(opt), "content")) 1 else 2;
            if (comptime separatesContent(@TypeOf(out.*))) {
                const key = @TypeOf(out.*).content_key;
                const has_content = @hasField(@TypeOf(opt), "content");
                const named = comptime std.mem.eql(u8, opt.tag, key) or (has_content and std.mem.eql(u8, opt.content, key));
                out.holdsContent(named or (beside and try recordContent(@TypeOf(out.*), F, v, c)));
            }
            try begin(out, c, if (beside) comptime recordKind(F) else .record, @typeName(T), count);
            defer c.leave();
            if (beside) try memberName(F, opt.tag, out, c) else {
                try c.node();
                try c.span(opt.tag.len, true);
                try keyed(opt.tag, out, c);
            }
            const wire_tag = (comptime descriptor.variant(T, @tagName(tag))).name;
            try c.node();
            try c.span(wire_tag.len, false);
            try out.text(wire_tag, c);
            if (@hasField(@TypeOf(opt), "content")) {
                try c.node();
                try c.span(opt.content.len, true);
                try keyed(opt.content, out, c);
                try emit(.{}, v, out, c, active);
            } else if (F != void) try emitMembers(F, v, false, &.{opt.tag}, out, c, active);
            try out.end(c);
        },
    }
}

fn emitField(comptime T: type, comptime name: []const u8, value: T, out: anytype, c: *ctx.Context, active: ?*const Active) Errors(T, @TypeOf(out.*))!void {
    try descriptor.validate(T, name, @field(value, name));
    const declared = comptime descriptor.fieldOptions(T, name);
    if (@hasField(@TypeOf(declared), "codec")) {
        try c.node();
        var access: PolicyAccess(@TypeOf(out.*), descriptor.field(T, name).value()) = .{ .out = out, .context = c, .active = active };
        try declared.codec.encode(@field(value, name), &access);
        if (!access.used) return error.CustomRejected;
    } else try emit(comptime descriptor.field(T, name).value(), @field(value, name), out, c, active);
}

fn emitOptional(comptime T: type, comptime policy: descriptor.Value, value: T, out: anytype, c: *ctx.Context, active: ?*const Active) Errors(T, @TypeOf(out.*))!void {
    if (value) |v| {
        if (@TypeOf(out.*).capabilities.nested_optional) {
            try begin(out, c, .some, "", 1);
            defer c.leave();
            try emit(policy, v, out, c, active);
            try out.end(c);
        } else {
            c.items -= 1;
            try emit(policy, v, out, c, active);
        }
    } else try out.nullValue(c);
}
