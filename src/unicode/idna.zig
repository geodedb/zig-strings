// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2026 CodePros

//! UTS #46 Unicode IDNA Compatibility Processing (FREYA-1942).
//!
//! `toAscii` and `toUnicode` refuse any domain with an error
//! (error.InvalidDomain): nothing is replaced, dropped or guessed. Defaults
//! are the strict UTS #46 settings: UseSTD3ASCIIRules, CheckHyphens,
//! CheckBidi (RFC 5893), CheckJoiners (RFC 5892 CONTEXTJ), nontransitional
//! processing, and VerifyDnsLength for toAscii.
//!
//! `toUnicodeReport` returns the processed text plus an error flag, for
//! diagnostics and display of a refused name only. Disallowed code points
//! stay in that text literally (never U+FFFD).
//!
//! Every mapping and validity decision is made on the NFC-normalized,
//! mapped form, and the returned name is exactly the checked form. Mapping
//! data: IdnaMappingTable.txt of the Unicode version in `ucd_idna`.

const std = @import("std");
const normalization = @import("normalization");
const categories = @import("categories");
const ucd_bidi = @import("ucd_bidi");
const punycode = @import("punycode");
const tables = @import("ucd_idna");

pub const unicode_version = tables.unicode_version;
pub const Status = tables.Status;
pub const JoiningType = tables.JoiningType;

pub const Options = struct {
    use_std3_ascii_rules: bool = true,
    check_hyphens: bool = true,
    check_bidi: bool = true,
    check_joiners: bool = true,
    /// Deprecated by UTS #46; maps the four deviation characters.
    transitional: bool = false,
    /// toAscii only: label 1..63 and name 1..253 octets.
    verify_dns_length: bool = true,
};

pub const Error = error{ InvalidDomain, OutOfMemory };

pub const Report = struct {
    text: []u8,
    has_error: bool,

    pub fn deinit(self: *Report, gpa: std.mem.Allocator) void {
        gpa.free(self.text);
        self.* = undefined;
    }
};

const Entry = struct { status: Status, mapping: []const u21 };

/// IdnaMappingTable.txt status and mapping of a code point.
pub fn lookup(cp: u21) Entry {
    const r = &tables.rows;
    var lo: usize = 0;
    var hi: usize = r.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const first: u64 = r[mid] >> 43;
        const last: u64 = (r[mid] >> 22) & 0x1FFFFF;
        if (cp < first) {
            hi = mid;
        } else if (cp > last) {
            lo = mid + 1;
        } else {
            const v = r[mid];
            const off: usize = @intCast((v >> 5) & 0x3FFF);
            const n: usize = @intCast(v & 0x1F);
            return .{
                .status = std.enums.fromInt(Status, @as(u3, @truncate(v >> 19))) orelse .disallowed,
                .mapping = tables.pool[off .. off + n],
            };
        }
    }
    return .{ .status = .disallowed, .mapping = &.{} };
}

/// Joining_Type (DerivedJoiningType.txt), U when unlisted.
pub fn joiningType(cp: u21) JoiningType {
    const r = &tables.joining;
    var lo: usize = 0;
    var hi: usize = r.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const first: u64 = r[mid] >> 24;
        const last: u64 = (r[mid] >> 3) & 0x1FFFFF;
        if (cp < first) {
            hi = mid;
        } else if (cp > last) {
            lo = mid + 1;
        } else return std.enums.fromInt(JoiningType, @as(u3, @truncate(r[mid]))) orelse .U;
    }
    return .U;
}

const Cps = std.ArrayList(u21);

fn appendUtf8(gpa: std.mem.Allocator, out: *std.ArrayList(u8), cps: []const u21) !void {
    for (cps) |cp| {
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
        try out.appendSlice(gpa, buf[0..n]);
    }
}

fn decodeUtf8(gpa: std.mem.Allocator, s: []const u8) !Cps {
    var out: Cps = .empty;
    errdefer out.deinit(gpa);
    var it = std.unicode.Utf8View.initUnchecked(s).iterator();
    while (it.nextCodepoint()) |cp| try out.append(gpa, cp);
    return out;
}

fn isAscii(cps: []const u21) bool {
    for (cps) |c| if (c >= 0x80) return false;
    return true;
}

fn isMark(cp: u21) bool {
    return switch (categories.getCategory(cp)) {
        .Mn, .Mc, .Me => true,
        else => false,
    };
}

fn isVirama(cp: u21) bool {
    return normalization.getCombiningClass(cp) == 9;
}

/// RFC 5892 Appendix A.1 / A.2.
fn contextJ(label: []const u21, i: usize) bool {
    if (i > 0 and isVirama(label[i - 1])) return true;
    if (label[i] == 0x200D) return false;
    // ZWNJ: (L|D) T* ZWNJ T* (R|D)
    var a = i;
    var left = false;
    while (a > 0) {
        a -= 1;
        const jt = joiningType(label[a]);
        if (jt == .T) continue;
        left = jt == .L or jt == .D;
        break;
    }
    if (!left) return false;
    var b = i + 1;
    while (b < label.len) : (b += 1) {
        const jt = joiningType(label[b]);
        if (jt == .T) continue;
        return jt == .R or jt == .D;
    }
    return false;
}

