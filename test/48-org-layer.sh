#!/usr/bin/env bash
# 48-org-layer.sh — the organisation layer (ticket-122), offline: org/build.sh argv, naming and context
# refusals and promotion with a stub runtime; `silo init` work profile and org template; project_image's
# recognition of siloai-org-<org>-<distro>. Sourced by test.sh after lib.sh.
ol_root="$(mktemp -d)"; T_TMP+=("$ol_root"); ol_root="$(cd "$ol_root" && pwd -P)"
ol_org="$ol_root/orgdir"; mkdir -p "$ol_org/ca"
printf -- '-----BEGIN CERTIFICATE-----\nMIIBszCCAVmgAwIBAgIUQ\n-----END CERTIFICATE-----\n' > "$ol_org/ca/root.crt"
printf 'jq\n# a comment\nvim git   # trailing words: curl wget\n' > "$ol_org/packages.debian.txt"
echo 'not for the image' > "$ol_org/notes.md"
ol_build() { SILOAI_BUILD_EPOCH=1795132800 bash "$REPO/org/build.sh" "$@" 2>&1; }

# dry run: the exact argv, no runtime call
out="$(SILOAI_RUNTIME=podman ol_build --org acme --distro debian --from "$ol_org" --dry-run)"; rc=$?
assert_eq       "org: dry run exits 0" "0" "$rc"
assert_contains "org: names the image" "$out" "tag=siloai-org-acme-debian:latest ca=1"
assert_contains "org: FROM the public base" "$out" "--build-arg BASE_IMAGE=siloai-debian:latest --build-arg ORG=acme --build-arg DISTRO=debian"
assert_contains "org: podman never pulls" "$out" "podman build --pull=never --platform linux/$(siloai_arch) "
assert_contains "org: podman stable timestamp" "$out" "--timestamp=1795132800"
assert_contains "org: builds under a temporary tag" "$out" "-t siloai-org-acme-debian:building-"
out="$(SILOAI_RUNTIME=docker ol_build --org acme --distro tumbleweed --dry-run)"
assert_contains "org: docker SOURCE_DATE_EPOCH" "$out" "--build-arg SOURCE_DATE_EPOCH=1795132800"
assert_absent   "org: docker gets no podman pull policy" "$out" "--pull=never"
assert_contains "org: no organisation directory -> no CA" "$out" "ca=0"

# names and inputs that must be refused before any runtime call
for bad in Acme debian a x_y "$(printf 'a%.0s' $(seq 1 40))"; do
  out="$(SILOAI_RUNTIME=podman ol_build --org "$bad" --dry-run)"; rc=$?
  assert_eq "org: name '$bad' refused" "2" "$rc"
done
ol_case() { # ol_case <label> <expected message> <setup command>
  local d="$ol_root/case-$1"; rm -rf "$d"; mkdir -p "$d/ca"; ( cd "$d" && eval "$3" )
  out="$(SILOAI_RUNTIME=podman ol_build --org acme --distro debian --from "$d" --dry-run)"; rc=$?
  assert_eq       "org: $1 refused (exit 2)" "2" "$rc"
  assert_contains "org: $1 message" "$out" "$2"
}
ol_case "option as package"  "is not a package name" "printf -- '--allow-unauthenticated\n' > packages.debian.txt"
ol_case "shell in package"   "is not a package name" "printf 'jq;rm\n' > packages.debian.txt"
ol_case "glob as package"    "is not a package name" "printf '*\n' > packages.debian.txt"
ol_case "symlinked cert"     "is not a regular file" "ln -s /etc/hostname ca/x.crt"
ol_case "cert without PEM"   "holds no PEM certificate" "echo nope > ca/x.crt"
ol_case "private key in cert" "holds a private key" "printf -- '-----BEGIN CERTIFICATE-----\nx\n-----END CERTIFICATE-----\n-----BEGIN PRIVATE KEY-----\nx\n' > ca/x.crt"
ol_case "token in packages"  "matches anthropic-key" "printf 'sk-ant-%s\n' AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA > packages.debian.txt"
out="$(SILOAI_RUNTIME=container ol_build --org acme --dry-run)"; rc=$?
assert_eq       "org: Apple container refused" "2" "$rc"
assert_contains "org: Apple refusal anchor" "$out" "apple-container-not-supported-yet"

