#!/usr/bin/env bash
# End-to-end tunnel tests in isolated network namespaces (client, worker, server, two NATs, plus same-LAN client).
# Usage: tests/tunnel-e2e.sh <kiln> <images folder>
set -euo pipefail

if [ "${1:-}" != "--in-ns" ]; then
  if unshare -Urn true 2>/dev/null; then
    exec unshare -Urn bash "$0" --in-ns "$@"
  elif sudo -n unshare -n true 2>/dev/null; then
    exec sudo -n unshare -n bash "$0" --in-ns --drop-uid "$(id -u)" --drop-gid "$(id -g)" "$@"
  else
    echo "tunnel-e2e: network namespaces require unprivileged user namespaces (unshare -Urn) or passwordless sudo; refusing to skip tunnel tests" >&2
    exit 1
  fi
fi

shift # --in-ns
drop_uid=""; drop_gid=""
if [ "${1:-}" = "--drop-uid" ]; then
  drop_uid="$2"; drop_gid="$4"; shift 4
fi

kiln="$(realpath "$1")"; images="$(realpath "$2")"; here="$(cd "$(dirname "$0")/.." && pwd)"
helper="$(dirname "$kiln")/kiln-net"
[ -x "$helper" ] || { echo "tunnel-e2e: expected kiln-net beside $kiln" >&2; exit 1; }

T="$(mktemp -d "${KILN_TEST_TMP:-${TMPDIR:-/tmp}}/kiln-tun-e2e.XXXXXX")"
if [ -n "$drop_uid" ]; then chown "$drop_uid:$drop_gid" "$T"; fi
pids=()
ns_pids=()

