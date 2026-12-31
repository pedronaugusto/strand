//! Compile-time type policy; inspection itself never instantiates a codec.
const std = @import("std");
const context = @import("context.zig");
const scalars = @import("scalars.zig");
const text_form = @import("text_form.zig");
const containers = @import("containers.zig");
pub const Support = enum { supported, conditional, unsupported };
pub const MapKeys = enum { text_only, scalar, any };
pub const Capabilities = struct {
    map_keys: MapKeys = .any,
    variant_record: bool = false,
    unicode_scalar: bool = true,
    named_shapes: bool = true,
    nonfinite_floats: bool = true,
    bytes: bool = true,
    null_value: bool = true,
    nested_optional: bool = false,
    scalar_roots: bool = true,
    borrowed: bool = true,
    indefinite_containers: bool = true,
    max_integer_bits: usize = 128,
    max_float_bits: usize = 128,
    /// The format validates every text event as UTF-8 before handing it over,
    /// so mapping does not look at the bytes a second time.
    utf8_text: bool = false,
    /// A member of a sequence is one key for each item, wherever they stand
    /// (XML's elements of one name), so a key that comes again is more of it.
    /// Its decoder says with `gathered` whether a replay read a member so.
    repeated_members: bool = false,
    /// A value of the format's own that has a text (TOML's dates) comes as a
    /// `tag` naming its kind and then that text, which a type that spells
    /// itself is read from as it is from a string.
    tagged_text: bool = false,
    /// Bytes have a type of their own on the wire, so a string of text and one
    /// of bytes are told apart by what is read. A field spelled in base64 or
    /// hexadecimal is then written as its bytes and read from either.
    binary: bool = false,
};
pub const schema_capabilities: Capabilities = .{ .nested_optional = true, .max_integer_bits = std.math.maxInt(usize), .max_float_bits = std.math.maxInt(usize) };
pub const Description = struct {
    support: Support = .supported,
    encode: bool = true,
    decode: bool = true,
    path: []const u8 = "",
    reason: []const u8 = "",
};
pub const Rename = enum { snake_case, camel_case, PascalCase, kebab_case, SCREAMING_SNAKE_CASE };
/// How a value is spelled, where not as its type has it (`normal`). It goes
/// through an optional or a pointer to what they hold, and to the elements of
/// a list and the values of a map.
///
/// Bytes are spelled as text, as bytes, or `text_or_bytes`: text when they are
/// UTF-8 and otherwise bytes (in a format with no bytes, JSON's among them, the
/// sequence of their byte values, as std.json spells them), read in any of
/// these forms. For names an operating system gives, which are usually text
/// and need not be.
///
/// Bytes are also spelled as text that stands for them (RFC 4648): `base64`,
/// written with its padding, `base64url`, written without, or `hex`, written
/// in lower case. Padding is read there or not and hexadecimal in either case.
/// CBOR and MessagePack, which have bytes, write those, and read either.
///
/// Any other type is spelled as `text` where it has a `parse(text)` and a
/// `format(self, writer)` of its own, by these: a date, a version, a UUID. One
/// that declares `text_form` is so spelled wherever it stands.
pub const Representation = enum {
    normal,
    text,
    bytes,
    text_or_bytes,
    base64,
    base64url,
    hex,
    /// Whether bytes so spelled must be UTF-8.
    pub fn utf8(r: Representation) bool {
        return r == .normal or r == .text;
    }
    /// The text that stands for bytes so spelled, or null.
    pub fn encoding(r: Representation) ?text_form.Encoding {
        return switch (r) {
            .base64 => .base64,
            .base64url => .base64url,
            .hex => .hex,
            .normal, .text, .bytes, .text_or_bytes => null,
        };
    }
};
pub const Omit = enum { never, null_value, default_value };
pub const Duplicates = context.Duplicates;
pub const Unknown = enum { ignore, reject };
/// A field's policy: its key (its name and aliases), what its record does
/// with it (when it is omitted, skipped), and how its value is read and
/// written (`value`).
pub const Field = struct {
    name: []const u8 = "",
    aliases: []const []const u8 = &.{},
    borrow: context.Borrow = .prefer,
    as: Representation = .normal,
    omit: Omit = .never,
    exact: bool = false,
    skip_encode: bool = false,
    skip_decode: bool = false,
    max_len: usize = std.math.maxInt(usize),
    /// The field has no key: a record's members stand among its parent's, and
    /// a map keyed by `[]const u8` keeps the members no field names.
    flatten: bool = false,

    /// The policy of the field's value, without its key or its record's part.
    pub fn value(comptime f: Field) Value {
        return .{ .borrow = f.borrow, .as = f.as, .exact = f.exact, .max_len = f.max_len };
    }
};

/// How a value is read and written, all a value's code is generic over: the
/// fields of one type under one value policy share one reading and one
/// writing, where a policy that named the field compiled them again for each
/// (a hundred `u8` fields, a hundred readers of `u8`).
pub const Value = struct {
    borrow: context.Borrow = .prefer,
    as: Representation = .normal,
    exact: bool = false,
    max_len: usize = std.math.maxInt(usize),
};

/// The policy each `E` of a list, or value of a map, is read and written
/// under: spelled as the whole says (`as`), and otherwise as its type has it.
/// Bytes are spelled whole, so where they are a list each is a number.
pub fn item(comptime policy: Value, comptime E: type) Value {
    return .{ .as = within(E, policy.as) };
}

