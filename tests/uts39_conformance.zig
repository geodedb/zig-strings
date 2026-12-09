// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2026 CodePros

//! UTS #39 (Unicode Security Mechanisms) conformance, run under plain
//! `zig build test` (FREYA-1940).
//!
//! The files under tests/ucd/security/ and tests/ucd/ScriptExtensions.txt
//! are the unmodified Unicode 17.0.0 data files. Every entry must match
//! exactly.

const std = @import("std");
const testing = std.testing;
const s = @import("strings");
const sec = s.security;

fn dataLines(text: []const u8) std.mem.SplitIterator(u8, .scalar) {
    return std.mem.splitScalar(u8, text, '\n');
}

/// Strips the comment and surrounding space; returns null for empty lines.
fn content(raw: []const u8) ?[]const u8 {
    const line = std.mem.trim(u8, raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len], " \t\r");
    return if (line.len == 0) null else line;
}

const Range = struct { lo: u21, hi: u21 };

fn parseRange(field: []const u8) !Range {
    const f = std.mem.trim(u8, field, " \t");
    if (std.mem.indexOf(u8, f, "..")) |i| {
        return .{ .lo = try std.fmt.parseInt(u21, f[0..i], 16), .hi = try std.fmt.parseInt(u21, f[i + 2 ..], 16) };
    }
    const c = try std.fmt.parseInt(u21, f, 16);
    return .{ .lo = c, .hi = c };
}

fn utf8Of(field: []const u8, buf: []u8) ![]u8 {
    var n: usize = 0;
    var t = std.mem.tokenizeAny(u8, field, " \t");
    while (t.next()) |h| n += try std.unicode.utf8Encode(try std.fmt.parseInt(u21, h, 16), buf[n..]);
    return buf[0..n];
}

test "UTS #39: skeleton applies every confusables.txt mapping exactly" {
    // skeleton(X) = NFD(map(NFD(X))). For a source that is unchanged by
    // NFD, skeleton(source) must equal NFD(target) exactly. A source that
    // NFD decomposes is never looked up by the algorithm (its pieces are
    // mapped instead), so the line cannot be checked this way; those are
    // counted. The skeleton is not idempotent, so source and target need
    // not have equal skeletons in general.
    const a = testing.allocator;
    var total: usize = 0;
    var unused: usize = 0;
    var failed: usize = 0;
    var lines = dataLines(@embedFile("ucd/security/confusables.txt"));
    while (lines.next()) |raw| {
        const line = content(raw) orelse continue;
        var f = std.mem.splitScalar(u8, line, ';');
        var b1: [64]u8 = undefined;
        var b2: [256]u8 = undefined;
        const src = try utf8Of(f.next().?, &b1);
        const tgt = try utf8Of(f.next().?, &b2);
        total += 1;
        if (!s.normalization.isNormalized(src, .nfd)) {
            unused += 1;
            continue;
        }
        const got = try sec.skeleton(a, src);
        defer a.free(got);
        const want = try s.normalization.normalize(a, tgt, .nfd);
        defer a.free(want);
        if (!std.mem.eql(u8, got, want)) {
            failed += 1;
            if (failed <= 5) std.debug.print("confusables: {s}\n", .{line});
        }
    }
    // Unicode 17.0.0: 6565 lines, 1065 with an NFD-decomposable source.
    try testing.expectEqual(@as(usize, 6565), total);
    try testing.expectEqual(@as(usize, 1065), unused);
    try testing.expectEqual(@as(usize, 0), failed);
}

test "UTS #39: IdentifierStatus.txt is exact (Allowed; default Restricted)" {
    var allowed = try std.DynamicBitSet.initEmpty(testing.allocator, 0x110000);
    defer allowed.deinit();
    var lines = dataLines(@embedFile("ucd/security/IdentifierStatus.txt"));
    while (lines.next()) |raw| {
        const line = content(raw) orelse continue;
        var f = std.mem.splitScalar(u8, line, ';');
        const r = try parseRange(f.next().?);
        try testing.expectEqualStrings("Allowed", std.mem.trim(u8, f.next().?, " \t"));
        allowed.setRangeValue(.{ .start = r.lo, .end = @as(usize, r.hi) + 1 }, true);
    }
    try testing.expectEqual(@as(usize, 33791), allowed.count()); // 17.0.0
    var bad: usize = 0;
    var cp: u21 = 0;
    while (cp <= 0x10FFFF) : (cp += 1) {
        const want: sec.IdentifierStatus = if (allowed.isSet(cp)) .allowed else .restricted;
        if (sec.identifierStatus(cp) != want) bad += 1;
    }
    try testing.expectEqual(@as(usize, 0), bad);
}

test "UTS #39: IdentifierType.txt is exact (default Not_Character)" {
    var types = try testing.allocator.alloc(sec.IdentifierTypeSet, 0x110000);
    defer testing.allocator.free(types);
    @memset(types, .{ .not_character = true });
    var lines = dataLines(@embedFile("ucd/security/IdentifierType.txt"));
    while (lines.next()) |raw| {
        const line = content(raw) orelse continue;
        var f = std.mem.splitScalar(u8, line, ';');
        const r = try parseRange(f.next().?);
        var set: sec.IdentifierTypeSet = .{};
        var t = std.mem.tokenizeAny(u8, f.next().?, " \t");
        while (t.next()) |name| set = set.with(sec.IdentifierTypeSet.fromName(name) orelse return error.UnknownType);
        var c: usize = r.lo;
        while (c <= r.hi) : (c += 1) types[c] = set;
    }
    var bad: usize = 0;
    var cp: u21 = 0;
    while (cp <= 0x10FFFF) : (cp += 1) {
        if (!std.meta.eql(sec.identifierType(cp), types[cp])) bad += 1;
    }
    try testing.expectEqual(@as(usize, 0), bad);
}

