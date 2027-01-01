#!/usr/bin/env bash
# Contract and negative tests for scripts/release.sh (fixtures only; fast on Linux and macOS).
set -euo pipefail
export LC_ALL=C

repo="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
rel="$repo/scripts/release.sh"
[ -x "$rel" ] || { echo "missing executable $rel" >&2; exit 1; }

work="$(mktemp -d "${TMPDIR:-/tmp}/kiln-release-contract.XXXXXX")"
trap 'rm -rf "$work"' EXIT

pass=0
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
ok() { pass=$((pass + 1)); printf 'ok %d - %s\n' "$pass" "$*"; }

expect_fail() {
  local label="$1" pattern="$2"
  shift 2
  local out
  if out="$("$@" 2>&1)"; then
    fail "$label: unexpectedly succeeded (output: $out)"
  fi
  if [ -n "$pattern" ] && ! printf '%s\n' "$out" | grep -Eq -- "$pattern"; then
    fail "$label: failed as expected, but output did not match /$pattern/:\n$out"
  fi
  ok "$label"
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print tolower($1)}'
  else
    shasum -a 256 "$1" | awk '{print tolower($1)}'
  fi
}

pkg_ver="$(awk '/^[[:space:]]*version:[[:space:]]*"[^"]*"[[:space:]]*$/ { gsub(/.*version:[[:space:]]*"|"[[:space:]]*$/, ""); print; exit }' "$repo/package.blood")"
[ -n "$pkg_ver" ] || fail "could not read version from package.blood"

# 1. Tag validation
got="$("$rel" validate-tag --tag "v$pkg_ver" --package "$repo/package.blood")"
[ "$got" = "$pkg_ver" ] || fail "validate-tag printed '$got', expected '$pkg_ver'"
ok "validate-tag accepts v$pkg_ver"

expect_fail "validate-tag refuses missing v prefix" "must start with 'v'" \
  "$rel" validate-tag --tag "$pkg_ver" --package "$repo/package.blood"
expect_fail "validate-tag refuses mismatched version" "does not match package.blood" \
  "$rel" validate-tag --tag "v9.9.9" --package "$repo/package.blood"
expect_fail "validate-tag refuses pre-release tag" "not a strict stable" \
  "$rel" validate-tag --tag "v${pkg_ver}-rc1" --package "$repo/package.blood"
expect_fail "validate-tag refuses leading zero" "not a strict stable" \
  "$rel" validate-tag --tag "v01.0.0" --package "$repo/package.blood"
expect_fail "validate-tag refuses two-part tag" "not a strict stable" \
  "$rel" validate-tag --tag "v0.1" --package "$repo/package.blood"

# 2. Compiler version guard (refuses Clang 23.1.5 and Clang < 16 on Linux)
mkdir -p "$work/fake-cc"
cat > "$work/fake-cc/clang-2315" <<'SH'
#!/bin/sh
echo "clang version 23.1.5"
echo "Target: x86_64-pc-linux-gnu"
SH
cat > "$work/fake-cc/clang-15" <<'SH'
#!/bin/sh
echo "clang version 15.0.7"
echo "Target: x86_64-pc-linux-gnu"
SH
chmod 0755 "$work/fake-cc/clang-2315" "$work/fake-cc/clang-15"

host_s="$(uname -s)"
host_m="$(uname -m)"
if [ "$host_s/$host_m" = "Linux/x86_64" ]; then
  expect_fail "package refuses Clang 23.1.5" "refusing upstream Clang 23\.1\.0\.\.=23\.1\.6" \
    "$rel" package --os linux --arch x86_64 --out "$work/out-cc" --cc "$work/fake-cc/clang-2315"
  expect_fail "package refuses Clang 15" "require Clang 16\+" \
    "$rel" package --os linux --arch x86_64 --out "$work/out-cc" --cc "$work/fake-cc/clang-15"
  expect_fail "package refuses wrong host platform" "platform mismatch" \
    "$rel" package --os macos --arch arm64 --out "$work/out-cc" --cc "$work/fake-cc/clang-2315"
elif [ "$host_s/$host_m" = "Darwin/arm64" ]; then
  expect_fail "package refuses Clang 23.1.5 on macOS" "refusing upstream Clang 23\.1\.0\.\.=23\.1\.6" \
    "$rel" package --os macos --arch arm64 --out "$work/out-cc" --cc "$work/fake-cc/clang-2315"
  expect_fail "package refuses wrong host platform on macOS" "platform mismatch" \
    "$rel" package --os linux --arch x86_64 --out "$work/out-cc" --cc "$work/fake-cc/clang-2315"
fi

# 3. Build fixture tarballs (using Python ustar builder to test exact contract and mutations)
make_fixture() {
  local out_tar="$1" os="$2" arch="$3" ver="$4" mutation="${5:-none}"
  python3 - "$repo" "$out_tar" "$os" "$arch" "$ver" "$mutation" <<'PY'
import gzip, io, os, sys, tarfile

repo, out_tar, target_os, target_arch, ver, mutation = sys.argv[1:7]

def read_bytes(path):
    with open(path, "rb") as f:
        return f.read()

entries = [
    ("LICENSE", 0o644, read_bytes(os.path.join(repo, "LICENSE"))),
    ("THIRD-PARTY-NOTICES.md", 0o644, read_bytes(os.path.join(repo, "THIRD-PARTY-NOTICES.md"))),
    ("bin/cargo", 0o755, read_bytes(os.path.join(repo, "bin/cargo"))),
    ("bin/kiln", 0o755, f"#!/bin/sh\necho 'kiln {ver} {target_os}/{target_arch}'\n".encode()),
    ("bin/kiln-net", 0o755, f"#!/bin/sh\necho 'kiln-net {target_os}/{target_arch}'\n".encode()),
    ("release.json", 0o644, f'{{"version":"{ver}","os":"{target_os}","arch":"{target_arch}"}}\n'.encode()),
]
if target_os == "linux":
    entries += [
        ("image/bin/mac-ar", 0o755, read_bytes(os.path.join(repo, "image/bin/mac-ar"))),
        ("image/bin/mac-cc", 0o755, read_bytes(os.path.join(repo, "image/bin/mac-cc"))),
        ("image/bin/mac-cxx", 0o755, read_bytes(os.path.join(repo, "image/bin/mac-cxx"))),
        ("image/bin/mac-link", 0o755, read_bytes(os.path.join(repo, "image/bin/mac-link"))),
        ("image/bin/rust-key.gpg", 0o644, read_bytes(os.path.join(repo, "image/bin/rust-key.gpg"))),
        ("image/bin/rust-objcopy-wrapper", 0o755, read_bytes(os.path.join(repo, "image/bin/rust-objcopy-wrapper"))),
        ("image/bin/rust-toolchain", 0o755, read_bytes(os.path.join(repo, "image/bin/rust-toolchain"))),
        ("image/build.sh", 0o755, read_bytes(os.path.join(repo, "image/build.sh"))),
        ("image/ubuntu-24.04.lock", 0o644, read_bytes(os.path.join(repo, "image/ubuntu-24.04.lock"))),
    ]

if mutation == "missing_objcopy":
    entries = [e for e in entries if e[0] != "image/bin/rust-objcopy-wrapper"]
elif mutation == "missing_helper":
    entries = [e for e in entries if e[0] != "bin/kiln-net"]
elif mutation == "bad_helper_mode":
    entries = [(n, 0o644 if n == "bin/kiln-net" else m, d) for n, m, d in entries]
elif mutation == "missing_license":
    entries = [e for e in entries if e[0] != "LICENSE"]
elif mutation == "extra_file":
    entries.append(("extra.txt", 0o644, b"unexpected\n"))
elif mutation == "bad_mode":
    entries = [(n, 0o644 if n == "bin/kiln" else m, d) for n, m, d in entries]
elif mutation == "duplicate":
    entries.append(("LICENSE", 0o644, read_bytes(os.path.join(repo, "LICENSE"))))
elif mutation == "dot_slash":
    entries = [("./" + n if n == "LICENSE" else n, m, d) for n, m, d in entries]
elif mutation == "traversal":
    entries.append(("../escape", 0o644, b"bad"))
elif mutation == "appledouble":
    entries.append(("bin/._kiln", 0o644, b"bad"))

buf = io.BytesIO()
fmt = tarfile.PAX_FORMAT if mutation == "pax" else tarfile.USTAR_FORMAT
with tarfile.open(fileobj=buf, mode="w:", format=fmt) as tf:
    for name, mode, data in entries:
        ti = tarfile.TarInfo(name=name)
        ti.size = len(data)
        ti.mode = mode
        ti.uid = 0
        ti.gid = 0
        ti.uname = ""
        ti.gname = ""
        ti.mtime = 0
        if mutation == "pax" and name == "LICENSE":
            ti.pax_headers = {"LIBARCHIVE.xattr.com.apple.quarantine": "0083;0;curl;"}
        tf.addfile(ti, io.BytesIO(data))
    if mutation == "symlink":
        ti = tarfile.TarInfo(name="bin/link")
        ti.type = tarfile.SYMTYPE
        ti.linkname = "kiln"
        ti.mode = 0o777
        tf.addfile(ti)
    if mutation == "dir_entry":
        ti = tarfile.TarInfo(name="bin")
        ti.type = tarfile.DIRTYPE
        ti.mode = 0o755
        tf.addfile(ti)

with gzip.GzipFile(filename=out_tar, mode="wb", mtime=0) as gz:
    gz.write(buf.getvalue())
PY
}

mkdir -p "$work/fixtures/linux" "$work/fixtures/macos"
lin_tar="$work/fixtures/linux/kiln-linux-x86_64.tar.gz"
mac_tar="$work/fixtures/macos/kiln-macos-arm64.tar.gz"
make_fixture "$lin_tar" linux x86_64 "$pkg_ver"
make_fixture "$mac_tar" macos arm64 "$pkg_ver"
printf '%s  %s\n' "$(sha256_of "$lin_tar")" "kiln-linux-x86_64.tar.gz" > "$lin_tar.sha256"
printf '%s  %s\n' "$(sha256_of "$mac_tar")" "kiln-macos-arm64.tar.gz" > "$mac_tar.sha256"

# Compute expected image ID from repo
if command -v sha256sum >/dev/null 2>&1; then
  repo_img_id="ubuntu-24.04-$(cd "$repo/image" && sha256sum build.sh ubuntu-24.04.lock bin/* | sha256sum | cut -c1-16)"
else
  repo_img_id="ubuntu-24.04-$(cd "$repo/image" && shasum -a 256 build.sh ubuntu-24.04.lock bin/* | shasum -a 256 | cut -c1-16)"
fi

"$rel" verify-archive --archive "$lin_tar" --os linux --arch x86_64 --version "$pkg_ver" \
  --checksum-file "$lin_tar.sha256" --repo-root "$repo" --expected-image-id "$repo_img_id" >/dev/null
ok "verify-archive accepts valid Linux fixture ($repo_img_id)"

"$rel" verify-archive --archive "$mac_tar" --os macos --arch arm64 --version "$pkg_ver" \
  --checksum-file "$mac_tar.sha256" --repo-root "$repo" >/dev/null
ok "verify-archive accepts valid macOS fixture"

# Negative verify-archive cases
printf '0000000000000000000000000000000000000000000000000000000000000000  kiln-linux-x86_64.tar.gz\n' > "$work/bad.sha256"
expect_fail "verify-archive refuses bad checksum" "checksum mismatch" \
  "$rel" verify-archive --archive "$lin_tar" --os linux --arch x86_64 --version "$pkg_ver" --checksum-file "$work/bad.sha256"

expect_fail "verify-archive refuses platform mismatch" "release\.json mismatch|unexpected archive member|missing required" \
  "$rel" verify-archive --archive "$mac_tar" --os linux --arch x86_64 --version "$pkg_ver"

expect_fail "verify-archive refuses version mismatch" "release\.json mismatch" \
  "$rel" verify-archive --archive "$mac_tar" --os macos --arch arm64 --version "9.9.9"

expect_fail "verify-archive refuses wrong expected image ID" "packaged image ID" \
  "$rel" verify-archive --archive "$lin_tar" --os linux --arch x86_64 --version "$pkg_ver" --expected-image-id "ubuntu-24.04-0000000000000000"

for mut in missing_objcopy missing_helper bad_helper_mode missing_license extra_file bad_mode duplicate dot_slash traversal appledouble symlink dir_entry pax; do
  mut_os="linux"
  mut_arch="x86_64"
  if [ "$mut" = "missing_license" ]; then
    mut_os="macos"
    mut_arch="arm64"
  fi
  mut_tar="$work/mut-${mut}.tar.gz"
  make_fixture "$mut_tar" "$mut_os" "$mut_arch" "$pkg_ver" "$mut"
  expect_fail "verify-archive refuses mutation: $mut" "" \
    "$rel" verify-archive --archive "$mut_tar" --os "$mut_os" --arch "$mut_arch" --version "$pkg_ver"
done

# 4. Aggregate positive and negative cases
"$rel" aggregate --dir "$work/fixtures" --version "$pkg_ver" --out "$work/pub" --repo-root "$repo" --expected-image-id "$repo_img_id" >/dev/null
[ -f "$work/pub/kiln-linux-x86_64.tar.gz" ] && [ -f "$work/pub/kiln-macos-arm64.tar.gz" ] && [ -f "$work/pub/SHA256SUMS" ] && cmp -s "$repo/install.sh" "$work/pub/install.sh" || fail "aggregate missing expected outputs"
[ "$(wc -l < "$work/pub/SHA256SUMS" | tr -d ' ')" = "2" ] || fail "SHA256SUMS should have 2 lines"
ok "aggregate produces verified pair + SHA256SUMS"

# Missing macOS build (partial results)
mkdir -p "$work/partial/linux"
cp "$lin_tar" "$lin_tar.sha256" "$work/partial/linux/"
expect_fail "aggregate refuses partial results (missing macOS build)" "expected exactly 1 kiln-macos-arm64\.tar\.gz, found 0" \
  "$rel" aggregate --dir "$work/partial" --version "$pkg_ver" --out "$work/pub-partial"

# Duplicate/colliding asset
mkdir -p "$work/collision/linux1" "$work/collision/linux2" "$work/collision/macos"
cp "$lin_tar" "$lin_tar.sha256" "$work/collision/linux1/"
cp "$lin_tar" "$work/collision/linux2/"
cp "$mac_tar" "$mac_tar.sha256" "$work/collision/macos/"
expect_fail "aggregate refuses colliding archive" "expected exactly 1 kiln-linux-x86_64\.tar\.gz, found 2" \
  "$rel" aggregate --dir "$work/collision" --version "$pkg_ver" --out "$work/pub-collision"

# Bad checksum in aggregate
mkdir -p "$work/badsum/linux" "$work/badsum/macos"
cp "$lin_tar" "$work/badsum/linux/"
cp "$work/bad.sha256" "$work/badsum/linux/kiln-linux-x86_64.tar.gz.sha256"
cp "$mac_tar" "$mac_tar.sha256" "$work/badsum/macos/"
expect_fail "aggregate refuses bad checksum" "checksum mismatch" \
  "$rel" aggregate --dir "$work/badsum" --version "$pkg_ver" --out "$work/pub-badsum"

# Swapped platform archives
mkdir -p "$work/swapped/linux" "$work/swapped/macos"
cp "$mac_tar" "$work/swapped/linux/kiln-linux-x86_64.tar.gz"
printf '%s  kiln-linux-x86_64.tar.gz\n' "$(sha256_of "$mac_tar")" > "$work/swapped/linux/kiln-linux-x86_64.tar.gz.sha256"
cp "$lin_tar" "$work/swapped/macos/kiln-macos-arm64.tar.gz"
printf '%s  kiln-macos-arm64.tar.gz\n' "$(sha256_of "$lin_tar")" > "$work/swapped/macos/kiln-macos-arm64.tar.gz.sha256"
expect_fail "aggregate refuses swapped platform archives" "release\.json mismatch|unexpected archive member|missing required" \
  "$rel" aggregate --dir "$work/swapped" --version "$pkg_ver" --out "$work/pub-swapped"

# 5. publish-release.sh offline guard tests (stub gh + curl, verifying moving-ref, annotated tags,
# draft resume, mismatched-draft refusal, multi-draft refusal, and published-release immutability).
pub_script="$repo/scripts/publish-release.sh"
[ -x "$pub_script" ] || fail "missing executable $pub_script"

mkdir -p "$work/stub-gh-bin" "$work/gh-state"
cat > "$work/stub-gh-bin/gh" <<'PY'
#!/usr/bin/env python3
import json, os, sys

state_file = os.environ["STUB_GH_STATE"]
with open(state_file, "r", encoding="utf-8") as f:
    st = json.load(f)

args = sys.argv[1:]
if not args or args[0] != "api":
    sys.exit(f"stub gh: unexpected args {args!r}")
args = args[1:]

method = "GET"
fields = {}
jq_expr = None
paginate = False
slurp = False
endpoint = None

i = 0
while i < len(args):
    a = args[i]
    if a == "--method":
        method = args[i + 1]; i += 2
    elif a in ("-f", "-F"):
        k, v = args[i + 1].split("=", 1)
        if a == "-F":
            if v == "true": v = True
            elif v == "false": v = False
        fields[k] = v
        i += 2
    elif a == "--jq":
        jq_expr = args[i + 1]; i += 2
    elif a == "--paginate":
        paginate = True; i += 1
    elif a == "--slurp":
        slurp = True; i += 1
    else:
        endpoint = a; i += 1

def emit(obj):
    if jq_expr == ".id":
        print(obj["id"])
    elif jq_expr == ".upload_url":
        print(obj["upload_url"])
    elif jq_expr == ".assets[].id":
        for asset in obj.get("assets", []):
            print(asset["id"])
    else:
        print(json.dumps(obj))

def save():
    with open(state_file, "w", encoding="utf-8") as f:
        json.dump(st, f)

if method == "GET" and "/git/ref/tags/" in endpoint:
    tag = endpoint.split("/git/ref/tags/", 1)[1]
    if tag not in st["refs"]:
        sys.exit(f"HTTP 404: ref {tag} not found")
    emit(st["refs"][tag])
elif method == "GET" and "/git/tags/" in endpoint:
    sha = endpoint.split("/git/tags/", 1)[1]
    emit(st["tags"][sha])
elif method == "GET" and endpoint.endswith("/releases?per_page=100"):
    out = [st["releases"]] if slurp else st["releases"]
    emit(out)
elif method == "POST" and endpoint.endswith("/releases"):
    rid = st["next_id"]; st["next_id"] += 1
    rel = {
        "id": rid,
        "tag_name": fields["tag_name"],
        "target_commitish": fields["target_commitish"],
        "name": fields["name"],
        "body": fields["body"],
        "draft": bool(fields["draft"]),
        "prerelease": bool(fields["prerelease"]),
        "upload_url": f"https://uploads.example.test/releases/{rid}/assets{{?name,label}}",
        "html_url": f"https://example.test/releases/tag/{fields['tag_name']}",
        "assets": [],
    }
    st["releases"].append(rel)
    save()
    emit(rel)
elif method == "GET" and "/releases/" in endpoint:
    rid = int(endpoint.rsplit("/", 1)[1])
    rel = next(r for r in st["releases"] if r["id"] == rid)
    emit(rel)
elif method == "PATCH" and "/releases/" in endpoint:
    rid = int(endpoint.rsplit("/", 1)[1])
    rel = next(r for r in st["releases"] if r["id"] == rid)
    for k, v in fields.items():
        rel[k] = v
    rel["html_url"] = f"https://example.test/releases/tag/{rel['tag_name']}"
    save()
    emit(rel)
elif method == "DELETE" and "/releases/assets/" in endpoint:
    aid = int(endpoint.rsplit("/", 1)[1])
    for rel in st["releases"]:
        rel["assets"] = [a for a in rel["assets"] if a["id"] != aid]
    save()
    print("{}")
else:
    sys.exit(f"stub gh: unhandled {method} {endpoint}")
PY

cat > "$work/stub-gh-bin/curl" <<'PY'
#!/usr/bin/env python3
import json, os, sys

state_file = os.environ["STUB_GH_STATE"]
args = sys.argv[1:]
data_file = None
url = args[-1]
for i, a in enumerate(args):
    if a == "--data-binary":
        data_file = args[i + 1].lstrip("@")

with open(state_file, "r", encoding="utf-8") as f:
    st = json.load(f)

# https://uploads.example.test/releases/<rid>/assets?name=<name>
rid = int(url.split("/releases/")[1].split("/")[0])
name = url.split("name=")[1]
size = os.path.getsize(data_file)
rel = next(r for r in st["releases"] if r["id"] == rid)
aid = st["next_id"]; st["next_id"] += 1
rel["assets"].append({"id": aid, "name": name, "size": size})
with open(state_file, "w", encoding="utf-8") as f:
    json.dump(st, f)
print("{}")
PY
chmod 0755 "$work/stub-gh-bin/gh" "$work/stub-gh-bin/curl"

stub_state="$work/gh-state/state.json"
stub_env() {
  PATH="$work/stub-gh-bin:$PATH" STUB_GH_STATE="$stub_state" GH_TOKEN="stub-token" "$@"
}

# 5a. Lightweight + annotated tag resolution, moving-ref refusal, and prefix-list refusal.
cat > "$stub_state" <<'JSON'
{
  "next_id": 100,
  "refs": {
    "v0.1.0": {"ref": "refs/tags/v0.1.0", "object": {"type": "tag", "sha": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}},
    "v0.1.1": [{"ref": "refs/tags/v0.1.1-rc1", "object": {"type": "commit", "sha": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}}]
  },
  "tags": {
    "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa": {"object": {"type": "commit", "sha": "1111111111111111111111111111111111111111"}}
  },
  "releases": []
}
JSON

stub_env "$pub_script" verify-tag-ref --repo owner/repo --tag v0.1.0 --commit 1111111111111111111111111111111111111111 >/dev/null
ok "publish-release verify-tag-ref resolves annotated tag"

expect_fail "publish-release verify-tag-ref refuses moving ref" "refusing moving ref" \
  env PATH="$work/stub-gh-bin:$PATH" STUB_GH_STATE="$stub_state" GH_TOKEN="stub-token" \
  "$pub_script" verify-tag-ref --repo owner/repo --tag v0.1.0 --commit 2222222222222222222222222222222222222222

expect_fail "publish-release verify-tag-ref refuses prefix-matched tag list" "exact tag ref refs/tags/v0\.1\.1 not found" \
  env PATH="$work/stub-gh-bin:$PATH" STUB_GH_STATE="$stub_state" GH_TOKEN="stub-token" \
  "$pub_script" verify-tag-ref --repo owner/repo --tag v0.1.1 --commit bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb

# 5b. Refuse mismatched draft, multi-draft ambiguity, then resume matching draft (clearing stale asset) & publish atomically, then refuse rerun.
cat > "$stub_state" <<'JSON'
{
  "next_id": 200,
  "refs": {
    "v0.1.0": {"ref": "refs/tags/v0.1.0", "object": {"type": "commit", "sha": "1111111111111111111111111111111111111111"}}
  },
  "tags": {},
  "releases": [
    {"id": 10, "tag_name": "v0.1.0", "draft": true, "target_commitish": "9999999999999999999999999999999999999999", "assets": []}
  ]
}
JSON
expect_fail "publish-release refuses resuming mismatched-commit draft" "refusing to resume mismatched draft" \
  env PATH="$work/stub-gh-bin:$PATH" STUB_GH_STATE="$stub_state" GH_TOKEN="stub-token" \
  "$pub_script" publish --repo owner/repo --tag v0.1.0 --commit 1111111111111111111111111111111111111111 --dir "$work/pub"

cat > "$stub_state" <<'JSON'
{
  "next_id": 200,
  "refs": {
    "v0.1.0": {"ref": "refs/tags/v0.1.0", "object": {"type": "commit", "sha": "1111111111111111111111111111111111111111"}}
  },
  "tags": {},
  "releases": [
    {"id": 10, "tag_name": "v0.1.0", "draft": true, "target_commitish": "1111111111111111111111111111111111111111", "assets": []},
    {"id": 11, "tag_name": "v0.1.0", "draft": true, "target_commitish": "1111111111111111111111111111111111111111", "assets": []}
  ]
}
JSON
expect_fail "publish-release refuses ambiguous multiple drafts" "found 2 draft releases" \
  env PATH="$work/stub-gh-bin:$PATH" STUB_GH_STATE="$stub_state" GH_TOKEN="stub-token" \
  "$pub_script" check-unpublished --repo owner/repo --tag v0.1.0

cat > "$stub_state" <<'JSON'
{
  "next_id": 300,
  "refs": {
    "v0.1.0": {"ref": "refs/tags/v0.1.0", "object": {"type": "commit", "sha": "1111111111111111111111111111111111111111"}}
  },
  "tags": {},
  "releases": [
    {"id": 10, "tag_name": "v0.1.0", "draft": true, "target_commitish": "1111111111111111111111111111111111111111", "upload_url": "https://uploads.example.test/releases/10/assets{?name,label}", "assets": [{"id": 99, "name": "stale.tmp", "size": 5}]}
  ]
}
JSON
stub_env "$pub_script" publish --repo owner/repo --tag v0.1.0 --commit 1111111111111111111111111111111111111111 --dir "$work/pub" >/dev/null
python3 - "$stub_state" <<'PY'
import json, sys
st = json.load(open(sys.argv[1]))
assert len(st["releases"]) == 1
rel = st["releases"][0]
assert rel["draft"] is False and rel["tag_name"] == "v0.1.0"
names = sorted(a["name"] for a in rel["assets"])
assert names == ["SHA256SUMS", "install.sh", "kiln-linux-x86_64.tar.gz", "kiln-macos-arm64.tar.gz"], names
PY
ok "publish-release resumes matching draft, clears stale asset, and publishes atomically"

expect_fail "publish-release check-unpublished refuses already-published release" "refusing to replace published bytes" \
  env PATH="$work/stub-gh-bin:$PATH" STUB_GH_STATE="$stub_state" GH_TOKEN="stub-token" \
  "$pub_script" check-unpublished --repo owner/repo --tag v0.1.0

expect_fail "publish-release publish refuses replacing published release" "refusing to replace published bytes" \
  env PATH="$work/stub-gh-bin:$PATH" STUB_GH_STATE="$stub_state" GH_TOKEN="stub-token" \
  "$pub_script" publish --repo owner/repo --tag v0.1.0 --commit 1111111111111111111111111111111111111111 --dir "$work/pub"

# 6. macOS Developer ID signing, verification, and notarization contract tests.
expect_fail "verify-archive --require-developer-id refuses linux target" "only valid for --os macos" \
  "$rel" verify-archive --archive "$lin_tar" --os linux --arch x86_64 --version "$pkg_ver" --require-developer-id

expect_fail "verify-archive --require-developer-id refuses without --execute" "requires --execute on macOS" \
  "$rel" verify-archive --archive "$mac_tar" --os macos --arch arm64 --version "$pkg_ver" --require-developer-id

expect_fail "package refuses empty --sign-identity (no ad-hoc fallback)" "cannot be empty" \
  "$rel" package --os macos --arch arm64 --out "$work/out-sign" --sign-identity ""

expect_fail "package refuses ad-hoc --sign-identity '-'" "refusing ad hoc --sign-identity" \
  "$rel" package --os macos --arch arm64 --out "$work/out-sign" --sign-identity "-"

expect_fail "package refuses non-Developer-ID --sign-identity" "must name a 'Developer ID Application:' identity" \
  "$rel" package --os macos --arch arm64 --out "$work/out-sign" --sign-identity "Apple Development: Test (TEST123456)"

touch "$work/fake.keychain-db"
expect_fail "package refuses --sign-keychain without --sign-identity" "requires --sign-identity" \
  "$rel" package --os macos --arch arm64 --out "$work/out-sign" --sign-keychain "$work/fake.keychain-db"

expect_fail "package refuses missing --sign-keychain file" "missing signing keychain file" \
  "$rel" package --os macos --arch arm64 --out "$work/out-sign" \
  --sign-identity "Developer ID Application: Test (TEST123456)" --sign-keychain "$work/no-such.keychain-db"

expect_fail "package refuses --sign-identity on linux" "only valid for --os macos" \
  "$rel" package --os linux --arch x86_64 --out "$work/out-sign" \
  --sign-identity "Developer ID Application: Test (TEST123456)"

# Stub codesign, ditto, and xcrun to test every notarize-archive and signature verification path
# on both Linux and macOS.
mkdir -p "$work/stub-apple-bin"
cat > "$work/stub-apple-bin/codesign" <<'SH'
#!/bin/sh
target=""
for a in "$@"; do target="$a"; done
case "$(basename "$target")" in
  kiln-net) mode="${STUB_CODESIGN_HELPER_MODE:-${STUB_CODESIGN_MODE:-valid}}" ;;
  *) mode="${STUB_CODESIGN_MODE:-valid}" ;;
