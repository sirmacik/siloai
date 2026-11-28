#!/bin/sh
# org/install.sh <org> <distro> <context dir> — the organisation layer's install step, run by org/Containerfile
# as root. Trusts the context's ca/*.crt and installs the packages of packages.txt (one validated name per
# line, written by org/build.sh). SILOAI_ORG_ROOT prefixes every system path (offline tests only).
# WARN: every step is a separate command under `set -eu`, never the left side of && or ||, so a failing
# package manager or trust-store update ends the build before the image can be labelled and promoted.
set -eu
org="$1"; distro="$2"; ctx="$3"; root="${SILOAI_ORG_ROOT:-}"
# WARN: the bundles are lib/10-os.sh's, which is not in this build context; test/48-org-layer.sh keeps them
# identical. Fedora 45 dropped the legacy /etc/pki/tls/certs/ca-bundle.crt, so it is only a fallback.
case "$distro" in
  debian)     anchors="$root/usr/local/share/ca-certificates"; bundles="/etc/ssl/certs/ca-certificates.crt" ;;
  fedora)     anchors="$root/etc/pki/ca-trust/source/anchors"
              bundles="/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem /etc/pki/tls/certs/ca-bundle.crt" ;;
  tumbleweed) anchors="$root/etc/pki/trust/anchors"; bundles="/etc/ssl/ca-bundle.pem" ;;
  *) echo "org layer: unknown distro $distro" >&2; exit 1 ;;
esac
n=0
for c in "$ctx"/ca/*.crt; do
  if [ ! -f "$c" ]; then continue; fi
  n=$((n + 1))
  install -D -m 0644 "$c" "$anchors/org-$org-$n.crt"
done
# WHY: system trust is what curl, git and pip read via SSL_CERT_FILE; Node needs NODE_EXTRA_CA_CERTS
# because it ships its own CA list. Without organisation roots that file is the system bundle, so Node never
# warns about a missing extra-certs file.
if [ "$n" -gt 0 ]; then
  case "$distro" in
    debian|tumbleweed) update-ca-certificates ;;
    fedora) update-ca-trust extract ;;
  esac
  cat "$ctx"/ca/*.crt > "$root/etc/siloai-org-ca.pem"
else
  for b in $bundles; do
    if [ -s "$root$b" ]; then cp "$root$b" "$root/etc/siloai-org-ca.pem"; break; fi
  done
fi
# WARN: org/Containerfile sets NODE_EXTRA_CA_CERTS to this file unconditionally; never build without it.
if [ ! -s "$root/etc/siloai-org-ca.pem" ]; then
  echo "org layer: no CA bundle for $distro (looked for:$(printf ' %s' $bundles))" >&2
  exit 1
fi
pk="$ctx/packages.txt"
if [ -s "$pk" ]; then
  # WARN: org/build.sh wrote one validated package name per line; nothing else may reach the package manager.
  set -f
  # shellcheck disable=SC2046
  set -- $(cat "$pk")
  set +f
  case "$distro" in
    debian)
      apt-get update
      apt-get install -y --no-install-recommends "$@"
      rm -rf "$root/var/lib/apt/lists/"*
      ;;
    fedora)
      dnf -y install "$@"
      dnf clean all
      ;;
    tumbleweed)
      zypper --non-interactive install --no-recommends "$@"
      zypper clean --all
      ;;
  esac
  echo "org layer $org: installed $# package(s): $*"
fi
echo "org layer $org: $n CA file(s)"