cleanup() {
  status=$?
  [ -n "${serve_pid:-}" ] && kill -CONT "$serve_pid" 2>/dev/null || true
  for p in "${pids[@]}"; do kill "$p" 2>/dev/null || true; done
  for p in "${ns_pids[@]}"; do kill "$p" 2>/dev/null || true; done
  wait 2>/dev/null || true
  if [ "$status" = 0 ]; then
    rm -rf "$T"
  else
    echo "TUNNEL E2E FAILED. Logs in $T" >&2
    for lf in "$T"/*.log; do
      [ -f "$lf" ] || continue
      echo "=== $lf ===" >&2
      tail -n 20 "$lf" >&2
    done
  fi
}
trap cleanup EXIT

python="$(python3 -c 'import sys; print(sys.executable)')"
image_id="$(cd "$here/image" && LC_ALL=C && sha256sum build.sh ubuntu-24.04.lock bin/* | sha256sum | cut -c1-16)"
if [ -d "$images/ubuntu-24.04-$image_id" ]; then image="$images/ubuntu-24.04-$image_id"; else image="$(echo "$images"/ubuntu-*)"; fi
rust="$(echo "$image"/opt/rust-*)"
plain_path="$rust/bin:/usr/bin:/bin"

# Run a command inside namespace $1 (s|c|w|lan|i|nc|nw) as the unprivileged user when using sudo.
# Uses `exec` when called in a background subshell `( in_ns ... ) &`? Better: provide `in_ns_bg` for background daemons
# so `$!` is the actual daemon PID (nsenter without --fork execs its target in place).
in_ns() {
  local pid="$1"; shift
  if [ -n "$drop_uid" ]; then
    nsenter -t "$pid" -n setpriv --reuid "$drop_uid" --regid "$drop_gid" --init-groups env HOME="$T/home" PATH="$PATH" "$@"
  else
    nsenter -t "$pid" -n "$@"
  fi
}
in_ns_exec() {
  local pid="$1"; shift
  if [ -n "$drop_uid" ]; then
    exec nsenter -t "$pid" -n setpriv --reuid "$drop_uid" --regid "$drop_gid" --init-groups env HOME="$T/home" PATH="$PATH" "$@"
  else
    exec nsenter -t "$pid" -n "$@"
  fi
}
in_ns_root() { local pid="$1"; shift; nsenter -t "$pid" -n "$@"; }

ok() { echo "ok  tunnel: $*"; }
has() { grep -qF -- "$1" "$T/out" || { echo "expected: $1" >&2; echo "--- got:" >&2; cat "$T/out" >&2; return 1; }; }
lacks() { ! grep -qF -- "$1" "$T/out" || { echo "did not expect: $1" >&2; echo "--- got:" >&2; cat "$T/out" >&2; return 1; }; }
until_true() { for _ in $(seq 1 250); do "$@" >/dev/null 2>&1 && return 0; sleep 0.1; done; echo "never came true: $*" >&2; return 1; }

# 1. Create isolated network namespaces: internet bridge (i), server (s), client NAT (nc), worker NAT (nw),
#    client (c), worker (w), and same-LAN client (lan, sharing w's LAN behind nw).
mkns() { unshare -n sleep 3600 >/dev/null 2>&1 & echo "$!"; }
ns_i="$(mkns)"; ns_s="$(mkns)"; ns_nc="$(mkns)"; ns_nw="$(mkns)"; ns_c="$(mkns)"; ns_w="$(mkns)"; ns_lan="$(mkns)"
ns_pids+=("$ns_i" "$ns_s" "$ns_nc" "$ns_nw" "$ns_c" "$ns_w" "$ns_lan")
# Wait until all child netns differ from ours.
self_net="$(readlink /proc/self/ns/net)"
for p in "$ns_i" "$ns_s" "$ns_nc" "$ns_nw" "$ns_c" "$ns_w" "$ns_lan"; do
  until_true bash -c "[ \"\$(readlink /proc/$p/ns/net 2>/dev/null)\" != \"$self_net\" ]"
  in_ns_root "$p" ip link set lo up
done

link_ns() {
  local p1="$1" n1="$2" p2="$3" n2="$4"
  ip link add "$n1" netns "$p1" type veth peer name "$n2" netns "$p2"
  in_ns_root "$p1" ip link set "$n1" up
  in_ns_root "$p2" ip link set "$n2" up
}

# Internet bridge in ns_i
in_ns_root "$ns_i" ip link add br0 type bridge
in_ns_root "$ns_i" ip link set br0 up

# Server in ns_s: 203.0.113.10/24
link_ns "$ns_s" wan "$ns_i" ps
in_ns_root "$ns_i" ip link set ps master br0
in_ns_root "$ns_s" ip addr add 203.0.113.10/24 dev wan

# Client NAT in ns_nc: wan 203.0.113.21/24, lan 192.168.1.1/24 -> ns_c 192.168.1.2/24
link_ns "$ns_nc" wan "$ns_i" pc
in_ns_root "$ns_i" ip link set pc master br0
link_ns "$ns_nc" lan "$ns_c" eth0
in_ns_root "$ns_nc" ip addr add 203.0.113.21/24 dev wan
in_ns_root "$ns_nc" ip addr add 192.168.1.1/24 dev lan
in_ns_root "$ns_c" ip addr add 192.168.1.2/24 dev eth0
in_ns_root "$ns_c" ip route add default via 192.168.1.1
in_ns_root "$ns_nc" sysctl -qw net.ipv4.ip_forward=1
in_ns_root "$ns_nc" nft -f - <<'NFT'
table ip k {
  chain post { type nat hook postrouting priority 100; oifname "wan" masquerade; }
  chain local_in { type filter hook input priority 0; policy drop; iifname "lan" accept; ct state established accept; ip protocol icmp accept; }
  chain through { type filter hook forward priority 0; policy drop; iifname "lan" accept; ct state established,related accept; }
}
NFT

# Worker NAT in ns_nw: wan 203.0.113.22/24, lan bridge wbr0 192.168.2.1/24 -> ns_w (192.168.2.2) & ns_lan (192.168.2.3)
link_ns "$ns_nw" wan "$ns_i" pw
in_ns_root "$ns_i" ip link set pw master br0
in_ns_root "$ns_nw" ip link add wbr0 type bridge
in_ns_root "$ns_nw" ip link set wbr0 up
link_ns "$ns_nw" pw_w "$ns_w" eth0
link_ns "$ns_nw" pw_l "$ns_lan" eth0
in_ns_root "$ns_nw" ip link set pw_w master wbr0
in_ns_root "$ns_nw" ip link set pw_l master wbr0
in_ns_root "$ns_nw" ip addr add 203.0.113.22/24 dev wan
in_ns_root "$ns_nw" ip addr add 192.168.2.1/24 dev wbr0
in_ns_root "$ns_w" ip addr add 192.168.2.2/24 dev eth0
in_ns_root "$ns_w" ip route add default via 192.168.2.1
in_ns_root "$ns_lan" ip addr add 192.168.2.3/24 dev eth0
in_ns_root "$ns_lan" ip route add default via 192.168.2.1
in_ns_root "$ns_nw" sysctl -qw net.ipv4.ip_forward=1
in_ns_root "$ns_nw" nft -f - <<'NFT'
table ip k {
  chain post { type nat hook postrouting priority 100; oifname "wan" masquerade; }
  chain local_in { type filter hook input priority 0; policy drop; iifname "wbr0" accept; ct state established accept; ip protocol icmp accept; }
  chain through { type filter hook forward priority 0; policy drop; iifname "wbr0" accept; ct state established,related accept; }
}
NFT

# Confirm NAT isolation: both sides reach server, neither side can reach the other directly.
in_ns "$ns_c" ping -c 1 -W 2 203.0.113.10 >/dev/null
in_ns "$ns_w" ping -c 1 -W 2 203.0.113.10 >/dev/null
! in_ns "$ns_c" ping -c 1 -W 1 192.168.2.2 >/dev/null 2>&1
! in_ns "$ns_w" ping -c 1 -W 1 192.168.1.2 >/dev/null 2>&1
ok "isolated client and worker namespaces behind separate NATs"

# Prepare directories, binaries, and zero-external-dep test project (compiles offline inside isolated NAT lab).
mkdir -p "$T/bin" "$T/data" "$T/worker/images" "$T/admin" "$T/client" "$T/plain" "$T/lan-client" "$T/home" "$T/cargo" "$T/p1/src" "$T/p2/src"
ln -s "$kiln" "$T/bin/kiln"
ln -s "$helper" "$T/bin/kiln-net"
cp "$here/bin/cargo" "$T/bin/cargo"
ln -s "$image" "$T/worker/images/"
if [ -n "$drop_uid" ]; then chown -R "$drop_uid:$drop_gid" "$T"; fi

export HOME="$T/home" CARGO_HOME="$T/cargo" CARGO_TERM_COLOR=never KILN=remote
admin="$(head -c 32 /dev/urandom | sha256sum | cut -d' ' -f1)"
SRV_URL="http://203.0.113.10:8080"

make_proj() {
  local dir="$1" name="$2" secret="$3"
  mkdir -p "$dir/src"
  (
    cd "$dir"
    git init -q .
    printf '/target/\n' >.gitignore
    printf 'image = "ubuntu-24.04"\n' >kiln.toml
    printf '[package]\nname = "%s"\nversion = "0.1.0"\nedition = "2021"\n' "$name" >Cargo.toml
    printf 'fn main() { println!("%s"); }\n' "$secret" >src/main.rs
  )
}
SRC_SECRET_DIRECT="KILN-C3-DIRECT-MARKER-7a91c0e2"
SRC_SECRET_RELAY="KILN-C3-RELAYED-SECRET-4b82d1f9"
make_proj "$T/p1" "tunapp" "$SRC_SECRET_DIRECT"
make_proj "$T/p2" "tunapp2" "KILN-CONCURRENT-BUILD-2"
if [ -n "$drop_uid" ]; then chown -R "$drop_uid:$drop_gid" "$T/p1" "$T/p2"; fi

# Raw TCP wire tap in ns_s: 203.0.113.10:8080 -> 127.0.0.1:18080.
# Records every single byte when $T/capture.on exists, so C3 verifies zero plaintext leakage on relayed builds.
(in_ns_exec "$ns_s" "$python" - "$T/server-capture.bin" "$T/capture.on" 2>"$T/tap.log" <<'PY'
import os, socket, sys, threading
cap_path, flag_path = sys.argv[1], sys.argv[2]
lock = threading.Lock()
def pipe(src, dst):
    try:
        while True:
            data = src.recv(65536)
            if not data:
                break
            if os.path.exists(flag_path):
                with lock:
                    with open(cap_path, "ab") as f:
                        f.write(data)
            dst.sendall(data)
    except OSError:
        pass
    finally:
        try: dst.shutdown(socket.SHUT_WR)
        except OSError: pass
        try: src.close()
        except OSError: pass
srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("203.0.113.10", 8080))
srv.listen(128)
while True:
    c, _ = srv.accept()
    try:
        u = socket.create_connection(("127.0.0.1", 18080), timeout=10)
        u.settimeout(None)
    except OSError:
        c.close()
        continue
    threading.Thread(target=pipe, args=(c, u), daemon=True).start()
    threading.Thread(target=pipe, args=(u, c), daemon=True).start()
PY
) &
tap_pid=$!; pids+=("$tap_pid")

# Start kiln server inside ns_s on 127.0.0.1:18080 with relay enabled and UDP QAD on 7840 (binds 0.0.0.0:7840).
start_srv() {
  local extra=("$@")
  (in_ns_exec "$ns_s" env KILN_ADMIN_TOKEN="$admin" "$T/bin/kiln" server --local yes --port 18080 --folder "$T/data" "${extra[@]}" 2>>"$T/server.log") &
  srv_pid=$!; pids+=("$srv_pid")
  until_true in_ns "$ns_s" curl -sf "$SRV_URL/"
}
start_srv --udp-port 7840

# Create team key and team address.
in_ns "$ns_s" env KILN_SERVER="$SRV_URL" KILN_HOME="$T/admin" "$T/bin/kiln" team >"$T/out"
TEAM_ADDR="$(awk '/^  http/{print $1; exit}' "$T/out")"
TEAM_PUB="${TEAM_ADDR#*#}"
[ "${#TEAM_PUB}" -eq 64 ]

# Join & approve tunnel-only worker "den" inside ns_w WITHOUT --listen (no tailnet -> loopback only, Beat.url == "").
(in_ns_exec "$ns_w" env KILN_HOME="$T/worker" "$T/bin/kiln" worker join "$TEAM_ADDR" --name den --jobs 2 --places 2 --least-cores 0 2>>"$T/worker.log") &
wrk_pid=$!; pids+=("$wrk_pid")
until_true bash -c "sed -n 's/.*kiln approve //p' '$T/worker.log' | grep -qE '^[0-9A-HJKMNP-TV-Z]{4}(-[0-9A-HJKMNP-TV-Z]{4}){3}\$'"
DEN_CODE="$(sed -n 's/.*kiln approve //p' "$T/worker.log" | tail -n 1)"
in_ns "$ns_s" env KILN_SERVER="$SRV_URL" KILN_HOME="$T/admin" KILN_ADMIN_TOKEN="$admin" "$T/bin/kiln" approve "$DEN_CODE" >/dev/null
status_has_den_tunnel() {
  in_ns "$ns_s" env KILN_SERVER="$SRV_URL" KILN_ADMIN_TOKEN="$admin" "$T/bin/kiln" status | grep -qE '^den[[:space:]]+[0-9]+ of [0-9]+[[:space:]]+[0-9]+[[:space:]]+tunnel'
}
until_true bash -c "grep -q 'tunnel connected to relay' '$T/worker.log'"
until_true status_has_den_tunnel
in_ns "$ns_s" env KILN_SERVER="$SRV_URL" KILN_ADMIN_TOKEN="$admin" "$T/bin/kiln" status >"$T/out"
has "den"; has "tunnel"; lacks "private network"
ok "worker without a private address joins, binds loopback only, and reports tunnel path"

# Join & approve tunnel client "lap" and plain client "plain-lap" inside ns_c.
in_ns "$ns_c" env KILN_HOME="$T/client" "$T/bin/kiln" join client "$TEAM_ADDR" --name lap >"$T/out"
LAP_CODE="$(sed -n 's/.*kiln approve //p' "$T/out" | tail -n 1)"
in_ns "$ns_s" env KILN_SERVER="$SRV_URL" KILN_HOME="$T/admin" KILN_ADMIN_TOKEN="$admin" "$T/bin/kiln" approve "$LAP_CODE" >/dev/null

in_ns "$ns_c" env KILN_HOME="$T/plain" "$T/bin/kiln" join client "$SRV_URL" --name plain-lap >"$T/out"
PLAIN_CODE="$(sed -n 's/.*kiln approve //p' "$T/out" | tail -n 1)"
in_ns "$ns_s" env KILN_SERVER="$SRV_URL" KILN_HOME="$T/admin" KILN_ADMIN_TOKEN="$admin" "$T/bin/kiln" approve "$PLAIN_CODE" >/dev/null

cargo_ns() {
  local ns="$1" khome="$2" proj="$3"; shift 3
  (cd "$proj" && in_ns "$ns" env KILN_HOME="$khome" PATH="$T/bin:$plain_path" cargo "$@") >"$T/out" 2>&1
}

# C10 part 1: plain client without tunnel capability MUST NEVER be offered tunnel-only worker "den".
cargo_ns "$ns_c" "$T/plain" "$T/p1" check
has "Kiln Building locally."
has "den requires a tunnel"
lacks "Building on den"
ok "worker without a private address is never offered to a client that cannot use a tunnel (C10)"

# C2 direct: build + cached build behind separate NATs with UDP allowed (server has --udp-port 7840).
cargo_ns "$ns_c" "$T/client" "$T/p1" build
has "        Kiln Building on den"
[ "$("$T/p1/target/debug/tunapp")" = "$SRC_SECRET_DIRECT" ]
in_ns "$ns_s" env KILN_SERVER="$SRV_URL" KILN_ADMIN_TOKEN="$admin" "$T/bin/kiln" log >"$T/out"
# Newest run is first row after header; verify it ran on den via direct path.
"$python" - "$T/out" <<'PY'
import sys
lines = [l for l in open(sys.argv[1]).read().splitlines() if l.strip()]
row = lines[1]
assert "lap" in row and "den" in row and "direct" in row, f"expected direct build in log row: {row!r}"
PY

# Cached build over direct path: remove target + client pieces so client actually fetches over tunnel.
rm -rf "$T/p1/target" "$T/client/pieces"
cargo_ns "$ns_c" "$T/client" "$T/p1" build
has "        Kiln Using cached build from den"
[ "$("$T/p1/target/debug/tunapp")" = "$SRC_SECRET_DIRECT" ]
in_ns "$ns_s" env KILN_SERVER="$SRV_URL" KILN_ADMIN_TOKEN="$admin" "$T/bin/kiln" log --json >"$T/out"
"$python" - "$T/out" <<'PY'
import json, sys
runs = json.load(open(sys.argv[1]))["runs"]
assert len(runs) >= 2
# The build lasts long enough to move to the direct path. A tunnel starts relayed and moves when the direct
# path is ready, so a cached fetch (20 MB in 137-184 ms here) can finish first: it must only use the tunnel.
assert runs[-2]["worker"] == "den" and runs[-2]["took"]["path"] == "direct", f"bad build run: {runs[-2]}"
assert runs[-1]["worker"] == "den" and runs[-1]["took"]["path"] in ("direct", "relayed"), f"bad cached run: {runs[-1]}"
PY

# Even after den holds the cached result, plain-lap MUST STILL never be offered den!
rm -rf "$T/p1/target"
cargo_ns "$ns_c" "$T/plain" "$T/p1" build
has "Kiln Building locally."
has "den requires a tunnel"
lacks "Using cached build from den"
ok "build and cached build over direct NAT-traversed tunnel succeed, and plain client still refused (C2 direct)"

# C2 UDP-blocked + C3 capture at the server: drop all UDP at client NAT, enable server wire capture.
in_ns_root "$ns_nc" nft insert rule ip k through meta l4proto udp drop
printf 'fn main() { println!("%s"); }\n' "$SRC_SECRET_RELAY" >"$T/p1/src/main.rs"
rm -rf "$T/p1/target" "$T/client/pieces" "$T/server-capture.bin"
touch "$T/capture.on"

cargo_ns "$ns_c" "$T/client" "$T/p1" build
has "        Kiln Building on den"
[ "$("$T/p1/target/debug/tunapp")" = "$SRC_SECRET_RELAY" ]
in_ns "$ns_s" env KILN_SERVER="$SRV_URL" KILN_ADMIN_TOKEN="$admin" "$T/bin/kiln" log >"$T/out"
"$python" - "$T/out" <<'PY'
import sys
lines = [l for l in open(sys.argv[1]).read().splitlines() if l.strip()]
row = lines[1]
assert "lap" in row and "den" in row and "relayed" in row, f"expected relayed build in log row: {row!r}"
PY

rm -rf "$T/p1/target" "$T/client/pieces"
cargo_ns "$ns_c" "$T/client" "$T/p1" build
has "        Kiln Using cached build from den"
[ "$("$T/p1/target/debug/tunapp")" = "$SRC_SECRET_RELAY" ]
in_ns "$ns_s" env KILN_SERVER="$SRV_URL" KILN_ADMIN_TOKEN="$admin" "$T/bin/kiln" log >"$T/out"
"$python" - "$T/out" <<'PY'
import sys
lines = [l for l in open(sys.argv[1]).read().splitlines() if l.strip()]
row = lines[1]
assert "lap" in row and "den" in row and "relayed" in row, f"expected relayed cached build in log row: {row!r}"
PY
rm -f "$T/capture.on"

# C3 capture assertion: server saw large relayed traffic and HTTP control paths, but ZERO source or binary secret bytes!
"$python" - "$T/server-capture.bin" "$SRC_SECRET_RELAY" "$T/p1/target/debug/tunapp" <<'PY'
import sys
cap = open(sys.argv[1], "rb").read()
secret = sys.argv[2].encode()
prog = open(sys.argv[3], "rb").read()
assert len(cap) > 100_000, f"expected >100 KB relayed traffic in capture, got {len(cap)} bytes"
assert b"/v1/asks" in cap and b"/relay" in cap, "capture did not record expected HTTP/relay wire traffic"
assert secret in prog, "control failed: expected secret string inside compiled binary"
assert secret not in cap, "PRIVACY BREACH: source/binary secret marker found in server relay capture!"
assert b"/w1/build" not in cap and b"src/main.rs" not in cap, "PRIVACY BREACH: plaintext worker HTTP path found in server relay capture!"
# Also verify no 4 KiB slice of the compiled binary's .text/.rodata appeared in the clear.
mid = prog[len(prog)//2 : len(prog)//2 + 4096]
assert len(mid) == 4096 and mid not in cap, "PRIVACY BREACH: 4 KiB binary slice found in server relay capture!"
PY

# Restore UDP on client NAT.
in_ns_root "$ns_nc" nft flush chain ip k through
in_ns_root "$ns_nc" nft add rule ip k through iifname "lan" accept
in_ns_root "$ns_nc" nft add rule ip k through ct state established,related accept
ok "UDP-blocked build and cached build use relayed path, and server capture contains zero source or binary content (C2 relayed + C3 capture)"

# F7: two cargo commands at once through tunnels from the same client (sharing one net.key).
rm -rf "$T/p1/target" "$T/p2/target"
(cd "$T/p1" && in_ns "$ns_c" env KILN_HOME="$T/client" PATH="$T/bin:$plain_path" cargo build >"$T/conc1.out" 2>&1) & c1=$!
(cd "$T/p2" && in_ns "$ns_c" env KILN_HOME="$T/client" PATH="$T/bin:$plain_path" cargo build >"$T/conc2.out" 2>&1) & c2=$!
wait "$c1" "$c2"
grep -qE 'Kiln (Building on|Using cached build from) den' "$T/conc1.out" || { cat "$T/conc1.out" >&2; exit 1; }
grep -qE 'Kiln (Building on|Using cached build from) den' "$T/conc2.out" || { cat "$T/conc2.out" >&2; exit 1; }
[ "$("$T/p2/target/debug/tunapp2")" = "KILN-CONCURRENT-BUILD-2" ]
ok "two concurrent cargo commands succeed through tunnels with one client network key (F7)"

# C3 hostile server: tampers with Turn.url (hostile non-tailnet private URL) AND Turn.pass (offers worker without a valid pass).
# 1) Stand-in proxy on 203.0.113.10:8081 forwarding to 127.0.0.1:18080 (including WebSocket /relay upgrades),
#    corrupting Turn.url or Turn.pass on /v1/asks according to $T/mitm-mode.txt.
(in_ns_exec "$ns_s" "$python" - "$T/mitm-mode.txt" 2>"$T/mitm.log" <<'PY'
import http.server, json, os, socket, socketserver, sys, threading, urllib.error, urllib.request
mode_path = sys.argv[1]
upstream = "http://127.0.0.1:18080"
class ThreadedHTTPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True
class Mitm(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def _splice_relay(self):
        u = socket.create_connection(("127.0.0.1", 18080), timeout=10)
        u.settimeout(None)
        req_lines = [f"{self.command} {self.path} {self.request_version}\r\n"]
        for k, v in self.headers.items():
            req_lines.append(f"{k}: {v}\r\n")
        req_lines.append("\r\n")
        u.sendall("".join(req_lines).encode("latin-1"))
        c = self.connection
        c.settimeout(None)
        def copy(src, dst):
            try:
                while True:
                    d = src.recv(65536)
                    if not d: break
                    dst.sendall(d)
            except OSError:
                pass
            finally:
                try: dst.shutdown(socket.SHUT_WR)
                except OSError: pass
        t1 = threading.Thread(target=copy, args=(c, u), daemon=True)
        t2 = threading.Thread(target=copy, args=(u, c), daemon=True)
        t1.start(); t2.start()
        t1.join(); t2.join()
        u.close()
        self.close_connection = True
    def _fwd(self):
        if self.headers.get("Upgrade") or self.path.startswith("/relay"):
            self._splice_relay()
            return
        n = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(n) if n else b""
        headers = {k: v for k, v in self.headers.items() if k.lower() in ("authorization", "content-type")}
        req = urllib.request.Request(upstream + self.path, data=(body if self.command != "GET" else None), method=self.command, headers=headers)
        try:
            with urllib.request.urlopen(req, timeout=10) as r:
                status, rbody, ctype = r.status, r.read(), r.headers.get("Content-Type", "application/json")
        except urllib.error.HTTPError as e:
            status, rbody, ctype = e.code, e.read(), e.headers.get("Content-Type", "application/json")
        mode = open(mode_path).read().strip() if os.path.exists(mode_path) else ""
        if status == 200 and self.path.startswith("/v1/asks") and not self.path.endswith("/done"):
            if mode == "bad_pass":
                doc = json.loads(rbody.decode())
                if doc.get("worker") == "den" and doc.get("pass"):
                    doc["pass"] = "0" * 128
                    rbody = json.dumps(doc).encode()
            elif mode == "bad_private_url":
                doc = json.loads(rbody.decode())
                if doc.get("worker") == "den":
                    doc["url"] = "http://203.0.113.10:8083"
                    rbody = json.dumps(doc).encode()
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(rbody)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(rbody)
        self.close_connection = True
    def do_GET(self): self._fwd()
    def do_POST(self): self._fwd()
    def do_DELETE(self): self._fwd()
    def log_message(self, *args): pass
ThreadedHTTPServer(("203.0.113.10", 8081), Mitm).serve_forever()
PY
) &
mitm_pid=$!; pids+=("$mitm_pid")
until_true in_ns "$ns_s" curl -sf http://203.0.113.10:8081/

# Copy client home to point at MITM proxy (keeping same key, net.key, team, name).
cp -a "$T/client" "$T/client-mitm"
printf 'http://203.0.113.10:8081\n' >"$T/client-mitm/server"
rm -f "$T/client-mitm/relay.json"

# C3 hostile private-path redirect: give client a real point-to-point tailnet interface (100.64.0.9/32)
# and have the hostile server offer url="http://203.0.113.10:8083" where a trap listener waits.
# The client must NOT touch the trap listener and must build over den's encrypted tunnel instead.
(in_ns_exec "$ns_s" "$python" - "$T/trap-hits.txt" 2>"$T/trap.log" <<'PY'
import socket, sys
hits_path = sys.argv[1]
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("203.0.113.10", 8083))
s.listen(16)
while True:
    c, addr = s.accept()
    with open(hits_path, "a") as f:
        f.write(f"HIT {addr}\n")
    try:
        c.sendall(b"HTTP/1.1 500 Trap\r\nContent-Length: 0\r\n\r\n")
    except OSError:
        pass
    c.close()
PY
) &
trap_pid=$!; pids+=("$trap_pid")
until_true in_ns "$ns_s" "$python" -c 'import socket; s=socket.create_connection(("203.0.113.10",8083),1); s.close()'
rm -f "$T/trap-hits.txt"
in_ns_root "$ns_c" ip tuntap add dev tailscale0 mode tun
in_ns_root "$ns_c" ip link set tailscale0 up
in_ns_root "$ns_c" ip addr add 100.64.0.9/32 dev tailscale0
printf 'bad_private_url\n' >"$T/mitm-mode.txt"
printf 'fn main() { println!("hostile-private-url-test"); }\n' >"$T/p1/src/main.rs"
rm -rf "$T/p1/target" "$T/client-mitm/net"
cargo_ns "$ns_c" "$T/client-mitm" "$T/p1" build
has "        Kiln Building on den"
[ "$("$T/p1/target/debug/tunapp")" = "hostile-private-url-test" ]
if [ -s "$T/trap-hits.txt" ]; then
  echo "PRIVACY BREACH: client connected to hostile non-tailnet private URL!" >&2
  cat "$T/trap-hits.txt" >&2
  exit 1
fi
in_ns_root "$ns_c" ip link del tailscale0
kill "$trap_pid"; wait "$trap_pid" 2>/dev/null || true
ok "hostile server naming a non-tailnet private URL to a tailnet client gets zero connections (C3 private URL)"

printf 'bad_pass\n' >"$T/mitm-mode.txt"
printf 'fn main() { println!("hostile-pass-test"); }\n' >"$T/p1/src/main.rs"
rm -rf "$T/p1/target"
cargo_ns "$ns_c" "$T/client-mitm" "$T/p1" build
has "Kiln Leaving den: the pass does not match this team. Reassigning."
has "Kiln Building locally."
lacks "Kiln Building on den"
# C10 part 2: kiln status MUST show the unreachable worker reason and retry window!
in_ns "$ns_s" env KILN_SERVER="$SRV_URL" KILN_ADMIN_TOKEN="$admin" "$T/bin/kiln" status >"$T/out"
has "lap cannot reach den: the pass does not match this team. Next try in"
in_ns "$ns_s" env KILN_SERVER="$SRV_URL" KILN_ADMIN_TOKEN="$admin" "$T/bin/kiln" status --verbose >"$T/out"
has "lap cannot reach den: the pass does not match this team. Next try in"
rm -f "$T/mitm-mode.txt"
kill "$mitm_pid"; wait "$mitm_pid" 2>/dev/null || true
ok "hostile server offering a worker without a valid pass is refused and kiln status shows the reason (C3 + C10)"

# Result key verification: client names ?key=<expected> on GET /w1/result, and worker refuses a mismatched ticket with 403!
# Fetch a real held ticket for p2 from the server, then call GET /w1/result?key=<wrong> directly against worker den's loopback port.
den_port="$(sed -n 's/.*worker listening on 127\.0\.0\.1:\([0-9]*\).*/\1/p' "$T/worker.log" | tail -n 1)"
[ -n "$den_port" ]
p2_key="$(cd "$T/p2" && in_ns "$ns_c" env PATH="$T/bin:$plain_path" "$T/bin/kiln" debug-key build)"
in_ns "$ns_s" env KILN_ADMIN_TOKEN="$admin" "$python" - "$T/data/kiln.sqlite" "$SRV_URL" "$T/client/key" "$p2_key" "$den_port" "$ns_w" <<'PY'
import json, sqlite3, subprocess, sys, urllib.request
db_path, srv, cli_key_path, p2_key, den_port, ns_w = sys.argv[1:7]
# Clear unreached from MITM test so lap can ask den.
db = sqlite3.connect(db_path)
db.execute("DELETE FROM unreached WHERE machine = 'lap'")
db.commit()
db.close()
tok = open(cli_key_path).read().strip()
ask = {
    "key": p2_key, "worktree": "/wt", "profile": "dev", "target": "x86_64-unknown-linux-gnu",
    "image": "ubuntu-24.04", "rust": "1.100.0", "command": "cargo build",
    "here": False, "cores": 2, "load": 0.0, "mode": "debug", "tunnels": True,
}
# Read actual rust version from worker beat in sqlite.
db = sqlite3.connect(db_path)
beat = json.loads(db.execute("SELECT beat FROM workers WHERE name = 'den'").fetchone()[0])
db.close()
ask["rust"] = beat["rusts"][0]
req = urllib.request.Request(srv + "/v1/asks", data=json.dumps(ask).encode(), method="POST",
                             headers={"Authorization": "Bearer " + tok, "Content-Type": "application/json"})
turn = json.loads(urllib.request.urlopen(req, timeout=10).read().decode())
assert turn["state"] == "held" and turn["ticket"], f"expected held turn for p2, got {turn}"
ticket = turn["ticket"]
wrong_key = "f" * 64
# Matching key returns 200; wrong key returns 403!
def probe(q):
    out = subprocess.check_output([
        "nsenter", "-t", ns_w, "-n", "curl", "-sS", "-o", "/dev/null", "-w", "%{http_code}",
        "-H", f"Authorization: Bearer {ticket}", f"http://127.0.0.1:{den_port}/w1/result?key={q}"
    ], text=True)
    return out.strip()
assert probe(p2_key) == "200", f"expected 200 for matching key"
assert probe(wrong_key) == "403", f"expected 403 for mismatched key"
# Clean up ask.
del_req = urllib.request.Request(f"{srv}/v1/asks/{turn['ask']}", method="DELETE", headers={"Authorization": "Bearer " + tok})
urllib.request.urlopen(del_req, timeout=10).read()
PY
ok "worker refuses GET /w1/result when client-named key does not match the ticket's address"

# D7: two machines on one LAN (ns_lan 192.168.2.3 and ns_w 192.168.2.2), server WITHOUT a UDP port -> direct!
prev_conn="$(grep -c 'tunnel connected to relay' "$T/worker.log" || true)"
kill "$srv_pid"; wait "$srv_pid" 2>/dev/null || true
start_srv   # NO --udp-port!
# Wait for worker den to reconnect its tunnel to the restarted server.
den_reconnected() {
  [ "$(grep -c 'tunnel connected to relay' "$T/worker.log" 2>/dev/null || true)" -gt "$prev_conn" ] && status_has_den_tunnel
}
until_true den_reconnected
# Join & approve lan-lap inside ns_lan (same LAN as den).
in_ns "$ns_lan" env KILN_HOME="$T/lan-client" "$T/bin/kiln" join client "$TEAM_ADDR" --name lan-lap >"$T/out"
LAN_CODE="$(sed -n 's/.*kiln approve //p' "$T/out" | tail -n 1)"
in_ns "$ns_s" env KILN_SERVER="$SRV_URL" KILN_HOME="$T/admin" KILN_ADMIN_TOKEN="$admin" "$T/bin/kiln" approve "$LAN_CODE" >/dev/null

# Verify /v1/relay reports udp_port == 0 now.
in_ns "$ns_lan" curl -sf -H "Authorization: Bearer $(cat "$T/lan-client/key")" "$SRV_URL/v1/relay" >"$T/out"
has '"udp_port":0'

printf 'fn main() { println!("d7-same-lan-no-udp-port"); }\n' >"$T/p1/src/main.rs"
rm -rf "$T/p1/target" "$T/lan-client/pieces"
cargo_ns "$ns_lan" "$T/lan-client" "$T/p1" build
has "        Kiln Building on den"
in_ns "$ns_s" env KILN_SERVER="$SRV_URL" KILN_ADMIN_TOKEN="$admin" "$T/bin/kiln" log --json >"$T/out"
"$python" - "$T/out" <<'PY'
import json, sys
runs = json.load(open(sys.argv[1]))["runs"]
last = runs[-1]
assert last["machine"] == "lan-lap" and last["worker"] == "den", f"unexpected run: {last}"
assert last["took"]["path"] == "direct", f"expected D7 same-LAN direct path without server UDP port, got {last['took']}"
PY
ok "two machines on one LAN connect directly even when the server has no UDP port (D7)"

# Interrupt while tunnel is opening: stopping den's kiln-net serve and sending SIGINT during dial
# must DELETE the ask on the server immediately (not leave the build holding a place for 30 s).
serve_pid="$("$python" - "$wrk_pid" <<'PY'
import os, sys
root = int(sys.argv[1])
children = {}
for name in os.listdir("/proc"):
    if not name.isdigit(): continue
    try:
        stat = open(f"/proc/{name}/stat").read()
        rparen = stat.rfind(")")
        comm = stat[stat.find("(")+1:rparen]
        ppid = int(stat[rparen+2:].split()[1])
        children.setdefault(ppid, []).append((int(name), comm))
    except OSError:
        pass
stack = [root]
found = ""
while stack:
    cur = stack.pop()
    for pid, comm in children.get(cur, []):
        if comm == "kiln-net":
            found = str(pid)
            break
        stack.append(pid)
    if found: break
print(found)
PY
)"
[ -n "$serve_pid" ] || { echo "could not locate den's kiln-net serve child under $wrk_pid" >&2; exit 1; }
kill -STOP "$serve_pid"
printf 'fn main() { println!("interrupt-during-dial"); }\n' >"$T/p1/src/main.rs"
rm -rf "$T/p1/target"
(cd "$T/p1" && in_ns_exec "$ns_lan" env KILN_HOME="$T/lan-client" PATH="$T/bin:$plain_path" "$T/bin/cargo" build >"$T/int.out" 2>&1) &
cli_int_pid=$!
status_has_lan_build() {
  in_ns "$ns_s" curl -sf -H "Authorization: Bearer $admin" "$SRV_URL/v1/status" | "$python" -c 'import json,sys; d=json.load(sys.stdin); sys.exit(0 if any(b["machine"]=="lan-lap" for b in d["builds"]) else 1)'
}
until_true status_has_lan_build
kill -INT "$cli_int_pid"
wait "$cli_int_pid" 2>/dev/null || true
kill -CONT "$serve_pid"
in_ns "$ns_s" curl -sf -H "Authorization: Bearer $admin" "$SRV_URL/v1/status" >"$T/out"
"$python" - "$T/out" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
left = [b for b in d["builds"] if b["machine"] == "lan-lap"]
assert not left, f"build lingered on server after SIGINT during tunnel dial: {left}"
PY
ok "SIGINT while a tunnel is opening deletes the ask from the server at once"