esac
if [ "${1:-}" = "--verify" ]; then
  [ "$mode" = "verify_fail" ] && { echo "invalid signature ($target)" >&2; exit 1; }
  echo "$4: valid on disk" >&2
  exit 0
fi
if [ "${1:-}" = "-dvv" ]; then
  case "$mode" in
    valid)
      cat >&2 <<'EOF'
Executable=/tmp/kiln
Identifier=kiln
Format=Mach-O thin (arm64)
CodeDirectory v=20500 size=1024 flags=0x10000(runtime) hashes=32+2 location=embedded
Signature size=8976
Authority=Developer ID Application: Solenes Inc. (TEAM123456)
Authority=Developer ID Certification Authority
Authority=Apple Root CA
Timestamp=30 Dec 2026 at 12:00:00
Info.plist=not bound
TeamIdentifier=TEAM123456
EOF
      ;;
    adhoc)
      cat >&2 <<'EOF'
Executable=/tmp/kiln
Identifier=kiln
Format=Mach-O thin (arm64)
CodeDirectory v=20400 size=512 flags=0x2(adhoc) hashes=16+2 location=embedded
Signature=adhoc
Info.plist=not bound
TeamIdentifier=not set
EOF
      ;;
    apple_dev)
      cat >&2 <<'EOF'
