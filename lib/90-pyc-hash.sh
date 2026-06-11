#!/usr/bin/env bash
# 90-pyc-hash.sh — rewrite every existing .pyc in the image as a checked-hash .pyc.
# WHY: a fixed --timestamp (ticket-127) gives every file a layer commits the same mtime, but a default .pyc
# records its source's original mtime, so Python finds it stale and recompiles it on every start (measured
# in the Debian os stage: 108 of 116 stdlib imports). A checked-hash .pyc is validated against the source's
# hash, not its mtime. Only .pyc files that already exist are rewritten, each by an interpreter with the
# same cache tag; nothing new is compiled, so the image gets no extra .pyc files.
set -euo pipefail

interpreters=""
for py in python3 /usr/bin/python3.[0-9]* /usr/local/bin/python3.[0-9]* /opt/uv/python/*/bin/python3.[0-9]*; do
  case "$py" in *-config) continue ;; esac
  p="$(command -v "$py" 2>/dev/null)" || continue
  [ -x "$p" ] && interpreters="$interpreters $p"
done
[ -n "$interpreters" ] || { echo "[pyc-hash] no Python interpreter; nothing to do"; exit 0; }

seen_tags=" "
for py in $interpreters; do
  tag="$("$py" -c 'import sys; print(sys.implementation.cache_tag or "")' 2>/dev/null)" || continue
  case "$seen_tags" in *" $tag "*) continue ;; esac
  [ -n "$tag" ] || continue
  seen_tags="$seen_tags$tag "
  "$py" - "$tag" <<'PY'
import os, py_compile, sys
tag = sys.argv[1]
skip = {"/proc", "/sys", "/dev", "/run", "/tmp", "/var/tmp", "/home"}
done = failed = 0
for root, dirs, files in os.walk("/"):
    dirs[:] = [d for d in dirs if os.path.join(root, d) not in skip]
    if os.path.basename(root) != "__pycache__":
        continue
    for f in files:
        parts = f.split(".")
        # <name>.<tag>.pyc or <name>.<tag>.opt-<n>.pyc
        if f.endswith(".pyc") and len(parts) >= 3 and parts[-2] == tag:
            name, level = ".".join(parts[:-2]), 0
        elif f.endswith(".pyc") and len(parts) >= 4 and parts[-3] == tag and parts[-2].startswith("opt-"):
            name, level = ".".join(parts[:-3]), int(parts[-2][4:] or 0)
        else:
            continue
        src = os.path.join(os.path.dirname(root), name + ".py")
        if not os.path.isfile(src):
            continue
        try:
            py_compile.compile(src, cfile=os.path.join(root, f), doraise=True, optimize=level,
                               invalidation_mode=py_compile.PycInvalidationMode.CHECKED_HASH)
            done += 1
        except Exception:
            failed += 1
print(f"[pyc-hash] {sys.executable} ({tag}): {done} rewritten as checked-hash, {failed} not compilable (left as they were)")
PY
done
