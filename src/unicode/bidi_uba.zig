// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2026 CodePros

//! The Unicode Bidirectional Algorithm, UAX #9 (FREYA-1942).
//!
//! Rules P2-P3, X1-X10, W1-W7, N0-N2, I1-I2 and L1-L2, for one line per
//! paragraph (no line breaking; L3/L4 are display concerns). Conformance:
//! BidiTest.txt and BidiCharacterTest.txt of the Unicode version in
//! `ucd_bidi`.
//!
//! Characters removed by rule X9 (embedding and override controls, PDF,
//! BN) get the level `removed` and are left out of the visual order.

const std = @import("std");
const ucd_bidi = @import("ucd_bidi");
const bracket_data = @import("data/bidi_brackets.zig");

pub const BidiClass = ucd_bidi.BidiClass;

/// Maximum explicit embedding depth (BD2).
pub const max_depth: u8 = 125;
/// Level reported for characters removed by rule X9.
pub const removed: u8 = 0xFF;

/// Paragraph direction: `auto` applies rules P2-P3 (first strong
/// character; LTR when there is none).
pub const Paragraph = enum { auto, ltr, rtl };

pub const Resolution = struct {
    /// Embedding level of the first paragraph.
    paragraph_level: u8,
    /// Resolved level of every input element after rule L1, or `removed`.
    levels: []u8,
    /// Exclusive end index of each paragraph (rule P1).
    paragraph_ends: []usize,

    pub fn deinit(self: *Resolution, gpa: std.mem.Allocator) void {
        gpa.free(self.levels);
        gpa.free(self.paragraph_ends);
        self.* = undefined;
    }

    /// Visual order (rule L2), left to right, as indices into the input;
    /// each paragraph is one line and `removed` elements are omitted.
    pub fn visualOrder(self: Resolution, gpa: std.mem.Allocator) ![]usize {
        var out: std.ArrayList(usize) = .empty;
        errdefer out.deinit(gpa);
        var start: usize = 0;
        for (self.paragraph_ends) |end| {
            const first = out.items.len;
            var hi: u8 = 0;
            var lo_odd: u8 = 0xFF;
            for (start..end) |i| {
                const l = self.levels[i];
                if (l == removed) continue;
                try out.append(gpa, i);
                hi = @max(hi, l);
                if (l & 1 == 1) lo_odd = @min(lo_odd, l);
            }
            const line = out.items[first..];
            if (lo_odd != 0xFF) {
                var lvl = hi;
                while (lvl >= lo_odd) : (lvl -= 1) {
                    var i: usize = 0;
                    while (i < line.len) {
                        if (self.levels[line[i]] < lvl) {
                            i += 1;
                            continue;
                        }
                        var j = i;
                        while (j < line.len and self.levels[line[j]] >= lvl) j += 1;
                        std.mem.reverse(usize, line[i..j]);
                        i = j;
                    }
                    if (lvl == 0) break;
                }
            }
            start = end;
        }
        return out.toOwnedSlice(gpa);
    }
};

fn isIsolateInitiator(c: BidiClass) bool {
    return c == .LRI or c == .RLI or c == .FSI;
}

fn isRemovedByX9(c: BidiClass) bool {
    return switch (c) {
        .RLE, .LRE, .RLO, .LRO, .PDF, .BN => true,
        else => false,
    };
}

/// BD9: index of the matching PDI of every isolate initiator.
fn matchIsolates(gpa: std.mem.Allocator, cls: []const BidiClass) ![]?usize {
    const m = try gpa.alloc(?usize, cls.len);
    @memset(m, null);
    var stack: std.ArrayList(usize) = .empty;
    defer stack.deinit(gpa);
    for (cls, 0..) |c, i| {
        if (isIsolateInitiator(c)) {
            try stack.append(gpa, i);
        } else if (c == .PDI) {
            if (stack.pop()) |open| m[open] = i;
        }
    }
    return m;
}

/// P2-P3 over [start, end): skips isolated content; null if no strong.
fn firstStrong(cls: []const BidiClass, match: []const ?usize, start: usize, end: usize) ?u8 {
    var i = start;
    while (i < end) : (i += 1) {
        switch (cls[i]) {
            .L => return 0,
            .R, .AL => return 1,
            .LRI, .RLI, .FSI => i = match[i] orelse return null,
            else => {},
        }
    }
    return null;
}

fn bracketOf(cp: u21) ?bracket_data.Bracket {
    const b = &bracket_data.brackets;
    var lo: usize = 0;
    var hi: usize = b.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (b[mid].cp == cp) return b[mid];
        if (b[mid].cp < cp) lo = mid + 1 else hi = mid;
    }
    return null;
}

