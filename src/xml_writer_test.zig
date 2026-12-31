//! `xml.Writer`: documents written a piece at a time, what is refused where,
//! a scanner's tokens copied, and properties over any calls and any document.
const std = @import("std");
const shakedown = @import("shakedown");
const xml = @import("xml.zig");

const gen = shakedown.gen;
const testing = std.testing;
const gpa = testing.allocator;

test "a document written a piece at a time" {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var w: xml.Writer = .init(gpa, &out.writer, .{});
    defer w.deinit();
    try w.declaration(null);
    try w.comment(" made here ");
    try w.doctype("feed", "-//X//DTD Y//EN", "it's.dtd");
    try w.instruction("style", "href=\"a.css\"");
    try w.begin("feed");
    try w.attribute("xmlns", "urn:f");
    try w.attribute("title", "a < \"b\"\n& c");
    try w.element("entry", .{ .@"@id" = 7, .name = "x > y", .none = @as(?u8, null) });
    try w.begin("p");
    try w.text("one ");
    try w.begin("b");
    try w.text("2 & 3");
    try w.end();
    try w.cdata("a]]>b\rc]]");
    try w.end();
    try w.begin("empty");
    try w.end();
    try w.instruction("stop", "");
    try testing.expectError(error.Misplaced, w.finish());
    try w.end();
    try w.comment("after");
    try w.finish();
    try testing.expectEqualStrings("<?xml version=\"1.0\" encoding=\"UTF-8\"?><!-- made here --><!DOCTYPE feed PUBLIC \"-//X//DTD Y//EN\" \"it's.dtd\">" ++
        "<?style href=\"a.css\"?><feed xmlns=\"urn:f\" title=\"a &lt; &quot;b&quot;&#10;&amp; c\"><entry id=\"7\"><name>x &gt; y</name></entry>" ++
        "<p>one <b>2 &amp; 3</b><![CDATA[a]]]]><![CDATA[>b]]>&#13;<![CDATA[c]]]]></p><empty/><?stop?></feed><!--after-->", out.written());
    var parsed = try xml.parse(xml.Element, gpa, out.written(), .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("a < \"b\"\n& c", parsed.value.attribute("title").?);
}

test "laid out, each element is on its own line but where its parent holds text" {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var w: xml.Writer = .init(gpa, &out.writer, .{ .whitespace = .indent_2 });
    defer w.deinit();
    try w.declaration(true);
    try w.doctype("a", null, "x\".dtd");
    try w.begin("a");
    try w.comment("c");
    try w.begin("b");
    try w.element("n", @as(u8, 1));
    try w.end();
    try w.begin("mixed");
    try w.text("");
    try w.begin("i");
    try w.begin("j");
    try w.end();
    try w.end();
    try w.text(" t");
    try w.end();
    try w.end();
    try w.instruction("z", "1");
    try w.finish();
    try testing.expectEqualStrings(
        \\<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        \\<!DOCTYPE a SYSTEM 'x".dtd'>
        \\<a>
        \\  <!--c-->
        \\  <b>
        \\    <n>1</n>
        \\  </b>
        \\  <mixed><i>
        \\      <j/>
        \\    </i> t</mixed>
        \\</a>
        \\<?z 1?>
    , out.written());
}

test "a piece XML has no place for, or cannot hold, is refused with nothing written" {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var w: xml.Writer = .init(gpa, &out.writer, .{ .limits = .{ .depth = 2 } });
    defer w.deinit();
    try testing.expectError(error.Misplaced, w.text("x"));
    try testing.expectError(error.Misplaced, w.cdata("x"));
    try testing.expectError(error.Misplaced, w.attribute("a", "x"));
    try testing.expectError(error.Misplaced, w.end());
    try testing.expectError(error.Misplaced, w.finish());
    try testing.expectError(error.UnsupportedValue, w.doctype("a", "p", null));
    try testing.expectError(error.UnsupportedValue, w.doctype("a", "\"", "s"));
    try testing.expectError(error.UnsupportedValue, w.doctype("a", null, "'\""));
    for ([_][]const u8{ "", "1", "a b", "a>", "\xff" }) |name| try testing.expectError(error.UnsupportedValue, w.begin(name));
    try testing.expectError(error.UnsupportedValue, w.instruction("XmL", ""));
    try testing.expectError(error.UnsupportedValue, w.instruction("a", "?>"));
    try testing.expectError(error.UnsupportedValue, w.instruction("a", " b"));
    for ([_][]const u8{ "a--b", "a-", "\x01" }) |bad| try testing.expectError(error.UnsupportedValue, w.comment(bad));
    try testing.expectEqualStrings("", out.written());

    try w.begin("a");
    try testing.expectError(error.Misplaced, w.declaration(null));
    try testing.expectError(error.Misplaced, w.doctype("a", null, null));
    try w.attribute("k", "1");
    try testing.expectError(error.DuplicateField, w.attribute("k", "2"));
    try testing.expectError(error.UnsupportedValue, w.attribute("1", "2"));
    try testing.expectError(error.UnsupportedValue, w.attribute("j", "\x02"));
    try testing.expectError(error.InvalidUtf8, w.attribute("j", "\xff"));
    // One refused is not held.
    try w.attribute("j", "3");
    try testing.expectError(error.UnsupportedValue, w.text("\u{fffe}"));
    try testing.expectError(error.InvalidUtf8, w.cdata("\xff"));
    try testing.expectEqualStrings("<a k=\"1\" j=\"3\"", out.written());
    try w.begin("b");
    // Its parent's names are not its own.
    try w.attribute("k", "1");
    try testing.expectError(error.DepthLimit, w.begin("c"));
    try testing.expectError(error.DepthLimit, w.element("c", @as(u8, 1)));
    try w.end();
    try testing.expectError(error.Misplaced, w.attribute("l", "1"));
    try w.end();
    try testing.expectError(error.Misplaced, w.begin("a"));
    try testing.expectError(error.Misplaced, w.element("a", @as(u8, 1)));
    try testing.expectError(error.Misplaced, w.text(" "));
    try w.finish();
    try testing.expectEqualStrings("<a k=\"1\" j=\"3\"><b k=\"1\"/></a>", out.written());
}

test "after a write that failed there is no place for anything" {
    var buffer: [6]u8 = undefined;
    var fixed: std.Io.Writer = .fixed(&buffer);
    var w: xml.Writer = .init(gpa, &fixed, .{});
    defer w.deinit();
    try w.begin("a");
    try testing.expectError(error.WriteFailed, w.text("longer"));
    try testing.expectError(error.Misplaced, w.text(""));
    try testing.expectError(error.Misplaced, w.comment(""));
    try testing.expectError(error.Misplaced, w.copy(.{ .text = "" }));
    try testing.expectError(error.Misplaced, w.end());
    try testing.expectError(error.Misplaced, w.finish());

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var v: xml.Writer = .init(gpa, &out.writer, .{});
    defer v.deinit();
    try testing.expectError(error.UnsupportedValue, v.element("a", .{ .b = "\x01" }));
    try testing.expectError(error.Misplaced, v.element("a", .{ .b = "" }));
}

/// `input` copied, each token as its scanner gave it.
fn copied(a: std.mem.Allocator, input: []const u8) ![]u8 {
    var scanner: xml.Scanner = undefined;
    scanner.init(a, input, .{});
    defer scanner.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var w: xml.Writer = .init(a, &out.writer, .{});
    defer w.deinit();
    while (try scanner.next()) |token| try w.copy(token);
    try w.finish();
    return out.toOwnedSlice();
}

const document =
    \\<?xml version="1.0" encoding="UTF-8" standalone="no"?>
    \\<!DOCTYPE a [<!ENTITY e "x<b/>">]>
    \\<!-- c -->
    \\<a k='1 "2"' x:l = "&e2;&#10;"  xmlns:x="u" >
    \\  <b/>&e;<![CDATA[<]]]>
    \\  <?p d ?><d ></d>
    \\</a>
    \\