/// Whether `T` is read and written by its own `parse` and `format`: its place
/// says `as.text`, or says nothing and the type declares a `text_form` and no
/// codec, which would say more. An aegis scalar has a spelling already.
///
/// `text_form` is a literal a type gives without importing anything for it:
/// `.max_len`, the longest text its `parse` is handed, and, if any,
/// `.schema_format`, the JSON Schema `format` every text it writes is of.
pub fn spelled(comptime T: type, comptime as: Representation) bool {
    if (as != .text and !(as == .normal and has(T, "text_form") and !has(T, "strandSerialize") and !has(T, "strandDeserialize"))) return false;
    return scalars.kind(T) == null and (text_form.parses(T) or text_form.formats(T));
}
/// The longest text a type that spells itself is parsed from.
pub fn textMax(comptime T: type) usize {
    return if (has(T, "text_form")) T.text_form.max_len else std.math.maxInt(usize);
}
/// Why a type's `text_form` is none, or null where it is one or there is none.
fn textFormIssue(comptime T: type) ?[]const u8 {
    if (!has(T, "text_form") or scalars.kind(T) != null) return null;
    const form = T.text_form;
    if (@typeInfo(@TypeOf(form)) != .@"struct" or !@hasField(@TypeOf(form), "max_len")) return "`text_form` is a struct with a `max_len`";
    for (@typeInfo(@TypeOf(form)).@"struct".field_names) |name| {
        if (!listed(&.{ "max_len", "schema_format" }, name)) return unknownOption(name, "`text_form`", &.{ "max_len", "schema_format" });
    }
    if (@hasField(@TypeOf(form), "schema_format") and !isText(@TypeOf(form.schema_format))) return "`text_form.schema_format` must be text";
    if (!text_form.parses(T) and !text_form.formats(T)) return "`text_form` needs the type's own `parse(text: []const u8)` and `format(self, writer: *std.Io.Writer)`";
    return null;
}
/// Why `T` cannot be spelled `as` its place says, or null: what a list, an
/// optional or a pointer holds is asked for itself, and a type with a codec of
/// its own is handed the policy to do with as it does.
fn spellingIssue(comptime T: type, comptime as: Representation) ?[]const u8 {
    if (as == .normal or spelled(T, as) or containers.map(T) != null) return null;
    if (scalars.kind(T)) |k| return if (k == .text and as == .text) null else "`as` does not spell an aegis scalar, which has a spelling of its own";
    if (as.encoding() != null and has(T, "strand_bytes")) return "`core.Bytes` is always bytes: spell a `[]const u8`";
    if (has(T, "strandSerialize") or has(T, "strandDeserialize")) return null;
    return switch (@typeInfo(T)) {
        .optional, .pointer, .array, .vector => null,
        .@"enum" => if (as == .text) null else "an enum is its name, which is text",
        else => if (as == .text) "`as.text` needs bytes, or a type with `parse(text: []const u8)` returning it or an error and `format(self, writer: *std.Io.Writer)`" else "`as." ++ @tagName(as) ++ "` spells bytes",
    };
}
/// What a type that spells itself is: read where it parses, written where it formats.
fn describeSpelled(comptime T: type, comptime path: []const u8) Description {
    if (has(T, "deinit") or containsResource(T)) return rejected(path, "resource owner requires an explicit data codec");
    if (!text_form.formats(T)) return .{ .support = .conditional, .encode = false, .path = path, .reason = "its type has a `parse` and no `format(self, writer: *std.Io.Writer)`" };
    if (!text_form.parses(T)) return .{ .support = .conditional, .decode = false, .path = path, .reason = "its type has a `format` and no `parse(text: []const u8)` returning it or an error" };
    return .{};
}
/// What the elements of a list spelled `as` are spelled as.
fn within(comptime E: type, comptime as: Representation) Representation {
    return if (E == u8) .normal else as;
}

pub fn has(comptime T: type, comptime name: []const u8) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => @hasDecl(T, name),
        else => false,
    };
}
/// What `T` declares about how it is mapped: its `strand` declaration.
pub fn options(comptime T: type) if (has(T, "strand")) @TypeOf(T.strand) else @TypeOf(.{}) {
    return if (comptime has(T, "strand")) T.strand else .{};
}
pub fn field(comptime T: type, comptime name: []const u8) Field {
    const opt = options(T);
    var f: Field = .{ .name = name };
    if (@hasField(@TypeOf(opt), "rename_all")) f.name = rename(name, opt.rename_all);
    if (@hasField(@TypeOf(opt), "fields") and @hasField(@TypeOf(opt.fields), name)) {
        const declared = @field(opt.fields, name);
        inline for (@typeInfo(@TypeOf(declared)).@"struct".field_names) |option| {
            if (@hasField(Field, option)) @field(f, option) = @field(declared, option);
        }
    }
    return f;
}
/// The names a struct's members are written under, in order, leaving out a
/// field that is never written (`skip_encode`).
pub fn wireNames(comptime T: type) []const []const u8 {
    comptime {
        var names: []const []const u8 = &.{};
        for (Members(T).list) |m| {
            const f = m.policy();
            if (!f.skip_encode) names = names ++ .{f.name};
        }
        return names;
    }
}

/// A member of a record: a field of its own, or of a record flattened into it.
pub const Member = struct {
    /// The record that declares the field, and the field's name there.
    Owner: type,
    name: []const u8,
    /// The flattened fields that lead to `Owner`, outermost first.
    through: []const []const u8 = &.{},
    /// Whether it is a comptime field.
    constant: bool = false,

    pub fn policy(comptime m: Member) Field {
        return field(m.Owner, m.name);
    }
    pub fn Type(comptime m: Member) type {
        return @FieldType(m.Owner, m.name);
    }
    /// The record that declares the field, inside `record`, a pointer to the
    /// one it is a member of.
    pub inline fn owner(comptime m: Member, record: anytype) *m.Owner {
        return inside(m.Owner, m.through, record);
    }
    /// The same of a record held by value.
    pub inline fn held(comptime m: Member, record: anytype) m.Owner {
        return part(m.Owner, m.through, record);
    }
    /// The member's default in a record of `T`: what the outermost field on
    /// the way to it that has a default holds for it, or its own.
    pub fn literal(comptime m: Member, comptime T: type) ?m.Type() {
        return if (m.outer(T)) |value| value else default(m.Owner, m.name);
    }
    /// That of a flattened field on the way alone.
    pub fn outer(comptime m: Member, comptime T: type) ?m.Type() {
        if (m.through.len == 0) return null;
        if (default(T, m.through[0])) |value| return @field(part(m.Owner, m.through[1..], value), m.name);
        const rest: Member = .{ .Owner = m.Owner, .name = m.name, .through = m.through[1..] };
        return rest.outer(@FieldType(T, m.through[0]));
    }
};
inline fn inside(comptime Owner: type, comptime through: []const []const u8, record: anytype) *Owner {
    if (comptime through.len == 0) return record;
    return inside(Owner, through[1..], &@field(record.*, through[0]));
}
inline fn part(comptime Owner: type, comptime through: []const []const u8, record: anytype) Owner {
    if (comptime through.len == 0) return record;
    return part(Owner, through[1..], @field(record, through[0]));
}

