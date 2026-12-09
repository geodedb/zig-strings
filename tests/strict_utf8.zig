// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2026 CodePros

//! Strict UTF-8 at every public text API (FREYA-1937).
//!
//! Contract: malformed UTF-8 (overlong forms, surrogates, scalars above
//! U+10FFFF, bytes F5..FF, lone continuation bytes, truncated sequences) is
//! REFUSED. It is never replaced with U+FFFD, never decoded best-effort and
//! never reaches `catch unreachable` (which panics in safe builds and is
//! undefined behaviour in ReleaseFast: before this change normalize() turned
//! "\xC0\xAF" into "\x00" in ReleaseFast).
//!
//! Functions returning an error union return `error.InvalidUtf8`.
//! Predicates fail CLOSED (documented per function): e.g. isNormalized and
//! equalsIgnoreCase return false, containsSuspiciousBidiChars and
//! isMixedScript return true.

const std = @import("std");
const testing = std.testing;
const s = @import("strings");

/// Every malformed class, alone and embedded after valid text.
pub const bad_corpus = [_][]const u8{
    "\xC0\xAF", // overlong '/'
    "\xC0\x80", // overlong NUL
    "\xC1\xBF",
    "\xE0\x80\xAF", // overlong 3-byte '/'
    "\xE0\x9F\xBF",
    "\xF0\x80\x80\xAF", // overlong 4-byte '/'
    "\xF0\x8F\xBF\xBF",
    "\xED\xA0\x80", // U+D800
    "\xED\xBF\xBF", // U+DFFF
    "\xED\xA0\xBD\xED\xB2\xA9", // CESU-8 surrogate pair
    "\xF4\x90\x80\x80", // U+110000
    "\xF5\x80\x80\x80",
    "\xF7\xBF\xBF\xBF",
    "\xF8\x88\x80\x80\x80", // 5-byte form
    "\xFC\x84\x80\x80\x80\x80", // 6-byte form
    "\xFE",
    "\xFF",
    "\x80", // lone continuation
    "\xBF",
    "\xC3", // truncated 2
    "\xE3\x84", // truncated 3
    "\xF0\x9F\x98", // truncated 4
    "a\xC3",
    "\xC3\xA9\xC0\xAF", // audit RED: valid e-acute then overlong '/'
    "\xC3\x28",
    "\xE2\x28\xA1",
    "\xF0\x28\x8C\xBC",
    "abc\xED\xA0\x80def",
    "\xE2\x80\xAE\xC0\xAF", // RLO + overlong
};

fn expectRefused(comptime f: anytype, args: anytype) !void {
    const r = @call(.auto, f, args);
    if (r) |v| {
        std.debug.print("accepted invalid input, returned {any}\n", .{v});
        return error.TestUnexpectedResult;
    } else |e| try testing.expectEqual(error.InvalidUtf8, e);
}

test "RED FREYA-1937: normalize refuses malformed UTF-8 (all four forms)" {
    for (bad_corpus) |b| {
        inline for (.{ .nfc, .nfd, .nfkc, .nfkd }) |form| {
            try expectRefused(s.normalization.normalize, .{ testing.allocator, b, form });
        }
    }
}

test "RED FREYA-1937: case mapping refuses malformed UTF-8" {
    for (bad_corpus) |b| {
        try expectRefused(s.case.toLowerString, .{ testing.allocator, b });
        try expectRefused(s.case.toUpperString, .{ testing.allocator, b });
        try expectRefused(s.case.toTitleString, .{ testing.allocator, b });
        try expectRefused(s.toLower, .{ testing.allocator, b });
    }
}

test "RED FREYA-1937: allocating Unicode APIs refuse malformed UTF-8" {
    for (bad_corpus) |b| {
        try expectRefused(s.bidi.stripBidiOverrides, .{ testing.allocator, b });
        try expectRefused(s.bidi.detectRuns, .{ testing.allocator, b });
        try expectRefused(s.scripts.detectScripts, .{ testing.allocator, b });
        try expectRefused(s.identifier.findIdentifiers, .{ testing.allocator, b });
        try expectRefused(s.line_break.findLineBreaks, .{ testing.allocator, b });
        try expectRefused(s.collation.getSortKey, .{ testing.allocator, b, s.collation.CollationOptions{} });
        try expectRefused(s.manipulation.reverse, .{ testing.allocator, b });
    }
}

test "RED FREYA-1937: predicates fail closed on malformed UTF-8" {
    for (bad_corpus) |b| {
        try testing.expect(!s.normalization.isNormalized(b, .nfc));
        try testing.expect(!s.normalization.isNormalized(b, .nfkc));
        try testing.expect(!s.case.equalsIgnoreCase(b, b));
        try testing.expect(!s.equalsIgnoreCase(b, b));
        try testing.expect(s.bidi.containsSuspiciousBidiChars(b));
        try testing.expect(s.bidi.containsBidiOverrides(b));
        try testing.expect(s.scripts.isMixedScript(b));
        try testing.expect(!s.scripts.isScriptHomogeneous(b, .Latin));
        try testing.expect(!s.identifier.isValidIdentifier(b));
        try testing.expect(!s.collation.equals(b, b, .{}));
        try testing.expectEqual(@as(?usize, null), s.countCodepoints(b));
    }
}

