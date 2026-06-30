#!/usr/bin/env bash
# install.sh — generate the `silo` entrypoint + agent aliases into a bin dir on PATH.
# Replaces the old hand-written, path-hardcoded wrapper files. Re-run after
# moving the repo. The generated aliases contain NO repo path: they locate `silo`
# beside themselves, and `silo` self-locates the repo via readlink.
#
#   ./install.sh                          # -> ~/.local/bin, public base image
#   ./install.sh --prefix DIR             # install elsewhere
#   ./install.sh --image siloai-custom    # bake SILOAI_IMAGE (the custom layer uses this)
set -euo pipefail
HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"   # .../src/siloai/wrappers
REPO="$(cd "$HERE/.." && pwd)"                            # .../src/siloai
# shellcheck source=../lib/common.sh
. "$REPO/lib/common.sh"
# shellcheck source=../lib/agents.sh
. "$REPO/lib/agents.sh"

PREFIX="$HOME/.local/bin"; IMAGE=""; LAYER=""
while [ $# -gt 0 ]; do
  case "$1" in
    --prefix) PREFIX="${2:?--prefix needs a dir}"; shift ;;
    --image)  IMAGE="${2:?--image needs a ref}"; shift ;;
    --layer)  LAYER="${2:?--layer needs base|custom}"; shift ;;   # distro-aware; preferred over --image
    -h|--help) echo "usage: install.sh [--prefix DIR] [--image REF | --layer base|custom]"; exit 0 ;;
    *) echo "install.sh: unknown arg '$1'" >&2; exit 2 ;;
  esac; shift
done
mkdir -p "$PREFIX"

# migrate a legacy symlink-based install: drop any entry in $PREFIX that is a symlink
# pointing into THIS repo (old wrappers/*, old silo). Without this, the `>` below would
# follow such a (possibly dangling) link and write THROUGH it back into the repo.
for _f in "$PREFIX"/*; do
  [ -L "$_f" ] || continue
  case "$(readlink -f "$_f" 2>/dev/null)" in "$REPO"/*) rm -f "$_f" ;; esac
done

# `silo` entrypoint as a symlink to the repo (relocatable: re-run install.sh if the
# repo moves; the aliases never need to change).
rm -f "$PREFIX/silo"; ln -s "$REPO/silo" "$PREFIX/silo"

# emit <alias-name> <silo selectors…>  — aliases find `silo` beside themselves (no
# PATH or repo-path dependency) and forward the user's args after `--`.
emit() {
  local name="$1"; shift
  rm -f "$PREFIX/$name"   # break any pre-existing symlink so we never write THROUGH it
  { printf '#!/usr/bin/env bash\n'
    [ -n "$IMAGE" ] && printf 'export SILOAI_IMAGE=%q\n' "$IMAGE"
    [ -n "$LAYER" ] && printf 'export SILOAI_LAYER=%q\n' "$LAYER"
    printf 'exec "$(dirname "$(readlink -f "$0")")/silo" %s -- "$@"\n' "$*"
  } > "$PREFIX/$name"
  chmod +x "$PREFIX/$name"
}

# legacy short letter per agent (codex short = 'x' for back-compat; it is 'cx' in
# the interactive silo grammar — the alias body uses the full agent name regardless).
declare -A SHORT=(
  [claude]=c [codex]=x
  [antigravity]=a [vibe]=v [vibe-acp]=va [pi]=pi [shell]=s
)

n=0
for a in "${SILOAI_AGENTS[@]}" shell; do
  s="${SHORT[$a]}"
  emit "s$s"            "$a"          # container, normal
  emit "silo-$a"        "$a"
  emit "xs$s"           "x $a"        # container, isolated
  emit "silo-iso-$a"    "x $a"
  emit "svm$s"          "vm $a"       # vm, normal
  emit "silo-vm-$a"     "vm $a"
  emit "xsvm$s"         "x vm $a"     # vm, isolated
  emit "silo-vm-iso-$a" "x vm $a"
  n=$((n + 8))
done

# seed an editable config from the shipped reference, if the user has none yet
cfg="$(siloai_config_file)"
if [ ! -e "$cfg" ] && [ -f "$REPO/config/config.toml" ]; then
  # WHY: launches refuse a group- or world-writable config (trusted_inputs.validate_policy); a umask 002 copy is one.
  mkdir -p "$(dirname "$cfg")"; ( umask 077 && cp "$REPO/config/config.toml" "$cfg" )
  echo "[silo] seeded config $cfg (edit to override defaults)"
fi

echo "[silo] installed silo + $n aliases into $PREFIX${IMAGE:+ (image=$IMAGE)}"
case ":$PATH:" in *":$PREFIX:"*) :;; *) echo "[silo] note: $PREFIX is not on PATH — add it to use the aliases." >&2;; esac
