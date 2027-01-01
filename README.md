# ![kiln](docs/banner.webp)

kiln lets a team share Rust builds, and the machines that build them.

You and your agents still type `cargo`. In projects with a `kiln.toml` file, kiln takes over: it checks whether one of your machines, or a teammate's, already built the same thing. If so, you get that result without compiling. If not, kiln finds the machine that should finish the build first and builds it there.

Builds run in a sandbox on x86-64 Linux workers, which build for both Linux and Apple silicon Macs.

![kiln saves time in two ways. Reuse: when somebody already built the same commit, kiln takes 1.4 to 4.9 seconds where Cargo takes 7.7 to 170 and mbx 2.9 to 122. A faster worker: when nobody built it yet, you gain only if the worker is faster than your computer. The worker measured here is not, so Cargo wins or ties first builds and wins one-line edits.](docs/benchmark.svg)

See [Benchmarks](docs/benchmarks.md) for the method and all numbers.

Joining an existing team server? Start with [Set up kiln on your machine](docs/client-setup.md).

## How it works

![Your computer asks the kiln server where to build. Source files and finished builds go straight to the chosen Linux worker when the two machines can reach each other, or pass through the server end-to-end encrypted when a direct connection is blocked. Workers report their status to the server. If kiln cannot build something, your own Cargo does.](docs/architecture.svg)

1. The client asks the server where to build. The server picks a worker that already has the result, or else the one that should finish the build first.
2. If the result is cached, the client downloads it. Otherwise it sends the worker the source files that the worker is missing, and the worker compiles them in a sandbox.
3. The client puts the result in your `target` folder.

