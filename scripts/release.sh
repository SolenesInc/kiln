#!/usr/bin/env bash
# Assemble, verify, and aggregate native kiln release archives from pinned inputs.
#
# Subcommands:
#   validate-tag     --tag vX.Y.Z [--package package.blood]
#   package          --os <linux|macos> --arch <x86_64|arm64> --out <dir>
#                    [--tag vX.Y.Z] [--source <dir>] [--blood <bin>] [--cc <clang>] [--skip-tests]
#                    [--sign-identity <Developer ID>] [--sign-keychain <keychain>]
#   verify-archive   --archive <tar.gz> --os <linux|macos> --arch <x86_64|arm64> --version <X.Y.Z>
#                    [--checksum-file <file>] [--repo-root <dir>] [--expected-image-id <id>]
#                    [--execute] [--require-developer-id]
#   check-cpu-floor  <linux binary> <GNU ld map>
#   notarize-archive --archive <tar.gz> --notary-key <p8> --notary-key-id <id> --notary-issuer <uuid>
#                    [--checksum-file <file>] [--info-file <file>]
#   aggregate        --dir <artifacts-dir> --version <X.Y.Z> --out <dir>
#                    [--repo-root <dir>] [--expected-image-id <id>]
set -euo pipefail
export LC_ALL=C
export COPYFILE_DISABLE=1

prog="release.sh"
_CLEANUP_DIRS=()
cleanup_all() {
  local d
  if [ "${#_CLEANUP_DIRS[@]}" -gt 0 ]; then
    for d in "${_CLEANUP_DIRS[@]}"; do
      [ -n "$d" ] && rm -rf "$d"
    done
  fi
}
trap cleanup_all EXIT

mktemp_dir() {
  local varname="$1" prefix="$2" d
  d="$(mktemp -d "${TMPDIR:-/tmp}/${prefix}.XXXXXX")"
  _CLEANUP_DIRS+=("$d")
  eval "$varname=\$d"
}

die() { printf '%s: %s\n' "$prog" "$*" >&2; exit 1; }
need_cmd() { command -v "$1" >/dev/null 2>&1 || die "missing required command: $1"; }

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print tolower($1)}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print tolower($1)}'
  else
    die "neither sha256sum nor shasum is available"
  fi
}

is_stable_version() {
  local v="$1"
  [[ "$v" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]
}

read_package_field() {
  local pkg="$1" field="$2"
  [ -f "$pkg" ] || die "missing $pkg"
  awk -v field="$field" '
    $0 ~ "^[[:space:]]*" field ":[[:space:]]*\"[^\"]*\"[[:space:]]*$" {
      line = $0
      sub("^[[:space:]]*" field ":[[:space:]]*\"", "", line)
      sub("\"[[:space:]]*$", "", line)
      print line
      count++
    }
    END { if (count != 1) exit 2 }
  ' "$pkg" || die "expected exactly one $field field in $pkg"
}

validate_target() {
  local os="$1" arch="$2"
  case "$os/$arch" in
    linux/x86_64|macos/arm64) ;;
    *) die "unsupported target '$os/$arch' (supported: linux/x86_64, macos/arm64)" ;;
  esac
}

detect_host_target() {
  local s m
  s="$(uname -s)"
  m="$(uname -m)"
  case "$s/$m" in
    Linux/x86_64) printf 'linux x86_64\n' ;;
    Darwin/arm64) printf 'macos arm64\n' ;;
    *) die "unsupported native host: $s/$m" ;;
  esac
}

compute_image_id() {
  local img_dir="$1"
  [ -d "$img_dir" ] || die "missing image directory: $img_dir"
  local sha_cmd="sha256sum"
  if ! command -v sha256sum >/dev/null 2>&1; then
    need_cmd shasum
    sha_cmd="shasum -a 256"
  fi
  (
    cd "$img_dir"
    # Match image/build.sh exactly: sha256sum build.sh ubuntu-24.04.lock bin/* | sha256sum | cut -c1-16
    # On macOS (aggregate verification), shasum -a 256 outputs identical "<64hex>  <path>\n" lines.
    $sha_cmd build.sh ubuntu-24.04.lock bin/* | $sha_cmd | cut -c1-16
  )
}

check_compiler() {
  local cc="$1" os="$2"
  need_cmd "$cc"
  local ver_out
  ver_out="$("$cc" --version 2>&1 | sed -n '1,2p')" || die "failed to query compiler version: $cc"
  # Match Blood's clang_version_warning (compiler/drive_core/toolchain/link_toolchain.blood):
  # upstream (non-Apple) Clang 23.1.0..=23.1.6 has a known -O2/-O3 loop-vectorization miscompile
  # fixed in 23.1.7 (23.1.8 verified clean).
  if ! printf '%s\n' "$ver_out" | grep -qi 'Apple clang'; then
    if printf '%s\n' "$ver_out" | grep -Eq 'clang version 23\.1\.[0-6]([^0-9]|$)'; then
      die "refusing upstream Clang 23.1.0..=23.1.6 ($cc): known loop-vectorization miscompile at -O2/-O3; use Clang 23.1.8+ or another Clang 16+ driver"
    fi
  fi
  if [ "$os" = "linux" ]; then
    local major
    major="$(printf '%s\n' "$ver_out" | sed -n 's/.*clang version \([0-9][0-9]*\)\..*/\1/p' | head -n 1)"
    if [ -z "$major" ] || [ "$major" -lt 16 ]; then
      die "Linux release builds require Clang 16+ (got: $ver_out)"
    fi
  else
    if ! printf '%s\n' "$ver_out" | grep -qi 'clang'; then
      die "macOS release builds require Clang (got: $ver_out)"
    fi
  fi
}

cmd_validate_tag() {
  local tag="" pkg="package.blood"
  while [ $# -gt 0 ]; do
    case "$1" in
      --tag) tag="${2:-}"; shift 2 ;;
      --package) pkg="${2:-}"; shift 2 ;;
      *) die "validate-tag: unknown argument '$1'" ;;
    esac
  done
  [ -n "$tag" ] || die "validate-tag: --tag is required"
  case "$tag" in
    v*) ;;
    *) die "release tag '$tag' must start with 'v' (expected vMAJOR.MINOR.PATCH)" ;;
  esac
  local tag_ver="${tag#v}"
  is_stable_version "$tag_ver" || die "release tag '$tag' is not a strict stable vMAJOR.MINOR.PATCH tag"
  local pkg_ver
  pkg_ver="$(read_package_field "$pkg" version)"
  is_stable_version "$pkg_ver" || die "package.blood version '$pkg_ver' is not a strict stable MAJOR.MINOR.PATCH"
  [ "$tag_ver" = "$pkg_ver" ] || die "release tag '$tag' does not match package.blood version '$pkg_ver'"
  printf '%s\n' "$pkg_ver"
}

expected_members_spec() {
  local os="$1"
  cat <<'EOF'
LICENSE 0644
THIRD-PARTY-NOTICES.md 0644
bin/cargo 0755
bin/kiln 0755
bin/kiln-net 0755
release.json 0644
EOF
  if [ "$os" = "linux" ]; then
    cat <<'EOF'
image/bin/mac-ar 0755
image/bin/mac-cc 0755
image/bin/mac-cxx 0755
image/bin/mac-link 0755
image/bin/rust-key.gpg 0644
image/bin/rust-objcopy-wrapper 0755
image/bin/rust-toolchain 0755
image/build.sh 0755
image/ubuntu-24.04.lock 0644
EOF
  fi
}

