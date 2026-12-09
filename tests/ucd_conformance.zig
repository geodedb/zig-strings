// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2026 CodePros

//! Full UCD conformance files, run under plain `zig build test`.
//!
//! tests/ucd/GraphemeBreakTest.txt is the unmodified Unicode file for the
//! same UCD version as the generated tables (see its header line). Every
//! line must segment exactly, with no tolerated failures.

const std = @import("std");
const testing = std.testing;
const s = @import("strings");

const grapheme_break_test = @embedFile("ucd/GraphemeBreakTest.txt");

test "UAX #29: GraphemeBreakTest.txt passes completely" {
    var lines = std.mem.splitScalar(u8, grapheme_break_test, '\n');
    var total: usize = 0;
    var failed: usize = 0;
    var line_no: usize = 0;
    while (lines.next()) |raw| {
        line_no += 1;
        const line = std.mem.trim(u8, raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len], " \t\r");
        if (line.len == 0) continue;

        var text: [128]u8 = undefined;
        var text_len: usize = 0;
        // Expected cluster boundaries as byte offsets (excluding 0).
        var want: [32]usize = undefined;
        var want_len: usize = 0;

        var toks = std.mem.tokenizeAny(u8, line, " \t");
        while (toks.next()) |tok| {
            if (std.mem.eql(u8, tok, "\xC3\xB7")) { // ÷ : break
                if (text_len > 0) {
                    want[want_len] = text_len;
                    want_len += 1;
                }
            } else if (std.mem.eql(u8, tok, "\xC3\x97")) { // × : no break
            } else {
                const cp = try std.fmt.parseInt(u21, tok, 16);
                text_len += try std.unicode.utf8Encode(cp, text[text_len..]);
            }
        }
        total += 1;

        var got: [32]usize = undefined;
        var got_len: usize = 0;
        var it = try s.grapheme.iterator(text[0..text_len]);
        var off: usize = 0;
        while (it.next()) |g| {
            off += g.len;
            got[got_len] = off;
            got_len += 1;
        }
        if (!std.mem.eql(usize, want[0..want_len], got[0..got_len])) {
            failed += 1;
            if (failed <= 10) std.debug.print("GraphemeBreakTest line {d}: {s}\n", .{ line_no, line });
        }
    }
    try testing.expect(total > 700);
    try testing.expectEqual(@as(usize, 0), failed);
}

const case_folding_txt = @embedFile("ucd/CaseFolding.txt");

fn parseCps(field: []const u8, buf: []u21) ![]u21 {
    var n: usize = 0;
    var it = std.mem.tokenizeScalar(u8, field, ' ');
    while (it.next()) |h| : (n += 1) buf[n] = try std.fmt.parseInt(u21, h, 16);
    return buf[0..n];
}

test "CaseFolding.txt: simple folding (status C + S) is exact" {
    var lines = std.mem.splitScalar(u8, case_folding_txt, '\n');
    var total: usize = 0;
    var failed: usize = 0;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len], " \t\r");
        if (line.len == 0) continue;
        var f = std.mem.splitScalar(u8, line, ';');
        const cp = try std.fmt.parseInt(u21, std.mem.trim(u8, f.next().?, " "), 16);
        const status = std.mem.trim(u8, f.next().?, " ");
        var buf: [3]u21 = undefined;
        const m = try parseCps(std.mem.trim(u8, f.next().?, " "), &buf);
        if (!(std.mem.eql(u8, status, "C") or std.mem.eql(u8, status, "S"))) continue;
        total += 1;
        if (s.case.caseFold(cp) != m[0]) {
            failed += 1;
            if (failed <= 5) std.debug.print("CaseFolding simple {X:0>4}: got {X:0>4}, want {X:0>4}\n", .{ cp, s.case.caseFold(cp), m[0] });
        }
    }
    try testing.expect(total > 1400);
    try testing.expectEqual(@as(usize, 0), failed);
}

test "full case mapping and comparison: sharp s and friends" {
    const a = testing.allocator;
    const up = try s.case.toUpperString(a, "stra\u{00DF}e");
    defer a.free(up);
    try testing.expectEqualStrings("STRASSE", up);
    try testing.expect(s.case.equalsIgnoreCase("stra\u{00DF}e", "STRASSE"));
    try testing.expect(s.case.equalsIgnoreCase("\u{FB03}", "FFI")); // ffi ligature
    try testing.expect(s.case.equalsIgnoreCase("\u{1E9E}", "ss")); // capital sharp s
    try testing.expect(s.case.equalsIgnoreCase("\u{212A}", "k")); // Kelvin sign
    try testing.expect(s.case.equalsIgnoreCase("\u{0130}", "i\u{0307}")); // I with dot above (F)
    try testing.expect(!s.case.equalsIgnoreCase("\u{0131}", "i")); // dotless i stays distinct
}

