# Set up kiln on your machine

Use this guide to connect a macOS (Apple silicon) or Linux (x86-64) workstation to an existing team `kiln` server. Once connected, keep typing `cargo` as usual. Projects with a `kiln.toml` compile on your team's Linux workers, and cached builds return in seconds.

Running kiln yourself with no server yet? Start with [README.md](../README.md).

## Before you start

Check that your machine meets these requirements:

- **Linux (x86-64):** glibc 2.38 or newer (Ubuntu 24.04, Debian 13, Fedora 39, Arch, or newer) on any x86-64 processor, plus POSIX `sh`. Binaries fail to start on Ubuntu 22.04 (glibc 2.35).
- **macOS (Apple silicon):** `arm64`, macOS 15 or newer, and Xcode Command Line Tools (`xcode-select --install`) so your Mac can run the final local link with `cc` and its Apple SDK.
- **Rust and Cargo** installed and on `PATH` (check with `cargo --version`), matching a Rust toolchain version installed in your team's worker image (visible under `Rust:` in `kiln status --verbose`; the current `ubuntu-24.04` image ships `1.100.0`). If your local Rust version does not match any worker, kiln falls back to local Cargo and tells you which version is missing.
- **Private network access** (such as Tailscale or another WireGuard overlay using `100.64.0.0/10`) that can reach the kiln server over HTTPS and the Linux workers on their listener port (`4380` by default). Loopback (`127.0.0.1`) on another computer is not reachable over the network.
- **The server URL** from your team administrator (for example, `https://kiln.example.com`).

> The macOS release archive is a client only. Workers run on x86-64 Linux.

## 1. Install `kiln` and the `cargo` wrapper

kiln installs itself and its `cargo` wrapper as one verified pair under `~/.local/share/kiln`.

### Option A: Install from a public release archive (recommended)

Download the archive for your platform and its `SHA256SUMS`, verify the checksum, unpack a temporary copy, and run `kiln update --from` to verify and activate it.

**On Linux (x86-64):**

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

**On macOS (Apple silicon):**

macOS packages are ad-hoc signed, not notarized. A `curl` download starts directly. If you downloaded the archive in a web browser instead, macOS attaches `com.apple.quarantine` and Gatekeeper blocks the extracted bootstrap binary until you clear quarantine on `/tmp/kiln-bootstrap/bin/kiln`.

```sh
mkdir -p /tmp/kiln-download && cd /tmp/kiln-download
curl -fsSLO https://github.com/SolenesInc/kiln/releases/latest/download/kiln-macos-arm64.tar.gz
curl -fsSLO https://github.com/SolenesInc/kiln/releases/latest/download/SHA256SUMS
shasum -a 256 -c SHA256SUMS --ignore-missing
mkdir -p /tmp/kiln-bootstrap
tar -xzf kiln-macos-arm64.tar.gz -C /tmp/kiln-bootstrap
# If you downloaded the archive in a browser, clear quarantine on the bootstrap binary first:
# xattr -d com.apple.quarantine /tmp/kiln-bootstrap/bin/kiln
/tmp/kiln-bootstrap/bin/kiln update --from "file://$PWD/kiln-macos-arm64.tar.gz"
cd "$HOME"
rm -rf /tmp/kiln-bootstrap /tmp/kiln-download
```

Installing through `kiln update --from file:///...` extracts the archive directly in-process and does not propagate browser quarantine onto `~/.local/share/kiln`.

### Option B: Install from a private or local archive

If your team mirrors release archives on an internal HTTPS server or shared folder (with `SHA256SUMS` next to the `.tar.gz`), verify the checksum and run the same bootstrap command pointing `--from` at that `file:///...` or `https://...` URL.

### Option C: Build from source

If you have the pinned Blood compiler (`0.0.26`) installed:

```sh
git clone https://github.com/SolenesInc/kiln.git ~/kiln
cd ~/kiln
blood pkg fetch
blood build -o bin/kiln
```

If you build from source, use `$HOME/kiln/bin` instead of `$HOME/.local/share/kiln/bin` in step 2.

## 2. Put kiln's `bin` folder first in `PATH`

Add `~/.local/share/kiln/bin` ahead of your existing `PATH` so `cargo` runs kiln's wrapper first. In any directory without a `kiln.toml`, the wrapper runs your normal `cargo` unchanged.

Pick the configuration for your shell:

**zsh (macOS default)** — add to `~/.zshrc`:

```zsh
export PATH="$HOME/.local/share/kiln/bin:$PATH"
```

**fish** — run once (or add to `~/.config/fish/config.fish`):

```fish
fish_add_path -p "$HOME/.local/share/kiln/bin"
```

**bash** — add to `~/.bashrc` (or `~/.bash_profile` on macOS login shells):

