#!/usr/bin/env bash
# What a change must pass before it lands: kiln builds, and keeps its promises end to end.
set -euo pipefail
cd "$(dirname "$0")/.."
# A newer blood on the machine refuses an older pin unless the version is named.
pin="$(awk -F'"' '/^ *toolchain:/ { print $2; exit }' package.blood)"
export BLOOD_TOOLCHAIN="${BLOOD_TOOLCHAIN:-${pin:?gate: package.blood pins no toolchain}}"
folder="${KILN_GATE_FOLDER:-kiln-gate}"        # in the home folder of the machine that runs the last test
blood check
blood test
if [ "$(uname)" = Linux ] && [ -z "${KILN_GATE_HOST:-}" ]; then
  images="$HOME/$folder/images"
  [ -d "$images" ] || { echo "gate: run image/build.sh $images first" >&2; exit 1; }
  mkdir -p "$HOME/$folder/tmp"
  KILN=local CARGO_TARGET_DIR="$HOME/$folder/net-target" nice -n 19 cargo test --manifest-path net/Cargo.toml --locked
  scripts/kiln-net-notices.py --check
  install -m 0755 "$HOME/$folder/net-target/debug/kiln-net" "$HOME/$folder/kiln-net.tmp"
  mv -f "$HOME/$folder/kiln-net.tmp" "$HOME/$folder/kiln-net"
  nice -n 19 blood build -o "$HOME/$folder/kiln"
  KILN_TEST_TMP="$HOME/$folder/tmp" nice -n 19 tests/end-to-end.sh "$HOME/$folder/kiln" "$images"
else
  : "${KILN_GATE_HOST:?gate: the end-to-end test needs Linux. Set KILN_GATE_HOST to a machine with a build image}"
  # The commit that lands, and nothing beside it.
  git archive HEAD | ssh "$KILN_GATE_HOST" "bash -c 'rm -rf $folder/gate && mkdir -p $folder/gate && tar -x -C $folder/gate'"
  ssh "$KILN_GATE_HOST" "env KILN_GATE_FOLDER=$folder $folder/gate/scripts/gate.sh"
fi
