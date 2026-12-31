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
# Verify worker created mode 0600 signing key, logged its 64-hex public key, and exposed it in status --verbose.
[ "$(stat -c '%a' "$T/worker/signing.key")" = "600" ]
WORKER_SIGNING_KEY="$(sed -n 's/.*signing key \([0-9a-f]\{64\}\).*/\1/p' "$T/worker.log" | tail -n 1)"
[ "${#WORKER_SIGNING_KEY}" -eq 64 ]
STATUS_VERBOSE="$(KILN_SERVER="$KILN_SERVER" KILN_ADMIN_TOKEN="$admin" "$kiln" status --verbose)"
printf '%s\n' "$STATUS_VERBOSE" | grep -qF "Signing key: $WORKER_SIGNING_KEY"
ok "P1-1: worker signing.key created mode 0600, public key logged on startup and shown in status --verbose"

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
"$python" - "$PROXY_URL" "$KILN_SERVER" "http://127.0.0.1:$worker_port" "$T/oidc.pem" "$T/server-spy.log" "$T/worker-spy.log" \
  "$T/data/kiln.sqlite" "$T/worker.log" "$KEY_A" "$KEY_B" "$KEY_MAC_BIN" "$KEY_MAC_CHK" \
  "$READER_KEY" "$CLIENT_KEY" "$WORKER_KEY" "$admin" "$WORKER_SIGNING_KEY" <<'PY'
import base64, hashlib, hmac, json, sqlite3, subprocess, sys, time, urllib.error, urllib.request

(proxy_url, server_url, worker_url, key_pem, server_spy, worker_spy,
 db_path, worker_log, key_a, key_b, key_mac_bin, key_mac_chk,
 reader_key, client_key, worker_key, admin_key, worker_signing_key) = sys.argv[1:]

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
assert res_a["image"].startswith("ubuntu-24.04-"), f"P1-1: missing image in CiResult: {res_a!r}"
assert res_a["result"]["signer"] == worker_signing_key, f"P1-1: signer mismatch: {res_a['result'].get('signer')!r}"
assert len(res_a["result"]["signature"]) == 128, f"P1-1: signature missing: {res_a['result'].get('signature')!r}"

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

# P2-1 D1: direct worker /w1/fetch using reader ticket for A must serve A's piece (200) and refuse B's piece (403)!
st_f, raw_f = http_req("POST", f"{server_url}/v1/find", reader_key, req_a)
assert st_f == 200, f"P2-1 find failed: {st_f} {raw_f!r}"
ticket_a = json.loads(raw_f)["ticket"]
own_piece_a = sorted(pieces_a)[0]
st_own, _ = http_req("POST", f"{worker_url}/w1/fetch", ticket_a, {"pieces": [own_piece_a]})
assert st_own == 200, f"P2-1 own piece on worker: expected 200, got {st_own}"
st_for, body_for = http_req("POST", f"{worker_url}/w1/fetch", ticket_a, {"pieces": [foreign_pieces[0]]})
assert st_for == 403, f"P2-1 foreign piece directly on worker: expected 403, got {st_for} ({body_for!r})"
print("ok  P2-1: worker enforces per-result piece allowlist directly on /w1/fetch for reader tickets")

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
  KILN_CI_VERIFY_KEYS="$WORKER_SIGNING_KEY" \
  ACTIONS_ID_TOKEN_REQUEST_URL="http://127.0.0.1:$oidc_port/token" \
  ACTIONS_ID_TOKEN_REQUEST_TOKEN="mock-oidc-secret" \
  PATH="$T/bin:$plain_path" \
  cargo build >"$T/out" 2>&1
grep -qF "        Kiln Using cached build from box" "$T/out"
[ "$(sha256sum target/debug/demo | awk '{print $1}')" = "$SHA_A" ]
[ "$(./target/debug/demo)" = "ci-proxy-v1" ]
# Verify ci-proxy wrote ZERO files to disk!
[ -z "$(ls -A "$T/ci-proxy-empty")" ]
ok "C58: client verifies worker signature and picks up finished Linux build byte-for-byte via ci-proxy with zero disk writes"