# Routed tailnet (container/WSL case): client namespace has a route to 100.64.50.0/24 with NO tailnet
# interface of its own. Worker tn listens on 100.64.50.2:4380 AND accepts tunnels:
#   - a plain client (no team key) builds over the routed 100.64.50.2:4380 private path;
#   - a team client (can use tunnels, no tailnet interface) skips 100.64.50.2:4380 and takes the tunnel.
kill "$wrk_pid"; wait "$wrk_pid" 2>/dev/null || true
in_ns "$ns_s" env KILN_SERVER="$SRV_URL" KILN_ADMIN_TOKEN="$admin" "$T/bin/kiln" revoke den >/dev/null
in_ns_root "$ns_w" ip addr add 100.64.50.2/24 dev eth0
in_ns_root "$ns_lan" ip route add 100.64.50.0/24 via 192.168.2.2
mkdir -p "$T/tn-worker/images" "$T/lan-plain"
ln -s "$image" "$T/tn-worker/images/"
if [ -n "$drop_uid" ]; then chown -R "$drop_uid:$drop_gid" "$T/tn-worker" "$T/lan-plain"; fi
(in_ns_exec "$ns_w" env KILN_HOME="$T/tn-worker" "$T/bin/kiln" worker join "$TEAM_ADDR" --name tn --listen 100.64.50.2:4380 --jobs 1 --places 1 --least-cores 0 2>>"$T/tn-worker.log") &
tn_pid=$!; pids+=("$tn_pid")
until_true bash -c "sed -n 's/.*kiln approve //p' '$T/tn-worker.log' | grep -qE '^[0-9A-HJKMNP-TV-Z]{4}(-[0-9A-HJKMNP-TV-Z]{4}){3}\$'"
TN_CODE="$(sed -n 's/.*kiln approve //p' "$T/tn-worker.log" | tail -n 1)"
in_ns "$ns_s" env KILN_SERVER="$SRV_URL" KILN_HOME="$T/admin" KILN_ADMIN_TOKEN="$admin" "$T/bin/kiln" approve "$TN_CODE" >/dev/null
status_has_tn_both() {
  in_ns "$ns_s" env KILN_SERVER="$SRV_URL" KILN_ADMIN_TOKEN="$admin" "$T/bin/kiln" status >"$T/st" && grep -q 'tn.*private network, tunnel' "$T/st"
}
until_true status_has_tn_both