/// The members of a record of `T`, resolved when compiled: the fields of `T` in
/// order, and in the place of one that is flattened the members it brings.
pub fn Members(comptime T: type) type {
    @setEvalBranchQuota(1_000_000);
    const i = @typeInfo(T).@"struct";
    var n = 0;
    var inner = 0;
    for (i.field_names, i.field_types) |name, F| {
        if (!field(T, name).flatten) {
            n += 1;
            continue;
        }
        inner += 1;
        if (keeps(F)) continue;
        n += Members(F).list.len;
        inner += Members(F).flattened.len;
    }
    var fields: [n]Member = undefined;
    var brought: [inner]Member = undefined;
    var k = 0;
    var b = 0;
    for (i.field_names, i.field_types, i.field_attrs) |name, F, attrs| {
        const own: Member = .{ .Owner = T, .name = name, .constant = attrs.@"comptime" };
        if (!field(T, name).flatten) {
            fields[k] = own;
            k += 1;
            continue;
        }
        if (!keeps(F)) {
            for (Members(F).list) |m| {
                fields[k] = under(name, m);
                k += 1;
            }
            for (Members(F).flattened) |m| {
                brought[b] = under(name, m);
                b += 1;
            }
        }
        brought[b] = own;
        b += 1;
    }
    const frozen_fields = fields;
    const frozen_brought = brought;
    var kept: ?Member = null;
    for (brought) |m| if (keeps(m.Type())) {
        kept = m;
    };
    const frozen_kept = kept;
    return struct {
        pub const list: []const Member = &frozen_fields;
        /// The flattened fields, each after those inside it.
        pub const flattened: []const Member = &frozen_brought;
        /// The one of them that keeps the members no field names.
        pub const keeper: ?Member = frozen_kept;
    };
}
fn under(comptime name: []const u8, comptime m: Member) Member {
    return .{ .Owner = m.Owner, .name = m.name, .through = &[_][]const u8{name} ++ m.through, .constant = m.constant };
}
/// Whether a flattened `F` keeps members: a map, the core's or one of std's,
/// whose keys are `[]const u8`.
fn keeps(comptime F: type) bool {
    if (containers.map(F)) |m| return m.Key == []const u8;
    return has(F, "StrandKey") and @hasField(F, "items") and F.StrandKey == []const u8;
}
/// The type of the values a flattened map keeps.
pub fn Kept(comptime F: type) type {
    if (containers.map(F)) |m| return m.Value;
    return @FieldType(@typeInfo(@FieldType(F, "items")).pointer.child, "value");
}
/// Why a field of `T` cannot be flattened into it, or null.
fn flattenIssue(comptime T: type, comptime name: []const u8, comptime F: type, comptime attrs: std.lang.Type.Struct.FieldAttributes) ?[]const u8 {
    const i = @typeInfo(T).@"struct";
    if (i.is_tuple) return "a tuple's fields have no keys to flatten";
    if (i.layout == .@"packed" or attrs.@"align" != null) return "a flattened field is read in place, which a packed record's and an aligned one are not";
    if (attrs.@"comptime") return "a comptime field is a constant, which is not flattened";
    const map = keeps(F);
    const allowed: []const []const u8 = if (map) &.{ "flatten", "description", "default", "validate", "as", "max_len" } else &.{ "flatten", "description", "default", "validate" };
    const declared = fieldOptions(T, name);
    for (@typeInfo(@TypeOf(declared)).@"struct".field_names) |option| {
        if (!listed(allowed, option)) return "`" ++ option ++ "` says nothing of a flattened field, which has no key and is read a member at a time";
    }
    if (@hasField(@TypeOf(declared), "default") and @typeInfo(@TypeOf(declared.default)) == .@"fn") return "a flattened field's default is a literal, so that each of its members has its own";
    if (map) return null;
    const plain = @typeInfo(F) == .@"struct" and !@typeInfo(F).@"struct".is_tuple and !has(F, "strandSerialize") and !has(F, "strandDeserialize") and !spelled(F, .normal) and scalars.kind(F) == null and containers.map(F) == null;
    return if (plain) null else "only a record read by its fields is flattened, or a map whose keys are `[]const u8`: whether anything else is there would be guessed";
}
pub fn default(comptime T: type, comptime name: []const u8) ?@FieldType(T, name) {
    const opt = options(T);
    if (@hasField(@TypeOf(opt), "fields") and @hasField(@TypeOf(opt.fields), name)) {
        const f = @field(opt.fields, name);
        if (@hasField(@TypeOf(f), "default") and @typeInfo(@TypeOf(f.default)) != .@"fn") return f.default;
    }
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_attrs) |n, attrs| {
        if (std.mem.eql(u8, n, name)) return attrs.defaultValue(@FieldType(T, name));
    }
    unreachable;
}

