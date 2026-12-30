#!/usr/bin/env bash
# 59-skill.sh — the portable agent skill skills/silo-project-setup (ticket-169): frontmatter, every `silo …`
# command word it names is documented, every flag is documented for that exact command path (`home sync`, not `home`) (docs/silo.md or
# `silo --help`), every SILOAI_* variable it names is documented in docs/, no personal paths or private-layer
# names, and `git archive` (what every pack ships) carries every file of the folder.
# Offline; reads files only.
# Standalone: bash test/59-skill.sh   (also sourced by test.sh quick)

sk_standalone=0
if ! declare -F assert_eq >/dev/null 2>&1; then
  sk_standalone=1
  # shellcheck source=lib.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
fi

sk_dir="$REPO/skills/silo-project-setup"
sk_tmp="$(mktemp -d)"; T_TMP+=("$sk_tmp")
"$REPO/silo" --help > "$sk_tmp/usage.txt" 2>&1

# sk_check <skill dir> — prints one `FAIL …` line per finding, then a `checked …` line.
# WHY: one Python pass parses YAML and Markdown code spans reliably; this check reads the shipped frontmatter fields.
sk_py="$(cat <<'PY'
import pathlib, re, sys
import json

skill, docs, usage = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), pathlib.Path(sys.argv[3])
problems = []
files = sorted(p for p in skill.rglob("*") if p.is_file())

text = (skill / "SKILL.md").read_text(encoding="utf-8")
m = re.match(r"---\n(.*?)\n---\n", text, re.S)
meta = None
if m:
    meta = {}
    section = meta
    for line in m.group(1).splitlines():
        if line.startswith("  ") and section is meta and meta.get("description") == ">-":
            meta["description"] = ""
        if line.startswith("  ") and section is meta:
            meta["description"] += " " + line.strip()
            continue
        key, sep, value = line.strip().partition(":")
        if not sep or not key or key in section:
            problems.append("frontmatter: invalid or duplicate field")
            continue
        value = value.strip()
        if not line.startswith("  "):
            section = meta
        if key == "metadata" and not value:
            section = meta[key] = {}
        else:
            section[key] = json.loads(value) if value.startswith('"') else value
if not isinstance(meta, dict):
    problems.append("frontmatter: missing or not a mapping")
    meta = {}
name, desc = meta.get("name"), meta.get("description")
if name != skill.name:
    problems.append(f"frontmatter: name {name!r} != folder {skill.name!r}")
if not isinstance(name, str) or not re.fullmatch(r"[a-z0-9]+(-[a-z0-9]+)*", name) or len(name) > 64:
    problems.append("frontmatter: name must be kebab-case and at most 64 characters")
if isinstance(name, str) and re.search(r"claude|anthropic", name):
    problems.append("frontmatter: name must not contain claude/anthropic")
if not isinstance(desc, str) or not desc.strip():
    problems.append("frontmatter: description missing")
elif len(desc) > 1024 or re.search(r"[<>]", desc):
    problems.append(f"frontmatter: description must be at most 1024 characters without angle brackets ({len(desc)})")
for phrase in ("set up silo in this directory", "sandbox this repo", "silo init", "build a silo image"):
    if isinstance(desc, str) and phrase not in desc:
        problems.append(f"frontmatter: description lacks the trigger {phrase!r}")
metadata = meta.get("metadata", {})
if not isinstance(metadata, dict) or not all(isinstance(v, str) for v in metadata.values()):
    problems.append("frontmatter: metadata must map strings to strings")
if len(text.splitlines()) > 500:
    problems.append("SKILL.md: longer than 500 lines")
if "## Finalization" not in text:
    problems.append("SKILL.md: no ## Finalization section")
if (skill / "README.md").exists():
    problems.append("README.md inside the skill folder")
for path in files:
    if path.suffix == ".md":
        for link in re.findall(r"\]\(([^)#:\s]+\.md)", path.read_text(encoding="utf-8")):
            target = (path.parent / link).resolve()
            if skill.resolve() in target.parents and not target.is_file():
                problems.append(f"{path.relative_to(skill)}: broken link {link}")

silo_doc = (docs / "silo.md").read_text(encoding="utf-8")
usage_text = usage.read_text(encoding="utf-8")
ref = silo_doc + "\n" + usage_text
FLAG = re.compile(r"(?<![\w-])--?[A-Za-z][\w-]*")

# Launch grammar: the environment tokens and agent names of the two tables in docs/silo.md.
launch = set()
tables = re.search(r"## Environment tokens\n(.*?)\n## Examples", silo_doc, re.S)
for row in (tables.group(1) if tables else "").splitlines():
    if row.startswith("|"):
        launch.update(t for t in re.findall(r"`([^`\s]+)`", row) if not t.startswith("-"))

def plain(word):
    return re.fullmatch(r"[a-z][a-z0-9-]*", word) is not None