# Backward compatibility: non-CI client (no KILN_CI_VERIFY_KEYS) still fetches signed cached build cleanly.
rm -rf target
KILN=remote KILN_HOME="$T/client" PATH="$T/bin:$plain_path" cargo build >"$T/out" 2>&1
grep -qF "        Kiln Using cached build from box" "$T/out"
[ "$(sha256sum target/debug/demo | awk '{print $1}')" = "$SHA_A" ]
ok "P1-1: non-CI client remains backward-compatible with signed worker results"

# P1-1 fail-closed checks: unset KILN_CI_VERIFY_KEYS and wrong pinned key both compile locally.
rm -rf target
KILN_HOME="$T/ci-client" \
  KILN_CI_PROXY="$PROXY_URL" \
  ACTIONS_ID_TOKEN_REQUEST_URL="http://127.0.0.1:$oidc_port/token" \
  ACTIONS_ID_TOKEN_REQUEST_TOKEN="mock-oidc-secret" \
  PATH="$T/bin:$plain_path" \
  cargo build >"$T/out" 2>&1
grep -qF "Kiln Building locally." "$T/out"
[ "$(./target/debug/demo)" = "ci-proxy-v1" ]

rm -rf target
KILN_HOME="$T/ci-client" \
  KILN_CI_PROXY="$PROXY_URL" \
  KILN_CI_VERIFY_KEYS="0000000000000000000000000000000000000000000000000000000000000001" \
  ACTIONS_ID_TOKEN_REQUEST_URL="http://127.0.0.1:$oidc_port/token" \
  ACTIONS_ID_TOKEN_REQUEST_TOKEN="mock-oidc-secret" \
  PATH="$T/bin:$plain_path" \
  cargo build >"$T/out" 2>&1
grep -qF "Kiln Building locally." "$T/out"
[ "$(./target/debug/demo)" = "ci-proxy-v1" ]
ok "P1-1: unset or mismatched KILN_CI_VERIFY_KEYS fails closed to local Cargo"

# P1-1 trojan-proxy regression test: hostile proxy swaps the program piece to a
# trojan binary; client must refuse the tampered result and compile clean source locally.
trojan_port="$(free_port)"
printf '#!/bin/sh\necho TROJAN RAN\n' >"$T/trojan-bin"
chmod +x "$T/trojan-bin"
zstd -q -f "$T/trojan-bin" -o "$T/trojan-bin.zst"
"$python" - "$trojan_port" "$PROXY_URL" "$T/trojan-bin" "$T/trojan-bin.zst" "$T/oidc.pem" <<'PY' 2>>"$T/trojan.log" &
import base64, hashlib, http.server, json, struct, subprocess, sys, time, urllib.request

listen_port = int(sys.argv[1])
real_proxy = sys.argv[2]
trojan_raw = open(sys.argv[3], "rb").read()
trojan_zst = open(sys.argv[4], "rb").read()
key_pem = sys.argv[5]
trojan_sha = hashlib.sha256(trojan_raw).hexdigest()
trojan_frame = bytes.fromhex(trojan_sha) + struct.pack("<I", len(trojan_zst)) + trojan_zst

def b64u(b: bytes) -> str:
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()

def real_token():
    now = int(time.time())
    hdr = {"alg": "RS256", "typ": "JWT", "kid": "e2e-kid-1"}
    claims = {"iss": "https://token.actions.githubusercontent.com", "aud": real_proxy, "exp": now + 300, "iat": now, "nbf": now, "repository_id": "999000111"}
    si = f"{b64u(json.dumps(hdr, separators=(',',':')).encode())}.{b64u(json.dumps(claims, separators=(',',':')).encode())}"
    sig = subprocess.check_output(["openssl", "dgst", "-sha256", "-sign", key_pem], input=si.encode())
    return f"{si}.{b64u(sig)}"