test "UTS #39 / UAX #24: ScriptExtensions.txt is exact (default {Script})" {
    var listed = try std.DynamicBitSet.initEmpty(testing.allocator, 0x110000);
    defer listed.deinit();
    var lines = dataLines(@embedFile("ucd/ScriptExtensions.txt"));
    var bad: usize = 0;
    while (lines.next()) |raw| {
        const line = content(raw) orelse continue;
        var f = std.mem.splitScalar(u8, line, ';');
        const r = try parseRange(f.next().?);
        var want: sec.ScriptSet = .empty;
        var t = std.mem.tokenizeAny(u8, f.next().?, " \t");
        while (t.next()) |code| want.add(sec.scriptFromCode(code) orelse return error.UnknownScriptCode);
        var c: u21 = r.lo;
        while (c <= r.hi) : (c += 1) {
            listed.set(c);
            if (!sec.scriptExtensions(c).eql(want)) bad += 1;
        }
    }
    var cp: u21 = 0;
    while (cp <= 0x10FFFF) : (cp += 1) {
        if (listed.isSet(cp)) continue;
        var want: sec.ScriptSet = .empty;
        want.add(s.scripts.getScript(cp));
        if (!sec.scriptExtensions(cp).eql(want)) bad += 1;
    }
    try testing.expectEqual(@as(usize, 0), bad);
}

test "UTS #39 5.1: mixed-script detection with the augmented resolved script set" {
    const cases = [_]struct { text: []const u8, single: bool }{
        .{ .text = "Circle", .single = true },
        .{ .text = "C\u{0456}rcle", .single = false }, // Cyrillic i
        .{ .text = "\u{0421}\u{0456}r\u{0441}l\u{0435}", .single = false }, // mostly Cyrillic + Latin r, l
        .{ .text = "\u{0421}\u{0456}\u{0433}\u{0441}\u{04CF}\u{0435}", .single = true }, // all Cyrillic
        .{ .text = "\u{6771}\u{4EAC}\u{3068}\u{30AB}", .single = true }, // Han + Hiragana + Katakana: Jpan
        .{ .text = "\u{D55C}\u{6F22}", .single = true }, // Hangul + Han: Kore
        .{ .text = "\u{3105}\u{6F22}", .single = true }, // Bopomofo + Han: Hanb
        .{ .text = "\u{3068}\u{D55C}", .single = false }, // Hiragana + Hangul
        .{ .text = "123 ...", .single = true }, // Common only
        .{ .text = "a\u{0301}", .single = true }, // Inherited mark
    };
    for (cases) |c| {
        try testing.expectEqual(c.single, try sec.isSingleScript(c.text));
        try testing.expectEqual(!c.single, try sec.isMixedScript(c.text));
    }
    try testing.expectError(error.InvalidUtf8, sec.isMixedScript("\xC0\xAF"));
}

test "UTS #39 5.2: restriction levels" {
    const L = sec.RestrictionLevel;
    const cases = [_]struct { text: []const u8, level: L }{
        .{ .text = "paypal", .level = .ascii_only },
        .{ .text = "caf\u{00E9}", .level = .single_script },
        .{ .text = "\u{03B1}\u{03B2}\u{03B3}", .level = .single_script },
        .{ .text = "abc\u{6771}\u{4EAC}", .level = .highly_restrictive }, // Latin + Han
        .{ .text = "abc\u{3068}\u{6771}", .level = .highly_restrictive }, // Latin + Jpan
        .{ .text = "abc\u{D55C}", .level = .highly_restrictive }, // Latin + Hangul
        .{ .text = "abc\u{05D0}", .level = .moderately_restrictive }, // Latin + Hebrew
        .{ .text = "p\u{0430}ypal", .level = .minimally_restrictive }, // Latin + Cyrillic
        .{ .text = "abc\u{03B1}", .level = .minimally_restrictive }, // Latin + Greek
        .{ .text = "a\u{200B}b", .level = .unrestricted }, // ZWSP is Restricted
        .{ .text = "\u{FF41}", .level = .unrestricted }, // fullwidth a: Not_NFKC
    };
    for (cases) |c| {
        try testing.expectEqual(c.level, try sec.restrictionLevel(c.text));
    }
    try testing.expectError(error.InvalidUtf8, sec.restrictionLevel("a\xFF"));
}

test "UTS #39 5.3: mixed-number detection" {
    try testing.expect(!try sec.hasMixedNumbers("2026"));
    try testing.expect(!try sec.hasMixedNumbers("\u{0661}\u{0662}")); // Arabic-Indic 1 2
    try testing.expect(try sec.hasMixedNumbers("1\u{0662}")); // ASCII 1 + Arabic-Indic 2
    try testing.expect(try sec.hasMixedNumbers("\u{09E8}\u{0968}")); // Bengali 2 + Devanagari 2
    try testing.expect(!try sec.hasMixedNumbers("abc"));
}

test "UTS #39 4: skeleton examples and refusal" {
    const a = testing.allocator;
    try testing.expect(try sec.areConfusable(a, "paypal", "p\u{0430}yp\u{0430}l"));
    try testing.expect(try sec.areConfusable(a, "rn", "m"));
    try testing.expect(try sec.areConfusable(a, "\u{0441}\u{043E}\u{043E}l", "cool"));
    try testing.expect(!try sec.areConfusable(a, "paypal", "paypai"));
    try testing.expect(try sec.areConfusable(a, "x", "x"));
    try testing.expectError(error.InvalidUtf8, sec.skeleton(a, "\xED\xA0\x80"));
    try testing.expectError(error.InvalidUtf8, sec.areConfusable(a, "a", "\xC0\xAF"));
}
