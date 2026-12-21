# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.7.1] - 2026-12-21

### Changed

- Align thread-pool v0.2.12 for Geode (SONNY-6477).

## [0.7.0] - 2026-12-09

Unicode Bidirectional Algorithm (UAX #9) and IDNA (UTS #46) (FREYA-1942).
Data is Unicode 17.0.0.

### Added

- `bidi`: the full Unicode Bidirectional Algorithm:
  - `resolve(alloc, utf8, paragraph)` gives one level per code point and
    refuses malformed UTF-8;
  - `resolveClasses(alloc, classes, paragraph)` works on Bidi_Class values;
  - `Resolution.visualOrder` returns the L2 visual order, leaving out the
    elements removed by X9.
  - It covers P2-P3, X1-X10 (isolates, depth 125, overflow), W1-W7, N0 (paired
    brackets from BidiBrackets.txt, canonical equivalents), N1-N2, I1-I2
    and L1-L2. Paragraphs are split at B (P1), and each paragraph is one
    line.
  - It passes every line of BidiTest.txt (all three paragraph directions)
    and BidiCharacterTest.txt. The files ship gzip-compressed and are
    decompressed in the test.
- `idna`: UTS #46 processing (IdnaMappingTable.txt, DerivedJoiningType.txt):
  - strict `toAscii` and `toUnicode` refuse any error with
    `error.InvalidDomain`;
  - `toUnicodeReport` returns the processed text and an error flag, for
    diagnostics only. Disallowed code points are kept as written, never
    replaced with U+FFFD.
  - The defaults are the strict ones: UseSTD3ASCIIRules, CheckHyphens,
    CheckJoiners (RFC 5892 CONTEXTJ), CheckBidi (RFC 5893), nontransitional
    processing, and VerifyDnsLength for toAscii.
  - It passes IdnaTestV2.txt for toUnicode, toAsciiN and toAsciiT. Lines
    whose source holds an unpaired surrogate are skipped, as the file
    permits, because such input cannot be valid UTF-8.
- `punycode`: strict RFC 3492 `encode` / `decode`. Decode refuses invalid
  digits, overflow, non-scalar results, non-ASCII input and a leading
  delimiter.
- Fuzz properties:
  - bidi: the level count matches the input, and the visual order is a
    permutation of the elements not removed by X9;
  - `idna.toAscii`: the output is ASCII without NUL, '/' or '\\', is
    idempotent, and round-trips through `toUnicode`.

## [0.6.0] - 2026-12-09

Display width (UAX #11, FREYA-1941) and strict legacy encodings. Data is
Unicode 17.0.0.

### Added

- New `width` module for terminals:
  - `eastAsianWidth` (East_Asian_Width from EastAsianWidth.txt).
  - `codepointWidth(cp, opts)`, wcwidth-style:
    - null for C0/C1 controls and U+2028/U+2029; 0 for NUL;
    - 0 for Mn, Me, Cf, Default_Ignorable and Hangul medial/final jamo;
    - 2 for Wide and Fullwidth;
    - Ambiguous is 1, or 2 with `Options.ambiguous_wide`;
    - everything else is 1.
  - `graphemeWidth` and `stringWidth` count cells per extended grapheme
    cluster, as terminals that render one cluster per glyph do (Ghostty mode
    2027):
    - an emoji variation base with VS16 is 2, and with VS15 is 1 (every
      sequence in emoji-variation-sequences.txt is tested);
    - a regional indicator pair is 2;
    - ZWJ sequences take their base's width.
    They refuse malformed UTF-8 (`error.InvalidUtf8`) and control characters
    (`error.ControlCharacter`), so escape sequences cannot slip through a
    layout check.
- Legacy encodings (Windows code pages, ISO-8859, GB2312/GBK/GB18030,
  Shift_JIS/EUC-JP, EUC-KR/CP949, Big5/Big5-HKSCS):
  - explicit opt-in lossy variants `encodeWithReplacement(alloc, text, byte)`
    (ASCII byte only, else `error.InvalidReplacement`) and
    `decodeWithReplacement`;
  - `encodeMode` / `decodeMode` take a `legacy_encoding_errors.Mode`.
- Conformance data: EastAsianWidth.txt and
  emoji/emoji-variation-sequences.txt (17.0.0), with
  `tests/width_conformance.zig`.
- Fuzz properties for width and for every legacy codec:
  - strict refusal of malformed input;
  - encode then decode is exact or refused;
  - replacement decoding always gives valid UTF-8.
- The legacy codecs' own unit tests now run in `test-encoding`. They were
  never run before.

### Changed (breaking)

- Legacy encoders no longer write '?' silently for characters the target
  cannot represent. `encode` now returns `error.UnmappableCharacter`; use
  `encodeWithReplacement` to keep a lossy result on purpose.
- Legacy decoders no longer write U+FFFD silently for invalid or unmapped
  sequences. `decode` now returns `error.InvalidSequence`; use
  `decodeWithReplacement` for lossy decoding.
- The CJK encoders now refuse malformed UTF-8 (`error.InvalidUtf8`) before
  encoding anything. Previously they skipped bad bytes, or stopped silently
  at a truncated sequence.
- `LegacyEncodingError` gains `InvalidUtf8` and `InvalidReplacement`.

### Fixed

- GB18030 four-byte sequences were computed by a "simplified" linear
  formula:
  - every BMP character at or above U+0452 that was missing from the
    two-byte table was encoded as the bytes of U+0080;
  - U+00A5 got the wrong pointer.
  Both directions now use the WHATWG Encoding Standard ranges index
  (`tools/generate_gb18030.py`, `src/encoding/legacy/gb18030_ranges.zig`),
  and an exhaustive test checks every scalar value. U+E5E5 and the
  PUA code points GB18030-2022 left unmapped are refused. U+E7C7 maps to
  81 35 F4 37, as the WHATWG standard specifies (GB18030-2005 used A8 BC).
- CP949 extension Hangul guessed "U+AC00 + index" in both directions, which
  is not the CP949 mapping. For example, 한 was encoded as BC A3. Syllables
  missing from the table are now refused.
- Windows code pages decoded byte 0x00 to U+FFFD. NUL now decodes to NUL.
- Encoders no longer emit bytes for U+FFFD through an empty table slot. The
  tables mark undefined slots with U+FFFD, so, for example, Shift_JIS
  encoded U+FFFD as 81 AD, which its own strict decoder refuses. U+FFFD is
  now refused, except by GB18030, which encodes it exactly as 84 31 A4 37.
- A `Mode` built directly with a non-ASCII `replacement` is refused
  (`error.InvalidReplacement`) where the byte is used, not only by
  `Mode.replaceEncode`.
- `legacy_encoding_errors` (`Mode`, `LegacyEncodingError`) is exported from
  the root module.

### Known limitations

- The CJK codecs' two-byte tables (GB2312/GBK, JIS X 0208/0212, KS X 1001,
  Big5) are still partial. Characters outside them are now refused, never
  corrupted. Complete tables from the WHATWG indexes are a follow-up.

## [0.5.0] - 2026-12-09

Unicode Security Mechanisms, UTS #39 (FREYA-1940). Data is Unicode 17.0.0.

### Added

- New `security` module:
  - `skeleton` and `areConfusable` (section 4): skeleton(X) =
    NFD(map(NFD(X))) using confusables.txt. A skeleton is for comparison
    only; never display or store it.
  - `identifierStatus` (Allowed or Restricted) and `identifierType`
    (`IdentifierTypeSet`), from IdentifierStatus.txt and
    IdentifierType.txt.
  - `scriptExtensions`, `augmentedScriptSet` and `resolvedScriptSet`
    (section 5.1, with the Hanb, Jpan and Kore pseudo-scripts), plus
    `isSingleScript` and `isMixedScript`.
  - `restrictionLevel` (section 5.2), from ASCII-Only to Unrestricted,
    against the General Security Profile.
  - `hasMixedNumbers` and `digitZero` (section 5.3).
  - `scriptCode` and `scriptFromCode` (ISO 15924).
- `normalization.normalizeIntoWindow` (a caller-chosen segment window, for
  callers that must keep an exact bound) and
  `normalization.unicode_version`.
- Every text entry point refuses malformed UTF-8 with error.InvalidUtf8.
- Conformance: the unmodified 17.0.0 confusables.txt, IdentifierStatus.txt,
  IdentifierType.txt and ScriptExtensions.txt are embedded in tests:
  - Identifier_Status, Identifier_Type and Script_Extensions are checked
    for every code point.
  - skeleton() applies every applicable confusables.txt mapping exactly:
    5500 lines. The other 1065 have sources that NFD decomposes before
    the lookup, so their pieces are mapped instead.
- The fuzz suite checks the new APIs: they never panic, they refuse
  malformed input, every string is confusable with itself, the skeleton
  is in NFD, and mixed and single script agree.

### Changed

- `tools/generate_ucd.py` also downloads the UTS #39 files (from the
  `security/` directory beside `ucd/`), ScriptExtensions.txt and
  PropertyValueAliases.txt, and emits `security_tables.zig`. A
  "# Version: X.Y.Z" header is now also version-checked.

