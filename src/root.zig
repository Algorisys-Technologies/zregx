//! zregx: a linear-time regular expression library for Zig.

pub const unicode = @import("unicode/unicode.zig");
pub const syntax = @import("syntax/syntax.zig");
pub const core = @import("core.zig");
pub const nfa = @import("nfa/nfa.zig");
pub const literal = @import("literal/literal.zig");
pub const PikeVM = @import("engine/pikevm.zig").PikeVM;
/// The individual engines, for callers that want one without the meta
/// engine's routing (and for tests). `Regex` is the usual entry point.
pub const engine = struct {
    pub const pikevm = @import("engine/pikevm.zig");
    pub const lazy = @import("engine/lazy.zig");
    pub const backtrack = @import("engine/backtrack.zig");
    pub const onepass = @import("engine/onepass.zig");
    pub const dfa = @import("engine/dfa/dfa.zig");
};

pub const meta = @import("meta/meta.zig");

const regex = @import("regex.zig");
pub const Regex = regex.Regex;
pub const Options = regex.Options;
pub const Cache = regex.Cache;
pub const Captures = regex.Captures;
pub const CompileError = regex.CompileError;
pub const Diagnostic = regex.Diagnostic;
pub const Match = regex.Match;
pub const Span = regex.Span;
pub const Input = regex.Input;
pub const MatchKind = regex.MatchKind;
pub const PatternID = regex.PatternID;
pub const PatternSet = core.PatternSet;
pub const escape = regex.escape;
pub const HalfMatch = regex.HalfMatch;
pub const ScanMatch = regex.ScanMatch;
pub const ScanAction = regex.ScanAction;
pub const StartMode = regex.StartMode;
pub const OverlappingEndIter = regex.OverlappingEndIter;
pub const OverlappingIter = regex.OverlappingIter;

/// Match many patterns in one scan and report which ones match.
pub const RegexSet = @import("set/set.zig").RegexSet;

/// Hyperscan-style streaming, vectored and `std.Io.Reader` scans.
pub const stream = @import("stream/stream.zig");
pub const StreamDatabase = stream.StreamDatabase;

test {
    _ = @import("syntax/parser.zig");
    _ = @import("syntax/interval.zig");
    _ = @import("syntax/hir.zig");
    _ = @import("syntax/translate.zig");
    _ = @import("syntax/syntax.zig");
    _ = @import("util/utf8.zig");
    _ = @import("util/look.zig");
    _ = @import("nfa/nfa.zig");
    _ = @import("engine/pikevm.zig");
    _ = @import("engine/lazy.zig");
    _ = @import("engine/backtrack.zig");
    _ = @import("engine/onepass.zig");
    _ = @import("engine/dfa/dfa.zig");
    _ = @import("regex.zig");
    _ = @import("meta/meta.zig");
    _ = @import("set/set.zig");
    _ = @import("stream/stream.zig");
    _ = @import("prefilter/prefilter.zig");
    _ = @import("literal/literal.zig");
}
