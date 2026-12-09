// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2026 CodePros

//! Deterministic fuzz tests for the strict UTF-8 contract (FREYA-1937).
//!
//! 20,000 random byte strings plus 20,000 mutations of a multilingual valid
//! corpus are pushed through every text API. Properties:
//!   * nothing panics (Debug/ReleaseSafe would abort the test binary);
//!   * acceptance matches the std.unicode.utf8ValidateSlice oracle exactly:
//!     malformed input is refused (error.InvalidUtf8 / fail-closed value),
//!     valid input is never refused as malformed;
//!   * segmentation is lossless and boundary-safe: code points re-encode to
//!     the input, and grapheme / word / sentence pieces concatenate back to
//!     the input with every piece itself valid UTF-8;
//!   * UTF-8 -> UTF-16 -> UTF-8 and UTF-8 -> UTF-32 -> UTF-8 round trips
//!     preserve valid input and refuse malformed input.
//! The PRNG seeds are fixed, so a failure reproduces exactly.

const std = @import("std");
const testing = std.testing;
const s = @import("strings");

const n_random = 20_000;
const n_mutated = 20_000;
const default_seed: u64 = 0x5EED_1937;

const corpus = [_][]const u8{
    "a\u{FFFD}b\u{FFFD}",
    "",
    "hello, world",
    "caf\xC3\xA9", // café (NFC)
    "cafe\xCC\x81", // café (NFD)
    "\xE6\x97\xA5\xE6\x9C\xAC\xE8\xAA\x9E", // 日本語
    "\xD8\xA7\xD9\x84\xD8\xB9\xD8\xB1\xD8\xA8\xD9\x8A\xD8\xA9", // العربية
    "\xE0\xA4\xB9\xE0\xA4\xBF\xE0\xA4\x82\xE0\xA4\xA6\xE0\xA5\x80", // हिंदी
    "\xF0\x9F\xA7\x91\xF0\x9F\x8F\xBD\xE2\x80\x8D\xF0\x9F\x92\xBB", // 🧑🏽‍💻
    "\xF0\x9F\x87\xBA\xF0\x9F\x87\xA6", // 🇺🇦
    "\xED\x95\x9C\xEA\xB5\xAD\xEC\x96\xB4", // 한국어
    "\xE1\x84\x92\xE1\x85\xA1\xE1\x86\xAB", // Hangul jamo L V T
    "a\xCC\x81\xCC\xA3\xCC\x88", // stacked marks
    "\xEF\xBC\xA1\xEF\xBC\xA2", // fullwidth AB
    "\xE2\x80\xAEevil\xE2\x80\xAC", // RLO ... PDF
    "line1\r\nline2\nline3",
    "\xF4\x8F\xBF\xBF\xEF\xBF\xBF\xED\x9F\xBF\xEE\x80\x80", // boundary scalars
    "\xC2\x80\xDF\xBF\xE0\xA0\x80\xF0\x90\x80\x80",
};

fn seed() u64 {
    return default_seed;
}

fn genRandom(r: std.Random, buf: []u8) []u8 {
    // Half the cases: random Unicode scalars (valid by construction, weighted
    // toward combining marks, Hangul, emoji, ZWJ and bidi controls).
    if (r.boolean()) {
        var len: usize = 0;
        const target = r.uintLessThan(usize, buf.len - 4);
        while (len < target) {
            const cp: u21 = switch (r.uintLessThan(u8, 8)) {
                0 => r.uintLessThan(u21, 0x80),
                1 => 0x300 + r.uintLessThan(u21, 0x70), // combining marks
                2 => 0xAC00 + r.uintLessThan(u21, 11172), // Hangul syllables
                3 => 0x1F300 + r.uintLessThan(u21, 0x700), // emoji
                4 => ([_]u21{ 0x200D, 0x200C, 0x202E, 0x2066, 0xFE0F, 0x1F3FB, 0x0D, 0x0A })[r.uintLessThan(usize, 8)],
                5 => 0x900 + r.uintLessThan(u21, 0x80), // Devanagari (InCB)
                else => blk: {
                    var c = r.uintLessThan(u21, 0x110000);
                    if (c >= 0xD800 and c <= 0xDFFF) c -= 0x800;
                    break :blk c;
                },
            };
            const n = std.unicode.utf8Encode(cp, buf[len..][0..4]) catch unreachable;
            len += n;
        }
        return buf[0..len];
    }
    const len = r.uintLessThan(usize, buf.len);
    // Bias toward UTF-8 structure so the decoder's deep paths are exercised.
    for (buf[0..len]) |*b| {
        b.* = switch (r.uintLessThan(u8, 8)) {
            0, 1 => r.uintLessThan(u8, 0x80),
            2, 3 => 0x80 | r.uintLessThan(u8, 0x40),
            4 => 0xC0 | r.uintLessThan(u8, 0x20),
            5 => 0xE0 | r.uintLessThan(u8, 0x10),
            6 => 0xF0 | r.uintLessThan(u8, 0x10),
            else => r.int(u8),
        };
    }
    return buf[0..len];
}

