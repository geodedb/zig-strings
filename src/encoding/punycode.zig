// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2026 CodePros

//! Punycode, RFC 3492 (FREYA-1942): the Bootstring encoding of IDNA labels.
//!
//! Strict: `encode` refuses malformed UTF-8; `decode` refuses non-ASCII
//! input, invalid digits, integer overflow and results that are not
//! Unicode scalar values (error.InvalidPunycode). Nothing is replaced.
//! These operate on one label without the "xn--" prefix.

const std = @import("std");

pub const Error = error{ InvalidPunycode, InvalidUtf8, OutOfMemory };

const base: u32 = 36;
const tmin: u32 = 1;
const tmax: u32 = 26;
const skew: u32 = 38;
const damp: u32 = 700;
const initial_bias: u32 = 72;
const initial_n: u32 = 0x80;

fn adapt(delta_in: u32, numpoints: u32, first: bool) u32 {
    var delta = if (first) delta_in / damp else delta_in / 2;
    delta += delta / numpoints;
    var k: u32 = 0;
    while (delta > ((base - tmin) * tmax) / 2) : (k += base) delta /= base - tmin;
    return k + (((base - tmin + 1) * delta) / (delta + skew));
}

fn digitValue(c: u8) ?u32 {
    return switch (c) {
        'a'...'z' => c - 'a',
        'A'...'Z' => c - 'A',
        '0'...'9' => c - '0' + 26,
        else => null,
    };
}

fn digitChar(d: u32) u8 {
    return @intCast(if (d < 26) d + 'a' else d - 26 + '0');
}

fn threshold(k: u32, bias: u32) u32 {
    return if (k <= bias) tmin else if (k >= bias + tmax) tmax else k - bias;
}

/// Encodes one UTF-8 label to Punycode (basic code points copied, then a
/// '-' delimiter when any were copied, then the deltas).
pub fn encode(gpa: std.mem.Allocator, label: []const u8) Error![]u8 {
    if (!std.unicode.utf8ValidateSlice(label)) return error.InvalidUtf8;
    var cps: std.ArrayList(u21) = .empty;
    defer cps.deinit(gpa);
    var it = std.unicode.Utf8View.initUnchecked(label).iterator();
    while (it.nextCodepoint()) |cp| try cps.append(gpa, cp);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (cps.items) |cp| {
        if (cp < 0x80) try out.append(gpa, @intCast(cp));
    }
    const b: u32 = @intCast(out.items.len);
    var h = b;
    if (b > 0) try out.append(gpa, '-');

    var n = initial_n;
    var delta: u32 = 0;
    var bias = initial_bias;
    const total: u32 = @intCast(cps.items.len);
    while (h < total) {
        var m: u32 = std.math.maxInt(u32);
        for (cps.items) |cp| {
            if (cp >= n and cp < m) m = cp;
        }
        delta = std.math.add(u32, delta, std.math.mul(u32, m - n, h + 1) catch return error.InvalidPunycode) catch return error.InvalidPunycode;
        n = m;
        for (cps.items) |cp| {
            if (cp < n) delta = std.math.add(u32, delta, 1) catch return error.InvalidPunycode;
            if (cp == n) {
                var q = delta;
                var k: u32 = base;
                while (true) : (k += base) {
                    const t = threshold(k, bias);
                    if (q < t) break;
                    try out.append(gpa, digitChar(t + (q - t) % (base - t)));
                    q = (q - t) / (base - t);
                }
                try out.append(gpa, digitChar(q));
                bias = adapt(delta, h + 1, h == b);
                delta = 0;
                h += 1;
            }
        }
        delta += 1;
        n += 1;
    }
    return out.toOwnedSlice(gpa);
}

/// Decodes one Punycode label to UTF-8.
pub fn decode(gpa: std.mem.Allocator, input: []const u8) Error![]u8 {
    for (input) |c| if (c >= 0x80) return error.InvalidPunycode;
    var cps: std.ArrayList(u21) = .empty;
    defer cps.deinit(gpa);

    const delim = std.mem.lastIndexOfScalar(u8, input, '-');
    var pos: usize = 0;
    if (delim) |d| {
        // An encoder writes the delimiter only after basic code points.
        if (d == 0) return error.InvalidPunycode;
        for (input[0..d]) |c| try cps.append(gpa, c);
        pos = d + 1;
    }

    var n = initial_n;
    var i: u32 = 0;
    var bias = initial_bias;
    while (pos < input.len) {
        const oldi = i;
        var w: u32 = 1;
        var k: u32 = base;
        while (true) : (k += base) {
            if (pos >= input.len) return error.InvalidPunycode;
            const digit = digitValue(input[pos]) orelse return error.InvalidPunycode;
            pos += 1;
            i = std.math.add(u32, i, std.math.mul(u32, digit, w) catch return error.InvalidPunycode) catch return error.InvalidPunycode;
            const t = threshold(k, bias);
            if (digit < t) break;
            w = std.math.mul(u32, w, base - t) catch return error.InvalidPunycode;
        }
        const len: u32 = @intCast(cps.items.len + 1);
        bias = adapt(i - oldi, len, oldi == 0);
        n = std.math.add(u32, n, i / len) catch return error.InvalidPunycode;
        i %= len;
        if (n > 0x10FFFF or (n >= 0xD800 and n <= 0xDFFF) or n < 0x80) return error.InvalidPunycode;
        try cps.insert(gpa, i, @intCast(n));
        i += 1;
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (cps.items) |cp| {
        var buf: [4]u8 = undefined;
        const l = std.unicode.utf8Encode(cp, &buf) catch return error.InvalidPunycode;
        try out.appendSlice(gpa, buf[0..l]);
    }
    return out.toOwnedSlice(gpa);
}

test "punycode basic round trip" {
    const gpa = std.testing.allocator;
    const e = try encode(gpa, "b\u{FC}cher");
    defer gpa.free(e);
    try std.testing.expectEqualStrings("bcher-kva", e);
    const d = try decode(gpa, e);
    defer gpa.free(d);
    try std.testing.expectEqualStrings("b\u{FC}cher", d);
}