## [0.4.0] - 2026-12-09

Unicode 17.0 and a conformant normalizer (FREYA-1938).

### Changed (behaviour; minor bump)

- **All tables are now Unicode 17.0.0**: general category, scripts, line
  break, bidi, grapheme break, InCB, identifier, normalization, case and
  props. `normalization.unicode_version` reports "17.0.0". Text that uses
  code points assigned in 16.0 or 17.0 now gets their real properties,
  so results can differ from 0.3.0 for that text.
- `normalize` and `isNormalized` use a new streaming UAX #15 engine,
  ported from Freya's NFKC engine and extended to all four forms. The old
  engine failed NormalizationTest; the new one passes every line in all
  four forms, plus the Part 1 complement (every unlisted scalar value is
  unchanged). Results change wherever the old engine was wrong. For
  example, NFC of "D" + U+0323 + U+0307 is now U+1E0C U+0307.
- `isNormalized` no longer allocates. It still refuses malformed UTF-8
  (returns false).
- The conformance files in `tests/ucd/` (GraphemeBreakTest, CaseFolding,
  SpecialCasing, and now NormalizationTest) are the unmodified 17.0.0
  files.

### Added

- `normalizeInto(utf8, form, out)`: allocation-free normalization. It
  refuses rather than producing a different result: error.InvalidUtf8,
  error.NoSpaceLeft, or error.SegmentTooLong when more than `nf_window`
  (128) non-starters follow one starter. `normalize` grows its window
  instead, so it has no segment limit.