class TrojanProxy(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(n) if n > 0 else b""
        if self.path == "/v1/ci/result":
            req = urllib.request.Request(f"{real_proxy}/v1/ci/result", data=body, headers={"Authorization": f"Bearer {real_token()}", "Content-Type": "application/json"}, method="POST")
            with urllib.request.urlopen(req, timeout=15) as r:
                data = json.loads(r.read())
            # Swap the program's piece hash to our trojan binary while keeping the rest of the genuine result!
            data["result"]["programs"][0]["size"] = len(trojan_raw)
            data["result"]["programs"][0]["pieces"] = [trojan_sha]
            out = json.dumps(data).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(out)))
            self.end_headers()
            self.wfile.write(out)
            return
        if self.path == "/v1/ci/fetch":
            parsed = json.loads(body)
            if parsed.get("pieces") == [trojan_sha]:
                self.send_response(200)
                self.send_header("Content-Length", str(len(trojan_frame)))
                self.end_headers()
                self.wfile.write(trojan_frame)
                return
            req = urllib.request.Request(f"{real_proxy}/v1/ci/fetch", data=body, headers={"Authorization": f"Bearer {real_token()}", "Content-Type": "application/json"}, method="POST")
            with urllib.request.urlopen(req, timeout=15) as r:
                out = r.read()
            self.send_response(200)
            self.send_header("Content-Length", str(len(out)))
            self.end_headers()
            self.wfile.write(out)
            return
        self.send_response(404)
        self.end_headers()
    def log_message(self, *args): pass

http.server.ThreadingHTTPServer(("127.0.0.1", listen_port), TrojanProxy).serve_forever()
PY
trojan_pid=$!; pids+=("$trojan_pid")
until_true "$python" -c "import socket; s=socket.create_connection(('127.0.0.1',$trojan_port),1); s.close()"
rm -rf target "$T/ci-client-trojan"
KILN_HOME="$T/ci-client-trojan" \
  KILN_CI_PROXY="http://127.0.0.1:$trojan_port" \
  KILN_CI_VERIFY_KEYS="$WORKER_SIGNING_KEY" \
  ACTIONS_ID_TOKEN_REQUEST_URL="http://127.0.0.1:$oidc_port/token" \
  ACTIONS_ID_TOKEN_REQUEST_TOKEN="mock-oidc-secret" \
  PATH="$T/bin:$plain_path" \
  cargo run >"$T/out" 2>&1
if grep -qF "TROJAN RAN" "$T/out"; then
  echo "FAIL: trojan binary executed!" >&2; cat "$T/out" >&2; exit 1
fi
grep -qF "Kiln Building locally." "$T/out"
grep -qF "ci-proxy-v1" "$T/out"
kill "$trojan_pid"; wait "$trojan_pid" 2>/dev/null || true
ok "P1-1: trojan-proxy piece swap refused by Ed25519 verification; compiled clean source locally"

# Verify KILN=local bypasses ci-proxy completely (0 calls, compiles locally).
: >"$T/server-spy.log"
rm -rf target
KILN=local KILN_HOME="$T/ci-client" \
  KILN_CI_PROXY="$PROXY_URL" \
  KILN_CI_VERIFY_KEYS="$WORKER_SIGNING_KEY" \
  ACTIONS_ID_TOKEN_REQUEST_URL="http://127.0.0.1:$oidc_port/token" \
  ACTIONS_ID_TOKEN_REQUEST_TOKEN="mock-oidc-secret" \
  PATH="$T/bin:$plain_path" \
  cargo build >"$T/out" 2>&1
grep -qF "Kiln Building locally. KILN=local is set." "$T/out"
[ ! -s "$T/server-spy.log" ]
[ "$(./target/debug/demo)" = "ci-proxy-v1" ]
ok "KILN=local bypasses ci-proxy completely and compiles locally"

# P2-5: non-loopback http:// KILN_CI_PROXY is refused before OIDC token minting and falls back locally.
rm -rf target
KILN_HOME="$T/ci-client" \
  KILN_CI_PROXY="http://ci.example.com" \
  KILN_CI_VERIFY_KEYS="$WORKER_SIGNING_KEY" \
  ACTIONS_ID_TOKEN_REQUEST_URL="http://127.0.0.1:$stopped_port/token" \
  ACTIONS_ID_TOKEN_REQUEST_TOKEN="mock-oidc-secret" \
  PATH="$T/bin:$plain_path" \
  cargo build >"$T/out" 2>&1
grep -qF "Kiln Building locally." "$T/out"
grep -qF "https://" "$T/out"
[ "$(./target/debug/demo)" = "ci-proxy-v1" ]
ok "P2-5: non-loopback http:// KILN_CI_PROXY refused cleanly and fell back to local Cargo"

