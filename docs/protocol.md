# Protocol and sandbox

This page is for whoever changes how kiln's parts talk to each other, or what a build may see. The messages
themselves are the structs in `core/wire.blood`. This page says who sends them, in what order, and what each
side relies on.

## The parts

```mermaid
flowchart LR
  C["client<br/>cargo wrapper"] -- "1 ask, poll" --> S["server<br/>choice, queue, homes,<br/>index, approved machines"]
  W["workers<br/>image, sandbox, results"] -- "report every 3 s,<br/>check a ticket" --> S
  C -- "2 files, 3 result" --> W
```

The server never sees a project's files or a result. The client opens every connection, and the worker only
listens. A worker never calls a client.

## Names

| Name | What it is |
| --- | --- |
| piece | Up to 8 MB of a file, named by the SHA-256 of its content. Both stores and all messages hold it zstd-compressed. |
| request | The JSON of `Request`: files, active `[[fetch]]` entries, cargo arguments, variables, target, Rust version and canonical sandbox paths (`/src` and `/target`). |
| key | SHA-256 of `kiln request 3\n` and the exact bytes of the request. |
| address | `zone`, `image` and `key`. A result lives at its address, on the worker that made it. |
| zone | Builds that trust each other. Today there is one, `own`. The server gives a machine its zone. |
| image | The build image with its version, such as `ubuntu-24.04-5c2072460e402c93`. `kiln.toml` names it without the version. |
| home | A build folder on a worker, for one machine, worktree (or workspace `kiln.toml` folder), profile and target (or one warm ref target). |
| ticket | 32 random bytes. The permission of one client for one build, on the worker that has the build now. |
| place | Room for one build on a worker. A worker has several. |
| priority | Queue and preemption order: `landing` (0) > `user` (1) > `github` (2) > `warm` (3). |

If you change what a request means, what the sandbox sets, or how a result is read, raise the number in
`kiln request 3`. Old results are then never found again.

## A machine joins

1. `kiln join client` makes 32 random bytes, the machine's key, and keeps them in the machine's kiln folder with
   mode 600. It sends the key and a name to `POST /v1/join`. The server keeps the key's SHA-256 only.
2. The server answers a short code, which the machine prints.
3. `kiln approve CODE` sends the code with `KILN_ADMIN_TOKEN`. From then on, the server accepts the key as
   `Authorization: Bearer`.
4. `kiln revoke NAME` deletes the key, the machine's tickets, and as a worker its homes and results.

`kiln worker join SERVER` does steps 1 and 2 for a worker, and more: it first makes the build image with `image/build.sh`
from the folder above the program, unless that image is there. Then it prints the code, asks again every 2 s until it is
approved, and works. The same command starts the worker again later. It listens on port 4380 of the machine's tailnet
address, or where `--listen` says. A worker and a client on one machine have a key each, so each needs its own
`KILN_HOME`.

An approval replaces an older key with the same name and role. A machine that waits for more than a day is
forgotten.

## A build

```mermaid
sequenceDiagram
  participant C as client
  participant S as server
  participant W as worker
  C->>S: POST /v1/asks (key, home parts, image, rust, priority, its cores and load)
  S-->>C: held, yours, waiting or none, with a ticket
  loop while waiting
    C->>S: GET /v1/asks/{ask}
  end
  opt yours
    C->>W: POST /w1/build (the request)
    W->>S: POST /v1/worker/ticket
    S-->>W: build, address, home, may_build, priority, own_machine
    W-->>C: missing pieces
    C->>W: POST /w1/pieces
    C->>W: POST /w1/start
    loop until done, failed or broken
      C->>W: GET /w1/progress/{from}?m={m}
    end
  end
  C->>W: GET /w1/result
  C->>W: POST /w1/fetch (pieces that the client lacks)
```

- `held`: the worker has the result. After restoring programs and verifying pieces, the client prints
  `Kiln Using cached build from <worker>` and replays any cached warnings.
- `yours`: the worker builds. The client prints `Kiln Building on <worker>`. If the worker must download a
  stable Rust release first, it reports `Progress.doing` and the client prints
  `Kiln <worker> is downloading Rust <version> (once for each worker)` once before Cargo starts.
- `waiting`: the client prints `Kiln Waiting for <worker>. ...` (using `Turn.why` when set, such as
  `"A matching warm build is already running"` for coalesced asks, or `<N> build(s) ahead`) and polls until
  the turn resolves.
- `none`, or a call to the server that fails: the client leaves the queue, prints
  `Kiln Building locally. <reason>. Result is not cached.` (unless `--quiet` is set, or the reason is empty
  for intentional silent passthrough), and becomes the local cargo.
- `moved`, or a call to the worker that fails: the client prints `Kiln Leaving <worker>: <reason>. Reassigning.`,
  sends `POST /v1/asks/{ask}/lost`, and goes on with the worker that the answer names (printing a new route line
  when the next worker takes over). The person who typed the command does nothing. See "Another worker" below.
- `failed`: cargo ended with an error. The client exits with cargo's status. Only successful builds are kept.
- `broken`: the worker could not run the build, for example because a crate could not be downloaded or because a
  Mac cross-build's build script failed with Clang's `fatal error: ... not found` while Cargo recorded no Rust
  compile error (ordinary Rust errors and C syntax errors still end as `failed`). The client explains why and
  builds locally.

Every kiln-owned Cargo status line uses the Cargo status format (`Kiln` padded to 12 columns, bold green when
color is enabled, suppressed by `--quiet`). `Kiln Building on <worker>` and `Kiln Using cached build from <worker>`
are the stable route lines matched by downstream summaries.

### Release versions and update advice

`package.blood` owns the release version (`MAJOR.MINOR.PATCH`). Plain source builds compile `core/build_info.blood`
with `RELEASE = "dev"`; clean release packaging runs `scripts/stamp-release.sh` to derive `RELEASE` from
`package.blood` before building. `kiln --version` (and `kiln version` / `kiln -V`) prints `kiln <RELEASE>` offline
without touching `KILN_HOME` or the network.

The server stamps its compiled `RELEASE` into the optional `server_version: str = ""` field at the HTTP response
boundary (`server/server.blood`) on:

