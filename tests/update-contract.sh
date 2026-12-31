#!/usr/bin/env bash
# Cross-platform contract, security, interruption, concurrency, and launcher tests for `kiln update`.
# Works identically on Linux x86_64 and macOS arm64 using an isolated local HTTPS server with its own
# test CA certificate (reached via standard HTTPS_PROXY + CURL_CA_BUNDLE; zero weakening switches).
#
# Usage: bash tests/update-contract.sh <path-to-kiln-binary> [real-archive-v1] [real-archive-v2] [real-archive-v3]
set -euo pipefail
export LC_ALL=C

kiln="${1:?usage: tests/update-contract.sh <kiln-bin> [archive-v1 archive-v2 archive-v3]}"
kiln="$(CDPATH= cd -- "$(dirname -- "$kiln")" && pwd)/$(basename -- "$kiln")"
[ -x "$kiln" ] || { echo "update-contract: missing executable kiln binary: $kiln" >&2; exit 1; }

repo="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
real_v1="${2:-}"
real_v2="${3:-}"
real_v3="${4:-}"

host_s="$(uname -s)"
host_m="$(uname -m)"
case "$host_s/$host_m" in
  Linux/x86_64)  os_name="linux"; arch_name="x86_64"; asset="kiln-linux-x86_64.tar.gz"; other_asset="kiln-macos-arm64.tar.gz" ;;
  Darwin/arm64)  os_name="macos"; arch_name="arm64";  asset="kiln-macos-arm64.tar.gz";  other_asset="kiln-linux-x86_64.tar.gz" ;;
  *) echo "update-contract: unsupported host $host_s/$host_m" >&2; exit 1 ;;
esac

work="$(CDPATH= cd -- "$(mktemp -d "${TMPDIR:-/tmp}/kiln-upd-contract.XXXXXX")" && pwd -P)"
pids=()
cleanup() {
  local p
  if [ "${#pids[@]}" -gt 0 ]; then
    for p in "${pids[@]}"; do
      kill "$p" 2>/dev/null || true
    done
    wait 2>/dev/null || true
  fi
  rm -rf "$work"
}
trap cleanup EXIT

pass=0
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
ok() { pass=$((pass + 1)); printf 'ok %d - %s\n' "$pass" "$*"; }

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print tolower($1)}'
  else
    shasum -a 256 "$1" | awk '{print tolower($1)}'
  fi
}

pair_hashes() {
  local pref="$1"
  local cur
  cur="$(readlink "$pref/current")"
  printf '%s|%s|%s\n' \
    "$cur" \
    "$(sha256_of "$pref/current/bin/kiln")" \
    "$(sha256_of "$pref/current/bin/cargo")"
}

