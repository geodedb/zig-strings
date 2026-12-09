// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2026 CodePros

//! UAX #9 Unicode Bidirectional Algorithm conformance (FREYA-1942).
//!
//! tests/ucd/BidiTest.txt.gz and tests/ucd/BidiCharacterTest.txt.gz are the
//! unmodified Unicode 17.0.0 files, gzip-compressed (gzip -9n) to keep the
//! package small. Every line must match: resolved levels (x = removed by
//! rule X9) and the visual order of the remaining characters (rules L1-L2,
//! one line, no L3/L4).

const std = @import("std");
const testing = std.testing;
const s = @import("strings");
const B = s.bidi;

fn gunzip(gpa: std.mem.Allocator, gz: []const u8) ![]u8 {
    var in: std.Io.Reader = .fixed(gz);
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    var dec: std.compress.flate.Decompress = .init(&in, .gzip, &.{});
    _ = try dec.reader.streamRemaining(&aw.writer);
    return aw.toOwnedSlice();
}

fn expectLevels(expected: []const u8, got: []const u8) !void {
    var it = std.mem.tokenizeAny(u8, expected, " \t");
    var i: usize = 0;
    while (it.next()) |tok| : (i += 1) {
        try testing.expect(i < got.len);
        if (std.mem.eql(u8, tok, "x")) {
            try testing.expectEqual(B.removed, got[i]);
        } else {
            try testing.expectEqual(try std.fmt.parseInt(u8, tok, 10), got[i]);
        }
    }
    try testing.expectEqual(i, got.len);
}

fn expectOrder(expected: []const u8, got: []const usize) !void {
    var it = std.mem.tokenizeAny(u8, expected, " \t");
    var i: usize = 0;
    while (it.next()) |tok| : (i += 1) {
        try testing.expect(i < got.len);
        try testing.expectEqual(try std.fmt.parseInt(usize, tok, 10), got[i]);
    }
    try testing.expectEqual(i, got.len);
}

test "UAX #9: BidiTest.txt (17.0.0), every class sequence and paragraph direction" {
    const gpa = testing.allocator;
    const text = try gunzip(gpa, @embedFile("ucd/BidiTest.txt.gz"));
    defer gpa.free(text);

    var levels_line: []const u8 = "";
    var reorder_line: []const u8 = "";
    var classes: std.ArrayList(B.BidiClass) = .empty;
    defer classes.deinit(gpa);
    var cases: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.startsWith(u8, line, "@Levels:")) {
            levels_line = line["@Levels:".len..];
            continue;
        }
        if (std.mem.startsWith(u8, line, "@Reorder:")) {
            reorder_line = line["@Reorder:".len..];
            continue;
        }
        if (line[0] == '@') continue;
        const semi = std.mem.indexOfScalar(u8, line, ';') orelse return error.BadLine;
        classes.clearRetainingCapacity();
        var toks = std.mem.tokenizeAny(u8, line[0..semi], " \t");
        while (toks.next()) |t| try classes.append(gpa, std.meta.stringToEnum(B.BidiClass, t) orelse return error.UnknownClass);
        const bits = try std.fmt.parseInt(u8, std.mem.trim(u8, line[semi + 1 ..], " \t"), 16);
        for ([_]struct { u8, B.Paragraph }{ .{ 1, .auto }, .{ 2, .ltr }, .{ 4, .rtl } }) |p| {
            if (bits & p[0] == 0) continue;
            var r = try B.resolveClasses(gpa, classes.items, p[1]);
            defer r.deinit(gpa);
            expectLevels(levels_line, r.levels) catch |e| {
                std.debug.print("BidiTest levels: {s} para={t}\n", .{ line, p[1] });
                return e;
            };
            const order = try r.visualOrder(gpa);
            defer gpa.free(order);
            expectOrder(reorder_line, order) catch |e| {
                std.debug.print("BidiTest order: {s} para={t}\n", .{ line, p[1] });
                return e;
            };
            cases += 1;
        }
    }
    // Measured on the 17.0.0 file: data lines expanded by their bitsets.
    try testing.expect(cases > 490_000);
}

test "UAX #9: BidiCharacterTest.txt (17.0.0), code points with bracket pairs" {
    const gpa = testing.allocator;
    const text = try gunzip(gpa, @embedFile("ucd/BidiCharacterTest.txt.gz"));
    defer gpa.free(text);

    var utf8: std.ArrayList(u8) = .empty;
    defer utf8.deinit(gpa);
    var cases: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var f = std.mem.splitScalar(u8, line, ';');
        const cps = f.next().?;
        const dir = try std.fmt.parseInt(u8, std.mem.trim(u8, f.next().?, " "), 10);
        const para_level = try std.fmt.parseInt(u8, std.mem.trim(u8, f.next().?, " "), 10);
        const levels = f.next().?;
        const order = f.next().?;

        utf8.clearRetainingCapacity();
        var toks = std.mem.tokenizeScalar(u8, cps, ' ');
        while (toks.next()) |t| {
            var buf: [4]u8 = undefined;
            const n = try std.unicode.utf8Encode(try std.fmt.parseInt(u21, t, 16), &buf);
            try utf8.appendSlice(gpa, buf[0..n]);
        }
        const para: B.Paragraph = switch (dir) {
            0 => .ltr,
            1 => .rtl,
            2 => .auto,
            else => return error.BadDirection,
        };
        var r = try B.resolve(gpa, utf8.items, para);
        defer r.deinit(gpa);
        try testing.expectEqual(para_level, r.paragraph_level);
        expectLevels(levels, r.levels) catch |e| {
            std.debug.print("BidiCharacterTest levels: {s}\n", .{line});
            return e;
        };
        const vo = try r.visualOrder(gpa);
        defer gpa.free(vo);
        expectOrder(order, vo) catch |e| {
            std.debug.print("BidiCharacterTest order: {s}\n", .{line});
            return e;
        };
        cases += 1;
    }
    try testing.expect(cases > 90_000);
}

test "UAX #9: negative and edge cases" {
    const gpa = testing.allocator;
    // Malformed UTF-8 is refused, never resolved best-effort.
    try testing.expectError(error.InvalidUtf8, B.resolve(gpa, "a\xC3", .auto));
    try testing.expectError(error.InvalidUtf8, B.resolve(gpa, "\xED\xA0\x80", .auto));
    // Empty input: no levels; auto paragraph defaults to LTR.
    var e = try B.resolve(gpa, "", .auto);
    defer e.deinit(gpa);
    try testing.expectEqual(@as(usize, 0), e.levels.len);
    try testing.expectEqual(@as(u8, 0), e.paragraph_level);
    // P2/P3: first strong character decides an auto paragraph.
    var h = try B.resolve(gpa, "\u{05D0}abc", .auto);
    defer h.deinit(gpa);
    try testing.expectEqual(@as(u8, 1), h.paragraph_level);
    // Levels are per code point, not per byte.
    try testing.expectEqual(@as(usize, 4), h.levels.len);
    // Deep embeddings stop at max_depth (125) without failing.
    var deep: [200]B.BidiClass = undefined;
    @memset(deep[0..199], .RLE);
    deep[199] = .L;
    var d = try B.resolveClasses(gpa, &deep, .ltr);
    defer d.deinit(gpa);
    try testing.expect(d.levels[199] <= B.max_depth + 1);
}