- `GET /v1/status` (`Status.server_version`) for both admin and approved-machine identities; and
- the initial `POST /v1/asks` reply (`Turn.server_version`) for every routing outcome (`waiting`, `yours`, `held`, and
  `none` local choices). Later `GET /v1/asks/{ask}` polls and `POST /v1/asks/{ask}/lost` reassignments leave
  `server_version` empty.

Older readers ignore the unknown `server_version` field, and newer readers default an absent field to `""`. Clients
never send a separate version request during builds, and version reporting does not change scheduler decisions,
SQLite tables (`TABLES = 6`), cache keys (`kiln request 3\n`), or transport routes. Stable `MAJOR.MINOR.PATCH`
versions are compared numerically; `"dev"`, missing, malformed, same, or older versions produce no advice. Advice is
active on release builds (`kiln.version.UPDATER_AVAILABLE = true`) and skipped on plain `"dev"` builds:

- `kiln status` compares `Status.server_version` independently on each call and prints
  `Server <version> is newer. Run kiln update to update this client.` when the server is newer.
- Interactive (`stderr` TTY), non-quiet, normal human-format (`--message-format=human`) Cargo invocations check the
  first `POST /v1/asks` reply only, atomically claim `$KILN_HOME/notices/<sha256>` with `CreateNew` (`O_CREAT | O_EXCL`),
  and print `Kiln Server <version> is newer. Run kiln update.` once per `(server, release)`. Write failures skip the
  reminder and never fail the build; quiet, non-human, noninteractive, passthrough, and reassignment paths never create
  markers or print reminders.

### Verified installation, updates, and rollback

`kiln update [--version X.Y.Z | --from URL] [--prefix DIR]` installs, updates, or rolls back `kiln` and its Cargo
wrapper as one verified pair under `~/.local/share/kiln` (or the active managed prefix when invoked from
`<prefix>/releases/<digest>/bin/kiln`, or `--prefix DIR`):

```text
<prefix>/
  .kiln-install               ownership marker (`kiln-install-v1`)
  .lock                       activation lock (`flock`)
  bin/kiln   -> ../current/bin/kiln
  bin/cargo                   stable launcher (`# kiln-launcher v<number>`, currently `v1`), installed once
  current    -> releases/<digest>
  releases/<digest>/          verified archive members
  meta/<digest>.json          per-member SHA-256 manifest for offline rollback checks
```

- **Bootstrap and sources.** First install verifies a release archive (`kiln-<os>-<arch>.tar.gz`) against `SHA256SUMS`,
  extracts its `bin/kiln` into a temporary directory, and runs `bin/kiln update --from file:///.../kiln-<os>-<arch>.tar.gz`
  (never piping a remote script into a shell). `kiln update` resolves `https://api.github.com/repos/SolenesInc/kiln/releases/latest`
  once and uses that release's `SHA256SUMS` and platform archive assets; `kiln update --version X.Y.Z` checks for a
  unique integrity-verified retained release in `<prefix>/releases/` first (enabling immediate offline rollback) and
  otherwise fetches `tags/vX.Y.Z`; `kiln update --from URL` accepts `https://` or absolute `file:///` archive URLs with
  an adjacent `SHA256SUMS` file. HTTP 403 and 429 from the GitHub API report that the hourly limit for requests without
  an account is used up and advise trying again later or using `--from`.
- **Transport and archive checks.** Every network download runs `curl -q` with an isolated empty `HOME`/`CURL_HOME`/
  `XDG_CONFIG_HOME` (ignoring `.curlrc` and `.netrc`), no kiln or GitHub credentials, URLs passed via a `0600` config
  file (never in `argv`), `--proto =https --proto-redir =https`, `--connect-timeout 15`, stall detection
  (`--speed-limit 1024 --speed-time 30`, with no fixed wall-clock `--max-time` so slow moving downloads finish while
  stalled transfers abort cleanly), and hop-by-hop redirect validation (`--max-redirs 0`, max 5 hops, rejecting
  non-HTTPS schemes, embedded userinfo, and untrusted hosts on the GitHub origin before connecting). Plain HTTP is
  refused in every build. The installer verifies `SHA256SUMS` strictly (`<64-lower-hex>  <basename>`, exact match),
  decompresses gzip in-process under a 128 MiB tripwire, and inspects the tar stream strictly through
  `kiln.archive.walk_tar_with_offsets`: it requires `bin/kiln` and `bin/cargo` (0755) plus `LICENSE`,
  `THIRD-PARTY-NOTICES.md`, and `release.json` (0644), accepts additional regular files with clean relative paths and
  mode 0644 or 0755 (creating parent folders as needed), and refuses links, directories, duplicates, parent-folder path
  collisions, traversal, special bits, and AppleDouble files before writing any file. `scripts/release.sh` keeps the
  publisher's exact per-platform member list. `release.json` requires valid `version`, `os`, and `arch`, ignores
  unknown keys for forward compatibility, and refuses duplicate keys. Before activation, the installer executes
  `<stage>/bin/kiln --version` (30 s timeout — set >60× past the slowest measured macOS arm64 cold first launch of
  281–469 ms idle and 250–379 ms all-cores-busy across 10 distinct-CDHash binaries each on 30 December 2026 — clean
  env, nonexistent `KILN_HOME`) to catch unsupported CPU architectures, older Linux glibc (< 2.38), or macOS Gatekeeper
  quarantine (blaming quarantine only when `com.apple.quarantine` is actually present on the staged binary).
- **Atomic activation, launcher pinning, and unmanaged directories.** Staging runs outside `<prefix>/.lock` in a private
  `0700` `.staging-*` directory guarded by a non-blocking `.busy` flock (swept automatically after a crash). Retained
  releases are verified against each release's own recorded member list and SHA-256 hashes in `meta/<digest>.json`
  plus the required core members so upgrades and rollbacks work across release layouts. Activation acquires
  `<prefix>/.lock`, re-reads `current`, prevents an automatic `Latest` update from downgrading a newer active release,
  moves the verified tree into `releases/<digest>`, installs `<prefix>/bin/cargo` and `<prefix>/bin/kiln` once
  (recognizing any `# kiln-launcher v<number>` header so rolled-back clients accept prefixes written by newer releases),
  and atomically replaces `<prefix>/current` via `rename`. The stable launcher reads `<prefix>/current` once into a
  physical path (`_kiln_pinned_bin`) and sources `<digest>/bin/cargo` with the original `$0` entry path so a concurrent
  swap cannot mix releases. The installer refuses to overwrite `KILN_HOME`, Git checkouts, symlinks, or unmanaged
  directories (such as an older source install with `bin/` and `.commit`).
