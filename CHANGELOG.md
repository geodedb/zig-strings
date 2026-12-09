# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.2.0] - 2026-12-09

Strict UTF-8 everywhere (FREYA-1937). Malformed input is refused, never
replaced and never decoded leniently. This closes a downgrade class in which
an overlong or surrogate sequence crossed a check as something else: in
ReleaseFast, `normalize(.nfc)` turned `C0 AF` (overlong `/`), `ED A0 80` and
`F4 90 80 80` into a NUL byte, and `toLowerString("\xE3\x84")` read out of
bounds. In ReleaseSafe, `normalize`, `isNormalized`, `toLowerString` and
`equalsIgnoreCase` panicked on malformed input.

### Added

- `types.strict_utf8`: `decodeFirst`, `validate`, `isValid` and `Iterator`
  implementing the Unicode Standard Table 3-7 well-formed byte sequences. They refuse
  overlongs, surrogates, values above U+10FFFF, truncated sequences and stray
  continuation bytes.
- `utf8.validate`.
- An `invalid_at: ?usize` field on the `utf8`, `utf16`, `utf32`, `grapheme`,
  `word`, `sentence` and reverse code point iterators. A hand-built iterator
  stops at the first malformed unit and records its offset.
- `tests/strict_utf8.zig`, with negative tests across every text API.
- `tests/fuzz_unicode.zig`: 20,000 random strings plus 20,000 mutations of a
  multilingual corpus. It checks that nothing panics, that results agree with
  the std validator oracle, that segmentation is lossless, and that UTF-16
  and UTF-32 round trips preserve valid input or refuse malformed input. Both
  test files run under `zig build test`.

### Changed (breaking)

- Iterator constructors validate their input and return
  `error{InvalidUtf8}!Iterator`:
  - `utf8.iterator` / `Iterator.init`;
  - `grapheme`, `word` and `sentence`'s `iterator` / `Iterator.init`;
  - `iterator.codepoints`, `codepointsReverse`, `graphemes`, `words` and
    `sentences`;
  - `line_break.lineBreakIterator` / `LineBreakIterator.init`;
  - `String.codepoints` and `String.graphemes`.

  None of them substitutes U+FFFD any more.
- `grapheme.count`, `word.count` and `sentence.count` return
  `error{InvalidUtf8}!usize`.
- `countGraphemes` (in `lib.zig` and `zigstr.zig`) returns `?usize`, with
  `null` for malformed input, matching `countCodepoints`.
- Allocating transforms return `error.InvalidUtf8` on malformed input:
  - `normalize`;
  - `toLower`, `toUpper` and `toTitleString`;
  - `stripBidiOverrides` and `detectRuns`;
  - `detectScripts`, `findIdentifiers`, `findLineBreaks` and `getSortKey`;
  - `reverse`, `mapFunc`, `fieldsFunc` and `splitAfterN`;
  - `regex` `replaceFirst`, `replaceAll` and `split`;
  - the `parallel*` functions;
  - the `icu` shims (`fromUtf8`, `appendUtf8`, `u_strFromUTF8`,
    `BreakIterator.create*Instance`).
- `icu.u_countChar32` returns `error{InvalidUtf8}!usize`.
- Predicates fail closed on malformed input:
  - these return `false`: `isNormalized`, `equalsIgnoreCase`,
    `collation.equals`, `isValidIdentifier`, `isScriptHomogeneous`,
    `startsWith`/`endsWith`/`containsIgnoreCase`, `containsAny` and
    `isLeftToRight`;
  - these return `true`: `containsSuspiciousBidiChars`,
    `containsBidiOverrides`, `containsRightToLeft` and `isMixedScript`;
  - search functions return `null`;
  - regex never matches.
- `transcoding.utf16ToUtf8` and `utf32ToUtf8` refuse unpaired surrogates and
  values above U+10FFFF (`InvalidUtf16` / `InvalidCodepoint`); they no longer
  replace them with U+FFFD.
- `TranscodeOptions.replacement` now defaults to `null`. A code point that
  the target encoding cannot represent is refused with `InvalidEncoding`
  unless the caller opts in. A replacement that the target itself cannot
  encode is refused rather than silently written as `?`.

### Fixed

- `identifier.findIdentifiers` advanced one byte at a time, which could start
  in the middle of a code point.
- `transcoding.utf8ToAscii` and `utf8ToLatin1` double-freed their buffer on
  the refusal path.
- The generated UCD lookups (general category, grapheme break, script,
  line break, bidi) used `@enumFromInt` on table bytes outside the enum.
  `line_break` holds 9,567 such `255` entries, so it panicked on valid text.
  They now fall back to the UCD default. The generator is fixed too.
- `scripts.detectScripts` did not compile on Zig 0.16.
- `icu.BreakIterator.isBoundary` did not compile, because it used a
  nonexistent field.

