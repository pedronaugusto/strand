//! Source layers, lowest first. Every source has one explicit place.
const gantry = @import("gantry");

pub const layers: []const gantry.rules.Layer = &.{
    .{ .name = "core bounds", .patterns = &.{ "src/core/work.zig", "src/core/context.zig", "src/core/limit.zig", "src/core/radix.zig" } },
    .{ .name = "core key index", .patterns = &.{"src/core/key_index.zig"} },
    .{ .name = "core vocabulary and schema", .patterns = &.{
        "src/core/model.zig",
        "src/core/scalars.zig",
        "src/core/text_form.zig",
        "src/core/containers.zig",
        "src/core/descriptor.zig",
        "src/core/codecs.zig",
        "src/core/edit.zig",
    } },
    .{ .name = "core mapping", .patterns = &.{
        "src/core/entries.zig",
        "src/core/decode.zig",
        "src/core/encode.zig",
    } },
    .{ .name = "core ownership", .patterns = &.{"src/core/owner.zig"} },
    .{ .name = "core parse calls", .patterns = &.{"src/core/calls.zig"} },
    .{ .name = "core public module", .patterns = &.{"src/core.zig"} },
    .{ .name = "core encoder state", .patterns = &.{ "src/core/keys.zig", "src/core/frames.zig", "src/core/whitespace.zig" } },
    .{ .name = "JSON text", .patterns = &.{
        "src/json/text.zig",
        "src/json/control.zig",
        "src/json/member_scan.zig",
        "src/json/indent.zig",
        "src/json/number.zig",
        "src/json/json5.zig",
    } },
    .{ .name = "JSON escapes", .patterns = &.{"src/json/escape.zig"} },
    .{ .name = "JSON wire", .patterns = &.{
        "src/json/Decoder.zig",
        "src/json/Encoder.zig",
        "src/json/Value.zig",
        "src/json/std_value.zig",
        "src/json/route.zig",
        "src/json/members.zig",
        "src/json/lookup.zig",
    } },
    .{ .name = "JSON tape", .patterns = &.{"src/json/tape.zig"} },
    .{ .name = "JSON module", .patterns = &.{"src/json/api.zig"} },
    .{ .name = "JSON canonical form", .patterns = &.{"src/json/canonical.zig"} },
    .{ .name = "JSON schema", .patterns = &.{"src/json/schema.zig"} },
    .{ .name = "JSON patches and queries", .patterns = &.{ "src/json/patch.zig", "src/json/path.zig" } },
    .{ .name = "JSON editing", .patterns = &.{"src/json/edit.zig"} },
    .{ .name = "JSON streams", .patterns = &.{ "src/json/Reader.zig", "src/json/Writer.zig" } },
    .{ .name = "JSON facade", .patterns = &.{"src/json.zig"} },
    .{ .name = "JSON-RPC messages", .patterns = &.{"src/jsonrpc.zig"} },
    .{ .name = "JSONL schema", .patterns = &.{"src/jsonl/versioned.zig"} },
    .{ .name = "records", .patterns = &.{
        "src/jsonl/line.zig",
        "src/jsonl/Buffer.zig",
    } },
    .{ .name = "framing boundaries", .patterns = &.{"src/jsonl/framing.zig"} },
    .{ .name = "line framing", .patterns = &.{
        "src/jsonl/line/reader.zig",
        "src/jsonl/tail.zig",
        "src/jsonl/writer.zig",
    } },
    .{ .name = "typed streams", .patterns = &.{
        "src/jsonl/reader.zig",
        "src/jsonl/decoder.zig",
    } },
    .{ .name = "following", .patterns = &.{
        "src/jsonl/follow.zig",
    } },
    .{ .name = "JSON Lines module", .patterns = &.{"src/jsonl/api.zig"} },
    .{ .name = "JSONL facade", .patterns = &.{"src/jsonl.zig"} },
    .{ .name = "ZON text", .patterns = &.{ "src/zon/text.zig", "src/zon/number.zig" } },
    .{ .name = "ZON wire", .patterns = &.{ "src/zon/Decoder.zig", "src/zon/Encoder.zig" } },
    .{ .name = "ZON module", .patterns = &.{"src/zon/api.zig"} },
    .{ .name = "ZON tree", .patterns = &.{"src/zon/Tree.zig"} },
    .{ .name = "ZON facade", .patterns = &.{"src/zon.zig"} },
    .{ .name = "URL-encoded text", .patterns = &.{"src/urlencoded/text.zig"} },
    .{ .name = "URL-encoded wire", .patterns = &.{ "src/urlencoded/Decoder.zig", "src/urlencoded/Encoder.zig" } },
    .{ .name = "URL-encoded module", .patterns = &.{"src/urlencoded/api.zig"} },
    .{ .name = "URL-encoded facade", .patterns = &.{"src/urlencoded.zig"} },
    .{ .name = "CSV text", .patterns = &.{"src/csv/text.zig"} },
    .{ .name = "CSV wire", .patterns = &.{ "src/csv/Decoder.zig", "src/csv/Encoder.zig" } },
    .{ .name = "CSV module", .patterns = &.{"src/csv/api.zig"} },
    .{ .name = "CSV facade", .patterns = &.{"src/csv.zig"} },
    .{ .name = "INI text", .patterns = &.{"src/ini/text.zig"} },
    .{ .name = "INI wire", .patterns = &.{ "src/ini/Decoder.zig", "src/ini/Encoder.zig", "src/ini/Value.zig" } },
    .{ .name = "INI module", .patterns = &.{"src/ini/api.zig"} },
    .{ .name = "INI editing", .patterns = &.{"src/ini/edit.zig"} },
    .{ .name = "INI facade", .patterns = &.{"src/ini.zig"} },
    .{ .name = ".env text", .patterns = &.{"src/dotenv/text.zig"} },
    .{ .name = ".env wire", .patterns = &.{ "src/dotenv/Decoder.zig", "src/dotenv/Encoder.zig" } },
    .{ .name = ".env module", .patterns = &.{"src/dotenv/api.zig"} },
    .{ .name = ".env editing", .patterns = &.{"src/dotenv/edit.zig"} },
    .{ .name = ".env facade", .patterns = &.{"src/dotenv.zig"} },
    .{ .name = "binary kernels", .patterns = &.{"src/binary/sorted.zig"} },
    .{ .name = "CBOR bytes", .patterns = &.{"src/cbor/wire.zig"} },
    .{ .name = "CBOR wire", .patterns = &.{ "src/cbor/Decoder.zig", "src/cbor/Encoder.zig" } },
    .{ .name = "CBOR values", .patterns = &.{ "src/cbor/Value.zig", "src/cbor/codecs.zig" } },
    .{ .name = "CBOR module", .patterns = &.{"src/cbor/api.zig"} },
    .{ .name = "CBOR facade", .patterns = &.{"src/cbor.zig"} },
    .{ .name = "MessagePack bytes", .patterns = &.{"src/msgpack/wire.zig"} },
    .{ .name = "MessagePack wire", .patterns = &.{ "src/msgpack/Decoder.zig", "src/msgpack/Encoder.zig" } },
    .{ .name = "MessagePack values", .patterns = &.{ "src/msgpack/codecs.zig", "src/msgpack/Value.zig" } },
    .{ .name = "MessagePack module", .patterns = &.{"src/msgpack/api.zig"} },
    .{ .name = "MessagePack facade", .patterns = &.{"src/msgpack.zig"} },
    .{ .name = "TOML text", .patterns = &.{ "src/toml/text.zig", "src/toml/number.zig", "src/toml/temporal.zig" } },
    .{ .name = "TOML syntax", .patterns = &.{"src/toml/syntax.zig"} },
    .{ .name = "TOML wire", .patterns = &.{ "src/toml/Decoder.zig", "src/toml/Encoder.zig" } },
    .{ .name = "TOML values", .patterns = &.{ "src/toml/codecs.zig", "src/toml/Value.zig" } },
    .{ .name = "TOML module", .patterns = &.{"src/toml/api.zig"} },
    .{ .name = "TOML editing", .patterns = &.{"src/toml/edit.zig"} },
    .{ .name = "TOML facade", .patterns = &.{"src/toml.zig"} },
    .{ .name = "YAML text", .patterns = &.{ "src/yaml/scanner.zig", "src/yaml/schema.zig" } },
    .{ .name = "YAML events", .patterns = &.{"src/yaml/parser.zig"} },
    .{ .name = "YAML nodes", .patterns = &.{"src/yaml/document.zig"} },
    .{ .name = "YAML wire", .patterns = &.{ "src/yaml/Decoder.zig", "src/yaml/Encoder.zig" } },
    .{ .name = "YAML values", .patterns = &.{"src/yaml/Value.zig"} },
    .{ .name = "YAML module", .patterns = &.{"src/yaml/api.zig"} },
    .{ .name = "YAML editing", .patterns = &.{"src/yaml/edit.zig"} },
    .{ .name = "YAML facade", .patterns = &.{"src/yaml.zig"} },
    .{ .name = "XML text", .patterns = &.{"src/xml/text.zig"} },
    .{ .name = "XML tokens", .patterns = &.{ "src/xml/Scanner.zig", "src/xml/dtd.zig" } },
    .{ .name = "XML nodes", .patterns = &.{"src/xml/document.zig"} },
    .{ .name = "XML wire", .patterns = &.{ "src/xml/Decoder.zig", "src/xml/Encoder.zig" } },
    .{ .name = "XML values", .patterns = &.{"src/xml/Value.zig"} },
    .{ .name = "XML module", .patterns = &.{"src/xml/api.zig"} },
    .{ .name = "XML writer", .patterns = &.{"src/xml/Writer.zig"} },
    .{ .name = "XML facade", .patterns = &.{"src/xml.zig"} },
    .{ .name = "public", .patterns = &.{
        "src/strand.zig",
    } },
    .{ .name = "benchmark seam", .patterns = &.{"src/seam.zig"} },
};

pub const entries: []const []const u8 = &.{};

pub const modules: []const gantry.NamedModule = &.{
    .{ .name = "strand", .path = "src/strand.zig" },
};
pub const references: []const gantry.rules.ReferenceRule = &.{
    .{
        .name = "named dependencies",
        .unresolved_only = true,
        .except_targets = &.{
            "aegis",
            "airlock",
            "airlock.testing",
            "almanac",
            "builtin",
            "other_aegis",
            "rejection_options",
            "xmlconf_documents",
            "shakedown",
            "test_part",
            "std",
            "testdata",
            "xenoglyph",
        },
    },
    .{ .name = "source siblings", .suffix = ".zig", .relative = true, .except_targets = &.{"src/**"} },
};

pub const required = blk: {
    var count: usize = 0;
    for (layers) |layer| count += layer.patterns.len;
    var paths: [count][]const u8 = undefined;
    var i: usize = 0;
    for (layers) |layer| for (layer.patterns) |path| {
        paths[i] = path;
        i += 1;
    };
    break :blk paths;
};
