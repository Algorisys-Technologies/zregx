//! Fully compiled DFAs: built ahead of time, searched without a cache.
//!
//! A full DFA is built once by determinizing the Thompson NFA (every state,
//! eagerly) and optionally minimizing it. Searching then costs one table
//! lookup per byte and needs no mutable scratch at all, so a DFA can be
//! shared freely, serialized to bytes, loaded back without copying, and
//! embedded into a program at compile time.
//!
//! The price is build time and memory: determinization can blow up
//! exponentially, so it is bounded by `Config.determinize_size_limit` and
//! `Config.dfa_size_limit`. Use full DFAs for small or fixed patterns; the
//! lazy DFA is the better general-purpose engine.
//!
//! Layout follows `regex-automata::dfa` (MIT/Apache-2.0):
//!
//! - State IDs are premultiplied by the stride (dense) or are byte offsets
//!   (sparse), so a transition is a single indexed load.
//! - States are shuffled so that the dead state is 0, the quit state is
//!   next, then all match states. One compare against `max_special` tells
//!   the search loop whether anything interesting happened.
//! - Match states are delayed by one byte, as in the lazy DFA, so `$` and
//!   `\b` can see the next byte; each state has an end-of-input transition.
//! - A pattern with a Unicode word boundary makes every non-ASCII byte a
//!   quit byte: searches that see one return `error.Quit` and the caller
//!   falls back to another engine. (Rust refuses to build such a DFA unless
//!   asked; we always build it, as `lazy.zig` does.)

const std = @import("std");
const core = @import("../../core.zig");
const utf8 = @import("../../util/utf8.zig");

pub const determinize = @import("determinize.zig");
pub const minimize = @import("minimize.zig");
pub const dense = @import("dense.zig");
pub const sparse = @import("sparse.zig");
pub const search = @import("search.zig");
pub const regex = @import("regex.zig");
pub const ct = @import("comptime.zig");

pub const DenseDFA = dense.DenseDFA;
pub const SparseDFA = sparse.SparseDFA;
pub const Regex = regex.Regex;
pub const DenseRegex = regex.DenseRegex;
pub const SparseRegex = regex.SparseRegex;
pub const ComptimeRegex = ct.ComptimeRegex;
pub const comptimeRegex = ct.comptimeRegex;
pub const ComptimeDFA = ct.ComptimeDFA;
pub const RegexOf = regex.RegexOf;
pub const buildDense = regex.buildDense;
pub const toSparse = regex.toSparse;
pub const denseFromBytes = regex.denseFromBytes;
pub const sparseFromBytes = regex.sparseFromBytes;

/// Which start states to build. Each kind costs states, so a DFA used only
/// for anchored searches (like the reverse half of a `Regex`) skips the
/// unanchored ones.
pub const StartKind = enum(u8) {
    both,
    unanchored,
    anchored,

    /// Whether unanchored start states are built.
    pub fn hasUnanchored(k: StartKind) bool {
        return k != .anchored;
    }
    /// Whether anchored start states are built.
    pub fn hasAnchored(k: StartKind) bool {
        return k != .unanchored;
    }
};

/// How to build a full DFA.
pub const Config = struct {
    match_kind: core.MatchKind = .leftmost_first,
    start_kind: StartKind = .both,
    /// Also build anchored start states for each pattern, so searches with
    /// `Anchored.pattern` work. Costs states per pattern.
    starts_for_each_pattern: bool = false,
    /// Run Hopcroft minimization after determinization. Slower to build,
    /// often much smaller.
    minimize: bool = false,
    /// Bytes that stop the search with `error.Quit`. Non-ASCII bytes are
    /// added automatically when a pattern uses a Unicode word boundary.
    quit_bytes: []const u8 = &.{},
    /// Limit on the transition table and match data, in bytes.
    dfa_size_limit: ?usize = 64 << 20,
    /// Limit on the scratch memory determinization uses (mostly the NFA
    /// state sets that identify each DFA state), in bytes.
    determinize_size_limit: ?usize = 64 << 20,
};