Executable=/tmp/kiln
Identifier=kiln
Format=Mach-O thin (arm64)
CodeDirectory v=20500 size=1024 flags=0x10000(runtime) hashes=32+2 location=embedded
Authority=Apple Development: Test (TEST123456)
Authority=Apple Worldwide Developer Relations Certification Authority
Authority=Apple Root CA
Timestamp=30 Dec 2026 at 12:00:00
TeamIdentifier=TEST123456
EOF
      ;;
    self_signed_dev_id)
      cat >&2 <<'EOF'
Executable=/tmp/kiln
Identifier=kiln
Format=Mach-O thin (arm64)
CodeDirectory v=20500 size=1024 flags=0x10000(runtime) hashes=32+2 location=embedded
Authority=Developer ID Application: Spoofed (TEAM123456)
Timestamp=30 Dec 2026 at 12:00:00
TeamIdentifier=TEAM123456
EOF
      ;;
    no_runtime)
      cat >&2 <<'EOF'
Executable=/tmp/kiln
Identifier=kiln
Format=Mach-O thin (arm64)
CodeDirectory v=20400 size=1024 flags=0x0(none) hashes=32+2 location=embedded
Authority=Developer ID Application: Solenes Inc. (TEAM123456)
Authority=Developer ID Certification Authority
Authority=Apple Root CA
Timestamp=30 Dec 2026 at 12:00:00
TeamIdentifier=TEAM123456
EOF
      ;;
    no_timestamp)
      cat >&2 <<'EOF'
