# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.22.0] - 2027-01-02

### Breaking

- `json.Whitespace` and `xml.Whitespace` are one type, where each was a type of its own: code that tells the two
  apart, by a `switch` on the type say, sees one. The layouts and their names are as they were
  (`json.WriteOptions.whitespace`, `xml.WriteOptions.whitespace`), and `json.Whitespace.unit` is what a line is
  indented by for each level it is in.

### Added

- `lint_rules`: in a program that imports strand, glint's rule `ST001` names each use of `std.json`'s parsing, scanner,
  `Value` and `Stringify` and of `std.zon.parse` and `std.zon.stringify`, and the strand declaration that does it. Uses in
  tests are not named.
- `zon.Tree`: a ZON document as the syntax tree Zig's own parser makes of it, for a reader that asks for the fields it
  knows and lets the rest be, as Zig reads a `build.zig.zon`. It holds the document to a size and a depth before it is
  parsed, and says what is wrong and where.

### Changed

- A record read strictly is compiled once for each reader and not twice: the path that merges and keeps nulls is compiled
  only where a reading can take it. A program that reads many types compiles in less memory.
- The documentation says what `json.Value` answers to a YAML tag since 0.21.0: `error.UnexpectedType`, as to a CBOR tag,
  where a type that asks for no tag answers `error.UnsupportedValue`.
- Developed on preflight 0.31.0.

## [0.21.1] - 2027-01-02

### Changed

- Pins airlock 0.11.1; developed on preflight 0.28.0.

## [0.21.0] - 2027-01-01

### Breaking

- `yaml.Value` has one more kind, `tagged`: an exhaustive `switch` over it names it. A document with a tag the core schema
  lacks (`!Ref`, `!!binary`) is read as a `yaml.Value`, the tag kept beside its value, where it was
  `error.UnsupportedValue`; `untagged` is the value alone, and `get`, `field` and `pointer` look through a tag. A type that
  asks for no tag refuses one as before, and a member that is skipped may have one.

### Added

- `json.WriteOptions.escape` (`json.Escape`): `.html` writes `<`, `>`, `&`, U+2028 and U+2029 as `\uXXXX`, and `.non_ascii`
  every character past U+007F, in `json.write`, `json.json5.write`, `json.writeObjectOpen` and `json.Writer`.
- `json.WriteOptions.sort_names`: every object's members in the order of their names' bytes.
- `json.patch`: JSON Patch (`Operation`, `apply`), JSON Merge Patch (`merge`), and the JSON Patch from one `json.Value` to
  another (`diff`).
- `json.path`: JSONPath queries (RFC 9535) over a `json.Value`, each value selected with its Normalized Path and its JSON
  Pointer. `match` and `search` take the caller's regular expression engine (`json.path.Matcher`).
- `ini.Edit` and `dotenv.Edit`: an INI document or a .env file changed in place by JSON Pointer, its comments, blank lines and
  spacing kept.
- `parseOver` and `parseOverOwned`, in every format but CSV: a value with what a document names in its place, as a new
  value, the one given left as it was. `core.Over` is the seed they read with.
- `xml.Writer`: a document written a piece at a time, elements, attributes, text, CDATA sections, comments, processing
  instructions and whole values, and the tokens of an `xml.Scanner` copied.
- A YAML tag names a union's arm: `!wait 3` is read as `wait: 3` is, for any union told by its arm's name, and
  `yaml.WriteOptions.unions = .tag` writes arms so. A local tag is the name after its `!`, any other the whole of it.
- `yaml.Edit` edits a document with tags the core schema lacks.
- `tagText` of the accesses a `strandDeserialize` and a `strandSerialize` are handed: a tag that is text, in YAML.
- `jsonrpc.DecodeOptions.invalid_unicode` and `json.MembersOptions.invalid_unicode`: `.replace` reads a message, or an
  object's members, with a lone surrogate escape or a byte that is not UTF-8 in its text, as
  `json.ParseOptions.invalid_unicode` reads a value. A method and an error's message have U+FFFD in its place; `params`,
  `result` and `data` are as written. An id that is not Unicode is refused still.

### Changed

- Developed on preflight 0.28.0.

### Fixed

- `yaml.Edit` parts the colon it writes from a key that ends with the name of a tag, an anchor or an alias, in a flow mapping:
  a value given to the key of `{? !}` makes it `{? ! : 5}`.
- A set of types that hold each other from many places, as a whole protocol's do, compiles: each is gone over once to check
  it, to name its errors and to copy it. Every way there is to a type was gone, and a few hundred types ended in "evaluation
  exceeded 1000000 backwards branches".

## [0.20.0] - 2026-12-31

### Breaking

- `json.MembersError` has `OutOfMemory` and `AllocationLimit`, which only a `json.Members` under `MembersOptions.raw = .syntax` fails with: an exhaustive `switch` over it names them. `json.Members.next`, `json.Members.finish` and `json.Members.Phase.failed` have that set.

### Added

- `json.ParseOptions.raw` and `json.WriteOptions.raw` (`core.RawCheck`, `core.Acceptance.raw`): what a `json.Raw` is held to. `.strict`, the default, is what every value is; `.syntax` takes any JSON, with a member given twice, nested however deep and with numbers however long, while what is read into any other type stays as strict as it is. Such a value is checked without a call a level: a bit for each, 1024 of them on the stack and the rest on the operation's allocator.
- `core.Request.ahead`: the event a backend is asked for is only looked at, for a value that may be kept as its bytes.
- `json.MembersOptions.raw`, the same for the values `json.Members` passes over, and `json.MembersOptions.gpa` for the bits of one nested past 1024 levels.
- `lexeme` of the access a `strandSerialize` is handed: `raw` of a scalar's spelling, held to the limits under either check.
- `json.parseLeakyOwned`, and `json.jsonc`'s and `json.json5`'s: `parseLeaky` with every string copied onto the arena, for an input that is gone before its value is.

### Changed

- Reading a union takes the stack of the arm it reads. In a build without optimisation it took that of every arm the union has, 197 KiB for one of twenty arms, most of what a small task's stack is.
- Pins preflight 0.27.3.

## [0.19.0] - 2026-12-29

### Breaking

- `as` on a field that it cannot spell, `.as = .text` on an integer or `.as = .bytes` on a record, is refused when it is compiled, and `core.describe` says why. It was passed over. Take it off the field.
- A type that declares `text_form` is read and written as its text, where one that is no aegis scalar was read and written by its fields: almanac's `Date`, `Time`, `DateTime` and `Span` are strings now.
- `xml.parse`, `parseOwned` and `parseLeaky` read a document as a map (`core.Pairs`, and any type whose `strandDeserialize` calls `readPairs` or `begin(.map)`) from what its root holds, which is what `xml.write` writes for it. It was one entry, the root's name to what the root holds: read a union, or an `xml.Element`, where the root's name is wanted.
- A tuple's `comptime` field is read, in every format, as the element it is written as and `json.schema.of` says it is: `struct { comptime u8 = 1, bool }` is `[1,true]`, where it was read from `[true]`. An element that is not the constant is `error.UnexpectedType`.
- A list longer than `core.Limits.container_items` is `error.ItemLimit` from every parse, `json.parse` and `cbor.parse` of an array of no stated length among them, which gave `error.LengthLimit`: that is a field's own `max_len`.
- What `as` takes, `Representation`, has three more values, `base64`, `base64url` and `hex`: a `switch` over it names them.
- `jsonl.LineReader` counts in one private field, `strand.jsonl.LineReader.oversized_tally`, in place of the private field `strand.jsonl.LineReader.oversized_counted`. It has two more, `strand.jsonl.LineReader.begun` and `strand.jsonl.LineReader.marked`, and `jsonl.Reader(T)` and `csv.Reader(T)` one each, `joining`. `jsonl.Tail(T)` has one more, `unparsed`, and `jsonl.Follower(T)` too, `behind`, and `jsonl.Decoder(T)` two, `unparsed` and `recovered`.

### Added

- Types by their own text, in every format: a type with `parse(text)` and `format(self, writer)` is a string where it declares `pub const text_form = .{ .max_len = n };` or its field says `.as = .text`, through optionals, lists and the values of a map. What its `parse` refuses is `error.SyntaxError`; text longer than `max_len` is `error.LengthLimit`, unread. A type with only one of the two is only read or only written. TOML's own dates are read by such a type. The JSON Schema is a string's, with `text_form.schema_format` as its `format` where that is given.
- std's hash maps as fields and as whole documents, in every format: `std.StringHashMapUnmanaged`, `std.AutoHashMapUnmanaged`, `std.array_hash_map.String` and `.Auto`, and either kind with a context that has no state. A key given twice is `error.DuplicateField`, or its first or last value is kept, as the parse says. A map that holds its allocator is refused when it is compiled, with the name of the one to use. `core.clone`, defaults, `.omit = .default_value` and `.duplicates = .merge` take them too.
- Map keys that are enums, integers or types that spell themselves, in the formats whose keys are all text (JSON, ZON, TOML, XML, INI, .env, urlencoded, CSV), `core.Pairs` included: a name, plain decimal digits, or the type's text.
- `json.schema.of` takes maps, `core.Pairs` and std's: `additionalProperties`, with `propertyNames` where not every text is a key.
- Bytes as text that stands for them, in every format: `.as = .base64` (written with its padding), `.base64url` (without) and `.hex` (lower case) on slices and arrays of bytes, and lists and maps of them. Padding is read there or not and hexadecimal in either case; anything else that stands for no bytes is `error.SyntaxError`. CBOR and MessagePack write the bytes themselves and read either. The JSON Schema names the `contentEncoding`.
- `.flatten = true` on a field, in every format: a record's members stand among its parent's, and a map with `[]const u8` keys, `core.Pairs` or one of std's, keeps the members no field names. Names are checked for a collision when they are compiled and for a repeat when they are read. CSV reads what a map keeps and cannot write it. The JSON Schema has the members as properties and what is kept as `additionalProperties`.
- `.untagged = true` on a union: written as what its arm holds alone, and read as the first arm the value fits, in JSON, JSON5, ZON, TOML, YAML, XML, CBOR and MessagePack. The other formats refuse it when it is compiled, `json.tagOf` too. The JSON Schema is `anyOf` the arms.
- `ini.Dialect.interpolation`: `.basic` puts the value of a key in place of `%(name)s`, `.extended` in place of `${name}` and `${section:name}`, as configparser's two interpolations do, and a write in such a dialect doubles their signs. `ini.Dialect.default_section`: the section whose keys every other has where it gives none, configparser's `[DEFAULT]`. Off unless named. `ini.Interpolation` is the kinds.
- `dotenv.ParseOptions.variables`: `${NAME}` and `${NAME:-default}` expanded in values that are not in single quotes, by the keys above them (`.file`) or by those and a map of names (`.environment`). Off unless asked. `dotenv.Variables` is the kinds.
- `csv.Dialect.uneven`, `.comment`, `.trim`, `.escape` and `.quote_all`: rows of fewer or more fields than the header, comment lines, white space around fields taken off, a byte that escapes the one after it, and every field written quoted but a null. `csv.parse`, `csv.write`, `csv.Reader` and `csv.Writer` take them, all off unless set, and what is written in a dialect reads back in it.
- `jsonl.LineReader.Options.oversized_escape`, `jsonl.LineReader.oversizedEscaped` and `jsonl.LineReader.oversizedFirst`: in a line refused as too long, a byte that keeps the next from being counted, whether the line ended in one, and what the line began with.
- `jsonl.LineReader.giveBack` and `jsonl.LineReader.takeBack`: a line its caller had no memory for is what the next `next` returns again.
- `core.Capabilities.binary`: a format has bytes apart from text.
- `csv.WriteOptions.gpa`, for text past 1 KiB that a type's own `format` makes or that stands for bytes. With none such a value is `error.OutOfMemory`, as in every format that takes a `gpa`.
- `core.Capabilities.tagged_text`: a format's own values that have a text come as a tag and that text.
- `json.lookup`: the value at a JSON Pointer (RFC 6901) in a document's bytes, as a `json.Raw`, read and checked up to its end with nothing allocated.
- `json.Value.get`, `json.Value.pointer` and `json.Value.eql`, which compares numbers by value whatever their spelling. `toml.Value.pointer`, `yaml.Value.pointer`, `cbor.Value.get`, `cbor.Value.pointer`, `msgpack.Value.get` and `msgpack.Value.pointer`.
- `json.Reader`, one JSON document read off a `*std.Io.Reader` as it arrives: by token, by member and element, or a value at a time as a type, with only that value held. `json.Writer`, one document written the same way, minified or indented.
- `yaml.ParseOptions.merge_keys`: a mapping's `<<` gives it the members it lacks of the mapping, or mappings, it names. A quoted `<<` is a string, a member as any other is, in a mapping that merges and in one that is merged. What is merged counts against the limits as written members do.
- YAML's `yes`, `no`, `on` and `off` are read where the type is a `bool`, and are strings anywhere else.
- `yaml.WriteOptions.block_text`, on by default: see Changed.
- `core.edit.valueAt`, `core.edit.elementAt` and `core.edit.Token.byte`, to walk a value of the caller's own by a pointer, and `core.sameEntries`, to compare two lists of `core.Pair` in any order.

### Fixed

- After `error.OutOfMemory` no part of a line is lost: `csv.Reader.next` goes on with the row or the header there was no memory to read, over however many lines it is, `jsonl.Reader(T).next`, `nextRaw` and `parse` with the record there was no memory to read or to parse, a pretty one included, and `jsonl.LineReader.next` with the line. `jsonl.Tail(T).prev`, `prevRaw` and `last` go on with the line there was no memory to read or to parse. `jsonl.LineReader.join` with the same arguments goes on with the join; `next` in its place returns the line that was to be joined. `jsonl.Decoder(T).push` and `finish` go on with the line there was no memory to parse, and `fault` names no such line.
- `yaml.Edit.set` with an empty pointer: a mapping or a sequence put in place of a root that is indented starts every line at the root's column, so it reads back as the value given.
- `jsonl.Tail` with `record_separator` leaves a byte-order mark at the start of the file out of the line it is on, as `jsonl.Reader` does: `skipped` does not count it as a torn record and `fault` does not name its line.
- A read that fails before a byte-order mark is read whole leaves the mark for the next call of `jsonl.LineReader.next`, `jsonl.Reader(T).next`, `jsonl.Follower(T).next` and `csv.Reader(T).next`: it is no part of the first line.
- After a read that is canceled or fails, `jsonl.Follower(T).next` goes back to the start of the line that read was in and gives it whole, in its place, counting a torn or refused record once, and so it does after `error.OutOfMemory`. `jsonl.Follower(T).checkpoint` taken then is that line's start, and so is `jsonl.LineReader.recordStart`.
- A float written in hexadecimal, octal or binary digits is the nearest one however many digits it has, and one halfway between two is the even one: JSON5's `0x`, ZON's literals with a point or an exponent, YAML's `0x` and `0o`, of which `yaml.parse` refused those past 128 bits. `.exact = true` takes each that the type holds and refuses the rest, and in ZON a decimal of more digits than an `f128` keeps too.
- A ZON hexadecimal literal with a point or an exponent is read into an integer by its digits, so that one of more than 113 bits is the number written.
- An `xml.Element` field whose element begins with text or an attribute is `error.UnexpectedType`, where it was an element named `$text` or `@name`, which `xml.write` refuses.
- A zero is read into an integer whatever its exponent, in JSON, JSON5 and the formats that read numbers as JSON does: `0e99999999999999999999` was `error.NumberOutOfRange`.
- `json.schema.of`, for what is read, names the aliases of an enum constant beside its name.
- `json.schema.of` leaves out the bound of a float's `range` that is infinite, which JSON has no number for.
- `core.Diagnostics` of an XML document in UTF-16 with half of a surrogate pair or an odd number of bytes say where that is, which was the start of the document.
- `jsonl.Decoder(T).Options.recovery_bytes` bounds what is passed over of one line, over all the pushes it comes in: `error.RecoveryLimit` comes after as many bytes however the input is cut.
- An array of bytes with `.as = .text` is read in CSV, INI, .env, urlencoded and XML, which refused it with `error.UnexpectedType`, and in YAML where its text looks like a number.