/// Canonical equivalents among brackets (U+2329/U+232A = U+3008/U+3009).
fn canonBracket(cp: u21) u21 {
    return switch (cp) {
        0x2329 => 0x3008,
        0x232A => 0x3009,
        else => cp,
    };
}

const Override = enum { none, l, r };
const Entry = struct { level: u8, override: Override, isolate: bool };

fn strongOf(c: BidiClass) ?BidiClass {
    return switch (c) {
        .L => .L,
        .R, .AL, .EN, .AN => .R,
        else => null,
    };
}

fn isNI(c: BidiClass) bool {
    return switch (c) {
        .B, .S, .WS, .ON, .LRI, .RLI, .FSI, .PDI => true,
        else => false,
    };
}

/// Resolves one paragraph in place. `cps` (when given) enables rule N0.
fn resolveParagraph(
    arena: std.mem.Allocator,
    orig: []const BidiClass,
    cps: ?[]const u21,
    para: Paragraph,
    levels: []u8,
) !u8 {
    const n = orig.len;
    const match = try matchIsolates(arena, orig);

    const para_level: u8 = switch (para) {
        .ltr => 0,
        .rtl => 1,
        .auto => firstStrong(orig, match, 0, n) orelse 0,
    };

    // X1-X8.
    const t = try arena.dupe(BidiClass, orig);
    var stack: [max_depth + 2]Entry = undefined;
    var sp: usize = 1;
    stack[0] = .{ .level = para_level, .override = .none, .isolate = false };
    var overflow_isolate: usize = 0;
    var overflow_embedding: usize = 0;
    var valid_isolate: usize = 0;

    for (0..n) |i| {
        const top = stack[sp - 1];
        switch (orig[i]) {
            .RLE, .LRE, .RLO, .LRO => {
                levels[i] = top.level;
                const rtl = orig[i] == .RLE or orig[i] == .RLO;
                const next: u8 = if (rtl) (top.level + 1) | 1 else (top.level + 2) & ~@as(u8, 1);
                if (next <= max_depth and overflow_isolate == 0 and overflow_embedding == 0) {
                    stack[sp] = .{
                        .level = next,
                        .override = switch (orig[i]) {
                            .RLO => .r,
                            .LRO => .l,
                            else => .none,
                        },
                        .isolate = false,
                    };
                    sp += 1;
                } else if (overflow_isolate == 0) overflow_embedding += 1;
            },
            .RLI, .LRI, .FSI => {
                levels[i] = top.level;
                if (top.override != .none) t[i] = if (top.override == .l) .L else .R;
                var rtl = orig[i] == .RLI;
                if (orig[i] == .FSI) {
                    const end = match[i] orelse n;
                    rtl = (firstStrong(orig, match, i + 1, end) orelse 0) == 1;
                }
                const next: u8 = if (rtl) (top.level + 1) | 1 else (top.level + 2) & ~@as(u8, 1);
                if (next <= max_depth and overflow_isolate == 0 and overflow_embedding == 0) {
                    valid_isolate += 1;
                    stack[sp] = .{ .level = next, .override = .none, .isolate = true };
                    sp += 1;
                } else overflow_isolate += 1;
            },
            .PDI => {
                if (overflow_isolate > 0) {
                    overflow_isolate -= 1;
                } else if (valid_isolate > 0) {
                    overflow_embedding = 0;
                    while (!stack[sp - 1].isolate) sp -= 1;
                    sp -= 1;
                    valid_isolate -= 1;
                }
                const cur = stack[sp - 1];
                levels[i] = cur.level;
                if (cur.override != .none) t[i] = if (cur.override == .l) .L else .R;
            },
            .PDF => {
                levels[i] = top.level;
                if (overflow_isolate > 0) {} else if (overflow_embedding > 0) {
                    overflow_embedding -= 1;
                } else if (!top.isolate and sp >= 2) sp -= 1;
            },
            .B => levels[i] = para_level,
            .BN => levels[i] = top.level,
            else => {
                levels[i] = top.level;
                if (top.override != .none) t[i] = if (top.override == .l) .L else .R;
            },
        }
    }

    // Embedding levels from X1-X8; sos/eos (X10) must not see I1/I2 results.
    const xlevels = try arena.dupe(u8, levels);

    // X9: the remaining rules see only the kept elements.
    var kept: std.ArrayList(usize) = .empty;
    for (0..n) |i| {
        if (!isRemovedByX9(orig[i])) try kept.append(arena, i);
    }
    const k = kept.items;

    // X10 / BD13: level runs chained into isolating run sequences.
    // pos_in_kept[i] for matching across runs.
    const run_of = try arena.alloc(usize, n);
    var runs: std.ArrayList([2]usize) = .empty; // [start, end) in k
    {
        var a: usize = 0;
        while (a < k.len) {
            var b = a + 1;
            while (b < k.len and levels[k[b]] == levels[k[a]]) b += 1;
            for (a..b) |x| run_of[k[x]] = runs.items.len;
            try runs.append(arena, .{ a, b });
            a = b;
        }
    }
    const run_used = try arena.alloc(bool, runs.items.len);
    @memset(run_used, false);

    var seq: std.ArrayList(usize) = .empty; // element indices
    for (0..runs.items.len) |r0| {
        if (run_used[r0]) continue;
        // A run starting with a matched PDI was chained by its initiator.
        seq.clearRetainingCapacity();
        var r = r0;
        while (true) {
            run_used[r] = true;
            const run = runs.items[r];
            for (run[0]..run[1]) |x| try seq.append(arena, k[x]);
            const last = k[run[1] - 1];
            if (isIsolateInitiator(orig[last])) {
                if (match[last]) |pdi| {
                    if (!isRemovedByX9(orig[pdi])) {
                        r = run_of[pdi];
                        continue;
                    }
                }
            }
            break;
        }
        try resolveSequence(arena, orig, t, levels, xlevels, k, seq.items, cps, para_level);
    }

    // L1: separators and trailing whitespace/isolates to the paragraph level.
    var trailing = true;
    var i: usize = n;
    while (i > 0) {
        i -= 1;
        const c = orig[i];
        if (isRemovedByX9(c)) continue;
        if (c == .S or c == .B) {
            levels[i] = para_level;
            trailing = true;
        } else if (trailing and (c == .WS or isIsolateInitiator(c) or c == .PDI)) {
            levels[i] = para_level;
        } else trailing = false;
    }
    for (0..n) |j| {
        if (isRemovedByX9(orig[j])) levels[j] = removed;
    }
    return para_level;
}

