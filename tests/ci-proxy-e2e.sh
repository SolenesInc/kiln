#!/usr/bin/env bash
# End-to-end checks for the `reader` role, `POST /v1/find`, `kiln ci-proxy`, and client CI pickup
# (C57, C58, C59, C60). Runs standalone or from tests/end-to-end.sh.
# Usage: tests/ci-proxy-e2e.sh <kiln> <images folder>
set -euo pipefail
kiln="$(realpath "$1")"; images="$(realpath "$2")"; here="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d "${KILN_TEST_TMP:-${TMPDIR:-/tmp}}/kiln-ci-proxy-e2e.XXXXXX")"
pids=()
cleanup() {
  status=$?
  for p in "${pids[@]}"; do kill "$p" 2>/dev/null || true; done
  if [ $status = 0 ]; then rm -rf "$T"; else echo "FAILED. The logs are in $T" >&2; tail -n 20 "$T"/*.log >&2 || true; fi
}
trap cleanup EXIT

python="$(python3 -c 'import sys; print(sys.executable)')"
free_port() { "$python" -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }
until_true() { for _ in $(seq 1 200); do "$@" >/dev/null 2>&1 && return 0; sleep 0.1; done; echo "never came true: $*" >&2; return 1; }
ok() { echo "ok  $*"; }

server_port="$(free_port)"
server_spy_port="$(free_port)"
worker_port="$(free_port)"
worker_spy_port="$(free_port)"
oidc_port="$(free_port)"
proxy_port="$(free_port)"
nonsense_port="$(free_port)"
slow_port="$(free_port)"
stopped_port="$(free_port)"

admin="$(head -c 32 /dev/urandom | sha256sum | cut -d' ' -f1)"
image_id="$(cd "$here/image" && LC_ALL=C && sha256sum build.sh ubuntu-24.04.lock bin/* | sha256sum | cut -c1-16)"
if [ -d "$images/ubuntu-24.04-$image_id" ]; then image="$images/ubuntu-24.04-$image_id"; else image="$(echo "$images"/ubuntu-*)"; fi
rust="$(echo "$image"/opt/rust-*)"

mkdir -p "$T/bin" "$T/data" "$T/worker/images" "$T/ci-proxy-empty" "$T/home"
ln -s "$kiln" "$T/bin/kiln"
cp "$here/bin/cargo" "$T/bin/cargo"
ln -s "$image" "$T/worker/images/"
plain_path="$rust/bin:/usr/bin:/bin"
export CARGO_HOME="$T/cargo" CARGO_TERM_COLOR=never HOME="$T/home"
unset RUSTFLAGS KILN_HOME KILN_CI_PROXY KILN

# Small Rust project with a binary and a library.
P="$T/project"; mkdir -p "$P/src"; cd "$P"; git init -q .
printf 'image = "ubuntu-24.04"\n' >kiln.toml
printf '/target/\n' >.gitignore
printf '[package]\nname = "demo"\nversion = "0.1.0"\nedition = "2021"\n' >Cargo.toml
printf 'fn main() { println!("ci-proxy-v1"); }\n' >src/main.rs

# 1. Start server (relay off for isolated loopback test), client, reader, and worker.
KILN_SERVER="http://127.0.0.1:$server_port"
KILN_ADMIN_TOKEN="$admin" "$kiln" server --local yes --relay off --port "$server_port" --folder "$T/data" 2>>"$T/server.log" &
server_pid=$!; pids+=("$server_pid")
until_true curl -sf "$KILN_SERVER/"

CLIENT_CODE="$(KILN_HOME="$T/client" "$kiln" join client "$KILN_SERVER" --name dev-box | sed -n 's/.*kiln approve //p' | tail -n 1)"
KILN_SERVER="$KILN_SERVER" KILN_ADMIN_TOKEN="$admin" "$kiln" approve "$CLIENT_CODE" >/dev/null
CLIENT_KEY="$(cat "$T/client/key")"

READER_CODE="$(KILN_HOME="$T/reader" "$kiln" join reader "$KILN_SERVER" --name ci-door | sed -n 's/.*kiln approve //p' | tail -n 1)"
KILN_SERVER="$KILN_SERVER" KILN_ADMIN_TOKEN="$admin" "$kiln" approve "$READER_CODE" >/dev/null
READER_KEY="$(cat "$T/reader/key")"

KILN_HOME="$T/worker" "$kiln" worker join "$KILN_SERVER" --name box --listen "127.0.0.1:$worker_port" --jobs 4 --places 2 --least-cores 0 2>>"$T/worker.log" &
worker_pid=$!; pids+=("$worker_pid")
until_true bash -c "sed -n 's/.*kiln approve //p' '$T/worker.log' | grep -q ."
WORKER_CODE="$(sed -n 's/.*kiln approve //p' "$T/worker.log" | tail -n 1)"
KILN_SERVER="$KILN_SERVER" KILN_ADMIN_TOKEN="$admin" "$kiln" approve "$WORKER_CODE" >/dev/null
until_true grep -q "connected to server" "$T/worker.log"
WORKER_KEY="$(cat "$T/worker/key")"

# 2. Build three cached results on worker `box`:
#    - Linux binary result A ("ci-proxy-v1")
#    - Linux binary result B ("ci-proxy-v2", distinct piece hashes)
#    - Mac cross-build binary result M (has link kit) AND Mac check result MC (programs=[] with target=aarch64-apple-darwin)
KILN=remote KILN_HOME="$T/client" PATH="$T/bin:$plain_path" cargo build >"$T/out" 2>&1
grep -qF "Kiln Building on box" "$T/out"
KEY_A="$(KILN_CARGO="$rust/bin/cargo" PATH="$plain_path" "$kiln" debug-key build)"
SHA_A="$(sha256sum target/debug/demo | awk '{print $1}')"

# Mac cross-build (fake mac cargo host + fake cc) to populate Mac kit + Mac check results on the worker.
mkdir -p "$T/mac-bin"
cat >"$T/mac-bin/cargo" <<E
#!/bin/sh
if [ "\$1" = "-vV" ]; then "$rust/bin/cargo" -vV | sed 's/^host: .*/host: aarch64-apple-darwin/'; exit 0; fi
exec env PATH="$plain_path" "$rust/bin/cargo" "\$@"
E
cat >"$T/mac-bin/cc" <<E
#!/bin/sh
out=""
while [ \$# -gt 0 ]; do
  if [ "\$1" = "-o" ]; then out="\$2"; shift 2; continue; fi
  shift
done
printf '#!/bin/sh\necho fake-mac\n' >"\$out"
chmod +x "\$out"
E
chmod +x "$T/mac-bin/cargo" "$T/mac-bin/cc"
KILN=remote KILN_HOME="$T/client" PATH="$T/bin:$T/mac-bin:$plain_path" cargo build >"$T/out" 2>&1
grep -qF "Kiln Building on box" "$T/out"
KEY_MAC_BIN="$(KILN_CARGO="$T/mac-bin/cargo" PATH="$T/mac-bin:$plain_path" "$kiln" debug-key build)"

KILN=remote KILN_HOME="$T/client" PATH="$T/bin:$T/mac-bin:$plain_path" cargo check >"$T/out" 2>&1
grep -qF "Kiln Building on box" "$T/out"
KEY_MAC_CHK="$(KILN_CARGO="$T/mac-bin/cargo" PATH="$T/mac-bin:$plain_path" "$kiln" debug-key check)"

# Result B: edit source to produce a second Linux binary with distinct piece hashes, then restore v1.
sed -i 's/ci-proxy-v1/ci-proxy-v2/' src/main.rs
KILN=remote KILN_HOME="$T/client" PATH="$T/bin:$plain_path" cargo build >"$T/out" 2>&1
grep -qF "Kiln Building on box" "$T/out"
KEY_B="$(KILN_CARGO="$rust/bin/cargo" PATH="$plain_path" "$kiln" debug-key build)"
sed -i 's/ci-proxy-v2/ci-proxy-v1/' src/main.rs

# 3. Start counting HTTP spies in front of server and worker, plus a real RS256 mock GitHub OIDC issuer.
"$python" - "$server_spy_port" "$server_port" "$T/server-spy.log" <<'PY' 2>>"$T/server-spy.err" &
import http.server, sys, urllib.request, urllib.error

listen_port = int(sys.argv[1])
target_port = int(sys.argv[2])
log_path = sys.argv[3]

class Spy(http.server.BaseHTTPRequestHandler):
    def _proxy(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length) if length > 0 else None
        with open(log_path, "a") as lf:
            lf.write(f"{self.command} {self.path}\n")
        url = f"http://127.0.0.1:{target_port}{self.path}"
        headers = {k: v for k, v in self.headers.items() if k.lower() not in ("host", "content-length")}
        req = urllib.request.Request(url, data=body, headers=headers, method=self.command)
        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                data = resp.read()
                self.send_response(resp.status)
                for k, v in resp.getheaders():
                    if k.lower() not in ("transfer-encoding", "connection", "content-length"):
                        self.send_header(k, v)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)
        except urllib.error.HTTPError as e:
            data = e.read()
            self.send_response(e.code)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
    do_GET = _proxy
    do_POST = _proxy
    do_DELETE = _proxy
    def log_message(self, *args): pass

http.server.ThreadingHTTPServer(("127.0.0.1", listen_port), Spy).serve_forever()
PY
server_spy_pid=$!; pids+=("$server_spy_pid")

"$python" - "$worker_spy_port" "$worker_port" "$T/worker-spy.log" <<'PY' 2>>"$T/worker-spy.err" &
import http.server, sys, urllib.request, urllib.error

listen_port = int(sys.argv[1])
target_port = int(sys.argv[2])
log_path = sys.argv[3]

class Spy(http.server.BaseHTTPRequestHandler):
    def _proxy(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length) if length > 0 else None
        with open(log_path, "a") as lf:
            lf.write(f"{self.command} {self.path}\n")
        url = f"http://127.0.0.1:{target_port}{self.path}"
        headers = {k: v for k, v in self.headers.items() if k.lower() not in ("host", "content-length")}
        req = urllib.request.Request(url, data=body, headers=headers, method=self.command)
        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                data = resp.read()
                self.send_response(resp.status)
                for k, v in resp.getheaders():
                    if k.lower() not in ("transfer-encoding", "connection", "content-length"):
                        self.send_header(k, v)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)
        except urllib.error.HTTPError as e:
            data = e.read()
            self.send_response(e.code)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
    do_GET = _proxy
    do_POST = _proxy
    do_DELETE = _proxy
    def log_message(self, *args): pass

