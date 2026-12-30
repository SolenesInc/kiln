# kiln

kiln lets a team share Rust builds. Keep typing `cargo` in projects with a `kiln.toml` file. An x86-64 Linux worker compiles your code inside a sandbox, caches the result, and returns binaries (or link kits on Apple silicon Macs). When somebody already built the same revision and configuration, kiln returns the cached result without recompiling.

Joining an existing team server? Start with [Set up kiln on your machine](docs/client-setup.md).

## Supported platforms and toolchains

This release is the **Linux-worker baseline**. Workers run on x86-64 Linux only. The macOS archive provides the client and Cargo wrapper and cannot host a worker.

| Role | Supported platform | Requirements |
| --- | --- | --- |
| **Linux client** | x86-64 Linux (any baseline SSE2 processor), glibc 2.38 or newer (Ubuntu 24.04, Debian 13, Fedora 39, Arch, or newer) | POSIX `sh`, local Rust and Cargo in `PATH` matching a Rust version in the worker image (`1.100.0` in the current `ubuntu-24.04` image; check `kiln status --verbose`). Binaries fail to start on Ubuntu 22.04 (glibc 2.35). |
| **Linux worker** | Same x86-64 Linux floor as Linux client | `bwrap` (bubblewrap) with working unprivileged user namespaces, cgroup v2 (`systemd-run --user --scope` or a systemd service), `curl`, `tar`, `xz`, and `chrt` from `util-linux` (recommended for `SCHED_IDLE`; falls back to `nice -n 19`). |
| **macOS client** | Apple silicon (`arm64`), macOS 15 or newer | Xcode Command Line Tools (`cc` and Apple SDK for local Mac linking), local Rust and Cargo in `PATH` matching a Rust version in the worker image (`1.100.0` in the current `ubuntu-24.04` image). |
| **Server** | x86-64 Linux (or macOS arm64 for local testing) | Persistent folder for `kiln.sqlite` and a generated `KILN_ADMIN_TOKEN` (at least 32 characters). |

**macOS signing note:** macOS release archives are ad-hoc signed, not notarized. Archives downloaded with `curl` or `kiln update` start directly. Archives downloaded in a browser carry `com.apple.quarantine` and need `xattr -d com.apple.quarantine` on the extracted bootstrap binary before first launch. See [Set up kiln on your machine](docs/client-setup.md).

## Try kiln on one Linux computer

This walkthrough starts from an x86-64 Linux host with no kiln server, no build image, and no keys. It needs `bwrap` with working user namespaces, cgroup v2, `git`, `openssl`, `curl`, `tar`, `xz`, and Rust/Cargo in `PATH`. Everything stays in `/tmp/kiln-demo` and `~/.local/share/kiln` so teardown is clean.

### 1. Install kiln and its Cargo wrapper

Download the latest Linux release archive and its `SHA256SUMS`, verify the checksum, and install from the verified archive:

```sh
mkdir -p /tmp/kiln-download && cd /tmp/kiln-download
curl -fsSLO https://github.com/SolenesInc/kiln/releases/latest/download/kiln-linux-x86_64.tar.gz
curl -fsSLO https://github.com/SolenesInc/kiln/releases/latest/download/SHA256SUMS
sha256sum -c SHA256SUMS --ignore-missing
mkdir -p /tmp/kiln-bootstrap
tar -xzf kiln-linux-x86_64.tar.gz -C /tmp/kiln-bootstrap
/tmp/kiln-bootstrap/bin/kiln update --from "file://$PWD/kiln-linux-x86_64.tar.gz"
cd "$HOME"
rm -rf /tmp/kiln-bootstrap /tmp/kiln-download
```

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
kiln: server listening on port 18080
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

Workers  Active builds  Cached builds
lab      0 of 1         0