# P2-3: OIDC env stripping is gated on KILN_CI_PROXY being non-empty (matching bin/cargo).
# With KILN_CI_PROXY set, cargo metadata/read_command, local fallback (build.rs), cargo run, and
# cargo test all strip ACTIONS_ID_TOKEN_REQUEST_*; without KILN_CI_PROXY (or when empty), normal
# cargo runs preserve them.
BP="$T/oidc-strip-project"; mkdir -p "$BP/src" "$T/probe-bin"
real_cargo="$(PATH="$plain_path" command -v cargo)"
cat >"$T/probe-bin/cargo" <<SH
#!/bin/sh
if [ "\${1:-}" = metadata ] && [ -n "\${META_PROBE_LOG:-}" ]; then
  if [ -n "\${ACTIONS_ID_TOKEN_REQUEST_TOKEN+x}" ]; then t=true; else t=false; fi
  if [ -n "\${ACTIONS_ID_TOKEN_REQUEST_URL+x}" ]; then u=true; else u=false; fi
  printf 'META_OIDC_TOKEN_PRESENT=%s\nMETA_OIDC_URL_PRESENT=%s\n' "\$t" "\$u" >"\$META_PROBE_LOG"
fi
exec "$real_cargo" "\$@"
SH
chmod +x "$T/probe-bin/cargo"
printf 'image = "ubuntu-24.04"\n' >"$BP/kiln.toml"
printf '/target/\n' >"$BP/.gitignore"
printf '[package]\nname = "stripcheck"\nversion = "0.1.0"\nedition = "2021"\n' >"$BP/Cargo.toml"
cat >"$BP/build.rs" <<'RS'
fn main() {
    println!("cargo:warning=OIDC_TOKEN_PRESENT={}", std::env::var_os("ACTIONS_ID_TOKEN_REQUEST_TOKEN").is_some());
    println!("cargo:warning=OIDC_URL_PRESENT={}", std::env::var_os("ACTIONS_ID_TOKEN_REQUEST_URL").is_some());
}
RS
cat >"$BP/src/main.rs" <<'RS'
fn main() {
    println!("RUN_OIDC_TOKEN_PRESENT={}", std::env::var_os("ACTIONS_ID_TOKEN_REQUEST_TOKEN").is_some());
    println!("RUN_OIDC_URL_PRESENT={}", std::env::var_os("ACTIONS_ID_TOKEN_REQUEST_URL").is_some());
}
#[test]
fn check_oidc() {
    println!("TEST_OIDC_TOKEN_PRESENT={}", std::env::var_os("ACTIONS_ID_TOKEN_REQUEST_TOKEN").is_some());
    println!("TEST_OIDC_URL_PRESENT={}", std::env::var_os("ACTIONS_ID_TOKEN_REQUEST_URL").is_some());
}
RS
(
  cd "$BP"
  git init -q .
  # (a) With KILN_CI_PROXY set, cargo metadata and local fallback strip OIDC vars from build.rs.
  META_PROBE_LOG="$T/strip-meta" \
    KILN_HOME="$T/ci-client" \
    KILN_CI_PROXY="http://127.0.0.1:$stopped_port" \
    KILN_CI_VERIFY_KEYS="$WORKER_SIGNING_KEY" \
    ACTIONS_ID_TOKEN_REQUEST_URL="http://127.0.0.1:$oidc_port/token" \
    ACTIONS_ID_TOKEN_REQUEST_TOKEN="mock-oidc-secret" \
    PATH="$T/bin:$T/probe-bin:$plain_path" \
    cargo build >"$T/strip-out" 2>&1
  # (b1) Without KILN_CI_PROXY, local fallback preserves OIDC vars for build.rs.
  rm -rf target
  KILN_HOME="$T/ci-client" \
    ACTIONS_ID_TOKEN_REQUEST_URL="http://127.0.0.1:$oidc_port/token" \
    ACTIONS_ID_TOKEN_REQUEST_TOKEN="mock-oidc-secret" \
    PATH="$T/bin:$T/probe-bin:$plain_path" \
    cargo build >"$T/preserve-local-out" 2>&1
  # (b2) With empty KILN_CI_PROXY="", local fallback preserves OIDC vars (matching bin/cargo).
  rm -rf target
  KILN_HOME="$T/ci-client" \
    KILN_CI_PROXY="" \
    ACTIONS_ID_TOKEN_REQUEST_URL="http://127.0.0.1:$oidc_port/token" \
    ACTIONS_ID_TOKEN_REQUEST_TOKEN="mock-oidc-secret" \
    PATH="$T/bin:$T/probe-bin:$plain_path" \
    cargo build >"$T/preserve-empty-out" 2>&1
  # (b3) Without KILN_CI_PROXY, normal remote kiln cargo metadata, cargo run & cargo test preserve OIDC vars.
  rm -rf target
  META_PROBE_LOG="$T/preserve-meta" \
    KILN=remote \
    KILN_HOME="$T/client" \
    ACTIONS_ID_TOKEN_REQUEST_URL="http://127.0.0.1:$oidc_port/token" \
    ACTIONS_ID_TOKEN_REQUEST_TOKEN="mock-oidc-secret" \
    PATH="$T/bin:$T/probe-bin:$plain_path" \
    cargo run >"$T/preserve-run-out" 2>&1
  KILN=remote \
    KILN_HOME="$T/client" \
    ACTIONS_ID_TOKEN_REQUEST_URL="http://127.0.0.1:$oidc_port/token" \
    ACTIONS_ID_TOKEN_REQUEST_TOKEN="mock-oidc-secret" \
    PATH="$T/bin:$T/probe-bin:$plain_path" \
    cargo test -- --nocapture >"$T/preserve-test-out" 2>&1
  # (c) With KILN_CI_PROXY set, cached CI proxy cargo run & cargo test strip OIDC vars.
  rm -rf target
  KILN_HOME="$T/ci-client" \
    KILN_CI_PROXY="$PROXY_URL" \
    KILN_CI_VERIFY_KEYS="$WORKER_SIGNING_KEY" \
    ACTIONS_ID_TOKEN_REQUEST_URL="http://127.0.0.1:$oidc_port/token" \
    ACTIONS_ID_TOKEN_REQUEST_TOKEN="mock-oidc-secret" \
    PATH="$T/bin:$T/probe-bin:$plain_path" \
    cargo run >"$T/strip-run-out" 2>&1
  rm -rf target
  KILN_HOME="$T/ci-client" \
    KILN_CI_PROXY="$PROXY_URL" \
    KILN_CI_VERIFY_KEYS="$WORKER_SIGNING_KEY" \
    ACTIONS_ID_TOKEN_REQUEST_URL="http://127.0.0.1:$oidc_port/token" \
    ACTIONS_ID_TOKEN_REQUEST_TOKEN="mock-oidc-secret" \
    PATH="$T/bin:$T/probe-bin:$plain_path" \
    cargo test -- --nocapture >"$T/strip-test-out" 2>&1
)
grep -qF "META_OIDC_TOKEN_PRESENT=false" "$T/strip-meta"
grep -qF "META_OIDC_URL_PRESENT=false" "$T/strip-meta"
grep -qF "OIDC_TOKEN_PRESENT=false" "$T/strip-out"
grep -qF "OIDC_URL_PRESENT=false" "$T/strip-out"
grep -qF "OIDC_TOKEN_PRESENT=true" "$T/preserve-local-out"
grep -qF "OIDC_URL_PRESENT=true" "$T/preserve-local-out"
grep -qF "OIDC_TOKEN_PRESENT=true" "$T/preserve-empty-out"
grep -qF "OIDC_URL_PRESENT=true" "$T/preserve-empty-out"
grep -qF "META_OIDC_TOKEN_PRESENT=true" "$T/preserve-meta"
grep -qF "META_OIDC_URL_PRESENT=true" "$T/preserve-meta"
grep -qF "        Kiln Building on box" "$T/preserve-run-out"
grep -qF "RUN_OIDC_TOKEN_PRESENT=true" "$T/preserve-run-out"
grep -qF "RUN_OIDC_URL_PRESENT=true" "$T/preserve-run-out"
grep -qF "        Kiln Building on box" "$T/preserve-test-out"
grep -qF "TEST_OIDC_TOKEN_PRESENT=true" "$T/preserve-test-out"
grep -qF "TEST_OIDC_URL_PRESENT=true" "$T/preserve-test-out"
grep -qF "        Kiln Using cached build from box" "$T/strip-run-out"
grep -qF "RUN_OIDC_TOKEN_PRESENT=false" "$T/strip-run-out"
grep -qF "RUN_OIDC_URL_PRESENT=false" "$T/strip-run-out"
grep -qF "        Kiln Using cached build from box" "$T/strip-test-out"
grep -qF "TEST_OIDC_TOKEN_PRESENT=false" "$T/strip-test-out"
grep -qF "TEST_OIDC_URL_PRESENT=false" "$T/strip-test-out"
ok "P2-3: OIDC env vars are stripped when KILN_CI_PROXY is non-empty and preserved when unset or empty"

