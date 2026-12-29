//! JSON Schema (2020-12) for the JSON strand writes and reads for a type,
//! made at compile time from the same `strand` declarations the codec reads:
//! field names and aliases, casing, defaults, skips, ranges, enum and union
//! spellings, aegis scalars. A schema is a string constant: a program that
//! hands it on (an MCP tool's `inputSchema`, an OpenAPI document) pays
//! nothing for it at run time.
//!
//! The schema says what `json.parse` accepts (`.decode`) or what
//! `json.write` writes (`.encode`), which differ where a type's policy makes
//! them differ: a field with a default may be absent from what is read but is
//! always written unless it is omitted, an alias is read but never written.
//! A type with a codec of its own declares its schema
//! (`pub const strand_json_schema = "..."`), since strand cannot know what
//! the codec writes; one that does not is refused when it is compiled, with
//! the path to it, as a type strand cannot encode is.
const std = @import("std");
const descriptor = @import("../core/descriptor.zig");
const scalars = @import("../core/scalars.zig");
const containers = @import("../core/containers.zig");

pub const Direction = enum {
    /// What `json.parse` accepts.
    decode,
    /// What `json.write` writes.
    encode,
};

pub const Options = struct {
    direction: Direction = .decode,
    /// Write `$schema` at the root, naming 2020-12.
    dialect: bool = true,
    /// Mirrors `ParseOptions.ignore_unknown_fields`: with it false, as by
    /// default, an object takes no member it does not name
    /// (`additionalProperties: false`); with it true, a type's
    /// `unknown_fields` policy decides, and ignoring is the default. Only for
    /// `.decode`: what is written has exactly the type's members.
    ignore_unknown_fields: bool = false,
};

/// The JSON Schema of `T`, as compact JSON.
pub fn of(comptime T: type, comptime options: Options) []const u8 {
    comptime {
        @setEvalBranchQuota(10_000_000);
        const recursive = findRecursive(T, &.{}, &.{});
        const g: Gen = .{ .options = options, .root = T, .recursive = recursive };
        var body = g.schema(T, .{}, "");
        var defs: []const u8 = "";
        for (recursive, 0..) |R, i| {
            if (R == T) continue;
            if (defs.len != 0) defs = defs ++ ",";
            defs = defs ++ string(defName(recursive, i)) ++ ":" ++ g.body(R, "", .{});
        }
        if (defs.len != 0) body = merge(body, "\"$defs\":{" ++ defs ++ "}");
        if (options.dialect) body = merge("{\"$schema\":\"https://json-schema.org/draft/2020-12/schema\"}", inside(body));
        return body;
    }
}

/// A schema with `members` (none, or one or more `"key":value`) added after its own.
fn merge(comptime s: []const u8, comptime members: []const u8) []const u8 {
    const own = inside(s);
    return "{" ++ own ++ (if (own.len == 0 or members.len == 0) "" else ",") ++ members ++ "}";
}
const white = " \t\r\n";
/// The members of a schema, between its braces. `true` is an object with none
/// and `false` what is `not` that, as JSON Schema defines the two.
fn inside(comptime s: []const u8) []const u8 {
    const whole = std.mem.trim(u8, s, white);
    if (std.mem.eql(u8, whole, "true")) return "";
    if (std.mem.eql(u8, whole, "false")) return "\"not\":{}";
    return std.mem.trim(u8, whole[1 .. whole.len - 1], white);
}
/// A schema with a field's description: beside its own members, or, where the
/// type has a description already, around them, since an object has one of a name.
fn described(comptime s: []const u8, comptime words: []const u8) []const u8 {
    const member = "\"description\":" ++ string(words);
    if (!names(inside(s), "description")) return merge(s, member);
    return "{" ++ member ++ ",\"allOf\":[" ++ s ++ "]}";
}
/// Whether one of `members`, not one inside another's value, is named `name`.
fn names(comptime members: []const u8, comptime name: []const u8) bool {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < members.len) : (i += 1) switch (members[i]) {
        '{', '[' => depth += 1,
        '}', ']' => depth -= 1,
        '"' => {
            const start = i + 1;
            i = start;
            while (members[i] != '"') : (i += 1) if (members[i] == '\\') {
                i += 1;
            };
            const rest = std.mem.trimStart(u8, members[i + 1 ..], white);
            if (depth == 0 and rest.len != 0 and rest[0] == ':' and std.mem.eql(u8, members[start..i], name)) return true;
        },
        else => {},
    };
    return false;
}

