//! JSON: bounded parsing into any Zig type, borrowed, owned or on an arena,
//! checked writing, a document read or written a piece at a time, and an object's
//! members or the value at a pointer read off its bytes.
const api = @import("json/api.zig");
pub const Format = api.Format;
pub const capabilities = api.capabilities;
pub const Raw = api.Raw;
pub const Parsed = api.Parsed;
pub const Value = api.Value;
pub const Duplicates = api.Duplicates;
pub const ParseOptions = api.ParseOptions;
pub const ParseError = api.ParseError;
pub const parse = api.parse;
pub const parseOwned = api.parseOwned;
pub const parseOver = api.parseOver;
pub const parseOverOwned = api.parseOverOwned;
pub const parseLeaky = api.parseLeaky;
pub const parseLeakyOwned = api.parseLeakyOwned;
pub const parseLeakySeeded = api.parseLeakySeeded;
pub const Prefix = api.Prefix;
pub const parsePrefixLeaky = api.parsePrefixLeaky;
pub const parseStdValue = api.parseStdValue;
pub const Shape = api.Shape;
pub const Reading = api.Reading;
/// JSONC: read with JSON's options and promises (`parse`, `parseOwned`,
/// `parseLeaky`), and edited in place, its comments kept (`Edit`).
pub const jsonc = struct {
    pub const Format = api.jsonc.Format;
    pub const capabilities = api.jsonc.capabilities;
    pub const Raw = api.jsonc.Raw;
    pub const Value = api.jsonc.Value;
    pub const Parsed = api.jsonc.Parsed;
    pub const Duplicates = api.jsonc.Duplicates;
    pub const ParseOptions = api.jsonc.ParseOptions;
    pub const ParseError = api.jsonc.ParseError;
    pub const parse = api.jsonc.parse;
    pub const parseOwned = api.jsonc.parseOwned;
    pub const parseOver = api.jsonc.parseOver;
    pub const parseOverOwned = api.jsonc.parseOverOwned;
    pub const parseLeaky = api.jsonc.parseLeaky;
    pub const parseLeakyOwned = api.jsonc.parseLeakyOwned;
    pub const parseLeakySeeded = api.jsonc.parseLeakySeeded;
    pub const Shape = api.jsonc.Shape;
    pub const Reading = api.jsonc.Reading;
    pub const Edit = @import("json/edit.zig").Edit;
    pub const EditOptions = @import("json/edit.zig").EditOptions;
};
/// JSON5: read with JSON's options and promises (`parse`, `parseOwned`,
/// `parseLeaky`), and written as JSON is but for the floats JSON has no
/// spelling for (`write`).
pub const json5 = struct {
    pub const Format = api.json5.Format;
    pub const capabilities = api.json5.capabilities;
    pub const Raw = api.json5.Raw;
    pub const Value = api.json5.Value;
    pub const Parsed = api.json5.Parsed;
    pub const Duplicates = api.json5.Duplicates;
    pub const ParseOptions = api.json5.ParseOptions;
    pub const ParseError = api.json5.ParseError;
    pub const parse = api.json5.parse;
    pub const parseOwned = api.json5.parseOwned;
    pub const parseOver = api.json5.parseOver;
    pub const parseOverOwned = api.json5.parseOverOwned;
    pub const parseLeaky = api.json5.parseLeaky;
    pub const parseLeakyOwned = api.json5.parseLeakyOwned;
    pub const parseLeakySeeded = api.json5.parseLeakySeeded;
    pub const Shape = api.json5.Shape;
    pub const Reading = api.json5.Reading;
    pub const WriteOptions = api.json5.WriteOptions;
    pub const WriteError = api.json5.WriteError;
    pub const write = api.json5.write;
};
/// The JSON Canonicalization Scheme (RFC 8785).
pub const jcs = @import("json/canonical.zig");
/// JSONPath (RFC 9535): queries that select values in a document.
pub const path = @import("json/path.zig");
/// JSON Patch (RFC 6902), JSON Merge Patch (RFC 7396), and the patch from one
/// document to another.
pub const patch = @import("json/patch.zig");
/// JSON Schema (2020-12) for the JSON a type is read and written as.
pub const schema = @import("json/schema.zig");
pub const Whitespace = api.Whitespace;
pub const Escape = api.Escape;
pub const WriteOptions = api.WriteOptions;
pub const WriteError = api.WriteError;
pub const write = api.write;
pub const writeObjectOpen = api.writeObjectOpen;
pub const OpenObject = api.OpenObject;
pub const writeString = api.writeString;
pub const InvalidUtf8 = api.InvalidUtf8;
/// A document of any length read as it arrives.
pub const Reader = @import("json/Reader.zig");
/// A document of any length written a piece at a time.
pub const Writer = @import("json/Writer.zig");
pub const kindOf = api.kindOf;
pub const tagOf = api.tagOf;
pub const memberOf = api.memberOf;
pub const memberStringOf = api.memberStringOf;
pub const Members = api.Members;
pub const Member = api.Member;
pub const MembersOptions = api.MembersOptions;
pub const MembersError = api.MembersError;
pub const intOf = api.intOf;
pub const lookup = api.lookup;
pub const LookupOptions = api.LookupOptions;
pub const LookupError = api.LookupError;
pub const indexOfControl = api.indexOfControl;