inspect_tar_and_checksum() {
  local archive="$1" os="$2" arch="$3" version="$4" checksum_file="$5"
  need_cmd python3
  local spec
  spec="$(expected_members_spec "$os")"
  python3 - "$archive" "$os" "$arch" "$version" "$checksum_file" "$spec" <<'PY'
import gzip, hashlib, json, os, re, sys, tarfile

archive, want_os, want_arch, want_ver, checksum_file, spec_text = sys.argv[1:7]

if not os.path.isfile(archive) or os.path.islink(archive):
    sys.exit(f"release.sh: missing regular archive file: {archive}")

with open(archive, "rb") as f:
    raw = f.read()
if not raw:
    sys.exit(f"release.sh: archive is empty: {archive}")

actual_sha = hashlib.sha256(raw).hexdigest()
basename = os.path.basename(archive)

if checksum_file:
    if not os.path.isfile(checksum_file) or os.path.islink(checksum_file):
        sys.exit(f"release.sh: missing checksum file: {checksum_file}")
    with open(checksum_file, "r", encoding="utf-8") as f:
        lines = f.read().splitlines()
    if not lines:
        sys.exit(f"release.sh: empty checksum file: {checksum_file}")
    matches = []
    seen_names = set()
    for idx, line in enumerate(lines, 1):
        m = re.fullmatch(r"([0-9a-f]{64})  ([^/\s]+)", line)
        if not m:
            sys.exit(f"release.sh: malformed checksum line {idx} in {checksum_file}: {line!r}")
        digest, name = m.group(1), m.group(2)
        if name in seen_names:
            sys.exit(f"release.sh: duplicate checksum entry for {name} in {checksum_file}")
        seen_names.add(name)
        if name == basename:
            matches.append(digest)
    if len(matches) != 1:
        sys.exit(f"release.sh: expected exactly 1 checksum entry for {basename} in {checksum_file}, found {len(matches)}")
    if matches[0] != actual_sha:
        sys.exit(f"release.sh: checksum mismatch for {basename}: expected {matches[0]}, got {actual_sha}")

expected = {}
for line in spec_text.strip().splitlines():
    path, mode_oct = line.split()
    expected[path] = int(mode_oct, 8)

try:
    tar_bytes = gzip.decompress(raw)
except Exception as e:
    sys.exit(f"release.sh: invalid gzip archive {archive}: {e}")

# Verify clean tar stream with no duplicates, links, PAX xattrs, or unexpected entries.
import io
seen = {}
with tarfile.open(fileobj=io.BytesIO(tar_bytes), mode="r:") as tf:
    if tf.pax_headers:
        sys.exit(f"release.sh: archive {archive} contains global PAX headers: {sorted(tf.pax_headers)}")
    for member in tf.getmembers():
        name = member.name
        if member.pax_headers:
            sys.exit(f"release.sh: archive member {name!r} carries PAX headers: {sorted(member.pax_headers)}")
        if not name or name.startswith("/") or name.startswith("./") or name.endswith("/") or "\\" in name:
            sys.exit(f"release.sh: invalid archive member path: {name!r}")
        parts = name.split("/")
        if any(p in ("", ".", "..") for p in parts) or any(p.startswith("._") for p in parts):
            sys.exit(f"release.sh: forbidden archive member path: {name!r}")
        if not member.isreg():
            sys.exit(f"release.sh: non-regular archive member {name!r} (type={member.type!r})")
        if name in seen:
            sys.exit(f"release.sh: duplicate archive member: {name!r}")
        mode = member.mode & 0o7777
        if name not in expected:
            sys.exit(f"release.sh: unexpected archive member: {name!r}")
        if mode != expected[name]:
            sys.exit(f"release.sh: archive member {name!r} mode {oct(mode)} != expected {oct(expected[name])}")
        seen[name] = member
        if name == "release.json":
            mf = tf.extractfile(member)
            if mf is None:
                sys.exit("release.sh: could not read release.json from archive")
            try:
                manifest = json.loads(mf.read().decode("utf-8"))
            except Exception as e:
                sys.exit(f"release.sh: invalid release.json: {e}")
            if not isinstance(manifest, dict) or set(manifest.keys()) != {"version", "os", "arch"}:
                sys.exit(f"release.sh: release.json keys must be version/os/arch, got {manifest!r}")
            if manifest["version"] != want_ver or manifest["os"] != want_os or manifest["arch"] != want_arch:
                sys.exit(
                    f"release.sh: release.json mismatch: got {manifest!r}, "
                    f"expected version={want_ver!r} os={want_os!r} arch={want_arch!r}"
                )

missing = sorted(set(expected.keys()) - set(seen.keys()))
if missing:
    sys.exit(f"release.sh: missing required archive members: {', '.join(missing)}")

print(actual_sha)
PY
}

verify_macos_codesign() {
  local bin="$1" require_dev_id="${2:-0}"
  local bin_name
  bin_name="$(basename "$bin")"
  need_cmd codesign
  need_cmd python3

  codesign --verify --strict --verbose=2 "$bin"
  local sig_out
  sig_out="$(codesign -dvv "$bin" 2>&1)"
  printf 'Codesign info (%s):\n' "$bin_name"
  printf '%s\n' "$sig_out" | grep -E '^(Identifier|Format|Authority|Timestamp|Signed Time|TeamIdentifier|Runtime Version|CDHash)=|^(CodeDirectory|Signature)([ =]|$)' || true

  python3 - "$sig_out" "$require_dev_id" "$bin_name" <<'PY'
import re, sys

sig_out, req, bin_name = sys.argv[1], sys.argv[2] == "1", sys.argv[3]

signature = ""
team = ""
timestamp = ""
signed_time = ""
authorities = []
cd_flags = []

for line in sig_out.splitlines():
    if line.startswith("Signature="):
        signature = line.split("=", 1)[1].strip()
    elif line.startswith("TeamIdentifier="):
        team = line.split("=", 1)[1].strip()
    elif line.startswith("Timestamp="):
        timestamp = line.split("=", 1)[1].strip()
    elif line.startswith("Signed Time="):
        signed_time = line.split("=", 1)[1].strip()
    elif line.startswith("Authority="):
        authorities.append(line.split("=", 1)[1].strip())
    elif line.startswith("CodeDirectory "):
        m = re.search(r"flags=0x[0-9a-fA-F]+\(([^)]*)\)", line)
        if m:
            cd_flags = [f.strip() for f in m.group(1).split(",") if f.strip()]

leaf_auth = authorities[0] if authorities else ""
dev_id_auth = leaf_auth if leaf_auth.startswith("Developer ID Application: ") else ""
has_apple_chain = (
    "Developer ID Certification Authority" in authorities
    and "Apple Root CA" in authorities
)
is_adhoc = signature == "adhoc" or "adhoc" in cd_flags
has_runtime = "runtime" in cd_flags
has_timestamp = bool(timestamp) and timestamp.lower() != "none"

if req:
    errors = []
    if is_adhoc:
        errors.append("binary is ad-hoc signed; Developer ID Application signature is required")
    if not dev_id_auth:
        got = leaf_auth or signature or "none"
        errors.append(f"leaf authority is not 'Developer ID Application:' (got: {got})")
    elif not has_apple_chain:
        errors.append(f"missing Apple Developer ID certificate chain (authorities={authorities})")
    if team in ("", "not set"):
        errors.append("missing TeamIdentifier")
    if not has_runtime:
        errors.append(f"missing hardened runtime flag in CodeDirectory (flags={','.join(cd_flags) or 'none'})")
    if not has_timestamp:
        if signed_time:
            errors.append(f"missing secure Timestamp (found only Signed Time={signed_time}; sign with --timestamp)")
        else:
            errors.append("missing secure Timestamp (sign with --timestamp)")
    if errors:
        sys.exit("release.sh: macOS Developer ID signature check failed: " + "; ".join(errors))
    print(f"Signing mode: Developer ID ({dev_id_auth}, team={team}, flags={','.join(cd_flags)}, timestamp={timestamp})")
else:
    if dev_id_auth and has_apple_chain and not is_adhoc and team not in ("", "not set") and has_runtime and has_timestamp:
        print(f"Signing mode: Developer ID ({dev_id_auth}, team={team}, flags={','.join(cd_flags)}, timestamp={timestamp})")
    elif is_adhoc:
        print("Signing mode: ad-hoc (not signed with Developer ID; not notarized)")
    else:
        auth = leaf_auth or signature or "unknown"
        print(
            f"Signing mode: non-release ({auth}, team={team or 'none'}, "
            f"flags={','.join(cd_flags) or 'none'}, timestamp={timestamp or 'none'})"
        )
PY
}