- **Rollback, recovery, and removal.** Roll back to a prior verified release with `kiln update --version <older>`.
  Recover from an interrupted initial install by rerunning the same `kiln update` command (or deleting the incomplete
  `<prefix>` folder and retrying). Remove the wrapper without deleting keys or caches in `KILN_HOME` (`~/.kiln`) by
  removing `<prefix>/bin` from `PATH` and deleting `<prefix>`.

A message with pieces is a row of: 32 bytes of checksum, 4 bytes of length with the lowest byte first, and the
compressed piece. The receiver unpacks each piece to at most 8 MB and compares the checksum before it stores
the piece. When fetching missing pieces from a worker, the client fetches up to four 8 MB batches in parallel.
For multi-piece files (> 8 MB), both worker artifact collection (`add_parallel`) and client binary placement
(`write_file_mode_parallel`) hash, compress, and decompress bounded batches of up to 8 pieces in parallel
(keeping at most 64 MB of uncompressed chunks live in memory). Plain binaries placed in `<target_dir>` also
write a tiny stat stamp note under `<target_dir>/kiln/placed/` (using the same 2 s racily-clean guard as
unpacked link inputs) so same-size debug edits and unchanged `Kept` hits skip re-hashing large ELFs while
still catching out-of-band modifications.

### Which machine

`choose` in `core/choose.blood` picks the machine, and does nothing else. It knows of every machine what
`choose.Machine` says, and it takes the first rule that fits:

1. A build whose result a worker has, or that a worker does now, goes there (preferring the asking machine's own
   worker when several hold a result).
2. A build stays at its home when that home already has the build's Rust version, however busy that is.
3. It leaves the home when that takes no builds, lacks the Rust version, or would wait there for longer than it takes
   from nothing and another machine should finish it sooner.
4. A build without a home goes where it should be finished first. Between workers, one that must download the Rust
   release counts as finishing 20 s later (measured: 153–163 MB downloads and unpacks in ~4–5 s on a fast link, ~16 s
   at 100 Mbit/s, and up to 19 s on a cold CDN). Against the asking machine itself, that 20 s does not count, so a
   worker still fetches the release for the team instead of stranding the build locally. When two machines are equal in
   expected finish, the less busy one gets it: load divided by cores, plus one for each build that the machine got and
   does not show in its load yet. The load is an average over a minute, so a build counts beside it for a minute.

A worker's heartbeat carries `Beat.rusts` (all versions currently on disk, read fresh on every beat), `Beat.rust_from`
(the oldest stable release it downloads on demand, currently `"1.70.0"`, or `""` for older workers), and
`Beat.rust_failed` (releases it could not provide in the last 5 minutes, with reasons). `refusal` rejects a worker
that lacks the requested Rust version when:

- `rust_from` is empty (`"<worker> does not have Rust <X>"`);
- `<X>` is not a stable `1.<minor>.<patch>` release (`"<worker> does not have Rust <X>, and downloads only stable releases"`);
- `<X>` is older than `rust_from` (`"<worker> does not have Rust <X>, and downloads 1.70.0 and later"`); or
- `<X>` is in `rust_failed` (`"<worker> could not get Rust <X>: <why>"`).

`kiln status --verbose` appends `(downloads others from <rust_from>)` to the worker's `Rust:` line when `rust_from`
is non-empty. If a download, verification, or self-check fails during a build, the worker records the failure for
5 minutes and ends the build as `moved` (`could not get Rust <X>: <why>`) so the server reassigns it to another worker
or falls back locally with the reason. Warm builds end as `broken` instead so they do not loop on one worker.

Compiled crate history in `server/log.blood` keys `compiled.mode` as `<mode>@<rust>` (while `"files"` stays
version-independent) so switching Rust versions marks crates uncompiled without changing `TABLES = 6`.