http.server.ThreadingHTTPServer(("127.0.0.1", listen_port), Spy).serve_forever()
PY
worker_spy_pid=$!; pids+=("$worker_spy_pid")

# Real 2048-bit RSA keypair generated with openssl for the mock GitHub OIDC issuer.
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$T/oidc.pem" 2>/dev/null
"$python" - "$oidc_port" "$T/oidc.pem" <<'PY' 2>>"$T/oidc.log" &
import base64, http.server, json, subprocess, sys, time, urllib.parse

port = int(sys.argv[1])
key_pem = sys.argv[2]

def b64u(b: bytes) -> str:
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()

mod_hex = subprocess.check_output(["openssl", "rsa", "-in", key_pem, "-modulus", "-noout"], text=True).strip().split("=")[1]
n_bytes = bytes.fromhex(mod_hex)
e_bytes = (65537).to_bytes(3, "big")
JWKS_BYTES = json.dumps({
    "keys": [{
        "kty": "RSA",
        "use": "sig",
        "alg": "RS256",
        "kid": "e2e-kid-1",
        "n": b64u(n_bytes),
        "e": b64u(e_bytes),
    }]
}, separators=(",", ":")).encode()

def sign_rs256(aud: str, repo_id: str = "999000111") -> str:
    now = int(time.time())
    hdr = {"alg": "RS256", "typ": "JWT", "kid": "e2e-kid-1"}
    claims = {
        "iss": "https://token.actions.githubusercontent.com",
        "aud": aud,
        "exp": now + 300,
        "iat": now,
        "nbf": now,
        "repository_id": repo_id,
    }
    si = f"{b64u(json.dumps(hdr, separators=(',',':')).encode())}.{b64u(json.dumps(claims, separators=(',',':')).encode())}"
    sig = subprocess.check_output(["openssl", "dgst", "-sha256", "-sign", key_pem], input=si.encode())
    return f"{si}.{b64u(sig)}"