# Subcommand grammar: every documented `silo <cmd> [<sub>] …` keyed by its full path, with its own flags.
# WHY: a flag is valid only for the exact path it is documented on (`home sync --dry-run`, not `home build`).
paths, top_flags = {}, set()
for line in ref.splitlines():
    # WHY: one usage line can hold several commands (`silo init … | silo home sync …`); each segment
    # runs to the next `silo ` so a flag is credited only to the command it follows.
    for seg in re.split(r"(?<![\w./@-])(?=silo\s)", line):
        hit = re.match(r"silo\s+(.*)", seg)
        if not hit:
            continue
        # WHY: inline code ends at the next backtick (prose follows it); `[x]` is optional, never a subcommand.
        toks = [t for t in hit.group(1).split("`")[0].split(" -- ")[0].split("#")[0].split() if t]
        if not toks:
            continue
        head = toks[0]
        flag_words = {t.strip("[]") for t in toks if FLAG.fullmatch(t.strip("[]"))}
        if head.startswith("-"):
            top_flags.update(flag_words)
            continue
        if head in launch or head.startswith(("@", "<")) or not plain(head):
            continue
        flags = flag_words
        subs = []
        if len(toks) > 1 and all(plain(a) for a in toks[1].split("|")):
            # `init|build|up` or `list|review <run>|diff <run>`: every plain alternative is a subcommand.
            subs = [a for t in toks[1:] if "|" in t or t is toks[1] for a in t.split("|") if plain(a)]
        for key in ([(head, s) for s in subs] or [(head,)]):
            paths.setdefault(key, set()).update(flags)
all_docs = "\n".join(p.read_text(encoding="utf-8") for p in docs.glob("*.md"))

def code_segments(body):
    for block in re.findall(r"```[^\n]*\n(.*?)```", body, re.S):
        yield from block.splitlines()
    for span in re.findall(r"`([^`\n]+)`", re.sub(r"```.*?```", "", body, flags=re.S)):
        yield span

STOP = {"|", "||", "&&", ";", ">", ">>", "2>&1", "&", "--"}
SKIP_PREFIX = ("<", "'", '"', "$", ".", "/", "~", "…")

def check(words):
    """Problems of one `silo …` invocation (the words before `--`), or [] when the docs cover it."""
    if not words:
        return []
    head = words[0]
    if head.startswith("-"):
        return [] if all(w in top_flags for w in words if w.startswith("-")) else [f"flag {head} is not a documented top-level flag"]
    if head in launch or head.startswith("@"):
        bad = [w for w in words if not (w in launch or (w.startswith("@") and "@<variant>" in silo_doc) or w.startswith(SKIP_PREFIX))]
        return [f"`{w}` is not a documented environment token or agent" for w in bad]
    subs = {k[1] for k in paths if k[0] == head and len(k) == 2}
    if not subs and (head,) not in paths:
        return [f"`silo {head}` is not a documented command"]
    key, rest = (head,), words[1:]
    if subs and rest and plain(rest[0]):
        if rest[0] not in subs:
            return [f"`silo {head} {rest[0]}` is not a documented subcommand (documented: {', '.join(sorted(subs))})"]
        key, rest = (head, rest[0]), rest[1:]
    allowed = paths.get(key, set())
    label = " ".join(key)
    return [f"flag {w} is not documented for `silo {label}`" for w in rest if w.startswith("-") and w not in allowed]

checked = 0
for path in files:
    if path.suffix != ".md":
        continue
    body = path.read_text(encoding="utf-8")
    rel = path.relative_to(skill)
    for seg in code_segments(body):
        seg = re.sub(r"\s#\s.*$", "", seg)
        for hit in re.finditer(r"(?<![\w./@-])silo(?=\s|$)(.*)", seg):
            words = []
            for word in hit.group(1).split():
                if word in STOP or word.startswith("#"):
                    break
                words.append(word)
            words = [w for w in words if w != "DIR" and not (w.startswith(SKIP_PREFIX) and w is not words[0])]
            if words and words[0].startswith(SKIP_PREFIX):
                continue
            checked += len(words)
            problems.extend(f"{rel}: {msg} in: {seg.strip()}" for msg in check(words))
    for var in sorted(set(re.findall(r"\bSILOAI_[A-Z0-9_]+\b", body))):
        if var not in all_docs:
            problems.append(f"{rel}: {var} is not documented in docs/")
if checked < 10:
    problems.append(f"only {checked} silo command words found; the extraction is broken")

private = re.compile(r"(?<![\w/])/home/(?!dev\b)[a-z]|(?<![\w/])/Users/[A-Za-z]|[A-Z]:\\\\Users|~/Projekty|"
                     r"siloai-custom|dotfiles-prv|pi-private|dotfiles-corp|[\w.+-]+@[\w-]+\.[a-z]{2,}")
for path in files:
    for n, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        hit = private.search(line)
        if hit:
            problems.append(f"{path.relative_to(skill)}:{n}: private or personal reference {hit.group(0)!r}")