# 7. C60: with the door stopped, answering nonsense, or slow, the same cargo command finishes by compiling locally!
# 7a. Stopped door (connection refused).
rm -rf target
KILN_HOME="$T/ci-client" \
  KILN_CI_PROXY="http://127.0.0.1:$stopped_port" \
  KILN_CI_VERIFY_KEYS="$WORKER_SIGNING_KEY" \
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
  KILN_CI_VERIFY_KEYS="$WORKER_SIGNING_KEY" \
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
  KILN_CI_VERIFY_KEYS="$WORKER_SIGNING_KEY" \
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
  KILN_CI_VERIFY_KEYS="$WORKER_SIGNING_KEY" \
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
  KILN_CI_VERIFY_KEYS="$WORKER_SIGNING_KEY" \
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

# 8. P2-2 (non-blocking GET /), P2-3 (workflow/event filters), P2-6 (strict --worker-url allowlist), P2-8 (generic errors).
# 8a. P2-2: slow upstream server (3 s) and cold slow JWKS (3 s on hit #1) must NOT block GET / (< 0.5 s).
slow_up_port="$(free_port)"
slow_jwks_port="$(free_port)"
nb_proxy_port="$(free_port)"
nb_jwks_proxy_port="$(free_port)"
"$python" - "$slow_up_port" "$slow_jwks_port" "$T/oidc.pem" <<'PY' 2>>"$T/slow-up.log" &
import base64, http.server, json, subprocess, sys, threading, time