Executable=/tmp/kiln
Identifier=kiln
Format=Mach-O thin (arm64)
CodeDirectory v=20500 size=1024 flags=0x10000(runtime) hashes=32+2 location=embedded
Authority=Developer ID Application: Solenes Inc. (TEAM123456)
Authority=Developer ID Certification Authority
Authority=Apple Root CA
Signed Time=30 Dec 2026 at 12:00:00
TeamIdentifier=TEAM123456
EOF
      ;;
  esac
  exit 0
fi
echo "stub codesign: unexpected args: $*" >&2
exit 2
SH

cat > "$work/stub-apple-bin/ditto" <<'SH'
#!/bin/sh
printf 'ditto:%s\n' "$*" >> "$STUB_APPLE_LOG"
src=""
out=""
for a in "$@"; do src="$out"; out="$a"; done
if [ -d "$src" ]; then
  printf 'ditto-files:%s\n' "$(cd "$src" && ls -1 | tr '\n' ',' | sed 's/,$//')" >> "$STUB_APPLE_LOG"
fi
printf 'PK-stub-zip' > "$out"
SH

cat > "$work/stub-apple-bin/xcrun" <<'SH'
#!/bin/sh
printf 'xcrun:%s\n' "$*" >> "$STUB_APPLE_LOG"
if [ "${1:-}" = "notarytool" ] && [ "${2:-}" = "submit" ]; then
  case "${STUB_NOTARY_MODE:-accepted}" in
    accepted)
      printf '{"id":"sub-1111-2222","status":"Accepted","message":"Processing complete"}\n'
      exit 0
      ;;
    invalid)
      printf '{"id":"sub-bad-9999","status":"Invalid","message":"Processing complete"}\n'
      exit 0
      ;;
    invalid_nonzero)
      printf '{"id":"sub-bad-8888","status":"Invalid","message":"Submission rejected"}\n'
      exit 1
      ;;
    auth_fail)
      echo "Error: HTTP status code: 401. Invalid credentials." >&2
      exit 1
      ;;
  esac
fi
if [ "${1:-}" = "notarytool" ] && [ "${2:-}" = "log" ]; then
  printf '{"status":"Invalid","issues":[{"severity":"error","message":"The binary is not signed with a valid Developer ID certificate."}]}\n'
  exit 0
fi
echo "stub xcrun: unexpected args: $*" >&2
exit 2
SH
chmod 0755 "$work/stub-apple-bin/codesign" "$work/stub-apple-bin/ditto" "$work/stub-apple-bin/xcrun"

