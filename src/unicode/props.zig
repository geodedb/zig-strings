// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2026 CodePros

//! Unicode binary properties used by security checks (FREYA-1939):
//! Default_Ignorable_Code_Point, Bidi_Control and Join_Control. All lookups
//! are allocation-free and generated from the UCD.

const std = @import("std");
const types = @import("types");
const ucd_props = @import("ucd_props");

pub const Codepoint = types.Codepoint;

fn inRanges(ranges: []const ucd_props.Range, cp: Codepoint) bool {
    var lo: usize = 0;
    var hi: usize = ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (cp < ranges[mid].lo) {
            hi = mid;
        } else if (cp > ranges[mid].hi) {
            lo = mid + 1;
        } else return true;
    }
    return false;
}

/// Default_Ignorable_Code_Point: invisible when unsupported (ZWSP, ZWJ,
/// soft hyphen, variation selectors, tags, and so on).
pub fn isDefaultIgnorable(cp: Codepoint) bool {
    return cp >= 0xAD and inRanges(&ucd_props.default_ignorable, cp);
}

/// Bidi_Control: the explicit directional formatting characters
/// (ALM, LRM, RLM, LRE..RLO, LRI..PDI).
pub fn isBidiControl(cp: Codepoint) bool {
    return cp >= 0x61C and inRanges(&ucd_props.bidi_control, cp);
}

/// Join_Control: ZWNJ and ZWJ.
pub fn isJoinControl(cp: Codepoint) bool {
    return inRanges(&ucd_props.join_control, cp);
}

/// True if valid UTF-8 `s` contains any Default_Ignorable code point. Fails
/// closed: malformed UTF-8 returns true.
pub fn containsDefaultIgnorable(s: []const u8) bool {
    var it = types.strict_utf8.Iterator.init(s) catch return true;
    while (it.next()) |cp| if (isDefaultIgnorable(cp)) return true;
    return false;
}

/// True if valid UTF-8 `s` contains any Bidi_Control code point. Fails
/// closed: malformed UTF-8 returns true.
pub fn containsBidiControl(s: []const u8) bool {
    var it = types.strict_utf8.Iterator.init(s) catch return true;
    while (it.next()) |cp| if (isBidiControl(cp)) return true;
    return false;
}

test "binary properties" {
    const t = std.testing;
    for ([_]Codepoint{ 0x00AD, 0x034F, 0x200B, 0x200C, 0x200D, 0x2060, 0xFE0F, 0xFEFF, 0xE0001, 0xE0100 }) |c| try t.expect(isDefaultIgnorable(c));
    for ([_]Codepoint{ 'a', ' ', 0x00A0, 0x0300, 0x10FFFF }) |c| try t.expect(!isDefaultIgnorable(c));
    for ([_]Codepoint{ 0x061C, 0x200E, 0x200F, 0x202A, 0x202E, 0x2066, 0x2069 }) |c| try t.expect(isBidiControl(c));
    for ([_]Codepoint{ 0x200D, 0x2065, 0x206A, 'A' }) |c| try t.expect(!isBidiControl(c));
    try t.expect(isJoinControl(0x200C) and isJoinControl(0x200D) and !isJoinControl(0x200B));
    try t.expect(containsBidiControl("evil\u{202E}txt"));
    try t.expect(containsDefaultIgnorable("ad\u{200B}min"));
    try t.expect(!containsDefaultIgnorable("admin"));
    try t.expect(containsDefaultIgnorable("\xC0\xAF"));
}
