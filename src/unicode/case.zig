// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! Unicode case mapping and folding (UAX #29, SpecialCasing.txt).
//!
//! This module provides Unicode-aware case conversion operations
//! including uppercase, lowercase, titlecase, and case folding.

const std = @import("std");
const types = @import("types");
const codepoint_mod = @import("codepoint");
const categories = @import("categories");
const simd = @import("simd");
const ucd_case = @import("ucd_case");

pub const Codepoint = types.Codepoint;
pub const CaseType = types.CaseType;
pub const StringError = types.StringError;

/// Gets the case type of a code point
pub fn getCaseType(cp: Codepoint) CaseType {
    const cat = categories.getCategory(cp);
    return switch (cat) {
        .Lu => .upper,
        .Ll => .lower,
        .Lt => .title,
        else => .none,
    };
}

/// Simple lowercase mapping (UnicodeData.txt field 13).
pub fn toLower(cp: Codepoint) Codepoint {
    if (cp < 0x80) return if (cp >= 'A' and cp <= 'Z') cp + 32 else cp;
    return lookupPair(&ucd_case.simple_lower, cp) orelse cp;
}

/// Simple uppercase mapping (UnicodeData.txt field 12).
pub fn toUpper(cp: Codepoint) Codepoint {
    if (cp < 0x80) return if (cp >= 'a' and cp <= 'z') cp - 32 else cp;
    return lookupPair(&ucd_case.simple_upper, cp) orelse cp;
}

/// Simple titlecase mapping (UnicodeData.txt field 14, else field 12).
pub fn toTitle(cp: Codepoint) Codepoint {
    if (cp < 0x80) return if (cp >= 'a' and cp <= 'z') cp - 32 else cp;
    return lookupPair(&ucd_case.simple_title, cp) orelse cp;
}

/// Simple case folding (CaseFolding.txt status C + S). One code point in,
/// one out. For comparisons use `caseFoldFull`, which also applies the
/// one-to-many status F foldings (for example U+00DF -> "ss").
pub fn caseFold(cp: Codepoint) Codepoint {
    if (cp < 0x80) return if (cp >= 'A' and cp <= 'Z') cp + 32 else cp;
    return lookupPair(&ucd_case.fold_simple, cp) orelse cp;
}

/// Full case folding (CaseFolding.txt status C + F): writes 1-3 code points
/// into `buf` and returns them.
pub fn caseFoldFull(cp: Codepoint, buf: *[3]Codepoint) []const Codepoint {
    if (cp >= 0x80) if (lookupMulti(&ucd_case.fold_full, cp)) |m| return copyOut(m, buf);
    buf[0] = caseFold(cp);
    return buf[0..1];
}

/// Full lowercase mapping: unconditional SpecialCasing.txt entries, else
/// the simple mapping. Context- and language-dependent rules (Final_Sigma,
/// tr/az/lt) are not applied.
pub fn toLowerFull(cp: Codepoint, buf: *[3]Codepoint) []const Codepoint {
    if (cp >= 0x80) if (lookupMulti(&ucd_case.full_lower, cp)) |m| return copyOut(m, buf);
    buf[0] = toLower(cp);
    return buf[0..1];
}

/// Full uppercase mapping (for example U+00DF -> "SS"); see `toLowerFull`.
pub fn toUpperFull(cp: Codepoint, buf: *[3]Codepoint) []const Codepoint {
    if (cp >= 0x80) if (lookupMulti(&ucd_case.full_upper, cp)) |m| return copyOut(m, buf);
    buf[0] = toUpper(cp);
    return buf[0..1];
}

/// Full titlecase mapping; see `toLowerFull`.
pub fn toTitleFull(cp: Codepoint, buf: *[3]Codepoint) []const Codepoint {
    if (cp >= 0x80) if (lookupMulti(&ucd_case.full_title, cp)) |m| return copyOut(m, buf);
    buf[0] = toTitle(cp);
    return buf[0..1];
}

fn lookupPair(table: []const ucd_case.Pair, cp: Codepoint) ?Codepoint {
    var lo: usize = 0;
    var hi: usize = table.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (table[mid].cp == cp) return table[mid].to;
        if (table[mid].cp < cp) lo = mid + 1 else hi = mid;
    }
    return null;
}