test "CaseFolding.txt: full folding (status C + F) is exact" {
    var lines = std.mem.splitScalar(u8, case_folding_txt, '\n');
    var total: usize = 0;
    var failed: usize = 0;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len], " \t\r");
        if (line.len == 0) continue;
        var f = std.mem.splitScalar(u8, line, ';');
        const cp = try std.fmt.parseInt(u21, std.mem.trim(u8, f.next().?, " "), 16);
        const status = std.mem.trim(u8, f.next().?, " ");
        var want_buf: [3]u21 = undefined;
        const want = try parseCps(std.mem.trim(u8, f.next().?, " "), &want_buf);
        if (!(std.mem.eql(u8, status, "C") or std.mem.eql(u8, status, "F"))) continue;
        total += 1;
        var got_buf: [3]u21 = undefined;
        if (!std.mem.eql(u21, want, s.case.caseFoldFull(cp, &got_buf))) failed += 1;
    }
    try testing.expect(total > 1400);
    try testing.expectEqual(@as(usize, 0), failed);
}

const special_casing_txt = @embedFile("ucd/SpecialCasing.txt");

test "SpecialCasing.txt: unconditional full mappings are exact" {
    var lines = std.mem.splitScalar(u8, special_casing_txt, '\n');
    var total: usize = 0;
    var failed: usize = 0;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len], " \t\r");
        if (line.len == 0) continue;
        var fields: [6][]const u8 = undefined;
        var nf: usize = 0;
        var f = std.mem.splitScalar(u8, line, ';');
        while (f.next()) |x| : (nf += 1) fields[nf] = std.mem.trim(u8, x, " ");
        if (nf >= 5 and fields[4].len > 0) continue; // conditional: not applied
        const cp = try std.fmt.parseInt(u21, fields[0], 16);
        var w: [3]u21 = undefined;
        var g: [3]u21 = undefined;
        total += 1;
        if (!std.mem.eql(u21, try parseCps(fields[1], &w), s.case.toLowerFull(cp, &g))) failed += 1;
        if (!std.mem.eql(u21, try parseCps(fields[2], &w), s.case.toTitleFull(cp, &g))) failed += 1;
        if (!std.mem.eql(u21, try parseCps(fields[3], &w), s.case.toUpperFull(cp, &g))) failed += 1;
    }
    try testing.expect(total > 100);
    try testing.expectEqual(@as(usize, 0), failed);
}

test "NFKC_Casefold mapping: spot checks from DerivedNormalizationProps" {
    var b: [1]u21 = undefined;
    try testing.expectEqualSlices(u21, &.{'a'}, s.case.nfkcCasefoldMapping('A', &b));
    try testing.expectEqualSlices(u21, &.{ 's', 's' }, s.case.nfkcCasefoldMapping(0x00DF, &b));
    try testing.expectEqualSlices(u21, &.{'a'}, s.case.nfkcCasefoldMapping(0xFF21, &b)); // fullwidth A
    try testing.expectEqualSlices(u21, &.{ 'f', 'f', 'i' }, s.case.nfkcCasefoldMapping(0xFB03, &b));
    try testing.expectEqualSlices(u21, &.{0x03BC}, s.case.nfkcCasefoldMapping(0x00B5, &b)); // micro sign
    try testing.expectEqualSlices(u21, &.{}, s.case.nfkcCasefoldMapping(0x200B, &b)); // ZWSP removed
    try testing.expectEqualSlices(u21, &.{}, s.case.nfkcCasefoldMapping(0x00AD, &b)); // soft hyphen removed
    try testing.expectEqualSlices(u21, &.{0x2215}, s.case.nfkcCasefoldMapping(0x2215, &b)); // division slash is NOT '/'
    try testing.expectEqualSlices(u21, &.{'/'}, s.case.nfkcCasefoldMapping(0xFF0F, &b)); // fullwidth solidus IS '/'
}

test "caseFoldInto: no allocation, bounded output, refuses malformed" {
    var out: [32]u8 = undefined;
    try testing.expectEqualStrings("strasse", try s.case.caseFoldInto("STRA\u{00DF}E", &out));
    try testing.expectError(error.NoSpaceLeft, s.case.caseFoldInto("\u{00DF}\u{00DF}", out[0..3]));
    try testing.expectError(error.InvalidUtf8, s.case.caseFoldInto("A\xC0\xAF", &out));
    const a = testing.allocator;
    const f = try s.case.caseFoldString(a, "\u{FB03}\u{0130}K");
    defer a.free(f);
    try testing.expectEqualStrings("ffii\u{0307}k", f);
}

test "fuzz: full case folding is idempotent and agrees across APIs" {
    var prng = std.Random.DefaultPrng.init(0x1939);
    const r = prng.random();
    var src: [64]u8 = undefined;
    var o1: [256]u8 = undefined;
    var o2: [768]u8 = undefined;
    for (0..20_000) |_| {
        var n: usize = 0;
        const k = r.uintLessThan(usize, 16);
        for (0..k) |_| {
            var c = r.uintLessThan(u21, if (r.boolean()) 0x2000 else 0x110000);
            if (c >= 0xD800 and c <= 0xDFFF) c = 'X';
            n += std.unicode.utf8Encode(c, src[n..]) catch unreachable;
        }
        const x = src[0..n];
        const f1 = try s.case.caseFoldInto(x, &o1);
        const f2 = try s.case.caseFoldInto(f1, &o2);
        try testing.expectEqualStrings(f1, f2); // idempotent
        try testing.expect(s.case.equalsIgnoreCase(x, f1));
        try testing.expect(std.unicode.utf8ValidateSlice(f1));
    }
}

