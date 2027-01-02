# Serialization core and its formats

Strand is one build module, `strand`, whose namespaces are `strand.core`,
`strand.json` (JSONC, JSON5 and the JCS profile within it), `strand.jsonl`, `strand.jsonrpc`, `strand.zon`,
`strand.urlencoded`, `strand.csv`, `strand.cbor`, `strand.msgpack`, `strand.toml`,
`strand.yaml`, `strand.xml`, `strand.ini` and `strand.dotenv`; the root names only those
fourteen.
There is one API per thing: JSON is parsed and written by `strand.json` alone,
and JSON Lines is framing around it and JSON-RPC an envelope in it, not codecs of their own. A separate build
module buys something only where it keeps dependencies from users who do not need
that part, or keeps a part from linking something. Here it buys neither: the four
packages strand is built on are small and pure Zig (aegis for the core's checked work,
airlock for JSONL's sync and file identity, xenoglyph for case and JSON5's letters,
almanac for the calendar), so nothing is linked whichever part is taken; and Zig's lazy analysis leaves out whatever a
program does not name, so a program that names only `strand.json` analyses no
JSON Lines or airlock code (`ci/json-consumer.zig` is that program).

The layering inside the module is Gantry's, checked at file level by `ci/layers.zig`:
every source has one named layer and imports only downward. Core and JSON import no
airlock; JSONL owns that durability edge. What only the tests and the checks need is a
dev dependency or a tool in `build.zig.zon`, which a project that uses strand never fetches.

## Scope and decisions

strand serves any Zig program's serialization, with Serde's data model as the comparison.
One API: nothing kept for an older one.

| Concern | Decision |
|---|---|
| Type mapping | A format-independent comptime core derives a codec from `T`, its declarations and the format's capabilities. No source generator, runtime reflection, global registry or compulsory DOM. |
| Format syntax | Each format owns its lexer or parser, wire primitives, capabilities and conformance, and calls the one core for type, field and union policy. JSONL is framing around JSON, not another codec. |
| Type policy | One `pub const strand` declaration on the type. Schema errors are compile errors with a field path; value-dependent errors are returned. |
| Ownership | Every allocating result has one explicit owner: borrowed, arena and owned results are distinct operations. |
| Limits | Finite defaults in every entry point (`core.Limits`); a caller raises them explicitly, a field may only tighten them, and no zero means unlimited. Skipped fields, unknown payloads, `Raw`, custom codecs and dynamic trees are charged like reflected values, and a binary length header is checked against the remaining budget before any allocation. A `Raw` is JSON kept for someone else, so a caller may have it checked as JSON alone (`Acceptance.raw = .syntax`): not its depth, its numbers' length or its repeated names, in a loop that holds a bit a level (`Decoder.passSyntax`), and the limits on the whole still count it. |
| Durability | airlock's. `jsonl.Writer` decides when to flush and sync; airlock decides what was reached. Journal checksums, sequence, segments and crash semantics are chronicle's. |
| Transport | `std.Io.Reader` and `Writer` and borrowed bytes. strand opens no configuration files, guesses no network protocol and stores no Io; HTTP is uplink's, compression warp's, scheduling reactor's. |
| Owns | Type mapping, every format's wire codec, JSONL framing, tail and follow. Not transport, compression, scheduling, durability semantics, file watching or journal semantics. |
| Not admitted | BSON and Avro (narrow ecosystems whose users carry their own libraries); schema-first tooling (`.proto` and `.fbs` compilation, evolution checks, gRPC), a schema registry, RPC, object identity, automatic resource serialization, code execution. A Protobuf or FlatBuffers-compatible wire format is not there yet: it is a strand format on the core, the schema's source deciding as in kotlinx.serialization. |

Core decisions:

- No cross-format DOM. Each format's `Value` keeps its native distinctions (JSON number
  lexemes, CBOR tags and undefined, MessagePack ext, TOML local against offset time), and
  `Raw(Format)` is branded by its format. Converting between formats is a typed decode then
  a typed encode with both capability checks; it never strips an unknown tag, coerces bytes
  to UTF-8 or guesses a time zone.
- A round trip is semantic equality within a declared subset, not whitespace, comments,
  pointer identity, field order or NaN payloads.
- A union is tagged unless its type says otherwise, since a tag names one arm in one pass and
  makes an error mean something. An untagged one (`.untagged = true`) is for a wire format
  someone else fixed: its value is checked and charged once, then tried against each arm in
  order, every trial charged as work, and what fits none is `error.UnknownVariant`.
- A record may take its members from another's (`.flatten = true`) and may keep the ones no
  field names, and the proof of duplicate and unknown fields stays: the members of all of
  them are one set of names, checked for a collision when compiled, and a member kept is a
  name given once.
- A document is read over a value (`parseOver`), never into the caller's own: the result starts as
  a copy of it, so a reading succeeds or fails whole and the caller's value is as it was. A member
  given again in one reading may merge into the earlier one (`duplicates = .merge`).
- One mapping core and one decode path. What a lenient reader accepts beyond the strict
  default is a reading choice (`core.Acceptance`: duplicates, case-folded names, null keeping
  a value, integers by their digits, invalid Unicode as U+FFFD), and a type's own reading is
  its `strandDeserialize`. Go's `encoding/json` is these choices together, held to Go by a
  differential corpus.
- Encoding follows pointers and keeps values, not addresses: a shared branch serializes
  twice, and a cycle on the active path is `error.CycleDetected`.
- A type holding a secret fails at compile time, nested or not; exporting one takes an
  explicit, reviewed codec.