/// Why building a full DFA failed.
pub const BuildError = error{
    /// The DFA would exceed `Config.dfa_size_limit`.
    DfaTooBig,
    /// Determinization would exceed `Config.determinize_size_limit`.
    DeterminizeTooBig,
    /// State IDs no longer fit in 32 bits.
    TooManyStates,
    OutOfMemory,
};

/// Why a full-DFA search did not answer.
pub const SearchError = error{
    /// The search saw a quit byte (see module docs). Retry with an engine
    /// that handles it, such as the PikeVM.
    Quit,
    /// The DFA was built without start states for this kind of anchoring.
    UnsupportedAnchored,
};

/// Why a byte slice was rejected as a serialized DFA. Untrusted input only
/// ever produces one of these, never a crash.
pub const DeserializeError = error{
    /// Not a zregx DFA, or the wrong kind (dense vs. sparse).
    BadMagic,
    UnsupportedVersion,
    /// Serialized on a machine with the other byte order.
    WrongEndian,
    /// The slice is not aligned to `serialize_alignment`.
    Misaligned,
    /// The slice ends before the DFA does.
    Truncated,
    /// A field is out of range or tables are inconsistent.
    Invalid,
};

/// Serialized DFAs must start at an address aligned to this.
pub const serialize_alignment = 8;
/// Format version of serialized DFAs. Loading another version fails
/// with `error.UnsupportedVersion`.
pub const serialize_version: u32 = 1;

/// What precedes the search start; it picks the start state. Same as the
/// lazy DFA's.
pub const Start = enum(u3) {
    non_word_byte,
    word_byte,
    text,
    line_lf,
    line_cr,
    custom_line_terminator,

    pub const len = 6;

    /// The start kind for a search whose look-behind byte is `b`.
    pub fn fromByte(b: u8, line_terminator: u8) Start {
        if (b == '\n') return .line_lf;
        if (b == '\r') return .line_cr;
        if (b == line_terminator) return .custom_line_terminator;
        return if (utf8.isWordByte(b)) .word_byte else .non_word_byte;
    }
};

/// Properties of the patterns a DFA was built from that the search needs.
pub const Flags = bitpack struct(u32) {
    reverse: bool = false,
    /// Some pattern can match the empty string.
    has_empty: bool = false,
    /// Empty matches must not split a UTF-8 codepoint.
    utf8: bool = false,
    /// Every pattern starts with `\A`: unanchored searches are anchored.
    always_anchored: bool = false,
    starts_for_each_pattern: bool = false,
    _: u27 = 0,
};

/// Byte classes and quit bytes, shared by every DFA representation.
pub const Alphabet = struct {
    /// Byte to equivalence class.
    classes: [256]u8,
    /// Number of byte classes. Column `class_len` is end-of-input.
    class_len: u16,
    /// Per byte: seeing it makes the search quit.
    quit: [256]bool,

    /// Classes plus the end-of-input column.
    pub fn len(self: *const Alphabet) usize {
        return @as(usize, self.class_len) + 1;
    }

    /// The end-of-input column of the transition table.
    pub fn eoi(self: *const Alphabet) usize {
        return self.class_len;
    }

    /// The first byte of every class: determinizing one byte per class is
    /// enough.
    pub fn representatives(self: *const Alphabet, out: *[256]u8) []const u8 {
        var n: usize = 0;
        for (0..256) |b| {
            if (b == 0 or self.classes[b] != self.classes[b - 1]) {
                out[n] = @intCast(b);
                n += 1;
            }
        }
        return out[0..n];
    }
};

test {
    _ = determinize;
    _ = minimize;
    _ = dense;
    _ = sparse;
    _ = search;
    _ = regex;
    _ = ct;
    _ = @import("tests.zig");
}