class Oidc(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        if parsed.path == "/.well-known/jwks":
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(JWKS_BYTES)))
            self.end_headers()
            self.wfile.write(JWKS_BYTES)
            return
        if parsed.path == "/token":
            if self.headers.get("Authorization") != "Bearer mock-oidc-secret":
                self.send_response(403)
                self.end_headers()
                return
            qs = urllib.parse.parse_qs(parsed.query)
            aud = qs.get("audience", [""])[0]
            repo = qs.get("repo", ["999000111"])[0]
            body = json.dumps({"value": sign_rs256(aud, repo)}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        self.send_response(404)
        self.end_headers()
    def log_message(self, *args): pass

http.server.ThreadingHTTPServer(("127.0.0.1", port), Oidc).serve_forever()
PY
oidc_pid=$!; pids+=("$oidc_pid")
until_true curl -sf "http://127.0.0.1:$oidc_port/.well-known/jwks"

# 4. Start `kiln ci-proxy` pointed at the counting spies (empty HOME/KILN_HOME to verify zero disk writes).
PROXY_URL="http://127.0.0.1:$proxy_port"
HOME="$T/ci-proxy-empty" KILN_HOME="$T/ci-proxy-empty" KILN_READER_KEY="$READER_KEY" "$kiln" ci-proxy \
  --listen "127.0.0.1:$proxy_port" \
  --server "http://127.0.0.1:$server_spy_port" \
  --audience "$PROXY_URL" \
  --github-repo-id 999000111 \
  --jwks-url "http://127.0.0.1:$oidc_port/.well-known/jwks" \
  --worker-url "box=http://127.0.0.1:$worker_spy_port" \
  2>>"$T/ci-proxy.log" &
proxy_pid=$!; pids+=("$proxy_pid")
until_true curl -sf "$PROXY_URL/"

# 5. C57, C58, and C59 verification via Python against the live ci-proxy, server, and worker.
: >"$T/server-spy.log"
: >"$T/worker-spy.log"
"$python" - "$PROXY_URL" "$KILN_SERVER" "$T/oidc.pem" "$T/server-spy.log" "$T/worker-spy.log" \
  "$T/data/kiln.sqlite" "$T/worker.log" "$KEY_A" "$KEY_B" "$KEY_MAC_BIN" "$KEY_MAC_CHK" \
  "$READER_KEY" "$CLIENT_KEY" "$WORKER_KEY" "$admin" <<'PY'
import base64, hashlib, hmac, json, sqlite3, subprocess, sys, time, urllib.error, urllib.request

(proxy_url, server_url, key_pem, server_spy, worker_spy,
 db_path, worker_log, key_a, key_b, key_mac_bin, key_mac_chk,
 reader_key, client_key, worker_key, admin_key) = sys.argv[1:]

def b64u(b: bytes) -> str:
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()

def sign_rs256(hdr, claims):
    si = f"{b64u(json.dumps(hdr, separators=(',',':')).encode())}.{b64u(json.dumps(claims, separators=(',',':')).encode())}"
    sig = subprocess.check_output(["openssl", "dgst", "-sha256", "-sign", key_pem], input=si.encode())
    return f"{si}.{b64u(sig)}"

def http_req(method, url, token=None, body=None):
    headers = {}
    if token is not None:
        headers["Authorization"] = f"Bearer {token}"
    data = None
    if body is not None:
        if isinstance(body, (dict, list)):
            data = json.dumps(body).encode()
            headers["Content-Type"] = "application/json"
        elif isinstance(body, str):
            data = body.encode()
        else:
            data = body
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=15) as r:
            return r.status, r.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()

