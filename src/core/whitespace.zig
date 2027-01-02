//! What a line of indented output begins with.

/// How written output is laid out: on one line, or a member or an item to a line, indented
/// by so many spaces, or a tab, for each level it is in.
pub const Whitespace = enum {
    minified,
    indent_1,
    indent_2,
    indent_3,
    indent_4,
    indent_8,
    indent_tab,

    /// What a line is indented by for each level it is in: nothing where there are no lines.
    pub fn unit(whitespace: Whitespace) []const u8 {
        return switch (whitespace) {
            .minified => "",
            .indent_1 => " ",
            .indent_2 => "  ",
            .indent_3 => "   ",
            .indent_4 => "    ",
            .indent_8 => "        ",
            .indent_tab => "\t",
        };
    }
};