;

test "a scanner's tokens are copied as they are written" {
    const out = try copied(gpa, document);
    defer gpa.free(out);
    try testing.expectEqualStrings(
        \\<?xml version="1.0" encoding="UTF-8" standalone="no"?>
        \\<!DOCTYPE a [<!ENTITY e "x<b/>">]>
        \\<!-- c -->
        \\<a k='1 "2"' x:l = "&e2;&#10;"  xmlns:x="u">
        \\  <b/>&e;<![CDATA[<]]]>
        \\  <?p d ?><d/>
        \\</a>
        \\
    , out);
}

test "a document changed on its way through: an element left out, an attribute and a child put in" {
    var scanner: xml.Scanner = undefined;
    scanner.init(gpa, "<list><item id=\"1\">a</item><item id=\"2\"><x/>b</item><item id=\"3\"/></list>", .{});
    defer scanner.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var w: xml.Writer = .init(gpa, &out.writer, .{});
    defer w.deinit();
    while (try scanner.next()) |token| {
        if (token == .start and std.mem.eql(u8, token.start.name, "item")) {
            var attributes = token.start.attributes();
            if (std.mem.eql(u8, attributes.next().?.value, "2")) {
                const depth = scanner.depth();
                while (scanner.depth() >= depth) _ = try scanner.next();
                continue;
            }
            try w.copy(token);
            try w.attribute("seen", "yes");
            try testing.expectError(error.DuplicateField, w.attribute("id", "4"));
            continue;
        }
        if (token == .end and scanner.depth() == 0) try w.element("item", @as([]const u8, "new"));
        try w.copy(token);
    }
    try w.finish();
    try testing.expectEqualStrings("<list><item id=\"1\" seen=\"yes\">a</item><item id=\"3\" seen=\"yes\"/><item>new</item></list>", out.written());
}