fn lookupMulti(table: []const ucd_case.Multi, cp: Codepoint) ?[]const Codepoint {
    var lo: usize = 0;
    var hi: usize = table.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const e = table[mid];
        if (e.cp == cp) return ucd_case.pool[e.off..][0..e.len];
        if (e.cp < cp) lo = mid + 1 else hi = mid;
    }
    return null;
}

fn copyOut(m: []const Codepoint, buf: *[3]Codepoint) []const Codepoint {
    @memcpy(buf[0..m.len], m);
    return buf[0..m.len];
}

/// NFKC_Casefold mapping of a single code point (DerivedNormalizationProps
/// NFKC_CF). Returns the mapped code points; the empty slice means the code
/// point is removed (for example default ignorables). The full
/// toNFKC_Casefold(X) is NFC(map(NFD(X))). See normalization.
pub fn nfkcCasefoldMapping(cp: Codepoint, buf: *[1]Codepoint) []const Codepoint {
    if (cp < 0x80) {
        buf[0] = if (cp >= 'A' and cp <= 'Z') cp + 32 else cp;
        return buf[0..1];
    }
    if (lookupMulti(&ucd_case.nfkc_cf, cp)) |m| return m;
    for (ucd_case.nfkc_cf_empty) |r| {
        if (cp < r.lo) break;
        if (cp <= r.hi) return buf[0..0];
    }
    buf[0] = cp;
    return buf[0..1];
}

/// Writes the full case folding of `input` into `out` without allocating.
/// error.InvalidUtf8 on malformed input, error.NoSpaceLeft if `out` is too
/// small. Full folding can grow text up to 3x code points.
pub fn caseFoldInto(input: []const u8, out: []u8) error{ InvalidUtf8, NoSpaceLeft }![]u8 {
    var it = try types.strict_utf8.Iterator.init(input);
    var n: usize = 0;
    var fb: [3]Codepoint = undefined;
    while (it.next()) |cp| {
        for (caseFoldFull(cp, &fb)) |f| {
            var eb: [4]u8 = undefined;
            const e = codepoint_mod.encodeUtf8(f, &eb);
            if (n + e.len > out.len) return error.NoSpaceLeft;
            @memcpy(out[n..][0..e.len], e);
            n += e.len;
        }
    }
    return out[0..n];
}

/// Allocating full case folding of `input` (CaseFolding.txt C + F).
pub fn caseFoldString(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    const out = try allocator.alloc(u8, input.len * 3);
    errdefer allocator.free(out);
    const r = try caseFoldInto(input, out);
    return allocator.realloc(out, r.len);
}

/// Checks if two code points are equal when case-folded
pub fn equalsCaseFold(a: Codepoint, b: Codepoint) bool {
    return caseFold(a) == caseFold(b);
}

/// Converts a UTF-8 string to lowercase
pub fn toLowerString(allocator: std.mem.Allocator, utf8: []const u8) ![]u8 {
    // SIMD-accelerated ASCII fast-path: use vectorized check and conversion
    // when all bytes are < 0x80, avoiding UTF-8 codepoint decoding overhead.
    if (simd.isAllAscii(utf8)) {
        const result = try allocator.alloc(u8, utf8.len);
        simd.toLowerAscii(result, utf8);
        return result;
    }

    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    try result.ensureTotalCapacity(allocator, utf8.len);

    var iter = try types.strict_utf8.Iterator.init(utf8);
    var buf: [4]u8 = undefined;

    var fb: [3]Codepoint = undefined;
    while (iter.next()) |cp| {
        for (toLowerFull(cp, &fb)) |m| try result.appendSlice(allocator, codepoint_mod.encodeUtf8(m, &buf));
    }

    return result.toOwnedSlice(allocator);
}

/// Converts a UTF-8 string to uppercase
pub fn toUpperString(allocator: std.mem.Allocator, utf8: []const u8) ![]u8 {
    // SIMD-accelerated ASCII fast-path: use vectorized check and conversion
    // when all bytes are < 0x80, avoiding UTF-8 codepoint decoding overhead.
    if (simd.isAllAscii(utf8)) {
        const result = try allocator.alloc(u8, utf8.len);
        simd.toUpperAscii(result, utf8);
        return result;
    }

    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    try result.ensureTotalCapacity(allocator, utf8.len);

    var iter = try types.strict_utf8.Iterator.init(utf8);
    var buf: [4]u8 = undefined;

    var fb: [3]Codepoint = undefined;
    while (iter.next()) |cp| {
        for (toUpperFull(cp, &fb)) |m| try result.appendSlice(allocator, codepoint_mod.encodeUtf8(m, &buf));
    }

    return result.toOwnedSlice(allocator);
}

