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
