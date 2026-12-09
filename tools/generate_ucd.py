#!/usr/bin/env python3
"""
Unicode Character Database (UCD) Table Generator

Downloads UCD data files and generates Zig source code with lookup tables for:
- Canonical Combining Class (CCC)
- Decomposition mappings
- Composition mappings (for NFC)

Uses two-stage tables for efficient O(1) lookup with good compression.
"""

import os
import re
import sys
import urllib.request
from collections import defaultdict

UNICODE_VERSION = "17.0.0"
PUBLIC_BASE_URL = f"https://www.unicode.org/Public/{UNICODE_VERSION}/"
UCD_BASE_URL = PUBLIC_BASE_URL + "ucd/"

# Cache directory for downloaded files
CACHE_DIR = os.path.join(os.path.dirname(__file__), ".ucd_cache")


def ucd_file_version(data: str) -> str | None:
    """Unicode version a UCD file declares in its header, or None.

    Most files start with "# Name-X.Y.Z.txt"; emoji-data.txt carries
    "# Version: X.Y". UnicodeData.txt has no header (returns None).
    """
    head = data[:2048]
    m = re.search(r"^# [A-Za-z]+-(\d+\.\d+\.\d+)\.txt", head, re.MULTILINE)
    if m:
        return m.group(1)
    m = re.search(r"^# Version: (\d+)\.(\d+)(?:\.(\d+))?\s*$", head, re.MULTILINE)
    if m:
        return f"{m.group(1)}.{m.group(2)}.{m.group(3) or 0}"
    return None


def download_file(filename: str) -> str:
    """Download a UCD file if not cached."""
    cache_path = os.path.join(CACHE_DIR, filename)
    cache_dir = os.path.dirname(cache_path)
    os.makedirs(cache_dir, exist_ok=True)

    if os.path.exists(cache_path):
        with open(cache_path, "r", encoding="utf-8") as f:
            cached = f.read()
        found = ucd_file_version(cached)
        if found is None or found == UNICODE_VERSION:
            print(f"Using cached {filename}")
            return cached
        # Never mix versions: a cached file from another Unicode version
        # would silently produce tables for the wrong version.
        print(f"Cached {filename} is {found}, not {UNICODE_VERSION}; refetching")

    # UTS #39 data is published beside the UCD, not inside it.
    if filename.startswith(("security/", "idna/")):
        url = PUBLIC_BASE_URL + filename
    else:
        url = UCD_BASE_URL + filename
    print(f"Downloading {url}...")
    try:
        with urllib.request.urlopen(url) as response:
            data = response.read().decode("utf-8")
        found = ucd_file_version(data)
        if found is not None and found != UNICODE_VERSION:
            print(f"Error: {url} reports version {found}, expected {UNICODE_VERSION}")
            sys.exit(1)
        with open(cache_path, "w", encoding="utf-8") as f:
            f.write(data)
        return data
    except (OSError, UnicodeDecodeError) as e:  # URLError is an OSError
        print(f"Error downloading {filename}: {e}")
        sys.exit(1)


def parse_unicode_data(data: str) -> dict[int, dict]:
    """Parse UnicodeData.txt into a dictionary keyed by code point."""
    entries = {}

    for line in data.strip().split("\n"):
        if not line or line.startswith("#"):
            continue

        fields = line.split(";")
        if len(fields) < 15:
            continue

        cp = int(fields[0], 16)
        name = fields[1]
        category = fields[2]
        ccc = int(fields[3]) if fields[3] else 0
        decomp = fields[5]

        # Parse decomposition
        decomp_type = None
        decomp_mapping = []
        if decomp:
            if decomp.startswith("<"):
                # Compatibility decomposition
                end = decomp.index(">")
                decomp_type = decomp[1:end]
                decomp = decomp[end + 1 :].strip()
            if decomp:
                decomp_mapping = [int(x, 16) for x in decomp.split()]

        entries[cp] = {
            "name": name,
            "category": category,
            "ccc": ccc,
            "decomp_type": decomp_type,  # None = canonical, else compatibility
            "decomp_mapping": decomp_mapping,
        }

        # Handle ranges (e.g., CJK Ideographs)
        if name.endswith(", First>"):
            range_start = cp
        elif name.endswith(", Last>"):
            # Fill in the range with the same properties (except name)
            for range_cp in range(range_start + 1, cp):
                entries[range_cp] = {
                    "name": f"<range {hex(range_cp)}>",
                    "category": category,
                    "ccc": ccc,
                    "decomp_type": None,
                    "decomp_mapping": [],
                }

    return entries


def parse_normalization_props(data: str) -> tuple[dict[int, str], dict[int, str]]:
    """Parse DerivedNormalizationProps.txt for NFC_QC and NFKC_QC properties.

    Returns (nfc_qc, nfkc_qc) dictionaries mapping code point -> value ('N' or 'M').
    Code points not listed default to 'Y' (Yes).
    """
    nfc_qc = {}
    nfkc_qc = {}

    for line in data.strip().split("\n"):
        line = line.split("#")[0].strip()
        if not line:
            continue

        parts = line.split(";")
        if len(parts) < 3:
            continue

        range_part = parts[0].strip()
        prop = parts[1].strip()
        value = parts[2].strip()

        if prop not in ("NFC_QC", "NFKC_QC"):
            continue

        if ".." in range_part:
            start, end = range_part.split("..")
            cps = range(int(start, 16), int(end, 16) + 1)
        else:
            cps = [int(range_part, 16)]

        target_dict = nfc_qc if prop == "NFC_QC" else nfkc_qc
        for cp in cps:
            target_dict[cp] = value

    return nfc_qc, nfkc_qc


def build_qc_table(qc_data: dict[int, str]) -> tuple[list[int], list[int]]:
    """Build two-stage Quick_Check table.

    Returns (stage1, stage2) where:
    - stage1[block] = index into stage2
    - stage2[stage1[block] + (cp & 0xFF)] = QC value (0=Yes, 1=No, 2=Maybe)
    """
    BLOCK_SIZE = 256
    MAX_CODEPOINT = 0x10FFFF

    value_map = {"Y": 0, "N": 1, "M": 2}

    # Group code points by block
    blocks = defaultdict(lambda: [0] * BLOCK_SIZE)

    for cp, value in qc_data.items():
        if cp > MAX_CODEPOINT:
            continue
        block_idx = cp >> 8
        offset = cp & 0xFF
        blocks[block_idx][offset] = value_map.get(value, 0)

    # Deduplicate blocks
    stage1 = []
    stage2 = []
    block_to_index = {}

    for block_idx in range((MAX_CODEPOINT >> 8) + 1):
        block_data = tuple(blocks[block_idx])

        if block_data in block_to_index:
            stage1.append(block_to_index[block_data])
        else:
            index = len(stage2)
            block_to_index[block_data] = index
            stage1.append(index)
            stage2.extend(block_data)

    return stage1, stage2


def generate_zig_qc_table(
    stage1: list[int], stage2: list[int], prop_name: str, func_name: str
) -> str:
    """Generate Zig source for a Quick_Check lookup table."""
    lines = []
    lines.append(f"//! Generated Unicode {prop_name} Quick_Check table")
    lines.append("//! Unicode version: " + UNICODE_VERSION)
    lines.append("//! DO NOT EDIT - generated by tools/generate_ucd.py")
    lines.append("")
    lines.append('const types = @import("types");')
    lines.append("const Codepoint = types.Codepoint;")
    lines.append("")
    lines.append("/// Quick_Check result values")
    lines.append("/// 0 = Yes (default, character is allowed in this form)")
    lines.append("/// 1 = No (character is NOT allowed in this form)")
    lines.append("/// 2 = Maybe (character may or may not be allowed)")
    lines.append("pub const QcValue = u8;")
    lines.append("")

    # Stage 1 table
    prefix = prop_name.lower().replace("_", "")
    lines.append(f"/// Stage 1 index table ({len(stage1)} blocks)")
    lines.append(f"const {prefix}_stage1 = [_]u16{{")
    for i in range(0, len(stage1), 16):
        chunk = stage1[i : i + 16]
        lines.append("    " + ", ".join(f"{x}" for x in chunk) + ",")
    lines.append("};")
    lines.append("")

    # Stage 2 table
    lines.append(f"/// Stage 2 data table ({len(stage2)} entries)")
    lines.append(f"const {prefix}_stage2 = [_]u8{{")
    for i in range(0, len(stage2), 32):
        chunk = stage2[i : i + 32]
        lines.append("    " + ", ".join(f"{x}" for x in chunk) + ",")
    lines.append("};")
    lines.append("")

    # Lookup function
    lines.append(f"/// Gets the {prop_name} Quick_Check value for a code point")
    lines.append("/// Returns 0 (Yes), 1 (No), or 2 (Maybe)")
    lines.append(f"pub fn {func_name}(cp: Codepoint) QcValue {{")
    lines.append("    if (cp > 0x10FFFF) return 0;")
    lines.append("    const block = @as(usize, cp >> 8);")
    lines.append(f"    if (block >= {prefix}_stage1.len) return 0;")
    lines.append("    const offset = @as(usize, cp & 0xFF);")
    lines.append(f"    const stage2_idx = {prefix}_stage1[block] + offset;")
    lines.append(f"    if (stage2_idx >= {prefix}_stage2.len) return 0;")
    lines.append(f"    return {prefix}_stage2[stage2_idx];")
    lines.append("}")
    lines.append("")

    return "\n".join(lines)


def build_general_category_table(
    entries: dict[int, dict],
) -> tuple[list[int], list[int]]:
    """Build two-stage General Category table.

    Returns (stage1, stage2) where:
    - stage1[block] = index into stage2
    - stage2[stage1[block] + (cp & 0xFF)] = GeneralCategory enum value (u8)

    Maps two-letter category codes to the same u8 values as types.GeneralCategory
    in the Zig codebase.
    """
    BLOCK_SIZE = 256
    MAX_CODEPOINT = 0x10FFFF

    # Must match types.GeneralCategory enum values exactly
    CATEGORY_MAP = {
        "Lu": 0,  # Letter, uppercase
        "Ll": 1,  # Letter, lowercase
        "Lt": 2,  # Letter, titlecase
        "Lm": 3,  # Letter, modifier
        "Lo": 4,  # Letter, other
        "Mn": 5,  # Mark, nonspacing
        "Mc": 6,  # Mark, spacing combining
        "Me": 7,  # Mark, enclosing
        "Nd": 8,  # Number, decimal digit
        "Nl": 9,  # Number, letter
        "No": 10,  # Number, other
        "Pc": 11,  # Punctuation, connector
        "Pd": 12,  # Punctuation, dash
        "Ps": 13,  # Punctuation, open
        "Pe": 14,  # Punctuation, close
        "Pi": 15,  # Punctuation, initial quote
        "Pf": 16,  # Punctuation, final quote
        "Po": 17,  # Punctuation, other
        "Sm": 18,  # Symbol, math
        "Sc": 19,  # Symbol, currency
        "Sk": 20,  # Symbol, modifier
        "So": 21,  # Symbol, other
        "Zs": 22,  # Separator, space
        "Zl": 23,  # Separator, line
        "Zp": 24,  # Separator, paragraph
        "Cc": 25,  # Other, control
        "Cf": 26,  # Other, format
        "Cs": 27,  # Other, surrogate
        "Co": 28,  # Other, private use
        "Cn": 29,  # Other, not assigned
    }
    DEFAULT_CN = 29  # Cn = not assigned

    # Group code points by block
    blocks = defaultdict(lambda: [DEFAULT_CN] * BLOCK_SIZE)

    for cp, entry in entries.items():
        if cp > MAX_CODEPOINT:
            continue
        block_idx = cp >> 8
        offset = cp & 0xFF
        blocks[block_idx][offset] = CATEGORY_MAP.get(entry["category"], DEFAULT_CN)

    # Mark surrogates as Cs (U+D800..U+DFFF)
    for cp in range(0xD800, 0xE000):
        block_idx = cp >> 8
        offset = cp & 0xFF
        blocks[block_idx][offset] = CATEGORY_MAP["Cs"]

    # Mark private use areas as Co
    for cp in range(0xE000, 0xF900):
        if cp not in entries:
            block_idx = cp >> 8
            offset = cp & 0xFF
            blocks[block_idx][offset] = CATEGORY_MAP["Co"]
    for cp in range(0xF0000, 0xFFFFE):
        if cp not in entries:
            block_idx = cp >> 8
            offset = cp & 0xFF
            blocks[block_idx][offset] = CATEGORY_MAP["Co"]
    for cp in range(0x100000, 0x10FFFE):
        if cp not in entries:
            block_idx = cp >> 8
            offset = cp & 0xFF
            blocks[block_idx][offset] = CATEGORY_MAP["Co"]

    # Deduplicate blocks
    stage1 = []
    stage2 = []
    block_to_index = {}

    for block_idx in range((MAX_CODEPOINT >> 8) + 1):
        block_data = tuple(blocks[block_idx])

        if block_data in block_to_index:
            stage1.append(block_to_index[block_data])
        else:
            index = len(stage2)
            block_to_index[block_data] = index
            stage1.append(index)
            stage2.extend(block_data)

    return stage1, stage2