/// Whether two values of `T` hold the same data: pointers by what they point
/// at, slices by their elements. For a value against a type's constant, which
/// is small and fixed.
pub fn same(comptime T: type, a: T, b: T) bool {
    if (comptime containers.map(T)) |m| {
        if (a.count() != b.count()) return false;
        var entries = a.iterator();
        while (entries.next()) |entry| {
            const other = containers.get(T, b, entry.key_ptr.*) orelse return false;
            if (!same(m.Value, entry.value_ptr.*, other)) return false;
        }
        return true;
    }
    return switch (@typeInfo(T)) {
        .pointer => |i| switch (i.size) {
            .one => same(i.child, a.*, b.*),
            .slice => a.len == b.len and for (a, b) |x, y| {
                if (!same(i.child, x, y)) break false;
            } else true,
            else => a == b,
        },
        .optional => |i| if (a) |x| (if (b) |y| same(i.child, x, y) else false) else b == null,
        .@"struct" => |i| inline for (i.field_names, i.field_types) |name, F| {
            if (!same(F, @field(a, name), @field(b, name))) break false;
        } else true,
        .array => |i| for (0..i.len) |k| {
            if (!same(i.child, a[k], b[k])) break false;
        } else true,
        .vector => |i| for (0..i.len) |k| {
            if (!same(i.child, a[k], b[k])) break false;
        } else true,
        .@"union" => std.meta.activeTag(a) == std.meta.activeTag(b) and switch (a) {
            inline else => |v, tag| same(@TypeOf(v), v, @field(b, @tagName(tag))),
        },
        .void, .null => true,
        else => a == b,
    };
}

/// The steps the walks of a type's types may take: those of a protocol's take
/// some hundred thousand.
pub const walk_quota = 10_000_000;

/// Whether `T` holds others by name, and so may be met more than once: through
/// itself, or from two places.
fn isHolder(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union" => true,
        else => false,
    };
}
/// Whether a walk over the types a type holds meets `T` for the first time;
/// `met` are those it met, `T` among them after. Each is walked once by it,
/// however many hold it: with those it is in alone, a walk goes every way there
/// is to a type, and a protocol's types have more ways than can be gone.
pub fn isFirst(comptime T: type, comptime met: *[]const type) bool {
    if (!isHolder(T)) return true;
    for (met.*) |M| if (T == M) return false;
    met.* = met.* ++ .{T};
    return true;
}

pub fn describe(comptime T: type, comptime format: Capabilities) Description {
    @setEvalBranchQuota(walk_quota);
    return describeAs(T, .normal, format);
}
/// `describe` for a value in a place that says how it is spelled.
fn describeAs(comptime T: type, comptime as: Representation, comptime format: Capabilities) Description {
    return comptime described: {
        @setEvalBranchQuota(walk_quota);
        var met: []const Place = &.{};
        break :described inspect(T, format, &met, "", as);
    };
}
fn rejected(comptime path: []const u8, comptime why: []const u8) Description {
    return .{ .support = .unsupported, .encode = false, .decode = false, .path = path, .reason = why };
}
fn secret(comptime T: type) bool {
    // The landed Secret contract refuses formatting with this exact named error.
    // Fail closed even when an encode hook is declared on such an owner.
    if (!has(T, "format")) return false;
    const f = @typeInfo(@TypeOf(T.format));
    if (f != .@"fn") return false;
    const result_type = f.@"fn".return_type orelse return false;
    if (@typeInfo(result_type) != .error_union) return false;
    const set = @typeInfo(@typeInfo(result_type).error_union.error_set).error_set;
    if (set.error_names) |names| for (names) |e| if (std.mem.eql(u8, e, "SecretNotFormattable")) return true;
    return false;
}
/// A type where it is spelled `as`.
const Place = struct { T: type, as: Representation };

