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
  if [ -n "$pattern" ] && ! printf '%s\n' "$out" | grep -Eq "$pattern"; then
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
    ("release.json", 0o644, f'{{"version":"{ver}","os":"{target_os}","arch":"{target_arch}"}}\n'.encode()),
]
if target_os == "linux":
    entries += [
        ("image/bin/mac-ar", 0o755, read_bytes(os.path.join(repo, "image/bin/mac-ar"))),
        ("image/bin/mac-cc", 0o755, read_bytes(os.path.join(repo, "image/bin/mac-cc"))),
        ("image/bin/mac-cxx", 0o755, read_bytes(os.path.join(repo, "image/bin/mac-cxx"))),
        ("image/bin/mac-link", 0o755, read_bytes(os.path.join(repo, "image/bin/mac-link"))),
        ("image/bin/rust-objcopy-wrapper", 0o755, read_bytes(os.path.join(repo, "image/bin/rust-objcopy-wrapper"))),
        ("image/build.sh", 0o755, read_bytes(os.path.join(repo, "image/build.sh"))),
        ("image/ubuntu-24.04.lock", 0o644, read_bytes(os.path.join(repo, "image/ubuntu-24.04.lock"))),
    ]

if mutation == "missing_objcopy":
    entries = [e for e in entries if e[0] != "image/bin/rust-objcopy-wrapper"]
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

for mut in missing_objcopy missing_license extra_file bad_mode duplicate dot_slash traversal appledouble symlink dir_entry pax; do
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
[ -f "$work/pub/kiln-linux-x86_64.tar.gz" ] && [ -f "$work/pub/kiln-macos-arm64.tar.gz" ] && [ -f "$work/pub/SHA256SUMS" ] || fail "aggregate missing expected outputs"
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
assert names == ["SHA256SUMS", "kiln-linux-x86_64.tar.gz", "kiln-macos-arm64.tar.gz"], names
PY
ok "publish-release resumes matching draft, clears stale asset, and publishes atomically"

expect_fail "publish-release check-unpublished refuses already-published release" "refusing to replace published bytes" \
  env PATH="$work/stub-gh-bin:$PATH" STUB_GH_STATE="$stub_state" GH_TOKEN="stub-token" \
  "$pub_script" check-unpublished --repo owner/repo --tag v0.1.0

expect_fail "publish-release publish refuses replacing published release" "refusing to replace published bytes" \
  env PATH="$work/stub-gh-bin:$PATH" STUB_GH_STATE="$stub_state" GH_TOKEN="stub-token" \
  "$pub_script" publish --repo owner/repo --tag v0.1.0 --commit 1111111111111111111111111111111111111111 --dir "$work/pub"

printf 'release-contract: %d checks passed\n' "$pass"