/// Converts a UTF-8 string to titlecase
pub fn toTitleString(allocator: std.mem.Allocator, utf8: []const u8) ![]u8 {
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    try result.ensureTotalCapacity(allocator, utf8.len);

    var iter = try types.strict_utf8.Iterator.init(utf8);
    var buf: [4]u8 = undefined;
    var at_word_start = true;

    while (iter.next()) |cp| {
        var fb: [3]Codepoint = undefined;
        const converted = if (at_word_start and categories.isLetter(cp))
            toTitleFull(cp, &fb)
        else
            toLowerFull(cp, &fb);
        for (converted) |m| try result.appendSlice(allocator, codepoint_mod.encodeUtf8(m, &buf));

        // Update word boundary tracking
        at_word_start = categories.isWhitespace(cp) or categories.isPunctuation(cp);
    }

    return result.toOwnedSlice(allocator);
}

/// Compares two strings case-insensitively. If either input is not valid
/// UTF-8 no folding is applied and the raw bytes are compared.
pub fn compareIgnoreCase(a: []const u8, b: []const u8) std.math.Order {
    var fa = FoldStream.init(a) catch return std.mem.order(u8, a, b);
    var fbs = FoldStream.init(b) catch return std.mem.order(u8, a, b);
    while (true) {
        const x = fa.next();
        const y = fbs.next();
        if (x == null and y == null) return .eq;
        if (x == null) return .lt;
        if (y == null) return .gt;
        if (x.? < y.?) return .lt;
        if (x.? > y.?) return .gt;
    }
}

/// Streams the full case folding (C + F) of valid UTF-8, one code point at a
/// time, without allocating.
const FoldStream = struct {
    it: types.strict_utf8.Iterator,
    buf: [3]Codepoint = undefined,
    pending: []const Codepoint = &.{},

    fn init(s: []const u8) error{InvalidUtf8}!FoldStream {
        return .{ .it = try types.strict_utf8.Iterator.init(s) };
    }

    fn next(self: *FoldStream) ?Codepoint {
        if (self.pending.len == 0) {
            const cp = self.it.next() orelse return null;
            self.pending = caseFoldFull(cp, &self.buf);
        }
        const c = self.pending[0];
        self.pending = self.pending[1..];
        return c;
    }
};

/// Checks if two strings are equal when case-folded
/// Fails closed: returns false if either input is not valid UTF-8.
pub fn equalsIgnoreCase(a: []const u8, b: []const u8) bool {
    if (!types.strict_utf8.isValid(a) or !types.strict_utf8.isValid(b)) return false;
    return compareIgnoreCase(a, b) == .eq;
}

test "case type detection" {
    const testing = std.testing;

    try testing.expectEqual(CaseType.upper, getCaseType('A'));
    try testing.expectEqual(CaseType.lower, getCaseType('a'));
    try testing.expectEqual(CaseType.none, getCaseType('5'));
    try testing.expectEqual(CaseType.upper, getCaseType(0x0391)); // Greek Alpha
    try testing.expectEqual(CaseType.lower, getCaseType(0x03B1)); // Greek alpha
}

test "toLower" {
    const testing = std.testing;

    try testing.expectEqual(@as(Codepoint, 'a'), toLower('A'));
    try testing.expectEqual(@as(Codepoint, 'z'), toLower('Z'));
    try testing.expectEqual(@as(Codepoint, 'a'), toLower('a'));
    try testing.expectEqual(@as(Codepoint, 0x00E9), toLower(0x00C9)); // É -> é
    try testing.expectEqual(@as(Codepoint, 0x03B1), toLower(0x0391)); // Greek
}