fn inspect(comptime T: type, comptime fmt: Capabilities, comptime met: *[]const Place, comptime path: []const u8, comptime as: Representation) Description {
    if (T == std.mem.Allocator or T == std.Io or T == std.Io.File or T == std.Io.Mutex or containsSecret(T)) return rejected(path, "resource or secret is not automatic data");
    // What there is to say of it was said where it was met.
    if (isHolder(T)) {
        for (met.*) |place| if (place.T == T and place.as == as) return .{};
        met.* = met.* ++ .{Place{ .T = T, .as = as }};
    }
    if (policyProblem(T, path)) |problem| return problem;
    if (textFormIssue(T)) |why| return rejected(path, why);
    if (spellingIssue(T, as)) |why| return rejected(path, why);
    if (spelled(T, as)) return describeSpelled(T, path);
    if (has(T, "strand_bytes") and !fmt.bytes) return rejected(path, "format has no native byte codec");
    if (has(T, "strand_scalar") and !fmt.unicode_scalar) return rejected(path, "format has no Unicode scalar codec");
    if (has(T, "strand_named_shape") and !fmt.named_shapes) return rejected(path, "format has no named shape codec");
    if (containers.managed(T)) return rejected(path, "a map that holds its allocator is an owner: declare the unmanaged one, its `Unmanaged`");
    if (containers.map(T)) |m| {
        if (keyIssue(m.Key, fmt)) |why| return rejected(path, why);
        const key = inspect(m.Key, fmt, met, path, .normal);
        const value = inspect(m.Value, fmt, met, path, as);
        if (key.support == .unsupported) return key;
        return if (value.support == .unsupported) value else merge(key, value);
    }
    if (has(T, "StrandKey")) {
        if (keyIssue(T.StrandKey, fmt)) |why| return rejected(path, why);
        if (as != .normal and @hasField(T, "items")) {
            const V = @FieldType(@typeInfo(@FieldType(T, "items")).pointer.child, "value");
            // Only a refusal of them counts, so nothing met here was said.
            var apart = met.*;
            const values = inspect(V, fmt, &apart, path, as);
            if (values.support == .unsupported) return values;
        }
    }
    if ((has(T, "strandSerialize") or has(T, "strandDeserialize")) and containsResource(T)) return rejected(path, "data codec result cannot retain a resource");
    if (has(T, "strandSerialize") or has(T, "strandDeserialize")) return .{ .support = .conditional, .encode = has(T, "strandSerialize"), .decode = has(T, "strandDeserialize"), .path = path, .reason = "explicit data codec" };
    if (has(T, "jsonParse") or has(T, "jsonStringify")) return rejected(path, "std.json hooks are not read here; declare strandDeserialize and strandSerialize");
    if (has(T, "deinit")) return rejected(path, "resource owner requires an explicit data codec");
    // An aegis scalar is what it holds: an integer, or a duration or size in
    // its text form.
    if (scalars.kind(T)) |k| return if (k == .text) .{} else inspect(scalars.Representation(T), fmt, met, path, .normal);
    return switch (@typeInfo(T)) {
        .bool, .void => .{},
        // A literal's number, such as a constant of an anonymous struct: written
        // in the narrowest type that holds it, and never a place to read into.
        .comptime_int, .comptime_float => .{ .support = .conditional, .decode = false, .path = path, .reason = "a literal number has no type to read into" },
        .null => if (fmt.null_value) .{} else rejected(path, "format has no null"),
        .int => |i| if (i.bits > fmt.max_integer_bits) .{ .support = .conditional, .path = path, .reason = "format numeric range" } else .{},
        .float => |i| if (i.bits > fmt.max_float_bits) .{ .support = .conditional, .path = path, .reason = "format float fidelity" } else .{},
        .@"enum" => |i| if (i.mode == .exhaustive) .{} else rejected(path, "nonexhaustive enum requires a numeric codec"),
        .optional => |i| if (!fmt.null_value or (@typeInfo(i.child) == .optional and !fmt.nested_optional)) rejected(path, "optional shape needs an explicit codec") else inspect(i.child, fmt, met, path, as),
        .pointer => |i| if ((i.size != .one and i.size != .slice) or i.attrs.@"volatile" or i.attrs.@"allowzero" or (i.attrs.@"addrspace" orelse .generic) != .generic) rejected(path, "pointer has no safe data meaning") else if (i.sentinel_ptr != null and containsPointers(i.child)) rejected(path, "pointer-containing sentinel cannot change ownership") else inspect(i.child, fmt, met, path, within(i.child, as)),
        .array => |i| if (i.sentinel() != null and containsPointers(i.child)) rejected(path, "pointer-containing sentinel cannot change ownership") else inspect(i.child, fmt, met, path, within(i.child, as)),
        .vector => |i| inspect(i.child, fmt, met, path, within(i.child, as)),
        .@"struct" => |i| aggregate: {
            var result: Description = .{};
            for (i.field_names, i.field_types, i.field_attrs) |name, F, attrs| {
                const f = field(T, name);
                const declared = fieldOptions(T, name);
                if (f.flatten) if (flattenIssue(T, name, F, attrs)) |why| break :aggregate rejected(path ++ "." ++ name, why);
                if (@hasField(@TypeOf(declared), "codec") and containsResource(F)) break :aggregate rejected(path ++ "." ++ name, "field codec result cannot retain a resource");
                if (f.omit == .null_value and @typeInfo(F) != .optional) break :aggregate rejected(path ++ "." ++ name, "omit.null_value requires an optional");
                if (f.omit == .default_value and default(T, name) == null) break :aggregate rejected(path ++ "." ++ name, "omit.default_value requires a literal default");
                const child = if (@hasField(@TypeOf(declared), "codec")) Description{ .support = .conditional, .encode = @hasDecl(declared.codec, "encode"), .decode = @hasDecl(declared.codec, "decode"), .path = path ++ "." ++ name, .reason = "explicit field codec" } else inspect(F, fmt, met, path ++ "." ++ name, f.as);
                if (child.support == .unsupported) break :aggregate child;
                if (child.support == .conditional) result = merge(result, child);
                if (f.as == .bytes and !fmt.bytes) break :aggregate rejected(path ++ "." ++ name, "format has no native bytes");
                if (f.skip_decode and !hasDefault(T, name)) break :aggregate rejected(path ++ "." ++ name, "skip_decode requires a default");
                if ((f.skip_encode or f.omit != .never or @hasField(@TypeOf(declared), "omit_if")) and !hasDefault(T, name)) result = merge(result, .{ .support = .conditional, .path = path ++ "." ++ name, .reason = "omitted required field prevents lossless round trip" });
            }
            var keepers = 0;
            for (Members(T).flattened) |m| if (keeps(m.Type())) {
                keepers += 1;
            };
            if (keepers > 1) break :aggregate rejected(path, "two flattened maps would each keep the members no field names");
            break :aggregate result;
        },
        .@"union" => |i| aggregate: {
            if (i.tag_type == null) break :aggregate rejected(path, "untagged union has no active member witness");
            if (untagged(T)) for ([_][]const u8{ "tag", "content", "other", "variants", "rename_all" }) |option| {
                if (@hasField(@TypeOf(options(T)), option)) break :aggregate rejected(path, "`" ++ option ++ "` names an arm, and an untagged union's are not named");
            };
            if (untagged(T)) for (i.field_names, i.field_types) |name, F| {
                var passed: []const type = &.{};
                if (leadsTo(F, T, &passed)) break :aggregate rejected(path ++ "." ++ name, "an arm that is its untagged union again is read where the union is, without end: put it in a record or a list");
            };
            var result: Description = .{};
            for (i.field_names, i.field_types) |name, F| {
                const child = inspect(F, fmt, met, path ++ "." ++ name, .normal);
                if (child.support == .unsupported) break :aggregate child;
                if (child.support == .conditional) result = merge(result, child);
            }
            break :aggregate result;
        },
        else => rejected(path, "type has no automatic data meaning"),
    };
}
/// Whether a `T` is read at the very place `Union`, an untagged one, is: it is
/// that one, or a pointer, an optional or another untagged union leads to it.
/// Another that leads back to itself alone is found where it is looked at.
fn leadsTo(comptime T: type, comptime Union: type, comptime met: *[]const type) bool {
    if (T == Union) return true;
    if (!isFirst(T, met)) return false;
    return switch (@typeInfo(T)) {
        .optional => |i| leadsTo(i.child, Union, met),
        .pointer => |i| i.size == .one and leadsTo(i.child, Union, met),
        .@"union" => |i| untagged(T) and for (i.field_types) |F| {
            if (leadsTo(F, Union, met)) break true;
        } else false,
        else => false,
    };
}
/// Why a map's keys cannot be `K`s in a format, or null.
fn keyIssue(comptime K: type, comptime fmt: Capabilities) ?[]const u8 {
    return switch (fmt.map_keys) {
        .text_only => if (textKey(K)) null else "format requires map keys that are text or have one: an enum, an integer or a type that spells itself",
        .scalar => if (scalarKey(K)) null else "format requires scalar map keys",
        .any => null,
    };
}
/// Whether `T` is a slice of bytes, which is text where nothing says otherwise.
pub fn isBytes(comptime T: type) bool {
    return @typeInfo(T) == .pointer and @typeInfo(T).pointer.size == .slice and @typeInfo(T).pointer.child == u8;
}
/// Whether a key has a text for a format whose keys are all text.
fn textKey(comptime K: type) bool {
    return isBytes(K) or spelled(K, .normal) or scalars.kind(K) != null or switch (@typeInfo(K)) {
        .int => true,
        .@"enum" => |i| i.mode == .exhaustive and !has(K, "strandSerialize") and !has(K, "strandDeserialize"),
        else => false,
    };
}
/// What a type's `strand` declaration may hold.
const type_options: []const []const u8 = &.{ "fields", "unknown_fields", "duplicates", "rename_all", "variants", "tag", "content", "other", "untagged", "description" };
/// What an entry of its `fields` may hold.
const field_options: []const []const u8 = all: {
    var names: []const []const u8 = &.{};
    for (@typeInfo(Field).@"struct".field_names) |name| names = names ++ &[_][]const u8{name};
    break :all names ++ &[_][]const u8{ "default", "codec", "validate", "range", "omit_if", "equal", "description" };
};