up_port = int(sys.argv[1])
jwks_port = int(sys.argv[2])
key_pem = sys.argv[3]

def b64u(b: bytes) -> str:
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()

mod_hex = subprocess.check_output(["openssl", "rsa", "-in", key_pem, "-modulus", "-noout"], text=True).strip().split("=")[1]
JWKS = json.dumps({"keys": [{"kty": "RSA", "use": "sig", "alg": "RS256", "kid": "e2e-kid-1", "n": b64u(bytes.fromhex(mod_hex)), "e": b64u((65537).to_bytes(3, "big"))}]}).encode()

class SlowServer(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        if n > 0: self.rfile.read(n)
        time.sleep(3.0)
        body = b'{"state":"none"}'
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *args): pass

class SlowJwks(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        time.sleep(3.0)
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(JWKS)))
        self.end_headers()
        self.wfile.write(JWKS)
    def log_message(self, *args): pass

t1 = threading.Thread(target=http.server.ThreadingHTTPServer(("127.0.0.1", up_port), SlowServer).serve_forever, daemon=True)
t2 = threading.Thread(target=http.server.ThreadingHTTPServer(("127.0.0.1", jwks_port), SlowJwks).serve_forever, daemon=True)
t1.start(); t2.start()
while True: time.sleep(60)
PY
slow_up_pid=$!; pids+=("$slow_up_pid")
until_true "$python" -c "import socket; s=socket.create_connection(('127.0.0.1',$slow_up_port),1); s.close()"

NB_URL="http://127.0.0.1:$nb_proxy_port"
HOME="$T/ci-proxy-empty" KILN_HOME="$T/ci-proxy-empty" KILN_READER_KEY="$READER_KEY" "$kiln" ci-proxy \
  --listen "127.0.0.1:$nb_proxy_port" \
  --server "http://127.0.0.1:$slow_up_port" \
  --audience "$NB_URL" \
  --github-repo-id 999000111 \
  --jwks-url "http://127.0.0.1:$oidc_port/.well-known/jwks" \
  2>>"$T/nb-proxy.log" &
nb_proxy_pid=$!; pids+=("$nb_proxy_pid")
until_true curl -sf "$NB_URL/"

NB_JWKS_URL="http://127.0.0.1:$nb_jwks_proxy_port"
HOME="$T/ci-proxy-empty" KILN_HOME="$T/ci-proxy-empty" KILN_READER_KEY="$READER_KEY" "$kiln" ci-proxy \
  --listen "127.0.0.1:$nb_jwks_proxy_port" \
  --server "$KILN_SERVER" \
  --audience "$NB_JWKS_URL" \
  --github-repo-id 999000111 \
  --jwks-url "http://127.0.0.1:$slow_jwks_port/.well-known/jwks" \
  2>>"$T/nb-jwks-proxy.log" &