const Gen = struct {
    options: Options,
    root: type,
    /// Types that contain themselves: each is written once, under `$defs`
    /// (the root as the whole document), and referred to everywhere.
    recursive: []const type,

    /// The schema of a value of `T` in a place with `policy`.
    fn schema(comptime g: Gen, comptime T: type, comptime policy: descriptor.Value, comptime path: []const u8) []const u8 {
        // Its place says it is its text, whatever schema or codec it declares.
        if (policy.as == .text and descriptor.spelled(T, .text)) return spelling(T);
        for (g.recursive, 0..) |R, i| if (R == T) {
            if (T == g.root and path.len != 0) return "{\"$ref\":\"#\"}";
            if (T != g.root) return "{\"$ref\":\"#/$defs/" ++ defName(g.recursive, i) ++ "\"}";
        };
        return g.body(T, path, policy);
    }

    /// The schema of a type written and read by its own `format` and `parse`.
    fn spelling(comptime T: type) []const u8 {
        if (!descriptor.has(T, "text_form") or !@hasField(@TypeOf(T.text_form), "schema_format")) return "{\"type\":\"string\"}";
        return "{\"type\":\"string\",\"format\":" ++ string(T.text_form.schema_format) ++ "}";
    }

    fn body(comptime g: Gen, comptime T: type, comptime path: []const u8, comptime policy: descriptor.Value) []const u8 {
        if (descriptor.has(T, "strand_json_schema")) return T.strand_json_schema;
        if (descriptor.has(T, "StrandRawFormat")) return "true";
        if (entriesOf(T)) |E| return g.map(E, path, policy);
        if (descriptor.has(T, "strandSerialize") or descriptor.has(T, "strandDeserialize") or descriptor.has(T, "StrandKey") or descriptor.has(T, "strand_scalar") or descriptor.has(T, "strand_bytes") or descriptor.has(T, "strand_named_shape"))
            @compileError(path ++ ": a type with a codec of its own declares its schema as `strand_json_schema`");
        if (descriptor.spelled(T, policy.as)) return spelling(T);
        if (scalars.kind(T)) |k| return switch (k) {
            .text => "{\"type\":\"string\"}",
            .ranged => integer(T.aegis_scalar.minimum, T.aegis_scalar.maximum),
            .nonzero => merge(bounds(scalars.Representation(T)), "\"not\":{\"const\":0}"),
            .integer, .counter => integer(std.math.minInt(scalars.Representation(T)), std.math.maxInt(scalars.Representation(T))),
        };
        return switch (@typeInfo(T)) {
            .bool => "{\"type\":\"boolean\"}",
            .int => if (policy.as == .normal) bounds(T) else @compileError(path ++ ": a text or byte representation needs a u8 array or slice"),
            .float => "{\"type\":\"number\"}",
            .void => "{\"type\":\"object\",\"maxProperties\":0}",
            .null => "{\"type\":\"null\"}",
            .@"enum" => |i| blk: {
                var spellings: []const u8 = "";
                for (i.field_names) |name| {
                    const v = descriptor.variant(T, name);
                    spellings = spellings ++ (if (spellings.len == 0) "" else ",") ++ string(v.name);
                    if (g.options.direction == .decode) for (v.aliases) |a| {
                        spellings = spellings ++ "," ++ string(a);
                    };
                }
                break :blk "{\"type\":\"string\",\"enum\":[" ++ spellings ++ "]}";
            },
            .optional => |i| nullable(g.schema(i.child, policy, path)),
            .pointer => |i| switch (i.size) {
                .one => if (@typeInfo(i.child) == .array and @typeInfo(i.child).array.child == u8) text(policy, path) else g.schema(i.child, policy, path),
                .slice => if (i.child == u8) text(policy, path) else "{\"type\":\"array\",\"items\":" ++ g.schema(i.child, descriptor.item(policy, i.child), path ++ "[]") ++ maxItems(policy) ++ "}",
                else => @compileError(path ++ ": pointer has no data meaning"),
            },
            inline .array, .vector => |i| if (i.child == u8 and policy.as != .normal)
                text(policy, path)
            else
                "{\"type\":\"array\",\"items\":" ++ g.schema(i.child, descriptor.item(policy, i.child), path ++ "[]") ++ std.fmt.comptimePrint(",\"minItems\":{d},\"maxItems\":{d}}}", .{ i.len, i.len }),
            .@"struct" => |i| if (i.is_tuple) g.tuple(T, path) else g.record(T, path),
            .@"union" => |i| if (i.tag_type == null) @compileError(path ++ ": an untagged union has no data meaning") else g.variants(T, path),
            else => @compileError(path ++ ": type has no JSON meaning"),
        };
    }

    /// A map as an object of any names: its values as `additionalProperties`,
    /// and what its keys spell, where not every text is one, as `propertyNames`.
    fn map(comptime g: Gen, comptime E: type, comptime path: []const u8, comptime policy: descriptor.Value) []const u8 {
        const K = @FieldType(E, "key");
        const V = @FieldType(E, "value");
        const names_of: []const u8 = if (descriptor.isBytes(K))
            ""
        else if (keyInteger(K)) |I|
            ",\"propertyNames\":{\"pattern\":" ++ string(if (@typeInfo(I).int.signedness == .signed) "^(0|-?[1-9][0-9]*)$" else "^(0|[1-9][0-9]*)$") ++ "}"
        else
            ",\"propertyNames\":" ++ g.schema(K, .{}, path);
        const most = if (policy.max_len == std.math.maxInt(usize)) "" else std.fmt.comptimePrint(",\"maxProperties\":{d}", .{policy.max_len});
        return "{\"type\":\"object\"" ++ names_of ++ ",\"additionalProperties\":" ++ g.schema(V, descriptor.item(policy, V), path ++ "{}") ++ most ++ "}";
    }

    fn tuple(comptime g: Gen, comptime T: type, comptime path: []const u8) []const u8 {
        const i = @typeInfo(T).@"struct";
        var items: []const u8 = "";
        for (i.field_types, i.field_attrs, 0..) |F, attrs, k| items = items ++ (if (k == 0) "" else ",") ++ (constant(F, if (attrs.@"comptime") attrs.defaultValue(F) else null, g.options.direction) orelse g.schema(F, .{}, std.fmt.comptimePrint("{s}[{d}]", .{ path, k })));
        return std.fmt.comptimePrint("{{\"type\":\"array\",\"prefixItems\":[{s}],\"items\":false,\"minItems\":{d},\"maxItems\":{d}}}", .{ items, i.field_types.len, i.field_types.len });
    }

    /// A struct as an object: its members as `properties`, the ones that
    /// must be there as `required`.
    fn record(comptime g: Gen, comptime T: type, comptime path: []const u8) []const u8 {
        const props = g.properties(T, path, &.{}, true);
        var out: []const u8 = "{\"type\":\"object\"";
        if (description(descriptor.options(T))) |d| out = out ++ ",\"description\":" ++ string(d);
        out = out ++ ",\"properties\":{" ++ props.members ++ "}";
        if (props.required.len != 0) out = out ++ ",\"required\":[" ++ props.required ++ "]";
        if (props.any_of.len != 0) out = out ++ ",\"allOf\":[" ++ props.any_of ++ "]";
        return out ++ g.beside(T, path) ++ "}";
    }

    /// What an object of a record `T` says of members no field names: what the
    /// map that keeps them holds, where one does, and otherwise `others`.
    fn beside(comptime g: Gen, comptime T: type, comptime path: []const u8) []const u8 {
        const m = descriptor.Members(T).keeper orelse return g.others(T);
        const V = descriptor.Kept(m.Type());
        return ",\"additionalProperties\":" ++ g.schema(V, descriptor.item(m.policy().value(), V), path ++ "." ++ m.name ++ "{}");
    }

    /// What an object of `T` says of members it does not name: nothing where
    /// they are passed over, `additionalProperties` false where one is refused
    /// or never written.
    fn others(comptime g: Gen, comptime T: type) []const u8 {
        const opt = descriptor.options(T);
        const refused = @hasField(@TypeOf(opt), "unknown_fields") and opt.unknown_fields == .reject;
        const open = g.options.direction == .decode and g.options.ignore_unknown_fields and !refused;
        return if (open) "" else ",\"additionalProperties\":false";
    }

    const Properties = struct {
        members: []const u8 = "",
        required: []const u8 = "",
        /// `{"anyOf":[{"required":[name]},{"required":[alias]}]}` for each
        /// required field that has aliases, any of whose names will do.
        any_of: []const u8 = "",
    };

    /// `T`'s fields as properties, leaving out the names in `except` (an
    /// internal tag's), and comptime fields unless `constants`.
    fn properties(comptime g: Gen, comptime T: type, comptime path: []const u8, comptime except: []const []const u8, comptime constants: bool) Properties {
        var p: Properties = .{};
        for (descriptor.Members(T).list) |m| {
            if (m.constant and !constants) continue;
            const name = m.name;
            const F = m.Type();
            const f = m.policy();
            if (g.options.direction == .encode and f.skip_encode) continue;
            if (contains(except, f.name)) continue;
            const declared = descriptor.fieldOptions(m.Owner, name);
            // One passed over when it is read may be anything, but a constant, which is always
            // compared. A codec's spelling and a constant are narrower than a range of the field's own type.
            var s: []const u8 = if (g.options.direction == .decode and f.skip_decode and !m.constant)
                "true"
            else if (@hasField(@TypeOf(declared), "codec"))
                (if (@hasDecl(declared.codec, "strand_json_schema")) declared.codec.strand_json_schema else @compileError(path ++ "." ++ name ++ ": a field codec declares its schema as `strand_json_schema`"))
            else if (constant(F, if (m.constant) descriptor.default(m.Owner, name) else null, g.options.direction)) |one|
                one
            else if (@hasField(@TypeOf(declared), "range"))
                numberIn(F, declared.range)
            else
                g.schema(F, f.value(), path ++ "." ++ name);
            if (@hasField(@TypeOf(declared), "description")) s = described(s, declared.description);
            const spellings: []const []const u8 = if (g.options.direction == .decode) &[_][]const u8{f.name} ++ f.aliases else &.{f.name};
            for (spellings) |n| p.members = p.members ++ (if (p.members.len == 0) "" else ",") ++ string(n) ++ ":" ++ s;
            if (g.required(T, m)) {
                if (spellings.len == 1) {
                    p.required = p.required ++ (if (p.required.len == 0) "" else ",") ++ string(f.name);
                } else {
                    var alternatives: []const u8 = "";
                    for (spellings) |n| alternatives = alternatives ++ (if (alternatives.len == 0) "" else ",") ++ "{\"required\":[" ++ string(n) ++ "]}";
                    p.any_of = p.any_of ++ (if (p.any_of.len == 0) "" else ",") ++ "{\"anyOf\":[" ++ alternatives ++ "]}";
                }
            }
        }
        return p;
    }

    /// Whether a field must be there: read, when it has no default; written,
    /// when it is written whatever its value.
    fn required(comptime g: Gen, comptime T: type, comptime m: descriptor.Member) bool {
        if (g.options.direction == .decode) return m.outer(T) == null and !descriptor.hasDefault(m.Owner, m.name);
        if (m.policy().omit != .never or @hasField(@TypeOf(descriptor.fieldOptions(m.Owner, m.name)), "omit_if")) return false;
        // `WriteOptions.nulls = .omit` leaves a null out of any record.
        return @typeInfo(m.Type()) != .optional;
    }

    /// The arm of `T` that a tag no other arm has is read as, whatever comes
    /// with it. The others' tags are left out of it, so that a value matches
    /// one arm's schema alone.
    fn catchAll(comptime g: Gen, comptime T: type) []const u8 {
        const opt = descriptor.options(T);
        var taken: []const u8 = "";
        for (@typeInfo(T).@"union".field_names) |name| {
            if (std.mem.eql(u8, name, opt.other)) continue;
            const v = descriptor.variant(T, name);
            const spellings: []const []const u8 = if (g.options.direction == .decode) &[_][]const u8{v.name} ++ v.aliases else &.{v.name};
            taken = taken ++ (if (taken.len == 0) "" else ",") ++ list(spellings);
        }
        const untaken = if (taken.len == 0) "" else "\"not\":{\"enum\":[" ++ taken ++ "]}";
        if (!@hasField(@TypeOf(opt), "tag")) return "{\"type\":\"object\",\"minProperties\":1,\"maxProperties\":1" ++ (if (untaken.len == 0) "" else ",\"propertyNames\":{" ++ untaken ++ "}") ++ "}";
        const content = @hasField(@TypeOf(opt), "content");
        return "{\"type\":\"object\",\"properties\":{" ++ string(opt.tag) ++ ":" ++ merge("{\"type\":\"string\"}", untaken) ++
            (if (content) "," ++ string(opt.content) ++ ":true" else "") ++ "},\"required\":[" ++ string(opt.tag) ++ "]" ++
            (if (content) g.others(T) else "") ++ "}";
    }

    /// A union, as its `strand` declaration spells it: tagged externally
    /// (`{"arm": payload}`), internally (`{"tag": "arm", ...}`) or
    /// adjacently (`{"tag": "arm", "content": payload}`), or untagged.
    fn variants(comptime g: Gen, comptime T: type, comptime path: []const u8) []const u8 {
        const opt = descriptor.options(T);
        const i = @typeInfo(T).@"union";
        var arms: []const u8 = "";
        if (descriptor.untagged(T)) {
            // The first arm that fits is taken, so more than one may.
            for (i.field_names, i.field_types) |name, F| arms = arms ++ (if (arms.len == 0) "" else ",") ++ g.schema(F, .{}, path ++ "." ++ name);
            const any = "{\"anyOf\":[" ++ arms ++ "]";
            return if (description(opt)) |d| any ++ ",\"description\":" ++ string(d) ++ "}" else any ++ "}";
        }
        for (i.field_names, i.field_types) |name, F| {
            const v = descriptor.variant(T, name);
            const here = path ++ "." ++ name;
            const spellings: []const []const u8 = if (g.options.direction == .decode) &[_][]const u8{v.name} ++ v.aliases else &.{v.name};
            const tag = if (spellings.len == 1) "{\"const\":" ++ string(v.name) ++ "}" else "{\"enum\":[" ++ list(spellings) ++ "]}";
            const arm = if (@hasField(@TypeOf(opt), "other") and std.mem.eql(u8, name, opt.other))
                g.catchAll(T)
            else if (@hasField(@TypeOf(opt), "tag") and @hasField(@TypeOf(opt), "content"))
                "{\"type\":\"object\",\"properties\":{" ++ string(opt.tag) ++ ":" ++ tag ++ "," ++ string(opt.content) ++ ":" ++ g.schema(F, .{}, here) ++ "},\"required\":[" ++ string(opt.tag) ++ "," ++ string(opt.content) ++ "]" ++ g.others(T) ++ "}"
            else if (@hasField(@TypeOf(opt), "tag")) internal: {
                if (F == void) break :internal "{\"type\":\"object\",\"properties\":{" ++ string(opt.tag) ++ ":" ++ tag ++ "},\"required\":[" ++ string(opt.tag) ++ "]" ++ g.others(T) ++ "}";
                // Beside a tag a constant is read where it is there, and never written.
                const p = g.properties(F, here, &.{opt.tag}, g.options.direction == .decode);
                var out: []const u8 = "{\"type\":\"object\",\"properties\":{" ++ string(opt.tag) ++ ":" ++ tag ++ (if (p.members.len == 0) "" else ",") ++ p.members ++ "},\"required\":[" ++ string(opt.tag) ++ (if (p.required.len == 0) "" else ",") ++ p.required ++ "]";
                if (p.any_of.len != 0) out = out ++ ",\"allOf\":[" ++ p.any_of ++ "]";
                break :internal out ++ g.beside(F, here) ++ "}";
            } else external: {
                var out: []const u8 = "";
                for (spellings) |n| out = out ++ (if (out.len == 0) "" else ",") ++ "{\"type\":\"object\",\"properties\":{" ++ string(n) ++ ":" ++ g.schema(F, .{}, here) ++ "},\"required\":[" ++ string(n) ++ "],\"additionalProperties\":false}";
                break :external out;
            };
            arms = arms ++ (if (arms.len == 0) "" else ",") ++ arm;
        }
        var out: []const u8 = "{\"oneOf\":[" ++ arms ++ "]";
        if (description(opt)) |d| out = out ++ ",\"description\":" ++ string(d);
        return out ++ "}";
    }
};