# kiln must start on any x86-64 processor. AWS-LC carries AVX and BMI code that it uses only after it asks the processor,
# so such an instruction is fine inside AWS-LC's archives and nowhere else. The linker's map says what came from them.
# A map that this cannot read names no archive, and then every such instruction counts.
cmd_check_cpu_floor() {
  [ $# -eq 2 ] || die "usage: $prog check-cpu-floor <linux binary> <GNU ld map>"
  need_cmd objdump
  need_cmd python3
  python3 - "$1" "$2" <<'PY' || die "Linux binary is not baseline x86-64"
import bisect, re, subprocess, sys

binary, map_path = sys.argv[1:]
placed = re.compile(r"\s0x([0-9a-f]+)\s+0x([0-9a-f]+)\s+(?:.*/)?libanomaly_awslc_(?:crypto|ssl)\.a\(")
beyond_baseline = re.compile(r"v[a-z0-9]+|andn|bextr|blsi|blsmsk|blsr|bzhi|mulx|pdep|pext|rorx|sarx|shlx|shrx")

ranges = []
for line in open(map_path, encoding="utf-8", errors="replace"):
    m = placed.search(line)
    if m and int(m[1], 16) and int(m[2], 16):
        ranges.append((int(m[1], 16), int(m[1], 16) + int(m[2], 16)))
ranges.sort()
starts = [r[0] for r in ranges]

inside, outside = 0, []
with subprocess.Popen(["objdump", "-d", "--no-show-raw-insn", binary], stdout=subprocess.PIPE, text=True) as dump:
    for line in dump.stdout:
        address, tab, code = line.partition(":\t")
        words = [w for w in code.split() if not w.startswith("{")]  # objdump may print an encoding hint first
        if not tab or not words or not beyond_baseline.fullmatch(words[0]):
            continue
        at = int(address, 16)
        i = bisect.bisect_right(starts, at) - 1
        if i >= 0 and at < ranges[i][1]:
            inside += 1
        else:
            outside.append(line.strip())
if dump.returncode:
    sys.exit(f"objdump failed on {binary}")
if outside:
    print("\n".join(outside[:5]), file=sys.stderr)
    sys.exit(f"{len(outside)} AVX/BMI instructions outside AWS-LC (expected none)")
print(f"CPU ISA floor: x86-64 baseline (0 AVX/BMI instructions outside AWS-LC; {inside} inside, used after a CPUID check)")
PY
}

inspect_binary_floor() {
  local bin="$1" os="$2" arch="$3" require_dev_id="${4:-0}" kind="${5:-kiln}"
  printf '== Binary inspection (%s, %s/%s) ==\n' "$kind" "$os" "$arch"
  file "$bin"
  if [ "$os" = "linux" ]; then
    need_cmd readelf
    local machine
    machine="$(readelf -h "$bin" | awk -F: '/Machine:/ {gsub(/^[[:space:]]+/, "", $2); print $2}')"
    [ "$machine" = "Advanced Micro Devices X86-64" ] || die "unexpected ELF machine on $kind: '$machine'"
    printf 'ELF Machine: %s\n' "$machine"

    local dyn
    dyn="$(readelf -d "$bin")"
    if printf '%s\n' "$dyn" | grep -q '(RELR)'; then
      die "Linux $kind binary contains DT_RELR packed relative relocations (raises glibc floor unnecessarily)"
    fi
    printf 'DT_RELR: absent\n'

    local needed
    needed="$(printf '%s\n' "$dyn" | sed -n 's/.*Shared library: \[\(.*\)\]/\1/p' | sort)"
    printf 'Dynamic libraries:\n%s\n' "$needed"
    while IFS= read -r lib; do
      [ -n "$lib" ] || continue
      if [ "$kind" = "kiln-net" ]; then
        case "$lib" in
          libc.so.6|libm.so.6|libgcc_s.so.1|ld-linux-x86-64.so.2) ;;
          *) die "unexpected dynamic library dependency on Linux kiln-net binary: $lib" ;;
        esac
      else
        case "$lib" in
          libc.so.6|libm.so.6) ;;
          *) die "unexpected dynamic library dependency on Linux binary: $lib" ;;
        esac
      fi
    done <<< "$needed"

    local glibc_vers max_glibc
    glibc_vers="$(readelf --dyn-syms -W "$bin" | sed -n 's/.*@\(GLIBC_[0-9][0-9.]*\).*/\1/p' | sort -Vu)"
    max_glibc="$(printf '%s\n' "$glibc_vers" | tail -n 1)"
    printf 'Minimum glibc floor: %s\n' "${max_glibc:-unknown}"
    if [ -n "$max_glibc" ]; then
      local newest
      newest="$(printf '%s\nGLIBC_2.38\n' "$max_glibc" | sort -V | tail -n 1)"
      if [ "$newest" != "GLIBC_2.38" ]; then
        die "Linux $kind binary requires $max_glibc (exceeds maximum supported floor GLIBC_2.38)"
      fi
    fi

    local abi
    abi="$(readelf -n "$bin" | awk '/OS: Linux/ {print; exit}')"
    printf 'ELF ABI note: %s\n' "${abi:-none}"

    if [ "$kind" = "kiln" ]; then
      printf 'CPU ISA floor: not checked here (package checks it with the linker map)\n'
    else
      printf 'CPU ISA floor: x86-64 baseline (Rust target-cpu=x86-64; runtime CPUID dispatch in crypto/SIMD crates)\n'
    fi
  else
    need_cmd lipo
    need_cmd otool
    need_cmd codesign
    local archs
    archs="$(lipo -archs "$bin")"
    [ "$archs" = "arm64" ] || die "unexpected Mach-O architectures on $kind: '$archs' (expected 'arm64')"
    printf 'Mach-O arch: %s\n' "$archs"

    local libs
    libs="$(otool -L "$bin" | tail -n +2 | awk '{print $1}')"
    printf 'Dynamic libraries:\n%s\n' "$libs"
    while IFS= read -r lib; do
      [ -n "$lib" ] || continue
      if [ "$kind" = "kiln-net" ]; then
        case "$lib" in
          /usr/lib/*|/System/Library/Frameworks/*) ;;
          *) die "unexpected dynamic library dependency on macOS kiln-net binary: $lib" ;;
        esac
      else
        case "$lib" in
          /usr/lib/libSystem.B.dylib) ;;
          *) die "unexpected dynamic library dependency on macOS binary: $lib" ;;
        esac
      fi
    done <<< "$libs"

    printf 'Mach-O build version:\n'
    otool -l "$bin" | awk '
      /cmd LC_BUILD_VERSION/ { show=1 }
      show { print }
      show && /ntools/ { show=0 }
    '

    verify_macos_codesign "$bin" "$require_dev_id"
  fi
}

cmd_verify_archive() {
  local archive="" os="" arch="" version="" checksum_file="" repo_root="" expected_image_id="" execute=0 require_dev_id=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --archive) archive="${2:-}"; shift 2 ;;
      --os) os="${2:-}"; shift 2 ;;
      --arch) arch="${2:-}"; shift 2 ;;
      --version) version="${2:-}"; shift 2 ;;
      --checksum-file) checksum_file="${2:-}"; shift 2 ;;
      --repo-root) repo_root="${2:-}"; shift 2 ;;
      --expected-image-id) expected_image_id="${2:-}"; shift 2 ;;
      --execute) execute=1; shift ;;
      --require-developer-id) require_dev_id=1; shift ;;
      *) die "verify-archive: unknown argument '$1'" ;;
    esac
  done
  [ -n "$archive" ] || die "verify-archive: --archive is required"
  [ -n "$os" ] && [ -n "$arch" ] || die "verify-archive: --os and --arch are required"
  validate_target "$os" "$arch"
  is_stable_version "$version" || die "verify-archive: invalid version '$version'"
  if [ "$require_dev_id" = 1 ]; then
    [ "$os" = "macos" ] || die "verify-archive: --require-developer-id is only valid for --os macos"
    [ "$execute" = 1 ] || die "verify-archive: --require-developer-id requires --execute on macOS"
  fi

  local actual_sha
  actual_sha="$(inspect_tar_and_checksum "$archive" "$os" "$arch" "$version" "$checksum_file")"

  local work
  mktemp_dir work kiln-verify

  mkdir -p "$work/extract"
  tar -xzf "$archive" -C "$work/extract"

  # Confirm extracted regular files and executable bits match the contract.
  local path mode
  while read -r path mode; do
    [ -n "$path" ] || continue
    local full="$work/extract/$path"
    [ -f "$full" ] && [ ! -L "$full" ] || die "extracted member missing or symlink: $path"
    if [ "$mode" = "0755" ]; then
      [ -x "$full" ] || die "extracted member is not executable: $path"
    else
      [ ! -x "$full" ] || die "extracted non-executable member has +x bit: $path"
    fi
  done <<< "$(expected_members_spec "$os")"

  grep -q 'MIT License' "$work/extract/LICENSE" || die "extracted LICENSE missing MIT License header"
  grep -q 'Copyright (c) 2026 Victor Arias' "$work/extract/LICENSE" || die "extracted LICENSE missing copyright holder"
  [ -s "$work/extract/THIRD-PARTY-NOTICES.md" ] || die "extracted THIRD-PARTY-NOTICES.md is empty"
  [ -s "$work/extract/bin/kiln-net" ] || die "extracted bin/kiln-net is empty"

  if [ -n "$repo_root" ]; then
    cmp -s "$work/extract/LICENSE" "$repo_root/LICENSE" || die "extracted LICENSE differs from repository LICENSE"
    cmp -s "$work/extract/THIRD-PARTY-NOTICES.md" "$repo_root/THIRD-PARTY-NOTICES.md" || die "extracted THIRD-PARTY-NOTICES.md differs from repository THIRD-PARTY-NOTICES.md"
  fi

  local extracted_image_id=""
  if [ "$os" = "linux" ]; then
    extracted_image_id="ubuntu-24.04-$(compute_image_id "$work/extract/image")"
    if [ -n "$repo_root" ]; then
      local repo_image_id="ubuntu-24.04-$(compute_image_id "$repo_root/image")"
      [ "$extracted_image_id" = "$repo_image_id" ] || die "packaged image ID '$extracted_image_id' != repo '$repo_image_id'"
    fi
    if [ -n "$expected_image_id" ]; then
      [ "$extracted_image_id" = "$expected_image_id" ] || die "packaged image ID '$extracted_image_id' != expected '$expected_image_id'"
    fi
  fi

  if [ "$execute" = 1 ]; then
    local host_os host_arch
    read -r host_os host_arch <<< "$(detect_host_target)"
    [ "$host_os" = "$os" ] && [ "$host_arch" = "$arch" ] || die "--execute target $os/$arch does not match native host $host_os/$host_arch"

    inspect_binary_floor "$work/extract/bin/kiln" "$os" "$arch" "$require_dev_id" kiln
    inspect_binary_floor "$work/extract/bin/kiln-net" "$os" "$arch" "$require_dev_id" kiln-net

    # Offline --version check in a clean nonexistent KILN_HOME.
    local clean_home="$work/clean-home"
    local got_ver
    got_ver="$(KILN_HOME="$clean_home" "$work/extract/bin/kiln" --version)"
    [ "$got_ver" = "kiln $version" ] || die "kiln --version printed '$got_ver', expected 'kiln $version'"
    [ ! -e "$clean_home" ] || die "kiln --version unexpectedly created KILN_HOME"
    printf 'Offline launch: %s (clean KILN_HOME untouched)\n' "$got_ver"

    # Offline helper check in the same clean environment.
    KILN_HOME="$clean_home" "$work/extract/bin/kiln-net" --help >/dev/null
    local helper_pub
    helper_pub="$(KILN_HOME="$clean_home" "$work/extract/bin/kiln-net" key "$work/helper-test.key")"
    [[ "$helper_pub" =~ ^[0-9a-f]{64}$ ]] || die "kiln-net key printed unexpected public key: '$helper_pub'"
    [ ! -e "$clean_home" ] || die "kiln-net unexpectedly created KILN_HOME"
    printf 'Offline helper launch: kiln-net key ok (clean KILN_HOME untouched)\n'

    # Verify bin/cargo wrapper passthrough, KILN=local handling, and sibling bin/kiln dispatch.
    mkdir -p "$work/stub-bin" "$work/plain-dir" "$work/kiln-dir"
    cat > "$work/stub-bin/cargo" <<'STUB'
#!/bin/sh
printf 'STUB_CARGO:%s\n' "$*"
STUB
    chmod 0755 "$work/stub-bin/cargo"
    printf 'image = "ubuntu-24.04"\n' > "$work/kiln-dir/kiln.toml"

    local test_path="$work/extract/bin:$work/stub-bin:/usr/bin:/bin"
    local pass_out
    pass_out="$(cd "$work/plain-dir" && PATH="$test_path" KILN= CARGO_TERM_COLOR=never cargo --version)"
    [ "$pass_out" = "STUB_CARGO:--version" ] || die "wrapper passthrough failed: got '$pass_out'"

    local local_out local_err
    local_out="$(cd "$work/kiln-dir" && PATH="$test_path" KILN=local CARGO_TERM_COLOR=never cargo build 2>"$work/local.err")"
    local_err="$(cat "$work/local.err")"
    [ "$local_out" = "STUB_CARGO:build" ] || die "wrapper KILN=local exec failed: got '$local_out'"
    printf '%s\n' "$local_err" | grep -q 'Kiln Building locally\. KILN=local is set\. Result is not cached\.' || die "wrapper KILN=local notice missing: $local_err"

    local fallback_out fallback_err
    fallback_out="$(cd "$work/kiln-dir" && PATH="$test_path" KILN= CARGO_TERM_COLOR=never KILN_HOME="$work/no-server-home" KILN_SERVER= cargo check 2>"$work/fallback.err")"
    fallback_err="$(cat "$work/fallback.err")"
    [ "$fallback_out" = "STUB_CARGO:check" ] || die "wrapper sibling bin/kiln dispatch failed: got '$fallback_out'"
    printf '%s\n' "$fallback_err" | grep -q 'This machine has not joined a kiln server' || die "wrapper sibling kiln fallback notice missing: $fallback_err"
    printf 'Wrapper checks: passthrough, KILN=local, and sibling bin/kiln dispatch ok\n'

    # Verify Linux packaged image recipe discovery.
    if [ "$os" = "linux" ]; then
      mkdir -p "$work/mock-images/$extracted_image_id"
      local got_img
      got_img="$("$work/extract/image/build.sh" "$work/mock-images")"
      [ "$got_img" = "$work/mock-images/$extracted_image_id" ] || die "packaged image/build.sh printed '$got_img', expected '$work/mock-images/$extracted_image_id'"
      printf 'Linux image recipe: %s (matches packaged build.sh)\n' "$extracted_image_id"
    fi
  fi

  printf 'verify-archive ok: %s (%s/%s, v%s, sha256=%s%s)\n' \
    "$(basename "$archive")" "$os" "$arch" "$version" "$actual_sha" \
    "${extracted_image_id:+, image=$extracted_image_id}"
}

cmd_package() {
  local os="" arch="" out="" tag="" source_dir="" blood_bin="blood" cc_bin="" skip_tests=0
  local sign_identity="" sign_identity_set=0 sign_keychain="" sign_keychain_set=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --os) os="${2:-}"; shift 2 ;;
      --arch) arch="${2:-}"; shift 2 ;;
      --out) out="${2:-}"; shift 2 ;;
      --tag) tag="${2:-}"; shift 2 ;;
      --source) source_dir="${2:-}"; shift 2 ;;
      --blood) blood_bin="${2:-}"; shift 2 ;;
      --cc) cc_bin="${2:-}"; shift 2 ;;
      --skip-tests) skip_tests=1; shift ;;
      --sign-identity) sign_identity="${2:-}"; sign_identity_set=1; shift 2 ;;
      --sign-keychain) sign_keychain="${2:-}"; sign_keychain_set=1; shift 2 ;;
      *) die "package: unknown argument '$1'" ;;
    esac
  done
  [ -n "$os" ] && [ -n "$arch" ] && [ -n "$out" ] || die "package: --os, --arch, and --out are required"
  validate_target "$os" "$arch"

  if [ "$sign_identity_set" = 1 ]; then
    [ "$os" = "macos" ] || die "package: --sign-identity is only valid for --os macos"
    [ -n "$sign_identity" ] || die "package: --sign-identity cannot be empty (refusing ad hoc fallback)"
    [ "$sign_identity" != "-" ] || die "package: refusing ad hoc --sign-identity '-'; omit --sign-identity for ad hoc local packaging"
    case "$sign_identity" in
      "Developer ID Application: "*) ;;
      *) die "package: --sign-identity must name a 'Developer ID Application:' identity (got '$sign_identity')" ;;
    esac
  fi
  if [ "$sign_keychain_set" = 1 ]; then
    [ "$os" = "macos" ] || die "package: --sign-keychain is only valid for --os macos"
    [ "$sign_identity_set" = 1 ] || die "package: --sign-keychain requires --sign-identity"
    [ -n "$sign_keychain" ] && [ -f "$sign_keychain" ] || die "package: missing signing keychain file: '$sign_keychain'"
  fi

  local host_os host_arch
  read -r host_os host_arch <<< "$(detect_host_target)"
  [ "$host_os" = "$os" ] && [ "$host_arch" = "$arch" ] || die "platform mismatch: requested $os/$arch on host $host_os/$host_arch"

  if [ -z "$source_dir" ]; then
    source_dir="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
  else
    source_dir="$(CDPATH= cd -- "$source_dir" && pwd)"
  fi

  if [ -z "$cc_bin" ]; then
    cc_bin="${BLOOD_CC:-clang}"
  fi
  check_compiler "$cc_bin" "$os"
  need_cmd "$blood_bin"
  need_cmd cargo
  need_cmd rustc
  need_cmd tar

  local pkg="$source_dir/package.blood"
  local pkg_ver want_toolchain
  pkg_ver="$(read_package_field "$pkg" version)"
  want_toolchain="$(read_package_field "$pkg" toolchain)"
  is_stable_version "$pkg_ver" || die "package.blood version '$pkg_ver' is not a strict stable MAJOR.MINOR.PATCH"
  if [ -n "$tag" ]; then
    cmd_validate_tag --tag "$tag" --package "$pkg" >/dev/null
  fi

  local blood_ver_line
  blood_ver_line="$("$blood_bin" --version | head -n 1)"
  case "$blood_ver_line" in
    "blood $want_toolchain"|*"blood $want_toolchain "*) ;;
    *) die "blood toolchain mismatch: expected $want_toolchain from package.blood, got '$blood_ver_line'" ;;
  esac

  [ -f "$source_dir/LICENSE" ] || die "missing $source_dir/LICENSE"
  [ -f "$source_dir/THIRD-PARTY-NOTICES.md" ] || die "missing $source_dir/THIRD-PARTY-NOTICES.md"
  [ -x "$source_dir/bin/cargo" ] || die "missing executable $source_dir/bin/cargo"
  [ -x "$source_dir/scripts/stamp-release.sh" ] || die "missing executable $source_dir/scripts/stamp-release.sh"
  [ -x "$source_dir/scripts/kiln-net-notices.py" ] || die "missing executable $source_dir/scripts/kiln-net-notices.py"
  [ -f "$source_dir/net/Cargo.toml" ] || die "missing $source_dir/net/Cargo.toml"
  [ -f "$source_dir/net/Cargo.lock" ] || die "missing $source_dir/net/Cargo.lock"

  # On Linux, ensure every file under image/ is explicitly listed in the archive contract.
  local expected_img_id=""
  if [ "$os" = "linux" ]; then
    local actual_img_files expected_img_files
    actual_img_files="$(cd "$source_dir" && find image -type f | sort)"
    expected_img_files="$(expected_members_spec linux | awk '$1 ~ /^image\// {print $1}' | sort)"
    if [ "$actual_img_files" != "$expected_img_files" ]; then
      printf 'Actual image/ files:\n%s\nExpected image/ files:\n%s\n' "$actual_img_files" "$expected_img_files" >&2
      die "image/ directory contents do not match the Linux release archive allowlist"
    fi
    expected_img_id="ubuntu-24.04-$(compute_image_id "$source_dir/image")"
  fi

  mkdir -p "$out"
  out="$(CDPATH= cd -- "$out" && pwd)"

  local work
  mktemp_dir work kiln-package

  # Copy the source tree into an isolated staging workspace so stamping core/build_info.blood never dirties the checkout.
  mkdir -p "$work/src" "$work/stage" "$work/cc" "$work/db"
  (
    cd "$source_dir"
    tar --exclude='.git' --exclude='dist' --exclude='target' --exclude='net/target' -cf - .
  ) | tar -xf - -C "$work/src"

  "$work/src/scripts/kiln-net-notices.py" --check \
    --manifest "$work/src/net/Cargo.toml" \
    --notices "$work/src/THIRD-PARTY-NOTICES.md"

  local stamped_ver
  stamped_ver="$(sh "$work/src/scripts/stamp-release.sh" "$work/src")"
  [ "$stamped_ver" = "$pkg_ver" ] || die "stamp-release.sh printed '$stamped_ver', expected '$pkg_ver'"

  local cc_resolved
  cc_resolved="$(command -v "$cc_bin")"
  local build_cc="$cc_resolved"
  local build_cpu=""
  if [ "$os" = "linux" ]; then
    need_cmd strip
    # Append -Wl,-z,nopack-relative-relocs after Blood's own link flags so the binary does not emit
    # DT_RELR (which requires glibc 2.36+ / GLIBC_ABI_DT_RELR). BLOOD_CPU=generic handles the
    # baseline x86-64 ISA floor, which cmd_check_cpu_floor checks with the linker's map.
    # Name the shim without a "clang" prefix so Blood does not inject lld-specific flags behind it.
    build_cc="$work/cc/kiln-cc"
    cat > "$build_cc" <<EOF
#!/bin/sh
probe_v=0; probe_only=1; skip_next=0
for a in "\$@"; do
  if [ "\$skip_next" = 1 ]; then skip_next=0; continue; fi
  case "\$a" in
    -E|--version|-dumpmachine|-print-*|-c|-S) exec "$cc_resolved" "\$@" ;;
    -v) probe_v=1 ;;
    --target=*) ;;
    --target|-target) skip_next=1 ;;
    *) probe_only=0 ;;
  esac
done
if [ "\$probe_v" = 1 ] && [ "\$probe_only" = 1 ]; then exec "$cc_resolved" "\$@"; fi
exec "$cc_resolved" "\$@" -Wl,-z,nopack-relative-relocs -Wl,-Map="$work/kiln.map"
EOF
    chmod 0755 "$build_cc"
    build_cpu="generic"
  else
    need_cmd strip
    need_cmd codesign
  fi

  local build_log="$work/build.log"
  (
    cd "$work/src"
    if [ "$skip_tests" = 0 ]; then
      if [ -n "$build_cpu" ]; then
        BLOOD_OBJ_CACHE=0 BLOOD_CPU="$build_cpu" BLOOD_CC="$build_cc" "$blood_bin" --frozen --db "$work/db" check
        BLOOD_OBJ_CACHE=0 BLOOD_CPU="$build_cpu" BLOOD_CC="$build_cc" "$blood_bin" --frozen --db "$work/db" test
      else
        BLOOD_OBJ_CACHE=0 BLOOD_CC="$build_cc" "$blood_bin" --frozen --db "$work/db" check
        BLOOD_OBJ_CACHE=0 BLOOD_CC="$build_cc" "$blood_bin" --frozen --db "$work/db" test
      fi
    fi
    if [ -n "$build_cpu" ]; then
      BLOOD_OBJ_CACHE=0 BLOOD_CPU="$build_cpu" BLOOD_CC="$build_cc" "$blood_bin" --frozen --db "$work/db" build -o "$work/kiln" 2>&1 | tee "$build_log"
    else
      BLOOD_OBJ_CACHE=0 BLOOD_CC="$build_cc" "$blood_bin" --frozen --db "$work/db" build --target arm64-apple-darwin -o "$work/kiln" 2>&1 | tee "$build_log"
    fi
  )

  if grep -qi 'known loop-vectorization miscompile' "$build_log"; then
    die "blood build emitted the Clang loop-vectorization miscompile warning; refusing to package"
  fi

  local rustc_ver_line
  rustc_ver_line="$(rustc --version | head -n 1)"
  (
    cd "$work/src"
    if [ "$skip_tests" = 0 ]; then
      KILN=local CARGO_TARGET_DIR="$work/net-target" cargo test --manifest-path net/Cargo.toml --locked
    fi
    if [ "$os" = "linux" ]; then
      KILN=local \
      CARGO_TARGET_DIR="$work/net-target" \
      CC="$cc_resolved" \
      CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER="$cc_resolved" \
      RUSTFLAGS="-C target-cpu=x86-64 -C link-arg=-Wl,-z,nopack-relative-relocs" \
      cargo build --manifest-path net/Cargo.toml --locked --release
    else
      KILN=local \
      CARGO_TARGET_DIR="$work/net-target" \
      CC="$cc_resolved" \
      CARGO_TARGET_AARCH64_APPLE_DARWIN_LINKER="$cc_resolved" \
      cargo build --manifest-path net/Cargo.toml --locked --release
    fi
  )
  cp "$work/net-target/release/kiln-net" "$work/kiln-net"

  chmod 0755 "$work/kiln" "$work/kiln-net"
  if [ "$os" = "macos" ]; then
    strip -x "$work/kiln"
    strip -x "$work/kiln-net"
    if [ "$sign_identity_set" = 1 ]; then
      local sign_cmd=(codesign --force --sign "$sign_identity" --options runtime --timestamp)
      if [ -n "$sign_keychain" ]; then
        sign_cmd+=(--keychain "$sign_keychain")
      fi
      "${sign_cmd[@]}" "$work/kiln"
      "${sign_cmd[@]}" "$work/kiln-net"
      verify_macos_codesign "$work/kiln" 1
      verify_macos_codesign "$work/kiln-net" 1
    else
      codesign --force --sign - --timestamp=none "$work/kiln"
      codesign --force --sign - --timestamp=none "$work/kiln-net"
      verify_macos_codesign "$work/kiln" 0
      verify_macos_codesign "$work/kiln-net" 0
      printf 'release.sh: signed macOS binaries ad hoc (not signed with Developer ID; not notarized)\n' >&2
    fi
  else
    strip -x "$work/kiln"
    strip "$work/kiln-net"
    cmd_check_cpu_floor "$work/kiln" "$work/kiln.map"
  fi

  local built_ver
  built_ver="$(KILN_HOME="$work/ver-home" "$work/kiln" --version)"
  [ "$built_ver" = "kiln $stamped_ver" ] || die "built binary reported '$built_ver', expected 'kiln $stamped_ver'"
  KILN_HOME="$work/ver-home" "$work/kiln-net" --help >/dev/null

  mkdir -p "$work/stage/bin"
  cp "$work/kiln" "$work/stage/bin/kiln"
  chmod 0755 "$work/stage/bin/kiln"
  cp "$work/kiln-net" "$work/stage/bin/kiln-net"
  chmod 0755 "$work/stage/bin/kiln-net"
  cp "$source_dir/bin/cargo" "$work/stage/bin/cargo"
  chmod 0755 "$work/stage/bin/cargo"
  cp "$source_dir/LICENSE" "$work/stage/LICENSE"
  chmod 0644 "$work/stage/LICENSE"
  cp "$source_dir/THIRD-PARTY-NOTICES.md" "$work/stage/THIRD-PARTY-NOTICES.md"
  chmod 0644 "$work/stage/THIRD-PARTY-NOTICES.md"
  printf '{"version":"%s","os":"%s","arch":"%s"}\n' "$stamped_ver" "$os" "$arch" > "$work/stage/release.json"
  chmod 0644 "$work/stage/release.json"

  if [ "$os" = "linux" ]; then
    mkdir -p "$work/stage/image/bin"
    cp "$source_dir/image/build.sh" "$work/stage/image/build.sh"
    chmod 0755 "$work/stage/image/build.sh"
    cp "$source_dir/image/ubuntu-24.04.lock" "$work/stage/image/ubuntu-24.04.lock"
    chmod 0644 "$work/stage/image/ubuntu-24.04.lock"
    for f in mac-ar mac-cc mac-cxx mac-link rust-objcopy-wrapper rust-toolchain; do
      cp "$source_dir/image/bin/$f" "$work/stage/image/bin/$f"
      chmod 0755 "$work/stage/image/bin/$f"
    done
    cp "$source_dir/image/bin/rust-key.gpg" "$work/stage/image/bin/rust-key.gpg"
    chmod 0644 "$work/stage/image/bin/rust-key.gpg"
  fi

  local members=()
  local m_path m_mode
  while read -r m_path m_mode; do
    [ -n "$m_path" ] || continue
    members+=("$m_path")
  done <<< "$(expected_members_spec "$os")"

  local asset="kiln-${os}-${arch}.tar.gz"
  local tarfile="$out/$asset"
  rm -f "$tarfile" "$tarfile.sha256"

  if [ "$os" = "macos" ]; then
    tar --format ustar --no-xattrs --uid 0 --gid 0 --uname "" --gname "" -czf "$tarfile" -C "$work/stage" "${members[@]}"
  else
    tar --format=ustar --owner=0 --group=0 --numeric-owner -czf "$tarfile" -C "$work/stage" "${members[@]}"
  fi

  local sha
  sha="$(sha256_of "$tarfile")"
  printf '%s  %s\n' "$sha" "$asset" > "$out/$asset.sha256"

  local info_file="$out/build-info-${os}-${arch}.txt"
  {
    printf 'target: %s/%s\n' "$os" "$arch"
    printf 'version: %s\n' "$stamped_ver"
    printf 'runner_uname: %s\n' "$(uname -a)"
    if [ "$os" = "macos" ]; then
      sw_vers | sed 's/^/macos_/'
    elif [ -f /etc/os-release ]; then
      grep -E '^(PRETTY_NAME|VERSION_ID)=' /etc/os-release | sed 's/^/linux_/'
    fi
    printf 'blood: %s\n' "$blood_ver_line"
    printf 'rustc: %s\n' "$rustc_ver_line"
    printf 'compiler: %s (%s)\n' "$cc_resolved" "$("$cc_resolved" --version 2>&1 | sed -n '1p')"
    printf 'asset: %s\n' "$asset"
    printf 'sha256: %s\n' "$sha"
    printf 'size_bytes: %s\n' "$(wc -c < "$tarfile" | tr -d ' ')"
    if [ -n "$expected_img_id" ]; then
      printf 'image_id: %s\n' "$expected_img_id"
    fi
    if [ "$os" = "macos" ]; then
      if [ "$sign_identity_set" = 1 ]; then
        printf 'signing: developer-id (%s)\n' "$sign_identity"
      else
        printf 'signing: ad-hoc (not signed with Developer ID; not notarized)\n'
      fi
    fi
  } > "$info_file"

  cat "$info_file"

  local verify_args=(
    --archive "$tarfile"
    --os "$os"
    --arch "$arch"
    --version "$stamped_ver"
    --checksum-file "$out/$asset.sha256"
    --repo-root "$source_dir"
    --execute
  )
  if [ -n "$expected_img_id" ]; then
    verify_args+=(--expected-image-id "$expected_img_id")
  fi
  if [ "$sign_identity_set" = 1 ]; then
    verify_args+=(--require-developer-id)
  fi
  cmd_verify_archive "${verify_args[@]}" > "$work/verify.out"
  cat "$work/verify.out" | tee -a "$info_file"
}

cmd_notarize_archive() {
  local archive="" checksum_file="" notary_key="" notary_key_id="" notary_issuer="" info_file=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --archive) archive="${2:-}"; shift 2 ;;
      --checksum-file) checksum_file="${2:-}"; shift 2 ;;
      --notary-key) notary_key="${2:-}"; shift 2 ;;
      --notary-key-id) notary_key_id="${2:-}"; shift 2 ;;
      --notary-issuer) notary_issuer="${2:-}"; shift 2 ;;
      --info-file) info_file="${2:-}"; shift 2 ;;
      *) die "notarize-archive: unknown argument '$1'" ;;
    esac
  done
  [ -n "$archive" ] || die "notarize-archive: --archive is required"
  [ -f "$archive" ] && [ ! -L "$archive" ] || die "notarize-archive: missing regular archive file: $archive"
  [ -n "$notary_key" ] || die "notarize-archive: --notary-key is required"
  [ -f "$notary_key" ] && [ -s "$notary_key" ] || die "notarize-archive: missing or empty notary key file: $notary_key"
  [ -n "$notary_key_id" ] || die "notarize-archive: --notary-key-id is required"
  [ -n "$notary_issuer" ] || die "notarize-archive: --notary-issuer is required"

  need_cmd tar
  need_cmd codesign
  need_cmd ditto
  need_cmd xcrun
  need_cmd python3

  if [ -n "$checksum_file" ]; then
    [ -f "$checksum_file" ] && [ ! -L "$checksum_file" ] || die "notarize-archive: missing checksum file: $checksum_file"
    local actual_sha expected_sha basename_archive
    actual_sha="$(sha256_of "$archive")"
    basename_archive="$(basename "$archive")"
    expected_sha="$(awk -v name="$basename_archive" '$2 == name { print tolower($1); c++ } END { if (c != 1) exit 2 }' "$checksum_file")" \
      || die "notarize-archive: expected exactly 1 checksum entry for $basename_archive in $checksum_file"
    [ "$actual_sha" = "$expected_sha" ] || die "notarize-archive: checksum mismatch for $basename_archive: expected $expected_sha, got $actual_sha"
  fi

  local work
  mktemp_dir work kiln-notarize

  mkdir -p "$work/extract" "$work/zip-stage"
  tar -xzf "$archive" -C "$work/extract" bin/kiln bin/kiln-net
  local bin="$work/extract/bin/kiln"
  local helper="$work/extract/bin/kiln-net"
  [ -f "$bin" ] && [ ! -L "$bin" ] && [ -x "$bin" ] || die "notarize-archive: archive missing executable regular file bin/kiln"
  [ -f "$helper" ] && [ ! -L "$helper" ] && [ -x "$helper" ] || die "notarize-archive: archive missing executable regular file bin/kiln-net"

  # Refuse to submit ad-hoc, untimestamped, or non-hardened binaries to Apple.
  verify_macos_codesign "$bin" 1
  verify_macos_codesign "$helper" 1

  cp "$bin" "$work/zip-stage/kiln"
  cp "$helper" "$work/zip-stage/kiln-net"
  chmod 0755 "$work/zip-stage/kiln" "$work/zip-stage/kiln-net"
  local zip_path="$work/kiln-notarize.zip"
  ditto -c -k --norsrc "$work/zip-stage" "$zip_path"

  # 15m tripwire: single CLI binary notarization takes 1-3m normally, well under the 30m job limit.
  local submit_out="" submit_rc=0
  submit_out="$(xcrun notarytool submit "$zip_path" \
    --key "$notary_key" \
    --key-id "$notary_key_id" \
    --issuer "$notary_issuer" \
    --wait \
    --timeout 15m \
    --output-format json)" || submit_rc=$?

  local parsed="" status="" sub_id=""
  if [ -n "$submit_out" ]; then
    parsed="$(python3 - "$submit_out" <<'PY' 2>/dev/null || true
import json, sys
data = json.loads(sys.argv[1])
if isinstance(data, dict):
    print(str(data.get("status", "")).strip())
    print(str(data.get("id", "")).strip())
PY
    )"
    status="$(printf '%s\n' "$parsed" | sed -n '1p')"
    sub_id="$(printf '%s\n' "$parsed" | sed -n '2p')"
  fi

  if [ "$submit_rc" -ne 0 ] || [ "$status" != "Accepted" ] || [ -z "$sub_id" ]; then
    if [ -n "$submit_out" ]; then
      printf 'notarytool output: %s\n' "$submit_out" >&2
    fi
    if [ -n "$sub_id" ]; then
      xcrun notarytool log "$sub_id" \
        --key "$notary_key" \
        --key-id "$notary_key_id" \
        --issuer "$notary_issuer" >&2 || true
    fi
    if [ "$submit_rc" -ne 0 ]; then
      die "notarize-archive: xcrun notarytool submit failed (exit=$submit_rc, status=${status:-unknown}, submission=${sub_id:-unknown})"
    fi
    die "notarize-archive: Apple notarization failed (status=${status:-unknown}, submission=${sub_id:-unknown})"
  fi

  local notary_line="notarization: Accepted (submission $sub_id)"
  printf '%s\n' "$notary_line"
  if [ -n "$info_file" ]; then
    printf '%s\n' "$notary_line" >> "$info_file"
  fi
}

cmd_aggregate() {
  local dir="" version="" out="" repo_root="" expected_image_id=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --dir) dir="${2:-}"; shift 2 ;;
      --version) version="${2:-}"; shift 2 ;;
      --out) out="${2:-}"; shift 2 ;;
      --repo-root) repo_root="${2:-}"; shift 2 ;;
      --expected-image-id) expected_image_id="${2:-}"; shift 2 ;;
      *) die "aggregate: unknown argument '$1'" ;;
    esac
  done
  [ -n "$dir" ] && [ -n "$version" ] && [ -n "$out" ] || die "aggregate: --dir, --version, and --out are required"
  is_stable_version "$version" || die "aggregate: invalid version '$version'"
  [ -d "$dir" ] || die "aggregate: missing artifacts directory: $dir"

  local linux_asset="kiln-linux-x86_64.tar.gz"
  local macos_asset="kiln-macos-arm64.tar.gz"

  # Locate each asset cleanly and refuse collisions (more than one copy) or missing builds.
  local linux_files=() macos_files=() linux_sums=() macos_sums=()
  while IFS= read -r f; do [ -n "$f" ] && linux_files+=("$f"); done < <(find "$dir" -type f -name "$linux_asset" | sort)
  while IFS= read -r f; do [ -n "$f" ] && macos_files+=("$f"); done < <(find "$dir" -type f -name "$macos_asset" | sort)
  while IFS= read -r f; do [ -n "$f" ] && linux_sums+=("$f"); done < <(find "$dir" -type f -name "$linux_asset.sha256" | sort)
  while IFS= read -r f; do [ -n "$f" ] && macos_sums+=("$f"); done < <(find "$dir" -type f -name "$macos_asset.sha256" | sort)

  local n_linux="${#linux_files[@]}" n_macos="${#macos_files[@]}" n_lsums="${#linux_sums[@]}" n_msums="${#macos_sums[@]}"
  [ "$n_linux" -eq 1 ] || die "aggregate: expected exactly 1 $linux_asset, found $n_linux"
  [ "$n_macos" -eq 1 ] || die "aggregate: expected exactly 1 $macos_asset, found $n_macos"
  [ "$n_lsums" -eq 1 ] || die "aggregate: expected exactly 1 $linux_asset.sha256, found $n_lsums"
  [ "$n_msums" -eq 1 ] || die "aggregate: expected exactly 1 $macos_asset.sha256, found $n_msums"

  # Refuse any unexpected .tar.gz or .sha256 files in the artifact tree.
  local extra
  extra="$(find "$dir" -type f \( -name '*.tar.gz' -o -name '*.sha256' \) \
    ! -name "$linux_asset" ! -name "$macos_asset" \
    ! -name "$linux_asset.sha256" ! -name "$macos_asset.sha256" | sort)"
  [ -z "$extra" ] || die "aggregate: unexpected release artifact files: $extra"

  local v_linux=(--archive "${linux_files[0]}" --os linux --arch x86_64 --version "$version" --checksum-file "${linux_sums[0]}")
  local v_macos=(--archive "${macos_files[0]}" --os macos --arch arm64 --version "$version" --checksum-file "${macos_sums[0]}")
  if [ -n "$repo_root" ]; then
    v_linux+=(--repo-root "$repo_root")
    v_macos+=(--repo-root "$repo_root")
  fi
  if [ -n "$expected_image_id" ]; then
    v_linux+=(--expected-image-id "$expected_image_id")
  fi

  cmd_verify_archive "${v_linux[@]}"
  cmd_verify_archive "${v_macos[@]}"

  mkdir -p "$out"
  out="$(CDPATH= cd -- "$out" && pwd)"
  rm -f "$out/$linux_asset" "$out/$macos_asset" "$out/SHA256SUMS" "$out/install.sh"
  cp "${linux_files[0]}" "$out/$linux_asset"
  cp "${macos_files[0]}" "$out/$macos_asset"
  cp "$(dirname -- "$0")/../install.sh" "$out/install.sh"

  local sha_linux sha_macos
  sha_linux="$(sha256_of "$out/$linux_asset")"
  sha_macos="$(sha256_of "$out/$macos_asset")"
  [ "$sha_linux" != "$sha_macos" ] || die "aggregate: Linux and macOS archives have identical SHA-256"

  # Canonical sorted order: kiln-linux-x86_64.tar.gz then kiln-macos-arm64.tar.gz.
  {
    printf '%s  %s\n' "$sha_linux" "$linux_asset"
    printf '%s  %s\n' "$sha_macos" "$macos_asset"
  } > "$out/SHA256SUMS"

  (
    cd "$out"
    if command -v sha256sum >/dev/null 2>&1; then
      sha256sum -c SHA256SUMS
    else
      shasum -a 256 -c SHA256SUMS
    fi
  )
  printf 'aggregate ok: v%s -> %s (2 archives + SHA256SUMS + install.sh)\n' "$version" "$out"
}

subcmd="${1:-}"
[ -n "$subcmd" ] || die "usage: scripts/release.sh <validate-tag|package|verify-archive|check-cpu-floor|notarize-archive|aggregate> [options]"
shift
case "$subcmd" in
  validate-tag) cmd_validate_tag "$@" ;;
  package) cmd_package "$@" ;;
  verify-archive) cmd_verify_archive "$@" ;;
  check-cpu-floor) cmd_check_cpu_floor "$@" ;;
  notarize-archive) cmd_notarize_archive "$@" ;;
  aggregate) cmd_aggregate "$@" ;;
  *) die "unknown subcommand '$subcmd' (expected validate-tag, package, verify-archive, check-cpu-floor, notarize-archive, or aggregate)" ;;
esac