fn listed(comptime names: []const []const u8, comptime name: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}
/// Says of `option`, found in the declaration of `whose`, that there is none
/// of that name, and what there is.
fn unknownOption(comptime option: []const u8, comptime whose: []const u8, comptime names: []const []const u8) []const u8 {
    var text: []const u8 = "`" ++ option ++ "` is no option of " ++ whose ++ ": the options are ";
    for (names, 0..) |n, i| text = text ++ (if (i == 0) "" else if (i + 1 == names.len) " and " else ", ") ++ n;
    return text;
}
fn policyProblem(comptime T: type, comptime path: []const u8) ?Description {
    if (has(T, "strand")) {
        const opt = options(T);
        if (@typeInfo(@TypeOf(opt)) != .@"struct") return rejected(path, "strand policy must be a struct value");
        for (@typeInfo(@TypeOf(opt)).@"struct".field_names) |option| {
            if (!listed(type_options, option)) return rejected(path, unknownOption(option, "a type", type_options));
        }
        if (@hasField(@TypeOf(opt), "description") and !isText(@TypeOf(opt.description))) return rejected(path, "description must be text");
        if (@hasField(@TypeOf(opt), "untagged") and (@TypeOf(opt.untagged) != bool or @typeInfo(T) != .@"union")) return rejected(path, "`untagged` is true or false, of a union");
        if (@hasField(@TypeOf(opt), "fields")) {
            if (@typeInfo(T) != .@"struct") return rejected(path, "fields policy requires a record or tuple");
            if (@typeInfo(@TypeOf(opt.fields)) != .@"struct") return rejected(path, "fields policy must be a struct value");
            for (@typeInfo(@TypeOf(opt.fields)).@"struct".field_names) |name| {
                if (!@hasField(T, name)) return rejected(path ++ "." ++ name, "option names no field");
                const f = @field(opt.fields, name);
                if (@typeInfo(@TypeOf(f)) != .@"struct") return rejected(path ++ "." ++ name, "field policy must be a struct value");
                if (fieldIssue(@FieldType(T, name), f)) |why| return rejected(path ++ "." ++ name, why);
                if (@hasField(@TypeOf(f), "description") and !isText(@TypeOf(f.description))) return rejected(path ++ "." ++ name, "description must be text");
                for (@typeInfo(@TypeOf(f)).@"struct".field_names) |option| {
                    if (!listed(field_options, option)) return rejected(path ++ "." ++ name, unknownOption(option, "a field", field_options));
                }
            }
        }
    }
    return null;
}
/// Whether a declared value is text: a string literal or a byte slice.
fn isText(comptime T: type) bool {
    const info = @typeInfo(T);
    if (info != .pointer) return false;
    if (info.pointer.size == .slice) return info.pointer.child == u8;
    return info.pointer.size == .one and @typeInfo(info.pointer.child) == .array and @typeInfo(info.pointer.child).array.child == u8;
}

fn fieldIssue(comptime F: type, comptime opt: anytype) ?[]const u8 {
    if (@hasField(@TypeOf(opt), "codec") and @TypeOf(opt.codec) != type) return "codec must be a type";
    if (@hasField(@TypeOf(opt), "codec") and @hasDecl(opt.codec, "length")) {
        const info = @typeInfo(@TypeOf(opt.codec.length));
        if (info != .@"fn") return "codec length must be a pure function";
        if (info.@"fn".param_types.len != 1 or info.@"fn".param_types[0] != F or info.@"fn".return_type != usize) return "codec length must take the field type and return usize";
    }
    inline for (.{ "validate", "omit_if", "equal" }) |name| {
        if (@hasField(@TypeOf(opt), name)) {
            const info = @typeInfo(@TypeOf(@field(opt, name)));
            if (info != .@"fn") return name ++ " must be a pure predicate";
            const n = if (std.mem.eql(u8, name, "equal")) 2 else 1;
            if (info.@"fn".param_types.len != n or info.@"fn".return_type != bool) return name ++ " must return bool with the declared arity";
            for (info.@"fn".param_types) |P| if (P != F) return name ++ " must take the field type";
        }
    }
    if (@hasField(@TypeOf(opt), "range")) {
        if (@typeInfo(F) != .int and @typeInfo(F) != .float) return "range requires a numeric field";
        if (@typeInfo(@TypeOf(opt.range)) != .@"struct") return "range requires min and max";
        if (!@hasField(@TypeOf(opt.range), "min") or !@hasField(@TypeOf(opt.range), "max")) return "range requires min and max";
        if (!(opt.range.min <= opt.range.max)) return "range bounds must be ordered";
    }
    return null;
}