/// The schema of a comptime field, whose value `only` is part of its type: that value
/// alone, where it is one a word, a number or a string spells, an enum's by
/// each of its names where it is read; null for the type's own schema.
fn constant(comptime F: type, comptime only: ?F, comptime direction: Direction) ?[]const u8 {
    if (descriptor.has(F, "strand_json_schema") or descriptor.has(F, "strandSerialize")) return null;
    const value = only orelse return null;
    const spelled: []const u8 = switch (@typeInfo(F)) {
        .bool => if (value) "true" else "false",
        .int, .comptime_int, .comptime_float => std.fmt.comptimePrint("{d}", .{value}),
        .@"enum" => blk: {
            const v = descriptor.variant(F, @tagName(value));
            if (direction == .decode and v.aliases.len != 0) return "{\"enum\":[" ++ list(&[_][]const u8{v.name} ++ v.aliases) ++ "]}";
            break :blk string(v.name);
        },
        else => return null,
    };
    return "{\"const\":" ++ spelled ++ "}";
}

fn description(comptime opt: anytype) ?[]const u8 {
    return if (@hasField(@TypeOf(opt), "description")) opt.description else null;
}

fn contains(comptime items: []const []const u8, comptime name: []const u8) bool {
    for (items) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn list(comptime items: []const []const u8) []const u8 {
    var out: []const u8 = "";
    for (items) |n| out = out ++ (if (out.len == 0) "" else ",") ++ string(n);
    return out;
}

/// A text field: JSON's string. Bytes have no JSON spelling; bytes that are
/// text when they can be (`.text_or_bytes`) are a string or their byte values.
fn text(comptime policy: descriptor.Value, comptime path: []const u8) []const u8 {
    if (policy.as == .bytes) @compileError(path ++ ": JSON has no bytes; give the field a codec");
    if (policy.as.encoding()) |encoding| return "{\"type\":\"string\",\"contentEncoding\":\"" ++ (if (encoding == .hex) "base16" else @tagName(encoding)) ++ "\"}";
    if (policy.as == .text_or_bytes) return "{\"anyOf\":[{\"type\":\"string\"},{\"type\":\"array\",\"items\":{\"type\":\"integer\",\"minimum\":0,\"maximum\":255}}]}";
    return "{\"type\":\"string\"}";
}

/// What a map's entries are of, a struct of a `key` and a `value`, or null
/// where `T` is no map.
fn entriesOf(comptime T: type) ?type {
    if (containers.map(T) != null) return T.KV;
    if (descriptor.has(T, "StrandKey") and @hasField(T, "items")) return @typeInfo(@FieldType(T, "items")).pointer.child;
    return null;
}
/// The integer a key is the digits of, or null.
fn keyInteger(comptime K: type) ?type {
    if (scalars.kind(K)) |k| return if (k == .text) null else scalars.Representation(K);
    return if (@typeInfo(K) == .int) K else null;
}

fn maxItems(comptime policy: descriptor.Value) []const u8 {
    if (policy.max_len == std.math.maxInt(usize)) return "";
    return std.fmt.comptimePrint(",\"maxItems\":{d}", .{policy.max_len});
}

fn nullable(comptime s: []const u8) []const u8 {
    // `{"type":"x"}` alone becomes `{"type":["x","null"]}`; anything else is
    // `anyOf` with null.
    const prefix = "{\"type\":\"";
    if (std.mem.startsWith(u8, s, prefix)) {
        const end = std.mem.findScalarPos(u8, s, prefix.len, '"').?;
        if (std.mem.eql(u8, s[end + 1 ..], "}") and !std.mem.eql(u8, s[prefix.len..end], "null"))
            return "{\"type\":[\"" ++ s[prefix.len..end] ++ "\",\"null\"]}";
    }
    if (inside(s).len == 0) return s;
    return "{\"anyOf\":[" ++ s ++ ",{\"type\":\"null\"}]}";
}

fn integer(comptime min: anytype, comptime max: anytype) []const u8 {
    return std.fmt.comptimePrint("{{\"type\":\"integer\",\"minimum\":{d},\"maximum\":{d}}}", .{ min, max });
}

/// A number field held to its `range`, which lies within its type. A bound
/// that is infinite holds back no number JSON has, and has no spelling in it.
fn numberIn(comptime F: type, comptime range: anytype) []const u8 {
    if (@typeInfo(F) == .float) {
        const least = if (finite(range.min)) std.fmt.comptimePrint(",\"minimum\":{d}", .{range.min}) else "";
        const most = if (finite(range.max)) std.fmt.comptimePrint(",\"maximum\":{d}", .{range.max}) else "";
        return "{\"type\":\"number\"" ++ least ++ most ++ "}";
    }
    return integer(@max(range.min, std.math.minInt(F)), @min(range.max, std.math.maxInt(F)));
}

fn finite(comptime bound: anytype) bool {
    return @typeInfo(@TypeOf(bound)) != .float or std.math.isFinite(bound);
}

fn bounds(comptime R: type) []const u8 {
    return integer(std.math.minInt(R), std.math.maxInt(R));
}

/// `s` as a JSON string, at compile time.
fn string(comptime s: []const u8) []const u8 {
    var out: []const u8 = "\"";
    for (s) |c| out = out ++ switch (c) {
        '"' => "\\\"",
        '\\' => "\\\\",
        '\n' => "\\n",
        '\r' => "\\r",
        '\t' => "\\t",
        0...8, 11, 12, 14...31 => std.fmt.comptimePrint("\\u{x:0>4}", .{c}),
        else => &[_]u8{c},
    };
    return out ++ "\"";
}

/// The name a recursive type goes under in `$defs`: the last part of its
/// type name, with the index after it when another recursive type ends the same.
fn defName(comptime recursive: []const type, comptime index: usize) []const u8 {
    const short = shortName(recursive[index]);
    for (recursive, 0..) |R, i| if (i != index and std.mem.eql(u8, shortName(R), short))
        return std.fmt.comptimePrint("{s}{d}", .{ short, index });
    return short;
}

fn shortName(comptime T: type) []const u8 {
    const full = @typeName(T);
    var start: usize = 0;
    var depth: usize = 0;
    for (full, 0..) |c, i| switch (c) {
        '(' => depth += 1,
        ')' => depth -= 1,
        '.' => if (depth == 0) {
            start = i + 1;
        },
        else => {},
    };
    var name: []const u8 = "";
    for (full[start..]) |c| name = name ++ if (std.ascii.isAlphanumeric(c) or c == '_') &[_]u8{c} else "_";
    return name;
}

/// The struct and union types reachable from `T` that reach themselves.
fn findRecursive(comptime T: type, comptime stack: []const type, comptime found: []const type) []const type {
    for (stack) |S| if (S == T) return if (containsType(found, T)) found else found ++ .{T};
    if (descriptor.has(T, "strand_json_schema") or descriptor.has(T, "StrandRawFormat")) return found;
    if (scalars.kind(T) != null or descriptor.spelled(T, .normal)) return found;
    var result = found;
    if (entriesOf(T)) |E| {
        for (@typeInfo(E).@"struct".field_types) |F| result = findRecursive(F, stack ++ .{T}, result);
        return result;
    }
    switch (@typeInfo(T)) {
        inline .optional, .array, .vector => |i| result = findRecursive(i.child, stack, result),
        .pointer => |i| result = findRecursive(i.child, stack, result),
        .@"struct" => |i| for (i.field_types) |F| {
            result = findRecursive(F, stack ++ .{T}, result);
        },
        .@"union" => |i| for (i.field_types) |F| {
            result = findRecursive(F, stack ++ .{T}, result);
        },
        else => {},
    }
    return result;
}

fn containsType(comptime items: []const type, comptime item: type) bool {
    for (items) |x| if (x == item) return true;
    return false;
}