for p in problems:
    print("FAIL " + p)
print(f"checked {checked} silo command words in {len(files)} files")
PY
)"
sk_check() { python3 -I -c "$sk_py" "$1" "$REPO/docs" "$sk_tmp/usage.txt" 2>&1; }

if [ ! -f "$sk_dir/SKILL.md" ]; then
  fail "skill: $sk_dir/SKILL.md exists"
else
  sk_out="$(sk_check "$sk_dir")"; sk_rc=$?
  if [ "$sk_rc" = 0 ] && ! grep -q '^FAIL ' <<<"$sk_out"; then
    ok "skill: frontmatter, documented silo commands and per-command flags, no private references ($(tail -1 <<<"$sk_out"))"
  else
    fail "skill: frontmatter, documented silo commands and per-command flags, no private references" \
      "$(grep -E '^FAIL |Error|Traceback' <<<"$sk_out" | sed -n '1,20p')"
  fi

  # Every pack profile ships src/siloai through `git archive HEAD`, so in a source checkout every file of the
  # folder must be in that archive (committed and not export-ignored). An unpacked pack has no Git; its
  # links were checked above.
  if [ "$(git -C "$REPO" rev-parse --show-toplevel 2>/dev/null)" = "$REPO" ]; then
    sk_disk="$(cd "$REPO" && find skills/silo-project-setup -type f | LC_ALL=C sort)"
    sk_arch="$(git -C "$REPO" archive HEAD -- skills/silo-project-setup 2>/dev/null | tar -tf - 2>/dev/null \
      | grep -v '/$' | LC_ALL=C sort)"
    sk_missing="$(LC_ALL=C comm -23 <(printf '%s\n' "$sk_disk") <(printf '%s\n' "$sk_arch") | tr '\n' ' ')"
    if [ -n "$sk_disk" ] && [ -z "${sk_missing// /}" ]; then
      ok "skill: git archive HEAD ships every file of the folder ($(wc -l <<<"$sk_disk") files)"
    else
      fail "skill: git archive HEAD ships every file of the folder" "missing from the archive (commit them, no export-ignore): $sk_missing"
    fi
    sk_profile="$REPO/../../pack/profile-base.txt"
    if [ -f "$sk_profile" ]; then
      if grep -Eq '^git-archive[[:space:]]+src/siloai[[:space:]]' "$sk_profile"; then
        ok "skill: pack/profile-base.txt archives src/siloai"
      else
        fail "skill: pack/profile-base.txt archives src/siloai"
      fi
    else
      skip "skill: pack/profile-base.txt archives src/siloai" "no superproject beside this checkout"
    fi
  else
    skip "skill: git archive ships every file" "not a Git checkout (unpacked pack)"
  fi

  # Negative controls: the checker must reject an undocumented flag, a documented flag on the wrong command,
  # a documented flag under the wrong subcommand of the right command, and a personal path. The fixtures are written with Python (no GNU sed extensions).
  sk_bad="$sk_tmp/bad"
  sk_neg_out=""
  for sk_case in undocumented wrong-command wrong-subcommand personal; do
    mkdir -p "$sk_bad/$sk_case"
    cp -R "$sk_dir" "$sk_bad/$sk_case/silo-project-setup"
    python3 -I -c '
import pathlib, sys
p = pathlib.Path(sys.argv[1]) / "SKILL.md"; case = sys.argv[2]; s = p.read_text(encoding="utf-8")
old, new = {"undocumented": ("silo build --context-only", "silo build --frobnicate"),
            "wrong-command": ("silo build --context-only", "silo init --no-cache"),
            "wrong-subcommand": ("silo home sync --dry-run", "silo home build --dry-run"),
            "personal": ("## Gotchas (read first)\n", "## Gotchas (read first)\n\n`/home/someone/x`\n")}[case]
if old not in s:
    sys.exit(f"fixture anchor {old!r} not found")
p.write_text(s.replace(old, new, 1), encoding="utf-8")' "$sk_bad/$sk_case/silo-project-setup" "$sk_case" \
      || fail "skill check fixture: $sk_case"
    sk_neg_out+="$(sk_check "$sk_bad/$sk_case/silo-project-setup")"$'\n'
  done
  assert_contains "skill check: rejects an undocumented flag" "$sk_neg_out" "flag --frobnicate is not documented for \`silo build\`"
  assert_contains "skill check: rejects a documented flag on the wrong command" "$sk_neg_out" \
    "flag --no-cache is not documented for \`silo init\`"
  assert_contains "skill check: rejects a documented flag under the wrong subcommand" "$sk_neg_out" \
    "\`silo home build\` is not a documented subcommand"
  assert_contains "skill check: rejects a personal path" "$sk_neg_out" "private or personal reference '/home/s'"
fi

if [ "$sk_standalone" = 1 ]; then t_summary; fi