# stub runtime: the context holds only the certificates and the package list; the tag moves after the checks
ol_stub="$ol_root/stub"; mkdir -p "$ol_stub"
cat > "$ol_stub/podman" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$ol_root/calls"
case "\$1" in
  image) case "\$4\$5" in *siloai-agent-build:latest*) [ -z "\${OL_NO_BUILDER:-}" ] || exit 125 ;; esac
         case "\$4" in *io.siloai.org*) echo "\${OL_ORG-acme}" ;; *io.siloai.distro*) echo "\${OL_DISTRO-debian}" ;; esac ;;
  build) for a in "\$@"; do ctx="\$a"; done; ( cd "\$ctx" && find . -type f | sort ) > "$ol_root/context"
         cp "\$ctx/org/packages.txt" "$ol_root/packages" 2>/dev/null || : > "$ol_root/packages" ;;
  run) echo "ID=\${OL_OSID-debian}" ;;
esac
exit 0
STUB
chmod +x "$ol_stub/podman"
ol_real() { : > "$ol_root/calls"; env "$@" SILOAI_RUNTIME="$ol_stub/podman" SILOAI_BUILD_EPOCH=1795132800 \
  bash "$REPO/org/build.sh" --org acme --distro debian --from "$ol_org" >"$ol_root/out" 2>&1; }
ol_real; rc=$?
assert_eq       "org stub: build exits 0" "0" "$rc"
assert_eq       "org stub: context holds only ca/*.crt, install.sh and packages.txt" "./org/ca/001.crt ./org/install.sh ./org/packages.txt" "$(tr '\n' ' ' < "$ol_root/context" | sed 's/ $//')"
assert_eq       "org stub: only validated package tokens are staged (no comment words)" "jq vim git" "$(tr '\n' ' ' < "$ol_root/packages" | sed 's/ $//')"
assert_contains "org stub: final tag moves" "$(cat "$ol_root/calls")" "tag siloai-org-acme-debian:building-"
assert_contains "org stub: temporary tag removed without pruning its parents" "$(cat "$ol_root/calls")" "rmi --no-prune siloai-org-acme-debian:building-"
ol_real OL_OSID=fedora; rc=$?
assert_eq       "org stub: wrong os-release fails" "1" "$rc"
assert_absent   "org stub: wrong os-release moves no tag" "$(cat "$ol_root/calls")" "tag siloai-org"
assert_contains "org stub: refused build removed without pruning its parents" "$(cat "$ol_root/calls")" "rmi --no-prune siloai-org-acme-debian:building-"
ol_real OL_DISTRO=fedora; rc=$?
assert_eq       "org stub: base with another distro label refused" "2" "$rc"
assert_absent   "org stub: refused base builds nothing" "$(cat "$ol_root/calls")" "build "
# ticket-139: the org layer builds the ACP adapters on the agent builder, so it checks that image first
ol_real; assert_contains "org stub: the agent builder is checked before the build" "$(cat "$ol_root/calls")" "image inspect --format {{.Id}} siloai-agent-build:latest"
ol_real OL_NO_BUILDER=1; rc=$?
assert_eq       "org stub: a missing agent builder is refused" "2" "$rc"
assert_contains "org stub: and named with its build" "$(cat "$ol_root/out")" "siloai-agent-build:latest is missing (it holds the ACP adapter build); build it with ./build.sh --distro debian"
assert_absent   "org stub: a missing agent builder builds nothing" "$(cat "$ol_root/calls")" "build "
# ticket-139: the org image carries the same pinned adapters, npx shim and labels as the custom image
ol_cf="$(cat "$REPO/org/Containerfile")"
ol_ccf_path="$(ls "$(dirname "$REPO")"/*/Containerfile.custom 2>/dev/null | sed -n '1p')"
ol_ccf="$([ -z "$ol_ccf_path" ] || cat "$ol_ccf_path")"
assert_contains "org Containerfile: adapters on the agent builder" "$ol_cf" 'FROM ${AGENT_BUILD_IMAGE} AS acp-adapters'
assert_contains "org Containerfile: the builder defaults to siloai-agent-build" "$ol_cf" 'ARG AGENT_BUILD_IMAGE=siloai-agent-build:latest'
assert_contains "org Containerfile: the image copies the adapters" "$(sed -n '/^FROM \${BASE_IMAGE}$/,$p' "$REPO/org/Containerfile")" "COPY --from=acp-adapters --chown=dev:dev /opt/npm-global/ /opt/npm-global/"
assert_contains "org Containerfile: the adapter versions are labelled" "$ol_cf" 'io.siloai.pi-acp.version="${PI_ACP_VERSION}"'
ol_shim() { sed -n "/^COPY --chmod=755 <<'EOF' \/usr\/local\/bin\/npx$/,/^EOF$/p"; }
assert_contains "org Containerfile: the npx shim maps the harness seats" "$(ol_shim <<<"$ol_cf")" "@agentclientprotocol/claude-agent-acp@latest) exec /opt/npm-global/bin/claude-agent-acp"
if [ -n "$ol_ccf" ]; then
  assert_eq "org Containerfile: the same npx shim as the custom layer" "$(ol_shim <<<"$ol_ccf")" "$(ol_shim <<<"$ol_cf")"
  assert_eq "org Containerfile: the same adapter pins as the custom layer" \
    "$(grep -E '^ARG (CLAUDE_AGENT_ACP|CODEX_ACP|PI_ACP)_VERSION=' <<<"$ol_ccf" | sort -u)" "$(grep -E '^ARG (CLAUDE_AGENT_ACP|CODEX_ACP|PI_ACP)_VERSION=' <<<"$ol_cf" | sort -u)"
