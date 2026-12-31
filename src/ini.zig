//! INI documents on the shared core, in Python configparser's dialect unless
//! another is given: `[section]` headers, `key = value` lines, comments,
//! values continued on indented lines. The dialect says whether values refer
//! to others, `%(name)s` or `${name}`, and whether a section gives its keys to
//! the rest.
const api = @import("ini/api.zig");
pub const Format = api.Format;
pub const capabilities = api.capabilities;
pub const Dialect = api.Dialect;
pub const Interpolation = api.Interpolation;
pub const Value = api.Value;
pub const Member = api.Member;
pub const Part = api.Part;
pub const Parsed = api.Parsed;
pub const ParseOptions = api.ParseOptions;
pub const ParseError = api.ParseError;
pub const parse = api.parse;
pub const parseOwned = api.parseOwned;
pub const parseOver = api.parseOver;
pub const parseOverOwned = api.parseOverOwned;
pub const parseLeaky = api.parseLeaky;
pub const parseLeakySeeded = api.parseLeakySeeded;
pub const WriteOptions = api.WriteOptions;
pub const WriteError = api.WriteError;
pub const write = api.write;
/// A document edited in place, its comments and layout kept.
pub const Edit = @import("ini/edit.zig").Edit;
pub const EditOptions = @import("ini/edit.zig").EditOptions;
