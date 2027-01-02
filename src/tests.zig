//! Test assembly above the public API and its consumers, in parts that compile apart: each
//! part is a test binary of its own (build.zig's `test_parts`, `test_part` naming one, or none
//! for all), so their compiles run side by side, where one module of them all was one LLVM
//! module, optimized on one thread (ReleaseSafe 7 minutes on a Mac, past 20 on a hosted runner).
const std = @import("std");
const part = @import("test_part").name;

/// Whether this binary holds the part `name`.
fn holds(comptime name: []const u8) bool {
    return part.len == 0 or std.mem.eql(u8, part, name);
}

test {
    // The core, its seeds, scalars, edits and what every format shares.
    if (comptime holds("core")) {
        _ = @import("strand.zig");
        _ = @import("core_test.zig");
        _ = @import("seed_test.zig");
        _ = @import("format_contract_test.zig");
        _ = @import("scalars_test.zig");
        _ = @import("spelling_test.zig");
        _ = @import("map_test.zig");
        _ = @import("over_test.zig");
        _ = @import("value_test.zig");
        _ = @import("flatten_test.zig");
        _ = @import("untagged_test.zig");
        _ = @import("edit_test.zig");
        _ = @import("testing/edit_props.zig");
        _ = @import("raw_test.zig");
        _ = @import("members_test.zig");
        _ = @import("json_schema_test.zig");
        _ = @import("tagging_test.zig");
        _ = @import("clone_test.zig");
        _ = @import("testing/keep_test.zig");
        _ = @import("jcs_test.zig");
        _ = @import("versioned_test.zig");
        _ = @import("core/edit.zig");
        _ = @import("core/key_index.zig");
        _ = @import("core/frames.zig");
        _ = @import("core/keys.zig");
        _ = @import("core/radix.zig");
    }
    // JSON and its dialects, and JSON-RPC's messages.
    if (comptime holds("json")) {
        _ = @import("json_test.zig");
        _ = @import("jsonc_test.zig");
        _ = @import("json5_test.zig");
        _ = @import("json_stream_test.zig");
        _ = @import("json/Reader.zig");
        _ = @import("testing/json_suite.zig");
        _ = @import("testing/json5_suite.zig");
        _ = @import("json/api.zig");
        _ = @import("jsonrpc_test.zig");
    }
    // JSON read into shapes, with its options, off the tape and streamed alike.
    if (comptime holds("json-shapes")) {
        _ = @import("json_shape_test.zig");
        _ = @import("json_options_test.zig");
        _ = @import("json_write_test.zig");
        _ = @import("json_patch_test.zig");
        _ = @import("json_path_test.zig");
        _ = @import("testing/json_tape_test.zig");
    }
    // JSON Lines: its readers, writers, tails and followers, and the fuzzed properties.
    if (comptime holds("jsonl")) {
        _ = @import("jsonl_test.zig");
        _ = @import("testing/fuzz_test.zig");
        _ = @import("tail_test.zig");
        _ = @import("follow_test.zig");
        _ = @import("jsonl/api.zig");
    }
    // Every other format.
    if (comptime holds("formats")) {
        _ = @import("zon_test.zig");
        _ = @import("zon_tree_test.zig");
        _ = @import("urlencoded_test.zig");
        _ = @import("csv_test.zig");
        _ = @import("ini_test.zig");
        _ = @import("dotenv_test.zig");
        _ = @import("cbor_test.zig");
        _ = @import("msgpack_test.zig");
        _ = @import("toml_test.zig");
        _ = @import("yaml_test.zig");
        _ = @import("xml_test.zig");
        _ = @import("xml_writer_test.zig");
        _ = @import("testing/xml_suite.zig");
        _ = @import("testing/dotenv_suite.zig");
        _ = @import("testing/toml_suite.zig");
        _ = @import("testing/yaml_suite.zig");
        _ = @import("zon/api.zig");
        _ = @import("urlencoded/api.zig");
        _ = @import("csv/text.zig");
        _ = @import("ini/api.zig");
        _ = @import("dotenv/api.zig");
        _ = @import("cbor/api.zig");
        _ = @import("msgpack/api.zig");
        _ = @import("toml/api.zig");
        _ = @import("yaml/api.zig");
        _ = @import("xml/api.zig");
    }
}