def spy_count(path):
    try:
        return sum(1 for _ in open(path))
    except FileNotFoundError:
        return 0

now = int(time.time())
base_hdr = {"alg": "RS256", "typ": "JWT", "kid": "e2e-kid-1"}
good_claims = {
    "iss": "https://token.actions.githubusercontent.com",
    "aud": proxy_url,
    "exp": now + 300,
    "iat": now,
    "nbf": now,
    "repository_id": "999000111",
}
tok_good = sign_rs256(base_hdr, good_claims)

# --- C57: every bad token case refused BEFORE server or worker is called ---
parts = tok_good.split(".")
raw_sig = bytearray(base64.urlsafe_b64decode(parts[2] + "=="))
raw_sig[-1] ^= 0x01
tok_bad_sig = f"{parts[0]}.{parts[1]}.{b64u(bytes(raw_sig))}"

hs_si = f"{b64u(json.dumps({'alg':'HS256','typ':'JWT','kid':'e2e-kid-1'}, separators=(',',':')).encode())}.{parts[1]}"
tok_hs256 = f"{hs_si}.{b64u(hmac.new(b'0'*32, hs_si.encode(), hashlib.sha256).digest())}"
tok_none = f"{b64u(json.dumps({'alg':'none','typ':'JWT','kid':'e2e-kid-1'}, separators=(',',':')).encode())}.{parts[1]}.AAAA"
tok_bad_iss = sign_rs256(base_hdr, {**good_claims, "iss": "https://evil.example.com"})
tok_bad_aud = sign_rs256(base_hdr, {**good_claims, "aud": "https://wrong-aud.example.com"})
tok_expired = sign_rs256(base_hdr, {**good_claims, "exp": now - 60, "iat": now - 360, "nbf": now - 360})
tok_bad_repo = sign_rs256(base_hdr, {**good_claims, "repository_id": "444555666"})