# Build a valid or mutated release archive using the repository's real bin/cargo, LICENSE,
# THIRD-PARTY-NOTICES.md, and (on Linux) image/ files, plus either a real kiln binary or a stub.
make_archive() {
  local out_tar="$1" ver="$2" kiln_src="$3" mutation="${4:-none}"
  python3 - "$repo" "$out_tar" "$os_name" "$arch_name" "$ver" "$kiln_src" "$mutation" <<'PY'
import gzip, hashlib, io, os, sys, tarfile

repo, out_tar, target_os, target_arch, ver, kiln_src, mutation = sys.argv[1:8]

def read_bytes(path):
    with open(path, "rb") as f:
        return f.read()

if kiln_src.startswith("SCRIPT:"):
    kiln_bytes = kiln_src[len("SCRIPT:"):].encode("utf-8")
else:
    kiln_bytes = read_bytes(kiln_src)

manifest_bytes = f'{{"version":"{ver}","os":"{target_os}","arch":"{target_arch}"}}\n'.encode("utf-8")
if mutation == "bad_manifest_os":
    other_os, other_arch = ("macos", "arm64") if target_os == "linux" else ("linux", "x86_64")
    manifest_bytes = f'{{"version":"{ver}","os":"{other_os}","arch":"{other_arch}"}}\n'.encode("utf-8")
elif mutation == "bad_manifest_ver":
    manifest_bytes = f'{{"version":"9.9.9","os":"{target_os}","arch":"{target_arch}"}}\n'.encode("utf-8")
elif mutation == "bad_manifest_dup":
    manifest_bytes = f'{{"version":"{ver}","version":"{ver}","os":"{target_os}","arch":"{target_arch}"}}\n'.encode("utf-8")
elif mutation in ("extra_manifest", "future_layout"):
    manifest_bytes = f'{{"version":"{ver}","os":"{target_os}","arch":"{target_arch}","schema":2,"extra":"1","notes":{{"later":true}}}}\n'.encode("utf-8")

cargo_bytes = read_bytes(os.path.join(repo, "bin/cargo"))
if mutation in ("tag_cargo", "future_layout"):
    # Add an inert version marker to bin/cargo so tests can prove which release's bin/cargo AND
    # bin/kiln executed together as one matched pair.
    cargo_bytes = cargo_bytes.replace(
        b"#!/bin/sh\n",
        f"#!/bin/sh\nexport KILN_TEST_WRAPPER_VER={ver}\n".encode("utf-8"),
        1,
    )

entries = [
    ("LICENSE", 0o644, read_bytes(os.path.join(repo, "LICENSE"))),
    ("THIRD-PARTY-NOTICES.md", 0o644, read_bytes(os.path.join(repo, "THIRD-PARTY-NOTICES.md"))),
    ("bin/cargo", 0o755, cargo_bytes),
    ("bin/kiln", 0o755, kiln_bytes),
    ("release.json", 0o644, manifest_bytes),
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

if mutation == "extra_file":
    entries.append(("bin/extra", 0o755, b"#!/bin/sh\necho extra\n"))
elif mutation == "future_layout":
    entries.append(("image/macos-arm64.lock", 0o644, b"macos-lock-v2\n"))
    entries.append(("image/bin/extra-link", 0o755, b"#!/bin/sh\necho extra-link\n"))
elif mutation == "slow_payload":
    # 160 KiB of incompressible data so streaming over >30 s stays ~5 KiB/s (well above 1 KiB/s).
    blob = b"".join(hashlib.sha256(f"blk-{i}".encode()).digest() for i in range(5120))
    entries.append(("share/slow-payload.bin", 0o644, blob))
elif mutation == "missing_file":
    entries = [e for e in entries if e[0] != "LICENSE"]
elif mutation == "bad_mode":
    entries = [(n, 0o644 if n == "bin/kiln" else m, d) for n, m, d in entries]
elif mutation == "bad_extra_mode":
    entries.append(("image/extra-mode", 0o600, b"bad-mode\n"))
elif mutation == "special_bits":
    entries.append(("image/suid-tool", 0o4755, b"#!/bin/sh\n"))
elif mutation == "appledouble":
    entries.append(("bin/._kiln", 0o644, b"appledouble"))
elif mutation == "parent_conflict":
    entries.append(("image/tool", 0o644, b"file"))
    entries.append(("image/tool/sub", 0o644, b"child"))
elif mutation == "duplicate":
    entries.append(("LICENSE", 0o644, read_bytes(os.path.join(repo, "LICENSE"))))
elif mutation == "traversal":
    entries.append(("../escape.txt", 0o644, b"bad"))

buf = io.BytesIO()
with tarfile.open(fileobj=buf, mode="w:", format=tarfile.USTAR_FORMAT) as tf:
    for name, mode, data in entries:
        ti = tarfile.TarInfo(name=name)
        ti.size = len(data)
        ti.mode = mode
        ti.uid = 0
        ti.gid = 0
        ti.uname = ""
        ti.gname = ""
        ti.mtime = 0
        tf.addfile(ti, io.BytesIO(data))
    if mutation == "dir":
        ti = tarfile.TarInfo(name="extra_dir")
        ti.type = tarfile.DIRTYPE
        ti.mode = 0o755
        tf.addfile(ti)
    if mutation == "symlink":
        ti = tarfile.TarInfo(name="bin/link")
        ti.type = tarfile.SYMTYPE
        ti.linkname = "kiln"
        ti.mode = 0o777
        tf.addfile(ti)
    if mutation == "hardlink":
        ti = tarfile.TarInfo(name="bin/hard")
        ti.type = tarfile.LNKTYPE
        ti.linkname = "bin/kiln"
        ti.mode = 0o755
        tf.addfile(ti)

with gzip.GzipFile(filename=out_tar, mode="wb", mtime=0) as gz:
    gz.write(buf.getvalue())
PY
}

# Prepare release fixtures: use supplied real packaged archives when provided, otherwise build
# valid fixture archives with real bin/cargo and version-reporting stubs.
mkdir -p "$work/releases/v0.1.0" "$work/releases/v0.2.0" "$work/releases/v0.3.0" "$work/releases/space dir"

stub_kiln_script() {
  local ver="$1"
  printf 'SCRIPT:#!/bin/sh\nif [ "${1:-}" = "--version" ]; then echo "kiln %s"; exit 0; fi\nprintf "KILN_BIN_VER=%s WRAPPER_VER=%%s ARGS=%%s\\n" "${KILN_TEST_WRAPPER_VER:-none}" "$*"\n' "$ver" "$ver"
}

if [ -n "$real_v1" ] && [ -n "$real_v2" ]; then
  cp "$real_v1" "$work/releases/v0.1.0/$asset"
  cp "$real_v2" "$work/releases/v0.2.0/$asset"
  if [ -n "$real_v3" ]; then
    cp "$real_v3" "$work/releases/v0.3.0/$asset"
  else
    make_archive "$work/releases/v0.3.0/$asset" "0.3.0" "$(stub_kiln_script 0.3.0)"
  fi
else
  make_archive "$work/releases/v0.1.0/$asset" "0.1.0" "$(stub_kiln_script 0.1.0)"
  make_archive "$work/releases/v0.2.0/$asset" "0.2.0" "$(stub_kiln_script 0.2.0)"
  make_archive "$work/releases/v0.3.0/$asset" "0.3.0" "$(stub_kiln_script 0.3.0)"
fi

for d in v0.1.0 v0.2.0 v0.3.0; do
  s="$(sha256_of "$work/releases/$d/$asset")"
  printf '%s  %s\n' "$s" "$asset" > "$work/releases/$d/SHA256SUMS"
done
cp "$work/releases/v0.1.0/$asset" "$work/releases/space dir/$asset"
cp "$work/releases/v0.1.0/SHA256SUMS" "$work/releases/space dir/SHA256SUMS"

# Generate self-signed test CA / server certificate for api.github.com, github.com,
# objects.githubusercontent.com, evil.example.org, and 127.0.0.1.
cert="$work/ca.pem"
key="$work/key.pem"
cat > "$work/san.cnf" <<'CNF'
[req]
distinguished_name = dn
x509_extensions = v3
prompt = no
[dn]
CN = api.github.com
[v3]
basicConstraints = CA:TRUE
subjectAltName = DNS:api.github.com,DNS:github.com,DNS:objects.githubusercontent.com,DNS:evil.example.org,IP:127.0.0.1
CNF
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$key" -out "$cert" -days 1 -config "$work/san.cnf" >/dev/null 2>&1

# Start local HTTPS + CONNECT proxy server simulating GitHub Releases API, redirects, signed URLs,
# and controlled pause-during-download for SIGKILL interruption testing.
srv_port_fifo="$work/srv-port.fifo"
srv_log="$work/srv.jsonl"
srv_state="$work/srv-mode.json"
dl_started_fifo="$work/dl-started.fifo"
dl_release_fifo="$work/dl-release.fifo"
mkfifo "$srv_port_fifo" "$dl_started_fifo" "$dl_release_fifo"
cat > "$srv_state" <<JSON
{"latest": "0.2.0", "redirect_mode": "ok", "api_mode": "ok", "pause_download": false}
JSON

python3 - "$cert" "$key" "$work/releases" "$asset" "$srv_port_fifo" "$srv_log" "$srv_state" "$dl_started_fifo" "$dl_release_fifo" <<'PY' &
import json, os, socket, ssl, sys, threading, time

cert, key, rel_root, asset, port_file, log_file, state_file, started_fifo, release_fifo = sys.argv[1:10]
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(cert, key)
log_lock = threading.Lock()

def log_req(entry):
    with log_lock:
        with open(log_file, "a", encoding="utf-8") as f:
            f.write(json.dumps(entry) + "\n")

def read_state():
    with open(state_file, "r", encoding="utf-8") as f:
        return json.load(f)

def send_resp(sock, status, headers, body=b""):
    lines = [f"HTTP/1.1 {status}"]
    for k, v in headers:
        lines.append(f"{k}: {v}")
    lines.append(f"Content-Length: {len(body)}")
    lines.append("Connection: close")
    head = ("\r\n".join(lines) + "\r\n\r\n").encode("utf-8")
    sock.sendall(head + body)

def serve_http_over_tls(tls, host_hint):
    raw = b""
    while b"\r\n\r\n" not in raw:
        chunk = tls.recv(4096)
        if not chunk:
            return
        raw += chunk
    head = raw.split(b"\r\n\r\n", 1)[0].decode("utf-8", "replace")
    lines = head.split("\r\n")
    parts = lines[0].split(" ")
    method = parts[0]
    path = parts[1] if len(parts) > 1 else "/"
    hdrs = {}
    for l in lines[1:]:
        if ":" in l:
            k, v = l.split(":", 1)
            hdrs[k.strip().lower()] = v.strip()
    host = hdrs.get("host", host_hint)
    log_req({"host": host, "method": method, "path": path, "headers": hdrs})
    st = read_state()

    path_only = path.split("?", 1)[0]

    # GitHub Releases API: /repos/SolenesInc/kiln/releases/latest or /tags/vX.Y.Z
    if path_only == "/repos/SolenesInc/kiln/releases/latest" or path_only.startswith("/repos/SolenesInc/kiln/releases/tags/v"):
        if path_only.endswith("/latest"):
            ver = st["latest"]
        else:
            ver = path_only.rsplit("/tags/v", 1)[1]
        if st.get("api_mode") == "draft":
            body = json.dumps({"tag_name": f"v{ver}", "draft": True, "prerelease": False, "assets": []}).encode()
            send_resp(tls, "200 OK", [("Content-Type", "application/json")], body)
            return
        if st.get("api_mode") == "prerelease":
            body = json.dumps({"tag_name": f"v{ver}", "draft": False, "prerelease": True, "assets": []}).encode()
            send_resp(tls, "200 OK", [("Content-Type", "application/json")], body)
            return
        if st.get("api_mode") == "rate_limit_403":
            send_resp(tls, "403 Forbidden", [("Content-Type", "application/json")], b'{"message":"API rate limit exceeded"}')
            return
        if st.get("api_mode") == "rate_limit_429":
            send_resp(tls, "429 Too Many Requests", [("Content-Type", "application/json")], b'{"message":"API rate limit exceeded"}')
            return
        rel_dir = os.path.join(rel_root, f"v{ver}")
        if not os.path.isdir(rel_dir):
            send_resp(tls, "404 Not Found", [("Content-Type", "application/json")], b'{"message":"Not Found"}')
            return
        body = json.dumps({
            "tag_name": f"v{ver}",
            "draft": False,
            "prerelease": False,
            "assets": [
                {"name": "SHA256SUMS", "browser_download_url": f"https://github.com/SolenesInc/kiln/releases/download/v{ver}/SHA256SUMS"},
                {"name": asset, "browser_download_url": f"https://github.com/SolenesInc/kiln/releases/download/v{ver}/{asset}"},
            ],
        }).encode("utf-8")
        send_resp(tls, "200 OK", [("Content-Type", "application/json")], body)
        return

    # GitHub download redirector: /SolenesInc/kiln/releases/download/vX.Y.Z/<file>
    if path_only.startswith("/SolenesInc/kiln/releases/download/v"):
        rest = path_only[len("/SolenesInc/kiln/releases/download/v"):]
        ver, fname = rest.split("/", 1)
        rmode = st.get("redirect_mode", "ok")
        if rmode == "http_downgrade":
            send_resp(tls, "302 Found", [("Location", f"http://objects.githubusercontent.com/dl/v{ver}/{fname}")])
            return
        if rmode == "file_scheme":
            send_resp(tls, "302 Found", [("Location", "file:///etc/passwd")])
            return
        if rmode == "untrusted_host":
            send_resp(tls, "302 Found", [("Location", f"https://evil.example.org/dl/v{ver}/{fname}")])
            return
        if rmode == "loop":
            send_resp(tls, "302 Found", [("Location", f"https://github.com{path_only}")])
            return
        send_resp(tls, "302 Found", [("Location", f"https://objects.githubusercontent.com/dl/v{ver}/{fname}?sig=redacted_cdn_token")])
        return

    # CDN / direct --from download: /dl/vX.Y.Z/<file> or /direct/vX.Y.Z/<file> or /fail403/<file>
    if path_only.startswith("/fail403/"):
        send_resp(tls, "403 Forbidden", [("Content-Type", "text/plain")], b"Forbidden")
        return

    if path_only.startswith("/slow/v") or path_only.startswith("/stall/v"):
        is_slow = path_only.startswith("/slow/v")
        prefix = "/slow/v" if is_slow else "/stall/v"
        rest = path_only[len(prefix):]
        ver, fname = rest.split("/", 1)
        fpath = os.path.join(rel_root, f"v{ver}", fname)
        if not os.path.isfile(fpath):
            send_resp(tls, "404 Not Found", [("Content-Type", "text/plain")], b"Not Found")
            return
        data = open(fpath, "rb").read()
        if fname != asset:
            send_resp(tls, "200 OK", [("Content-Type", "application/octet-stream")], data)
            return
        head = (
            "HTTP/1.1 200 OK\r\n"
            f"Content-Length: {len(data)}\r\n"
            "Connection: close\r\n\r\n"
        ).encode("utf-8")
        if is_slow:
            # Stream steadily over ~32 s (64 chunks x 0.5 s) at ~5 KiB/s: past --speed-time 30
            # and well above --speed-limit 1024.
            tls.sendall(head)
            chunks = 64
            step = max(1, (len(data) + chunks - 1) // chunks)
            pos = 0
            while pos < len(data):
                end = min(len(data), pos + step)
                try:
                    tls.sendall(data[pos:end])
                except OSError:
                    return
                pos = end
                if pos < len(data):
                    time.sleep(0.5)
            return
        else:
            # Send a tiny initial burst then stall until curl aborts on --speed-time.
            try:
                tls.sendall(head + data[:min(512, len(data))])
                tls.settimeout(90.0)
                while True:
                    b = tls.recv(1)
                    if not b:
                        break
            except OSError:
                pass
            return

    if path_only.startswith("/dl/v") or path_only.startswith("/direct/v"):
        prefix = "/dl/v" if path_only.startswith("/dl/v") else "/direct/v"
        rest = path_only[len(prefix):]
        ver, fname = rest.split("/", 1)
        fpath = os.path.join(rel_root, f"v{ver}", fname)
        if not os.path.isfile(fpath):
            send_resp(tls, "404 Not Found", [("Content-Type", "text/plain")], b"Not Found")
            return
        data = open(fpath, "rb").read()
        if st.get("pause_download") and fname == asset:
            head = (
                "HTTP/1.1 200 OK\r\n"
                f"Content-Length: {len(data)}\r\n"
                "Connection: close\r\n\r\n"
            ).encode("utf-8")
            tls.sendall(head + data[:min(4096, len(data))])
            # Signal driver that download is mid-stream, then wait until driver kills client or releases.
            with open(started_fifo, "w") as sf:
                sf.write("started\n")
            with open(release_fifo, "r") as rf:
                rf.read()
            try:
                tls.sendall(data[min(4096, len(data)):])
            except OSError:
                pass
            return
        send_resp(tls, "200 OK", [("Content-Type", "application/octet-stream")], data)
        return

    send_resp(tls, "404 Not Found", [("Content-Type", "text/plain")], b"Not Found")

def handle(conn):
    try:
        peek = conn.recv(8, socket.MSG_PEEK)
        if peek.startswith(b"CONNECT "):
            req = b""
            while b"\r\n\r\n" not in req:
                c = conn.recv(4096)
                if not c:
                    return
                req += c
            target = req.split(b" ", 2)[1].decode("utf-8", "replace")
            conn.sendall(b"HTTP/1.1 200 Connection Established\r\n\r\n")
            tls = ctx.wrap_socket(conn, server_side=True)
            try:
                serve_http_over_tls(tls, target)
            finally:
                tls.close()
        else:
            tls = ctx.wrap_socket(conn, server_side=True)
            try:
                serve_http_over_tls(tls, "127.0.0.1")
            finally:
                tls.close()
    except Exception:
        pass
    finally:
        try:
            conn.close()
        except Exception:
            pass

srv = socket.socket()
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", 0))
port = srv.getsockname()[1]
srv.listen(64)
with open(port_file, "w") as f:
    f.write(str(port) + "\n")

while True:
    c, _ = srv.accept()
    threading.Thread(target=handle, args=(c,), daemon=True).start()
PY
srv_pid=$!; pids+=("$srv_pid")
srv_port="$(cat "$srv_port_fifo")"
[ -n "$srv_port" ] || fail "local HTTPS server failed to bind"

# Poison HOME with .curlrc and .netrc to prove curl ignores both in every invocation.
poison_home="$work/poison home"
mkdir -p "$poison_home"
cat > "$poison_home/.curlrc" <<'RC'
header = "Authorization: Bearer LEAKED_CURLRC_TOKEN"
header = "X-Poison-Curlrc: leaked"
RC
cat > "$poison_home/.netrc" <<'NRC'
default login baduser password LEAKED_NETRC_TOKEN
NRC
chmod 600 "$poison_home/.netrc"

prefix="$work/prefix with space"
kh="$work/kiln-home"
mkdir -p "$kh"

run_upd() {
  HOME="$poison_home" KILN_HOME="$kh" \
    GITHUB_TOKEN="LEAKED_GITHUB_TOKEN" \
    GH_TOKEN="LEAKED_GH_TOKEN" \
    KILN_ADMIN_TOKEN="LEAKED_ADMIN_TOKEN" \
    HTTPS_PROXY="http://127.0.0.1:$srv_port" \
    CURL_CA_BUNDLE="$cert" \
    "$kiln" update "$@"
}

# 1. Failed initial install recovery, relative --prefix, and offline file:/// install with spaces.
init_fail_prefix="$work/init-fail"
mkdir -p "$work/neg-init"
cp "$work/releases/v0.1.0/$asset" "$work/neg-init/$asset"
printf '0000000000000000000000000000000000000000000000000000000000000000  %s\n' "$asset" > "$work/neg-init/SHA256SUMS"
if init_err="$(HOME="$poison_home" KILN_HOME="$kh" "$kiln" update --from "file://$work/neg-init/$asset" --prefix "$init_fail_prefix" 2>&1)"; then
  fail "expected failed initial install"
fi
printf '%s\n' "$init_err" | grep -qF "Nothing was activated in $init_fail_prefix." || fail "missing Nothing was activated message: $init_err"
[ ! -e "$init_fail_prefix/current" ] && [ ! -e "$init_fail_prefix/bin" ] || fail "failed initial install created current or bin"
# Retrying in the same prefix recovers cleanly.
out="$(HOME="$poison_home" KILN_HOME="$kh" "$kiln" update --from "file://$work/releases/v0.1.0/$asset" --prefix "$init_fail_prefix")"
printf '%s\n' "$out" | grep -qF "Installed kiln 0.1.0" || fail "retry after failed initial install failed: $out"
[ "$("$init_fail_prefix/bin/kiln" --version)" = "kiln 0.1.0" ] || fail "recovered initial install version failed"

# Relative --prefix works cleanly and prints absolute PATH hint.
rel_out="$(cd "$work" && HOME="$poison_home" KILN_HOME="$kh" "$kiln" update --from "file://$work/releases/v0.1.0/$asset" --prefix "./rel-prefix")"
printf '%s\n' "$rel_out" | grep -qF "Installed kiln 0.1.0" || fail "relative --prefix install failed: $rel_out"
! printf '%s\n' "$rel_out" | grep -qF "./rel-prefix" || fail "relative --prefix leaked into PATH hint: $rel_out"
[ "$("$work/rel-prefix/bin/kiln" --version)" = "kiln 0.1.0" ] || fail "relative --prefix installed binary failed"

out="$(HOME="$poison_home" KILN_HOME="$kh" "$kiln" update --from "file://$work/releases/space%20dir/$asset" --prefix "$prefix")"
printf '%s\n' "$out" | grep -qF "Installed kiln 0.1.0 and its Cargo wrapper" || fail "unexpected install output: $out"
[ "$(readlink "$prefix/bin/kiln")" = "../current/bin/kiln" ] || fail "bin/kiln symlink wrong"
[ -x "$prefix/bin/cargo" ] && [ ! -L "$prefix/bin/cargo" ] || fail "bin/cargo not executable regular file"
grep -q "# kiln-launcher v1" "$prefix/bin/cargo" || fail "launcher marker missing"
[ "$("$prefix/bin/kiln" --version)" = "kiln 0.1.0" ] || fail "installed kiln --version failed"
ok "failed initial install recovery, relative --prefix, and file:/// install with spaces work"

# 2. Latest API path (resolves once, follows github.com -> objects.githubusercontent.com redirect, upgrades 0.1.0 -> 0.2.0).
: > "$srv_log"
out="$(run_upd --prefix "$prefix")"
printf '%s\n' "$out" | grep -qF "Updated kiln and its Cargo wrapper from 0.1.0 to 0.2.0." || fail "unexpected latest update output: $out"
printf '%s\n' "$out" | grep -qF "To go back, run kiln update --version 0.1.0." || fail "missing rollback hint: $out"
[ "$("$prefix/bin/kiln" --version)" = "kiln 0.2.0" ] || fail "upgraded kiln --version failed"
python3 - "$srv_log" <<'PY'
import json, sys
reqs = [json.loads(line) for line in open(sys.argv[1]) if line.strip()]
latest_calls = [r for r in reqs if r["path"] == "/repos/SolenesInc/kiln/releases/latest"]
assert len(latest_calls) == 1, f"expected latest API resolved once, got {len(latest_calls)}: {reqs}"
hosts = [r["host"] for r in reqs]
assert any("objects.githubusercontent.com" in h for h in hosts), f"expected redirect to objects.githubusercontent.com: {hosts}"
for r in reqs:
    hdrs = r["headers"]
    assert "authorization" not in hdrs, f"unexpected Authorization header leaked: {hdrs}"
    assert "x-poison-curlrc" not in hdrs, f"unexpected .curlrc header leaked: {hdrs}"
PY
ok "latest API resolves once, follows trusted HTTPS redirect, and ignores .curlrc/.netrc"

# 3. Already current.
out="$(run_upd --prefix "$prefix")"
[ "$out" = "Already running kiln 0.2.0." ] || fail "expected already current, got: $out"
ok "already current reports cleanly"

# 4. Explicit version upgrade (0.2.0 -> 0.3.0 via tags/v0.3.0) and offline rollback (0.3.0 -> 0.1.0 with NO proxy/network).
out="$(run_upd --version 0.3.0 --prefix "$prefix")"
printf '%s\n' "$out" | grep -qF "Updated kiln and its Cargo wrapper from 0.2.0 to 0.3.0." || fail "explicit upgrade failed: $out"
[ "$("$prefix/bin/kiln" --version)" = "kiln 0.3.0" ] || fail "0.3.0 version mismatch"

out="$(HOME="$poison_home" KILN_HOME="$kh" "$kiln" update --version 0.1.0 --prefix "$prefix")"
printf '%s\n' "$out" | grep -qF "Rolled back kiln and its Cargo wrapper from 0.3.0 to 0.1.0." || fail "offline rollback failed: $out"
[ "$("$prefix/bin/kiln" --version)" = "kiln 0.1.0" ] || fail "0.1.0 rollback version mismatch"
ok "explicit version upgrade and offline retained rollback work"

# 5. Private HTTPS --from with signed query token (succeeds, and on failure never echoes token).
out="$(HOME="$poison_home" KILN_HOME="$kh" CURL_CA_BUNDLE="$cert" "$kiln" update --from "https://127.0.0.1:$srv_port/direct/v0.2.0/$asset?X-Sig=SECRET_SIGNED_TOKEN_99" --prefix "$prefix")"
printf '%s\n' "$out" | grep -qF "Updated kiln and its Cargo wrapper from 0.1.0 to 0.2.0." || fail "private HTTPS --from failed: $out"

before_h="$(pair_hashes "$prefix")"
if err="$(HOME="$poison_home" KILN_HOME="$kh" CURL_CA_BUNDLE="$cert" "$kiln" update --from "https://127.0.0.1:$srv_port/fail403/$asset?X-Sig=SECRET_SIGNED_TOKEN_99" --prefix "$prefix" 2>&1)"; then
  fail "expected 403 signed URL to fail"
fi
printf '%s\n' "$err" | grep -qF "Kept kiln 0.2.0." || fail "missing kept version on 403: $err"
! printf '%s\n' "$err" | grep -qF "GitHub API" || fail "non-API --from 403 blamed GitHub API: $err"
! printf '%s\n' "$err" | grep -qF "SECRET_SIGNED_TOKEN_99" || fail "signed URL token leaked in error: $err"
[ "$(pair_hashes "$prefix")" = "$before_h" ] || fail "403 mutated active pair"
ok "private HTTPS --from works and never leaks signed query tokens in errors"

# 6. Untrusted CA (missing CURL_CA_BUNDLE) is refused by real TLS verification.
if err="$(HOME="$poison_home" KILN_HOME="$kh" "$kiln" update --from "https://127.0.0.1:$srv_port/direct/v0.3.0/$asset" --prefix "$prefix" 2>&1)"; then
  fail "expected untrusted CA cert to fail"
fi
printf '%s\n' "$err" | grep -qiE "TLS|certificate" || fail "expected TLS error without CA bundle, got: $err"
[ "$(pair_hashes "$prefix")" = "$before_h" ] || fail "TLS failure mutated active pair"
ok "untrusted HTTPS certificate is refused by real TLS verification"

# 7. Unsafe redirects (http downgrade, file://, untrusted host, redirect loop) & draft/prerelease API.
for rmode in http_downgrade file_scheme untrusted_host loop; do
  printf '{"latest": "0.3.0", "redirect_mode": "%s", "api_mode": "ok", "pause_download": false}\n' "$rmode" > "$srv_state"
  if err="$(run_upd --prefix "$prefix" 2>&1)"; then
    fail "expected redirect_mode=$rmode to be refused"
  fi
  printf '%s\n' "$err" | grep -qF "Unsafe redirect" || fail "expected Unsafe redirect for $rmode, got: $err"
  printf '%s\n' "$err" | grep -qF "Kept kiln 0.2.0." || fail "missing kept version for $rmode: $err"
  [ "$(pair_hashes "$prefix")" = "$before_h" ] || fail "redirect_mode=$rmode mutated active pair"
done
for amode in draft prerelease; do
  printf '{"latest": "0.3.0", "redirect_mode": "ok", "api_mode": "%s", "pause_download": false}\n' "$amode" > "$srv_state"
  if err="$(run_upd --prefix "$prefix" 2>&1)"; then
    fail "expected api_mode=$amode to be refused"
  fi
  printf '%s\n' "$err" | grep -qF "Kept kiln 0.2.0." || fail "missing kept version for $amode: $err"
  [ "$(pair_hashes "$prefix")" = "$before_h" ] || fail "api_mode=$amode mutated active pair"
done
for rl_pair in "rate_limit_403:403:" "rate_limit_429:429:--version 0.99.0"; do
  amode="${rl_pair%%:*}"
  rest="${rl_pair#*:}"
  code="${rest%%:*}"
  extra_arg="${rest#*:}"
  printf '{"latest": "0.3.0", "redirect_mode": "ok", "api_mode": "%s", "pause_download": false}\n' "$amode" > "$srv_state"
  if [ -n "$extra_arg" ]; then
    # shellcheck disable=SC2086
    if err="$(run_upd $extra_arg --prefix "$prefix" 2>&1)"; then
      fail "expected api_mode=$amode ($extra_arg) to fail"
    fi
  else
    if err="$(run_upd --prefix "$prefix" 2>&1)"; then
      fail "expected api_mode=$amode to fail"
    fi
  fi
  printf '%s\n' "$err" | grep -qF "HTTP $code" || fail "missing HTTP $code for $amode: $err"
  printf '%s\n' "$err" | grep -qiF "hourly" || fail "missing hourly limit explanation for $amode: $err"
  printf '%s\n' "$err" | grep -qiF "try again later" || fail "missing retry-later hint for $amode: $err"
  printf '%s\n' "$err" | grep -qF -- "--from" || fail "missing --from hint for $amode: $err"
  printf '%s\n' "$err" | grep -qF "Kept kiln 0.2.0." || fail "missing kept version for $amode: $err"
  [ "$(pair_hashes "$prefix")" = "$before_h" ] || fail "api_mode=$amode mutated active pair"
done
printf '{"latest": "0.3.0", "redirect_mode": "ok", "api_mode": "ok", "pause_download": false}\n' > "$srv_state"
ok "unsafe redirects (HTTP, file://, untrusted host, loop), draft/prerelease, and HTTP 403/429 API limits are handled cleanly"

# 8. Negative archive, checksum, platform, and unmanaged-prefix checks preserve exact before/after pair hashes.
mkdir -p "$work/neg"
# 8a. Checksum mismatch
mkdir -p "$work/neg/badsum"
cp "$work/releases/v0.3.0/$asset" "$work/neg/badsum/$asset"
printf '0000000000000000000000000000000000000000000000000000000000000000  %s\n' "$asset" > "$work/neg/badsum/SHA256SUMS"
if err="$(HOME="$poison_home" KILN_HOME="$kh" "$kiln" update --from "file://$work/neg/badsum/$asset" --prefix "$prefix" 2>&1)"; then
  fail "expected checksum mismatch to fail"
fi
[ "$err" = "kiln: Checksum mismatch. Kept kiln 0.2.0." ] || fail "unexpected checksum error: $err"
[ "$(pair_hashes "$prefix")" = "$before_h" ] || fail "badsum mutated active pair"

# 8b. Missing SHA256SUMS
mkdir -p "$work/neg/nosums"
cp "$work/releases/v0.3.0/$asset" "$work/neg/nosums/$asset"
if err="$(HOME="$poison_home" KILN_HOME="$kh" "$kiln" update --from "file://$work/neg/nosums/$asset" --prefix "$prefix" 2>&1)"; then
  fail "expected missing SHA256SUMS to fail"
fi
printf '%s\n' "$err" | grep -qF "Kept kiln 0.2.0." || fail "unexpected nosums error: $err"

# 8c. Wrong platform archive filename
mkdir -p "$work/neg/wrongplat"
cp "$work/releases/v0.3.0/$asset" "$work/neg/wrongplat/$other_asset"
if err="$(HOME="$poison_home" KILN_HOME="$kh" "$kiln" update --from "file://$work/neg/wrongplat/$other_asset" --prefix "$prefix" 2>&1)"; then
  fail "expected wrong platform archive to fail"
fi
printf '%s\n' "$err" | grep -qF "Wrong platform archive" || fail "unexpected wrongplat error: $err"

# 8d. Mutated tarballs that MUST still be refused (links, dirs, duplicates, missing required,
#     bad modes, special bits, AppleDouble, parent-folder conflict, traversal, bad/duplicate manifest).
for mut in symlink hardlink dir duplicate missing_file bad_mode bad_extra_mode special_bits appledouble parent_conflict traversal bad_manifest_os bad_manifest_ver bad_manifest_dup; do
  mdir="$work/neg/mut-$mut"
  mkdir -p "$mdir"
  make_archive "$mdir/$asset" "0.3.0" "$(stub_kiln_script 0.3.0)" "$mut"
  printf '%s  %s\n' "$(sha256_of "$mdir/$asset")" "$asset" > "$mdir/SHA256SUMS"
  if err="$(HOME="$poison_home" KILN_HOME="$kh" "$kiln" update --from "file://$mdir/$asset" --prefix "$prefix" 2>&1)"; then
    fail "expected mutation $mut to fail"
  fi
  printf '%s\n' "$err" | grep -qF "Kept kiln 0.2.0." || fail "mutation $mut missing kept version: $err"
  [ "$(pair_hashes "$prefix")" = "$before_h" ] || fail "mutation $mut mutated active pair"
done

# 8e. Unmanaged ~/.local/kiln-style prefix (bin/ + .commit) is refused without touching any file.
legacy="$work/legacy-local-kiln"
mkdir -p "$legacy/bin"
printf 'abc123\n' > "$legacy/.commit"
printf 'legacy-bin\n' > "$legacy/bin/kiln"
if err="$(HOME="$poison_home" KILN_HOME="$kh" "$kiln" update --from "file://$work/releases/v0.1.0/$asset" --prefix "$legacy" 2>&1)"; then
  fail "expected unmanaged legacy prefix to fail"
fi
printf '%s\n' "$err" | grep -qF ".commit" || fail "expected .commit refusal message, got: $err"
[ "$(cat "$legacy/bin/kiln")" = "legacy-bin" ] || fail "unmanaged prefix was modified"
[ ! -e "$legacy/.kiln-install" ] || fail "unmanaged prefix got marker"
ok "corrupt checksum, missing sums, wrong platform, 14 archive/manifest violations, and unmanaged .commit prefix are refused with unchanged pair hashes"

# 8f. Forward-compatible later release layouts (extra regular files, extra manifest keys, dynamic
#     parent directories, rollback to older layout, return to newer layout, and launcher v2).
fl_prefix="$work/future-layout-prefix"
mkdir -p "$work/fl-old" "$work/fl-extra-file" "$work/fl-extra-manifest" "$work/fl-future" "$work/fl-proj" "$work/fl-real-cargo"
printf 'image = "ubuntu-24.04"\n' > "$work/fl-proj/kiln.toml"
printf '#!/bin/sh\necho REAL\n' > "$work/fl-real-cargo/cargo"
chmod 0755 "$work/fl-real-cargo/cargo"

make_archive "$work/fl-old/$asset" "0.1.0" "$(stub_kiln_script 0.1.0)" "tag_cargo"
printf '%s  %s\n' "$(sha256_of "$work/fl-old/$asset")" "$asset" > "$work/fl-old/SHA256SUMS"
make_archive "$work/fl-extra-file/$asset" "0.2.0" "$(stub_kiln_script 0.2.0)" "extra_file"
printf '%s  %s\n' "$(sha256_of "$work/fl-extra-file/$asset")" "$asset" > "$work/fl-extra-file/SHA256SUMS"
make_archive "$work/fl-extra-manifest/$asset" "0.3.0" "$(stub_kiln_script 0.3.0)" "extra_manifest"
printf '%s  %s\n' "$(sha256_of "$work/fl-extra-manifest/$asset")" "$asset" > "$work/fl-extra-manifest/SHA256SUMS"
make_archive "$work/fl-future/$asset" "0.8.0" "$(stub_kiln_script 0.8.0)" "future_layout"
printf '%s  %s\n' "$(sha256_of "$work/fl-future/$asset")" "$asset" > "$work/fl-future/SHA256SUMS"

# Install older layout 0.1.0
HOME="$poison_home" KILN_HOME="$kh" "$kiln" update --from "file://$work/fl-old/$asset" --prefix "$fl_prefix" >/dev/null
h_old="$(pair_hashes "$fl_prefix")"
[ "$(cd "$work/fl-proj" && PATH="$fl_prefix/bin:$work/fl-real-cargo:/usr/bin:/bin" cargo check)" = "KILN_BIN_VER=0.1.0 WRAPPER_VER=0.1.0 ARGS=cargo check" ] || fail "older layout pair mismatch"

# Individual extra_file and extra_manifest packages are accepted
HOME="$poison_home" KILN_HOME="$kh" "$kiln" update --from "file://$work/fl-extra-file/$asset" --prefix "$fl_prefix" >/dev/null
[ -x "$fl_prefix/current/bin/extra" ] || fail "extra_file was not extracted"
HOME="$poison_home" KILN_HOME="$kh" "$kiln" update --from "file://$work/fl-extra-manifest/$asset" --prefix "$fl_prefix" >/dev/null
[ "$("$fl_prefix/bin/kiln" --version)" = "kiln 0.3.0" ] || fail "extra_manifest version mismatch"

# Upgrade to combined future layout 0.8.0 (extra image/macos-arm64.lock + image/bin/extra-link + extra manifest keys)
out="$(HOME="$poison_home" KILN_HOME="$kh" "$kiln" update --from "file://$work/fl-future/$asset" --prefix "$fl_prefix")"
printf '%s\n' "$out" | grep -qF "Updated kiln and its Cargo wrapper from 0.3.0 to 0.8.0." || fail "future layout upgrade failed: $out"
[ -f "$fl_prefix/current/image/macos-arm64.lock" ] || fail "future layout extra lock file missing"
[ -x "$fl_prefix/current/image/bin/extra-link" ] || fail "future layout extra executable missing"
h_future="$(pair_hashes "$fl_prefix")"
[ "$h_future" != "$h_old" ] || fail "future layout hashes did not change"
[ "$(cd "$work/fl-proj" && PATH="$fl_prefix/bin:$work/fl-real-cargo:/usr/bin:/bin" cargo check)" = "KILN_BIN_VER=0.8.0 WRAPPER_VER=0.8.0 ARGS=cargo check" ] || fail "future layout pair mismatch"

# Offline rollback to older layout 0.1.0
out="$(HOME="$poison_home" KILN_HOME="$kh" "$kiln" update --version 0.1.0 --prefix "$fl_prefix")"
printf '%s\n' "$out" | grep -qF "Rolled back kiln and its Cargo wrapper from 0.8.0 to 0.1.0." || fail "rollback to older layout failed: $out"
[ "$(pair_hashes "$fl_prefix")" = "$h_old" ] || fail "rolled-back older layout hashes mismatch"
[ ! -e "$fl_prefix/current/image/macos-arm64.lock" ] || fail "extra file leaked into rolled-back older layout"
[ "$(cd "$work/fl-proj" && PATH="$fl_prefix/bin:$work/fl-real-cargo:/usr/bin:/bin" cargo check)" = "KILN_BIN_VER=0.1.0 WRAPPER_VER=0.1.0 ARGS=cargo check" ] || fail "rolled-back older layout pair mismatch"

# Offline return to newer layout 0.8.0 (and verify launcher v2 header is accepted)
sed 's/# kiln-launcher v1/# kiln-launcher v2/' "$fl_prefix/bin/cargo" > "$work/cargo-v2"
mv "$work/cargo-v2" "$fl_prefix/bin/cargo"
chmod 0755 "$fl_prefix/bin/cargo"
out="$(HOME="$poison_home" KILN_HOME="$kh" "$kiln" update --version 0.8.0 --prefix "$fl_prefix")"
printf '%s\n' "$out" | grep -qF "Updated kiln and its Cargo wrapper from 0.1.0 to 0.8.0." || fail "return to future layout with launcher v2 failed: $out"
grep -qF "# kiln-launcher v2" "$fl_prefix/bin/cargo" || fail "launcher v2 header was not preserved"
[ "$(pair_hashes "$fl_prefix")" = "$h_future" ] || fail "returned future layout hashes mismatch"
[ -f "$fl_prefix/current/image/macos-arm64.lock" ] && [ -x "$fl_prefix/current/image/bin/extra-link" ] || fail "returned future layout extra files missing"
[ "$(cd "$work/fl-proj" && PATH="$fl_prefix/bin:$work/fl-real-cargo:/usr/bin:/bin" cargo check)" = "KILN_BIN_VER=0.8.0 WRAPPER_VER=0.8.0 ARGS=cargo check" ] || fail "returned future layout pair mismatch"
ok "later release layouts (extra image files, extra manifest keys, launcher v2) upgrade, roll back, and return with matched pairs"

# 9. Direct archive wrapper, stable launcher, spaces, symlinks, changed cwd, argv boundaries,
#    and REAL-SIGNAL mid-launch concurrent swap proving no mixed releases (C14).
mkdir -p "$work/pair-v1" "$work/pair-v2" "$work/real cargo dir" "$work/proj with space/sub" "$work/sym link dir"
make_archive "$work/pair-v1/$asset" "0.4.0" "$(stub_kiln_script 0.4.0)" "tag_cargo"
printf '%s  %s\n' "$(sha256_of "$work/pair-v1/$asset")" "$asset" > "$work/pair-v1/SHA256SUMS"
make_archive "$work/pair-v2/$asset" "0.5.0" "$(stub_kiln_script 0.5.0)" "tag_cargo"
printf '%s  %s\n' "$(sha256_of "$work/pair-v2/$asset")" "$asset" > "$work/pair-v2/SHA256SUMS"

cat > "$work/real cargo dir/cargo" <<'SH'
#!/bin/sh
printf 'REAL_CARGO|argc=%d' "$#"
for a in "$@"; do printf '|<%s>' "$a"; done
printf '\n'
SH
chmod 0755 "$work/real cargo dir/cargo"

pair_prefix="$work/pair prefix"
HOME="$poison_home" KILN_HOME="$kh" "$kiln" update --from "file://$work/pair-v1/$asset" --prefix "$pair_prefix" >/dev/null
ln -s "$pair_prefix/bin/cargo" "$work/sym link dir/cargo"

# 9a. Passthrough (no kiln.toml) with spaces in PATH, symlink invocation, empty arg, spaces in args, -- boundary.
pass_out="$(cd "$work/proj with space/sub" && PATH="$work/sym link dir:$pair_prefix/bin:$work/real cargo dir:/usr/bin:/bin" cargo check "" "two words" -- -n "--flag=a b")"
[ "$pass_out" = "REAL_CARGO|argc=6|<check>|<>|<two words>|<-->|<-n>|<--flag=a b>" ] || fail "passthrough argv mismatch: $pass_out"

# 9b. Direct extracted archive bin/cargo via symlink with spaces in archive dir.
mkdir -p "$work/direct dir" "$work/direct sym"
tar -xzf "$work/pair-v1/$asset" -C "$work/direct dir"
ln -s "$work/direct dir/bin/cargo" "$work/direct sym/cargo"
direct_pass="$(cd "$work/proj with space/sub" && PATH="$work/direct sym:$work/real cargo dir:/usr/bin:/bin" cargo --version "a b")"
[ "$direct_pass" = "REAL_CARGO|argc=2|<--version>|<a b>" ] || fail "direct archive passthrough mismatch: $direct_pass"

# 9c. Project with kiln.toml (changed cwd inside subdir) dispatches to matched pair.
printf 'image = "ubuntu-24.04"\n' > "$work/proj with space/kiln.toml"
matched_v1="$(cd "$work/proj with space/sub" && PATH="$work/sym link dir:$work/real cargo dir:/usr/bin:/bin" cargo build "arg with space")"
[ "$matched_v1" = "KILN_BIN_VER=0.4.0 WRAPPER_VER=0.4.0 ARGS=cargo build arg with space" ] || fail "expected matched 0.4.0 pair, got: $matched_v1"

# 9d. REAL SIGNAL mid-launch swap: pause launcher immediately AFTER readlink(current) returns 0.4.0
#     and BEFORE sourcing 0.4.0/bin/cargo or execing 0.4.0/bin/kiln, swap current to 0.5.0 via real
#     `kiln update`, then release FIFO and assert the paused invocation ran 0.4.0/0.4.0 (NOT mixed!).
swap_ready="$work/swap-ready.fifo"
swap_go="$work/swap-go.fifo"
mkfifo "$swap_ready" "$swap_go"
mkdir -p "$work/shim-readlink"
real_readlink="$(command -v readlink)"
cat > "$work/shim-readlink/readlink" <<SH
#!/bin/sh
target="\$("$real_readlink" "\$@")"
case "\$1" in
  */current)
    printf '%s\n' "\$target" > "$swap_ready"
    cat "$swap_go" >/dev/null
    ;;
esac
printf '%s\n' "\$target"
SH
chmod 0755 "$work/shim-readlink/readlink"

(
  cd "$work/proj with space/sub"
  PATH="$work/shim-readlink:$pair_prefix/bin:$work/real cargo dir:/usr/bin:/bin" \
    cargo check "mid-swap" > "$work/mid-swap.out"
) &
launch_pid=$!
seen_cur="$(cat "$swap_ready")"
[ -n "$seen_cur" ] || fail "did not observe readlink(current)"

# Perform real atomic update to 0.5.0 while launcher is paused between resolution and source/exec!
HOME="$poison_home" KILN_HOME="$kh" "$kiln" update --from "file://$work/pair-v2/$asset" --prefix "$pair_prefix" >/dev/null
[ "$("$pair_prefix/bin/kiln" --version)" = "kiln 0.5.0" ] || fail "swap to 0.5.0 did not activate"

# Release paused launcher and wait for it to finish.
printf 'go\n' > "$swap_go"
wait "$launch_pid"
mid_out="$(cat "$work/mid-swap.out")"
[ "$mid_out" = "KILN_BIN_VER=0.4.0 WRAPPER_VER=0.4.0 ARGS=cargo check mid-swap" ] || fail "concurrent swap mixed releases! got: $mid_out"

# Next invocation immediately runs matched 0.5.0 pair.
after_out="$(cd "$work/proj with space/sub" && PATH="$pair_prefix/bin:$work/real cargo dir:/usr/bin:/bin" cargo check "post-swap")"
[ "$after_out" = "KILN_BIN_VER=0.5.0 WRAPPER_VER=0.5.0 ARGS=cargo check post-swap" ] || fail "post-swap pair mismatch: $after_out"
ok "direct archive, launcher, symlink/space/cwd/argv passthrough, and real-signal mid-launch swap preserve matched pairs"

# 10. Real-signal interruption at all 4 stages (download, staging, between staging & switch, after switch) + concurrent updates (C14).
int_prefix="$work/int-prefix"
HOME="$poison_home" KILN_HOME="$kh" "$kiln" update --from "file://$work/releases/v0.1.0/$asset" --prefix "$int_prefix" >/dev/null
base_h="$(pair_hashes "$int_prefix")"

# 10a. SIGKILL during download (server pauses mid-body and signals dl_started_fifo).
#      Also verify curl's argv NEVER contains the signed URL query parameter!
printf '{"latest": "0.2.0", "redirect_mode": "ok", "api_mode": "ok", "pause_download": true}\n' > "$srv_state"
HOME="$poison_home" KILN_HOME="$kh" CURL_CA_BUNDLE="$cert" \
  "$kiln" update --from "https://127.0.0.1:$srv_port/direct/v0.2.0/$asset?X-Sig=ARGV_SECRET_CHECK_77" --prefix "$int_prefix" \
  >"$work/int-dl.out" 2>"$work/int-dl.err" &
dl_pid=$!
cat "$dl_started_fifo" >/dev/null
# Confirm curl child process actually ran with --config, stall detection (no --max-time), and zero URL / signed query token.
ps_args="$(ps -ww -eo ppid=,args= | awk -v p="$dl_pid" '$1 == p {print}')"
printf '%s\n' "$ps_args" | grep -qF -- "--config" || fail "expected running curl --config child process, got: $ps_args"
printf '%s\n' "$ps_args" | grep -qF -- "--speed-limit" || fail "expected --speed-limit in curl argv, got: $ps_args"
printf '%s\n' "$ps_args" | grep -qF -- "--speed-time" || fail "expected --speed-time in curl argv, got: $ps_args"
if printf '%s\n' "$ps_args" | grep -qF -- "--max-time"; then
  fail "curl argv must not use --max-time: $ps_args"
fi
if printf '%s\n' "$ps_args" | grep -qF "ARGV_SECRET_CHECK_77"; then
  fail "signed URL leaked into child argv: $ps_args"
fi
kill -9 "$dl_pid" 2>/dev/null || true
wait "$dl_pid" 2>/dev/null || true
printf 'done\n' > "$dl_release_fifo"
printf '{"latest": "0.2.0", "redirect_mode": "ok", "api_mode": "ok", "pause_download": false}\n' > "$srv_state"
[ "$(pair_hashes "$int_prefix")" = "$base_h" ] || fail "kill during download changed active pair"
[ "$("$int_prefix/bin/kiln" --version)" = "kiln 0.1.0" ] || fail "kill during download broke 0.1.0"
# Retry succeeds and sweeps abandoned .staging-* dir.
run_upd --prefix "$int_prefix" >/dev/null
[ "$("$int_prefix/bin/kiln" --version)" = "kiln 0.2.0" ] || fail "retry after download kill failed"
[ -z "$(find "$int_prefix" -maxdepth 1 -name '.staging-*')" ] || fail "abandoned .staging-* not swept after download kill"

# 10b. SIGKILL during staging (staged bin/kiln probe signals stage_ready with its PID and blocks).
stage_ready="$work/stage-ready.fifo"
stage_block="$work/stage-block.fifo"
mkfifo "$stage_ready" "$stage_block"
mkdir -p "$work/int-stage"
stage_script="$(printf 'SCRIPT:#!/bin/sh\necho $$ > "%s"\ncat "%s" >/dev/null\necho "kiln 0.6.0"\n' "$stage_ready" "$stage_block")"
make_archive "$work/int-stage/$asset" "0.6.0" "$stage_script"
printf '%s  %s\n' "$(sha256_of "$work/int-stage/$asset")" "$asset" > "$work/int-stage/SHA256SUMS"
before_stage_h="$(pair_hashes "$int_prefix")"

HOME="$poison_home" KILN_HOME="$kh" "$kiln" update --from "file://$work/int-stage/$asset" --prefix "$int_prefix" >/dev/null 2>&1 &
st_pid=$!
probe_pid="$(cat "$stage_ready")"
kill -9 "$st_pid" "$probe_pid" 2>/dev/null || true
wait "$st_pid" 2>/dev/null || true
[ "$(pair_hashes "$int_prefix")" = "$before_stage_h" ] || fail "kill during staging changed active pair"
[ ! -d "$int_prefix/releases/$(sha256_of "$work/int-stage/$asset")" ] || fail "killed staging leaked into releases/"

# 10c. SIGKILL between staging and switch: start updater so it acquires/releases .lock during
#      create_locked_staging_dir and pauses inside its staged probe; driver then acquires .lock,
#      releases the probe so staging completes and updater blocks on .lock right before activation,
#      and sends SIGKILL while .lock is held!
pre_ready="$work/pre-switch.fifo"
pre_go="$work/pre-go.fifo"
mkfifo "$pre_ready" "$pre_go"
mkdir -p "$work/int-preswitch"
pre_script="$(printf 'SCRIPT:#!/bin/sh\necho $$ > "%s"\ncat "%s" >/dev/null\necho "kiln 0.7.0"\n' "$pre_ready" "$pre_go")"
make_archive "$work/int-preswitch/$asset" "0.7.0" "$pre_script"
printf '%s  %s\n' "$(sha256_of "$work/int-preswitch/$asset")" "$asset" > "$work/int-preswitch/SHA256SUMS"

HOME="$poison_home" KILN_HOME="$kh" "$kiln" update --from "file://$work/int-preswitch/$asset" --prefix "$int_prefix" >/dev/null 2>&1 &
ps_pid=$!
pre_probe_pid="$(cat "$pre_ready")"

lock_ready="$work/lock-ready.fifo"
lock_release="$work/lock-release.fifo"
mkfifo "$lock_ready" "$lock_release"
python3 - "$int_prefix/.lock" "$lock_ready" "$lock_release" <<'PY' &
import fcntl, sys
fd = open(sys.argv[1], "a+")
fcntl.flock(fd, fcntl.LOCK_EX)
with open(sys.argv[2], "w") as f: f.write("locked\n")
with open(sys.argv[3], "r") as f: f.read()
fcntl.flock(fd, fcntl.LOCK_UN)
fd.close()
PY
locker_pid=$!
cat "$lock_ready" >/dev/null

# Release staged probe so staging finishes and updater blocks on .lock right before activation.
printf 'go\n' > "$pre_go"
while kill -0 "$pre_probe_pid" 2>/dev/null; do :; done
kill -9 "$ps_pid" 2>/dev/null || true
wait "$ps_pid" 2>/dev/null || true
printf 'unlock\n' > "$lock_release"
wait "$locker_pid"
[ "$(pair_hashes "$int_prefix")" = "$before_stage_h" ] || fail "kill between staging and switch changed active pair"

# 10d. Real-signal SIGKILL immediately after the `current` symlink switch (using OS directory watch:
#      inotify on Linux, kqueue EVFILT_VNODE on macOS — zero sleeps!).
want_v3_target="releases/$(sha256_of "$work/releases/v0.3.0/$asset")"
python3 - "$int_prefix" "$want_v3_target" "$poison_home" "$kh" "$kiln" "file://$work/releases/v0.3.0/$asset" <<'PY'
import ctypes, os, platform, select, signal, subprocess, sys

prefix, want_target, p_home, kh, kiln_bin, from_url = sys.argv[1:7]
env = dict(os.environ, HOME=p_home, KILN_HOME=kh)

if platform.system() == "Linux":
    libc = ctypes.CDLL("libc.so.6", use_errno=True)
    ifd = libc.inotify_init1(0)
    assert ifd >= 0
    IN_MOVED_TO = 0x00000080
    wd = libc.inotify_add_watch(ifd, prefix.encode(), IN_MOVED_TO)
    assert wd >= 0
    proc = subprocess.Popen([kiln_bin, "update", "--from", from_url, "--prefix", prefix], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        while True:
            r, _, _ = select.select([ifd], [], [], 10.0)
            assert r, "timed out waiting for inotify rename event on current"
            os.read(ifd, 4096)
            try:
                if os.readlink(os.path.join(prefix, "current")) == want_target:
                    os.kill(proc.pid, signal.SIGKILL)
                    break
            except OSError:
                pass
    finally:
        proc.wait()
        os.close(ifd)
else:
    dfd = os.open(prefix, os.O_RDONLY)
    kq = select.kqueue()
    ev = select.kevent(dfd, filter=select.KQ_FILTER_VNODE, flags=select.KQ_EV_ADD | select.KQ_EV_CLEAR, fflags=select.KQ_NOTE_WRITE | select.KQ_NOTE_RENAME)
    kq.control([ev], 0, 0)
    proc = subprocess.Popen([kiln_bin, "update", "--from", from_url, "--prefix", prefix], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        while True:
            events = kq.control(None, 1, 10.0)
            assert events, "timed out waiting for kqueue vnode event on current"
            try:
                if os.readlink(os.path.join(prefix, "current")) == want_target:
                    os.kill(proc.pid, signal.SIGKILL)
                    break
            except OSError:
                pass
    finally:
        proc.wait()
        kq.close()
        os.close(dfd)
PY
[ "$(readlink "$int_prefix/current")" = "$want_v3_target" ] || fail "post-switch current target wrong"
[ "$("$int_prefix/bin/kiln" --version)" = "kiln 0.3.0" ] || fail "post-switch active pair broken"
# Next update cleans up any scratch left by post-switch kill and converges to already current.
out="$(HOME="$poison_home" KILN_HOME="$kh" "$kiln" update --version 0.3.0 --prefix "$int_prefix")"
[ "$out" = "Already running kiln 0.3.0." ] || fail "post-switch retry unexpected: $out"
[ -z "$(find "$int_prefix" -maxdepth 1 -name '.staging-*')" ] || fail "post-switch scratch not swept"

# 10e. Two concurrent updates at once: both end with a valid matched pair, and a slower automatic
#      `Latest` (0.2.0) NEVER downgrades a concurrent 0.3.0 activation!
conc_prefix="$work/conc-prefix"
HOME="$poison_home" KILN_HOME="$kh" "$kiln" update --from "file://$work/releases/v0.1.0/$asset" --prefix "$conc_prefix" >/dev/null

# Start an automatic Latest (0.2.0) paused mid-download while 0.3.0 activates; then release 0.2.0
# and prove 0.2.0 refuses to downgrade 0.3.0!
printf '{"latest": "0.2.0", "redirect_mode": "ok", "api_mode": "ok", "pause_download": true}\n' > "$srv_state"
run_upd --prefix "$conc_prefix" >"$work/conc-auto.out" 2>"$work/conc-auto.err" &
auto_pid=$!
cat "$dl_started_fifo" >/dev/null
HOME="$poison_home" KILN_HOME="$kh" "$kiln" update --from "file://$work/releases/v0.3.0/$asset" --prefix "$conc_prefix" >/dev/null
printf 'go\n' > "$dl_release_fifo"
wait "$auto_pid"
printf '{"latest": "0.3.0", "redirect_mode": "ok", "api_mode": "ok", "pause_download": false}\n' > "$srv_state"
grep -qF "Already running kiln 0.3.0 (newer than latest 0.2.0)" "$work/conc-auto.out" || fail "older automatic update did not report KeptNewer: $(cat "$work/conc-auto.out")"
[ "$("$conc_prefix/bin/kiln" --version)" = "kiln 0.3.0" ] || fail "older automatic update downgraded 0.3.0!"

# Two parallel updates racing on the same prefix simultaneously.
HOME="$poison_home" KILN_HOME="$kh" "$kiln" update --from "file://$work/pair-v1/$asset" --prefix "$conc_prefix" >"$work/race1.out" 2>"$work/race1.err" &
r1=$!
HOME="$poison_home" KILN_HOME="$kh" "$kiln" update --from "file://$work/pair-v2/$asset" --prefix "$conc_prefix" >"$work/race2.out" 2>"$work/race2.err" &
r2=$!
wait "$r1"
wait "$r2"
race_out="$(cd "$work/proj with space/sub" && PATH="$conc_prefix/bin:$work/real cargo dir:/usr/bin:/bin" cargo check "race")"
case "$race_out" in
  "KILN_BIN_VER=0.4.0 WRAPPER_VER=0.4.0 ARGS=cargo check race"|"KILN_BIN_VER=0.5.0 WRAPPER_VER=0.5.0 ARGS=cargo check race") ;;
  *) fail "concurrent updates produced unmatched pair: $race_out" ;;
esac
ok "SIGKILL at all 4 stages, post-switch cleanup, no-downgrade race, and parallel updates preserve matched pairs"

# 10f. Slow-but-moving download finishes while a stalled download aborts with a clear message (run in parallel).
mkdir -p "$work/releases/v0.9.0"
make_archive "$work/releases/v0.9.0/$asset" "0.9.0" "$(stub_kiln_script 0.9.0)" "slow_payload"
printf '%s  %s\n' "$(sha256_of "$work/releases/v0.9.0/$asset")" "$asset" > "$work/releases/v0.9.0/SHA256SUMS"

slow_prefix="$work/slow-prefix"
stall_prefix="$work/stall-prefix"
HOME="$poison_home" KILN_HOME="$kh" "$kiln" update --from "file://$work/releases/v0.1.0/$asset" --prefix "$slow_prefix" >/dev/null
HOME="$poison_home" KILN_HOME="$kh" "$kiln" update --from "file://$work/releases/v0.1.0/$asset" --prefix "$stall_prefix" >/dev/null
stall_before_h="$(pair_hashes "$stall_prefix")"

HOME="$poison_home" KILN_HOME="$kh" CURL_CA_BUNDLE="$cert" \
  "$kiln" update --from "https://127.0.0.1:$srv_port/slow/v0.9.0/$asset" --prefix "$slow_prefix" \
  >"$work/slow.out" 2>"$work/slow.err" &
slow_pid=$!

HOME="$poison_home" KILN_HOME="$kh" CURL_CA_BUNDLE="$cert" \
  "$kiln" update --from "https://127.0.0.1:$srv_port/stall/v0.9.0/$asset" --prefix "$stall_prefix" \
  >"$work/stall.out" 2>"$work/stall.err" &
stall_pid=$!

wait "$slow_pid" || fail "slow-but-moving download failed: $(cat "$work/slow.out" "$work/slow.err")"
if wait "$stall_pid"; then
  fail "expected stalled download to fail, stdout=$(cat "$work/stall.out")"
fi
grep -qF "Updated kiln and its Cargo wrapper from 0.1.0 to 0.9.0." "$work/slow.out" || fail "unexpected slow download output: $(cat "$work/slow.out")"
[ "$("$slow_prefix/bin/kiln" --version)" = "kiln 0.9.0" ] || fail "slow download installed version mismatch"
[ -f "$slow_prefix/current/share/slow-payload.bin" ] || fail "slow download extra payload missing"
stall_err="$(cat "$work/stall.err" "$work/stall.out")"
printf '%s\n' "$stall_err" | grep -qiF "stalled" || fail "stalled download missing clear stall message: $stall_err"
printf '%s\n' "$stall_err" | grep -qF "Kept kiln 0.1.0." || fail "stalled download missing kept version: $stall_err"
[ "$(pair_hashes "$stall_prefix")" = "$stall_before_h" ] || fail "stalled download mutated active pair"
ok "slow-but-moving download finishes past stall window while stalled download aborts cleanly"

# 11. Platform-specific runtime floor & macOS quarantine behavior.
if [ "$os_name" = "macos" ]; then
  qdir="$work/quarantine-test"
  mkdir -p "$qdir"
  cp "$work/releases/v0.2.0/$asset" "$qdir/$asset"
  cp "$work/releases/v0.2.0/SHA256SUMS" "$qdir/SHA256SUMS"
  xattr -w com.apple.quarantine "0081;67730000;Safari;" "$qdir/$asset"
  q_prefix="$work/q-prefix"
  out="$(HOME="$poison_home" KILN_HOME="$kh" "$kiln" update --from "file://$qdir/$asset" --prefix "$q_prefix")"
  printf '%s\n' "$out" | grep -qF "Installed kiln 0.2.0" || fail "quarantined archive install failed: $out"
  [ "$("$q_prefix/bin/kiln" --version)" = "kiln 0.2.0" ] || fail "quarantined-installed binary failed to run"
  ok "macOS install over browser-quarantined .tar.gz succeeds cleanly without propagating quarantine"
else
  # On Linux, verify failing glibc-floor binary is rejected cleanly before switching and keeps active release.
  gdir="$work/glibc-floor"
  mkdir -p "$gdir"
  make_archive "$gdir/$asset" "0.9.0" 'SCRIPT:#!/bin/sh
printf "%s\n" "/lib/x86_64-linux-gnu/libm.so.6: version GLIBC_2.38 not found (required by bin/kiln)" >&2
exit 1
'
  printf '%s  %s\n' "$(sha256_of "$gdir/$asset")" "$asset" > "$gdir/SHA256SUMS"
  before_g="$(pair_hashes "$prefix")"
  if err="$(HOME="$poison_home" KILN_HOME="$kh" "$kiln" update --from "file://$gdir/$asset" --prefix "$prefix" 2>&1)"; then
    fail "expected glibc-floor failure"
  fi
  printf '%s\n' "$err" | grep -qF "glibc 2.38" || fail "missing glibc 2.38 explanation: $err"
  printf '%s\n' "$err" | grep -qF "Kept kiln 0.2.0." || fail "missing kept version on glibc error: $err"
  [ "$(pair_hashes "$prefix")" = "$before_g" ] || fail "glibc failure mutated active pair"
  ok "Linux pre-activation probe rejects glibc < 2.38 failure and keeps active release"
fi

# 12. Removal without deleting KILN_HOME keys.
printf 'keep-this-key\n' > "$kh/key"
rm -rf "$prefix"
[ "$(cat "$kh/key")" = "keep-this-key" ] || fail "KILN_HOME key was lost"
ok "removing install prefix leaves KILN_HOME keys untouched"

# 13. install.sh, read from a pipe as `curl | sh` does. The stub marks that it ran and hands `update` to the real kiln.
idir="$work/install"
mkdir -p "$idir/home" "$idir/tmp"
make_archive "$idir/$asset" "0.2.0" "SCRIPT:#!/bin/sh
[ \"\$1\" != update ] || { : > '$idir/ran'; exec '$kiln' \"\$@\"; }
echo 'kiln 0.2.0'
"
printf '%s  %s\n' "$(sha256_of "$idir/$asset")" "$asset" > "$idir/SHA256SUMS"
run_installer() { env -i HOME="$idir/home" TMPDIR="$idir/tmp" PATH="$PATH" KILN_DOWNLOAD_URL="file://$idir" sh 2>&1; }

head -c "$(($(wc -c < "$repo/install.sh") - 6))" "$repo/install.sh" | run_installer > "$idir/out" || true
[ ! -s "$idir/out" ] && [ ! -e "$idir/home/.local" ] || fail "a cut off install.sh did something: $(cat "$idir/out")"
ok "install.sh that breaks off during the download runs nothing"

cp "$idir/$asset" "$idir/good"
printf 'x' >> "$idir/$asset"
if out="$(run_installer < "$repo/install.sh")"; then fail "install.sh accepted a changed archive: $out"; fi
printf '%s\n' "$out" | grep -qF "does not match its checksum" || fail "install.sh does not explain the changed archive: $out"
[ ! -e "$idir/ran" ] && [ ! -e "$idir/home/.local" ] || fail "install.sh ran or installed a changed archive"
ok "install.sh refuses a changed archive before running anything from it"

mv "$idir/good" "$idir/$asset"
out="$(run_installer < "$repo/install.sh")" || fail "install.sh failed: $out"
[ "$("$idir/home/.local/share/kiln/bin/kiln" --version)" = "kiln 0.2.0" ] || fail "install.sh installed the wrong kiln: $out"
[ -z "$(ls -A "$idir/tmp")" ] || fail "install.sh left files behind: $(ls -A "$idir/tmp")"
ok "install.sh installs the release for this platform and cleans up"

printf 'update-contract (%s/%s): %d checks passed\n' "$os_name" "$arch_name" "$pass"
