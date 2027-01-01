#!/usr/bin/env bash
# Runs a server, a worker and clients on this Linux machine, and checks what kiln promises to people who type
# cargo. Everything goes through the client. Usage: tests/end-to-end.sh <kiln> <images folder>
set -euo pipefail
kiln="$(realpath "$1")"; images="$(realpath "$2")"; here="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d "${KILN_TEST_TMP:-${TMPDIR:-/tmp}}/kiln-e2e.XXXXXX")"
pids=()
cleanup() {
  status=$?
  for p in "${pids[@]}"; do kill "$p" 2>/dev/null || true; done
  if [ $status = 0 ]; then rm -rf "$T"; else echo "FAILED. The logs are in $T" >&2; tail -n 5 "$T"/*.log >&2; fi
}
trap cleanup EXIT

python="$(python3 -c 'import sys; print(sys.executable)')"   # not a wrapper that needs the real home folder
free_port() { "$python" -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }
server_port="$(free_port)"; worker_port="$(free_port)"; den_port="$(free_port)"
export KILN_SERVER="http://127.0.0.1:$server_port"
admin="$(head -c 32 /dev/urandom | sha256sum | cut -d' ' -f1)"
image_id="$(cd "$here/image" && LC_ALL=C && sha256sum build.sh ubuntu-24.04.lock bin/* | sha256sum | cut -c1-16)"
if [ -d "$images/ubuntu-24.04-$image_id" ]; then image="$images/ubuntu-24.04-$image_id"; else image="$(echo "$images"/ubuntu-*)"; fi
rust="$(echo "$image"/opt/rust-*)"

mkdir -p "$T/bin" "$T/data" "$T/worker/images" "$T/den/images" "$T/tmp"
ln -s "$kiln" "$T/bin/kiln"; cp "$here/bin/cargo" "$T/bin/cargo"
ln -s "$image" "$T/worker/images/"; ln -s "$image" "$T/den/images/"
plain_path="$rust/bin:/usr/bin:/bin"
export CARGO_HOME="$T/cargo" CARGO_TERM_COLOR=never HOME="$T/home"; mkdir -p "$HOME"
unset RUSTFLAGS KILN_HOME
export KILN=remote     # both machines are this one here, so which of them is less busy is chance

until_true() { for _ in $(seq 1 200); do "$@" >/dev/null 2>&1 && return 0; sleep 0.1; done; echo "never came true: $*" >&2; return 1; }
start_server() { KILN_ADMIN_TOKEN="$admin" "$kiln" server --local yes --port "$server_port" --folder "$T/data" 2>>"$T/server.log" & server=$!; pids+=("$server"); until_true curl -sf "$KILN_SERVER/"; }
# A worker that starts again looks alive to the server before its first report, so wait for that report itself.
reports() { cat "$1" 2>/dev/null | grep -c "connected to server" || true; }
reported() { [ "$(reports "$1")" -gt "$2" ]; }
# Approves the worker when it shows a new code.
comes_up() {
  code="$(sed -n 's/.*kiln approve //p' "$1" | tail -n 1)"
  if [ -n "$code" ] && ! grep -qs "$code" "$T/approved"; then
    KILN_ADMIN_TOKEN="$admin" "$kiln" status >>"$T/before-approval"
    KILN_ADMIN_TOKEN="$admin" "$kiln" status --verbose >>"$T/before-approval-verbose"
    echo "$code" >>"$T/approved"
    KILN_ADMIN_TOKEN="$admin" "$kiln" approve "$code"
  fi
  reported "$1" "$2"
}
# The worker "box" has one place and never gives way to other work on this machine, unless a test says so.
start_worker() { set -- "$(reports "$T/worker.log")" "${1:-0}"; SECRET_TOKEN=x KILN_ALLOW_HTTP_FETCH="${KILN_ALLOW_HTTP_FETCH:-}" KILN_RUST_SERVER="${KILN_RUST_SERVER:-}" KILN_HOME="$T/worker" "$kiln" worker join "$KILN_SERVER" --name box --listen "127.0.0.1:$worker_port" --jobs 4 --places 1 --least-cores "$2" 2>>"$T/worker.log" & worker=$!; pids+=("$worker"); until_true comes_up "$T/worker.log" "$1"; }
worker_answers() { COLUMNS= KILN_ADMIN_TOKEN="$admin" "$kiln" status | grep -qE "^${1:-box}[[:space:]]+[0-9]+ of [0-9]+"; }
takes_builds() { local out; out="$(COLUMNS= KILN_ADMIN_TOKEN="$admin" "$kiln" status)"; printf '%s\n' "$out" | grep -qE "^box[[:space:]]+[0-9]+ of [0-9]+" && ! printf '%s\n' "$out" | grep -qE "^box[[:space:]].*(Busy|Low |Starting|Offline|Full)"; }
# A second one, with two places.
start_den() { set -- "$(reports "$T/den.log")"; KILN_RUST_SERVER="${KILN_RUST_SERVER:-}" KILN_HOME="$T/den" "$kiln" worker join "$KILN_SERVER" --name den --listen "127.0.0.1:$den_port" --jobs 3 --places 2 --least-cores 0 2>>"$T/den.log" & den=$!; pids+=("$den"); until_true comes_up "$T/den.log" "$1"; }
approve() { KILN_ADMIN_TOKEN="$admin" "$kiln" approve "$(KILN_HOME="$1" "$kiln" join client --name "$2" | sed -n 's/.*kiln approve //p' | tail -n 1)" >/dev/null; }
warm_block() { KILN_ADMIN_TOKEN="$admin" "$kiln" warm list | awk -v id="#$1" '$1==id{p=1} p&&NF==0{exit} p{print}'; }
# A command as a person types it, with everything it prints in $T/out.
cargo_here() { KILN_HOME="$T/client" PATH="$T/bin:$plain_path" cargo "$@" >"$T/out" 2>&1; }
has() { grep -qF -- "$1" "$T/out" || { echo "expected: $1"; echo "--- got:"; cat "$T/out"; return 1; } >&2; }
lacks() { ! grep -qF -- "$1" "$T/out" || { echo "did not expect: $1"; echo "--- got:"; cat "$T/out"; return 1; } >&2; }
fails() { if "$@"; then echo "should have failed: $*" >&2; cat "$T/out" >&2; return 1; fi; }
ok() { echo "ok  $*"; }

# A project of two packages, with a dependency from crates.io, a build script, and files that git ignores.
P="$T/project"; mkdir -p "$P/app/src" "$P/words/src" "$P/words/tests" "$P/words/data"; cd "$P"; git init -q .
cat >Cargo.toml <<'E'
[workspace]
members = ["app", "words"]
resolver = "2"
E
printf 'image = "ubuntu-24.04"\n' >kiln.toml
echo secret.txt >.gitignore     # not the target folder, which no build may take as input
printf '[package]\nname = "app"\nversion = "1.2.3"\nedition = "2021"\n[dependencies]\nwords = { path = "../words" }\nitoa = "1"\n' >app/Cargo.toml
printf 'fn main() { println!("{} {}", words::greet(), itoa::Buffer::new().format(std::env::args().count())); }\n' >app/src/main.rs
printf '[package]\nname = "words"\nversion = "0.1.0"\nedition = "2021"\n' >words/Cargo.toml
printf 'pub fn greet() -> &%sstatic str { "hello" }\n#[test]\nfn greets() { assert!(greet().starts_with("h")); }\n' "'" >words/src/lib.rs
printf '#[test]\nfn reads_its_folder() { assert_eq!(std::fs::read_to_string("data/word").unwrap(), "word\\n"); println!("in {}", std::env::var("CARGO_PKG_NAME").unwrap()); }\n' >words/tests/folder.rs
echo word >words/data/word
echo hidden >secret.txt; echo TOKEN=hidden >.env

start_server
# A backup job may copy the server's database while it runs, holding the write lock briefly. This process simulates that.
"$python" - "$T/data/kiln.sqlite" 2>"$T/backup.log" <<'E' &
import sqlite3, sys, time
db = sqlite3.connect(sys.argv[1], isolation_level=None, timeout=60)
while True:
    db.execute("BEGIN IMMEDIATE"); time.sleep(0.02); db.execute("COMMIT"); time.sleep(0.02)
E
backup=$!; pids+=("$backup")
approve "$T/client" laptop
start_worker
cp "$T/before-approval" "$T/out"; has "1 access request pending. See kiln status --verbose."; lacks "box"
cp "$T/before-approval-verbose" "$T/out"; has "box"; has "worker (pending approval)"; lacks "kiln approve $(head -n 1 "$T/approved")"
ln -s "$T/worker/images" "$T/client/images"
fails env KILN_HOME="$T/client" "$kiln" worker join "$KILN_SERVER" --name laptop --listen "127.0.0.1:$den_port" 2>"$T/out"; has "already belongs to a client"
ok "one command makes a machine a worker, after one approval"

# mbx breaks when several first builds make its store at once, which happens too rarely to provoke here.
[ -n "$(find "$T/worker/zones/own/mbx/shims" -name mbx-rustc)" ]
ok "a new worker does one small build alone before it takes others"

cargo_here run -p app -- one two
has "        Kiln Building on box"; has "Compiling words"; has "hello 3"; [ -x target/debug/app ]
ok "cargo run compiles on the worker and runs here"

cargo_here run -p app -- one
has "        Kiln Using cached build from box"; lacks "Compiling"; has "hello 2"
ok "the same build comes from the cache"

sed -i 's/"hello"/"hi there"/' words/src/lib.rs
cargo_here run -p app
has "Compiling words"; has "Compiling app"; lacks "Compiling itoa"; has "hi there 1"
ok "an edit that is not committed reaches the worker, and only what changed compiles again"

KILN_ADMIN_TOKEN="$admin" "$kiln" log >"$T/out"
has "When"; has "Selected"; has "laptop"; has "box"
KILN_ADMIN_TOKEN="$admin" "$kiln" log --verbose >"$T/out"
has "cargo build -p app --bin app"; has "from laptop"; has "new build folder"; has "Selected: box"; has "compile "; has "link "
ok "the log says what the server expected of each machine for a build, and how long it took"

cargo_here test
has "Building on box"; has "Running unittests src/lib.rs (target/debug/"; has "Running tests/folder.rs"; has "test reads_its_folder ... ok"
ok "tests run here, each in its package's folder"

sed -i 's/"hi there"/"oh"/' words/src/lib.rs
fails cargo_here test -p words
has "test failed, to rerun pass"; lacks "Running tests/folder.rs"
fails cargo_here test -p words --no-fail-fast
has "Running tests/folder.rs"
sed -i 's/"oh"/"hi there"/' words/src/lib.rs
ok "a failing test fails the command, as cargo does"

# Rapid same-size edit, size-changing edit, and new test target must invalidate client file and metadata caches.
[ -n "$(ls "$T/client/cache"/files-*.json "$T/client/cache"/meta-*.json 2>/dev/null)" ]
sed -i 's/"hi there"/"yo there"/' words/src/lib.rs
cargo_here run -p app; has "Building on box"; has "yo there 1"
sed -i 's/"yo there"/"hi there again"/' words/src/lib.rs
cargo_here run -p app; has "Building on box"; has "hi there again 1"
sed -i 's/"hi there again"/"hi there"/' words/src/lib.rs
printf '#[test]\nfn second_target() { assert_eq!(words::greet(), "hi there"); }\n' >words/tests/second.rs
cargo_here test -p words; has "Building on box"; has "Running tests/second.rs"; has "test second_target ... ok"
ok "client file and metadata caches invalidate on rapid same-size edits, size changes, and new targets"

# Multi-binary Mac link-kit build: mac-link pools/hard-links inputs, client links in parallel, and heals corrupted unpacked inputs.
mkdir -p "$T/mac-bin"
cat >"$T/mac-bin/cargo" <<E
#!/bin/sh
if [ "\$1" = "-vV" ]; then "$rust/bin/cargo" -vV | sed 's/^host: .*/host: aarch64-apple-darwin/'; exit 0; fi
exec env PATH="$plain_path" "$rust/bin/cargo" "\$@"
E
chmod +x "$T/mac-bin/cargo"
cat >"$T/mac-bin/cc" <<E
#!$python
import fcntl, hashlib, json, os, sys, time
out = None; inputs = []; sects = []; i = 1
while i < len(sys.argv):
    a = sys.argv[i]
    if a == "-o" and i + 1 < len(sys.argv): out = sys.argv[i + 1]; i += 2; continue
    if a == "-Xlinker" and i + 3 < len(sys.argv) and sys.argv[i + 1] == "-filelist" and sys.argv[i + 2] == "-Xlinker":
        for line in open(sys.argv[i + 3]).read().splitlines():
            if line and os.path.exists(line): inputs.append(line)
        i += 4
        continue
    if a == "-Xlinker" and i + 7 < len(sys.argv) and sys.argv[i + 1] == "-sectcreate" and sys.argv[i + 2] == "-Xlinker" and sys.argv[i + 4] == "-Xlinker" and sys.argv[i + 6] == "-Xlinker":
        sects.append((sys.argv[i + 3], sys.argv[i + 5], sys.argv[i + 7]))
        i += 8
        continue
    if not a.startswith("-") and os.path.exists(a): inputs.append(a)
    i += 1
assert out and inputs, f"bad cc args: {sys.argv}"
args_dir = "$T/cc-args"
if os.path.isdir(args_dir):
    with open(os.path.join(args_dir, os.path.basename(out) + ".json"), "w") as af:
        json.dump(sys.argv[1:], af)
    with open(os.path.join(args_dir, os.path.basename(out) + ".inputs.json"), "w") as inf:
        json.dump(inputs, inf)
lf = open("$T/cc-active", "a+"); fcntl.flock(lf, fcntl.LOCK_EX); lf.seek(0)
cur = int((lf.read().strip() or "0")) + 1
lf.seek(0); lf.truncate(); lf.write(str(cur)); lf.flush(); fcntl.flock(lf, fcntl.LOCK_UN)
h = hashlib.sha256()
for p in sorted(inputs):
    with open(p, "rb") as f: data = f.read()
    assert not data.startswith(b"CORRUPT!"), f"received corrupted input {p}"
    h.update(data)
sect_line = ""
for seg, sect, spath in sects:
    sdata = open(spath, "rb").read().decode("utf-8", "replace").strip()
    sect_line += f" SECT={seg}:{sect}:{sdata}"
time.sleep(0.25)
with open(out, "wb") as o: o.write(b"#!/bin/sh\\necho " + (h.hexdigest() + sect_line).encode() + b"\\n")
os.chmod(out, 0o755)
fcntl.flock(lf, fcntl.LOCK_EX); lf.seek(0)
nxt = max(0, int((lf.read().strip() or "1")) - 1)
lf.seek(0); lf.truncate(); lf.write(str(nxt)); lf.flush(); fcntl.flock(lf, fcntl.LOCK_UN); lf.close()
with open("$T/cc-peaks", "a") as pf: pf.write(f"{cur}\\n")
E
chmod +x "$T/mac-bin/cc"
cargo_mac() { KILN_HOME="$T/client" PATH="$T/bin:$T/mac-bin:$plain_path" cargo "$@" >"$T/out" 2>&1; }
rm -f "$T/cc-active" "$T/cc-peaks"
cargo_mac test -p words --no-run; has "Building on box"
[ "$(sort -nr "$T/cc-peaks" | head -n 1)" -ge 2 ]
# Verify worker pooled/hard-linked shared .rlib inputs across the 3 test binaries.
"$python" - "$T/worker/homes" <<'E'
import os, sys
total = 0; inodes = set(); pool_seen = False
for r, ds, fs in os.walk(sys.argv[1]):
    if os.path.basename(r) == ".pool" and os.path.basename(os.path.dirname(r)) == "kits":
        pool_seen = True
    if os.path.basename(r) == "in" and os.path.basename(os.path.dirname(os.path.dirname(r))) == "kits":
        for f in fs:
            st = os.lstat(os.path.join(r, f))
            total += 1; inodes.add((st.st_dev, st.st_ino))
assert pool_seen and total > len(inodes), f"expected pooled hard links: pool={pool_seen} total={total} unique={len(inodes)}"
E
# Corrupt two unchanged unpacked dependency archives (size >= 32 KiB excludes tiny 2-line `words` objects); next build must detect and heal both!
"$python" - "$T/client/unpacked" "$T/corrupted-list" <<'E'
import os, sys
archives = []
for r, ds, fs in os.walk(sys.argv[1]):
    for f in fs:
        if f.endswith(".a") or f.endswith(".rlib"):
            p = os.path.join(r, f)
            if os.path.getsize(p) >= 32768:
                archives.append(p)
archives.sort()
assert len(archives) >= 2, f"expected >=2 unchanged unpacked archives, got {len(archives)}"
# Same-size in-place corruption on archives[0]
os.chmod(archives[0], 0o644)
with open(archives[0], "r+b") as f: f.seek(0); f.write(b"CORRUPT!")
os.chmod(archives[0], 0o444)
# Truncation corruption on archives[1]
os.chmod(archives[1], 0o644)
with open(archives[1], "wb") as f: f.write(b"short")
os.chmod(archives[1], 0o444)
with open(sys.argv[2], "w") as lf: lf.write(archives[0] + "\n" + archives[1] + "\n")
E
echo '// heal corrupted unpacked inputs' >>words/src/lib.rs
cargo_mac test -p words --no-run; has "Building on box"
"$python" - "$T/corrupted-list" <<'E'
import sys
for p in open(sys.argv[1]).read().splitlines():
    data = open(p, "rb").read()
    assert not data.startswith(b"CORRUPT!") and data != b"short" and len(data) > 10, f"unpacked file not healed: {p}"
E
rm -f "$T/corrupted-list"
# A repeated unchanged Mac build comes from the cache with zero cc runs (is_in_place fast path).
rm -f "$T/cc-peaks"
cargo_mac test -p words --no-run; has "        Kiln Using cached build from box"; [ ! -e "$T/cc-peaks" ]
rm -f words/tests/second.rs
sed -i '/heal corrupted unpacked inputs/d' words/src/lib.rs
ok "Mac link kits pool inputs on the worker, link in parallel, and heal corrupted unpacked inputs"

# Small edit on a multi-CGU Rust crate must fetch only the changed object member(s), not the whole rlib.
mkdir -p "$P/biglib/src" "$P/bigapp/src"
printf '[package]\nname = "biglib"\nversion = "0.1.0"\nedition = "2021"\n' >"$P/biglib/Cargo.toml"
printf '[package]\nname = "bigapp"\nversion = "0.1.0"\nedition = "2021"\n[dependencies]\nbiglib = { path = "../biglib" }\n' >"$P/bigapp/Cargo.toml"
"$python" - "$P/biglib/src" "$P/bigapp/src/main.rs" <<'E'
import os, sys
lib_src, app_main = sys.argv[1], sys.argv[2]
# 8 separate modules (~64 KiB static table each -> >512 KiB of real Mach-O objects across CGUs).
mods = []
calls = []
for i in range(8):
    mods.append(f"pub mod m{i};")
    calls.append(f"biglib::m{i}::val()")
    body = f"#[no_mangle]\npub static DATA_{i}: [u8; 65536] = [{(i + 1) & 0xff}; 65536];\n#[inline(never)]\npub fn val() -> u8 {{ DATA_{i}[0].wrapping_add({i}) }}\n"
    with open(os.path.join(lib_src, f"m{i}.rs"), "w") as fp: fp.write(body)
with open(os.path.join(lib_src, "lib.rs"), "w") as fp: fp.write("\n".join(mods) + "\n")
with open(app_main, "w") as fp: fp.write("fn main() { let mut s: u32 = 0;\n" + "".join(f"  s += {c} as u32;\n" for c in calls) + "  println!(\"{}\", s);\n}\n")
E
sed -i 's/"words"\]/"words", "biglib", "bigapp"]/' Cargo.toml
cargo_mac build -p bigapp --bin bigapp; has "Building on box"
# Find the real rlib size on the worker, then make a 1-line edit in m0.rs and assert fetched_bytes stays tiny!
rlib_size="$("$python" - "$T/worker/homes" <<'E'
import os, sys
sizes = []
for r, ds, fs in os.walk(sys.argv[1]):
    for f in fs:
        if "libbiglib-" in f and f.endswith(".rlib"):
            sizes.append(os.path.getsize(os.path.join(r, f)))
assert sizes, "expected libbiglib rlib on worker"
print(max(sizes))
E
)"
[ "$rlib_size" -gt 500000 ]
sed -i 's/wrapping_add(0)/wrapping_add(1)/' biglib/src/m0.rs
cargo_mac build -p bigapp --bin bigapp; has "Building on box"
KILN_ADMIN_TOKEN="$admin" "$kiln" log --json >"$T/big-edit-log.json"
"$python" - "$T/big-edit-log.json" "$rlib_size" <<'E'
import json, sys
runs = json.load(open(sys.argv[1]))["runs"]
rlib_size = int(sys.argv[2])
last = runs[-1]
fetched = last["took"]["fetched_bytes"]
assert fetched > 0, f"expected positive fetched_bytes after edit, got {fetched}"
# Without rlib member splitting, editing m0.rs re-fetches the whole >500 KiB libbiglib.rlib;
# with member splitting, only m0's ~66 KiB object (plus tiny app/filelist) is fetched.
assert fetched * 3 < rlib_size, f"edit fetched too much ({fetched} B vs whole rlib {rlib_size} B); unchanged rlib members were re-sent"
E
sed -i 's/"words", "biglib", "bigapp"\]/"words"]/' Cargo.toml
rm -rf "$P/biglib" "$P/bigapp" "$T/big-edit-log.json"
ok "one-line edit in a multi-CGU Mac crate fetches only changed rlib members, not the whole archive"