### Changed

- `yaml.write` and `yaml.writeStream` write a string of several lines as a literal block (`|`) where one holds it, and not double-quoted on one line; `.block_text = false` writes it as before. A string `<<` is quoted, which a reader of merge keys would merge.
- `yaml.write`, `yaml.writeStream` and `yaml.Edit` quote the strings and keys `yes`, `no`, `on` and `off`, in the three cases YAML 1.1 has them in, which were written plain: they are read as a boolean where one is asked for.
- `dotenv.write` puts a value with a `$` in single quotes, where it was unquoted or in double quotes: a reader that expands variables reads it as it is. It is in double quotes still where it has a carriage return.
- Upgrading from 0.17, which 0.18.0's section left out: `json.Accept.duplicates` is `json.ParseOptions.duplicates`, a `json.Duplicates` (it was a `?core.Duplicates`), so give a variable that holds one the new type; `.reject`, `.first` and `.last` are written as before. No options have `json.Accept.nulls`, so leave `.nulls = .refuse` out.
- Pins aegis 0.7.0, airlock 0.11.0, xenoglyph 0.8.0 and almanac 0.3.0.

## [0.18.0] - 2026-12-25

### Breaking

- `json.parse`, `json.parseOwned`, `json.parseLeaky`, `json.parseLeakySeeded`, `json.parsePrefixLeaky`, `json.parseStdValue` and `json.Raw.parse` lose their `accept` argument; its fields are in `json.ParseOptions`, given at run time. `parse(T, gpa, bytes, .{ .ignore_unknown_fields = true }, .{ .limits = l })` is `parse(T, gpa, bytes, .{ .ignore_unknown_fields = true, .limits = l })`.
- `json.Accept` is gone: `json.ParseOptions`, and `json.Reading` for what changes the code compiled. `.duplicates = .merge` is `json.Reading(.{ .duplicates = .merge })`, `.duplicates = null` is `json.Reading(.{ .duplicates = .by_type })` and `.nulls = .keep` is `json.Reading(.{ .nulls = .keep })`.
- `json.ParseError(T, accept)` is `json.ParseError(T)`.
- `json.jsonc.parse`, `json.jsonc.parseOwned`, `json.jsonc.parseLeaky`, `json.jsonc.parseLeakySeeded`, `json.json5.parse`, `json.json5.parseOwned`, `json.json5.parseLeaky` and `json.json5.parseLeakySeeded` lose `accept` as `json`'s do; `json.jsonc` and `json.json5` now declare what every format does.
- `jsonl.Reader`, `jsonl.Tail`, `jsonl.Follower` and `jsonl.Decoder` take `T` alone; another shape is `jsonl.Reading(shape).Reader(T)`.
- `jsonl.Writer.initBounded` is `init` with `.bound = .{ .gpa = gpa, .max_line_bytes = .fromRaw(n) }`.
- `jsonl.Writer.initFileBounded` is `initFile` with `.writer.bound`; `jsonl.Writer(T).initFile` takes `FileOptions`, whose `writer` is the `Options`. `jsonl.Writer(T).file` holds the file's writer with its sync policy: `file.?` is `file.?.writer`.
- `jsonl.Writer.Options.sync` is `FileOptions.sync`: only a writer over a file can be asked to sync.
- `json.WriteOptions.scratch`, `zon.WriteOptions.scratch`, `urlencoded.WriteOptions.scratch`, `ini.WriteOptions.scratch`, `dotenv.WriteOptions.scratch` and `jsonl.Writer.Options.scratch`, each a `[]u8`, are `gpa: ?Allocator` of the same options. A caller with a fixed buffer passes a `std.heap.FixedBufferAllocator`'s.
- `toml.WriteOptions.allocator`, `yaml.WriteOptions.allocator` and `xml.WriteOptions.allocator` are `gpa`; `toml.WriteOptions` has no default for it, as before.
- `cbor.WriteOptions.allocator` and `msgpack.WriteOptions.allocator` are gone: the sorted profiles carry it, `.profile = .{ .deterministic = gpa }`. `cbor.Profile` and `msgpack.Profile` are unions for it, `cbor.Profile.deterministic`, `cbor.Profile.length_first` and `msgpack.Profile.deterministic` each with an allocator; `cbor.Profile.preferred` and `msgpack.Profile.compact` hold nothing and are written as they were.
- `core.acquireLeaky` takes `AcquisitionOptions` in place of `Limits`: `.{ .limits = limits }`.
- `urlencoded.write` reports `error.OutOfMemory` where it has no memory for a value that needs some, and `error.AllocationLimit` only past `limits.allocation_bytes`; it was `AllocationLimit` for both.
- `cbor.Entry`, `msgpack.Entry`, `toml.Entry` and `yaml.Entry` are each `core.Pair` of a key and a value, with the fields they had, where each was a type of its own: code that tells the two types apart, by a `switch` on the type say, sees one. The values that hold them are read as they were (`cbor.Value.map`, `msgpack.Value.map`, `toml.Value.table`, `yaml.Value.mapping`, `cbor.Entry.key`, `cbor.Entry.value`, `msgpack.Entry.key`, `msgpack.Entry.value`, `toml.Entry.key`, `toml.Entry.value`, `yaml.Entry.key`, `yaml.Entry.value`).
- `cbor.write` in `.deterministic` and `.length_first`, and `msgpack.write` in `.deterministic`, refuse a `Raw` with `error.UnsupportedValue`, where its bytes went out as they were, whatever their encoding, and the document was not deterministic. Parse the `Raw` as a `cbor.Value` or a `msgpack.Value` and write that.
- `core.edit.lineStart`, `core.edit.lineEnd` and `core.edit.indentation` are methods of `core.edit.Syntax`, which says how a format's text falls into lines and comments: `core.edit.lineStart(text, at)` is `syntax.lineStart(text, at)`.
- `core.edit.Text.spliced` is gone: `core.edit.applied` makes the text of any number of splices.
- `yaml.Value` has one more arm, `number`: a number neither an `i128` nor an `f64` holds, as it is spelled. A `switch` over a value that names every arm names it too; written to another format than YAML it is `error.NumberOutOfRange`.
- `jsonl.Writer(T).Error` has `error.Canceled`: a sync the task's cancel stopped, which was `error.SyncFailed` and stopped the writer for good. The records are in the file, unsynced, the writer takes more, and the next sync covers them. A `switch` that names every error of a call names it too (`jsonl.Writer(T).write`, `jsonl.Writer(T).writeAll`, `jsonl.Writer(T).flush`, `jsonl.Writer(T).sync`).
- `xml.Scanner.open` holds the names of the elements open, each a `[]const u8`, where it held where each stood in the input.
- But for the options above, a call of these parses and writes compiles as before: what one can fail with is written `ParseError(T)` or `WriteError(T)` of its format, the same errors under a name, and `json.json5.write` takes `json.json5.WriteOptions`, which is `json.WriteOptions` (`cbor.parse`, `cbor.parseOwned`, `cbor.parseLeaky`, `cbor.parseLeakySeeded`, `csv.parse`, `csv.parseOwned`, `csv.parseLeaky`, `csv.parseLeakySeeded`, `dotenv.parse`, `dotenv.parseOwned`, `dotenv.parseLeaky`, `dotenv.parseLeakySeeded`, `ini.parse`, `ini.parseOwned`, `ini.parseLeaky`, `ini.parseLeakySeeded`, `msgpack.parse`, `msgpack.parseOwned`, `msgpack.parseLeaky`, `msgpack.parseLeakySeeded`, `toml.parse`, `toml.parseOwned`, `toml.parseLeaky`, `toml.parseLeakySeeded`, `urlencoded.parse`, `urlencoded.parseOwned`, `urlencoded.parseLeaky`, `urlencoded.parseLeakySeeded`, `xml.parse`, `xml.parseOwned`, `xml.parseLeaky`, `xml.parseLeakySeeded`, `yaml.parse`, `yaml.parseOwned`, `yaml.parseLeaky`, `yaml.parseLeakySeeded`, `yaml.parseStream`, `yaml.parseStreamOwned`, `yaml.parseStreamLeaky`, `zon.parse`, `zon.parseOwned`, `zon.parseLeaky`, `zon.parseLeakySeeded`, `csv.write`, `csv.Writer(Row).write`, `dotenv.write`, `ini.write`, `toml.write`, `toml.writeValue`, `zon.write`).

### Added

- `strand.jsonrpc`: JSON-RPC 2.0's messages, read off their bytes and written, without I/O. `decode` tells a request, a notification, a result and a failure apart and hands on `params`, `result` and `data` as they were written; `decodeBatch` reads a batch's elements each on its own; a member given twice is refused, in a message or in its error object; `Diagnostics` holds the code and the id to answer a refused message with; the writers take the structs `decode` gives.
- `json.Reading(shape)`, `json.jsonc.Reading(shape)`, `json.json5.Reading(shape)` and `jsonl.Reading(shape)`: the same namespace with members merged or left to each type's `strand.duplicates`, or with nulls kept.
- A `json.Value` is read from CBOR and MessagePack with its numbers, which were `error.UnexpectedType`: an integer as its decimal digits, a float as the shortest spelling that reads back as it. A NaN or an infinity is `error.UnsupportedValue`, and a float no `f64` holds `error.InexactNumber`.
- A `json.Value` is written to every format that has its shapes, where only JSON's compiled: a number spelled as an integer is written as one, any other as an `f64`, and one out of the format's range is `error.NumberOutOfRange`.
- Every format names what a parse and a write of a type can fail with, `ParseError(T)` and `WriteError(T)`; `csv.Writer(Row)` names `Error`.
- `core.edit.List`: which comma, comments, line breaks and indentation go with an entry between brackets, given the positions a format's reader found and its `core.edit.Syntax`: the splices that add one or take some out.
- `core.Capabilities.repeated_members`: a format says that an item of a sequence is a member of its own, its key given again.

### Changed

- Pins airlock 0.9.0, aegis 0.6.0, xenoglyph 0.7.0 and almanac 0.2.0.
- A parse's options no longer select code: a program that reads one type under two sets of options compiles one parse of it.
- `core.acquireLeaky` reads under the acceptance it is given and fills its diagnostics, as `core.acquire` does.
- A write that needs memory past its own storage gives all of it back before it returns.
- A JSON parse of up to about a kilobyte, a log line's, maps no memory: its tape is written on the stack. Each made some eleven system calls.
- A map's entries are allocated once where the format gives its count (CBOR, MessagePack, TOML, YAML, INI, .env, CSV), where they grew by doubling, and a dynamic CBOR, MessagePack, TOML or YAML value holds the pairs read, not a copy of them.
- CBOR's text is checked for UTF-8 once.
- YAML scalars and comments are read by runs of text, where each character went through every check and was copied on its own once a scalar had an escape. A quoted string's length is counted without writing it, the string is written in the pieces between its escapes, and whether a record's field name is plain is decided when it is compiled.
- XML text is written after one look at it, a run at a time whatever it holds, where a line break, a tab, an escape or a character past ASCII gave the rest of it four; a start tag's attributes are walked once after they are checked but where they declare a namespace.
- A ZON string with an escape has its length counted without writing it, and is copied a run at a time between its escapes.
- `jsonl.Tail` reads a line longer than a block in work its length asks for: each block it read moved all of the line held so far, and looked through it again.
- A TOML key is hashed and looked for once as it is read, a number that its length alone keeps in range is converted once, by what reads it, and a string written is held in its quoted length, where each took at least 131 bytes until the document was whole.
- A JSONC edit reads each container on its pointer's way once and checks the text it makes in one pass that allocates nothing for it, where a member added read the document up to six times and then wrote its tape.
- `json.write` writes a `std.json.Value` as it stands, with no allocator, where each number took 128 bytes of one and each array and object a copy. `json.parseStdValue` reads into one, and its arena holds nothing else, where it kept the `json.Value` it was made from. Such a write that fails, on a NaN among its numbers say, may have written its beginning.
- CBOR's and MessagePack's sorted profiles hold every map in the same storage, so a document of many maps allocates as its largest does, where each map took two allocations or more; a map whose keys were written in their order is not copied to be put in it.
- A form's records and sequences are each read from their own pairs, where each looked through every pair after its first: a form of many groups (`user[1][name]=`, `user[2][name]=`) cost the square of their number.
- A union tagged inside its record is read in one pass where the tag is the first member, as every writer here writes it: nested ones were each scanned again by every one around them. What is wrong in such a record is reported in input order, a tag given again included. A slice or a map in an arm is allocated once at its size from JSON.
- A tape's strings and positions are read where they are written, not copied into one image, and charged once: `Parsed.requested_peak` of a JSON parse is smaller by them.
- The compile error for a name a `strand` declaration has no option of says the name, whose option it would be, and the options there are.

### Fixed

