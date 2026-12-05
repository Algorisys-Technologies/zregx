//! C ABI over `Regex` and `RegexSet`. The header is `include/zregx.h`;
//! keep the two in step (the C test in `tests/c/test.c` checks both).
//!
//! Rules at this boundary:
//! * Handles are opaque. No Zig type appears in the header.
//! * Every string comes with an explicit length; none needs a NUL.
//! * Errors are negative `zregx_status` codes. Nothing panics on bad
//!   input: null handles, out-of-range offsets, a cache used with the wrong
//!   regex and allocation failure all return a code.
//!
//! Memory: by default the library uses `CHeap` below: a small,
//! process-wide, lock-protected heap of size classes carved from
//! `page_allocator` slabs. It needs no libc and is thread-safe (one
//! compiled regex is shared by many threads, and each thread makes its own
//! cache from it). The std allocators do not fit here: `smp_allocator`
//! keeps a `threadlocal`, and thread-locals in a Zig shared library built
//! without libc do not work inside a normal (glibc) process; the
//! general-purpose `DebugAllocator` captures stack traces, which needs the
//! start-up state of a Zig `_start`; plain `page_allocator` would map a
//! page per allocation. A caller that wants its own heap passes
//! `zregx_allocator` callbacks; the regex keeps them, and its caches and
//! output strings use them too.

const std = @import("std");
const zregx = @import("root.zig");

const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

/// The default panic handler prints a stack trace, which needs the start-up
/// state that Zig's own `_start` records (auxv, static TLS). A C program
/// never runs that code, so the library could not even link. Panics are
/// bugs, never a reaction to input, so a short message and a trap is
/// enough here.
pub const panic = std.debug.FullPanic(cPanic);

/// Same reason: the default debug `Io` (used by `std.debug.print` and
/// stack traces) pulls in thread spawning that needs Zig's start-up code,
/// and Debug builds dump a stack trace on an unexpected errno. The library
/// does no debug printing outside tests.
pub const std_options_debug_io: std.Io = std.Io.failing;
/// Same reason again: no error-return tracing in the unexpected-errno
/// path, and a page size that does not need the auxiliary vector.
pub const std_options: std.Options = .{
    .unexpected_error_tracing = false,
    .queryPageSize = queryPageSize,
};

/// Where the page size is not known at compile time, std asks the auxiliary
/// vector, which only a Zig `_start` records. Use the largest page size
/// the target can have instead: `page_allocator` then rounds mappings up
/// to it, which is safe because this library never asks for an alignment
/// above `page_size_min`.
fn queryPageSize() usize {
    return std.heap.page_size_max;
}

fn cPanic(msg: []const u8, _: ?usize) noreturn {
    @branchHint(.cold);
    if (@hasDecl(std.posix.system, "write")) {
        _ = std.posix.system.write(2, "zregx: panic: ", 14);
        _ = std.posix.system.write(2, msg.ptr, msg.len);
        _ = std.posix.system.write(2, "\n", 1);
    }
    @trap();
}

// --- Status codes and flags (mirror `include/zregx.h`) ---

const OK: c_int = 0;
const ERR_INVALID_PATTERN: c_int = -1;
const ERR_PATTERN_TOO_BIG: c_int = -2;
const ERR_OUT_OF_MEMORY: c_int = -3;
const ERR_INVALID_ARGUMENT: c_int = -4;
const NOT_FOUND: c_int = -5;

const FLAG_CASE_INSENSITIVE: u32 = 1 << 0;
const FLAG_MULTI_LINE: u32 = 1 << 1;
const FLAG_DOT_MATCHES_NEW_LINE: u32 = 1 << 2;
const FLAG_SWAP_GREED: u32 = 1 << 3;
const FLAG_IGNORE_WHITESPACE: u32 = 1 << 4;
const FLAG_UNICODE: u32 = 1 << 5;
const FLAG_UTF8: u32 = 1 << 6;
const FLAG_CRLF: u32 = 1 << 7;
const all_flags: u32 = (1 << 8) - 1;

/// Mirrors `zregx_error` in include/zregx.h.
pub const Error = extern struct {
    code: c_int,
    message: [*:0]const u8,
    message_len: usize,
    span_start: usize,
    span_end: usize,
    pattern_index: usize,
};

/// Mirrors `zregx_span` in include/zregx.h.
pub const Span = extern struct {
    start: usize,
    end: usize,
};