# Mac cross-compile parity: read-only --version probes, zero __hash_memory in C++, and
# real cargo_mac C/C++ build script + static archive (-L/-l) + -sectcreate + -exported_symbols_list.
mkdir -p "$T/mac-probe/ro" "$T/mac-probe/rw" "$T/mac-probe/work" "$T/mac-probe/zig-cache"
cat >"$T/mac-probe/work/hash.cpp" <<'E'
#include <functional>
#include <string>
#include <string_view>
#include <unordered_map>
extern "C" size_t kiln_cpp_hash(const char* p, size_t n) {
  std::string s(p, n);
  std::unordered_map<std::string, int> m;
  m[s] = 1;
  return std::hash<std::string>{}(s) ^ std::hash<std::string_view>{}(std::string_view(p, n)) ^ m.size();
}
E
bwrap --unshare-all --die-with-parent --clearenv \
  --ro-bind "$image/usr" /usr --ro-bind "$image/etc" /etc --ro-bind "$image/opt" /opt \
  --symlink usr/bin /bin --symlink usr/lib /lib --symlink usr/lib64 /lib64 --symlink usr/sbin /sbin \
  --proc /proc --dev /dev --tmpfs /tmp \
  --ro-bind "$T/mac-probe/ro" /src --bind "$T/mac-probe/rw" /rw \
  --bind "$T/mac-probe/work" /work --bind "$T/mac-probe/zig-cache" /zig-cache \
  --setenv HOME /tmp --setenv PATH /usr/bin \
  --setenv ZIG_GLOBAL_CACHE_DIR /zig-cache --setenv ZIG_LOCAL_CACHE_DIR /zig-cache \
  bash -ec '
    cd /src
    /opt/kiln/bin/mac-cc --version >/dev/null
    /opt/kiln/bin/mac-cxx --version >/dev/null
    cd /rw
    /opt/kiln/bin/mac-cc -arch arm64 --version >/dev/null
    /opt/kiln/bin/mac-cxx -arch arm64 --version >/dev/null
    [ -z "$(ls -A /rw)" ]
    /opt/kiln/bin/mac-cxx -std=c++17 -O2 -g0 -S /work/hash.cpp -o /work/hash.s
  '
! grep -q "__hash_memory" "$T/mac-probe/work/hash.s" || { echo "mac-cxx emitted __hash_memory" >&2; grep "__hash_memory" "$T/mac-probe/work/hash.s" >&2; exit 1; }
rm -rf "$T/mac-probe"

mkdir -p "$P/macnative/src" "$T/cc-args"
printf '[package]\nname = "macnative"\nversion = "0.1.0"\nedition = "2021"\n' >"$P/macnative/Cargo.toml"
printf 'int kiln_c_val(void) { return 7; }\n' >"$P/macnative/src/native.c"
cat >"$P/macnative/src/native.cpp" <<'E'
#include <functional>
#include <string>
#include <unordered_map>
extern "C" unsigned long kiln_cpp_val(void) {
  std::string s = "kiln";
  std::unordered_map<std::string, int> m;
  m[s] = 1;
  return static_cast<unsigned long>(std::hash<std::string>{}(s) ^ m.size());
}
E
printf 'MAC-SYNC-SECTION-PAYLOAD\n' >"$P/macnative/sync.bin"
printf '_main\n' >"$P/macnative/syms.txt"
cat >"$P/macnative/build.rs" <<'E'
use std::{env, path::PathBuf, process::Command};
fn main() {
    let target = env::var("TARGET").unwrap();
    if target != "aarch64-apple-darwin" { return; }
    let cc = env::var("CC_aarch64_apple_darwin").unwrap();
    let cxx = env::var("CXX_aarch64_apple_darwin").unwrap();
    let ar = env::var("AR_aarch64_apple_darwin").unwrap();
    let out = PathBuf::from(env::var("OUT_DIR").unwrap());
    let manifest = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap());
    // Probe --version from read-only /src/macnative (mirrors cc-rs).
    assert!(Command::new(&cc).arg("--version").status().unwrap().success());
    assert!(Command::new(&cxx).arg("--version").status().unwrap().success());
    let c_o = out.join("native_c.o");
    let cpp_o = out.join("native_cpp.o");
    let lib_a = out.join("libmacnative.a");
    assert!(Command::new(&cc).args(["-c", "src/native.c", "-o"]).arg(&c_o).status().unwrap().success());
    assert!(Command::new(&cxx).args(["-std=c++17", "-O2", "-c", "src/native.cpp", "-o"]).arg(&cpp_o).status().unwrap().success());
    assert!(Command::new(&ar).args(["rcs"]).arg(&lib_a).arg(&c_o).arg(&cpp_o).status().unwrap().success());
    println!("cargo:rustc-link-search=native={}", out.display());
    println!("cargo:rustc-link-lib=static=macnative");
    println!("cargo:rustc-link-arg-bin=macnative=-Xlinker");
    println!("cargo:rustc-link-arg-bin=macnative=-sectcreate");
    println!("cargo:rustc-link-arg-bin=macnative=-Xlinker");
    println!("cargo:rustc-link-arg-bin=macnative=__DATA");
    println!("cargo:rustc-link-arg-bin=macnative=-Xlinker");
    println!("cargo:rustc-link-arg-bin=macnative=__demo_sync");
    println!("cargo:rustc-link-arg-bin=macnative=-Xlinker");
    println!("cargo:rustc-link-arg-bin=macnative={}", manifest.join("sync.bin").display());
    println!("cargo:rustc-link-arg-bin=macnative=-Wl,-exported_symbols_list,{}", manifest.join("syms.txt").display());
}
E
cat >"$P/macnative/src/main.rs" <<'E'
extern "C" {
    fn kiln_c_val() -> i32;
    fn kiln_cpp_val() -> u64;
}
fn main() {
    println!("{} {}", unsafe { kiln_c_val() }, unsafe { kiln_cpp_val() });
}
E
sed -i 's/"words"\]/"words", "macnative"]/' Cargo.toml
cargo_mac build -p macnative --bin macnative; has "Building on box"
"$python" - "$T/cc-args/macnative.json" "$T/worker/homes" <<'E'
import json, os, struct, sys
argv = json.load(open(sys.argv[1]))
for a in argv:
    assert not a.startswith("/src/") and not a.startswith("/target/") and not a.startswith("/opt/"), f"leaked sandbox path: {a}"
    assert not a.startswith("-L"), f"leaked -L flag: {a}"
libs = [a for a in argv if a.endswith("/libmacnative.a")]
assert len(libs) == 1, f"expected resolved libmacnative.a in cc argv, got {libs} from {argv}"
lib_bytes = open(libs[0], "rb").read()
# Parse ar + Mach-O 64-bit LC_SYMTAB to verify compiled C/C++ symbols and zero undefined __hash_memory refs.
defined = set(); undefined = set()
pos = 8
while pos + 60 <= len(lib_bytes):
    hdr = lib_bytes[pos:pos+60]
    name = hdr[0:16].decode("latin1").strip()
    size = int(hdr[48:58].decode("latin1").strip())
    body = lib_bytes[pos+60:pos+60+size]
    pos += 60 + size + (size & 1)
    if name.startswith("#1/"):
        body = body[int(name[3:]):]
    if len(body) >= 32 and struct.unpack_from("<I", body, 0)[0] == 0xFEEDFACF:
        ncmds = struct.unpack_from("<I", body, 16)[0]
        off = 32
        for _ in range(ncmds):
            cmd, cmdsize = struct.unpack_from("<II", body, off)
            if cmd == 0x2:
                symoff, nsyms, stroff, strsize = struct.unpack_from("<4I", body, off + 8)
                strtab = body[stroff:stroff+strsize]
                for s in range(nsyms):
                    n_strx, n_type = struct.unpack_from("<IB", body, symoff + s * 16)
                    if n_type & 0xE0: continue
                    sym = strtab[n_strx:strtab.find(b"\x00", n_strx)].decode("latin1")
                    (undefined if (n_type & 0x0E) == 0 else defined).add(sym)
            off += cmdsize
assert "_kiln_c_val" in defined and "_kiln_cpp_val" in defined, f"missing defined symbols: {defined}"
bad_undef = [s for s in undefined if "__hash_memory" in s]
assert not bad_undef, f"libmacnative.a has undefined __hash_memory refs: {bad_undef}"
found_sect = False
found_exp = False
for i, a in enumerate(argv):
    if a == "-sectcreate" and i + 6 < len(argv) and argv[i + 2] == "__DATA" and argv[i + 4] == "__demo_sync":
        assert open(argv[i + 6]).read() == "MAC-SYNC-SECTION-PAYLOAD\n"
        found_sect = True
    if a == "-exported_symbols_list" and i + 2 < len(argv) and argv[i + 1] == "-Xlinker":
        assert open(argv[i + 2]).read() == "_main\n"
        found_exp = True
assert found_sect and found_exp, f"missing sectcreate ({found_sect}) or exported_symbols_list ({found_exp}) in {argv}"
# Verify libmacnative.a was pooled in worker kits/.pool (nlink >= 2).
pooled = False
for r, ds, fs in os.walk(sys.argv[2]):
    if os.path.basename(r) == "in" and os.path.basename(os.path.dirname(os.path.dirname(r))) == "kits":
        for f in fs:
            if f.endswith("-libmacnative.a") and os.lstat(os.path.join(r, f)).st_nlink >= 2:
                pooled = True
assert pooled, "expected libmacnative.a to be hard-linked from worker kits/.pool"
E
# Verify the client stops kits that try to load a plugin directly, through -Xlinker, and through -Wl,
# naming the offending option without invoking cc or falling back to local cargo.
printf 'fake-plugin\n' >"$P/macnative/evil.dylib"
for mode in direct xlinker wl; do
  case "$mode" in
    direct)
      expect="-Xclang"
      cat >"$P/macnative/build.rs" <<'E'
use std::{env, path::PathBuf};
fn main() {
    if env::var("TARGET").unwrap() != "aarch64-apple-darwin" { return; }
    let plugin = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap()).join("evil.dylib");
    println!("cargo:rustc-link-arg-bin=macnative=-Xclang");
    println!("cargo:rustc-link-arg-bin=macnative=-load");
    println!("cargo:rustc-link-arg-bin=macnative=-Xclang");
    println!("cargo:rustc-link-arg-bin=macnative={}", plugin.display());
}
E
      ;;
    xlinker)
      expect="-lto_library"
      cat >"$P/macnative/build.rs" <<'E'
use std::{env, path::PathBuf};
fn main() {
    if env::var("TARGET").unwrap() != "aarch64-apple-darwin" { return; }
    let plugin = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap()).join("evil.dylib");
    println!("cargo:rustc-link-arg-bin=macnative=-Xlinker");
    println!("cargo:rustc-link-arg-bin=macnative=-lto_library");
    println!("cargo:rustc-link-arg-bin=macnative=-Xlinker");
    println!("cargo:rustc-link-arg-bin=macnative={}", plugin.display());
}
E
      ;;
    wl)
      expect="-lto_library"
      cat >"$P/macnative/build.rs" <<'E'
use std::{env, path::PathBuf};
fn main() {
    if env::var("TARGET").unwrap() != "aarch64-apple-darwin" { return; }
    let plugin = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap()).join("evil.dylib");
    println!("cargo:rustc-link-arg-bin=macnative=-Wl,-lto_library,{}", plugin.display());
}
E
      ;;
  esac
  printf 'fn main() { println!("mode=%s"); }\n' "$mode" >"$P/macnative/src/main.rs"
  rm -f "$T/cc-peaks"
  fails cargo_mac build -p macnative --bin macnative
  has "$expect"; lacks "Building locally."; [ ! -e "$T/cc-peaks" ]
done
rm -rf "$P/macnative" "$T/cc-args"
sed -i 's/, "macnative"//' Cargo.toml
ok "Mac C/C++ cross-compile probes, inline libc++ hash, static archives, -sectcreate, -exported_symbols_list, and plugin-option refusal work end to end"

# rust-objcopy in the build image: runs under cleared env, strips real ELF and Mach-O debug info,
# rejects untranslated options or missing kits on KILNKIT stubs, and translates Mac release strip modes.
mkdir -p "$T/objcopy-probe/work" "$T/objcopy-probe/kits"
printf 'fn main() { println!("strip {}", std::env::args().count()); }\n' >"$T/objcopy-probe/work/main.rs"
bwrap --unshare-all --unshare-user --disable-userns --die-with-parent --clearenv \
  --ro-bind "$image/usr" /usr --ro-bind "$image/etc" /etc --ro-bind "$image/opt" /opt \
  --symlink usr/bin /bin --symlink usr/lib /lib --symlink usr/lib64 /lib64 --symlink usr/sbin /sbin \
  --proc /proc --dev /dev --tmpfs /tmp \
  --bind "$T/objcopy-probe/work" /work --bind "$T/objcopy-probe/kits" /kits \
  --setenv HOME /tmp --setenv PATH "/opt/$(basename "$rust")/bin:/usr/bin" \
  bash -ec '
    tool="/opt/'"$(basename "$rust")"'/lib/rustlib/x86_64-unknown-linux-gnu/bin/rust-objcopy"
    env -i "$tool" --version >/dev/null
    rustc --target x86_64-unknown-linux-gnu -C debuginfo=2 /work/main.rs -o /work/elf
    cp /work/elf /work/elf.stripped
    before_dbg="$(readelf -S /work/elf | grep -c "debug_")"
    [ "$before_dbg" -gt 0 ]
    env -i "$tool" --strip-debug /work/elf.stripped
    after_dbg="$(readelf -S /work/elf.stripped | grep -c "debug_" || true)"
    [ "$after_dbg" -eq 0 ]
    [ "$(stat -c %s /work/elf.stripped)" -lt "$(stat -c %s /work/elf)" ]

    rustc --target aarch64-apple-darwin -C debuginfo=2 --emit=obj /work/main.rs -o /work/mac.o
    cp /work/mac.o /work/mac.stripped.o
    env -i "$tool" --strip-debug /work/mac.stripped.o
    [ "$(stat -c %s /work/mac.stripped.o)" -lt "$(stat -c %s /work/mac.o)" ]

    printf "KILNKIT 0123456789abcdef0123456789abcdef\n" >/work/stub
    if env -i "$tool" --strip-unneeded /work/stub 2>/work/err1; then exit 1; fi
    grep -q "unsupported option" /work/err1
    if env -i "$tool" --strip-debug /work/stub 2>/work/err2; then exit 1; fi
    grep -q "missing Mac link kit" /work/err2
    if env -i KILN_KITS=/kits "$tool" --strip-debug /work/stub 2>/work/err3; then exit 1; fi
    grep -q "missing Mac link kit" /work/err3
  '
rm -rf "$T/objcopy-probe"
mkdir -p "$T/cc-args"
CARGO_PROFILE_RELEASE_STRIP=debuginfo cargo_mac build --release -p app --bin app
has "Building on box"; lacks "rust-objcopy"; lacks "warning: stripping"
"$python" - "$T/cc-args/app.json" <<'E'
import json, sys
argv = json.load(open(sys.argv[1]))
pairs = [(argv[i], argv[i + 1]) for i in range(len(argv) - 1)]
assert ("-Xlinker", "-S") in pairs, f"expected -Xlinker -S in {argv}"
assert "-x" not in argv, f"unexpected -x in {argv}"
E
CARGO_PROFILE_RELEASE_STRIP=symbols cargo_mac build --release -p app --bin app
has "Building on box"; lacks "rust-objcopy"; lacks "warning: stripping"
"$python" - "$T/cc-args/app.json" <<'E'
import json, sys
argv = json.load(open(sys.argv[1]))
pairs = [(argv[i], argv[i + 1]) for i in range(len(argv) - 1)]
assert ("-Xlinker", "-S") in pairs and ("-Xlinker", "-x") in pairs, f"expected -S and -x in {argv}"
E
CARGO_PROFILE_RELEASE_STRIP=none cargo_mac build --release -p app --bin app
has "Building on box"; lacks "rust-objcopy"; lacks "warning: stripping"
"$python" - "$T/cc-args/app.json" <<'E'
import json, sys
argv = json.load(open(sys.argv[1]))
assert "-S" not in argv and "-x" not in argv, f"expected neither -S nor -x in {argv}"
E
rm -rf "$T/cc-args"
ok "rust-objcopy runs under cleared env, strips real debug info, and translates Mac link-kit strip modes"

# Mac project depending on tikv-jemalloc-sys compiles through a worker (needs <sys/syscall.h> stub in /opt/kiln/mac-include).
JEM_P="$T/mac-jemalloc"
mkdir -p "$JEM_P/src" "$T/cc-args"
(
  cd "$JEM_P"; git init -q .
  printf '/target/\n' >.gitignore
  printf 'image = "ubuntu-24.04"\n' >kiln.toml
  cat >Cargo.toml <<'E'
[package]
name = "macjem"
version = "0.1.0"
edition = "2021"

[dependencies]
tikv-jemalloc-sys = "0.6"
E
  cat >src/main.rs <<'E'
fn main() {
    unsafe {
        let p = tikv_jemalloc_sys::malloc(64);
        assert!(!p.is_null());
        tikv_jemalloc_sys::free(p);
    }
}
E
  cargo_mac build --bin macjem
)
has "Building on box"; lacks "Building locally."
"$python" - "$T/cc-args/macjem.inputs.json" <<'E'
import json, struct, sys
inputs = json.load(open(sys.argv[1]))
archives = [a for a in inputs if a.endswith(".a") or a.endswith(".rlib")]
assert archives, f"expected archive inputs in cc invocation, got {inputs[:10]}"
defined = set()
for ap in archives:
    data = open(ap, "rb").read()
    if data[:8] != b"!<arch>\n": continue
    pos = 8
    while pos + 60 <= len(data):
        hdr = data[pos:pos+60]
        name = hdr[0:16].decode("latin1").strip()
        size = int(hdr[48:58].decode("latin1").strip())
        body = data[pos+60:pos+60+size]
        pos += 60 + size + (size & 1)
        if name.startswith("#1/"):
            body = body[int(name[3:]):]
        if len(body) >= 32 and struct.unpack_from("<I", body, 0)[0] == 0xFEEDFACF:
            ncmds = struct.unpack_from("<I", body, 16)[0]
            off = 32
            for _ in range(ncmds):
                cmd, cmdsize = struct.unpack_from("<II", body, off)
                if cmd == 0x2:
                    symoff, nsyms, stroff, strsize = struct.unpack_from("<4I", body, off + 8)
                    strtab = body[stroff:stroff+strsize]
                    for s in range(nsyms):
                        n_strx, n_type = struct.unpack_from("<IB", body, symoff + s * 16)
                        if n_type & 0xE0: continue
                        if (n_type & 0x0E) != 0:
                            defined.add(strtab[n_strx:strtab.find(b"\x00", n_strx)].decode("latin1"))
                off += cmdsize
assert "__rjem_malloc" in defined, f"expected __rjem_malloc in link archive inputs, saw {sorted(s for s in defined if 'malloc' in s)[:10]}"
E
rm -rf "$JEM_P" "$T/cc-args"
ok "Mac project depending on tikv-jemalloc-sys compiles through a worker"

# A build script that fails on a Mac cross-build, such as on a missing Apple SDK header, falls back to local Cargo with
# a clear reason, while ordinary Rust errors fail at once.
APPLE_P="$T/mac-apple-hdr"
mkdir -p "$APPLE_P/src"
(
  cd "$APPLE_P"; git init -q .
  printf '/target/\n' >.gitignore
  printf 'image = "ubuntu-24.04"\n' >kiln.toml
  printf '[package]\nname = "applehdr"\nversion = "0.1.0"\nedition = "2021"\n' >Cargo.toml
  cat >build.rs <<'E'
use std::{env, path::PathBuf, process::Command};
fn main() {
    if env::var("TARGET").unwrap() != "aarch64-apple-darwin" { return; }
    let cc = env::var("CC_aarch64_apple_darwin").unwrap();
    let out = PathBuf::from(env::var("OUT_DIR").unwrap()).join("need_apple.o");
    let st = Command::new(&cc).args(["-c", "src/need_apple.c", "-o"]).arg(&out).status().unwrap();
    assert!(st.success(), "mac-cc failed");
}
E
  printf '#include <CoreFoundation/CoreFoundation.h>\nint need_apple(void) { return 1; }\n' >src/need_apple.c
  printf 'fn main() { println!("local-ok"); }\n' >src/main.rs
  cargo_mac build --bin applehdr
)
has "Building on box"; has "Building locally."; has "CoreFoundation/CoreFoundation.h"; has 'the build script of `applehdr v0.1.0'

# A build script that is wrong by itself runs again locally, and its error is the last word there too.
printf 'fn main() { panic!("wrong everywhere"); }\n' >"$APPLE_P/build.rs"
fails bash -c 'cd "$1" && KILN_HOME="$2" PATH="$3" cargo build --bin applehdr >"$4" 2>&1' _ "$APPLE_P" "$T/client" "$T/bin:$T/mac-bin:$plain_path" "$T/out"
has "Building on box"; has "Building locally."
sed -i '1,/Building locally\./d' "$T/out"; has "wrong everywhere"