else
  skip "org Containerfile: shim and pins match the custom layer" "no custom layer checkout"
fi

# silo init with layer=org: the work profile and the organisation template
ol_host="$ol_root/host"; ol_tree="$ol_root/tree"; mkdir -p "$ol_host" "$ol_tree/repo"
git -C "$ol_tree/repo" init -q
ol_silo() { (cd "$ol_tree/repo" && env -u GIT_CONFIG_GLOBAL HOME="$ol_host" SILOAI_LAYER=org "$@" "$REPO/silo" init 2>&1); }
out="$(ol_silo SILOAI_ORG=Bad)"; rc=$?
assert_eq "init org: invalid organisation refused" "2" "$rc"
out="$(ol_silo SILOAI_ORG=acme)"; rc=$?
assert_eq       "init org: exits 0" "0" "$rc"
ol_yaml="$(cat "$ol_tree/.silo/silo.yaml")"
assert_contains "init org: work profile root" "$ol_yaml" "    - ~/dotfiles-acme"
assert_absent   "init org: no private dotfiles root" "$ol_yaml" "dotfiles-prv"
assert_absent   "init org: no pi-private paths" "$ol_yaml" "pi-private"
assert_absent   "init org: no pi agent paths" "$ol_yaml" ".pi/"
assert_absent   "init org: no Nix keys (adr-012)" "$ol_yaml" "nix:"
assert_contains "init org: Containerfile FROM the org image" "$(cat "$ol_tree/.silo/Containerfile")" 'ARG BASE_IMAGE=siloai-org-acme-${SILO_DISTRO}:latest'
assert_contains "init org: one template, FROM its BASE_IMAGE (ticket-132)" "$(grep '^FROM ' "$ol_tree/.silo/Containerfile" | tail -n 1)" 'FROM ${BASE_IMAGE}'
assert_eq       "init org: only the BASE_IMAGE default differs from the default template" \
  "-ARG BASE_IMAGE=siloai-custom-\${SILO_DISTRO}:latest +ARG BASE_IMAGE=siloai-org-acme-\${SILO_DISTRO}:latest" \
  "$(diff "$REPO/templates/project/Containerfile" "$ol_tree/.silo/Containerfile" | sed -n 's/^< /-/p; s/^> /+/p' | tr '\n' ' ' | sed 's/ $//')"
assert_absent   "init org: no placeholder left" "$(cat "$ol_tree/.silo/Containerfile")" '${SILO_ORG}'
out="$(cd "$ol_tree/repo" && env -u SILOAI_DATA_PROFILE HOME="$ol_host" SILOAI_DRYRUN=1 "$REPO/run.sh" shell 2>&1)"; rc=$?
assert_eq       "init org: the scaffold parses (dry run)" "0" "$rc"
assert_contains "init org: the project default is selected" "$out" "variant=default"
ol_priv="$ol_root/priv"; mkdir -p "$ol_priv"
(cd "$ol_priv" && HOME="$ol_host" "$REPO/dist/silo-core" home_snapshot init "$ol_priv" >/dev/null 2>&1)
assert_contains "init: default scaffold has the commented role presets" "$(cat "$ol_priv/.silo/silo.yaml")" $'variants:\n  # Role presets'
assert_eq       "init: default Containerfile is the template" "$(cat "$REPO/templates/project/Containerfile")" "$(cat "$ol_priv/.silo/Containerfile")"

# A-F3: silo init builds FROM the installed layer; a public base-only install must not get the custom base
ol_cfg="$ol_root/empty.toml"; : > "$ol_cfg"; chmod 600 "$ol_cfg"
ol_init() { local d="$ol_root/init-$1"; shift; mkdir -p "$d"
  (cd "$d" && env -u SILOAI_LAYER -u SILOAI_ORG HOME="$ol_host" SILOAI_CONFIG="$ol_cfg" "$@" "$REPO/silo" init >/dev/null 2>&1); }