notary_key="$work/AuthKey_TESTKEY123.p8"
printf -- '-----BEGIN PRIVATE KEY-----\nstub\n-----END PRIVATE KEY-----\n' > "$notary_key"
: > "$work/empty.p8"
apple_log="$work/apple.log"

expect_fail "notarize-archive refuses empty notary key file" "missing or empty notary key file" \
  env PATH="$work/stub-apple-bin:$PATH" STUB_APPLE_LOG="$apple_log" \
  "$rel" notarize-archive --archive "$mac_tar" --notary-key "$work/empty.p8" \
  --notary-key-id TESTKEY123 --notary-issuer 00000000-0000-0000-0000-000000000000

expect_fail "notarize-archive refuses missing --notary-key-id" "--notary-key-id is required" \
  env PATH="$work/stub-apple-bin:$PATH" STUB_APPLE_LOG="$apple_log" \
  "$rel" notarize-archive --archive "$mac_tar" --notary-key "$notary_key" \
  --notary-key-id "" --notary-issuer 00000000-0000-0000-0000-000000000000

expect_fail "notarize-archive refuses missing --notary-issuer" "--notary-issuer is required" \
  env PATH="$work/stub-apple-bin:$PATH" STUB_APPLE_LOG="$apple_log" \
  "$rel" notarize-archive --archive "$mac_tar" --notary-key "$notary_key" \
  --notary-key-id TESTKEY123 --notary-issuer ""

printf '0000000000000000000000000000000000000000000000000000000000000000  kiln-macos-arm64.tar.gz\n' > "$work/bad-mac.sha256"
expect_fail "notarize-archive refuses bad archive checksum" "checksum mismatch" \
  env PATH="$work/stub-apple-bin:$PATH" STUB_APPLE_LOG="$apple_log" \
  "$rel" notarize-archive --archive "$mac_tar" --checksum-file "$work/bad-mac.sha256" \
  --notary-key "$notary_key" --notary-key-id TESTKEY123 --notary-issuer 00000000-0000-0000-0000-000000000000

for bad_sig in adhoc apple_dev self_signed_dev_id no_runtime no_timestamp verify_fail; do
  : > "$apple_log"
  expect_fail "notarize-archive refuses invalid signature mode: $bad_sig" "" \
    env PATH="$work/stub-apple-bin:$PATH" STUB_APPLE_LOG="$apple_log" STUB_CODESIGN_MODE="$bad_sig" \
    "$rel" notarize-archive --archive "$mac_tar" --checksum-file "$mac_tar.sha256" \
    --notary-key "$notary_key" --notary-key-id TESTKEY123 --notary-issuer 00000000-0000-0000-0000-000000000000
  if grep -q '^xcrun:' "$apple_log"; then
    fail "notarize-archive called xcrun despite invalid signature ($bad_sig)"
  fi
done
ok "notarize-archive never calls notarytool on invalid/ad-hoc signatures"

for bad_sig in adhoc no_runtime no_timestamp verify_fail; do
  : > "$apple_log"
  expect_fail "notarize-archive refuses invalid kiln-net signature even when kiln is valid ($bad_sig)" "" \
    env PATH="$work/stub-apple-bin:$PATH" STUB_APPLE_LOG="$apple_log" STUB_CODESIGN_MODE=valid STUB_CODESIGN_HELPER_MODE="$bad_sig" \
    "$rel" notarize-archive --archive "$mac_tar" --checksum-file "$mac_tar.sha256" \
    --notary-key "$notary_key" --notary-key-id TESTKEY123 --notary-issuer 00000000-0000-0000-0000-000000000000
  if grep -q '^xcrun:' "$apple_log"; then
    fail "notarize-archive called xcrun despite invalid kiln-net signature ($bad_sig)"
  fi
done
ok "notarize-archive never calls notarytool when bin/kiln-net fails Developer ID checks"

: > "$apple_log"
expect_fail "notarize-archive fails on wrong Apple credentials (HTTP 401)" "notarytool submit failed" \
  env PATH="$work/stub-apple-bin:$PATH" STUB_APPLE_LOG="$apple_log" STUB_CODESIGN_MODE=valid STUB_NOTARY_MODE=auth_fail \
  "$rel" notarize-archive --archive "$mac_tar" --checksum-file "$mac_tar.sha256" \
  --notary-key "$notary_key" --notary-key-id TESTKEY123 --notary-issuer 00000000-0000-0000-0000-000000000000

: > "$apple_log"
expect_fail "notarize-archive fails on Invalid notarization and prints Apple log" "valid Developer ID certificate" \
  env PATH="$work/stub-apple-bin:$PATH" STUB_APPLE_LOG="$apple_log" STUB_CODESIGN_MODE=valid STUB_NOTARY_MODE=invalid \
  "$rel" notarize-archive --archive "$mac_tar" --checksum-file "$mac_tar.sha256" \
  --notary-key "$notary_key" --notary-key-id TESTKEY123 --notary-issuer 00000000-0000-0000-0000-000000000000

: > "$apple_log"
expect_fail "notarize-archive preserves JSON and fetches Apple log on non-zero exit" "valid Developer ID certificate" \
  env PATH="$work/stub-apple-bin:$PATH" STUB_APPLE_LOG="$apple_log" STUB_CODESIGN_MODE=valid STUB_NOTARY_MODE=invalid_nonzero \
  "$rel" notarize-archive --archive "$mac_tar" --checksum-file "$mac_tar.sha256" \
  --notary-key "$notary_key" --notary-key-id TESTKEY123 --notary-issuer 00000000-0000-0000-0000-000000000000

: > "$apple_log"
info_out="$work/build-info.txt"
: > "$info_out"
notary_out="$(env PATH="$work/stub-apple-bin:$PATH" STUB_APPLE_LOG="$apple_log" STUB_CODESIGN_MODE=valid STUB_NOTARY_MODE=accepted \
  "$rel" notarize-archive --archive "$mac_tar" --checksum-file "$mac_tar.sha256" \
  --notary-key "$notary_key" --notary-key-id TESTKEY123 --notary-issuer 00000000-0000-0000-0000-000000000000 \
  --info-file "$info_out")"
printf '%s\n' "$notary_out" | grep -q '^CodeDirectory v=20500 ' \
  || fail "notarize-archive Codesign info missing CodeDirectory line: $notary_out"
printf '%s\n' "$notary_out" | grep -q 'Signing mode: Developer ID (Developer ID Application: Solenes Inc. (TEAM123456), team=TEAM123456, flags=runtime, timestamp=30 Dec 2026 at 12:00:00)' \
  || fail "notarize-archive missing Developer ID summary: $notary_out"
printf '%s\n' "$notary_out" | grep -q 'notarization: Accepted (submission sub-1111-2222)' \
  || fail "notarize-archive missing Accepted summary: $notary_out"
grep -q 'notarization: Accepted (submission sub-1111-2222)' "$info_out" \
  || fail "notarize-archive did not record result in --info-file"
grep -q '^ditto:-c -k --norsrc ' "$apple_log" \
  || fail "notarize-archive did not invoke ditto with --norsrc"
grep -q '^ditto-files:kiln,kiln-net$' "$apple_log" \
  || fail "notarize-archive did not stage both kiln and kiln-net for notarization: $(cat "$apple_log")"
grep -q '^xcrun:notarytool submit .* --key .* --key-id TESTKEY123 --issuer 00000000-0000-0000-0000-000000000000 --wait --timeout 15m --output-format json' "$apple_log" \
  || fail "notarize-archive did not pass expected flags to notarytool"
ok "notarize-archive verifies Developer ID signatures on kiln and kiln-net, zips both with --norsrc, submits, and records Accepted"

# On macOS, verify against real Apple codesign that an ad-hoc Mach-O binary is clearly reported
# in default mode and refused when --require-developer-id is set.
if [ "$host_s/$host_m" = "Darwin/arm64" ]; then
  mkdir -p "$work/real-mac/bin"
  cat > "$work/real-mac/kiln.c" <<EOF
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
int main(int argc, char **argv) {
  if (argc > 1 && strcmp(argv[1], "--version") == 0) {
    printf("kiln $pkg_ver\n");
    return 0;
  }
  fprintf(stderr, "This machine has not joined a kiln server\n");
  char *cargo = getenv("KILN_CARGO");
  if (cargo && argc > 1) {
    argv[1] = cargo;
    execv(cargo, &argv[1]);
  }
  return 1;
}
EOF
  /usr/bin/clang -arch arm64 -o "$work/real-mac/bin/kiln" "$work/real-mac/kiln.c"
  codesign --force --sign - --timestamp=none "$work/real-mac/bin/kiln"
  cat > "$work/real-mac/kiln-net.c" <<'EOF'