/// UTS #46 section 4.1 validity criteria for one label.
fn validLabel(gpa: std.mem.Allocator, label: []const u21, opts: Options, transitional: bool) !bool {
    if (label.len == 0) return true;
    // V1: NFC (decoded Punycode need not be).
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try appendUtf8(gpa, &buf, label);
    if (!normalization.isNormalized(buf.items, .nfc)) return false;
    if (opts.check_hyphens) {
        // V2, V3.
        if (label.len >= 4 and label[2] == '-' and label[3] == '-') return false;
        if (label[0] == '-' or label[label.len - 1] == '-') return false;
    } else {
        // V4.
        if (label.len >= 4 and label[0] == 'x' and label[1] == 'n' and label[2] == '-' and label[3] == '-') return false;
    }
    // V6: no leading combining mark.
    if (isMark(label[0])) return false;
    for (label, 0..) |cp, i| {
        // V5.
        if (cp == '.') return false;
        // V7.
        switch (lookup(cp).status) {
            .valid => {},
            .deviation => if (transitional) return false,
            else => return false,
        }
        if (opts.use_std3_ascii_rules and cp < 0x80) {
            const ok = (cp >= 'a' and cp <= 'z') or (cp >= '0' and cp <= '9') or cp == '-';
            if (!ok) return false;
        }
        // V8: CheckJoiners.
        if (opts.check_joiners and (cp == 0x200C or cp == 0x200D) and !contextJ(label, i)) return false;
    }
    return true;
}

/// RFC 5893 section 2, rules 1-6, for one label of a Bidi domain name.
fn bidiRuleOk(label: []const u21) bool {
    if (label.len == 0) return true;
    const C = ucd_bidi.BidiClass;
    const first = ucd_bidi.getBidiClass(label[0]);
    if (first != .L and first != .R and first != .AL) return false;
    const rtl = first != .L;
    var has_en = false;
    var has_an = false;
    for (label) |cp| {
        const c = ucd_bidi.getBidiClass(cp);
        const allowed = if (rtl) switch (c) {
            .R, .AL, .AN, .EN, .ES, .CS, .ET, .ON, .BN, .NSM => true,
            else => false,
        } else switch (c) {
            .L, .EN, .ES, .CS, .ET, .ON, .BN, .NSM => true,
            else => false,
        };
        if (!allowed) return false;
        if (c == .EN) has_en = true;
        if (c == .AN) has_an = true;
    }
    if (rtl and has_en and has_an) return false;
    var end = label.len;
    while (end > 0 and ucd_bidi.getBidiClass(label[end - 1]) == C.NSM) end -= 1;
    if (end == 0) return false;
    const last = ucd_bidi.getBidiClass(label[end - 1]);
    return if (rtl)
        (last == .R or last == .AL or last == .EN or last == .AN)
    else
        (last == .L or last == .EN);
}

fn isBidiDomain(labels: []const Cps) bool {
    for (labels) |l| for (l.items) |cp| switch (ucd_bidi.getBidiClass(cp)) {
        .R, .AL, .AN => return true,
        else => {},
    };
    return false;
}

const Processed = struct {
    labels: []Cps,
    has_error: bool,

    fn deinit(self: *Processed, gpa: std.mem.Allocator) void {
        for (self.labels) |*l| l.deinit(gpa);
        gpa.free(self.labels);
    }
};

