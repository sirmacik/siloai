#!/usr/bin/env python3
"""Scan every layer of an exported image (and its config) for credential files and token patterns.

Usage: image-secret-scan.py [--review] <docker-archive.tar> [allowlist.tsv]
Allowlist lines are `<path pattern>\t<finding>\t<condition>\t<reason>`. The path pattern is a path in
the layer where `*` and `?` match within one path component. A finding is a pattern name or
`credential-name`. The condition is `sha256:<64 hex>` (the whole file as reviewed) or `empty` (a 0-byte
file). A finding passes only when an entry matches its path, finding and condition.
Prints one line per finding (path, name and digest, never the matched value); exit 1 if any finding is
not allowlisted or its content differs from the reviewed digest. Unused entries are reported as stale.
--review also prints each unallowed match masked, with a little preceding context, and a candidate
allowlist line to fill in after review.
"""
import hashlib
import json
from pathlib import Path, PurePosixPath
import re
import sys
import tarfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
from secret_patterns import CREDENTIAL_NAMES, SECRET_PATTERNS, secret_findings


SCAN_NAMES = set(CREDENTIAL_NAMES) | {"tinfoil-api-key"}
CHUNK = 8 * 1024 * 1024
# WHY: every pattern's minimum match is far shorter than this, so a match split across two
# chunks is still seen whole in the overlap.
OVERLAP = 4096
EMPTY = "empty"
CONTEXT = 32
NOT_A_FILE = "-"
TOKEN_RUN = re.compile(rb"[A-Za-z0-9+/=_-]{16,}")
LEADING_RUN = re.compile(rb"[A-Za-z0-9+/=_-]*")
PEM_BLOCK = re.compile(rb"-----BEGIN [A-Z ]*PRIVATE KEY-----.*?(?:-----END [A-Z ]*PRIVATE KEY-----|\Z)", re.S)


def compile_pattern(pattern):
    parts = []
    for char in pattern:
        parts.append({"*": "[^/]*", "?": "[^/]"}.get(char, re.escape(char)))
    return re.compile("".join(parts))


def stream_scan(stream, review):
    """Returns (findings, sha256 hex, size, masked matches) for one file read in overlapping chunks."""
    found, tail, digest, size, masked = set(), b"", hashlib.sha256(), 0, []
    while True:
        chunk = stream.read(CHUNK)
        if not chunk:
            return found, digest.hexdigest(), size, masked
        digest.update(chunk)
        offset = size - len(tail)
        size += len(chunk)
        window = tail + chunk
        hits = secret_findings(window)
        found.update(hits)
        if review and hits:
            masked += [m for m in mask_matches(window, offset) if m not in masked]
        tail = window[-OVERLAP:]


def secret_spans(window):
    """Sorted, merged (start, end) spans of `window` that context must never show."""
    spans = [m.span() for regex in (TOKEN_RUN, PEM_BLOCK) for m in regex.finditer(window)]
    spans += [m.span() for _, pattern, _ in SECRET_PATTERNS for m in pattern.finditer(window)]
    # WHY: the window can start inside a token cut by the chunk overlap; its visible part may be
    # shorter than TOKEN_RUN's minimum, so a run touching the window start is always masked.
    leading = LEADING_RUN.match(window)
    if leading.end():
        spans.append(leading.span())
    merged = []
    for start, end in sorted(spans):
        if merged and start <= merged[-1][1]:
            merged[-1] = (merged[-1][0], max(merged[-1][1], end))
        else:
            merged.append((start, end))
    return merged


def context_before(window, start, spans):
    # WARN: redact whole secret spans first and crop afterwards; cropping first leaves the tail of a
    # neighbouring secret too short to be recognised and prints it.
    low, out, at = max(0, start - CONTEXT), [], max(0, start - CONTEXT)
    for span_start, span_end in spans:
        if span_end <= low or span_start >= start:
            continue
        out.append(printable(window[at:max(at, span_start)]))
        out.append(f"<{span_end - span_start} chars>")
        at = min(span_end, start)
    out.append(printable(window[at:start]))
    return "".join(out)


def printable(data):
    return "".join(chr(b) if 32 <= b < 127 else "." for b in data)


def mask_matches(window, offset):
    # WARN: never print the value. Keep its first 4 characters (the provider prefix) and its length,
    # and only context BEFORE the match: after a PEM header comes the key body.
    shown, spans = [], secret_spans(window)
    for name, pattern, before in SECRET_PATTERNS:
        for m in pattern.finditer(window):
            if m.start() and window[m.start() - 1] in before:
                continue
            value = m.group()
            context = context_before(window, m.start(), spans)
            shown.append(f"{name} at byte {offset + m.start()}: {value[:4].decode(errors='replace')}… "
                         f"({len(value)} chars) after {context!r}")
    return shown