req_a = {"image": "ubuntu-24.04", "key": key_a, "target": "x86_64-unknown-linux-gnu"}
c57_cases = [
    ("no_token", None, 401),
    ("wrong_signature", tok_bad_sig, 401),
    ("alg_hs256", tok_hs256, 401),
    ("alg_none", tok_none, 401),
    ("wrong_issuer", tok_bad_iss, 401),
    ("wrong_audience", tok_bad_aud, 401),
    ("expired_token", tok_expired, 401),
    ("disallowed_repo", tok_bad_repo, 403),
]
for label, tok, want_status in c57_cases:
    st, body = http_req("POST", f"{proxy_url}/v1/ci/result", tok, req_a)
    assert st == want_status, f"C57 {label}: expected {want_status}, got {st} ({body!r})"
    assert spy_count(server_spy) == 0, f"C57 {label}: server was called!"
    assert spy_count(worker_spy) == 0, f"C57 {label}: worker was called!"

# Body size cap (>16 KiB) refused with 413 before server/worker.
st, _ = http_req("POST", f"{proxy_url}/v1/ci/result", tok_good, b"x" * 20_000)
assert st == 413, f"expected 413 on oversized body, got {st}"
assert spy_count(server_spy) == 0 and spy_count(worker_spy) == 0
print("ok  C57: all 7 bad-token classes (+ alg:none + 413 body cap) refused with 0 server/worker calls")

# --- C58: good token hits, unknown key -> none, Mac results refused, foreign piece refused, 100 misses mutate nothing ---
st, raw_a = http_req("POST", f"{proxy_url}/v1/ci/result", tok_good, req_a)
assert st == 200, f"C58 result A failed: {st} {raw_a!r}"
res_a = json.loads(raw_a)
assert res_a["state"] == "held" and res_a["worker"] == "box" and res_a["result"]["programs"]

st, raw_b = http_req("POST", f"{proxy_url}/v1/ci/result", tok_good, {"image": "ubuntu-24.04", "key": key_b, "target": "x86_64-unknown-linux-gnu"})
assert st == 200
res_b = json.loads(raw_b)
assert res_b["state"] == "held"
pieces_a = set(res_a["result"]["output"] + res_a["result"].get("messages", []))
for p in res_a["result"]["programs"]:
    pieces_a.update(p.get("pieces", []))
pieces_b = set(res_b["result"]["output"] + res_b["result"].get("messages", []))
for p in res_b["result"]["programs"]:
    pieces_b.update(p.get("pieces", []))
foreign_pieces = sorted(pieces_b - pieces_a)
assert foreign_pieces, "expected result B to contain at least one piece not in result A"

# Requesting a piece of result B while naming result A must be refused (403) without calling /w1/fetch!
w_before = spy_count(worker_spy)
st, body = http_req("POST", f"{proxy_url}/v1/ci/fetch", tok_good, {
    "image": "ubuntu-24.04", "key": key_a, "target": "x86_64-unknown-linux-gnu", "pieces": [foreign_pieces[0]]
})
assert st == 403, f"C58 foreign piece: expected 403, got {st} ({body!r})"
assert spy_count(worker_spy) == w_before, "C58 foreign piece reached worker!"

# Mac target explicitly requested -> 403; Mac binary key or Mac check key disguised as Linux -> 403!
for label, payload in [
    ("mac_target", {"image": "ubuntu-24.04", "key": key_mac_bin, "target": "aarch64-apple-darwin"}),
    ("mac_bin_as_linux", {"image": "ubuntu-24.04", "key": key_mac_bin, "target": "x86_64-unknown-linux-gnu"}),
    ("mac_check_as_linux", {"image": "ubuntu-24.04", "key": key_mac_chk, "target": "x86_64-unknown-linux-gnu"}),
]:
    st, body = http_req("POST", f"{proxy_url}/v1/ci/result", tok_good, payload)
    assert st == 403, f"C58 {label}: expected 403, got {st} ({body!r})"

# 100 unknown keys: every one answers `none`, and server queue/homes/priorities/learned times & worker builds are untouched.
def db_snapshot():
    con = sqlite3.connect(db_path)
    snap = {}
    for tbl in ("builds", "asks", "homes", "runs", "crates", "compiled", "learned"):
        snap[tbl] = con.execute(f"SELECT * FROM {tbl}").fetchall()
    con.close()
    return snap

