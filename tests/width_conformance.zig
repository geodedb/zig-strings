// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2026 CodePros

//! UAX #11 East_Asian_Width and terminal display width, run under plain
//! `zig build test` (FREYA-1941).
//!
//! tests/ucd/EastAsianWidth.txt and tests/ucd/emoji/emoji-variation-sequences.txt
//! are the unmodified Unicode 17.0.0 files. Every entry must match exactly.

const std = @import("std");
const testing = std.testing;
const s = @import("strings");
const W = s.width;

fn content(raw: []const u8) ?[]const u8 {
    const line = std.mem.trim(u8, raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len], " \t\r");
    return if (line.len == 0) null else line;
}

test "UAX #11: EastAsianWidth.txt is exact for every code point (default N)" {
    const all = try testing.allocator.alloc(W.EastAsianWidth, 0x110000);
    defer testing.allocator.free(all);
    @memset(all, .N);
    var lines = std.mem.splitScalar(u8, @embedFile("ucd/EastAsianWidth.txt"), '\n');
    var entries: usize = 0;
    while (lines.next()) |raw| {
        const line = content(raw) orelse continue;
        var f = std.mem.splitScalar(u8, line, ';');
        const r = std.mem.trim(u8, f.next().?, " ");
        const v = std.meta.stringToEnum(W.EastAsianWidth, std.mem.trim(u8, f.next().?, " ")) orelse return error.UnknownValue;
        var lo: u21 = undefined;
        var hi: u21 = undefined;
        if (std.mem.indexOf(u8, r, "..")) |i| {
            lo = try std.fmt.parseInt(u21, r[0..i], 16);
            hi = try std.fmt.parseInt(u21, r[i + 2 ..], 16);
        } else {
            lo = try std.fmt.parseInt(u21, r, 16);
            hi = lo;
        }
        @memset(all[lo .. @as(usize, hi) + 1], v);
        entries += 1;
    }
    try testing.expect(entries > 2000);
    var bad: usize = 0;
    var cp: u21 = 0;
    while (cp <= 0x10FFFF) : (cp += 1) {
        if (W.eastAsianWidth(cp) != all[cp]) bad += 1;
    }
    try testing.expectEqual(@as(usize, 0), bad);
}

test "emoji-variation-sequences.txt: VS16 is wide (2), VS15 is narrow (1)" {
    var lines = std.mem.splitScalar(u8, @embedFile("ucd/emoji/emoji-variation-sequences.txt"), '\n');
    var n: usize = 0;
    var bad: usize = 0;
    while (lines.next()) |raw| {
        const line = content(raw) orelse continue;
        var f = std.mem.splitScalar(u8, line, ';');
        var t = std.mem.tokenizeScalar(u8, f.next().?, ' ');
        const base = try std.fmt.parseInt(u21, t.next().?, 16);
        const vs = try std.fmt.parseInt(u21, t.next().?, 16);
        var buf: [8]u8 = undefined;
        var len = try std.unicode.utf8Encode(base, &buf);
        len += try std.unicode.utf8Encode(vs, buf[len..]);
        const want: usize = if (vs == 0xFE0F) 2 else 1;
        if ((try W.stringWidth(buf[0..len], .{})) != want) {
            bad += 1;
            if (bad <= 5) std.debug.print("variation: {s}\n", .{line});
        }
        n += 1;
    }
    try testing.expect(n > 700);
    try testing.expectEqual(@as(usize, 0), bad);
}

test "codepointWidth: wcwidth-style values" {
    const o: W.Options = .{};
    try testing.expectEqual(@as(?u2, 1), W.codepointWidth('a', o));
    try testing.expectEqual(@as(?u2, 0), W.codepointWidth(0, o)); // NUL
    try testing.expectEqual(@as(?u2, null), W.codepointWidth('\t', o)); // C0 control
    try testing.expectEqual(@as(?u2, null), W.codepointWidth(0x7F, o));
    try testing.expectEqual(@as(?u2, null), W.codepointWidth(0x85, o)); // C1 control
    try testing.expectEqual(@as(?u2, null), W.codepointWidth(0x2028, o)); // LINE SEPARATOR
    try testing.expectEqual(@as(?u2, 2), W.codepointWidth(0x4E2D, o)); // CJK
    try testing.expectEqual(@as(?u2, 2), W.codepointWidth(0xFF21, o)); // fullwidth A
    try testing.expectEqual(@as(?u2, 1), W.codepointWidth(0xFF71, o)); // halfwidth katakana
    try testing.expectEqual(@as(?u2, 0), W.codepointWidth(0x0301, o)); // combining acute (Mn)
    try testing.expectEqual(@as(?u2, 0), W.codepointWidth(0x20DD, o)); // enclosing circle (Me)
    try testing.expectEqual(@as(?u2, 0), W.codepointWidth(0x200B, o)); // ZWSP
    try testing.expectEqual(@as(?u2, 0), W.codepointWidth(0x200D, o)); // ZWJ
    try testing.expectEqual(@as(?u2, 0), W.codepointWidth(0xFE0F, o)); // VS16 alone
    try testing.expectEqual(@as(?u2, 0), W.codepointWidth(0x1161, o)); // Hangul medial vowel
    try testing.expectEqual(@as(?u2, 0), W.codepointWidth(0xD7B0, o)); // Hangul Jungseong ext
    try testing.expectEqual(@as(?u2, 1), W.codepointWidth(0x00AD, o)); // soft hyphen (as glibc)
    try testing.expectEqual(@as(?u2, 2), W.codepointWidth(0x1F600, o)); // emoji (W)
    try testing.expectEqual(@as(?u2, 1), W.codepointWidth(0x00B1, o)); // ± ambiguous
    try testing.expectEqual(@as(?u2, 2), W.codepointWidth(0x00B1, .{ .ambiguous_wide = true }));
    try testing.expectEqual(@as(?u2, 2), W.codepointWidth(0x3FFFD, o)); // reserved CJK plane (W)
}

test "stringWidth: grapheme-cluster widths for terminals" {
    const o: W.Options = .{};
    const cases = [_]struct { text: []const u8, w: usize }{
        .{ .text = "", .w = 0 },
        .{ .text = "hello", .w = 5 },
        .{ .text = "\u{4E2D}\u{6587}", .w = 4 },
        .{ .text = "e\u{0301}", .w = 1 }, // decomposed é
        .{ .text = "\u{1100}\u{1161}\u{11A8}", .w = 2 }, // Hangul L V T
        .{ .text = "\u{2764}", .w = 1 }, // heavy heart, text default
        .{ .text = "\u{2764}\u{FE0F}", .w = 2 }, // emoji presentation
        .{ .text = "\u{231A}\u{FE0E}", .w = 1 }, // watch, text presentation
        .{ .text = "\u{1F1FA}\u{1F1F8}", .w = 2 }, // flag (RI pair)
        .{ .text = "\u{1F1FA}", .w = 1 }, // lone regional indicator
        .{ .text = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}", .w = 2 }, // ZWJ family
        .{ .text = "\u{1F44D}\u{1F3FD}", .w = 2 }, // skin tone modifier
        .{ .text = "a\u{200B}b", .w = 2 },
    };
    for (cases) |c| {
        try testing.expectEqual(c.w, try W.stringWidth(c.text, o));
    }
    try testing.expectError(error.InvalidUtf8, W.stringWidth("\xC0\xAF", o));
    try testing.expectError(error.ControlCharacter, W.stringWidth("a\tb", o));
    try testing.expectError(error.ControlCharacter, W.stringWidth("a\x1b[31m", o)); // ESC
}
