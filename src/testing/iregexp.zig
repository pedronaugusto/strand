//! What the JSONPath suite writes in `match` and `search`, matched by going
//! back: alternatives, a class, a category, a dot, an escape, and `*`, `+`
//! and `?` after one of them. A test's stand-in for a regular expression engine, and
//! none itself.
const std = @import("std");
const utf8 = @import("xenoglyph").utf8;

/// `json.path.Matcher.matches`.
pub fn matches(_: ?*anyopaque, pattern: []const u8, text: []const u8, whole: bool) error{OutOfMemory}!bool {
    var from: usize = 0;
    while (true) {
        var branches = std.mem.splitScalar(u8, pattern, '|');
        while (branches.next()) |branch| if (here(branch, text[from..], whole)) return true;
        if (whole or from >= text.len) return false;
        from += utf8.decode(text[from..]).len;
    }
}

/// Whether `pattern` is at the start of `text`, or all of it where `whole`.
fn here(pattern: []const u8, text: []const u8, whole: bool) bool {
    if (pattern.len == 0) return !whole or text.len == 0;
    const len = atom(pattern) orelse return false;
    const more = pattern[len..];
    const repeated = more.len != 0 and (more[0] == '*' or more[0] == '+' or more[0] == '?');
    const after = more[@intFromBool(repeated)..];
    if (repeated and more[0] != '+' and here(after, text, whole)) return true;
    var at: usize = 0;
    while (at < text.len) {
        const next = utf8.decode(text[at..]);
        if (!one(pattern[0..len], next.code_point)) return false;
        at += next.len;
        if (here(after, text[at..], whole)) return true;
        if (!repeated or more[0] == '?') return false;
    }
    return false;
}

/// The length of the first thing in `pattern`, or null where it is none.
fn atom(pattern: []const u8) ?usize {
    switch (pattern[0]) {
        '\\' => return if (pattern.len < 2) null else if (pattern[1] == 'p' or pattern[1] == 'P') (std.mem.findScalar(u8, pattern, '}') orelse return null) + 1 else 2,
        '[' => {
            var at: usize = 1;
            while (at < pattern.len) : (at += 1) switch (pattern[at]) {
                '\\' => at += 1,
                ']' => return at + 1,
                else => {},
            };
            return null;
        },
        else => return std.unicode.utf8ByteSequenceLength(pattern[0]) catch null,
    }
}

fn one(pattern: []const u8, scalar: u21) bool {
    switch (pattern[0]) {
        '.' => return scalar != '\n' and scalar != '\r',
        '\\' => switch (pattern[1]) {
            // `Lu` is the suite's one category, of Latin's and Cyrillic's letters.
            'p' => return (scalar >= 'A' and scalar <= 'Z') or (scalar >= 0x410 and scalar <= 0x42f),
            'P' => return !one("\\p{Lu}", scalar),
            else => |c| return scalar == plain(c),
        },
        '[' => {
            var at: usize = 1;
            while (pattern[at] != ']') {
                const escaped = pattern[at] == '\\';
                const low = if (escaped) plain(pattern[at + 1]) else pattern[at];
                at += if (escaped) 2 else 1;
                if (pattern[at] == '-' and pattern[at + 1] != ']') {
                    if (scalar >= low and scalar <= pattern[at + 1]) return true;
                    at += 2;
                } else if (scalar == low) return true;
            }
            return false;
        },
        else => return scalar == utf8.decode(pattern).code_point,
    }
}

fn plain(c: u8) u8 {
    return switch (c) {
        'n' => '\n',
        'r' => '\r',
        't' => '\t',
        else => c,
    };
}
