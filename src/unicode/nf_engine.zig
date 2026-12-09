// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2026 CodePros

//! Streaming, allocation-free UAX #15 normalization engine (FREYA-1938).
//!
//! Ported from Freya's conformant NFKC engine (src/lib/accounts/nfkc.zig,
//! which passed NormalizationTest 15.1 and 16.0 completely) and extended to
//! all four forms:
//!   1. full canonical (NFD/NFC) or compatibility (NFKD/NFKC) decomposition
//!      via fully expanded tables, with Hangul handled algorithmically;
//!   2. canonical ordering: a stable sort of each run of non-starters by
//!      Canonical_Combining_Class;
//!   3. for NFC/NFKC, canonical composition: each unblocked character
//!      combines with the last starter when a primary composite exists
//!      (Full_Composition_Exclusion honoured).
//! The steps run over one segment at a time (a starter plus its following
//! non-starters), held in a caller-provided window. A segment longer than
//! the window yields error.SegmentTooLong rather than a silently different
//! result.

const std = @import("std");
const tables = @import("ucd_nf");

pub const unicode_version = tables.unicode_version;

pub const Error = error{ InvalidUtf8, NoSpaceLeft, SegmentTooLong, Mismatch };

const s_base: u21 = 0xAC00;
const l_base: u21 = 0x1100;
const v_base: u21 = 0x1161;
const t_base: u21 = 0x11A7;
const l_count: u21 = 19;
const v_count: u21 = 21;
const t_count: u21 = 28;
const n_count: u21 = v_count * t_count;
const s_count: u21 = l_count * n_count;

/// Writes UTF-8 into a fixed slice.
pub const SliceSink = struct {
    out: []u8,
    len: usize = 0,

    pub fn put(self: *SliceSink, cp: u21) Error!void {
        var b: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &b) catch unreachable;
        if (self.out.len - self.len < n) return error.NoSpaceLeft;
        @memcpy(self.out[self.len..][0..n], b[0..n]);
        self.len += n;
    }
};

/// Compares the output against `expect` without storing it.
pub const CompareSink = struct {
    expect: []const u8,
    pos: usize = 0,

    pub fn put(self: *CompareSink, cp: u21) Error!void {
        var b: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &b) catch unreachable;
        if (self.expect.len - self.pos < n) return error.Mismatch;
        if (!std.mem.eql(u8, self.expect[self.pos..][0..n], b[0..n])) return error.Mismatch;
        self.pos += n;
    }
};

/// Passes each normalized code point to a caller callback.
pub fn Engine(comptime Sink: type) type {
    return struct {
        const Self = @This();

        sink: *Sink,
        win: []u21,
        win_len: usize = 0,
        compat: bool,
        compose: bool,

        pub fn init(sink: *Sink, window: []u21, compat: bool, compose: bool) Self {
            return .{ .sink = sink, .win = window, .compat = compat, .compose = compose };
        }

        /// Feeds a whole UTF-8 string (strictly validated as it is read).
        pub fn feedUtf8(self: *Self, s: []const u8) Error!void {
            var i: usize = 0;
            while (i < s.len) {
                const d = decodeOne(s[i..]) orelse return error.InvalidUtf8;
                i += d.len;
                try self.feedScalar(d.cp);
            }
        }

        pub fn feedScalar(self: *Self, cp: u21) Error!void {
            if (cp >= s_base and cp < s_base + s_count) {
                const s = cp - s_base;
                try self.feed(l_base + s / n_count);
                try self.feed(v_base + (s % n_count) / t_count);
                const t = s % t_count;
                if (t != 0) try self.feed(t_base + t);
                return;
            }
            if (decomposition(cp, self.compat)) |d| {
                for (d) |c| try self.feed(c);
            } else try self.feed(cp);
        }

        /// Feeds one fully decomposed code point.
        fn feed(self: *Self, cp: u21) Error!void {
            if (ccc(cp) != 0) {
                if (self.win_len == self.win.len) return error.SegmentTooLong;
                self.win[self.win_len] = cp;
                self.win_len += 1;
                return;
            }
            // A new starter completes the current segment.
            self.finishWindow();
            if (self.compose and self.win_len == 1 and ccc(self.win[0]) == 0) {
                // Adjacent starters may compose (Hangul LV/LVT, U+0B47 U+0B3E).
                if (composePair(self.win[0], cp)) |c| {
                    self.win[0] = c;
                    return;
                }
            }
            try self.emitWindow();
            if (self.win.len == 0) return error.SegmentTooLong;
            self.win[0] = cp;
            self.win_len = 1;
        }

        pub fn finish(self: *Self) Error!void {
            self.finishWindow();
            try self.emitWindow();
        }

        /// Canonically orders, then (for NFC/NFKC) composes the segment.
        fn finishWindow(self: *Self) void {
            const w = self.win[0..self.win_len];
            if (w.len < 2) return;
            var k: usize = 1;
            while (k < w.len) : (k += 1) {
                const c = w[k];
                const cc = ccc(c);
                var j = k;
                while (j > 0) : (j -= 1) {
                    const pc = ccc(w[j - 1]);
                    if (pc == 0 or pc <= cc) break;
                    w[j] = w[j - 1];
                }
                w[j] = c;
            }
            if (!self.compose) return;
            if (ccc(w[0]) != 0) return; // no starter (input began with marks)
            var kept: usize = 1;
            var last_ccc: u8 = 0; // ccc of the last kept non-starter; 0 = none
            for (w[1..]) |c| {
                const cc = ccc(c);
                if (last_ccc < cc) {
                    if (composePair(w[0], c)) |composite| {
                        w[0] = composite;
                        continue;
                    }
                }
                last_ccc = cc;
                w[kept] = c;
                kept += 1;
            }
            self.win_len = kept;
        }

        fn emitWindow(self: *Self) Error!void {
            for (self.win[0..self.win_len]) |c| try self.sink.put(c);
            self.win_len = 0;
        }
    };
}