snap_before = db_snapshot()
worker_builds_before = sum(1 for l in open(worker_log) if "building #" in l)
for i in range(100):
    uk = hashlib.sha256(f"unknown-ci-key-{i}".encode()).hexdigest()
    st, body = http_req("POST", f"{proxy_url}/v1/ci/result", tok_good, {"image": "ubuntu-24.04", "key": uk, "target": "x86_64-unknown-linux-gnu"})
    assert st == 200 and json.loads(body)["state"] == "none", f"C58 unknown #{i}: {st} {body!r}"
snap_after = db_snapshot()
worker_builds_after = sum(1 for l in open(worker_log) if "building #" in l)
assert snap_before == snap_after, f"C58: server DB changed after 100 unknown keys!"
assert worker_builds_before == worker_builds_after, f"C58: worker started a build on unknown keys!"
print("ok  C58: Mac results and foreign pieces refused; 100 unknown keys answered none with zero server/worker mutations")

# --- C59: reader key refused on every other server route; non-CI routes do not exist on ci-proxy ---
server_other_routes = [
    ("GET", "/v1/joining/abcd1234", None),
    ("POST", "/v1/approve", {"code": "abcd1234"}),
    ("POST", "/v1/revoke", {"name": "box"}),
    ("GET", "/v1/relay", None),
    ("GET", "/v1/status", None),
    ("GET", "/v1/log", None),
    ("GET", "/v1/warm", None),
    ("POST", "/v1/warm", {"repo": "https://example.com/a.git", "command": "check"}),
    ("DELETE", "/v1/warm/1", None),
    ("POST", "/v1/warm/poll", {}),
    ("POST", "/v1/asks", {"key": key_a, "worktree": "/x", "profile": "dev", "target": "x86_64-unknown-linux-gnu", "image": "ubuntu-24.04", "rust": "1.80.0", "command": "cargo check", "here": False, "cores": 1, "load": 0.0}),
    ("GET", "/v1/asks/1", None),
    ("DELETE", "/v1/asks/1", None),
    ("POST", "/v1/asks/1/lost", {"worker": "box", "reached": False}),
    ("POST", "/v1/asks/1/done", {}),
    ("POST", "/v1/worker/beat", {}),
    ("POST", "/v1/worker/ticket", {"ticket": "x"}),
    ("POST", "/v1/worker/warm-key", {"build": 1, "key": key_a}),
    ("POST", "/v1/worker/peer", {"key": worker_key}),
]
for method, path, body in server_other_routes:
    st, resp = http_req(method, f"{server_url}{path}", reader_key, body)
    assert st == 403, f"C59 server {method} {path} with reader key: expected 403, got {st} ({resp!r})"

# Reader key trying to join as client/worker is refused (409).
st, _ = http_req("POST", f"{server_url}/v1/join", reader_key, {"name": "ci-door", "role": "client"})
assert st == 409, f"C59 reader join as client: expected 409, got {st}"

# Non-reader keys (client, worker, admin) are refused on POST /v1/find (403).
for role_name, k in [("client", client_key), ("worker", worker_key), ("admin", admin_key)]:
    st, resp = http_req("POST", f"{server_url}/v1/find", k, req_a)
    assert st == 403, f"C59 POST /v1/find with {role_name} key: expected 403, got {st} ({resp!r})"

# Every server/worker route does not exist on ci-proxy (404), both unauthenticated and with valid OIDC token.
proxy_absent_routes = server_other_routes + [
    ("POST", "/v1/join", {"name": "x", "role": "client"}),
    ("POST", "/v1/find", req_a),
    ("POST", "/w1/build", {}),
    ("POST", "/w1/pieces", b""),
    ("POST", "/w1/start", b""),
    ("GET", "/w1/progress/0", None),
    ("GET", "/w1/result", None),
    ("POST", "/w1/fetch", {"pieces": []}),
]
for method, path, body in proxy_absent_routes:
    for tok in (None, tok_good):
        st, resp = http_req(method, f"{proxy_url}{path}", tok, body)
        assert st == 404, f"C59 ci-proxy {method} {path} (auth={tok is not None}): expected 404, got {st} ({resp!r})"
print("ok  C59: reader key refused on every other server route; all non-CI routes return 404 on ci-proxy")
PY

# 6. C58 client pickup: brand-new CI KILN_HOME (no server/key files) fetches cached Linux binary byte for byte!
rm -rf target "$T/ci-client"
KILN_HOME="$T/ci-client" \
  KILN_CI_PROXY="$PROXY_URL" \
  ACTIONS_ID_TOKEN_REQUEST_URL="http://127.0.0.1:$oidc_port/token" \
  ACTIONS_ID_TOKEN_REQUEST_TOKEN="mock-oidc-secret" \
  PATH="$T/bin:$plain_path" \
  cargo build >"$T/out" 2>&1
