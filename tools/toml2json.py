#!/usr/bin/env python3
"""Convert the Rust `regex` TOML test suite to normalized JSON.

Usage: python3 -I tools/toml2json.py testdata/rust testdata/rust/suite.json

The TOML format is defined by the `regex-test` crate (MIT/Apache-2.0).
This script normalizes every test into one shape so the Zig harness does
not need a TOML parser:

  regexes: list of patterns (a single string becomes a one-item list)
  haystack: hex-encoded bytes (after `unescape`, which can create invalid UTF-8)
  bounds: [start, end] or null
  matches: list of {id, spans}, where spans is a list of [s, e] or null
  line_terminator: one byte, as an integer
"""

import json
import pathlib
import sys
import tomllib

# The file list and order match `tests/lib.rs` in rust-lang/regex.
FILES = [
    "anchored", "bytes", "crazy", "crlf", "earliest", "empty", "expensive",
    "flags", "iter", "leftmost-all", "line-terminator", "misc", "multiline",
    "no-unicode", "overlapping", "regression", "set", "substring", "unicode",
    "utf8", "word-boundary", "word-boundary-special", "fowler/basic",
    "fowler/nullsubexpr", "fowler/repetition",
]

KNOWN = {
    "name", "regex", "haystack", "bounds", "matches", "match-limit",
    "compiles", "anchored", "case-insensitive", "unescape", "unicode", "utf8",
    "line-terminator", "match-kind", "search-kind",
}


def unescape(s: str) -> bytes:
    """Port of bstr's `Vec::unescape_bytes`."""
    out = bytearray()
    i = 0
    raw = s.encode("utf-8")
    while i < len(raw):
        b = raw[i]
        if b != 0x5C or i + 1 >= len(raw):
            out.append(b)
            i += 1
            continue
        c = raw[i + 1]
        simple = {ord("\\"): 0x5C, ord("0"): 0, ord("n"): 0x0A, ord("r"): 0x0D, ord("t"): 0x09}
        if c in simple:
            out.append(simple[c])
            i += 2
        elif c == ord("x"):
            h = raw[i + 2:i + 4]
            try:
                out.append(int(h.decode("ascii"), 16))
                i += 4
            except ValueError:
                out.append(b)
                i += 1
        else:
            out.append(b)
            i += 1
    return bytes(out)


def span(v):
    if v == []:
        return None
    assert len(v) == 2, v
    return [int(v[0]), int(v[1])]


def norm_match(m):
    # Four accepted shapes, see regex-test docs.
    if isinstance(m, dict):
        if "span" in m:
            return {"id": m["id"], "spans": [span(m["span"])]}
        return {"id": m["id"], "spans": [span(x) for x in m["spans"]]}
    if len(m) == 2 and all(isinstance(x, int) for x in m):
        return {"id": 0, "spans": [span(m)]}
    return {"id": 0, "spans": [span(x) for x in m]}


def main():
    src = pathlib.Path(sys.argv[1])
    dst = pathlib.Path(sys.argv[2])
    out = []
    for group in FILES:
        data = tomllib.loads((src / f"{group}.toml").read_text("utf-8"))
        index = 1
        for t in data.get("test", []):
            unknown = set(t) - KNOWN
            assert not unknown, (group, t.get("name"), unknown)
            name = t.get("name") or str(index)
            if not t.get("name"):
                index += 1
            hay = t["haystack"]
            hay = unescape(hay) if t.get("unescape") else hay.encode("utf-8")
            lt = t.get("line-terminator", "")
            lt = unescape(lt) if lt else b"\n"
            assert len(lt) == 1
            regex = t["regex"]
            bounds = t.get("bounds")
            out.append({
                "group": group,
                "name": name,
                "regexes": [regex] if isinstance(regex, str) else regex,
                "haystack": hay.hex(),
                "bounds": (list(bounds) if isinstance(bounds, list) else [bounds["start"], bounds["end"]]) if bounds is not None else None,
                "matches": [norm_match(m) for m in t["matches"]],
                "match_limit": t.get("match-limit"),
                "compiles": t.get("compiles", True),
                "anchored": t.get("anchored", False),
                "case_insensitive": t.get("case-insensitive", False),
                "unicode": t.get("unicode", True),
                "utf8": t.get("utf8", True),
                "line_terminator": lt[0],
                "match_kind": t.get("match-kind", "leftmost-first"),
                "search_kind": t.get("search-kind", "leftmost"),
            })
    dst.write_text(json.dumps(out, indent=0, ensure_ascii=False) + "\n", "utf-8")
    print(f"wrote {len(out)} tests to {dst}")


if __name__ == "__main__":
    main()