const no_span: usize = std.math.maxInt(usize);

/// `zregx_allocator`. `alloc` returns null on failure; `free` gets the
/// same size and alignment that `alloc` got, so a sized heap can use them.
pub const CAllocator = extern struct {
    ctx: ?*anyopaque,
    alloc: ?*const fn (ctx: ?*anyopaque, size: usize, alignment: usize) callconv(.c) ?*anyopaque,
    free: ?*const fn (ctx: ?*anyopaque, ptr: ?*anyopaque, size: usize, alignment: usize) callconv(.c) void,
};

const c_vtable: Allocator.VTable = .{
    .alloc = cAlloc,
    // The C side has no resize; Zig falls back to alloc + copy + free.
    .resize = Allocator.noResize,
    .remap = Allocator.noRemap,
    .free = cFree,
};

fn cAlloc(ctx: *anyopaque, len: usize, alignment: Alignment, _: usize) ?[*]u8 {
    const cb: *const CAllocator = @ptrCast(@alignCast(ctx));
    const p = cb.alloc.?(cb.ctx, len, alignment.toByteUnits()) orelse return null;
    // A misaligned block from the caller's heap would be undefined
    // behavior later; treat it as an allocation failure instead.
    if (!alignment.check(@intFromPtr(p))) {
        cb.free.?(cb.ctx, p, len, alignment.toByteUnits());
        return null;
    }
    return @ptrCast(p);
}

fn cFree(ctx: *anyopaque, memory: []u8, alignment: Alignment, _: usize) void {
    const cb: *const CAllocator = @ptrCast(@alignCast(ctx));
    cb.free.?(cb.ctx, memory.ptr, memory.len, alignment.toByteUnits());
}

/// The default heap. Small blocks come from power-of-two size classes
/// (16 B to 32 KiB) cut from 64 KiB slabs; freed blocks go on a per-class
/// free list and are reused, never unmapped. Bigger blocks go straight to
/// `page_allocator`. One spin lock guards it: allocation happens while
/// compiling and while a cache warms up, not in the search hot path, so
/// contention is low.
const CHeap = struct {
    const min_shift = 4;
    const slab_len = 64 * 1024;
    const class_count = std.math.log2(slab_len) - min_shift;
    const backing = std.heap.page_allocator;

    const Node = struct { next: ?*Node };

    var lock: std.atomic.Mutex = .unlocked;
    var free_lists: [class_count]?*Node = @splat(null);
    /// Unused tail of the newest slab of each class.
    var bump_next: [class_count]usize = @splat(0);
    var bump_end: [class_count]usize = @splat(0);

    const allocator: Allocator = .{ .ptr = undefined, .vtable = &.{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    } };

    /// The size class for a request, or null for a direct page mapping.
    /// A slot is aligned to its class size up to the page size (slabs are
    /// page aligned), so the class must cover the alignment too.
    fn classOf(len: usize, alignment: Alignment) ?usize {
        const a = alignment.toByteUnits();
        if (a > std.heap.page_size_min) return null;
        const size = @max(len, a, @as(usize, 1) << min_shift);
        if (size > slab_len / 2) return null;
        return std.math.log2_int_ceil(usize, size) - min_shift;
    }

    fn acquire() void {
        while (!lock.tryLock()) std.atomic.spinLoopHint();
    }

    fn alloc(_: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
        const class = classOf(len, alignment) orelse return backing.rawAlloc(len, alignment, ra);
        const size = @as(usize, 1) << @intCast(class + min_shift);
        acquire();
        defer lock.unlock();
        if (free_lists[class]) |node| {
            free_lists[class] = node.next;
            return @ptrCast(node);
        }
        if (bump_next[class] + size > bump_end[class]) {
            const slab = backing.rawAlloc(slab_len, .fromByteUnits(std.heap.page_size_min), ra) orelse return null;
            bump_next[class] = @intFromPtr(slab);
            bump_end[class] = bump_next[class] + slab_len;
        }
        const p = bump_next[class];
        bump_next[class] += size;
        return @ptrFromInt(p);
    }

    fn resize(_: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) bool {
        const old = classOf(memory.len, alignment);
        const new = classOf(new_len, alignment);
        if (old == null and new == null) return backing.rawResize(memory, alignment, new_len, ra);
        return old != null and old == new;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) ?[*]u8 {
        if (classOf(memory.len, alignment) == null and classOf(new_len, alignment) == null)
            return backing.rawRemap(memory, alignment, new_len, ra);
        return if (resize(ctx, memory, alignment, new_len, ra)) memory.ptr else null;
    }

    fn free(_: *anyopaque, memory: []u8, alignment: Alignment, ra: usize) void {
        const class = classOf(memory.len, alignment) orelse return backing.rawFree(memory, alignment, ra);
        const node: *Node = @ptrCast(@alignCast(memory.ptr));
        acquire();
        defer lock.unlock();
        node.next = free_lists[class];
        free_lists[class] = node;
    }
};