fn genMutated(r: std.Random, buf: []u8) []u8 {
    const base = corpus[r.uintLessThan(usize, corpus.len)];
    var len = base.len;
    @memcpy(buf[0..len], base);
    const n_mut = 1 + r.uintLessThan(usize, 3);
    for (0..n_mut) |_| {
        switch (r.uintLessThan(u8, 6)) {
            0 => if (len > 0) { // flip a bit
                buf[r.uintLessThan(usize, len)] ^= @as(u8, 1) << r.int(u3);
            },
            1 => if (len > 0) { // truncate (cuts mid-sequence)
                len = r.uintLessThan(usize, len);
            },
            2 => if (len < buf.len - 1) { // insert a random byte
                const at = r.uintAtMost(usize, len);
                std.mem.copyBackwards(u8, buf[at + 1 .. len + 1], buf[at..len]);
                buf[at] = r.int(u8);
                len += 1;
            },
            3 => if (len > 0) { // delete a byte
                const at = r.uintLessThan(usize, len);
                std.mem.copyForwards(u8, buf[at .. len - 1], buf[at + 1 .. len]);
                len -= 1;
            },
            4 => if (len + 2 < buf.len) { // splice an overlong '/' or a surrogate
                const evil = [_][]const u8{ "\xC0\xAF", "\xED\xA0\x80", "\xF4\x90\x80\x80", "\xE0\x80\xAF" };
                const e = evil[r.uintLessThan(usize, evil.len)];
                if (len + e.len <= buf.len) {
                    const at = r.uintAtMost(usize, len);
                    std.mem.copyBackwards(u8, buf[at + e.len .. len + e.len], buf[at..len]);
                    @memcpy(buf[at..][0..e.len], e);
                    len += e.len;
                }
            },
            else => if (len > 0) { // replace a byte
                buf[r.uintLessThan(usize, len)] = r.int(u8);
            },
        }
    }
    return buf[0..len];
}

fn concatEquals(input: []const u8, pieces: anytype) !void {
    var it = pieces;
    var off: usize = 0;
    while (it.next()) |p| {
        try testing.expect(p.len > 0);
        try testing.expect(std.unicode.utf8ValidateSlice(p));
        try testing.expectEqualSlices(u8, input[off..][0..p.len], p);
        off += p.len;
    }
    try testing.expectEqual(input.len, off);
}