const normalization_test_txt = @embedFile("ucd/NormalizationTest.txt");

fn utf8Field(field: []const u8, buf: []u8) ![]u8 {
    var n: usize = 0;
    var t = std.mem.tokenizeScalar(u8, field, ' ');
    while (t.next()) |h| n += try std.unicode.utf8Encode(try std.fmt.parseInt(u21, h, 16), buf[n..]);
    return buf[0..n];
}

test "UAX #15: NormalizationTest.txt passes completely (all forms, normalize + isNormalized + normalizeInto)" {
    const N = s.normalization;
    const forms = [_]s.types.NormalizationForm{ .nfc, .nfd, .nfkc, .nfkd };
    // For each form: which column each of c1..c5 must normalize to (0-based).
    const want_idx = [4][5]usize{ .{ 1, 1, 1, 3, 3 }, .{ 2, 2, 2, 4, 4 }, .{ 3, 3, 3, 3, 3 }, .{ 4, 4, 4, 4, 4 } };
    var part1 = std.AutoHashMapUnmanaged(u21, void).empty;
    defer part1.deinit(testing.allocator);
    var in_part1 = false;
    var total: usize = 0;
    var failed: usize = 0;
    var lines = std.mem.splitScalar(u8, normalization_test_txt, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len], " \t\r");
        if (line.len == 0) continue;
        if (line[0] == '@') {
            in_part1 = std.mem.startsWith(u8, line, "@Part1");
            continue;
        }
        var bufs: [5][256]u8 = undefined;
        var cols: [5][]u8 = undefined;
        var f = std.mem.splitScalar(u8, line, ';');
        for (&cols, 0..) |*c, k| c.* = try utf8Field(f.next().?, &bufs[k]);
        if (in_part1) {
            const d = try std.unicode.utf8Decode(cols[0]);
            try part1.put(testing.allocator, d, {});
        }
        total += 1;
        var line_ok = true;
        for (forms, 0..) |form, fi| {
            for (0..5) |ci| {
                const want = cols[want_idx[fi][ci]];
                const got = try N.normalize(testing.allocator, cols[ci], form);
                defer testing.allocator.free(got);
                var ob: [512]u8 = undefined;
                const got2 = try N.normalizeInto(cols[ci], form, &ob);
                if (!std.mem.eql(u8, got, want) or !std.mem.eql(u8, got2, want) or !N.isNormalized(want, form)) line_ok = false;
            }
        }
        if (!line_ok) {
            failed += 1;
            if (failed <= 5) std.debug.print("NormalizationTest: {s}\n", .{line});
        }
    }
    try testing.expect(total > 19000);
    try testing.expectEqual(@as(usize, 0), failed);

    // Part 1 complement: every other scalar value is unchanged by every form.
    var bad: usize = 0;
    var cp: u21 = 0;
    while (cp <= 0x10FFFF) : (cp += 1) {
        if (cp >= 0xD800 and cp <= 0xDFFF) continue;
        if (part1.contains(cp)) continue;
        var e: [4]u8 = undefined;
        const x = e[0..try std.unicode.utf8Encode(cp, &e)];
        for (forms) |form| {
            var ob: [64]u8 = undefined;
            const y = try N.normalizeInto(x, form, &ob);
            if (!std.mem.eql(u8, x, y)) bad += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), bad);
}

test "toNFKC_Casefold: NFC(NFKC_CF(NFD(x))) for identifiers" {
    const a = testing.allocator;
    const cases = [_][2][]const u8{
        .{ "ADMIN", "admin" },
        .{ "\u{FF21}\u{FF24}\u{FF2D}\u{FF29}\u{FF2E}", "admin" }, // fullwidth
        .{ "ad\u{200B}min", "admin" }, // ZWSP removed
        .{ "Stra\u{00DF}e", "strasse" },
        .{ "Cafe\u{0301}", "caf\u{00E9}" }, // composed
        .{ "\u{212B}", "\u{00E5}" }, // Angstrom sign
        .{ "\u{2167}", "viii" }, // Roman numeral eight
        .{ "\u{FF0F}etc", "/etc" }, // fullwidth solidus becomes '/'
    };
    for (cases) |c| {
        const got = try s.normalization.toNfkcCasefold(a, c[0]);
        defer a.free(got);
        try testing.expectEqualStrings(c[1], got);
    }
    try testing.expectError(error.InvalidUtf8, s.normalization.toNfkcCasefold(a, "\xC0\xAF"));
}