When the asking machine also runs a worker that answers (matching the client's machine name), "this machine" means that
worker: no separate unsandboxed client choice is added, so every build handled by kiln runs in a worker sandbox and its
result is kept like any other. When the asking machine has no answering worker (such as a Mac), it remains a choice of
its own with its load of that moment unless `KILN=remote` is set; when chosen, the answer is `none` and the home is the
client's own target folder. When no worker can take the build, the client builds locally as well without moving the
home. Whenever a build runs outside kiln (`KILN=local`, an unhandled command or project, no worker that can take it, or
a local choice on a machine without a worker), the client's `Kiln Building locally.` line states that the result is
not cached (suppressed by `--quiet`).

### The expected finish

The server adds up how long a build would wait, send, compile and fetch on each machine. It writes this into its log for
each build that it finds a machine for, with the machine that is least busy, and later with the time that the build took.
`kiln log` shows it.

- The client names the crates that a command needs, with the size of their packed source. Its last call for a build,
  `POST /v1/asks/{ask}/done`, says how long each part took and how much it sent and fetched.
- A worker's report has the time of each crate that it compiled, from mbx's records. The server keeps one time for each
  crate and mode (`check`, `debug`, `release`), whichever machine it came from. A crate that nobody compiled yet counts
  by its size.
- The server remembers which crates each machine has compiled. Those cost nothing there.
- For each machine it learns a pace: how long cargo worked on builds from nothing there, against what their crates
  said. A machine without one counts as the average of the others. A pace is forgotten after a day without such a build,
  so that a machine that was slow once is tried again. The client's own machine never gets one, and its builds have no time
  in the log, because the client becomes the local cargo.
- The builds that a worker already has divide its free cores. When it has no place left, their expected times count as
  waiting for remote builds; a build from the worker's own machine does not wait for another home's place.

Measured on 29 December 2026: ten different builds asked at once, each round from empty stores, with two
x86-64 Linux workers, of which the second had a load of 50 to 79. When kiln chose the least busy machine, all ten were
finished after 122 s (median of 5 rounds, 67 to 132 s). With the expected finish it was 45 s (4 rounds, 31 to 81 s). The
least busy machine takes every build for equal, so the longest one went to the loaded worker. Half of the expected times
were within a factor 1.55 of the real ones.

### Priority, preemption, and another worker

Builds have four priority tiers (`Ask.priority`, set from `KILN_PRIORITY`, defaulting to `user`): `landing` > `user` >
`github` > `warm`. The server orders waiting builds by `(priority, id)`, ignores strictly lower-priority builds when
estimating wait time on a worker, and preempts the lowest-priority running build on a full worker when a higher-priority
build is waiting. Preemption travels in `Beaten.cancel` (`Cancel { build, preempt: true }`); the worker stops that build,
reports it `moved`, and the server moves it to another open worker or re-queues it behind the higher-priority build.
While any build is active on a worker, it heartbeats every 0.5 s instead of 3 s so preemption and warm-ref superseding
react promptly.

A worker separates **soft** and **hard** closure in `worker/room.blood` (`Beat.closed` and `Beat.hard_closed`):

- **Soft closure (CPU load):** when other processes leave fewer than `cores / 6` free cores, `Beat.closed` becomes
  `"is busy with other work"` while `Beat.hard_closed` stays empty. Remote (`user`, `github`) and `warm` builds yield
  and move elsewhere, while `landing` builds and builds from the worker's own machine (`Grant.own_machine`) are still
  accepted and are not bounced by CPU load (since an own-machine build would run on that machine anyway).
- **Hard closure (memory, disk, or startup):** when free memory drops below 1 GB (re-opening at 3.2 GB) or free disk
  drops below 5 GB (re-opening at 20 GB), `Beat.hard_closed` is set. Every build, including own-machine and `landing`
  builds, stops and moves.

A worker that is silent for 25 s, is revoked, or cannot be reached by the client loses its builds as well.

The server gives such a build to another machine, and never again to one that lost it. The build starts from nothing
there, and its home moves with it. A client does not wait for the server to notice: the first call that fails is
enough. A worker that a client cannot reach is not offered to that client again for five minutes, or until
the worker starts again.

### Warm refs

The server keeps a `warm_refs` table of `(repo, ref, dir, command, target, env, poll_seconds)` targets, loaded from
`--config <file>` (`[[warm]]` entries) or managed with `GET/POST /v1/warm`, `DELETE /v1/warm/{id}`, and
`POST /v1/warm/poll` (`kiln warm list|add|remove|poll`).

1. When a warm ref is due for a poll, the server hands `(repo, ref)` to one answering worker in `Beaten.check_refs`.
2. That worker runs `git ls-remote` off its heartbeat loop and reports the commit SHA in `Beat.refs`.
3. **Newest commit only:** when a newer commit arrives on a `(repo, ref)`, the server drops queued builds for older
   commits and sends `Cancel { build, preempt: false }` in `Beaten.cancel` to stop any running older warm build.
4. When a worker has a free place and no higher-priority build waits, the server schedules the newest commit at
   `warm` priority and hands `WarmJob` in `Beaten.warm_jobs`. Each warm ref stays pinned to its warm home worker
   (`warm_refs.worker`) while that worker is open, answering, and supports `target`, so incremental builds reuse its
   warm `target/` and `/mbx` and unchanged keys hit `read_result` immediately; it only moves to another open worker
   when its pinned worker is closed or down.
5. The worker checks out the commit, discovers `kiln.toml` upward from `checkout / dir` bounded by `checkout_real`
   (supporting per-workspace `kiln.toml` files that set relative `root = ".."` to mount the repo root at `/src`),
   resolves `rust-toolchain(.toml)` (exact `1.<minor>.<patch>` releases >= 1.70.0 are downloaded if absent; `1.<minor>`
   uses the newest local `1.<minor>.*` or verifies `channel-rust-1.<minor>.toml` and downloads its release; `stable` or
   unspecified uses the newest local toolchain),
   runs `cargo metadata --no-deps` (sandboxed), filters active `[[fetch]]` entries by `target` and excludes their
   destinations from `Request.files`, and builds the exact same canonical `/src` `Request` and `key` as a pushing
   client (`core/project.blood`). Before compiling, if the worker does not already hold `key` locally, it reports
   `(build, key)` to `POST /v1/worker/warm-key` (`WarmKey` -> `WarmKeyed`). If any answering worker in `(zone, image)`
   already holds `key` in `results`, the server marks the warm ref `ready` (pinned to that holder) and answers
   `already_kept: true` so the worker skips compiling. Otherwise, the server records `builds.key` while compiling; the
   worker compiles in its warm `home`, stores the result in `zones/own/results/<image>/<key>`, and reports
   `Ended { kept: true, key }`.
6. Any pushing client on any worktree of that commit computes the identical `key`. If an answering worker already holds
   `key`, the client immediately receives `state: "held"`. If a warm build for `(zone, image, key)` is currently
   in-flight on an answering worker (having reported its `key` via `/v1/worker/warm-key`), the server elevates that warm
   build's priority to `min(existing_priority, ask_priority)` and holds the client ask in `state: "waiting"` (`ahead: 1`,
   `why: "A matching warm build is already running"`) on that
   worker; when the warm build finishes and inserts into `results`, the client's next poll transitions straight to
   `state: "held"` on that worker. If the in-flight warm build fails, is superseded, or its worker disconnects, the
   waiting client ask is automatically rescued onto normal worker scheduling on its next poll.

### What each side checks

- The worker asks the server about every ticket that it has not seen. The answer names the address, priority, and
  whether the build is for the worker's own machine (`own_machine`). The
  worker accepts a request only if the request's checksum is the key in that address, `root == "/src"`,
  `target_dir == "/target"`, `dir` and `workspace` stay inside `/src`, and no `Request.env` entry overrides a
  sandbox-owned variable.
- The worker checks every path in a request, and the client checks every path in a result, before it writes
  anything. No path is absolute, contains `..`, or lies under a file or a link.