ol_init base; rc=$?
assert_eq       "init base: exits 0" "0" "$rc"
assert_eq       "init base: the default layer builds FROM the public base" 'ARG BASE_IMAGE=siloai-${SILO_DISTRO}:latest' \
  "$(grep '^ARG BASE_IMAGE=' "$ol_root/init-base/.silo/Containerfile")"
assert_eq       "init base: only the BASE_IMAGE default differs from the template" "1" \
  "$(diff "$REPO/templates/project/Containerfile" "$ol_root/init-base/.silo/Containerfile" | grep -c '^> ')"
ol_init custom SILOAI_LAYER=custom; rc=$?
assert_eq       "init custom: exits 0" "0" "$rc"
assert_eq       "init custom: the Containerfile is the template" "$(cat "$REPO/templates/project/Containerfile")" "$(cat "$ol_root/init-custom/.silo/Containerfile")"
ol_init bad SILOAI_LAYER=bogus; rc=$?
assert_eq       "init: an unknown layer is refused" "2" "$rc"
assert          "init: an unknown layer writes nothing" test ! -e "$ol_root/init-bad/.silo"
mkdir -p "$ol_root/init-cf/.silo"; chmod 700 "$ol_root/init-cf/.silo"
printf 'version: 1\n' > "$ol_root/init-cf/.silo/silo.yaml"; chmod 600 "$ol_root/init-cf/.silo/silo.yaml"
(cd "$ol_root/init-cf" && env -u SILOAI_LAYER HOME="$ol_host" SILOAI_CONFIG="$ol_cfg" "$REPO/silo" init --containerfile >/dev/null 2>&1)
assert_eq       "init --containerfile base: FROM the public base" 'ARG BASE_IMAGE=siloai-${SILO_DISTRO}:latest' \
  "$(grep '^ARG BASE_IMAGE=' "$ol_root/init-cf/.silo/Containerfile" 2>/dev/null)"

# project_image: siloai-org-<org>-<distro> is a known base


# org/install.sh offline (SILOAI_ORG_ROOT): every failing step is fatal, and only packages.txt reaches the manager
oi="$ol_root/install"; oi_bin="$oi/bin"; mkdir -p "$oi_bin" "$oi/ctx/ca"
cat > "$oi_bin/apt-get" <<STUB
#!/bin/sh
echo "apt-get \$*" >> "$oi/log"
case "\$1" in update) [ -z "\${OI_FAIL_UPDATE:-}" ] ;; install) [ -z "\${OI_FAIL_INSTALL:-}" ] ;; esac
STUB
printf '#!/bin/sh\necho "update-ca-certificates" >> "%s/log"\n[ -z "${OI_FAIL_CA:-}" ]\n' "$oi" > "$oi_bin/update-ca-certificates"
chmod +x "$oi_bin/apt-get" "$oi_bin/update-ca-certificates"
printf -- '-----BEGIN CERTIFICATE-----\nx\n-----END CERTIFICATE-----\n' > "$oi/ctx/ca/001.crt"
printf 'jq\nvim\n' > "$oi/ctx/packages.txt"
oi_run() { rm -rf "${oi:?}/root" "${oi:?}/log"; mkdir -p "$oi/root/etc/ssl/certs"; echo bundle > "$oi/root/etc/ssl/certs/ca-certificates.crt"
  env "$@" PATH="$oi_bin:$PATH" SILOAI_ORG_ROOT="$oi/root" sh "$REPO/org/install.sh" acme debian "$oi/ctx" >"$oi/out" 2>&1; }
oi_run; rc=$?
assert_eq       "install.sh: succeeds" "0" "$rc"
assert          "install.sh: CA in the Debian anchors" test -f "$oi/root/usr/local/share/ca-certificates/org-acme-1.crt"
assert_contains "install.sh: Node CA file holds the organisation root" "$(cat "$oi/root/etc/siloai-org-ca.pem")" "BEGIN CERTIFICATE"
assert_contains "install.sh: trust store updated" "$(cat "$oi/log")" "update-ca-certificates"
assert_contains "install.sh: exactly the staged packages" "$(cat "$oi/log")" "apt-get install -y --no-install-recommends jq vim"
for f in OI_FAIL_UPDATE OI_FAIL_INSTALL OI_FAIL_CA; do
  oi_run "$f=1"; rc=$?
  assert          "install.sh: $f fails the step" test "$rc" != 0
  assert_absent   "install.sh: $f stops before the end" "$(cat "$oi/out")" "CA file(s)"