#include <stdio.h>
#include <string.h>
int main(int argc, char **argv) {
  if (argc > 1 && strcmp(argv[1], "key") == 0 && argc > 2) {
    FILE *f = fopen(argv[2], "wb");
    if (!f) return 1;
    for (int i = 0; i < 32; i++) fputc(0, f);
    fclose(f);
    printf("0000000000000000000000000000000000000000000000000000000000000000\n");
    return 0;
  }
  printf("kiln-net stub\n");
  return 0;
}
EOF
  /usr/bin/clang -arch arm64 -o "$work/real-mac/bin/kiln-net" "$work/real-mac/kiln-net.c"
  codesign --force --sign - --timestamp=none "$work/real-mac/bin/kiln-net"
  cp "$repo/bin/cargo" "$work/real-mac/bin/cargo"
  cp "$repo/LICENSE" "$work/real-mac/LICENSE"
  cp "$repo/THIRD-PARTY-NOTICES.md" "$work/real-mac/THIRD-PARTY-NOTICES.md"
  printf '{"version":"%s","os":"macos","arch":"arm64"}\n' "$pkg_ver" > "$work/real-mac/release.json"
  chmod 0755 "$work/real-mac/bin/kiln" "$work/real-mac/bin/kiln-net" "$work/real-mac/bin/cargo"
  chmod 0644 "$work/real-mac/LICENSE" "$work/real-mac/THIRD-PARTY-NOTICES.md" "$work/real-mac/release.json"
  real_mac_tar="$work/real-adhoc-macos.tar.gz"
  tar --format ustar --no-xattrs --uid 0 --gid 0 --uname "" --gname "" -czf "$real_mac_tar" -C "$work/real-mac" \
    LICENSE THIRD-PARTY-NOTICES.md bin/cargo bin/kiln bin/kiln-net release.json

  adhoc_out="$("$rel" verify-archive --archive "$real_mac_tar" --os macos --arch arm64 --version "$pkg_ver" --execute)"
  printf '%s\n' "$adhoc_out" | grep -q 'Signing mode: ad-hoc (not signed with Developer ID; not notarized)' \
    || fail "real macOS verify-archive did not label ad-hoc signature clearly: $adhoc_out"
  ok "real macOS verify-archive accepts ad-hoc binary and labels it clearly"

  expect_fail "real macOS verify-archive --require-developer-id refuses ad-hoc binary" "ad-hoc signed" \
    "$rel" verify-archive --archive "$real_mac_tar" --os macos --arch arm64 --version "$pkg_ver" --execute --require-developer-id
fi

# 7. Apple signing composite action and workflow secret-isolation checks.
python3 - "$repo" "$work" <<'PY'
import os, re, stat, subprocess, sys

repo, work = sys.argv[1:3]
ci_path = os.path.join(repo, ".github/workflows/ci.yml")
rel_path = os.path.join(repo, ".github/workflows/release.yml")
act_path = os.path.join(repo, ".github/actions/apple-signing/action.yml")

ci = open(ci_path, encoding="utf-8").read()
rel = open(rel_path, encoding="utf-8").read()
act = open(act_path, encoding="utf-8").read()

# CI (which runs on pull_request) must never reference Apple signing secrets.
if "APPLE_" in ci or "apple-signing" in ci:
    sys.exit("ci.yml must not reference Apple signing secrets or the apple-signing action")

# Release workflow must never run on pull requests, and must support tag push + workflow_dispatch.
on_block = re.search(r"^on:\n((?:[ \t]+.*\n|\n)*)", rel, re.M)
assert on_block, "release.yml missing on: block"
on_text = on_block.group(1)
if "pull_request" in on_text:
    sys.exit("release.yml must never trigger on pull_request or pull_request_target")
if "tags:" not in on_text or "workflow_dispatch:" not in on_text:
    sys.exit("release.yml must support both tag push and workflow_dispatch")

# Split release.yml into job sections.
jobs_idx = rel.index("\njobs:\n") + len("\njobs:\n")
jobs_text = rel[jobs_idx:]
job_matches = list(re.finditer(r"^  ([a-zA-Z0-9_-]+):\n", jobs_text, re.M))
jobs = {}
for idx, m in enumerate(job_matches):
    start = m.end()
    end = job_matches[idx + 1].start() if idx + 1 < len(job_matches) else len(jobs_text)
    jobs[m.group(1)] = jobs_text[start:end]

for non_mac_job in ("prepare", "build-linux", "publish"):
    assert non_mac_job in jobs, f"release.yml missing job {non_mac_job}"
    if "secrets.APPLE_" in jobs[non_mac_job]:
        sys.exit(f"release.yml job {non_mac_job} must not access APPLE_* secrets")

# Publish must only run on successful tag push in release mode.
pub_if = re.search(r"^    if:\s*(.+)$", jobs["publish"], re.M)
assert pub_if, "release.yml publish job missing if: guard"
pub_cond = pub_if.group(1)
for required_expr in ("success()", "github.event_name == 'push'", "needs.prepare.outputs.mode == 'release'"):
    if required_expr not in pub_cond:
        sys.exit(f"release.yml publish if: guard missing {required_expr!r}: {pub_cond}")

# Inside build-macos, scope secrets strictly to the steps that need them, and require always() cleanup.
mac_job = jobs["build-macos"]
steps_pos = mac_job.index("\n    steps:\n")
mac_header = mac_job[:steps_pos]
if "secrets.APPLE_" in mac_header:
    sys.exit("release.yml build-macos job header must not reference APPLE_* secrets")
mac_steps_text = mac_job[steps_pos + len("\n    steps:\n"):]
step_matches = list(re.finditer(r"^      - ", mac_steps_text, re.M))
steps = {}
for idx, m in enumerate(step_matches):
    start = m.start()
    end = step_matches[idx + 1].start() if idx + 1 < len(step_matches) else len(mac_steps_text)
    block = mac_steps_text[start:end]
    nm = re.search(r"^      - name:\s*(.+)$", block, re.M)
    step_name = nm.group(1).strip() if nm else f"<unnamed-step-{idx}>"
    steps[step_name] = block

for step_name, body in steps.items():
    found = set(re.findall(r"secrets\.(APPLE_[A-Z0-9_]+)", body))
    if not found:
        continue
    if step_name == "Import Apple signing credentials":
        expected = {"APPLE_CERTIFICATE", "APPLE_CERTIFICATE_PASSWORD", "APPLE_API_KEY", "APPLE_API_KEY_P8", "APPLE_API_ISSUER"}
        if found != expected:
            sys.exit(f"unexpected secrets in '{step_name}': {sorted(found)}")
    elif step_name == "Notarize macOS archive":
        expected = {"APPLE_API_KEY", "APPLE_API_ISSUER"}
        if found != expected:
            sys.exit(f"unexpected secrets in '{step_name}': {sorted(found)}")
    else:
        sys.exit(f"release.yml step '{step_name}' must not receive Apple secrets: {sorted(found)}")

cleanup_body = steps.get("Clean up Apple signing credentials", "")
assert cleanup_body, "release.yml missing 'Clean up Apple signing credentials' step"
for token in ("if: always()", "delete-keychain", "apple-certificate.p12", "notary-api-key.p8", "NOTARY_API_KEY_PATH"):
    if token not in cleanup_body:
        sys.exit(f"release.yml cleanup step missing {token!r}")

# Extract the real bash script from .github/actions/apple-signing/action.yml and execute it against
# missing secrets, failing keychain import, bad identity count, and happy paths (empty + non-empty keychains).
m = re.search(r"      run: \|\n((?:        .*(?:\n|$)|\n)+)", act)
assert m, "could not extract run script from apple-signing/action.yml"
script_lines = [line[8:] if line.startswith("        ") else "" for line in m.group(1).splitlines()]
action_script = os.path.join(work, "apple-signing-run.sh")
with open(action_script, "w", encoding="utf-8") as f:
    f.write("#!/usr/bin/env bash\n" + "\n".join(script_lines) + "\n")
os.chmod(action_script, 0o755)

