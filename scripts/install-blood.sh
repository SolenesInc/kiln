#!/usr/bin/env bash
# Download, SHA-256 verify, and extract the pinned Blood toolchain matching package.blood.
# Usage: scripts/install-blood.sh <install-dir> [package.blood]
set -euo pipefail
export LC_ALL=C

die() { printf 'install-blood.sh: %s\n' "$*" >&2; exit 1; }

[ $# -ge 1 ] || die "usage: scripts/install-blood.sh <install-dir> [package.blood]"
dest="$1"
pkg="${2:-$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)/package.blood}"
[ -f "$pkg" ] || die "missing $pkg"

# Pinned Blood toolchain checksums from https://github.com/anomalyco/blood/releases/download/v0.0.26/SHA256SUMS.txt
PINNED_BLOOD_VERSION="0.0.26"
SHA_LINUX_X86_64="48d8559540831112ae35d5699db990eec5176566eee8e3ac29505fd34e62c1e6"
SHA_MACOS_ARM64="d057a989731a975d68da322a5cee546b72dff5a0553ae9a7df0bf3cdbe2bf028"

pkg_toolchain="$(awk '
  /^[[:space:]]*toolchain:[[:space:]]*"[^"]*"[[:space:]]*$/ {
    line = $0
    sub(/^[[:space:]]*toolchain:[[:space:]]*"/, "", line)
    sub(/"[[:space:]]*$/, "", line)
    print line
    count++
  }
  END { if (count != 1) exit 2 }
' "$pkg")" || die "expected exactly one toolchain field in $pkg"

[ "$pkg_toolchain" = "$PINNED_BLOOD_VERSION" ] || die "package.blood pins Blood $pkg_toolchain, but install-blood.sh pins $PINNED_BLOOD_VERSION; update pinned SHA-256 values"

case "$(uname -s)/$(uname -m)" in
  Linux/x86_64)
    target="linux-x86_64"
    want_sha="$SHA_LINUX_X86_64"
    ;;
  Darwin/arm64)
    target="macos-arm64"
    want_sha="$SHA_MACOS_ARM64"
    ;;
  *)
    die "unsupported host platform: $(uname -s)/$(uname -m)"
    ;;
esac

archive="blood-${PINNED_BLOOD_VERSION}-${target}.tar.gz"
url="https://github.com/anomalyco/blood/releases/download/v${PINNED_BLOOD_VERSION}/${archive}"

work="$(mktemp -d "${TMPDIR:-/tmp}/install-blood.XXXXXX")"
trap 'rm -rf "$work"' EXIT

curl --proto '=https' --tlsv1.2 -fsSL --retry 3 --retry-delay 2 "$url" -o "$work/$archive"

if command -v sha256sum >/dev/null 2>&1; then
  got_sha="$(sha256sum "$work/$archive" | awk '{print tolower($1)}')"
elif command -v shasum >/dev/null 2>&1; then
  got_sha="$(shasum -a 256 "$work/$archive" | awk '{print tolower($1)}')"
else
  die "neither sha256sum nor shasum is available"
fi

[ "$got_sha" = "$want_sha" ] || die "SHA-256 mismatch for $archive: expected $want_sha, got $got_sha"

mkdir -p "$dest"
tar -xzf "$work/$archive" -C "$dest"

[ -x "$dest/blood" ] || die "extracted Blood archive missing executable $dest/blood"
[ -s "$dest/std-store/sysroot.k2" ] || die "extracted Blood archive missing $dest/std-store/sysroot.k2"

ver_line="$("$dest/blood" --version | head -n 1)"
case "$ver_line" in
  "blood $PINNED_BLOOD_VERSION"|*"blood $PINNED_BLOOD_VERSION "*) ;;
  *) die "extracted blood reported '$ver_line', expected Blood $PINNED_BLOOD_VERSION" ;;
esac

printf '%s\n' "$ver_line"