done
mv "$oi/ctx/ca/001.crt" "$oi/001.crt"; : > "$oi/ctx/packages.txt"
oi_run; rc=$?
assert_eq       "install.sh: no CA, no packages succeeds" "0" "$rc"
assert_eq       "install.sh: no CA -> the Node file is the system bundle" "bundle" "$(cat "$oi/root/etc/siloai-org-ca.pem")"
assert_absent   "install.sh: no packages -> no package manager" "$(cat "$oi/log" 2>/dev/null)" "apt-get"
oi_layout() { local distro="$1"; shift; rm -rf "${oi:?}/root"; local p; for p in "$@"; do mkdir -p "$oi/root${p%/*}"; echo "$p" > "$oi/root$p"; done
  SILOAI_ORG_ROOT="$oi/root" sh "$REPO/org/install.sh" acme "$distro" "$oi/ctx" >"$oi/out" 2>&1; }
for oi_case in debian:/etc/ssl/certs/ca-certificates.crt:/etc/ssl/certs/ca-certificates.crt \
               fedora:/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem:/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem \
               fedora:/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem,/etc/pki/tls/certs/ca-bundle.crt:/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem \
               fedora:/etc/pki/tls/certs/ca-bundle.crt:/etc/pki/tls/certs/ca-bundle.crt \
               tumbleweed:/etc/ssl/ca-bundle.pem:/etc/ssl/ca-bundle.pem; do
  IFS=: read -r oi_d oi_files oi_want <<<"$oi_case"
  oi_layout "$oi_d" ${oi_files//,/ }; rc=$?
  assert_eq "install.sh: no CA on $oi_d with $oi_files succeeds" "0" "$rc"
  assert_eq "install.sh: no CA on $oi_d with $oi_files -> Node file is $oi_want" "$oi_want" "$(cat "$oi/root/etc/siloai-org-ca.pem" 2>/dev/null)"
done
for oi_d in debian fedora tumbleweed; do
  oi_layout "$oi_d" /etc/pki/nothing-here; rc=$?
  assert          "install.sh: no CA and no bundle on $oi_d fails the step" test "$rc" != 0
  assert          "install.sh: no CA and no bundle on $oi_d -> no Node file" test ! -e "$oi/root/etc/siloai-org-ca.pem"
  assert_contains "install.sh: no CA and no bundle on $oi_d is named" "$(cat "$oi/out")" "no CA bundle for $oi_d"
  oi_os="$(sed -n "/^  $oi_d)/,/^    ;;/p" "$REPO/lib/10-os.sh" | sed -n 's/^ *bundle=//p')"
  assert_contains "install.sh: $oi_d looks first for 10-os.sh's bundle $oi_os" \
    "$(sed -n "/^  $oi_d) /,/;;/p" "$REPO/org/install.sh" | grep -o 'bundles="[^ "]*' | sed -n '1p')" "bundles=\"$oi_os"
done
assert          "org: the Containerfile RUN keeps install.sh's status (&&, not ;)" \
  grep -q '^RUN sh /tmp/org/install.sh "$ORG" "$DISTRO" /tmp/org && ' "$REPO/org/Containerfile"

# Debian path end to end with a stub runtime: bootstrap.sh --org --distro debian -> silo init -> silo build
e2e="$ol_root/e2e"; e2e_bin="$e2e/bin"; mkdir -p "$e2e_bin" "$e2e/host" "$e2e/tree/repo"
cat > "$e2e_bin/podman" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$e2e/calls"
# WHY: silo build puts podman's global --default-mounts-file before build and run (ticket-166).
[ "\$1" != --default-mounts-file=/dev/null ] || shift
case "\$1" in
  --version) echo "podman version stub" ;;
  info) ;;
  image) [ "\$2" != exists ] || exit 1
    case "\$*" in *io.siloai.org*) echo acme ;; *io.siloai.distro*) echo "\${E2E_DISTRO:-debian}" ;; *) echo sha256:stub ;; esac ;;
  build) prev=""; for a in "\$@"; do [ "\$prev" != --iidfile ] || echo "sha256:stub\${#a}" > "\$a"; prev="\$a"; done ;;
  run) case "\$*" in *os-release*) echo "ID=\${E2E_DISTRO:-debian}" ;; esac ;;
esac
exit 0
STUB
chmod +x "$e2e_bin/podman"
git -C "$e2e/tree/repo" init -q
e2e_env() { env -u SILOAI_DATA_PROFILE -u SILOAI_DISTRO -u SILOAI_LAYER -u SILOAI_ORG -u GIT_CONFIG_GLOBAL \
  HOME="$e2e/host" SILOAI_CONFIG="$e2e/config.toml" SILOAI_RUNTIME="$e2e_bin/podman" "$@"; }
e2e_env bash "$REPO/../../bootstrap.sh" --org acme --distro debian --no-wrappers \
  --agent-version claude=2.1.329 --agent-version codex=0.171.0 --agent-version agy=1.5.18 >"$e2e/bootstrap.out" 2>&1; rc=$?