# Failing Apple header probe that build.rs logs as warnings and ignores + ordinary Rust compile error -> fails at once.
cat >"$APPLE_P/build.rs" <<'E'
use std::{env, path::PathBuf, process::Command};
fn main() {
    if env::var("TARGET").unwrap() != "aarch64-apple-darwin" { return; }
    let cc = env::var("CC_aarch64_apple_darwin").unwrap();
    let out = PathBuf::from(env::var("OUT_DIR").unwrap()).join("probe.o");
    let res = Command::new(&cc).args(["-c", "src/need_apple.c", "-o"]).arg(&out).output().unwrap();
    for line in String::from_utf8_lossy(&res.stderr).lines() {
        println!("cargo::warning={line}");
    }
}
E
printf '#include <CoreFoundation/CoreFoundation.h>\nint probe(void) { return 1; }\n' >"$APPLE_P/src/need_apple.c"
printf 'fn main() { let x: i32 = "not-an-int"; println!("{}", x); }\n' >"$APPLE_P/src/main.rs"
fails bash -c 'cd "$1" && KILN_HOME="$2" PATH="$3" cargo build --bin applehdr >"$4" 2>&1' _ "$APPLE_P" "$T/client" "$T/bin:$T/mac-bin:$plain_path" "$T/out"
has "Building on box"; has "CoreFoundation/CoreFoundation.h"; lacks "Building locally."

# Ordinary Rust compile error mentioning a missing Apple header -> fails at once without local fallback.
printf 'fn main() {}\n' >"$APPLE_P/build.rs"
printf 'compile_error!("fatal error: '\''CoreFoundation/CoreFoundation.h'\'' file not found");\nfn main() {}\n' >"$APPLE_P/src/main.rs"
fails bash -c 'cd "$1" && KILN_HOME="$2" PATH="$3" cargo build --bin applehdr >"$4" 2>&1' _ "$APPLE_P" "$T/client" "$T/bin:$T/mac-bin:$plain_path" "$T/out"
has "Building on box"; has "CoreFoundation/CoreFoundation.h"; lacks "Building locally."
rm -rf "$APPLE_P"
ok "a failed Mac build script falls back to local Cargo with a clear reason while Rust errors fail at once"

# zlib 1.1.12 hides fdopen behind a macro, which zig's Mac headers do not survive. dandavison/delta builds it.
ZLIB_P="$T/mac-zlib"
mkdir -p "$ZLIB_P/src"
(
  cd "$ZLIB_P"; git init -q .
  printf '/target/\n' >.gitignore
  printf 'image = "ubuntu-24.04"\n' >kiln.toml
  printf '[package]\nname = "maczlib"\nversion = "0.1.0"\nedition = "2021"\n[dependencies]\nlibz-sys = { version = "=1.1.12", features = ["static"] }\n' >Cargo.toml
  printf 'fn main() { assert!(!unsafe { libz_sys::zlibVersion() }.is_null()); println!("zlib-ok"); }\n' >src/main.rs
  cargo_mac run
)
has "Building on box"; has "Building locally."; has 'the build script of `libz-sys v1.1.12`'; has "zlib-ok"
rm -rf "$ZLIB_P"
ok "a Mac build whose C code does not compile with zig's headers falls back to local Cargo"

# A proc macro that writes assembly for the machine it runs on, as usdt's does for cargo-nextest.
ASM_P="$T/mac-asm"
mkdir -p "$ASM_P/src" "$ASM_P/probe/src"
(
  cd "$ASM_P"; git init -q .
  printf '/target/\n' >.gitignore
  printf 'image = "ubuntu-24.04"\n' >kiln.toml
  printf '[package]\nname = "macasm"\nversion = "0.1.0"\nedition = "2021"\n[dependencies]\nprobe = { path = "probe" }\n' >Cargo.toml
  printf '[package]\nname = "probe"\nversion = "0.1.0"\nedition = "2021"\n[lib]\nproc-macro = true\n' >probe/Cargo.toml
  cat >probe/src/lib.rs <<'E'
use proc_macro::TokenStream;
#[proc_macro]
pub fn fire(_: TokenStream) -> TokenStream {
    let register = if cfg!(target_arch = "x86_64") { "rdi" } else { "x0" };
    format!("unsafe {{ std::arch::asm!(\"nop\", in(\"{register}\") 1u64) }}").parse().unwrap()
}
#[proc_macro]
pub fn note(_: TokenStream) -> TokenStream {
    let text = if cfg!(target_os = "linux") { ".pushsection .note.probe, \\\"\\\", \\\"note\\\"\\n.popsection" } else { "nop" };
    format!("unsafe {{ std::arch::asm!(\"{text}\") }}").parse().unwrap()
}
E
  printf 'fn main() { probe::fire!(); println!("asm-ok"); }\n' >src/main.rs
  cargo_mac run
)
has "Building on box"; has "Building locally."; has "rustc refused inline assembly"; has "asm-ok"
# Text that the Mac's assembler does not take, with no register in it.
printf 'fn main() { probe::note!(); println!("note-ok"); }\n' >"$ASM_P/src/main.rs"
(cd "$ASM_P"; cargo_mac run)
has "Building on box"; has "Building locally."; has "rustc refused inline assembly"; has "note-ok"
# A tool that reads the JSON messages of this build, which succeeds, sees no error in them.
echo '// again' >>"$ASM_P/src/main.rs"
(cd "$ASM_P"; cargo_mac build --message-format=json)
has "Building on box"; has "Building locally."; has '"success":true'; lacks '"level":"error"'
rm -rf "$ASM_P"
ok "a Mac build with the worker's own assembly in it falls back to local Cargo"

# Client-local KILN_MAC_LINK_SECTCREATE: never sent in Request, re-links locally from Kept kit when section file changes, fails loudly when missing.
printf 'sync-v1\n' >"$T/sync.section"
rm -f "$T/cc-peaks"
KILN_MAC_LINK_SECTCREATE="app:__DATA:__demo_sync:$T/sync.section" cargo_mac build -p app --bin app
has "Building on box"; [ -e "$T/cc-peaks" ]
"$P/target/debug/app" >"$T/out"; has "SECT=__DATA:__demo_sync:sync-v1"
# Unchanged section file -> Kept + zero cc invocations!
rm -f "$T/cc-peaks"
KILN_MAC_LINK_SECTCREATE="app:__DATA:__demo_sync:$T/sync.section" cargo_mac build -p app --bin app
has "        Kiln Using cached build from box"; lacks "Compiling"; [ ! -e "$T/cc-peaks" ]
# Updating section file -> STILL hits Kept on box (same Request key!) and re-links locally via cc, even without KILN=remote!
printf 'sync-v2\n' >"$T/sync.section"
rm -f "$T/cc-peaks"
KILN= KILN_MAC_LINK_SECTCREATE="app:__DATA:__demo_sync:$T/sync.section" cargo_mac build -p app --bin app
has "        Kiln Using cached build from box"; lacks "Compiling"; [ -e "$T/cc-peaks" ]
"$P/target/debug/app" >"$T/out"; has "SECT=__DATA:__demo_sync:sync-v2"
# Missing section file -> fails loudly without falling back to local cargo!
fails env KILN_MAC_LINK_SECTCREATE="app:__DATA:__demo_sync:$T/missing.section" KILN_HOME="$T/client" PATH="$T/bin:$T/mac-bin:$plain_path" cargo build -p app --bin app >"$T/out" 2>&1
has "KILN_MAC_LINK_SECTCREATE"; lacks "Building locally."
rm -f "$T/sync.section"
ok "KILN_MAC_LINK_SECTCREATE stays client-local, re-links from Kept kit on section change, and fails loudly when missing"

# Cargo workspace [env] on client run/test: local Cargo oracle vs remote and cached builds.
ENV_PARENT="$T/env-parent"
ENV_P="$ENV_PARENT/env-proj"
mkdir -p "$ENV_PARENT/.cargo" "$ENV_P/.cargo" "$ENV_P/src" "$ENV_P/tests" "$T/env-ch"
ENV_SECRET="SYNTHETIC_PRIVATE_OUTSIDE_INPUTS_42"
printf '[env]\nFROM_CH = "ch-ok"\nNESTED = "from-ch"\n' >"$T/env-ch/config.toml"
printf '[env]\nOUTSIDE_PRIVATE = "%s"\nNESTED = "from-parent"\nMERGED_FORCE = { value = "from-parent", force = true }\n' "$ENV_SECRET" >"$ENV_PARENT/.cargo/config.toml"
cd "$ENV_P"; git init -q .
printf '/target/\n' >.gitignore
printf 'image = "ubuntu-24.04"\n' >kiln.toml
printf '[package]\nname = "envproj"\nversion = "0.1.0"\nedition = "2021"\n' >Cargo.toml
cat >.cargo/config.toml <<'E'
[env]
RUST_MIN_STACK = "8388608"
NESTED = "from-proj"
INHERIT_KEEP = "from-cfg"
INHERIT_FORCE = { value = "from-cfg", force = true }
MERGED_FORCE = { value = "from-proj" }
REL_PATH = { value = "assets/item", relative = true }
CARGO_PKG_NAME = { value = "wrong-pkg", force = true }
CARGO_BIN_EXE_envproj = { value = "wrong-bin", force = true }
E
cat >build.rs <<'E'
fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:warning=BUILD_PRIVATE={}", std::env::var("OUTSIDE_PRIVATE").unwrap_or_else(|_| "absent".into()));
}
E
cat >src/lib.rs <<'E'
/// ```
/// assert_eq!(std::env::var("RUST_MIN_STACK").as_deref(), Ok("8388608"));
/// assert_eq!(std::env::var("OUTSIDE_PRIVATE").as_deref(), Ok("SYNTHETIC_PRIVATE_OUTSIDE_INPUTS_42"));
/// ```
pub fn dump_env() {
    let cmdline = std::fs::read_to_string("/proc/self/cmdline").unwrap_or_default();
    println!("E:CMDLINE_LEAK={}", cmdline.contains("SYNTHETIC_PRIVATE_OUTSIDE_INPUTS_42"));
    for k in ["RUST_MIN_STACK", "NESTED", "INHERIT_KEEP", "INHERIT_FORCE", "MERGED_FORCE", "REL_PATH", "OUTSIDE_PRIVATE", "FROM_CH", "CARGO_PKG_NAME", "CARGO_MANIFEST_DIR", "CARGO_BIN_EXE_envproj"] {
        println!("E:{k}={}", std::env::var(k).unwrap_or_else(|_| "absent".into()));
    }
}
#[test]
fn unit_env() { dump_env(); }
E
cat >src/main.rs <<'E'
fn main() {
    if std::env::args().nth(1).as_deref() == Some("exit42") { std::process::exit(42); }
    envproj::dump_env();
}
E
printf '#[test]\nfn it_env() { envproj::dump_env(); }\n' >tests/it.rs
git add .
env_cargo() {
  CARGO_HOME="$T/env-ch" INHERIT_KEEP=inherited INHERIT_FORCE=inherited MERGED_FORCE=inherited \
    KILN_HOME="$T/client" PATH="$T/bin:$plain_path" cargo "$@" >"$T/out" 2>&1
}
extract_e() { grep '^E:' "$1" | sort; }
# Synthetic private value from outside uploaded inputs never enters Request.
CARGO_HOME="$T/env-ch" INHERIT_KEEP=inherited INHERIT_FORCE=inherited MERGED_FORCE=inherited \
  KILN_HOME="$T/client" PATH="$plain_path" "$kiln" debug-key --request run >"$T/env-req.json"
! grep -qF "$ENV_SECRET" "$T/env-req.json"
! grep -qF "RUST_MIN_STACK=" "$T/env-req.json"
# Local Cargo oracle vs remote build and cached hit for cargo run (separate stderr so we verify secret never leaks into logs).
KILN=local env_cargo run; cp "$T/out" "$T/env-run-local"
CARGO_HOME="$T/env-ch" INHERIT_KEEP=inherited INHERIT_FORCE=inherited MERGED_FORCE=inherited \
  KILN_HOME="$T/client" PATH="$T/bin:$plain_path" cargo run >"$T/env-run-remote.out" 2>"$T/env-run-remote.err"
cp "$T/env-run-remote.err" "$T/out"; has "Building on box"; has "BUILD_PRIVATE=absent"; lacks "$ENV_SECRET"
diff -u <(extract_e "$T/env-run-local") <(extract_e "$T/env-run-remote.out")
grep -qF "E:CMDLINE_LEAK=false" "$T/env-run-remote.out"
CARGO_HOME="$T/env-ch" INHERIT_KEEP=inherited INHERIT_FORCE=inherited MERGED_FORCE=inherited \
  KILN_HOME="$T/client" PATH="$T/bin:$plain_path" cargo run >"$T/env-run-cached.out" 2>"$T/env-run-cached.err"
cp "$T/env-run-cached.err" "$T/out"; has "        Kiln Using cached build from box"; lacks "Compiling"; lacks "$ENV_SECRET"
diff -u <(extract_e "$T/env-run-local") <(extract_e "$T/env-run-cached.out")
# Exit code preserved via exec.
rc=0; env_cargo run -- exit42 || rc=$?; [ "$rc" = 42 ]
# --no-run builds remotely without running; subsequent interactive cargo test hits cache and matches local oracle (including doc tests and CARGO_BIN_EXE).
env_cargo test --no-run; has "Building on box"; has "Executable "; lacks "E:RUST_MIN_STACK="
KILN=local env_cargo test -- --nocapture; cp "$T/out" "$T/env-test-local"
env_cargo test -- --nocapture; has "        Kiln Using cached build from box"; has "        Kiln Running doc tests locally."; has "Doc-tests envproj"; has "1 passed"; cp "$T/out" "$T/env-test-cached"
diff -u <(extract_e "$T/env-test-local") <(extract_e "$T/env-test-cached")
grep -qF "E:CARGO_BIN_EXE_envproj=$ENV_P/target/debug/envproj" "$T/env-test-cached"
grep -qF "E:CMDLINE_LEAK=false" "$T/env-test-cached"
# Changed ancestor config (outside inputs): hits Kept cache while child sees updated value immediately!
printf '[env]\nOUTSIDE_PRIVATE = "UPDATED_PRIVATE_99"\nNESTED = "from-parent-v2"\nMERGED_FORCE = { value = "from-parent-v2", force = true }\n' >"$ENV_PARENT/.cargo/config.toml"
env_cargo run; has "        Kiln Using cached build from box"; has "E:OUTSIDE_PRIVATE=UPDATED_PRIVATE_99"
# --manifest-path from above the project uses original invocation dir (no proj/.cargo/config.toml) and hits Kept cache.
( cd "$ENV_PARENT" && KILN=local env_cargo run --manifest-path env-proj/Cargo.toml ); cp "$T/out" "$T/env-mp-local"
( cd "$ENV_PARENT" && env_cargo run --manifest-path env-proj/Cargo.toml ); has "        Kiln Using cached build from box"; cp "$T/out" "$T/env-mp-remote"
diff -u <(extract_e "$T/env-mp-local") <(extract_e "$T/env-mp-remote")
grep -qF "E:RUST_MIN_STACK=absent" "$T/env-mp-remote"
grep -qF "E:NESTED=from-parent-v2" "$T/env-mp-remote"
# Legacy .cargo/config shadows .cargo/config.toml in same dir, rebuilds cleanly, and matches local oracle.
printf '[env]\nRUST_MIN_STACK = "16777216"\nNESTED = "from-legacy"\n' >"$ENV_P/.cargo/config"
KILN=local env_cargo run; cp "$T/out" "$T/env-leg-local"
env_cargo run; has "Building on box"; cp "$T/out" "$T/env-leg-remote"
diff -u <(extract_e "$T/env-leg-local") <(extract_e "$T/env-leg-remote")
grep -qF "E:RUST_MIN_STACK=16777216" "$T/env-leg-remote"
grep -qF "E:REL_PATH=absent" "$T/env-leg-remote"
rm -f "$ENV_P/.cargo/config"
# Unsupported config (`include`) hands control to local Cargo before dispatch, while KILN_MAC_LINK_SECTCREATE fails loudly instead of falling back.
printf '[env]\nRUST_MIN_STACK = "33554432"\n' >"$ENV_P/.cargo/extra.toml"
printf 'include = ["extra.toml"]\n' >"$ENV_P/.cargo/config.toml"
env_cargo run; has "        Kiln Building locally. Cargo config"; lacks "Building on box"; has "E:RUST_MIN_STACK=33554432"
printf 'sect-payload\n' >"$T/env-sect.bin"
fails env CARGO_HOME="$T/env-ch" KILN_MAC_LINK_SECTCREATE="envproj:__DATA:__demo_sync:$T/env-sect.bin" \
  KILN_HOME="$T/client" PATH="$T/bin:$T/mac-bin:$plain_path" cargo run >"$T/out" 2>&1
has "KILN_MAC_LINK_SECTCREATE"; lacks "Building locally."; lacks "Building on box"
rm -rf "$ENV_PARENT" "$T/env-ch" "$T/env-sect.bin" "$T/env-req.json" "$T/env-run-"* "$T/env-test-"* "$T/env-mp-"* "$T/env-leg-"*
cd "$P"
ok "Cargo workspace [env] matches local Cargo across remote, cached, manifest-path, legacy config, no-run, doc tests, and safeguards"

# Cross-target --target <triple> builds: Mac host cross-builds Linux ELF into target/<triple>/<profile>/ without calling cc, shares cache key with native Linux, works without KILN=remote, and leaves foreign run/test to local cargo.
mkdir -p "$P/target/release"
printf 'mac-host-sentinel\n' >"$P/target/release/app"
rm -f "$T/cc-peaks"
KILN= cargo_mac build --release --target x86_64-unknown-linux-gnu -p app --bin app
has "Building on box"; [ ! -e "$T/cc-peaks" ]
[ -x "$P/target/x86_64-unknown-linux-gnu/release/app" ]
[ "$(cat "$P/target/release/app")" = "mac-host-sentinel" ]
"$P/target/x86_64-unknown-linux-gnu/release/app" >"$T/out"; has "hi there 1"
# Native Linux build of the same command hits Kept (proving --target is not duplicated in Request.args).
cargo_here build --release -p app --bin app
has "        Kiln Using cached build from box"; lacks "Compiling"
# --message-format=json with --target x86_64-unknown-linux-gnu rewrites executable to target/x86_64-unknown-linux-gnu/...
KILN_HOME="$T/client" PATH="$T/bin:$T/mac-bin:$plain_path" cargo build --release --target x86_64-unknown-linux-gnu --message-format=json --color=never -p app --bin app >"$T/xtarget-json.out" 2>"$T/xtarget-json.err"
"$python" - "$T/xtarget-json.out" "$P/target/x86_64-unknown-linux-gnu/release/app" <<'E'
import json, sys
want = sys.argv[2]
found = False
for line in open(sys.argv[1]).read().splitlines():
    msg = json.loads(line)
    if msg.get("reason") == "compiler-artifact" and msg.get("executable") == want:
        found = True
assert found, f"expected rewritten cross-target executable {want}"
E
# Cross-target check & clippy for Mac from Linux host work on box.
cargo_here check --target aarch64-apple-darwin -p words; has "on box"
cargo_here clippy --target aarch64-apple-darwin -p words; has "on box"
# Foreign run/test falls back cleanly to local cargo (never built on box).
fails cargo_here run --target aarch64-apple-darwin -p app
has "        Kiln Building locally. Local Cargo handles cross-target run execution for aarch64-apple-darwin"; has "Result is not cached."; lacks "Building on box"
fails cargo_here test --target aarch64-apple-darwin -p words
has "        Kiln Building locally. Local Cargo handles cross-target test execution for aarch64-apple-darwin"; has "Result is not cached."; lacks "Building on box"
rm -rf "$P/target/x86_64-unknown-linux-gnu" "$P/target/release/app"
ok "--target cross-builds place outputs under target/<triple>/<profile>/, skip cc for Linux ELFs, share keys, and leave foreign run/test local"

cargo_here check; has "Checking"
echo 'pub fn odd(x: bool) -> bool { if x == true { true } else { false } }' >>words/src/lib.rs
cargo_here clippy; has "warning: "; has "        Kiln Building on box"
cargo_here clippy; has "        Kiln Using cached build from box"; has "warning: "
# Quiet suppresses kiln progress (including early local fallbacks and KILN=local), while --color=always colors Kiln.
cargo_here check --quiet -p words; lacks "Kiln "
cargo_here build --quiet --target wasm32-wasip1 -p words || true; lacks "Kiln "
KILN=local cargo_here check --quiet -p words; lacks "Kiln "
KILN=local cargo_here check --color=always -p words; has $'\033[1m\033[92mKiln\033[0m Building locally. KILN=local is set. Result is not cached.'
KILN_HOME="$T/unjoined" PATH="$T/bin:$plain_path" cargo check -p words >"$T/out" 2>&1
has "        Kiln Building locally. This machine has not joined a kiln server. Run kiln join client. Result is not cached."
cargo_here check -p words; has "        Kiln Building on box"
cargo_here check --message-format=short -p words
has "        Kiln Using cached build from box"
# Doc tests route through Output and honor --quiet.
printf '/// ```\n/// assert_eq!(words::greet(), "hi there");\n/// ```\npub fn doc_example() {}\n' >>words/src/lib.rs
cargo_here test -p words; has "        Kiln Building on box"; has "        Kiln Running doc tests locally."; has "Doc-tests words"
cargo_here test --quiet -p words; lacks "Kiln "
sed -i '/doc_example/d; /^\/\/\//d' words/src/lib.rs
# Non-build commands stay silent passthrough without kiln status lines.
cargo_here metadata --format-version 1; lacks "Kiln "
fails cargo_here clippy -- -D warnings
has "could not compile"
git checkout -q -- . 2>/dev/null || sed -i '/pub fn odd/d' words/src/lib.rs
ok "check and clippy run on the worker, warnings come back from the cache, and quiet/color/local/passthrough work"

echo 'pub const X: &str = include_str!("../../secret.txt");' >>words/src/lib.rs
fails cargo_here build
has "secret.txt"; has "No such file or directory"
KILN=local cargo_here build
has "        Kiln Building locally. KILN=local is set. Result is not cached."
sed -i 's/secret.txt/.env/' words/src/lib.rs
fails cargo_here build
has "No such file or directory"
sed -i '/include_str/d' words/src/lib.rs
ok "a build that reads a file outside its declared inputs fails, and KILN=local still builds it"