/// Canonical_Combining_Class of a code point.
pub fn ccc(cp: u21) u8 {
    if (cp < 0x300) return 0;
    const r = &tables.ccc_ranges;
    var lo: usize = 0;
    var hi: usize = r.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const e = r[mid];
        const first: u64 = e >> 32;
        const last: u64 = (e >> 8) & 0xFFFFFF;
        if (cp < first) {
            hi = mid;
        } else if (cp > last) {
            lo = mid + 1;
        } else return @truncate(e);
    }
    return 0;
}

fn findKey(keys: []const u32, cp: u21) ?usize {
    var lo: usize = 0;
    var hi: usize = keys.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (keys[mid] == cp) return mid;
        if (keys[mid] < cp) lo = mid + 1 else hi = mid;
    }
    return null;
}

/// Full decomposition of `cp` (excluding Hangul), or null if it maps to itself.
pub fn decomposition(cp: u21, compat: bool) ?[]const u21 {
    if (cp < 0xA0) return null;
    if (compat) {
        if (findKey(&tables.compat_keys, cp)) |i|
            return tables.compat_data[tables.compat_offs[i]..tables.compat_offs[i + 1]];
    }
    if (findKey(&tables.canon_keys, cp)) |i|
        return tables.canon_data[tables.canon_offs[i]..tables.canon_offs[i + 1]];
    return null;
}

/// Primary composite of `a` + `b`, if one exists.
pub fn composePair(a: u21, b: u21) ?u21 {
    if (a >= l_base and a < l_base + l_count and b >= v_base and b < v_base + v_count)
        return s_base + ((a - l_base) * v_count + (b - v_base)) * t_count;
    if (a >= s_base and a < s_base + s_count and (a - s_base) % t_count == 0 and
        b > t_base and b < t_base + t_count)
        return a + (b - t_base);
    const key: u64 = (@as(u64, a) << 21) | b;
    const keys = &tables.comp_keys;
    var lo: usize = 0;
    var hi: usize = keys.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (keys[mid] == key) return tables.comp_vals[mid];
        if (keys[mid] < key) lo = mid + 1 else hi = mid;
    }
    return null;
}

const Decoded = struct { cp: u21, len: u3 };

/// Strict UTF-8 decode (Unicode Table 3-7); null on any malformation.
fn decodeOne(s: []const u8) ?Decoded {
    const b0 = s[0];
    if (b0 < 0x80) return .{ .cp = b0, .len = 1 };
    const len: u3, const lo: u8, const hi: u8 = switch (b0) {
        0xC2...0xDF => .{ 2, 0x80, 0xBF },
        0xE0 => .{ 3, 0xA0, 0xBF },
        0xE1...0xEC, 0xEE...0xEF => .{ 3, 0x80, 0xBF },
        0xED => .{ 3, 0x80, 0x9F },
        0xF0 => .{ 4, 0x90, 0xBF },
        0xF1...0xF3 => .{ 4, 0x80, 0xBF },
        0xF4 => .{ 4, 0x80, 0x8F },
        else => return null,
    };
    if (s.len < len) return null;
    if (s[1] < lo or s[1] > hi) return null;
    var cp: u21 = @as(u21, b0) & (@as(u21, 0x7F) >> len);
    cp = (cp << 6) | (s[1] & 0x3F);
    var k: usize = 2;
    while (k < len) : (k += 1) {
        if (s[k] & 0xC0 != 0x80) return null;
        cp = (cp << 6) | (s[k] & 0x3F);
    }
    return .{ .cp = cp, .len = len };
}