/// Heap memory for a handle and everything it owns. The callbacks live
/// inside the handle so the Zig allocator that points at them stays valid
/// for the handle's lifetime.
const Heap = struct {
    callbacks: CAllocator = .{ .ctx = null, .alloc = null, .free = null },
    custom: bool = false,

    fn allocator(self: *Heap) Allocator {
        if (!self.custom) return CHeap.allocator;
        return .{ .ptr = &self.callbacks, .vtable = &c_vtable };
    }
};

/// Validate the caller's callbacks: both or neither.
fn heapFrom(a: ?*const CAllocator) ?Heap {
    const cb = a orelse return .{};
    if (cb.alloc == null or cb.free == null) return null;
    return .{ .callbacks = cb.*, .custom = true };
}

/// Allocate a handle of type `T` (which has a `heap` field) on `heap`.
fn createHandle(comptime T: type, heap: Heap) ?*T {
    var tmp = heap;
    const h = tmp.allocator().create(T) catch return null;
    h.heap = heap;
    return h;
}

fn destroyHandle(h: anytype) void {
    // Copy the callbacks out first: freeing `h` frees them too.
    var heap = h.heap;
    heap.allocator().destroy(h);
}

const RegexHandle = struct {
    heap: Heap,
    re: zregx.Regex,
};

const SetHandle = struct {
    heap: Heap,
    set: zregx.RegexSet,
};

/// One cache type serves both regexes and sets. `owner` catches a cache
/// used with a regex it was not made for, which would otherwise index
/// out of bounds inside the engines.
const CacheHandle = struct {
    heap: Heap,
    owner: *const anyopaque,
    cache: zregx.Cache,
    /// Regex caches only: reused by every captures call.
    caps: ?zregx.Captures = null,
    /// Set caches only: reused by every matches call.
    patset: ?zregx.PatternSet = null,
};

fn optionsFrom(flags: u32, diag: *zregx.Diagnostic) ?zregx.Options {
    if (flags & ~all_flags != 0) return null;
    return .{
        .case_insensitive = flags & FLAG_CASE_INSENSITIVE != 0,
        .multi_line = flags & FLAG_MULTI_LINE != 0,
        .dot_matches_new_line = flags & FLAG_DOT_MATCHES_NEW_LINE != 0,
        .swap_greed = flags & FLAG_SWAP_GREED != 0,
        .ignore_whitespace = flags & FLAG_IGNORE_WHITESPACE != 0,
        .unicode = flags & FLAG_UNICODE != 0,
        .utf8 = flags & FLAG_UTF8 != 0,
        .crlf = flags & FLAG_CRLF != 0,
        .diagnostic = diag,
    };
}

fn bytes(p: ?[*]const u8, len: usize) ?[]const u8 {
    if (len == 0) return "";
    const ptr = p orelse return null;
    return ptr[0..len];
}

fn statusMessage(code: c_int) [:0]const u8 {
    return switch (code) {
        OK => "ok",
        ERR_INVALID_PATTERN => "invalid pattern",
        ERR_PATTERN_TOO_BIG => "compiled regex exceeds size limit",
        ERR_OUT_OF_MEMORY => "out of memory",
        ERR_INVALID_ARGUMENT => "invalid argument",
        NOT_FOUND => "not found",
        else => "unknown error",
    };
}

/// The diagnostic messages as NUL-terminated strings, so C can print them
/// with `%s` as well as with the length.
fn kindMessage(kind: zregx.syntax.ErrorKind) [:0]const u8 {
    return switch (kind) {
        inline else => |k| comptime blk: {
            const m = k.message();
            const z: [m.len:0]u8 = (m[0..m.len] ++ "").*;
            break :blk &z;
        },
    };
}