- Active `Request.fetches` are sorted deterministically by `(dest, sha256)`, use `https://` URLs (allowing loopback
  `http://127.0.0.1:` / `http://localhost:` only when `KILN_ALLOW_HTTP_FETCH=1` for local E2E tests, never leading `-`
  or whitespace/control chars), carry a 64-lower-hex `sha256`, target non-overlapping safe relative `dest` paths
  (no `.git`, `.env`, `.env.*`, or `target/`), and never collide with any path in `Request.files`.
- After the build, the worker reads programs from the target folder only when the sandbox and all its
  processes are gone. It refuses a program that is a link.

### Who gives up when

The server has no timer. It brings the queue up to date at the start of every request.

| After | What happens |
| --- | --- |
| 25 s without a report | The worker counts as gone. Another machine gets its builds. |
| 30 s without a poll | A waiting client has left the queue. |
| 30 s between a turn and the first call to the worker | The next build gets the turn. |
| 30 s without a question about progress | The worker stops the build. A client that is stopped with Ctrl-C says so at once. |
| 5 minutes after a failed Rust download | The worker stops reporting that release in `rust_failed`, so it may be tried again. |

Two clients that ask for the same address share one build.

A worker has a place for each four cores for remote and warm builds, so a small build does not wait for a long one.
Builds from the worker's own machine start without waiting for a place (so they never queue where local cargo would
start at once), while builds in one home still run one after the other. The worker dispatches each assigned build on
its own task, and all builds share one mbx store whose scheduler admits compilers of all of them from one budget of
cores and memory.

Measured on a 16-core, 24 GB x86-64 Linux host on 29 December 2026, with crates of a multi-crate Rust workspace. An edit that takes 3.5 s alone took
4 to 11 s beside a release build, and the release build took 100 to 105 s instead of 99 s. With one place, the edit
would wait for up to those 99 s. Two release builds at once, each with an mbx store of its own, had up to 64 compiler
processes. With one store for both they had 16, and 17 GB of memory stayed free.

A new worker builds no sample to show its speed: it counts as the average until it finished a build. It does check an
empty crate each time it starts, before it takes builds. mbx breaks when several first builds make its store at once: 22
of 200 failed, and none of 200 after such a check. A second zone would need the same for its store.

### State

The server keeps everything in `kiln.sqlite`: machines, warm refs, workers, homes, builds, asks and results (schema
version `TABLES = 6`; `machines` and `warm_refs` persist across schema upgrades). It works through each request in one
transaction. A backup job may copy the file while the server runs, so the server waits up to 5 s for the write lock. After a
restart, it counts all the times above from its start.

A worker's results are the files in `zones/<zone>/results/<image>/<key>`. A result appears by one rename,
after all its pieces. The worker reports every result when it starts, so the server's index follows the disk.
The worker removes the pieces that were unused longest when they pass `--results-gb`, then the results that
miss a piece. It removes the homes that were unused longest when they pass `--homes-gb`.
Downloaded Rust toolchains live in `<worker>/toolchains/<image>/rust-<version>` (committed atomically by one rename
after signature verification, SHA-256 verification, sandboxed `rust-toolchain` preparation, and an empty-crate check for
both Linux and Apple silicon), with a `rust-<version>.used` timestamp file beside each folder. Concurrent builds
requesting the same release share one download via `FetchLocks`; if the downloading build is cancelled, the next waiter
takes over without recording a failure. Past the 10 GB budget (~12 releases at 0.78 GB each), the worker evicts the
least-recently-used toolchain while never removing one whose in-memory active-user count is non-zero (renaming away
under the same lock that tracks users). On worker restart, `.tmp-*`, `*.gone`, orphaned `.used` files, and folders for
older images are removed.

### On-demand Rust downloads and trust

A worker downloads missing stable releases (`1.<minor>.<patch>` >= 1.70.0) from `https://static.rust-lang.org` (or an
`https://` / loopback `http://` mirror named by `KILN_RUST_SERVER`). The worker parses `Request.rust` into two integers
(`kiln.rust_release.Release`) independently of the server's `Ask` check before constructing any URL or path, rejecting
non-stable, pre-1.70, and malformed strings with zero network requests.

| Who | Can | Cannot |
| --- | --- | --- |
| Someone on the network, or a bad mirror | stop or delay a download | give a worker another toolchain: the signature, the version and the checksums stop it |
| An approved client | make workers download real Rust releases from 1.70, about 60 of them, and push unused ones out | cause any other download, name a path, or choose the server |
| A project's build | run with the toolchain it asked for | change that toolchain, which is mounted read-only and prepared before any project code runs |
| Someone with Rust's signing key and server | give everybody a bad compiler | more than the same person can do through rustup |