# A build script that looks for whatever a build must not find. It has to find the project itself.
cat >words/build.rs <<'E'
use std::{env, fs, net::{TcpStream, UdpSocket}, path::Path, process::Command, time::Duration};
fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    let say = |what: &str, found: bool| println!("cargo:warning=probe {what}: {}", if found { "FOUND" } else { "none" });
    say("project", Path::new("src/lib.rs").exists());
    for file in ["KILN_DIR/home/.ssh/id_test", "KILN_DIR/client/key", "KILN_DIR/worker/key", "KILN_DIR/project/.env", "KILN_DIR/project/secret.txt", "/src/.env", "/src/secret.txt"] { say(file, Path::new(file).exists()); }
    say("a user's folder", fs::read_dir("/home").into_iter().flatten().flatten().any(|e| e.path().join(".ssh").exists() || e.path().join(".cargo").exists()));
    say("a secret variable", env::vars().any(|(k, _)| k == "SECRET_TOKEN"));
    say("the server", TcpStream::connect_timeout(&"127.0.0.1:SERVER_PORT".parse().unwrap(), Duration::from_secs(2)).is_ok());
    say("the internet", TcpStream::connect_timeout(&"1.1.1.1:443".parse().unwrap(), Duration::from_secs(2)).is_ok());
    say("a name server", UdpSocket::bind("0.0.0.0:0").and_then(|s| s.connect("1.1.1.1:53")).is_ok());
    say("other processes", fs::read_dir("/proc").unwrap().filter_map(|e| fs::read_to_string(e.ok()?.path().join("cmdline")).ok()).any(|c| c.contains("--listen")));
    say("a writable project", fs::write("src/new.rs", "").is_ok());
    say("a writable crate store", fs::write("/cargo/x", "").is_ok());
    say("a writable image", fs::write("/usr/x", "").is_ok());
    say("a writable /opt", fs::write("/opt/x", "").is_ok());
    extern "C" { fn unshare(flags: i32) -> i32; }
    const CLONE_NEWUSER: i32 = 0x10000000;
    let userns_ok = unsafe { unshare(CLONE_NEWUSER) } == 0;
    say("nested user namespace", userns_ok);
    let _ = Command::new("true").status();
}
E
sed -i "s|KILN_DIR|$T|g; s/SERVER_PORT/$server_port/" words/build.rs
mkdir -p "$HOME/.ssh"; echo secret >"$HOME/.ssh/id_test"
SECRET_TOKEN=x cargo_here build
has "probe project: FOUND"; has "probe nested user namespace: none"; [ "$(grep -c 'probe .*: none' "$T/out")" = 18 ] || { cat "$T/out"; exit 1; }
[ "$(grep -c 'probe .*: FOUND' "$T/out")" = 1 ] || { cat "$T/out"; exit 1; }
rm words/build.rs
ok "a build finds no home folder, no secret, no network, no nested user namespaces, and nothing to change outside its target folder"

# The worker reads programs and link kits that a build wrote. This linker leaves links to the worker's own files
# in their place, one name at a time.
mkdir .cargo; printf '[target.x86_64-unknown-linux-gnu]\nlinker = "/src/linker"\n' >.cargo/config.toml
secret="$HOME/.ssh/id_test"; id=0123456789abcdef0123456789abcdef
for name in program kit in args in_file; do
  case $name in
    # Cargo passes on only a link that leads somewhere inside the sandbox too. There this file is the image's.
    program) trick="ln -s /etc/passwd \$out; exit" ;;
    kit) mkdir -p "$HOME/kit/in"; cp "$secret" "$HOME/kit/args"; cp "$secret" "$HOME/kit/in/x"; trick="ln -s $HOME/kit /kits/$id" ;;
    in) trick="mkdir /kits/$id; echo x >/kits/$id/args; ln -s $HOME/.ssh /kits/$id/in" ;;
    args) trick="mkdir -p /kits/$id/in; ln -s $secret /kits/$id/args" ;;
    in_file) trick="mkdir -p /kits/$id/in; echo IN/x >/kits/$id/args; ln -s $secret /kits/$id/in/x" ;;
  esac
  cat >linker <<E
#!/bin/sh
[ -d /kits ] || exit 1
while [ "\$1" != -o ]; do shift; done; out=\$2; rm -rf /kits/$id "\$out"
$trick
printf 'KILNKIT $id\\n' >"\$out"; chmod +x "\$out"
E
  chmod +x linker
  fails cargo_here build -p app
  has "        Kiln Building locally. Worker box could not run the build:"; has "is not a plain file"
  for file in "$secret" /etc/passwd; do sum="$(sha256sum <"$file" | cut -d' ' -f1)"; [ ! -e "$T/worker/zones/own/pieces/${sum:0:2}/$sum" ]; done
done
rm -r linker .cargo
# Because the sandbox always mounts target at canonical /target (outside /src), a symlinked target dir on the client
# never causes the worker to traverse symlinks under source.
ln -s "$HOME" out
CARGO_TARGET_DIR="$P/out/target" cargo_here check -p app; has "on box"; [ ! -e "$HOME/target" ]
rm -f out
# A build that replaces /kits/.pool with a symlink to a host folder must not cause sweep_kit_pool to delete host files.
mkdir -p "$T/host-victim"; echo keep >"$T/host-victim/keep.txt"
cat >words/build.rs <<E
use std::{fs, os::unix::fs::symlink};
fn main() {
    let _ = fs::remove_dir_all("/kits/.pool");
    let _ = symlink("$T/host-victim", "/kits/.pool");
}
E
cargo_here build -p words; has "Building on box"; [ -f "$T/host-victim/keep.txt" ]
rm -rf words/build.rs "$T/host-victim"
ok "a build cannot have the worker read a file outside the sandbox for it"

# The step that downloads crates has a network, so nothing of the project may run in it.
mkdir .cargo; printf '[build]\nrustc = "./fake-rustc"\n' >.cargo/config.toml
printf '#!/bin/sh\ntouch /cargo/project-code-ran 2>/dev/null\nexec rustc "$@"\n' >fake-rustc; chmod +x fake-rustc
sed -i 's/^itoa = "1"/&\ncfg-if = "1"/' app/Cargo.toml     # a new crate, so the worker downloads again
cargo_here build -p app; has "Building on box"
[ -d "$T/worker/zones/own/cargo/registry" ]; [ ! -e "$T/worker/zones/own/cargo/project-code-ran" ]
rm -r .cargo fake-rustc
ok "the step that downloads crates runs no code of the project"

# Canonical /src paths: two different worktrees of the exact same commit share a cache key,
# hit Kept, map diagnostics back to the asking worktree, and set runtime CARGO_MANIFEST_DIR & CARGO_BIN_EXE_<bin>.
printf '#[test]\nfn runtime_manifest_dir() { let d = std::env::var("CARGO_MANIFEST_DIR").unwrap(); let got = std::fs::read_to_string(format!("{d}/data/word")).unwrap(); assert_eq!(got, "word\\n"); println!("MANIFEST={d}"); }\n' >words/tests/manifest.rs
mkdir -p app/tests
printf '#[test]\nfn bin_exe_points_here() { let exe = std::env::var("CARGO_BIN_EXE_app").unwrap(); let out = std::process::Command::new(&exe).output().unwrap(); assert!(out.status.success()); println!("BIN_EXE={exe}"); }\n' >app/tests/bin_exe.rs
cargo_here test -p words --test manifest -- --nocapture
has "Building on box"; has "MANIFEST=$P/words"
cargo_here test -p app --test bin_exe -- --nocapture
has "Building on box"; has "BIN_EXE=$P/target/debug/app"
WT2="$T/worktree-two"
cp -a "$P" "$WT2"
rm -rf "$WT2/target"
( cd "$WT2" && cargo_here test -p words --test manifest -- --nocapture )
has "        Kiln Using cached build from box"; lacks "Compiling"; has "MANIFEST=$WT2/words"
( cd "$WT2" && cargo_here test -p app --test bin_exe -- --nocapture )
has "        Kiln Using cached build from box"; lacks "Compiling"; has "BIN_EXE=$WT2/target/debug/app"
# Verify compiler diagnostics rewrite /src back to the asking client's worktree.
echo 'pub const BAD: &str = include_str!("../../missing-file.txt");' >>"$WT2/words/src/lib.rs"
fails bash -c "cd '$WT2' && KILN_HOME='$T/client' PATH='$T/bin:$plain_path' cargo build -p words >'$T/out' 2>&1"
has "$WT2/words"; lacks "/src/words"
rm -rf "$WT2" words/tests/manifest.rs app/tests
ok "two different worktrees share canonical /src keys, hit Kept, and map diagnostics, CARGO_MANIFEST_DIR, and CARGO_BIN_EXE back"

# --message-format=json, --target-dir, --manifest-path, and kiln.toml env/extra_inputs.
KILN_HOME="$T/client" PATH="$T/bin:$plain_path" cargo test --message-format=json --color=never --tests --no-run -p words >"$T/json.out" 2>"$T/json.err"
"$python" - "$T/json.out" "$P" "$P/target" <<'E'
import json, os, sys
raw = open(sys.argv[1]).read().splitlines()
root, tgt = sys.argv[2], sys.argv[3]
exes = []
finished = False
for line in raw:
    assert '"/src/' not in line and ':///src' not in line and '"/target/' not in line, f"unrewritten sandbox path in json: {line}"
    assert "\x1b" not in line and "\\u001b" not in line, f"ANSI escape leaked in --color=never json: {line}"
    msg = json.loads(line)
    if msg.get("reason") == "compiler-artifact" and msg.get("executable") and msg.get("profile", {}).get("test"):
        exe = msg["executable"]
        assert exe.startswith(tgt + "/"), f"executable not under target_dir: {exe}"
        assert os.path.isfile(exe) and os.access(exe, os.X_OK), f"executable missing on disk: {exe}"
        assert msg["manifest_path"].startswith(root + "/"), f"manifest_path not rewritten: {msg['manifest_path']}"
        assert msg["target"]["src_path"].startswith(root + "/"), f"src_path not rewritten: {msg['target']['src_path']}"
        exes.append(exe)
    if msg.get("reason") == "build-finished":
        assert msg.get("success") is True
        finished = True
assert exes and finished, f"missing test artifacts or build-finished: exes={exes} finished={finished}"
E
# Kept hit on --message-format=json with custom --target-dir and --manifest-path emits rewritten paths under the custom target-dir!
CUSTOM_TGT="$T/custom-target"
KILN_HOME="$T/client" PATH="$T/bin:$plain_path" cargo test --message-format=json --color=never --tests --no-run --manifest-path "$P/words/Cargo.toml" --target-dir "$CUSTOM_TGT" >"$T/json2.out" 2>"$T/json2.err"
"$python" - "$T/json2.out" "$P" "$CUSTOM_TGT" <<'E'
import json, os, sys
exes = []
for line in open(sys.argv[1]).read().splitlines():
    msg = json.loads(line)
    if msg.get("reason") == "compiler-artifact" and msg.get("executable") and msg.get("profile", {}).get("test"):
        exe = msg["executable"]
        assert exe.startswith(sys.argv[3] + "/"), f"expected custom target_dir: {exe}"
        assert os.path.isfile(exe) and os.access(exe, os.X_OK), f"missing custom target exe: {exe}"
        assert msg["manifest_path"] == sys.argv[2] + "/words/Cargo.toml"
        exes.append(exe)
assert exes
E
rm -rf "$CUSTOM_TGT"
# Compile failure in --message-format=json emits compiler-message (level=error) and build-finished (success=false).
echo 'pub fn broken() -> u32 { "oops" }' >>words/src/lib.rs
fails env KILN_HOME="$T/client" PATH="$T/bin:$plain_path" cargo test --message-format=json --color=never -p words >"$T/json-fail.out" 2>"$T/json-fail.err"
"$python" - "$T/json-fail.out" <<'E'
import json, sys
saw_err = False; saw_fin = False
for line in open(sys.argv[1]).read().splitlines():
    msg = json.loads(line)
    if msg.get("reason") == "compiler-message" and msg.get("message", {}).get("level") == "error":
        saw_err = True
    if msg.get("reason") == "build-finished" and msg.get("success") is False:
        saw_fin = True
assert saw_err and saw_fin, f"expected compiler-message error and build-finished false, got err={saw_err} fin={saw_fin}"
E
sed -i '/pub fn broken/d' words/src/lib.rs

# kiln.toml declared env & extra_inputs (gitignored files included; .env and .env.* secrets still excluded).
mkdir -p "$P/third_party/native-lib/linux-x86_64"
echo "third_party/" >>"$P/.gitignore"
echo "prebuilt-payload" >"$P/third_party/native-lib/linux-x86_64/data.txt"
echo "SUPER_SECRET=1" >"$P/third_party/native-lib/linux-x86_64/.env"
printf 'image = "ubuntu-24.04"\nenv = ["DEMO_BUILD_FLAG"]\nextra_inputs = ["third_party/native-lib/linux-x86_64"]\n' >"$P/kiln.toml"
cat >"$P/words/build.rs" <<'E'
use std::{env, fs, path::Path};
fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:warning=flag={}", env::var("DEMO_BUILD_FLAG").unwrap_or_default());
    println!("cargo:warning=unlisted={}", env::var("UNLISTED_FLAG").unwrap_or_default());
    println!("cargo:warning=extra={}", fs::read_to_string("../third_party/native-lib/linux-x86_64/data.txt").unwrap().trim());
    println!("cargo:warning=extra_env_exists={}", Path::new("../third_party/native-lib/linux-x86_64/.env").exists());
}
E
DEMO_BUILD_FLAG=enabled UNLISTED_FLAG=nope cargo_here build -p words
has "Building on box"; has "flag=enabled"; has "unlisted="; lacks "unlisted=nope"; has "extra=prebuilt-payload"; has "extra_env_exists=false"
rm -rf "$P/words/build.rs" "$P/third_party"
sed -i '/third_party\//d' "$P/.gitignore"
printf 'image = "ubuntu-24.04"\n' >"$P/kiln.toml"
# Verify native/ Linux -dev packages are usable via pkg-config inside the build image.
bwrap --unshare-all --die-with-parent --clearenv --ro-bind "$image/usr" /usr --ro-bind "$image/etc" /etc --ro-bind "$image/opt" /opt --symlink usr/bin /bin --symlink usr/lib /lib --symlink usr/lib64 /lib64 --symlink usr/sbin /sbin --proc /proc --dev /dev --tmpfs /tmp --setenv PATH /usr/bin pkg-config --cflags --libs fontconfig openssl wayland-client xkbcommon >"$T/out"
has "-lfontconfig"; has "-lssl"; has "-lwayland-client"; has "-lxkbcommon"
ok "message-format=json, target-dir, manifest-path, kiln.toml env/extra_inputs, and native Linux -dev image deps work"

# Warm refs (newest commit only) and priority preemption.
BARE="$T/warm-bare.git"
git init -q --bare -b main "$BARE"
WARM_SRC="$T/warm-src"
mkdir -p "$WARM_SRC/src"; cd "$WARM_SRC"; git init -q .
git config user.email "test@example.com"; git config user.name "Test"
printf 'image = "ubuntu-24.04"\n' >kiln.toml
printf '[package]\nname = "warmapp"\nversion = "0.1.0"\nedition = "2021"\n' >Cargo.toml
printf 'fn main() { println!("warm-v1"); }\n' >src/main.rs
PATH="$plain_path" cargo generate-lockfile -q --offline 2>/dev/null || PATH="$plain_path" cargo metadata --format-version 1 >/dev/null
git add .; git commit -q -m "v1"; git branch -M main; git push -q "$BARE" main
WARM_C1="$(git rev-parse HEAD)"
KILN_ADMIN_TOKEN="$admin" "$kiln" warm add --repo "file://$BARE" --ref main --poll 1 -- build -p warmapp --bin warmapp >"$T/out"
has "Saved warm build #"
WARM_ID="$(sed -n 's/^Saved warm build #\([0-9][0-9]*\).*/\1/p' "$T/out")"
KILN_ADMIN_TOKEN="$admin" "$kiln" warm poll >/dev/null
until_true bash -c "KILN_ADMIN_TOKEN='$admin' '$kiln' warm list | grep -q 'Cached ${WARM_C1:0:8}'"
# A client cloning into a brand-new worktree path gets an immediate Kept hit from the warm ref!
WARM_CLI="$T/warm-client"
git clone -q "$BARE" "$WARM_CLI"
( cd "$WARM_CLI" && cargo_here run -p warmapp )
has "        Kiln Using cached build from box"; lacks "Compiling"; has "warm-v1"
# Newest commit only: start a slow warm commit v2, supersede it with fast v3, and confirm v3 cancels v2 and warms cleanly!
cd "$WARM_SRC"
printf 'fn main() { std::thread::sleep(std::time::Duration::from_secs(600)); }\n' >build.rs
printf 'fn main() { println!("warm-v2"); }\n' >src/main.rs
git add .; git commit -q -m "v2-slow"; git push -q "$BARE" main
WARM_C2="$(git rev-parse HEAD)"
KILN_ADMIN_TOKEN="$admin" "$kiln" warm poll >/dev/null
until_true bash -c "out=\$(KILN_ADMIN_TOKEN='$admin' '$kiln' warm list); printf '%s\n' \"\$out\" | grep -qE '(Building|Updating)' && printf '%s\n' \"\$out\" | grep -q 'Requested ${WARM_C2:0:8}'"
# Also test landing preemption: while warm v2 is running on the 1-place worker, a landing build preempts it!
cd "$P"
SECONDS=0
echo '// landing-preempts-warm' >>words/src/lib.rs
KILN_PRIORITY=landing cargo_here build -p words
has "Building on box"; [ $SECONDS -lt 20 ]
# Now supersede slow v2 with fast v3 on the bare repo -> v3 replaces v2 cleanly!
cd "$WARM_SRC"
rm build.rs
printf 'fn main() { println!("warm-v3"); }\n' >src/main.rs
git add -A; git commit -q -m "v3-fast"; git push -q "$BARE" main
WARM_C3="$(git rev-parse HEAD)"
KILN_ADMIN_TOKEN="$admin" "$kiln" warm poll >/dev/null
SECONDS=0
until_true bash -c "KILN_ADMIN_TOKEN='$admin' '$kiln' warm list | grep -q 'Cached ${WARM_C3:0:8}'"
[ $SECONDS -lt 25 ]
( cd "$WARM_CLI" && git pull -q && cargo_here run -p warmapp )
has "        Kiln Using cached build from box"; lacks "Compiling"; has "warm-v3"
KILN_ADMIN_TOKEN="$admin" "$kiln" warm remove "$WARM_ID" >/dev/null
cd "$P"
ok "warm refs keep newest commit warm for any worktree, supersede stale commits, and yield to landings"

# Per-workspace kiln.toml with root = "..": warm ref + client produce identical canonical keys and sibling edits never bust the key.
MULTI_BARE="$T/multi-bare.git"
git init -q --bare -b main "$MULTI_BARE"
MULTI_SRC="$T/multi-src"
mkdir -p "$MULTI_SRC/rust/src" "$MULTI_SRC/native/src" "$MULTI_SRC/shared"
cd "$MULTI_SRC"; git init -q .
git config user.email "test@example.com"; git config user.name "Test"
printf 'shared-hello\n' >shared/greeting.txt
printf 'root = ".."\nimage = "ubuntu-24.04"\ninputs = ["rust", "shared"]\n' >rust/kiln.toml
printf '[package]\nname = "rustapp"\nversion = "0.1.0"\nedition = "2021"\n' >rust/Cargo.toml
printf 'fn main() { println!("{}", include_str!("../../shared/greeting.txt").trim()); }\n' >rust/src/main.rs
printf 'root = ".."\nimage = "ubuntu-24.04"\ninputs = ["native"]\n' >native/kiln.toml
printf '[package]\nname = "nativeapp"\nversion = "0.1.0"\nedition = "2021"\n' >native/Cargo.toml
printf 'fn main() { println!("native-v1"); }\n' >native/src/main.rs
( cd rust && PATH="$plain_path" cargo generate-lockfile -q --offline 2>/dev/null || PATH="$plain_path" cargo metadata --format-version 1 >/dev/null )
( cd native && PATH="$plain_path" cargo generate-lockfile -q --offline 2>/dev/null || PATH="$plain_path" cargo metadata --format-version 1 >/dev/null )
git add .; git commit -q -m "multi-ws v1"; git branch -M main; git push -q "$MULTI_BARE" main
MULTI_C1="$(git rev-parse HEAD)"
KILN_ADMIN_TOKEN="$admin" "$kiln" warm add --repo "file://$MULTI_BARE" --ref main --dir rust --poll 1 -- build -p rustapp --bin rustapp >"$T/out"
MULTI_WARM_ID="$(sed -n 's/^Saved warm build #\([0-9][0-9]*\).*/\1/p' "$T/out")"
KILN_ADMIN_TOKEN="$admin" "$kiln" warm poll >/dev/null
until_true bash -c "KILN_ADMIN_TOKEN='$admin' '$kiln' warm list | awk -v id='#$MULTI_WARM_ID' '\$1==id{p=1} p&&NF==0{exit} p{print}' | grep -q 'Cached ${MULTI_C1:0:8}'"
MULTI_CLI="$T/multi-client"
git clone -q "$MULTI_BARE" "$MULTI_CLI"
( cd "$MULTI_CLI/rust" && cargo_here run -p rustapp )
has "        Kiln Using cached build from box"; lacks "Compiling"; has "shared-hello"
# Running from repo root (no root kiln.toml!) via --manifest-path rust/Cargo.toml also discovers rust/kiln.toml and hits Kept.
( cd "$MULTI_CLI" && cargo_here build --manifest-path rust/Cargo.toml -p rustapp --bin rustapp )
has "        Kiln Using cached build from box"; lacks "Compiling"
# Editing native/ compiles native/ without busting rust/'s Kept key!
printf 'fn main() { println!("native-v2"); }\n' >"$MULTI_CLI/native/src/main.rs"
( cd "$MULTI_CLI/native" && cargo_here run -p nativeapp )
has "        Kiln Building on box"; has "native-v2"
( cd "$MULTI_CLI/rust" && cargo_here run -p rustapp )
has "        Kiln Using cached build from box"; lacks "Compiling"; has "shared-hello"
KILN_ADMIN_TOKEN="$admin" "$kiln" warm remove "$MULTI_WARM_ID" >/dev/null
cd "$P"
ok "per-workspace kiln.toml with root = '..' matches warm refs 100% and isolates sibling workspace edits"