Conformance references: Serde's data model; RFC 8259 for JSON and RFC 8785 for JCS;
jsonlines.org (RFC 7464's record-separator mode is another protocol); RFC 8949 for CBOR, with
well-formed, valid and application-expected as separate gates; the MessagePack spec, which
has no canonical profile; TOML 1.1.0, with 1.0 on request; the installed Zig's `std.zon`
for ZON, re-pinned with each compiler; YAML 1.2's core schema; RFC 4180 for CSV.

The binary and TOML formats' capabilities:

| Capability | CBOR | MessagePack | TOML |
|---|---|---|---|
| Roots, keys | any item; any map key | any item; any map key | a root table; text keys |
| Integers | uint64 down to −2^64 natively; tags 2 and 3 wider | int64, uint64 | signed 64-bit |
| Floats | f16, f32, f64, nonfinite | f32, f64, nonfinite | f64 with signed inf and nan |
| Text, bytes | text distinct from byte strings | str (strict UTF-8) distinct from bin | strings; bytes need a codec |
| Null, options | null distinct from undefined; a nested option needs a codec | nil; a nested option needs a codec | no null: an optional is omitted only under an explicit omission policy |
| Extras | tags, undefined, simple values, indefinite containers | ext, timestamp (−1) | offset and local date-time, local date, local time |
| Borrowing | contiguous definite strings; indefinite chunks copy | contiguous str, bin, ext | unescaped basic and literal spans |
| Canonical | RFC 8949 core deterministic; length-first as its own profile | strand's deterministic profile, no standard claim | stable output, no standard claim |

CBOR and MessagePack share audited byte and length kernels, not a grammar. JCS is opt-in
(`json.jcs`): UTF-16 key order, ECMAScript number spelling, duplicates refused, and integers
past ±(2^53−1) need a string codec or are refused.

Targets, measured by hand in private trials, never as CI gates (macOS arm64 and Linux
x86-64; Zig ReleaseFast against Rust at opt-level 3 and Go's default build; seven samples or
more after warmup; each row at matched policy, and a row where the rival lacks a check is a
policy mismatch that shows no win):

| Row | Target |
|---|---|
| Core against hand-written codecs | no extra heap allocation; dispatch ≤3%; cold build ≤1.25× (100 fields, ten schemas) |
| JSON 512 B parse, borrowed | ≥1 GB/s; ≥1.50× std.json; ≥1.10× serde_json and Go |
| JSON 512 B parse, owned; write | ≥1 GB/s each |
| JSON long strings | ≥4 GB/s |
| JSON 512 B latency | borrowed p50 ≤2 µs, p99 ≤10 µs; owned p50 ≤5 µs, p99 ≤20 µs |
| JSONL framing | ≤10% of JSON's time; no per-record allocation after warmup |
| JSONL tail, last 1,000 of 1 GiB | p50 ≤0.5 ms |
| ZON | typed 256 KiB ≥100 MB/s and ≥1.10× std.zon; 4 KiB owned p50 ≤50 µs; long plain strings zero-copy and ≥2× std |
| CBOR, MessagePack | typed 512 B ≥1 GB/s and ≥1.10× the fastest peer (Ciborium and fxamacker; rmp-serde and msgpack-c); 64 B fixed-buffer tuple p50 ≤0.5 µs, p99 ≤3 µs |
| TOML | typed 256 KiB ≥100 MB/s and ≥1.10× Rust's toml and go-toml; 4 KiB owned p50 ≤50 µs, p99 ≤200 µs; auxiliary memory ≤2× input plus decoded |
| Compactness | exact bytes against Postcard and Go's encoding/binary reported; no allocation on fixed-buffer paths |

A missed target is fixed, or returned to the owner with workloads, numbers and alternatives.

## Module boundaries

Bounds → semantic vocabulary/schema → mapping → ownership → core facade → JSON
text primitives → JSON wire → JSON API/facade → JSONL schema and records →
framing → streams → tail/follow → JSONL API/facade → root. JSON-RPC's messages
are one file on JSON's facade, beside JSONL. ZON sits beside JSON
on the core, wire/syntax → ZON API/facade, and imports neither JSON nor JSONL.
URL-encoded forms sit beside them too, text → wire → API/facade; they import
JSON's number grammar alone, since a form's number is spelled as JSON spells one.
CSV is laid out the same way, imports the same grammar and reads rows on JSONL's line reader. CBOR and
MessagePack are bytes → wire → values → API/facade each, and share one kernel below
them, the map sorting of their deterministic profiles (`src/binary/sorted.zig`); no
grammar is shared. TOML is text → syntax → wire → values → API/facade, and imports
JSON's exact number kernels alone. YAML is text (characters and the core schema) →
events → nodes → wire → values → API/facade, and imports JSON's exact number kernels
alone. XML is text (characters, names, XML Schema's lexical forms) → tokens (the scanner
and the doctype's internal subset) → nodes → wire → values → API/facade, and imports
JSON's exact number kernels alone. INI is text → wire → API/facade on the same kernels, and
.env is laid out as INI is and reads its values with INI's `typed`.
Mapping consumes immediate events, including JSON number lexemes; it requires no
DOM or token tape. JSONL framing shares its line/drain boundary decision between
the pull reader and the push decoder, and both parse a record with `json`.

## What every format declares

Each format, JSONC, JSON5 and every `json.Reading` among them, declares `Format`,
`capabilities`, `Parsed`, `ParseOptions`, `ParseError(T)` and the four parses (`parse`,
`parseOwned`, `parseLeaky`, `parseLeakySeeded`), and either all three of `WriteOptions`,
`WriteError(T)` and `write` or none: JSONC and a reading of JSON have none, since what is
written for them is JSON. Every field of a `ParseOptions` has a default, and each has
`limits`, `ignore_unknown_fields` and `diagnostics`. So code generic over a format needs no
case for one: `format.parse(T, gpa, bytes, .{})` is a call of every one, and its errors are
`format.ParseError(T)`. `src/format_contract_test.zig` holds every format of the root to it.

The parses are written once, in `src/core/calls.zig`: what a call borrows, copies, charges
and releases does not depend on the format. A format gives them its decoder, how to open it
and, where it has lines, how to say where a parse stopped. JSON has calls of its own, since
it reads by two readers and takes a shape.

A write's memory has one name, `gpa`. A streaming writer keeps its nesting and its open
maps' keys inline and goes to `gpa` past that, giving all of it back before the call
returns; null refuses a value that needs it, with `OutOfMemory`, or `DepthLimit` for
nesting in YAML and XML. A record of a fixed shape needs none, so only code that writes a
value whose shape it does not decide has to have an allocator. Where a write always needs memory the option
says so by its type: TOML's `gpa` is no optional, and CBOR's and MessagePack's sorted
profiles carry their allocator, so one cannot be asked for without it.

## JSON APIs and guarantees

`parse`, `parseOwned`, and `parseLeaky` use the same descriptor and bounded
context. `Parsed(T)` owns storage, never input or Io. Unescaped legal const spans
may borrow only in `parse`; owned decoding copies every retained span. Failed
owned acquisition rolls its arena back. Caller-arena acquisition bounds requested allocations per operation and is
leaky until reset; the caller owns its backing residency. Parsed owners and the
push decoder additionally cap arena backing residency. Dynamic `Value` uses bounded codec access and preserves number lexemes,
ordered keys, strings, arrays and null without lossy numeric conversion. Read from a format
whose events carry integers and floats (CBOR, MessagePack), it spells each as it is read: an
integer in decimal digits, a float in the shortest digits that read back as it, with an
exponent from 2^53, where those digits may be another integer's. A float JSON cannot spell is
`UnsupportedValue`. Written to such a format, a lexeme of digits alone is an integer and is
refused where the format has none so large; any other, `-0` among them, is the nearest
double. So a whole float below 2^53 comes back as the integer it equals, and every other
number as it was.

Parsing rejects unknown fields unless opted into validated skipping and
rejects duplicate wire keys, including unknown/skipped keys. Wire limits also
cover Raw and custom bounded access. Decimal integer conversion has no float
intermediate, and float rounding is directly to the requested destination.
Exact conversion compares decimal and binary rationals with budgeted big
integers. A type with `std.json`'s `jsonParse` or `jsonStringify` is refused when
it is compiled: its meaning belongs in a strand data codec, which every format
then honours.

A JSON parse takes one struct at run time, `ParseOptions`. What selects code is not in
it: `core.Reading` says whether a record's members may merge, whether a
null may keep a value and whether what is read is put over a value, and a decoder is compiled for a type, a grammar and a reading.
`json.Shape` is the choice of the first two, given at compile time to `json.Reading(shape)`,
which is the same namespace over another reading; no `ParseOptions` can ask for a path its
decoder was compiled without, because no value of its fields says so. A shape that decides
duplicates itself has a `ParseOptions` with no `duplicates` field. So all parses of one `T`
in one shape share one decoder, the strict one by default, and the options are the
context's, read where each is checked.

`json.parseStdValue(gpa, bytes, options)` is the explicit bounded standard
Value adapter. It keeps std's integer/float/number_string precision policies and
reads into a stable `std.json.Parsed(std.json.Value)` owner, whose arena holds the value
and its text, and nothing made on the way to it.
Use its `deinit`; managed arrays retain a valid arena allocator. `json.write`
accepts standard Value, written as it stands. Automatic core derivation
continues to exclude allocator-bearing standard containers.

`write` writes checked JSON, minified or indented, and can publish a prefix
before a sink, value or limit failure: output is staged in the writer's own
unused buffer and published a stage at a time, so a value that fits there and
fails leaves nothing, and a caller-owned output buffer provides transactional
publication whatever the size. Output, escapes and Raw validation are charged.
Memory past the writer's own storage is `WriteOptions.gpa`'s; no global allocator is chosen.
`writeObjectOpen` leaves a struct's closing brace unwritten, for members the
caller computes over the bytes so far.

`json.Members` reads an object's members on demand, in the spirit of simdjson's
On-Demand API: a reader of a few fields of a long line pays for the members up to
the last one it wants, and nothing after. It is not a tokenizer of its own. It
drives the JSON decoder every parse uses, in its checking mode (strings validated
where they lie, never unescaped, keys not remembered), so its grammar and limits are
the parser's: a member's value is passed over exactly as an ignored field is
(`Decoder.pass`, which `core.Cursor.skip` takes for every ignored value and `Raw`),
and the object's punctuation, keys and scalar values are read in one step
(`Decoder.passMember`) whose position stays in a register. Nothing is allocated: the
context's allocator fails, nesting is held to the decoder's 128 inline frames
(`Members.max_depth`), and duplicate names are handed over rather than remembered.
Under `MembersOptions.raw = .syntax` a value nests as deep as it is written, with
`gpa` for the levels past 1024.
Names come as written; `Member.is` compares one with a name without unescaping a
plain one (the decoder says whether a name has an escape as it finds its end),
`Member.which` picks among names known at compile time with a length check per name,
and `nameInto` unescapes into the caller's buffer. Offsets are part of
the answer (the member's start, the value's span, the separator before it), so a
format that checksums a record up to its last member reads the record once.
Property tests hold it to the parser: an object generated in every spelling yields
the members the parser reads, any bytes are taken as an object exactly where a
parse passing over every member takes them, and each limit holds at its edge as the
parser's does.

`json.lookup` finds one value by its JSON Pointer in the document's bytes, on the same
decoder in the same mode. It opens the containers on the way to the value and passes over
the members and elements before it, so each byte is read once however deep the value is,
and nothing after the value is read. It answers with a `Raw`, which is what the value is
until it is parsed. The pointer's tokens are the editors' (`core.edit.Pointer`), and a
`Value` of any format walks by them too (`Value.pointer`), one step function each. A token
that leads nowhere is null and not an error: asking is how a caller learns. `Value.eql`
compares numbers by their digits and exponents, so nothing is rounded, and takes no
allocator, as the other formats' does not.

The routing readers (`kindOf`, `tagOf`, `memberOf`, `memberStringOf`,
`indexOfControl`) look at a line's bytes without parsing it. They allocate nothing
and answer with views into the line; an answer is not a claim that the line is
valid. `tagOf` reads the same `strand` declaration the
parse does: a `tag` member, the arms' names and aliases, and `other`.

JSONC is a dialect of the same decoder, not a codec of its own: the decoder is made
for a dialect at compile time, and in JSONC's the whitespace between tokens may hold
`//` and `/* */` comments and a comma may end an object or an array. `json.jsonc` has
its own entry points rather than a parse option, because a runtime choice between the
two at JSON's entry measured 3-4% on a 512-byte record (the branch and its call kept
the context out of registers); JSON's code is the same as before JSONC. A comment
that never ends stops at its `/`, which the next token then refuses. A `Raw` taken from JSONC is its
source, comments included, and so is JSONC; writing is always plain JSON, and a `Raw`
with a comment in it is refused there as any invalid one is.

JSON5 is the decoder's third dialect (`Grammar.json5`), JSONC and more: its tokens
beyond JSON's are read by `src/json/json5.zig` and nowhere else, behind compile-time
branches, so JSON's and JSONC's code is unchanged by it. A key is a string in either
quote or an ECMAScript 5.1 identifier name, its letters, marks, digits and connectors by
xenoglyph's general categories, its `\u` escapes each a character the name may hold. A
string in single quotes is scanned for its own quote, a backslash and a line end; in
double quotes by JSON's vector scan, its stops at control bytes passed over, since JSON5
lets a control character stand in a string. An escape is ECMAScript's: a line
terminator after the backslash continues the string and stands for nothing. A number's
grammar adds a sign of either kind, hexadecimal digits, a bare point, `Infinity` and
`NaN`; it stays a lexeme, and the dialect's own `parseInteger` and `parseFloat` read the
new spellings exactly (hexadecimal into an integer by checked arithmetic, into a float to
the nearest of any length by `core/radix.zig`, which ZON and YAML read theirs with, and
held to `exact` by its bits) and hand the rest to JSON's kernels.
White space adds the vertical tab, the form feed, U+00A0, U+FEFF, U+2028, U+2029 and the
space separators, spelled out as their UTF-8 and held to xenoglyph's `Zs` by a test over
every code point; a line comment ends at any ECMAScript line terminator. What JSON5's
reference implementation (json5 2.2.3) resolves rather than reads, strand reads as it
reads JSON: a key given twice is refused (the reference keeps the last), a lone surrogate
escape refused (the reference keeps it in its JavaScript string), a decimal past a
float's range out of it (the reference makes it `Infinity`); `duplicates` and
`invalid_unicode` read as the reference does. A comment is passed over unread, as JSONC's
is, so bytes in it that are not UTF-8 are not refused. The format is JSON's, so a `Raw` read from
JSON5 is its JSON5 text and a `Value` keeps a JSON5 lexeme. The encoder is a dialect too:
JSON5's writes JSON but for the floats that are not finite, and checks a `Raw` and a
`Value`'s number as JSON5 reads them, where JSON's refuses both. A `Raw`'s line breaks
become spaces only between tokens: a string continued over one and the one that ends a
`//` comment keep theirs, and a comment the text leaves open is given one. The indented
layout reads strings in either quote and comments as units. A value passed over
compares its keys as written, escapes and all, by the text they spell, in every dialect.
The evidence is json5-tests, every case read as the reference reads it (the expected
values in `src/testing/json5_suite.zig` are the reference's), properties that any JSON
reads as the same value as JSON5 and that any JSON5 value written reads back as itself,
and a fuzz target that holds a value passed over to the value read. In private trials
(`strand/formats`, its `json5-differential` driver), 40,000 damaged documents read by the
reference and by strand agree on every one but two kinds, each a choice above: a lone
surrogate escape, which strand refuses and reads as the reference's value with
`.replace`, and bytes that are not UTF-8 in a comment, which strand passes over. The json5
crate and serde_json5 read and write the bench's configuration as strand reads it.

`json.jcs` is RFC 8785. Canonical form needs every object's members sorted, which a
stream cannot do, so it reads the value as a `json.Value` (numbers as their lexemes,
members in order) and writes that: members sorted by UTF-16 code units, which put a
name past U+FFFF before one in U+E000 to U+FFFF, a number as the double nearest its
lexeme spelled as ECMAScript's `Number.prototype.toString` spells it (Ryu's shortest
digits, placed by ECMA-262's rules), a string with only what `JSON.stringify` escapes
escaped. JSON text has one kind of number, and every one is a double here, as JCS
says; a typed value knows its integers, and `write` refuses one past ±(2^53−1) before
writing anything, through a backend of the core that only looks at integers. The RFC's
Appendix B samples and the cyberphone corpus are the evidence; a property checks that a
double's spelling reads back as itself and that canonical form is a fixed point.

`json.patch` works on `json.Value`s, which nothing writes to: a patch goes into a value by making
each container on the way one of its own, once, so a patch of many operations on one list costs
the list once, and one that is refused leaves nothing. A `copy` shares what it copies. That keeps
a document that doubles at every step small in memory and not in what it says, so what is put in,
compared and copied is counted as often as it is, against `limits.items`. Objects are compared by
an index of their names, not each against each. `diff` sets aside what two arrays share at both
ends and compares the rest by place; it looks for no longest common part, whose cost is the
product of the two. The evidence is the json-patch organisation's suite, every case of it, and a
property: the patch from one document to another makes the other.

`json.path` parses a query into segments, selectors and tests, with the RFC's rules for what is
well-typed held by the parser: what a function takes and gives is known from its name, so an
ill-typed query is refused before it meets a document. Only the RFC's five functions exist, and
another name is `error.UnknownFunction`. `match` and `search` are a seam, since a regular
expression engine is a package of its own and one of ours reads its data with strand. Paths are
kept as a chain of steps that nodes share, made only for the query's own nodes and not for those
of the queries in its filters. The order of numbers is taken from their digits, beside
`sameNumber`. What a query looks at and compares is counted, since `$..[?count($..*) > 0]` looks
at a document once for each value in it. The evidence is the compliance suite, every case of it
with its paths, and a property: any text is a query or refused, and each node lies where its
pointer says.

## JSON's tape

`parse`, `parseOwned` and `parseLeaky` of JSON, JSONC and JSON5 read in two
passes where the input's tape fits. The first pass checks the whole input with
the streaming decoder and writes a tape, simdjson's design: a 64-bit word for
each value, key and container end, the strings that had an escape unescaped
beside them, and a structural index of where the decoder stood before each
word. A container's word says how many items it holds and where it ends, so the
slice a sequence or a map is read into is allocated once at its size, and a
value held for a later read (an internally tagged union's payload, a held map
value) is found again by a binary search of the index. The second pass reads
the tape with the decoder's protocol, its fast paths included, and stands
where the decoder would stand in the input at every step, so diagnostics give
the same offsets and paths.

The words, the unescaped strings and the index are each written into a region
of their own as they are found, a container's word again when it closes, and
read where they lie: nothing is copied. The worst case (a word per input byte,
every string unescaped) is sized before anything is read, and one of 16 KiB,
an input of about a kilobyte, is written in a buffer on the parse's stack, so
a log line maps no memory. The tape is taken only where address space can be
reserved, its offsets reach (words under 4 GiB), the string, key and number limits fit a word's 28-bit
length, and the worst case fits what the operation may still allocate. Its
memory is charged to `allocation_bytes` when it is written, counted in
`requested_peak` and not in `retained_bytes`, since it is given back before the
parse returns. Anywhere else, and for `parsePrefixLeaky`, the input is
streamed as before.

The contract between the two readers, held by a differential test over the
JSONTestSuite and json5-tests corpora and generated JSON, JSONC and JSON5, read
into `Value` and typed shapes under drawn options and limits:

- Input whose tape is written reads the same on both: the same value, or the
  same error with the same diagnostics.
- Malformed input is a syntax error on both. The tape checks the whole input
  first, so input that is both malformed and mistyped is a syntax error on the
  tape, where streaming reports the first error in input order.
- Wire limits (depth, and a string's, a key's or a number's length) are found
  while the tape is written, so like syntax errors they come first. Items,
  container counts, duplicate keys and type errors are charged in the typed
  pass, in streaming's order.
- Work and allocation are charged as each reader spends them: the tape holds
  its own memory and copies a kept escaped string once, and streaming grows
  slices by doubling. A budget near its edge can admit on one what the other
  refuses.

## JSON Lines on the core

`jsonl.Reader` frames a line with `LineReader` and parses it with
`json.parseLeaky` on its per-line arena, under
`Options.parse`; `jsonl.Reading(shape)` has the readers over `json.Reading(shape)`. A refused parse is
`MalformedLine`, with the parse's error in `lines.fault.err` and its place found
by parsing the line again with diagnostics on, so a good line pays nothing for
them. A pretty record is parsed where it lies in the input's buffer when it can be
(`json` reads a value from the front of some bytes and says where it ended);
otherwise its lines are joined as far as a scan follows its value, then parsed
once. A `LineReader` with no memory to grow keeps what it has taken of the line, and what it
was doing with it, so the next call goes on in the middle of it; a whole record there was no memory to
parse is given back to it, and is the next one again; a joined record is kept by who joins it,
since only that knows where the record ends. `Tail` parses the same way backwards, keeping its place at a line there was no memory to parse, and `Tail.last` copies the lines into
one owner and parses them there. A `Follower` has a file it can seek, so after a read that failed, or a record there was no memory for, it goes
back to where the line that read was in begins. `keep` on every reader is `core.clone`: checked,
bounded and owned.

`jsonl.Writer` writes each record with `json.write` into the destination's unused
buffer and publishes it whole; one with a `bound` encodes on the bound's allocator and
measures before publishing, and the bound carries that allocator, so a length cannot be
asked for without memory to measure it in. A sync policy is `FileOptions`', which only
`initFile` takes: a writer over any other destination has no sync to ask for. `Versioned(T)` is a type with a data codec of its
own: `{"v":N,"data":...}`, the payload parsed straight into `T` when `v` comes
first and is current, and otherwise held where it lies and read once `v` is known,
by `T` or by the type's `jsonlMigrate` as an older shape.

`jsonl.Decoder` owns one bounded buffer and a reused caller-allocator arena,
with one allocation cap over both, including arena backing overhead. A line the cap
has no room for is refused as an oversize one is, once what earlier records left
held has been given back. Its push
API frames physical LF records. BOM acceptance is restricted to stream offset
zero even after oversized-record recovery.
`push` reports consumption even for errors. Oversize enters drain state and
cannot reinterpret a suffix as another record, including across calls. Recovery
is capped independently of payload, over the whole of a line however many calls it comes
in; zero is a zero-byte budget. Records expire
at the next advancing call. A line there was no memory to parse is held in the buffer,
and the next `push` or `finish` begins with it. `keep` acquires an independent owner. `finish`
accepts, requires, or drops an unterminated final record according to policy.

Checkpoints keep airlock's file identity, `{volume:u64,file:u128}`, with those
field names and widths: a follower's checkpoint is a wire format.

## JSON-RPC's messages

`src/jsonrpc.zig` is the envelope of JSON-RPC 2.0 and nothing past it: no transport, no
framing, and no client that matches answers to requests, since each peer needs its own. A
message is read with `json.Members`, so what is not looked at is checked with the parser's
grammar and limits and handed on as the bytes it was written as. Once every
member is read the id is taken first, so a refusal of any other names the request it answers.
No member JSON-RPC names may be given twice, in the envelope or in its error object: two
readers could each take another of them. A null or
fractional id is refused on purpose. A version that is there must be `"2.0"` whatever the
options say; `.optional` only lets it be absent. Under `.invalid_unicode = .replace` an id
that is not Unicode is still refused: an answer to it would name an id nobody sent. The writers take the structs `decode`
gives, and a fuzzed property holds that a message in any spelling, written and read again,
is the same message.

## Evidence

The JSON Lines behaviour the earlier codec was tested for (framing, offsets,
resumes, separators, pretty records, sync policies, tail and follow) is tested on
the one API. The pinned MIT-licensed JSONTestSuite corpus runs all y/n/i inputs in CI. Grammar mode
permits duplicates; strict rejection has separate tests. Numeric i cases retain
lexemes; invalid encodings and lone surrogates reject. Bounds, exact arithmetic,
truncations, every small framing split, independent lifetimes and allocation
failures have focused tests. Timings and comparisons belong in private trials;
CI never gates variable wall-clock performance.

## Mapping and schema policy

`describe(T, capabilities)` inspects types without instantiating an operation.
It returns supported, conditional, or unsupported with encode/decode direction,
a field path and a reason. Operations reject excluded schemas at compile time.
Recursive inspection uses a visited-type set; traversal limits apply separately.

The mapping kernels specialize into direct backend calls. Immediate semantic
visits preserve text versus bytes, integer magnitude and sign, Unicode scalar,
none versus some, unit, sequence, tuple, map, record and variant. `NamedUnit`,
`Newtype` and `NamedTuple` carry nominal shapes. `Bytes` and bounded byte access
let custom codecs retain arbitrary bytes without a text interpretation. `Pairs(K,V)` preserves entry order
and duplicates. std's hash maps are maps too (below). The maintained unmanaged
`ArrayList(T)` field codec uses the
standard library's public owned-slice API; other resource-owning containers need
an explicit data codec. No container capacity or hash internals are serialized.

Booleans, arbitrary-width integers, floats, exhaustive enums, tagged unions,
plain structs (including packed/extern), tuples, arrays, vectors, safe single
pointers and slices have derived meaning. Nonexhaustive enums need a numeric
codec. aegis scalars are what they hold, recognized by the `aegis_scalar` literal each
declares, never by its shape, so one made by another copy of aegis (a program
pinning another aegis version than strand's) is taken alike:
`units.Duration` and `units.Bytes` read and write their exact text form (`1m30s`,
`64MiB`), and refuse a bare number, whose unit the text would not state; the
other units, `int.Checked`, `int.Saturating`, `int.Ranged`, and the ids and
counters are their representation's integer, a `Ranged` out of its range and a
`NonZero` zero refused as `NumberOutOfRange`. Many/C pointers, volatile/allowzero/non-generic pointers, functions,
native errors, allocators, Io, files, locks and secret-bearing values are excluded
from automatic derivation. Pointer-bearing sentinels are excluded. Valid initialized
values and readable pointers remain the caller's Zig obligations.

A type's `strand` declaration supplies field names/aliases, casing, defaults,
skip/omit, text/byte representation, codecs, borrow policy, maximum length,
numeric ranges and predicates. Missing uses a default once; null is a value.
Aliases share a duplicate slot. Omission compares values structurally or uses an
explicit equality predicate, never padding or pointer identity. External tags
are the default; internal and adjacent tags require unique discriminants and
exact payload boundaries. Unknown capture is explicit format-branded Raw.
Caller acceptance can tighten unknown-field and duplicate policy.

How a value is spelled is one option, `as`, a part of the value's policy and not of its
field's: it goes through an optional and a pointer to what they hold, and to a list's
elements and a map's values. It began with bytes (as text, as bytes, as either) and holds the
other spellings a value can have in place of its own:

- `.text` on a type that has `parse(text)` and `format(self, writer)`, as a date, a version
  or a UUID does: the text its `format` writes, read by its `parse`. The pair is the type's
  own and already checked by it, so nothing is declared twice, and a type with one of the two
  is written only or read only. A type says it once for itself by declaring its text form,
  `pub const text_form = .{ .max_len = 32 };`, a plain literal, so that a package of dates
  imports nothing for it; `max_len` is the longest text its `parse` is handed, and
  `.schema_format` names JSON Schema's `format` where there is one that fits. A type that
  declares none is given the spelling at the field. Never a type's by default: `format` is
  there for logs in most types, and is not an encoding because it exists. What `parse`
  refuses is `error.SyntaxError`. TOML's own dates are read by such a type too, from the
  text they are written in; it writes a string. A type whose
  value points into the text it was parsed from (a version's build label) is parsed from the
  text as it is kept, never from a decoder's scratch.
- `.base64`, `.base64url` and `.hex` on bytes (RFC 4648 sections 4, 5 and 8), for a format
  with no bytes of its own. A format that has them (CBOR, MessagePack) writes them as they
  are, which is what the text stands for, and reads the text too. base64 is written with its
  padding and base64url without, as each is mostly met, and either is read with it or without;
  hexadecimal is written in lower case and read in either. A length and `max_len` are of the
  bytes, not of the text.

A spelling no value of the type can have is refused when compiled, so that an `as` that does
nothing is never passed over. Text made for one of these is written from 1 KiB on the stack
and past that from the write's `gpa`.

A map is `Pairs(K, V)`, which keeps the order, or one of std's unmanaged hash maps
(`StringHashMapUnmanaged`, `AutoHashMapUnmanaged`, `array_hash_map.String`, `.Auto`, or either
kind with a context of no state): recognized by being the very type std makes of its key,
value and context, not by a name or a shape. A map that carries an allocator is refused, as
every owner of a resource is. A key given twice has nowhere to go in a hash map, and is
refused unless the reading says which is kept. Reading fills the map through std's public
calls, with every comparison of two keys charged: std's hashes have no random seed, so input
may choose keys that collide, and the work limit is what ends such a document. A
`HashMapUnmanaged` compares two keys only where seven bits of their hashes agree, so the slots
it steps over are counted from where a key landed and charged too. An `array_hash_map` of text
compares whole hashes first and does not say how far it stepped: there the number of entries
the limits admit is the only bound. `Pairs` keeps
to `core/key_index.zig`, which has no such keys, and is the one to read hostile input into.
In a format whose keys are text a key is text, an enum's name, an integer's digits, or the
text of a type that spells itself; one function makes the text of a key and one reads it.

`.flatten = true` on a field takes the key away: a record's fields stand among its parent's
members, at any depth of flattening, and a map keeps every member that no field names. It is
resolved when compiled into the list of the members a record has, each with the path to where
its value goes, and a record without it has the list it always had; the one reader of records
works on the list, so duplicates, casing, aliases, merging and defaults are what they are
without it. The record that is read or written decides what is done with unknown and repeated
members, not the one flattened into it. A flattened record's own default gives the members that are
not there. A kept member's name is always copied. A record that keeps members is written as a
map, since its names are not all known when it is compiled: a name kept twice is refused
where a map's is, and one that a field has is refused in every format. An optional or a
union cannot be flattened: whether it is there would have to be guessed from its members.
CSV reads kept columns and writes none, since a row's columns are its type's.

`.untagged = true` on a union reads the value over again for each arm (`Backend.replay`, as a
tag that comes last does), so a format that cannot go back refuses it as it refuses such a
tag. An error that says a limit was reached ends the reading; any other says only that the
arm does not fit. The first arm that fits is taken, so the narrower one is declared first.
An arm may hold the union again in a record or a list, but not be it, behind a pointer or an
optional: it would be read at the same place without end, and is refused when compiled.
In XML a list's items are elements of the record around it, not one value, so an arm that is
a list is read from one element.

A reading may also accept more than a type declares, as a reader that must take
what a lenient writer's reader takes needs to (Go's `encoding/json` is the one held
to): every choice is a field of `core.Acceptance` that the one mapping kernel or the
format's own text reading honours, never a second mapper beside them. `duplicates`
overrides each record's own policy for the whole reading; its `merge` reads a member
given again into what the earlier one left (`Cursor.readInto`): a record member by
member, an optional's value, a pointer's, a sequence's elements by position (the rest
read afresh), an array's, a map's entries with a key given again taking its later
value read afresh; anything else, a type with a codec of its own among them, is read
afresh and replaces it. A map's keys follow the same choice (`first`, `last`, `merge`)
where the reading names one, and are all kept where it leaves it to the types.

Reading over a value (`parseOver`) is a seed, `core.Over(T)`, so that every format has it by the
one decode path: the base is copied into the result's arena and the document is read into the copy
by a cursor whose reading is `Reading.over`, by the same `readInto` that a member given again takes. The two
differ in what a document means by naming a thing. A member given again merges as Go's does, a
sequence by position; a document over a value replaces a sequence or an array, since the third of
its elements is not the third of the base's changed. It reads a map's entry into the one
of its key, as it does a record's member, since which of the two a type is says nothing of what the
document means, and it reads a union into the arm it is in where the document names that arm. A
record reads each member over what the base had, so the last of two members (`.last`) is over the
base's and not the first's; a map is built beside the base's for the same reason (`src/core/entries.zig`),
its names searched for in the entries put there, each step of the search charged. A list of pairs that
may repeat a key takes the first of a key's values in the place of the base's first, the
base's others leave, and the rest follow the entries there. CSV has none: a
document of it is a list, which would replace the base. Without unions or the maps' order, what is
read is what a JSON Merge Patch (RFC 7396) of the document over the base's own text reads as, but
that a null for a map's entry is that entry's value; a property holds `parseOver` to
`json.patch.merge`.

`names = .fold_case` matches a key no name spells exactly by case folding, the first
of the record's names in declaration order (fields, then aliases) it folds to, code
point by code point under Unicode's simple case folding (xenoglyph's `case.simpleFold`),
as Go's `encoding/json` matches names: `É` with `é`, the three sigmas with one another,
`ſ` and the Kelvin sign with `s` and `k`; `ß` folds to no `ss`, which is full folding,
and a sequence that is not UTF-8 matches only the same bytes. `nulls = .keep` takes a null where the type has none: a record's
field keeps what it held (its default, or an earlier member's value), a sequence and a
map are emptied, a value read fresh (an element, a map's value, the root) is its type's
zero (false, 0, empty, null, a record of its defaults; a type with none refuses it). The
check is made before a type's own codec, which therefore never sees such a null and needs
no prior value to keep; a type whose values include null reads it itself: an optional, a
raw value, and a type that declares `strand_nullable` (each format's dynamic `Value`).
JSON adds two of its text: `integers = .digits` takes an integer only as written as one
(no fraction or exponent, a minus only for a signed type), and `invalid_unicode =
.replace` reads a byte that begins no UTF-8 sequence and a surrogate escape without its
pair as U+FFFD, in values, keys and passed-over values alike, a byte at a time as Go's
decoder does; a `Raw` keeps its bytes as written. Two of the choices are fixed when a parse is compiled (JSON's `Shape`; the other formats
read with the default): a record is compiled with only the
paths its reading can take (`core.Reading`: members merged never, by each record's own
policy, or always; nulls kept or not; over a value or not), so a strict reader carries no lenient copy, and
readings that differ in no more share one decoder. The rest are read at run time. Every choice costs a strict reading
one predictable branch where it is checked; a string is rewritten only on the slow path
an escape already takes. `json.parsePrefixLeaky` reads one value off the front of its
input and says where it ended, as a stream decoder leaves the rest.

`json.Reader` reads one document of any length off a stream. It is a frame around the
decoder, not a second one: it keeps which containers were entered and what may come next in
the innermost, finds where a value ends by its quotes and brackets alone, and hands those
bytes to the parse, so a value read off a stream has the options, limits and errors it has
anywhere. A value lies in the input's own buffer where it fits, and is gathered where it does
not; a container is walked, not held. A string token with nothing to unescape is its bytes.
Limits are for a value, since a document has no length to hold it to, and names are compared
only inside a value, since comparing a whole object's means holding them. What a value is not
(a missing field, a number out of range) leaves the place known, and reading goes on; what
the grammar refuses leaves it unknown, and every later call fails.

`json.Writer` keeps the same list of containers and writes each value with `json.write`. A
piece out of place is `error.Misplaced` before a byte is written; after a write that failed
nothing more is, and `finish` says the document is not whole.

`json.schema` derives a JSON Schema (2020-12) from the same descriptor at compile
time, per direction: what `parse` accepts (`required` is the fields without a default,
aliases are properties, a field passed over (`skip_decode`) is any value, members no name
is for are refused unless the parse passes over them, in a union as in a record) and what
`write` writes (`required` is the fields always written). It never guesses a codec's
shape: a type or field codec declares `strand_json_schema`, and one that does not is a
compile error. A type reachable from itself is emitted once, under `$defs` (the root as
`#`). A property test writes values drawn for each test type and holds them to both
schemas with a checker of the keywords the derivation emits (test support only; a
validator is not part of strand's API).

## Ownership and failure

`acquire` runs one decode callback into a bounded result arena, under its
`AcquisitionOptions` (limits, acceptance, diagnostics), and returns `Parsed(T)`. Borrowed results may retain stable input spans: keep input
alive and unchanged while they are used. Transient scratch spans always copy.
Owned acquisition copies input references; mutable, aligned and sentinel spans
also require independent typed storage. `borrow.require` conflicts with owned
acquisition at compile time and fails when a borrow is unavailable at runtime.

`Parsed.take` transfers ownership and invalidates its source. Deinitialize the
live owner exactly once; do not separately deinitialize arena-backed field
containers. Acquisition uses errdefer to release all arena storage on failure.
Requested storage, retained reservations and actual backing residency are
reported separately. For an owned parse or copy, a `std.json` value taken from one,
`jsonl.Decoder` and `Tail.last`, the residency counted and reported is the same for one
input wherever the caller's allocator puts its blocks: their arena is `core.Arena`,
which asks std's for a block aligned above a word with room to align it inside, so no
address decides whether it fits. `acquireLeaky` uses a caller arena: failed allocations remain
until the caller resets it. Checked `clone` copies reflected plain data into a
new owner, excludes resource owners and bounds cycles by depth. It counts items and
depth no higher than a parse does (a string is one item, an option or a pointer none),
so a value is copied under the counts it was parsed under.

The core's accounting is aegis where aegis fits. The totals that are charged once
and never returned (input, output, work, requested allocation) are `bounded.Budget`s,
a refused request is a released reservation, and size arithmetic is `int.Checked`;
the budget's own compare-then-add replaced four functions that ran with runtime
safety forced on, which cost a record's strict parse and write a double-digit
share in the paired timings. The node count, which a hint type hands back, the two nesting
depths, which are entered and left in pairs on every level, and the allocator
wrapper's live bytes, which fall as it frees, stay plain counters: a budget has no
way to give back. `Limits` stays plain numbers because the core takes their
minimum and their difference as well as comparing against them. A diagnostic's path
is an `err.Context` of closed frames, so a field name that the input chose is escaped
text, never raw bytes. `Parsed` keeps its own liveness check, which is always on; an
`own.Owned` tracks use only in Debug. `input.Untrusted` has no place where the parser
is the boundary and nothing else sees the raw bytes, and it refuses a parse whose
result is the bytes' own type, such as a string. The JSON Lines readers keep
plain `u64` and `usize` counts for lines, offsets and skips: they are positions in
a stream, not budgets.

Limits cover input/output bytes, wire depth and independently capped hook
delegation depth, total and per-container items, text/key
length, numeric length, allocation and work. Skipped fields, unknown payloads,
Raw validation and custom access still traverse and charge the whole wire value.
A record whose tag is its first member, as every writer here writes it, is read
in one pass, in input order. Tag routing otherwise may replay validated spans;
replay charges additional work without charging the same wire bytes and nodes
twice. Fixed-schema writing needs no heap.
A failed fixed-buffer write publishes no usable result; discard its partial bytes.
Encoding detects active-path pointer cycles within depth/work limits.

## Backend and custom codec contract

A backend supplies `next(context, request)`, `offset` and `endInput`; Raw and tag
routing additionally require validated span access and bounded replay. A replay
starts at the place the next value has: `offset`, or `valueOffset` in a format
whose `offset` is that of what it read last (XML's nodes). Typed
requests provide expected shape, numeric width, exactness and borrow policy.
They do not override wire grammar. A backend that passes over a value by its grammar
alone (`passSyntax`, for `RawCheck.syntax`) also goes back to one whose first event it
gave (`unread`), so a value an optional or a codec looked at first is kept as any other
is; asked for an event only to look at (`Request.ahead`), it gives one past the depth or
number limit, which whatever then takes the event refuses. Visits must preserve numeric information
until checked conversion; a format unable to do that returns a named refusal.
Formats validate syntax and advertised root, numeric, null and byte capabilities.
The common traversal rejects unsupported indefinite and nonfinite visits even
when skipping. Length hints are checked against actual payload and caller limits.

Backends meter reads, writes and scratch before doing the work. A borrowed span
must refer to stable input, a transient span to temporary scratch, and an owned
span to this operation's storage. Borrow capability describes what the backend
can supply; it never permits labelling scratch as input. Canonical Raw emission
must normalize or refuse; the core refuses unnormalized Raw in canonical mode.
The binary `testing/Reference.zig` backend exists only to exercise these contracts.

Keys looked for among those before are found by `core/key_index.zig`, a digital search
tree on their hashes: keys of different hashes part within 64 steps however the hashes
fall, and keys of one hash are compared, each comparison charged by its bytes. A hash
table would let input choose keys that probe each other's slots, uncharged, since strand
has no random seed to hash with. The readers of JSON and ZON hold the names of their open
objects in its `OpenNames`, 128 of them inline: an object's first 16 are compared one by one,
which costs less than hashing them, and past those they are found by the tree. A name with an
escape in it is hashed as the text it spells.

A writer holds a key past the call that gives it only as a copy: a key's bytes are its
caller's for that call alone, such as a character spelled on the stack or a custom
codec's temporary. The streaming writers (JSON, ZON, INI, .env, YAML, XML) hold the keys
of their open maps, kept to refuse one given twice, and a key whose value comes next, in
`core/keys.zig`: 128 keys and 4 KiB of key bytes inline, past either on the write's
`gpa`, `OutOfMemory` with none. Each open map's keys are the tree of
`core/key_index.zig`, so a key costs its own bytes and not those of the keys before it, and
a map as large as the reader takes is written. TOML's writer is not on it, by design: it
builds the document as a tree in its arena and writes it once the root closes, so its keys
are the tree's own arena copies, kept to the end, each map's found by `key_index.Names`.
They are not a stack of open maps, and holding them in `Keys` as well would be a second
copy of the same keys.

What YAML's and XML's writers know of each collection open is in `core/frames.zig`: 64 of them
inline, past that on the same `gpa`, `DepthLimit` with none.

Hooks and field codecs consume one value through bounded access that carries
the enclosing field's representation, borrow policy, exactness and length limit.
A container codec can expose a pure `length(value) usize` to validate constructed
defaults; the maintained ArrayList codec does so. Compounds must
finish exactly their payload. Allocation goes through access/context, and errors
are explicit named sets. Predicate hooks are pure bool functions over their
field type. All custom codecs must return initialized plain data, allocate only
through context and perform no I/O or hidden resource acquisition. Zig has no
effect system: those obligations require review of a codec, not a claim that its
function signature mechanically proves purity. The guarantees do not cover a
callback violating this contract.

Diagnostics use fixed inline field/index storage and copy unknown names. Overflow
marks the path truncated. Common mapping supplies offsets and expected kinds;
text backends supply format identity and line/column when available. No input
fragment is logged.

## ZON

ZON is its own namespace on the core and imports no other format. `std.zon` is the
grammar and typed-value oracle, and reading it needs a tree: a tokenizer, a syntax
tree and a Zoir for the whole document before a byte of the result exists, none of
it bounded by anything but memory. strand reads a document in one pass instead. A
small state machine turns the tokens `std` itself defines (its number literal
grammar, string and character escapes) into the core's immediate events, so the
core's depth, node, string, key, number, work and allocation limits are charged
before the storage they guard exists, and an ignored value, a `Raw` value and an
escape in a name cost what they cost anywhere else. A number literal is held to Zig's
grammar where it is read, not where it is converted, so one Zig refuses (`007`, `5.`,
`-0`) is `SyntaxError` to a number's type, a `json.Value`, a codec's `access.number()`,
a `Raw` and a field passed over alike. Nothing but data is syntax: an
identifier other than `true`, `false`, `null`, `inf` and `nan` is an error, and so
are calls, imports, operators and a doc comment. A field name given twice in one
struct is refused, whether or not anyone asked for it, as the grammar requires.

A struct is `.{ .name = value }` and a tuple, array and slice is `.{ value }`, which
the first member decides. A union is the arm's name when it holds nothing and a
struct of one field when it does. An enum is its name, which the type asked for as a
symbol and not as text, so that a string is never a name and a name is never a
string; the core asks formats for that by an `Expected.symbol` request and a `symbol`
hook on the encoder, which a format that does not spell names apart ignores. A
character literal is a number to everything but a Unicode scalar. A plain string
with no escape is borrowed from the input; with an escape, or across lines, it is
unescaped into the result's arena after its length is known and limited.

The encoder is the core's emission with `std.zon`'s spelling: containers of more
than two members wrap one to a line with a trailing comma, shorter ones stay on
their line, a one-element tuple has no inner space, an arm with no payload is
`.arm`. It stages its output and counts it against the output limit a stage at a
time, because a member is a few tiny pieces and counting each costs more than the
piece. A constant field name is written with its `.name = ` as one piece.

What `std.zon` accepts and strand does not: a number whose literal does not fit its
type is an error, never infinity (`1e999` as `f64`); a `[]const u8` is a string, so a
tuple of numbers is not one and a string with bytes that are not UTF-8 needs
`.as = .bytes` (or `.as = .text_or_bytes`: a string when UTF-8, else the tuple of its byte
values, read in either form); a `union` without a tag type, nested optionals and names (`NamedUnit`, `Newtype`,
`NamedTuple`) have no representation and are refused when the type is compiled. A
float is rounded to its width once, from its digits in whatever base, where `std.zon`
rounds to `f128` first. What strand accepts and `std.zon` does not: integers of any width, and
a document of any size, within the limits.

`zon.Tree` is the one reader of ZON that keeps a tree. A program that reads another's
`build.zig.zon` must take and refuse what Zig does: a field it does not know is parsed and no
more, even where it is given twice or its number reads as nothing, and only what is asked for is
held to the rules. Zig's parser decides that, so the tree is `std.zig.Ast`, asked through calls
that answer null for a value of another kind. That parser recurses for each brace and each token
ZON does not have, so the text's tokens are counted against `Limits.depth` first.

## URL-encoded forms

A form is a flat list of `name=value` pairs, split and decoded as the WHATWG URL
standard's application/x-www-form-urlencoded parser splits them, with one
difference: a `%` that two hexadecimal digits do not follow is refused, where the
parser keeps it, since no encoder writes one. The structure is in the names: a
first segment, then `[segment]` for each level, `[]` adding to a sequence; a name
that breaks that grammar is a syntax error, and the brackets are found after
percent-decoding, so `a%5Bb%5D` is `a[b]`.

The decoder reads the pairs once into the operation's arena and then presents them
as the tree the paths make, as the type asks. A record's members are the pairs under
its path, wherever they stand in the list, its key the next segment; a member asked
for as a record opens a frame for that path, one asked for as a sequence collects the
pairs at that path (`tag=a`) and with `[]` after it (`tag[]=a`). The
first such frame links every pair to the next one under each of its paths, found by
their hashes and charged as work, and a frame goes along the links of its own path from
the pair that opened it, taking each once: a form costs what its names and values
measure, however many groups it has and however their pairs interleave. A name
repeated where one value belongs is a second key in its record, which the core's
duplicate policy refuses by default. A member passed over is every pair under its path,
which together may be no one shape (`items[][name]=a`). Values are text, validated as UTF-8, unless the
type asks for bytes, a number (a lexeme in JSON's grammar, converted by JSON's exact
kernels), a boolean (`true` or `false`) or a unit (an empty value). A union tagged
inside its record would need a value read twice, which flat pairs cannot be: such a
type does not compile for this format.

The encoder keeps the current path, percent-encoded, in a buffer of its own (on `gpa`
past 4 KiB), and writes a pair for each value: `name=value`, members as
`outer%5Binner%5D`, a sequence by repeating its name. A null, an empty sequence and a
record of nothing write no pair and read back through their defaults; a sequence of
records or of sequences has no spelling here and is `UnsupportedValue`, and neither has a
name with a bracket in it, which percent-encoded is still a path. The output is
exactly the WHATWG form serializer's: every byte but ASCII letters, digits and `*-._`
percent-encoded in uppercase hex, a space as `+`.

## CSV

CSV is RFC 4180 in a dialect: the delimiter and the quote are any two bytes but line
breaks, the header is there or not, and the line ending written is CRLF or LF; either
ends a record read. A byte-order mark before a document is passed over, and text that
starts a row with one is written quoted. The decoder reads a document as a sequence of rows, a row as a
record whose keys are the header's names, in the order the columns stand (the core
matches them to fields, refuses a name given twice and an unknown one by default), or,
asked for a tuple or an array, as a sequence by position. Every row has the header's
field count. A field is borrowed when it holds no doubled quote, and copied with its
quotes made single when it does.

CSV has no null and no types: a field is text, read as what the type asks for. A
number is a lexeme in JSON's grammar, converted by JSON's exact kernels. A null is the
one thing a field cannot say for itself, so the core tells the format where one is
taken: `Request.nullable` is set for an optional, and there an empty unquoted field
is null; anywhere else it is empty text, or for a number a refusal. The writer quotes
empty text, so null and empty text read back as they were. A row of one column whose
value is null would be an empty line, which every reader passes over: it has no
spelling, and is refused. A field holds one value: a record, a sequence or a union in
one has no spelling and is refused, so a document is a table and not a tree.

Most files called CSV depart from the RFC in one of five ways, and each is a field of the
dialect, off unless set, so that a document's grammar is in one place and a write keeps to
what a read of it will do. A line that begins with `comment` is none; the byte is one only
where the line's very first, so that a field after white space is not lost. `trim` takes
off the spaces and tabs beside a field, outside its quotes, which is how a value that has
some is written. `escape` takes the byte after it as itself wherever it stands, as Python's
`escapechar` does, and not as a letter's control character, which some writers mean and no
reader can tell. A line break it takes goes on with the record, so a document whose last one is
taken is cut short, and refused whole as it is streamed. A doubled quote is still one then, since a file that escapes its quotes has
no other use for two; what is written is escaped alone, for readers that know nothing else.
`uneven` is about the header: a row that ends early has not given the rest, so a default
stands or a field is missing as in any record, and a field past the last name is an unknown
one, under the option that is about those. By position a row is as long as the type says, or
any length for a slice. `quote_all` leaves a null bare: in quotes it would be empty text.

`Reader(T)` frames rows on JSON Lines' `LineReader`, with its CRLF handling off so
that a row keeps its `\r` and a quoted field its line breaks byte for byte: a row is
a physical line joined with the next while its quotes are odd, a byte-order mark at
the start is skipped, empty lines are passed over, and a row is held to
`max_row_bytes`: a longer one is refused and passed over whole, its quotes counted in
what is discarded (`oversized_count`, but for those `oversized_escape` takes) so that no
line of its quoted field is read as a row. A line that ends in an escape goes on as an open
quote does, and a comment is its line, passed over at any length. The header is the first
row; each row after it is parsed on an arena kept for it alone. `Writer(T)` writes the header before its first row. A row goes into the
destination's free buffer and is published whole; one that is longer is checked by the
same pass, what does not fit dropped, and written again straight out. So a row refused
leaves nothing, with no storage of the writer's own, and only a destination that fails
can leave part of one: the writer then takes no more rows, since the next would go on
in the middle of a line. The header's names are the
struct's, as the core writes them (`core.wireNames`), and a row
has a column for every one. Leaving a field out of a row would leave its column empty,
which reads back as a null or an empty text and never as the field's default: so the
encoder declares `columns`, and the core writes every field in its place, whatever
`omit`, `omit_if` or a null left out elsewhere say. Only a field never written
(`skip_encode`) is an empty one. A document's dialect reaches its decoder inside
the acquisition, which takes a decoder value with a `run` method for a decoder that
carries settings.

## CBOR

The decoder reads RFC 8949 in one pass and makes an event of every well-formed item:
an integer as its magnitude and sign (so -2^64 reaches a wide enough destination
exactly), a float of any width, a byte or text string borrowed where it is definite
and joined in the arena where chunked (each chunk a definite string of the same type,
text chunks each UTF-8), arrays and maps of either length, and two events the core has
for formats that need them: `tag`, before the item it tags, and `simple`, for a simple
value that is no boolean or null (`undefined` among them). A typed destination never
asks for either, so it refuses them where they stand; `cbor.Value` and the tag codecs
ask through their access (`tag()`, `simple()`). A tag opens no container, so a value
passed over holds each it stands under to `limits.depth` by the count of nested codecs,
the count `cbor.Value` nests by. A definite length is checked against
the input left (every item is a byte at least) before the core counts it or anything
is allocated; reserved additional information, an indefinite integer or tag, a break
with nothing open, a two-byte simple value under 32 and an odd indefinite map are not
well-formed. An ignored value and a `Raw`, read or written, are passed over by the
decoder itself (`Decoder.pass`, as MessagePack's), checked and charged as their events
would be: chunks are not joined and no frame is kept, so nothing is allocated.

The encoder writes preferred serialization: the shortest head for every argument, the
shortest float that holds the value exactly, a NaN as half precision, definite lengths
(the core always knows them). The deterministic profiles (4.2.1 bytewise, 4.2.3
length-first) hold each map's encoded entries on the allocator the profile carries until it closes, sort
them by their encoded keys (a tag's head is part of its key), refuse a key given twice,
and write them out; nested maps are sorted inside out. They refuse a `Raw`, as JSON's
canonical profile does: its bytes are written as they came, and may be of any encoding.

## MessagePack

The decoder reads the specification's formats in one pass and makes an event of each
value: an integer as its magnitude and sign, from either family, so a non-negative
int 8 and a positive fixint are the same integer; a float of either width; str (UTF-8,
checked as it is read, so mapping does not look at it again) and bin as text and
bytes, borrowed; arrays and maps with their lengths. An extension is the core's
`tag` event holding its type, sign-extended to 64 bits, followed by its data as
`bytes`: a typed destination never asks for a tag, so it refuses an extension where it
stands, and `msgpack.Ext`, `msgpack.Timestamp` and `msgpack.Value` ask for one through
their access. A length is checked against the input left (every item is a byte at
least) before the core counts it or anything is allocated; 0xc1 is not MessagePack.

The encoder writes the smallest format for every value, the specification's
recommendation: the shortest integer family for the value (non-negative values always
unsigned), float 32 wherever it holds the value's bits exactly, float 64 otherwise,
the shortest length header, fixext for 1, 2, 4, 8 and 16 bytes of extension data. A
float is compared by its bits, so a negative zero, an infinity and a NaN's payload
survive; a typed `f32` is float 32. A tag given to the encoder sets the extension type
of the bytes written next; anything else after it is refused. The deterministic
profile is strand's own: MessagePack defines none. It holds each map on the allocator it
carries until it closes, in storage the next map takes over,
and writes its entries sorted by their encoded keys, bytewise, refusing a key given
twice and a `Raw`, with the shared map-sorting kernel CBOR's deterministic profiles use
(`src/binary/sorted.zig`). That kernel is the only code the two binary formats share:
their grammars have nothing in common. A held map is refused once it holds more than
the output left.

Float events are `f128`, and the core widens and narrows them by their bits
(`core.widenFloat`, `core.narrowFloat`), not by conversion, which would quiet a
signalling NaN: a NaN read from the wire is written back as it came.

The evidence: golden vectors derived from the specification for every format family at
each of its edges, read and written back and refused when cut short anywhere;
[msgpack-test-suite](https://github.com/kawanet/msgpack-test-suite) (MIT, vendored at
`testdata/corpus/msgpack`), every encoding of each of its 85 values read and ours the
shortest of each kind; properties over generated values (round trip, every truncation,
the deterministic profile twice the same) and over arbitrary bytes (read, written in
no more bytes, read again as the same value). A cross-check against rmpv decoded 200,000
generated and damaged inputs: both read 71,016 to the same values and the same bytes,
both refused 128,917, and every disagreement was 0xc1, which rmpv reads as nil.

## TOML

A TOML table is not written in one piece: `[a]` then `[b]` then `[a.c]`, dotted keys
that add to a table line by line, arrays of tables that each header extends. A value
cannot be handed on before its table is complete, so the decoder reads the whole
document first (`src/toml/syntax.zig`) into one array of 28-byte nodes linked into a
tree (a container's first member and count, each node's next sibling) and walks it.
The rules for defining tables are checked as it is read, and refused as syntax whatever
the type asks: a key given twice; a table defined by a second header, or by a header
after dotted keys made it; dotted keys reaching into a table a header defined; anything
added to an inline table or to a static array. Every key is found from its table's first
member by `core/key_index.zig`, each lookup charged as work, so dotted keys and implicit tables cost what
they reach. The nodes, their links in that index and the decoded strings are working storage on the
caller's allocator (the caller's arena in `parseLeaky`), charged to the operation's
allocation budget through `core.Context.scratch` and given back when the parse ends: a
decoded string is a transient span, which the core copies into the result where it
keeps it, and a plain one is borrowed from the input. A document is held below 4 GiB,
the reach of a node's 32-bit positions.

A place in the walk is a node and a step at it (its key, its value, the text of its
date, its end), so a union tagged inside its table is read by walking from its place
again; a failure's offset is where its node was written. A string is text, an integer
or a float its spelling with `+` and `_` taken out, converted by the format's
`parseInteger` and `parseFloat` (TOML's signed 64 bits; a decimal float rounded once,
into its destination, by JSON's exact kernels), and a date or a time the core's `tag`
naming its kind, then its spelling as text. A typed destination never asks for a tag,
so a date is refused where text belongs; `toml.OffsetDateTime`, `toml.LocalDateTime`,
`toml.LocalDate` and `toml.LocalTime` ask for theirs, and in another format, which the
access names (`Access.Format`), read and write their RFC 3339 text. TOML 1.0 is the same
reader with four differences turned off: inline tables across lines and with a
trailing comma, `\e` and `\xHH`, times without seconds; and it lets a lone carriage
return stand in a multiline string, which 1.1 refuses.

The encoder holds the document as a tree on `WriteOptions.gpa`, which has no default, since a
table's values must come before the tables under it and a type's members come in
declaration order, and writes it when the root closes: values as `key = value` lines,
then each table under its header (one with no values of its own but tables under it is
left to their headers), an array of tables alone as `[[sections]]`, anything else
inline on one line. Strings are basic strings with every control character escaped,
floats the shortest spelling that reads back as the same binary64, with a fraction or
an exponent, dates and times RFC 3339's spelling with seconds. All of it reads as TOML
1.0 and 1.1. A null is refused unless the write leaves null optionals out.

The evidence is toml-test (vendored at `testdata/corpus/toml` with its MIT license), every
file its 1.0.0 and 1.1.0 lists name, nothing skipped: each valid document read as the
value its JSON says, each invalid one refused, and each valid document's value written
and read back as TOML 1.0 to the same value. Properties write generated documents and
read them back in both versions, cut them anywhere, and read any bytes (examples with
a few edits) and write back whatever is read.

## YAML

YAML 1.2 is read in three steps. The scanner (`src/yaml/scanner.zig`) makes tokens of
the text in libyaml's shape: indentation becomes the starts and ends of block
collections, and an implicit key is found when the `:` after it is, then put before
the tokens it was made of. It is held to YAML 1.2 where libyaml reads 1.1: an anchor is
any characters but white space and flow indicators; a `:` inside a plain scalar in a
flow collection is text unless a space or a flow indicator follows it; a `:` right
after a JSON-like key (a quoted scalar, a flow collection) is a value indicator even
with no space after it; a tab is white space between tokens and never indentation (no
block collection starts after one, and a line's indentation is its spaces alone); a
block collection starts only at the start of a line or after `- `, `? ` or a `: ` that
starts its line, never after `key: ` or `---`; the lines of a quoted or plain scalar
and of a flow collection inside a block are indented past it; a block scalar's leading
empty line is never indented past its first line of content. The parser
(`src/yaml/parser.zig`) makes events of the tokens in libyaml's shape too, a stack of
states, with the rules for documents of YAML 1.2: a bare document after `...`, no
directive after a document that did not end with `...`, a key in a flow mapping that
runs over lines and its `:` on a line of its own. Every case of yaml-test-suite reads
as the events its `test.event` gives, and every invalid one is refused.

The events are read into nodes (`src/yaml/document.zig`) before the first value is
handed on, because an alias repeats a node that came before: a collection is followed
by its members and knows where they end, and an alias names the node its anchor is on,
so the walk repeats that node by going back to it. A node is 20 bytes; the nodes and
the decoded bytes are working storage charged through `core.Context.scratch` and given
back when the parse ends, and a decoded string is a transient span the core copies
where it keeps it. Each collection also knows how many nodes a walk of it reads with
its aliases repeated, so the whole stream's expansion is held to the item limit as it
is read: a document whose aliases of aliases would make a billion nodes is refused
before anything is made, and walking an alias charges its weight as work before it is
walked. An alias to an anchor never set, or set on a node still open (which would
repeat itself without end), is refused, and anchors are a document's own. A place in
the walk is a node, so a union tagged inside its mapping is read by walking from its
place again, through an alias as well.

`merge_keys` reads YAML 1.1's `<<`, off unless asked, since YAML 1.2 has none and it is
then a key. Merging is done on the nodes, where a mapping ends and its own keys are held to
be compared: each member it lacks is appended as two aliases, of the key and of the value,
and the `<<` is marked to be passed over, so every reader of the walk sees one mapping and
no value is copied. A merged member is a node like any other, held to the item limits and
charged when it is made, with the whole of what it repeats in the stream's expansion; many
small mappings that merge a large one end there. A `<<` that names no mapping, or is given
twice, is refused; a quoted `<<` or a `!!str <<` is a string, a member like any other,
beside one that merges too.

The core schema's own tags are `!!str`, `!!int`, `!!float`, `!!bool`, `!!null`, `!!seq` and
`!!map`, however they are spelled (through a `%TAG` handle, or verbatim), and the
non-specific `!`; a scalar under one must be what it says. Any other, a local tag such as
`!Ref` or YAML 1.1's `!!binary`, `!!set` and `!!omap`, is kept beside its node, in a list of
its own so that a node stays 20 bytes. What it means is an application's, so the walk
gives it to whoever can say. A type that asks for nothing in particular gets the core's
`tag` event before the value, whose text `tagText` is, and `yaml.Value` keeps both. A union
told by its arm's name gets a record of one member, named by the tag, which is what its
mapping form is, so the core knows nothing of it. Any other type refuses the value
(`UnsupportedValue`), since read with the tag dropped it might be something it is not. A
type that reads itself meets the event: `json.Value` has no such kind, so for it a tag is an
`UnexpectedType`, in YAML as in CBOR. The
place in a walk says whether a node's tag was read, so a value read twice finds it again.
The writer puts a tag before the value it is on, and a block collection under one starts
on the next line, where the tag cannot be taken for its first key's. A mapping's scalar keys are each given
once, compared as the values they are (`a` and `"a"`, `1` and `0x1`, `~` and `null` are
the same key; `1` and `"1"` are not, nor `!x a` and `a`); a key that is a collection is not compared. The
keys of the mappings open are held in a stack, each mapping's the tree of
`core/key_index.zig`, and let go when it closes.

A plain scalar is resolved where it is read, as YAML lets an application resolve one:
when the type asks for text, a number, a boolean or a unit and the spelling is one, it
is that; otherwise it is what the core schema says (null, a boolean, an integer, a
float, else a string), which is also what `yaml.Value` and a skipped value get (a number neither `i128` nor `f64`
holds is a `yaml.Value` by its spelling, as it is a key). A
quoted or block scalar is always a string. So a string field reads `1.10` as written
and a float field as 1.1, a null is null only where an optional is read, and `yes` is a
boolean only where a `bool` is: YAML 1.1's `yes`, `no`, `on` and `off` say nothing else
there, and a country `NO` read into a string is safe. The core asks a map's key for the key's own type (`Pairs(u16, ...)`
reads `0x10` as 16), which the core now sets before it looks at the key. A number is
handed on as its spelling and converted by the format's `parseInteger` and
`parseFloat`: decimal, `0o` and `0x` integers of any width the type has, and floats
rounded once by JSON's exact kernels; a `!!float` written as an integer is given a
float's spelling as it is read, so that it reads as a float.

`parse` reads a stream's one document (none is an empty document, null; a second is
refused where it starts) and `parseStream` reads every document as one element of a
slice. The writer is streaming: block mappings and sequences indented by two, the
first member of a collection inside a sequence's entry on the entry's line, an empty
collection as `{}` or `[]`, a key that is a collection in flow style after `? `, as is a
key too long for an implicit one. A string is plain only where it reads back as the
same string under the core schema (and in block or flow context as it stands) and is not
one of YAML 1.1's four booleans, which a `bool` is read from, a literal
block where it has several lines and nothing a block cannot say, and double-quoted
otherwise, every character that is not printable escaped. A block is not used where text
could be changed on the way: a line that ends in a blank, which editors strip, a break
that is not a line feed, a tab where indentation is looked for. A document edited in place
is given strings on one line, since how many last line breaks a block has depends on what
stands after it. A float is the
shortest spelling that reads back as the same binary64, with a fraction or an
exponent, or `.inf`, `-.inf`, `.nan`. A map's keys are checked for one given twice as
the reader compares them. The writer allocates nothing unless a value nests past 64
levels or its open maps hold past 128 keys or 4 KiB of key bytes; then it needs
`WriteOptions.gpa`. A root in flow style leaves its line open, and `writeStream` ends that
line before the next document's `---`.

The evidence is yaml-test-suite (the data-2022-01-17 release, vendored at
`testdata/corpus/yaml` with its MIT license): all 402 cases, each valid one read as its
events and each invalid one refused; each valid case with JSON read as `yaml.Value` as
its JSON says (279, the 16 whose tags JSON has not among them), written and read back as
the same values. Properties write generated values (keys of any kind, tags on any) and read them back, cut them
anywhere, and read any bytes (examples with a few edits) in all three ownerships and
write back whatever is read.

## XML

XML 1.0 (fifth edition) is read in three steps. The scanner (`src/xml/Scanner.zig`) makes
tokens of the text and checks them as it goes: the declaration (a `1.x` version read as
1.0), the doctype with its internal subset handed over whole, start tags (each attribute
named once) and end tags (each matching its start), character data (every character XML
allows, no `]]>`, references well-formed), CDATA sections, comments and processing
instructions; outside the root, only white space and those last two. A run of character
data is classified a vector at a time, and what it holds (a reference, a carriage return,
only white space) is handed on with it, so the nodes never look at it again. The scanner
is public (`xml.Scanner`), for a reader of a document too large to read whole.

The internal subset (`src/xml/dtd.zig`) is read for well-formedness: element, attribute
list, entity and notation declarations, comments, processing instructions, and
parameter-entity references between declarations, an internal one read in place as
declarations and an external one never read (the declarations after it are checked and
not taken, as §5.1 asks). An entity's literal becomes its replacement text with line ends
made line feeds and character references expanded; general references stay for its use.
An attribute's default is held to the rules its values are (no `<`, every entity declared,
internal and not inside itself).

The tokens are read into nodes (`src/xml/document.zig`): each element followed by its
attributes and then its content, each knowing where it ends; a text node is a maximal run
of character data between two elements, CDATA, references and entities' text joined into
it, comments and processing instructions passed over. A run that is one piece of the
input needing nothing done is borrowed; any other is decoded into the document's working
storage (references replaced, line ends made line feeds) and handed on as a transient
span. An internal entity referred to in content is scanned in place as content (its
elements balanced within it), one in an attribute value normalized in place; each
expansion is charged as work and its nodes and bytes to the item and allocation limits as
they are made, so an entity that would grow a document without end is refused once it has
grown past them, and one inside itself is refused. An external entity is never fetched: a
reference to one is `UnsupportedValue` (in an attribute value, where XML forbids it, a
syntax error). An entity declared nowhere is a syntax error where every declaration was
read, and `UnsupportedValue` where some might be in what strand does not read. Attribute
values are normalized as CDATA (white space characters spaces); `ATTLIST` defaults and
declared-type normalization are not applied, as libxml2 and Go do not by default.
Namespace declarations are scope: their nodes are marked so, each element's and
attribute's name is a qualified name whose prefix is bound, and no two attributes are one
name in one namespace (`ParseOptions.namespaces` turns that off). UTF-8 is read, and
UTF-16 by its byte-order mark, transcoded into working storage; a declared encoding that
the mark or the declaration's own bytes contradict is not well-formed, and one that agrees
with UTF-8 on ASCII is read only for a document of ASCII alone.

The decoder (`src/xml/Decoder.zig`) walks the nodes as quick-xml's serde reads them, since
a field's name is all a type has to say where it is: an element read as a record is its
attributes keyed `@name`, then its children in order, each child element keyed by its
name and a text run by `$text`. White space between child elements is formatting and is
no member, unless the element's content is mixed; an element with no child element keeps
its white space, which a record or a union with no name for it (`$text`) passes over
(`formatting`), and which is no item of the element read as a sequence of its children,
so that a container written over two lines may be empty. Children of one name group into a sequence where the type asks for one at
the first of them, wherever the rest stand (Go merges non-adjacent ones too; quick-xml
needs a feature for it), and a frame remembers the names grouped, so each is one key; asked
for one value, a second child of the name is a second key, which the core's duplicate
policy refuses; one passed over may come again, as nothing read it to say it was no list.
An element read as anything else is its text, read as the type asks (XML
Schema's `integer`, `double`, `INF` and `NaN`, `boolean`), its attributes unknown fields.
A union is a record of one member, the child element named for its arm; the root read as
a union, or as whatever it is (`peek`), is one entry, its name to its content, so a document's root name is
an arm and `xml.Element` reads its own name. The root read as a map is what the root holds, as
it is read as a record: a map written as a document is read back as it was. A record does not take namespace
declarations; a map, which takes everything an element has (`xml.Element`, `core.Pairs`),
does. A place in the walk is a node, so a union tagged inside its element is read by
walking from its place again, the place being that of the node the next value is read
from (`valueOffset`), which in a list is not the last one read. The place of a member's
value is marked as one, so that a union's content, or a value a codec holds, read again as a
sequence is every element of its name, as a field is; a content whose element comes again
and is read as no sequence is refused as given twice (`Capabilities.repeated_members`,
`gathered`), a codec's own reading deciding it. An XML value is no one span of its text (its entities are
read in place), so there is no `xml.Raw`.

`xml.Element` is a name and the entries of its content in order, keyed as a record's
members are: an attribute `@name`, a text run `$text`, a child element its name, its
value the child's text where it holds text alone and its own entries otherwise. So an
element is read and written by the core as every type is, mixed content and namespace
declarations kept, and two elements compare by their entries.

The writer (`src/xml/Encoder.zig`) streams: the root an element of the name the write is
given (a union's root its arm's element), its start tag holding the namespace
declarations the write is given (one the value declares too is refused), a record's or map's members its attributes
(before any child: a start tag is written before its content), text and children, a
sequence repeated elements of its key's name (a sequence in a sequence has no name to
repeat and is refused, as is one that is the arm of a union at the root, which would be
several roots or none), a union an element holding its arm's. A null optional field is
left out and a null anywhere else refused: XML has no null. White space beside text is
content, so an indented element that holds text keeps every child on its line: the core
tells the encoder whether a record or map has the `content_key` (`$text`) among its members
before it begins (`holdsContent`), as a stream cannot see the text after a child. Text is escaped and checked as
UTF-8 in one pass that writes plain ASCII straight through; in attributes `"`, tab, line
feed and carriage return are character references, so a reader's normalization gives them
back, and a character XML cannot hold is refused. A field's name is checked when its type
is compiled, a map's key when it is written. Floats are the shortest spelling that reads
back, or `INF`, `-INF`, `NaN`.

`xml.Writer` (`src/xml/Writer.zig`) writes a document its caller has no value for, and is the
scanner's other half: what one gives as tokens the other takes, their text as it was
written, since it was checked when it was read. It holds the names of the elements open and
of the last start tag's attributes, those hashed, end to end in one list. Each piece is
looked at before any of it is written, so a refusal leaves the document where it was; only
a write that fails part of the way ends it. A value is written by `xml.write` where an
element could begin, on one line.

The evidence is the W3C XML Conformance Test Suite (xmlts20130923), fetched by the build
from the W3C as a lazy dev dependency (its parts' licences allow no other copy) with the
documents strand's manifest lists embedded into the tests: every XML 1.0 test of the fifth
edition that needs no external entity, 1,727, each valid and invalid document read and
each not-well-formed one refused. Two are skipped, named with their reasons: an entity
declared nowhere that XML calls a validity error is refused, not read without it, and two
namespace names equal only after an `ATTLIST`'s NMTOKEN normalization. Properties write
generated elements and typed values and read them back (minified and indented), cut them
anywhere, read any bytes (damaged examples) in all three ownerships and through the scanner,
and write back whatever is read; an allocation-failure sweep; limits at their edges. In
private trials (`strand/formats`, its `infoset` driver): every well-formed document of the suite read by
strand and by expat to the same tree, apart from expat's pre-fifth-edition names (318),
declared-type normalization (5) and the entity above; 80,000 damaged documents, where
strand and expat agree on every one but those whose version is no `1.` and digits, which
expat takes. quick-xml's and Go's writing of a 1,000-object listing reads back as the
value strand wrote it from, and strand's is what their harnesses read.

## INI

INI has no standard, so `strand.ini` reads a dialect (`src/ini/text.zig`), and the
default is the most specified one, Python's configparser: what its `_read` does to a
line, strand's reader (`src/ini/Decoder.zig`) does. A line's comment comes off (a full
line after its leading white space, or, where the dialect names inline prefixes, from a
prefix at the line's start or after white space), and what is left is trimmed; a blank
line inside a value is an empty line of it, and a comment line is nothing. A line
indented deeper than the key's line continues its value; otherwise a line is a section
header (`[` first, the name up to the last `]`, as configparser's `\[(?P<header>.+)\]`
matches) or a key, which ends at the first delimiter. A continued value's lines are
joined by line feeds and its blank last lines dropped, as `_join_multiline_values` does.
strand departs from configparser where configparser resolves rather than reads: keys
before the first section are the document's own members (configparser's
`allow_unnamed_section`) rather than an error, and `[DEFAULT]` and interpolation are the
dialect's to name. White space is Python's; a byte-order mark first is skipped.

What a document resolves is part of how it is spelled, so both are in `Dialect`, off unless
named, and hold for a write as for a read. `default_section` names the section whose keys
every other has after its own, but for those it gives itself; it is no member of the
document, and a section of that name is not written, since it would not read back as one.
It is given once, where configparser joins one given twice even when strict.
`interpolation` is configparser's `BasicInterpolation` or its `ExtendedInterpolation`: the
text a reference stands for is read for references of its own, in the section it was taken
from in the extended form, and a write doubles each sign, so that a value reads back as
itself. A section's keys are indexed only in a dialect that looks for one, and a value with
no sign in it is borrowed as before. References are followed by a list, not by calls, no
deeper than `limits.depth`: one that comes back to itself ends there, where configparser
stops at ten. Every byte put in place and every reference followed is charged as work, and a
value's text is held to `string_bytes` as it grows, since twelve lines of ten references
make 10^12 bytes, and as many references to nothing make none. A default counts as an item
in every section it is read in. A key that is not there is a syntax error, as an alias of no
anchor is in YAML; so is one with no value, which has no text to give.

The document is read whole into its sections, keys and value lines, then given out as
a record: the keys before any section, then each section a record of its keys, so a
type reads the keys and sections it names and the core refuses a key or a section given
twice (configparser's `strict`). A value on one line is borrowed; a continued one is
joined in the arena when it is read. Keys are lowercased by Unicode's full mapping
(xenoglyph's `case`), as Python's `str.lower` that `optionxform` is. A value is text until
the type asks: numbers in JSON's grammar by its exact kernels, booleans as `getboolean`,
a null for an empty value or a key with no value where the type takes one, as CSV's empty
field. `ini.Value` holds any document as members in order: a key's text, a key with no
value, or a section of such keys, read by peeking each member's event.

The writer (`src/ini/Encoder.zig`) writes a record's members that hold a value as
`key = value` lines and each record or map member as a `[section]` after them, a blank line
before it; a value of more lines continues on lines indented by a tab, as configparser
writes one, and follows its delimiter with no space where it begins with an inline
comment's prefix. A null is a key with no value where the dialect takes one, and is left
out otherwise. It refuses what would not read back as itself: a key after the first
section (it would be the section's), a section in a section, a sequence, a key with a
delimiter, a line feed or white space at an end, a key the dialect would lowercase, a key
that would read as a header, a value with white space at a line's end, a blank last line,
a later line that is a comment, or a comment's start where a reader would find one.

The evidence is configparser's own reading, cases from its tests (comments, continuation
and blank lines in values, delimiters, duplicate keys and sections, keys with no value,
inline comments, section names with `]`), properties that write generated documents in
three dialects and read them back, and a fuzz target that reads damaged documents and
writes back whatever it reads. In private trials (`strand/formats`, its `differential`
driver), damaged documents read by configparser and by strand agree on every one, in
configparser's dialect and with inline comments and keys with no value; rust-ini reads a
grammar of its own (a key twice, a section header across lines).

## .env

.env has no standard, and its readers disagree past `KEY=value`: dotenvy reads values as a
shell does (quotes concatenated, a space unquoted refused, `$` always expanded), python-dotenv
by a grammar of regular expressions, Node's dotenv and godotenv by others. An intersection of
them reads too little of the files people write, so `strand.dotenv` reads python-dotenv's
grammar exactly (`src/dotenv/text.zig` is its `parse_binding`, step for step), as INI reads
configparser's: white space is Python's `str.isspace`, INI's; a binding is white space and line
ends, `export` and white space, a key (in single quotes, or up to `=`, `#` or white space), white
space, `=`, white space and a value, or none, a comment after white space, the line's end. A
quoted value runs across lines to its closing quote, a backslash taking the character after it
with it, and its escapes are python-dotenv's for that quote; an unquoted value is the rest of
the line, cut at a `#` after white space and trimmed at its end. python-dotenv reads a file
through Python's text layer, so a line end inside quotes reads as a line feed; strand does
that itself. strand departs where python-dotenv resolves rather than reads, as INI does from
configparser: a line python-dotenv warns about and skips is a syntax error, a key given twice
is refused (python-dotenv keeps the last), and `$` is text unless the parse asks.

`variables` asks. `${NAME}` and `${NAME:-default}` are found as python-dotenv's `variables.py`
finds them, and stand for what the file gave the name above that line, then for what the map
of names handed to the parse has (the process's environment, which strand does not reach for
itself), then for the default, or empty text. That is python-dotenv's order where the file
overrides the environment, as its `dotenv_values` reads. What is put in place is not looked
through again. It is an option of the parse and not of a dialect, since a file does not say
which reader it was written for. strand departs in one place: a value in single quotes is
never expanded, as a shell and most other readers have it, for without that no text says
`${NAME}` itself. The writer relies on it, and puts any value with a `$` in single quotes
whatever the parse will ask; only one that also has a carriage return cannot be, since it
would read as a line feed there, and is in double quotes. A file of n lines that each name
the one before twice makes 2^n bytes, held as INI's are, by `ini`'s own `extend`.

The file is read whole into its bindings, then given out as a record of its keys
(`src/dotenv/Decoder.zig`). A value with no escape and no carriage return is borrowed; one with
either is rewritten in the arena, never longer than it was written. A value is typed by INI's
`typed` (a number in JSON's spelling, a boolean as `getboolean`), but an empty value stays empty
text, as python-dotenv's `""`, and only a key with no `=` is a null, its `None`. The writer
(`src/dotenv/Encoder.zig`) quotes a key or a value only where python-dotenv would read it
otherwise, or would expand it: a value in single quotes where it is one line with no `'` or
`\`, or has a `$`, with `\\` and `\'` escaped, else in double quotes with `\\`, `\"`, `\n` and
`\r` escaped; a key in single quotes where it has `=`, `#`,
white space, or begins with `'` or U+FEFF (which first in a file is a byte-order mark). A map's
key given twice is refused, by `core/keys.zig` as in the other streaming writers.

The evidence is python-dotenv's own parser tests, every input read as python-dotenv reads a file
of it (`src/testing/dotenv_suite.zig`, the expected readings written by trials'
`dotenv/python_dotenv.py suite`), properties that write generated files and read them back, and
a fuzz target that writes back whatever it reads. In private trials (`strand/formats`, its
`dotenv-differential` driver), 40,000 damaged files read by python-dotenv and by strand agree on
every one but the files with a key given twice; dotenvy reads a grammar of its own (quoted keys,
`\t` and `\'`, a space in an unquoted value and a key alone refused; `\n` read in an unquoted value).

## Editing

`toml.Edit`, `yaml.Edit` and `json.jsonc.Edit` (`src/toml/edit.zig`, `src/yaml/edit.zig`,
`src/json/edit.zig`, sharing `src/core/edit.zig`), and INI's and .env's below, change a
document's text in place. There
is no second, lossless tree beside the one `parse` reads: toml_edit and ruamel.yaml keep
one because their parsers drop what they do not need, and strand's readers already know
where each part is written. An edit is a list of splices of the text. Where they go is
found by the format's own reader in a comptime instance that records spans (TOML's nodes
and headers, YAML's nodes with their entry indicators and the end of their last token,
JSONC's member and element spans read container by container along the path), and what
they hold is spelled by the format's own writer: inline or as sections in TOML, block or
flow in YAML (`WriteOptions.flow`), at the indentation of where it goes. YAML's block
scalars reach past their last token's text: the scanner says where each ends with the empty
lines it keeps, and how deep a line after it would be its text (`scanner.Tail`), so an
addition goes past those lines and a removal leaves none that would join it. A path is a JSON
Pointer (RFC 6901), the one syntax the three data models share.

What of the text around an entry between brackets is the entry's is decided once, for the
three formats, by `edit.List`: an element or a member of a JSONC array or object, of a TOML
array or inline table, of a YAML flow collection. An editor gives it the positions of the
brackets and of the entries, and how its format's text falls into lines and comments
(`edit.Syntax`); it gives back the splices.

- An entry's lines are its own where nothing but its comma and comments stand on them
  beside it. A removal then takes them whole, the comment after the entry with them. On a
  line it shares, the entry goes and the comment stays, since it may be about the rest.
- The comma after an entry goes with it, on whatever line it is. The comma before it goes
  instead where it starts the entry's line (`, entry`), or where the entry was the last and
  the list has no comma after its last.
- A comment above an entry, or between it and a comma on a later line, is nobody's: it
  stays where it is. No rule tells one about the entry from a heading over several.
- A new entry goes right before the one it is put before, so below the comment above that.
  At the end it goes after the last one's comment, which stays with its entry, and above
  the comments on the lines below. It has a line of its own where the first entry has one,
  or where a comment ends the last one's line, with the line break the text uses there.

A YAML block collection has no commas and its lines are its structure, and a TOML section
is lines alone, so those stay their editors' own; they take a line's comment by the same
rule.

An edit is kept only if the text it makes reads whole. The editor holds the text and
that read on an arena of its own (`edit.Held`), so the read that checked one edit finds
the next one's place: a session of n edits reads the text n + 1 times. What the read
holds, spans and parents too, is charged to `limits.allocation_bytes` as a parse's working
storage is, and its nodes to `limits.items`. TOML and YAML
check with the reader every parse uses, YAML refusing a second document as `parse`
does; JSONC checks with its decoder reading the document as a `Raw`, checked as every
value is and building nothing. A TOML edit of several commits (a table set, which is
removed and added; a removal that remakes a table, the last key of `[a.b.c]`'s `a.b`)
holds the text it started from until the last of them, and is that text again if one
fails. An element of an array of tables is set in one commit, where it is: removed, the
one after it would take its index. A TOML section ends at its last line: the comments
after it are kept when it is removed, and those right above a header stay above it,
whatever is put before them.

The evidence is each format's suite: in every valid document of toml-test 1.1.0,
yaml-test-suite and JSONTestSuite (and the yaml-test-suite's JSON, as JSONC), up to 64
leaves set to 7, 64 members removed and a member added to each of 64
collections, each result read back and compared, keyed
entries in any order, with the value the change makes by a model over the format's
`Value` (`src/testing/edit_props.zig`); in TOML each member set to a table too; the text a set replaces holds no comment line;
an edit refused leaves the text as it was. In YAML a value an alias repeats changes
where the alias does too, and there an edit is held only to reading back. The same
property runs over documents mutated from commented examples. In private trials
(`strand/formats`), toml_edit, ruamel.yaml and jsonc-parser make the bench's three edits
to the same bytes, and what they write reads as the value strand's edits make.

INI and .env (`src/ini/edit.zig`, `src/dotenv/edit.zig`) are lines, not trees, and their
readers place each key and value already, so an editor asks the decoder that `parse` runs and records
nothing more. A path has one token for a key before any section or a section, two for a
section's key. The value alone is replaced, from its first byte, or the quote before it, to
the end of its last continued line; the delimiter, the white space around it and the comment after
stay, but where the new value would start a comment after white space, and then it follows its
delimiter at once. A line of INI means what the indentation of those above it makes it, so a
key added takes the indentation of its section's last key, and in an empty section the next
header's where that is deeper: a header deeper than the key above it would be more of its value.
What a line says may so change with another line, and reading the text back is not enough: the
sections, keys and values read of it must be those before with the one change, or the edit is
`error.UnsupportedValue`. INI's are compared as written, before what they refer to is put in
their place, and then read whole, so that taking away a key another value names is refused.
The dialect's default section is no member and is not reached; an editor whose dialect names
none edits it as a section. There is no `insert`: neither has a sequence, and where a key goes among
others says nothing.

## Format accelerators

A format may answer the core's most common requests without building an event:
`memberOf` reads a record's next key and matches it against the names the
schema spells, looking first for the one a writer that keeps declaration order
puts next, quotes and all, where it lies; `open` opens a container of the
expected kind; `number` and `text` read one kind of value. Each returns `null`
for anything else, which the event path then reads and refuses or takes, so an
accelerator changes no outcome, only its cost. A format that checks text as UTF-8
while it reads or writes it says so (`utf8_text`, `validates_text`), and mapping
does not look at the bytes again. A typed record's keys are checked by mapping,
with a `given` flag for each known field and the names of the ignored ones; the format
remembers keys only where mapping cannot, in maps and skipped values.

Decoders and encoders are built in place, field by field: their frames and keys
are kilobytes a struct literal would build elsewhere and copy.

## JSON Schema validation

JSON Schema validation is strand_schema's, its own package on strand's core
(docs/design.md there). It was the `strand_schema` module behind `-Dschema` until
strand 0.16. A package option that changes what a dependency builds splits it: two
dependency instances of one package are two modules of one file, which Zig refuses in
one program. So strand has no options, and the family's rule holds: a library takes
every dependency with its default options; options are the application's to set.

## Measurements

Timings are manual observations in private trials, never CI acceptance tests. The
repository's own drivers are `bench/bench.zig` (JSON Lines write, read, tail,
follow, carried values, syncs), `bench/s2.zig` (JSON parse and write against
`std.json`), `bench/zon.zig` (against `std.zon`), `bench/schema.zig` (ten 100-field encoders
against hand-written ones), `bench/core.zig` (the reference backend), and `bench/json5.zig`,
`bench/toml.zig`, `bench/yaml.zig`, `bench/xml.zig`, `bench/ini.zig`, `bench/dotenv.zig` and
`bench/edit.zig`, each measuring strand alone. Comparisons with other libraries, on the
same documents, and earlier releases' rows are in
[private trials](https://github.com/pedronaugusto/trials/tree/main/strand).