fn setError(err: ?*Error, code: c_int, diag: ?*const zregx.Diagnostic) c_int {
    const e = err orelse return code;
    const msg = if (diag) |d| kindMessage(d.kind) else statusMessage(code);
    e.* = .{
        .code = code,
        .message = msg.ptr,
        .message_len = msg.len,
        .span_start = if (diag) |d| d.span.start else 0,
        .span_end = if (diag) |d| d.span.end else 0,
        .pattern_index = if (diag) |d| d.pattern_index else 0,
    };
    return code;
}

fn compileErrorCode(e: zregx.CompileError) c_int {
    return switch (e) {
        error.InvalidPattern => ERR_INVALID_PATTERN,
        error.PatternTooBig => ERR_PATTERN_TOO_BIG,
        error.OutOfMemory => ERR_OUT_OF_MEMORY,
    };
}

// --- Regex ---

export fn zregx_compile(
    pattern: ?[*]const u8,
    pattern_len: usize,
    flags: u32,
    allocator: ?*const CAllocator,
    out: ?*?*RegexHandle,
    err: ?*Error,
) c_int {
    const dst = out orelse return setError(err, ERR_INVALID_ARGUMENT, null);
    dst.* = null;
    const pat = bytes(pattern, pattern_len) orelse return setError(err, ERR_INVALID_ARGUMENT, null);
    const heap = heapFrom(allocator) orelse return setError(err, ERR_INVALID_ARGUMENT, null);
    var diag: zregx.Diagnostic = .{};
    const opts = optionsFrom(flags, &diag) orelse return setError(err, ERR_INVALID_ARGUMENT, null);

    const h = createHandle(RegexHandle, heap) orelse return setError(err, ERR_OUT_OF_MEMORY, null);
    h.re = zregx.Regex.compile(h.heap.allocator(), pat, opts) catch |e| {
        destroyHandle(h);
        const code = compileErrorCode(e);
        return setError(err, code, if (code == ERR_OUT_OF_MEMORY) null else &diag);
    };
    dst.* = h;
    _ = setError(err, OK, null);
    return OK;
}

export fn zregx_free(re: ?*RegexHandle) void {
    const h = re orelse return;
    h.re.deinit();
    destroyHandle(h);
}

export fn zregx_group_count(re: ?*const RegexHandle) usize {
    const h = re orelse return 0;
    return h.re.groupLen(0);
}

export fn zregx_group_index(re: ?*const RegexHandle, name: ?[*]const u8, name_len: usize) c_int {
    const h = re orelse return ERR_INVALID_ARGUMENT;
    const n = bytes(name, name_len) orelse return ERR_INVALID_ARGUMENT;
    for (h.re.groupNames(0), 0..) |gn, i| {
        if (gn) |g| if (std.mem.eql(u8, g, n)) return std.math.cast(c_int, i) orelse ERR_INVALID_ARGUMENT;
    }
    return NOT_FOUND;
}

export fn zregx_group_name(re: ?*const RegexHandle, index: usize, name: ?*?[*]const u8, name_len: ?*usize) c_int {
    const h = re orelse return ERR_INVALID_ARGUMENT;
    const names = h.re.groupNames(0);
    if (index >= names.len) return ERR_INVALID_ARGUMENT;
    const n = names[index] orelse {
        if (name) |p| p.* = null;
        if (name_len) |l| l.* = 0;
        return 0;
    };
    if (name) |p| p.* = n.ptr;
    if (name_len) |l| l.* = n.len;
    return 1;
}

fn createCache(heap: Heap, owner: *const anyopaque, out: ?*?*CacheHandle, comptime is_set: bool, src: anytype) c_int {
    const dst = out orelse return ERR_INVALID_ARGUMENT;
    dst.* = null;
    const c = createHandle(CacheHandle, heap) orelse return ERR_OUT_OF_MEMORY;
    c.owner = owner;
    c.caps = null;
    c.patset = null;
    const gpa = c.heap.allocator();
    c.cache = src.createCache(gpa) catch {
        destroyHandle(c);
        return ERR_OUT_OF_MEMORY;
    };
    if (is_set) {
        c.patset = src.createPatternSet(gpa) catch {
            c.cache.deinit();
            destroyHandle(c);
            return ERR_OUT_OF_MEMORY;
        };
    } else {
        c.caps = src.createCaptures(gpa) catch {
            c.cache.deinit();
            destroyHandle(c);
            return ERR_OUT_OF_MEMORY;
        };
    }
    dst.* = c;
    return OK;
}