fn checkOne(gpa: std.mem.Allocator, x: []const u8) !void {
    const valid = std.unicode.utf8ValidateSlice(x);

    // Validators agree with the oracle.
    try testing.expectEqual(valid, s.utf8.isValid(x));
    try testing.expectEqual(valid, s.isValidUtf8(x));
    try testing.expectEqual(valid, s.types.strict_utf8.isValid(x));
    try testing.expectEqual(valid, s.countCodepoints(x) != null);
    try testing.expectEqual(valid, s.countGraphemes(x) != null);

    // Iterators: refuse iff malformed; lossless when valid.
    if (s.utf8.iterator(x)) |it_const| {
        try testing.expect(valid);
        var it = it_const;
        var buf: [4]u8 = undefined;
        var off: usize = 0;
        while (it.next()) |cp| {
            const n = try std.unicode.utf8Encode(cp, &buf);
            try testing.expectEqualSlices(u8, x[off..][0..n], buf[0..n]);
            off += n;
        }
        try testing.expectEqual(x.len, off);
        try testing.expectEqual(@as(?usize, null), it.invalid_at);
    } else |e| {
        try testing.expectEqual(error.InvalidUtf8, e);
        try testing.expect(!valid);
    }

    if (s.grapheme.iterator(x)) |it| try concatEquals(x, it) else |e| {
        try testing.expectEqual(error.InvalidUtf8, e);
        try testing.expect(!valid);
    }
    if (s.word.iterator(x)) |it| try concatEquals(x, it) else |e| {
        try testing.expectEqual(error.InvalidUtf8, e);
        try testing.expect(!valid);
    }
    if (s.sentence.iterator(x)) |it| try concatEquals(x, it) else |e| {
        try testing.expectEqual(error.InvalidUtf8, e);
        try testing.expect(!valid);
    }
    if (s.line_break.lineBreakIterator(x)) |it_const| {
        try testing.expect(valid);
        var it = it_const;
        var last: usize = 0;
        while (it.next()) |b| {
            try testing.expect(b.pos > last and b.pos <= x.len);
            // Boundary-safe: never splits a code point.
            try testing.expect(b.pos == x.len or (x[b.pos] & 0xC0) != 0x80);
            last = b.pos;
        }
    } else |e| {
        try testing.expectEqual(error.InvalidUtf8, e);
        try testing.expect(!valid);
    }
    if (s.iterator.codepointsReverse(x)) |it_const| {
        try testing.expect(valid);
        var it = it_const;
        var n: usize = 0;
        while (it.next()) |_| n += 1;
        try testing.expectEqual(s.countCodepoints(x).?, n);
    } else |e| {
        try testing.expectEqual(error.InvalidUtf8, e);
        try testing.expect(!valid);
    }

    // Normalization: refuse malformed; for valid input the result is valid,
    // idempotent, recognised by isNormalized, and identical through the
    // allocation-free entry point.
    inline for (.{ .nfc, .nfd, .nfkc, .nfkd }) |form| {
        if (s.normalization.normalize(gpa, x, form)) |out| {
            defer gpa.free(out);
            try testing.expect(valid);
            try testing.expect(std.unicode.utf8ValidateSlice(out));
            const again = try s.normalization.normalize(gpa, out, form);
            defer gpa.free(again);
            try testing.expectEqualSlices(u8, out, again);
            try testing.expect(s.normalization.isNormalized(out, form));
            var ob: [4096]u8 = undefined;
            try testing.expectEqualSlices(u8, out, try s.normalization.normalizeInto(x, form, &ob));
        } else |e| {
            try testing.expect(!valid);
            try testing.expectEqual(error.InvalidUtf8, e);
        }
    }
    if (valid) {
        // NFC(NFD(x)) == NFC(x) and NFKC(NFKD(x)) == NFKC(x).
        const d = try s.normalization.normalize(gpa, x, .nfd);
        defer gpa.free(d);
        const c1 = try s.normalization.normalize(gpa, x, .nfc);
        defer gpa.free(c1);
        const c2 = try s.normalization.normalize(gpa, d, .nfc);
        defer gpa.free(c2);
        try testing.expectEqualSlices(u8, c1, c2);
        // toNFKC_Casefold is idempotent.
        const f1 = try s.normalization.toNfkcCasefold(gpa, x);
        defer gpa.free(f1);
        const f2 = try s.normalization.toNfkcCasefold(gpa, f1);
        defer gpa.free(f2);
        try testing.expectEqualSlices(u8, f1, f2);
    } else {
        try testing.expectError(error.InvalidUtf8, s.normalization.toNfkcCasefold(gpa, x));
    }

    // UTS #39: never panics; refuses malformed input; a string is
    // confusable with itself; the skeleton is in NFD.
    const sec = s.security;
    if (valid) {
        const sk = try sec.skeleton(gpa, x);
        defer gpa.free(sk);
        try testing.expect(s.normalization.isNormalized(sk, .nfd));
        try testing.expect(try sec.areConfusable(gpa, x, x));
        const level = try sec.restrictionLevel(x);
        const single = try sec.isSingleScript(x);
        try testing.expectEqual(!single, try sec.isMixedScript(x));
        if (level == .ascii_only or level == .single_script) try testing.expect(single);
        _ = try sec.hasMixedNumbers(x);
    } else {
        try testing.expectError(error.InvalidUtf8, sec.skeleton(gpa, x));
        try testing.expectError(error.InvalidUtf8, sec.restrictionLevel(x));
        try testing.expectError(error.InvalidUtf8, sec.isMixedScript(x));
        try testing.expectError(error.InvalidUtf8, sec.hasMixedNumbers(x));
    }
    inline for (.{ s.case.toLowerString, s.case.toUpperString, s.case.toTitleString }) |f| {
        if (f(gpa, x)) |out| {
            defer gpa.free(out);
            try testing.expect(valid);
            try testing.expect(std.unicode.utf8ValidateSlice(out));
        } else |e| {
            try testing.expect(!valid);
            try testing.expectEqual(error.InvalidUtf8, e);
        }
    }

    // Round trips preserve valid input and refuse malformed input.
    if (s.transcoding.utf8ToUtf16(gpa, x, .little)) |u16s| {
        defer gpa.free(u16s);
        try testing.expect(valid);
        const back = try s.transcoding.utf16ToUtf8(gpa, u16s, .little);
        defer gpa.free(back);
        try testing.expectEqualSlices(u8, x, back);
    } else |e| {
        try testing.expect(!valid);
        try testing.expectEqual(error.InvalidUtf8, e);
    }
    if (s.transcoding.utf8ToUtf32(gpa, x, .big)) |u32s| {
        defer gpa.free(u32s);
        try testing.expect(valid);
        const back = try s.transcoding.utf32ToUtf8(gpa, u32s, .big);
        defer gpa.free(back);
        try testing.expectEqualSlices(u8, x, back);
    } else |e| {
        try testing.expect(!valid);
        try testing.expectEqual(error.InvalidUtf8, e);
    }

    try checkWidth(x, valid);
    try checkLegacy(gpa, x, valid);
    try checkBidi(gpa, x, valid);
    try checkIdna(gpa, x, valid);

    // Predicates fail closed on malformed input.
    if (!valid) {
        try testing.expect(!s.normalization.isNormalized(x, .nfc));
        try testing.expect(!s.case.equalsIgnoreCase(x, x));
        try testing.expect(!s.collation.equals(x, x, .{}));
        try testing.expect(s.bidi.containsSuspiciousBidiChars(x));
        try testing.expect(s.scripts.isMixedScript(x));
        try testing.expect(!s.identifier.isValidIdentifier(x));
    } else {
        try testing.expect(s.case.equalsIgnoreCase(x, x));
    }
}

