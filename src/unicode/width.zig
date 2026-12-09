// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2026 CodePros

//! Display width for terminals (FREYA-1941): UAX #11 East_Asian_Width plus
//! the conventions terminals use (wcwidth, emoji presentation).
//!
//! - `eastAsianWidth(cp)`: the East_Asian_Width property.
//! - `codepointWidth(cp, opts)`: wcwidth-style cells for one code point:
//!   null for controls, 0 for non-spacing marks, format characters,
//!   Default_Ignorable code points and Hangul medial/final jamo, 2 for
//!   Wide and Fullwidth, 1 or 2 for Ambiguous (`Options.ambiguous_wide`),
//!   otherwise 1.
//! - `graphemeWidth` / `stringWidth`: cells for extended grapheme clusters,
//!   as a terminal that renders one cluster per glyph (Ghostty mode 2027)
//!   does: the cluster takes its base's width; an emoji variation base
//!   with VS16 (U+FE0F) is 2 and with VS15 (U+FE0E) is 1; a regional
//!   indicator pair (a flag) is 2.
//!
//! Text entry points refuse malformed UTF-8 (error.InvalidUtf8) and
//! control characters, NUL included (error.ControlCharacter): a width is
//! meaningless for them, and silently counting them would let escape
//! sequences through a layout check.

const std = @import("std");
const types = @import("types");
const categories = @import("categories");
const props = @import("props");
const grapheme = @import("grapheme");
const tables = @import("ucd_width");

pub const Codepoint = types.Codepoint;
pub const unicode_version = tables.unicode_version;

/// East_Asian_Width values (UAX #11), named as in EastAsianWidth.txt.
pub const EastAsianWidth = enum(u3) { N, A, H, F, Na, W };

pub const Options = struct {
    /// Treat East_Asian_Width=Ambiguous as 2 cells (CJK legacy contexts).
    ambiguous_wide: bool = false,
};

pub const Error = error{ InvalidUtf8, ControlCharacter };

comptime {
    // The generated table's value order must match the enum.
    for (tables.values, 0..) |name, i| {
        if (!std.mem.eql(u8, name, @tagName(@as(EastAsianWidth, @enumFromInt(i))))) @compileError("East_Asian_Width order mismatch");
    }
}

/// East_Asian_Width of a code point (N when unlisted).
pub fn eastAsianWidth(cp: Codepoint) EastAsianWidth {
    const r = &tables.eaw_runs;
    var lo: usize = 0;
    var hi: usize = r.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const first: u64 = r[mid] >> 40;
        const last: u64 = (r[mid] >> 16) & 0xFFFFFF;
        if (cp < first) {
            hi = mid;
        } else if (cp > last) {
            lo = mid + 1;
        } else return std.enums.fromInt(EastAsianWidth, @as(u3, @truncate(r[mid]))) orelse .N;
    }
    return .N;
}

fn isControl(cp: Codepoint) bool {
    return cp < 0x20 or (cp >= 0x7F and cp < 0xA0) or cp == 0x2028 or cp == 0x2029;
}

/// wcwidth-style cell count of one code point: null for C0/C1 controls
/// and U+2028/U+2029 (NUL is 0, as in wcwidth); 0 for Mn, Me, Cf,
/// Default_Ignorable and Hangul medial/final jamo (U+1160..U+11FF,
/// U+D7B0..U+D7FF); U+00AD SOFT HYPHEN is 1 (as glibc); W and F are 2;
/// A is 2 when `opts.ambiguous_wide`; everything else is 1.
pub fn codepointWidth(cp: Codepoint, opts: Options) ?u2 {
    if (cp == 0) return 0;
    if (isControl(cp)) return null;
    if (cp >= 0xD800 and cp <= 0xDFFF) return null; // not a scalar value
    if (cp < 0x300) return if (cp == 0xAD) 1 else switch (eastAsianWidth(cp)) {
        .A => if (opts.ambiguous_wide) 2 else 1,
        else => 1,
    };
    if ((cp >= 0x1160 and cp <= 0x11FF) or (cp >= 0xD7B0 and cp <= 0xD7FF)) return 0;
    switch (categories.getCategory(cp)) {
        .Mn, .Me, .Cf => return 0,
        else => {},
    }
    if (props.isDefaultIgnorable(cp)) return 0;
    return switch (eastAsianWidth(cp)) {
        .W, .F => 2,
        .A => if (opts.ambiguous_wide) 2 else 1,
        else => 1,
    };
}

fn isVariationBase(cp: Codepoint) bool {
    const b = &tables.variation_bases;
    var lo: usize = 0;
    var hi: usize = b.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (b[mid] == cp) return true;
        if (b[mid] < cp) lo = mid + 1 else hi = mid;
    }
    return false;
}

fn isRegionalIndicator(cp: Codepoint) bool {
    return cp >= 0x1F1E6 and cp <= 0x1F1FF;
}

/// Cells for one extended grapheme cluster (well-formed UTF-8, as produced
/// by the grapheme iterator). Refuses a control character.
pub fn graphemeWidth(cluster: []const u8, opts: Options) Error!usize {
    var it = types.strict_utf8.Iterator.init(cluster) catch return error.InvalidUtf8;
    const base = it.next() orelse return 0;
    if (base == 0) return error.ControlCharacter;
    var w: usize = codepointWidth(base, opts) orelse return error.ControlCharacter;
    const variation = isVariationBase(base);
    while (it.next()) |cp| {
        if (cp == 0 or isControl(cp)) return error.ControlCharacter;
        if (variation and cp == 0xFE0F) w = 2;
        if (variation and cp == 0xFE0E) w = 1;
        if (isRegionalIndicator(base) and isRegionalIndicator(cp)) w = 2;
    }
    return w;
}

/// Cells for a whole string: the sum of its grapheme clusters' widths.
/// Refuses malformed UTF-8 and control characters (NUL included).
pub fn stringWidth(utf8: []const u8, opts: Options) Error!usize {
    var it = grapheme.Iterator.init(utf8) catch return error.InvalidUtf8;
    var total: usize = 0;
    while (it.next()) |cluster| total += try graphemeWidth(cluster, opts);
    return total;
}

test "graphemeWidth basics" {
    try std.testing.expectEqual(@as(usize, 1), try graphemeWidth("a", .{}));
    try std.testing.expectEqual(@as(usize, 2), try graphemeWidth("\u{1F600}", .{}));
    try std.testing.expectError(error.ControlCharacter, graphemeWidth("\x00", .{}));
    try std.testing.expectError(error.ControlCharacter, stringWidth("\r\n", .{}));
}