assert_eq       "e2e debian: bootstrap exits 0" "0" "$rc"
assert_contains "e2e debian: base built from the Containerfile for debian" "$(cat "$e2e/calls")" "/Containerfile --build-arg DISTRO=debian "
assert_contains "e2e debian: org layer FROM siloai-debian" "$(cat "$e2e/calls")" "--build-arg BASE_IMAGE=siloai-debian:latest --build-arg ORG=acme --build-arg DISTRO=debian"
e2e_cfg="$(cat "$e2e/config.toml")"
assert_contains "e2e debian: config distro" "$e2e_cfg" 'distro = "debian"'
assert_contains "e2e debian: config layer org" "$e2e_cfg" 'layer = "org"'
assert_absent   "e2e debian: no runtime path written as container_runtime" "$e2e_cfg" "container_runtime = \"$e2e_bin"
(cd "$e2e/tree/repo" && e2e_env "$REPO/silo" init >/dev/null 2>&1)
assert_contains "e2e debian: silo init writes distro: debian" "$(cat "$e2e/tree/.silo/silo.yaml")" $'\ndistro: debian '
: > "$e2e/calls"
out="$(cd "$e2e/tree/repo" && e2e_env "$REPO/silo" build 2>&1)"; rc=$?
assert_eq       "e2e debian: silo build exits 0" "0" "$rc"
e2e_info="$(cat "$e2e/tree/.silo/build/build-info.json")"
assert_contains "e2e debian: project base is the Debian org image" "$e2e_info" '"base": "siloai-org-acme-debian:latest"'
# ticket-139: silo init + silo build need no local agent builder: the template builds FROM its base alone
assert_contains "e2e debian: the template names no stage image" "$e2e_info" '"stage_images": []'
assert_absent   "e2e debian: no agent builder is looked up" "$(cat "$e2e/calls")" "siloai-agent-build"
assert_contains "e2e debian: build passes the org image as BASE_IMAGE" "$(cat "$e2e/calls")" "--build-arg BASE_IMAGE=siloai-org-acme-debian:latest"
assert_contains "e2e debian: build passes SILO_DISTRO=debian" "$(cat "$e2e/calls")" "--build-arg SILO_DISTRO=debian"
assert_absent   "e2e debian: no Tumbleweed image is looked up" "$(cat "$e2e/calls")" "tumbleweed"

# organisation projects never read the private pi baseline, wherever its files resolve
pi_host="$ol_root/pihost"; mkdir -p "$pi_host/dotfiles-prv/pi" "$pi_host/dotfiles-acme/pi" "$pi_host/.config/pi-private" "$pi_host/.local/bin" "$pi_host/.pi/agent"
printf '{"packages": ["npm:synthetic-pi-package"]}\n' > "$pi_host/dotfiles-prv/pi/settings.json"
printf '#!/bin/sh\n' > "$pi_host/dotfiles-prv/pi/setup-private-pi"
ln -s ../../dotfiles-prv/pi/settings.json "$pi_host/.config/pi-private/settings.json"
ln -s ../../dotfiles-prv/pi/setup-private-pi "$pi_host/.local/bin/setup-private-pi"
pi_ctx() { (cd "$e2e/tree/repo" && env -u SILOAI_DATA_PROFILE -u GIT_CONFIG_GLOBAL HOME="$pi_host" SILOAI_CONFIG="$e2e/config.toml" \
  "$REPO/silo" build --context-only 2>&1); }
out="$(pi_ctx)"; rc=$?
assert_eq       "org pi: private pi links outside the work roots do not fail the build" "0" "$rc"
assert_eq       "org pi: no pi files in the context" "" \
  "$(find "$e2e/tree/.silo/build/pi" "$e2e/tree/.silo/build/bin" -type f ! -path "*/bin/silo-install-pi" 2>/dev/null)"
assert          "org pi: no pi seed" test ! -e "$e2e/tree/.silo/pi-seed.json"
cp "$pi_host/dotfiles-prv/pi/settings.json" "$pi_host/dotfiles-acme/pi/settings.json"
cp "$pi_host/dotfiles-prv/pi/setup-private-pi" "$pi_host/dotfiles-acme/pi/setup-private-pi"
ln -sfn ../../dotfiles-acme/pi/settings.json "$pi_host/.config/pi-private/settings.json"
ln -sfn ../../dotfiles-acme/pi/setup-private-pi "$pi_host/.local/bin/setup-private-pi"
out="$(pi_ctx)"; rc=$?
assert_eq       "org pi: files inside an approved root: build context exits 0" "0" "$rc"
# WHY (ticket-145): the template's `RUN silo-install-pi` needs the public helper on every base; it is a no-op here.
assert          "org pi: only the public pi helper, unchanged" cmp -s "$REPO/lib/silo-install-pi.sh" "$e2e/tree/.silo/build/bin/silo-install-pi"
assert_eq       "org pi: files inside an approved root are still not baked" "" \
  "$(find "$e2e/tree/.silo/build/pi" "$e2e/tree/.silo/build/bin" -type f ! -path "*/bin/silo-install-pi" 2>/dev/null)"