test "fuzz: 20k random byte strings through every text API" {
    var prng = std.Random.DefaultPrng.init(seed());
    const r = prng.random();
    var buf: [96]u8 = undefined;
    var n_valid: usize = 0;
    for (0..n_random) |_| {
        const x = genRandom(r, &buf);
        if (std.unicode.utf8ValidateSlice(x)) n_valid += 1;
        try checkOne(testing.allocator, x);
    }
    // The generator must exercise both sides of the contract.
    try testing.expect(n_valid > 500 and n_valid < n_random - 500);
}

test "fuzz: 20k mutations of a multilingual corpus through every text API" {
    var prng = std.Random.DefaultPrng.init(seed() ^ 0x4D55_5441);
    const r = prng.random();
    var buf: [128]u8 = undefined;
    var n_valid: usize = 0;
    for (0..n_mutated) |_| {
        const x = genMutated(r, &buf);
        if (std.unicode.utf8ValidateSlice(x)) n_valid += 1;
        try checkOne(testing.allocator, x);
    }
    try testing.expect(n_valid > 500 and n_valid < n_mutated - 500);
}

test "fuzz: the valid corpus itself is accepted losslessly" {
    for (corpus) |x| try checkOne(testing.allocator, x);
}

fn hasControl(x: []const u8) bool {
    var it = std.unicode.Utf8View.initUnchecked(x).iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp < 0x20 or (cp >= 0x7F and cp < 0xA0) or cp == 0x2028 or cp == 0x2029) return true;
    }
    return false;
}

/// UAX #11 width (FREYA-1941): refuses malformed UTF-8 and controls; a
/// cluster is 0..2 cells; ambiguous-wide never narrows anything.
fn checkWidth(x: []const u8, valid: bool) !void {
    const narrow = s.width.stringWidth(x, .{}) catch |e| {
        if (!valid) return testing.expectEqual(error.InvalidUtf8, e);
        try testing.expectEqual(error.ControlCharacter, e);
        return testing.expect(hasControl(x));
    };
    try testing.expect(valid);
    try testing.expect(!hasControl(x));
    const wide = try s.width.stringWidth(x, .{ .ambiguous_wide = true });
    try testing.expect(wide >= narrow);
    try testing.expect(wide <= 2 * (s.countGraphemes(x) orelse unreachable));
}

