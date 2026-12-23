//! Internal work counts, which tests read to hold the hot paths to the work
//! they claim. The observer belongs to the test that installs it, and each
//! thread has its own. Outside test builds the calls compile to nothing; a
//! consumer's own test build pays one thread-local load per call.
const builtin = @import("builtin");

pub const Counts = struct {
    scan_bytes: usize = 0,
    parses: usize = 0,
    lane_searches: usize = 0,
    scalar_string_bytes: usize = 0,
    regions: usize = 0,
    /// A YAML scalar's value, or a ZON string's with escapes, put together:
    /// the pieces it was given in.
    scalar_pieces: usize = 0,
    /// Strings asked, as they are written, whether YAML has them plain.
    plain_checks: usize = 0,
    /// Steps along an XML start tag's attributes, after they were checked.
    attribute_steps: usize = 0,
    /// Bytes of a file read backwards looked at for the start of their line,
    /// or moved to make room before them.
    tail_bytes: usize = 0,
    /// Keys a TOML document's tables were asked for, each hashed.
    key_hashes: usize = 0,
    /// Reads of a JSONC document, or of a container in it, by its editor.
    edit_reads: usize = 0,
    /// Decimal spellings turned into floats.
    float_conversions: usize = 0,
};

threadlocal var observer: ?*Counts = null;

pub fn observe(counts: ?*Counts) void {
    if (builtin.is_test) observer = counts;
}

pub inline fn scan(bytes: usize) void {
    if (builtin.is_test) if (observer) |counts| {
        counts.scan_bytes += bytes;
    };
}

pub inline fn parse() void {
    if (builtin.is_test) if (observer) |counts| {
        counts.parses += 1;
    };
}

/// `n` regions of address space reserved, each a mapping made and unmade.
pub inline fn regions(n: usize) void {
    if (builtin.is_test) if (observer) |counts| {
        counts.regions += n;
    };
}

pub inline fn scalarPiece() void {
    if (builtin.is_test) if (observer) |counts| {
        counts.scalar_pieces += 1;
    };
}

/// Nothing where the answer is known when it is compiled.
pub inline fn plainCheck() void {
    if (builtin.is_test and !@inComptime()) if (observer) |counts| {
        counts.plain_checks += 1;
    };
}

pub inline fn attributeStep() void {
    if (builtin.is_test) if (observer) |counts| {
        counts.attribute_steps += 1;
    };
}

pub inline fn tail(bytes: usize) void {
    if (builtin.is_test and !@inComptime()) if (observer) |counts| {
        counts.tail_bytes += bytes;
    };
}

pub inline fn keyHash() void {
    if (builtin.is_test) if (observer) |counts| {
        counts.key_hashes += 1;
    };
}

pub inline fn editRead() void {
    if (builtin.is_test) if (observer) |counts| {
        counts.edit_reads += 1;
    };
}

pub inline fn floatConversion() void {
    if (builtin.is_test and !@inComptime()) if (observer) |counts| {
        counts.float_conversions += 1;
    };
}

// Finding a lane is separate from asking whether a vector has any hits.
pub inline fn laneSearch() void {
    if (builtin.is_test) if (observer) |counts| {
        counts.lane_searches += 1;
    };
}

// String bytes checked individually rather than in a vector.
pub inline fn scalarString(bytes: usize) void {
    if (builtin.is_test) if (observer) |counts| {
        counts.scalar_string_bytes += bytes;
    };
}