test "toUpper" {
    const testing = std.testing;

    try testing.expectEqual(@as(Codepoint, 'A'), toUpper('a'));
    try testing.expectEqual(@as(Codepoint, 'Z'), toUpper('z'));
    try testing.expectEqual(@as(Codepoint, 'A'), toUpper('A'));
    try testing.expectEqual(@as(Codepoint, 0x00C9), toUpper(0x00E9)); // é -> É
}

test "caseFold" {
    const testing = std.testing;

    try testing.expectEqual(@as(Codepoint, 'a'), caseFold('A'));
    try testing.expectEqual(@as(Codepoint, 'a'), caseFold('a'));
    try testing.expectEqual(@as(Codepoint, 0x006B), caseFold(0x212A)); // Kelvin -> k
}

test "equalsIgnoreCase" {
    const testing = std.testing;

    try testing.expect(equalsIgnoreCase("Hello", "HELLO"));
    try testing.expect(equalsIgnoreCase("Hello", "hello"));
    try testing.expect(!equalsIgnoreCase("Hello", "World"));
}

test "toLowerString" {
    const testing = std.testing;

    const lower = try toLowerString(testing.allocator, "HELLO");
    defer testing.allocator.free(lower);
    try testing.expectEqualSlices(u8, "hello", lower);
}

test "toUpperString" {
    const testing = std.testing;

    const upper = try toUpperString(testing.allocator, "hello");
    defer testing.allocator.free(upper);
    try testing.expectEqualSlices(u8, "HELLO", upper);
}

test "toTitleString" {
    const testing = std.testing;

    const title = try toTitleString(testing.allocator, "hello world");
    defer testing.allocator.free(title);
    try testing.expectEqualSlices(u8, "Hello World", title);
}

test "toLowerString ASCII fast-path" {
    const testing = std.testing;

    // Pure ASCII uppercase
    const r1 = try toLowerString(testing.allocator, "HELLO WORLD 123!");
    defer testing.allocator.free(r1);
    try testing.expectEqualSlices(u8, "hello world 123!", r1);

    // Already lowercase ASCII
    const r2 = try toLowerString(testing.allocator, "already lower");
    defer testing.allocator.free(r2);
    try testing.expectEqualSlices(u8, "already lower", r2);

    // Mixed case ASCII
    const r3 = try toLowerString(testing.allocator, "HeLLo WoRLd");
    defer testing.allocator.free(r3);
    try testing.expectEqualSlices(u8, "hello world", r3);

    // Empty string
    const r4 = try toLowerString(testing.allocator, "");
    defer testing.allocator.free(r4);
    try testing.expectEqualSlices(u8, "", r4);

    // ASCII with digits and punctuation
    const r5 = try toLowerString(testing.allocator, "ABC-123_DEF.GHI");
    defer testing.allocator.free(r5);
    try testing.expectEqualSlices(u8, "abc-123_def.ghi", r5);

    // Non-ASCII falls through to codepoint path (verify correctness)
    const r6 = try toLowerString(testing.allocator, "CAF\xc3\x89");
    defer testing.allocator.free(r6);
    try testing.expectEqualSlices(u8, "caf\xc3\xa9", r6);
}

test "toUpperString ASCII fast-path" {
    const testing = std.testing;

    // Pure ASCII lowercase
    const r1 = try toUpperString(testing.allocator, "hello world 123!");
    defer testing.allocator.free(r1);
    try testing.expectEqualSlices(u8, "HELLO WORLD 123!", r1);

    // Already uppercase ASCII
    const r2 = try toUpperString(testing.allocator, "ALREADY UPPER");
    defer testing.allocator.free(r2);
    try testing.expectEqualSlices(u8, "ALREADY UPPER", r2);

    // Mixed case ASCII
    const r3 = try toUpperString(testing.allocator, "HeLLo WoRLd");
    defer testing.allocator.free(r3);
    try testing.expectEqualSlices(u8, "HELLO WORLD", r3);

    // Empty string
    const r4 = try toUpperString(testing.allocator, "");
    defer testing.allocator.free(r4);
    try testing.expectEqualSlices(u8, "", r4);

    // ASCII with digits and punctuation
    const r5 = try toUpperString(testing.allocator, "abc-123_def.ghi");
    defer testing.allocator.free(r5);
    try testing.expectEqualSlices(u8, "ABC-123_DEF.GHI", r5);

    // Non-ASCII falls through to codepoint path (verify correctness)
    const r6 = try toUpperString(testing.allocator, "caf\xc3\xa9");
    defer testing.allocator.free(r6);
    try testing.expectEqualSlices(u8, "CAF\xc3\x89", r6);
}