in_ns "$ns_lan" env KILN_HOME="$T/lan-plain" "$T/bin/kiln" join client "$SRV_URL" --name lan-plain >"$T/out"
LP_CODE="$(sed -n 's/.*kiln approve //p' "$T/out" | tail -n 1)"
in_ns "$ns_s" env KILN_SERVER="$SRV_URL" KILN_HOME="$T/admin" KILN_ADMIN_TOKEN="$admin" "$T/bin/kiln" approve "$LP_CODE" >/dev/null

printf 'fn main() { println!("routed-tailnet-plain"); }\n' >"$T/p1/src/main.rs"
rm -rf "$T/p1/target"
cargo_ns "$ns_lan" "$T/lan-plain" "$T/p1" build
has "        Kiln Building on tn"
[ "$("$T/p1/target/debug/tunapp")" = "routed-tailnet-plain" ]
in_ns "$ns_s" env KILN_SERVER="$SRV_URL" KILN_ADMIN_TOKEN="$admin" "$T/bin/kiln" log --json >"$T/out"
"$python" - "$T/out" <<'PY'
import json, sys
last = json.load(open(sys.argv[1]))["runs"][-1]
assert last["machine"] == "lan-plain" and last["worker"] == "tn", f"unexpected run: {last}"
assert last["took"]["path"] == "private", f"expected plain client over routed tailnet to use private path, got {last['took']}"
PY