stub_sec_dir = os.path.join(work, "stub-sec-bin")
os.makedirs(stub_sec_dir, exist_ok=True)
stub_sec = os.path.join(stub_sec_dir, "security")
with open(stub_sec, "w", encoding="utf-8") as f:
    f.write("""#!/bin/sh
case "$1" in
  import)
    if [ "${STUB_SEC_FAIL_IMPORT:-0}" = "1" ]; then
      echo "security: SecKeychainItemImport: MAC verification failed during PKCS12 import (wrong password?)" >&2
      exit 1
    fi
    ;;
  list-keychains)
    if [ "${STUB_SEC_EMPTY_KC:-0}" = "0" ] && [ "$#" -le 3 ]; then
      echo '    "/Users/runner/Library/Keychains/login.keychain-db"'
    fi
    ;;
  find-identity)
    case "${STUB_SEC_ID_MODE:-one}" in
      one)
        echo '  1) AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA "Developer ID Application: Solenes Inc. (TEAM123456)"'
        ;;
      none)
        echo '  1) BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB "Apple Development: Test (TEST123456)"'
        ;;
      two)
        echo '  1) AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA "Developer ID Application: Solenes Inc. (TEAM123456)"'
        echo '  2) CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC "Developer ID Application: Solenes Inc. (TEAM123456)"'
        ;;
    esac
    ;;
esac
exit 0
""")
os.chmod(stub_sec, 0o755)

base_env = {
    "PATH": stub_sec_dir + ":" + os.environ["PATH"],
    "APPLE_CERTIFICATE": "ZmFrZS1wMTI=",
    "APPLE_CERTIFICATE_PASSWORD": "pw",
    "APPLE_API_KEY": "KEY1234567",
    "APPLE_API_KEY_P8": "ZmFrZS1wOA==",
    "APPLE_API_ISSUER": "00000000-0000-0000-0000-000000000000",
}

for missing in ("APPLE_CERTIFICATE", "APPLE_CERTIFICATE_PASSWORD", "APPLE_API_KEY", "APPLE_API_KEY_P8", "APPLE_API_ISSUER"):
    rtmp = os.path.join(work, f"rtmp-missing-{missing}")
    os.makedirs(rtmp, exist_ok=True)
    gh_out = os.path.join(rtmp, "gh-out")
    open(gh_out, "w").close()
    env = dict(base_env, RUNNER_TEMP=rtmp, GITHUB_OUTPUT=gh_out)
    env[missing] = ""
    res = subprocess.run(["bash", action_script], env=env, capture_output=True, text=True)
    if res.returncode == 0 or f"Missing required secret: {missing}" not in res.stderr:
        sys.exit(f"apple-signing action did not fail cleanly on missing {missing}: rc={res.returncode} stderr={res.stderr!r}")

# Wrong certificate password: security import fails, .p12 is removed by trap, and cleanup paths were emitted.
rtmp = os.path.join(work, "rtmp-bad-pw")
os.makedirs(rtmp, exist_ok=True)
gh_out = os.path.join(rtmp, "gh-out")
open(gh_out, "w").close()
env = dict(base_env, RUNNER_TEMP=rtmp, GITHUB_OUTPUT=gh_out, STUB_SEC_FAIL_IMPORT="1")
res = subprocess.run(["bash", action_script], env=env, capture_output=True, text=True)
if res.returncode == 0:
    sys.exit("apple-signing action unexpectedly succeeded when security import failed")
if os.path.exists(os.path.join(rtmp, "apple-certificate.p12")):
    sys.exit("apple-signing action left apple-certificate.p12 behind after import failure")
out_text = open(gh_out, encoding="utf-8").read()
if "keychain=" not in out_text or "notary-key-path=" not in out_text:
    sys.exit(f"apple-signing action did not emit cleanup paths before import failure: {out_text!r}")
if "KEY1234567" in out_text:
    sys.exit("apple-signing action must not embed APPLE_API_KEY in GITHUB_OUTPUT")

# Missing or ambiguous Developer ID identity must fail cleanly.
for id_mode in ("none", "two"):
    rtmp = os.path.join(work, f"rtmp-id-{id_mode}")
    os.makedirs(rtmp, exist_ok=True)
    gh_out = os.path.join(rtmp, "gh-out")
    open(gh_out, "w").close()
    env = dict(base_env, RUNNER_TEMP=rtmp, GITHUB_OUTPUT=gh_out, STUB_SEC_ID_MODE=id_mode)
    res = subprocess.run(["bash", action_script], env=env, capture_output=True, text=True)
    if res.returncode == 0 or "Expected exactly 1 Developer ID Application identity" not in res.stderr:
        sys.exit(f"apple-signing action did not reject id_mode={id_mode}: rc={res.returncode} stderr={res.stderr!r}")

# Happy paths with both non-empty and empty existing user keychains (guards bash 3.2 empty-array set -u).
for empty_kc in ("0", "1"):
    rtmp = os.path.join(work, f"rtmp-ok-{empty_kc}")
    os.makedirs(rtmp, exist_ok=True)
    gh_out = os.path.join(rtmp, "gh-out")
    open(gh_out, "w").close()
    env = dict(base_env, RUNNER_TEMP=rtmp, GITHUB_OUTPUT=gh_out, STUB_SEC_EMPTY_KC=empty_kc)
    res = subprocess.run(["bash", action_script], env=env, capture_output=True, text=True)
    if res.returncode != 0:
        sys.exit(f"apple-signing action failed on happy path (empty_kc={empty_kc}): stderr={res.stderr!r}")
    if os.path.exists(os.path.join(rtmp, "apple-certificate.p12")):
        sys.exit("apple-signing action left apple-certificate.p12 behind after success")
    if not os.path.isfile(os.path.join(rtmp, "notary-api-key.p8")):
        sys.exit("apple-signing action did not write notary-api-key.p8")
    out_text = open(gh_out, encoding="utf-8").read()
    if "identity=Developer ID Application: Solenes Inc. (TEAM123456)" not in out_text:
        sys.exit(f"apple-signing action missing identity output: {out_text!r}")
PY
ok "workflows isolate Apple secrets from PRs/non-signing steps, fail on bad credentials, and clean up on failure"

# 8. Third-party notices generator contract tests (offline stub cargo metadata: verifies runtime-only
# filtering, copyright notice extraction, email stripping from Cargo.toml authors, --write/--check
# round-trip, drift refusal, missing-notice refusal, Apache-2.0 NOTICE refusal, missing license
# heading refusal, and uncovered SPDX refusal without needing real CARGO_HOME or network access).
notices_script="$repo/scripts/kiln-net-notices.py"
[ -x "$notices_script" ] || fail "missing executable $notices_script"

mkdir -p "$work/stub-cargo-bin" "$work/notices-fixture/crates/alpha" \
  "$work/notices-fixture/crates/beta" "$work/notices-fixture/crates/gamma" \
  "$work/notices-fixture/crates/nonotice"
cat > "$work/notices-fixture/crates/alpha/LICENSE" <<'LIC'
Copyright (c) 2020 Alpha Contributors
Copyright 2024 Example Org. All rights reserved.
LIC
touch "$work/notices-fixture/crates/alpha/Cargo.toml" \
  "$work/notices-fixture/crates/beta/Cargo.toml" \
  "$work/notices-fixture/crates/gamma/Cargo.toml" \
  "$work/notices-fixture/crates/nonotice/Cargo.toml"

cat > "$work/stub-cargo-bin/cargo" <<'PY'
#!/usr/bin/env python3
import json, os, sys

crates_dir = os.environ["STUB_CRATES_DIR"]
bad_lic = os.environ.get("STUB_CARGO_BAD_LIC", "")
no_notice = os.environ.get("STUB_CARGO_NO_NOTICE", "") == "1"

alpha_manifest = os.path.join(crates_dir, "nonotice" if no_notice else "alpha", "Cargo.toml")
beta_manifest = os.path.join(crates_dir, "beta", "Cargo.toml")
gamma_manifest = os.path.join(crates_dir, "gamma", "Cargo.toml")

