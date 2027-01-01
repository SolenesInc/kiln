#!/usr/bin/env bash
# kiln talks to an HTTPS server with a good certificate and to no other. Runs standalone or from tests/end-to-end.sh.
# Usage: tests/https-e2e.sh <kiln>
set -euo pipefail
kiln="$(realpath "$1")"
T="$(mktemp -d "${KILN_TEST_TMP:-${TMPDIR:-/tmp}}/kiln-https.XXXXXX")"; cd "$T"
pids=()
cleanup() {
  status=$?
  for p in "${pids[@]}"; do kill "$p" 2>/dev/null || true; done
  if [ $status = 0 ]; then rm -f "$T"/*; cd /; rmdir "$T"; else echo "FAILED. The logs are in $T" >&2; fi
}
trap cleanup EXIT
python="$(python3 -c 'import sys; print(sys.executable)')"

day() { date -u -d "$1 day" +%Y%m%d%H%M%SZ; }
authority() { # authority <name>
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$1.key" -out "$1.pem" -subj "/CN=$1" -days 2 \
    -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign 2>/dev/null
}
cat >ca.conf <<'CONF'
[ca]
default_ca = test
[test]
database = issued
new_certs_dir = .
rand_serial = yes
default_md = sha256
policy = any
[any]
commonName = supplied
CONF
certificate() { # certificate <name> <authority> <extensions> <from> <to> [key options]
  local name="$1" by="$2" extensions="$3" from="$4" to="$5" subject=localhost; shift 5
  [ "$name" != middle ] || subject=middle        # an authority with its leaf's subject looks like a self-signed leaf
  [ $# -gt 0 ] || set -- -newkey ec -pkeyopt ec_paramgen_curve:P-256
  openssl req -new "$@" -nodes -keyout "$name.key" -out "$name.csr" -subj "/CN=$subject" 2>/dev/null
  printf '%b\n' "$extensions" >"$name.ext"
  : >issued; : >issued.attr
  openssl ca -batch -config ca.conf -in "$name.csr" -cert "$by.pem" -keyfile "$by.key" -startdate "$from" -enddate "$to" \
    -extfile "$name.ext" -out "$name.pem" 2>/dev/null
}
localhost='basicConstraints=CA:FALSE\nsubjectAltName=DNS:localhost'
authority trusted; authority stranger
certificate middle trusted 'basicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign' "$(day -1)" "$(day +1)"
certificate good trusted "$localhost" "$(day -1)" "$(day +1)"
certificate good-rsa trusted "$localhost" "$(day -1)" "$(day +1)" -newkey rsa:2048
certificate good-chain middle "$localhost" "$(day -1)" "$(day +1)"
certificate expired trusted "$localhost" "$(day -2)" "$(day -1)"
certificate early trusted "$localhost" "$(day +1)" "$(day +2)"
certificate other-host trusted 'basicConstraints=CA:FALSE\nsubjectAltName=DNS:example.org' "$(day -1)" "$(day +1)"
certificate no-host trusted 'basicConstraints=CA:FALSE' "$(day -1)" "$(day +1)"
certificate unknown-authority stranger "$localhost" "$(day -1)" "$(day +1)"
cp good-chain.key bare-chain.key; cp good-chain.pem bare-chain.pem
cat middle.pem >>good-chain.pem

cat >server.py <<'PY'
import http.server, ssl, sys, threading
class Empty(http.server.BaseHTTPRequestHandler):
    def do_GET(self): self.send_error(404)
    def log_message(self, *a): pass
for name in sys.argv[1:]:
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); context.minimum_version = ssl.TLSVersion.TLSv1_3
    context.load_cert_chain(f"{name}.pem", f"{name}.key")
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Empty)
    server.socket = context.wrap_socket(server.socket, server_side=True, do_handshake_on_connect=False)
    threading.Thread(target=server.serve_forever).start()
    print(name, server.server_port)
print("ready", flush=True)
PY
"$python" server.py good good-rsa good-chain bare-chain expired early other-host no-host unknown-authority >ports 2>server.log & pids+=("$!")
for _ in $(seq 200); do grep -qs ready ports && break; sleep 0.05; done
grep -q ready ports

# The server answers 404 to a kiln that reaches it. kiln sees an /etc/ssl that holds the first test authority and nothing else.
while read -r name port; do
  [ "$name" != ready ] || break
  out="$(KILN_HOME="$T/none" KILN_SERVER="https://localhost:$port" KILN_ADMIN_TOKEN=test timeout 20 \
    bwrap --dev-bind / / --tmpfs /etc/ssl --ro-bind "$T/trusted.pem" /etc/ssl/cert.pem "$kiln" status 2>&1 </dev/null || true)"
  case "$name" in good*) want="HTTP status 404" ;; *) want="TLS certificate verification failed" ;; esac
  case "$out" in *"$want"*) ;; *) echo "$name: expected '$want', got: $out" >&2; exit 1 ;; esac
done <ports
echo "ok  kiln reaches an HTTPS server with a good certificate, and refuses expired, early, wrong-host and unknown ones"