test "every allocation failure leaves a writer that says so, and no leak" {
    try testing.checkAllAllocationFailures(gpa, struct {
        fn run(a: std.mem.Allocator) !void {
            // The sink allocates too, and says so in its own way.
            a.free(copied(a, document) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err);
        }
    }.run, .{});
}

fn anyCalls(_: void, case: *shakedown.Case) anyerror!void {
    const s = case.source;
    const a = case.gpa;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var w: xml.Writer = .init(a, &out.writer, .{ .whitespace = gen.oneOf(s, xml.Whitespace, &.{ .minified, .indent_1 }) });
    defer w.deinit();
    const names = [_][]const u8{ "a", "b", "é", "x-1", "", "<" };
    const texts = [_][]const u8{ "", " ", "x", "]]>", "\r\n", "<&>\"'", "é\u{10000}", "-", "?>", "\x01", "]]" };
    for (0..gen.intRange(s, u8, 0, 24)) |_| {
        const name = gen.oneOf(s, []const u8, &names);
        const value = try std.mem.concat(a, u8, &.{ gen.oneOf(s, []const u8, &texts), gen.oneOf(s, []const u8, &texts) });
        defer a.free(value);
        const before = out.written().len;
        const result = switch (gen.intRange(s, u8, 0, 10)) {
            0 => w.declaration(gen.boolean(s)),
            1 => w.doctype(name, if (gen.boolean(s)) "p" else null, if (gen.boolean(s)) value else null),
            2, 3 => w.begin(name),
            4 => w.attribute(name, value),
            5 => w.text(value),
            6 => w.cdata(value),
            7 => w.comment(value),
            8 => w.instruction(name, value),
            9 => w.end(),
            else => w.element("e", @as(u32, 5)),
        };
        result catch try testing.expectEqual(before, out.written().len);
    }
    while (w.end()) |_| {} else |_| {}
    w.finish() catch return;
    case.note("document: {s}", .{out.written()});
    var parsed = try xml.parse(xml.Element, a, out.written(), .{ .namespaces = false });
    defer parsed.deinit();
    const again = try copied(a, out.written());
    defer a.free(again);
    try testing.expectEqualStrings(out.written(), again);
}

test "whatever is called, what is written is well-formed, and is its own copy" {
    try shakedown.check(gpa, {}, anyCalls, .{ .cases = 6000 });
}

fn anyDocument(_: void, case: *shakedown.Case) anyerror!void {
    var buffer: [256]u8 = undefined;
    const input = gen.mutated(case.source, &buffer, &.{ document, "<a>\r\n<b c='&lt;'/>]] ><!---->&#x41;</a>", "<é a=\"1\" b='2'><?x?></é>" });
    case.note("input: {s}", .{input});
    const options: xml.ParseOptions = .{ .namespaces = false };
    var parsed = xml.parse(xml.Element, case.gpa, input, options) catch return;
    defer parsed.deinit();
    if (std.mem.startsWith(u8, input, "\u{feff}")) return;
    const out = try copied(case.gpa, input);
    defer case.gpa.free(out);
    var back = try xml.parse(xml.Element, case.gpa, out, options);
    defer back.deinit();
    try testing.expect(back.value.eql(parsed.value));
}

test "a document's copy is read as the document is" {
    try shakedown.check(gpa, {}, anyDocument, .{ .cases = 6000 });
}