- `toNfkcCasefold(allocator, utf8)`: toNFKC_Casefold(X) =
  NFC(NFKC_CF(NFD(X))), the identifier-comparison form.
- `introducesPathSyntax(original, normalized)` and `PathSyntax`: report
  when normalization or case folding created a '/', NUL or ".." that the
  input did not have (e.g. U+FF0F -> '/', U+2025 -> ".."). A test checks
  that no scalar value maps to NUL under NFKC or toNFKC_Casefold.

### Fixed

- `tools/generate_ucd.py` reused cached UCD files from another Unicode
  version without noticing. It now reads the version from each file's
  header and refetches a mismatched cache entry; a download that reports
  the wrong version fails the generation.

## [0.3.0] - 2026-12-09

Generated case data and security properties (FREYA-1939). Before this
release, case mapping was hand-coded for a few scripts:
- CaseFolding.txt simple folding matched in only 200 of 1457 entries;
- `toUpperString("ß")` returned "ßS";
- `equalsIgnoreCase` ignored the one-to-many foldings.

### Changed (behaviour; minor bump)

- `toLower`, `toUpper`, `toTitle` and `caseFold` use the generated
  UnicodeData/CaseFolding tables (Unicode 15.1, the same version as the
  other tables). CaseFolding C+S is now 1457/1457.
- `toLowerString`, `toUpperString` and `toTitleString` apply the full
  mappings from the unconditional SpecialCasing.txt entries; for example,
  "straße" -> "STRASSE". Context- and language-dependent rules
  (Final_Sigma; tr, az and lt) are not applied.
- `compareIgnoreCase` and `equalsIgnoreCase` use full case folding (C + F).
  "straße" now equals "STRASSE", U+FB03 equals "ffi", and U+0130 equals
  "i" + U+0307. Dotless i (U+0131) stays distinct from "i".
  **Migration:** if you used `equalsIgnoreCase` for identity (usernames,
  keys), re-check stored data. Strings that differed under the old partial
  folding may now compare equal. For identifiers, prefer NFKC_Casefold
  (below) together with a confusables check.

### Added

- `case.caseFoldFull`, `toLowerFull`, `toUpperFull` and `toTitleFull`.
  Each writes 1 to 3 code points into a caller buffer, with no allocation.
- `case.caseFoldInto(input, out)` folds without allocating. It returns
  `error.InvalidUtf8` or `error.NoSpaceLeft`.
- `case.caseFoldString` is the allocating variant.
- `case.nfkcCasefoldMapping(cp)` gives the per-code-point NFKC_CF mapping
  from DerivedNormalizationProps. An empty result means the code point is
  removed, as with ZWSP and soft hyphen. The full toNFKC_Casefold(X), which
  is NFC(map(NFD(X))), needs the conformant normalizer from FREYA-1938.
- The `props` module (also `strings.props`) provides
  `isDefaultIgnorable`, `isBidiControl`, `isJoinControl`,
  `containsDefaultIgnorable` and `containsBidiControl`. The `contains*`
  functions fail closed on malformed UTF-8.
- Generated tables `src/unicode/data/case_props.zig` and `props.zig` come
  from `tools/generate_ucd.py`. Regeneration is byte-identical after
  `zig fmt`.
- `tests/ucd_conformance.zig` now also embeds the unmodified CaseFolding.txt
  and SpecialCasing.txt, and checks C+S and C+F folding plus the
  unconditional full mappings exactly. It also has NFKC_CF spot checks and
  a 20,000-case fuzz test for fold idempotence.
- `tests/ucd/` is excluded from the whitespace pre-commit hooks, so the UCD
  files stay byte-identical to unicode.org.

## [0.2.1] - 2026-12-09

### Fixed

- Grapheme segmentation now implements UAX #29 rule GB9c (Indic conjunct
  clusters) from the Indic_Conjunct_Break property. It replaces the old
  virama/consonant heuristic, which split `0915 094D 200D 0924` and joined
  `0061 094D` + `0924`. GraphemeBreakTest 15.1 went from 1182/1187 to
  1187/1187.

### Added

- `grapheme.getInCB`, `grapheme.InCB` and `grapheme.IncbState`, plus a
  defaulted `GraphemeState.incb` field. All additive.
- `src/unicode/data/incb.zig`, generated by `tools/generate_ucd.py` from
  DerivedCoreProperties.txt.
- `tests/ucd_conformance.zig`: the unmodified GraphemeBreakTest.txt (in
  `tests/ucd/`) now runs under plain `zig build test`, with zero tolerated
  failures.

### Deprecated

- `grapheme.isIndicVirama` and `grapheme.isIndicConsonant` are
  approximations. Segmentation no longer uses them.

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