def scan_layer(stream, review):
    """Yields (path, finding, sha256, size, masked) for one layer tar; whiteouts are skipped because lower
    layers are scanned too. A non-regular member has the digest `-`."""
    with tarfile.open(fileobj=stream, mode="r|*") as layer:
        for member in layer:
            base = PurePosixPath(member.name).name
            if base.startswith(".wh."):
                continue
            hits, digest, size, masked = set(), NOT_A_FILE, None, []
            if member.isfile():
                hits, digest, size, masked = stream_scan(layer.extractfile(member), review)
            if base in SCAN_NAMES or base.startswith(".env."):
                hits.add("credential-name")
            for hit in sorted(hits):
                yield member.name, hit, digest, size, masked


def load_allowlist(path):
    entries = []
    if not path:
        return entries
    for number, line in enumerate(Path(path).read_text().splitlines(), start=1):
        if not line.strip() or line.startswith("#"):
            continue
        fields = line.split("\t")
        where = f"{path}:{number}"
        if len(fields) != 4 or not all(f.strip() for f in fields):
            raise SystemExit(f"{where}: expected <path pattern>\\t<finding>\\t<sha256:HEX|empty>\\t<reason>")
        pattern, finding, condition, reason = fields
        if condition != EMPTY and not re.fullmatch(r"sha256:[0-9a-f]{64}", condition):
            raise SystemExit(f"{where}: condition must be sha256:<64 lowercase hex> or empty, got {condition!r}")
        entries.append({"line": number, "pattern": pattern, "regex": compile_pattern(pattern),
                        "finding": finding, "condition": condition, "reason": reason})
    return entries


def condition_holds(condition, digest, size):
    if condition == EMPTY:
        return size == 0
    return digest != NOT_A_FILE and condition == f"sha256:{digest}"


def describe(condition):
    return EMPTY if condition == EMPTY else condition[len("sha256:"):][:12]


def actual(digest, size):
    if digest == NOT_A_FILE:
        return "not a regular file"
    return f"{digest[:12]} ({size} bytes)"


def judge(entries, path, hit, digest, size):
    """Returns (matching entry or None, entries whose path and finding match but whose condition does not)."""
    candidates = [e for e in entries if e["finding"] == hit and e["regex"].fullmatch(path)]
    for entry in candidates:
        if condition_holds(entry["condition"], digest, size):
            return entry, []
    return None, candidates


def main():
    args = sys.argv[1:]
    review = "--review" in args
    args = [a for a in args if a != "--review"]
    if not 1 <= len(args) <= 2:
        raise SystemExit(__doc__.strip().splitlines()[2])
    entries = load_allowlist(args[1] if len(args) > 1 else None)
    findings, layers = [], 0
    with tarfile.open(args[0]) as outer:
        manifest = json.load(outer.extractfile("manifest.json"))[0]
        config = outer.extractfile(manifest["Config"]).read()
        config_masked = mask_matches(config, 0) if review else []
        findings += [("<image config>", hit, hashlib.sha256(config).hexdigest(), len(config), config_masked, None)
                     for hit in secret_findings(config)]
        for index, layer in enumerate(manifest["Layers"]):
            layers += 1
            for path, hit, digest, size, masked in scan_layer(outer.extractfile(layer), review):
                findings.append((path, hit, digest, size, masked, index))
    unexpected, changed, used = 0, 0, set()
    for path, hit, digest, size, masked, index in findings:
        where = "config" if index is None else f"layer {index}"
        entry, mismatched = judge(entries, path, hit, digest, size)
        if entry:
            used.add(entry["line"])
            print(f"allowed {where}: {path} {hit} {describe(entry['condition'])} ({entry['reason']})")
            continue
        if mismatched:
            changed += 1
            for other in mismatched:
                print(f"CHANGED {where}: {path} {hit}: allowlist line {other['line']} expects "
                      f"{describe(other['condition'])}, found {actual(digest, size)}")
        else:
            unexpected += 1
            print(f"FINDING {where}: {path} {hit} {actual(digest, size)}")
        if review:
            for line in masked:
                print(f"  match {line}")
            condition = EMPTY if size == 0 else f"sha256:{digest}"
            print(f"  candidate: {path}\t{hit}\t{condition}\t<reason after review>")
    stale = [e for e in entries if e["line"] not in used]
    for entry in stale:
        print(f"STALE allowlist line {entry['line']}: {entry['pattern']} {entry['finding']} "
              f"{describe(entry['condition'])}")
    print(f"scanned {layers} layer(s) and the image config: {unexpected} unexpected, {changed} changed, "
          f"{len(findings) - unexpected - changed} allowlisted, {len(stale)} stale", file=sys.stderr)
    sys.exit(1 if unexpected or changed else 0)


if __name__ == "__main__":
    main()