test "toLowerString SIMD fast-path with large ASCII input" {
    const testing = std.testing;

    // 128 bytes of ASCII uppercase - large enough to exercise SIMD vector paths
    const input = "ABCDEFGHIJKLMNOPQRSTUVWXYZ" ++ "ABCDEFGHIJKLMNOPQRSTUVWXYZ" ++
        "ABCDEFGHIJKLMNOPQRSTUVWXYZ" ++ "ABCDEFGHIJKLMNOPQRSTUVWXYZ" ++
        "ABCDEFGHIJKLMNOPQRSTUVWXYZ" ++ "AB";
    const expected = "abcdefghijklmnopqrstuvwxyz" ++ "abcdefghijklmnopqrstuvwxyz" ++
        "abcdefghijklmnopqrstuvwxyz" ++ "abcdefghijklmnopqrstuvwxyz" ++
        "abcdefghijklmnopqrstuvwxyz" ++ "ab";

    try testing.expectEqual(@as(usize, 132), input.len);

    const result = try toLowerString(testing.allocator, input);
    defer testing.allocator.free(result);
    try testing.expectEqualSlices(u8, expected, result);

    // Mixed case large ASCII input
    const mixed = "Hello World! This Is A Long ASCII String That Should Trigger SIMD Processing In The Fast Path 1234567890!!";
    const mixed_lower = "hello world! this is a long ascii string that should trigger simd processing in the fast path 1234567890!!";

    const r2 = try toLowerString(testing.allocator, mixed);
    defer testing.allocator.free(r2);
    try testing.expectEqualSlices(u8, mixed_lower, r2);
}

test "toUpperString SIMD fast-path with large ASCII input" {
    const testing = std.testing;

    // 128 bytes of ASCII lowercase - large enough to exercise SIMD vector paths
    const input = "abcdefghijklmnopqrstuvwxyz" ++ "abcdefghijklmnopqrstuvwxyz" ++
        "abcdefghijklmnopqrstuvwxyz" ++ "abcdefghijklmnopqrstuvwxyz" ++
        "abcdefghijklmnopqrstuvwxyz" ++ "ab";
    const expected = "ABCDEFGHIJKLMNOPQRSTUVWXYZ" ++ "ABCDEFGHIJKLMNOPQRSTUVWXYZ" ++
        "ABCDEFGHIJKLMNOPQRSTUVWXYZ" ++ "ABCDEFGHIJKLMNOPQRSTUVWXYZ" ++
        "ABCDEFGHIJKLMNOPQRSTUVWXYZ" ++ "AB";

    try testing.expectEqual(@as(usize, 132), input.len);

    const result = try toUpperString(testing.allocator, input);
    defer testing.allocator.free(result);
    try testing.expectEqualSlices(u8, expected, result);

    // Mixed case large ASCII input
    const mixed = "Hello World! This Is A Long ASCII String That Should Trigger SIMD Processing In The Fast Path 1234567890!!";
    const mixed_upper = "HELLO WORLD! THIS IS A LONG ASCII STRING THAT SHOULD TRIGGER SIMD PROCESSING IN THE FAST PATH 1234567890!!";

    const r2 = try toUpperString(testing.allocator, mixed);
    defer testing.allocator.free(r2);
    try testing.expectEqualSlices(u8, mixed_upper, r2);
}

test "SIMD integration: isAllAscii correctly detects non-ASCII" {
    const testing = std.testing;

    // Verify that non-ASCII input correctly falls through to Unicode path
    // This tests the simd.isAllAscii integration point
    const non_ascii = "Hello \xc3\xa9 World with non-ASCII that is long enough to potentially trigger SIMD checks if it were ASCII!!";
    const lower = try toLowerString(testing.allocator, non_ascii);
    defer testing.allocator.free(lower);
    // The \xc3\xa9 is e-acute (U+00E9), already lowercase
    try testing.expectEqualSlices(u8, "hello \xc3\xa9 world with non-ascii that is long enough to potentially trigger simd checks if it were ascii!!", lower);
}