grep -qF "        Kiln Using cached build from box" "$T/out"
[ "$(sha256sum target/debug/demo | awk '{print $1}')" = "$SHA_A" ]
[ "$(./target/debug/demo)" = "ci-proxy-v1" ]
# Verify ci-proxy wrote ZERO files to disk!
[ -z "$(ls -A "$T/ci-proxy-empty")" ]
ok "C58: client picks up finished Linux build byte-for-byte via ci-proxy with zero disk writes on ci-proxy"

# Verify KILN=local bypasses ci-proxy completely (0 calls, compiles locally).
: >"$T/server-spy.log"
rm -rf target
KILN=local KILN_HOME="$T/ci-client" \
  KILN_CI_PROXY="$PROXY_URL" \
  ACTIONS_ID_TOKEN_REQUEST_URL="http://127.0.0.1:$oidc_port/token" \
  ACTIONS_ID_TOKEN_REQUEST_TOKEN="mock-oidc-secret" \
  PATH="$T/bin:$plain_path" \
  cargo build >"$T/out" 2>&1
grep -qF "Kiln Building locally. KILN=local is set." "$T/out"
[ ! -s "$T/server-spy.log" ]
[ "$(./target/debug/demo)" = "ci-proxy-v1" ]
ok "KILN=local bypasses ci-proxy completely and compiles locally"

# 7. C60: with the door stopped, answering nonsense, or slow, the same cargo command finishes by compiling locally!
# 7a. Stopped door (connection refused).
rm -rf target
KILN_HOME="$T/ci-client" \
  KILN_CI_PROXY="http://127.0.0.1:$stopped_port" \
  ACTIONS_ID_TOKEN_REQUEST_URL="http://127.0.0.1:$oidc_port/token" \
  ACTIONS_ID_TOKEN_REQUEST_TOKEN="mock-oidc-secret" \
  PATH="$T/bin:$plain_path" \
  cargo build >"$T/out" 2>&1
grep -qF "Kiln Building locally." "$T/out"
[ "$(./target/debug/demo)" = "ci-proxy-v1" ]

# 7b. Nonsense-answering door (invalid non-JSON 200 OK).
"$python" - "$nonsense_port" <<'PY' 2>>"$T/nonsense.log" &
import http.server, sys
class Nonsense(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        if n > 0: self.rfile.read(n)
        body = b"<<<not json nonsense>>>"
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *args): pass
http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Nonsense).serve_forever()
PY
nonsense_pid=$!; pids+=("$nonsense_pid")
until_true "$python" -c "import socket; s=socket.create_connection(('127.0.0.1',$nonsense_port),1); s.close()"
rm -rf target
KILN_HOME="$T/ci-client" \
  KILN_CI_PROXY="http://127.0.0.1:$nonsense_port" \
  ACTIONS_ID_TOKEN_REQUEST_URL="http://127.0.0.1:$oidc_port/token" \
  ACTIONS_ID_TOKEN_REQUEST_TOKEN="mock-oidc-secret" \
  PATH="$T/bin:$plain_path" \
  cargo build >"$T/out" 2>&1
grep -qF "Kiln Building locally." "$T/out"
[ "$(./target/debug/demo)" = "ci-proxy-v1" ]
kill "$nonsense_pid"; wait "$nonsense_pid" 2>/dev/null || true

# 7c. Slow/hung door (accepts TCP, stalls headers past CI_QUICK_TIMEOUT=10 s).
"$python" - "$slow_port" <<'PY' 2>>"$T/slow.log" &
import socket, sys, threading, time
srv = socket.socket()
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", int(sys.argv[1])))
srv.listen(8)
def hold(conn):
    try:
        conn.recv(4096)
        time.sleep(30)
    finally:
        conn.close()
while True:
    c, _ = srv.accept()
    threading.Thread(target=hold, args=(c,), daemon=True).start()
PY
slow_pid=$!; pids+=("$slow_pid")
until_true "$python" -c "import socket; s=socket.create_connection(('127.0.0.1',$slow_port),1); s.close()"
rm -rf target
KILN_HOME="$T/ci-client" \
  KILN_CI_PROXY="http://127.0.0.1:$slow_port" \
  ACTIONS_ID_TOKEN_REQUEST_URL="http://127.0.0.1:$oidc_port/token" \
  ACTIONS_ID_TOKEN_REQUEST_TOKEN="mock-oidc-secret" \
  PATH="$T/bin:$plain_path" \
  cargo build >"$T/out" 2>&1
