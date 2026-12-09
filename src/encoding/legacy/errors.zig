// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2026 CodePros

//! Shared error types and error-handling mode for legacy encoding modules.
//!
//! All legacy encoding modules (Big5, Chinese, Japanese, Korean,
//! Windows code pages, ISO-8859) share the same error semantics:
//! by default nothing is replaced. A character the target encoding cannot
//! represent is refused with error.UnmappableCharacter, an invalid or
//! unmapped legacy byte sequence with error.InvalidSequence, and malformed
//! UTF-8 input with error.InvalidUtf8. Replacement happens only when the
//! caller asks for it (`Mode`, the `*WithReplacement` functions).

const std = @import("std");

/// Errors that can occur during legacy encoding/decoding operations.
pub const LegacyEncodingError = error{
    /// The input byte sequence is not valid for the encoding, or has no
    /// mapping in this implementation's tables.
    InvalidSequence,
    /// The Unicode codepoint cannot be represented in the target encoding
    /// (or is not in this implementation's tables).
    UnmappableCharacter,
    /// The UTF-8 input to an encoder is malformed.
    InvalidUtf8,
    /// The requested replacement byte is not ASCII.
    InvalidReplacement,
    /// Memory allocation failed.
    OutOfMemory,
};

/// How to handle what cannot be converted. The default refuses.
pub const Mode = struct {
    /// Encoding: byte written for an unmappable character (must be ASCII).
    /// null refuses with error.UnmappableCharacter.
    replacement: ?u8 = null,
    /// Decoding: write U+FFFD for an invalid or unmapped sequence instead of
    /// refusing with error.InvalidSequence.
    replace_invalid: bool = false,

    pub const strict: Mode = .{};
    pub const replace_decode: Mode = .{ .replace_invalid = true };

    pub fn replaceEncode(byte: u8) LegacyEncodingError!Mode {
        if (byte >= 0x80) return error.InvalidReplacement;
        return .{ .replacement = byte };
    }
};

/// Called by an encoder for a character it cannot map.
/// A replacement byte is checked here as well, so a `Mode` built directly
/// (not via `replaceEncode`) cannot write a non-ASCII byte.
pub fn unencodable(list: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, m: Mode) LegacyEncodingError!void {
    const b = m.replacement orelse return error.UnmappableCharacter;
    if (b >= 0x80) return error.InvalidReplacement;
    try list.append(allocator, b);
}

/// Called by a decoder for an invalid or unmapped byte sequence.
pub fn undecodable(list: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, m: Mode) LegacyEncodingError!void {
    if (!m.replace_invalid) return error.InvalidSequence;
    try list.appendSlice(allocator, "\xEF\xBF\xBD");
}

/// Appends a decoded code point. The table lookups return U+FFFD for
/// "no mapping", which is undecodable, never a real U+FFFD.
pub fn appendDecoded(list: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, cp: u21, m: Mode) LegacyEncodingError!void {
    if (cp == 0xFFFD or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF)) return undecodable(list, allocator, m);
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
    try list.appendSlice(allocator, buf[0..n]);
}

/// Appends a code point a decoder resolved exactly (no sentinel meaning).
pub fn appendScalar(list: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, cp: u21) LegacyEncodingError!void {
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch return error.InvalidSequence;
    try list.appendSlice(allocator, buf[0..n]);
}