meta = {
    "packages": [
        {"id": "root#0.1.0", "name": "kiln-net", "version": "0.1.0", "license": "MIT", "manifest_path": os.path.join(crates_dir, "Cargo.toml"), "targets": [{"kind": ["bin"]}]},
        {"id": "alpha#1.2.3", "name": "alpha", "version": "1.2.3", "license": bad_lic or "Apache-2.0 AND ISC", "authors": [], "manifest_path": alpha_manifest, "targets": [{"kind": ["lib"]}]},
        {"id": "beta#2.0.0", "name": "beta", "version": "2.0.0", "license": "MIT OR Apache-2.0", "authors": [], "manifest_path": beta_manifest, "targets": [{"kind": ["lib"]}]},
        {"id": "gamma#0.5.0", "name": "gamma", "version": "0.5.0", "license": "MIT", "authors": ["Jane Doe <jane@example.com>"], "manifest_path": gamma_manifest, "targets": [{"kind": ["lib"]}]},
        {"id": "pm#0.1.0", "name": "pm-macro", "version": "0.1.0", "license": "MIT", "authors": [], "manifest_path": gamma_manifest, "targets": [{"kind": ["proc-macro"]}]},
        {"id": "pm-dep#0.2.0", "name": "pm-only-dep", "version": "0.2.0", "license": "MIT", "authors": [], "manifest_path": gamma_manifest, "targets": [{"kind": ["lib"]}]},
        {"id": "bdep#0.3.0", "name": "build-only", "version": "0.3.0", "license": "MIT", "authors": [], "manifest_path": gamma_manifest, "targets": [{"kind": ["lib"]}]},
        {"id": "ddep#0.4.0", "name": "dev-only", "version": "0.4.0", "license": "MIT", "authors": [], "manifest_path": gamma_manifest, "targets": [{"kind": ["lib"]}]},
    ],
    "resolve": {
        "root": "root#0.1.0",
        "nodes": [
            {
                "id": "root#0.1.0",
                "deps": [
                    {"pkg": "alpha#1.2.3", "dep_kinds": [{"kind": None}]},
                    {"pkg": "beta#2.0.0", "dep_kinds": [{"kind": None}]},
                    {"pkg": "gamma#0.5.0", "dep_kinds": [{"kind": None}]},
                    {"pkg": "pm#0.1.0", "dep_kinds": [{"kind": None}]},
                    {"pkg": "bdep#0.3.0", "dep_kinds": [{"kind": "build"}]},
                    {"pkg": "ddep#0.4.0", "dep_kinds": [{"kind": "dev"}]},
                ],
            },
            {"id": "alpha#1.2.3", "deps": []},
            {"id": "beta#2.0.0", "deps": []},
            {"id": "gamma#0.5.0", "deps": []},
            {"id": "pm#0.1.0", "deps": [{"pkg": "pm-dep#0.2.0", "dep_kinds": [{"kind": None}]}]},
            {"id": "pm-dep#0.2.0", "deps": []},
            {"id": "bdep#0.3.0", "deps": []},
            {"id": "ddep#0.4.0", "deps": []},
        ],
    },
}
print(json.dumps(meta))
PY
chmod 0755 "$work/stub-cargo-bin/cargo"
touch "$work/notices-fixture/Cargo.toml"
cat > "$work/notices-fixture/THIRD-PARTY-NOTICES.md" <<'MD'
# Third-Party Notices

<!-- BEGIN KILN-NET CRATES (generated by scripts/kiln-net-notices.py from net/Cargo.lock) -->
<!-- END KILN-NET CRATES -->

## MIT License
## Apache License 2.0
## ISC License
MD

env PATH="$work/stub-cargo-bin:$PATH" STUB_CRATES_DIR="$work/notices-fixture/crates" \
  "$notices_script" --write \
  --manifest "$work/notices-fixture/Cargo.toml" \
  --notices "$work/notices-fixture/THIRD-PARTY-NOTICES.md" >/dev/null
grep -q '| `alpha` | `1.2.3` | `Apache-2.0 AND ISC` |' "$work/notices-fixture/THIRD-PARTY-NOTICES.md" \
  || fail "kiln-net-notices.py did not emit linked runtime crate alpha"
grep -q 'Copyright (c) 2020 Alpha Contributors' "$work/notices-fixture/THIRD-PARTY-NOTICES.md" \
  || fail "kiln-net-notices.py did not extract license file copyright line for alpha"
grep -q 'Copyright 2024 Example Org\. All rights reserved\.' "$work/notices-fixture/THIRD-PARTY-NOTICES.md" \
  || fail "kiln-net-notices.py did not extract second copyright line for alpha"
grep -q -- '- `gamma`: Copyright Jane Doe$' "$work/notices-fixture/THIRD-PARTY-NOTICES.md" \
  || fail "kiln-net-notices.py did not strip email from Cargo.toml authors for gamma"
if grep -q 'jane@example.com' "$work/notices-fixture/THIRD-PARTY-NOTICES.md"; then
  fail "kiln-net-notices.py leaked Cargo.toml author email address"
fi
for excluded in pm-macro pm-only-dep build-only dev-only; do
  if grep -q "$excluded" "$work/notices-fixture/THIRD-PARTY-NOTICES.md"; then
    fail "kiln-net-notices.py unexpectedly included non-runtime crate $excluded"
  fi
done
env PATH="$work/stub-cargo-bin:$PATH" STUB_CRATES_DIR="$work/notices-fixture/crates" \
  "$notices_script" --check \
  --manifest "$work/notices-fixture/Cargo.toml" \
  --notices "$work/notices-fixture/THIRD-PARTY-NOTICES.md" >/dev/null
ok "kiln-net-notices.py writes linked runtime crates and copyright notices, strips Cargo.toml emails, and passes --check"

sed 's/| `alpha` |/| `alpha-stale` |/' "$work/notices-fixture/THIRD-PARTY-NOTICES.md" > "$work/stale-notices.md"
expect_fail "kiln-net-notices.py --check refuses stale crate table" "out of date with net/Cargo\.lock" \
  env PATH="$work/stub-cargo-bin:$PATH" STUB_CRATES_DIR="$work/notices-fixture/crates" "$notices_script" --check \
  --manifest "$work/notices-fixture/Cargo.toml" --notices "$work/stale-notices.md"

expect_fail "kiln-net-notices.py --check refuses non-Apache-2.0 crate with no copyright notice" "has no copyright notice" \
  env PATH="$work/stub-cargo-bin:$PATH" STUB_CRATES_DIR="$work/notices-fixture/crates" STUB_CARGO_NO_NOTICE=1 \
  "$notices_script" --check --manifest "$work/notices-fixture/Cargo.toml" \
  --notices "$work/notices-fixture/THIRD-PARTY-NOTICES.md"

printf 'Upstream attribution\n' > "$work/notices-fixture/crates/beta/NOTICE"
expect_fail "kiln-net-notices.py --check refuses unhandled Apache-2.0 NOTICE file" "ships upstream NOTICE file" \
  env PATH="$work/stub-cargo-bin:$PATH" STUB_CRATES_DIR="$work/notices-fixture/crates" \
  "$notices_script" --check --manifest "$work/notices-fixture/Cargo.toml" \
  --notices "$work/notices-fixture/THIRD-PARTY-NOTICES.md"
rm -f "$work/notices-fixture/crates/beta/NOTICE"

grep -v '^## ISC License$' "$work/notices-fixture/THIRD-PARTY-NOTICES.md" > "$work/missing-lic-notices.md"
expect_fail "kiln-net-notices.py --check refuses missing required license text" "uncovered third-party crate licenses" \
  env PATH="$work/stub-cargo-bin:$PATH" STUB_CRATES_DIR="$work/notices-fixture/crates" "$notices_script" --check \
  --manifest "$work/notices-fixture/Cargo.toml" --notices "$work/missing-lic-notices.md"

expect_fail "kiln-net-notices.py --check refuses uncovered SPDX license" "uncovered third-party crate licenses" \
  env PATH="$work/stub-cargo-bin:$PATH" STUB_CRATES_DIR="$work/notices-fixture/crates" STUB_CARGO_BAD_LIC="GPL-3.0-only" \
  "$notices_script" --check --manifest "$work/notices-fixture/Cargo.toml" \
  --notices "$work/notices-fixture/THIRD-PARTY-NOTICES.md"

# 9. CPU floor: AVX code may come from AWS-LC's archives and from nowhere else.
if [ "$(uname -s)/$(uname -m)" = Linux/x86_64 ]; then
  mkdir -p "$work/cpu"
  printf 'int widen(int x) { __asm__ volatile("vzeroupper"); return x; }\n' > "$work/cpu/avx.c"
  printf 'int widen(int x);\nint main(void) { return widen(0); }\n' > "$work/cpu/main.c"
  (
    cd "$work/cpu"
    cc -c avx.c main.c
    ar rcs libanomaly_awslc_crypto.a avx.o
    ar rcs libother.a avx.o
    cc main.o libanomaly_awslc_crypto.a -Wl,-Map=aws.map -o aws
    cc main.o libother.a -Wl,-Map=other.map -o other
    strip aws other
  )
  "$rel" check-cpu-floor "$work/cpu/aws" "$work/cpu/aws.map" | grep -q "0 AVX/BMI instructions outside AWS-LC; 1 inside" \
    || fail "check-cpu-floor did not accept AVX code from AWS-LC"
  ok "check-cpu-floor accepts AVX code from AWS-LC"
  expect_fail "check-cpu-floor refuses AVX code from anything else" "1 AVX/BMI instructions outside AWS-LC" \
    "$rel" check-cpu-floor "$work/cpu/other" "$work/cpu/other.map"
  expect_fail "check-cpu-floor refuses AVX code when the map names no archive" "1 AVX/BMI instructions outside AWS-LC" \
    "$rel" check-cpu-floor "$work/cpu/aws" /dev/null
fi

printf 'release-contract: %d checks passed\n' "$pass"