fn resolveSequence(
    arena: std.mem.Allocator,
    orig: []const BidiClass,
    t: []BidiClass,
    levels: []u8,
    xlevels: []const u8,
    kept: []const usize,
    seq: []const usize,
    cps: ?[]const u21,
    para_level: u8,
) !void {
    const level = levels[seq[0]];
    const first = seq[0];
    const last = seq[seq.len - 1];

    // sos / eos from the neighbouring kept elements.
    const ki_first = std.sort.binarySearch(usize, kept, first, orderUsize).?;
    const prev_level: u8 = if (ki_first == 0) para_level else xlevels[kept[ki_first - 1]];
    var next_level: u8 = para_level;
    // An unmatched isolate initiator ends the sequence: eos uses the
    // paragraph level (X10).
    if (!isIsolateInitiator(orig[last])) {
        const ki_last = std.sort.binarySearch(usize, kept, last, orderUsize).?;
        if (ki_last + 1 < kept.len) next_level = xlevels[kept[ki_last + 1]];
    }
    const sos: BidiClass = if (@max(level, prev_level) & 1 == 1) .R else .L;
    const eos: BidiClass = if (@max(level, next_level) & 1 == 1) .R else .L;

    // Work on a local copy of the sequence's types.
    const ty = try arena.alloc(BidiClass, seq.len);
    for (seq, 0..) |e, i| ty[i] = t[e];

    // W1.
    for (ty, 0..) |*c, i| {
        if (c.* != .NSM) continue;
        if (i == 0) {
            c.* = sos;
        } else {
            const p = ty[i - 1];
            c.* = if (isIsolateInitiator(p) or p == .PDI) .ON else p;
        }
    }
    // W2 + W3.
    {
        var last_strong: BidiClass = sos;
        for (ty) |*c| {
            switch (c.*) {
                .L, .R => last_strong = c.*,
                .AL => last_strong = .AL,
                .EN => if (last_strong == .AL) {
                    c.* = .AN;
                },
                else => {},
            }
        }
        for (ty) |*c| {
            if (c.* == .AL) c.* = .R;
        }
    }
    // W4.
    if (ty.len >= 3) {
        for (1..ty.len - 1) |i| {
            const a = ty[i - 1];
            const b = ty[i + 1];
            if (ty[i] == .ES and a == .EN and b == .EN) ty[i] = .EN;
            if (ty[i] == .CS and a == .EN and b == .EN) ty[i] = .EN;
            if (ty[i] == .CS and a == .AN and b == .AN) ty[i] = .AN;
        }
    }
    // W5.
    {
        var i: usize = 0;
        while (i < ty.len) {
            if (ty[i] != .ET) {
                i += 1;
                continue;
            }
            var j = i;
            while (j < ty.len and ty[j] == .ET) j += 1;
            const before = i > 0 and ty[i - 1] == .EN;
            const after = j < ty.len and ty[j] == .EN;
            if (before or after) @memset(ty[i..j], .EN);
            i = j;
        }
    }
    // W6.
    for (ty) |*c| {
        if (c.* == .ES or c.* == .ET or c.* == .CS) c.* = .ON;
    }
    // W7.
    {
        var last_strong: BidiClass = sos;
        for (ty) |*c| {
            switch (c.*) {
                .L, .R => last_strong = c.*,
                .EN => if (last_strong == .L) {
                    c.* = .L;
                },
                else => {},
            }
        }
    }

    const embedding: BidiClass = if (level & 1 == 1) .R else .L;

    // N0: paired brackets (BD16), only when code points are known.
    if (cps) |cp| {
        const Open = struct { closer: u21, pos: usize };
        var stack: [63]Open = undefined;
        var sp: usize = 0;
        var pairs: std.ArrayList([2]usize) = .empty;
        scan: for (seq, 0..) |e, i| {
            if (ty[i] != .ON) continue;
            const br = bracketOf(cp[e]) orelse continue;
            if (br.open) {
                if (sp == stack.len) break :scan;
                stack[sp] = .{ .closer = canonBracket(br.pair), .pos = i };
                sp += 1;
            } else {
                const want = canonBracket(cp[e]);
                var d = sp;
                while (d > 0) {
                    d -= 1;
                    if (stack[d].closer == want) {
                        try pairs.append(arena, .{ stack[d].pos, i });
                        sp = d;
                        break;
                    }
                }
            }
        }
        std.mem.sort([2]usize, pairs.items, {}, struct {
            fn lt(_: void, a: [2]usize, b: [2]usize) bool {
                return a[0] < b[0];
            }
        }.lt);
        for (pairs.items) |pr| {
            var found_e = false;
            var found_o = false;
            for (pr[0] + 1..pr[1]) |x| {
                const st = strongOf(ty[x]) orelse continue;
                if (st == embedding) found_e = true else found_o = true;
            }
            var new: ?BidiClass = null;
            if (found_e) {
                new = embedding;
            } else if (found_o) {
                var ctx: BidiClass = sos;
                var x = pr[0];
                while (x > 0) {
                    x -= 1;
                    if (strongOf(ty[x])) |st| {
                        ctx = st;
                        break;
                    }
                }
                new = if (ctx != embedding) ctx else embedding;
            }
            if (new) |nt| {
                ty[pr[0]] = nt;
                ty[pr[1]] = nt;
                // NSMs (before W1) right after either bracket follow it.
                for ([_]usize{ pr[0], pr[1] }) |b| {
                    var x = b + 1;
                    while (x < seq.len and orig[seq[x]] == .NSM) : (x += 1) ty[x] = nt;
                }
            }
        }
    }

    // N1 + N2.
    {
        var i: usize = 0;
        while (i < ty.len) {
            if (!isNI(ty[i])) {
                i += 1;
                continue;
            }
            var j = i;
            while (j < ty.len and isNI(ty[j])) j += 1;
            const before: BidiClass = if (i == 0) sos else strongOf(ty[i - 1]) orelse embedding;
            const after: BidiClass = if (j == ty.len) eos else strongOf(ty[j]) orelse embedding;
            @memset(ty[i..j], if (before == after) before else embedding);
            i = j;
        }
    }

    // I1 + I2.
    for (seq, 0..) |e, i| {
        const c = ty[i];
        if (level & 1 == 0) {
            if (c == .R) levels[e] = level + 1 else if (c == .AN or c == .EN) levels[e] = level + 2;
        } else {
            if (c == .L or c == .EN or c == .AN) levels[e] = level + 1;
        }
    }
}

fn orderUsize(a: usize, b: usize) std.math.Order {
    return std.math.order(a, b);
}

/// Splits at paragraph separators (P1) and resolves each paragraph.
pub fn resolveImpl(gpa: std.mem.Allocator, cls: []const BidiClass, cps: ?[]const u21, para: Paragraph) !Resolution {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const levels = try gpa.alloc(u8, cls.len);
    errdefer gpa.free(levels);
    var ends: std.ArrayList(usize) = .empty;
    errdefer ends.deinit(gpa);

    var para_level: ?u8 = null;
    var start: usize = 0;
    while (start < cls.len) {
        var end = start;
        while (end < cls.len and cls[end] != .B) end += 1;
        if (end < cls.len) end += 1; // B belongs to its paragraph
        const pl = try resolveParagraph(
            arena,
            cls[start..end],
            if (cps) |c| c[start..end] else null,
            para,
            levels[start..end],
        );
        if (para_level == null) para_level = pl;
        try ends.append(gpa, end);
        start = end;
    }
    return .{
        .paragraph_level = para_level orelse if (para == .rtl) 1 else 0,
        .levels = levels,
        .paragraph_ends = try ends.toOwnedSlice(gpa),
    };
}
