#!/bin/sh
# Installs the latest kiln release, or updates it, under ~/.local/share/kiln:
#
#   curl -fsSL https://github.com/SolenesInc/kiln/releases/latest/download/install.sh | sh
#
# KILN_DOWNLOAD_URL names another folder that holds the release archives and their SHA256SUMS.
set -eu

fail() { echo "install.sh: $*" >&2; exit 1; }

# Everything runs from this function, called on the last line, so a download that breaks off runs nothing.
main() {
  from="${KILN_DOWNLOAD_URL:-https://github.com/SolenesInc/kiln/releases/latest/download}"
  case "$(uname -s)/$(uname -m)" in
    Linux/x86_64) archive=kiln-linux-x86_64.tar.gz; needs="glibc 2.38 or newer" ;;
    Darwin/arm64) archive=kiln-macos-arm64.tar.gz; needs="macOS 15 or newer" ;;
    *) fail "kiln runs on x86-64 Linux and on Apple silicon Macs, not on $(uname -s) $(uname -m)" ;;
  esac
  for tool in curl tar; do
    command -v "$tool" >/dev/null || fail "$tool is missing"
  done

  work="$(mktemp -d)"
  trap 'rm -rf "$work"' EXIT
  trap 'exit 1' HUP INT TERM

  echo "Downloading $archive"
  curl -fsSL "$from/$archive" -o "$work/$archive" || fail "could not download $from/$archive"
  curl -fsSL "$from/SHA256SUMS" -o "$work/SHA256SUMS" || fail "could not download $from/SHA256SUMS"

  # The archive is checked before anything in it runs. kiln update then checks it again, with its contents.
  want="$(awk -v name="$archive" '$2 == name { print $1 }' "$work/SHA256SUMS")"
  if command -v sha256sum >/dev/null; then
    got="$(sha256sum "$work/$archive")"
  else
    got="$(shasum -a 256 "$work/$archive")"
  fi
  [ -n "$want" ] && [ "${got%% *}" = "$want" ] || fail "$archive does not match its checksum. Nothing was installed"

  mkdir "$work/unpacked"
  tar -xzf "$work/$archive" -C "$work/unpacked"
  "$work/unpacked/bin/kiln" --version >/dev/null || fail "kiln does not start on this computer. It needs $needs"
  "$work/unpacked/bin/kiln" update --from "file://$work/$archive"
}

main