`curl` (with stall detection: `--connect-timeout 15 --speed-limit 1024 --speed-time 30`, no fixed `--max-time`), `xz`,
and reading the manifest run outside the sandbox. `gpgv` (against Rust's public key `image/bin/rust-key.gpg`,
fingerprint `108F 6620 5EAE B0AA A8DD 5E1C 85AB 96E6 FA1B E5FE`), `tar`, and `image/bin/rust-toolchain` run inside the
image's network-free sandbox. No downloaded byte reaches `xz` or the manifest parser before its GPG signature or
SHA-256 checksum is verified, and `pkg.rustc.version` must match the requested release so a genuine manifest for another
version cannot be replayed under a different name.
The worker keeps a bounded (10,000-entry) in-memory stat cache of hashed collected artifacts and kit inputs
(keyed by zone, device, inode, size and mtime; re-hashing anything modified within the last 2 s and verifying
every cached piece still exists in the zone's piece store with `has`).

## The sandbox

`worker/sandbox.blood` lists everything that a build can see. `bwrap` starts every sandboxed step (`fetch`,
`metadata`, `prefetch`, `build`) with `--unshare-all --unshare-user --disable-userns`, so a build gets its own
processes, users and network and cannot create nested user namespaces inside the sandbox. CPU priority is
applied per build rather than across the whole worker service:

- **Own-machine builds (`Grant.own_machine == true`):** run at normal priority (plain `bwrap`), matching local
  `cargo`.
- **Remote and warm builds (`Grant.own_machine == false`):** run under `chrt --idle 0 nice -n 19` (Linux
  `SCHED_IDLE`, probed once at startup with `chrt --idle 0 nice -n 19 true`), falling back to `nice -n 19` when
  `chrt` is unavailable or refused.

Because own-machine builds execute inside the worker, README.md ("Linux worker service and CPU priority") recommends running the
worker's systemd service at normal CPU weight (without `CPUWeight=idle`, `Nice=19`, or `IOSchedulingClass=idle`).
Measured on a 24-core x86-64 Linux host (30 December 2026): within the worker's cgroup, `chrt --idle 0 nice -n 19` takes
`0.03%` CPU beside a normal-priority own-machine task (`99.97%`). Across sibling cgroups that both have the
Linux `cpu` weight controller enabled at equal `CPUWeight=100`, `SCHED_IDLE` does not override cgroup weight
(`39.7%` share on that 24-core host), so a dedicated worker that never serves own-machine builds may still set
`CPUWeight=idle` on its top-level slice.

| Inside | From | Build may write |
| --- | --- | --- |
| `/usr`, `/etc` | the build image (includes `libfontconfig1-dev`, `libssl-dev`, `libwayland-dev`, `libxkbcommon-dev`) | no |
| `/opt` | tmpfs remounted read-only, with `/opt/kiln`, `/opt/zig`, and only the build's selected `/opt/rust-<version>` (from the image or `<worker>/toolchains/<image>/rust-<version>`) bound read-only | no |
| `/src` | the request's files, and nothing else | no |
| `/src/<dest>` | hash-verified `[[fetch]]` cache (`<worker>/fetches/<sha256>-s<strip_components>`) | no |
| `/target` | the home | yes |
| `/cargo` | downloaded crates of the zone | no |
| `/mbx` | compiled crates of the zone | yes |
| `/kits`, `/zig-cache` | link kits of the home, C cache of the zone | yes |
| `/tmp`, `HOME` | empty memory | yes |

There is no network, no variable of the worker, and no other folder of the machine. The request may set only
variables that change compilation (such as `RUSTFLAGS` and `CARGO_PROFILE_*`) plus variables explicitly listed in
`kiln.toml`'s `env`, and neither the client nor `parse_request` permits overriding sandbox-owned variables (`PATH`,
`HOME`, `CARGO_HOME`, `CARGO_TARGET_DIR`, `MBX_*`, `KILN_*`, `ZIG_*`, `CC_*`, `CXX_*`, `AR_*`, `SDKROOT`,
`CARGO_TARGET_*_LINKER`). Local build-strategy settings such as `CARGO_INCREMENTAL` stay on the client (including on
local fallback) and do not enter `Request.env`. The sandbox's own variables always win.

The worker always invokes cargo with `--color always --message-format json-diagnostic-rendered-ansi`, capturing stderr
in `log` (`Result.output`) and stdout JSON lines in `messages` (`Result.messages`). `GET /w1/progress/{from}?m={m}`
streams both. The client renders them according to its `--message-format` (`human`, `short`, `json`, or
`json-render-diagnostics`) and `--color`, rewriting `/src` and `/target` back to the client's real worktree and target
folder (including `Program` metadata and emitted `compiler-artifact` / `compiler-message` JSON lines). Because the
worker invocation is canonical, all message formats, `--target-dir` values, worktrees, and warm refs share one cache
key and `/mbx` cache.

**Crates and declarative fetches come first.** A build has no network, so the worker downloads crates and any active
`[[fetch]]` entries in the zero-project-code fetch phase before starting the build sandbox:

- Crates: once for each `Cargo.lock`, `cargo fetch --locked` runs with a network starting in `/` where cargo does not
  read the project's `.cargo/config.toml`. Private registries therefore do not work yet.
- Declarative `[[fetch]]` assets: for each active `Fetch` in `Request.fetches`, the worker checks its shared cache at
  `<worker>/fetches/<sha256>-s<strip_components>` (or `<sha256>-file` for non-archive files, deduplicated across
  concurrent builds). On a miss, it downloads the URL with
  `curl -fsSLg --retry 3 --connect-timeout 15 --speed-limit 1024 --speed-time 30 --proto =https --proto-redir =https`
  (or `=http,https` for loopback when
  `KILN_ALLOW_HTTP_FETCH=1`), verifies the SHA-256 byte-for-byte before unpacking, inspects raw tar headers for
  `.tar.gz`/`.tgz`/`.tar.xz`/`.tar` archives first (rejecting absolute paths, `..`, devices/FIFOs, header/payload
  desyncs, and escaping symlinks/hardlinks), extracts with `--no-same-owner --no-same-permissions --exclude=._*`
  (normalizing owner permissions, verifying resolved and dangling symlink chains stay inside the unpack dir),
  commits atomically via temp dir/file + rename, and bind-mounts each verified entry read-only at `/src/<dest>`.
  Non-archive URLs are stored and bind-mounted as single files.

A project with git submodules builds on the client. A build that needs a tool that the image lacks fails, and
`KILN=local` builds it.

**Paths stay the same on every worker.** mbx and rustc put paths into their keys and into programs. Do not
change a path in the table without raising the number in the key.

**Homes make builds incremental.** The worker writes only files that changed, so the others keep their time
and cargo compiles only what depends on the change. `files.json` in the home lists what is there. It is
gone while the folder changes. If the worker stops in between, the next build starts from an empty folder.

**Workers share compiled crates.** Each worker's heartbeat response (`Beaten.peers`) lists the URLs of other answering
workers running the same build image. Every worker serves read-only mbx remote-cache v1 endpoints on its existing TCP
4380 listener under `/m1/{zone}/v1/` (`capabilities`, `action-manifests/{algo}/{hash}/{size}`,
`action-results/{algo}/{hash}/{size}`, `action-results:batch`, `blobs/{algo}/{hash}/{size}`, and `blobs:pack` with
zstd compression), reading directly from `zones/{zone}/mbx/actions/` with zero duplicate storage or upload overhead.
Every `/m1/` request requires an approved worker's `Authorization: Bearer` key, verified against the server via
`POST /v1/worker/peer` (cached for 5 minutes); clients and unapproved machines are refused, and zones never mix.
Before starting the network-free build sandbox, when at least one peer is answering, the worker runs `mbx prefetch`
in a zero-project-code fetch sandbox pointing at a worker-local `127.0.0.1` loopback proxy (`/p/{zone}/v1/`) that
attaches the worker's bearer key and aggregates across `Beaten.peers`. If no peer holds a manifest or a peer is
unreachable, prefetch is skipped and the build proceeds offline as usual.