- A `json.Value` reads objects as deep as arrays: each counted twice against `limits.depth`, so that the default of 128 refused objects nested past 63.
- `yaml.writeStream` with `.flow = true` ends the line of a document that is a mapping or a list before the next one's `---`, where it wrote `{a: 1}---`, which does not read back as the stream. `yaml.write` writes what it did.
- `json.write` nests 128 containers with no allocator, as deep as the default `limits.depth` lets a value go: the 128th needed one, and with none was `error.OutOfMemory`.
- `zon` refuses a number literal Zig does not read (`007`, `5.`, `1__0`, `-0`) with `error.SyntaxError` wherever it stands: a `json.Value`, a codec's `access.number()`, a `Raw` and a field passed over took one as it was, where only a number's type refused it.
- `zon` reads a float with underscores as the float of its digits. `0.0_05e94` stopped the program, in std's float reader, and `1.0_05e94` was read as 1.00e94.
- A CBOR item under more tags than `limits.depth` is `error.DepthLimit` where it is passed over, as an unknown field or a `cbor.Raw`, read or written: each tag took a call, and a million of them the stack. A tag now nests as deep there as in a `cbor.Value`.
- `cbor.write` writes a `cbor.Raw` that holds a chunked string, and `cbor.write` and `msgpack.write` a `Raw` of more than 128 containers under a raised `limits.depth`: all were `error.OutOfMemory`. A value passed over, an unknown field's or a `Raw`'s, is checked where it lies and allocates nothing.
- `csv.Writer.write` that refuses a row, on a NaN in its second column say, leaves nothing of it: its first fields stayed on the line, and the next row was written onto them. The header goes out with the first row written, not with one refused. After the destination itself fails within a row, every later row is `error.WriteFailed`, and `csv.Writer.broken` says so.
- `csv.parse`, `parseOwned`, `parseLeaky` and `parseLeakySeeded` pass over a byte-order mark before the document, as `csv.Reader` does: it was part of the first column's name, so that a table Excel saved was `error.UnknownField`. Text that starts a row with one is written quoted, and reads back as it was.
- A CSV row holds every field its type has: one left out by `omit` or `omit_if`, a field equal to its default say, was an empty field, which reads back as empty text, as a null, or not at all.
- `csv.Reader(T)` compiles for a `T` whose codec has an error of its own: a row refused with it is `error.MalformedRow`, and `error.CustomRejected` in `fault`, as the JSON Lines readers say it.
- `csv.Reader.next` returns `error.OutOfMemory` where there was no memory to parse a row or the header, and the next call reads it: it was `error.MalformedRow`, the row was lost, and after a header lost so every row was refused. A row past `limits.allocation_bytes` is `error.MalformedRow`, with `error.AllocationLimit` in `fault`, wherever in it the limit was met.
- `csv.Reader` fills its diagnostics for one row at a time and for the header: a row's path went on from the last refused one's, `format` was not set, and a header refused said nothing.
- `ini.write` puts an empty line before a first key that begins with U+FEFF: at the start of a document it was read back as a byte-order mark, and the key without it.
- `zon`, `csv`, `ini`, `dotenv` and `urlencoded` write an `f80` or `f128` longer than some 345 digits, 1e4000 say, in full. The text `(float)` was written in its place.
- `zon` reads a whole number past 64 bits as the float nearest it. Each of its digits was rounded, so that an `f128` of 1e50 written came back as its neighbour, and an `f64` near a midpoint was one unit off.
- `zon` reads a whole number written with zeros after its point into any integer that holds it: `100.0` as a `u8` was `error.NumberOutOfRange`, since the zeros were counted against the type.
- `zon` passes over a byte-order mark before the document, as `std.zon` does, where it was `error.SyntaxError`.
- A union tagged inside its record reads the same wherever its tag stands. After a member that is a list of names in ZON, or a map in YAML whose keys look like numbers, a tag was `error.UnexpectedType`, and after a CBOR item under a tag of its own its record was misread.
- `yaml` reads a union tagged inside its record (`strand.tag`) at the root of a document, where every arm with fields was `error.UnexpectedType`.
- An optional union tagged inside its record (`?U` with `strand.tag`) is read from `zon`, and at the root of an XML document, as the union alone is, where each asked for an arm's name and refused the record with `error.UnexpectedType`.
- A pointer takes no depth when it is written, as it takes none when it is read, and a field compared to its default takes none either: a chain of 65 records or more, read with the default limits, was `error.DepthLimit` to write.
- A diagnostic's path goes through every element of a list, a tuple and a sequence a codec reads by its position, and through a map's value by its text key. Only an array's elements were steps of it, so a failure in a list did not say which one it was in.
- A union with a tag and a content passes over other members beside them where unknown fields are ignored, as any record does, and names the one it refuses in the diagnostics. It refused them whatever the options said.
- `cbor.Bignum` reads an integer that has no tag, and writes one that a CBOR integer holds as that integer: 5 is `05`, where it was `c24105`. Preferred serialization, and so the deterministic profiles, have one encoding for a number (RFC 8949 3.4.3).
- A JSON Lines stream that begins with an empty line reads it as one where the stream, or its reader's buffer, is shorter than a byte-order mark: `jsonl.Reader` and `jsonl.Follower` said `error.ControlByte` of a file that holds only `\n`, and with a buffer of one or two bytes lost the first record.
- A separator ends a `.pretty` record that a writer did not finish, as it does a minified one: `jsonl.Reader` with `.format = .pretty` and `.record_separator = true` joined the line the next record begins on to the unfinished one, and lost that whole record too. `jsonl.LineReader.join` returns `.damaged` for the unfinished one, in either `on_malformed`.
- A `.pretty` record that `jsonl.Writer` fails after part of it reached the destination takes no other with it: the next record begins after an empty line, which is what ends a pretty one for a reader, where a line break alone left the part open and every record after it was read as more of it.
- `jsonl.Decoder.push` refuses a line that `limits.allocation_bytes` has no room for once, with `error.AllocationLimit`, and passes over the rest of it as it does a line past `max_line_bytes`. It consumed nothing of it, so every later push failed the same way. What earlier records left held is given back before a line is refused for it, and after. With `max_line_bytes` and `limits.input_bytes` both without bound, it reads, where every push was `error.InputLimit`.
- `jsonl.Tail.last` under `.on_malformed = .skip` holds only the records it returns: each line passed over stayed in the result, so that looking for a few records in a long log of others held as much as the log.
- `xml` reads each union of a list tagged inside its element (`strand.tag`) from its own element. Where the tag was not the first member, every one after the first was read from the last member of the one before it, so its fields took their defaults, or it was refused. A value a codec holds (`hold`) from a sequence was misread alike, and what is refused in a list is now placed at the item it is in.
- `xml` reads a union written with a tag and a content (`strand.tag`, `strand.content`) back where the content is a sequence: every element of its name is an item, as for a field, where two were `error.DuplicateField` and one was opened for items inside it. So is a codec's own that reads a sequence. A content that is an attribute or the element's text is read too. A value a codec holds from a record is read as a field of the type would be.
- `xml` reads an element that holds only white space (`<list>\n</list>`) as a record with no `$text` as it reads `<list/>`, where it was `error.UnknownField`, and as a sequence of its children, at the root or a list in a list, where the white space was an item. A type that has a `$text`, text and `xml.Element` still get the white space.
- `xml.write` refuses a union at the root whose arm is a slice or an array with `error.UnsupportedValue`. It wrote an element for each item, or nothing, which is no document, and reported success.
- `xml` places what it refuses in the input it was given: `Diagnostics.offset`, `line` and `column` were three bytes short after a UTF-8 byte-order mark, and in a UTF-16 document were a position in its text as UTF-8 looked up in the UTF-16.
- `xml.Scanner` reads a document past 4 GiB: the first element opened past there stopped a safe build, and in any other could be matched with the wrong end tag.
- `urlencoded.write` refuses a member's name that holds `[` or `]` with `error.UnsupportedValue`. A map's key `a[b]` was written as `a%5Bb%5D`, which every reader of bracketed names takes for the member `b` of a record `a`, and `a]` as a name `urlencoded.parse` refuses.
- `urlencoded` passes over a field the type does not have, under `.ignore_unknown_fields`, whatever its pairs are: `items[][name]=x`, and one name given both `x[]=` and `x[a]=`, were `error.UnexpectedType`.
- `urlencoded.parse` reads a union at the root (`square=4`), which `urlencoded.write` wrote and it refused with `error.UnexpectedType`.
- `yaml.Edit` adds a key to a pair in a flow sequence, and takes its only key out, where the value ends in a brace: in `[a: {x: 1}]` a key set in the pair became an entry after it, and the pair's key removed took the entry with it.
- `json.jsonc.Edit` writes a value of any size and edits a document of any depth its limits allow. A map or a `json.Value` of more than 128 names, and an edit past a value nested deeper than 128, were `error.OutOfMemory` whatever memory there was; a name given twice inside a value on the way, which the document was taken with, is no longer `error.DuplicateField`.
- `json.jsonc.Edit`, `toml.Edit` and `yaml.Edit` agree on what goes with an entry between brackets: its comma, and its lines and the comment after it where they are its own. The last element of a TOML array or a YAML flow list written over lines, removed, took the comment of the one before it and left its own there, and one added moved the last one's comment to itself; a JSONC member removed from a line it shared took the line break and the comment with it; `toml.Edit` refused to remove an element whose comma is on a later line, and to add a key to an inline table whose last is dotted. An entry added has the line break the text uses.
- `toml.Edit` adds a key to a dotted-key table whose last value is an inline table or holds one (`a.b = { c = 1 }`), and makes such a table again when its last key is removed: both were `error.PathNotFound`.
- `toml.Edit`, `yaml.Edit` and `json.jsonc.Edit` hold what they read to `limits.allocation_bytes`, and `toml.Edit` to `limits.items`, as a parse is; none was charged, so a document `parse` refuses could take many times the limit. An edit needs more memory than a parse of the same text: where one is refused with `error.AllocationLimit`, raise the limit.
- `yaml.Edit.set` puts a struct, a map or a list of one member below its key (`a:`, then `  c: 1`), as it does one of several, and below a `---` that has the root on its line: it was written on the line itself, `a: c: 1`, and refused with `error.SyntaxError`.
- `yaml.Edit` counts no column for a byte-order mark: a member added to a document that starts with one was indented by its three bytes, which made it part of the text of the entry before it, or was refused.
- `toml.Edit` adds a key to a table that dotted keys make inside braces (`x = { a.b = 1 }`, a key in `/x/a`), beside the others with its prefix, where it wrote a section the document cannot have and was refused.
- `toml.Edit.set` of a path under a value that is no table (`/a/b` of `a = 1`) is `error.PathNotFound`, as in JSONC and YAML; it was `error.SyntaxError`.
- `yaml.Edit.set` of the root of a document with nothing written in it (`---`, `---` and a comment, `---` before `...`) puts the value on a line of its own, where it was joined to what stood there and read as other text or as none.
- `yaml.Edit.set` of the value of a `?` with no key in a flow mapping (`{a: 1, ? }`) keeps the key empty, where it made it the text `?`.
- YAML: each empty line after an escaped line break in a double-quoted string is a line feed, as YAML 1.2 has it: `"a\`, an empty line and `b"` read as `a b`, and one line feed was lost of more.
- `json.write` writes every finite float of a `std.json.Value`, in the spelling an `f64` has: past about 1e128 and below about 1e-125 it was `error.NumberOutOfRange`, and from 1e21 its decimals were written out. `json.json5.write` writes one that is not finite as `Infinity`, `-Infinity` or `NaN`, as it does an `f64`, where it was `error.UnsupportedValue`.
- `json.json5` reads integers narrower than 8 bits; a type with one did not compile.
- `json.schema.of` writes JSON for a field with a description whose type is a `json.Raw`, a `json.Value` or an optional of one, and for one of those at the root, where it cut a letter off the word `true`; a field's description on a type that has its own no longer gives the object two. A field with a codec takes a description, which did not compile, and keeps the codec's schema where it has a range too.
- The schema of a union with an `other` arm takes the values of its named arms, which matched the arm for any other tag as well and so none of `oneOf`; an adjacently tagged arm with nothing in it has the content member it is written with and read by.
- `json.schema.of` has a struct's comptime fields, each as its one value: a record written with one was refused by the schema of its own type.
- TOML's least integer, -2^63, is read into a float field declared `.exact`, which holds it, where it was `error.InexactNumber`.
- `toml.Value.eql` and `yaml.Value.eql` compare two tables whose keys come in one order in one pass, where each key was looked for from the first and the cost was the square of their number.
- `yaml.Value` reads a document with a number past 128 bits or past a binary64's range (`commit: 1234567e890`), which was refused whole with `error.NumberOutOfRange`, and `yaml.write` writes it back as it was spelled.
- A name given twice is refused wherever a record passes over it: in a field with `skip_decode`, and beside the tag of a union (`strand.tag`) whose arm has nothing in it, the `other` arm among them, in every format but XML, whose lists are one name again and again. Both were read, though any other record refuses one.
- `xml` passes over a child that comes more than once, under `.ignore_unknown_fields` and in a field with `skip_decode`, as the list it may be: `<item/><item/>` in a record with no `item` was `error.DuplicateField`.
- A `null` that empties a sequence or a map under `.nulls = .keep` is held to the field's `validate`, as an empty one written out is: a field that refuses an empty list took `null` for one.
- `jsonl.Tail.prev` that failed to read a block, or had no memory for one, goes on with the line it was at when it is called again. The front of a line past `max_line_bytes` was returned as a whole line, and with `.record_separator` what had been read of any line was lost.
- `jsonl.Tail` compiles for a 32-bit target. A line there whose length no `usize` holds is `error.LineTooLong`.
- `json.schema.of` names a `skip_decode` field in what is read, as a member of any value, and leaves a union with a tag and a content open to other members where the reader passes over them (`.ignore_unknown_fields`, unless the type refuses them). Both were read and refused by the schema.
- `xml` reads a doctype whose parameter entity has the name of a general one that an attribute's default in it refers to: the two are apart (XML 1.0, 4.2), and it was `error.SyntaxError`, as an entity inside itself is.

## [0.17.1] - 2026-12-22

### Changed

- Pins airlock 0.8.3.

### Fixed

- An owned parse or copy, a `std.json` value taken from one, `jsonl.Decoder` and `Tail.last` hold the same memory for one input wherever the caller's allocator puts its blocks, so `allocation_bytes` passes or refuses it every time and `allocator_resident_bytes` is one number. With types aligned above a word, `yaml.Value` among them, both could change with an address; what such a type holds is now counted with the room to align it, which can be more than before.

## [0.17.0] - 2026-12-22

### Breaking

- `csv.Reader` gives a line of only tabs or spaces as a row, as `csv.parse` does, where it passed over it: a tab-separated row of empty fields, or a field of spaces. In a file of several columns such a line can be an error. Where these lines are spacing and not data, take them out of the input first. Empty lines are passed over as before.
- `csv.write` and `csv.Writer` refuse a row whose line would be empty (its one column a null, or no columns) with `error.UnsupportedValue`, where they wrote an empty line that readers pass over. Leave the row out, or give the column empty text, which is written `""`.
- `xml.write` refuses a value whose root has an attribute declaring a prefix that `WriteOptions.namespaces` gives too, with `error.DuplicateField`. Declare each prefix in one of the two.

### Added

- `jsonl.LineReader` counts a byte the caller names in a line it refuses as too long (`Options.oversized_count`, `oversizedCount`), for a format whose records run on across line breaks between quotes.

### Fixed

- `json.Raw.encode` of a `std.json.Value` returns its one allocation and nothing else: what the value is converted to while it is written is given back, on success and on failure.
- `json.jcs.write` writes a `json.Value` with numbers in it and a `json.Raw`, as `json.jcs.canonicalize` writes the same text; both were `UnsupportedValue`. A map past 128 keys or 4 KiB of key bytes, or a `Raw` as large, is held on the allocator it is given, where it was `OutOfMemory`.
- `json.jsonc.Edit` keeps the document as it was when an edit runs out of memory, wherever in the edit it does, and says so with `error.OutOfMemory`: a refused allocation is never a text lost, a name taken for another or a `WriteFailed`.
- `jsonl.Follower` with `Options.reopen` measures the old file once more after the path is seen to hold another: what a writer appended just before it rotated is read, and only then the new file started.
- `core.clone`, `core.cloneLeaky` and every reader's `keep` count items and depth as a parse does, so a record that parsed is copied under the same limits: a string is one item however long, and only a list adds depth. Bytes that are not UTF-8 are copied wherever a parse took them.
- `json.json5.write` with an indenting `whitespace` keeps a `Raw`'s strings in single quotes and its comments as they are, where spaces and punctuation in them were laid out as tokens are; a final comma has no blank line after it.
- `json.json5.write` writes a `Raw` as the value it is: a line break becomes a space only between tokens, so a string continued across lines keeps its text, and a `//` comment ends on its line, the last one of a `Raw` too.
- `zon.write` ends a `Raw`'s last line where only a line break does, a multiline string's or a `//` comment's, before it writes what follows.
- `zon.write` writes a `Raw` that holds a multiline string, a string with an escape or a minus apart from its number without `scratch`; each was `OutOfMemory`. A field name spelled with an escape still takes some.
- Every comparison an XML parse makes to check namespaces is charged as work, by the bytes compared, and so is grouping the children of one name. A tag's attribute names are resolved and kept once, not read again for each one after them.
- A YAML document's `%TAG` directives are charged as work where they are looked at: each one compared with a new directive's handle, and with each tag's.
- The keys of a TOML table, a YAML mapping and an INI or .env document, YAML's anchors and XML's entities are told apart in work that grows with their number, whatever they are; two of one hash are compared, and that is charged as work.
- A JSON or ZON object of a few thousand members is read: past about 5,800 keys of 8 bytes it was refused with `WorkLimit` under the default limits, since each key was compared with every one before it. Its keys are now found as in the formats above.
- A map of any number of keys the reader takes can be written to JSON, ZON, YAML, TOML, INI, .env and XML's attributes: checking that a key is given once costs its own bytes, where each key was compared with every one before it and a map of a few thousand was refused with `WorkLimit`.
- `xml.WriteOptions.namespaces` are declared on the root whatever it is written from: an `xml.Element` and a union as a struct is.
- An XML element read as nothing, such as a union's arm with no payload, may declare namespaces: `<none xmlns="u"/>` was refused with `UnexpectedType`, as if the declaration were an attribute of its own.
- XML written indented reads back as the value it was written from where an element holds text after a child: such an element keeps all its children on its line, not only those after its text.
- `yaml.Edit` keeps the value of a `|` or `>` scalar beside an edit: removing the member after it could give it the comment or empty lines below that member as text, and adding one after it could take its last empty lines, both without an error.
- `yaml.Edit` inserts a `u8` into a block sequence as the number it is: it was written as one byte of text with no dash, which could turn the sequence into one string without an error, and otherwise was refused with `SyntaxError`.
- `yaml.Edit` adds a member after a `?` with no key in a flow collection (`{a: 1, ?}`), where the edit was refused with `SyntaxError`.
- A URL-encoded form's work limit counts every pair a record or a sequence passes over, one another member took among them.
- `csv.Reader`'s time is linear in the bytes of a row, however many lines its quoted fields span.
- `csv.Reader` passes over the whole of a row longer than `max_row_bytes`, to the end of its quoted field where one is open: the row after `error.LineTooLong` is the next row. A header refused so is not replaced by the row after it.
- `csv.Writer` writes its header once, whether the row after it is written or refused.
- `toml.Edit.set` on an element of an array of tables writes that element's section again where it is and leaves every other element as it was.
- `toml.Edit.set` over a table leaves the text as it was when the new value is refused or memory runs out.
- `toml.Edit` keeps the comments after a section that is removed or replaced, and puts a section, an element or a key above the comment lines right above the next header, not between them and it. An element added at the end of an array of tables goes after the sections under the last one, which stay that element's.

