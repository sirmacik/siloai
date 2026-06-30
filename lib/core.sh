#!/usr/bin/env bash

siloai_core() {
  local helper="$1" candidate directory expected actual os="" arch=""
  local directories=()
  shift
  case "$OSTYPE" in linux*) os=linux ;; darwin*) os=darwin ;; esac
  case "$HOSTTYPE" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; esac
  if [[ -f "$HERE/core/CONTRACT" ]] && IFS= read -r expected < "$HERE/core/CONTRACT" && [[ "$expected" =~ ^[0-9]+$ ]]; then
    if [[ -n "$os" && -n "$arch" && ! -L "$HERE/bin" && ! -L "$HERE/bin/$os-$arch" ]]; then
      directories+=("$HERE/bin/$os-$arch")
    fi
    if [[ ! -L "$HERE/dist" ]]; then
      directories+=("$HERE/dist")
    fi
    for directory in ${directories[@]+"${directories[@]}"}; do
      candidate="$directory/silo-core"
      if [[ -f "$candidate" && -x "$candidate" && -f "$candidate.contract" ]] &&
        [[ ! -L "$candidate" && ! -L "$candidate.contract" ]] &&
        IFS= read -r actual < "$candidate.contract" && [[ "$actual" == "$expected" ]]; then
        if [[ "${SILOAI_CORE_EXEC:-0}" == 1 ]]; then
          SILOAI_CORE_LIB_DIR="$HERE/lib" exec "$candidate" "$helper" "$@"
        fi
        SILOAI_CORE_LIB_DIR="$HERE/lib" "$candidate" "$helper" "$@"
        return $?
      fi
    done
  fi
  if [[ "$helper" == vm_wait ]]; then
    # WHY: VM readiness can use short shell polling without the host binary.
    siloai_vm_wait_shell "$@"; return
  fi
  printf 'siloai: no tree-local silo-core with a matching contract. Build it in %s/core:\n' "$HERE" >&2
  cat >&2 <<'BUILD_CORE'
  . ../lib/core.sh
  siloai_core_build ..
BUILD_CORE
  return 2
}

siloai_core_build() (
  local c temporary
  cd "$1/core" || return 1
  IFS= read -r c < CONTRACT && [[ "$c" =~ ^[0-9]+$ ]] || return 1
  [[ ! -L ../dist ]] || return 1
  [[ ! -L ../dist/silo-core && ! -L ../dist/silo-core.contract && ! -d ../dist/silo-core && ! -d ../dist/silo-core.contract ]] || return 1
  mkdir -p ../dist || return 1
  temporary="$(mktemp -d ../dist/.silo-core.XXXXXX)" || return 1
  trap 'rm -rf -- "$temporary"' EXIT
  CGO_ENABLED=0 GOTOOLCHAIN=local GOFLAGS=-mod=vendor GOPROXY=off GOWORK=off \
    go build -p 2 -trimpath -buildvcs=false -ldflags="-s -w -buildid= -X main.contract=$c" -o "$temporary/silo-core" . &&
    printf '%s\n' "$c" > "$temporary/silo-core.contract" &&
    mv -f "$temporary/silo-core" ../dist/silo-core &&
    mv -f "$temporary/silo-core.contract" ../dist/silo-core.contract
)