/// Whether a value of `T` points at memory outside itself.
pub fn containsPointers(comptime T: type) bool {
    comptime {
        var met: []const type = &.{};
        return pointersIn(T, &met);
    }
}
fn pointersIn(comptime T: type, comptime met: *[]const type) bool {
    if (containers.map(T) != null) return true;
    if (!isFirst(T, met)) return false;
    return switch (@typeInfo(T)) {
        .pointer => true,
        inline .optional, .array, .vector => |i| pointersIn(i.child, met),
        inline .@"struct", .@"union" => |i| for (i.field_types) |F| {
            if (pointersIn(F, met)) break true;
        } else false,
        else => false,
    };
}

/// Compile-time collision checks cover primary/alias names and same-field repeats.
pub fn check(comptime T: type, comptime fmt: Capabilities, comptime decoding: bool, comptime ownership: context.Ownership) void {
    checkAs(T, .normal, fmt, decoding, ownership);
}
/// `check` for a value in a place that says how it is spelled.
pub fn checkAs(comptime T: type, comptime as: Representation, comptime fmt: Capabilities, comptime decoding: bool, comptime ownership: context.Ownership) void {
    const d = describeAs(T, as, fmt);
    if (d.support == .unsupported or (decoding and !d.decode) or (!decoding and !d.encode)) @compileError(d.path ++ ": " ++ d.reason);
    comptime {
        var met: []const type = &.{};
        checkOptions(T, ownership, &met);
    }
}
fn checkOptions(comptime T: type, comptime ownership: context.Ownership, comptime met: *[]const type) void {
    if (!isFirst(T, met)) return;
    if (containers.map(T)) |m| {
        checkOptions(m.Key, ownership, met);
        checkOptions(m.Value, ownership, met);
        return;
    }
    switch (@typeInfo(T)) {
        inline .pointer, .optional, .array, .vector => |i| checkOptions(i.child, ownership, met),
        .@"struct" => |i| {
            const opt = options(T);
            // Zig already guarantees unique source names. Only explicit field
            // policy or casing can change them or introduce aliases/borrowing.
            if (!@hasField(@TypeOf(opt), "fields") and !@hasField(@TypeOf(opt), "rename_all")) {
                for (i.field_types) |F| checkOptions(F, ownership, met);
                return;
            }
            const members = Members(T).list;
            for (members, 0..) |m, at| {
                const name = m.name;
                const f = m.policy();
                if (ownership == .owned and f.borrow == .require) @compileError("owned decoding conflicts with borrow.require at " ++ name);
                for (f.aliases, 0..) |a, ai| {
                    if (std.mem.eql(u8, a, f.name)) @compileError("wire name collision at " ++ name);
                    for (f.aliases[0..ai]) |b| if (std.mem.eql(u8, a, b)) @compileError("repeated alias at " ++ name);
                }
                for (members, 0..) |other, k| {
                    if (k == at) continue;
                    const o = other.policy();
                    if (std.mem.eql(u8, f.name, o.name)) @compileError("wire name collision at " ++ name);
                    for (f.aliases) |a| {
                        if (std.mem.eql(u8, a, o.name)) @compileError("wire alias collision at " ++ name);
                        for (o.aliases) |b| if (std.mem.eql(u8, a, b)) @compileError("wire alias collision at " ++ name);
                    }
                }
            }
            for (i.field_types) |F| checkOptions(F, ownership, met);
        },
        inline .@"union", .@"enum" => |i| {
            const opt = options(T);
            for (i.field_names) |name| {
                const f = variant(T, name);
                for (f.aliases, 0..) |a, ai| {
                    if (std.mem.eql(u8, a, f.name)) @compileError("variant name collision at " ++ name);
                    for (f.aliases[0..ai]) |b| if (std.mem.eql(u8, a, b)) @compileError("repeated variant alias at " ++ name);
                }
                for (i.field_names) |other| {
                    if (std.mem.eql(u8, name, other)) continue;
                    const o = variant(T, other);
                    if (std.mem.eql(u8, f.name, o.name)) @compileError("variant name collision at " ++ name);
                    for (f.aliases) |a| {
                        if (std.mem.eql(u8, a, o.name)) @compileError("variant alias collision at " ++ name);
                        for (o.aliases) |b| if (std.mem.eql(u8, a, b)) @compileError("variant alias collision at " ++ name);
                    }
                }
            }
            if (@hasField(@TypeOf(opt), "content") and !@hasField(@TypeOf(opt), "tag")) @compileError("adjacent content requires tag");
            if (@hasField(@TypeOf(opt), "content") and std.mem.eql(u8, opt.content, opt.tag)) @compileError("tag and content collide");
            if (@typeInfo(T) == .@"union") for (i.field_types, i.field_names) |F, name| {
                if (@hasField(@TypeOf(opt), "tag") and !@hasField(@TypeOf(opt), "content") and F != void) {
                    if (@typeInfo(F) != .@"struct" or @typeInfo(F).@"struct".is_tuple or spelled(F, .normal)) @compileError("internal tag requires record or void payload");
                    for (Members(F).list) |m| {
                        const f = m.policy();
                        if (std.mem.eql(u8, f.name, opt.tag)) @compileError("tag collides with payload field");
                        for (f.aliases) |alias| if (std.mem.eql(u8, alias, opt.tag)) @compileError("tag collides with payload alias");
                    }
                }
                if (@hasField(@TypeOf(opt), "other") and std.mem.eql(u8, name, opt.other) and F != void and !has(F, "StrandRawFormat")) @compileError("other payload requires void or format branded Raw");
                checkOptions(F, ownership, met);
            };
        },
        else => {},
    }
}