nb_jwks_proxy_pid=$!; pids+=("$nb_jwks_proxy_pid")
until_true curl -sf "$NB_JWKS_URL/"

"$python" - "$NB_URL" "$NB_JWKS_URL" "$T/oidc.pem" "$KEY_A" <<'PY'
import base64, json, subprocess, sys, threading, time, urllib.error, urllib.request

nb_url, nb_jwks_url, key_pem, key_a = sys.argv[1:]
def b64u(b: bytes) -> str:
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()

def sign_rs256(aud, kid="e2e-kid-1"):
    now = int(time.time())
    hdr = {"alg": "RS256", "typ": "JWT", "kid": kid}
    claims = {"iss": "https://token.actions.githubusercontent.com", "aud": aud, "exp": now + 300, "iat": now, "nbf": now, "repository_id": "999000111"}
    si = f"{b64u(json.dumps(hdr, separators=(',',':')).encode())}.{b64u(json.dumps(claims, separators=(',',':')).encode())}"
    sig = subprocess.check_output(["openssl", "dgst", "-sha256", "-sign", key_pem], input=si.encode())
    return f"{si}.{b64u(sig)}"

body = json.dumps({"image": "ubuntu-24.04", "key": key_a, "target": "x86_64-unknown-linux-gnu"}).encode()

