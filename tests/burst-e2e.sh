#!/usr/bin/env bash
# Twelve new projects ask at once, on a server that remembers a busy day. Runs standalone or from tests/end-to-end.sh.
# Usage: tests/burst-e2e.sh <kiln> <images folder>
set -euo pipefail
kiln="$(realpath "$1")"; images="$(realpath "$2")"; here="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d "${KILN_TEST_TMP:-${TMPDIR:-/tmp}}/kiln-burst-e2e.XXXXXX")"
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
server_port="$(free_port)"; worker_port="$(free_port)"
export KILN_SERVER="http://127.0.0.1:$server_port"
admin="$(head -c 32 /dev/urandom | sha256sum | cut -d' ' -f1)"
image_id="$(cd "$here/image" && LC_ALL=C && sha256sum build.sh ubuntu-24.04.lock bin/* | sha256sum | cut -c1-16)"
if [ -d "$images/ubuntu-24.04-$image_id" ]; then image="$images/ubuntu-24.04-$image_id"; else image="$(echo "$images"/ubuntu-*)"; fi
rust="$(echo "$image"/opt/rust-*)"
mkdir -p "$T/bin" "$T/data" "$T/worker/images" "$T/home"
ln -s "$kiln" "$T/bin/kiln"; cp "$here/bin/cargo" "$T/bin/cargo"; ln -s "$image" "$T/worker/images/"
export CARGO_HOME="$T/cargo" CARGO_TERM_COLOR=never HOME="$T/home"
unset RUSTFLAGS KILN_HOME

start_server() { KILN_ADMIN_TOKEN="$admin" "$kiln" server --local yes --relay off --port "$server_port" --folder "$T/data" 2>>"$T/server.log" & server=$!; pids+=("$server"); until_true curl -sf "$KILN_SERVER/"; }
approve() { KILN_ADMIN_TOKEN="$admin" "$kiln" approve "$1" >/dev/null; }

# What a live server remembered of one day (1 January 2027): 8,854 finished builds whose asks have 17 kB each, and
# 75,000 compiled crates. The server makes its tables, and then the day is put into them.
start_server; kill "$server"; wait "$server" 2>/dev/null || true
"$python" - "$T/data/kiln.sqlite" <<'E'
import json, sqlite3, sys, time
db = sqlite3.connect(sys.argv[1]); now = int(time.time() * 1000)
crates = [{"name": f"crate-{i}", "id": f"{i:064x}", "size": 50000, "files": ""} for i in range(130)]
ask = json.dumps({"key": "0" * 64, "worktree": "/old", "profile": "debug", "target": "x86_64-unknown-linux-gnu", "image": "ubuntu-24.04", "rust": "1.90.0", "command": "cargo build", "here": False, "cores": 8, "load": 0.0, "mode": "debug", "crates": crates})
ask = ask.ljust(17000)
day = range(1, 8855)
at = lambda i: now - i * 9000
db.executemany("INSERT INTO builds(id, zone, image, key, home, worker, machine, command, state, why, since, ask, fresh, lost_by, expected_ms, work_ms) VALUES(?, 'own', 'old', ?, 'old', 'old', 'old', 'cargo build', ?, '', ?, ?, 0, '[]', 0, 0)", ((i, f"{i:064x}", ("ended", "ended", "held")[i % 3], at(i), ask) for i in day))
db.executemany("INSERT INTO asks(build, machine, ticket, polled_at) VALUES(?, 'old', ?, ?)", ((i, f"{i:064x}", at(i)) for i in day))
db.executemany("INSERT INTO compiled(machine, name, id, mode, target, at) VALUES('old', ?, ?, 'debug@1.90.0', 'x86_64-unknown-linux-gnu', ?)", ((f"crate-{i % 1700}", f"{i:064x}", now) for i in range(75000)))
db.commit()
E
start_server

KILN_HOME="$T/worker" "$kiln" worker join "$KILN_SERVER" --name box --listen "127.0.0.1:$worker_port" --jobs 6 --places 6 --least-cores 0 2>>"$T/worker.log" & pids+=("$!")
until_true grep -q "kiln approve " "$T/worker.log"
approve "$(sed -n 's/.*kiln approve //p' "$T/worker.log" | tail -n 1)"
until_true grep -q "connected to server" "$T/worker.log"
approve "$(KILN_HOME="$T/client" "$kiln" join client --name laptop | sed -n 's/.*kiln approve //p' | tail -n 1)"
ln -s "$T/worker/images" "$T/client/images"
takes_builds() { COLUMNS= KILN_ADMIN_TOKEN="$admin" "$kiln" status >"$T/status"; grep -qE "^box[[:space:]]+[0-9]+ of 6" "$T/status" && ! grep -qE "^box[[:space:]].*(Busy|Low |Starting|Offline)" "$T/status"; }
until_true takes_builds

for i in $(seq 12); do
  P="$T/p$i"; mkdir -p "$P/src"; git init -q "$P"; printf 'image = "ubuntu-24.04"\n' >"$P/kiln.toml"
  printf '[package]\nname = "p%s"\nversion = "0.1.0"\nedition = "2021"\n' "$i" >"$P/Cargo.toml"
  printf 'fn main() { println!("project %s"); }\n' "$i" >"$P/src/main.rs"
done
# The processor time that the server used so far, in ms.
worked() { local s; read -r -a s <"/proc/$server/stat"; echo $(( (s[13] + s[14]) * 1000 / $(getconf CLK_TCK) )); }
before="$(worked)"; builds=()
for i in $(seq 12); do (cd "$T/p$i" && KILN=remote KILN_HOME="$T/client" PATH="$T/bin:$rust/bin:/usr/bin:/bin" cargo run >"$T/out$i" 2>&1) & builds+=("$!"); done
for b in "${builds[@]}"; do wait "$b" || true; done
used=$(( $(worked) - before ))
for i in $(seq 12); do
  grep -qF "Kiln Building on box" "$T/out$i" && grep -qx "project $i" "$T/out$i" || { echo "project $i did not build on the worker:" >&2; cat "$T/out$i" >&2; exit 1; }
done
# The server answers one request at a time, so everyone else, and a health check that gives up after 1 s, waits for its
# work. Processor time does not change with a slow disk or with other work on this machine.
# Measured on 1 January 2027 on a 24-core x86-64 Linux host: 50 ms (3 runs). When each request read all the builds of
# the day it was 6,760 ms.
[ "$used" -lt 1000 ] || { echo "the server worked for $used ms on twelve builds" >&2; exit 1; }
ok "twelve new projects at once build on the worker, and a day of earlier builds does not slow the server down ($used ms of work)"