def generate_zig_general_category_table(stage1: list[int], stage2: list[int]) -> str:
    """Generate Zig source for General Category lookup table."""
    lines = []
    lines.append("//! Generated Unicode General Category table")
    lines.append("//! Unicode version: " + UNICODE_VERSION)
    lines.append("//! DO NOT EDIT - generated by tools/generate_ucd.py")
    lines.append("")
    lines.append('const std = @import("std");')
    lines.append('const types = @import("types");')
    lines.append("const Codepoint = types.Codepoint;")
    lines.append("const GeneralCategory = types.GeneralCategory;")
    lines.append("")

    # Stage 1 table
    lines.append(f"/// Stage 1 index table ({len(stage1)} blocks)")
    lines.append("const gc_stage1 = [_]u16{")
    for i in range(0, len(stage1), 16):
        chunk = stage1[i : i + 16]
        lines.append("    " + ", ".join(f"{x}" for x in chunk) + ",")
    lines.append("};")
    lines.append("")

    # Stage 2 table
    lines.append(f"/// Stage 2 data table ({len(stage2)} entries)")
    lines.append("const gc_stage2 = [_]u8{")
    for i in range(0, len(stage2), 32):
        chunk = stage2[i : i + 32]
        lines.append("    " + ", ".join(f"{x}" for x in chunk) + ",")
    lines.append("};")
    lines.append("")

    # Lookup function
    lines.append(
        "/// Gets the General Category for a code point using two-stage trie lookup"
    )
    lines.append("pub fn getGeneralCategory(cp: Codepoint) GeneralCategory {")
    lines.append("    if (cp > 0x10FFFF) return .Cn;")
    lines.append("    const block = @as(usize, cp >> 8);")
    lines.append("    if (block >= gc_stage1.len) return .Cn;")
    lines.append("    const offset = @as(usize, cp & 0xFF);")
    lines.append("    const stage2_idx = gc_stage1[block] + offset;")
    lines.append("    if (stage2_idx >= gc_stage2.len) return .Cn;")
    lines.append(
        "    // Never panic on an out-of-enum table value (fail to the UCD default)."
    )
    lines.append(
        "    return std.enums.fromInt(GeneralCategory, gc_stage2[stage2_idx]) orelse .Cn;"
    )
    lines.append("}")
    lines.append("")

    return "\n".join(lines)


def parse_grapheme_break_property(data: str) -> dict[int, str]:
    """Parse GraphemeBreakProperty.txt into a dictionary of code point -> property.

    The file uses the same range format as Scripts.txt.
    """
    props = {}
    for line in data.split("\n"):
        line = line.split("#")[0].strip()
        if not line:
            continue

        parts = line.split(";")
        if len(parts) < 2:
            continue

        range_part = parts[0].strip()
        prop = parts[1].strip()

        if ".." in range_part:
            start, end = range_part.split("..")
            for cp in range(int(start, 16), int(end, 16) + 1):
                props[cp] = prop
        else:
            props[int(range_part, 16)] = prop

    return props


def parse_extended_pictographic(data: str) -> set[int]:
    """Parse emoji-data.txt for Extended_Pictographic property."""
    eps = set()
    for line in data.split("\n"):
        line = line.split("#")[0].strip()
        if not line:
            continue

        parts = line.split(";")
        if len(parts) < 2:
            continue

        range_part = parts[0].strip()
        prop = parts[1].strip()

        if prop != "Extended_Pictographic":
            continue

        if ".." in range_part:
            start, end = range_part.split("..")
            for cp in range(int(start, 16), int(end, 16) + 1):
                eps.add(cp)
        else:
            eps.add(int(range_part, 16))

    return eps


def build_grapheme_break_table(
    gbp: dict[int, str], extended_pictographic: set[int]
) -> tuple[list[int], list[int]]:
    """Build two-stage Grapheme Break property table.

    Returns (stage1, stage2) where:
    - stage1[block] = index into stage2
    - stage2[stage1[block] + (cp & 0xFF)] = GraphemeBreak enum value (u8)

    Must match the GraphemeBreak enum in grapheme.zig exactly.
    """
    BLOCK_SIZE = 256
    MAX_CODEPOINT = 0x10FFFF

    # Must match GraphemeBreak enum in grapheme.zig
    GB_MAP = {
        "Other": 0,
        "CR": 1,
        "LF": 2,
        "Control": 3,
        "Extend": 4,
        "ZWJ": 5,
        "Regional_Indicator": 6,
        "Prepend": 7,
        "SpacingMark": 8,
        "L": 9,
        "V": 10,
        "T": 11,
        "LV": 12,
        "LVT": 13,
        "Extended_Pictographic": 14,
    }
    DEFAULT_OTHER = 0

    # Group code points by block
    blocks = defaultdict(lambda: [DEFAULT_OTHER] * BLOCK_SIZE)

    for cp, prop in gbp.items():
        if cp > MAX_CODEPOINT:
            continue
        block_idx = cp >> 8
        offset = cp & 0xFF
        blocks[block_idx][offset] = GB_MAP.get(prop, DEFAULT_OTHER)

    # Add Extended_Pictographic from emoji data
    for cp in extended_pictographic:
        if cp > MAX_CODEPOINT:
            continue
        block_idx = cp >> 8
        offset = cp & 0xFF
        # Only set if not already set to a more specific property
        if blocks[block_idx][offset] == DEFAULT_OTHER:
            blocks[block_idx][offset] = GB_MAP["Extended_Pictographic"]

    # Deduplicate blocks
    stage1 = []
    stage2 = []
    block_to_index = {}

    for block_idx in range((MAX_CODEPOINT >> 8) + 1):
        block_data = tuple(blocks[block_idx])

        if block_data in block_to_index:
            stage1.append(block_to_index[block_data])
        else:
            index = len(stage2)
            block_to_index[block_data] = index
            stage1.append(index)
            stage2.extend(block_data)

    return stage1, stage2


def generate_zig_grapheme_break_table(stage1: list[int], stage2: list[int]) -> str:
    """Generate Zig source for Grapheme Break property lookup table."""
    lines = []
    lines.append("//! Generated Unicode Grapheme Break Property table (UAX #29)")
    lines.append("//! Unicode version: " + UNICODE_VERSION)
    lines.append("//! DO NOT EDIT - generated by tools/generate_ucd.py")
    lines.append("")
    lines.append("/// Grapheme cluster break property")
    lines.append("/// Must match the GraphemeBreak enum in grapheme.zig")
    lines.append("pub const GraphemeBreak = enum(u8) {")
    lines.append("    Other = 0,")
    lines.append("    CR = 1,")
    lines.append("    LF = 2,")
    lines.append("    Control = 3,")
    lines.append("    Extend = 4,")
    lines.append("    ZWJ = 5,")
    lines.append("    Regional_Indicator = 6,")
    lines.append("    Prepend = 7,")
    lines.append("    SpacingMark = 8,")
    lines.append("    L = 9,")
    lines.append("    V = 10,")
    lines.append("    T = 11,")
    lines.append("    LV = 12,")
    lines.append("    LVT = 13,")
    lines.append("    Extended_Pictographic = 14,")
    lines.append("};")
    lines.append("")

    lines.append('const std = @import("std");')
    lines.append("const Codepoint = u21;")
    lines.append("")

    # Stage 1 table
    lines.append(f"/// Stage 1 index table ({len(stage1)} blocks)")
    lines.append("const gb_stage1 = [_]u16{")
    for i in range(0, len(stage1), 16):
        chunk = stage1[i : i + 16]
        lines.append("    " + ", ".join(f"{x}" for x in chunk) + ",")
    lines.append("};")
    lines.append("")

    # Stage 2 table
    lines.append(f"/// Stage 2 data table ({len(stage2)} entries)")
    lines.append("const gb_stage2 = [_]u8{")
    for i in range(0, len(stage2), 32):
        chunk = stage2[i : i + 32]
        lines.append("    " + ", ".join(f"{x}" for x in chunk) + ",")
    lines.append("};")
    lines.append("")

    # Lookup function
    lines.append(
        "/// Gets the Grapheme Break property for a code point using two-stage trie lookup"
    )
    lines.append("pub fn getGraphemeBreakProperty(cp: Codepoint) GraphemeBreak {")
    lines.append("    if (cp > 0x10FFFF) return .Other;")
    lines.append("    const block = @as(usize, cp >> 8);")
    lines.append("    if (block >= gb_stage1.len) return .Other;")
    lines.append("    const offset = @as(usize, cp & 0xFF);")
    lines.append("    const stage2_idx = gb_stage1[block] + offset;")
    lines.append("    if (stage2_idx >= gb_stage2.len) return .Other;")
    lines.append(
        "    // Never panic on an out-of-enum table value (fail to the UCD default)."
    )
    lines.append(
        "    return std.enums.fromInt(GraphemeBreak, gb_stage2[stage2_idx]) orelse .Other;"
    )
    lines.append("}")
    lines.append("")

    return "\n".join(lines)


def parse_composition_exclusions(data: str) -> set[int]:
    """Parse CompositionExclusions.txt."""
    exclusions = set()

    for line in data.strip().split("\n"):
        line = line.split("#")[0].strip()
        if not line:
            continue

        if ".." in line:
            start, end = line.split("..")
            for cp in range(int(start, 16), int(end, 16) + 1):
                exclusions.add(cp)
        else:
            exclusions.add(int(line, 16))

    return exclusions


def build_ccc_table(entries: dict[int, dict]) -> tuple[list[int], list[int]]:
    """Build two-stage CCC table.

    Returns (stage1, stage2) where:
    - stage1[block] = index into stage2
    - stage2[stage1[block] + (cp & 0xFF)] = CCC value
    """
    BLOCK_SIZE = 256
    MAX_CODEPOINT = 0x10FFFF

    # Group code points by block
    blocks = defaultdict(lambda: [0] * BLOCK_SIZE)

    for cp, entry in entries.items():
        if cp > MAX_CODEPOINT:
            continue
        block_idx = cp >> 8
        offset = cp & 0xFF
        blocks[block_idx][offset] = entry["ccc"]

    # Deduplicate blocks
    stage1 = []
    stage2 = []
    block_to_index = {}

    for block_idx in range((MAX_CODEPOINT >> 8) + 1):
        block_data = tuple(blocks[block_idx])

        if block_data in block_to_index:
            stage1.append(block_to_index[block_data])
        else:
            index = len(stage2)
            block_to_index[block_data] = index
            stage1.append(index)
            stage2.extend(block_data)

    return stage1, stage2


def build_decomposition_table(entries: dict[int, dict]) -> dict[int, list[int]]:
    """Build canonical decomposition mapping table.

    Only includes canonical decompositions (not compatibility).
    """
    decompositions = {}

    for cp, entry in entries.items():
        if entry["decomp_mapping"] and entry["decomp_type"] is None:
            # Canonical decomposition
            decompositions[cp] = entry["decomp_mapping"]

    # Add Hangul syllable decomposition is handled algorithmically
    # (no need to store in table)

    return decompositions


def build_composition_table(
    entries: dict[int, dict], exclusions: set[int]
) -> list[tuple[int, int, int]]:
    """Build canonical composition mapping table.

    Returns list of (starter, combiner, composite) tuples.
    Excludes composition exclusions per UAX #15.
    """
    compositions = []

    for cp, entry in entries.items():
        # Only consider canonical decompositions of length 2
        if entry["decomp_type"] is not None:
            continue  # Skip compatibility decompositions

        mapping = entry["decomp_mapping"]
        if len(mapping) != 2:
            continue

        starter, combiner = mapping

        # Check composition exclusions
        if cp in exclusions:
            continue

        # The starter must be a starter (CCC = 0)
        if starter in entries and entries[starter]["ccc"] != 0:
            continue

        compositions.append((starter, combiner, cp))

    # Sort for efficient lookup
    compositions.sort()

    return compositions