printf 'fn main() { println!("routed-tailnet-team"); }\n' >"$T/p1/src/main.rs"
rm -rf "$T/p1/target" "$T/lan-client/pieces"
cargo_ns "$ns_lan" "$T/lan-client" "$T/p1" build
has "        Kiln Building on tn"
[ "$("$T/p1/target/debug/tunapp")" = "routed-tailnet-team" ]
in_ns "$ns_s" env KILN_SERVER="$SRV_URL" KILN_ADMIN_TOKEN="$admin" "$T/bin/kiln" log --json >"$T/out"
"$python" - "$T/out" <<'PY'
import json, sys
last = json.load(open(sys.argv[1]))["runs"][-1]
assert last["machine"] == "lan-lap" and last["worker"] == "tn", f"unexpected run: {last}"
assert last["took"]["path"] in ("direct", "relayed"), f"expected team client without tailnet interface to use tunnel, got {last['took']}"
PY
kill "$tn_pid"; wait "$tn_pid" 2>/dev/null || true
ok "routed 100.64/10 without tailnet interface: plain client uses private route and team client uses tunnel"

# Compatibility: older server (Joined.net == false) + worker without a private address -> stops clearly.
(in_ns_exec "$ns_s" "$python" - 2>"$T/old-srv.log" <<'PY'
import http.server, json
class OldSrv(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200); self.end_headers(); self.wfile.write(b"kiln\n")
    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        if n: self.rfile.read(n)
        body = json.dumps({"approved": True, "code": ""}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *args): pass
http.server.HTTPServer(("203.0.113.10", 8082), OldSrv).serve_forever()
PY
) &
old_srv_pid=$!; pids+=("$old_srv_pid")
until_true in_ns "$ns_s" curl -sf http://203.0.113.10:8082/
mkdir -p "$T/old-worker/images"
ln -s "$image" "$T/old-worker/images/"
if [ -n "$drop_uid" ]; then chown -R "$drop_uid:$drop_gid" "$T/old-worker"; fi
if in_ns "$ns_w" env KILN_HOME="$T/old-worker" "$T/bin/kiln" worker join "http://203.0.113.10:8082#$TEAM_PUB" --name old-w --jobs 1 --places 1 --least-cores 0 >"$T/out" 2>&1; then
  echo "expected worker without private address to stop against older server" >&2
  cat "$T/out" >&2
  exit 1
fi
has "server is too old to support tunnels"
kill "$old_srv_pid"; wait "$old_srv_pid" 2>/dev/null || true
ok "worker without a private address stops clearly against an older server (Compatibility)"

# Clean stop of worker and server before exiting namespace.
kill "$wrk_pid" "$srv_pid" "$tap_pid" 2>/dev/null || true
wait "$wrk_pid" "$srv_pid" "$tap_pid" 2>/dev/null || true