### Migration

- Validate once at the boundary and use the checked bytes:

  ```zig
  var it = try strings.utf8.iterator(bytes);
  ```

  Use `catch` to choose a policy.
- Code that relied on U+FFFD substitution must now decide explicitly, for
  example by calling `manipulation.toValidUtf8` before iterating.
- If you relied on `TranscodeOptions{}` writing U+FFFD or `?`, pass
  `.{ .replacement = 0xFFFD }` (or another encodable code point) explicitly.
- Downstream pins at the time of this release:
  - zcap v0.1.4; policy, geode and geode-client-zig v0.1.5; forenix
    3e4c78e; wireguard 8dbcf33; geode-benchmark-runner d0134c2. They keep
    building on their pins.
  - policy uses only `utf8.isValid`, `decode` and `encode`, whose
    signatures are unchanged.

### Not yet changed (tracked)

- The legacy single-byte encoders (`iso8859`, `windows`) now refuse malformed
  UTF-8, but still map unmappable code points to `?`.

## [0.1.7] - 2026-11-17

### Changed

- thread-pool v0.2.11 (SONNY-6630, the thread-pool diamond cascade), the version geode and the other devnw/zig libraries pin.

## [0.1.5] - 2026-09-12

### Changed

- Converge thread_pool v0.2.7, fips v0.1.1, protobuf v0.1.5 (GAP-0838 diamond sync).

## [0.1.0] - 2026-01-24

Initial public release - Feature Complete.

### Added
- Merge request template for contributions
- Issue templates for bug reports, features, and questions
- **Core String Types**
  - `String` - UTF-8 backed string with Small String Optimization (SSO)
  - `StringBuilder` - Efficient string concatenation
  - `StringPool` - String interning for memory efficiency

- **Unicode Support (Unicode 15.1)**
  - UTF-8, UTF-16, UTF-32 encoding/decoding
  - Unicode normalization (NFC, NFD, NFKC, NFKD) per UAX #15
  - Grapheme cluster segmentation per UAX #29
  - Word and sentence boundary detection per UAX #29
  - Case mapping and case folding
  - Unicode Collation Algorithm per UTS #10
  - Script detection per UAX #24
  - Basic BiDi direction detection (partial UAX #9)
  - Line breaking per UAX #14
  - Identifier syntax per UAX #31
  - Unicode Character Database (UCD) tables (simplified for some categories)

- **Extended Unicode Categories**
  - Support for additional scripts and character categories

- **Legacy Encoding Support**
  - Windows code pages (CP1250-1258, CP437, CP850)
  - ISO-8859 family (1-16)
  - Chinese encodings: GB2312, GBK, GB18030
  - Japanese encodings: Shift_JIS, EUC-JP
  - Korean encodings: EUC-KR, CP949
  - Traditional Chinese: Big5, Big5-HKSCS

- **Advanced Features**
  - SIMD acceleration (AVX2/AVX-512) for performance
  - Regular expressions
  - Fuzzy matching (Levenshtein, Jaro-Winkler, etc.)
  - Phonetic algorithms (Soundex, Metaphone, Double Metaphone, NYSIIS)
  - Locale-specific formatting (20+ locales)
  - ICU compatibility layer

- **Advanced Data Structures**
  - Rope for large string manipulation
  - Memory-mapped strings
  - Lazy normalization

- **Go-style String Functions**
  - `cut`, `fields`, `trimPrefix`, `trimSuffix`, and more
  - Familiar API for Go developers

- **Security**
  - GitLab native Secret Detection
  - Advanced SAST and Dependency Scanning
  - SBOM generation

- **CI/CD**
  - Integration with devnw/ci-catalog components
  - Support for Zig 0.15.x
  - Code coverage support (via Zig's built-in `--coverage` flag; no additional tooling configured)

### Fixed
- Comprehensive Unicode and regex improvements
- Zig 0.15 API compatibility issues
- Formatting issues across codebase

### Changed
- Updated CI catalog components to v1.7.1
- Licensed under Apache-2.0 for open source release

## [0.0.1] - 2025-12-30

Initial development release.

### Added
- Initial strings implementation with core functionality
- Basic UTF-8 string operations
- NFC Normalization support
- Full UCD tables integration
- Early Unicode implementation
- Basic feature set expansion

### Security
- Configured SAST in GitLab CI
- Configured Secret Detection in GitLab CI

[Unreleased]: https://gitlab.com/devnw/zig/strings/-/compare/v0.1.0...HEAD
[0.1.0]: https://gitlab.com/devnw/zig/strings/-/compare/v0.0.1...v0.1.0
[0.0.1]: https://gitlab.com/devnw/zig/strings/-/releases/v0.0.1