assert_absent   "org pi: build-info lists no pi file" "$(cat "$e2e/tree/.silo/build/build-info.json")" "pi-private"



# an existing config (a Mac set up for Tumbleweed on Docker): an explicit --distro debian with podman is
# applied to the config, so silo init and the agent brief name the images this run built
ex="$ol_root/existing"; mkdir -p "$ex/host" "$ex/tree/repo"; git -C "$ex/tree/repo" init -q
printf '[defaults]\ncontainer_runtime = "docker"\nlayer = "org"\norg = "acme"\ndistro = "tumbleweed"\n' > "$ex/config.toml"
ex_env() { env -u SILOAI_DATA_PROFILE -u SILOAI_DISTRO -u SILOAI_LAYER -u SILOAI_ORG -u GIT_CONFIG_GLOBAL \
  HOME="$ex/host" SILOAI_CONFIG="$ex/config.toml" "$@"; }
ex_boot_args() { : > "$e2e/calls"; ex_env SILOAI_RUNTIME="$e2e_bin/podman" bash "$REPO/../../bootstrap.sh" --org acme --no-wrappers "$@" \
  --agent-version claude=2.1.329 --agent-version codex=0.171.0 --agent-version agy=1.5.18 >"$ex/out" 2>&1; }
ex_boot_args --distro debian; rc=$?
ex_cfg="$(cat "$ex/config.toml")"
assert_eq       "existing config: explicit --distro debian bootstrap exits 0" "0" "$rc"
assert_contains "existing config: the Debian base was built" "$(cat "$e2e/calls")" "/Containerfile --build-arg DISTRO=debian "
assert_contains "existing config: distro changed to the requested debian" "$ex_cfg" 'distro = "debian"'
assert_absent   "existing config: tumbleweed no longer configured" "$ex_cfg" 'distro = "tumbleweed"'
assert_contains "existing config: runtime changed to the requested podman" "$ex_cfg" 'container_runtime = "podman"'
assert_contains "existing config: the change is reported" "$(cat "$ex/out")" 'changed distro from "tumbleweed" to "debian"'
(cd "$ex/tree/repo" && ex_env "$REPO/silo" init >/dev/null 2>&1)
assert_contains "existing config: silo init then writes distro: debian" "$(cat "$ex/tree/.silo/silo.yaml")" $'\ndistro: debian '
# without --distro, the configured distro is what gets built (no silent default)
printf '[defaults]\nlayer = "org"\norg = "acme"\ndistro = "fedora"\n' > "$ex/config.toml"
: > "$e2e/calls"; ex_env SILOAI_RUNTIME="$e2e_bin/podman" E2E_DISTRO=fedora bash "$REPO/../../bootstrap.sh" --org acme --no-wrappers \
  --agent-version claude=2.1.329 --agent-version codex=0.171.0 --agent-version agy=1.5.18 >"$ex/out" 2>&1; rc=$?
assert_eq       "existing config: implicit bootstrap exits 0" "0" "$rc"
assert_contains "existing config: implicit bootstrap builds the configured fedora" "$(cat "$e2e/calls")" "/Containerfile --build-arg DISTRO=fedora "
assert_absent   "existing config: implicit bootstrap builds no debian" "$(cat "$e2e/calls")" "DISTRO=debian"
assert_contains "existing config: fedora kept" "$(cat "$ex/config.toml")" 'distro = "fedora"'

# C-F2, N1: a base-only Linux install writes an explicit --distro too, by the reader's own section rules,
# through a Stow-style symlink, and the reader then returns it
bs="$ol_root/bootcfg"; mkdir -p "$bs/host/.config/siloai" "$bs/dots"
bs_boot() { # bs_boot <config> <stub distro> [bootstrap args...]
  : > "$e2e/calls"; env -u SILOAI_DATA_PROFILE -u SILOAI_DISTRO -u SILOAI_LAYER -u SILOAI_ORG -u GIT_CONFIG_GLOBAL \
    HOME="$bs/host" SILOAI_CONFIG="$1" SILOAI_RUNTIME="$e2e_bin/podman" E2E_DISTRO="$2" bash "$REPO/../../bootstrap.sh" --no-wrappers \
    --agent-version claude=2.1.329 --agent-version codex=0.171.0 --agent-version agy=1.5.18 "${@:3}" >"$bs/out" 2>&1; }