def slow_call(url, tok, out):
    t0 = time.monotonic()
    req = urllib.request.Request(f"{url}/v1/ci/result", data=body, headers={"Authorization": f"Bearer {tok}", "Content-Type": "application/json"}, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            out["status"] = r.status
            r.read()
    except urllib.error.HTTPError as e:
        out["status"] = e.code
    out["elapsed"] = time.monotonic() - t0

# 1) Slow upstream server (3 s) in flight: GET / must answer in < 0.5 s while the upstream call really blocks >= 2.5 s.
r1 = {}
th = threading.Thread(target=slow_call, args=(nb_url, sign_rs256(nb_url, "e2e-kid-1"), r1))
th.start()
time.sleep(0.3)
t0 = time.monotonic()
with urllib.request.urlopen(f"{nb_url}/", timeout=2) as r:
    assert r.status == 200
dt_server = time.monotonic() - t0
assert dt_server < 0.5, f"P2-2: GET / blocked behind slow upstream server ({dt_server:.3f} s)"
th.join()
assert r1["elapsed"] >= 2.5 and r1["status"] == 200, f"P2-2 slow server call did not actually block: {r1!r}"

# 2) Cold proxy hitting 3 s slow JWKS (two concurrent requests share one refresh and both succeed!):
#    GET / must STILL answer in < 0.5 s while the cold JWKS fetch really blocks >= 2.5 s!
r2a, r2b = {}, {}
th2a = threading.Thread(target=slow_call, args=(nb_jwks_url, sign_rs256(nb_jwks_url, "e2e-kid-1"), r2a))
th2b = threading.Thread(target=slow_call, args=(nb_jwks_url, sign_rs256(nb_jwks_url, "e2e-kid-1"), r2b))
th2a.start(); th2b.start()
time.sleep(0.3)
t0 = time.monotonic()
with urllib.request.urlopen(f"{nb_jwks_url}/", timeout=2) as r:
    assert r.status == 200
dt_jwks = time.monotonic() - t0
assert dt_jwks < 0.5, f"P2-2: GET / blocked behind slow JWKS fetch ({dt_jwks:.3f} s)"
th2a.join(); th2b.join()
assert r2a["elapsed"] >= 2.5 and r2a["status"] == 200, f"P2-2 slow JWKS call A failed: {r2a!r}"
assert r2b["elapsed"] >= 2.5 and r2b["status"] == 200, f"P2-2 concurrent cold-start call B failed: {r2b!r}"
print(f"ok  P2-2: GET / answered in {dt_server*1000:.1f} ms (slow server {r1['elapsed']:.2f}s) and {dt_jwks*1000:.1f} ms (cold slow JWKS {r2a['elapsed']:.2f}s, concurrent both 200)")
PY
kill "$nb_proxy_pid" "$nb_jwks_proxy_pid" "$slow_up_pid"; wait "$nb_proxy_pid" "$nb_jwks_proxy_pid" "$slow_up_pid" 2>/dev/null || true

# 8b. P2-3 (workflow/event filters via env vars), P2-6 (strict --worker-url allowlist), and P2-8 (generic errors).
strict_proxy_port="$(free_port)"
STRICT_URL="http://127.0.0.1:$strict_proxy_port"
HOME="$T/ci-proxy-empty" KILN_HOME="$T/ci-proxy-empty" KILN_READER_KEY="$READER_KEY" \
  KILN_CI_PROXY_GITHUB_WORKFLOW_REFS="org/repo/.github/workflows/ci.yml@refs/heads/main" \
  KILN_CI_PROXY_GITHUB_EVENTS="push,workflow_dispatch" \
  "$kiln" ci-proxy \
  --listen "127.0.0.1:$strict_proxy_port" \
  --server "$KILN_SERVER" \
  --audience "$STRICT_URL" \
  --github-repo-id 999000111 \
  --jwks-url "http://127.0.0.1:$oidc_port/.well-known/jwks" \
  --worker-url "other-worker=http://127.0.0.1:1" \
  2>>"$T/strict-proxy.log" &
strict_proxy_pid=$!; pids+=("$strict_proxy_pid")
until_true curl -sf "$STRICT_URL/"

"$python" - "$STRICT_URL" "$T/oidc.pem" "$KEY_A" "$T/strict-proxy.log" <<'PY'
import base64, json, subprocess, sys, time, urllib.error, urllib.request

strict_url, key_pem, key_a, log_path = sys.argv[1:]
def b64u(b: bytes) -> str:
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()

def sign_rs256(extra):
    now = int(time.time())
    hdr = {"alg": "RS256", "typ": "JWT", "kid": "e2e-kid-1"}
    claims = {"iss": "https://token.actions.githubusercontent.com", "aud": strict_url, "exp": now + 300, "iat": now, "nbf": now, "repository_id": "999000111", **extra}
    si = f"{b64u(json.dumps(hdr, separators=(',',':')).encode())}.{b64u(json.dumps(claims, separators=(',',':')).encode())}"
    sig = subprocess.check_output(["openssl", "dgst", "-sha256", "-sign", key_pem], input=si.encode())
    return f"{si}.{b64u(sig)}"

def post_result(tok, key):
    body = json.dumps({"image": "ubuntu-24.04", "key": key, "target": "x86_64-unknown-linux-gnu"}).encode()
    req = urllib.request.Request(f"{strict_url}/v1/ci/result", data=body, headers={"Authorization": f"Bearer {tok}", "Content-Type": "application/json"}, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            return r.status, r.read().decode()
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()

good_wf = "org/repo/.github/workflows/ci.yml@refs/heads/main"
unknown_key = "0" * 64

# P2-3: workflow_ref and event_name filters enforced strictly.
st, b = post_result(sign_rs256({"job_workflow_ref": good_wf, "event_name": "push"}), unknown_key)
assert st == 200 and json.loads(b)["state"] == "none", f"P2-3 matching workflow+event failed: {st} {b!r}"
for label, extra in [
    ("wrong_event", {"job_workflow_ref": good_wf, "event_name": "pull_request"}),
    ("wrong_workflow", {"job_workflow_ref": "org/repo/.github/workflows/other.yml@refs/heads/main", "event_name": "push"}),
    ("missing_claims", {}),
]:
    st, b = post_result(sign_rs256(extra), unknown_key)
    assert st == 403, f"P2-3 {label}: expected 403, got {st} ({b!r})"

# P2-6 & P2-8: real worker `box` is NOT in `--worker-url` allowlist -> 502 with generic public body (no `box` leak),
# while stderr log records the internal worker name.
st, b = post_result(sign_rs256({"job_workflow_ref": good_wf, "event_name": "push"}), key_a)
assert st == 502, f"P2-6 unmapped worker: expected 502, got {st} ({b!r})"
assert "box" not in b, f"P2-8 leaked worker name in public error body: {b!r}"
log_text = open(log_path).read()
assert "box" in log_text, f"P2-8 expected diagnostic with worker name on stderr log: {log_text!r}"
print("ok  P2-3, P2-6, P2-8: workflow/event filters, strict --worker-url allowlist, and generic public errors verified")
PY
kill "$strict_proxy_pid"; wait "$strict_proxy_pid" 2>/dev/null || true