```bash
export PATH="$HOME/.local/share/kiln/bin:$PATH"
```

Open a new terminal, then verify both commands:

```sh
which cargo
kiln --version
```

`which cargo` prints `$HOME/.local/share/kiln/bin/cargo`, and `kiln --version` prints the installed version offline without touching `~/.kiln`.

## 3. Join the build server

Choose a short name for your computer using ASCII letters, digits, dots, dashes, or underscores (do not start with a dot), and run `kiln join client`:

```sh
KILN_SERVER=https://kiln.example.com kiln join client --name my-laptop
```

`kiln` creates a private key in `~/.kiln/key` (readable only by your user), saves the server URL in `~/.kiln/server`, and prints an approval line:

```text
Client access requested for my-laptop.
Send this command to your administrator (they should verify the code with you before approving):
  kiln approve <CODE>

Pending requests expire after 24 hours. Run this command again to check approval status.
```

Send `<CODE>` to your administrator over a channel where they can confirm it came from you. Once they run `kiln approve <CODE>`, your machine is ready and you do not need to set `KILN_SERVER` again.

- To store keys and caches outside `~/.kiln`, set `KILN_HOME`.
- If this Linux computer also runs a kiln worker, give the client and worker separate `KILN_HOME` folders.

## 4. Check that it works

1. Check worker availability:

   ```sh
   kiln status
   ```

   Expected output when workers are idle and ready:

   ```text
   No builds in progress. Nothing queued.
   1 worker ready for builds.

   Workers  Active builds  Cached builds
   forge    0 of 4         12

   Run kiln status --verbose for client access and worker details.
   ```

   Run `kiln status --verbose` to see your computer listed under `Access` as `client (approved)`.

2. In a Rust repository that has a `kiln.toml`, run a normal Cargo command:

   ```sh
   cargo check
   ```

   Look for:

   ```text
           Kiln Building on <worker-name>
   ```

3. Run the same command again without editing any files:

   ```sh
   cargo check
   ```

   Look for:

   ```text
           Kiln Using cached build from <worker-name>
   ```

### macOS notes

- **Native Mac builds (`cargo build`, `cargo run`, `cargo test`):** the Linux worker compiles crates for `aarch64-apple-darwin`, and your Mac links the final binary locally with its Apple SDK (`cc`).
- **Building a Linux binary from your Mac:** run `cargo build --release --target x86_64-unknown-linux-gnu`. The Linux worker compiles and links the ELF executable and returns it to `target/x86_64-unknown-linux-gnu/release/<bin>`, ready to copy and run on x86-64 Linux.
- **Foreign `run` and `test`:** cross-target `build`, `check`, and `clippy` run on a worker. Foreign-target `run` and `test` fall back to your local Cargo because your Mac cannot natively execute Linux binaries.

## Local override, updates, rollback, recovery, and removal

### Build locally when needed

- **One command:** `KILN=local cargo build`
- **Current shell:** `export KILN=local`

kiln prints `Kiln Building locally. KILN=local is set. Result is not cached.` and runs your local `cargo`.

### Version notices and updates

When the server runs a newer stable release than your client:

- `kiln status` prints `Server <version> is newer. Run kiln update to update this client.`
- Interactive Cargo runs print `Kiln Server <version> is newer. Run kiln update.` once per `(server, release)`.

Update, pin, or roll back your installation at any time:

```sh
kiln update                                                   # update to the latest stable release
kiln update --version 0.2.0                                   # install or pin a specific release
kiln update --version 0.1.0                                   # roll back (works offline if retained)
kiln update --from https://example.org/kiln-macos-arm64.tar.gz   # trusted HTTPS archive + adjacent SHA256SUMS
kiln update --from file:///path/to/kiln-macos-arm64.tar.gz       # offline or private archive + adjacent SHA256SUMS
```

### Recover an interrupted initial install

If an initial install is interrupted before completion, rerun the same `kiln update` command (kiln cleans up abandoned staging folders and finishes activation), or delete the incomplete prefix with `rm -rf ~/.local/share/kiln` and retry.

### Remove kiln safely

To remove kiln and its Cargo wrapper **without** deleting your keys, server URL, or caches in `~/.kiln`:

1. Remove `$HOME/.local/share/kiln/bin` from `~/.zshrc`, `~/.config/fish/config.fish`, or `~/.bashrc`, then open a new terminal.
2. Delete the install prefix:

   ```sh
   rm -rf ~/.local/share/kiln
   ```

To delete your local keys and caches as well, also run `rm -rf ~/.kiln` (or `$KILN_HOME`). To revoke your computer's access on the server, ask your team administrator to run `kiln revoke <your-machine-name>`.