/// UTS #46 section 4 Processing (map, normalize, break, convert/validate).
fn process(gpa: std.mem.Allocator, domain: []const u8, opts: Options) !Processed {
    var err = false;
    // 1. Map.
    var mapped: std.ArrayList(u8) = .empty;
    defer mapped.deinit(gpa);
    var it = std.unicode.Utf8View.initUnchecked(domain).iterator();
    while (it.nextCodepoint()) |cp| {
        const e = lookup(cp);
        switch (e.status) {
            .valid => try appendUtf8(gpa, &mapped, &.{cp}),
            .ignored => {},
            .mapped => if (opts.transitional) {
                // A mapping can yield a deviation character (U+1E9E -> U+00DF).
                for (e.mapping) |t| {
                    const te = lookup(t);
                    if (te.status == .deviation) try appendUtf8(gpa, &mapped, te.mapping) else try appendUtf8(gpa, &mapped, &.{t});
                }
            } else try appendUtf8(gpa, &mapped, e.mapping),
            .deviation => if (opts.transitional)
                try appendUtf8(gpa, &mapped, e.mapping)
            else
                try appendUtf8(gpa, &mapped, &.{cp}),
            .disallowed => {
                // Kept literally; the validity check records the error.
                try appendUtf8(gpa, &mapped, &.{cp});
            },
        }
    }
    // 2. Normalize.
    const nfc = try normalization.normalize(gpa, mapped.items, .nfc);
    defer gpa.free(nfc);

    // 3. Break at U+002E. 4. Convert/Validate.
    var labels: std.ArrayList(Cps) = .empty;
    errdefer {
        for (labels.items) |*l| l.deinit(gpa);
        labels.deinit(gpa);
    }
    var parts = std.mem.splitScalar(u8, nfc, '.');
    while (parts.next()) |part| {
        var label = try decodeUtf8(gpa, part);
        errdefer label.deinit(gpa);
        if (std.mem.startsWith(u8, part, "xn--")) {
            if (!isAscii(label.items)) {
                err = true;
            } else if (punycode.decode(gpa, part[4..])) |dec| {
                defer gpa.free(dec);
                const d = try decodeUtf8(gpa, dec);
                // Empty or all-ASCII is not a real A-label (P4/X4_2).
                if (d.items.len == 0 or isAscii(d.items)) err = true;
                if (!try validLabel(gpa, d.items, opts, false)) err = true;
                label.deinit(gpa);
                label = d;
            } else |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => err = true,
            }
        } else if (!try validLabel(gpa, label.items, opts, opts.transitional)) err = true;
        try labels.append(gpa, label);
    }
    // Empty labels (UTS #46 X4_2): only a trailing root label may be empty,
    // and never the only label.
    for (labels.items, 0..) |l, idx| {
        const is_root = idx == labels.items.len - 1 and idx > 0;
        if (l.items.len == 0 and !is_root) err = true;
    }
    if (opts.check_bidi and isBidiDomain(labels.items)) {
        for (labels.items) |l| {
            if (!bidiRuleOk(l.items)) err = true;
        }
    }
    return .{ .labels = try labels.toOwnedSlice(gpa), .has_error = err };
}

fn join(gpa: std.mem.Allocator, labels: []const Cps) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (labels, 0..) |l, i| {
        if (i > 0) try out.append(gpa, '.');
        try appendUtf8(gpa, &out, l.items);
    }
    return out.toOwnedSlice(gpa);
}

/// UTS #46 ToUnicode with an error flag; malformed UTF-8 is refused
/// outright (error.InvalidUtf8). For diagnostics: never use `text` of a
/// report with `has_error` as a name.
pub fn toUnicodeReport(gpa: std.mem.Allocator, domain: []const u8, opts: Options) !Report {
    if (!std.unicode.utf8ValidateSlice(domain)) return error.InvalidUtf8;
    var p = try process(gpa, domain, opts);
    defer p.deinit(gpa);
    return .{ .text = try join(gpa, p.labels), .has_error = p.has_error };
}

/// UTS #46 ToUnicode. Refuses (error.InvalidDomain) on any error.
pub fn toUnicode(gpa: std.mem.Allocator, domain: []const u8, opts: Options) Error![]u8 {
    var r = toUnicodeReport(gpa, domain, opts) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidDomain,
    };
    if (r.has_error) {
        r.deinit(gpa);
        return error.InvalidDomain;
    }
    return r.text;
}

/// UTS #46 ToASCII. Refuses (error.InvalidDomain) on any error.
pub fn toAscii(gpa: std.mem.Allocator, domain: []const u8, opts: Options) Error![]u8 {
    if (!std.unicode.utf8ValidateSlice(domain)) return error.InvalidDomain;
    var p = process(gpa, domain, opts) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidDomain,
    };
    defer p.deinit(gpa);
    if (p.has_error) return error.InvalidDomain;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (p.labels, 0..) |l, i| {
        if (i > 0) try out.append(gpa, '.');
        if (isAscii(l.items)) {
            for (l.items) |c| try out.append(gpa, @intCast(c));
        } else {
            var u: std.ArrayList(u8) = .empty;
            defer u.deinit(gpa);
            try appendUtf8(gpa, &u, l.items);
            const enc = punycode.encode(gpa, u.items) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.InvalidDomain,
            };
            defer gpa.free(enc);
            try out.appendSlice(gpa, "xn--");
            try out.appendSlice(gpa, enc);
        }
    }
    if (opts.verify_dns_length) {
        // Every label, a trailing root label included, must be 1..63 (A4_2);
        // the name excluding a final dot must be 1..253 (A4_1).
        const name = out.items;
        const body = if (name.len > 0 and name[name.len - 1] == '.') name[0 .. name.len - 1] else name;
        if (body.len < 1 or body.len > 253) return error.InvalidDomain;
        var ls = std.mem.splitScalar(u8, name, '.');
        while (ls.next()) |l| if (l.len < 1 or l.len > 63) return error.InvalidDomain;
    }
    return out.toOwnedSlice(gpa);
}
