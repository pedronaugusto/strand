# strand

strand reads and writes Zig values as JSON (with JSONC and JSON5), JSON Lines, ZON, URL-encoded forms,
CSV, CBOR, MessagePack, TOML, YAML, XML, INI and .env, through one mapping core that every format shares,
and reads and writes JSON-RPC 2.0's messages. Zig 0.17.1 is required.

A value of any plain Zig type is parsed straight into that type, borrowed from
the input, copied into an owner of its own, or put on an arena the caller holds,
and every parse is bounded: its input, depth, items, strings, numbers, memory
and work all have finite limits a hostile document cannot get past. How a type
is written and read is declared on the type, in one `pub const strand`
declaration that every format honours: field names and aliases, renaming,
defaults, omission, unions tagged inside their objects, and codecs of the
type's own.

JSON Lines sits on the same JSON: a stream of typed records read and written
with their line numbers and byte offsets, read backwards off the end of a file,
followed as the file grows and across rotations, and synced as often as the log
needs it.

## Install

Requires Zig 0.17.1.

```sh
bay add https://github.com/pedronaugusto/strand
```

Without [bay](https://github.com/pedronaugusto/bay):

```sh
zig fetch --save "git+https://github.com/pedronaugusto/strand#v0.22.0"
```

Then obtain the `strand` module through `b.dependency` and add it to your executable's
imports. Forward your target and optimize settings.

The build exposes one module, `strand`, whose namespaces are `strand.core`,
`strand.json`, `strand.jsonl`, `strand.jsonrpc`, `strand.zon`, `strand.urlencoded`, `strand.csv`,
`strand.cbor`, `strand.msgpack`, `strand.toml`, `strand.yaml`, `strand.xml`, `strand.ini` and
`strand.dotenv`. Zig analyses only what a program
names, so a program that names only `strand.json` compiles no JSON Lines or
airlock code.

strand has no build options. A library takes every dependency with its default options, and
options are the application's to set, so a program that reaches strand through several
packages builds one strand. JSON Schema validation is
[strand_schema](https://github.com/pedronaugusto/strand-schema), its own package on strand.

The package a project fetches is strand's build files, its Zig sources, its README and its
changelog. Its test data (the JSON, JSON5, TOML, YAML, msgpack, JCS and dotenv conformance
corpora) stays in the repository under `testdata/corpus/`.

## Stability

strand is 0.x and tracks Zig 0.17.x. A breaking change comes only in a minor release
(0.15 to 0.16), with a CHANGELOG entry saying what changed and what to write instead; a
patch release never breaks.

## Usage

[examples/usage.zig](examples/usage.zig) writes a log of `Event`s, a struct with
`kind`, `at`, optional `note` and defaulted `level` fields, and reads it back. Its
`note` declares `.omit = .null_value`, so a null note is left off the line.

<!-- BEGIN GENERATED zig build docs -- usage -->
```zig
const strand = @import("strand");

var out: std.Io.Writer.Allocating = .init(arena);
var log: strand.jsonl.Writer(Event) = .init(&out.writer, .{});
try log.write(.{ .kind = "open", .at = 1, .note = "user \"ada\"" });
try log.write(.{ .kind = "retry", .at = 2, .level = .warn });
try log.write(.{ .kind = "close", .at = 3 });

var source: std.Io.Reader = .fixed(out.written());
var events: strand.jsonl.Reader(Event) = .init(arena, &source, .{
    .parse = .{ .ignore_unknown_fields = true },
    .max_line_bytes = .literal("64KiB"),
    .on_malformed = .fail,
});
defer events.deinit();

var warnings: u32 = 0;
// A kept value has an owner of its own, here on the arena.
var last_open: ?strand.core.Parsed(Event) = null;
while (try events.next()) |line| {
    if (std.mem.eql(u8, line.value.kind, "open")) {
        last_open = try events.keep(arena, line);
    }
    if (line.value.level == .warn) warnings += 1;
    std.log.info("line {d}: {s}", .{ line.number, line.line });
}

const kind = strand.json.kindOf("{\"kind\":\"open\",\"at\":1}");
```
<!-- END GENERATED -->

[examples/logbook.zig](examples/logbook.zig) keeps a log on disk: versioned records
migrated as they are read, the last lines of a file read off its end, a follower
over a file being appended to and one resumed from a checkpoint, a union that
gained an arm, separated records, and a line protocol.

Every format, JSON and its dialects among them, declares the same calls: `parse`, `parseOwned`,
`parseLeaky` and `parseLeakySeeded`, each ending in a `ParseOptions` whose fields all have
defaults, and `write` with its `WriteOptions` (JSONC has no writer: what is written is JSON).
`ParseError(T)` and `WriteError(T)` name what reading and writing a `T` can fail with, for a
function that passes them on.

A write keeps what it needs in storage of its own, and a value that needs more, one of many map
keys or deep nesting, takes it from `WriteOptions.gpa` and gives all of it back before the call
returns; with none given, such a value is refused, with `error.OutOfMemory` (nesting past 64
levels in YAML and XML with `error.DepthLimit`), and each `gpa` says which values those are. A
function that writes what its own caller supplies passes an allocator. TOML holds the whole
document until it is written, so its `gpa` has no default, and the sorted profiles of CBOR and
MessagePack carry the allocator they hold maps on.

## JSON

`strand.json.parse(T, gpa, bytes, options)` returns a `Parsed(T)` whose strings
borrow from `bytes` where they need no unescaping: keep `bytes` alive and
unchanged while the value is used. `parseOwned` copies everything and is
independent of the input. `parseLeaky` puts the value on an arena the caller
owns and resets. `deinit` an owner exactly once.

`json.ParseOptions` says what a parse accepts, what bounds it (`limits`) and where it
reports (`diagnostics`), all at run time, and `.{}` is the default of each. Parsing is
strict: an unknown field is refused unless `.ignore_unknown_fields = true`, a key given
twice unless `.duplicates` keeps the `.first` or the `.last`, every string must be UTF-8,
and an integer is converted
from its decimal digits with no float in between, so a number that does not fit
its type is refused rather than rounded. Ignored fields and `Raw` values are
checked like the rest. The default limits are 16 MiB of input or output, 128
levels, 1,048,576 items, 8 MiB strings, 64 KiB keys, 1,024 digits, 32 MiB of
memory and 128 Mi units of work; `ParseOptions.limits` raises or lowers them.
`json.Value` is a value of any shape, its numbers kept as written; `parseStdValue`
reads into `std.json.Value` under the same limits. CBOR and MessagePack read into a
`json.Value` too: an integer is its decimal digits, a float the shortest spelling that
reads back as it, and a NaN or an infinity, which JSON cannot spell, is
`error.UnsupportedValue`. Written to them, a number spelled as an integer is an integer and
any other a float. `json.jsonc.parse`, `parseOwned`
and `parseLeaky` read JSONC, the JSON of editors' settings and `tsconfig.json`: `//`
and `/* */` comments wherever whitespace may be, and a comma after a container's last
member or element, with JSON's options and promises; it is written as JSON. JSON5 is
the next section. `json.jcs.write` and `json.jcs.canonicalize` write the JSON Canonicalization
Scheme (RFC 8785), one spelling for every value, for hashing and signing: members sorted
by their names' UTF-16 code units, numbers as ECMAScript writes doubles, no whitespace; a
name given twice, and a typed integer past ±(2^53−1), are refused.

`json.WriteOptions.escape` escapes more than JSON must: with `.html`, `<`, `>`, `&`, U+2028 and
U+2029, so that the document stands in a page's `<script>` as it is; with `.non_ascii`, every
character that is not ASCII. What is read back is the same. `.sort_names` puts every object's
members in the order of their names' bytes, a record's fields among them, and holds the document
in `gpa` to do it.

`json.patch` holds the two ways to send a change as JSON. A JSON Patch (RFC 6902) is
`[]const json.patch.Operation`, read and written as any value is; `patch.apply` makes all of its
operations to a `json.Value` or none, and `Options.diagnostics` says which one was refused.
`patch.merge` lays a JSON Merge Patch (RFC 7396) over a value, and `patch.diff` is the JSON Patch
from one value to another. Results are on the caller's arena and share what did not change;
`Options.limits` bounds what a patch that copies its own document can grow to.

`json.path` is JSONPath (RFC 9535). `Query.parse` reads a query once and `select` runs it over a
`json.Value`, giving each value it selects with where it lies: `Node.writePath` spells that as a
Normalized Path and `Node.writePointer` as a JSON Pointer. Numbers are compared by their digits,
so two integers past 2^53 are told apart. `match` and `search` ask `SelectOptions.matcher`, a
regular expression engine of the caller's: strand has none, and a query that calls them without
one is `error.MatcherMissing`. The limits bound what a short query can look at.

A field of bytes that an operating system gives, a file name or a path, is usually
text and need not be: `.as = .text_or_bytes` writes it as a string when it is UTF-8 and
otherwise as the array of its byte values, as `std.json` does, and reads either back
(CBOR and MessagePack write the second as a byte string). The same bytes always take the
same form.

Bytes that are no text go into a format of text as `.as = .base64`, `.base64url` or `.hex`: a
`[]const u8` or a `[N]u8` holds the bytes, and the document their text. CBOR and MessagePack,
which have bytes, write those for the same field and read either.

A type with a text of its own, a date or a version, is read and written as that text in every
format, through its own `parse(text)` and `format(self, writer)`. It says so once by declaring
`text_form`, or the field that holds it says `.as = .text`, which a type from elsewhere needs:

<!-- BEGIN GENERATED zig build docs -- text-form -->
```zig
const Date = struct {
    year: u16,
    month: u8,
    day: u8,

    /// `max_len`: the longest text `parse` is handed.
    pub const text_form = .{ .max_len = 10 };
    pub fn parse(text: []const u8) error{InvalidDate}!Date {
        if (text.len != 10 or text[4] != '-' or text[7] != '-') return error.InvalidDate;
        return .{
            .year = std.fmt.parseInt(u16, text[0..4], 10) catch return error.InvalidDate,
            .month = std.fmt.parseInt(u8, text[5..7], 10) catch return error.InvalidDate,
            .day = std.fmt.parseInt(u8, text[8..10], 10) catch return error.InvalidDate,
        };
    }
    pub fn format(d: Date, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d:0>4}-{d:0>2}-{d:0>2}", .{ d.year, d.month, d.day });
    }
};
const Release = struct {
    day: Date, // "2026-12-28"
    version: std.SemanticVersion, // "1.2.3"
    pub const strand = .{ .fields = .{ .version = .{ .as = .text } } };
};
```
<!-- END GENERATED -->

What `parse` refuses is `error.SyntaxError`. The spelling goes through an optional, a list or
a map to what it holds.

A map of any names is one of std's unmanaged hash maps, or `strand.core.Pairs(K, V)`, which
keeps the entries as a slice in the order they came:

<!-- BEGIN GENERATED zig build docs -- maps -->
```zig
const Config = struct {
    ports: std.StringHashMapUnmanaged(u16) = .empty,
    limits: std.array_hash_map.Auto(Level, u32) = .empty, // keyed by an enum
};
```
<!-- END GENERATED -->

A key is text, an enum's name, an integer's digits or the text of a type that spells itself;
CBOR, MessagePack and YAML take a key of any scalar as it is. The map's memory is the parsed
value's: no `deinit` of its own. A key given twice is refused, or its first or last value kept,
as `.duplicates` says. std's hashes have no seed, so keys can be chosen that collide: comparing
them is charged, and `limits.work` ends such a document. Read what a stranger sends into `Pairs`,
which such keys do not slow.

`.flatten = true` on a field takes its key away. A record's members then stand among its
parent's, which is how several records share a part; a map keeps every member no field names,
instead of refusing or losing it:

<!-- BEGIN GENERATED zig build docs -- flatten -->
```zig
const Page = struct { limit: u16 = 20, after: ?[]const u8 = null };
const Rest = strand.core.Pairs([]const u8, strand.json.Value);
const Query = struct {
    name: []const u8,
    page: Page = .{},
    rest: Rest,
    pub const strand = .{ .fields = .{ .page = .{ .flatten = true }, .rest = .{ .flatten = true } } };
};
// {"name":"x","limit":5,"color":"red"}
```
<!-- END GENERATED -->

A name that two of the records have is refused when it is compiled, a name given twice when it
is read. A member not given takes what the flattened field's default holds, or its own default.
Every format reads and writes both, but that CSV, whose columns are the row type's, only reads
what it keeps.

A union that says `.untagged = true` is written as what its arm holds and nothing else, and
read as the first arm the value fits, so the narrower arm is declared first:

<!-- BEGIN GENERATED zig build docs -- untagged -->
```zig
const Port = union(enum) {
    number: u16,
    range: struct { from: u16, to: u16 },
    name: []const u8,
    pub const strand = .{ .untagged = true };
};
// [80,{"from":8000,"to":8080},"http"]
```
<!-- END GENERATED -->

A value that fits none is `error.UnknownVariant`. Each arm tried reads the value again, which
counts as work against the limits. CSV, INI, .env and forms cannot go back and refuse such a
union when it is compiled.

`strand.json.write(output, value, options)` writes checked JSON, minified or
indented. A null optional is written as `null`, or left off with `.nulls = .omit`
(one field says the same for itself with `.omit = .null_value`). Output is published a stage at a time, so a failure can leave a prefix
in a destination that drains: write into a fixed or allocating writer first where
nothing must reach the sink unless all of it does. `writeObjectOpen` writes a
struct but for its closing brace, for a member computed over the bytes before it,
such as a checksum. `json.Raw` is one JSON value kept as its bytes: checked when it
is read, written back as it came (a line break between its tokens as a space, so a
record stays a line; with `.raw = .syntax`, any JSON at all, a name given twice, deep
nesting and long numbers included), `Raw.null` as a default, `Raw.encode` to make one from a value
and `raw.parse(T, arena, options)` to read one as a type.

A document longer than memory, or one still arriving, is read off a `*std.Io.Reader` with
`strand.json.Reader`, which holds one value at a time: an element or a member's value read as a
type, or a token. This reads the rows of `{"count":2,"rows":[...]}` one by one:

<!-- BEGIN GENERATED zig build docs -- reader -->
```zig
var reader: strand.json.Reader = .init(gpa, input, .{});
defer reader.deinit();
try reader.begin(.object);
while (try reader.member()) |name| {
    if (std.mem.eql(u8, name, "rows")) {
        try reader.begin(.array);
        while (try reader.element(Row, arena.allocator())) |row| {
            defer _ = arena.reset(.retain_capacity);
            try store(row);
        }
    } else try reader.skip();
}
```
<!-- END GENERATED -->

`next` hands out the tokens themselves. The limits are for each value, not the document. A
value that is no `Row` is an error and the next `element` goes on behind it; damaged JSON ends
the reading. An object entered by `begin` or `next` does not compare its names, which would all
have to be held, so a name given twice comes twice.

`strand.json.Writer` writes such a document: `begin`, `name`, `value` and `end`, with a comma
or a line break where one belongs, and `finish` to be told that it is whole. A call JSON has no
place for is `error.Misplaced` and writes nothing.

`json.schema.of(T, options)` is the JSON Schema (2020-12) of what strand reads for
`T` (`.direction = .decode`, the default) or writes (`.encode`), made at compile time
from the same declarations the codec reads: a string constant, nothing at run time. A
struct is an object whose fields are its properties, those without a default required
when read and those always written required when written, with no other member unless
the parse passes over unknown fields; a field's and a type's `description` in its `strand`
declaration is the schema's; names follow casing and aliases (read, never written);
integers carry their width's bounds or the field's `range`; an enum is its names; an
optional admits null; a union follows its tagging (external, internal, adjacent or none); an
aegis duration or size is text, any other aegis scalar its integer; `Raw` and `Value`
admit anything; a type that contains itself is written once, under `$defs`. A type with a
codec of its own declares `strand_json_schema`, since strand cannot know what the codec
writes, and one that does not is refused when it is compiled.

A parse can accept more than the strict default. Three more fields of `ParseOptions` say
so: `.names = .fold_case` matches a name exactly and then by case folding,
`.integers = .digits` takes an integer only as written as one, and
`.invalid_unicode = .replace` reads a byte that is not UTF-8 and a lone surrogate
escape as U+FFFD. Two choices change which code is compiled, so they are given at
compile time: `json.Reading(shape)` is the same namespace for another `json.Shape`.
`.duplicates = .merge` reads a member given again into what the first left, and
`.by_type` leaves it to each record's `strand.duplicates`, which no other JSON parse reads;
such a reading's `ParseOptions` has no `duplicates`. `.nulls = .keep` lets `null` keep a
value that has no null (a sequence or map emptied, a fresh value its type's zero).

<!-- BEGIN GENERATED zig build docs -- go -->
```zig
// As Go's encoding/json reads into the matching Go type.
const GoJson = strand.json.Reading(.{ .duplicates = .merge, .nulls = .keep });
const go: GoJson.ParseOptions = .{
    .ignore_unknown_fields = true,
    .names = .fold_case,
    .integers = .digits,
    .invalid_unicode = .replace,
};
const value = try GoJson.parseLeaky(T, arena, bytes, go);
```
<!-- END GENERATED -->

That reading is held to Go 1.27 over 120 000 random documents. `json.parsePrefixLeaky` reads one
value off the front of its input and says where it ended, leaving the rest.

A few fields can be read out of a large JSON value without parsing the rest.
`json.Members` goes over an object's members one at a time, as they are asked
for: each member's name, its value as the bytes it is written as, and where both
lie (the member's start, the value's span, and the `,` before it, so a checksum
written as a last member covers exactly the bytes before it). It allocates
nothing, reads any spelling JSON allows (whitespace, escaped names), and checks
what it reads with the parser's grammar and limits; `member.is("id")` compares a
name without unescaping it, `member.which(&.{ "id", "kind" })` says which of several
it is, `json.intOf` reads an integer member, and a reader
that has what it wants stops, the rest of the line unread. `finish` reads to the
end and checks the bytes are one object.

<!-- BEGIN GENERATED zig build docs -- members -->
```zig
var members: strand.json.Members = undefined;
members.init(line, .{});
while (try members.next()) |member| {
    if (member.is("seq")) seq = strand.json.intOf(u64, member.value);
}
```
<!-- END GENERATED -->

A line can also be routed without checking it: `kindOf` reads its first key,
`tagOf` the arm of a union it holds, and `memberOf` and `memberStringOf` one
member wherever it is, each as a view into the line.

A value deeper in is found by its JSON Pointer (RFC 6901), in the document's bytes or in a
parsed value. `json.lookup` reads the bytes up to the value and checks what it reads, with
nothing allocated; what it finds is a `json.Raw`:

<!-- BEGIN GENERATED zig build docs -- pointer -->
```zig
const name = try strand.json.lookup(bytes, "/jobs/0/name", .{}) orelse return error.NoJob;
const text = try name.parse([]const u8, arena, .{});

const value = try strand.json.parseLeaky(strand.json.Value, arena, bytes, .{});
const same = (try value.pointer("/jobs/0/name")).?.string;
const jobs = value.get("jobs").?.array;
```
<!-- END GENERATED -->

`json.Value.eql` compares two values: numbers by what they are worth (`1` is `1.0`), objects in
any order. The values of TOML, YAML, CBOR and MessagePack have `get`, `pointer` and `eql` too; a key
of the last three may be any value, and is one to their `get`.

## JSON5

`strand.json.json5` reads JSON5 (json5.org), JSON for people to write, through the
JSON reader in its third dialect, with JSON's options and promises: `parse`,
`parseOwned` and `parseLeaky`. JSON5 is JSONC's comments and trailing commas, and keys
as ECMAScript identifier names (Unicode letters and digits by the Unicode xenoglyph
carries, `\u` escapes in them), strings in single quotes and continued on the next line
after a backslash, ECMAScript's escapes (`\v`, `\0`, `\xHH`, any other character as
itself), a control character standing in a string as itself, numbers in hexadecimal,
with a plus, or with a point and no digits on one side of it, `Infinity` and `NaN`, and
Unicode's space separators, U+2028 and U+2029 as white space. A key given twice is
refused unless `duplicates` says otherwise, however each is spelled (`a`, `'a'`,
`\u0061`), and a lone surrogate escape is refused unless `invalid_unicode` replaces it;
JSON5's reference implementation keeps the last key and the lone surrogate. A number
past a float's range is out of it, as in JSON, where the reference reads `Infinity`. A
comment is passed over unread, as in JSONC, so a byte in one that is not UTF-8 is not
looked at.
`json.Value` keeps each number as it was written, so `0x1F` stays `0x1F`.
`json.json5.write` writes JSON, but that a float JSON cannot spell is written
`Infinity`, `-Infinity` or `NaN`, and a `Value`'s number and a `Raw` are checked as
JSON5; `json.write` refuses them. A `Raw`'s comments are written with it, and a `//` one
keeps the line break that ends it. The json5 project's json5-tests run in the tests,
each case read as the reference reads it. [examples/json5.zig](examples/json5.zig)
reads and writes a build's settings.

<!-- BEGIN GENERATED zig build docs -- json5 -->
```zig
const strand = @import("strand");

const text =
    \\// The build's settings.
    \\{
    \\  name: 'relay',
    \\  jobs: +8,
    \\  umask: 0x1ED,           // 0755
    \\  timeout: Infinity,      /* no limit */
    \\  targets: ['linux', "macos",],
    \\  banner: 'Built by \
    \\the relay',
    \\}
;
var settings = try strand.json.json5.parse(Settings, gpa, text, .{});
defer settings.deinit();
std.debug.assert(settings.value.umask == 0o755);
std.debug.assert(std.math.isPositiveInf(settings.value.timeout));
std.debug.assert(std.mem.eql(u8, settings.value.banner, "Built by the relay"));

// Any document: a number stays as it was written.
var value = try strand.json.json5.parse(strand.json.Value, gpa, text, .{});
defer value.deinit();
std.debug.assert(std.mem.eql(u8, value.value.object[2].value.number, "0x1ED"));

// Written as JSON, but for the floats JSON cannot spell.
var out: std.Io.Writer.Allocating = .init(gpa);
try strand.json.json5.write(&out.writer, settings.value, .{});
std.debug.assert(std.mem.eql(u8, out.written(),
    \\{"name":"relay","jobs":8,"umask":493,"timeout":Infinity,"targets":["linux","macos"],"banner":"Built by the relay"}
));
```
<!-- END GENERATED -->

## JSON Lines

`strand.jsonl.Reader(T)` reads records off a `*std.Io.Reader`, each parsed
as `json.parseLeaky` parses under `Options.parse`. A record and its
value last until the next read: `keep` copies one into an owner of its own.
Lines are numbered from 1 and placed by byte offset, `max_line_bytes` bounds each
one (a longer line is consumed whole and refused, and reading carries on), a raw
control byte marks a line as damaged, and `on_malformed = .skip` passes over bad
lines while counting them. `lines.fault` says which line was refused last, why
and where. `LineReader` is the same framing with nothing parsed, for a caller
with its own reading of a line; `Decoder(T)` is the same framing over chunks the
caller pushes.

`Writer(T)` writes one record a line and asks the destination to drain, and the
file to sync, as often as its policies say: never, per record, per batch or every
`n` records. `init` takes any `*std.Io.Writer`; `initFile` takes a file's writer and, in its
`FileOptions`, the `sync` policy, which a writer with no file has no field for. A sync is
[airlock](https://github.com/pedronaugusto/airlock)'s
`syncFile` at level `.data`, and `Writer.reached` says what the last one reached;
a failed sync stops the writer, and one the `std.Io` cancels is `error.Canceled` and does
not: the next covers its records too. With `.bound = .{ .gpa = gpa, .max_line_bytes = n }` a
writer refuses a record past `n` bytes before any of it is written, encoding each on memory
it keeps until `deinit`. Pretty records span lines, and an ASCII record
separator in front of every record (RFC 7464) makes a torn write visible to the
reader.

`Tail(T)` reads a seekable file backwards, and `last(gpa, n)` hands back the last
`n` records in one owner. `Follower(T)` reads a file to its end and then as it
grows, on the `std.Io` each blocking call is given, follows a path across
rotations through an `Opener`, and takes a checkpoint to resume from: the file's
identity, the offset and the line number. `Versioned(T)` wraps a record as
`{"v":2,"data":{...}}` and hands an older one to the type's `jsonlMigrate`.
`jsonl.Reading(shape)` has the four readers over `json.Reading(shape)`.

## JSON-RPC

`strand.jsonrpc` reads and writes the messages of JSON-RPC 2.0, without I/O and without
framing: a line, an HTTP body or an event is the transport's. `decode` tells a message
apart as a request, a notification, a result or a failure and hands on `params`, `result`
and an error's `data` as the bytes they were written as, checked as JSON, for a parse into
the type they are. Nothing is allocated for a message with no escape in its strings; text
and values point into the bytes given, or into the arena where an escape was undone.
`decodeBatch` reads an array's elements each on its own.

A message that is refused is `error.Malformed` where the bytes are not JSON and
`error.Invalid` where what was read of them is no message, and `Diagnostics` holds what to answer
it with: the code, the id when one could be read, and a reason. An id is a string or an
integer; a null or fractional one is refused. `.version = .optional` also reads a message
with no `jsonrpc` member, as some peers send, and still refuses one that says `"1.0"`.
`.invalid_unicode = .replace` reads a message with a lone surrogate escape or a byte that is
not UTF-8 in it, which is what an editor sends of a text cut in the middle of an emoji; its
values are handed on as written, for a parse that replaces too.

The writers take the structs `decode` gives, so what is read can be written back.
`params`, `result` and `data` are written as given, and each must be one JSON value;
`beginResult` and `endResult` go around a result written in place.

<!-- BEGIN GENERATED zig build docs -- jsonrpc -->
```zig
const jsonrpc = strand.jsonrpc;

var why: jsonrpc.Diagnostics = .{};
const message = jsonrpc.decode(arena, line, .{ .diagnostics = &why }) catch |err| switch (err) {
    error.OutOfMemory => return err,
    error.Malformed, error.Invalid => return jsonrpc.writeFailure(output, .{
        .id = why.id,
        .code = why.code,
        .message = why.reason,
        .data = null,
    }, .{}),
};
switch (message) {
    .request => |request| {
        const sum = try add(arena, request.params);
        try jsonrpc.beginResult(output, request.id, .{});
        try strand.json.write(output, sum, .{});
        try jsonrpc.endResult(output);
    },
    .notification, .result, .failure => {},
}
```
<!-- END GENERATED -->

## ZON

`strand.zon` reads and writes ZON, the notation Zig writes its data in, with
`parse`, `parseOwned`, `parseLeaky` and `write` and the limits, ownership and
field policy of JSON. The grammar is `std.zon`'s, read in one pass with no syntax
tree, so a document is bounded before anything is allocated for it, and what is
not data (an import, a call, an operator, a name but `true`, `false`, `null`,
`inf` and `nan`) is not read. `write` produces `std.zon`'s own layout, byte for
byte, or only the whitespace the syntax needs with `.whitespace = false`.
[examples/zon.zig](examples/zon.zig) reads a settings file.

<!-- BEGIN GENERATED zig build docs -- zon -->
```zig
const strand = @import("strand");

const source =
    \\// What to run, and how hard to try.
    \\.{
    \\    .name = "nightly build",
    \\    .mode = .careful,
    \\    .tags = .{ "linux", "release" },
    \\    .limit = 0x10_000,
    \\}
;

// `name` and the tags are spans of `source`: nothing was copied for them.
var settings = try strand.zon.parse(Settings, gpa, source, .{});
defer settings.deinit();

// Written back in Zig's own layout; a default is a field like any other.
var out: std.Io.Writer.Allocating = .init(gpa);
try strand.zon.write(&out.writer, settings.value, .{});

// A mistake is an error that says where it was.
var diagnostics: strand.core.Diagnostics = .{};
const bad = ".{ .name = \"x\",\n   .retries = 300 }";
if (strand.zon.parse(Settings, gpa, bad, .{ .diagnostics = &diagnostics })) |_| {
    unreachable; // unreachable: 300 does not fit a u8.
} else |err| {
    std.log.info("{s}, line {d}", .{ @errorName(err), diagnostics.line.? });
}
```
<!-- END GENERATED -->

It differs from `std.zon` where strand's promises differ: a number past the width of
its type is an error and never infinity; a byte slice is text, or arbitrary bytes with
`.as = .bytes`, and a tuple of numbers is a list of numbers; a `union` with no tag type and a
nested optional have no meaning in ZON and are refused when the type is compiled.

A `build.zig.zon` has fields its reader does not know, and Zig lets them be. `zon.Tree` is a
document as Zig's own syntax tree, asked for what the reader wants: `fields`, `field`, `items`,
`string`, `enumLiteral`, `boolean` and `unsigned`, each null for a value of another kind. It is held to
a size and a depth before it is parsed, and its `Diagnostics` say what is wrong, line and column.

## URL-encoded forms

`strand.urlencoded` reads and writes application/x-www-form-urlencoded: the
bodies of HTML forms and the query strings of URLs (without the `?`), with
`parse`, `parseOwned`, `parseLeaky` and `write` and the limits, ownership and
field policy of the other formats. Pairs are split as the WHATWG URL standard
splits them, `+` is a space and `%XX` a byte; a `%` not followed by two
hexadecimal digits is refused rather than kept. A name's bracketed path makes
the flat pairs a tree, read as the type asks wherever the pairs stand:
`user[name]` is a member of a record, `tag=a&tag=b` and `tag[]=a&tag[]=b` are a
sequence of values. Every value is text until the type asks for a number (in
JSON's spelling), a boolean (`true`, `false`), a name or raw bytes. A form has no
null and no sequence of records: `write` leaves out a null, an empty sequence and
a record of nothing, so those fields read back through their defaults, and refuses
a sequence of records and a map's key with a bracket in it, which would be read as
a path. It writes what a browser's form serializer writes, every
byte but letters, digits and `*-._` percent-encoded, brackets included.
[examples/form.zig](examples/form.zig) reads a search query.

<!-- BEGIN GENERATED zig build docs -- form -->
```zig
const strand = @import("strand");

// `+` is a space, `%XX` a byte; the brackets may come encoded or not.
const query = "q=zig+serde&tag=json&filter%5Blang%5D=zig&tag=toml&filter[stars]=100";
var search = try strand.urlencoded.parse(Search, gpa, query, .{});
defer search.deinit();
std.debug.assert(std.mem.eql(u8, search.value.q, "zig serde"));
std.debug.assert(search.value.tag.len == 2);
std.debug.assert(search.value.filter.stars.? == 100);

// Written as a browser's form serializer writes it.
var out: std.Io.Writer.Allocating = .init(gpa);
try strand.urlencoded.write(&out.writer, search.value, .{});
std.debug.assert(std.mem.eql(u8, out.written(), "q=zig+serde&page=1&tag=json&tag=toml&filter%5Blang%5D=zig&filter%5Bstars%5D=100"));

// A name given twice where one value belongs is refused.
if (strand.urlencoded.parse(Search, gpa, "q=a&q=b", .{})) |_| {
    unreachable; // unreachable: `q` holds one value.
} else |err| std.debug.assert(err == error.DuplicateField);
```
<!-- END GENERATED -->

## CSV

`strand.csv` reads and writes CSV as RFC 4180 has it, with `parse`, `parseOwned`,
`parseLeaky` and `write` for a whole document and `Reader(T)` and `Writer(T)` for a
row at a time, and the limits, ownership and field policy of the other formats. A
document is a slice of rows: a struct, read by the header's names in whatever order
the columns stand, or a tuple or an array, read by position where there is no header.
A `Dialect` names the delimiter, the quote, whether there is a header and the line
ending written, and what else a file has that the RFC does not, as below; CRLF and LF both
end a record read. A field holding the delimiter, the
quote or a line break is quoted, its quotes doubled; a quote anywhere else, a field
count that is not the header's, and a lone carriage return are refused. Every field
is text until the type asks for a number (in JSON's spelling), a boolean, a name or
bytes; an empty unquoted field is a null where the type takes one, and the writer
quotes empty text so it reads back as text. A field holds a value alone: a nested
record or sequence is refused, and so is a row that would be an empty line, its one
column a null. `Reader` frames rows on JSON Lines' line reader,
joining lines while a quoted field is open, held to `max_row_bytes`; a row that is not
a `T` is `error.MalformedRow`, and the reader reads on.
[examples/table.zig](examples/table.zig) reads a table of readings.

<!-- BEGIN GENERATED zig build docs -- csv -->
```zig
const strand = @import("strand");

// Columns in any order; a quoted field may hold commas, quotes and lines.
const table =
    "celsius,station,note\r\n" ++
    "21.5,\"Lisbon, PT\",\r\n" ++
    "-3,Oslo,\"wind \"\"strong\"\"\"\r\n";
var readings = try strand.csv.parse([]const Reading, gpa, table, .{});
defer readings.deinit();
std.debug.assert(std.mem.eql(u8, readings.value[0].station, "Lisbon, PT"));
// An empty field is a null where the type takes one.
std.debug.assert(readings.value[0].note == null);

// Written in the struct's order, with RFC 4180's quoting.
var out: std.Io.Writer.Allocating = .init(gpa);
try strand.csv.write(&out.writer, readings.value, .{});
std.debug.assert(std.mem.startsWith(u8, out.written(), "station,celsius,note\r\n\"Lisbon, PT\",21.5,\r\n"));

// A row at a time off a reader, numbered, in a dialect of its own.
var source: std.Io.Reader = .fixed("station;celsius\nRome;30\n");
var rows: strand.csv.Reader(Reading) = .init(gpa, &source, .{ .parse = .{ .dialect = .{ .delimiter = ';' } } });
defer rows.deinit();
while (try rows.next()) |row| {
    std.debug.assert(row.number == 1);
    std.debug.assert(row.value.celsius == 30);
}
```
<!-- END GENERATED -->

Files that RFC 4180 does not describe are read by a dialect that does:

<!-- BEGIN GENERATED zig build docs -- dialect -->
```zig
const table =
    "# exported 2026-12-28\n" ++
    "station , celsius , note\n" ++
    "Lisbon  , 21.5    , \"calm, \\\"dry\\\"\"\n" ++
    "Oslo\n";
const Station = struct { station: []const u8, celsius: ?f64 = null, note: []const u8 = "" };
var stations = try strand.csv.parse([]const Station, gpa, table, .{
    .dialect = .{ .comment = '#', .trim = true, .escape = '\\', .uneven = true },
});
defer stations.deinit();
// Lisbon, 21.5, `calm, "dry"`; Oslo with its defaults
```
<!-- END GENERATED -->

`comment` makes a line that begins with it none, `trim` takes the spaces and tabs around a
field off (what is in quotes is kept), and `escape` is a byte that takes the one after it as
itself, so `\n` is an n. `uneven` lets a row end before the header does, its missing fields
their defaults, or go on past it, which is an unknown field and so refused unless
`ignore_unknown_fields` is set. `quote_all` quotes every field written but a null. A dialect
is written as it is read: a field that would begin a comment or lose its white space is
quoted, and a quote is escaped where there is an escape. `Reader` and `Writer` take them all.

## CBOR

`strand.cbor` reads every well-formed RFC 8949 item and writes preferred
serialization: the shortest heads, the shortest float that holds a value exactly,
definite lengths. `parse`, `parseOwned`, `parseLeaky` and `write` keep the other
formats' limits, ownership and field policy; a definite string is borrowed, a chunked
one joined. Text and byte strings stay apart, integers run from -2^64 to 2^64 - 1, and
a length past the input is refused before anything is counted for it. A typed value
takes what it asked for: a tag it did not ask for, `undefined` and a simple value are
refused. `cbor.Value` holds any item with its distinctions (tags, simple values,
`undefined`, keys of any kind); `cbor.Tagged(T, n)`, `cbor.DateTime` (tag 0) and
`cbor.Epoch` (tag 1) ask for their tags by name, and `cbor.Bignum` is an integer of any
width, under tag 2 or 3 past 64 bits.
`.profile = .{ .deterministic = gpa }` writes RFC 8949's core deterministic encoding (map keys
sorted by their encodings) and `.{ .length_first = gpa }` its length-first ordering, each
holding a map on the allocator it carries until the map closes, and refusing a key given twice
and a `cbor.Raw`, whose bytes may be of any encoding: parsed as a `cbor.Value`, it is written.

## MessagePack

`strand.msgpack` reads every format family of the MessagePack specification and
writes each value in its smallest format, as the specification asks: the shortest
integer family, float 32 wherever it holds a float's bits (a NaN's payload included),
the shortest length header. `parse`, `parseOwned`, `parseLeaky` and `write` keep the
other formats' limits, ownership and field policy; strings, binaries and extension
data are borrowed from the input. str is strict UTF-8 and stays apart from bin,
integers run from -2^63 to 2^64 - 1 and never become floats or enum names, the
reserved byte 0xc1 is refused, and a length past the input is refused before anything
is counted for it. `msgpack.Value` holds any value with its distinctions;
`msgpack.Ext` any extension with its type and data, and `msgpack.Timestamp` the
timestamp extension (type -1) in all three forms, nanoseconds checked.
`.profile = .{ .deterministic = gpa }` sorts each map's entries by their encoded keys, on the
allocator it carries, and refuses a key given twice and a `msgpack.Raw`: strand's own profile, as
MessagePack defines none. A tuple of scalars is read and written with no allocation at all.

## TOML

`strand.toml` reads TOML 1.1.0, or 1.0.0 with `.version = .v1_0`, and writes documents
both read. `parse`, `parseOwned`, `parseLeaky` and `write` keep the other formats'
limits, ownership and field policy. A document is read whole before its first value is
handed on, since TOML writes a table in parts (headers, dotted keys, arrays of tables),
and every rule about defining a table is checked as it is read: a key given twice, a
table defined twice, a table added to an inline one, a static array extended by
`[[...]]` are refused whatever the type asks. Integers are TOML's signed 64 bits and
floats binary64, both refused past their range rather than rounded; an integer reads
where a float belongs. The four kinds of date and time are types of their own,
`toml.OffsetDateTime`, `toml.LocalDateTime`, `toml.LocalDate` and `toml.LocalTime`,
never one read as another or as text, a fraction kept to the nanosecond (finer digits
truncated, as TOML says); in another format each is its RFC 3339 text. TOML has no
null: an optional is absent, and a write refuses a null unless `.nulls = .omit` leaves
it out. `toml.Value` holds any document with its distinctions. The writer, on the
allocator given, puts a table's values before its tables, each table under its
`[header]`, an array of tables as `[[sections]]`, anything else inline.
[examples/config.zig](examples/config.zig) reads a service's configuration.

<!-- BEGIN GENERATED zig build docs -- toml -->
```zig
const strand = @import("strand");

const text =
    \\name = "relay"
    \\started = 2026-10-14 09:30:00+01:00
    \\listen = { host = "0.0.0.0", port = 8_443 }
    \\
    \\[[jobs]]
    \\kind = "backup"
    \\path = "/var/relay"
    \\
    \\[[jobs]]
    \\kind = "report"
    \\to = "ops@example.com"
;
var config = try strand.toml.parse(Config, gpa, text, .{});
defer config.deinit();
std.debug.assert(config.value.listen.port == 8443);
std.debug.assert(config.value.started.offset_minutes == 60);
std.debug.assert(config.value.jobs[0].backup.keep == 7);

// Written back: values first, then each table under its header. TOML
// has no null, so a null optional is left out only when asked.
var out: std.Io.Writer.Allocating = .init(gpa);
try strand.toml.write(&out.writer, config.value, .{ .gpa = gpa, .nulls = .omit });
std.debug.assert(std.mem.startsWith(u8, out.written(), "name = \"relay\"\nstarted = 2026-10-14T09:30:00+01:00\n\n[listen]\n"));

// Any document as a value, its four kinds of date and time kept apart.
var value = try strand.toml.parse(strand.toml.Value, gpa, "day = 2026-10-14\nat = 07:30", .{});
defer value.deinit();
std.debug.assert(value.value.get("day").? == .local_date);
std.debug.assert(value.value.get("at").?.local_time.hour == 7);
```
<!-- END GENERATED -->

## YAML

`strand.yaml` reads YAML 1.2 under its core schema and writes block-style documents.
`parse`, `parseOwned` and `parseLeaky` read a stream's one document (no document is an
empty one, null; a second is refused), `parseStream` and its owned and arena forms read
every document, and `write` and `writeStream` write them, all with the other formats'
limits, ownership and field policy. Block and flow collections, every scalar style,
directives and multi-document streams are read, and so are anchors and aliases: an
alias is its anchor's node again. Their expansion is held to the item limit before
anything is read, so aliases of aliases cannot grow a small document past it. A plain
scalar is what the field reading it asks for, where its spelling is one (`version: 1.10`
reads into a string as `1.10` and into a float as 1.1), and otherwise what the core
schema says: null, a boolean, an integer, a float, else a string. YAML 1.1's `yes`, `no`,
`on` and `off` are a boolean where the field is a `bool`, and strings anywhere else; `0b1`
is a string. `.merge_keys = true` has a mapping's `<<` give it the members of the mapping
it names that it has not itself (`<<: *defaults`), each counted against the limits as if
written out; without it `<<` is a key. A key given twice in a mapping is refused. A tag
the core schema lacks names the arm of a union (`!wait 3` is read as `wait: 3` is, and
`WriteOptions.unions = .tag` writes it so), and `yaml.Value` keeps it (`tagged`); any other
type refuses it rather than read the value with its meaning dropped. `yaml.Value` holds any document, mapping keys of any kind included, and a number
past 128 bits or a binary64's range as it is spelled. The writer quotes a string only
where it would read back as something else, and writes one of several lines as a block of
them (`|`) where a block can hold it; `.block_text = false` keeps it on one line.
[examples/deploy.zig](examples/deploy.zig) reads a stream of services.

<!-- BEGIN GENERATED zig build docs -- yaml -->
```zig
const strand = @import("strand");

const text =
    \\name: api
    \\image: registry.example/api
    \\version: 1.10        # a string field: read as written
    \\replicas: 3
    \\requests: {cpu: 0.25, memory: 128Mi}
    \\limits: {cpu: 1, memory: 512Mi}
    \\ports: [8080, 9090]
    \\---
    \\name: worker
    \\image: registry.example/worker
    \\version: 2.0
    \\requests: &small {cpu: 0.5, memory: 256Mi}
    \\limits: *small       # the anchor's mapping again
    \\debug: true
;
var services = try strand.yaml.parseStream(Service, gpa, text, .{});
defer services.deinit();
std.debug.assert(services.value.len == 2);
std.debug.assert(std.mem.eql(u8, services.value[0].version, "1.10"));
std.debug.assert(services.value[1].limits.cpu == 0.5);
std.debug.assert(services.value[1].replicas == 1);

// Written back, one document after another: a string that would read
// as something else is quoted.
var out: std.Io.Writer.Allocating = .init(gpa);
try strand.yaml.writeStream(&out.writer, services.value, .{});
std.debug.assert(std.mem.startsWith(u8, out.written(), "name: api\nimage: registry.example/api\nversion: \"1.10\"\n"));

// Any document as a value, by the core schema: no YAML 1.1 booleans.
var value = try strand.yaml.parse(strand.yaml.Value, gpa, "on: yes\nretries: 0x10\nratio: .5", .{});
defer value.deinit();
std.debug.assert(std.mem.eql(u8, value.value.field("on").?.string, "yes"));
std.debug.assert(value.value.field("retries").?.integer == 16);
```
<!-- END GENERATED -->

## XML

`strand.xml` reads XML 1.0 and writes it. `parse`, `parseOwned` and `parseLeaky` read a
document's root element as a type, with the other formats' limits, ownership and field
policy. The names say where a member is, as quick-xml's serde names do: a field named
`@name` is an attribute, `$text` is the element's text, any other name a child element.
Children of one name read into a slice wherever they stand; read into one value, a
second is a field given twice. An element read as a number, a boolean or a string is
its text (numbers and booleans in XML Schema's forms), its attributes unknown fields; a
union is the element named for its arm, and a union at the root is the root's name.
Namespace declarations are scope, not members: names are matched as written
(`soap:Envelope`), each prefix checked as bound. `xml.Element` holds any element, its
content in order, mixed content and namespace declarations included. `xml.Scanner`
reads a document's tokens for a reader of one too large to read whole, and `xml.Writer`
writes one a piece at a time: `begin`, `attribute`, `text`, `cdata`, `comment`,
`instruction` and `end`, `element` for a value as `xml.write` writes it, and `copy` for a
scanner's token, so that a document can be changed on its way through with neither held. A
piece XML has no place for is refused and leaves nothing written.

A document is read safely: its doctype's own entities are expanded within the limits,
each expansion charged as it is made, so an entity that would grow a small document
past them (a billion laughs) is refused; an external entity is never fetched, and a
reference to one is refused. UTF-8 and UTF-16 by its byte-order mark are read; a document
declared in another encoding is read only when it is ASCII. The writer quotes and escapes
what XML needs, writes attributes before children (declare `@` fields first), leaves a
null field out, and refuses a character XML cannot hold. White space between child
elements is formatting, and read only where the element's content is mixed; white space
that is all an element holds is its text, and nothing to a record with no `$text` or to
a list of its children.
[examples/listing.zig](examples/listing.zig) reads a bucket listing.

<!-- BEGIN GENERATED zig build docs -- xml -->
```zig
const strand = @import("strand");

const text =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
    \\  <Name>photos</Name>
    \\  <IsTruncated>false</IsTruncated>
    \\  <Contents><Key>2026/beach.jpg</Key><Size>434234</Size></Contents>
    \\  <Contents><Key>a &amp; b.txt</Key><Size> 7 </Size><StorageClass>GLACIER</StorageClass></Contents>
    \\</ListBucketResult>
;
var listing = try strand.xml.parse(Listing, gpa, text, .{});
defer listing.deinit();
std.debug.assert(listing.value.Contents.len == 2);
std.debug.assert(std.mem.eql(u8, listing.value.Contents[1].Key, "a & b.txt"));
std.debug.assert(listing.value.Contents[1].Size == 7);

// `@name` is an attribute; attributes come before children.
var out: std.Io.Writer.Allocating = .init(gpa);
try strand.xml.write(&out.writer, Entry{ .@"@id" = 7, .title = "Hello & welcome", .link = .{ .@"@href" = "/7" } }, .{ .root = "entry", .declaration = false });
std.debug.assert(std.mem.eql(u8, out.written(), "<entry id=\"7\"><title>Hello &amp; welcome</title><link href=\"/7\" rel=\"alternate\"/></entry>"));

// A document's own entities are expanded; an external one is never fetched.
const doctype = "<!DOCTYPE p [<!ENTITY who \"World\">]><p class=\"x\">Hello, <b>&who;</b>!</p>";
var element = try strand.xml.parse(strand.xml.Element, gpa, doctype, .{});
defer element.deinit();
std.debug.assert(std.mem.eql(u8, element.value.attribute("class").?, "x"));
std.debug.assert(std.mem.eql(u8, element.value.child("b").?.text, "World"));
const external = "<!DOCTYPE p [<!ENTITY x SYSTEM \"file:///etc/passwd\">]><p>&x;</p>";
std.debug.assert(strand.xml.parse(strand.xml.Element, gpa, external, .{}) == error.UnsupportedValue);
```
<!-- END GENERATED -->

## INI

`strand.ini` reads and writes INI in a dialect, Python configparser's unless another is
given: `#` and `;` comment lines, `=` and `:` between a key and its value, a value
continued on the lines indented under its key (blank lines within kept), keys lowercased
by Unicode's full mapping as configparser's `optionxform` does, section names as
written. `parse`, `parseOwned` and `parseLeaky` read a document into a struct or a map,
with the other formats' limits, ownership and field policy: the keys before the first
section are its members, and each `[section]` a member that is a struct or a map of its
keys. Lines are read as configparser reads them, and a key or a section given twice is
refused, as its strict mode does. A value is text until the type asks for something
else: a number in JSON's spelling, a boolean as configparser's `getboolean` reads one
(`1`, `yes`, `true`, `on`, their opposites, any case), or a null, which an empty value
is where the type takes one. `Dialect` changes the comment prefixes, adds comments after
a value (`inline_comment_prefixes`), the delimiters, turns continuation off (rust-ini's
and Go's reading), keeps keys as written, or takes keys with no value
(`keys_without_values`, a null). `%(name)s` and `${name}` are text and `[DEFAULT]` is a
section like any other, unless the dialect resolves them, as below. `ini.Value` holds any document in order. The writer puts a struct's keys first and each
struct or map member as a section after them, a continued value on tab-indented lines,
and refuses what would not read back as itself: a key written after a section, a section
in a section, a sequence, a value with white space at a line's end or a comment's start
where one would be read. [examples/settings.zig](examples/settings.zig) reads and writes
a service's settings.

<!-- BEGIN GENERATED zig build docs -- ini -->
```zig
const strand = @import("strand");

const text =
    \\# relay's settings
    \\name = relay
    \\Debug = yes
    \\
    \\[server]
    \\host = 0.0.0.0
    \\port: 8443
    \\
    \\[banner]
    \\text = Welcome
    \\    to relay
;
var settings = try strand.ini.parse(Settings, gpa, text, .{});
defer settings.deinit();
std.debug.assert(settings.value.debug);
std.debug.assert(settings.value.server.port == 8443);
std.debug.assert(std.mem.eql(u8, settings.value.banner.text, "Welcome\nto relay"));

// Written back: keys first, then each section; a continued value on
// tab-indented lines.
var out: std.Io.Writer.Allocating = .init(gpa);
try strand.ini.write(&out.writer, settings.value, .{});
std.debug.assert(std.mem.eql(u8, out.written(), "name = relay\ndebug = true\n\n[server]\nhost = 0.0.0.0\nport = 8443\n\n[banner]\ntext = Welcome\n\tto relay\n"));

// Any document, in another dialect: comments after values, keys with
// no value. No interpolation: `%(name)s` is text.
const dialect: strand.ini.Dialect = .{ .inline_comment_prefixes = &.{";"}, .keys_without_values = true };
var value = try strand.ini.parse(strand.ini.Value, gpa, "[mysqld]\nskip-networking\nuser = %(name)s ; who runs it\n", .{ .dialect = dialect });
defer value.deinit();
const mysqld = value.value.section("mysqld").?;
std.debug.assert(mysqld[0].value == .none);
std.debug.assert(std.mem.eql(u8, strand.ini.Value.text(mysqld, "user").?, "%(name)s"));
```
<!-- END GENERATED -->

A file that configparser resolves names its interpolation and its default section, whose
keys every other section has where it gives none of its own:

<!-- BEGIN GENERATED zig build docs -- interpolation -->
```zig
var parsed = try strand.ini.parse(strand.ini.Value, gpa,
    \\[DEFAULT]
    \\home = /srv
    \\
    \\[relay]
    \\data = %(home)s/relay
    \\full = 90%%
    \\
, .{ .dialect = .{ .interpolation = .basic, .default_section = "DEFAULT" } });
defer parsed.deinit();
const relay = parsed.value.section("relay").?;
// data = /srv/relay, full = 90%, home = /srv
```
<!-- END GENERATED -->

`.basic` is configparser's `%(name)s`, `.extended` its `${name}` and `${section:name}`. A
reference to no key is `error.SyntaxError`, and one that comes back to itself
`error.DepthLimit`; what references make is held to `limits.string_bytes`,
`limits.allocation_bytes` and `limits.work`. A default a struct has no field for is an unknown
field, as if the section had it: set `ignore_unknown_fields` where defaults are only there
to be referred to. A value written in such a dialect has its signs doubled.

## .env

`strand.dotenv` reads a .env file as python-dotenv reads one (its parser, 1.2), through
the one core: `KEY=value` and `export KEY=value` lines, white space around `=`, `#`
comment lines; a value unquoted, trimmed and cut at a `#` after white space, or in
single or double quotes, across lines, with python-dotenv's escapes (`\\` and `\'` in
single quotes; those, `\"` and `\a \b \f \n \r \t \v` in double quotes; any other
backslash stays); a key unquoted (anything but `=`, `#` and white space) or in single
quotes; a key with no `=`, which is a null. A file is read as Python reads a text file,
so a line end inside quotes is a line feed. `${NAME}` is text unless `variables` says what
it stands for, as below; `$NAME` always is. A file is a
struct or a map of its keys; a value is text until the type asks, typed as INI's values
are (a number in JSON's spelling, a boolean as `getboolean` reads one), an empty value
empty text. Where python-dotenv warns and skips a line it cannot read, strand refuses
the file, and a key given twice is refused, where python-dotenv keeps the last. The
writer writes a struct's or a map's members as `KEY=value` lines, quoting a key or a
value only where it must to read back as itself. python-dotenv's own parser cases run in
the tests, each read as it reads a file of it. [examples/environment.zig](examples/environment.zig)
reads and writes a service's environment.

<!-- BEGIN GENERATED zig build docs -- dotenv -->
```zig
const strand = @import("strand");

const text =
    \\# The service.
    \\export DATABASE_URL=postgres://db:5432/app  # where the data is
    \\PORT = 8443
    \\DEBUG=yes
    \\GREETING="Hello,\n\tworld"
    \\TOKEN='s3cr3t-$keep'
    \\CERT='-----BEGIN-----
    \\abc
    \\-----END-----'
    \\PROXY
;
var service = try strand.dotenv.parse(Service, gpa, text, .{});
defer service.deinit();
std.debug.assert(service.value.PORT == 8443);
std.debug.assert(service.value.DEBUG);
std.debug.assert(std.mem.eql(u8, service.value.GREETING, "Hello,\n\tworld"));
// Nothing is expanded: `$keep` is text.
std.debug.assert(std.mem.eql(u8, service.value.TOKEN, "s3cr3t-$keep"));
std.debug.assert(service.value.PROXY == null);

// Any file, as its keys in order, a key with no `=` null.
var env = try strand.dotenv.parse(strand.core.Pairs([]const u8, ?[]const u8), gpa, text, .{});
defer env.deinit();
std.debug.assert(env.value.items.len == 7);

// Written back, a value quoted only where it must be.
var out: std.Io.Writer.Allocating = .init(gpa);
const Banner = struct { NAME: []const u8, MOTD: []const u8, NOTE: []const u8 };
try strand.dotenv.write(&out.writer, Banner{ .NAME = "relay", .MOTD = "Hello, world #1", .NOTE = "two\nlines" }, .{});
std.debug.assert(std.mem.eql(u8, out.written(), "NAME=relay\nMOTD='Hello, world #1'\nNOTE=\"two\\nlines\"\n"));
```
<!-- END GENERATED -->

`${NAME}` and `${NAME:-default}` are expanded where the parse asks, by the keys above them in
the file (`.file`), or by those and then a map of names you hand it, the process's
environment say:

<!-- BEGIN GENERATED zig build docs -- variables -->
```zig
const text = "BASE=${HOME}/relay\nLOG=${BASE}/log\nPORT=${PORT:-8080}\nPRICE='${5}'\n";
var env = try strand.dotenv.parse(Env, gpa, text, .{ .variables = .{ .environment = environ_map } });
defer env.deinit();
// BASE=/home/ada/relay, LOG=/home/ada/relay/log, PORT=8080, PRICE=${5}
```
<!-- END GENERATED -->

A name with no value and no default is empty text, as in python-dotenv. In single quotes
nothing is expanded, and the writer puts a value with a `$` in them, so that it reads back
as it was. An expanded value is held to the parse's limits.

## JSON Schema

Validating a document against a JSON Schema is
[strand_schema](https://github.com/pedronaugusto/strand-schema)'s, a package of its own on
strand's core: draft 2020-12, 2019-09 and draft-07, every format strand reads.

## Reading over a value

`parseOver(T, gpa, base, input, options)`, in every format but CSV, is `base` with what a
document names in its place: the values a program ships with, a file over them, another file or
the environment over both. The result is a value of its own: `base` is read and never written, may
be freed as soon as the call returns, and is as it was when the document is refused.

- A field the document does not name is `base`'s, with or without a default.
- A struct is read into the one there, field by field, and a map's entry into the one of its key;
  the map's other entries stay. An optional's value and a pointer's are read into as they are.
- A union the document names in the arm `base` is in is read into that arm; another arm replaces it
  whole. An untagged union names no arm, and is replaced.
- Everything else is replaced whole: a list, an array, a tuple, text, a value with a codec of its
  own, a format's `Value`. An explicit null replaces an optional.

A member given twice is refused, or as `duplicates` says; the last is then read over `base`'s value
and not over the first's. `parseOverOwned` copies the input's text too. `base` is counted
against the limits with the document. For a parse of another kind, `strand.core.Over(T)` is the
seed: `parseLeakySeeded(strand.core.Over(T){ .base = base }, arena, input, options)`.
[examples/layers.zig](examples/layers.zig) reads a service's settings from three places.

<!-- BEGIN GENERATED zig build docs -- layers -->
```zig
const strand = @import("strand");

const shipped: Settings = .{
    .host = "localhost",
    .port = 80,
    .limits = .{ .per_minute = 600, .burst = 20 },
    .origins = &.{"http://localhost"},
};
// The file names some of it: what it leaves out is as shipped.
var file = try strand.toml.parseOver(Settings, gpa, shipped,
    \\port = 8080
    \\origins = ["https://relay.example"]
    \\limits.per_minute = 60
, .{});
defer file.deinit();
// And over both, what this machine says.
var settings = try strand.dotenv.parseOver(Settings, gpa, file.value, "RELAY_HOST=0.0.0.0\n", .{});
defer settings.deinit();
std.debug.assert(std.mem.eql(u8, settings.value.host, "0.0.0.0"));
std.debug.assert(settings.value.port == 8080);
std.debug.assert(settings.value.limits.per_minute == 60);
std.debug.assert(settings.value.limits.burst == 20);
std.debug.assert(settings.value.origins.len == 1);
```
<!-- END GENERATED -->

## Editing

`strand.toml.Edit`, `strand.yaml.Edit`, `strand.json.jsonc.Edit`, `strand.ini.Edit` and
`strand.dotenv.Edit` hold a document as its text and change it in place, as toml_edit and
ruamel.yaml do: `set`, `insert` and `remove` take a JSON Pointer (RFC 6901), and every byte
a change does not replace stays as it was: comments, blank lines, key order, quoting, the spelling of numbers. Where to
change is found by the format's own reader, recording where each part is written, and
what to write is spelled by the format's own writer, so an editor reads and writes
nothing `parse` and `write` would not. A value is replaced where it is written. A key
added goes after its table's or mapping's last member at its members' indentation; in
TOML after the last `key = value` line of its section, inside its braces, or under its
dotted prefix, and a table or an array of tables is a section of its own. A member
removed takes its comma, and its lines and the comment after it where they are its own;
a comment above it, or on a line it shares, stays. A TOML table removed takes every section
and dotted key it is made of, and leaves the comments after them, which are the next
section's. Each edit is read back whole before it is kept, and that
read finds the next edit's place: a change that would leave text the reader refuses is
an error, and the text is as it was. In YAML a node replaced takes its anchor with it,
an alias left naming none is refused, and a stream holds at most one document, as
`yaml.parse` reads one. In INI a path is `/key`, `/section` or `/section/key`, in .env `/KEY`,
and there is nothing to `insert` into: a struct or a map set is a section, and a value takes
its continued lines or its quotes with it. INI is edited in the dialect
`EditOptions.dialect` says. Every valid document of toml-test, yaml-test-suite and
JSONTestSuite has each leaf set, each member removed and one added to each collection, and each must read back as
exactly that change; documents mutated from commented examples, INI's and .env's among them,
are fuzzed the same way.
[examples/edit.zig](examples/edit.zig) edits a manifest, a service, a settings file,
an INI file and a .env file.

<!-- BEGIN GENERATED zig build docs -- edit -->
```zig
const strand = @import("strand");

const manifest =
    \\# The service's manifest.
    \\[package]
    \\name = "relay"
    \\version = "0.1.0" # bumped by the release
    \\
    \\[dependencies]
    \\wire = "1.4"     # pinned for the wire format
    \\legacy = "0.9"
    \\
;
var toml = try strand.toml.Edit.init(gpa, manifest, .{});
defer toml.deinit();
try toml.set("/package/version", "0.2.0");
try toml.set("/dependencies/trace", "0.3");
try toml.remove("/dependencies/legacy");
std.debug.assert(std.mem.eql(u8, toml.bytes(),
    \\# The service's manifest.
    \\[package]
    \\name = "relay"
    \\version = "0.2.0" # bumped by the release
    \\
    \\[dependencies]
    \\wire = "1.4"     # pinned for the wire format
    \\trace = "0.3"
    \\
));

// YAML: a value set where it is written, a key added at its column.
var yaml = try strand.yaml.Edit.init(gpa, "api:\n  replicas: 2 # scaled by hand\n  ports: [8080]\n", .{});
defer yaml.deinit();
try yaml.set("/api/replicas", @as(u8, 5));
try yaml.insert("/api/ports/-", @as(u16, 9090));
try yaml.set("/api/debug", true);
std.debug.assert(std.mem.eql(u8, yaml.bytes(), "api:\n  replicas: 5 # scaled by hand\n  ports: [8080, 9090]\n  debug: true\n"));

// JSONC: comments and a trailing comma kept; an edit read back before it
// is kept, so a key that cannot be reached is refused, the text as it was.
var jsonc = try strand.json.jsonc.Edit.init(gpa, "{\n  // points\n  \"editor.fontSize\": 14,\n}\n", .{});
defer jsonc.deinit();
try jsonc.set("/editor.fontSize", @as(u8, 16));
std.debug.assert(std.mem.eql(u8, jsonc.bytes(), "{\n  // points\n  \"editor.fontSize\": 16,\n}\n"));
std.debug.assert(jsonc.set("/editor.fontSize/size", @as(u8, 1)) == error.PathNotFound);
std.debug.assert(std.mem.eql(u8, jsonc.bytes(), "{\n  // points\n  \"editor.fontSize\": 16,\n}\n"));

// INI and .env: a section's key, a file's key, the notes beside them kept.
var ini = try strand.ini.Edit.init(gpa, "; where it listens\n[server]\nport = 80\n", .{});
defer ini.deinit();
try ini.set("/server/port", @as(u16, 8080));
try ini.set("/log", .{ .level = "info" });
std.debug.assert(std.mem.eql(u8, ini.bytes(), "; where it listens\n[server]\nport = 8080\n\n[log]\nlevel = info\n"));
var env = try strand.dotenv.Edit.init(gpa, "export HOST=localhost # not in production\n", .{});
defer env.deinit();
try env.set("/HOST", "example.org");
try env.set("/PORT", @as(u16, 8080));
std.debug.assert(std.mem.eql(u8, env.bytes(), "export HOST=example.org # not in production\nPORT=8080\n"));
```
<!-- END GENERATED -->

## Design

[docs/design.md](docs/design.md) says how the parts are layered, what the core
promises and what each format adds. A type declares its mapping once and every
format reads the same declaration; a format supplies only its syntax. The core
uses `std`, [aegis](https://github.com/pedronaugusto/aegis), which is `std` alone,
and xenoglyph, to fold the case of member names; JSON Lines adds airlock for syncs
and file identity, CBOR and TOML almanac for dates.

JSON is checked whole and written as a tape where it fits, then read into the
type, so each slice is allocated once at its size. It reads the same as the
input streamed, but malformed input is a syntax error before any type error.
Where the tape does not fit, the input is streamed.

A type that holds resources (an allocator, a file, a lock) or memory with no safe
data meaning (many-item and C pointers) is refused when it is compiled, with the
path to the field that is the problem. A type with a meaning of its own declares
`strandSerialize` and `strandDeserialize`. An aegis scalar is what it holds: a
duration or a size its text (`"1m30s"`, `"64MiB"`), any other its integer, range
and nonzero checks included.

## Scope

- It does not lock or own the supplied stream.
- It does not open files except through a supplied `Opener`.
- It does not index a log or seek to a line by number.
- It sends no JSON-RPC message, frames none, and does not match an answer to its request.
- It does not read pretty records backwards or decompress a stream.
- It does not watch the filesystem or flush on a timer.
- It gives a YAML tag no meaning of its own: `!!binary` is a tag and its text.
- It fetches no external XML entity or DTD, applies no `ATTLIST` default, and does not validate against a DTD or a schema.
- It reads no process environment: a .env file is expanded by the map of names it is handed.
- It validates nothing against a JSON Schema: `strand_schema` does.

## Built with

- [Zig](https://ziglang.org) 0.17.1 and its standard library.
- [aegis](https://github.com/pedronaugusto/aegis) supplies the core's finite budgets,
  checked arithmetic, closed diagnostics text and always-on contracts.
- [airlock](https://github.com/pedronaugusto/airlock) syncs the file under a `Writer`
  and numbers files for a `Follower`.
- [xenoglyph](https://github.com/pedronaugusto/xenoglyph) folds the case of member names,
  lowercases INI's keys and knows the letters of JSON5's names.
- [almanac](https://github.com/pedronaugusto/almanac) checks CBOR's date-time text and the
  days of TOML's months.
- [shakedown](https://github.com/pedronaugusto/shakedown) supplies the tests' doubles:
  faulted and counted `Io` calls and allocators, and airlock's syncs through
  `airlock.testing`, its test seam. Shakedown is a dev dependency.
- [preflight](https://github.com/pedronaugusto/preflight) runs the source checks,
  the tests and CI. It is a dev dependency too: with [bay](https://github.com/pedronaugusto/bay),
  shakedown and preflight belong to strand's own development, and a project that
  depends on strand never sees them.

## Testing

Development runs through bay.

`bay test` runs the unit suite, scratch tests and examples in Debug by default.
The suite covers each format's own standard suite (JSONTestSuite, json5-tests, json-patch-tests, the JSONPath compliance suite, python-dotenv's parser cases, RFC 8785's and the
cyberphone vectors, RFC 8949's Appendix A, msgpack-test-suite, toml-test, yaml-test-suite and the W3C XML
Conformance Test Suite, which the build fetches from the W3C), round trips
through every reader and writer, framing, checked copies, rotation, cancellation and
malformed records. Properties are shakedown `check` runs of seeded
cases, each test of one named `fuzz: ...`; `SHAKEDOWN_CASES` and `SHAKEDOWN_SEED` select a
larger or a repeated run (`SHAKEDOWN_CASES=20000 bay test -Doptimize=safe`). `bay properties` runs them alone, and `bay properties --fuzz` fuzzes
them until stopped, as CI's fuzz jobs do for their minutes. CI also runs `bay lint`.

[CI](.github/workflows/ci.yml) has three tiers. The ci tier, on every landing and every pull
request, runs the source checks, the documented snippets and the Debug suite with the examples
on `ubuntu-latest`, `macos-latest` and `windows-latest`. The release tier, which a tag requires,
adds ReleaseSafe on all three hosts and ReleaseFast on Ubuntu, the cross compile job, the
Windows SDK and macOS links, and `bay hardened` (the suite with safety on and
`std.testing.allocator` on shakedown's quarantine). The nightly tier runs the optimized and
hardened suites again, the Debug suite on `ubuntu-24.04-arm`, musl and FreeBSD's own kernel
under KVM, ReleaseSafe on `windows-11-arm` and on riscv64 Linux under QEMU, `bay hardened-fuzz`
(the properties under Zig's fuzzer), `bay hardened-tsan` (the suite under ThreadSanitizer),
coverage and the fuzz job.

`bay bench` times [bench/bench.zig](bench/bench.zig), JSON Lines' benchmark, in ReleaseFast. The other
drivers in [bench/](bench/) are built by a step each (`bay toml-bench-build`) and run by hand.
`bay test` compiles them all and runs each format's once with `--smoke`, over tiny inputs and without
reading a clock. Timings are taken on a quiet machine, never on hosted runners; variable
wall-clock performance never gates correctness.

`bay check` compiles without running. The release tier's cross compile job covers `x86_64-linux-gnu`,
`aarch64-linux-gnu`, `x86_64-linux-musl`, `x86_64-windows-gnu`, `aarch64-windows-gnu`,
`x86_64-macos` and `aarch64-macos`.

## Licence

MIT. See [LICENSE](LICENSE).