export fn zregx_cache_new(re: ?*const RegexHandle, out: ?*?*CacheHandle) c_int {
    const h = re orelse {
        if (out) |o| o.* = null;
        return ERR_INVALID_ARGUMENT;
    };
    return createCache(h.heap, h, out, false, &h.re);
}

export fn zregx_cache_free(cache: ?*CacheHandle) void {
    const c = cache orelse return;
    if (c.caps) |*caps| caps.deinit();
    if (c.patset) |*ps| ps.deinit(c.heap.allocator());
    c.cache.deinit();
    destroyHandle(c);
}

/// Check a regex call's handles and haystack. Null means invalid.
fn regexArgs(re: ?*const RegexHandle, cache: ?*CacheHandle, hay: ?[*]const u8, len: usize, at: usize) ?struct { *const zregx.Regex, *CacheHandle, zregx.Input } {
    const h = re orelse return null;
    const c = cache orelse return null;
    if (c.owner != @as(*const anyopaque, h) or c.caps == null) return null;
    const haystack = bytes(hay, len) orelse return null;
    if (at > len) return null;
    return .{ &h.re, c, zregx.Input.init(haystack).withSpan(.{ .start = at, .end = len }) };
}

export fn zregx_is_match(re: ?*const RegexHandle, cache: ?*CacheHandle, hay: ?[*]const u8, len: usize) c_int {
    const r, const c, const input = regexArgs(re, cache, hay, len, 0) orelse return ERR_INVALID_ARGUMENT;
    return @intFromBool(r.isMatchInput(&c.cache, input));
}

export fn zregx_find_at(re: ?*const RegexHandle, cache: ?*CacheHandle, hay: ?[*]const u8, len: usize, at: usize, start: ?*usize, end: ?*usize) c_int {
    const r, const c, const input = regexArgs(re, cache, hay, len, at) orelse return ERR_INVALID_ARGUMENT;
    const m = r.search(&c.cache, input) orelse return 0;
    if (start) |s| s.* = m.start();
    if (end) |e| e.* = m.end();
    return 1;
}

export fn zregx_find(re: ?*const RegexHandle, cache: ?*CacheHandle, hay: ?[*]const u8, len: usize, start: ?*usize, end: ?*usize) c_int {
    return zregx_find_at(re, cache, hay, len, 0, start, end);
}

export fn zregx_captures_at(re: ?*const RegexHandle, cache: ?*CacheHandle, hay: ?[*]const u8, len: usize, at: usize, groups: ?[*]Span, groups_len: usize) c_int {
    const r, const c, const input = regexArgs(re, cache, hay, len, at) orelse return ERR_INVALID_ARGUMENT;
    if (groups == null and groups_len != 0) return ERR_INVALID_ARGUMENT;
    const caps = &c.caps.?;
    const matched = r.searchCaptures(&c.cache, input, caps);
    for (0..groups_len) |i| {
        const sp: ?zregx.Span = if (matched) caps.get(i) else null;
        groups.?[i] = if (sp) |s| .{ .start = s.start, .end = s.end } else .{ .start = no_span, .end = no_span };
    }
    return @intFromBool(matched);
}

export fn zregx_captures(re: ?*const RegexHandle, cache: ?*CacheHandle, hay: ?[*]const u8, len: usize, groups: ?[*]Span, groups_len: usize) c_int {
    return zregx_captures_at(re, cache, hay, len, 0, groups, groups_len);
}

export fn zregx_replace_all(
    re: ?*const RegexHandle,
    cache: ?*CacheHandle,
    hay: ?[*]const u8,
    len: usize,
    replacement: ?[*]const u8,
    replacement_len: usize,
    out: ?*?[*]u8,
    out_len: ?*usize,
) c_int {
    const dst = out orelse return ERR_INVALID_ARGUMENT;
    dst.* = null;
    if (out_len) |l| l.* = 0;
    const r, const c, const input = regexArgs(re, cache, hay, len, 0) orelse return ERR_INVALID_ARGUMENT;
    const rep = bytes(replacement, replacement_len) orelse return ERR_INVALID_ARGUMENT;
    var heap = re.?.heap;
    const gpa = heap.allocator();
    const result = r.replaceAll(gpa, &c.cache, input.haystack, rep) catch return ERR_OUT_OF_MEMORY;
    defer gpa.free(result);
    // Hand C a NUL-terminated copy so it can also use the result as a C
    // string. `zregx_string_free` frees `len + 1` bytes.
    const z = gpa.allocSentinel(u8, result.len, 0) catch return ERR_OUT_OF_MEMORY;
    @memcpy(z, result);
    dst.* = z.ptr;
    if (out_len) |l| l.* = z.len;
    return OK;
}