Measured on 29 December 2026 on a 16-core x86-64 Linux host (`ubuntu-24.04` image, `mbx 2.6.1-fork.1`, 43 compiler actions from `serde`,
`serde_json`, `regex`, `clap`, `toml`): 210.1 MB raw mbx store compressed to 52.2 MB on the wire with zstd (4.02×);
direct tailnet RTT between workers was 1 ms (LAN) and 8 ms (WAN, 38–81 MB/s), making transfer ~0.5–1.4 s
against 14.2 s cold compile time.

## Programs for the Mac

The worker compiles for `aarch64-apple-darwin` but has no Apple SDK. `image/bin/mac-link` stands in for the
linker: it expands `@<response_file>` arguments, resolves `-l<name>` and `-l <name>` static archives
(`lib<name>.a`) against `-L` search directories while keeping unresolved system `-l` flags, rewrites
`-filelist` / `-Wl,-filelist,<path>` (`FILELIST/<name>`) and `-exported_symbols_list` / `-order_file` /
`-force_load` (`-Xlinker <flag> -Xlinker IN/<name>`), and saves all inputs and arguments as a kit. Non-ephemeral inputs
under `CARGO_TARGET_DIR`, `/opt`, and `/src` are pooled read-only under `/kits/.pool` and hard-linked into
each kit's `in/` folder within the single `/kits` bind mount, so identical `.rlib` and static `.a` files
share one inode across binaries and incremental edits.
After the sandbox exits, the worker still refuses any symlink or path outside the kit (`check_plain_stat`),
and sweeps abandoned `.tmp.*` files and unreferenced pool files (`nlink == 1`) after verifying `.pool` itself
is a plain directory inside the home's kits folder. The result names the kit's pieces.

For stripped builds, `image/bin/rust-toolchain` (called inside the image sandbox by `image/build.sh` to unpack and
prepare each Rust toolchain) inspects the toolchain's host `rust-objcopy` with `readelf -d` when present (Rust 1.84+;
older releases lack `rust-objcopy` and are accepted without error). When its
loader path misses a required `libLLVM` library that sits in the toolchain's top-level `lib/` folder, `rust-toolchain`
creates a relative symlink inside that toolchain's `rustlib/<host>/lib/` folder so `rust-objcopy` runs under
`--clearenv` without a global `LD_LIBRARY_PATH`, leaving already-working layouts untouched. Because `rustc` invokes
`rust-objcopy` after `mac-link` on the 41-byte `KILNKIT <id>` placeholder, `rust-toolchain` moves the binary to
`rust-objcopy.real` and installs `image/bin/rust-objcopy-wrapper` at `rust-objcopy`. For an exact `KILNKIT <id>`
placeholder with an existing kit under `KILN_KITS`, the wrapper appends `-Xlinker -S` (`--strip-debug`) or
`-Xlinker -S -Xlinker -x` (`--strip-all`) to `$KILN_KITS/<id>/args` so the Mac's own linker strips the final binary.
Any other option or a missing kit on a placeholder fails with an error; every non-placeholder call runs
`rust-objcopy.real` unchanged.

The client unpacks shared link-kit inputs once into a content-addressed cache under `$KILN_HOME/unpacked/`
(preserving linker filenames/extensions, written atomically with mode `0444`, checked against a stat stamp
and re-verified within 2 s so corrupted files are re-unpacked from the piece store, and pruned oldest-first
under 5 GB with a 60 s grace window), validates every kit argument against the strict allowlist in
`core/mac_link.blood`, rewrites `IN/<name>` and `FILELIST/<name>` arguments to local unpacked paths, and links
multiple programs in parallel (up to `clamp(cores / 2, 1, 8)`) with the Mac's own `cc`. C and C++ code are
compiled by zig (`image/bin/mac-cc` and `image/bin/mac-cxx`, isolating `--version` probes in `/tmp`, passing
`-idirafter /opt/kiln/mac-include` for compatibility stubs such as a minimal `<sys/syscall.h>` used by `jemalloc`
after disabling deprecated macOS `syscall(2)`, and defining `_LIBCPP_HAS_VENDOR_AVAILABILITY_ANNOTATIONS=1` for
C++), without Apple's headers. When a Mac build script fails with Clang's `fatal error: ... not found` (and Cargo
recorded no Rust compile error), the worker reports `broken` with that line so the Mac client falls back to local
Cargo cleanly.

**Allowed Mac linker options (`core/mac_link.blood`).** The client never passes unknown options, compiler flags,
`-L`/`-F` search paths, raw host paths, `@response` files, or non-object source files (`IN/*.c`, etc.) to `cc`.
It unwraps `-Xlinker` and `-Wl,` into a linker token stream and checks every option and its value count/kind,
verifies every referenced `IN/` and `FILELIST/` entry before fetching or linking, and runs `cc` inside a
guaranteed-empty temporary working directory so `@rpath/...`, `@loader_path/...`, and `@executable_path/...`
tokens can never match a checkout file and trigger `cc`/`ld` response-file expansion. Any disallowed option,
missing kit input, or malformed value stops the link immediately (`Fatal`, naming the option) without running
`cc` or falling back to local cargo:

- **Inputs:** positional `IN/<leaf>` (`.o`, `.rlib`, `.a`, `.dylib`, `.tbd`), `FILELIST/<leaf>` (each line a
  linkable kit input leaf, rewritten to `-Xlinker -filelist -Xlinker <local>`).
