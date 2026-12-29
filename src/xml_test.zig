//! XML: documents read as types (attributes, child elements, text, repeated
//! children grouped wherever they stand, unions by element name) and as
//! `xml.Element`, entities expanded within the limits and never fetched,
//! namespaces checked, documents written and read back, failures placed in
//! the text, limits at their edges, allocation failures, and properties over
//! generated values and over any bytes. The W3C conformance suite runs in
//! `testing/xml_suite.zig`.
const std = @import("std");
const fixtures = @import("testing/fixtures.zig");
const xml = @import("xml.zig");
const core = @import("core.zig");
const work = @import("core/work.zig");
const shakedown = @import("shakedown");
const gen = shakedown.gen;

const gpa = std.testing.allocator;

const Owner = struct { ID: []const u8, DisplayName: []const u8 = "" };
const Object = struct {
    Key: []const u8,
    LastModified: []const u8,
    ETag: []const u8,
    Size: u64,
    StorageClass: []const u8,
    Owner: ?Owner = null,
};
/// An S3 `ListBucketResult`, as a client reads one.
const Listing = struct {
    Name: []const u8,
    Prefix: []const u8 = "",
    MaxKeys: u32,
    IsTruncated: bool,
    Contents: []const Object = &.{},
};

fn written(value: anytype, options: xml.WriteOptions) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try xml.write(&out.writer, value, options);
    return out.toOwnedSlice();
}

test "an S3 listing read as a type: a default namespace, repeated children, numbers and booleans" {
    const input =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
        \\  <Name>bucket</Name>
        \\  <Prefix/>
        \\  <MaxKeys>1000</MaxKeys>
        \\  <IsTruncated>false</IsTruncated>
        \\  <Contents>
        \\    <Key>my-image.jpg</Key>
        \\    <LastModified>2009-10-12T17:50:30.000Z</LastModified>
        \\    <ETag>&quot;fba9dede5f27731c9771645a39863328&quot;</ETag>
        \\    <Size>434234</Size>
        \\    <StorageClass>STANDARD</StorageClass>
        \\  </Contents>
        \\  <Contents>
        \\    <Key>a &amp; b.txt</Key>
        \\    <LastModified>2009-10-12T17:50:31.000Z</LastModified>
        \\    <ETag>"x"</ETag>
        \\    <Size> 7 </Size>
        \\    <StorageClass>STANDARD</StorageClass>
        \\    <Owner><ID>75aa</ID><DisplayName>mtd</DisplayName></Owner>
        \\  </Contents>
        \\</ListBucketResult>
    ;
    var parsed = try xml.parse(Listing, gpa, input, .{});
    defer parsed.deinit();
    const v = parsed.value;
    try std.testing.expectEqualStrings("bucket", v.Name);
    try std.testing.expectEqualStrings("", v.Prefix);
    try std.testing.expectEqual(@as(u32, 1000), v.MaxKeys);
    try std.testing.expect(!v.IsTruncated);
    try std.testing.expectEqual(@as(usize, 2), v.Contents.len);
    try std.testing.expectEqualStrings("\"fba9dede5f27731c9771645a39863328\"", v.Contents[0].ETag);
    try std.testing.expectEqualStrings("a & b.txt", v.Contents[1].Key);
    try std.testing.expectEqual(@as(u64, 7), v.Contents[1].Size);
    try std.testing.expectEqualStrings("mtd", v.Contents[1].Owner.?.DisplayName);
    try std.testing.expectEqual(null, v.Contents[0].Owner);
}

const Link = struct { @"@href": []const u8, @"@rel": []const u8 = "alternate" };
/// Attributes come before children: a start tag is written before them.
const Item = struct { @"@id": u32, title: []const u8, link: Link };
const Feed = struct {
    @"@version": []const u8,
    title: []const u8,
    item: []const Item = &.{},
    note: ?[]const u8 = null,
};

test "attributes and children, repeated children apart from one another, a round trip" {
    const input =
        \\<feed version="2.0"><item id="1"><title>a</title><link href="/a"/></item>
        \\<title>T</title><item id="2"><link href="/b" rel="self"/><title>b</title></item></feed>
    ;
    var parsed = try xml.parse(Feed, gpa, input, .{});
    defer parsed.deinit();
    const v = parsed.value;
    try std.testing.expectEqualStrings("2.0", v.@"@version");
    try std.testing.expectEqualStrings("T", v.title);
    try std.testing.expectEqual(@as(usize, 2), v.item.len);
    try std.testing.expectEqual(@as(u32, 2), v.item[1].@"@id");
    try std.testing.expectEqualStrings("self", v.item[1].link.@"@rel");
    try std.testing.expectEqualStrings("alternate", v.item[0].link.@"@rel");

    const out = try written(v, .{ .root = "feed", .declaration = false });
    defer gpa.free(out);
    try std.testing.expectEqualStrings("<feed version=\"2.0\"><title>T</title><item id=\"1\"><title>a</title><link href=\"/a\" rel=\"alternate\"/></item><item id=\"2\"><title>b</title><link href=\"/b\" rel=\"self\"/></item></feed>", out);
    var again = try xml.parse(Feed, gpa, out, .{});
    defer again.deinit();
    try std.testing.expectEqualStrings("b", again.value.item[1].title);
}

test "text beside attributes, a union by element name, enums and floats" {
    const Price = struct { @"@currency": []const u8, @"$text": f64 };
    const Shape = union(enum) { circle: struct { @"@r": f32 }, square: struct { @"@side": f32 }, none };
    const Doc = struct { price: Price, shape: Shape, kind: enum { a, b }, ratio: f64 };
    const input = "<doc><price currency=\"EUR\">12.50</price><shape><square side=\"2\"/></shape><kind>b</kind><ratio>-INF</ratio></doc>";
    var parsed = try xml.parse(Doc, gpa, input, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(f64, 12.5), parsed.value.price.@"$text");
    try std.testing.expectEqual(@as(f32, 2), parsed.value.shape.square.@"@side");
    try std.testing.expectEqual(.b, parsed.value.kind);
    try std.testing.expect(std.math.isNegativeInf(parsed.value.ratio));
    const out = try written(parsed.value, .{ .root = "doc", .declaration = false });
    defer gpa.free(out);
    try std.testing.expectEqualStrings("<doc><price currency=\"EUR\">12.5</price><shape><square side=\"2\"/></shape><kind>b</kind><ratio>-INF</ratio></doc>", out);

    // A union at the root is its arm's element.
    var root = try xml.parse(Shape, gpa, "<circle r=\"1.5\"/>", .{});
    defer root.deinit();
    try std.testing.expectEqual(@as(f32, 1.5), root.value.circle.@"@r");
    const shape_out = try written(Shape{ .none = {} }, .{ .root = "ignored", .declaration = false });
    defer gpa.free(shape_out);
    try std.testing.expectEqualStrings("<none/>", shape_out);
}

test "a document as xml.Element: mixed content kept in order, written back" {
    const input = "<p class=\"x\">Hello <b>big</b> <i>world</i>!<br/></p>";
    var parsed = try xml.parse(xml.Element, gpa, input, .{});
    defer parsed.deinit();
    const e = parsed.value;
    try std.testing.expectEqualStrings("p", e.name);
    try std.testing.expectEqualStrings("x", e.attribute("class").?);
    try std.testing.expectEqual(@as(usize, 7), e.content.len);
    try std.testing.expectEqualStrings(" ", e.content[3].value.text);
    try std.testing.expectEqualStrings("big", e.child("b").?.text);
    const out = try written(e, .{ .root = "ignored", .declaration = false });
    defer gpa.free(out);
    try std.testing.expectEqualStrings("<p class=\"x\">Hello <b>big</b> <i>world</i>!<br></br></p>", out);
    var again = try xml.parse(xml.Element, gpa, out, .{});
    defer again.deinit();
    try std.testing.expect(e.eql(again.value));
}