fn containsSecret(comptime T: type) bool {
    @setEvalBranchQuota(walk_quota);
    comptime {
        var met: []const type = &.{};
        return secretIn(T, &met);
    }
}
fn secretIn(comptime T: type, comptime met: *[]const type) bool {
    if (secret(T)) return true;
    if (!isFirst(T, met)) return false;
    // Its fields say nothing of what it holds.
    if (containers.map(T)) |m| return secretIn(m.Key, met) or secretIn(m.Value, met);
    return switch (@typeInfo(T)) {
        inline .pointer, .optional, .array, .vector => |i| secretIn(i.child, met),
        inline .@"struct", .@"union" => |i| for (i.field_types) |F| {
            if (secretIn(F, met)) break true;
        } else false,
        else => false,
    };
}

fn merge(a: Description, b: Description) Description {
    var result = if (a.support == .supported) b else a;
    result.encode = a.encode and b.encode;
    result.decode = a.decode and b.decode;
    return result;
}

/// Resolve one type's orthogonal field policy without copying runtime metadata.
pub fn fieldOptions(comptime T: type, comptime name: []const u8) if (@hasField(@TypeOf(options(T)), "fields") and @hasField(@TypeOf(options(T).fields), name)) @TypeOf(@field(options(T).fields, name)) else @TypeOf(.{}) {
    const opt = options(T);
    return if (comptime @hasField(@TypeOf(opt), "fields") and @hasField(@TypeOf(opt.fields), name)) @field(opt.fields, name) else .{};
}
pub fn hasDefault(comptime T: type, comptime name: []const u8) bool {
    const opt = fieldOptions(T, name);
    return @hasField(@TypeOf(opt), "default") or default(T, name) != null;
}
pub fn validate(comptime T: type, comptime name: []const u8, value: @FieldType(T, name)) error{ NumberOutOfRange, CustomRejected, LengthLimit }!void {
    const opt = comptime fieldOptions(T, name);
    const policy = comptime field(T, name);
    switch (@typeInfo(@TypeOf(value))) {
        .pointer => |i| if (i.size == .slice and value.len > policy.max_len) {
            return error.LengthLimit;
        },
        inline .array, .vector => |i| if (i.len > policy.max_len) {
            return error.LengthLimit;
        },
        else => {},
    }
    if (@hasField(@TypeOf(opt), "codec")) {
        if (@hasDecl(opt.codec, "length") and opt.codec.length(value) > policy.max_len) return error.LengthLimit;
    } else if (comptime has(@TypeOf(value), "strand_bytes")) {
        if (value.value.len > policy.max_len) return error.LengthLimit;
    }
    if (@hasField(@TypeOf(opt), "range")) {
        if (!(value >= opt.range.min and value <= opt.range.max)) return error.NumberOutOfRange;
    }
    if (@hasField(@TypeOf(opt), "validate")) if (!opt.validate(value)) return error.CustomRejected;
}
fn rename(comptime name: []const u8, comptime style: Rename) []const u8 {
    var result: []const u8 = "";
    var upper = style == .PascalCase;
    for (name, 0..) |ch, i| {
        if (ch == '_' or ch == '-') {
            if (style == .camel_case or style == .PascalCase) {
                upper = true;
                continue;
            }
            result = result ++ .{if (style == .kebab_case) @as(u8, '-') else @as(u8, '_')};
            continue;
        }
        if (std.ascii.isUpper(ch) and i != 0 and name[i - 1] != '_' and name[i - 1] != '-' and std.ascii.isLower(name[i - 1]) and style != .camel_case and style != .PascalCase) result = result ++ .{if (style == .kebab_case) @as(u8, '-') else @as(u8, '_')};
        result = result ++ .{if (upper or style == .SCREAMING_SNAKE_CASE) std.ascii.toUpper(ch) else if (style == .camel_case and i != 0) ch else std.ascii.toLower(ch)};
        upper = false;
    }
    return result;
}

pub fn variant(comptime T: type, comptime name: []const u8) Field {
    const opt = options(T);
    var result: Field = .{ .name = name };
    if (@hasField(@TypeOf(opt), "rename_all")) result.name = rename(name, opt.rename_all);
    if (@hasField(@TypeOf(opt), "variants") and @hasField(@TypeOf(opt.variants), name)) {
        const v = @field(opt.variants, name);
        if (@hasField(@TypeOf(v), "name")) result.name = v.name;
        if (@hasField(@TypeOf(v), "aliases")) result.aliases = v.aliases;
    }
    return result;
}

/// Whether a union's value is written as its arm's alone, which arm it is not
/// said (`.untagged = true`).
pub fn untagged(comptime T: type) bool {
    const opt = options(T);
    return @hasField(@TypeOf(opt), "untagged") and opt.untagged;
}

fn scalarKey(comptime T: type) bool {
    if (scalars.kind(T)) |k| return k != .text;
    if (spelled(T, .normal)) return true;
    return switch (@typeInfo(T)) {
        .bool, .int, .float, .@"enum", .null, .void => true,
        .optional => |i| scalarKey(i.child),
        .pointer => |i| if (i.size == .one) scalarKey(i.child) else i.size == .slice and i.child == u8,
        .@"struct" => has(T, "strand_scalar") or has(T, "strand_bytes"),
        else => false,
    };
}

fn containsResource(comptime T: type) bool {
    @setEvalBranchQuota(walk_quota);
    comptime {
        var met: []const type = &.{};
        return resourceIn(T, &met);
    }
}
fn resourceIn(comptime T: type, comptime met: *[]const type) bool {
    if (T == std.mem.Allocator or T == std.Io or T == std.Io.File or T == std.Io.Mutex) return true;
    if (!isFirst(T, met)) return false;
    if (containers.map(T)) |m| return resourceIn(m.Key, met) or resourceIn(m.Value, met);
    return switch (@typeInfo(T)) {
        inline .pointer, .optional, .array, .vector => |i| resourceIn(i.child, met),
        inline .@"struct", .@"union" => |i| for (i.field_types) |F| {
            if (resourceIn(F, met)) break true;
        } else false,
        else => false,
    };
}