## [0.16.1] - 2026-12-20

### Changed

- Development on preflight 0.23.1, the workflow generated for it; `site` in ci/preflight.json says what the package
  is in a release's `site.json`.
- Development on preflight 0.21.1, the workflow generated for it. ci/workflow.json gives the Linux release legs' measured seconds (`legs_seconds`, from the latest nightly) in place of `release_legs`, which preflight 0.21 refuses; each tier folds the legs into the fewest jobs they fit.
- Pins aegis 0.5.1, airlock 0.8.2, xenoglyph 0.6.3 and almanac 0.1.1.

## [0.16.0] - 2026-12-18

### Breaking

- What a JSON parse accepts is fixed when it is compiled: `json.Accept` is a comptime argument before `json.ParseOptions`, and holds the fields that leave `ParseOptions`: `json.ParseOptions.ignore_unknown_fields`, `json.ParseOptions.duplicates`, `json.ParseOptions.names`, `json.ParseOptions.nulls`, `json.ParseOptions.integers` and `json.ParseOptions.invalid_unicode`. `ParseOptions` keeps what bounds a parse and where it reports (`limits`, `diagnostics`). Every JSON, JSONC and JSON5 parse takes it (`parse(T, gpa, bytes, accept, options)`, `parseOwned`, `parseLeaky`, `parseLeakySeeded`, `parsePrefixLeaky`, `parseStdValue`, `json.Raw.parse`), and `json.ParseError` names a parse's errors under its acceptance (`ParseError(T, accept)`), and `jsonl`'s `Reader`, `Tail`, `Follower` and `Decoder` as their second argument. A record is compiled with only the paths its reading can take (`core.Reading`), so a strict reader carries no lenient copy of each record's reading. Migration: a parse's acceptance fields move from its options into the argument before them (`.{ .ignore_unknown_fields = true }, .{}`), and a JSON Lines reader's from `.parse` into its type (`jsonl.Reader(T, .{ .ignore_unknown_fields = true })`).
- `core.acquire` takes `AcquisitionOptions` (`limits`, `acceptance`, `diagnostics`), `.{}` for the defaults, where it took `Limits` alone; `core.acquireWith`, the same call with the options, is gone. A caller of `acquire` with limits passes `.{ .limits = limits }`; one of `acquireWith` calls `acquire`.
- `OpenObject.member` (`json.OpenObject.member`) takes the member's name at run time (`name: []const u8`, escaped as `writeString` escapes it; a name that is not UTF-8 refused before anything is written), so a writer whose names come from a table, such as a log sink's fields, needs no comptime name. A call with a literal name compiles as it did; the error set gains `error.InvalidUtf8`.
- `jsonl.PathOpener.dir` is an `aegis.own.Unowned(std.Io.Dir)`, the caller's directory given as `.of(dir)`.
- A follower's `Options.wait` takes aegis durations (`.poll = .literal("20ms")`), and its wake is an `aegis.Pulse` (`.wake = .{ .pulse = &pulse }`), bumped where `std.Io.Event` was set: the follower keeps the generation it last waited past, so a bump while it reads ends its next wait at once.
- `json.Members.phase` is of the public type `json.Members.Phase`, and `xml.Scanner.place` of the public type `xml.Scanner.Place`.
- `json.Value.Member` is the core's `Pair([]const u8, Value)`, with the same fields, and `json.Value.object` a slice of it: an object's members are the pairs it was read as, with no copy.
- `Tail`'s `prev`, `prevRaw` and `last` report `error.Canceled` when the task is canceled during a block read, as `Follower.next` does, instead of `error.ReadFailed`: `Tail.NextError` gains `Canceled`.

### Added

- `json.writeString`: a string as `write` writes it, its quotes included, for a writer of JSON whose names or text come at run time; bytes that are not UTF-8 refused (`json.InvalidUtf8.refuse`) or each written as U+FFFD (`.replace`), for text such as a log line's that must be written whatever it holds.
- Seeds: decoding with state a type alone cannot carry, after serde's `DeserializeSeed`. A seed is a value whose `strandDeserializeSeed(self, access)` reads one value through its access and returns what it makes, its return type written out; `CompoundAccess.elementSeed` and `readHeldSeed` read a member's value or an item with a seed of its own, of any seed type. `core.deserializeSeeded` reads a document with one, and every format reads with one through `parseLeakySeeded` (JSON, JSONC, JSON5, YAML, TOML, ZON, CBOR, MessagePack, XML, INI, CSV, .env, URL-encoded forms), made in each by `core.decodeAs`, the one call their runners make. `json.ParseOptions.codec_state` and the access's `state()`, which carried a codec's caller state untyped, are gone: `strand_schema`'s validator reads with a seed.


- JSON, JSONC and JSON5 are read off a tape where it fits: the whole input is checked and written as a word per value, key and container end, with an index of where each was in the input, and then read into the type. A container's word says how many items it holds, so the slice it is read into is allocated once at its size. It is taken where address space can be reserved, the image stays under 4 GiB, the string, key and number limits are under 2^28 bytes, and the tape's worst case fits what the parse may still allocate; elsewhere, and for `parsePrefixLeaky`, the input is streamed as before. Input whose tape is written reads the same either way, the same value or the same error with the same diagnostics. Malformed input is a syntax error either way; on input both malformed and mistyped the tape reports the syntax error, where streaming reports the first error in input order. Wire limits (depth, a string's, a key's, a number's length) are found while the tape is written, so they come first too. docs/design.md ("JSON's tape") states the contract, and a differential test over both corpora and generated input holds it.
- `core.Context.hold` charges memory a format holds outside the operation's allocator to the allocation budget, and `allocationLeft` says how much is left.

### Changed

- A record's fields of one type and one policy share one reading and one writing: the code that reads and writes a value is compiled for its type and how it is spelled (`as`, `borrow`, `exact`, `max_len`), no longer again for each field's name. A record of a hundred `u8` fields read from JSON compiled each field's reading into its record's reading twice, 484 KB of code in ReleaseSafe; it is 123 KB.
- Development: the suite is five test binaries (src/tests.zig's parts: the core, JSON, JSON read into shapes, JSON Lines, the other formats), which compile side by side, where its one module was optimized on one thread: in ReleaseSafe on a Mac the largest part takes 3 minutes, the one module 7.6, past a hosted job's 20.
- A writer holds a copy of each map key it keeps, where it held the caller's slice: inline up to 128 keys and 4 KiB of key bytes in open maps, and past either in the write's scratch (JSON, ZON, INI, .env) or allocator (YAML, XML), `OutOfMemory` with none. An INI, .env or XML writer holds the key whose value comes next the same way, and an XML writer the attribute names of every open element until it closes, where it held 32 for the open start tag alone.

- Development: the suites compile in jobs of their own in the release and nightly tiers (`compile_timeout_minutes` in ci/workflow.json), and the fuzzers fuzz `bay properties`, the property tests alone, each named `fuzz: ...`: compiling the whole suite in a release mode took the test jobs' and the hardened campaign's minutes.
- strand's own development holds it to the family's policy: `"policy": "family"` in ci/preflight.json, beside the hardened profile ci/workflow.json declares; the hardened and hardened-tsan legs pass.
- The manual hosted observations workflow (`.github/workflows/observations.yml`) is removed: timings are taken on a quiet machine, never on hosted runners, and CI runs only the workflow preflight generates.
- The package a project fetches holds no test data: the conformance corpora and recorded answers move from `src/corpus/` to `testdata/corpus/`, outside `build.zig.zon`'s paths, and the tests read them through the development build's `testdata` module. A fetch is 604 KB compressed and 2.6 MiB unpacked, where it was 754 KB and 5.9 MiB.
- JSON Schema validation is strand_schema's own package (github.com/pedronaugusto/strand-schema), on strand's core, not a module behind a build option: strand has no build options, and takes every dependency with its default options. A program with strand_schema and another strand user builds one strand. The unreleased `-Dschema`, `strand_schema` module and `strand.built_with` go with it, and strand no longer depends on uplink, spectra or the JSON-Schema-Test-Suite.
- Pins aegis 0.5.0, airlock 0.8.1 and xenoglyph 0.6.2, and depends on almanac 0.1.0 for the calendar (CBOR's date-time text and TOML's month lengths); development on preflight 0a1f5b9's fixed tiers (ci, release, nightly and fuzz, each within its jobs and minutes: no portable tests and no timing record) and shakedown 0.8.0. The corpora under `testdata/corpus/` are held as bytes (`binary` in ci/preflight.json), so no checkout or commit rewrites their line endings.
- The escapes glint 0.8 was told to ignore are fixed at their causes, and strand's code has no `glint-ignore` left: what can fail returns its error (a CBOR chunk read again, a TOML or ZON string's escapes decoded again, a JSON5 hexadecimal digit, YAML's quoted length), and what cannot is written so it has no error to catch (a JSON control escape and an INI value's joined lines built in place, TOML and XML character references encoded once as they are read, ZON's character literal spelled into a buffer as wide as any code point's). TOML's dates and times spell parts out of range with their numbers whole: `LocalDate`, `LocalTime`, `LocalDateTime` and `OffsetDateTime` printed with `{f}` from such fields write them, where the program stopped. The benchmarks' and examples' scratch directories say when one is left behind.
- The README states strand's stability policy (0.x, tracking Zig 0.17.x; a breaking change only in a minor release, with its CHANGELOG entry; a patch release never breaks) and names every format and namespace strand has (JSONC, JSON5, .env; `strand.xml`, `strand.ini`, `strand.dotenv`).
- The contracts left on `std.debug.assert` (JSON Lines' writer, tail, follower, buffer and line reader; TOML's, ZON's and YAML's measured lengths and tokens; the aarch64 control scan; two compile-time test checks) are `aegis.assert.invariant`, each with what it holds, as strand's other contracts are: they now hold in every build, where they were undefined behaviour in ReleaseFast.
- aegis 0.3's names: `assert.invariant` where `assert.pre` and `assert.post` were, the one always-on contract. The follow test's fault callback is a `shakedown.Hook`.
- A tape's memory is charged to `allocation_bytes` and counted in `Parsed.requested_peak`, not in `retained_bytes`, since it is given back before the parse returns. Work and allocation are charged as each reader spends them, so a budget near its edge can admit on one reader what the other refuses.
- The core sizes a slice's first allocation by the count of the container a backend opened, where it knows it (`opened`); every check runs as before.
- Development: file identity belongs to airlock as a resolved rule, the way durability does: `ci/preflight.json` keeps std's `c.fstat`, `c.fstatat`, `c.statx`, `os.linux.statx` and `os.linux.IoUring.statx`, and every extern `fstat`, `fstatat` and `statx`, out of production code (P006, owned by airlock). The token rule in `ci/layers.zig` that matched their spellings is gone.
- Requires Zig 0.17.1 (`minimum_zig_version`), the family's Zig.

### Fixed

- CBOR's date-time (tag 0) refuses a day its month does not have, such as `2013-02-31` or `2013-02-29`, and a leap second anywhere but 23:59:60 UTC: `cbor.DateTime.valid` is almanac's RFC 3339 check (`almanac.text.strict.isDateTime`), where strand's own took any day up to 31 in any month and a 60th second at any minute.

- A map key whose bytes live only for the call that gives it, such as a character JSON spells as a key or one a custom `strandSerialize` spells on its stack, is no longer read after that call: JSON, ZON, YAML and XML refused a map whose next key reused the bytes as a key given twice, and INI, .env and XML wrote a key's name from bytes already gone.

- `yaml.Edit`: a key written with no value (`? key`, no `:`) ends with its key. The reader places its empty value at the next token, on a later line, so removing such a member cut into the next line's indentation and was refused as text that no longer reads (`- ? a\n  ? b\n- x` with `/0/b` removed left `  - x`), and a key added after it went after the next line. Found by the release tier's fuzz run (release run 44137916154), its case shrunk into a test with removals, additions and replacements around such keys.
- A JSON integer read straight into an integer type is held to `numeric_bytes` by its whole token, the minus included, as every other number is: `-0` or `-7` under a one-byte limit was read on that path alone, where the tape refused it. `numeric_bytes` says so.
- A record's key that matches the name the schema expects next is held to `key_bytes`, as every other key is: a field name longer than the limit was accepted on that path alone.
- A writer's scratch (`ini`, `dotenv`, `zon` and `urlencoded`'s keys and frames past what they keep inline) holds a list where it lies as the list grows, its growth charged to the allocation budget as an allocation is: each growth took a new block and left the last behind, so a fixed scratch ran out at a size that depended on the target's growth steps (riscv64 needed 4256 bytes for 200 INI keys where x86_64 needed 2416, and a 4096-byte scratch failed with `OutOfMemory` there).
- INI writes a key starting with `[` wherever its line is no section header as the reader reads one: `[]` alone, too short to be a header, reads as a key, and the writer refused it with `error.UnsupportedValue`, so a document read (`[]` with no value, under `keys_without_values`) did not write back. A key whose line would read as a header, such as `[a]` or `[]` with a value holding `]`, is still refused. The fuzz property keeps the case as a regression.
- `jsonl.Writer`'s sync documentation names the BSDs: the data sync there is the one plain `fsync`, so a file that declines it leaves `reached` at `.none`. The test of a declined sync expected Linux's `.full` on every platform but macOS and failed on FreeBSD.

## [0.15.0] - 2026-10-27

### Breaking

- None for a program: `json.Format`, `json.capabilities` and `json.Raw.StrandRawFormat` are the type and the value they were, now declared once for JSON's three dialects (a `Raw` read from JSON, JSONC or JSON5 is branded `json.Format`). They are named here because the release check compares declarations by how they are spelled.

### Added

