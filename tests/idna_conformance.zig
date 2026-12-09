// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2026 CodePros

//! UTS #46 IDNA conformance (FREYA-1942) and RFC 3492 Punycode.
//!
//! tests/ucd/idna/IdnaTestV2.txt is the unmodified Unicode 17.0.0 file.
//! Default flags as the file specifies: UseSTD3ASCIIRules, CheckHyphens,
//! CheckBidi and CheckJoiners on; VerifyDnsLength on for toASCII.
//!
//! Strictness: `toAscii` and `toUnicode` refuse any input with an error.
//! `toUnicodeReport` returns the processed text with an error flag (for
//! diagnostics only; it never substitutes U+FFFD). Lines whose source holds
//! an unpaired surrogate are skipped: such input cannot be valid UTF-8 and
//! is refused before IDNA processing (as the file permits).

const std = @import("std");
const testing = std.testing;
const s = @import("strings");
const I = s.idna;

/// Unescape \uXXXX and \x{X...}; null if it would produce a surrogate.
fn unescape(gpa: std.mem.Allocator, field: []const u8) !?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < field.len) {
        var cp: ?u21 = null;
        if (field[i] == '\\' and i + 5 < field.len and field[i + 1] == 'u') {
            cp = try std.fmt.parseInt(u21, field[i + 2 .. i + 6], 16);
            i += 6;
        } else if (field[i] == '\\' and i + 2 < field.len and field[i + 1] == 'x' and field[i + 2] == '{') {
            const end = std.mem.indexOfScalarPos(u8, field, i, '}') orelse return error.BadEscape;
            cp = try std.fmt.parseInt(u21, field[i + 3 .. end], 16);
            i = end + 1;
        }
        if (cp) |c| {
            if (c >= 0xD800 and c <= 0xDFFF) {
                out.deinit(gpa);
                return null;
            }
            var buf: [4]u8 = undefined;
            const n = try std.unicode.utf8Encode(c, &buf);
            try out.appendSlice(gpa, buf[0..n]);
        } else {
            try out.append(gpa, field[i]);
            i += 1;
        }
    }
    return try out.toOwnedSlice(gpa);
}

fn col(f: []const u8) []const u8 {
    return std.mem.trim(u8, f, " \t");
}

/// "" means empty; blank means `fallback`.
fn value(field: []const u8, fallback: []const u8) []const u8 {
    if (std.mem.eql(u8, field, "\"\"")) return "";
    return if (field.len == 0) fallback else field;
}

fn hasError(status: []const u8) bool {
    return !(status.len == 0 or std.mem.eql(u8, status, "[]"));
}

test "UTS #46: IdnaTestV2.txt (17.0.0) toUnicode, toAsciiN, toAsciiT" {
    const gpa = testing.allocator;
    var lines = std.mem.splitScalar(u8, @embedFile("ucd/idna/IdnaTestV2.txt"), '\n');
    var cases: usize = 0;
    var skipped: usize = 0;
    while (lines.next()) |raw| {
        const body = std.mem.trim(u8, raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len], " \t\r");
        if (body.len == 0) continue;
        var f = std.mem.splitScalar(u8, body, ';');
        const c1 = col(f.next().?);
        const c2 = col(f.next() orelse "");
        const c3 = col(f.next() orelse "");
        const c4 = col(f.next() orelse "");
        const c5 = col(f.next() orelse "");
        const c6 = col(f.next() orelse "");
        const c7 = col(f.next() orelse "");

        const src_e = value(c1, "");
        const uni_e = value(c2, src_e);
        const uni_status = c3;
        const asn_e = value(c4, uni_e);
        const asn_status = if (c5.len == 0) uni_status else c5;
        const ast_e = value(c6, asn_e);
        const ast_status = if (c7.len == 0) asn_status else c7;

        const src = (try unescape(gpa, src_e)) orelse {
            skipped += 1;
            continue;
        };
        defer gpa.free(src);
        const uni = (try unescape(gpa, uni_e)) orelse {
            skipped += 1;
            continue;
        };
        defer gpa.free(uni);
        const asn = (try unescape(gpa, asn_e)).?;
        defer gpa.free(asn);
        const ast = (try unescape(gpa, ast_e)).?;
        defer gpa.free(ast);

        // toUnicode (nontransitional): text always; error flag must agree.
        var rep = try I.toUnicodeReport(gpa, src, .{});
        defer rep.deinit(gpa);
        testing.expectEqual(hasError(uni_status), rep.has_error) catch |e| {
            std.debug.print("toUnicode status: {s}\n", .{raw});
            return e;
        };
        testing.expectEqualStrings(uni, rep.text) catch |e| {
            std.debug.print("toUnicode text: {s}\n", .{raw});
            return e;
        };
        // Strict toUnicode refuses exactly when there is an error.
        if (I.toUnicode(gpa, src, .{})) |out| {
            defer gpa.free(out);
            try testing.expect(!hasError(uni_status));
            try testing.expectEqualStrings(uni, out);
        } else |e| {
            try testing.expectEqual(error.InvalidDomain, e);
            try testing.expect(hasError(uni_status));
        }

        inline for (.{ .{ false, "N" }, .{ true, "T" } }) |mode| {
            const exp = if (mode[0]) ast else asn;
            const st = if (mode[0]) ast_status else asn_status;
            if (I.toAscii(gpa, src, .{ .transitional = mode[0] })) |out| {
                defer gpa.free(out);
                testing.expect(!hasError(st)) catch |e| {
                    std.debug.print("toAscii{s} accepted: {s}\n", .{ mode[1], raw });
                    return e;
                };
                testing.expectEqualStrings(exp, out) catch |e| {
                    std.debug.print("toAscii{s} text: {s}\n", .{ mode[1], raw });
                    return e;
                };
            } else |e| {
                try testing.expectEqual(error.InvalidDomain, e);
                testing.expect(hasError(st)) catch |e2| {
                    std.debug.print("toAscii{s} refused: {s}\n", .{ mode[1], raw });
                    return e2;
                };
            }
        }
        cases += 1;
    }
    // Measured on the 17.0.0 file.
    try testing.expect(cases > 6000);
    try testing.expect(skipped < 100);
}