test "a document read as a map is what its root holds, and as xml.Element its root's name too" {
    const input = "<limits n=\"1\"><a>2</a><b>3</b></limits>";
    const expected: []const core.Pair([]const u8, u8) = &.{ .{ .key = "@n", .value = 1 }, .{ .key = "a", .value = 2 }, .{ .key = "b", .value = 3 } };
    var map = try xml.parse(core.Pairs([]const u8, u8), gpa, input, .{});
    defer map.deinit();
    try std.testing.expectEqualDeep(expected, @as([]const core.Pair([]const u8, u8), map.value.items));
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try xml.write(&out.writer, map.value, .{ .root = "limits", .declaration = false, .gpa = gpa });
    try std.testing.expectEqualStrings(input, out.written());
    var element = try xml.parse(xml.Element, gpa, input, .{});
    defer element.deinit();
    try std.testing.expectEqualStrings("limits", element.value.name);
    try std.testing.expectEqual(3, element.value.content.len);
}

test "an xml.Element field is the one child its element holds, never its text or an attribute" {
    const Doc = struct { body: xml.Element };
    var parsed = try xml.parse(Doc, gpa, "<r><body><a x=\"1\">t</a></body></r>", .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("a", parsed.value.body.name);
    try std.testing.expectEqualStrings("1", parsed.value.body.attribute("x").?);
    for ([_][]const u8{
        "<r><body>text</body></r>",
        "<r><body x=\"1\"/></r>",
        "<r><body x=\"1\"><a/></body></r>",
        "<r><body>text<a/></body></r>",
        "<r><body><a/>text</body></r>",
        "<r><body/></r>",
    }) |input| try std.testing.expectError(error.UnexpectedType, xml.parse(Doc, gpa, input, .{}));
}
test "internal entities are expanded, external ones never fetched, a billion laughs refused" {
    const Doc = struct { a: []const u8, @"@t": []const u8 };
    const input =
        \\<!DOCTYPE doc [
        \\  <!ENTITY who "World">
        \\  <!ENTITY greeting "Hello, &who;!">
        \\  <!ENTITY bold "<b>x</b>">
        \\]>
        \\<doc t="&greeting;"><a>&greeting; &#x263A;</a></doc>
    ;
    var parsed = try xml.parse(Doc, gpa, input, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("Hello, World! \u{263A}", parsed.value.a);
    try std.testing.expectEqualStrings("Hello, World!", parsed.value.@"@t");

    const external = "<!DOCTYPE doc [<!ENTITY x SYSTEM \"file:///etc/passwd\">]><doc><a>&x;</a></doc>";
    try std.testing.expectError(error.UnsupportedValue, xml.parse(Doc, gpa, external, .{ .ignore_unknown_fields = true }));
    const in_attribute = "<!DOCTYPE doc [<!ENTITY x SYSTEM \"a\">]><doc t=\"&x;\"/>";
    try std.testing.expectError(error.SyntaxError, xml.parse(Doc, gpa, in_attribute, .{}));
    const recursive = "<!DOCTYPE doc [<!ENTITY a \"&b;\"><!ENTITY b \"&a;\">]><doc><a>&a;</a></doc>";
    try std.testing.expectError(error.SyntaxError, xml.parse(Doc, gpa, recursive, .{}));
    const undeclared = "<doc><a>&nope;</a></doc>";
    try std.testing.expectError(error.SyntaxError, xml.parse(Doc, gpa, undeclared, .{}));

    var laughs: std.ArrayList(u8) = .empty;
    defer laughs.deinit(gpa);
    try laughs.appendSlice(gpa, "<!DOCTYPE lolz [<!ENTITY lol0 \"lol\">");
    for (1..10) |i| {
        try laughs.print(gpa, "<!ENTITY lol{d} \"", .{i});
        for (0..10) |_| try laughs.print(gpa, "&lol{d};", .{i - 1});
        try laughs.appendSlice(gpa, "\">");
    }
    try laughs.appendSlice(gpa, "]><lolz>&lol9;</lolz>");
    const result = xml.parse([]const u8, gpa, laughs.items, .{});
    try std.testing.expect(result == error.WorkLimit or result == error.AllocationLimit);
}

test "namespaces are checked, declarations are no members" {
    const Envelope = struct { @"soap:Body": struct { m: u8 } };
    const input = "<soap:Envelope xmlns:soap=\"http://www.w3.org/2003/05/soap-envelope\"><soap:Body><m>1</m></soap:Body></soap:Envelope>";
    var parsed = try xml.parse(Envelope, gpa, input, .{ .root = "soap:Envelope" });
    defer parsed.deinit();
    try std.testing.expectEqual(@as(u8, 1), parsed.value.@"soap:Body".m);
    try std.testing.expectError(error.UnexpectedType, xml.parse(Envelope, gpa, input, .{ .root = "Envelope" }));
    try std.testing.expectError(error.SyntaxError, xml.parse(xml.Element, gpa, "<a:b/>", .{}));
    var lenient = try xml.parse(xml.Element, gpa, "<a:b/>", .{ .namespaces = false });
    defer lenient.deinit();
    try std.testing.expectError(error.SyntaxError, xml.parse(xml.Element, gpa, "<a xmlns:p=\"u\" xmlns:q=\"u\" p:x=\"1\" q:x=\"2\"/>", .{}));
}

test "finding a prefix's binding and telling attributes apart is work, charged as it is done" {
    const limits: core.Limits = .{ .work = 1 << 20 };
    // Each child's prefix is the first bound of 200: the last one looked at.
    var nested: std.Io.Writer.Allocating = .init(gpa);
    defer nested.deinit();
    try nested.writer.writeAll("<r");
    for (0..200) |i| try nested.writer.print(" xmlns:p{d:0>3}='u'", .{i});
    try nested.writer.writeAll(">");
    for (0..2000) |_| try nested.writer.writeAll("<p000:a/>");
    try nested.writer.writeAll("</r>");
    try std.testing.expectError(error.WorkLimit, xml.parse(xml.Element, gpa, nested.written(), .{ .limits = limits }));
    var whole = try xml.parse(xml.Element, gpa, nested.written(), .{});
    whole.deinit();
    // Namespaces that differ in their last byte alone are compared to it.
    const uri: [3000]u8 = @splat('u');
    var alike: std.Io.Writer.Allocating = .init(gpa);
    defer alike.deinit();
    try alike.writer.writeAll("<r");
    for (0..40) |i| try alike.writer.print(" xmlns:p{d}='{s}{d:0>2}'", .{ i, &uri, i });
    for (0..40) |i| try alike.writer.print(" p{d}:x=''", .{i});
    try alike.writer.writeAll("/>");
    try std.testing.expectError(error.WorkLimit, xml.parse(xml.Element, gpa, alike.written(), .{ .limits = limits }));
    var apart = try xml.parse(xml.Element, gpa, alike.written(), .{});
    apart.deinit();
    // Children of 60 names grouped into sequences: each name is looked for
    // among those after it.
    const Grouped = struct { m: core.Pairs([]const u8, []const []const u8) };
    const name: [800]u8 = @splat('n');
    var groups: std.Io.Writer.Allocating = .init(gpa);
    defer groups.deinit();
    try groups.writer.writeAll("<r><m>");
    for (0..60) |i| try groups.writer.print("<{s}{d:0>2}/>", .{ &name, i });
    try groups.writer.writeAll("</m></r>");
    try std.testing.expectError(error.WorkLimit, xml.parse(Grouped, gpa, groups.written(), .{ .limits = limits }));
    var grouped = try xml.parse(Grouped, gpa, groups.written(), .{});
    defer grouped.deinit();
    try std.testing.expectEqual(@as(usize, 60), grouped.value.m.items.len);
}

test "unknown members, a second child of one name, and refusals placed in the text" {
    const One = struct { a: u8 };
    try std.testing.expectError(error.UnknownField, xml.parse(One, gpa, "<r><a>1</a><b/></r>", .{}));
    var skipped = try xml.parse(One, gpa, "<r x=\"1\"><a>1</a><b><c/></b></r>", .{ .ignore_unknown_fields = true });
    skipped.deinit();
    // A child passed over may be an item of a list, so it may come again:
    // in a record, in a field never read, beside a tag and beside a content.
    skipped = try xml.parse(One, gpa, "<r><b>1</b><a>1</a><b>2</b><b/></r>", .{ .ignore_unknown_fields = true });
    skipped.deinit();
    const Unread = struct {
        a: u8,
        b: []const u8 = "",
        pub const strand = .{ .fields = .{ .b = .{ .skip_decode = true } } };
    };
    var unread = try xml.parse(Unread, gpa, "<r><b>1</b><a>1</a><b>2</b></r>", .{});
    defer unread.deinit();
    try std.testing.expectEqualStrings("", unread.value.b);
    const Beside = union(enum) {
        n: u8,
        pub const strand = .{ .tag = "t", .content = "c" };
    };
    const Empty = union(enum) {
        none,
        pub const strand = .{ .tag = "t" };
    };
    inline for (.{ Beside, Empty }) |T| {
        var passed = try xml.parse(struct { r: T }, gpa, "<d><r><b>1</b><t>" ++ @typeInfo(T).@"union".field_names[0] ++ "</t><c>1</c><b>2</b></r></d>", .{ .ignore_unknown_fields = true });
        passed.deinit();
    }
    try std.testing.expectError(error.DuplicateField, xml.parse(One, gpa, "<r><a>1</a><a>2</a></r>", .{}));
    try std.testing.expectError(error.UnexpectedType, xml.parse(One, gpa, "<r><a>x</a></r>", .{}));
    var d: core.Diagnostics = .{};
    try std.testing.expectError(error.SyntaxError, xml.parse(One, gpa, "<r>\n<a>1</b></r>", .{ .diagnostics = &d }));
    try std.testing.expectEqual(@as(usize, 2), d.line);
}

test "each union of a list tagged inside its element is read from its own element, wherever the tag is" {
    const Tagged = struct {
        fn By(comptime tag_name: []const u8, comptime member: []const u8) type {
            const X = if (std.mem.eql(u8, member, "@b")) struct { @"@b": u32 = 0 } else struct { b: u32 = 0 };
            return union(enum) {
                x: X,
                y: X,
                pub const strand = .{ .tag = tag_name };
            };
        }
    };
    const Attributes = Tagged.By("@kind", "@b");
    const Children = Tagged.By("kind", "b");
    var parsed = try xml.parse(struct { i: []const Attributes }, gpa, "<r><i b=\"1\" kind=\"x\"/><i b=\"2\" kind=\"y\"/><j/><i b=\"3\" kind=\"x\"/></r>", .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqualDeep(&[_]Attributes{ .{ .x = .{ .@"@b" = 1 } }, .{ .y = .{ .@"@b" = 2 } }, .{ .x = .{ .@"@b" = 3 } } }, parsed.value.i);
    // The items a root element holds, and the items of a list in a list.
    for ([_][]const u8{ "<r><i><b>1</b><kind>x</kind></i><i><b>2</b><kind>y</kind></i></r>", "<r>\n<i>\n<b>1</b><kind>x</kind></i>\n<i><b>2</b><kind>y</kind></i>\n</r>" }) |input| {
        var list = try xml.parse([]const Children, gpa, input, .{});
        defer list.deinit();
        try std.testing.expectEqualDeep(&[_]Children{ .{ .x = .{ .b = 1 } }, .{ .y = .{ .b = 2 } } }, list.value);
    }
    var nested = try xml.parse(struct { l: []const []const Children }, gpa, "<r><l><i><b>1</b><kind>x</kind></i></l><l><i><b>2</b><kind>y</kind></i><i><b>3</b><kind>y</kind></i></l></r>", .{});
    defer nested.deinit();
    try std.testing.expectEqual(@as(u32, 1), nested.value.l[0][0].x.b);
    try std.testing.expectEqual(@as(u32, 2), nested.value.l[1][0].y.b);
    try std.testing.expectEqual(@as(u32, 3), nested.value.l[1][1].y.b);
    // What is refused is placed at the item it is in.
    var d: core.Diagnostics = .{};
    try std.testing.expectError(error.UnexpectedType, xml.parse(struct { i: []const u32 }, gpa, "<r><i>1</i>\n<i>2</i>\n<i>x</i>\n</r>", .{ .diagnostics = &d }));
    try std.testing.expectEqual(@as(usize, 3), d.line);
}

test "a union's content that is a sequence is every element of its name, as a field's is" {
    const Point = struct { x: u8 };
    const Message = union(enum) {
        names: []const []const u8,
        points: []const Point,
        pair: [2]u8,
        one: Point,
        word: []const u8,
        none,
        pub const strand = .{ .tag = "t", .content = "c" };
    };
    const options: xml.WriteOptions = .{ .root = "r", .declaration = false };
    for ([_]Message{
        .{ .names = &.{ "a", "b" } },
        .{ .names = &.{"a"} },
        .{ .names = &.{} },
        .{ .points = &.{.{ .x = 1 }} },
        .{ .points = &.{ .{ .x = 1 }, .{ .x = 2 }, .{ .x = 3 } } },
        .{ .pair = .{ 4, 5 } },
        .{ .one = .{ .x = 6 } },
        .{ .word = "w" },
    }) |message| {
        const out = try written(message, options);
        defer gpa.free(out);
        var back = try xml.parse(Message, gpa, out, .{});
        defer back.deinit();
        try std.testing.expectEqualDeep(message, back.value);
    }
    const two = try written(Message{ .names = &.{ "a", "b" } }, options);
    defer gpa.free(two);
    try std.testing.expectEqualStrings("<r><t>names</t><c>a</c><c>b</c></r>", two);
    // Before the tag, and apart from one another.
    var apart = try xml.parse(struct { m: []const Message }, gpa, "<r><m><c>x</c><t>word</t></m><m><c>a</c><t>names</t><c>b</c></m></r>", .{});
    defer apart.deinit();
    try std.testing.expectEqualDeep(&[_]Message{ .{ .word = "x" }, .{ .names = &.{ "a", "b" } } }, apart.value.m);
    // One value given twice is still refused, where it came again.
    var d: core.Diagnostics = .{};
    try std.testing.expectError(error.DuplicateField, xml.parse(Message, gpa, "<r><t>word</t>\n<c>a</c>\n<c>b</c></r>", .{ .diagnostics = &d }));
    try std.testing.expectEqual(@as(usize, 3), d.line);
    try std.testing.expectError(error.MissingField, xml.parse(Message, gpa, "<r><t>word</t></r>", .{}));
    // What a codec of its own reads says whether it is a sequence.
    const Sum = struct {
        total: u32,
        pub fn strandDeserialize(access: anytype) @TypeOf(access.*).Error!@This() {
            var items = try access.begin(.sequence);
            defer items.abort();
            var total: u32 = 0;
            while (try items.hasNext()) total += try items.element(u32);
            try items.finish();
            return .{ .total = total };
        }
    };
    const One = struct {
        value: u32,
        pub fn strandDeserialize(access: anytype) @TypeOf(access.*).Error!@This() {
            return .{ .value = try access.read(u32) };
        }
    };
    const Coded = union(enum) {
        sum: Sum,
        one: One,
        pub const strand = .{ .tag = "t", .content = "c" };
    };
    for ([_][]const u8{ "<r><t>sum</t><c>1</c><c>2</c></r>", "<r><c>1</c><t>sum</t><c>2</c></r>" }) |input| {
        var coded = try xml.parse(Coded, gpa, input, .{});
        defer coded.deinit();
        try std.testing.expectEqual(@as(u32, 3), coded.value.sum.total);
    }
    var alone = try xml.parse(Coded, gpa, "<r><t>one</t><c>1</c></r>", .{});
    defer alone.deinit();
    try std.testing.expectEqual(@as(u32, 1), alone.value.one.value);
    try std.testing.expectError(error.DuplicateField, xml.parse(Coded, gpa, "<r><t>one</t><c>1</c><c>2</c></r>", .{}));
    // The content may be an attribute or the element's text.
    const Attribute = union(enum) {
        n: u8,
        pub const strand = .{ .tag = "@t", .content = "@c" };
    };
    var attribute = try xml.parse(Attribute, gpa, "<r t=\"n\" c=\"7\"/>", .{});
    defer attribute.deinit();
    try std.testing.expectEqual(@as(u8, 7), attribute.value.n);
    const Text = union(enum) {
        n: u8,
        pub const strand = .{ .tag = "@t", .content = "$text" };
    };
    var run = try xml.parse(struct { v: []const Text }, gpa, "<r><v t=\"n\">7</v><v t=\"n\">8</v></r>", .{});
    defer run.deinit();
    try std.testing.expectEqualDeep(&[_]Text{ .{ .n = 7 }, .{ .n = 8 } }, run.value.v);
}

test "white space alone in an element is its text to a type that has one, and nothing to a record that has none" {
    const List = struct { item: []const []const u8 = &.{}, @"@n": u8 = 7 };
    for ([_][]const u8{ "<list/>", "<list>\n</list>", "<list>\r\n\t </list>", "<list>\n<item>a</item>\n</list>" }, [_]usize{ 0, 0, 0, 1 }) |input, items| {
        var parsed = try xml.parse(List, gpa, input, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(items, parsed.value.item.len);
        try std.testing.expectEqual(@as(u8, 7), parsed.value.@"@n");
    }
    try std.testing.expectError(error.UnknownField, xml.parse(List, gpa, "<list>\nx</list>", .{}));
    var held = try xml.parse(struct { list: ?List = null }, gpa, "<r><list>\n</list></r>", .{});
    defer held.deinit();
    try std.testing.expectEqual(@as(usize, 0), held.value.list.?.item.len);
    // An element read as its children in order: the root, and a list in a list.
    for ([_][]const u8{ "<list/>", "<list>\n</list>", "<list>\n<item>\n</item>\n</list>", "<list>a</list>" }, [_]usize{ 0, 0, 1, 1 }) |input, items| {
        var parsed = try xml.parse([]const []const u8, gpa, input, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(items, parsed.value.len);
    }
    var inner = try xml.parse(struct { l: []const []const u8 = &.{}, m: []const []const u32 }, gpa, "<r><l>\n</l><m>\n</m><m>\n<n>1</n>\n</m></r>", .{});
    defer inner.deinit();
    try std.testing.expectEqualStrings("\n", inner.value.l[0]);
    try std.testing.expectEqual(@as(usize, 0), inner.value.m[0].len);
    try std.testing.expectEqualSlices(u32, &.{1}, inner.value.m[1]);
    // A union tagged inside its element, the tag first or not.
    const Tagged = union(enum) {
        list: List,
        none,
        pub const strand = .{ .tag = "@kind" };
    };
    for ([_][]const u8{ "<r kind=\"list\" n=\"1\">\n</r>", "<r n=\"1\" kind=\"list\">\n</r>" }) |input| {
        var parsed = try xml.parse(Tagged, gpa, input, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(@as(u8, 1), parsed.value.list.@"@n");
    }
    var none = try xml.parse(Tagged, gpa, "<r kind=\"none\">\n</r>", .{});
    defer none.deinit();
    try std.testing.expectEqual(.none, std.meta.activeTag(none.value));
    try std.testing.expectError(error.UnknownField, xml.parse(Tagged, gpa, "<r kind=\"none\">x</r>", .{}));
    // Text, a record's `$text` and an element's content keep it.
    var text = try xml.parse([]const u8, gpa, "<r>\n</r>", .{});
    defer text.deinit();
    try std.testing.expectEqualStrings("\n", text.value);
    var note = try xml.parse(struct { @"$text": []const u8 = "" }, gpa, "<r>\n</r>", .{});
    defer note.deinit();
    try std.testing.expectEqualStrings("\n", note.value.@"$text");
    var element = try xml.parse(xml.Element, gpa, "<r>\n</r>", .{});
    defer element.deinit();
    try std.testing.expectEqualStrings("\n", element.value.child("$text").?.text);
}

test "what XML cannot hold is refused when written" {
    const T = struct { a: []const u8 };
    var buffer: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try std.testing.expectError(error.UnsupportedValue, xml.write(&w, T{ .a = "\x00" }, .{ .root = "r" }));
    w = .fixed(&buffer);
    try std.testing.expectError(error.UnsupportedValue, xml.write(&w, T{ .a = "x" }, .{ .root = "1r" }));
    const S = struct { a: []const []const u8 };
    w = .fixed(&buffer);
    try xml.write(&w, S{ .a = &.{ "x", "<&>\r" } }, .{ .root = "r", .declaration = false });
    try std.testing.expectEqualStrings("<r><a>x</a><a>&lt;&amp;&gt;&#13;</a></r>", w.buffered());
    var back = try xml.parse(S, gpa, w.buffered(), .{});
    defer back.deinit();
    try std.testing.expectEqualStrings("<&>\r", back.value.a[1]);
}

test "a union at the root is one element: an arm that is a sequence is refused there and written in an element" {
    const Choice = union(enum) { list: []const []const u8, pair: [2]u8, one: u8 };
    const options: xml.WriteOptions = .{ .root = "r", .declaration = false };
    var buffer: [64]u8 = undefined;
    for ([_]Choice{ .{ .list = &.{} }, .{ .list = &.{"a"} }, .{ .list = &.{ "a", "b" } }, .{ .pair = .{ 1, 2 } } }) |choice| {
        var w: std.Io.Writer = .fixed(&buffer);
        try std.testing.expectError(error.UnsupportedValue, xml.write(&w, choice, options));
        try std.testing.expectEqualStrings("", w.buffered());
    }
    const one = try written(Choice{ .one = 1 }, options);
    defer gpa.free(one);
    try std.testing.expectEqualStrings("<one>1</one>", one);
    const held = try written(struct { c: Choice }{ .c = .{ .list = &.{ "a", "b" } } }, options);
    defer gpa.free(held);
    try std.testing.expectEqualStrings("<r><c><list>a</list><list>b</list></c></r>", held);
}

test "the namespaces a write is given are declared on the root, whatever it is written from" {
    const uri = "http://www.w3.org/2003/05/soap-envelope";
    const options: xml.WriteOptions = .{ .root = "s:r", .declaration = false, .namespaces = &.{ .{ .prefix = "s", .uri = uri }, .{ .uri = "u" } } };
    const declared = " xmlns:s=\"" ++ uri ++ "\" xmlns=\"u\"";
    const element: xml.Element = .{ .name = "s:Envelope", .content = &.{.{ .key = "s:Body", .value = .{ .text = "x" } }} };
    const envelope = try written(element, options);
    defer gpa.free(envelope);
    try std.testing.expectEqualStrings("<s:Envelope" ++ declared ++ "><s:Body>x</s:Body></s:Envelope>", envelope);
    var back = try xml.parse(xml.Element, gpa, envelope, .{});
    defer back.deinit();
    try std.testing.expectEqualStrings(uri, back.value.attribute("xmlns:s").?);
    const Shape = union(enum) { @"s:circle": struct { @"@r": u8 }, @"s:none", @"s:name": []const u8 };
    for ([_]Shape{ .{ .@"s:circle" = .{ .@"@r" = 2 } }, .@"s:none", .{ .@"s:name" = "n" } }, [_][]const u8{ "<s:circle" ++ declared ++ " r=\"2\"/>", "<s:none" ++ declared ++ "/>", "<s:name" ++ declared ++ ">n</s:name>" }) |shape, expected| {
        const out = try written(shape, options);
        defer gpa.free(out);
        try std.testing.expectEqualStrings(expected, out);
        var read = try xml.parse(Shape, gpa, out, .{});
        defer read.deinit();
        try std.testing.expectEqualDeep(shape, read.value);
    }
    // An arm that holds nothing may declare namespaces, and has no attribute of its own.
    const Bare = union(enum) { none, some: u8 };
    var bare = try xml.parse(Bare, gpa, "<none xmlns=\"u\" xmlns:s=\"v\"/>", .{});
    defer bare.deinit();
    try std.testing.expectEqual(@as(Bare, .none), bare.value);
    for ([_][]const u8{ "<none a=\"1\"/>", "<none xmlns=\"u\" a=\"1\"/>", "<none xmlns=\"u\">x</none>" }) |held| {
        try std.testing.expectError(error.UnexpectedType, xml.parse(Bare, gpa, held, .{}));
    }
    const record = try written(struct { @"@a": u8 }{ .@"@a" = 1 }, options);
    defer gpa.free(record);
    try std.testing.expectEqualStrings("<s:r" ++ declared ++ " a=\"1\"/>", record);
    // One the value declares too would be an attribute given twice.
    var buffer: [256]u8 = undefined;
    for ([_][]const u8{ "@xmlns:s", "@xmlns" }) |key| {
        var output: std.Io.Writer = .fixed(&buffer);
        const twice: xml.Element = .{ .name = "s:a", .content = &.{.{ .key = key, .value = .{ .text = "v" } }} };
        try std.testing.expectError(error.DuplicateField, xml.write(&output, twice, options));
    }
    // A child, or another prefix, may declare its own.
    const inner = try written(xml.Element{ .name = "a", .content = &.{
        .{ .key = "@xmlns:t", .value = .{ .text = "v" } },
        .{ .key = "b", .value = .{ .content = &.{.{ .key = "@xmlns:s", .value = .{ .text = "w" } }} } },
    } }, options);
    defer gpa.free(inner);
    try std.testing.expectEqualStrings("<a" ++ declared ++ " xmlns:t=\"v\"><b xmlns:s=\"w\"/></a>", inner);
}

test "indented, an element that holds text keeps its children on its line, those before the text too" {
    const options: xml.WriteOptions = .{ .root = "p", .declaration = false, .whitespace = .indent_2 };
    const mixed = "<p><b>Note:</b> read this</p>";
    var parsed = try xml.parse(xml.Element, gpa, mixed, .{});
    defer parsed.deinit();
    const again = try written(parsed.value, options);
    defer gpa.free(again);
    try std.testing.expectEqualStrings(mixed, again);
    // A record says by its type whether it has text, and one left out is none.
    const P = struct { b: []const u8, @"$text": ?[]const u8 = null };
    const Nested = struct { p: []const P };
    const nested = try written(Nested{ .p = &.{ .{ .b = "x", .@"$text" = "y" }, .{ .b = "z" } } }, options);
    defer gpa.free(nested);
    try std.testing.expectEqualStrings("<p>\n  <p><b>x</b>y</p>\n  <p>\n    <b>z</b>\n  </p>\n</p>", nested);
    // A union tagged inside its element, its tag, its content or a member the text.
    const Tagged = union(enum) {
        note: struct { b: u8, @"$text": []const u8 },
        plain: struct { b: u8 },
        pub const strand = .{ .tag = "kind" };
    };
    for ([_]Tagged{ .{ .note = .{ .b = 1, .@"$text" = "t" } }, .{ .plain = .{ .b = 1 } } }, [_][]const u8{ "<p><kind>note</kind><b>1</b>t</p>", "<p>\n  <kind>plain</kind>\n  <b>1</b>\n</p>" }) |value, expected| {
        const out = try written(value, options);
        defer gpa.free(out);
        try std.testing.expectEqualStrings(expected, out);
    }
    // A key its own type spells may be the text.
    const spelled = try written(fixtures.stackKeyed("")[0], options);
    defer gpa.free(spelled);
    try std.testing.expectEqualStrings("<p><a>1</a><b>2</b></p>", spelled);
}

test "UTF-16 by its byte-order mark" {
    const text = "<a>\u{e9}</a>";
    var units: [64]u8 = undefined;
    units[0] = 0xFF;
    units[1] = 0xFE;
    var n: usize = 2;
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    while (it.nextCodepoint()) |cp| {
        std.mem.writeInt(u16, units[n..][0..2], @intCast(cp), .little);
        n += 2;
    }
    var parsed = try xml.parse([]const u8, gpa, units[0..n], .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("\u{e9}", parsed.value);
}

/// `text` in UTF-16 with its byte-order mark.
fn utf16(text: []const u8, endian: std.lang.Endian) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try out.writer.writeInt(u16, 0xFEFF, endian);
    const units = try std.unicode.utf8ToUtf16LeAlloc(gpa, text);
    defer gpa.free(units);
    for (units) |unit| try out.writer.writeInt(u16, std.mem.littleToNative(u16, unit), endian);
    return out.toOwnedSlice();
}

test "what is refused is placed in the input as it was given, its byte-order mark and encoding included" {
    const Row = struct { a: []const u8 = "", n: []const u8 = "", x: u8 = 0 };
    const Case = struct { text: []const u8, at: []const u8, err: anyerror };
    for ([_]Case{
        .{ .text = "<r>\n<a>1</b></r>", .at = "</b>", .err = error.SyntaxError },
        // Characters of one byte to four before it, one of them a line feed's
        // byte in each half of its unit.
        .{ .text = "<r>\n<a>\u{e9}\u{20ac}\u{1f600}\u{0a0a}</a>\n\n<n>\u{0a0a}</n> <x>y</x></r>", .at = "x>y", .err = error.UnexpectedType },
        .{ .text = "<r><x>y</x></r>", .at = "x>y", .err = error.UnexpectedType },
    }) |case| {
        const at = std.mem.find(u8, case.text, case.at).?;
        const line_start = if (std.mem.findScalarLast(u8, case.text[0..at], '\n')) |newline| newline + 1 else 0;
        const line = std.mem.countScalar(u8, case.text[0..line_start], '\n') + 1;
        var d: core.Diagnostics = .{};
        try std.testing.expectError(case.err, xml.parse(Row, gpa, case.text, .{ .diagnostics = &d }));
        try std.testing.expectEqual(at, d.offset);
        try std.testing.expectEqual(line, d.line);
        try std.testing.expectEqual(at - line_start + 1, d.column);

        const marked = try std.mem.concat(gpa, u8, &.{ "\xEF\xBB\xBF", case.text });
        defer gpa.free(marked);
        try std.testing.expectError(case.err, xml.parse(Row, gpa, marked, .{ .diagnostics = &d }));
        try std.testing.expectEqual(at + 3, d.offset);
        try std.testing.expectEqual(line, d.line);
        // The mark is on the first line.
        try std.testing.expectEqual(at - line_start + 1 + @as(usize, if (line == 1) 3 else 0), d.column);

        for ([_]std.lang.Endian{ .little, .big }) |endian| {
            const wide = try utf16(case.text, endian);
            defer gpa.free(wide);
            const before = try utf16(case.text[0..at], endian);
            defer gpa.free(before);
            const lines = try utf16(case.text[0..line_start], endian);
            defer gpa.free(lines);
            try std.testing.expectError(case.err, xml.parse(Row, gpa, wide, .{ .diagnostics = &d }));
            try std.testing.expectEqual(before.len, d.offset);
            try std.testing.expectEqual(line, d.line);
            try std.testing.expectEqual(before.len - (if (line == 1) 0 else lines.len) + 1, d.column);
        }
    }
}

test "UTF-16 that is no text is refused where it stops being it" {
    const Case = struct { units: []const u16, tail: []const u8 = "", at: usize };
    for ([_]Case{
        // Half of a pair: a first alone, at the end, and a second alone.
        .{ .units = &.{ '<', 'a', '>', 0xD83D, '<', '/', 'a', '>' }, .at = 8 },
        .{ .units = &.{ '<', 'a', '>', 0xD83D, 0xDE00, 0xD83D }, .at = 12 },
        .{ .units = &.{ '<', 'a', '>', 0xDE00, '<', '/', 'a', '>' }, .at = 8 },
        // Half of a unit.
        .{ .units = &.{ '<', 'a', '/', '>' }, .tail = " ", .at = 10 },
    }) |case| for ([_]std.lang.Endian{ .little, .big }) |endian| {
        var input: std.Io.Writer.Allocating = .init(gpa);
        defer input.deinit();
        try input.writer.writeInt(u16, 0xFEFF, endian);
        for (case.units) |unit| try input.writer.writeInt(u16, unit, endian);
        try input.writer.writeAll(case.tail);
        var d: core.Diagnostics = .{};
        try std.testing.expectError(error.InvalidUtf8, xml.parse(xml.Element, gpa, input.written(), .{ .diagnostics = &d }));
        try std.testing.expectEqual(case.at, d.offset);
        try std.testing.expectEqual(@as(usize, 1), d.line);
        try std.testing.expectEqual(case.at + 1, d.column);
    };
}

fn sweep(a: std.mem.Allocator) !void {
    const input = "<!DOCTYPE r [<!ENTITY e \"&#x41;<b>x</b>\">]><r k=\"v&amp;\">t&e;<c><d/></c>&lt;</r>";
    var parsed = try xml.parseOwned(xml.Element, a, input, .{});
    defer parsed.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    // The writer's own allocation failing is its write failing.
    xml.write(&out.writer, parsed.value, .{ .root = "r" }) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err;
}

test "every allocation failure while reading and writing is an error, never a leak" {
    try std.testing.checkAllAllocationFailures(gpa, sweep, .{});
}

const names = [_][]const u8{ "a", "b", "item", "x-y", "_z.1", "\u{e9}t\u{e9}", "p:q" };
/// Text XML can hold, never blank, so that it is content wherever it stands.
fn content(case: *shakedown.Case) error{OutOfMemory}![]const u8 {
    const raw = try gen.string(case.source, case.gpa, .{ .max_len = 12 });
    var out: std.ArrayList(u8) = .empty;
    try out.append(case.gpa, 't');
    var pieces = std.unicode.Utf8View.initUnchecked(raw).iterator();
    while (pieces.nextCodepointSlice()) |piece| {
        const keep = if (piece.len == 1) (piece[0] >= 0x20 or piece[0] == '\t' or piece[0] == '\n' or piece[0] == '\r') else !std.mem.eql(u8, piece, "\u{FFFE}") and !std.mem.eql(u8, piece, "\u{FFFF}");
        try out.appendSlice(case.gpa, if (keep) piece else "x");
    }
    return out.toOwnedSlice(case.gpa);
}
/// A generated element's content: attributes of distinct names, then text
/// runs and child elements, never two runs side by side (a reader joins
/// them). A child of text alone is that text.
fn entries(case: *shakedown.Case, depth: u8) error{OutOfMemory}![]const xml.Entry {
    const s = case.source;
    const a = case.gpa;
    var list: std.ArrayList(xml.Entry) = .empty;
    var used: [names.len]bool = @splat(false);
    for (0..gen.intRange(s, usize, 0, 3)) |_| {
        const k = gen.intRange(s, usize, 0, names.len - 2);
        if (used[k]) continue;
        used[k] = true;
        try list.append(a, .{ .key = try std.mem.concat(a, u8, &.{ "@", names[k] }), .value = .{ .text = try content(case) } });
    }
    var last_text = false;
    for (0..gen.intRange(s, usize, 0, if (depth == 0) 1 else 4)) |_| {
        if (!last_text and gen.boolean(s)) {
            try list.append(a, .{ .key = "$text", .value = .{ .text = try content(case) } });
            last_text = true;
            continue;
        }
        last_text = false;
        const name = gen.oneOf(s, []const u8, names[0 .. names.len - 1]);
        const inner = if (depth == 0) &.{} else try entries(case, depth - 1);
        const holds_more = for (inner) |e| {
            if (!std.mem.eql(u8, e.key, "$text")) break true;
        } else false;
        if (holds_more) {
            try list.append(a, .{ .key = name, .value = .{ .content = inner } });
        } else {
            try list.append(a, .{ .key = name, .value = .{ .text = if (inner.len == 1) inner[0].value.text else "" } });
        }
    }
    return list.toOwnedSlice(a);
}

fn roundTrip(_: void, case: *shakedown.Case) anyerror!void {
    const element: xml.Element = .{ .name = gen.oneOf(case.source, []const u8, names[0 .. names.len - 1]), .content = try entries(case, 3) };
    var out: std.Io.Writer.Allocating = .init(case.gpa);
    try xml.write(&out.writer, element, .{ .root = "ignored" });
    case.note("xml: {s}", .{out.written()});
    var parsed = try xml.parse(xml.Element, case.gpa, out.written(), .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.eql(element));
    // Cut anywhere, it is refused or read as some document, never a crash;
    // a document read is written and read back as itself.
    for (0..out.written().len) |end| {
        var cut = xml.parse(xml.Element, case.gpa, out.written()[0..end], .{}) catch continue;
        defer cut.deinit();
        try rewritten(case, cut.value);
    }
}
fn rewritten(case: *shakedown.Case, element: xml.Element) !void {
    for ([_]xml.Whitespace{ .minified, .indent_2 }) |whitespace| {
        var again: std.Io.Writer.Allocating = .init(case.gpa);
        defer again.deinit();
        try xml.write(&again.writer, element, .{ .root = "ignored", .whitespace = whitespace });
        var back = try xml.parse(xml.Element, case.gpa, again.written(), .{});
        defer back.deinit();
        try std.testing.expect(back.value.eql(element));
    }
}

test "fuzz: generated documents read back as they were, truncated anywhere" {
    try shakedown.check(gpa, {}, roundTrip, .{ .cases = 400 });
}

const examples = [_][]const u8{
    "<?xml version=\"1.0\"?><a x='1'>t<b/><![CDATA[<c>]]><!--n--><?p d?></a>",
    "<!DOCTYPE d [<!ENTITY e \"v&#65;\"><!ATTLIST d k CDATA 'z'>]><d k=\"&e;\">&e;&amp;</d>",
    "<p:r xmlns:p=\"u\" p:a=\"1\"><p:s>\r\n x </p:s></p:r>",
    "<l><i>1</i><i>2</i><j>3</j><i>4</i></l>",
};
fn anyBytes(_: void, case: *shakedown.Case) anyerror!void {
    var buffer: [160]u8 = undefined;
    const input = gen.mutated(case.source, &buffer, &examples);
    case.note("input: {s}", .{input});
    // The scanner reads any bytes to an end or a refusal.
    var scanner: xml.Scanner = undefined;
    scanner.init(case.gpa, input, .{ .limits = .{ .work = 1 << 16 } });
    defer scanner.deinit();
    const scanned = while (true) {
        const token = scanner.next() catch break false;
        if (token == null) break true;
    };
    const options: xml.ParseOptions = .{ .limits = .{ .work = 1 << 16, .depth = 32, .items = 1 << 12 } };
    var parsed = xml.parse(xml.Element, case.gpa, input, options) catch |err| {
        // Refused borrowed, refused owned and on an arena, alike.
        try std.testing.expectError(err, xml.parseOwned(xml.Element, case.gpa, input, options));
        return;
    };
    defer parsed.deinit();
    // A document read is one the scanner reads whole.
    try std.testing.expect(scanned);
    var owned = try xml.parseOwned(xml.Element, case.gpa, input, options);
    defer owned.deinit();
    var arena: std.heap.ArenaAllocator = .init(case.gpa);
    defer arena.deinit();
    const leaky = try xml.parseLeaky(xml.Element, arena.allocator(), input, options);
    try std.testing.expect(parsed.value.eql(owned.value));
    try std.testing.expect(parsed.value.eql(leaky));
    try rewritten(case, parsed.value);
}

test "fuzz: any bytes are a document or refused, and a document read is written and read back as itself" {
    try shakedown.check(gpa, {}, anyBytes, .{ .cases = 3000 });
}

fn typedRoundTrip(_: void, case: *shakedown.Case) anyerror!void {
    const s = case.source;
    const a = case.gpa;
    const items = try a.alloc(Item, gen.intRange(s, usize, 0, 4));
    for (items) |*it| it.* = .{ .@"@id" = gen.int(s, u32), .title = try content(case), .link = .{ .@"@href" = try content(case), .@"@rel" = try content(case) } };
    const feed: Feed = .{ .@"@version" = try content(case), .title = try content(case), .item = items, .note = if (gen.boolean(s)) try content(case) else null };
    const out = try written(feed, .{ .root = "feed", .whitespace = gen.oneOf(s, xml.Whitespace, &.{ .minified, .indent_2 }) });
    defer gpa.free(out);
    case.note("xml: {s}", .{out});
    var back = try xml.parse(Feed, a, out, .{});
    defer back.deinit();
    try std.testing.expectEqualDeep(feed, back.value);
}

test "fuzz: generated typed values read back as they were, minified and indented" {
    try shakedown.check(gpa, {}, typedRoundTrip, .{ .cases = 400 });
}

test "the scanner reads elements past 4 GiB of its input" {
    if (@bitSizeOf(usize) < 64) return error.SkipZigTest;
    const text = "<a><b/></a>";
    const at: usize = std.math.maxInt(u32);
    // Pages mapped and never touched but the last; a system that promises no
    // such map has nothing to read here.
    const alignment: std.mem.Alignment = .@"1";
    const pages = std.heap.page_allocator.rawAlloc(at + text.len, alignment, @returnAddress()) orelse return error.SkipZigTest;
    const input = pages[0 .. at + text.len];
    defer std.heap.page_allocator.rawFree(input, alignment, @returnAddress());
    @memcpy(input[at..], text);
    var scanner: xml.Scanner = undefined;
    scanner.init(gpa, input, .{});
    defer scanner.deinit();
    scanner.at = at;
    try std.testing.expectEqualStrings("a", (try scanner.next()).?.start.name);
    try std.testing.expectEqualStrings("b", (try scanner.next()).?.start.name);
    try std.testing.expectEqualStrings("b", (try scanner.next()).?.end);
    try std.testing.expectEqualStrings("a", (try scanner.next()).?.end);
    try std.testing.expectEqual(null, try scanner.next());
}

test "limits at their edges" {
    const depth = "<a><a><a></a></a></a>";
    // The scanner holds a document's nesting to the depth too.
    var scanner: xml.Scanner = undefined;
    scanner.init(gpa, depth, .{ .limits = .{ .depth = 2 } });
    defer scanner.deinit();
    _ = try scanner.next();
    _ = try scanner.next();
    try std.testing.expectError(error.DepthLimit, scanner.next());
    var ok = try xml.parse(xml.Element, gpa, depth, .{ .limits = .{ .depth = 16 } });
    ok.deinit();
    try std.testing.expectError(error.DepthLimit, xml.parse(xml.Element, gpa, depth, .{ .limits = .{ .depth = 2 } }));
    try std.testing.expectError(error.InputLimit, xml.parse(xml.Element, gpa, depth, .{ .limits = .{ .input_bytes = .literal("20B") } }));
    try std.testing.expectError(error.LengthLimit, xml.parse([]const u8, gpa, "<a>abcdef</a>", .{ .limits = .{ .string_bytes = .literal("5B") } }));
    var five = try xml.parse([]const u8, gpa, "<a>abcde</a>", .{ .limits = .{ .string_bytes = .literal("5B") } });
    five.deinit();
}

test "a map's keys spelled on their serializer's stack are held past the call that spelled them" {
    const maps = fixtures.stackKeyed("@");
    var buffer: [64]u8 = undefined;
    var output = std.Io.Writer.fixed(&buffer);
    try xml.write(&output, maps[0], .{ .root = "r" });
    try std.testing.expectEqualStrings("<?xml version=\"1.0\" encoding=\"UTF-8\"?><r a=\"1\" b=\"2\"/>", output.buffered());
    output = std.Io.Writer.fixed(&buffer);
    try std.testing.expectError(error.DuplicateField, xml.write(&output, maps[1], .{ .root = "r" }));
}

fn attributeSweep(a: std.mem.Allocator, attributes: []const core.Pair([]const u8, u8)) !void {
    var buffer: [4096]u8 = undefined;
    var output = std.Io.Writer.fixed(&buffer);
    try xml.write(&output, core.Pairs([]const u8, u8){ .items = attributes }, .{ .root = "r", .gpa = a });
}
test "an element's first 128 attribute names are held inline, past which a write needs an allocator, which is given it all back" {
    const Attributes = core.Pairs([]const u8, u8);
    var keys: [129][5]u8 = undefined;
    var pairs: [129]core.Pair([]const u8, u8) = undefined;
    for (&keys, &pairs, 0..) |*name, *pair, i| {
        _ = try std.mem.print(name, "@a{d:0>3}", .{i});
        pair.* = .{ .key = name, .value = 0 };
    }
    var sink: std.Io.Writer.Discarding = .init(&.{});
    try xml.write(&sink.writer, Attributes{ .items = pairs[0..128] }, .{ .root = "r" });
    try std.testing.expectError(error.OutOfMemory, xml.write(&sink.writer, Attributes{ .items = &pairs }, .{ .root = "r" }));
    try std.testing.checkAllAllocationFailures(gpa, attributeSweep, .{@as([]const core.Pair([]const u8, u8), &pairs)});
}

test "a child element's name spelled on its key's stack is held while its element is written" {
    const maps = fixtures.stackKeyed("");
    var buffer: [64]u8 = undefined;
    var output = std.Io.Writer.fixed(&buffer);
    try xml.write(&output, maps[0], .{ .root = "r" });
    try std.testing.expectEqualStrings("<?xml version=\"1.0\" encoding=\"UTF-8\"?><r><a>1</a><b>2</b></r>", output.buffered());
    output = std.Io.Writer.fixed(&buffer);
    try xml.write(&output, maps[1], .{ .root = "r" });
    try std.testing.expectEqualStrings("<?xml version=\"1.0\" encoding=\"UTF-8\"?><r><a>1</a><a>2</a></r>", output.buffered());
}

test "entities are told apart in work charged, whatever their hashes" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const texts = try fixtures.collidingTexts(arena.allocator(), "", 200);
    var input: std.Io.Writer.Allocating = .init(gpa);
    defer input.deinit();
    try input.writer.writeAll("<!DOCTYPE r [");
    for (texts) |text| try input.writer.print("<!ENTITY {s} 'x'>", .{text});
    try input.writer.print("]><r>&{s};</r>", .{texts[199]});
    try std.testing.expectError(error.WorkLimit, xml.parse([]const u8, gpa, input.written(), .{ .limits = .{ .work = 1 << 20 } }));
    var parsed = try xml.parse([]const u8, gpa, input.written(), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("x", parsed.value);
}

test "written text is looked at a run at a time, and one character at a time only where a run stops" {
    const letters: [4096]u8 = @splat('a');
    const Note = struct { @"@at": []const u8 = "", @"$text": []const u8 = "" };
    const Case = struct { value: Note, want: []const u8, singly: usize };
    inline for ([_]Case{
        // A line break and a tab are text as they are.
        .{ .value = .{ .@"$text" = "one\n\ttwo\n" ++ letters }, .want = "<n at=\"\">one\n\ttwo\n" ++ letters ++ "</n>", .singly = 0 },
        .{ .value = .{ .@"$text" = letters ++ "&" ++ letters ++ "\r<\u{e9}>" ++ letters }, .want = "<n at=\"\">" ++ letters ++ "&amp;" ++ letters ++ "&#13;&lt;\u{e9}&gt;" ++ letters ++ "</n>", .singly = 5 },
        // In an attribute they are not, as a reader makes them spaces.
        .{ .value = .{ .@"@at" = letters ++ "\"\t\n" ++ letters }, .want = "<n at=\"" ++ letters ++ "&quot;&#9;&#10;" ++ letters ++ "\"></n>", .singly = 3 },
    }) |case| {
        var counts: work.Counts = .{};
        work.observe(&counts);
        defer work.observe(null);
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try xml.write(&out.writer, case.value, .{ .root = "n", .declaration = false });
        try std.testing.expectEqualStrings(case.want, out.written());
        try std.testing.expectEqual(case.singly, counts.scalar_string_bytes);
    }
}

test "a character XML cannot hold is refused wherever it is in a run, and bytes that are not UTF-8 before it" {
    var text: [40]u8 = undefined;
    for ([_]usize{ 0, 1, 15, 16, 17, 38 }) |at| {
        text = @splat('a');
        text[at] = 0x01;
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        const note: struct { t: []const u8 } = .{ .t = &text };
        try std.testing.expectError(error.UnsupportedValue, xml.write(&out.writer, note, .{ .root = "n" }));
        text[39] = 0xff;
        try std.testing.expectError(error.InvalidUtf8, xml.write(&out.writer, note, .{ .root = "n" }));
        text[at] = 0xc3;
        text[39] = 'a';
        try std.testing.expectError(error.InvalidUtf8, xml.write(&out.writer, note, .{ .root = "n" }));
    }
}

test "a start tag's attributes are walked once more where it declares a namespace, and no other's are" {
    const elements = 1000;
    var input: std.Io.Writer.Allocating = .init(gpa);
    defer input.deinit();
    try input.writer.writeAll("<r xmlns:p=\"u\">");
    for (0..elements) |i| try input.writer.print("<p:e a=\"{d}\" b=\"x y\" c=\"\" d=\"&amp;\" e=\"1\t2\"/>", .{i});
    try input.writer.writeAll("</r>");
    var counts: work.Counts = .{};
    work.observe(&counts);
    defer work.observe(null);
    var parsed = try xml.parse(xml.Element, gpa, input.written(), .{});
    defer parsed.deinit();
    // Five attributes and the end of them; the root's one, and its end, twice.
    try std.testing.expectEqual(6 * elements + 2 * 2, counts.attribute_steps);
    // Without namespaces a declaration is an attribute like any other.
    counts = .{};
    var lenient = try xml.parse(xml.Element, gpa, input.written(), .{ .namespaces = false });
    defer lenient.deinit();
    try std.testing.expectEqual(6 * elements + 2, counts.attribute_steps);
}

test "an attribute's value is normalized whatever the others of its tag hold" {
    const Tag = struct { @"@a": []const u8, @"@b": []const u8, @"@c": []const u8 = "" };
    var parsed = try xml.parse(Tag, gpa, "<t a=\"1\r\n2\t3\" b=\"plain\" c=\"&lt;&#65;\"/>", .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("1 2 3", parsed.value.@"@a");
    try std.testing.expectEqualStrings("plain", parsed.value.@"@b");
    try std.testing.expectEqualStrings("<A", parsed.value.@"@c");
    // From an entity's text, where another element's flags are not this one's.
    var nested = try xml.parse(struct { t: Tag }, gpa, "<!DOCTYPE r [<!ENTITY e \"<t a='x' b='1&#38;#9;2'/>\">]><r>&e;</r>", .{});
    defer nested.deinit();
    try std.testing.expectEqualStrings("x", nested.value.t.@"@a");
    try std.testing.expectEqualStrings("1\t2", nested.value.t.@"@b");
}