- **Driver (`cc`) options:** `-nodefaultlibs`, `-nostdlib`, `-dynamiclib`, `-bundle`, `-dead_strip`, `-ObjC`,
  `-all_load`, `-pie`, `-no-pie`; `-arch <arm64|x86_64>`; `-mmacosx-version-min=<ver>`,
  `-mmacos-version-min=<ver>`; `-framework <ident>`, `-weak_framework <ident>`; `-l<lib>`, `-l <lib>`,
  `-weak-l<lib>` (joined-only; rejecting names that collide with reserved `-l*` Apple `ld`/`clang` flags such
  as `-lto_library`, `-ld64`, `-load`, `-load_hidden`, `-lazy_*`);
  `-install_name <@rpath/...|@loader_path/...|@executable_path/...|rel_path>`;
  `-compatibility_version <ver>`, `-current_version <ver>`; `-u <symbol>`;
  `-undefined <error|warning|suppress|dynamic_lookup>`; `-Xlinker <tok>` and `-Wl,<tok,...>`.
- **Linker (`ld`) options inside `-Xlinker` / `-Wl,`:** linkable `IN/<leaf>`; `-dead_strip`,
  `-no_dead_strip_inits_and_terms`, `-ObjC`, `-all_load`, `-pie`, `-no_pie`, `-S`, `-x`, `-no_adhoc_codesign`,
  `-mark_dead_strippable_dylib`; `-exported_symbols_list IN/<leaf>`, `-order_file IN/<leaf>`,
  `-force_load IN/<archive(.a|.rlib)>`, `-sectcreate <ident> <ident> IN/<leaf>`;
  `-rpath <@executable_path|@loader_path|@rpath[...]>`; `-install_name`, `-compatibility_version`,
  `-current_version`, `-framework`, `-weak_framework`, `-u`, `-exported_symbol`, `-unexported_symbol`,
  `-undefined` (same value kinds as above). Every validated linker token is re-emitted to `cc` via `-Xlinker`.

Cargo puts these programs in `target/aarch64-apple-darwin/debug`. The client also links them to
`target/debug`, where a local build puts them, unless `--target <triple>` was explicitly passed (in which case
the client writes only to `target/<triple>/<profile>/` to match `cargo --target` without clobbering host outputs).

For client-local Mach-O section embedding, `KILN_MAC_LINK_SECTCREATE="<bin>:<segment>:<section>:<abs_path>"` (or
`"<segment>:<section>:<abs_path>"`) is read only on the client in `client/programs.blood` and never enters `Request`
or `Request.env`. The client validates safe 1–16 character alphanumeric/`_` identifiers and regular-file existence
(failing loudly without falling back to local cargo if invalid or missing), appends
`-Xlinker -sectcreate -Xlinker <segment> -Xlinker <section> -Xlinker <abs_path>` when linking matching non-test Mac
kits, and folds `(segment, section, sha256(abs_path))` into the local linked-program stamp so updating the section
file re-links locally from the already-cached `Kept` kit without recompiling or re-fetching.

## What stays on the client

- `kiln.toml` may live inside a workspace subdirectory (such as `rust/kiln.toml`) and declare a relative `root`
  (such as `root = ".."`). The resolved `root` must contain the `kiln.toml` folder and mounts at `/src`, with
  `inputs`, `extra_inputs`, `[[fetch]].dest`, and `kiln.toml` itself all relative to that `root`; each workspace
  keeps its own `FileCache` and worker `home` (`manifest_dir`) so sibling workspaces build in parallel without
  invalidating each other.
- `cargo metadata --filter-platform <target>` runs first (using `--target <triple>` when passed for `build`, `check`,
  or `clippy`, or `toolchain.host` otherwise). It brings `Cargo.lock` up to date, which the read-only project on the
  worker cannot do. Its output is cached in `$KILN_HOME/cache/` (pruned oldest-first under 500 MB) and reused only
  when `Cargo.lock` exists, the sorted existing non-target file list is unchanged, and every `Cargo.toml`,
  `Cargo.lock`, `.cargo/config*` and `rust-toolchain*` file matches its content hash.
- `git ls-files` chooses the files: tracked and new ones, without ignored ones, plus any relative paths declared in
  `kiln.toml`'s `extra_inputs` (which may be gitignored) and the project's `kiln.toml`. Paths covered by an active
  `[[fetch]].dest` are excluded from `Request.files` so clients match clean warm checkouts without uploading prebuilts.
  `.env` and `.env.*` never leave the client, tracked or not and even inside `extra_inputs`. Neither does the target
  folder (`target/` or `--target-dir`). File piece hashes are cached per workspace in `$KILN_HOME/cache/` (under the
  same 500 MB budget), re-hashing any file whose mtime or ctime is within 2 s of now and never persisting entries
  inside that window so rapid same-second edits never serve stale hashes.
- Cross-target `--target <triple>` is supported for `build`, `check`, and `clippy` when `<triple>` is
  `x86_64-unknown-linux-gnu` or `aarch64-apple-darwin` (without duplicating `--target` in `Request.args`, so cross
  Linux builds share keys with native Linux builds and place executables at `<target_dir>/<triple>/<profile>/` without
  invoking Mac `cc`; building Mac `bin`/`cdylib` link kits still requires a macOS host for the final link, while
  `check`, `clippy`, and `lib`/`staticlib` work from Linux too). Cross-target builds, active `[[fetch]]` builds, and
  `KILN_MAC_LINK_SECTCREATE` builds set `Ask.here = false` so the server never routes them back to local cargo, and
  `KILN_MAC_LINK_SECTCREATE` fails loudly rather than silently falling back to local cargo without `-sectcreate`.
  Foreign-target `run`/`test` and unsupported triples fall back cleanly to local cargo.
- Programs, tests and doc tests run on the client, with Cargo `[env]` resolved on the client from the
  invocation directory (never forwarded in `Request.env`), overlaid with `CARGO_MANIFEST_DIR`,
  `CARGO_MANIFEST_PATH`, and `CARGO_BIN_EXE_<bin>` set to the client's real worktree and target paths.
- Commands and options that `core/cargo.blood` does not list (including `--manifest-path` outside the project root) go
  to the local cargo.
- The user's own `~/.cargo/config.toml` does not reach the worker. Flags that matter belong in the project.