test "RFC 3492 Punycode sample strings (section 7.1)" {
    const gpa = testing.allocator;
    const vectors = [_][2][]const u8{
        .{ "\u{0644}\u{064A}\u{0647}\u{0645}\u{0627}\u{0628}\u{062A}\u{0643}\u{0644}\u{0645}\u{0648}\u{0634}\u{0639}\u{0631}\u{0628}\u{064A}\u{061F}", "egbpdaj6bu4bxfgehfvwxn" },
        .{ "\u{4ED6}\u{4EEC}\u{4E3A}\u{4EC0}\u{4E48}\u{4E0D}\u{8BF4}\u{4E2D}\u{6587}", "ihqwcrb4cv8a8dqg056pqjye" },
        .{ "Pro\u{010D}prost\u{011B}nemluv\u{00ED}\u{010D}esky", "Proprostnemluvesky-uyb24dma41a" },
        .{ "\u{3072}\u{3068}\u{3064}\u{5C4B}\u{6839}\u{306E}\u{4E0B}2", "2-u9tlzr9756bt3uc0v" },
        .{ "-> $1.00 <-", "-> $1.00 <--" },
    };
    for (vectors) |v| {
        const enc = try s.punycode.encode(gpa, v[0]);
        defer gpa.free(enc);
        try testing.expectEqualStrings(v[1], enc);
        const dec = try s.punycode.decode(gpa, v[1]);
        defer gpa.free(dec);
        try testing.expectEqualStrings(v[0], dec);
    }
    // Negative: invalid digits, overflow, malformed UTF-8 input.
    try testing.expectError(error.InvalidPunycode, s.punycode.decode(gpa, "abc-!!"));
    try testing.expectError(error.InvalidPunycode, s.punycode.decode(gpa, "99999999999999999999"));
    try testing.expectError(error.InvalidPunycode, s.punycode.decode(gpa, "\u{00E9}-abc"));
    try testing.expectError(error.InvalidUtf8, s.punycode.encode(gpa, "a\xC3"));
}

test "UTS #46: refusals that keep path syntax out" {
    const gpa = testing.allocator;
    // Full-width solidus and fraction slash must never produce '/'.
    try testing.expectError(error.InvalidDomain, I.toAscii(gpa, "a\u{FF0F}b.com", .{}));
    // U+2044 FRACTION SLASH is valid in UTS #46 (NV8): it stays a
    // Punycode label and never becomes '/'.
    const frac = try I.toAscii(gpa, "a\u{2044}b.com", .{});
    defer gpa.free(frac);
    try testing.expectEqualStrings("xn--ab-c6t.com", frac);
    try testing.expect(std.mem.indexOfScalar(u8, frac, '/') == null);
    // Empty labels are refused; a trailing root label is allowed.
    try testing.expectError(error.InvalidDomain, I.toAscii(gpa, "a..b", .{}));
    try testing.expectError(error.InvalidDomain, I.toAscii(gpa, "", .{}));
    try testing.expectError(error.InvalidDomain, I.toAscii(gpa, "a\x00b.com", .{}));
    try testing.expectError(error.InvalidDomain, I.toAscii(gpa, "a\xC3.com", .{}));
    // Ideographic full stop is a label separator.
    const jp = try I.toAscii(gpa, "\u{65E5}\u{672C}\u{8A9E}\u{3002}JP", .{});
    defer gpa.free(jp);
    try testing.expectEqualStrings("xn--wgv71a119e.jp", jp);
}
