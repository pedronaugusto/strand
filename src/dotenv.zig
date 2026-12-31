//! .env files on the shared core, read as python-dotenv reads them:
//! `KEY=value` and `export KEY=value` lines, values unquoted or in single or
//! double quotes across lines, comments. `${NAME}` is text, or a value where
//! `ParseOptions.variables` says of what.
const api = @import("dotenv/api.zig");
pub const Format = api.Format;
pub const capabilities = api.capabilities;
pub const Parsed = api.Parsed;
pub const Variables = api.Variables;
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
/// A file edited in place, its comments and layout kept.
pub const Edit = @import("dotenv/edit.zig").Edit;
pub const EditOptions = @import("dotenv/edit.zig").EditOptions;