bs_get() { SILOAI_CONFIG="$1" bash -c '. "$1/lib/common.sh"; siloai_config_get defaults "$2"' _ "$REPO" "$2"; }
bs_boot "$bs/fresh.toml" fedora --distro fedora; rc=$?
assert_eq       "bootstrap distro: a base-only --distro fedora exits 0" "0" "$rc"
assert_contains "bootstrap distro: builds fedora" "$(cat "$e2e/calls")" "/Containerfile --build-arg DISTRO=fedora "
assert_eq       "bootstrap distro: a base-only --distro is written to the seeded config" "fedora" "$(bs_get "$bs/fresh.toml" distro)"
printf '# mine\n[defaults] # local settings\ndistro = "tumbleweed"\n\n[agent.claude]\ndistro = "fedora"\n' > "$bs/comment.toml"
bs_boot "$bs/comment.toml" debian --distro debian; rc=$?
assert_eq       "bootstrap distro: a [defaults] header with a comment: exits 0" "0" "$rc"
assert_eq       "bootstrap distro: that header's value is replaced" "debian" "$(bs_get "$bs/comment.toml" distro)"
assert_eq       "bootstrap distro: no second [defaults] section" "1" "$(grep -c '^\[defaults' "$bs/comment.toml")"
assert_contains "bootstrap distro: another section's key is left alone" "$(cat "$bs/comment.toml")" $'[agent.claude]\ndistro = "fedora"'
printf '[defaults]  # local\nlayer = "base"\n' > "$bs/dots/config.toml"; chmod 600 "$bs/dots/config.toml"
ln -sfn ../../../dots/config.toml "$bs/host/.config/siloai/config.toml"
bs_boot "$bs/host/.config/siloai/config.toml" fedora --distro fedora; rc=$?
assert_eq       "bootstrap distro: through a symlinked config: exits 0" "0" "$rc"
assert          "bootstrap distro: the config stays a symlink" test -L "$bs/host/.config/siloai/config.toml"
assert_eq       "bootstrap distro: its target gets the value" "fedora" "$(bs_get "$bs/dots/config.toml" distro)"
assert_eq       "bootstrap distro: the value sits in the existing [defaults] section" "1" "$(grep -c '^\[defaults' "$bs/dots/config.toml")"
assert_eq       "bootstrap distro: the target keeps its mode" "600" "$(stat -c %a "$bs/dots/config.toml")"
printf '[defaults]\nlayer = "base"\n' > "$bs/implicit.toml"
bs_boot "$bs/implicit.toml" debian; rc=$?
assert_eq       "bootstrap distro: without --distro nothing is written" "0:" "$rc:$(bs_get "$bs/implicit.toml" distro)"
bs_boot "$bs/fedora.toml" fedora --distro fedora; rc=$?
assert_eq       "fedora init: base-only bootstrap exits 0" "0" "$rc"
for fi_layer in base custom org; do
  fi_tree="$bs/fedora-$fi_layer"; mkdir -p "$fi_tree/repo"; git -C "$fi_tree/repo" init -q
  printf '[defaults]\ndistro = "%s"\nlayer = "%s"\norg = "acme"\n' "$(bs_get "$bs/fedora.toml" distro)" "$fi_layer" \
    > "$bs/fedora-$fi_layer.toml"
  fi_env() { env -u SILOAI_DATA_PROFILE -u SILOAI_DISTRO -u SILOAI_LAYER -u SILOAI_ORG -u GIT_CONFIG_GLOBAL \
    HOME="$bs/host" SILOAI_CONFIG="$bs/fedora-$fi_layer.toml" SILOAI_RUNTIME="$e2e_bin/podman" "$@"; }
  (cd "$fi_tree/repo" && fi_env "$REPO/silo" init >/dev/null 2>&1); rc=$?
  assert_eq       "fedora init ($fi_layer): silo init exits 0" "0" "$rc"
  assert_contains "fedora init ($fi_layer): silo.yaml targets fedora" "$(cat "$fi_tree/.silo/silo.yaml" 2>/dev/null)" $'\ndistro: fedora '
  out="$(cd "$fi_tree/repo" && fi_env "$REPO/silo" build --context-only 2>&1)"; rc=$?
  assert_eq       "fedora init ($fi_layer): silo build --context-only exits 0" "0" "$rc"
  fi_info="$(cat "$fi_tree/.silo/build/build-info.json" 2>/dev/null)"
  assert_contains "fedora init ($fi_layer): the build context selects fedora" "$fi_info" '"distro": "fedora"'
  assert_absent   "fedora init ($fi_layer): no Debian image is named" "$fi_info" "debian"
done
