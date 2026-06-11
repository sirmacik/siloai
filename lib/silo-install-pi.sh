#!/usr/bin/env bash
# silo-install-pi — the private pi baseline step of a project image (templates/project/Containerfile, adr-012).
# `silo build` copies it into the context as bin/silo-install-pi; the image runs it once, as dev, from the
# files `silo build` put under /opt/silo-pi. Without pi-private settings there it does nothing (exit 0).
# PI_LOCAL_PACKAGE (the Containerfile ARG, passed by `silo build`) is the harness slot below the build home.
# WHY: PI_CODING_AGENT_DIR puts pi's npm packages under /opt/pi-agent/npm; each is linked into the global
# npm root, where pi falls back for a user-scope package that ~/.pi/agent/npm does not hold. The harness is
# a local package at /opt/pi-acp-harness. Git packages are cloned to /opt/pi-agent/git/<host>/<path> and
# verified against git-packages.json; the seed points the home at those checkouts. Launches merge
# .silo/pi-seed.json into the home.
# WARN: the harness must be a real directory at ~/<PI_LOCAL_PACKAGE> while setup-private-pi runs `npm ci` in
# it: npm treats a symlinked prefix as a link dependency and rejects the lockfile.
set -euo pipefail
# WHY: SILO_PI_SRC, SILO_PI_AGENT_DIR, SILO_PI_GLOBAL_MODULES and SILO_PI_GIT_PARSER exist for the offline tests (test/38);
# the image uses the defaults.
src="${SILO_PI_SRC:-/opt/silo-pi}"
agent_dir="${SILO_PI_AGENT_DIR:-/opt/pi-agent}"
pi_git_parser="${SILO_PI_GIT_PARSER:-/opt/npm-global/lib/node_modules/@earendil-works/pi-coding-agent/dist/utils/git.js}"
global_modules="${SILO_PI_GLOBAL_MODULES:-/opt/npm-global/lib/node_modules}"
settings="$src/pi-private/settings.json"
[ -f "$settings" ] || exit 0
local_package="${PI_LOCAL_PACKAGE:-Projekty/pi-acp-harness}"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/silo-pi-home.XXXXXX")"
# WARN: the trap removes only the directory mktemp just created, never an inherited path.
trap 'rm -rf -- "$scratch"' EXIT
export HOME="$scratch" PI_CODING_AGENT_DIR="$agent_dir"
unset TINFOIL_API_KEY
harness="$HOME/$local_package"

mkdir -p "$HOME/.config" "$(dirname "$harness")"
ln -s "$src/pi-private" "$HOME/.config/pi-private"
# WHY: setup-private-pi runs sync-pi-tools (on PATH from the context's bin/), which reads the built-in tools
# probe at ~/.local/libexec/pi-private/; both are optional host files (ticket-204).
if [ -f "$src/libexec/pi-private/pi-builtin-tools.ts" ]; then
  mkdir -p "$HOME/.local/libexec"
  ln -s "$src/libexec/pi-private" "$HOME/.local/libexec/pi-private"
fi
if [ -f "$src/agent/models.json" ]; then cp "$src/agent/models.json" "$agent_dir/models.json"
else printf '{}\n' > "$agent_dir/models.json"; fi
if [ -f "$src/pi-acp-harness.tar" ]; then
  mkdir "$harness"; tar -xf "$src/pi-acp-harness.tar" -C "$harness"
fi
setup-private-pi --install
if [ -d "$harness" ]; then cp -a "$harness/." /opt/pi-acp-harness/; fi

jq -r '.packages[] | (if type == "string" then . else .source end) | select(startswith("npm:"))
       | sub("^npm:"; "") | sub("@[^@/]+$"; "")' "$settings" |
while IFS= read -r name; do
  [ -f "$agent_dir/npm/node_modules/$name/package.json" ] || { echo "pi package $name was not installed" >&2; exit 1; }
  # WARN: $name comes from settings.json and goes into rm -rf below; accept only a plain npm name.
  [[ $name =~ ^(@[a-z0-9][a-z0-9._~-]*/)?[a-z0-9][a-z0-9._~-]*$ ]] && [[ $name != *..* ]] \
    || { echo "pi package $name is not a valid npm package name" >&2; exit 1; }
  target="$global_modules/$name"
  mkdir -p "$(dirname "$target")"
  # WHY: a global copy installed with --ignore-scripts has no native build (node-pty); `ln -sfn` onto an
  # existing directory would nest a link inside it and pi would keep loading the broken copy (ticket-205).
  # rm -rf on a symlink removes only the link, never its target.
  rm -rf -- "$target"
  ln -sfn "$agent_dir/npm/node_modules/$name" "$target"