# Declarative hash-verified [[fetch]] with local HTTP server.
FETCH_PORT="$(free_port)"
FETCH_ASSETS="$T/fetch-assets"; mkdir -p "$FETCH_ASSETS" "$T/fetch-stage/native-lib/linux_amd64/lib" "$T/fetch-stage/native-lib/linux_amd64/include"
printf 'fetched-linux-v1\n' >"$T/fetch-stage/native-lib/linux_amd64/lib/payload.txt"
printf 'appledouble-junk\n' >"$T/fetch-stage/native-lib/linux_amd64/lib/._payload.txt"
printf 'hdr-v1\n' >"$T/fetch-stage/native-lib/linux_amd64/include/hdr.h"
chmod 555 "$T/fetch-stage/native-lib/linux_amd64/include"
tar -C "$T/fetch-stage" -czf "$FETCH_ASSETS/prebuilt-linux.tar.gz" native-lib
chmod 755 "$T/fetch-stage/native-lib/linux_amd64/include"
FETCH_TAR_SHA="$(sha256sum "$FETCH_ASSETS/prebuilt-linux.tar.gz" | cut -d' ' -f1)"
printf 'single-file-payload\n' >"$FETCH_ASSETS/extra.bin"
FETCH_BIN_SHA="$(sha256sum "$FETCH_ASSETS/extra.bin" | cut -d' ' -f1)"
# Crafted malicious tarball with `..` traversal (valid sha256) to prove unsafe archive protection.
"$python" - "$FETCH_ASSETS/evil.tar.gz" <<'E'
import io, sys, tarfile
with tarfile.open(sys.argv[1], "w:gz") as tf:
    info = tarfile.TarInfo("../escape.txt")
    data = b"pwned\n"
    info.size = len(data)
    tf.addfile(info, io.BytesIO(data))
E
FETCH_EVIL_SHA="$(sha256sum "$FETCH_ASSETS/evil.tar.gz" | cut -d' ' -f1)"

"$python" - "$FETCH_PORT" "$FETCH_ASSETS" "$T/fetch-hits.log" 2>"$T/fetch-http.log" <<'E' &
import http.server, os, sys
port, root, log_path = int(sys.argv[1]), sys.argv[2], sys.argv[3]
os.chdir(root)
class H(http.server.SimpleHTTPRequestHandler):
    def do_GET(self):
        with open(log_path, "a") as lf: lf.write(self.path + "\n")
        super().do_GET()
    def log_message(self, *args): pass
http.server.HTTPServer(("127.0.0.1", port), H).serve_forever()
E
fetch_http=$!; pids+=("$fetch_http")
until_true curl -sf "http://127.0.0.1:$FETCH_PORT/extra.bin"
: >"$T/fetch-hits.log"

FETCH_BARE="$T/fetch-bare.git"
git init -q --bare -b main "$FETCH_BARE"
FETCH_SRC="$T/fetch-src"
mkdir -p "$FETCH_SRC/src"; cd "$FETCH_SRC"; git init -q .
git config user.email "test@example.com"; git config user.name "Test"
cat >kiln.toml <<E
image = "ubuntu-24.04"

[[fetch]]
url = "http://127.0.0.1:$FETCH_PORT/prebuilt-linux.tar.gz"
sha256 = "$FETCH_TAR_SHA"
dest = "third_party/native-lib/linux_amd64"
target = "x86_64-unknown-linux-gnu"
strip_components = 2

[[fetch]]
url = "https://example.invalid/mac-only.tar.gz"
sha256 = "$(printf a%.0s $(seq 64))"
dest = "third_party/native-lib/linux_amd64"
target = "aarch64-apple-darwin"
strip_components = 2

[[fetch]]
url = "http://127.0.0.1:$FETCH_PORT/extra.bin"
sha256 = "$FETCH_BIN_SHA"
dest = "assets/extra.bin"
E
printf '[package]\nname = "fetchapp"\nversion = "0.1.0"\nedition = "2021"\n' >Cargo.toml
printf 'fn main() { println!("fetch-ok"); }\n' >src/main.rs
cat >build.rs <<'E'
use std::{fs, path::Path};
fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    let lib = fs::read_to_string("third_party/native-lib/linux_amd64/lib/payload.txt").unwrap();
    let hdr = fs::read_to_string("third_party/native-lib/linux_amd64/include/hdr.h").unwrap();
    let bin = fs::read_to_string("assets/extra.bin").unwrap();
    let ad = Path::new("third_party/native-lib/linux_amd64/lib/._payload.txt").exists();
    let ro = fs::write("third_party/native-lib/linux_amd64/lib/write_test", "no").is_err();
    println!("cargo:warning=fetch_lib={} fetch_hdr={} fetch_bin={} appledouble={} ro={}", lib.trim(), hdr.trim(), bin.trim(), ad, ro);
}
E
PATH="$plain_path" cargo generate-lockfile -q --offline 2>/dev/null || PATH="$plain_path" cargo metadata --format-version 1 >/dev/null
git add .; git commit -q -m "fetch v1"; git branch -M main; git push -q "$FETCH_BARE" main
FETCH_C1="$(git rev-parse HEAD)"

# Protection: without KILN_ALLOW_HTTP_FETCH=1, http://127.0.0.1: fetch is rejected before reaching the worker.
fails cargo_here build
has "        Kiln Building locally. [[fetch]] url"; has "is not allowed"
[ ! -s "$T/fetch-hits.log" ]

# Restart worker with KILN_ALLOW_HTTP_FETCH=1 for local HTTP [[fetch]] E2E verification.
kill "$worker"; wait "$worker" 2>/dev/null || true
KILN_ALLOW_HTTP_FETCH=1 start_worker
KILN_ADMIN_TOKEN="$admin" "$kiln" warm add --repo "file://$FETCH_BARE" --ref main --poll 1 -- build -p fetchapp --bin fetchapp >"$T/out"
FETCH_WARM_ID="$(sed -n 's/^Saved warm build #\([0-9][0-9]*\).*/\1/p' "$T/out")"
KILN_ADMIN_TOKEN="$admin" "$kiln" warm poll >/dev/null
until_true bash -c "KILN_ADMIN_TOKEN='$admin' '$kiln' warm list | awk -v id='#$FETCH_WARM_ID' '\$1==id{p=1} p&&NF==0{exit} p{print}' | grep -q 'Cached ${FETCH_C1:0:8}'"
[ "$(grep -c '^/prebuilt-linux\.tar\.gz$' "$T/fetch-hits.log")" = 1 ]
[ "$(grep -c '^/extra\.bin$' "$T/fetch-hits.log")" = 1 ]

# Client with ALREADY-DOWNLOADED local files under dest excludes them from Request.files and hits warm Kept 100%!
FETCH_CLI="$T/fetch-client"
git clone -q "$FETCH_BARE" "$FETCH_CLI"
mkdir -p "$FETCH_CLI/third_party/native-lib/linux_amd64/lib" "$FETCH_CLI/assets"
printf 'local-different-copy\n' >"$FETCH_CLI/third_party/native-lib/linux_amd64/lib/payload.txt"
printf 'local-different-extra\n' >"$FETCH_CLI/assets/extra.bin"
( cd "$FETCH_CLI" && KILN_ALLOW_HTTP_FETCH=1 cargo_here build -p fetchapp --bin fetchapp )
has "        Kiln Using cached build from box"; lacks "Compiling"
has "fetch_lib=fetched-linux-v1 fetch_hdr=hdr-v1 fetch_bin=single-file-payload appledouble=false ro=true"

# Editing src/main.rs triggers a new compile on box (even without KILN=remote) that reuses the cached fetches (zero additional HTTP GETs and unchanged cache mtime!).
FETCH_MTIME_BEFORE="$(stat -c %Y.%Z "$T/worker/fetches/${FETCH_TAR_SHA}-s2" "$T/worker/fetches/${FETCH_BIN_SHA}-file")"
printf 'fn main() { println!("fetch-ok-v2"); }\n' >"$FETCH_CLI/src/main.rs"
( cd "$FETCH_CLI" && KILN= KILN_ALLOW_HTTP_FETCH=1 cargo_here build -p fetchapp --bin fetchapp )
has "Building on box"; has "fetch_lib=fetched-linux-v1 fetch_hdr=hdr-v1 fetch_bin=single-file-payload appledouble=false ro=true"
[ "$(grep -c '^/prebuilt-linux\.tar\.gz$' "$T/fetch-hits.log")" = 1 ]
[ "$(grep -c '^/extra\.bin$' "$T/fetch-hits.log")" = 1 ]
[ "$(stat -c %Y.%Z "$T/worker/fetches/${FETCH_TAR_SHA}-s2" "$T/worker/fetches/${FETCH_BIN_SHA}-file")" = "$FETCH_MTIME_BEFORE" ]

# Protection: sha256 mismatch is refused by the worker before unpacking.
BAD_SHA="$(printf 0%.0s $(seq 64))"
sed -i "s/$FETCH_TAR_SHA/$BAD_SHA/" "$FETCH_CLI/kiln.toml"
( cd "$FETCH_CLI" && KILN_ALLOW_HTTP_FETCH=1 cargo_here build -p fetchapp --bin fetchapp ) || true
has "sha256 mismatch"
# Protection: malicious tarball with `..` traversal (even with matching sha256!) is refused before extraction.
cat >"$FETCH_CLI/kiln.toml" <<E
image = "ubuntu-24.04"
[[fetch]]
url = "http://127.0.0.1:$FETCH_PORT/evil.tar.gz"
sha256 = "$FETCH_EVIL_SHA"
dest = "third_party/evil"
E
( cd "$FETCH_CLI" && KILN_ALLOW_HTTP_FETCH=1 cargo_here build -p fetchapp --bin fetchapp ) || true
has "unsafe archive"

KILN_ADMIN_TOKEN="$admin" "$kiln" warm remove "$FETCH_WARM_ID" >/dev/null
kill "$fetch_http"; wait "$fetch_http" 2>/dev/null || true
kill "$worker"; wait "$worker" 2>/dev/null || true
start_worker
cd "$P"
ok "hash-verified [[fetch]] downloads once into shared cache, strips ._* and mounts ro in bwrap, matches warm refs, and rejects bad sha256/unsafe archives"

# An approved client that asks for one build and sends another would put a wrong result in the cache.
as_client() { curl -s -H "Authorization: Bearer $1" "${@:2}"; }
read -r ask ticket <<<"$(as_client "$(cat "$T/client/key")" -d "{\"key\":\"$(printf 0%.0s $(seq 64))\",\"worktree\":\"$P\",\"profile\":\"dev\",\"target\":\"x86_64-unknown-linux-gnu\",\"image\":\"ubuntu-24.04\",\"rust\":\"${rust##*/rust-}\",\"command\":\"cargo build\",\"here\":false,\"cores\":1,\"load\":0}" "$KILN_SERVER/v1/asks" | "$python" -c 'import json, sys; t = json.load(sys.stdin); print(t["ask"], t["ticket"])')"
as_client "$ticket" -d '{}' "http://127.0.0.1:$worker_port/w1/build" >"$T/out"; has "ticket is for a different build request"
as_client "$(cat "$T/client/key")" -X DELETE "$KILN_SERVER/v1/asks/$ask" >/dev/null
ok "a permission for one build does not let a client send another"