Run kiln status --verbose for client access and worker details.
```

### 5. Run a worker build and a cache hit

In terminal 2, create a minimal git-tracked Rust project with a `kiln.toml`. Your local `cargo -vV` Rust version must match a toolchain installed in the worker image (run `kiln status --verbose` to check `Rust:`; the current `ubuntu-24.04` image ships `1.100.0`, which you can select with `rust-toolchain.toml` or `rustup`):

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

Loopback (`127.0.0.1`) on one computer cannot reach another computer. Moving from the single-host demo to a team requires a real network between machines:

- **Server over HTTPS:** run `kiln server` with `--local no` (the default) behind TLS on your private network or tailnet. Clients and workers talk to the server over HTTPS.
- **Reachable workers:** a worker speaks plain HTTP, so kiln restricts `--listen` to a shared/tailnet IPv4 address (`100.64.0.0/10`, default port `4380`) or loopback (`127.0.0.0/8`). For multi-machine setups, give each Linux worker a `100.64.0.0/10` address (such as Tailscale or another WireGuard overlay using CGNAT space) that every client can reach on port `4380` (or the `--listen` port). Clients open every connection; a worker never connects back to a client.

To join a standalone macOS or Linux teammate to an existing server, follow [Set up kiln on your machine](docs/client-setup.md).

### Requested target versus worker host

Where a worker runs and what output target you ask for are separate choices:

- **Worker host:** x86-64 Linux (this baseline release).
- **Supported output targets:** `x86_64-unknown-linux-gnu` and `aarch64-apple-darwin`.

On an Apple silicon Mac, two workflows work out of the box against a Linux worker:

1. **Native macOS build (`cargo build`, `cargo check`, `cargo run`, `cargo test`):** the Linux worker compiles Rust and C/C++ crates for `aarch64-apple-darwin` without an Apple SDK and returns a link kit. Your Mac validates every linker argument against a strict allowlist and links the final binary locally with its own Apple `cc` and SDK.
   - **Strip note:** with `strip = "symbols"`, kiln removes all debug entries while leaving some local symbols that a native Mac `strip` removes (355 symbols versus 72 in a measured binary). With `strip = "debuginfo"`, both match.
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

- `--listen <addr>:<port>`: tailnet (`100.64.0.0/10`) or loopback (`127.0.0.0/8`) IPv4 address and port (default: tailnet address on port `4380`).
- `--places N`: concurrent remote and warm build slots (default: `cores / 4`). Own-machine builds start without waiting for a place, while builds in the same home serialize.
- `--jobs N`: parallel compiler jobs per build (default: `cores`).
- `--least-cores N`: free cores required to accept remote and warm builds (default: `cores / 6`; reopens after `2 * least-cores` free cores for 60 s). Own-machine and `landing` builds still run under CPU load and pause only on low memory (< 1 GB free) or low disk (< 5 GB free).
- `--results-gb N` / `--homes-gb N`: disk budgets for cached results (default: 50 GB) and incremental build folders (default: 100 GB).

### Partial crate reuse between workers

Beyond whole-build result hits, workers on the same build image share individually compiled crates through `mbx`. When multiple workers are online, each worker receives its peers' URLs in its heartbeat and serves read-only `/m1/{zone}/v1/` crate-cache endpoints on its existing listener port (`4380` by default).

- **Optional worker-to-worker routes:** if worker-to-worker traffic on port `4380` is open, a worker prefetches compiled crates from peers before running Cargo offline. If peers are unreachable or only one worker is running, prefetch is skipped and builds proceed normally.
- **Cached peer permissions:** every `/m1/` request requires an approved worker's bearer key, verified with the server via `POST /v1/worker/peer` and cached on the serving worker for 5 minutes (so revoking a worker takes effect within 5 minutes for peer reads). Clients and unapproved machines are refused, and each zone keeps its own `/m1/{zone}/v1/` store (`own` today).

### Server, warm builds, and access boundaries

Run `kiln server --folder <dir>` with a generated `KILN_ADMIN_TOKEN` (at least 32 characters). The repository's [Dockerfile](Dockerfile) builds a standalone container image for `kiln server`.

Keep selected Git branches compiled and cached at lowest priority with warm builds:

```sh
kiln warm add --repo https://example.org/team/demo.git --ref main -- build --release
kiln warm list
kiln warm list --verbose
kiln warm poll
kiln warm remove 1
```

You can also pass `--config <file>` with `[[warm]]` entries to `kiln server` to sync warm targets at startup.

Access and data boundaries:

- **Explicit approval:** every client and worker generates its own 32-byte key in `KILN_HOME/key` (mode `0600`) and prints a short code that expires after 24 hours. Verify the code directly with the requester before running `kiln approve <CODE>`.
- **Separate roles and revocation:** approving grants only the requested role (`client` or `worker`) and replaces any older approved key for the same `(name, role)`. `kiln revoke <name>` removes **every** approved role and pending request for that name, plus any worker homes and indexed results.
- **Zones and server scope:** approved machines share caches within their zone (`own` today). The server stores keys (hashed), queue state, build timings, and result indexes in `kiln.sqlite`. Source files and build artifacts move directly between client and worker and never pass through the server.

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
- Code layout: `core/` (wire types, Cargo argument parsing, scheduling, archive reader, versioning), `cli/` (CLI parser, help, renderers), `update/` (verified installer and updater), `server/`, `worker/`, `client/`, and `image/`.

## License

MIT License — Copyright (c) 2026 Victor Arias. See [LICENSE](LICENSE) and [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).