- `strand.dotenv`: .env files read as python-dotenv reads them (its parser, step for step) through the one core: `KEY=value` and `export KEY=value` lines, comments, values unquoted, trimmed and cut at a `#` after white space, or in single or double quotes across lines with python-dotenv's escapes, keys unquoted or in single quotes, a key with no `=` a null; a line end inside quotes reads as a line feed, as Python reads a text file. Nothing is interpolated (`$NAME` is text). A file is a struct or a map of its keys, its values typed as INI's are, an empty value empty text. A line python-dotenv skips as an error is a syntax error, and a key given twice is refused. The writer quotes a key or a value only where it must to read back as itself. Held to python-dotenv's own parser cases, each read as it reads a file of it, to round trips over generated files, and fuzzed. `bench/dotenv.zig` measures it.
- `strand.json.json5`: JSON5 read through the JSON reader in a third dialect, with JSON's options and promises (`parse`, `parseOwned`, `parseLeaky`): JSONC's comments and trailing commas, keys as ECMAScript identifier names (Unicode's letters and digits, `\u` escapes) or strings in either quote, single-quoted strings, strings continued across lines, ECMAScript's escapes, control characters in strings, hexadecimal numbers, a plus, a bare point, `Infinity` and `NaN`, and Unicode's space separators as white space. A key given twice is refused however it is spelled, unless `duplicates` says otherwise. `json.Value` keeps each number as written. `json.json5.write` writes JSON but for the floats JSON cannot spell, `Infinity`, `-Infinity` and `NaN`, and checks a `Value`'s number and a `Raw` as JSON5. Held to json5-tests, each case read as JSON5's reference implementation reads it, to properties over generated JSON and JSON5, and fuzzed. `bench/json5.zig` measures it.
- `strand.ini`: INI read and written through the one core, in a `Dialect`, Python configparser's by default: `#` and `;` comment lines, `=` and `:` delimiters, values continued on indented lines, keys lowercased by Unicode's full mapping (`optionxform`), section names as written; `inline_comment_prefixes`, `continuation`, `lowercase_keys` and `keys_without_values` change it. A document is a struct or a map: the keys before its first section, then each section, a struct or map of its keys; lines are read as configparser reads them, and a key or a section given twice is refused, as its strict mode does. A value is text until the type asks: a number in JSON's spelling, a boolean as `getboolean` reads one, a null where it is empty and the type takes one. No interpolation, and `[DEFAULT]` is a section like any other. `ini.Value` holds any document in order. The writer puts keys before sections and refuses what would not read back as itself, a map's key or section given twice among it (past the 128th, a map's names are remembered in `WriteOptions.scratch`). Held to configparser's reading by its own cases, to round trips over generated documents in three dialects, and fuzzed.

### Changed

- Development: the rival programs and comparison drivers (quick-xml, Go's encoding/xml, expat, toml_edit, ruamel.yaml, jsonc-parser) moved to the private trials repository; `bench/xml.zig` and `bench/edit.zig` measure strand alone.
- The JSON reader and the JSON Lines line reader each mark where bytes enter them with aegis's boundary marker (`input.Untrusted`): every JSON parse goes through it, and a line the line reader hands out has passed it, framed, bounded and checked for control bytes. Nothing changes for a program; past the boundary, the lint reads what a parser reads as the parse's own.
- aegis 0.2.2 (from 0.1.18), airlock 0.6.0 (from 0.5.0) and xenoglyph 0.5.1 (from 0.4.2): the aegis 0.2 line, which the family moves to together. strand used nothing that changed. Development: preflight 0.18.3 (from 0.17.0) and shakedown 0.5.0 (from 0.4.17).
- Development: the aegis lint pack gates every rule but A006, whose calls through strand's generic backends and hooks glint cannot resolve (sent to aegis); it reports nothing. Each danger site the pack finds carries its reason (`// aegis: <reason>: <why>`): the allocator interfaces' pointer casts, the parsers' frame states, an escape decoded again after its body was checked, and each position a parser reads, with the check that holds it inside the input. A contract the splicer and the line reader hold on positions is checked in every build (`aegis.assert.invariant`), the splicer's before it counts anything, and a number's end refuses a start past the input. strand's own token rule against durability calls is gone: preflight's durability door (P006) holds it.

### Fixed

- `yaml.Edit` ends a line where YAML does, at a carriage return alone too: a comment before one ran on to the next line feed, so removing `a` from `a: 1 # one\rb: 2` took `b` with it. Found by the fuzzer.
- A value passed over rather than read (a `Raw`, an ignored field) refuses an object with a key given twice when one of the two is spelled with an escape (`{"a":1,"\u0061":2}`), as reading the value does; it compared the keys as written, and took them for two.
- Development: the W3C XML suite's hash, taken from a copy that had lost the tarball's two empty directories, is the one Zig computes for the tarball itself, and its documents are read where Zig puts them (without the tarball's top `xmlconf/` directory), so a fresh fetch (CI's) builds. A consumer never fetches the suite.

## [0.14.0] - 2026-10-25

### Breaking

- Every byte limit and bound strand is given is an aegis `Bytes(usize)`, read and written in aegis's text form and logged with `{f}`: `core.Limits`' `input_bytes`, `output_bytes`, `string_bytes`, `key_bytes`, `numeric_bytes` and `allocation_bytes` (its counts, `depth`, `items`, `container_items` and `work`, stay counts), and the `max_line_bytes`, `recovery_bytes`, `max_row_bytes` and `block_bytes` of the JSON Lines readers, decoder, line reader and tail and the CSV reader. Write `.literal("64KiB")` or `.fromRaw(65536)` where a number was, and read one with `.raw()`.

### Added

- `strand.xml`: XML 1.0 read and written through the one core. `parse`, `parseOwned` and `parseLeaky` read a document's root element as a type: a field named `@name` is an attribute, `$text` the element's text, any other name a child element; children of one name read into a slice wherever they stand; an element read as a number, a boolean or a string is its text, in XML Schema's forms; a union is the element named for its arm, at the root the root's name. `xml.Element` holds any element, its content in order. `write` streams a document from a value (`WriteOptions.root`, `declaration`, `whitespace`, `namespaces`). `xml.Scanner` reads a document's tokens. Safe by construction: the doctype's own entities are expanded within the operation's limits, each expansion charged as it is made (a billion laughs is refused); an external entity or DTD is never fetched, and a reference to one is `UnsupportedValue`; namespaces are checked (`ParseOptions.namespaces`); UTF-8, and UTF-16 by its byte-order mark. The W3C XML Conformance Test Suite (xmlts20130923) runs in the tests: 1,725 of the 1,727 tests that apply pass, the two left named with their reasons.
- Comment-preserving editing: `toml.Edit`, `yaml.Edit` and `json.jsonc.Edit` hold a document as its text and change it in place by JSON Pointer (RFC 6901): `set` replaces a value where it is written or adds a key or an element, `insert` puts an element before another, `remove` takes a member with its line, and `bytes` is the text. Every byte a change does not replace stays as it was: comments, blank lines, key order, quoting, number spelling. Where to change is found by the format's own reader, recording where each part is written, and what to write is spelled by the format's own writer. Each edit is read back whole before it is kept, and that read finds the next edit's place; a change that would leave text the reader refuses is an error, the text as it was. A TOML key goes after its section's last `key = value` line, inside its braces or under its dotted prefix, a table is a section of its own, and a table only a removal made (`[a.b.c]` for `a.b`) stays, empty; a YAML key goes at its mapping's column, in flow style inside a flow collection, and a node replaced takes its anchor with it (an alias left naming none is refused). Held to toml-test, yaml-test-suite and JSONTestSuite (every leaf set, every member removed, each read back as exactly that change) and fuzzed over mutated commented documents. Against toml_edit, ruamel.yaml and jsonc-parser, `bench/edit.zig` and `bench/rivals/edit`.
- `yaml.WriteOptions.flow`: every collection in flow style (`{a: 1, b: [2]}`), the document on one line.
- `.as = .text_or_bytes`, a field policy for bytes an operating system gives (file names, paths): written as text when they are UTF-8 and otherwise as bytes, or in JSON, which has none, as the array of their byte values, as `std.json` writes them; read in any of those forms. The same bytes always take the same form. On a list of byte strings it spells each of them so; so do `.text` and `.bytes`.
- `core.Limits.sized(bytes)`: the defaults raised where a document of that size needs more, for a reader that bounds what it reads by its size alone (chronicle's journal, lookout's checkpoints).
- `core.Diagnostics.locate`: the line and column of a diagnostic's offset in the text read. TOML, YAML and ZON set them through it, in place of a copy each.

### Changed

- A union is read by asking its format for a union; a format that spells a union as a record of one member answers with that record, as before. A type with a codec of its own asks its format for nothing in particular (it asked for its Zig shape: a union-shaped `Value` asked for a union), so a format whose reading depends on what is asked for reads such a type by what its codec then reads.
- `names = .fold_case` folds every letter by Unicode's simple case folding, code point by code point, as Go's `encoding/json` matches names: `É` finds a field named `é`, and `Σ`, `σ` and `ς` find one another. Before, only ASCII letters, `ſ` and the Kelvin sign folded. The folding is xenoglyph's (`case.simpleFold`), a new dependency (xenoglyph 0.4.2).
- A charge an operation takes before allocating (`Context.alloc`, `allocPointer`, the scratch allocator) is given back if the allocation fails and consumed once it succeeds (aegis 0.1.14's `Reservation.consume`), so the reservation is discharged on every path where it was left held.
- aegis 0.1.18 (from 0.1.14). Development: preflight 0.17.0 (from 0.6.2) and shakedown 0.4.17 (from 0.4.6).

### Fixed

- An aegis scalar from a program pinning another aegis version than strand's was refused, a `Ranged` as a non-exhaustive enum with no numeric codec: strand recognized aegis's scalars by rebuilding them with its own copy of aegis, and two versions under a plain `zig build` are two copies whose types are never equal. It now reads the `aegis_scalar` declaration each carries (aegis 0.1.18), the same in every copy, at contract 1: its integer and range come from it, a value is made only through the type's own checked functions, and a later contract does not compile, named by its number.

## [0.13.1] - 2026-10-18

### Changed

- airlock 0.5.0 (from 0.3.5).
- Development: the suite runs under the release tier's hardened profile (`bay hardened`, `bay hardened-fuzz`, `bay hardened-tsan`), which takes the place of the `thread-sanitizer` build option and its declared ThreadSanitizer job. The ZON token-soup property holds a type with a byte slice or a float to soundness (a byte slice is text, never the tuple of numbers std also reads it from, and a float past its type is an error, never infinity), and counts what both readers accept only on its seeded run, not per fuzzing input.

## [0.13.0] - 2026-10-17

### Breaking

- The markers strand's own types declare follow Zig's naming, one convention with `strand_nullable` and `strand_json_schema`: the values `strandBytes`, `strandScalar` and `strandNamedShape` are `strand_bytes`, `strand_scalar` and `strand_named_shape`; the types `strandKeyType` and `strandRawFormat` are `StrandKey` and `StrandRawFormat`. A type of your own that declared one renames it.

## [0.12.0] - 2026-10-17

### Breaking

- `json.go` is removed: it was a second type mapper beside the core's. What it did is now reading choices on the one decode path, below.
- `json.ParseOptions.reject_duplicates` is `duplicates: ?core.Duplicates` (`.reject` by default; `null` is the old `false`, each type's own policy). `core.Acceptance.reject_duplicates` is `duplicates` likewise.

### Added

- Reading choices in `json.ParseOptions` and `core.Acceptance`: `duplicates = .merge` (a member given again read into what the first left; also a type's `strand.duplicates`), `.first` and `.last` for every record and map; `names = .fold_case`; `nulls = .keep`; `integers = .digits`; `invalid_unicode = .replace`. With unknown fields ignored they read as Go's `encoding/json` does, held to Go 1.27 over 120 000 random documents.
- `strand_nullable`, declared by a type whose values include null (each format's `Value`): it reads null itself under `nulls = .keep`.
- `json.parsePrefixLeaky` and `json.Prefix` on the JSON surface: one value read off the front, and where it ended.

## [0.11.2] - 2026-10-17

### Added

- `json.go`: JSON read into a type as Go's `encoding/json` reads it into the matching Go type (`parseLeaky`, `parseIntoLeaky`, `decodeInto`, `repaired`): members by exact name, then Go's case folding; `null` as Go takes it; a member given twice read into what the first left; integers and floats by `strconv`'s rules; invalid UTF-8 and unpaired surrogate escapes as U+FFFD; `.rest = .any` for a `json.Decoder`'s one value; `strandGoDecode` for a type of its own.

## [0.11.1] - 2026-10-17

### Added

- `json.schema.of(T, options)`: the JSON Schema (2020-12) of the JSON strand reads (`.decode`) or writes (`.encode`) for `T`, a compile-time string built from the type's `strand` declaration (names, casing, aliases, defaults, skips, ranges, tagging, aegis scalars); a recursive type goes under `$defs`. A type with a codec of its own declares `strand_json_schema`.
- A `description` in a type's or a field's `strand` declaration, which `json.schema` writes and the codecs ignore.

### Changed

- Pins aegis 0.1.9 and airlock 0.3.5.

## [0.11.0] - 2026-10-14

### Breaking

- `json.leadingIntMembers`, `json.intMembersAt`, `json.trailingIntMember`, `json.IntMembers` and `json.TrailingInt` are removed. They read integers off a line only in one exact spelling and answered null for any other, so a reader needed a second reader for the rest; `json.Members` reads every spelling.

### Added

- `json.Members`: an object's members read one at a time, on demand, off its bytes, with nothing allocated: each member's name as written, its value's bytes and offsets (the member's start, the value's span, the `,` before it), `Member.is` to compare a name without unescaping a plain one, `Member.which` to say which of several names it is, `Member.nameInto` to unescape one, and `finish` to read to the end and check the bytes are one object. It runs on the decoder every parse uses, with the parser's grammar and limits, for any spelling JSON allows. Property-tested against the parser over objects in every spelling and over any bytes, fuzzed, and held to the parser at each limit's edge.

### Changed

- Every value a parse passes over (an ignored field, a `Raw`, a member `json.Members` is not asked about) is passed over by the decoder itself, checked and charged as before, without an event per token and without unescaping its strings into the operation's storage: a parse that ignores most of a record is faster, and allocates nothing for what it ignores.
- `json.intOf` reads an integer in one pass over its digits.
- A string's end is looked for in its first eight bytes in line before the vector search is called, and a number's digits are read eight at a time: keys and short strings, the bulk of a record's tokens, cost less in every JSON read.
- Dev pins preflight 0.5.3.

### Fixed

- The test of framing's vector lane searches is skipped on a machine with no vectors (riscv64 without V), where framing reads a byte at a time and there are no lanes to count; it failed there.

## [0.10.4] - 2026-10-14

### Added

- `json.intMembersAt`: integer members read off a line's bytes from any offset, each after a `,` (`,"bf":3,"bl":5`), as `leadingIntMembers` reads them from the start.
- `json.trailingIntMember`: the integer member a line closes with (`,"c":42}`), read off the end, with where it begins.
- `json.intOf`: a JSON value's bytes (a `json.Raw` member) as an integer only where they are one written as one.
- `json.IntMembers` is named at the root, beside `leadingIntMembers`.

### Changed

- Pins airlock 0.3.3.

## [0.10.3] - 2026-10-14

### Added

- `strand.yaml`: YAML 1.2 under the core schema, on the core. `parse`, `parseOwned` and `parseLeaky` read a stream's one document, `parseStream` and its owned and arena forms every document, `write` and `writeStream` write them. Block and flow collections, every scalar style, directives, multi-document streams, anchors and aliases are read; aliases' expansion is held to the item limit before anything is read. A plain scalar is what the field reading it asks for where its spelling is one, otherwise the core schema's null, boolean, integer, float or string, and never a YAML 1.1 form. A tag the core schema lacks and a key given twice are refused. `yaml.Value` holds any document, keys of any kind. The writer writes block style and quotes a string only where it would read back as something else. Checked against all 402 cases of yaml-test-suite (data-2022-01-17): events for every valid case, every invalid one refused, and values and a written round trip for every valid case with JSON but the 16 with tags outside the core schema, which are refused.
- `bench/yaml.zig`: YAML observations of strand's own, smoke-run by the tests.

### Fixed

- A map's key read through an access (`Pairs`, a format's `Value`) is asked for as its own type; it was asked for as whatever value came before it, which a format whose events follow the type (YAML's plain scalars) read as that.

## [0.10.2] - 2026-10-14

### Added

- `strand.toml`: TOML 1.1.0, and 1.0.0 with `.version = .v1_0`, on the core. Every rule about defining a table is checked as the document is read; integers are TOML's signed 64 bits and floats binary64, refused past their range; `toml.OffsetDateTime`, `toml.LocalDateTime`, `toml.LocalDate` and `toml.LocalTime` are types of their own (their RFC 3339 text in another format); TOML has no null, so a write refuses one unless `.nulls = .omit`; `toml.Value` holds any document. The writer puts a table's values before its tables, arrays of tables as `[[sections]]`, and its output reads as TOML 1.0 and 1.1. Checked against toml-test's 1.0.0 and 1.1.0 lists (decoder, encoder and invalid documents, nothing skipped).
- `core.Context.scratch`: working storage on an allocator of the format's choosing, charged to the operation's allocation budget and given back before it ends, apart from the result.
- `Access.Format` on both directions: a codec whose spelling is a format's own asks which format it is in.
- Fuzz properties for the JSON value read from the front of a buffer (it ends inside the bytes, and alone reads again), for the bridge to `std.json.Value` (it reads exactly what strand's own `Value` reads), for a number in a CSV field or a form value (it reads as its JSON spelling says) and for percent-decoding: the parsers of untrusted input preflight reported without one.

### Changed

- Pins aegis 0.1.6.

## [0.10.1] - 2026-10-14

### Added

- `strand.msgpack`: MessagePack on the core, every format family read and each value
  written in its smallest format, with `msgpack.Value`, `Ext`, `Timestamp` (extension
  type -1, all three forms) and a deterministic profile. Checked against golden
  vectors for every family at its edges and kawanet's msgpack-test-suite.
- `core.widenFloat` and `core.narrowFloat`: a float to and from an event's `f128` by
  its bits, so a NaN keeps its sign and payload.

### Fixed

- A float event no longer quiets a signalling NaN: a NaN read from CBOR is the NaN
  that was written.
- CBOR's deterministic profiles report an allocation failure of their allocator as
  `OutOfMemory`, not `AllocationLimit`, and refuse a map that holds more than the
  output left (`OutputLimit`) while it is held, not after.

## [0.10.0] - 2026-10-14

### Breaking

- `core.Event` has two more variants, `tag` (a semantic tag on the value after it)
  and `simple` (a format's own simple value), so an exhaustive switch over it needs
  them.

### Added

- `strand.cbor`: CBOR (RFC 8949) on the core, every well-formed item read and
  preferred serialization written, with `cbor.Value`, `Tagged`, `Bignum`, `DateTime`,
  `Epoch` and the deterministic profiles (core, length-first). Access to tags and
  simple values for data codecs (`tag`, `simple`).
- `json.jcs.write` and `json.jcs.canonicalize`: the JSON Canonicalization Scheme
  (RFC 8785), checked against the RFC's number samples and the cyberphone corpus. A
  typed integer past ±(2^53−1) is refused.
- `strand.csv`: CSV (RFC 4180) on the core, `parse`, `parseOwned`, `parseLeaky`
  and `write` for documents and `Reader(T)` and `Writer(T)` for a row at a time, in
  a `Dialect` (delimiter, quote, header, line ending). Rows are structs by the
  header's names or tuples and arrays by position; an empty unquoted field is a
  null where the type takes one.
- `core.Request.nullable`, set where the type takes a null, for a format whose null
  depends on the type (an empty CSV field); `core.wireNames(T)`, the names a struct's
  fields are written under; `core.acquireWith` takes a decoder value with a `run`
  method, for a decoder that carries settings.

## [0.9.1] - 2026-10-13

### Added

- `json.jsonc.parse`, `parseOwned` and `parseLeaky` read JSONC: `//` and `/* */`
  comments where whitespace may be and a comma after a container's last member or
  element, with JSON's options. Writing stays plain JSON.
- `strand.urlencoded`: forms and query strings (application/x-www-form-urlencoded)
  on the core, `parse`, `parseOwned`, `parseLeaky` and `write`. Names' bracketed
  paths (`user[name]`, `tag[]`) read into nested records and sequences wherever
  their pairs stand, repeated names into a sequence; values are text, or a number,
  a boolean, a name or bytes where the type asks. It writes what the WHATWG form
  serializer writes.

## [0.9.0] - 2026-10-13

### Breaking

- `aegis.int.Checked` and `aegis.int.Saturating` are written and read as their
  integer, where they were an object of their private field (`{"value":3}`).

### Fixed

- aegis scalars are read and written in every format as what they hold, recognized
  by rebuilding each from the parameters it publishes: `units.Duration` and
  `units.Bytes` as their text (`"1m30s"`, `"64MiB"`), `int.Checked`,
  `int.Saturating`, `int.Ranged`, `units.Count`, `units.Bits`, `units.Instant`,
  `id.Id`, `id.NonZero` and `id.Counter` as their integer, with `Ranged`'s range and
  `NonZero`'s zero refused as `NumberOutOfRange`. A struct holding any other
  failed to compile, as a nonexhaustive enum.

### Changed

- Pins aegis 0.1.5 and preflight 0.4.4.

## [0.8.3] - 2026-10-13

### Changed

- Pins airlock 0.3.1, aegis 0.1.3, preflight 0.4.1 and shakedown 0.3.2.

## [0.8.2] - 2026-10-13

### Changed

- The tests take shakedown as bay gives it, with no `.aegis = .consumer` or `useAegis` binding: bay gives a graph one aegis, so shakedown's is this package's.

## [0.8.1] - 2026-10-12

### Changed

- Pins aegis 0.1.1, preflight 0.3.4 and shakedown 0.2.6.

## [0.8.0] - 2026-10-12

### Breaking

- The tests build airlock's seam on strand's own shakedown (airlock 0.2.0's `testing`).
- strand is developed with [bay](https://github.com/pedronaugusto/bay): preflight and shakedown are dev dependencies, and the tests, examples, checks and benchmarks are the development build's (`bay test`, `bay check`, `bay bench`). strand ships with aegis and airlock; what a project that depends on it builds is unchanged.
- One API. strand reads and writes JSON through `strand.json` alone, and JSON Lines is
  framing around it: the second JSON codec that kept 0.7.0's root API working beside the
  core is gone, and with it every name that was only its. The root names `core`, `json`,
  `jsonl` and `zon` and nothing else.
  - `parseLine(T, arena, line, options)` is `json.parseLeaky(T, arena, line, options)`,
    under `json.ParseOptions` (`limits`, `ignore_unknown_fields`, `reject_duplicates`,
    `diagnostics`); errors are `core.DecodeError`. Unknown fields are refused unless
    ignored, every parse is bounded by `core.Limits`, and depth is `limits.depth`.
    `ParseOptions.duplicate_fields` is a type's `strand` declaration, `.duplicates =
    .first` or `.last`, with `reject_duplicates = false`. `innerParse`, `Diagnostics`,
    `DuplicateFields` and `ParseLineError` are gone.
  - `writeLine` and `writeValue(output, value, ValueOptions)` are `jsonl.Writer` and
    `json.write(output, value, json.WriteOptions)`; `writeObjectOpen` and `OpenObject`
    are `json.writeObjectOpen` and `json.OpenObject`. An optional that is null is
    written as `null` unless its field declares `.omit = .null_value` or the write
    says `.nulls = .omit` (`emit_null_optional_fields = false`, whose default was the
    reverse); `escape_unicode` is gone. Writing checks text as
    UTF-8 and refuses what is not, where a Zig string that was not UTF-8 was written
    as an array of numbers.
  - `Raw` is `json.Raw`: its `bytes`, checked when read and written back as they came.
    `Raw.null`, `Raw.encode` and `Raw.parse` stay on it; `encode(gpa, value, options)`
    takes a `json.WriteOptions` and `parse(raw, T, arena, options)` a `json.ParseOptions`,
    and their errors are `json.WriteError` and `json.ParseError`.
  - `copyOwned` and `freeOwned` are `core.clone`, a checked, bounded copy in an owner of
    its own. `Reader.keep`, `Tail.keep` and `Follower.keep` return `core.Parsed(T)`, and
    `Decoder.keep(gpa, record)` takes the allocator and the record; `Tail.last(gpa, n)`
    returns `core.Parsed([]T)`, the lines copied into the owner and parsed there.
  - `Reader`, `LineReader`, `Writer`, `Tail`, `Follower`, `Versioned`, `Line`, `RawLine`,
    `Format`, `Fault`, `lines`, `separator`, `Identity`, `Opener`, `PathOpener`, `FileId`
    and `Reached` are under `strand.jsonl`; `kindOf`, `tagOf`, `memberOf`,
    `memberStringOf`, `leadingIntMembers`, `IntMembers` and `indexOfControl` are under
    `strand.json`.
  - `Reader.Options` and `Tail.Options` take `parse: json.ParseOptions` in place of
    `ignore_unknown_fields`, `duplicate_fields` and `max_depth`; `Fault.err` is
    `?core.DecodeError`. `Writer.Options` takes `limits`, `scratch` and `nulls` in place of
    `emit_null_optional_fields` and `escape_unicode`, and `Writer(T).Error` is
    `json.WriteError(T)` with `SyncFailed`, `LineTooLong` and `OutOfMemory`.
  - A union tagged inside its object declares `pub const strand = .{ .tag = "type",
    .other = "unknown" }` in place of `jsonl_tag` and `jsonl_other`; the arm a name
    that is no arm's is read as holds the record as a `json.Raw`. `tagOf` reads the
    same declaration.
  - A type with `std.json`'s `jsonParse` or `jsonStringify` is refused when it is
    compiled; its meaning is a `strandDeserialize` and `strandSerialize` pair, which
    every format honours. `std.json.Value` is read with `json.parseStdValue`, and
    `json.Value` is the value of any shape the core reads.
  - `Versioned(T)`'s hook is `jsonlMigrate(from: u32, payload: anytype)
    @TypeOf(payload.*).Error!T`: `payload.read(Old)` parses the payload as an older
    shape where it lies, `payload.alloc` and `payload.reject` bound and refuse as the
    line does. `payloadOf` is gone. A version with no hook to read it is
    `error.UnknownVariant`; a repeated `v` or `data` is `DuplicateField` and any other
    envelope key `UnknownField`.
- `strand` is one build module. `strand.core`, `strand.json`, `strand.jsonl` and `strand.zon` are no longer modules to import by name (`b.dependency("strand", ...).module("strand.json")` and the like); use them as namespaces of `@import("strand")`. Every user fetched aegis and airlock whichever part they took, no part links anything and Zig analyzes only what a program names, so the separate modules bought nothing.
- strand.core depends on [aegis](https://github.com/pedronaugusto/aegis) (pinned to a commit), which is `std` alone.
  `core.Context` keeps its input, output, work and requested-allocation totals as `aegis.bounded.Budget`s, so its public
  `work`, `input_bytes`, `output_bytes` and `allocation_requested` fields are the methods `workUsed`, `outputUsed` and
  `allocationRequested`, and `adopt` takes over what another operation has charged. `core.Diagnostics.path` is an
  `aegis.err.Context` of `Step`s with escaped names of at most 32 bytes in place of `path`, `count`, `names` and `used`;
  `Checkpoint` records the number of steps. A field name from the input appeared in diagnostics as raw bytes, a newline
  and a terminal escape among them; it is now escaped.
- A core backend's `replay(into, start, end)` starts a decoder in place, and the JSON and
  ZON decoders and the JSON encoder are started with `init` on storage the caller
  holds: their frames and keys are kilobytes a struct literal built elsewhere and copied.
- `core.Event` has the `number` lexeme alternative; exhaustive backend event
  switches must handle it. `core.EncodeError` adds `DuplicateField` for checked
  dynamic object keys.
- strand requires Zig 0.17.0.
- `Follower` keeps no `std.Io`: `init(gpa, source, options)` takes none, and `next`, `checkpoint`, `truncated` and `deinit` take the `io` they block on. `resumeFrom(gpa, io, source, point, options)` takes `point` before `options`.
- `Reader.resumeAt` and `LineReader.resumeAt` take `start` before `options`.
- Opener callbacks take `io` before `context`.
- Bounded writers use `initBounded(gpa, output, max_line_bytes, options)` or `initFileBounded(gpa, file_writer, max_line_bytes, options)` instead of `Options.max_line_bytes`, require `deinit`, encode once into reusable owned scratch and emit the bytes measured; unbounded `init` and `initFile` keep streaming without scratch.
- The benchmark moved from `examples/bench.zig` to `bench/`; `zig build bench` runs it in strand's own tree and is not there in a project that depends on strand.
- `Identity.inode` is now `Identity.file_id`, including serialized policy tags; the old `inode` tag is refused with `error.UnknownField`, with no compatibility path, and followers start fresh.
- `Identity.Taken.id` holds the full `FileId` instead of `inode` and optional `volume`; old checkpoints are refused with `error.MissingField`, with no conversion or fallback, and callers choose where to restart.
- `max_line_bytes` counts JSON payload bytes everywhere, excluding the separator, terminator and discarded torn prefix; writer and tail boundary acceptance changes.
- `Reader(T)` is a `LineReader` with a parse on top, and keeps it as `Reader.lines`. The reader's place in the stream is kept there: `reader.number`, `reader.offset`, `reader.skipped`, `reader.fault` and `reader.input` are now `reader.lines.number`, `reader.lines.offset`, `reader.lines.skipped`, `reader.lines.fault` and `reader.lines.input`. `Reader.Joined` is `LineReader.Joined`.

### Added

- `strand.core`: recursive descriptors over any plain Zig type, options declared on the
  type in one `pub const strand` declaration (names, aliases, renaming, defaults,
  omission, representations, codecs, tags), immediate semantic mapping, bounded
  arena owners, checked `clone`, generic ordered maps, an explicit standard list
  codec, fixed-buffer paths, rollback and full wire-limit proofs, and a small
  reference backend for the tests.
- `strand.json` on the core: borrowed, owned and caller-arena parsing; JSON-native
  numeric lexemes, checked decimal integers and an exact float policy; full wire
  limits; checked writing, minified or indented (`WriteOptions.whitespace`);
  `json.Value`; an explicit bounded `parseStdValue` adapter that transfers one arena
  into the standard dynamic owner, and checked standard Value writing with explicit
  scratch. The complete pinned JSONTestSuite corpus runs in the tests.
- A format may answer the core's common requests without building an event: a
  record's next key matched against the schema's names where it lies, a container of
  the expected kind, a number, a string. JSON does.
- `jsonl.Decoder`, push decoding of JSON Lines with consumed counts, an explicit
  final-record policy, bounded persistent oversize recovery and independent retained
  owners.
- `strand.zon`, its own namespace on the core: `parse`, `parseOwned`, `parseLeaky`, `write`,
  `Raw` and `ParseOptions`, with the core's limits, ownership and field policy. It reads
  the grammar of `std.zon` in one pass with no syntax tree, so every limit is charged
  before the storage it guards exists; plain strings are borrowed from the input; a
  failure reports its line and column. It writes `std.zon`'s own layout byte for byte.
  Differences are written in the README and `docs/design.md`. Differential tests run
  against `std.zon`'s parser and stringifier over a corpus of spellings and types, a
  mutation of every byte of a document, and generated values.
- A union whose `strand` declaration names a `tag` is read and written tagged inside
  its object, `{"type":"assistant",...}`, the arm a member of the record, and `other`
  names an arm for a tag naming no arm; `json.tagOf` reads the arm from the tag member.
- `json.memberOf` and `json.memberStringOf` read one top-level member of a line by name, wherever it is, without parsing the line; the first of a repeated member is the answer.
- `jsonl.LineReader`, the line layer on its own: a `*std.Io.Reader` as a stream of lines, framed at the terminator, held to `max_line_bytes`, checked for raw control bytes and missing separators, numbered and placed, and not parsed. A line past the bound is `error.LineTooLong` with the line consumed to its end, so the caller answers it and reads on. `recordStart` and `reset` are how a file still being written is read, and `join` appends the next physical line to a record. `unfinished` says whether the stream ended in the middle of a record.
- `oversized_member` on `LineReader.Options` and `Reader.Options`: the name of a top-level member to keep from a line refused as `error.LineTooLong`, returned by `LineReader.oversizedMember` as a `json.Raw`.
- `json.writeObjectOpen` and `json.OpenObject`: a struct written but for its closing brace, members added, then closed. For a record that carries a checksum over the bytes before it.
- `json.leadingIntMembers`, the integer members a line opens with, read off its bytes as a struct of integer fields, with the offset where the line goes on (`IntMembers`).
- `jsonl.FileId`, airlock's: which file a handle is open on as the filesystem numbers it. What `Identity` compares.
- `Writer.reached`, what the writer's last sync reached (`jsonl.Reached`, airlock's). Declining is not failing, and the writer carries on.
- `crlf`, on `LineReader.Options`, `Reader.Options` and `Tail.Options`: on by default, and off for a format whose lines are checked byte for byte.
- `Tail.prevRaw`, a line read backwards as its bytes; and `Tail.Options.end`, where the file ends for the reader.
- `core.adopt`, an owner for a value built on an arena, and a record's `hold` and
  `readHeld` in a data codec, for a member whose type a later member decides.
- A line-protocol recipe in `examples/logbook.zig`.

### Changed

- The Smith fuzz tests are shakedown `check` properties. `-Dcampaign` and `-Dseed` are gone: `SHAKEDOWN_CASES` and `SHAKEDOWN_SEED` choose the cases, and the generator seed files under `src/corpus/lines` and `src/corpus/versioned` with them.
- A struct's comptime fields are written as members, an anonymous literal's
  constants among them, and a string literal is written as its text; reading a
  record with a comptime field checks the member holds that constant.
- A `json.Raw` is checked when it is written, with nothing allocated for it, and a
  line break between its tokens is written as a space, so a record stays one line.
- A float is written in the shortest spelling that reads back the same: decimals
  from 1e-7 up to 1e21, as JavaScript writes a number, and an exponent outside,
  where decimals run to hundreds of digits.
- strand depends on airlock, which makes a `Writer`'s sync and a `Follower`'s file identity. The sync is the same call at the same cost on Linux (`fdatasync`) and macOS (`F_FULLFSYNC`); on Windows NTFS it is now the data-only flush, `NtFlushBuffersFileEx(DATA_SYNC_ONLY)`.
- The fetched package holds the build files, `src` and the three documents; the examples, benchmarks, `ci/` and `.github/` stay in the repository.
- `Follower` names its error sets: `CheckpointError`, `ResumeError`, `TruncatedError` and `RestartError`; `Identity.take` returns `Identity.TakeError`.
- `Reader`, `Writer`, `Tail` and `Follower` share their policy types across record types where they do not depend on the record.
- A `.pretty` reader parses a record where it lies in the input's buffer, across its line breaks, in one pass; it joins lines only for a record that straddles a refill, or one with a blank line, a `\r` or a fault in it.
- A follower retains the identity measured when it adopts or restarts a file, so later rewrites cannot change a checkpoint of records already read.
- `Follower` rewinds a half-written record and begins again after a truncation through `LineReader.reset`.
- The logbook example owns a separate scratch directory per invocation.
- Pins aegis 0.1.0 and airlock 0.2.0.

### Fixed

- A `.pretty` reader no longer starts a record on a first line that is only whitespace (a lone carriage return with `crlf` off), and no longer parses a record that ends with the stream from a line buffer the look for the next line had moved.
- A character literal cut inside its UTF-8 sequence is refused rather than read past the end of the literal.
- An integer field narrower than four bits, such as a `u3`, did not compile on the
  path that reads a number written with a fraction or an exponent.
- A pointer to an opaque type, such as `*const anyopaque`, stopped the compile inside
  the descriptor's checks with an error about optional opaque types; it is refused as
  having no automatic data meaning, with the path to it.
- `Versioned` returned a `null` optional vector field for a record whose payload held a
  48-byte vector such as `@Vector(3, u128)` in an optional, in ReleaseSafe and ReleaseFast
  on aarch64 macOS. Zig 0.17.0 miscompiles such an optional; the envelope keeps its
  payload as a value and a flag.
- Caller-arena JSON parsing resets diagnostic format/path/offset before each
  operation, including input-limit refusal, matching owned and borrowed parsing.
- Push decoding accepts a BOM only at stream offset zero, including after
  draining an oversized first record.
- `Tail.init` refuses a pipe or socket as `error.Streaming`, as documented; it read whatever the system reported as the stream's size.
- `Writer.write` publishes a record whole: one that fails partway leaves nothing in the destination. A record that fails after outgrowing the destination's buffer sets `torn`, and the next record starts on a line of its own.
- A line refused as too long that the stream ended inside is discarded to its end when the rest arrives. A `Follower` read its tail as a malformed line, misplaced the next record and read the refused line again.
- In `record_separator` mode every separator starts a record: the record on a line is what follows its last separator, and each torn record before it is dropped, counted in `skipped` and named in `fault`.
- A `Follower` with an opener waits while the path names nothing, as it does between a rotation's rename and its create; an opener reports that moment as `error.FileNotFound`, and `PathOpener` does.
- A `.pretty` reader follows a record to where its JSON value ends and parses it there, once, where a record of n lines cost n parses; a record that is JSON but not a `T` is refused as the lines its value takes.
- Pretty-record joins count and bound only physical lines that exist, preserve subsequent line numbers after refusal, and retain an unfinished record's rewind point.
- Separated blank-line framing honors `crlf` and drops at most one final carriage return.
- A follower checks cancellation before returning a record already in its buffer.
- A separated record keeps its separator offset when physical framing fails.
- A reader that meets a stream with no byte on it yet looks for a byte-order mark when the first bytes arrive, so a file that was empty when it was first read and was then written mark first reads its first line without the mark.
- A follower tells two files apart by the volume they are on as well as by their number.

## [0.7.0] - 2026-09-24

### Added

- `Raw`, a JSON value kept as its bytes, for a line that carries something
  it does not read: another program's record passed along, a plugin's
  payload, a request handed on as it came. A field of it is checked when its
  line is read — a value that is not JSON is the line's error — and holds
  the value from its first byte to its last, whitespace inside it included,
  borrowed from the line as a string is and copied by `keep`. It is written
  back as it came, except that a line break inside it is a space in a
  minified line and `escape_unicode` escapes what is not ASCII. `Raw.parse`
  decodes it as any type when it is wanted, and `Raw.encode` makes one from
  a value. A struct or union holding one stays on the direct decoder and
  writer, where a `std.json.Value` in its place takes the whole line to
  `std.json`.

### Changed

- Passing over a value — an unknown field, or a `Raw` — checks it in the
  decoder's own loop rather than token by token through the scanner, with
  nothing allocated, to a depth of sixty-four; a deeper value goes to the
  scanner as before. In `zig build bench` on an Apple M3 Max, a line
  carrying a small object reads as a `Raw` in 105 ns rather than 165, and
  in 455 with a `std.json.Value` in the same place.

### Fixed

- A type whose largest value is one digit — `u1` to `u3`, `i2` to `i4` —
  refuses a digit it cannot hold with `error.Overflow` on every path. The
  path that names a line's error let the digit through, and every line the
  direct decoder refuses is read again on that path, so such a line
  panicked in Debug and ReleaseSafe and was undefined in the fast modes.

- `Writer` writes an integer one bit narrower than a power of two — `u1`,
  `u3`, `i7`, `u15`, `i31`, `u63` and the rest. The length of the buffer its
  digits are written into was worked out in a type too narrow to hold it,
  and a record with such a field failed to compile.

- A struct holding a packed struct decodes. Since values are decoded in
  place, each field was decoded through its address, and the fields of a
  packed struct are bits of one integer with no address of their own, so
  such a type failed to compile for `parseLine` and the readers. Its fields
  are decoded and then stored.

## [0.6.1] - 2026-09-23

### Fixed

- `parseLine` and `Writer` accept a schema too large for the compiler's
  default comptime budget. Deciding whether a type takes the direct path
  walks every field reachable from it, and a line protocol of sixty
  requests ran past a thousand steps and failed to compile.
- A line read by `Reader` costs what its parse costs on x86_64 too. It
  measured 1.06x to 1.13x the parse on GitHub's x86_64 runners, past the
  tenth the suite holds it to: the decoder copied each value out and the
  reader copied it again into its `Line`, and there a load that spans two
  recent stores waits for both to reach the cache. Values are now decoded
  in place, and the end of a line is found with a bitmask rather than a
  vector reduction. A line measures 0.95x to 0.98x its parse there, and
  `parseLine` itself is faster.

## [0.6.0] - 2026-09-20

Typed decoding and writing several times faster, cancellation reported as
itself, and the fixes a second reading found.

### Breaking

- `Opener.OpenError`, `Follower.checkpoint`, `resumeFrom`, `truncated` and
  `restart` now expose `error.Canceled` instead of translating cancellation
  into an unrelated operation failure.

### Fixed

- `parseLine` rejects a trailing line terminator as documented.

- `Tail` treats `block_bytes = 0` as a one-byte block instead of panicking.

- `Versioned` applies `duplicate_fields` to both `v` and `data` envelope
  keys.

- Byte-order marks are recognized on streams whose reader buffer is smaller
  than three bytes.

- A zero-length follower fingerprint falls back to inode identity instead of
  making every file identical.

- Separated readers discard a torn prefix before applying `max_line_bytes` to
  the framed record.

- `Follower.next` preserves `error.Canceled` from length, identity and seek
  operations as well as from reads and waits.

- Recursive pointer schemas fall back to the standard JSON paths without
  exhausting compile-time evaluation.

- Line bounds exclude a CRLF terminator and the first record's byte-order
  mark in both forward and backward readers.

- Null tuple elements are emitted as `null` so later elements keep their
  positions.

- `Tail` snapshots the file's current length even when its file reader cached
  an earlier end.

- Followers preserve progress over complete blank or skipped records while
  waiting for an unfinished record to grow.

- Followers started on an empty file still recognize a byte-order mark when
  the first record arrives.

- Followers retain a partially written pretty record until its closing lines
  arrive.

- Deeply nested unknown fields are skipped with a heap-backed scanner rather
  than consuming the process stack.

- Large unsigned integers written with exponent notation decode without an
  intermediate signed range limit.

### Changed

- Typed decoding scans unescaped strings a vector at a time, borrows them
  directly, and decodes ordinary reflected types from the complete line.
  Fixed-width positive integers use a checked decimal path; floats and types
  with custom parsing keep the standard-library paths. On the cross-language
  fixtures, regular records rose from 370.9 to 1034.8 MB/s and long-string
  records from 758.0 to 3700.2 MB/s.

- Typed writing encodes ordinary minified values directly into the caller's
  unused buffer, scans plain ASCII strings a vector at a time and publishes a
  complete record at once. Buffered throughput rose from 1066.7 to 3321.5
  MB/s, and per-record flushing from 241.0 to 286.5 MB/s; custom stringifiers
  and pretty output keep the standard-library path.

- `Tail` reads backwards in 64 KiB blocks by default, and `last` decodes
  owned values directly onto the caller's allocator instead of parsing every
  line twice. Returning the last 1,000 typed records fell from 1.321 ms to
  0.302 ms.

## [0.5.0] - 2026-09-19

A pass over the package asking what a line should cost, what it should say
when it goes wrong, and how it is found again after a crash.

### Breaking

- **`Reader.last_error_line`, `.last_error` and `.last_error_offset` are
  `Reader.fault.line`, `.fault.err` and `.fault.offset`**, and the same on
  `Tail`. One fact about one line is one struct, and a reader now says what
  happened by naming it rather than by setting three fields in the right
  order.

- **`Reader.NextError` and `Tail.NextError` gained
  `error.MissingSeparator`**, and **`Writer.Error` gained
  `error.LineTooLong`.** A caller that switches exhaustively over either has
  one more arm to write.

- **`Writer.Flush` and `Writer.Sync` are tagged unions rather than enums**,
  so that a count can be one of the settings. Every setting that was spelled
  `.never`, `.per_record` or `.per_batch` still is.

- **A `Writer` whose sync has failed refuses every later record**, where it
  used to take them.

- **`Reader.record_start` is gone.** It was assigned 0 and never anything
  else.

### Added

- **`Reader.nextRaw` and `Reader.parse`.** `kindOf` and `tagOf` are
  documented as the way to route a line without parsing its value, and no
  streaming reader would hand one over: routing meant parsing every line into
  a `std.json.Value` first, allocating for lines about to be thrown away, or
  writing the line loop this package exists to save. `nextRaw` is `next` with
  the parse left out — it frames the record, counts it, places it, passes
  over blank lines and checks it for control bytes — and `parse` is how one
  becomes a `Line(T)` afterwards. `next` is the two of them in a loop.
  `RawLine` gained `offset`, and `lines` fills it in.

- **`Writer.flush` and `Writer.sync`**, the one-off beside the policy, for a
  barrier at a checkpoint or at the end of a run. A caller on `flush =
  .never` had to reach past the writer to the stream it does not own, which
  is the reach `Options.flush` was added to remove.

- **`Flush` and `Sync` gained `.per_records`.** Per record is one sync per
  line, and per batch only helps a caller who already holds a batch; a stream
  of records had neither. A count is counted across `write` and `writeAll`
  alike: the cost divided by *n*, against losing up to *n*. There is no
  setting that drains on a timer, and the reason is on `Options.sync` — a
  writer is only called when there is a record, so a timer needs a task and
  this package owns none.

- **`Writer.Options.max_line_bytes`.** A reader refuses a line past its bound
  and a writer had none, so this package would write a log it would not read
  back, with nothing said at the place the mistake was made. Off by default,
  because the check costs a second encoding pass; with it, the record is
  refused before a byte of it reaches the log.

- **`Follower.Options.identity`.** A follower asked the system which file a
  handle was and nothing else. A filesystem may give a new file the number of
  one just deleted, or renumber a file it did not replace, and a rotation
  that copies the log away and writes the same file again from the top is
  invisible to a number by construction. `.fingerprint` hashes the file's
  first bytes instead — written once and not written again, so they name the
  file in a way the filesystem cannot take back. What a file is, is taken
  when the follower takes it up and kept, since reading both sides of a
  rotation afresh would find the same bytes.

- **`Follower.Checkpoint`, `Follower.checkpoint` and
  `Follower.resumeFrom`.** `Reader.resumeAt` exists so that a crash can be
  resumed from, and the thing that crashes is the follower; its place was
  reachable only in pieces, with nothing that bundled them and nothing that
  read one back. A checkpoint is four numbers — which file, how far in, what
  the next line is numbered, how many files it has been through — and the
  file handed to `resumeFrom` is not necessarily the file it names, since a
  log can rotate while nothing is following it. Same file: the read carries
  on with the recorded numbering. Different file: it is read from its start,
  and `rotations` says so.

- **Record separators.** JSON Lines has no resync marker: a line that does
  not parse is either damage or a record from a writer that knows something
  this reader does not, and nothing tells the two apart. `record_separator`
  on the writer and on both readers is RFC 7464's framing — ASCII RS, 0x1E,
  in front of every record, the only byte that cannot appear unescaped inside
  a JSON value. What lies before the first separator on a line is the tail of
  a torn record and is dropped; a line with no separator is
  `error.MissingSeparator`. `Line.offset` is the separator, since that is
  where the record begins.

- **Generated input two ways, and a corpus on disk.** The properties only
  ever saw five seeds and the table. `zig build test --fuzz` builds and runs
  them now: the test runner the compiler links in fuzz mode hands
  `@errorReturnTrace()` to `std.debug.writeStackTrace`, and on 0.16.0 those
  are two different `StackTrace` types, so the test build turns error return
  tracing off and the branch goes with it. Beside it, a campaign that ends:
  `-Dcampaign=N` seeded rounds, `-Dseed=N` choosing which, both printed on a
  failure so the run repeats, twenty thousand of them in CI. The seeds are
  files under `src/corpus`, so an input either mode finds can be kept.

- **Tests for what had none**: `escape_unicode`,
  `emit_null_optional_fields`, `Versioned` through `Tail` and through
  `Follower`, a byte-order mark in the fuzz corpus and table, and `.pretty`
  with `.skip` and a control byte, which is the combination that was
  diagnosed wrongly.

- **Two recipes in `examples/logbook.zig`**, so README.md shows them as code
  CI runs rather than describing them: a follower checkpointed and resumed
  into a second follower, and a torn record in front of a separated stream
  that the reader drops without losing the records behind it.

### Changed

- **A line already in the stream's buffer is framed where it lies.** Every
  line was copied into the reader's own buffer before it was parsed, even
  when the whole of it was already sitting in the buffer the stream had just
  filled. A record that is all there is handed over as a slice of that buffer
  now: the bytes are read once, the line buffer is never written to, and the
  borrow rule the values already lived under covers it unchanged. A line that
  straddles a refill is assembled in the line buffer as before, and a pretty
  record about to be joined to copies itself out first. Over mixed lines in
  ReleaseFast the reader cost about fifteen per cent more than the same parse
  with no line layer over it at all; it now costs about one.

- **The control scan and the backwards scan read a register at a time.**
  `indexOfControl` runs over every line a reader hands back and was a byte
  loop; it is a `@Vector` scan with four blocks folded into one horizontal
  question, since asking a vector whether any lane matched is the expensive
  instruction and the compares are not. That scan cost 20 ns/line and costs
  4. The backwards newline scan in `Tail` had the same shape and the same
  fix, and nothing in `std` vectorises a scan that runs backwards.

- **What a line costs is held to a budget.** The numbers in README.md went
  unchecked, and the two things they measure are exactly the kind that rot
  quietly. *a line costs what the parse under it costs, within a
  tenth* times this reader against the same parse over a frame taken straight
  out of the stream's buffer, and fails if the gap opens up. A ratio rather
  than an absolute, because an absolute ns/line is a fact about the machine
  that ran it.

- **A malformed line says where in it the parse gave up.**
  `last_error_offset` was the control byte's place and nothing else, and the
  field beside it said `std.json` reports no offset and this reader does not
  invent one. `std.json` does report one. A line that has already failed is
  parsed a second time with the scanner's diagnostics on, so the first parse
  — the one every good line goes through — pays nothing for it. `parseLine`
  takes a `Diagnostics` of its own for a caller that wants the line and
  column too.

- **A sync is the call the platform means by it, and no more.** The
  durability table said a synced record survives the machine, and on macOS
  that was not true: `fsync` there hands the bytes to the drive without
  making it write them down. A sync asks for `fcntl(F_FULLFSYNC)` on that
  platform now, and a filesystem with no such call gets `fsync`, which is
  then the strongest thing on it. On Linux the table was true and the call
  was more than a log needs: `fsync` writes the file's timestamps back as
  well, a second metadata write per record for a time no reader of this log
  consults. A sync there is the `fdatasync` syscall, made directly, since
  `std.Io.File` exposes no such call — which also makes it the same call
  whether or not libc is linked — and a file that declines it gets `fsync`.

- **Two internal files.** `src/line.zig` for what a line is whichever
  direction it is read in — the mark, the terminator, the blank line, `keep`,
  where `std.json` gave up, and the `Fault` a reader records — and
  `src/testing/fixtures.zig` for the scaffolding three test files were each carrying.

### Fixed

- **A record that is damaged is not a record that ran out.** `joinPhysical`
  answered `null` to two different questions, so a pretty record whose
  continuation line carried a raw NUL was skipped correctly and then
  diagnosed wrongly: the control byte and its offset were overwritten with
  `error.UnexpectedEndOfInput` and no offset at all. The join answers with a
  named outcome now.

- **A line shorter than one vector register was scanned for control bytes a
  byte at a time.** The scan took the widest register the machine has and
  gave up on anything narrower, so on a machine with 512-bit registers every
  line under sixty-four bytes — which is most log lines — went through the
  byte loop, and a line cost a fifth more than the parse under it rather than
  a thirtieth. The scan now takes the widest register, then half of it, and
  half of that, and a reader that frames a line off the stream's own buffer
  scans it once rather than twice: the byte that ends a line and the byte
  that must not appear raw inside one are the same predicate, so the first
  byte that answers it is either the terminator or the damage.

## [0.4.0] - 2026-09-14

A reader that resumes at an offset, and a follower that reopens.

### Breaking

- **`Follower.NextError` gained `error.ReopenFailed`**, which is an opener
  declining or the system refusing to say which file a handle is.

- **`Writer.Error` gained `error.SyncFailed`**, so a caller that switches
  exhaustively over it has one more arm to write. `writeLine` is unchanged:
  its policy is the default one and it cannot sync.

### Added

- **`Reader.resumeAt(allocator, input, options, start)`, with `Reader.Start`
  beside it.** `Line.offset` made an index buildable and nothing could read
  one back: a reader started on a stream seeked to an offset called that line
  1 at offset 0, so an index entry was a place and not a line number, and a
  report or a resume built on it named the wrong line. A resumed reader is
  told the offset it stands at and how many lines are behind it, and reports
  the recorded number and the recorded offset for the line it finds there and
  the ones after it. A byte-order mark is looked for only at offset 0, since
  that is the only place one can be. `Reader.init` is `resumeAt` from the
  start of the stream, and `Follower` seeds its reader through it rather than
  by hand.

- **`Follower.Options.reopen`, with `Opener` and `PathOpener` beside it.** A
  follower held an open handle, so a log renamed away and recreated left it
  reading a file nobody was writing to any more, for ever and without saying
  so; the only cure was for the caller to notice, build a second `Follower`
  and throw the first away. Given an `Opener` — one call returning the file a
  path names now — the follower does it: when the file it holds has stopped
  growing it asks what the path holds, and moves to it if that is a different
  file. The order is stated rather than implied: **the old file is read to
  its end first, then the new one from its start**, with the line numbering
  beginning again and `Follower.rotations` counting how often that has
  happened. A truncation is acted on the same way instead of being reported,
  so `error.Truncated` does not arise when `reopen` is set. The follower
  closes handles it opened and never the one it was given, and `Opener` is an
  interface rather than a path so a test can stage the files itself.

- **`Writer.Options.sync`: `.never`, `.per_record` or `.per_batch`, with
  `Writer.initFile`** to give a writer the file a sync needs. A flush moves a
  record out of this program's buffer into the operating system's, which is
  enough to survive the process and not enough to survive the machine, and
  `flush` was all this package offered, so a log that had to be on the disk
  had no setting to say so and the caller had to reach past the writer for
  the file after every record. A sync drains first, whatever `flush` says,
  since bytes still in this program's buffer have never reached the file.
  What it does not cover is stated rather than implied: the directory entry
  is not synced, because creating and opening the file are the caller's.
  `Writer.Options.flush`'s type is now the named `Writer.Flush` rather than
  an anonymous enum, and `Writer.Sync` is beside it.

### Changed

- **The reason `Tail` has no `.pretty` mode is on `Tail.Options`** rather
  than left as a line in the documents. Joining lines needs an answer to "is
  this the whole of a value, or only part of one". Forwards there is one:
  `std.json` reports `error.UnexpectedEndOfInput` when a value is cut off at
  the end, and `Reader` joins on that failure and on no other. Backwards
  there is no mirror of it, so a backwards join would have to treat every
  failure as "not the beginning yet" — sound on a file this package wrote,
  and unbounded on anything else, where one damaged line would prepend lines
  until `max_line_bytes` and end in one malformed record that has swallowed
  every good record inside it.

### Fixed

- **No test or example waits on a task that could have failed.** A producer
  on a task that fails leaves a consumer waiting for lines that will never be
  written, and a wait with nothing to wait for does not end: the suite hung
  on the Windows runner rather than failing on it. The producer is the
  caller's own thread now and the follower is the task, so a write that fails
  is a failed test; the logbook example appends its records itself instead of
  from a task; the rotation tests check that the system really does call the
  two files different files, since a follower with nothing to notice waits;
  and every CI job has `timeout-minutes: 20`.

- **A file's length is asked of a handle that is open for reading.** Reading
  a file's attributes is read access, and Windows refuses the query on a
  handle opened only for writing, so the logbook example measured the end of
  the log through the handle it reads with rather than the one it appends
  with. `Opener` says the same thing about the file it hands over: the
  follower reads it and asks the system which file it is, and both need read
  access.

## [0.3.0] - 2026-09-14

A pass over the package asking what a JSON Lines reader is expected to answer
and this one could not.

### Added

- **`Line.offset`, and `Reader.offset` beside it.** A line number is what a
  person needs and a byte offset is what a program needs, and this package
  had the second only on `Tail`: `Reader` could say a line was bad and not
  where it was, so an index, a resume or a report that a caller could act on
  had nothing to be built out of. A byte-order mark and the terminators of
  earlier lines are counted, `Follower` seeds it from the file position so
  that it is a file offset there too, and the fuzz properties hold it to an
  oracle that counts bytes independently — and hold the forwards and
  backwards readers to the same answer about where each line is.

- **`Reader.skipped` and `Tail.skipped`.** `on_malformed = .skip` tolerated
  damage and then said nothing about how much, which is not a mode a log can
  be operated under. Both now count what they let past.

- **`ParseOptions.duplicate_fields`**, forwarded to `Reader`, `Tail` and
  `parseLine`. `std.json` refuses a repeated key, which is right, but plenty
  of writers emit one anyway and settle it by keeping one of the two — so a
  log from such a writer was unreadable here rather than merely questionable.
  The default is unchanged.

- **`Writer.Options.flush`: `.never`, `.per_record` or `.per_batch`.**
  Draining is the one thing about durability a line writer can offer without
  owning the stream. The destination is still the caller's and the default
  still touches it never.

### Changed

- **Bytes that are not UTF-8 have a written-down answer rather than an
  implied one: rejected, not repaired.** `std.json` validates UTF-8, so a
  truncated sequence, an overlong encoding or a lone surrogate half is
  `error.MalformedLine` naming the line, and the line after it is read. The
  asymmetry on the writing side is pinned too: a Zig `[]const u8` that is not
  valid UTF-8 is written by `std.json` as an array of byte values, which
  reads back here byte for byte and reads elsewhere as an array rather than a
  string.

- **Behaviour that was already true and never proved is now proved**: a
  `Reader` over a stream that cannot seek and hands over a byte at a time
  reads the same lines as one over a file; a record with its own
  `jsonStringify` is written through it, one line per record;
  `Reader(std.json.Value)` is a schemaless line bounded by `max_line_bytes`
  and not by the call stack, so nesting costs bytes rather than frames;
  and a file that shrinks under a `Tail` is `error.Truncated` rather than two
  files spliced together.

## [0.2.0] - 2026-09-13

The line layer grew the three things a log asks for once it is older than an
afternoon: read it from the end, read it while it is written, and read it
after the record has changed shape.

### Breaking

- **`Reader.NextError` gained `error.ControlByte`.** A line that would have
  been `error.MalformedLine` for holding a NUL is now that instead; under
  `on_malformed = .skip` nothing changes.

- **`Reader` grew `last_error_offset`**, and the reader is no longer the only
  thing in the package that reads lines, so the memory rules in README.md are
  now stated for `Reader`, `Tail` and `Follower` together.

### Added

- **`Tail(T)` reads a seekable file backwards**, last line first, one block
  at a time: `prev` is the reverse of `next` and `last(n)` is the reason to
  have it — the last hundred lines of a gigabyte cost one block read. Line
  numbers run the other way, 1 being the last line, because a backwards read
  never learns how many lines came before it, and `offset` says where in the
  file the line was.

- **`Follower(T)` reads to the end, waits, and carries on.** The two things
  that makes hard are both handled rather than papered over. A half-written
  line is not a line — `Reader.Options.require_terminator`, new and usable on
  its own, makes a final line with no `\n` invisible, and the follower rewinds
  the file to where it began. Waiting goes through the `std.Io` it was given,
  an `Io.sleep` or an `Io.Event` you set from a filesystem watch, so
  cancelling the task cancels the wait and `error.Canceled` comes back out of
  `next` — including when the cancellation lands inside a read, which arrives
  as `error.ReadFailed` on the interface and is unwrapped here. Rotation is a
  documented contract: `truncated` and `restart` for a file emptied in place,
  and reopening the path for one renamed away, because this package does not
  open files.

- **`Versioned(T)`**, the `{"v":N,"data":...}` envelope, with
  `T.jsonl_version` for what this build writes, `T.jsonlMigrate` for what it
  reads, and `T.jsonl_version_unstamped` for a line written before any of
  this existed. It is an ordinary `std.json` type — `jsonParse` and
  `jsonStringify` — so it composes with `Reader`, `Writer`, `Tail` and
  `Follower` without a second set of names. `v` before `data` parses the
  payload straight into `T` with the borrow intact; the other order falls
  back to a `std.json.Value`. A `T` with a field named `v` is a compile error
  rather than a quiet collision.

- **Bytes a log really does contain**, handled by default. A UTF-8 byte-order mark at the start of a stream is
  not part of the first line (`skip_bom`). A raw C0 control byte other than
  tab — a NUL above all, which is what a torn write leaves behind — is the
  new `error.ControlByte`, naming the line and the offset rather than
  reaching `std.json` as a syntax error (`reject_control_bytes`). Both are
  options, so neither is a decision taken away.

- **`Writer.Options.format` adds `.pretty`**, which indents a record over
  several lines for a human, and `Reader.Options.format` adds the `.pretty`
  that reads one back by joining lines until they parse. A `.pretty` reader
  reads a minified stream too, and `max_line_bytes` bounds the joined record.

- **`Writer.writeAll(slice)`** writes a batch, byte for byte what the loop
  wrote.

- **`zig build bench`** writes and reads a million lines and prints the
  numbers, `ci/linux.sh` runs Debug and ReleaseSafe inside a container
  because a cross-compile proves nothing about reading a file at an offset,
  and the fuzz properties grew from four to eight.

## [0.1.0] - 2026-09-13

First release: the line layer over `std.json`, and nothing else.

### Added

- **`Reader(T)`** reads a `*std.Io.Reader` as a stream of typed lines, each
  carrying its value, its raw bytes and its 1-based number. One line buffer
  and one arena are recycled per line, so the cost of a stream is the cost of
  its longest line; `keep` copies a value onto a caller's allocator when it
  has to outlive the line it came from.

- **A malformed line is `error.MalformedLine`** naming the line in
  `last_error_line`, with the `std.json` error in `last_error`, or is skipped
  under `on_malformed = .skip`. An over-long line is `error.LineTooLong` and
  is discarded whole. No failure desynchronizes the stream.

- **Strings borrow from the line's own bytes** when they need no unescaping
  (`std.json`'s `.alloc_if_needed`), and the borrow's lifetime is documented
  per field rather than implied.

- **`kindOf` and `tagOf`** answer what kind of line this is from the first
  key alone, allocating nothing and parsing no value; both answer `null`
  rather than guess at an escaped key.

- **`Writer(T)` and `writeLine`** emit one minified value per line, omitting
  null optional fields by default, and count what they wrote. `parseLine` and
  `lines` cover a buffer already in memory.

- **Four `std.testing.fuzz` tests** hold the reader, `kindOf`, `tagOf` and
  `lines` to everything above, over generated lines and over a table of
  awkward inputs, with the line numbering checked against an index scan that
  shares no code with the package.

[Unreleased]: https://github.com/pedronaugusto/strand/compare/v0.22.0...HEAD
[0.22.0]: https://github.com/pedronaugusto/strand/compare/v0.21.1...v0.22.0
[0.21.1]: https://github.com/pedronaugusto/strand/compare/v0.21.0...v0.21.1
[0.21.0]: https://github.com/pedronaugusto/strand/compare/v0.20.0...v0.21.0
[0.20.0]: https://github.com/pedronaugusto/strand/compare/v0.19.0...v0.20.0
[0.19.0]: https://github.com/pedronaugusto/strand/compare/v0.18.0...v0.19.0
[0.15.0]: https://github.com/pedronaugusto/strand/compare/v0.14.0...v0.15.0
[0.14.0]: https://github.com/pedronaugusto/strand/compare/v0.13.1...v0.14.0
[0.13.1]: https://github.com/pedronaugusto/strand/compare/v0.10.0...v0.13.1
[0.10.0]: https://github.com/pedronaugusto/strand/compare/v0.9.1...v0.10.0
[0.9.1]: https://github.com/pedronaugusto/strand/compare/v0.9.0...v0.9.1
[0.9.0]: https://github.com/pedronaugusto/strand/compare/v0.8.3...v0.9.0
[0.8.3]: https://github.com/pedronaugusto/strand/compare/v0.8.2...v0.8.3
[0.8.2]: https://github.com/pedronaugusto/strand/compare/v0.8.1...v0.8.2
[0.8.1]: https://github.com/pedronaugusto/strand/compare/v0.8.0...v0.8.1
[0.8.0]: https://github.com/pedronaugusto/strand/compare/v0.7.0...v0.8.0
[0.7.0]: https://github.com/pedronaugusto/strand/releases/tag/v0.7.0
[0.6.1]: https://github.com/pedronaugusto/strand/releases/tag/v0.6.1
[0.6.0]: https://github.com/pedronaugusto/strand/releases/tag/v0.6.0
[0.5.0]: https://github.com/pedronaugusto/strand/releases/tag/v0.5.0
[0.4.0]: https://github.com/pedronaugusto/strand/releases/tag/v0.4.0
[0.3.0]: https://github.com/pedronaugusto/strand/releases/tag/v0.3.0
[0.2.0]: https://github.com/pedronaugusto/strand/releases/tag/v0.2.0
[0.1.0]: https://github.com/pedronaugusto/strand/releases/tag/v0.1.0