test "FREYA-1937: iterators refuse malformed UTF-8 instead of substituting U+FFFD" {
    for (bad_corpus) |b| {
        try testing.expectError(error.InvalidUtf8, s.utf8.iterator(b));
        try testing.expectError(error.InvalidUtf8, s.utf8.validate(b));
        try testing.expectError(error.InvalidUtf8, s.grapheme.iterator(b));
        try testing.expectError(error.InvalidUtf8, s.grapheme.count(b));
        try testing.expectError(error.InvalidUtf8, s.word.iterator(b));
        try testing.expectError(error.InvalidUtf8, s.sentence.iterator(b));
        try testing.expectError(error.InvalidUtf8, s.line_break.lineBreakIterator(b));
        try testing.expectError(error.InvalidUtf8, s.iterator.codepoints(b));
        try testing.expectError(error.InvalidUtf8, s.iterator.codepointsReverse(b));
        try testing.expectError(error.InvalidUtf8, s.iterator.graphemes(b));
        try testing.expectError(error.InvalidUtf8, s.icu.BreakIterator.createCharacterInstance(b));
        try testing.expectEqual(@as(?usize, null), s.countGraphemes(b));
    }
}

test "FREYA-1937: a hand-built iterator stops at the malformed byte, never substitutes" {
    var it: s.utf8.Iterator = .{ .bytes = "ab\xC0\xAFcd", .index = 0 };
    try testing.expectEqual(@as(?s.Codepoint, 'a'), it.next());
    try testing.expectEqual(@as(?s.Codepoint, 'b'), it.next());
    try testing.expectEqual(@as(?s.Codepoint, null), it.next());
    try testing.expectEqual(@as(?usize, 2), it.invalid_at);
    try testing.expectEqual(@as(?s.Codepoint, null), it.next());

    var g: s.grapheme.Iterator = .{ .bytes = "x\xED\xA0\x80", .index = 0, .state = .{} };
    try testing.expectEqualSlices(u8, "x", g.next().?);
    try testing.expectEqual(@as(?[]const u8, null), g.next());
    try testing.expectEqual(@as(?usize, 1), g.invalid_at);
}

test "FREYA-1937: UTF-16/UTF-32 input is refused, not replaced" {
    const a = testing.allocator;
    // Unpaired high surrogate D800 then 'A' (UTF-16LE).
    try testing.expectError(error.InvalidUtf16, s.transcoding.utf16ToUtf8(a, "\x00\xD8\x41\x00", .little));
    // U+110000 and U+D800 in UTF-32BE.
    try testing.expectError(error.InvalidCodepoint, s.transcoding.utf32ToUtf8(a, "\x00\x11\x00\x00", .big));
    try testing.expectError(error.InvalidCodepoint, s.transcoding.utf32ToUtf8(a, "\x00\x00\xD8\x00", .big));
    var it16 = s.utf16.iterator(&[_]u16{ 'A', 0xDC00, 'B' });
    try testing.expectEqual(@as(?s.Codepoint, 'A'), it16.next());
    try testing.expectEqual(@as(?s.Codepoint, null), it16.next());
    try testing.expectEqual(@as(?usize, 1), it16.invalid_at);
    var it32 = s.utf32.iterator(&[_]u32{ 'A', 0x110000, 'B' });
    try testing.expectEqual(@as(?s.Codepoint, 'A'), it32.next());
    try testing.expectEqual(@as(?s.Codepoint, null), it32.next());
    try testing.expectEqual(@as(?usize, 1), it32.invalid_at);
}

test "FREYA-1937: no lossy target-encoding fallback unless the caller opts in" {
    const a = testing.allocator;
    // U+00E9 is not ASCII: default options refuse instead of writing '?' or U+FFFD.
    try testing.expectError(error.InvalidEncoding, s.transcoding.utf8ToAscii(a, "caf\xC3\xA9", .{}));
    try testing.expectError(error.InvalidEncoding, s.transcoding.utf8ToLatin1(a, "\xE6\x97\xA5", .{}));
    // Explicit opt-in still works.
    const out = try s.transcoding.utf8ToAscii(a, "caf\xC3\xA9", .{ .replacement = '?' });
    defer a.free(out);
    try testing.expectEqualSlices(u8, "caf?", out);
}

test "FREYA-1937: regex never matches inside malformed input" {
    var re = try s.regex.Regex.compile(testing.allocator, "a");
    defer re.deinit();
    for (bad_corpus) |b| {
        try testing.expect(re.find(b) == null);
        try testing.expect(!re.isMatch(b));
        try testing.expectError(error.InvalidUtf8, re.replaceAll(testing.allocator, b, "x"));
    }
}

test "FREYA-1937: ReleaseFast overlong-to-NUL regression (C0 AF / C0 80 never become '/' or NUL)" {
    const evil = [_][]const u8{ "\xC0\xAF", "\xC0\x80", "\xE0\x80\xAF", "\xF0\x80\x80\xAF", "\xC1\x9C" };
    for (evil) |e| {
        inline for (.{ .nfc, .nfd, .nfkc, .nfkd }) |form| {
            try testing.expectError(error.InvalidUtf8, s.normalization.normalize(testing.allocator, e, form));
        }
        try testing.expectError(error.InvalidUtf8, s.case.toLowerString(testing.allocator, e));
    }
}
