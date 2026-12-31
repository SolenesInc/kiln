# Set up kiln on your machine

Use this guide to connect a macOS (Apple silicon) or Linux (x86-64) workstation to an existing team `kiln` server. Once connected, keep typing `cargo` as usual. Projects with a `kiln.toml` compile on your team's Linux workers, and cached builds return in seconds.

Running kiln yourself with no server yet? Start with [README.md](../README.md).

## Before you start

Check that your machine meets these requirements:

- **Linux (x86-64):** glibc 2.38 or newer (Ubuntu 24.04, Debian 13, Fedora 39, Arch, or newer) on any x86-64 processor, plus POSIX `sh`. Binaries fail to start on Ubuntu 22.04 (glibc 2.35).
- **macOS (Apple silicon):** `arm64`, macOS 15 or newer, and Xcode Command Line Tools (`xcode-select --install`) so your Mac can run the final local link with `cc` and its Apple SDK.
- **Rust and Cargo** installed and on `PATH` (check with `cargo --version`). Any stable Rust release from `1.70.0` onward works. The first build with a release that a worker lacks waits while the worker downloads about 160 MB. Beta, nightly, custom toolchains, and releases before `1.70.0` build locally with your own Cargo. Run `kiln status --verbose` to see which releases each worker already has.
- **Private network access** (such as Tailscale or another WireGuard overlay using `100.64.0.0/10`) that can reach the kiln server over HTTPS and the Linux workers on their listener port (`4380` by default). Loopback (`127.0.0.1`) on another computer is not reachable over the network.
- **The server URL** from your team administrator (for example, `https://kiln.example.com`).

> The macOS release archive is a client only. Workers run on x86-64 Linux.

## 1. Install `kiln` and the `cargo` wrapper

kiln installs itself and its `cargo` wrapper as one verified pair under `~/.local/share/kiln`.

### Option A: Install the public release (recommended)

On Linux and on a Mac:

```sh
curl -fsSL https://github.com/SolenesInc/kiln/releases/latest/download/install.sh | sh
```

The script downloads the archive for your platform and its `SHA256SUMS`, and stops if they don't match. Then `kiln update --from` checks the archive's contents and activates it. You can [read the script](../install.sh) first.

**If you download the archive in a browser instead:** macOS marks the `.tar.gz` file with `com.apple.quarantine` and copies that mark onto the unpacked `bin/kiln` binary and `bin/cargo` script. `bin/kiln` is signed with Developer ID and notarized by Apple, so Gatekeeper checks it online and lets it start without clearing the mark. `bin/cargo` runs as a shell script without a block. Run the unpacked `bin/kiln` with `update --from file:///<path to the archive>`. The installed copy under `~/.local/share/kiln` does not carry the mark. Because a plain binary and a `.tar.gz` archive cannot carry a stapled ticket, an offline Mac cannot check a browser-quarantined binary online. On an offline Mac, clear the mark with `xattr -d com.apple.quarantine <path to the unpacked bin/kiln>` before you run it, or download with `curl` instead.

### Option B: Install from a private mirror or folder

If your team keeps the release archives on an internal server or in a shared folder, with `SHA256SUMS` next to them, tell the script where they are:

```sh
curl -fsSL https://files.example.com/kiln/install.sh | KILN_DOWNLOAD_URL=https://files.example.com/kiln sh
```

`KILN_DOWNLOAD_URL` also takes a `file:///...` folder.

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

   If that worker does not have your Rust release yet, kiln also prints `Kiln <worker-name> is downloading Rust <version> (once for each worker)` before Cargo starts.

3. Run the same command again without editing any files:

   ```sh
   cargo check
   ```

   Look for:

   ```text
           Kiln Using cached build from <worker-name>
   ```

### macOS notes

- **Native Mac builds (`cargo build`, `cargo run`, `cargo test`):** the Linux worker compiles crates for `aarch64-apple-darwin`, and your Mac links the final binary locally with its Apple SDK (`cc`). Stripping a Mac program (`strip` in the Cargo profile) needs Rust `1.84.0` or newer. With older releases the program links and runs, but is not stripped.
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