def generate_zig_ccc_table(stage1: list[int], stage2: list[int]) -> str:
    """Generate Zig source for CCC lookup table."""
    lines = []
    lines.append("//! Generated Unicode Canonical Combining Class table")
    lines.append("//! Unicode version: " + UNICODE_VERSION)
    lines.append("//! DO NOT EDIT - generated by tools/generate_ucd.py")
    lines.append("")
    lines.append('const types = @import("types");')
    lines.append("const Codepoint = types.Codepoint;")
    lines.append("")
    lines.append("/// Canonical Combining Class type")
    lines.append("pub const CombiningClass = u8;")
    lines.append("")

    # Stage 1 table
    lines.append(f"/// Stage 1 index table ({len(stage1)} blocks)")
    lines.append("const ccc_stage1 = [_]u16{")
    for i in range(0, len(stage1), 16):
        chunk = stage1[i : i + 16]
        lines.append("    " + ", ".join(f"{x}" for x in chunk) + ",")
    lines.append("};")
    lines.append("")

    # Stage 2 table
    lines.append(f"/// Stage 2 data table ({len(stage2)} entries)")
    lines.append("const ccc_stage2 = [_]u8{")
    for i in range(0, len(stage2), 32):
        chunk = stage2[i : i + 32]
        lines.append("    " + ", ".join(f"{x}" for x in chunk) + ",")
    lines.append("};")
    lines.append("")

    # Lookup function
    lines.append("/// Gets the Canonical Combining Class for a code point")
    lines.append("pub fn getCombiningClass(cp: Codepoint) CombiningClass {")
    lines.append("    if (cp > 0x10FFFF) return 0;")
    lines.append("    const block = @as(usize, cp >> 8);")
    lines.append("    if (block >= ccc_stage1.len) return 0;")
    lines.append("    const offset = @as(usize, cp & 0xFF);")
    lines.append("    const stage2_idx = ccc_stage1[block] + offset;")
    lines.append("    if (stage2_idx >= ccc_stage2.len) return 0;")
    lines.append("    return ccc_stage2[stage2_idx];")
    lines.append("}")
    lines.append("")
    lines.append("/// Checks if a code point is a starter (CCC = 0)")
    lines.append("pub fn isStarter(cp: Codepoint) bool {")
    lines.append("    return getCombiningClass(cp) == 0;")
    lines.append("}")
    lines.append("")

    return "\n".join(lines)


def generate_zig_decomposition_table(decompositions: dict[int, list[int]]) -> str:
    """Generate Zig source for decomposition lookup table with block index for O(1) narrowing."""
    lines = []
    lines.append("//! Generated Unicode Decomposition Mappings")
    lines.append("//! Unicode version: " + UNICODE_VERSION)
    lines.append("//! DO NOT EDIT - generated by tools/generate_ucd.py")
    lines.append("")
    lines.append('const types = @import("types");')
    lines.append("const Codepoint = types.Codepoint;")
    lines.append("")

    # Group by decomposition length for efficiency
    by_length = defaultdict(list)
    for cp, mapping in sorted(decompositions.items()):
        by_length[len(mapping)].append((cp, mapping))

    # Generate named types for each decomposition length
    for length in sorted(by_length.keys()):
        if length == 0:
            continue
        lines.append(f"/// Entry type for decompositions of length {length}")
        lines.append(
            f"const DecompEntry{length} = struct {{ cp: Codepoint, decomp: [{length}]Codepoint }};"
        )
    lines.append("")

    # Generate length-specific tables and block indices
    for length, entries in sorted(by_length.items()):
        if length == 0:
            continue
        lines.append(f"/// Decompositions of length {length} ({len(entries)} entries)")
        lines.append(f"const decomp_len{length} = [_]DecompEntry{length} {{")
        for cp, mapping in entries:
            mapping_str = ", ".join(f"0x{x:04X}" for x in mapping)
            lines.append(
                f"    .{{ .cp = 0x{cp:04X}, .decomp = .{{ {mapping_str} }} }},"
            )
        lines.append("};")
        lines.append("")

        # Build block index: for each block (cp >> 8), store [start, end) into entries
        cps = [cp for cp, _ in entries]
        max_block = max(cp >> 8 for cp in cps) if cps else 0
        block_ranges = []
        for block_num in range(max_block + 1):
            # Find start and end indices for this block
            start = None
            end = 0
            for i, cp in enumerate(cps):
                if cp >> 8 == block_num:
                    if start is None:
                        start = i
                    end = i + 1
            if start is None:
                block_ranges.append((0, 0))
            else:
                block_ranges.append((start, end))

        lines.append(
            f"/// Block index for decomp_len{length}: maps (cp >> 8) to [start, end) range"
        )
        lines.append(
            f"/// {len(block_ranges)} blocks, enabling O(1) narrowing of search space"
        )
        lines.append(f"const decomp{length}_block_index = [_][2]u16 {{")
        for i in range(0, len(block_ranges), 8):
            chunk = block_ranges[i : i + 8]
            items = ", ".join(f".{{ {s}, {e} }}" for s, e in chunk)
            lines.append(f"    {items},")
        lines.append("};")
        lines.append("")

    # Lookup function with block index
    lines.append("/// Gets the canonical decomposition of a code point")
    lines.append("/// Returns null if no decomposition exists")
    lines.append(
        "/// Uses block index for O(1) narrowing, then short binary search within block"
    )
    lines.append("pub fn getDecomposition(cp: Codepoint) ?[]const Codepoint {")
    lines.append("    // Check each length table with block-indexed binary search")

    for length in sorted(by_length.keys()):
        if length == 0:
            continue
        lines.append(f"    if (blockSearchDecomp{length}(cp)) |result| {{")
        lines.append("        return &result.decomp;")
        lines.append("    }")

    lines.append("    return null;")
    lines.append("}")
    lines.append("")

    # Block-indexed search helpers
    for length in sorted(by_length.keys()):
        if length == 0:
            continue
        lines.append(
            f"fn blockSearchDecomp{length}(cp: Codepoint) ?*const DecompEntry{length} {{"
        )
        lines.append("    const block = @as(usize, cp >> 8);")
        lines.append(f"    if (block >= decomp{length}_block_index.len) return null;")
        lines.append(f"    const range = decomp{length}_block_index[block];")
        lines.append("    var left: usize = range[0];")
        lines.append("    var right: usize = range[1];")
        lines.append("    while (left < right) {")
        lines.append("        const mid = left + (right - left) / 2;")
        lines.append(f"        if (decomp_len{length}[mid].cp == cp) {{")
        lines.append(f"            return &decomp_len{length}[mid];")
        lines.append(f"        }} else if (decomp_len{length}[mid].cp < cp) {{")
        lines.append("            left = mid + 1;")
        lines.append("        } else {")
        lines.append("            right = mid;")
        lines.append("        }")
        lines.append("    }")
        lines.append("    return null;")
        lines.append("}")
        lines.append("")

    return "\n".join(lines)


def generate_zig_composition_table(compositions: list[tuple[int, int, int]]) -> str:
    """Generate Zig source for composition lookup table with block index for O(1) narrowing."""
    lines = []
    lines.append("//! Generated Unicode Composition Mappings")
    lines.append("//! Unicode version: " + UNICODE_VERSION)
    lines.append("//! DO NOT EDIT - generated by tools/generate_ucd.py")
    lines.append("")
    lines.append('const types = @import("types");')
    lines.append("const Codepoint = types.Codepoint;")
    lines.append("")

    lines.append(f"/// Composition pairs ({len(compositions)} entries)")
    lines.append("/// Sorted by (starter, combiner) for binary search")
    lines.append(
        "const composition_pairs = [_]struct { starter: Codepoint, combiner: Codepoint, composite: Codepoint } {"
    )
    for starter, combiner, composite in compositions:
        lines.append(
            f"    .{{ .starter = 0x{starter:04X}, .combiner = 0x{combiner:04X}, .composite = 0x{composite:04X} }},"
        )
    lines.append("};")
    lines.append("")

    # Build block index on starter codepoint
    starters = [s for s, _, _ in compositions]
    max_block = max(s >> 8 for s in starters) if starters else 0
    block_ranges = []
    for block_num in range(max_block + 1):
        start = None
        end = 0
        for i, starter in enumerate(starters):
            if starter >> 8 == block_num:
                if start is None:
                    start = i
                end = i + 1
        if start is None:
            block_ranges.append((0, 0))
        else:
            block_ranges.append((start, end))

    lines.append(
        "/// Block index for composition_pairs: maps (starter >> 8) to [start, end) range"
    )
    lines.append(
        f"/// {len(block_ranges)} blocks, enabling O(1) narrowing of search space"
    )
    lines.append("const comp_block_index = [_][2]u16 {")
    for i in range(0, len(block_ranges), 8):
        chunk = block_ranges[i : i + 8]
        items = ", ".join(f".{{ {s}, {e} }}" for s, e in chunk)
        lines.append(f"    {items},")
    lines.append("};")
    lines.append("")

    # Lookup function with block-indexed binary search
    lines.append("/// Looks up a primary composite for a (starter, combiner) pair")
    lines.append("/// Returns null if no composite exists")
    lines.append(
        "/// Uses block index on starter for O(1) narrowing, then short binary search"
    )
    lines.append(
        "pub fn getComposite(starter: Codepoint, combiner: Codepoint) ?Codepoint {"
    )
    lines.append("    // Check Hangul first (algorithmic composition)")
    lines.append("    if (composeHangul(starter, combiner)) |composite| {")
    lines.append("        return composite;")
    lines.append("    }")
    lines.append("")
    lines.append("    // Use block index to narrow search range")
    lines.append("    const block = @as(usize, starter >> 8);")
    lines.append("    if (block >= comp_block_index.len) return null;")
    lines.append("    const range = comp_block_index[block];")
    lines.append("    var left: usize = range[0];")
    lines.append("    var right: usize = range[1];")
    lines.append("    while (left < right) {")
    lines.append("        const mid = left + (right - left) / 2;")
    lines.append("        const entry = composition_pairs[mid];")
    lines.append(
        "        if (entry.starter == starter and entry.combiner == combiner) {"
    )
    lines.append("            return entry.composite;")
    lines.append(
        "        } else if (entry.starter < starter or (entry.starter == starter and entry.combiner < combiner)) {"
    )
    lines.append("            left = mid + 1;")
    lines.append("        } else {")
    lines.append("            right = mid;")
    lines.append("        }")
    lines.append("    }")
    lines.append("    return null;")
    lines.append("}")
    lines.append("")

    # Hangul composition constants and function
    lines.append("/// Hangul syllable composition constants")
    lines.append("const HANGUL = struct {")
    lines.append("    const S_BASE: u21 = 0xAC00;")
    lines.append("    const L_BASE: u21 = 0x1100;")
    lines.append("    const V_BASE: u21 = 0x1161;")
    lines.append("    const T_BASE: u21 = 0x11A7;")
    lines.append("    const L_COUNT: u21 = 19;")
    lines.append("    const V_COUNT: u21 = 21;")
    lines.append("    const T_COUNT: u21 = 28;")
    lines.append("    const N_COUNT: u21 = V_COUNT * T_COUNT;")
    lines.append("    const S_COUNT: u21 = L_COUNT * N_COUNT;")
    lines.append("};")
    lines.append("")
    lines.append("/// Composes Hangul jamo algorithmically")
    lines.append("fn composeHangul(first: Codepoint, second: Codepoint) ?Codepoint {")
    lines.append("    // Check for L + V -> LV")
    lines.append(
        "    if (first >= HANGUL.L_BASE and first < HANGUL.L_BASE + HANGUL.L_COUNT) {"
    )
    lines.append(
        "        if (second >= HANGUL.V_BASE and second < HANGUL.V_BASE + HANGUL.V_COUNT) {"
    )
    lines.append("            const l_index = first - HANGUL.L_BASE;")
    lines.append("            const v_index = second - HANGUL.V_BASE;")
    lines.append(
        "            return HANGUL.S_BASE + (l_index * HANGUL.N_COUNT) + (v_index * HANGUL.T_COUNT);"
    )
    lines.append("        }")
    lines.append("    }")
    lines.append("")
    lines.append("    // Check for LV + T -> LVT")
    lines.append(
        "    if (first >= HANGUL.S_BASE and first < HANGUL.S_BASE + HANGUL.S_COUNT) {"
    )
    lines.append("        const s_index = first - HANGUL.S_BASE;")
    lines.append("        if (s_index % HANGUL.T_COUNT == 0) {")
    lines.append(
        "            if (second > HANGUL.T_BASE and second < HANGUL.T_BASE + HANGUL.T_COUNT) {"
    )
    lines.append("                return first + (second - HANGUL.T_BASE);")
    lines.append("            }")
    lines.append("        }")
    lines.append("    }")
    lines.append("")
    lines.append("    return null;")
    lines.append("}")
    lines.append("")

    return "\n".join(lines)