/// Legacy codecs: strict encode refuses malformed UTF-8 and unmappable
/// characters and otherwise round-trips exactly; strict decode yields valid
/// UTF-8 or InvalidSequence; replacement decode always yields valid UTF-8.
fn checkLegacyCodec(gpa: std.mem.Allocator, enc: anytype, x: []const u8, valid: bool) !void {
    if (enc.encode(gpa, x)) |bytes| {
        defer gpa.free(bytes);
        try testing.expect(valid);
        const back = try enc.decode(gpa, bytes);
        defer gpa.free(back);
        try testing.expectEqualStrings(x, back);
    } else |e| {
        if (!valid) try testing.expectEqual(error.InvalidUtf8, e) else try testing.expectEqual(error.UnmappableCharacter, e);
    }
    if (enc.decode(gpa, x)) |out| {
        defer gpa.free(out);
        try testing.expect(std.unicode.utf8ValidateSlice(out));
    } else |e| try testing.expectEqual(error.InvalidSequence, e);
    const lossy = try enc.decodeWithReplacement(gpa, x);
    defer gpa.free(lossy);
    try testing.expect(std.unicode.utf8ValidateSlice(lossy));
}

fn checkLegacy(gpa: std.mem.Allocator, x: []const u8, valid: bool) !void {
    const L = s.windows_codepage.CodePage;
    for ([_]L{ .CP1252, .CP1251, .CP1253 }) |c| try checkLegacyCodec(gpa, c, x, valid);
    for ([_]s.iso8859.ISO8859{ .Latin1, .Latin2, .Greek, .Thai }) |c| try checkLegacyCodec(gpa, c, x, valid);
    for ([_]s.chinese_encoding.ChineseEncoding{ .GB2312, .GBK, .GB18030 }) |c| try checkLegacyCodec(gpa, c, x, valid);
    for ([_]s.japanese_encoding.JapaneseEncoding{ .ShiftJIS, .EUCJP }) |c| try checkLegacyCodec(gpa, c, x, valid);
    for ([_]s.korean_encoding.KoreanEncoding{ .EUCKR, .CP949 }) |c| try checkLegacyCodec(gpa, c, x, valid);
    for ([_]s.big5.Big5Encoding{ .Big5, .Big5HKSCS }) |c| try checkLegacyCodec(gpa, c, x, valid);
}

/// UAX #9 (FREYA-1942): strict refusal; one level per code point; the
/// visual order is a permutation of the elements not removed by X9.
fn checkBidi(gpa: std.mem.Allocator, x: []const u8, valid: bool) !void {
    for ([_]s.bidi.Paragraph{ .auto, .ltr, .rtl }) |p| {
        var r = s.bidi.resolve(gpa, x, p) catch |e| {
            try testing.expect(!valid);
            return testing.expectEqual(error.InvalidUtf8, e);
        };
        defer r.deinit(gpa);
        try testing.expect(valid);
        try testing.expectEqual(s.countCodepoints(x).?, r.levels.len);
        if (p == .ltr) try testing.expectEqual(@as(u8, 0), r.paragraph_level);
        if (p == .rtl) try testing.expectEqual(@as(u8, 1), r.paragraph_level);
        var kept: usize = 0;
        for (r.levels) |l| {
            if (l == s.bidi.removed) continue;
            try testing.expect(l <= s.bidi.max_depth + 1);
            kept += 1;
        }
        const order = try r.visualOrder(gpa);
        defer gpa.free(order);
        try testing.expectEqual(kept, order.len);
        const seen = try gpa.alloc(bool, r.levels.len);
        defer gpa.free(seen);
        @memset(seen, false);
        for (order) |i| {
            try testing.expect(r.levels[i] != s.bidi.removed and !seen[i]);
            seen[i] = true;
        }
    }
}

/// UTS #46 (FREYA-1942): toAscii output is ASCII without path syntax,
/// idempotent, and round-trips through toUnicode.
fn checkIdna(gpa: std.mem.Allocator, x: []const u8, valid: bool) !void {
    if (s.idna.toUnicodeReport(gpa, x, .{})) |r_const| {
        var r = r_const;
        r.deinit(gpa);
        try testing.expect(valid);
    } else |e| switch (e) {
        error.InvalidUtf8 => try testing.expect(!valid),
        else => return e,
    }
    const a = s.idna.toAscii(gpa, x, .{}) catch |e| {
        return testing.expectEqual(error.InvalidDomain, e);
    };
    defer gpa.free(a);
    try testing.expect(valid);
    for (a) |c| {
        try testing.expect(c > 0 and c < 0x80);
        try testing.expect(c != '/' and c != '\\');
    }
    const again = try s.idna.toAscii(gpa, a, .{});
    defer gpa.free(again);
    try testing.expectEqualStrings(a, again);
    const u = try s.idna.toUnicode(gpa, a, .{});
    defer gpa.free(u);
    const back = try s.idna.toAscii(gpa, u, .{});
    defer gpa.free(back);
    try testing.expectEqualStrings(a, back);
}