grep -qF "Kiln Building locally." "$T/out"
[ "$(./target/debug/demo)" = "ci-proxy-v1" ]
kill "$slow_pid"; wait "$slow_pid" 2>/dev/null || true
# 7d. "building" -> wait -> "held" succeeds; prolonged "building" past wait cap compiles locally.
bldg_port="$(free_port)"
bldg_real_port="$(free_port)"
BLDG_URL="http://127.0.0.1:$bldg_port"
HOME="$T/ci-proxy-empty" KILN_HOME="$T/ci-proxy-empty" KILN_READER_KEY="$READER_KEY" "$kiln" ci-proxy \
  --listen "127.0.0.1:$bldg_real_port" \
  --server "http://127.0.0.1:$server_spy_port" \
  --audience "$BLDG_URL" \
  --github-repo-id 999000111 \
  --jwks-url "http://127.0.0.1:$oidc_port/.well-known/jwks" \
  --worker-url "box=http://127.0.0.1:$worker_spy_port" \
  2>>"$T/ci-proxy-bldg.log" &
bldg_real_pid=$!; pids+=("$bldg_real_pid")
until_true curl -sf "http://127.0.0.1:$bldg_real_port/"
printf 'once\n' >"$T/bldg-mode"
"$python" - "$bldg_port" "http://127.0.0.1:$bldg_real_port" "$T/bldg-mode" <<'PY' 2>>"$T/bldg.log" &
import http.server, json, sys, urllib.request, urllib.error

listen_port = int(sys.argv[1])
real_proxy = sys.argv[2]
mode_file = sys.argv[3]
hits = [0]

class BldgProxy(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(n) if n > 0 else b""
        mode = open(mode_file).read().strip()
        if self.path == "/v1/ci/result":
            hits[0] += 1
            if mode == "always" or (mode == "once" and hits[0] == 1):
                resp = json.dumps({"state": "building", "worker": "box"}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(resp)))
                self.end_headers()
                self.wfile.write(resp)
                return
        headers = {k: v for k, v in self.headers.items() if k.lower() not in ("host", "content-length")}
        req = urllib.request.Request(f"{real_proxy}{self.path}", data=body, headers=headers, method="POST")
        try:
            with urllib.request.urlopen(req, timeout=15) as r:
                data = r.read()
                self.send_response(r.status)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)
        except urllib.error.HTTPError as e:
            data = e.read()
            self.send_response(e.code)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
    def log_message(self, *args): pass

http.server.ThreadingHTTPServer(("127.0.0.1", listen_port), BldgProxy).serve_forever()
PY
bldg_pid=$!; pids+=("$bldg_pid")
until_true "$python" -c "import socket; s=socket.create_connection(('127.0.0.1',$bldg_port),1); s.close()"

rm -rf target "$T/ci-client-wait"
KILN_HOME="$T/ci-client-wait" \
  KILN_CI_PROXY="$BLDG_URL" \
  KILN_CI_PROXY_WAIT_SECONDS=10 \
  ACTIONS_ID_TOKEN_REQUEST_URL="http://127.0.0.1:$oidc_port/token" \
  ACTIONS_ID_TOKEN_REQUEST_TOKEN="mock-oidc-secret" \
  PATH="$T/bin:$plain_path" \
  cargo build >"$T/out" 2>&1
grep -qF "Waiting for finished build from box." "$T/out"
grep -qF "Using cached build from box" "$T/out"
[ "$(sha256sum target/debug/demo | awk '{print $1}')" = "$SHA_A" ]

# Prolonged "building" past wait cap falls back cleanly to local compilation.
printf 'always\n' >"$T/bldg-mode"
rm -rf target
KILN_HOME="$T/ci-client-wait" \
  KILN_CI_PROXY="$BLDG_URL" \
  KILN_CI_PROXY_WAIT_SECONDS=2 \
  ACTIONS_ID_TOKEN_REQUEST_URL="http://127.0.0.1:$oidc_port/token" \
  ACTIONS_ID_TOKEN_REQUEST_TOKEN="mock-oidc-secret" \
  PATH="$T/bin:$plain_path" \
  cargo build >"$T/out" 2>&1
grep -qF "Waiting for finished build from box." "$T/out"
grep -qF "Kiln Building locally." "$T/out"
[ "$(./target/debug/demo)" = "ci-proxy-v1" ]
kill "$bldg_pid" "$bldg_real_pid"; wait "$bldg_pid" "$bldg_real_pid" 2>/dev/null || true
ok "C60: stopped, nonsense, slow, and building-wait/timeout ci-proxy all behave cleanly"