**One set of Linux workers builds for both Linux and Mac.** On an Apple silicon Mac, plain `cargo build` gives you a Mac program: a Linux worker compiles it, and your Mac does only the final link, with its own Apple SDK. Add `--target x86_64-unknown-linux-gnu` and the same Mac gets a finished Linux program. See [Connect a Mac and a Linux host](#connect-a-mac-and-a-linux-host).

**No private network is required.** Your computer and the workers only need to reach the kiln server over HTTPS. When both machines can reach each other directly (over encrypted UDP or on a private network), files move straight between them. When firewalls or NATs block a direct connection, files pass through the server encrypted end to end, and the server cannot read them.

If kiln cannot build something, your own Cargo does. For example, when a build script or inline assembly in a Mac build fails on the Linux worker, kiln says so and builds the project on your Mac. An ordinary compile error in Rust code is reported right away, without a second build.

## What you need to run kiln

These are the requirements for the released binaries. To build kiln itself, see [Work on kiln](#work-on-kiln).

| Machine | System | Also needs |
| --- | --- | --- |
| **Your computer, Linux** | x86-64, glibc 2.38 or newer (such as Ubuntu 24.04, Debian 13 or Fedora 39) | Rust and Cargo |
| **Your computer, Mac** | Apple silicon, macOS 15 or newer | Rust and Cargo, Xcode Command Line Tools |
| **Worker** | x86-64 Linux, glibc 2.38 or newer | `bwrap` with unprivileged user namespaces, cgroup v2 with systemd, `curl`, `tar`, `xz`, access to `static.rust-lang.org` (or a mirror named by `KILN_RUST_SERVER`). `chrt` is recommended. |
| **Server** | x86-64 Linux, glibc 2.38 or newer (a Mac works for local testing) | A folder that persists, an admin token of at least 32 characters, and an HTTPS address (plus an optional UDP port for direct connections behind NATs) |

kiln builds with the same Rust version as your computer, so a build never changes compiler behind your back. Any stable Rust release from `1.70.0` onward works. The first build on a worker that lacks that release waits while the worker downloads about 160 MB and verifies it against Rust's release key. Beta, nightly, custom toolchains, and releases before `1.70.0` build locally with your own Cargo. Each downloaded toolchain includes `rustc`, `cargo`, `clippy`, and the Linux and Apple silicon standard libraries. A `rust-toolchain.toml` in the project keeps the whole team on one version.

**Downloading kiln on a Mac:** kiln's macOS binary is signed with Developer ID and notarized by Apple, so browser downloads start without a Gatekeeper block. Because a plain binary inside a `.tar.gz` archive cannot carry a stapled ticket, macOS checks the notarization online the first time a browser download runs. On an offline Mac, install from a `curl` download or clear the quarantine mark as [Set up kiln on your machine](docs/client-setup.md) shows.

## Try kiln on one Linux computer

This walkthrough starts from an x86-64 Linux host with no kiln server, no build image, and no keys. It needs `bwrap` with working user namespaces, cgroup v2, `git`, `openssl`, `curl`, `tar`, `xz`, and Rust/Cargo in `PATH`. Everything stays in `/tmp/kiln-demo` and `~/.local/share/kiln` so teardown is clean.

### 1. Install kiln and its Cargo wrapper

```sh
curl -fsSL https://github.com/SolenesInc/kiln/releases/latest/download/install.sh | sh
```

This downloads the latest release for your computer, checks it against its checksum, and installs it in `~/.local/share/kiln`. It needs no `sudo` and changes nothing else. You can [read the script](install.sh) first.

Put `~/.local/share/kiln/bin` ahead of Cargo in `PATH`:

```sh
export PATH="$HOME/.local/share/kiln/bin:$PATH"
kiln --version
which cargo
```

`which cargo` prints `$HOME/.local/share/kiln/bin/cargo`. In any directory without a `kiln.toml`, that wrapper passes straight through to your normal `cargo`.

### 2. Start a local server

Generate a secret scoped only to the server and admin commands. Do not export `KILN_ADMIN_TOKEN` globally or pass it to clients or workers.

In terminal 1:

```sh
mkdir -p /tmp/kiln-demo/data
ADMIN_TOKEN="$(openssl rand -hex 32)"
printf '%s\n' "$ADMIN_TOKEN" > /tmp/kiln-demo/admin.token
chmod 600 /tmp/kiln-demo/admin.token
KILN_ADMIN_TOKEN="$ADMIN_TOKEN" kiln server --local yes --port 18080 --folder /tmp/kiln-demo/data
```

Wait for:

```text
kiln: server listening on port 18080 (relay enabled)
```

Leave terminal 1 running.

### 3. Join and approve a client

A client and a worker on the same computer must use separate `KILN_HOME` folders because each role holds its own key.

In terminal 2:

```sh
export PATH="$HOME/.local/share/kiln/bin:$PATH"
export KILN_SERVER=http://127.0.0.1:18080
export KILN_HOME=/tmp/kiln-demo/client
kiln join client --name lab
```

`kiln join client` creates a private key in `/tmp/kiln-demo/client/key`, saves the server URL, and prints an approval command:

```text
Client access requested for lab.
Send this command to your administrator (they should verify the code with you before approving):
  kiln approve <CODE>

Pending requests expire after 24 hours. Run this command again to check approval status.
```

Approve the client using the generated token from step 2:

```sh
KILN_ADMIN_TOKEN="$(cat /tmp/kiln-demo/admin.token)" kiln approve <CODE>
```

Expected output:

```text
Approved access for lab.
No team pass was signed, so lab gets the private path only (it joined without a team address).
If lab already had an approved key for that role, the new key replaced it.
Run kiln status --verbose to see its roles.
```

### 4. Start and approve a loopback worker

In terminal 3, start a worker with its own `KILN_HOME` and a loopback listener:

```sh
export PATH="$HOME/.local/share/kiln/bin:$PATH"
KILN_HOME=/tmp/kiln-demo/worker kiln worker join http://127.0.0.1:18080 \
  --name lab --listen 127.0.0.1:14380 --places 1 --jobs 1 --least-cores 0
```

On first start, the worker builds the Ubuntu 24.04 sandbox image from the packaged `image/` recipe (downloading about 1.7 GB and taking several minutes) and prints a worker approval code:

```text
kiln: checking the build image (building it if missing takes several minutes)
kiln: worker access requested. Verify this code with your administrator, then run: kiln approve <WORKER_CODE>
```

Approve the worker in terminal 2:

```sh
KILN_ADMIN_TOKEN="$(cat /tmp/kiln-demo/admin.token)" kiln approve <WORKER_CODE>
```

After approval, the worker runs an empty-crate sandbox self-check, starts listening, and connects to the server. In terminal 3, wait for:

```text
kiln: connected to server http://127.0.0.1:18080
```

In terminal 2, check `kiln status`:

```sh
kiln status
```

Expected output:

```text
No builds in progress. Nothing queued.
1 worker ready for builds.

Workers  Active builds  Cached builds  Path
lab      0 of 1         0              private network

Run kiln status --verbose for client access and worker details.
```

### 5. Run a worker build and a cache hit

In terminal 2, create a minimal git-tracked Rust project with a `kiln.toml`. Any stable Rust release from `1.70.0` onward works. If your local `cargo -vV` release is not yet on the worker, the first build waits while the worker downloads it (about 160 MB):

```sh
mkdir -p /tmp/kiln-demo/app/src && cd /tmp/kiln-demo/app
git init --quiet
printf '/target/\n' > .gitignore
printf 'image = "ubuntu-24.04"\n' > kiln.toml
cat > Cargo.toml <<'EOF'
[package]
name = "hello-kiln"
version = "0.1.0"
edition = "2021"
EOF
cat > src/main.rs <<'EOF'
fn main() {
    println!("hello from kiln");
}
EOF
git add .
```

Run `cargo run` with `KILN=remote` so kiln always asks a worker (on a machine that runs an answering worker with its own name, kiln routes to that worker automatically; `KILN=remote` also forces remote dispatch when no same-name worker is present):

```sh
KILN=remote cargo run
```

Expected output includes:

```text
        Kiln Building on lab
hello from kiln
```

If the worker does not have your Rust release yet, kiln also prints `Kiln lab is downloading Rust <version> (once for each worker)` before Cargo starts.

Run the same command again without editing any files:

```sh
KILN=remote cargo run
```

Expected output includes:

```text
        Kiln Using cached build from lab
hello from kiln
```

Confirm the cached build and scheduling history:

```sh
kiln status
kiln log
```

`kiln status` shows `1` under `Cached builds`, and `kiln log` shows `lab` under `Selected`.

### 6. Opt out, test server fallback, and clean up

Force a single local build without changing files:

```sh
KILN=local cargo run
```

Expected output includes:

```text
        Kiln Building locally. KILN=local is set. Result is not cached.
hello from kiln
```

Stop the server in terminal 1 (`Ctrl-C`) and run `cargo check` in terminal 2. kiln cannot reach the server, prints a one-line explanation, and falls back to your local `cargo`:

```text
        Kiln Building locally. Could not reach kiln server: could not connect. Result is not cached.
```

Clean up the demo:

1. Stop the worker in terminal 3 (`Ctrl-C`) and the server in terminal 1 if still running.
2. Delete the demo files: `rm -rf /tmp/kiln-demo`.
3. To remove kiln and its Cargo wrapper later without deleting keys or caches in `~/.kiln`, remove `$HOME/.local/share/kiln/bin` from `PATH` and run `rm -rf ~/.local/share/kiln`.

## Connect a Mac and a Linux host

Loopback (`127.0.0.1`) only reaches the same computer. To connect two computers, such as a Mac laptop and a Linux build machine, put one small `kiln server` behind HTTPS. Neither machine needs a VPN, a shared private network, or open inbound ports.

### 1. Start the server behind HTTPS

Run `kiln server` on loopback behind an HTTPS reverse proxy:

```sh
ADMIN_TOKEN="$(openssl rand -hex 32)"
KILN_ADMIN_TOKEN="$ADMIN_TOKEN" kiln server --local yes --folder /var/lib/kiln --udp-port 7840
```

Wait for:

```text
kiln: server listening on port 8080 (relay enabled, UDP port 7840)
```

With [Caddy](https://caddyserver.com/) on the same host, this `Caddyfile` terminates HTTPS and forwards both regular requests and WebSocket upgrades:

```caddyfile
kiln.example.com {
    reverse_proxy 127.0.0.1:8080
}
```

If you use another HTTPS proxy, configure it to forward WebSocket upgrades on the same address. If your proxy runs on another host, omit `--local yes`.

The server enables its encrypted relay on `--port` (default `8080`, or `PORT`) automatically, so one HTTPS address connects machines across firewalls and NATs. `--udp-port 7840` is optional: opening that UDP port on the server (it binds all interfaces even with `--local yes`) lets clients and workers behind NATs discover their outside addresses and connect directly over encrypted UDP instead of relaying through the server. Without `--udp-port`, connections across separate networks relay through the server, while two machines on the same LAN still connect directly.

### 2. Create the team key

On the administrator's computer (the machine you will use to approve workers and clients), run `kiln team` once:

```sh
KILN_SERVER=https://kiln.example.com kiln team
```

Expected output:

```text
Created team key in ~/.kiln/team.key.
Team address:
  https://kiln.example.com#<team-key>

Keep a backup copy of ~/.kiln/team.key. If you lose it, you will need to create a new team key and have every machine join again.
Share this team address with machines joining the team (kiln join client or kiln worker join).
```

- **Keep a backup copy of `~/.kiln/team.key`.** It stays on the administrator's computer and vouches for each approved machine. If you lose it, you must create a new team key and have every worker and client join again.
- **Share the team address** (`https://kiln.example.com#<team-key>`) with every worker and teammate. The `#<team-key>` fragment stays on each computer and is never sent to the server.
- **Existing teams upgrading:** teams that joined earlier without a team key keep working on their private network as before. To enable encrypted connections without a private network, run `kiln team`, then have every worker and client join again with the team address and approve each one.

### 3. Join and approve a Linux worker

On the Linux worker (after installing kiln and adding `~/.local/share/kiln/bin` to `PATH`), pass the team address in quotes so the shell does not treat `#` as a comment:

```sh
KILN_HOME=/var/lib/kiln-worker kiln worker join 'https://kiln.example.com#<team-key>' --name forge
```

When no private network address is present, the worker listens only on loopback (`127.0.0.1`) and connects out to the server's relay, so it needs no open ports. On first start it builds the Ubuntu 24.04 sandbox image and prints a 16-character approval code (such as `K7QF-M2XD-9RTA-B4NW`).

On the administrator's computer (the one holding `~/.kiln/team.key`), verify the code with the worker and approve it with the admin token from step 1:

```sh
KILN_SERVER=https://kiln.example.com KILN_ADMIN_TOKEN="$ADMIN_TOKEN" kiln approve <WORKER_CODE>
```

Once approved, the worker prints `kiln: connected to server https://kiln.example.com` and `kiln: tunnel connected to relay`.

### 4. Join and approve your computer

To connect a standalone macOS or Linux workstation, follow [Set up kiln on your machine](docs/client-setup.md), or join with the team address:

```sh
kiln join client 'https://kiln.example.com#<team-key>' --name laptop
```

Verify the 16-character code and approve it from the administrator's computer:

```sh
KILN_SERVER=https://kiln.example.com KILN_ADMIN_TOKEN="$ADMIN_TOKEN" kiln approve <CLIENT_CODE>
```

Check `kiln status` on your computer:

```text
No builds in progress. Nothing queued.
1 worker ready for builds.

Workers  Active builds  Cached builds  Path
forge    0 of 4         0              tunnel

Run kiln status --verbose for client access and worker details.
```

In a Rust project with a `kiln.toml`, run `cargo build` twice (use `KILN=remote cargo build` if kiln picks your own computer for a tiny test project): the first prints `Kiln Building on forge`, and the second prints `Kiln Using cached build from forge`. Run `kiln log` to see which path each build took (`direct`, `relayed`, or `private`). Every encrypted connection starts over the server and moves to a direct UDP path once both sides find each other, so a short build or cached download can finish before that switch and show `relayed` even when direct connections work.

### Choosing a worker and optional private network

- **Distant or modest workers can be slower than local Cargo.** Over an internet link, a fresh build or a small edit on a weak worker can take longer than building on your own computer. Remote connections pay off most for cached builds or when the worker has much more CPU than your computer. kiln measures transfer speed and picks local Cargo when your computer should finish sooner.
- **Why choose a private network (tailnet).** On a fast link, a tailnet avoids tunnel encryption overhead, starts no extra network process on the client, and lets multiple workers share compiled crates directly.
- **How kiln uses a tailnet.** If your computers and workers share a `100.64.0.0/10` network (such as Tailscale or another WireGuard overlay), kiln tries that direct plain-HTTP path first on port `4380` (or the `--listen` port).
- **Mixed teams work on one server.** A worker on a tailnet that also joins with a team address serves both: tailnet clients use the private path, and off-tailnet clients connect over an encrypted tunnel.
- **Trust difference on a tailnet.** The private path is plain HTTP and trusts the server to name the worker. Whoever controls both the server and a machine on that tailnet can pose as a worker and receive source files. Over an encrypted tunnel, the server cannot do that because both sides check a signature from your team key before sending any files.

### Requested target versus worker host

Where a worker runs and what output target you ask for are separate choices:

- **Worker host:** x86-64 Linux (this baseline release).
- **Supported output targets:** `x86_64-unknown-linux-gnu` and `aarch64-apple-darwin`.

On an Apple silicon Mac, two workflows work out of the box against a Linux worker:

1. **Native macOS build (`cargo build`, `cargo check`, `cargo run`, `cargo test`):** the Linux worker compiles Rust and C/C++ crates for `aarch64-apple-darwin` without an Apple SDK and returns a link kit. Your Mac validates every linker argument against a strict allowlist and links the final binary locally with its own Apple `cc` and SDK.
   - **Strip note:** Stripping a Mac program (`strip` in the Cargo profile) needs Rust `1.84.0` or newer. With older releases the program links and runs, but is not stripped. With `strip = "symbols"`, kiln removes all debug entries while leaving some local symbols that a native Mac `strip` removes (355 symbols versus 72 in a measured binary). With `strip = "debuginfo"`, both match.
   - **Client-only Mach-O sections:** set `KILN_MAC_LINK_SECTCREATE="<bin>:<segment>:<section>:<abs_path>"` (or `"<segment>:<section>:<abs_path>"`) to pass `-sectcreate` during the Mac's final `cc` link without uploading that file or changing the remote cache key. If the build cannot finish through kiln or the value is invalid, kiln fails with an error instead of silently falling back to local Cargo without the embedded section.
2. **Cross-build a Linux binary from a Mac:**

   ```sh
   cargo build --release --target x86_64-unknown-linux-gnu
   ```

   The Linux worker compiles and links the Linux ELF executable and shares its cache key with native Linux builds. Your Mac receives the finished binary at `target/x86_64-unknown-linux-gnu/release/<bin>` without invoking Mac `cc` or clobbering `target/release/<bin>`. Copy that binary to an x86-64 Linux machine to run it.

Cross-target `cargo build`, `cargo check`, and `cargo clippy` run on a worker. Foreign-target `cargo run` and `cargo test` fall back to local Cargo because the requesting host cannot natively execute a foreign binary (configure a Cargo runner locally if you need foreign execution). Building Mac `bin` or `cdylib` executables requires a macOS host for the final link, while Mac `check`, `clippy`, and `lib`/`staticlib` builds also work from Linux.

## Configure a project (`kiln.toml`)

Add a `kiln.toml` beside the workspace `Cargo.toml`, or in a directory above it:

```toml
image = "ubuntu-24.04"

# Optional: relative ancestor mounted at /src (default "."). Useful when a repo has
# multiple Cargo workspaces (for example, rust/kiln.toml sets root = "..").
root = "."

# Optional: paths relative to root that a build needs. Without this line, the whole root.
inputs = ["crates", "rust-toolchain.toml"]

# Optional: relative files or folders included even if gitignored (such as prebuilt libs).
# .env, .env.*, .git, and target/ are still excluded.
extra_inputs = ["third_party/native-lib/linux-x86_64"]

# Optional: extra client environment variable names forwarded into the sandbox.
# Sandbox-owned variables (PATH, HOME, CARGO_HOME, KILN_*, MBX_*, CC_*, etc.) are rejected.
env = ["APP_BUILD_MODE"]

# Optional: hash-verified HTTPS archives or files downloaded by the worker and bind-mounted
# read-only at /src/<dest>. Active fetch destinations are excluded from uploaded client files.
[[fetch]]
url = "https://example.org/releases/native-lib-v1-darwin-arm64.tar.gz"
sha256 = "<64-lower-hex>"
dest = "third_party/native-lib/darwin_arm64"
target = "aarch64-apple-darwin"   # optional; omit for all targets
strip_components = 2              # optional; default 0
```

### Supported Cargo commands, flags, and environment

- **Handled commands:** `cargo build`, `run`, `test`, `check`, and `clippy` (and their short aliases `b`, `r`, `t`, `c`). Everything else, projects with git submodules, and folders without `kiln.toml` go straight to local Cargo.
- **Paths and formats:** `--manifest-path` inside the `kiln.toml` root, `--target-dir`, `--target <triple>`, and `--message-format` (`human`, `short`, `json`, `json-render-diagnostics`) all work. `--manifest-path` outside the project root falls back to local Cargo. Because the worker uses canonical `/src` and `/target` paths and rewrites diagnostics back on the client, different worktrees, `--target-dir` values, and message formats share one cache key.
- **Environment variables:**
  - Compilation variables (`RUSTFLAGS`, `CARGO_ENCODED_RUSTFLAGS`, `CARGO_BUILD_RUSTFLAGS`, `CARGO_PROFILE_*`, `CARGO_TARGET_*_RUSTFLAGS`) and names listed in `kiln.toml`'s `env` enter the build request.
  - Cargo workspace `[env]` entries are resolved on the client from the invocation directory when running `cargo run` or `cargo test` (matching Cargo's precedence without sending host environment values to the worker).
  - `CARGO_INCREMENTAL` stays local to your client and does not enter the cache key.
  - `env!("CARGO_MANIFEST_DIR")` compiles to a path below `/src`, which does not exist on your computer. A test that opens files next to its crate must read the variable when it runs, with `std::env::var("CARGO_MANIFEST_DIR")`: `cargo test` and `cargo run` set it to the real folder. `include_str!` and `include_bytes!` need no change.
  - `CARGO_BUILD_TARGET` triggers local fallback (pass `--target <triple>` instead).
  - Your personal `~/.cargo/config.toml` never leaves your machine. Put shared build flags in the repository's `.cargo/config.toml`.
  - Control routing with `KILN=local` (force local Cargo), `KILN=remote` (always ask a worker), `KILN_PRIORITY=landing` (run ahead of normal and warm builds), `KILN_HOME` (override `~/.kiln`), and `KILN_SERVER` (override saved server URL).
- **Secrets and exclusions:** the client sends only git-tracked files, non-ignored new files, declared `extra_inputs`, and `kiln.toml`. Files named `.env` or `.env.*` (case-insensitive, such as `.ENV` or `.env.local`) never leave the client, even if git-tracked or inside `extra_inputs`. Neither do `.git` or `target/` / `--target-dir`.

## Run workers and servers for a team

### Linux worker service and CPU priority

A worker runs in the foreground until stopped, so systemd can supervise it in its own cgroup (when started interactively, `kiln worker join` places itself in a user scope with `systemd-run --user --scope`).

**Run the worker systemd service at normal `CPUWeight` (do not set `CPUWeight=idle`, `Nice=19`, or `IOSchedulingClass=idle` on the service or its slice)** on any machine that also builds for itself. When a computer runs an answering worker with its own name, its own builds run inside that worker so their results are cached. Setting slice-wide idle weight starves local interactive builds whenever normal-priority work runs on the host. Instead, kiln applies CPU priority per build:

- **Own-machine builds** run at normal priority, matching local `cargo`.
- **Remote and warm builds** run under `chrt --idle 0 nice -n 19` (Linux `SCHED_IDLE`, falling back to `nice -n 19` when `chrt` is unavailable), so own-machine builds inside the worker take CPU immediately. Install `util-linux` (`chrt`) on worker hosts so `SCHED_IDLE` is available.

On a dedicated remote worker that never runs interactive own-machine builds, you may set `CPUWeight=idle` on its top-level slice so remote builds yield across sibling cgroups too.

Worker flags:

- `--listen <addr>:<port>`: tailnet (`100.64.0.0/10`) or loopback (`127.0.0.0/8`) IPv4 address and port. When omitted, the worker binds its tailnet address on port `4380` if one exists. Otherwise, when joined with a team address, it binds loopback only and accepts encrypted tunnels.
- `--places N`: concurrent remote and warm build slots (default: `cores / 4`). Own-machine builds start without waiting for a place, while builds in the same home serialize.
- `--jobs N`: parallel compiler jobs per build (default: `cores`).
- `--least-cores N`: free cores required to accept remote and warm builds (default: `cores / 6`; reopens after `2 * least-cores` free cores for 60 s). Own-machine and `landing` builds still run under CPU load and pause only on low memory (< 1 GB free) or low disk (< 5 GB free).
- `--results-gb N` / `--homes-gb N`: disk budgets for cached results (default: 50 GB) and incremental build folders (default: 100 GB).

Downloaded Rust toolchains: a worker downloads missing stable releases (`1.70.0` and later) from `https://static.rust-lang.org`, verifies them against Rust's release key, and keeps up to 10 GB on disk. When that budget is full, it removes the oldest unused release. If your workers reach a mirror instead of `static.rust-lang.org`, set `KILN_RUST_SERVER` to its `https://` URL, or to a loopback `http://` URL for local tests.

### Partial crate reuse between workers

Beyond whole-build result hits, workers on the same build image share individually compiled crates through `mbx`. When multiple workers are online, each worker receives its peers' URLs in its heartbeat and serves read-only `/m1/{zone}/v1/` crate-cache endpoints on its existing listener port (`4380` by default).

- **Optional worker-to-worker routes:** if worker-to-worker traffic on port `4380` is reachable over a private network, a worker prefetches compiled crates from peers before running Cargo offline. If peers are unreachable (for example, workers behind separate NATs) or only one worker is running, prefetch is skipped and builds proceed normally.
- **Cached peer permissions:** every `/m1/` request requires an approved worker's bearer key, verified with the server via `POST /v1/worker/peer` and cached on the serving worker for 5 minutes (so revoking a worker takes effect within 5 minutes for peer reads). Clients and unapproved machines are refused, and each zone keeps its own `/m1/{zone}/v1/` store (`own` today).

### Server, warm builds, and access boundaries

Run `kiln server --folder <dir>` with a generated `KILN_ADMIN_TOKEN` (at least 32 characters). The repository's [Dockerfile](Dockerfile) builds a standalone container image for `kiln server`. When terminating TLS in front of `kiln server`, allow WebSocket upgrades on the server port so relayed connections work.

Server flags:

- `--folder <dir>`: directory for `kiln.sqlite` and relay TLS keys (default: `/data`).
- `--port <port>`: TCP port for the server and relay (default: `PORT` env var or `8080`).
- `--local yes|no`: listen on `127.0.0.1` only when `yes` (default: `no`).
- `--relay on|off`: run the built-in encrypted relay on `--port` (default: `on` when `kiln-net` is installed beside `kiln`). Pass `--relay off` for an HTTP-only server on a private network.
- `--udp-port <port>`: optional UDP port for address discovery so machines behind NATs can establish direct encrypted UDP connections. Without it, connections across separate networks relay through the server (two machines on the same LAN still connect directly).
- `--config <file>`: optional TOML file with `[[warm]]` entries synced at startup.

Keep selected Git branches compiled and cached at lowest priority with warm builds:

```sh
kiln warm add --repo https://example.org/team/demo.git --ref main -- build --release
kiln warm list
kiln warm list --verbose
kiln warm poll
kiln warm remove 1
```

Access and data boundaries:

- **Team key and explicit approval:** every client and worker generates its own 32-byte key in `KILN_HOME/key` (mode `0600`) and prints an approval code that expires after 24 hours. Verify the code directly with the requester before running `kiln approve <CODE>`. When a machine joins with a team address, the 16-character code is a fingerprint of its role, name, and network key. `kiln approve` recomputes that code to catch tampering and signs the approval with `~/.kiln/team.key`. Keep a backup copy of `~/.kiln/team.key`. Machines that join with a plain server URL receive an 8-character code and can use the private path only.
- **Separate roles and revocation:** approving grants only the requested role (`client`, `worker`, or `reader`) and replaces any older approved key for the same `(name, role)`. `kiln revoke <name>` removes **every** approved role and pending request for that name, plus any worker homes, indexed results, and active reader tickets. An honest server blocks a revoked machine immediately. To lock out a revoked machine even if the server itself were compromised, create a new team key and have the remaining machines join again.
- **What the server stores and sees:** approved machines share caches within their zone (`own` today). The server stores hashed keys, queue state, build timings, and result indexes in `kiln.sqlite`. Over an encrypted tunnel (direct or relayed), TLS 1.3 runs end to end between your computer and the worker:
  - **The server cannot** read source files, binaries, or build output, pose as a worker or client, substitute another cached result, or get a machine of its own approved.
  - **The server can** see who builds with whom, when, how much data moves, network addresses, and the crate names used for scheduling. A compromised server can also refuse, delay, or drop connections, or keep admitting a revoked machine until you change the team key.
  - **On a tailnet,** the private path is plain HTTP and trusts the server to name the worker. Whoever controls both the server and a machine on that tailnet can receive source files.

### Serve finished Linux builds to CI (`kiln ci-proxy`)

If your team builds commits on kiln workers before or after pushing, CI jobs can pick up finished `x86_64-unknown-linux-gnu` builds without exposing `kiln server` or letting CI start remote builds.

1. **Register a read-only reader key** on the private kiln server (a `reader` key can call only `POST /v1/find` and is refused on every other route):

   ```sh
   KILN_HOME=/etc/kiln-reader kiln join reader https://kiln-server.internal --name ci-proxy
   KILN_ADMIN_TOKEN="$(cat admin.token)" kiln approve <CODE>
   ```

2. **Run `kiln ci-proxy`** behind HTTPS (for example with Docker, systemd, or Caddy). It is stateless, writes nothing to disk, verifies GitHub Actions OIDC RS256 tokens in memory against GitHub's JWKS before contacting the kiln server, and serves only `x86_64-unknown-linux-gnu` results and only the pieces each requested result names:

   ```sh
   # systemd / direct binary
   KILN_READER_KEY="$(cat /etc/kiln-reader/key)" \
   kiln ci-proxy \
     --listen 0.0.0.0:8080 \
     --server http://kiln-server.internal:8080 \
     --audience https://ci-cache.example.com \
     --github-repo-id 123456789
   ```

   ```sh
   # Docker (reusing the kiln image with read-only root)
   docker run --read-only -p 8080:8080 \
     -e KILN_SERVER=http://kiln-server.internal:8080 \
     -e KILN_CI_PROXY_AUDIENCE=https://ci-cache.example.com \
     -e KILN_CI_PROXY_GITHUB_REPO_IDS=123456789 \
     -e KILN_READER_KEY="$(cat /etc/kiln-reader/key)" \
     kiln:latest kiln ci-proxy
   ```

   ```caddyfile
   # Caddy reverse proxy example
   ci-cache.example.com {
     reverse_proxy 127.0.0.1:8080
   }
   ```

   Pass `--worker-url NAME=http://host:port` (repeatable, or comma-separated `KILN_CI_PROXY_WORKER_URLS`) when the proxy reaches workers through container/service hostnames instead of their advertised private IPs; when set, `--worker-url` acts as a strict allowlist and any unmapped worker name is refused with HTTP 502. You can also restrict tokens to specific workflows or events with `--github-workflow-ref` (`KILN_CI_PROXY_GITHUB_WORKFLOW_REFS`) and `--github-event` (`KILN_CI_PROXY_GITHUB_EVENTS`).

3. **Pin worker signing keys and enable CI pickup in a GitHub Actions job** by reading each worker's 64-hex Ed25519 public key from its startup log or `kiln status --verbose` (`Signing key:`), granting `id-token: write` to that job, installing `kiln` and its `cargo` wrapper ahead of Cargo in `PATH`, and setting `KILN_CI_PROXY` (HTTPS required except on loopback) and `KILN_CI_VERIFY_KEYS`:

   ```yaml
   permissions:
     contents: read
     id-token: write
   env:
     KILN_CI_PROXY: https://ci-cache.example.com
     KILN_CI_VERIFY_KEYS: <worker1-signing-key>,<worker2-signing-key>
   ```

   Each worker signs finished results with its persistent Ed25519 key (`$KILN_HOME/signing.key`, mode `0600`), and `kiln ci-proxy` passes the signature through unchanged without holding any signing key. The wrapper computes the build key locally, verifies the worker's Ed25519 signature over `(image, key, target, SHA-256(unsigned Result JSON))` against `KILN_CI_VERIFY_KEYS` before fetching any pieces, never uploads source files or build requests, waits up to 60 s (`KILN_CI_PROXY_WAIT_SECONDS`) if a worker is already compiling that key, and fails closed to local Cargo (stripping `ACTIONS_ID_TOKEN_REQUEST_*` from child Cargo processes whenever `KILN_CI_PROXY` is non-empty) whenever `KILN_CI_VERIFY_KEYS` is unset, a signature is missing/unpinned/invalid, or the proxy returns `none` or fails. Set `KILN=local` in public release workflows so releases always compile directly in CI.

#### Roll back or disable CI pickup

Because the Cargo wrapper falls back to local Cargo whenever `KILN_CI_PROXY` is unset or unreachable, you can disable CI pickup without changing `kiln.toml` or reinstalling `cargo`. To stop CI pickup before merging a workflow change, run step 2 first; jobs fall back to local Cargo until step 1 lands.

1. **Remove `KILN_CI_PROXY` from the CI workflow.** Delete or unset `KILN_CI_PROXY` (and `KILN_CI_VERIFY_KEYS`, if no longer needed) in your GitHub Actions workflow. If no other step in that job uses OIDC tokens, remove `id-token: write` from its `permissions` block too. For a one-job bypass without editing environment variables, set `KILN=local`.
2. **Stop or restrict the `kiln ci-proxy` endpoint.** Stop the `kiln ci-proxy` process or container, or remove its public HTTPS route so the endpoint is no longer reachable from the internet. Any workflow that still sets `KILN_CI_PROXY` prints one `Kiln Building locally.` line and compiles directly on the runner.
3. **Revoke the reader key when decommissioning (optional).** If you are turning off CI pickup permanently or rotating credentials, revoke its `reader` key on the kiln server:

   ```sh
   KILN_ADMIN_TOKEN="$(cat admin.token)" kiln revoke <reader-name>
   ```

   Revocation deletes the reader's credentials and active read-only tickets on the server immediately. Any worker permit already cached for an in-flight ticket expires within 5 minutes.

## Inspect, update, roll back, and remove

```sh
kiln --version                    # print installed version offline (does not touch KILN_HOME)
kiln status                       # check workers, active builds, queue, and problems
kiln status --verbose             # add resources, trust group, access roles, warm builds, folders
kiln log                          # recent build decisions and timings (last 7 days)
kiln log --verbose                # full commands, candidate estimates, and measured phases
kiln log --json                   # raw JSON log (oldest first)
```

When the server runs a newer stable release than your client, `kiln status` prints an update reminder, and interactive human Cargo runs print a one-time notice per `(server, release)`.

Manage your installation with `kiln update`:

```sh
kiln update                                                   # update to latest stable release
kiln update --version 0.1.0                                   # pin or roll back (works offline if retained)
kiln update --from https://example.org/kiln-linux-x86_64.tar.gz   # trusted HTTPS archive + adjacent SHA256SUMS
kiln update --from file:///path/to/kiln-linux-x86_64.tar.gz       # offline or private archive + adjacent SHA256SUMS
```

- **Recover an interrupted initial install:** rerun the same `kiln update` command, or run `rm -rf ~/.local/share/kiln` and retry.
- **Remove kiln safely:** remove `$HOME/.local/share/kiln/bin` from your shell's `PATH` and run `rm -rf ~/.local/share/kiln`. Your keys, server address, and caches in `KILN_HOME` (`~/.kiln`) stay intact unless you delete `~/.kiln` too.

## Work on kiln

- [docs/protocol.md](docs/protocol.md) documents the wire protocol, scheduler, sandbox, Mac linking, and storage invariants.
- [AGENTS.md](AGENTS.md) describes how to build, test, and land changes (`blood check`, `blood test`, `tests/end-to-end.sh`, `land`).
- Code layout: `core/` (wire types, Cargo argument parsing, scheduling, archive reader, versioning), `cli/` (CLI parser, help, renderers), `update/` (verified installer and updater), `net/` (encrypted transport and relay), `ci_proxy/` (stateless OIDC CI read-only proxy), `server/`, `worker/`, `client/`, and `image/`.

## License

MIT License — Copyright (c) 2026 Victor Arias. See [LICENSE](LICENSE) and [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).