export fn zregx_string_free(re: ?*const RegexHandle, s: ?[*]u8, len: usize) void {
    const h = re orelse return;
    const p = s orelse return;
    var heap = h.heap;
    heap.allocator().free(p[0 .. len + 1]);
}

// --- RegexSet ---

export fn zregx_set_compile(
    patterns: ?[*]const ?[*]const u8,
    pattern_lens: ?[*]const usize,
    count: usize,
    flags: u32,
    allocator: ?*const CAllocator,
    out: ?*?*SetHandle,
    err: ?*Error,
) c_int {
    const dst = out orelse return setError(err, ERR_INVALID_ARGUMENT, null);
    dst.* = null;
    if (count != 0 and (patterns == null or pattern_lens == null)) return setError(err, ERR_INVALID_ARGUMENT, null);
    const heap = heapFrom(allocator) orelse return setError(err, ERR_INVALID_ARGUMENT, null);
    var diag: zregx.Diagnostic = .{};
    const opts = optionsFrom(flags, &diag) orelse return setError(err, ERR_INVALID_ARGUMENT, null);

    // The slice table uses a stack copy of the heap: it is freed after
    // the handle may already be gone on an error path.
    var tmp_heap = heap;
    const tmp = tmp_heap.allocator();
    const pats = tmp.alloc([]const u8, count) catch return setError(err, ERR_OUT_OF_MEMORY, null);
    defer tmp.free(pats);
    for (pats, 0..) |*p, i| {
        p.* = bytes(patterns.?[i], pattern_lens.?[i]) orelse {
            if (err) |e| {
                _ = setError(e, ERR_INVALID_ARGUMENT, null);
                e.pattern_index = i;
            }
            return ERR_INVALID_ARGUMENT;
        };
    }
    const h = createHandle(SetHandle, heap) orelse return setError(err, ERR_OUT_OF_MEMORY, null);
    h.set = zregx.RegexSet.compile(h.heap.allocator(), pats, opts) catch |e| {
        destroyHandle(h);
        const code = compileErrorCode(e);
        return setError(err, code, if (code == ERR_OUT_OF_MEMORY) null else &diag);
    };
    dst.* = h;
    _ = setError(err, OK, null);
    return OK;
}

export fn zregx_set_free(set: ?*SetHandle) void {
    const h = set orelse return;
    h.set.deinit();
    destroyHandle(h);
}

export fn zregx_set_len(set: ?*const SetHandle) usize {
    const h = set orelse return 0;
    return h.set.patternLen();
}

export fn zregx_set_cache_new(set: ?*const SetHandle, out: ?*?*CacheHandle) c_int {
    const h = set orelse {
        if (out) |o| o.* = null;
        return ERR_INVALID_ARGUMENT;
    };
    return createCache(h.heap, h, out, true, &h.set);
}

fn setArgs(set: ?*const SetHandle, cache: ?*CacheHandle, hay: ?[*]const u8, len: usize) ?struct { *const zregx.RegexSet, *CacheHandle, []const u8 } {
    const h = set orelse return null;
    const c = cache orelse return null;
    if (c.owner != @as(*const anyopaque, h) or c.patset == null) return null;
    const haystack = bytes(hay, len) orelse return null;
    return .{ &h.set, c, haystack };
}

export fn zregx_set_is_match(set: ?*const SetHandle, cache: ?*CacheHandle, hay: ?[*]const u8, len: usize) c_int {
    const s, const c, const haystack = setArgs(set, cache, hay, len) orelse return ERR_INVALID_ARGUMENT;
    return @intFromBool(s.isMatch(&c.cache, haystack));
}