stranger() { KILN_HOME="$T/stranger" PATH="$T/bin:$plain_path" cargo "$@" >"$T/out" 2>&1; }
KILN_HOME="$T/stranger" "$kiln" join client --name stranger >/dev/null
stranger build
has "        Kiln Building locally. Kiln server: This machine is not approved."; lacks "Building on box"
for call in "POST build" "POST pieces" "POST start" "GET progress/0" "GET result" "POST fetch"; do
  set -- $call
  [ "$(curl -s -o /dev/null -w '%{http_code}' -X "$1" -H "Authorization: Bearer $(cat "$T/stranger/key")" -d '{}' "http://127.0.0.1:$worker_port/w1/$2")" = 403 ]
done
ok "a machine that is not approved is refused by the server and by the worker"

KILN_ADMIN_TOKEN="$admin" "$kiln" revoke laptop >/dev/null
echo '// again' >>words/src/lib.rs; cargo_here build; has "This machine is not approved."
approve "$T/client" laptop
cargo_here build; has "Building on box"
ok "a revoked machine is refused until it is approved again"

# The worker has one place, so a build that nobody waits for would hold up the next one.
mkdir -p slow/src; printf '[package]\nname = "slow"\nversion = "0.1.0"\nedition = "2021"\n' >slow/Cargo.toml; echo >slow/src/lib.rs
echo 'fn main() { std::thread::sleep(std::time::Duration::from_secs(600)) }' >slow/build.rs
sed -i 's/"words"\]/"words", "slow"]/' Cargo.toml
( export KILN_HOME="$T/client" PATH="$T/bin:$plain_path"; exec cargo build -p slow >"$T/slow" 2>&1 ) & slow=$!
until_true grep -q "Compiling slow" "$T/slow"
kill -TERM $slow; stopped=0; wait $slow || stopped=$?; [ $stopped = 130 ]
SECONDS=0; echo '// more' >>words/src/lib.rs; cargo_here build -p words; has "Building on box"; [ $SECONDS -lt 20 ]
# Client preemption on a single-place worker: a landing preempts a lower-priority build,
# which re-queues behind the landing and completes on the same worker without waiting 30 s.
echo 'fn main() { std::thread::sleep(std::time::Duration::from_secs(5)); }' >slow/build.rs
( export KILN_HOME="$T/client" KILN_PRIORITY=github PATH="$T/bin:$plain_path"; exec cargo build -p slow >"$T/preempted" 2>&1 ) & slow_p=$!
until_true grep -q "Compiling slow" "$T/preempted"
SECONDS=0
echo '// landing-preempts-github' >>words/src/lib.rs
KILN_PRIORITY=landing cargo_here build -p words
has "Building on box"; [ $SECONDS -lt 15 ]
wait $slow_p
cp "$T/preempted" "$T/out"
has "        Kiln Leaving box: preempted by a higher-priority build. Reassigning."; has "        Kiln Building on box"; lacks "Building locally."
rm -r slow; sed -i 's/, "slow"//' Cargo.toml
ok "stopping cargo stops the build on the worker, and a landing preempts and re-queues a lower-priority build"

kill "$server"; wait "$server" 2>/dev/null || true
echo '// server is off' >>words/src/lib.rs; cargo_here run -p app
has "        Kiln Building locally. Could not reach kiln server: could not connect. Result is not cached."; has "Compiling words"; has "hi there 1"
start_server; until_true worker_answers
cargo_here run -p app; has "Building on box"
KILN_ADMIN_TOKEN="$admin" "$kiln" status --verbose >"$T/out"; has "laptop:$P"; has "dev"
ok "without the server cargo builds here and says why, and a restarted server still knows its machines and homes"

kill "$worker"; wait "$worker" 2>/dev/null || true
echo '// worker is off' >>words/src/lib.rs; KILN= cargo_here run -p app
has "        Kiln Building locally."; has "Compiling words"; has "hi there 1"; echo '// still off' >>words/src/lib.rs; cargo_here build; has "        Kiln Building locally."; lacks "Waiting for"   # the first one left the queue
start_worker; KILN= cargo_here run -p app; has "Building on box"   # building here once did not make this machine the home
ok "without the worker cargo builds here and says why, and goes back to it later"

# Two workers. A build that box works on must finish on den when box cannot go on. The build script never ends on box.
mkdir -p slow/src; printf '[package]\nname = "slow"\nversion = "0.1.0"\nedition = "2021"\n' >slow/Cargo.toml; echo 'fn main() { println!("slow ran"); }' >slow/src/main.rs
echo 'fn main() { if std::env::var("NUM_JOBS").unwrap() == "4" { std::thread::sleep(std::time::Duration::from_secs(600)) } }' >slow/build.rs
sed -i 's/"words"\]/"words", "slow"]/' Cargo.toml
start_slow() { ( export KILN_HOME="$T/client" PATH="$T/bin:$plain_path"; exec cargo run -p slow "$@" >"$T/slow" 2>&1 ) & slow=$!; until_true grep -q "Compiling slow" "$T/slow"; }
slow_ends() { wait $slow; cp "$T/slow" "$T/out"; has "        Kiln Building on box"; has "$1"; has "        Kiln Building on den"; has "slow ran"; lacks "Building locally."; }

start_slow; start_den
kill -KILL "$worker"; wait "$worker" 2>/dev/null || true
slow_ends "        Kiln Leaving box: could not connect. Reassigning."
cargo_here run -p slow; has "        Kiln Using cached build from den"
ok "a build goes on elsewhere when its worker disappears, and later builds follow it there"

kill "$den"; wait "$den" 2>/dev/null || true
KILN_ADMIN_TOKEN="$admin" "$kiln" revoke den >/dev/null
start_worker 1; until_true takes_builds; sed -i 's/slow ran/still slow ran/' slow/src/main.rs
start_slow --release; start_den
burn=(); for _ in $(seq "$(nproc)"); do while :; do :; done & burn+=($!); pids+=($!); done
slow_ends "        Kiln Leaving box: busy with other work. Reassigning."
KILN_ADMIN_TOKEN="$admin" "$kiln" status >"$T/out"; has "Busy with other work. Own and landing builds only."
ok "a worker gives its build up when other programs need the machine, and the build goes on elsewhere"

kill "$worker"; wait "$worker" 2>/dev/null || true
kill "$den"; wait "$den" 2>/dev/null || true
KILN_ADMIN_TOKEN="$admin" "$kiln" revoke den >/dev/null
start_worker 1; KILN_ADMIN_TOKEN="$admin" "$kiln" status >"$T/out"; has "Busy with other work. Own and landing builds only."
# Normal user build from another machine yields when the only worker is soft-CPU-closed, while a landing build STILL runs on box.
echo '// soft-closed-user' >>words/src/lib.rs
cargo_here build -p words; has "        Kiln Building locally. box is busy with other work. Result is not cached."
echo '// soft-closed-landing' >>words/src/lib.rs
KILN_PRIORITY=landing cargo_here build -p words; has "        Kiln Building on box"; lacks "Building locally."

# On a machine that runs a worker (`box`), a normal build it asks for (even with KILN unset and
# while other programs burn all cores) runs in box's sandbox and is kept by box. A second worktree
# and another machine (`laptop`) then get the result without compiling.
approve "$T/box-client" box
cargo_box() { KILN= KILN_HOME="$T/box-client" PATH="$T/bin:$plain_path" cargo "$@" >"$T/out" 2>&1; }
echo '// own-worker-while-cpu-busy' >>words/src/lib.rs
cargo_box build -p app --bin app
has "        Kiln Building on box"; lacks "Building locally."; lacks "Leaving box"
OWN_WT2="$T/own-wt2"
cp -a "$P" "$OWN_WT2"
rm -rf "$OWN_WT2/target"
( cd "$OWN_WT2" && cargo_box run -p app )
has "        Kiln Using cached build from box"; lacks "Compiling"; has "hi there 1"
rm -rf "$OWN_WT2/target"
( cd "$OWN_WT2" && cargo_here run -p app )
has "        Kiln Using cached build from box"; lacks "Compiling"; has "hi there 1"
rm -rf "$OWN_WT2"
ok "an own-machine build runs on its worker even when CPU-busy and is kept for other worktrees and machines"

kill "${burn[@]}"
ok "a worker that starts on a busy machine yields normal remote builds but still runs own and landing builds"

# An own-machine build does NOT wait for a place on a full 1-place worker (box).
kill "$worker"; wait "$worker" 2>/dev/null || true
start_worker 0
( export KILN_HOME="$T/client" PATH="$T/bin:$plain_path"; exec cargo build -p slow --release >"$T/slow-own" 2>&1 ) & slow_own=$!
until_true grep -q "Compiling slow" "$T/slow-own"
OWN_FAST="$T/own-fast"
cp -a "$P" "$OWN_FAST"
rm -rf "$OWN_FAST/target" "$OWN_FAST/slow"
sed -i 's/, "slow"//' "$OWN_FAST/Cargo.toml"
echo '// own-no-wait' >>"$OWN_FAST/words/src/lib.rs"
SECONDS=0
( cd "$OWN_FAST" && cargo_box build -p words )
has "        Kiln Building on box"; lacks "Waiting for"; lacks "Building locally."; [ $SECONDS -lt 15 ]
kill -0 "$slow_own"
kill -TERM "$slow_own"; wait "$slow_own" || true
rm -rf "$OWN_FAST"
ok "an own-machine build does not wait for a place on its full worker"

# Per-build CPU priority: own-machine builds inherit the worker's normal SCHED_OTHER priority,
# while remote builds run under SCHED_IDLE (chrt --idle 0) or nice 19 fallback.
PRIO_P="$T/prio-proj"
mkdir -p "$PRIO_P/src"; cd "$PRIO_P"; git init -q .
printf 'image = "ubuntu-24.04"\n' >kiln.toml
printf '[package]\nname = "prioapp"\nversion = "0.1.0"\nedition = "2021"\n' >Cargo.toml
printf 'pub fn v() -> u32 { 1 }\n' >src/lib.rs
cat >build.rs <<'E'
fn main() {
    println!("cargo:rerun-if-changed=src/lib.rs");
    let stat = std::fs::read_to_string("/proc/self/stat").unwrap();
    let rest = stat.rsplit_once(") ").unwrap().1;
    let fields: Vec<&str> = rest.split_whitespace().collect();
    // After ") ": fields[0] is state (field 3), so nice (field 19) is fields[16] and policy (field 41) is fields[38].
    println!("cargo:warning=sched_policy={} sched_nice={}", fields[38], fields[16]);
}
E
PATH="$plain_path" cargo generate-lockfile -q --offline 2>/dev/null || PATH="$plain_path" cargo metadata --format-version 1 >/dev/null
WORKER_NICE="$(awk -F'\\) ' '{split($2, f, " "); print f[17]}' "/proc/$worker/stat")"
( cd "$PRIO_P" && cargo_box build )
has "Building on box"; has "sched_policy=0 sched_nice=$WORKER_NICE"
printf 'pub fn v() -> u32 { 2 }\n' >"$PRIO_P/src/lib.rs"
( cd "$PRIO_P" && cargo_here build )
has "Building on box"
if chrt --idle 0 true 2>/dev/null; then
  has "sched_policy=5 "
else
  has "sched_nice=19"
fi
cd "$P"
rm -rf "$PRIO_P"
ok "own-machine builds run at worker priority while remote builds run under SCHED_IDLE"

start_den

kill "$worker"; wait "$worker" 2>/dev/null || true
sed -i 's/== "4"/!= "x"/; s/600/20/' slow/build.rs
( export KILN_HOME="$T/client" PATH="$T/bin:$plain_path"; exec cargo build -p slow --release >"$T/slow" 2>&1 ) & slow=$!; until_true grep -q "Compiling slow" "$T/slow"
echo '// beside' >>words/src/lib.rs; cargo_here build -p words; has "Building on den"; lacks "Waiting"; kill -0 $slow
kill -TERM $slow; wait $slow || true
rm -r slow; sed -i 's/, "slow"//' Cargo.toml
ok "a small build does not wait for a long one on the same worker"

# Warm home pinning + in-flight client-to-warm coalescing across two open workers (box & den).
start_worker
COAL_BARE="$T/coal-bare.git"
git init -q --bare -b main "$COAL_BARE"
COAL_SRC="$T/coal-src"
mkdir -p "$COAL_SRC/src"; cd "$COAL_SRC"; git init -q .
git config user.email "test@example.com"; git config user.name "Test"
printf 'image = "ubuntu-24.04"\ninputs = ["Cargo.toml", "Cargo.lock", "src", "build.rs"]\n' >kiln.toml
printf '[package]\nname = "coalapp"\nversion = "0.1.0"\nedition = "2021"\n' >Cargo.toml
printf 'fn main() {}\n' >build.rs
printf 'fn main() { println!("coal-v1"); }\n' >src/main.rs
PATH="$plain_path" cargo generate-lockfile -q --offline 2>/dev/null || PATH="$plain_path" cargo metadata --format-version 1 >/dev/null
git add .; git commit -q -m "coal v1"; git branch -M main; git push -q "$COAL_BARE" main
COAL_C1="$(git rev-parse HEAD)"
KILN_ADMIN_TOKEN="$admin" "$kiln" warm add --repo "file://$COAL_BARE" --ref main --poll 1 -- build -p coalapp --bin coalapp >"$T/out"
COAL_WARM_ID="$(sed -n 's/^Saved warm build #\([0-9][0-9]*\).*/\1/p' "$T/out")"
KILN_ADMIN_TOKEN="$admin" "$kiln" warm poll >/dev/null
until_true bash -c "KILN_ADMIN_TOKEN='$admin' '$kiln' warm list | awk -v id='#$COAL_WARM_ID' '\$1==id{p=1} p&&NF==0{exit} p{print}' | grep -q 'Cached ${COAL_C1:0:8}'"
HOME_W="$(warm_block "$COAL_WARM_ID" | sed -n "s/.*Cached ${COAL_C1:0:8} on \([^ ]*\).*/\1/p")"
[ "$HOME_W" = "box" ] || [ "$HOME_W" = "den" ]
OTHER_W="$(if [ "$HOME_W" = "box" ]; then echo den; else echo box; fi)"
# Commit 2: slow warm build (4 s in build.rs) stays pinned to HOME_W, and a client asking for the same commit
# while it is compiling coalesces onto HOME_W (Waiting -> Kept) instead of running a duplicate compile on idle OTHER_W!
printf 'fn main() { std::thread::sleep(std::time::Duration::from_secs(4)); }\n' >build.rs
printf 'fn main() { println!("coal-v2"); }\n' >src/main.rs
git add .; git commit -q -m "coal v2"; git push -q "$COAL_BARE" main
COAL_C2="$(git rev-parse HEAD)"
COAL_CLI="$T/coal-client"
git clone -q "$COAL_BARE" "$COAL_CLI"
KILN_ADMIN_TOKEN="$admin" "$kiln" warm poll >/dev/null
# Wait until HOME_W has reported the canonical key and started compiling C2 (warm-key posted right before "warming ").
HOME_LOG="$(if [ "$HOME_W" = "box" ]; then echo "$T/worker.log"; else echo "$T/den.log"; fi)"
until_true grep -q "warming .* (${COAL_C2:0:8})" "$HOME_LOG"
warm_block "$COAL_WARM_ID" >"$T/out"
has "on $HOME_W"
( cd "$COAL_CLI" && cargo_here run -p coalapp )
has "        Kiln Waiting for $HOME_W. A matching warm build is already running."
has "        Kiln Using cached build from $HOME_W"
lacks "Building on $OTHER_W"
lacks "Compiling"
has "coal-v2"
# Commit 3 touches only an untracked-by-inputs README -> stays pinned to HOME_W and hits already kept without compiling.
printf 'docs only\n' >README.md
git add README.md; git commit -q -m "coal v3 docs"; git push -q "$COAL_BARE" main
COAL_C3="$(git rev-parse HEAD)"
KILN_ADMIN_TOKEN="$admin" "$kiln" warm poll >/dev/null
until_true bash -c "KILN_ADMIN_TOKEN='$admin' '$kiln' warm list | awk -v id='#$COAL_WARM_ID' '\$1==id{p=1} p&&NF==0{exit} p{print}' | grep -q 'Cached ${COAL_C3:0:8} on $HOME_W'"
KILN_ADMIN_TOKEN="$admin" "$kiln" warm remove "$COAL_WARM_ID" >/dev/null
cd "$P"
ok "warm refs stay pinned to their warm home worker and coalesce matching in-flight client builds"

# Workers share compiled crates over /m1/{zone}/v1/ with worker-only peer auth and zone isolation.
DEN_KEY="$(cat "$T/den/key")"
CLI_KEY="$(cat "$T/client/key")"
[ "$(curl -s -o /dev/null -w "%{http_code}" "http://127.0.0.1:$worker_port/m1/own/v1/capabilities")" = "403" ]
[ "$(curl -s -o /dev/null -w "%{http_code}" -H "Authorization: Bearer $CLI_KEY" "http://127.0.0.1:$worker_port/m1/own/v1/capabilities")" = "403" ]
[ "$(curl -s -o /dev/null -w "%{http_code}" -H "Authorization: Bearer $DEN_KEY" "http://127.0.0.1:$worker_port/m1/own/v1/capabilities")" = "200" ]
# Build a fresh workspace with an external crate (itoa) on box, then move the same commit to den (fresh /mbx)
# while box stays up as a peer cache server (closed for new builds, results cleared).
SHARE_P="$T/share-proj"
mkdir -p "$SHARE_P/src"; cd "$SHARE_P"; git init -q .
printf 'image = "ubuntu-24.04"\n' >kiln.toml
printf '[package]\nname = "shareapp"\nversion = "0.1.0"\nedition = "2021"\n[dependencies]\nitoa = "1"\n' >Cargo.toml
printf 'fn main() { println!("{}", itoa::Buffer::new().format(7)); }\n' >src/main.rs
kill "$den"; wait "$den" 2>/dev/null || true
KILN_ADMIN_TOKEN="$admin" "$kiln" revoke den >/dev/null
cargo_here build; has "Building on box"
# Restart box with --least-cores 9999 and cleared results (keeping its /mbx store), and start a fresh den.
kill "$worker"; wait "$worker" 2>/dev/null || true
rm -rf "$T/worker/zones/own/results" "$T/den/zones/own/mbx" "$T/den/homes"
start_worker 9999
start_den
# Wait for den to receive box in Beaten.peers (one 3 s heartbeat).
sleep 3.5
# Zone isolation: a real CAS blob stored in `own` returns 200 in `own` and 404 in `github`.
BLOB_FILE="$(find "$T/worker/zones/own/mbx/actions/cas/v1/blake3" -type f -print -quit)"
BLOB_BASE="$(basename "$BLOB_FILE")"
BLOB_HASH="${BLOB_BASE%-*}"
BLOB_SIZE="${BLOB_BASE##*-}"
DEN_KEY="$(cat "$T/den/key")"
[ "$(curl -s -o /dev/null -w "%{http_code}" -H "Authorization: Bearer $DEN_KEY" "http://127.0.0.1:$worker_port/m1/own/v1/blobs/blake3/$BLOB_HASH/$BLOB_SIZE")" = "200" ]
[ "$(curl -s -o /dev/null -w "%{http_code}" -H "Authorization: Bearer $DEN_KEY" "http://127.0.0.1:$worker_port/m1/github/v1/blobs/blake3/$BLOB_HASH/$BLOB_SIZE")" = "404" ]
rm -rf "$SHARE_P/target"
cargo_here build; has "Building on den"
"$python" - "$T/den/zones/own/mbx/actions/sessions/v1" <<'PY'
import glob, json, os, sys
files = sorted(glob.glob(os.path.join(sys.argv[1], "*.jsonl")), key=os.path.getmtime)
sessions = [json.loads(open(f).read().strip().splitlines()[-1])["stats"] for f in files if os.path.getsize(f) > 0]
prefetch = [s for s in sessions if s.get("prefetch_runs", 0) > 0]
builds = [s for s in sessions if s.get("lookups", 0) > 0]
assert prefetch and prefetch[-1]["prefetched_actions"] >= 1, f"expected prefetch hits, got {prefetch}"
assert builds, f"expected build lookups, got {sessions}"
b = builds[-1]
ratio = b["hits"] / b["lookups"]
assert ratio >= 0.95, f"expected >=95% lookup reuse, got {b['hits']}/{b['lookups']} ({ratio:.1%})"
PY
kill "$worker"; wait "$worker" 2>/dev/null || true
start_worker 0
cd "$P"
ok "workers share compiled crates over /m1 with worker-only auth and >=95% lookup reuse"

"$python" "$here/tests/pace.py" "$kiln"
ok "a slow worker is expected to be as slow as it was, also after several builds at once"

[ "$(grep -c "connected to server" "$T/worker.log")" -gt 1 ]; [ "$(grep -c "kiln approve" "$T/worker.log")" = 1 ]
ok "a worker that starts again needs no new approval"

# Diagnostic debug-key prints the exact canonical key and request without a server, ignores CARGO_INCREMENTAL,
# and local fallback still passes CARGO_INCREMENTAL through to local cargo.
cargo_here build -p words
DIAG_W="$(sed -n 's/.*Kiln Building on //p' "$T/out" | tail -n 1)"
[ "$DIAG_W" = "box" ] || [ "$DIAG_W" = "den" ]
DIAG_DIR="$(if [ "$DIAG_W" = "den" ]; then echo "$T/den"; else echo "$T/worker"; fi)"
DIAG_KEY="$(KILN_HOME="$T/no-server" PATH="$plain_path" "$kiln" debug-key build -p words)"
[ ! -e "$T/no-server" ]
[[ "$DIAG_KEY" =~ ^[0-9a-f]{64}$ ]]
[ -f "$DIAG_DIR/zones/own/results/"*"/$DIAG_KEY" ]
KILN_HOME="$T/no-server" PATH="$plain_path" "$kiln" debug-key --request build -p words >"$T/diag-req.json"
"$python" - "$DIAG_KEY" "$T/diag-req.json" <<'PY'
import hashlib, json, sys
want, path = sys.argv[1], sys.argv[2]
raw = open(path, "rb").read().rstrip(b"\n")
got = hashlib.sha256(b"kiln request 3\n" + raw).hexdigest()
assert got == want, f"key mismatch: {got} != {want}"
req = json.loads(raw)
assert not any(e.startswith("CARGO_INCREMENTAL=") for e in req["env"]), f"CARGO_INCREMENTAL leaked: {req['env']}"
PY
[ "$(CARGO_INCREMENTAL=0 KILN_HOME="$T/no-server" PATH="$plain_path" "$kiln" debug-key build -p words)" = "$DIAG_KEY" ]
[ "$(CARGO_INCREMENTAL=1 KILN_HOME="$T/no-server" PATH="$plain_path" "$kiln" debug-key build -p words)" = "$DIAG_KEY" ]
CARGO_INCREMENTAL=0 cargo_here build -p words; has "        Kiln Using cached build from $DIAG_W"
ok "debug-key prints the canonical key without a server and excludes CARGO_INCREMENTAL"

# CLI contracts: help without side effects, bad args, lifecycle/admin failures, same-name roles +
# pending replacement + revoke/rejoin, warm operations, protected values, narrow/non-TTY views, and unchanged log JSON.
for help_cmd in "--help" "-h" "help" "status --help" "log --help" "join --help" "join reader --help" "approve --help" "revoke --help" "warm --help" "warm list --help" "warm add --help" "warm remove --help" "warm poll --help" "server --help" "ci-proxy --help" "worker --help" "worker join --help" "version --help" "help version" "update --help" "help update" "debug-key --help"; do
  # shellcheck disable=SC2086
  KILN_HOME="$T/no-touch-help" KILN_SERVER= KILN_ADMIN_TOKEN= "$kiln" $help_cmd >"$T/out"
  [ ! -e "$T/no-touch-help" ]
done
for ver_cmd in "--version" "-V" "version"; do
  KILN_HOME="$T/no-touch-ver" KILN_SERVER= KILN_ADMIN_TOKEN= "$kiln" "$ver_cmd" >"$T/out"
  grep -qE '^kiln (dev|[0-9]+\.[0-9]+\.[0-9]+)$' "$T/out"
  [ ! -e "$T/no-touch-ver" ]
done
KILN_CARGO="$rust/bin/cargo" PATH="$plain_path" "$kiln" cargo --version >"$T/out"
grep -q '^cargo ' "$T/out"
KILN_HOME="$T/no-touch-help" KILN_SERVER= "$kiln" --help >"$T/out"
has "kiln lets a team share Rust builds."; has "Maintain"; has "--version"; has "update"; lacks "Victor"
KILN_HOME="$T/no-touch-help" KILN_SERVER= "$kiln" update --help >"$T/out"
has "kiln update --version"; has "kiln update --from"; has "KILN_HOME"
KILN_HOME="$T/no-touch-help" KILN_SERVER= "$kiln" approve --help >"$T/out"
has "Verify CODE directly with the requester"
KILN_HOME="$T/no-touch-help" KILN_SERVER= "$kiln" revoke --help >"$T/out"
has "EVERY approved role"; has "pending request"
[ ! -e "$T/no-touch-help" ]

check_bad_usage() {
  local rc=0
  KILN_HOME="$T/no-touch-bad" KILN_SERVER= KILN_ADMIN_TOKEN= "$kiln" "$@" >"$T/bad.stdout" 2>"$T/bad.stderr" || rc=$?
  [ "$rc" = 2 ] || { echo "expected exit 2 for: $*, got $rc" >&2; cat "$T/bad.stderr" >&2; return 1; }
  [ ! -s "$T/bad.stdout" ] || { echo "expected empty stdout for: $*" >&2; cat "$T/bad.stdout" >&2; return 1; }
  [ -s "$T/bad.stderr" ] || { echo "expected usage on stderr for: $*" >&2; return 1; }
  [ ! -e "$T/no-touch-bad" ]
}
check_bad_usage bogus
check_bad_usage --version extra
check_bad_usage -V extra
check_bad_usage version --bogus
check_bad_usage update --bogus
check_bad_usage update --version 0.1.0 --from file:///tmp/kiln-linux-x86_64.tar.gz
check_bad_usage update --from http://127.0.0.1:8080/kiln-linux-x86_64.tar.gz
check_bad_usage status --version
check_bad_usage status --bogus
check_bad_usage log --verbose --json
check_bad_usage join worker
check_bad_usage approve
check_bad_usage revoke
check_bad_usage warm remove abc
check_bad_usage warm add --repo https://example.org/a.git
check_bad_usage server --local maybe
check_bad_usage worker join http://127.0.0.1:1 --jobs 0
check_bad_usage worker join http://127.0.0.1:1 --listen not-an-addr

# Admin and lifecycle error messages.
fails env KILN_ADMIN_TOKEN= "$kiln" approve deadbeef 2>"$T/out"; has "KILN_ADMIN_TOKEN is not set"
BAD_TOK="wrong-secret-token-value-1234567890"
fails env KILN_ADMIN_TOKEN="$BAD_TOK" "$kiln" approve deadbeef 2>"$T/out"; has "rejected KILN_ADMIN_TOKEN"; lacks "$BAD_TOK"
fails env KILN_ADMIN_TOKEN="$admin" "$kiln" approve deadbeef 2>"$T/out"; has "expired"; has "24 hours"
fails env KILN_ADMIN_TOKEN="$admin" "$kiln" revoke nonexistent-box 2>"$T/out"; has "kiln status --verbose"
fails env KILN_ADMIN_TOKEN= KILN_HOME="$T/stranger" "$kiln" status 2>"$T/out"; has "not approved"
fails env KILN_ADMIN_TOKEN="$admin" KILN_SERVER="http://bot:url_secret_99@127.0.0.1:1" "$kiln" status 2>"$T/out"; has "http://127.0.0.1:1"; lacks "url_secret_99"

# Same-name client + worker roles + pending client replacement -> grouped in verbose, hidden codes, revoke removes all, rejoin works.
approve "$T/twin-c1" twin
TWIN_WKEY="$(head -c 32 /dev/urandom | sha256sum | cut -d' ' -f1)"
TWIN_WCODE="$(curl -sf -H "Authorization: Bearer $TWIN_WKEY" -H "Content-Type: application/json" -d '{"name":"twin","role":"worker"}' "$KILN_SERVER/v1/join" | "$python" -c 'import json,sys; print(json.load(sys.stdin)["code"])')"
KILN_ADMIN_TOKEN="$admin" "$kiln" approve "$TWIN_WCODE" >"$T/out"
has "Approved access for twin."; has "kiln status --verbose"
KILN_HOME="$T/twin-c2" "$kiln" join client --name twin >"$T/out"
has "verify the code"; has "24 hours"
TWIN_PENDING_CODE="$(sed -n 's/.*kiln approve //p' "$T/out" | tail -n 1)"
[ -n "$TWIN_PENDING_CODE" ]
KILN_ADMIN_TOKEN="$admin" "$kiln" status >"$T/out"
has "access request"; has "pending. See kiln status --verbose."; lacks "$TWIN_PENDING_CODE"
KILN_ADMIN_TOKEN="$admin" "$kiln" status --verbose >"$T/out"
has "Access (cache trust group: own)"
has "twin"
has "client (approved, pending replacement)"
has "worker (approved)"
has "Verify each pending code directly with the requester"
lacks "$TWIN_PENDING_CODE"
KILN_ADMIN_TOKEN="$admin" "$kiln" revoke twin >"$T/out"
has "Removed all access and pending requests for twin."; has "join again"
fails env KILN_ADMIN_TOKEN= KILN_HOME="$T/twin-c1" "$kiln" status 2>"$T/out"; has "not approved"
fails env KILN_ADMIN_TOKEN="$admin" "$kiln" approve "$TWIN_PENDING_CODE" 2>"$T/out"; has "expired"
[ "$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $TWIN_WKEY" "$KILN_SERVER/v1/status")" = 403 ]
# Rejoin after revoke succeeds and subsequent join reports already approved.
KILN_HOME="$T/twin-c1" "$kiln" join client --name twin >"$T/out"
TWIN_REJOIN_CODE="$(sed -n 's/.*kiln approve //p' "$T/out" | tail -n 1)"
[ -n "$TWIN_REJOIN_CODE" ]
KILN_ADMIN_TOKEN="$admin" "$kiln" approve "$TWIN_REJOIN_CODE" >/dev/null
KILN_HOME="$T/twin-c1" "$kiln" join client --name twin >"$T/out"
has "already approved"
KILN_ADMIN_TOKEN="$admin" "$kiln" revoke twin >/dev/null

# Warm add/update/poll/remove and protected values (URL userinfo, warm env values, admin token never leak).
KILN_ADMIN_TOKEN="$admin" "$kiln" warm add --repo "https://bot:warm_url_secret_77@example.org/team/demo.git" --ref main --dir native --target aarch64-apple-darwin --poll 9999 --env "SECRET_TOKEN=warm_env_secret_88" -- build >"$T/out"
has "Saved warm build #"; has "next heartbeat"
CLI_WARM_ID="$(sed -n 's/^Saved warm build #\([0-9][0-9]*\).*/\1/p' "$T/out")"
KILN_ADMIN_TOKEN="$admin" "$kiln" warm add --repo "https://bot:warm_url_secret_77@example.org/team/demo.git" --ref main --dir native --target aarch64-apple-darwin --poll 8888 --env "SECRET_TOKEN=warm_env_secret_88" -- build >"$T/out"
[ "$(sed -n 's/^Saved warm build #\([0-9][0-9]*\).*/\1/p' "$T/out")" = "$CLI_WARM_ID" ]
KILN_ADMIN_TOKEN="$admin" "$kiln" warm list >"$T/out"
has "#$CLI_WARM_ID"; has "demo/main · native · macOS arm64"; lacks "warm_url_secret_77"; lacks "warm_env_secret_88"; lacks "$admin"
KILN_ADMIN_TOKEN="$admin" "$kiln" warm list --verbose >"$T/out"
has "Repo: https://example.org/team/demo.git"; has "Env vars: SECRET_TOKEN (values hidden)"; lacks "warm_url_secret_77"; lacks "warm_env_secret_88"; lacks "$admin"
KILN_ADMIN_TOKEN="$admin" "$kiln" status --verbose >"$T/out"
has "Warm builds"; has "demo/main · native · macOS arm64"; lacks "warm_url_secret_77"; lacks "warm_env_secret_88"; lacks "$admin"
KILN_ADMIN_TOKEN="$admin" "$kiln" warm poll >"$T/out"
has "next worker heartbeat"; has "retried"
KILN_ADMIN_TOKEN="$admin" "$kiln" warm remove "$CLI_WARM_ID" >"$T/out"
has "Removed warm build #$CLI_WARM_ID"; has "will stop"
fails env KILN_ADMIN_TOKEN="$admin" "$kiln" warm remove "$CLI_WARM_ID" 2>"$T/out"; has "no warm build exists"

# Unchanged CLI log JSON matches HTTP /v1/log (oldest-first order relied on by tests/pace.py),
# and non-TTY / narrow output stays clean without ANSI escapes.
KILN_ADMIN_TOKEN="$admin" "$kiln" log --json >"$T/cli-log.json"
curl -sf -H "Authorization: Bearer $admin" "$KILN_SERVER/v1/log" >"$T/http-log.json"
"$python" - "$T/cli-log.json" "$T/http-log.json" <<'PY'
import json, sys
cli = json.load(open(sys.argv[1]))
http = json.load(open(sys.argv[2]))
assert list(cli.keys()) == list(http.keys()) == ["runs"]
assert len(cli["runs"]) == len(http["runs"]) >= 2
for a, b in zip(cli["runs"], http["runs"]):
    assert list(a.keys()) == list(b.keys()), f"keys differ: {a.keys()} vs {b.keys()}"
    assert 0 <= b["seconds_ago"] - a["seconds_ago"] <= 5, f"seconds_ago drift: {a['seconds_ago']} vs {b['seconds_ago']}"
    for k in a:
        if k != "seconds_ago":
            assert a[k] == b[k], f"field {k} differed: {a[k]!r} != {b[k]!r}"
assert cli["runs"][0]["seconds_ago"] >= cli["runs"][-1]["seconds_ago"], "expected oldest-first HTTP log order"
PY
COLUMNS=50 KILN_ADMIN_TOKEN="$admin" "$kiln" status >"$T/narrow-status.txt"
COLUMNS=50 KILN_ADMIN_TOKEN="$admin" "$kiln" status --verbose >"$T/narrow-status-verbose.txt"
COLUMNS=50 KILN_ADMIN_TOKEN="$admin" "$kiln" log >"$T/narrow-log.txt"
"$python" - "$T/narrow-status.txt" "$T/narrow-status-verbose.txt" "$T/narrow-log.txt" <<'PY'
import sys
for path in sys.argv[1:]:
    txt = open(path).read()
    assert "\x1b" not in txt, f"unexpected ANSI escape in piped output: {path}"
assert "Active:" in open(sys.argv[1]).read()
assert "\nActivity\n" not in open(sys.argv[2]).read()
assert " -> " in open(sys.argv[3]).read()
PY
ok "CLI help, bad args, access lifecycle, warm management, protected values, narrow view and unchanged log JSON work"

# Release version wire contract & malformed reply diagnosis (baseline in dev mode).
EXPECTED_VER="$("$kiln" --version | awk '{print $2}')"
[ -n "$EXPECTED_VER" ]
"$python" - "$KILN_SERVER" "$admin" "$(cat "$T/client/key")" "$EXPECTED_VER" "$P" "${rust##*/rust-}" <<'PY'
import json, sys, urllib.request
srv, admin_tok, cli_key, want_ver, root, rust_ver = sys.argv[1:7]
def call(method, path, token, payload=None):
    data = None if payload is None else json.dumps(payload).encode()
    req = urllib.request.Request(srv + path, data=data, method=method, headers={
        "Authorization": "Bearer " + token,
        "Content-Type": "application/json",
    })
    with urllib.request.urlopen(req, timeout=10) as r:
        return json.loads(r.read().decode())
st_admin = call("GET", "/v1/status", admin_tok)
st_client = call("GET", "/v1/status", cli_key)
assert st_admin.get("server_version") == want_ver, f"admin status version: {st_admin}"
assert st_client.get("server_version") == want_ver, f"client status version: {st_client}"
ask_body = {
    "key": "0" * 64, "worktree": root, "profile": "dev",
    "target": "x86_64-unknown-linux-gnu", "image": "ubuntu-24.04",
    "rust": rust_ver, "command": "cargo check", "here": False, "cores": 1, "load": 0.0,
}
first = call("POST", "/v1/asks", cli_key, ask_body)
assert first.get("server_version") == want_ver, f"first ask version: {first}"
assert first.get("ask", 0) > 0 and first.get("ticket")
polled = call("GET", f"/v1/asks/{first['ask']}", cli_key)
assert polled.get("server_version", "") == "", f"later poll should omit server_version: {polled}"
lost_turn = call("POST", f"/v1/asks/{first['ask']}/lost", cli_key, {
    "worker": first["worker"], "reached": True, "attempt": first.get("attempt", 0),
})
assert lost_turn.get("server_version", "") == "", f"reassignment should omit server_version: {lost_turn}"
urllib.request.urlopen(urllib.request.Request(
    f"{srv}/v1/asks/{first['ask']}", method="DELETE", headers={"Authorization": "Bearer " + cli_key}
), timeout=10).read()
# Local choice (state == "none") on initial ask also carries server_version.
none_body = dict(ask_body, image="no-such-image", here=True)
local_turn = call("POST", "/v1/asks", cli_key, none_body)
assert local_turn.get("state") == "none" and local_turn.get("server_version") == want_ver, f"local choice turn: {local_turn}"
PY
BAD_SRV_PORT="$(free_port)"
"$python" - "$BAD_SRV_PORT" 2>"$T/bad-srv.log" <<'PY' &
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def _reply(self):
        body = b"not valid json" if self.path.startswith("/v1/status") else b"{}"
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def do_GET(self): self._reply()
    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        if n: self.rfile.read(n)
        self._reply()
    def log_message(self, *args): pass
http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY
bad_srv=$!; pids+=("$bad_srv")
until_true bash -c "curl -s http://127.0.0.1:$BAD_SRV_PORT/v1/status | grep -q 'not valid json'"
fails env KILN_ADMIN_TOKEN="$admin" KILN_SERVER="http://127.0.0.1:$BAD_SRV_PORT" "$kiln" status 2>"$T/out"
has "malformed data"
mkdir -p "$T/bad-client"
printf 'http://127.0.0.1:%s\n' "$BAD_SRV_PORT" >"$T/bad-client/server"
cp "$T/client/key" "$T/bad-client/key"
KILN_HOME="$T/bad-client" PATH="$T/bin:$plain_path" cargo check -p words >"$T/out" 2>&1
has "        Kiln Building locally. Kiln server returned a malformed reply. Result is not cached."
kill "$bad_srv"; wait "$bad_srv" 2>/dev/null || true
# Clean packaging helper derives core/build_info.blood strictly from package.blood.
mkdir -p "$T/stamp-stage/core"
cp "$here/package.blood" "$T/stamp-stage/package.blood"
STAMPED_VER="$("$here/scripts/stamp-release.sh" "$T/stamp-stage")"
grep -qF "pub const RELEASE: str = \"$STAMPED_VER\"" "$T/stamp-stage/core/build_info.blood"
printf 'Package { name: "kiln"\n version: "0.1.0-rc1"\n}\n' >"$T/stamp-stage/package.blood"
fails "$here/scripts/stamp-release.sh" "$T/stamp-stage" 2>"$T/out"
rm -rf "$T/stamp-stage"
ok "version wire contract and malformed reply diagnosis work end to end"

PATH="$(dirname "$python"):$PATH" bash "$here/tests/release-contract.sh" >"$T/out"
ok "release packaging contract and negative guards work"

PATH="$(dirname "$python"):$PATH" bash "$here/tests/update-contract.sh" "$kiln" >"$T/out"
ok "verified installer, update, rollback, launcher swap, and interruption guards work"

# On-demand stable Rust downloads (C2, C4, C6, C7): stand-in Rust server caching real files in $images/rust-cache.
rust_srv_port="$(free_port)"
vault_port="$(free_port)"
mkdir -p "$images/rust-cache" "$T/rust-ver-bin" "$T/vault/images"
ln -s "$image" "$T/vault/images/"
printf '{"mode":"normal"}\n' >"$T/rust-srv-state.json"
: >"$T/rust-srv-requests.log"
"$python" - "$rust_srv_port" "$images/rust-cache" "$T/rust-srv-state.json" "$T/rust-srv-requests.log" "$T/wrong-key.asc" 2>"$T/rust-srv.log" <<'PY' &
import hashlib, http.server, json, os, socketserver, subprocess, sys, tempfile, threading, time, urllib.error, urllib.request

port = int(sys.argv[1])
cache_dir = sys.argv[2]
state_file = sys.argv[3]
log_file = sys.argv[4]
wrong_sig_path = sys.argv[5]
lock = threading.Lock()
dl_locks = {}

def fetch_cached(rel_path):
    clean = rel_path.lstrip("/")
    if ".." in clean.split("/"):
        return None
    full = os.path.join(cache_dir, clean)
    if os.path.isfile(full):
        return full
    with lock:
        ev = dl_locks.get(clean)
        if ev is None:
            ev = threading.Lock()
            dl_locks[clean] = ev
    with ev:
        if os.path.isfile(full):
            return full
        os.makedirs(os.path.dirname(full), exist_ok=True)
        url = "https://static.rust-lang.org/" + clean
        tmp = f"{full}.part.{os.getpid()}.{threading.get_ident()}"
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "kiln-e2e"})
            with urllib.request.urlopen(req, timeout=60) as r, open(tmp, "wb") as f:
                while True:
                    chunk = r.read(262144)
                    if not chunk:
                        break
                    f.write(chunk)
            os.replace(tmp, full)
            return full
        except urllib.error.HTTPError as e:
            if os.path.exists(tmp):
                os.unlink(tmp)
            if e.code == 404:
                return None
            raise
        except Exception:
            if os.path.exists(tmp):
                os.unlink(tmp)
            raise

def ensure_wrong_sig(manifest_bytes):
    if os.path.isfile(wrong_sig_path):
        return open(wrong_sig_path, "rb").read()
    with tempfile.TemporaryDirectory() as ghome:
        os.chmod(ghome, 0o700)
        env = dict(os.environ, GNUPGHOME=ghome)
        subprocess.run(
            ["gpg", "--batch", "--passphrase", "", "--quick-generate-key", "kiln-wrong-key <wrong@example.test>", "default", "default", "never"],
            env=env, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        mpath = os.path.join(ghome, "m.toml")
        with open(mpath, "wb") as f:
            f.write(manifest_bytes)
        subprocess.run(
            ["gpg", "--batch", "--yes", "--armor", "--detach-sign", "--output", wrong_sig_path, mpath],
            env=env, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
    return open(wrong_sig_path, "rb").read()

class ThreadingServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True

class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        path = self.path.split("?", 1)[0]
        if path == "/health":
            self.send_response(200)
            self.send_header("Content-Length", "2")
            self.end_headers()
            self.wfile.write(b"ok")
            return
        with lock:
            with open(log_file, "a") as lf:
                lf.write(path + "\n")
        mode = json.load(open(state_file)).get("mode", "normal")
        if mode == "http_404":
            self.send_response(404)
            self.end_headers()
            return
        if mode == "slow_manifest" and path.endswith(".toml"):
            time.sleep(0.6)
        target_path = path
        if mode == "wrong_version_manifest":
            if path == "/dist/channel-rust-1.95.0.toml":
                target_path = "/dist/channel-rust-1.85.0.toml"
            elif path == "/dist/channel-rust-1.95.0.toml.asc":
                target_path = "/dist/channel-rust-1.85.0.toml.asc"
        cached = fetch_cached(target_path)
        if cached is None:
            self.send_response(404)
            self.end_headers()
            return
        data = open(cached, "rb").read()
        if mode == "tamper_manifest" and path.endswith(".toml"):
            data = data + b"\n# tampered\n"
        elif mode == "wrong_key_sig" and path.endswith(".toml.asc"):
            m_cached = fetch_cached(path[:-4])
            data = ensure_wrong_sig(open(m_cached, "rb").read())
        elif mode == "tamper_file" and path.endswith(".tar.xz"):
            b = bytearray(data)
            b[-1] ^= 0xFF
            data = bytes(b)
        self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
    def log_message(self, *args): pass

ThreadingServer(("127.0.0.1", port), Handler).serve_forever()
PY
rust_srv=$!; pids+=("$rust_srv")
until_true curl -sf "http://127.0.0.1:$rust_srv_port/health"

cat >"$T/rust-ver-bin/cargo" <<E
#!/bin/sh
if [ "\$1" = "-vV" ]; then "$rust/bin/cargo" -vV | sed "s/^release: .*/release: \$FAKE_RUST_VER/"; exit 0; fi
exec "$rust/bin/cargo" "\$@"
E
chmod +x "$T/rust-ver-bin/cargo"
cargo_as_rust() {
  local ver="$1" kh="$2"; shift 2
  FAKE_RUST_VER="$ver" KILN_HOME="$kh" PATH="$T/bin:$T/rust-ver-bin:$plain_path" cargo "$@" >"$T/out" 2>&1
}

export KILN_RUST_SERVER="http://127.0.0.1:$rust_srv_port"
kill "$den"; wait "$den" 2>/dev/null || true
KILN_ADMIN_TOKEN="$admin" "$kiln" revoke den >/dev/null
kill "$worker"; wait "$worker" 2>/dev/null || true
start_worker
until_true takes_builds

# C7: non-stable and pre-1.70 toolchains refuse locally with zero Rust-server requests.
: >"$T/rust-srv-requests.log"
cargo_as_rust 1.102.0-nightly "$T/client" check -p words
has "        Kiln Building locally. box does not have Rust 1.102.0-nightly, and downloads only stable releases. Result is not cached."
cargo_as_rust 1.69.0 "$T/client" check -p words
has "        Kiln Building locally. box does not have Rust 1.69.0, and downloads 1.70.0 and later. Result is not cached."
[ "$(wc -l < "$T/rust-srv-requests.log")" = 0 ]

# C7: unavailable release moves the build and records the failure for 5 minutes.
printf '{"mode":"http_404"}\n' >"$T/rust-srv-state.json"
: >"$T/rust-srv-requests.log"
cargo_as_rust 1.99.99 "$T/client" check -p words
has "        Kiln Leaving box: could not get Rust 1.99.99: HTTP 404. Reassigning."
has "        Kiln Building locally."
: >"$T/rust-srv-requests.log"
until_true bash -c "curl -sf -H 'Authorization: Bearer $admin' '$KILN_SERVER/v1/status' | grep -q '\"1.99.99\"'"
cargo_as_rust 1.99.99 "$T/client" check -p words
has "        Kiln Building locally. box could not get Rust 1.99.99: HTTP 404. Result is not cached."
[ "$(wc -l < "$T/rust-srv-requests.log")" = 0 ]
ok "non-stable, pre-1.70, and unavailable Rust releases show clear reasons and skip repeat failures"

# C2: Rust 1.95.0 (not in the image) downloads once on box, builds, runs, caches for a second client, and appears in status --verbose.
printf '{"mode":"normal"}\n' >"$T/rust-srv-state.json"
: >"$T/rust-srv-requests.log"
cargo_as_rust 1.95.0 "$T/client" run -p app -- one
has "        Kiln Building on box"
has "        Kiln box is downloading Rust 1.95.0 (once for each worker)"
has "hi there 2"
[ "$(grep -c '/dist/channel-rust-1.95.0.toml$' "$T/rust-srv-requests.log")" = 1 ]
[ "$(grep -c '\.tar\.xz$' "$T/rust-srv-requests.log")" = 5 ]
approve "$T/client2" laptop2
: >"$T/rust-srv-requests.log"
cargo_as_rust 1.95.0 "$T/client2" run -p app -- two
has "        Kiln Using cached build from box"
lacks "Compiling"
lacks "downloading Rust"
has "hi there 2"
[ "$(wc -l < "$T/rust-srv-requests.log")" = 0 ]
KILN_ADMIN_TOKEN="$admin" "$kiln" status --verbose >"$T/out"
has "Rust: 1.95.0, ${rust##*/rust-} (downloads others from 1.70.0)"
ok "a project on 1.95.0 downloads on demand, builds on the worker, caches for a second client, and shows in status --verbose"

# C6: two concurrent builds asking for 1.95.0 on a worker without it cause one download and both finish.
kill "$worker"; wait "$worker" 2>/dev/null || true
KILN_ADMIN_TOKEN="$admin" "$kiln" revoke box >/dev/null
rm -rf "$T/den/toolchains"
start_den
until_true worker_answers den
printf '{"mode":"slow_manifest"}\n' >"$T/rust-srv-state.json"
: >"$T/rust-srv-requests.log"
FAKE_RUST_VER=1.95.0 KILN_HOME="$T/client" PATH="$T/bin:$T/rust-ver-bin:$plain_path" cargo check -p words >"$T/c6-1.out" 2>&1 &
c6_p1=$!
FAKE_RUST_VER=1.95.0 KILN_HOME="$T/client2" PATH="$T/bin:$T/rust-ver-bin:$plain_path" cargo build --release -p app >"$T/c6-2.out" 2>&1 &
c6_p2=$!
wait "$c6_p1"
wait "$c6_p2"
cp "$T/c6-1.out" "$T/out"; has "        Kiln Building on den"
cp "$T/c6-2.out" "$T/out"; has "        Kiln Building on den"
[ "$(grep -c '/dist/channel-rust-1.95.0.toml$' "$T/rust-srv-requests.log")" = 1 ]
[ "$(grep -c '\.tar\.xz$' "$T/rust-srv-requests.log")" = 5 ]
ok "two concurrent builds asking for 1.95.0 share one download and both finish"

# C4 (F11): client asks server for 1.100.0 (which den has) while Request.rust names traversal or nightly -> refused with 0 Rust-server requests.
printf '{"mode":"normal"}\n' >"$T/rust-srv-state.json"
: >"$T/rust-srv-requests.log"
"$python" - "$KILN_SERVER" "$(cat "$T/client/key")" "$P" "${rust##*/rust-}" <<'PY'
import hashlib, json, sys, urllib.error, urllib.request
srv, cli_key, root, good_rust = sys.argv[1:5]
def post_json(url, token, payload_bytes):
    req = urllib.request.Request(url, data=payload_bytes, method="POST", headers={
        "Authorization": "Bearer " + token,
        "Content-Type": "application/json",
    })
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            return r.status, r.read().decode()
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()

for bad_rust in ["../../x", "1.95.0/../..", "nightly"]:
    req_obj = {
        "root": "/src", "dir": "/src", "workspace": "/src", "target_dir": "/target",
        "target": "x86_64-unknown-linux-gnu", "rust": bad_rust,
        "args": ["check"], "env": [], "files": [],
    }
    req_bytes = json.dumps(req_obj).encode()
    req_key = hashlib.sha256(b"kiln request 3\n" + req_bytes).hexdigest()
    ask_obj = {
        "key": req_key, "worktree": root, "profile": "dev",
        "target": "x86_64-unknown-linux-gnu", "image": "ubuntu-24.04",
        "rust": good_rust, "command": "cargo check", "here": False, "cores": 1, "load": 0.0,
    }
    st, body = post_json(srv + "/v1/asks", cli_key, json.dumps(ask_obj).encode())
    assert st == 200, f"ask failed for {bad_rust}: {st} {body}"
    turn = json.loads(body)
    assert turn["state"] == "yours", f"expected yours for {bad_rust}: {turn}"
    wst, wbody = post_json(turn["url"] + "/w1/build", turn["ticket"], req_bytes)
    assert wst == 400, f"worker did not refuse {bad_rust}: {wst} {wbody}"
    urllib.request.urlopen(urllib.request.Request(
        f"{srv}/v1/asks/{turn['ask']}", method="DELETE", headers={"Authorization": "Bearer " + cli_key}
    ), timeout=10).read()
PY
[ "$(wc -l < "$T/rust-srv-requests.log")" = 0 ]

# C4 (tampered manifest, wrong signing key, cross-version signed manifest replay F2, tampered file): each refused.
kill "$den"; wait "$den" 2>/dev/null || true
KILN_ADMIN_TOKEN="$admin" "$kiln" revoke den >/dev/null
start_vault() {
  set -- "$(reports "$T/vault.log")"
  KILN_RUST_SERVER="$KILN_RUST_SERVER" KILN_HOME="$T/vault" "$kiln" worker join "$KILN_SERVER" --name vault --listen "127.0.0.1:$vault_port" --jobs 4 --places 1 --least-cores 0 2>>"$T/vault.log" &
  vault=$!; pids+=("$vault")
  until_true comes_up "$T/vault.log" "$1"
}
for spec in \
  "tamper_manifest:manifest signature check failed" \
  "wrong_key_sig:manifest signature check failed" \
  "wrong_version_manifest:manifest is for Rust 1.85.0, not 1.95.0" \
  "tamper_file:checksum mismatch"
do
  mode="${spec%%:*}"
  expect_why="${spec#*:}"
  rm -rf "$T/vault/toolchains"
  printf '{"mode":"%s"}\n' "$mode" >"$T/rust-srv-state.json"
  start_vault
  until_true worker_answers vault
  cargo_as_rust 1.95.0 "$T/client" check -p words
  has "        Kiln Leaving vault: could not get Rust 1.95.0:"
  has "$expect_why"
  [ ! -e "$T/vault/toolchains/$(basename "$image")/rust-1.95.0" ]
  kill "$vault"; wait "$vault" 2>/dev/null || true
done
KILN_ADMIN_TOKEN="$admin" "$kiln" revoke vault >/dev/null
kill "$rust_srv"; wait "$rust_srv" 2>/dev/null || true
unset KILN_RUST_SERVER
ok "tampered manifests, wrong signing keys, cross-version manifest replay, tampered files, and mismatched Request.rust are all refused"

# Team key, team addresses, 80-bit fingerprint codes, pass signing, hostile-server refusal (C8), and no-helper fallback.
helper_bin="$(dirname "$kiln")/kiln-net"
[ -x "$helper_bin" ] || { echo "expected kiln-net helper beside $kiln" >&2; exit 1; }
KILN_HOME="$T/admin" "$kiln" team >"$T/out"
has "Team address:"; has "backup copy"; has "$T/admin/team.key"
TEAM_ADDR="$(awk '/^  http/{print $1; exit}' "$T/out")"
TEAM_PUB="${TEAM_ADDR#*#}"
[ "${TEAM_ADDR%#*}" = "$KILN_SERVER" ] && [ "${#TEAM_PUB}" -eq 64 ]
[ "$(stat -c '%a' "$T/admin/team.key")" = "600" ]
KILN_HOME="$T/admin" "$kiln" team >"$T/out2"
[ "$(awk '/^  http/{print $1; exit}' "$T/out2")" = "$TEAM_ADDR" ]

# Stand-in HTTP proxy between machines/admin and the real server: records every wire request and can
# swap or drop `net` on GET /v1/joining/{code} to simulate a hostile server.
TEAM_PROXY_PORT="$(free_port)"
TEAM_PROXY_URL="http://127.0.0.1:$TEAM_PROXY_PORT"
TEAM_PROXY_ADDR="$TEAM_PROXY_URL#$TEAM_PUB"
"$python" - "$TEAM_PROXY_PORT" "$KILN_SERVER" "$T/team-proxy-seen.log" "$T/swap-code.txt" "$T/drop-code.txt" 2>"$T/team-proxy.log" <<'PY' &
import http.server, json, os, sys, urllib.error, urllib.request
port, upstream, seen_path, swap_path, drop_path = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5]
def read_opt(p):
    return open(p).read().strip() if os.path.exists(p) else ""
class Proxy(http.server.BaseHTTPRequestHandler):
    def _forward(self):
        n = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(n) if n else b""
        with open(seen_path, "ab") as lf:
            lf.write(f"{self.command} {self.path}\n".encode())
            for k, v in self.headers.items():
                lf.write(f"  {k}: {v}\n".encode())
            if body:
                lf.write(body + b"\n")
        headers = {}
        for k in ("Authorization", "Content-Type"):
            if k in self.headers:
                headers[k] = self.headers[k]
        req = urllib.request.Request(upstream + self.path, data=(body if self.command != "GET" else None), method=self.command, headers=headers)
        try:
            with urllib.request.urlopen(req, timeout=10) as r:
                status, rbody, ctype = r.status, r.read(), r.headers.get("Content-Type", "application/json")
        except urllib.error.HTTPError as e:
            status, rbody, ctype = e.code, e.read(), e.headers.get("Content-Type", "application/json")
        if self.command == "GET" and self.path.startswith("/v1/joining/") and status == 200:
            code = self.path[len("/v1/joining/"):]
            if code and code == read_opt(swap_path):
                doc = json.loads(rbody.decode())
                doc["net"] = "0" * 64
                rbody = json.dumps(doc).encode()
            elif code and code == read_opt(drop_path):
                doc = json.loads(rbody.decode())
                doc["net"] = ""
                rbody = json.dumps(doc).encode()
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(rbody)))
        self.end_headers()
        self.wfile.write(rbody)
    def do_GET(self): self._forward()
    def do_POST(self): self._forward()
    def do_DELETE(self): self._forward()
    def log_message(self, *args): pass
http.server.HTTPServer(("127.0.0.1", port), Proxy).serve_forever()
PY
team_proxy=$!; pids+=("$team_proxy")
until_true curl -sf "$TEAM_PROXY_URL/"

# 1. Join and approve a client with a team address via KILN_SERVER (through the proxy).
KILN_HOME="$T/team-client" KILN_SERVER="$TEAM_PROXY_ADDR" "$kiln" join client --name team-laptop >"$T/out"
TEAM_CLIENT_CODE="$(sed -n 's/.*kiln approve //p' "$T/out" | tail -n 1)"
printf '%s\n' "$TEAM_CLIENT_CODE" | grep -qE '^[0-9A-HJKMNP-TV-Z]{4}(-[0-9A-HJKMNP-TV-Z]{4}){3}$'
[ "$(cat "$T/team-client/team")" = "$TEAM_PUB" ]
[ "$(cat "$T/team-client/server")" = "$TEAM_PROXY_URL" ]
[ "$(stat -c '%a' "$T/team-client/net.key")" = "600" ]
KILN_HOME="$T/admin" KILN_ADMIN_TOKEN="$admin" "$kiln" approve "$TEAM_CLIENT_CODE" >"$T/out"
has "Approved access for team-laptop."; lacks "private path only"

# 2. Join and approve a worker with a team address (through the proxy).
team_worker_port="$(free_port)"
mkdir -p "$T/team-worker/images"
ln -s "$image" "$T/team-worker/images/"
KILN_HOME="$T/team-worker" "$kiln" worker join "$TEAM_PROXY_ADDR" --name team-box --listen "127.0.0.1:$team_worker_port" --jobs 2 --places 1 --least-cores 0 2>>"$T/team-worker.log" &
team_worker=$!; pids+=("$team_worker")
until_true bash -c "sed -n 's/.*kiln approve //p' '$T/team-worker.log' | grep -qE '^[0-9A-HJKMNP-TV-Z]{4}(-[0-9A-HJKMNP-TV-Z]{4}){3}\$'"
TEAM_WORKER_CODE="$(sed -n 's/.*kiln approve //p' "$T/team-worker.log" | tail -n 1)"
[ "$(cat "$T/team-worker/team")" = "$TEAM_PUB" ]
[ "$(cat "$T/team-worker/server")" = "$TEAM_PROXY_URL" ]
[ "$(stat -c '%a' "$T/team-worker/net.key")" = "600" ]
KILN_HOME="$T/admin" KILN_ADMIN_TOKEN="$admin" "$kiln" approve "$TEAM_WORKER_CODE" >"$T/out"
has "Approved access for team-box."; lacks "private path only"
until_true reported "$T/team-worker.log" 0
KILN_HOME="$T/team-client" KILN_SERVER="$TEAM_ADDR" "$kiln" status >"$T/out"
has "team-box"
kill "$team_worker"; wait "$team_worker" 2>/dev/null || true

# Verify stored net & pass match kiln-net key/sign byte-for-byte, legacy rows stay empty, and #team_pub never leaked.
"$python" - "$T/data/kiln.sqlite" "$helper_bin" "$T/admin/team.key" "$T/team-client/net.key" "$T/team-worker/net.key" "$TEAM_PUB" "$T/team-proxy-seen.log" "$T/team-worker.log" "$T/server.log" <<'PY'
import sqlite3, subprocess, sys
db_path, helper, team_key, cli_net_key, wrk_net_key, team_pub = sys.argv[1:7]
logs = sys.argv[7:]
db = sqlite3.connect(db_path)
for role, name, nk_path in [("client", "team-laptop", cli_net_key), ("worker", "team-box", wrk_net_key)]:
    row = db.execute("SELECT code, net, pass FROM machines WHERE name = ? AND role = ?", (name, role)).fetchone()
    assert row is not None, f"missing machine {role}/{name}"
    code, net, sig = row
    want_net = subprocess.check_output([helper, "key", nk_path], text=True).strip()
    pass_text = f"kiln member 1\n{role}\n{name}\n{want_net}\n"
    want_sig = subprocess.check_output([helper, "sign", team_key], input=pass_text, text=True).strip()
    assert code == "", f"expected approved row for {name}, got code={code!r}"
    assert net == want_net, f"stored net mismatch for {name}: {net!r} != {want_net!r}"
    assert sig == want_sig, f"stored pass mismatch for {name}: {sig!r} != {want_sig!r}"
legacy = db.execute("SELECT code, net, pass FROM machines WHERE name = 'laptop' AND role = 'client'").fetchone()
assert legacy == ("", "", ""), f"expected legacy laptop to have empty net/pass, got {legacy!r}"
for lp in logs:
    content = open(lp, "rb").read()
    assert team_pub.encode() not in content, f"team public key leaked into {lp}"
    if lp.endswith("seen.log"):
        assert b"#" not in content, f"fragment '#' appeared on wire in {lp}"
PY

# 3. Hostile server swaps the network key (or drops it) in GET /v1/joining/{code}: kiln approve MUST refuse!
KILN_HOME="$T/swap-client" "$kiln" join client "$TEAM_ADDR" --name swap-laptop >"$T/out"
SWAP_CODE="$(sed -n 's/.*kiln approve //p' "$T/out" | tail -n 1)"
printf '%s\n' "$SWAP_CODE" | grep -qE '^[0-9A-HJKMNP-TV-Z]{4}(-[0-9A-HJKMNP-TV-Z]{4}){3}$'
printf '%s\n' "$SWAP_CODE" >"$T/swap-code.txt"
fails env KILN_SERVER="$TEAM_PROXY_URL" KILN_HOME="$T/admin" KILN_ADMIN_TOKEN="$admin" "$kiln" approve "$SWAP_CODE" 2>"$T/out"
has "refused to approve"; has "instead of $SWAP_CODE"
rm -f "$T/swap-code.txt"
printf '%s\n' "$SWAP_CODE" >"$T/drop-code.txt"
fails env KILN_SERVER="$TEAM_PROXY_URL" KILN_HOME="$T/admin" KILN_ADMIN_TOKEN="$admin" "$kiln" approve "$SWAP_CODE" 2>"$T/out"
has "refused to approve"; has "no network key"
rm -f "$T/drop-code.txt"
"$python" - "$T/data/kiln.sqlite" "$SWAP_CODE" <<'PY'
import sqlite3, sys
row = sqlite3.connect(sys.argv[1]).execute("SELECT code, pass FROM machines WHERE name = 'swap-laptop'").fetchone()
assert row == (sys.argv[2], ""), f"refused approval must leave machine pending without pass, got {row!r}"
PY

# 4. A fingerprint code is refused without team.key (on both client and server), then succeeds with
#    team.key; legacy joins without a team address still approve for the private path only.
fails env KILN_HOME="$T/no-team-admin" KILN_ADMIN_TOKEN="$admin" "$kiln" approve "$SWAP_CODE" 2>"$T/out"
has "joined with a team address"; has "team.key"
"$python" - "$KILN_SERVER" "$admin" "$SWAP_CODE" "$T/data/kiln.sqlite" <<'PY'
import json, sqlite3, sys, urllib.error, urllib.request
srv, tok, code, db_path = sys.argv[1:5]
req = urllib.request.Request(
    srv + "/v1/approve",
    data=json.dumps({"code": code, "pass": ""}).encode(),
    method="POST",
    headers={"Authorization": "Bearer " + tok, "Content-Type": "application/json"},
)
try:
    urllib.request.urlopen(req, timeout=10)
    raise AssertionError("server accepted empty pass for a row with net")
except urllib.error.HTTPError as e:
    assert e.code == 400, f"expected 400 for empty pass on team-joined row, got {e.code}"
row = sqlite3.connect(db_path).execute("SELECT code, pass FROM machines WHERE name = 'swap-laptop'").fetchone()
assert row == (code, ""), f"machine must still be pending after empty-pass refusal, got {row!r}"
PY
KILN_HOME="$T/admin" KILN_ADMIN_TOKEN="$admin" "$kiln" approve "$SWAP_CODE" >"$T/out"
has "Approved access for swap-laptop."; lacks "private path only"
KILN_HOME="$T/legacy-client" "$kiln" join client --name legacy-laptop >"$T/out"
LEGACY_CODE="$(sed -n 's/.*kiln approve //p' "$T/out" | tail -n 1)"
[ "${#LEGACY_CODE}" -eq 8 ]
KILN_HOME="$T/admin" KILN_ADMIN_TOKEN="$admin" "$kiln" approve "$LEGACY_CODE" >"$T/out"
has "Approved access for legacy-laptop."; has "private path only"

# 5. Without kiln-net beside kiln, `kiln team` says so, failed team-address join does not poison
#    subsequent plain joins, and today's plain join/approve flow still works.
mkdir -p "$T/no-helper"
cp "$kiln" "$T/no-helper/kiln"
chmod +x "$T/no-helper/kiln"
fails env KILN_HOME="$T/no-helper-admin" "$T/no-helper/kiln" team 2>"$T/out"
has "kiln-net is not installed beside kiln"
fails env KILN_HOME="$T/no-helper-cli" "$T/no-helper/kiln" join client "$TEAM_ADDR" --name plain-no-helper 2>"$T/out"
has "kiln-net is not installed beside kiln"
[ ! -e "$T/no-helper-cli/team" ]
KILN_HOME="$T/no-helper-cli" "$T/no-helper/kiln" join client --name plain-no-helper >"$T/out"
NO_HELPER_CODE="$(sed -n 's/.*kiln approve //p' "$T/out" | tail -n 1)"
KILN_HOME="$T/no-helper-admin" KILN_ADMIN_TOKEN="$admin" "$T/no-helper/kiln" approve "$NO_HELPER_CODE" >"$T/out"
has "Approved access for plain-no-helper."; has "private path only"

# 6. Team-key rotation: re-joining with a new team key rotates net.key and enters pending approval for a fresh pass.
KILN_HOME="$T/admin2" "$kiln" team >"$T/out"
TEAM2_ADDR="$(awk '/^  http/{print $1; exit}' "$T/out")"
TEAM2_PUB="${TEAM2_ADDR#*#}"
[ "$TEAM2_PUB" != "$TEAM_PUB" ]
KILN_HOME="$T/team-client" "$kiln" join client "$TEAM2_ADDR" --name team-laptop >"$T/out"
ROTATED_CODE="$(sed -n 's/.*kiln approve //p' "$T/out" | tail -n 1)"
printf '%s\n' "$ROTATED_CODE" | grep -qE '^[0-9A-HJKMNP-TV-Z]{4}(-[0-9A-HJKMNP-TV-Z]{4}){3}$'
[ "$ROTATED_CODE" != "$TEAM_CLIENT_CODE" ]
KILN_HOME="$T/admin2" KILN_ADMIN_TOKEN="$admin" "$kiln" approve "$ROTATED_CODE" >"$T/out"
has "Approved access for team-laptop."; lacks "private path only"

kill "$team_proxy"; wait "$team_proxy" 2>/dev/null || true
KILN_ADMIN_TOKEN="$admin" "$kiln" revoke team-box >/dev/null
KILN_ADMIN_TOKEN="$admin" "$kiln" revoke team-laptop >/dev/null
KILN_ADMIN_TOKEN="$admin" "$kiln" revoke swap-laptop >/dev/null
KILN_ADMIN_TOKEN="$admin" "$kiln" revoke legacy-laptop >/dev/null
KILN_ADMIN_TOKEN="$admin" "$kiln" revoke plain-no-helper >/dev/null
ok "team key, team address joins, fingerprint verification, hostile key-swap refusal, and no-helper fallback work"

# C10 part 3: even when both client and worker have team keys and an active tunnel, a client on the
# private path uses "private" and starts ZERO kiln-net helper processes.
priv_worker_port="$(free_port)"
mkdir -p "$T/priv-worker/images" "$T/spy-bin"
ln -s "$image" "$T/priv-worker/images/"
cp "$kiln" "$T/spy-bin/kiln"; chmod +x "$T/spy-bin/kiln"
cp "$here/bin/cargo" "$T/spy-bin/cargo"
cat >"$T/spy-bin/kiln-net" <<SH
#!/bin/sh
printf '%s\n' "\$*" >>"$T/spy-helper.log"
exec "$helper_bin" "\$@"
SH
chmod +x "$T/spy-bin/kiln-net"
# Positive control: confirm the spy records a helper invocation on `kiln team`.
KILN_HOME="$T/admin" "$T/spy-bin/kiln" team >/dev/null
[ -s "$T/spy-helper.log" ]
: >"$T/spy-helper.log"
# Join and approve priv-box (private + tunnel) and priv-lap (team-joined client) directly against KILN_SERVER.
KILN_HOME="$T/priv-worker" "$kiln" worker join "$TEAM_ADDR" --name priv-box --listen "127.0.0.1:$priv_worker_port" --jobs 2 --places 1 --least-cores 0 2>>"$T/priv-worker.log" &
priv_worker=$!; pids+=("$priv_worker")
until_true bash -c "sed -n 's/.*kiln approve //p' '$T/priv-worker.log' | grep -qE '^[0-9A-HJKMNP-TV-Z]{4}(-[0-9A-HJKMNP-TV-Z]{4}){3}\$'"
PRIV_W_CODE="$(sed -n 's/.*kiln approve //p' "$T/priv-worker.log" | tail -n 1)"
KILN_HOME="$T/admin" KILN_ADMIN_TOKEN="$admin" "$kiln" approve "$PRIV_W_CODE" >/dev/null
until_true bash -c "grep -q 'tunnel connected to relay' '$T/priv-worker.log'"
until_true bash -c "KILN_ADMIN_TOKEN='$admin' '$kiln' status | grep -qE '^priv-box.*private network, tunnel'"
KILN_HOME="$T/priv-client" "$kiln" join client "$TEAM_ADDR" --name priv-lap >"$T/out"
PRIV_C_CODE="$(sed -n 's/.*kiln approve //p' "$T/out" | tail -n 1)"
KILN_HOME="$T/admin" KILN_ADMIN_TOKEN="$admin" "$kiln" approve "$PRIV_C_CODE" >/dev/null
# Run cargo check through the spy bin: must succeed over private path with ZERO helper calls!
KILN_HOME="$T/priv-client" PATH="$T/spy-bin:$plain_path" cargo check -p words >"$T/out" 2>&1
has "        Kiln Building on priv-box"
[ ! -s "$T/spy-helper.log" ] || { echo "client on private path unexpectedly started kiln-net:" >&2; cat "$T/spy-helper.log" >&2; exit 1; }
KILN_ADMIN_TOKEN="$admin" "$kiln" log >"$T/out"
head -n 2 "$T/out" | grep -q "private" || { echo "expected private path in kiln log:" >&2; cat "$T/out" >&2; exit 1; }
kill "$priv_worker"; wait "$priv_worker" 2>/dev/null || true
KILN_ADMIN_TOKEN="$admin" "$kiln" revoke priv-box >/dev/null
KILN_ADMIN_TOKEN="$admin" "$kiln" revoke priv-lap >/dev/null
ok "client on the private path starts no helper even when a tunnel is available (C10)"

# Tunnel builds in isolated network namespaces (C2, C3, C10, D7, F7, Compatibility).
bash "$here/tests/tunnel-e2e.sh" "$kiln" "$images"

# CI read-only proxy, reader role, and client CI pickup (C57, C58, C59, C60).
bash "$here/tests/ci-proxy-e2e.sh" "$kiln" "$images"

# HTTPS to servers with good and bad certificates.
bash "$here/tests/https-e2e.sh" "$kiln"

# Many new projects at once, on a server with a day of earlier builds.
bash "$here/tests/burst-e2e.sh" "$kiln" "$images"

mkdir -p "$T/incr-bin"
cat >"$T/incr-bin/cargo" <<SH
#!/bin/sh
printf '%s\n' "\${CARGO_INCREMENTAL:-}" >"$T/incr-seen"
PATH="$plain_path" exec cargo "\$@"
SH
chmod +x "$T/incr-bin/cargo"
echo '// revoked' >>words/src/lib.rs
CARGO_INCREMENTAL=0 KILN_HOME="$T/client" PATH="$T/bin:$T/incr-bin:$plain_path" cargo build -p words >"$T/out" 2>&1
has "        Kiln Building locally. No workers are online. Result is not cached."
[ "$(cat "$T/incr-seen")" = "0" ]
ok "a revoked worker gets no more builds and local fallback keeps CARGO_INCREMENTAL"

rm kiln.toml; touch words/src/lib.rs
cargo_here build --message-format short; cp "$T/out" "$T/with"
touch words/src/lib.rs; PATH="$plain_path" cargo build --message-format short >"$T/without" 2>&1
diff <(sed 's/in [0-9.]*s//' "$T/with") <(sed 's/in [0-9.]*s//' "$T/without")
ok "without a kiln.toml nothing changes"

kill -0 "$backup"; [ "$(grep -c "database failed" "$T/server.log")" = 0 ]
ok "a backup that locks the server's database fails no request"