# ============================================================================
# Script Detection (UAX #24)
# ============================================================================


def parse_scripts(data: str) -> dict[int, str]:
    """Parse Scripts.txt into a dictionary of code point -> script name."""
    scripts = {}
    for line in data.split("\n"):
        line = line.split("#")[0].strip()
        if not line:
            continue

        parts = line.split(";")
        if len(parts) < 2:
            continue

        range_part = parts[0].strip()
        script = parts[1].strip()

        if ".." in range_part:
            start, end = range_part.split("..")
            for cp in range(int(start, 16), int(end, 16) + 1):
                scripts[cp] = script
        else:
            scripts[int(range_part, 16)] = script

    return scripts


def generate_zig_scripts_table(scripts: dict[int, str]) -> str:
    """Generate Zig source for script detection."""
    lines = []
    lines.append("//! Generated Unicode Script Properties (UAX #24)")
    lines.append("//! Unicode version: " + UNICODE_VERSION)
    lines.append("//! DO NOT EDIT - generated by tools/generate_ucd.py")
    lines.append("")
    lines.append('const std = @import("std");')
    lines.append('const types = @import("types");')
    lines.append("const Codepoint = types.Codepoint;")
    lines.append("")

    # Get unique scripts
    unique_scripts = sorted(set(scripts.values()))

    # Generate Script enum
    lines.append("/// Unicode Script values")
    lines.append("pub const Script = enum(u8) {")
    for i, script in enumerate(unique_scripts):
        lines.append(f"    {script} = {i},")
    lines.append("    Unknown = 255,")
    lines.append("};")
    lines.append("")

    # Build two-stage table similar to CCC
    BLOCK_SIZE = 256
    MAX_CP = max(scripts.keys()) if scripts else 0
    num_blocks = (MAX_CP // BLOCK_SIZE) + 1

    # Create script ID mapping
    script_to_id = {s: i for i, s in enumerate(unique_scripts)}

    # Build stage2 blocks and deduplicate
    stage2_blocks = []
    stage1 = []
    block_to_idx = {}

    for block_num in range(num_blocks):
        block_start = block_num * BLOCK_SIZE
        block = []
        for offset in range(BLOCK_SIZE):
            cp = block_start + offset
            if cp in scripts:
                block.append(script_to_id[scripts[cp]])
            else:
                block.append(255)  # Unknown

        block_tuple = tuple(block)
        if block_tuple in block_to_idx:
            stage1.append(block_to_idx[block_tuple])
        else:
            idx = len(stage2_blocks) * BLOCK_SIZE
            block_to_idx[block_tuple] = idx
            stage2_blocks.append(block)
            stage1.append(idx)

    stage2 = []
    for block in stage2_blocks:
        stage2.extend(block)

    # Generate stage1 table
    lines.append(f"/// Stage 1 block index ({len(stage1)} entries)")
    lines.append("const script_stage1 = [_]u16{")
    for i in range(0, len(stage1), 16):
        chunk = stage1[i : i + 16]
        lines.append("    " + ", ".join(f"{x}" for x in chunk) + ",")
    lines.append("};")
    lines.append("")

    # Generate stage2 table
    lines.append(f"/// Stage 2 script values ({len(stage2)} entries)")
    lines.append("const script_stage2 = [_]u8{")
    for i in range(0, len(stage2), 32):
        chunk = stage2[i : i + 32]
        lines.append("    " + ", ".join(f"{x}" for x in chunk) + ",")
    lines.append("};")
    lines.append("")

    # Lookup function
    lines.append("/// Gets the Script for a code point")
    lines.append("pub fn getScript(cp: Codepoint) Script {")
    lines.append("    if (cp > 0x10FFFF) return .Unknown;")
    lines.append("    const block = @as(usize, cp >> 8);")
    lines.append("    if (block >= script_stage1.len) return .Unknown;")
    lines.append("    const offset = @as(usize, cp & 0xFF);")
    lines.append("    const stage2_idx = script_stage1[block] + offset;")
    lines.append("    if (stage2_idx >= script_stage2.len) return .Unknown;")
    lines.append(
        "    // Never panic on an out-of-enum table value (fail to the UCD default)."
    )
    lines.append(
        "    return std.enums.fromInt(Script, script_stage2[stage2_idx]) orelse .Unknown;"
    )
    lines.append("}")
    lines.append("")

    # Convenience functions
    lines.append("/// Checks if a code point belongs to a specific script")
    lines.append("pub fn isScript(cp: Codepoint, script: Script) bool {")
    lines.append("    return getScript(cp) == script;")
    lines.append("}")
    lines.append("")

    lines.append(
        "/// Checks if a string contains only characters from the given script (plus Common/Inherited)"
    )
    lines.append("pub fn isScriptHomogeneous(text: []const u8, script: Script) bool {")
    lines.append(
        "    var iter = types.strict_utf8.Iterator.init(text) catch return false;"
    )
    lines.append("    while (iter.next()) |cp| {")
    lines.append("        const s = getScript(cp);")
    lines.append("        if (s != script and s != .Common and s != .Inherited) {")
    lines.append("            return false;")
    lines.append("        }")
    lines.append("    }")
    lines.append("    return true;")
    lines.append("}")
    lines.append("")

    return "\n".join(lines)


# ============================================================================
# Line Breaking (UAX #14)
# ============================================================================


def parse_line_break(data: str) -> dict[int, str]:
    """Parse LineBreak.txt into a dictionary of code point -> line break class."""
    lb_classes = {}
    for line in data.split("\n"):
        line = line.split("#")[0].strip()
        if not line:
            continue

        parts = line.split(";")
        if len(parts) < 2:
            continue

        range_part = parts[0].strip()
        lb_class = parts[1].strip()

        if ".." in range_part:
            start, end = range_part.split("..")
            for cp in range(int(start, 16), int(end, 16) + 1):
                lb_classes[cp] = lb_class
        else:
            lb_classes[int(range_part, 16)] = lb_class

    return lb_classes


def generate_zig_line_break_table(lb_classes: dict[int, str]) -> str:
    """Generate Zig source for line breaking properties."""
    lines = []
    lines.append("//! Generated Unicode Line Break Properties (UAX #14)")
    lines.append("//! Unicode version: " + UNICODE_VERSION)
    lines.append("//! DO NOT EDIT - generated by tools/generate_ucd.py")
    lines.append("")
    lines.append('const std = @import("std");')
    lines.append('const types = @import("types");')
    lines.append("const Codepoint = types.Codepoint;")
    lines.append("")

    # Get unique line break classes
    unique_classes = sorted(set(lb_classes.values()))

    # Generate LineBreakClass enum
    lines.append("/// Unicode Line Break Classes (UAX #14)")
    lines.append("pub const LineBreakClass = enum(u8) {")
    for i, cls in enumerate(unique_classes):
        lines.append(f"    {cls} = {i},")
    # Only add XX if not already present in the data
    if "XX" not in unique_classes:
        lines.append("    XX = 255, // Unknown")
    lines.append("};")
    lines.append("")

    # Build two-stage table
    BLOCK_SIZE = 256
    MAX_CP = max(lb_classes.keys()) if lb_classes else 0
    num_blocks = (MAX_CP // BLOCK_SIZE) + 1

    class_to_id = {c: i for i, c in enumerate(unique_classes)}

    stage2_blocks = []
    stage1 = []
    block_to_idx = {}

    for block_num in range(num_blocks):
        block_start = block_num * BLOCK_SIZE
        block = []
        for offset in range(BLOCK_SIZE):
            cp = block_start + offset
            if cp in lb_classes:
                block.append(class_to_id[lb_classes[cp]])
            else:
                block.append(255)  # XX (unknown)

        block_tuple = tuple(block)
        if block_tuple in block_to_idx:
            stage1.append(block_to_idx[block_tuple])
        else:
            idx = len(stage2_blocks) * BLOCK_SIZE
            block_to_idx[block_tuple] = idx
            stage2_blocks.append(block)
            stage1.append(idx)

    stage2 = []
    for block in stage2_blocks:
        stage2.extend(block)

    # Generate tables
    lines.append(f"/// Stage 1 block index ({len(stage1)} entries)")
    lines.append("const lb_stage1 = [_]u16{")
    for i in range(0, len(stage1), 16):
        chunk = stage1[i : i + 16]
        lines.append("    " + ", ".join(f"{x}" for x in chunk) + ",")
    lines.append("};")
    lines.append("")

    lines.append(f"/// Stage 2 line break class values ({len(stage2)} entries)")
    lines.append("const lb_stage2 = [_]u8{")
    for i in range(0, len(stage2), 32):
        chunk = stage2[i : i + 32]
        lines.append("    " + ", ".join(f"{x}" for x in chunk) + ",")
    lines.append("};")
    lines.append("")

    # Lookup function
    lines.append("/// Gets the Line Break Class for a code point")
    lines.append("pub fn getLineBreakClass(cp: Codepoint) LineBreakClass {")
    lines.append("    if (cp > 0x10FFFF) return .XX;")
    lines.append("    const block = @as(usize, cp >> 8);")
    lines.append("    if (block >= lb_stage1.len) return .XX;")
    lines.append("    const offset = @as(usize, cp & 0xFF);")
    lines.append("    const stage2_idx = lb_stage1[block] + offset;")
    lines.append("    if (stage2_idx >= lb_stage2.len) return .XX;")
    lines.append(
        "    // Never panic on an out-of-enum table value (fail to the UCD default)."
    )
    lines.append(
        "    return std.enums.fromInt(LineBreakClass, lb_stage2[stage2_idx]) orelse .XX;"
    )
    lines.append("}")
    lines.append("")

    return "\n".join(lines)


# ============================================================================
# Bidirectional Algorithm (UAX #9)
# ============================================================================


def parse_bidi_class(data: str) -> dict[int, str]:
    """Parse DerivedBidiClass.txt or extract from UnicodeData.txt."""
    bidi_classes = {}
    for line in data.split("\n"):
        line = line.split("#")[0].strip()
        if not line:
            continue

        parts = line.split(";")
        if len(parts) < 2:
            continue

        range_part = parts[0].strip()
        bidi = parts[1].strip()

        if ".." in range_part:
            start, end = range_part.split("..")
            for cp in range(int(start, 16), int(end, 16) + 1):
                bidi_classes[cp] = bidi
        else:
            bidi_classes[int(range_part, 16)] = bidi

    return bidi_classes


def generate_zig_bidi_table(bidi_classes: dict[int, str]) -> str:
    """Generate Zig source for bidirectional properties."""
    lines = []
    lines.append("//! Generated Unicode Bidirectional Properties (UAX #9)")
    lines.append("//! Unicode version: " + UNICODE_VERSION)
    lines.append("//! DO NOT EDIT - generated by tools/generate_ucd.py")
    lines.append("")
    lines.append('const std = @import("std");')
    lines.append('const types = @import("types");')
    lines.append("const Codepoint = types.Codepoint;")
    lines.append("")

    # Get unique bidi classes
    unique_classes = sorted(set(bidi_classes.values()))

    # Generate BidiClass enum
    lines.append("/// Unicode Bidirectional Character Types (UAX #9)")
    lines.append("pub const BidiClass = enum(u8) {")
    for i, cls in enumerate(unique_classes):
        lines.append(f"    {cls} = {i},")
    lines.append("};")
    lines.append("")

    # Build two-stage table
    BLOCK_SIZE = 256
    MAX_CP = max(bidi_classes.keys()) if bidi_classes else 0
    num_blocks = (MAX_CP // BLOCK_SIZE) + 1

    class_to_id = {c: i for i, c in enumerate(unique_classes)}
    default_id = class_to_id.get("L", 0)  # Default to Left-to-Right

    stage2_blocks = []
    stage1 = []
    block_to_idx = {}

    for block_num in range(num_blocks):
        block_start = block_num * BLOCK_SIZE
        block = []
        for offset in range(BLOCK_SIZE):
            cp = block_start + offset
            if cp in bidi_classes:
                block.append(class_to_id[bidi_classes[cp]])
            else:
                block.append(default_id)

        block_tuple = tuple(block)
        if block_tuple in block_to_idx:
            stage1.append(block_to_idx[block_tuple])
        else:
            idx = len(stage2_blocks) * BLOCK_SIZE
            block_to_idx[block_tuple] = idx
            stage2_blocks.append(block)
            stage1.append(idx)

    stage2 = []
    for block in stage2_blocks:
        stage2.extend(block)

    # Generate tables
    lines.append(f"/// Stage 1 block index ({len(stage1)} entries)")
    lines.append("const bidi_stage1 = [_]u16{")
    for i in range(0, len(stage1), 16):
        chunk = stage1[i : i + 16]
        lines.append("    " + ", ".join(f"{x}" for x in chunk) + ",")
    lines.append("};")
    lines.append("")

    lines.append(f"/// Stage 2 bidi class values ({len(stage2)} entries)")
    lines.append("const bidi_stage2 = [_]u8{")
    for i in range(0, len(stage2), 32):
        chunk = stage2[i : i + 32]
        lines.append("    " + ", ".join(f"{x}" for x in chunk) + ",")
    lines.append("};")
    lines.append("")

    # Lookup function
    lines.append("/// Gets the Bidi Class for a code point")
    lines.append("pub fn getBidiClass(cp: Codepoint) BidiClass {")
    lines.append("    if (cp > 0x10FFFF) return .L;")
    lines.append("    const block = @as(usize, cp >> 8);")
    lines.append("    if (block >= bidi_stage1.len) return .L;")
    lines.append("    const offset = @as(usize, cp & 0xFF);")
    lines.append("    const stage2_idx = bidi_stage1[block] + offset;")
    lines.append("    if (stage2_idx >= bidi_stage2.len) return .L;")
    lines.append(
        "    // Never panic on an out-of-enum table value (fail to the UCD default)."
    )
    lines.append(
        "    return std.enums.fromInt(BidiClass, bidi_stage2[stage2_idx]) orelse .L;"
    )
    lines.append("}")
    lines.append("")

    # Add helper functions for common checks
    lines.append("/// Checks if a bidi class is a strong type (L, R, AL)")
    lines.append("pub fn isStrong(class: BidiClass) bool {")
    lines.append("    return class == .L or class == .R or class == .AL;")
    lines.append("}")
    lines.append("")

    lines.append("/// Checks if a bidi class is right-to-left (R, AL)")
    lines.append("pub fn isRightToLeft(class: BidiClass) bool {")
    lines.append("    return class == .R or class == .AL;")
    lines.append("}")
    lines.append("")

    lines.append("/// Gets the base direction for a string (first strong character)")
    lines.append("pub fn getBaseDirection(text: []const u8) ?BidiClass {")
    lines.append(
        "    var iter = types.strict_utf8.Iterator.init(text) catch return null;"
    )
    lines.append("    while (iter.next()) |cp| {")
    lines.append("        const class = getBidiClass(cp);")
    lines.append("        if (isStrong(class)) {")
    lines.append("            return class;")
    lines.append("        }")
    lines.append("    }")
    lines.append("    return null;")
    lines.append("}")
    lines.append("")

    return "\n".join(lines)


# ============================================================================
# Identifier Syntax (UAX #31)
# ============================================================================


def parse_derived_core_properties(data: str) -> tuple[set[int], set[int]]:
    """Parse DerivedCoreProperties.txt for XID_Start and XID_Continue."""
    xid_start = set()
    xid_continue = set()

    for line in data.split("\n"):
        line = line.split("#")[0].strip()
        if not line:
            continue

        parts = line.split(";")
        if len(parts) < 2:
            continue

        range_part = parts[0].strip()
        prop = parts[1].strip()

        if prop not in ("XID_Start", "XID_Continue"):
            continue

        if ".." in range_part:
            start, end = range_part.split("..")
            cps = range(int(start, 16), int(end, 16) + 1)
        else:
            cps = [int(range_part, 16)]

        if prop == "XID_Start":
            xid_start.update(cps)
        else:
            xid_continue.update(cps)

    return xid_start, xid_continue


def parse_incb(data: str) -> dict[int, str]:
    """Parse the Indic_Conjunct_Break (InCB) property from DerivedCoreProperties.txt."""
    incb: dict[int, str] = {}
    for raw in data.split("\n"):
        line = raw.split("#")[0].strip()
        if not line:
            continue
        parts = [x.strip() for x in line.split(";")]
        if len(parts) < 3 or parts[1] != "InCB":
            continue
        if ".." in parts[0]:
            start, end = parts[0].split("..")
            cps = range(int(start, 16), int(end, 16) + 1)
        else:
            cps = [int(parts[0], 16)]
        for cp in cps:
            incb[cp] = parts[2]
    return incb


def generate_zig_incb_table(incb: dict[int, str]) -> str:
    """Emit sorted InCB ranges plus a binary-search lookup (UAX #29 GB9c)."""
    values = {"None": 0, "Linker": 1, "Consonant": 2, "Extend": 3}
    ranges: list[tuple[int, int, str]] = []
    for cp in sorted(incb):
        v = incb[cp]
        if ranges and ranges[-1][1] == cp - 1 and ranges[-1][2] == v:
            ranges[-1] = (ranges[-1][0], cp, v)
        else:
            ranges.append((cp, cp, v))
    lines = []
    lines.append(
        "//! Generated Indic_Conjunct_Break (InCB) table for UAX #29 rule GB9c"
    )
    lines.append("//! Unicode version: " + UNICODE_VERSION)
    lines.append("//! DO NOT EDIT - generated by tools/generate_ucd.py")
    lines.append("")
    lines.append("const Codepoint = u21;")
    lines.append("")
    lines.append("/// Indic_Conjunct_Break property value (DerivedCoreProperties.txt).")
    lines.append("pub const InCB = enum(u2) {")
    for name, v in values.items():
        lines.append(f"    {name} = {v},")
    lines.append("};")
    lines.append("")
    lines.append("const Range = struct { lo: Codepoint, hi: Codepoint, v: InCB };")
    lines.append("")
    lines.append(
        f"/// {len(ranges)} sorted, non-overlapping ranges; anything else is None."
    )
    lines.append("const ranges = [_]Range{")
    for lo, hi, v in ranges:
        lines.append(f"    .{{ .lo = 0x{lo:04X}, .hi = 0x{hi:04X}, .v = .{v} }},")
    lines.append("};")
    lines.append("")
    lines.append("/// Returns the InCB value of a code point (None if unlisted).")
    lines.append("pub fn getInCB(cp: Codepoint) InCB {")
    lines.append("    var lo: usize = 0;")
    lines.append("    var hi: usize = ranges.len;")
    lines.append("    while (lo < hi) {")
    lines.append("        const mid = lo + (hi - lo) / 2;")
    lines.append("        const r = ranges[mid];")
    lines.append("        if (cp < r.lo) {")
    lines.append("            hi = mid;")
    lines.append("        } else if (cp > r.hi) {")
    lines.append("            lo = mid + 1;")
    lines.append("        } else {")
    lines.append("            return r.v;")
    lines.append("        }")
    lines.append("    }")
    lines.append("    return .None;")
    lines.append("}")
    lines.append("")
    return "\n".join(lines)


def _cps(field):
    return [int(x, 16) for x in field.split()]


def _ranges_of(path, prop_name):
    out = []
    with open(path, encoding="utf-8") as f:
        for raw in f:
            line = raw.split("#")[0].strip()
            if not line:
                continue
            parts = [p.strip() for p in line.split(";")]
            if len(parts) < 2 or parts[1] != prop_name:
                continue
            if ".." in parts[0]:
                a, b = parts[0].split("..")
                out.append((int(a, 16), int(b, 16)))
            else:
                c = int(parts[0], 16)
                out.append((c, c))
    out.sort()
    merged = []
    for a, b in out:
        if merged and merged[-1][1] + 1 >= a:
            merged[-1] = (merged[-1][0], max(merged[-1][1], b))
        else:
            merged.append((a, b))
    return merged


def build_case_data(ucd):
    lower, upper, title = {}, {}, {}
    with open(f"{ucd}/UnicodeData.txt", encoding="utf-8") as f:
        for line in f:
            p = line.strip().split(";")
            if len(p) < 15:
                continue
            cp = int(p[0], 16)
            if p[12]:
                upper[cp] = int(p[12], 16)
            if p[13]:
                lower[cp] = int(p[13], 16)
            if p[14]:
                title[cp] = int(p[14], 16)
            elif p[12]:
                title[cp] = int(p[12], 16)
    fold_simple, fold_full = {}, {}
    with open(f"{ucd}/CaseFolding.txt", encoding="utf-8") as f:
        for raw in f:
            line = raw.split("#")[0].strip()
            if not line:
                continue
            p = [x.strip() for x in line.split(";")]
            cp, status, m = int(p[0], 16), p[1], _cps(p[2])
            if status in ("C", "S"):
                fold_simple[cp] = m[0]
            if status in ("C", "F"):
                fold_full[cp] = m
    # Full (unconditional) special casings.
    sp_lower, sp_title, sp_upper = {}, {}, {}
    with open(f"{ucd}/SpecialCasing.txt", encoding="utf-8") as f:
        for raw in f:
            line = raw.split("#")[0].strip()
            if not line:
                continue
            p = [x.strip() for x in line.split(";")]
            if len(p) >= 5 and p[4]:
                continue  # conditional (language or context): not applied
            cp = int(p[0], 16)
            sp_lower[cp], sp_title[cp], sp_upper[cp] = (
                _cps(p[1]),
                _cps(p[2]),
                _cps(p[3]),
            )
    nfkc_cf = {}
    with open(f"{ucd}/DerivedNormalizationProps.txt", encoding="utf-8") as f:
        for raw in f:
            line = raw.split("#")[0].strip()
            if not line:
                continue
            p = [x.strip() for x in line.split(";")]
            if len(p) < 3 or p[1] != "NFKC_CF":
                continue
            if ".." in p[0]:
                a, b = p[0].split("..")
                rng = range(int(a, 16), int(b, 16) + 1)
            else:
                rng = [int(p[0], 16)]
            m = _cps(p[2])
            for c in rng:
                nfkc_cf[c] = m
    return (
        lower,
        upper,
        title,
        fold_simple,
        fold_full,
        sp_lower,
        sp_title,
        sp_upper,
        nfkc_cf,
    )


def _pairs(name, doc, d):
    items = sorted(d.items())
    out = [
        f"/// {doc} ({len(items)} entries, sorted by code point).",
        f"pub const {name} = [_]Pair{{",
    ]
    for k, v in items:
        out.append(f"    .{{ .cp = 0x{k:04X}, .to = 0x{v:04X} }},")
    out.append("};")
    out.append("")
    return out


def _multi(name, doc, d, pool, pool_index):
    items = sorted(d.items())
    out = [
        f"/// {doc} ({len(items)} entries, sorted by code point).",
        f"pub const {name} = [_]Multi{{",
    ]
    for k, v in items:
        key = tuple(v)
        if key not in pool_index:
            pool_index[key] = len(pool)
            pool.extend(v)
        out.append(
            f"    .{{ .cp = 0x{k:04X}, .off = {pool_index[key]}, .len = {len(v)} }},"
        )
    out.append("};")
    out.append("")
    return out


def generate_zig_case_props(ucd, version):
    (
        lower,
        upper,
        title,
        fold_simple,
        fold_full,
        sp_lower,
        sp_title,
        sp_upper,
        nfkc_cf,
    ) = build_case_data(ucd)
    # Only keep entries that differ from identity.
    lower = {k: v for k, v in lower.items() if k != v}
    upper = {k: v for k, v in upper.items() if k != v}
    title = {k: v for k, v in title.items() if k != v}
    full_fold = {k: v for k, v in fold_full.items() if len(v) > 1}
    sp_lower = {k: v for k, v in sp_lower.items() if v != [k]}
    sp_title = {k: v for k, v in sp_title.items() if v != [k]}
    sp_upper = {k: v for k, v in sp_upper.items() if v != [k]}
    # NFKC_CF: collapse runs that map to the empty string into ranges.
    empty, nonempty = [], {}
    for c in sorted(nfkc_cf):
        m = nfkc_cf[c]
        if m == [c]:
            continue
        if not m:
            if empty and empty[-1][1] == c - 1:
                empty[-1] = (empty[-1][0], c)
            else:
                empty.append((c, c))
        else:
            nonempty[c] = m
    pool, pool_index = [], {}
    L = []
    L.append("//! Generated case mapping, case folding and NFKC_Casefold tables")
    L.append("//! Unicode version: " + version)
    L.append("//! DO NOT EDIT - generated by tools/generate_ucd.py")
    L.append("//! Sources: UnicodeData.txt (simple case mappings), SpecialCasing.txt")
    L.append("//! (unconditional entries only), CaseFolding.txt (C, S, F),")
    L.append("//! DerivedNormalizationProps.txt (NFKC_CF).")
    L.append("")
    L.append("const Codepoint = u21;")
    L.append("")
    L.append("pub const Pair = struct { cp: Codepoint, to: Codepoint };")
    L.append("pub const Multi = struct { cp: Codepoint, off: u16, len: u8 };")
    L.append("pub const Range = struct { lo: Codepoint, hi: Codepoint };")
    L.append("")
    L += _pairs("simple_lower", "Simple_Lowercase_Mapping", lower)
    L += _pairs("simple_upper", "Simple_Uppercase_Mapping", upper)
    L += _pairs("simple_title", "Simple_Titlecase_Mapping", title)
    L += _pairs("fold_simple", "Simple case folding (status C + S)", fold_simple)
    L += _multi(
        "fold_full",
        "Full case folding (status F) where it differs from simple",
        full_fold,
        pool,
        pool_index,
    )
    L += _multi(
        "full_lower",
        "Unconditional full lowercase (SpecialCasing)",
        sp_lower,
        pool,
        pool_index,
    )
    L += _multi(
        "full_title",
        "Unconditional full titlecase (SpecialCasing)",
        sp_title,
        pool,
        pool_index,
    )
    L += _multi(
        "full_upper",
        "Unconditional full uppercase (SpecialCasing)",
        sp_upper,
        pool,
        pool_index,
    )
    L += _multi(
        "nfkc_cf",
        "NFKC_Casefold mapping to a non-empty string",
        nonempty,
        pool,
        pool_index,
    )
    L.append(f"/// NFKC_Casefold maps these {len(empty)} ranges to the empty string.")
    L.append("pub const nfkc_cf_empty = [_]Range{")
    for a, b in empty:
        L.append(f"    .{{ .lo = 0x{a:04X}, .hi = 0x{b:04X} }},")
    L.append("};")
    L.append("")
    L.append(f"/// Shared pool of mapped code points ({len(pool)} entries).")
    L.append("pub const pool = [_]Codepoint{")
    for i in range(0, len(pool), 12):
        L.append("    " + ", ".join(f"0x{c:04X}" for c in pool[i : i + 12]) + ",")
    L.append("};")
    L.append("")
    assert len(pool) < 65536
    return "\n".join(L)


def generate_zig_props(ucd, version):
    di = _ranges_of(f"{ucd}/DerivedCoreProperties.txt", "Default_Ignorable_Code_Point")
    bc = _ranges_of(f"{ucd}/PropList.txt", "Bidi_Control")
    jc = _ranges_of(f"{ucd}/PropList.txt", "Join_Control")
    L = []
    L.append("//! Generated binary property tables")
    L.append("//! Unicode version: " + version)
    L.append("//! DO NOT EDIT - generated by tools/generate_ucd.py")
    L.append("")
    L.append("const Codepoint = u21;")
    L.append("")
    L.append("pub const Range = struct { lo: Codepoint, hi: Codepoint };")
    L.append("")
    for name, doc, rs in (
        (
            "default_ignorable",
            "Default_Ignorable_Code_Point (DerivedCoreProperties.txt)",
            di,
        ),
        ("bidi_control", "Bidi_Control (PropList.txt)", bc),
        ("join_control", "Join_Control (PropList.txt)", jc),
    ):
        L.append(f"/// {doc}: {len(rs)} ranges.")
        L.append(f"pub const {name} = [_]Range{{")
        for a, b in rs:
            L.append(f"    .{{ .lo = 0x{a:04X}, .hi = 0x{b:04X} }},")
        L.append("};")
        L.append("")
    return "\n".join(L)


def generate_zig_nf_tables(ucd, version):
    ccc, decomp, compat = {}, {}, set()
    with open(f"{ucd}/UnicodeData.txt", encoding="utf-8") as f:
        rows = [line.strip().split(";") for line in f if line.strip()]
    # Expand First/Last ranges are irrelevant here (no decompositions, ccc 0).
    for p in rows:
        cp = int(p[0], 16)
        if int(p[3]):
            ccc[cp] = int(p[3])
        if p[5]:
            parts = p[5].split()
            if parts[0].startswith("<"):
                compat.add(cp)
                parts = parts[1:]
            decomp[cp] = [int(x, 16) for x in parts]
    fce = set()
    with open(f"{ucd}/DerivedNormalizationProps.txt", encoding="utf-8") as f:
        for raw in f:
            line = raw.split("#")[0].strip()
            if not line:
                continue
            p = [x.strip() for x in line.split(";")]
            if len(p) >= 2 and p[1] == "Full_Composition_Exclusion":
                if ".." in p[0]:
                    a, b = p[0].split("..")
                    fce.update(range(int(a, 16), int(b, 16) + 1))
                else:
                    fce.add(int(p[0], 16))

    def full(cp, allow_compat):
        if cp in decomp and (allow_compat or cp not in compat):
            out = []
            for c in decomp[cp]:
                out.extend(full(c, allow_compat))
            return out
        return [cp]

    canon = {cp: full(cp, False) for cp in decomp if cp not in compat}
    canon = {k: v for k, v in canon.items() if v != [k]}
    kd = {cp: full(cp, True) for cp in decomp}
    # Compat table only where it differs from the canonical expansion.
    kd = {k: v for k, v in kd.items() if v != canon.get(k, [k])}
    comps = {}
    for cp, d in decomp.items():
        if cp in compat or cp in fce or len(d) != 2:
            continue
        comps[(d[0] << 21) | d[1]] = cp

    # CCC ranges packed as (lo << 32) | (hi << 8) | ccc.
    ranges = []
    for cp in sorted(ccc):
        v = ccc[cp]
        if ranges and ranges[-1][1] == cp - 1 and ranges[-1][2] == v:
            ranges[-1] = (ranges[-1][0], cp, v)
        else:
            ranges.append((cp, cp, v))

    L = [
        "//! Generated UAX #15 normalization tables",
        "//! Unicode version: " + version,
        "//! DO NOT EDIT - generated by tools/generate_ucd.py",
        "//! Source: UnicodeData.txt (ccc, decompositions),",
        "//! DerivedNormalizationProps.txt (Full_Composition_Exclusion).",
        "//! Decompositions are fully expanded; Hangul is algorithmic.",
        "",
        f'pub const unicode_version = "{version}";',
        "",
        f"/// Non-zero CCC runs ({len(ranges)}), sorted: (lo << 32) | (hi << 8) | ccc.",
        "pub const ccc_ranges = [_]u64{",
    ]
    for lo, hi, v in ranges:
        L.append(f"    0x{(lo << 32) | (hi << 8) | v:X},")
    L.append("};")
    L.append("")

    def emit_map(name, doc, m):
        keys = sorted(m)
        offs, data = [0], []
        for k in keys:
            data.extend(m[k])
            offs.append(len(data))
        assert len(data) < 65536
        L.append(f"/// {doc}: {len(keys)} keys.")
        L.append(f"pub const {name}_keys = [_]u32{{")
        for i in range(0, len(keys), 10):
            L.append("    " + ", ".join(f"0x{k:X}" for k in keys[i : i + 10]) + ",")
        L.append("};")
        L.append(f"pub const {name}_offs = [_]u16{{")
        for i in range(0, len(offs), 16):
            L.append("    " + ", ".join(str(o) for o in offs[i : i + 16]) + ",")
        L.append("};")
        L.append(f"pub const {name}_data = [_]u21{{")
        for i in range(0, len(data), 10):
            L.append("    " + ", ".join(f"0x{c:X}" for c in data[i : i + 10]) + ",")
        L.append("};")
        L.append("")

    emit_map("canon", "Full canonical decomposition (excluding Hangul)", canon)
    emit_map(
        "compat", "Full compatibility decomposition where it differs from canonical", kd
    )
    keys = sorted(comps)
    L.append(f"/// Primary composites ({len(keys)}): key (first << 21) | second.")
    L.append("pub const comp_keys = [_]u64{")
    for i in range(0, len(keys), 6):
        L.append("    " + ", ".join(f"0x{k:X}" for k in keys[i : i + 6]) + ",")
    L.append("};")
    L.append("pub const comp_vals = [_]u21{")
    for i in range(0, len(keys), 10):
        L.append("    " + ", ".join(f"0x{comps[k]:X}" for k in keys[i : i + 10]) + ",")
    L.append("};")
    L.append("")
    return "\n".join(L)


def _data_rows(path):
    """Yields (lo, hi, fields) for each data line of a UCD-style file."""
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.split("#", 1)[0].strip()
            if not line:
                continue
            parts = [x.strip() for x in line.split(";")]
            r = parts[0]
            if ".." in r:
                lo, hi = (int(x, 16) for x in r.split(".."))
            else:
                lo = hi = int(r, 16)
            yield lo, hi, parts[1:]


# UTS #39 Identifier_Type values, in bit order (IdentifierTypeSet).
ID_TYPES = [
    "Not_Character",
    "Deprecated",
    "Default_Ignorable",
    "Not_NFKC",
    "Not_XID",
    "Exclusion",
    "Obsolete",
    "Technical",
    "Uncommon_Use",
    "Limited_Use",
    "Inclusion",
    "Recommended",
]


def _merge_ranges(values):
    """values: dict cp -> v. Returns [(lo, hi, v)] runs of equal v."""
    out = []
    for cp in sorted(values):
        v = values[cp]
        if out and out[-1][1] == cp - 1 and out[-1][2] == v:
            out[-1][1] = cp
        else:
            out.append([cp, cp, v])
    return out


def generate_zig_security(ucd, version):
    """UTS #39 data: confusables, Identifier_Status/Type, Script_Extensions,
    script codes and decimal-digit zeros."""
    # Script enum order = sorted long names from Scripts.txt (as in scripts.zig).
    long_names = sorted({f[0] for _, _, f in _data_rows(f"{ucd}/Scripts.txt")})
    index = {n: i for i, n in enumerate(long_names)}
    code_of = {}
    with open(f"{ucd}/PropertyValueAliases.txt", encoding="utf-8") as f:
        for line in f:
            line = line.split("#", 1)[0].strip()
            if not line.startswith("sc "):
                continue
            parts = [x.strip() for x in line.split(";")]
            short, long_ = parts[1], parts[2]
            if long_ in index:
                code_of[long_] = short
    assert len(code_of) == len(long_names), "missing sc alias"
    by_code = {code_of[n]: index[n] for n in long_names}

    # Script_Extensions (only listed code points; others default to {sc}).
    scx_sets = []
    set_ids = {}
    scx = {}
    for lo, hi, f in _data_rows(f"{ucd}/ScriptExtensions.txt"):
        key = tuple(sorted(by_code[c] for c in f[0].split()))
        if key not in set_ids:
            set_ids[key] = len(scx_sets)
            scx_sets.append(key)
        for cp in range(lo, hi + 1):
            scx[cp] = set_ids[key]
    scx_runs = _merge_ranges(scx)

    # Identifier_Status: Allowed ranges (default Restricted).
    allowed = {}
    for lo, hi, f in _data_rows(f"{ucd}/security/IdentifierStatus.txt"):
        assert f[0] == "Allowed", f
        for cp in range(lo, hi + 1):
            allowed[cp] = 1
    allowed_runs = _merge_ranges(allowed)

    # Identifier_Type: bit sets (default Not_Character = bit 0).
    bits = {}
    for lo, hi, f in _data_rows(f"{ucd}/security/IdentifierType.txt"):
        v = 0
        for t in f[0].split():
            v |= 1 << ID_TYPES.index(t)
        for cp in range(lo, hi + 1):
            bits[cp] = v
    type_runs = _merge_ranges(bits)

    # confusables.txt: source (one code point) -> prototype sequence.
    conf = {}
    for lo, hi, f in _data_rows(f"{ucd}/security/confusables.txt"):
        assert lo == hi
        conf[lo] = [int(x, 16) for x in f[0].split()]
    conf_keys = sorted(conf)

    # Decimal digits: the zero of each run of ten Nd characters.
    zeros = set()
    with open(f"{ucd}/UnicodeData.txt", encoding="utf-8") as f:
        for line in f:
            p = line.strip().split(";")
            if len(p) > 6 and p[2] == "Nd" and p[6] != "":
                zeros.add(int(p[0], 16) - int(p[6]))

    L = []
    L.append("//! Generated UTS #39 security data")
    L.append("//! Unicode version: " + version)
    L.append("//! DO NOT EDIT - generated by tools/generate_ucd.py")
    L.append("")
    L.append(f'pub const unicode_version = "{version}";')
    L.append("")
    L.append("/// ISO 15924 code of each Script enum value (scripts.zig order).")
    L.append("pub const script_codes = [_]*const [4]u8{")
    for n in long_names:
        L.append(f'    "{code_of[n]}", // {n}')
    L.append("};")
    L.append("")
    L.append("/// Distinct Script_Extensions sets (Script enum values).")
    L.append("pub const scx_sets = [_][]const u8{")
    for key in scx_sets:
        L.append("    &.{ " + ", ".join(str(k) for k in key) + " },")
    L.append("};")
    L.append("")
    L.append("/// Script_Extensions runs: (lo << 40) | (hi << 16) | set index.")
    L.append("pub const scx_runs = [_]u64{")
    for lo, hi, v in scx_runs:
        L.append(f"    0x{(lo << 40) | (hi << 16) | v:X},")
    L.append("};")
    L.append("")
    L.append("/// Identifier_Status=Allowed runs: (lo << 32) | hi.")
    L.append("pub const allowed_runs = [_]u64{")
    for lo, hi, _ in allowed_runs:
        L.append(f"    0x{(lo << 32) | hi:X},")
    L.append("};")
    L.append("")
    L.append("/// Identifier_Type runs: (lo << 40) | (hi << 16) | type bits.")
    L.append("pub const type_runs = [_]u64{")
    for lo, hi, v in type_runs:
        L.append(f"    0x{(lo << 40) | (hi << 16) | v:X},")
    L.append("};")
    L.append("")
    L.append(f"/// confusables.txt sources ({len(conf_keys)}), sorted.")
    L.append("pub const conf_keys = [_]u32{")
    for i in range(0, len(conf_keys), 8):
        L.append("    " + " ".join(f"0x{c:X}," for c in conf_keys[i : i + 8]))
    L.append("};")
    offs, data = [0], []
    for c in conf_keys:
        data.extend(conf[c])
        offs.append(len(data))
    L.append("pub const conf_offs = [_]u16{")
    for i in range(0, len(offs), 12):
        L.append("    " + " ".join(f"{o}," for o in offs[i : i + 12]))
    L.append("};")
    L.append("pub const conf_data = [_]u21{")
    for i in range(0, len(data), 8):
        L.append("    " + " ".join(f"0x{c:X}," for c in data[i : i + 8]))
    L.append("};")
    L.append("")
    zs = sorted(zeros)
    L.append(f"/// First code point (value 0) of each decimal-digit run ({len(zs)}).")
    L.append("pub const digit_zeros = [_]u21{")
    for i in range(0, len(zs), 8):
        L.append("    " + " ".join(f"0x{c:X}," for c in zs[i : i + 8]))
    L.append("};")
    L.append("")
    return "\n".join(L)


def generate_zig_bidi_brackets(ucd, version):
    """UAX #9 BD14-BD16 paired brackets from BidiBrackets.txt."""
    rows = []
    for lo, hi, f in _data_rows(f"{ucd}/BidiBrackets.txt"):
        assert lo == hi and f[1] in ("o", "c"), f
        rows.append((lo, int(f[0], 16), f[1]))
    rows.sort()
    L = [
        "//! Generated Bidi_Paired_Bracket data (UAX #9 BD14-BD16)",
        "//! Unicode version: " + version,
        "//! DO NOT EDIT - generated by tools/generate_ucd.py",
        "",
        f'pub const unicode_version = "{version}";',
        "",
        "pub const Bracket = struct { cp: u21, pair: u21, open: bool };",
        "",
        f"/// BidiBrackets.txt ({len(rows)} entries), sorted by code point.",
        "pub const brackets = [_]Bracket{",
    ]
    for cp, pair, t in rows:
        L.append(
            f"    .{{ .cp = 0x{cp:04X}, .pair = 0x{pair:04X}, .open = {'true' if t == 'o' else 'false'} }},"
        )
    L += ["};", ""]
    return "\n".join(L)


IDNA_STATUS = ["valid", "ignored", "mapped", "deviation", "disallowed"]
JOINING_TYPES = ["U", "C", "D", "L", "R", "T"]


def generate_zig_idna(ucd, version):
    """UTS #46 IdnaMappingTable.txt and Joining_Type (RFC 5892 CONTEXTJ)."""
    rows = []
    pool = []
    pool_index = {}
    for lo, hi, f in _data_rows(f"{ucd}/idna/IdnaMappingTable.txt"):
        st = IDNA_STATUS.index(f[0])
        mapping = f[1] if len(f) > 1 else ""
        cps = tuple(int(x, 16) for x in mapping.split()) if mapping else ()
        assert cps == () or f[0] in ("mapped", "deviation"), f
        if cps not in pool_index:
            pool_index[cps] = len(pool)
            pool.extend(cps)
        rows.append((lo, hi, st, pool_index[cps] if cps else 0, len(cps)))
    rows.sort()
    # The table must cover every code point exactly once.
    nxt = 0
    for lo, hi, *_ in rows:
        assert lo == nxt, hex(lo)
        nxt = hi + 1
    assert nxt == 0x110000
    assert len(pool) < 1 << 16 and max(r[4] for r in rows) < 32
    jt = []
    for lo, hi, f in _data_rows(f"{ucd}/extracted/DerivedJoiningType.txt"):
        jt.append((lo, hi, JOINING_TYPES.index(f[0])))
    jt.sort()
    L = [
        "//! Generated UTS #46 IDNA mapping and Joining_Type data",
        "//! Unicode version: " + version,
        "//! DO NOT EDIT - generated by tools/generate_ucd.py",
        "",
        f'pub const unicode_version = "{version}";',
        "",
        "pub const Status = enum(u3) { valid, ignored, mapped, deviation, disallowed };",
        "pub const JoiningType = enum(u3) { U, C, D, L, R, T };",
        "",
        "/// IdnaMappingTable.txt rows: (lo << 43) | (hi << 22) | (status << 19) |",
        "/// (pool offset << 5) | mapping length. Covers U+0000..U+10FFFF.",
        "pub const rows = [_]u64{",
    ]
    for lo, hi, st, off, n in rows:
        L.append(f"    0x{(lo << 43) | (hi << 22) | (st << 19) | (off << 5) | n:X},")
    L += [
        "};",
        "",
        f"/// Mapping targets ({len(pool)} code points).",
        "pub const pool = [_]u21{",
    ]
    for i in range(0, len(pool), 8):
        L.append("    " + " ".join(f"0x{c:X}," for c in pool[i : i + 8]))
    L += [
        "};",
        "",
        "/// Joining_Type runs other than U: (lo << 24) | (hi << 3) | type.",
        "pub const joining = [_]u64{",
    ]
    for lo, hi, t in jt:
        L.append(f"    0x{(lo << 24) | (hi << 3) | t:X},")
    L += ["};", ""]
    return "\n".join(L)


EAW_VALUES = ["N", "A", "H", "F", "Na", "W"]


def generate_zig_width(ucd, version):
    """UAX #11 East_Asian_Width runs and emoji variation bases."""
    eaw = {}
    for lo, hi, f in _data_rows(f"{ucd}/EastAsianWidth.txt"):
        v = EAW_VALUES.index(f[0])
        if v == 0:
            continue  # N is the default
        for cp in range(lo, hi + 1):
            eaw[cp] = v
    runs = _merge_ranges(eaw)
    bases = set()
    with open(f"{ucd}/emoji/emoji-variation-sequences.txt", encoding="utf-8") as f:
        for line in f:
            line = line.split("#", 1)[0].strip()
            if not line:
                continue
            seq = line.split(";")[0].split()
            assert len(seq) == 2 and seq[1] in ("FE0E", "FE0F"), line
            bases.add(int(seq[0], 16))
    L = []
    L.append("//! Generated East_Asian_Width (UAX #11) and emoji variation data")
    L.append("//! Unicode version: " + version)
    L.append("//! DO NOT EDIT - generated by tools/generate_ucd.py")
    L.append("")
    L.append(f'pub const unicode_version = "{version}";')
    L.append("")
    L.append("/// East_Asian_Width values in table order (index = value).")
    L.append(
        "pub const values = [_][]const u8{ "
        + ", ".join(f'"{v}"' for v in EAW_VALUES)
        + " };"
    )
    L.append("")
    L.append("/// Runs with a value other than N: (lo << 40) | (hi << 16) | value.")
    L.append("pub const eaw_runs = [_]u64{")
    for lo, hi, v in runs:
        L.append(f"    0x{(lo << 40) | (hi << 16) | v:X},")
    L.append("};")
    L.append("")
    bs = sorted(bases)
    L.append(f"/// Bases of emoji-variation-sequences.txt ({len(bs)}), sorted.")
    L.append("pub const variation_bases = [_]u21{")
    for i in range(0, len(bs), 8):
        L.append("    " + " ".join(f"0x{c:X}," for c in bs[i : i + 8]))
    L.append("};")
    L.append("")
    return "\n".join(L)


def generate_zig_identifier_table(xid_start: set[int], xid_continue: set[int]) -> str:
    """Generate Zig source for identifier syntax properties."""
    lines = []
    lines.append("//! Generated Unicode Identifier Properties (UAX #31)")
    lines.append("//! Unicode version: " + UNICODE_VERSION)
    lines.append("//! DO NOT EDIT - generated by tools/generate_ucd.py")
    lines.append("")
    lines.append('const std = @import("std");')
    lines.append('const types = @import("types");')
    lines.append("const Codepoint = types.Codepoint;")
    lines.append("")

    # Build two-stage table with bit flags
    # Bit 0: XID_Start, Bit 1: XID_Continue
    BLOCK_SIZE = 256
    all_cps = xid_start | xid_continue
    MAX_CP = max(all_cps) if all_cps else 0
    num_blocks = (MAX_CP // BLOCK_SIZE) + 1

    stage2_blocks = []
    stage1 = []
    block_to_idx = {}

    for block_num in range(num_blocks):
        block_start = block_num * BLOCK_SIZE
        block = []
        for offset in range(BLOCK_SIZE):
            cp = block_start + offset
            flags = 0
            if cp in xid_start:
                flags |= 1
            if cp in xid_continue:
                flags |= 2
            block.append(flags)

        block_tuple = tuple(block)
        if block_tuple in block_to_idx:
            stage1.append(block_to_idx[block_tuple])
        else:
            idx = len(stage2_blocks) * BLOCK_SIZE
            block_to_idx[block_tuple] = idx
            stage2_blocks.append(block)
            stage1.append(idx)

    stage2 = []
    for block in stage2_blocks:
        stage2.extend(block)

    # Generate tables
    lines.append(f"/// Stage 1 block index ({len(stage1)} entries)")
    lines.append("const id_stage1 = [_]u16{")
    for i in range(0, len(stage1), 16):
        chunk = stage1[i : i + 16]
        lines.append("    " + ", ".join(f"{x}" for x in chunk) + ",")
    lines.append("};")
    lines.append("")

    lines.append(f"/// Stage 2 identifier flags ({len(stage2)} entries)")
    lines.append("/// Bit 0: XID_Start, Bit 1: XID_Continue")
    lines.append("const id_stage2 = [_]u8{")
    for i in range(0, len(stage2), 32):
        chunk = stage2[i : i + 32]
        lines.append("    " + ", ".join(f"{x}" for x in chunk) + ",")
    lines.append("};")
    lines.append("")

    # Helper function to get flags
    lines.append("fn getIdFlags(cp: Codepoint) u8 {")
    lines.append("    if (cp > 0x10FFFF) return 0;")
    lines.append("    const block = @as(usize, cp >> 8);")
    lines.append("    if (block >= id_stage1.len) return 0;")
    lines.append("    const offset = @as(usize, cp & 0xFF);")
    lines.append("    const stage2_idx = id_stage1[block] + offset;")
    lines.append("    if (stage2_idx >= id_stage2.len) return 0;")
    lines.append("    return id_stage2[stage2_idx];")
    lines.append("}")
    lines.append("")

    # Public functions
    lines.append("/// Checks if a code point has the XID_Start property")
    lines.append("/// XID_Start characters can begin an identifier")
    lines.append("pub fn isXidStart(cp: Codepoint) bool {")
    lines.append("    return (getIdFlags(cp) & 1) != 0;")
    lines.append("}")
    lines.append("")

    lines.append("/// Checks if a code point has the XID_Continue property")
    lines.append("/// XID_Continue characters can continue an identifier")
    lines.append("pub fn isXidContinue(cp: Codepoint) bool {")
    lines.append("    return (getIdFlags(cp) & 2) != 0;")
    lines.append("}")
    lines.append("")

    lines.append("/// Checks if a string is a valid Unicode identifier (UAX #31)")
    lines.append("pub fn isValidIdentifier(text: []const u8) bool {")
    lines.append("    if (text.len == 0) return false;")
    lines.append("")
    lines.append(
        "    var iter = types.strict_utf8.Iterator.init(text) catch return false;"
    )
    lines.append("")
    lines.append("    // First character must be XID_Start")
    lines.append("    const first = iter.next() orelse return false;")
    lines.append("    if (!isXidStart(first)) return false;")
    lines.append("")
    lines.append("    // Remaining characters must be XID_Continue")
    lines.append("    while (iter.next()) |cp| {")
    lines.append("        if (!isXidContinue(cp)) return false;")
    lines.append("    }")
    lines.append("")
    lines.append("    return true;")
    lines.append("}")
    lines.append("")

    return "\n".join(lines)


def main():
    print("Unicode Character Database Table Generator")
    print(f"Unicode version: {UNICODE_VERSION}")
    print()

    # Download required files
    unicode_data = download_file("UnicodeData.txt")
    comp_exclusions = download_file("CompositionExclusions.txt")
    norm_props_data = download_file("DerivedNormalizationProps.txt")
    scripts_data = download_file("Scripts.txt")
    line_break_data = download_file("LineBreak.txt")
    bidi_data = download_file("extracted/DerivedBidiClass.txt")
    derived_props = download_file("DerivedCoreProperties.txt")
    gbp_data = download_file("auxiliary/GraphemeBreakProperty.txt")
    emoji_data = download_file("emoji/emoji-data.txt")

    # Parse data
    print("Parsing UnicodeData.txt...")
    entries = parse_unicode_data(unicode_data)
    print(f"  Parsed {len(entries)} code point entries")

    print("Parsing CompositionExclusions.txt...")
    exclusions = parse_composition_exclusions(comp_exclusions)
    print(f"  Found {len(exclusions)} composition exclusions")

    print("Parsing DerivedNormalizationProps.txt...")
    nfc_qc, nfkc_qc = parse_normalization_props(norm_props_data)
    print(f"  NFC_QC: {len(nfc_qc)} entries, NFKC_QC: {len(nfkc_qc)} entries")

    print("Parsing Scripts.txt...")
    scripts = parse_scripts(scripts_data)
    print(f"  {len(scripts)} script mappings")

    print("Parsing LineBreak.txt...")
    lb_classes = parse_line_break(line_break_data)
    print(f"  {len(lb_classes)} line break mappings")

    print("Parsing DerivedBidiClass.txt...")
    bidi_classes = parse_bidi_class(bidi_data)
    print(f"  {len(bidi_classes)} bidi class mappings")

    print("Parsing DerivedCoreProperties.txt...")
    xid_start, xid_continue = parse_derived_core_properties(derived_props)
    print(f"  {len(xid_start)} XID_Start, {len(xid_continue)} XID_Continue")

    print("Parsing GraphemeBreakProperty.txt...")
    gbp = parse_grapheme_break_property(gbp_data)
    print(f"  {len(gbp)} grapheme break property mappings")

    print("Parsing emoji-data.txt for Extended_Pictographic...")
    extended_pictographic = parse_extended_pictographic(emoji_data)
    print(f"  {len(extended_pictographic)} Extended_Pictographic code points")

    # Build tables
    print("Building CCC table...")
    ccc_stage1, ccc_stage2 = build_ccc_table(entries)
    print(f"  Stage 1: {len(ccc_stage1)} blocks")
    print(f"  Stage 2: {len(ccc_stage2)} entries")

    print("Building decomposition table...")
    decompositions = build_decomposition_table(entries)
    print(f"  {len(decompositions)} decomposition mappings")

    print("Building composition table...")
    compositions = build_composition_table(entries, exclusions)
    print(f"  {len(compositions)} composition pairs")

    print("Building General Category table...")
    gc_stage1, gc_stage2 = build_general_category_table(entries)
    print(f"  Stage 1: {len(gc_stage1)} blocks")
    print(f"  Stage 2: {len(gc_stage2)} entries")

    print("Building Grapheme Break table...")
    gb_stage1, gb_stage2 = build_grapheme_break_table(gbp, extended_pictographic)
    print(f"  Stage 1: {len(gb_stage1)} blocks")
    print(f"  Stage 2: {len(gb_stage2)} entries")

    print("Building NFC_QC table...")
    nfc_qc_stage1, nfc_qc_stage2 = build_qc_table(nfc_qc)
    print(f"  Stage 1: {len(nfc_qc_stage1)} blocks")
    print(f"  Stage 2: {len(nfc_qc_stage2)} entries")

    print("Building NFKC_QC table...")
    nfkc_qc_stage1, nfkc_qc_stage2 = build_qc_table(nfkc_qc)
    print(f"  Stage 1: {len(nfkc_qc_stage1)} blocks")
    print(f"  Stage 2: {len(nfkc_qc_stage2)} entries")

    # Generate Zig source files
    output_dir = os.path.join(os.path.dirname(__file__), "..", "src", "unicode", "data")
    os.makedirs(output_dir, exist_ok=True)

    print(f"Generating Zig source files in {output_dir}...")

    ccc_zig = generate_zig_ccc_table(ccc_stage1, ccc_stage2)
    with open(os.path.join(output_dir, "ccc.zig"), "w") as f:
        f.write(ccc_zig)
    print(f"  Generated ccc.zig ({len(ccc_zig)} bytes)")

    decomp_zig = generate_zig_decomposition_table(decompositions)
    with open(os.path.join(output_dir, "decomposition.zig"), "w") as f:
        f.write(decomp_zig)
    print(f"  Generated decomposition.zig ({len(decomp_zig)} bytes)")

    comp_zig = generate_zig_composition_table(compositions)
    with open(os.path.join(output_dir, "composition.zig"), "w") as f:
        f.write(comp_zig)
    print(f"  Generated composition.zig ({len(comp_zig)} bytes)")

    gc_zig = generate_zig_general_category_table(gc_stage1, gc_stage2)
    with open(os.path.join(output_dir, "general_category.zig"), "w") as f:
        f.write(gc_zig)
    print(f"  Generated general_category.zig ({len(gc_zig)} bytes)")

    gb_zig = generate_zig_grapheme_break_table(gb_stage1, gb_stage2)
    with open(os.path.join(output_dir, "grapheme_break.zig"), "w") as f:
        f.write(gb_zig)
    print(f"  Generated grapheme_break.zig ({len(gb_zig)} bytes)")

    nfc_qc_zig = generate_zig_qc_table(
        nfc_qc_stage1, nfc_qc_stage2, "NFC_QC", "getNfcQc"
    )
    with open(os.path.join(output_dir, "nfc_qc.zig"), "w") as f:
        f.write(nfc_qc_zig)
    print(f"  Generated nfc_qc.zig ({len(nfc_qc_zig)} bytes)")

    nfkc_qc_zig = generate_zig_qc_table(
        nfkc_qc_stage1, nfkc_qc_stage2, "NFKC_QC", "getNfkcQc"
    )
    with open(os.path.join(output_dir, "nfkc_qc.zig"), "w") as f:
        f.write(nfkc_qc_zig)
    print(f"  Generated nfkc_qc.zig ({len(nfkc_qc_zig)} bytes)")

    scripts_zig = generate_zig_scripts_table(scripts)
    with open(os.path.join(output_dir, "scripts.zig"), "w") as f:
        f.write(scripts_zig)
    print(f"  Generated scripts.zig ({len(scripts_zig)} bytes)")

    lb_zig = generate_zig_line_break_table(lb_classes)
    with open(os.path.join(output_dir, "line_break.zig"), "w") as f:
        f.write(lb_zig)
    print(f"  Generated line_break.zig ({len(lb_zig)} bytes)")

    bidi_zig = generate_zig_bidi_table(bidi_classes)
    with open(os.path.join(output_dir, "bidi.zig"), "w") as f:
        f.write(bidi_zig)
    print(f"  Generated bidi.zig ({len(bidi_zig)} bytes)")

    # Case and binary-property tables read the cached UCD files by path.
    for name in (
        "UnicodeData.txt",
        "SpecialCasing.txt",
        "CaseFolding.txt",
        "DerivedNormalizationProps.txt",
        "PropList.txt",
        "DerivedCoreProperties.txt",
    ):
        download_file(name)
    for name in (
        "ScriptExtensions.txt",
        "PropertyValueAliases.txt",
        "security/confusables.txt",
        "security/IdentifierStatus.txt",
        "security/IdentifierType.txt",
    ):
        download_file(name)
    for name in ("EastAsianWidth.txt", "emoji/emoji-variation-sequences.txt"):
        download_file(name)
    for name in ("idna/IdnaMappingTable.txt", "extracted/DerivedJoiningType.txt"):
        download_file(name)
    idna_zig = generate_zig_idna(CACHE_DIR, UNICODE_VERSION)
    with open(os.path.join(output_dir, "idna_tables.zig"), "w") as f:
        f.write(idna_zig)
    print(f"  Generated idna_tables.zig ({len(idna_zig)} bytes)")
    download_file("BidiBrackets.txt")
    brackets_zig = generate_zig_bidi_brackets(CACHE_DIR, UNICODE_VERSION)
    with open(os.path.join(output_dir, "bidi_brackets.zig"), "w") as f:
        f.write(brackets_zig)
    print(f"  Generated bidi_brackets.zig ({len(brackets_zig)} bytes)")
    width_zig = generate_zig_width(CACHE_DIR, UNICODE_VERSION)
    with open(os.path.join(output_dir, "width_tables.zig"), "w") as f:
        f.write(width_zig)
    print(f"  Generated width_tables.zig ({len(width_zig)} bytes)")
    security_zig = generate_zig_security(CACHE_DIR, UNICODE_VERSION)
    with open(os.path.join(output_dir, "security_tables.zig"), "w") as f:
        f.write(security_zig)
    print(f"  Generated security_tables.zig ({len(security_zig)} bytes)")
    nf_zig = generate_zig_nf_tables(CACHE_DIR, UNICODE_VERSION)
    with open(os.path.join(output_dir, "nf_tables.zig"), "w") as f:
        f.write(nf_zig)
    print(f"  Generated nf_tables.zig ({len(nf_zig)} bytes)")
    case_zig = generate_zig_case_props(CACHE_DIR, UNICODE_VERSION)
    with open(os.path.join(output_dir, "case_props.zig"), "w") as f:
        f.write(case_zig)
    print(f"  Generated case_props.zig ({len(case_zig)} bytes)")
    props_zig = generate_zig_props(CACHE_DIR, UNICODE_VERSION)
    with open(os.path.join(output_dir, "props.zig"), "w") as f:
        f.write(props_zig)
    print(f"  Generated props.zig ({len(props_zig)} bytes)")

    incb_zig = generate_zig_incb_table(parse_incb(derived_props))
    with open(os.path.join(output_dir, "incb.zig"), "w") as f:
        f.write(incb_zig)
    print(f"  Generated incb.zig ({len(incb_zig)} bytes)")

    id_zig = generate_zig_identifier_table(xid_start, xid_continue)
    with open(os.path.join(output_dir, "identifier.zig"), "w") as f:
        f.write(id_zig)
    print(f"  Generated identifier.zig ({len(id_zig)} bytes)")

    print()
    print("Done! Generated tables for Unicode", UNICODE_VERSION)


if __name__ == "__main__":
    main()
