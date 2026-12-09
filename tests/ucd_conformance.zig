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
    try testing.expect(total > 1000);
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