export fn zregx_set_matches(set: ?*const SetHandle, cache: ?*CacheHandle, hay: ?[*]const u8, len: usize, matched: ?[*]u8, matched_len: usize) c_int {
    const s, const c, const haystack = setArgs(set, cache, hay, len) orelse return ERR_INVALID_ARGUMENT;
    if (matched == null and matched_len != 0) return ERR_INVALID_ARGUMENT;
    const ps = &c.patset.?;
    s.matches(&c.cache, haystack, ps);
    for (0..matched_len) |i| {
        matched.?[i] = @intFromBool(i < s.patternLen() and ps.contains(@intCast(i)));
    }
    return std.math.cast(c_int, ps.count) orelse std.math.maxInt(c_int);
}

export fn zregx_status_message(code: c_int) [*:0]const u8 {
    return statusMessage(code).ptr;
}

// The C test (`zig build test-c`) exercises every export against the
// header. These tests check the Zig side without a C compiler.

const testing = std.testing;

/// Route the C API's allocations through `std.testing.allocator` so a leak
/// fails the test.
fn testAlloc(_: ?*anyopaque, size: usize, alignment: usize) callconv(.c) ?*anyopaque {
    return testing.allocator.rawAlloc(size, Alignment.fromByteUnits(alignment), @returnAddress());
}

fn testFree(_: ?*anyopaque, ptr: ?*anyopaque, size: usize, alignment: usize) callconv(.c) void {
    const p: [*]u8 = @ptrCast(ptr.?);
    testing.allocator.rawFree(p[0..size], Alignment.fromByteUnits(alignment), @returnAddress());
}

const test_alloc: CAllocator = .{ .ctx = null, .alloc = testAlloc, .free = testFree };

test "c api: compile, find, captures, replace" {
    var re: ?*RegexHandle = null;
    var err: Error = undefined;
    const pat = "(?P<y>\\d{4})-(\\d{2})";
    try testing.expectEqual(OK, zregx_compile(pat, pat.len, FLAG_UNICODE | FLAG_UTF8, &test_alloc, &re, &err));
    defer zregx_free(re);
    var cache: ?*CacheHandle = null;
    try testing.expectEqual(OK, zregx_cache_new(re, &cache));
    defer zregx_cache_free(cache);

    const hay = "on 2024-05 and 1999-12";
    var s: usize = 0;
    var e: usize = 0;
    try testing.expectEqual(@as(c_int, 1), zregx_find(re, cache, hay, hay.len, &s, &e));
    try testing.expectEqual(@as(usize, 3), s);
    try testing.expectEqual(@as(c_int, 1), zregx_find_at(re, cache, hay, hay.len, e, &s, &e));
    try testing.expectEqual(@as(usize, 15), s);
    try testing.expectEqual(@as(c_int, 0), zregx_find_at(re, cache, hay, hay.len, e, &s, &e));
    try testing.expectEqual(ERR_INVALID_ARGUMENT, zregx_find_at(re, cache, hay, hay.len, hay.len + 1, &s, &e));

    try testing.expectEqual(@as(usize, 3), zregx_group_count(re));
    try testing.expectEqual(@as(c_int, 1), zregx_group_index(re, "y", 1));
    var groups: [3]Span = undefined;
    try testing.expectEqual(@as(c_int, 1), zregx_captures(re, cache, hay, hay.len, &groups, groups.len));
    try testing.expectEqual(@as(usize, 3), groups[1].start);
    try testing.expectEqual(@as(usize, 7), groups[1].end);

    var out: ?[*]u8 = null;
    var out_len: usize = 0;
    try testing.expectEqual(OK, zregx_replace_all(re, cache, hay, hay.len, "$2/$y", 5, &out, &out_len));
    defer zregx_string_free(re, out, out_len);
    try testing.expectEqualStrings("on 05/2024 and 12/1999", out.?[0..out_len]);
}

test "c api: errors carry a code, message and span" {
    var re: ?*RegexHandle = null;
    var err: Error = undefined;
    try testing.expectEqual(ERR_INVALID_PATTERN, zregx_compile("a(b", 3, 0, &test_alloc, &re, &err));
    try testing.expect(re == null);
    try testing.expectEqual(ERR_INVALID_PATTERN, err.code);
    try testing.expectEqualStrings("unclosed group", std.mem.span(err.message));
    try testing.expectEqual(ERR_INVALID_ARGUMENT, zregx_compile("a", 1, 1 << 31, &test_alloc, &re, &err));
}