done

# WHY: `silo build` writes git-packages.json ({spec, key, dir, ref}) with core/internal/pisource, a port of
# pi 1.8.0's parser, so the checkout path is never re-derived here; pi's own parser in the image
# double-checks the match key, the checkout directory (pi's resolve(root, host, path)) and the ref
# whenever it is installed at $pi_git_parser.
manifest="$src/git-packages.json"
[ -f "$manifest" ] || exit 0
[ "$(jq 'length' "$manifest")" -gt 0 ] || exit 0
if [ -f "$pi_git_parser" ]; then
  node --input-type=module -e '
    import { readFileSync } from "node:fs";
    import { relative, resolve } from "node:path";
    import { pathToFileURL } from "node:url";
    const { parseGitUrl } = await import(pathToFileURL(process.argv[1]).href);
    const root = process.argv[3];
    let bad = 0;
    for (const { spec, key, dir, ref } of JSON.parse(readFileSync(process.argv[2], "utf8"))) {
      const git = parseGitUrl(spec);
      const got = git ? `git:${git.host}/${git.path} in ${relative(root, resolve(root, git.host, git.path))}@${git.ref || ""}` : "no git source";
      const want = `${key} in ${dir}@${ref}`;
      if (got !== want) { console.error(`pi git package ${spec}: pi parses ${got}, silo build expected ${want}`); bad = 1; }
    }
    process.exit(bad);' "$pi_git_parser" "$manifest" "$agent_dir/git" || exit 1
fi
agent_root="$(realpath -e "$agent_dir")" && [ "$agent_root" = "$agent_dir" ] \
  || { echo "pi agent dir $agent_dir is missing or not a canonical path" >&2; exit 1; }
git_root="$agent_dir/git"
[ -d "$git_root" ] && [ ! -L "$git_root" ] && [ "$(realpath -e "$git_root")" = "$git_root" ] \
  || { echo "pi git install root $git_root is missing or resolves elsewhere" >&2; exit 1; }
jq -r '.[] | [.spec, .dir, .ref] | @tsv' "$manifest" |
while IFS=$'\t' read -r spec dir ref; do
  pkg_dir="$git_root/$dir"
  fail() { echo "pi git package $spec: $* ($pkg_dir)" >&2; exit 1; }
  [ -d "$pkg_dir" ] || fail "was not installed"
  [ "$(realpath -e "$pkg_dir")" = "$pkg_dir" ] || fail "checkout path leaves the install root or is a symlink"
  [ -f "$pkg_dir/package.json" ] && [ ! -L "$pkg_dir/package.json" ] || fail "package.json missing"
  top="$(git -C "$pkg_dir" rev-parse --show-toplevel 2>/dev/null)" || fail "is not a git checkout"
  [ "$(realpath -e "$top")" = "$pkg_dir" ] || fail "is not the root of its own git checkout"
  head_sha="$(git -C "$pkg_dir" rev-parse --verify -q 'HEAD^{commit}')" || fail "has no valid HEAD commit"
  [ -n "$ref" ] || continue
  if [[ $ref =~ ^[0-9a-fA-F]{7,64}$ ]] && [[ ${head_sha,,} == "${ref,,}"* ]]; then continue; fi
  # WHY: supported pins are a commit SHA (7-64 hex, any case) or a branch, tag or remote-tracking ref
  # name. Relative revisions (v1~1, main^, :/msg, @{-1}) depend on the clone's state when pi ran
  # `git checkout`, so they are refused here, as `silo build` refuses them, instead of re-resolved.
  git check-ref-format --allow-onelevel "$ref" \
    || fail "pin $ref is not a commit SHA or a branch, tag or remote-tracking ref name"
  # WHY: pi installs a pinned package with `git clone` + `git checkout <ref>`; checkout prefers a local
  # branch (also the one it creates for a remote branch) and otherwise takes the revision, so a tag and
  # a remote-tracking ref such as origin/main resolve the same way here.
  if git -C "$pkg_dir" show-ref --verify -q "refs/heads/$ref"; then
    want="$(git -C "$pkg_dir" rev-parse --verify -q "refs/heads/$ref^{commit}")" || want=""
  else
    want="$(git -C "$pkg_dir" rev-parse --verify -q --end-of-options "$ref^{commit}")" || want=""
  fi
  [ -n "$want" ] || fail "ref $ref not found in the checkout"
  [ "$head_sha" = "$want" ] || fail "checked out $head_sha, expected $ref ($want)"
done
