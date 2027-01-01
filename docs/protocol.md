# Protocol and sandbox

This page is for whoever changes how kiln's parts talk to each other, or what a build may see. The messages
themselves are the structs in `core/wire.blood`. This page says who sends them, in what order, and what each
side relies on.

## The parts

```mermaid
flowchart LR
  C["client<br/>cargo wrapper"] -- "1 ask, poll" --> R["kiln-net relay<br/>public port"]
  R -- "all other requests" --> S["server<br/>loopback"]
  W["workers<br/>image, sandbox, results"] -- "report every 3 s,<br/>check a ticket" --> S
  C -. "private path (first)" .-> W
  CH["kiln-net connect"] <== "relayed, E2E TLS 1.3" ==> R
  R <== " " ==> WH["kiln-net serve"]
  CH <-. "direct UDP (NAT traversal)" .-> WH
  C -- "local HTTP" --> CH
  WH -- "local HTTP" --> W
```

The server never sees a project's files or a result in plaintext. Over a private network (tailnet or loopback),
the client opens plain HTTP directly to the worker and starts no helper. Otherwise, `kiln-net connect` on the
client and `kiln-net serve` on the worker establish an end-to-end encrypted QUIC/TLS 1.3 tunnel (direct UDP when
NATs allow it, or relayed through `kiln-net relay` on the server). A worker never calls a client.

When `kiln-net` is installed beside `kiln`, `kiln server` starts `kiln-net relay` on `--port` (bound to
`127.0.0.1` with `--local yes`, or `0.0.0.0` otherwise) and itself listens on an ephemeral loopback port; if
`kiln-net relay` exits, `kiln server` stops with an error so its supervisor restarts both. Pass `--relay off` to
run today's HTTP-only server without starting a relay, and `--udp-port N` to also run the QUIC Address Discovery
(QAD) UDP listener (storing its self-signed certificate in `<folder>/relay-cert.pem` and key in
`<folder>/relay-key.pem`, mode 600). `GET /v1/relay` (authenticated with any approved `client` or `worker` bearer
key; HTTP 403 for `reader` keys or unapproved keys) serves `{udp_port, cert, pass}` (that machine's own signed team
pass) and is also the server admission check that `kiln-net relay` calls before accepting any WebSocket relay upgrade.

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

1. Optionally, an administrator creates a team key once with `kiln team`. It calls `kiln-net key $KILN_HOME/team.key`
   to create a 32-byte Ed25519 key pair (mode 600, never overwritten on repeat runs) and prints the **team address**
   `<server>#<team-public-key>` (64 lowercase hex characters after `#`). The private half stays on the administrator's
   computer.
2. `kiln join client [SERVER] [--name NAME]` makes 32 random bytes, the machine's bearer key, and keeps them in
   `$KILN_HOME/key` with mode 600. It saves only the plain server URL (without `#<team-public-key>`) in
   `$KILN_HOME/server`, saves the registered machine name in `$KILN_HOME/name`, and sends the key, name and role
   to `POST /v1/join` (`Join { name, role, net }`). The server keeps the bearer key's SHA-256 only.
   - When given a team address (as `SERVER` or in `KILN_SERVER`), `kiln` strips the `#<team-public-key>` fragment before
     any HTTP call or log line, keeps the public team key in `$KILN_HOME/team`, creates (or reuses) a 32-byte Ed25519
     network key in `$KILN_HOME/net.key` (mode 600) via `kiln-net key`, and sends its 64-character lowercase hex public
     half in `Join.net`.
   - When joining without a team address (or from an older `kiln`), `Join.net` is empty and no helper is needed.
3. The server answers `Joined { approved, code, net }` (`net: true` on servers that understand network keys).
   - For a join with `Join.net`, the approval code is the 80-bit fingerprint of the exact text that a pass signs:
     `kiln member 1\n<role>\n<name>\n<public-network-key>\n`, encoded as the first 10 bytes (80 bits) of its SHA-256 in
     four groups of four Crockford Base32 characters (`0123456789ABCDEFGHJKMNPQRSTVWXYZ`, e.g. `K7QF-M2XD-9RTA-B4NW`).
     The joining machine recomputes this fingerprint locally, refuses a mismatched code from the server, and prints its
     own fingerprint.
   - For a join without `Join.net`, the server generates an 8-character random hex code as before. A joining machine
     without a team address (or talking to an older server with `Joined.net == false`) refuses any server reply that
     looks like a fingerprint code (even lowercased or wrapped in escapes), so a hostile server cannot trick an admin
     into signing a team pass for a machine that never joined a team. When an older server answers `Joined.net == false`
     to a team-address join, `kiln` notes that the server does not support team passes yet and uses the private path only.
4. `kiln approve CODE` calls `GET /v1/joining/{code}` with `KILN_ADMIN_TOKEN` to fetch `Joining { role, name, net }`.
   - When `net` is present (or `CODE` has the fingerprint shape), `kiln approve` recomputes the 80-bit fingerprint from
     `(role, name, net)` and refuses to sign or approve if it differs from `CODE` (or if `net` is missing for a
     fingerprint code), catching a hostile server that swapped the key or identity.
   - When the fingerprint matches, `kiln approve` requires `$KILN_HOME/team.key` and `kiln-net` (refusing otherwise so
     a team-joined machine is never approved without a pass), signs `kiln member 1\n<role>\n<name>\n<net>\n` with
     `kiln-net sign $KILN_HOME/team.key` (128 lowercase hex characters), and sends `POST /v1/approve` with
     `Code { code, pass }`. The server likewise refuses `POST /v1/approve` with an empty `pass` for any row that has
     `net`.
   - When the machine joined without a team address (or runs an older `kiln`), `kiln approve` approves with `pass: ""`
     and states that the machine gets the private path only. For a non-fingerprint code against an older server that
     lacks `GET /v1/joining/{code}`, `kiln approve` falls back to `POST /v1/approve` with `pass: ""`.
   - On approval, the server replaces any older approved row for the same `(name, role)` and records `code = ''` and
     `pass` (alongside `net`) in `machines` in one transaction. From then on, the server accepts the bearer key as
     `Authorization: Bearer`.
5. `kiln revoke NAME` deletes the `machines` row (including `net` and `pass`), the machine's tickets (including any
   active `reader_tickets`), and as a worker its homes and results.

A third role, `reader`, joins with `kiln join reader [SERVER] [--name NAME]` (plain server URL without `#<team-key>`)
and is approved with `kiln approve CODE`. A `reader` key may call only `POST /v1/find`; every other authenticated
server route (`GET /v1/relay`, `/v1/status`, `/v1/log`, `/v1/warm`, `/v1/asks*`, `/v1/worker/*`, and admin routes)
refuses it with HTTP 403.

## CI read-only proxy (`kiln ci-proxy`)

`kiln ci-proxy` is a stateless, disk-free HTTP service that serves finished `x86_64-unknown-linux-gnu` builds to
GitHub Actions jobs without exposing the kiln server, worker routes, or admin endpoints to the internet.

```mermaid
sequenceDiagram
  participant G as GitHub job
  participant P as kiln ci-proxy
  participant S as kiln server
  participant W as Worker
  G->>G: compute request key offline
  G->>P: POST /v1/ci/result (Bearer GitHub OIDC JWT)
  P->>P: verify RS256 signature (in-memory JWKS), iss, aud, exp, repository_id
  P->>S: POST /v1/find (Bearer reader key)
  alt held
    S-->>P: worker, url, read-only ticket (reader_tickets)
    P->>W: GET /w1/result?key=<key> (Bearer ticket)
    W->>S: POST /v1/worker/ticket
    S-->>W: Grant (may_build: false)
    W-->>P: signed Result (verified Linux, no Mac kits)
    P-->>G: CiResult { state: "held", worker, image, result }
    G->>G: verify Ed25519 signature against KILN_CI_VERIFY_KEYS
    G->>P: POST /v1/ci/fetch (bounded <= 8 MB batches)
    P->>P: check every piece belongs to Result
    P->>W: POST /w1/fetch
    W->>W: check every piece belongs to ticket's Result
    W-->>P: framed compressed pieces
    P-->>G: framed compressed pieces
  else building
    S-->>P: Found { state: "building" }
    P-->>G: CiResult { state: "building" }
  else none
    S-->>P: Found { state: "none" }
    P-->>G: CiResult { state: "none" }
  end
```

- **Server (`POST /v1/find` and `reader_tickets`):** accepts `Find { image, key, target }` from an approved `reader`
  only (HTTP 403 for `client`, `worker`, admin, or unapproved keys). Answers `Found { state, worker, url, ticket, image }`:
  - `held`: an answering worker with `image` holds `(zone, image, key)` in `results`. Records a read-only ticket in
    `reader_tickets` (5-minute TTL, matching the worker's `KEEP_MS`) so `POST /v1/worker/ticket` (`grant()`) answers
    `may_build: false`.
  - `building`: an answering worker has an active matching build for `(zone, image, key, target)`.
  - `none`: no answering worker holds or is building the key.
  `POST /v1/find` never inserts into `builds`, `asks`, `homes`, `runs`, `crates`, `compiled`, or `learned`, and never
  alters any build's priority.
- **Worker result signing & read-only ticket enforcement:**
  - Each worker maintains a persistent 32-byte Ed25519 signing seed in `$KILN_HOME/signing.key` (mode `0600`, never
    overwritten), logs its 64-hex public key on startup, and reports it in `Beat.signing_key` (shown by
    `kiln status --verbose`).
  - When storing a finished `Result`, the worker stamps `Result.target = request.target`, computes the SHA-256 of the
    canonical unsigned `Result` JSON (`signer: ""`, `signature: ""`), signs
    `kiln-result-v1\n<image>\n<key>\n<target>\n<result_sha256>` with Ed25519, and records `Result.signer` (64-hex
    public key) and `Result.signature` (128-hex signature). Both fields are additive with empty defaults so older
    non-CI clients keep reading signed results without changes. `kiln ci-proxy` passes `image`, `signer`, and
    `signature` through unchanged and never holds a signing key.
  - `kiln ci-proxy` fails closed: it refuses both requests with `target != "x86_64-unknown-linux-gnu"` and any fetched
    `Result` whose `target` is not `"x86_64-unknown-linux-gnu"`, or whose programs include a link `kit` or
    `aarch64-apple-darwin/` path.
  - On the worker, cached permits for `may_build: false` grants expire at a **fixed absolute time** (`KEEP_MS` = 5 min,
    never sliding on repeated use) so revoking a reader stops active tickets cleanly. On `POST /w1/fetch`, `may_build:
    false` tickets may fetch only piece checksums listed in `pieces_of(result)` for the ticket's exact result key
    (foreign pieces fail with HTTP 403).
- **Token verification:** `kiln ci-proxy` exposes only `GET /` (unauthenticated health check), `POST /v1/ci/result`,
  and `POST /v1/ci/fetch`; every other path returns HTTP 404. On both `/v1/ci/*` routes, before making any server or
  worker call, it verifies the `Authorization: Bearer` JWT in memory using `jwt.verify_with` + `tls.rsa_pkcs1_verify`
  (RSASSA-PKCS1-v1_5 SHA-256):
  - `alg` must be exactly `"RS256"` (`HS*`, `EdDSA`, `none`, and unknown algorithms are rejected);
  - signature must verify against an RSA key (`tls.rsa_key_ok`) from the issuer's JWKS cached in memory only
    (1-hour TTL; refreshes on unknown `kid` rate-limited to once per 60 s; hard 24-hour max stale age when the JWKS
    endpoint is unreachable; max JWKS response 256 KiB — live GitHub Actions JWKS measured 5,547 bytes on
    31 December 2026);
  - `iss` matches `--issuer` (default `https://token.actions.githubusercontent.com`), `aud` matches `--audience`,
    `exp` is required and unexpired (`5 s` clock-skew leeway), `nbf` (when present) is satisfied, `repository_id`
    is in the configured `--github-repo-id` allowlist (fail-closed if empty), and when `--github-workflow-ref` /
    `KILN_CI_PROXY_GITHUB_WORKFLOW_REFS` or `--github-event` / `KILN_CI_PROXY_GITHUB_EVENTS` are configured,
    `job_workflow_ref` / `event_name` must match an allowed value exactly.
- **Piece scoping, worker addressing, and error hygiene:** `POST /v1/ci/fetch` verifies every requested piece checksum
  is listed by `kiln.wire.pieces_of(result)` for the asked `(image, key)` (cached in memory for up to 60 s / 64 entries,
  re-fetched from the server/worker on miss or ticket expiry) and refuses any foreign piece with HTTP 403 before calling
  `/w1/fetch`. When `--worker-url NAME=URL` (`KILN_CI_PROXY_WORKER_URLS`) is non-empty, it acts as a strict allowlist:
  any worker name not in that map is refused with HTTP 502 instead of trusting server-reported URLs. When no overrides
  are configured, `Found.url` must pass `parse_private_worker_url` (`127.0.0.0/8` or `100.64.0.0/10`) to prevent SSRF.
  Public HTTP error replies use generic messages without leaking internal worker names or raw upstream network/HTTP
  error text; diagnostics are logged to stderr only.
- **Limits (with receipts):**
  - Request body: `16 KiB` (`POST /v1/ci/result` is ~130 B; max 64-piece `POST /v1/ci/fetch` is ~4.5 KB; HTTP 413 past cap).
  - Request head: `16 KiB` (GitHub OIDC JWT in `Authorization` header is ~2–4 KB).
  - Open connections: default `64` (`--max-conns`, upper bound `10,000` matching `http.MAX_CONNS`; 4 concurrent fetch batches per CI job × up to 8 concurrent jobs = 32, 2× headroom). `kiln ci-proxy` serves requests on `http.serve_exchange_on`: `GET /` executes inline on the HTTP reactor (never waiting on upstream I/O), while `/v1/ci/*` routes offload to a bounded `http.WorkerPool` (up to 4 concurrent worker tasks, `max_in_flight: 16`, bounding peak fetch buffers to ~40 MB, with 8 s JWKS / 10 s server / 20 s worker-fetch upstream timeouts).
  - Fetch batch size: max `64` piece hashes per call, `10 MB` response cap (one 8 MB piece + framing/zstd overhead, 10× below 100 MB CDN/proxy limits).
- **Client CI pickup (`KILN_CI_PROXY`):** when `KILN_CI_PROXY` is set (and `KILN` is not `local`), the `cargo` wrapper
  requires `https://` (allowing plain `http://` only for explicit loopback hosts `127.0.0.1`, `[::1]`, or `localhost`)
  and requires at least one pinned 64-hex worker public key in `KILN_CI_VERIFY_KEYS` (comma-separated; failing closed
  to local Cargo if unset, malformed, unsigned, unpinned, or invalid). It computes the canonical `Request` and `key`
  offline without reading `$KILN_HOME/server` or `$KILN_HOME/key`, never sends source files or the request body,
  requests a GitHub Actions OIDC token from `ACTIONS_ID_TOKEN_REQUEST_URL` (using `ACTIONS_ID_TOKEN_REQUEST_TOKEN` and
  `audience=<KILN_CI_PROXY>`), and calls `POST /v1/ci/result`. While the proxy answers `"building"`, the client polls
  every 2 s up to `60 s` (configurable via `KILN_CI_PROXY_WAIT_SECONDS`, capped at 300 s; chosen against measured
  165–389 s CI compile times and GitHub's 300 s token lifetime). On `"held"`, it verifies `CiResult.image` matches
  `<project.image>-*` and verifies the worker's Ed25519 signature over `(image, key, target, SHA-256(canonical unsigned
  Result JSON))` against `KILN_CI_VERIFY_KEYS` before fetching any pieces in bounded `<= 8 MB` batches via
  `POST /v1/ci/fetch`, checking every piece's SHA-256, restoring binaries, and replaying warnings/messages. On `"none"`,
  timeout, verification failure, error, stopped proxy, or malformed response, it prints one `Kiln Building locally.`
  line and executes local `cargo`. Whenever `KILN_CI_PROXY` is set and non-empty, both `bin/cargo` and the client
  (`client/{client,project,run}.blood`) strip `ACTIONS_ID_TOKEN_REQUEST_TOKEN` and `ACTIONS_ID_TOKEN_REQUEST_URL` from
  child processes (`cargo metadata`, local Cargo fallback, doc tests, `cargo run`, and `cargo test`); when
  `KILN_CI_PROXY` is unset or empty, normal invocations preserve those variables.

`kiln worker join SERVER` does steps 2 and 3 for a worker, and more: it accepts either a plain server URL or a team
address (`SERVER` with `#<team-public-key>` stripped before any request or log), first makes the build image with
`image/build.sh` from the folder above the program unless that image is there, prints the code, asks again every 2 s
until it is approved, and works. The same command starts the worker again later. When `--listen` is omitted, it
checks active point-to-point network interfaces (`getifaddrs` with `IFF_UP | IFF_POINTOPOINT`, so ISP CGNAT Ethernet
is never mistaken for a tailnet) for a tailnet IPv4 address (`100.64.0.0/10`) and listens on port
4380 there; if no tailnet address exists and the worker joined with a team address with `kiln-net` installed, it
binds an ephemeral loopback port (`127.0.0.1:0`), reports `Beat.url = ""`, and supervises `kiln-net serve` to
accept authenticated tunnels (restarting `serve` if it exits and reporting `Beat.tunnel = false` until connected).
A worker without a private address refuses to start if an older server answers `Joined.net == false`. A worker
with both a private address and a team key runs both listeners so tailnet clients keep the private path while
off-tailnet clients use tunnels. A worker and a client on one machine have a key each, so each needs its own
`KILN_HOME`.

An approval replaces an older key with the same name and role. An already-approved machine that re-joins with a new
network key (or switches to a new team key in a team address, which atomically rotates `$KILN_HOME/net.key`) enters
pending approval so it can receive a signed pass; restarting with the same team key and network key keeps it approved.
Switching to a different plain server URL clears any stale `$KILN_HOME/team`. A machine that waits for more than a day
is forgotten.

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
  C->>W: GET /w1/result?key={key}
  C->>W: POST /w1/fetch (pieces that the client lacks)
```

- **Path choice and tunnel setup.** `Ask.tunnels` is `true` when the client has `$KILN_HOME/team`, `$KILN_HOME/net.key`,
  a registered name (`$KILN_HOME/name` or hostname), and `kiln-net` beside `kiln`. The server never offers a worker
  with `Beat.url == ""` to a client with `Ask.tunnels == false` (neither for new builds, held results, nor coalesced
  warm builds). When a worker reports `Beat.tunnel == true`, `Turn` carries the worker's `net` and signed `pass` from
  `machines`.
  - **Private path first:** `Turn.url` is eligible only if it matches the exact format a worker can listen on —
    `http://<A.B.C.D>:<PORT>` with nothing after it (`core/wire.blood:parse_private_worker_url`, shared with
    `--listen`) — where the IPv4 literal is in `127.0.0.0/8` (always), or in `100.64.0.0/10` when this machine has
    an active point-to-point tailnet interface or cannot use tunnels (for example, a container or WSL routing
    `100.64.0.0/10` through its host without a team key). A client that can use tunnels requires a local
    point-to-point tailnet interface before using `100.64.0.0/10`. Any other URL (non-private IP, DNS name,
    userinfo `@`, extra path) counts as no private path and falls through to the tunnel when available. When eligible
    and (if a tunnel is also available) `$KILN_HOME/net/<worker>` did not record a failure within the last 5 minutes,
    the client makes its first call directly to `Turn.url` (with a 1 s TCP connect timeout when a tunnel is also
    available — slowest measured tailnet reply was 26 ms and a 150 ms WAN TCP handshake needs 150 ms). If it connects,
    `kiln` starts no helper and reports `Took.path = "private"`. If the first call fails to connect, `kiln` records
    the timestamp in `$KILN_HOME/net/<worker>` for 5 minutes and falls through to the tunnel on the same turn.
  - **Encrypted tunnel:** if `Turn.net` and `Turn.pass` are set and the client can use tunnels, `kiln-net connect`
    verifies the worker's pass against `$KILN_HOME/team` before dialing, connects over iroh QUIC/TLS 1.3 using an
    ephemeral per-command endpoint key (so concurrent commands never collide on the relay) bound by a
    `kiln tunnel 1\n<client_ep>\n<worker_ep>\n` signature from `$KILN_HOME/net.key`, and only after mutual pass
    verification opens a local `127.0.0.1:<port>` listener. Every worker HTTP call keeps going through `Place.url`
    unchanged. Clients without a tailnet address talking to a non-loopback server start `kiln-net connect` before
    `POST /v1/asks` so relay setup (~240 ms at 30 ms RTT with the `$KILN_HOME/relay.json` cache, release build)
    overlaps with scheduling. `kiln-net connect` reports `"relayed"` or `"direct"` as the path changes, which the
    client sends in `Took.path` and `kiln log` displays (including for cached `held` builds). If neither path
    succeeds, the client reports `Lost { worker, reached: false, attempt, why }`; the server stores `why` in
    `unreached` for 5 minutes and `kiln status` displays each worker's available paths (`private network`, `tunnel`,
    or `private network, tunnel`) alongside any unreachable-worker reasons and retry time.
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
- `broken`: the worker could not run the build, for example because a crate could not be downloaded, or because a
  Mac cross-build failed in a way that only the worker may cause (see "Failures that only the worker may cause"
  below). The client explains why and builds locally.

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
  `POST /v1/asks/{ask}/done`, says how long each part took, how much it sent and fetched, and which `path` (`"private"`,
  `"direct"`, or `"relayed"`) it used.
- Before a `>= 1 MB` transfer has been measured for a `(client, worker)` pair, a pair that must use a tunnel
  (`Beat.url == ""` or last recorded `path` is `"direct"`/`"relayed"`) starts at 8 MB/s (8,000 bytes/ms; measured on
  30 December 2026: relayed QUIC at 40 ms / 100 Mbit/s moved 8.0 MB/s) instead of 0 transfer time. Whenever `Took.path`
  changes kind (for example from `"private"` to `"relayed"`), the server clears the stored `send` and `fetch` speeds
  for that pair so the new path's speed replaces the old one instead of blending with it.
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

- Over a tunnel, neither `kiln-net connect` nor `kiln-net serve` forwards a single byte before both sides verify a
  valid team-key-signed `pass` (`kiln member 1\n<role>\n<name>\n<net>\n`) for the expected role and machine name,
  TLS 1.3 proves the worker holds `Turn.net`, and the client's `kiln tunnel 1\n<client_ep>\n<worker_ep>\n` signature
  proves the ephemeral endpoint key belongs to the client's `net.key`.
- The worker asks the server about every ticket that it has not seen. The answer names the address, priority, and
  whether the build is for the worker's own machine (`own_machine`). The
  worker accepts a request only if the request's checksum is the key in that address, `root == "/src"`,
  `target_dir == "/target"`, `dir` and `workspace` stay inside `/src`, and no `Request.env` entry overrides a
  sandbox-owned variable. On `GET /w1/result?key=<expected>`, the client names the key of the result it asked for and
  the worker refuses with HTTP 403 if `<expected>` differs from `Grant.address.key`, preventing a hostile server from
  substituting another genuine cached result.

- The worker checks every path in a request, and the client checks every path in a result, before it writes
  anything. No path is absolute, contains `..`, or lies under a file or a link.
- Active `Request.fetches` are sorted deterministically by `(dest, sha256)`, use `https://` URLs (allowing loopback
  `http://127.0.0.1:` / `http://localhost:` only when `KILN_ALLOW_HTTP_FETCH=1` for local E2E tests, never leading `-`
  or whitespace/control chars), carry a 64-lower-hex `sha256`, target non-overlapping safe relative `dest` paths
  (no `.git`, `.env`, `.env.*`, or `target/`), and never collide with any path in `Request.files`.
- After the build, the worker reads programs from the target folder only when the sandbox and all its
  processes are gone. It refuses a program that is a link.

### What a hostile server can and cannot do

| Over a tunnel, a hostile server |  |
| --- | --- |
| reads source files, binaries or build output in transit | no, TLS 1.3 runs end to end between client and worker |
| redirects a client's private path to a host outside the tailnet | no, the client accepts only strict `http://<IPv4>:<port>` in `127.0.0.0/8` (always) or `100.64.0.0/10` (only with a point-to-point tailnet interface, or when this machine cannot use tunnels) |
| names a host it controls on the client's tailnet as the worker over the private path | yes, the private path is plain HTTP and trusts the server to name the worker; the tailnet's own access rules are the protection |
| poses as a worker to a client | no, it has no team-signed pass for a worker |
| poses as a client, to fetch kept binaries or run builds | no, it has no team-signed pass for a client |
| gives a client another genuine result | no, the worker checks `GET /w1/result?key=<expected>` against `Grant.address.key` |
| gets a machine of its own approved | no, `kiln approve` recomputes the 80-bit fingerprint code from `(role, name, net)` |
| sees who builds with whom, when, how much, their network addresses, and the crate names it already gets today | yes |
| refuses, delays or cuts connections, or brings back a machine that the admin revoked | yes |

### Who gives up when

The server has no timer. It brings the queue up to date at the start of every request.

| After | What happens |
| --- | --- |
| 25 s without a report | The worker counts as gone. Another machine gets its builds. |
| 30 s without a poll | A waiting client has left the queue. |
| 30 s between a turn and the first call to the worker | The next build gets the turn. |
| 30 s without a question about progress | The worker stops the build. A client that is stopped with Ctrl-C says so at once. |
| 5 minutes after a failed Rust download | The worker stops reporting that release in `rust_failed`, so it may be tried again. |
| 1 s TCP connect on private path (when tunnel is possible) | Client records `$KILN_HOME/net/<worker>` for 5 minutes and switches to the tunnel on the same turn (measured tailnet reply <= 26 ms; 150 ms WAN TCP handshake needs 150 ms). |
| 15 s for `kiln-net relay` startup | `kiln server` aborts startup if `kiln-net relay` fails to print readiness (normal startup < 100 ms). |
| 25 s for `kiln-net connect` dial | Tripwire covering `GET /v1/relay` (10 s) + `CONNECT_TIMEOUT` (5 s) + `HANDSHAKE_TIMEOUT` (10 s) inside `kiln-net`. |
| Immediate `kiln-net connect` close on command exit | `TunnelClient.close` closes stdin and aborts the ephemeral helper immediately (< 1 ms) so every command avoids `iroh`'s ~3×RTT QUIC drain (`ep.close()` measured 7.4 ms at < 1 ms RTT and 113.7 ms at 40 ms RTT on release `kiln-net`). |

**Tunnel transport and overhead receipts (measured 31 December 2026 with release `kiln-net`):**
- **Congestion control (BBRv3 over Cubic):** Across 4 direct-UDP NAT-traversed conditions (5 cold builds each, 54.3 MB debug binary, new tunnel per command), BBRv3 had the better worst-case cold build: **24.88 s** vs **33.24 s** for Cubic (40 ms / 100 Mbit/s / 1% loss), and **8.82 s** vs **12.15 s** (8 ms / 1 Gbit/s / 1% loss), while 0%-loss builds were 10.62 s vs 8.11 s (40 ms / 100 Mbit/s) and 7.32 s vs 6.84 s (8 ms / 1 Gbit/s).
- **Relay small-request overhead (`n = 300` each):** With fresh TCP connections (`Connection: close`), `kiln-net relay` adds +0.012 ms p50 on `/v1/status` (0.190 ms vs 0.178 ms with `--relay off`) and +0.022 ms p50 on `/v1/relay` (0.084 ms vs 0.062 ms). While 2 concurrent clients continuously relayed 32 × 4+ MB builds through the relay, `/v1/status` stayed at 0.722 ms p50 / 3.772 ms p99.
- **Private tailnet path (`1 ms`, `1 Gbit/s`, alternating against unmodified `5f47fd3`):** cached (10 runs) 189.5 ms vs 187.5 ms, small edit (10 runs) 234.5 ms vs 233.5 ms, cold (5 runs) 6603 ms vs 6658 ms, with zero helpers started on the client.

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

The server keeps everything in `kiln.sqlite`: machines (including `net` and `pass`, upgraded in place without losing
approved rows), warm refs, workers, homes, builds, asks, reader tickets (`reader_tickets`, created in place for
read-only `POST /v1/find` grants), results, and unreached reasons (`unreached.why`, upgraded in place) (schema version
`TABLES = 6`; `machines` and `warm_refs` persist across schema upgrades). It works through
each request in one transaction. A backup job may copy the file while the server runs, so the server waits up to 5 s
for the write lock. After a restart, it counts all the times above from its start.

The server answers one request at a time, the health check too. So a request that changes or reads the queue must not
read what adds up over a day: a finished build stays as long as an ask for it, up to a day after its last poll, and
has about 17 kB. Each request looks only at builds that are not finished, at those that finished in the last minute,
and at asks that are a day old, 200 at a time. bsqlite uses an index in a `DELETE` only for `=`. For `<`, `IN` and
subqueries it reads the whole table, so the server finds such rows with a `SELECT` and deletes them by their keys.
Measured on 1 January 2027 on a copy of a live database with 8,854 builds: a poll went from 107 ms to 1.4 ms, and a
new ask from 349 ms to 6 ms.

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
(keyed by kind, zone, device, inode, size and mtime; re-hashing anything modified within the last 2 s and
verifying every cached piece still exists in the zone's piece store with `has`, while `pieces_of` deduplicates
checksums across programs). On the client, `has_fresh` only updates a piece's mtime when older than 15 s
(`TOUCH_INTERVAL_NS`, measured on macOS APFS with 7,308 link-kit pieces on 31 December 2026: `lstat` 13.3 ms vs
`utime` 88.6 ms).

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
is a plain directory inside the home's kits folder. When collecting a kit (`worker/build.blood:read_kit`), the
worker parses each positional `.rlib` (`core/ar.blood`, skipping `-force_load` and `-all_load` archives and
falling back to whole-file pieces if an archive is malformed or contains a non-Mach-O/non-bitcode member),
drops `__.SYMDEF*`, `/`, `lib.rmeta`, and `lib.rmeta-link` (unused by Apple's linker), and wraps each linkable
object member in a canonical 72-byte 8-byte-aligned single-member BSD `.a` archive (fixed internal member name
`m.o\0`, zeroed timestamps/ids, hashed with streaming SHA-256 without copying unchanged payloads). Identical
object files across edits keep identical piece checksums even when `rustc` renames CGU suffixes, while preserving
archive semantics (Apple `ld` still pulls in only needed members). Consecutive expanded `.rlib`s emit a single
`FILELIST/` (or `IN/<seq>-m.a` for a single member) using the existing wire format, so older clients and older
workers continue to interoperate unchanged. Measured on 31 December 2026 (nushell 0.118.0 debug build of `nu`,
MacBook Air M5 to Linux i9-12900F worker): a one-line edit in `nu-command` dropped from 429.3 MB / 3,869 ms
fetching (8,375 ms sum of phases) to 596 KB / 157 ms fetching (4,254 ms sum of phases), and a clean first-build
fetch dropped from 2,382 MB / 23,261 ms to 1,788 MB / 20,648 ms.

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
and re-verified within 2 s so corrupted files are re-unpacked from the piece store, refreshing each entry
directory's mtime at most once every 15 s — leaving at least 45 s of the 60 s `PRUNE_GRACE_NS` window,
measured 14.4 ms `lstat` vs 153.6 ms `utime` for 7,301 entries on APFS — and pruned oldest-first under 5 GB
using upper-bound `$KILN_HOME/pieces.size` and `$KILN_HOME/unpacked.size` trackers beside each cache folder
so small edits skip full directory walks while staying compatible with kiln 0.2.0 rollbacks), validates every kit argument against the strict allowlist in
`core/mac_link.blood`, rewrites `IN/<name>` and `FILELIST/<name>` arguments to local unpacked paths, and links
multiple programs in parallel (up to `clamp(cores / 2, 1, 8)`) with the Mac's own `cc`. Linked programs record
their kit stamp and post-hardlink stat stamp in `<target_dir>/kiln/linked/` (skipping serial hashing of large
linked Mach-O outputs while still invalidating on tampering, mode changes, or missing hard links). C and C++ code are
compiled by zig (`image/bin/mac-cc` and `image/bin/mac-cxx`, isolating `--version` probes in `/tmp`, passing
`-idirafter /opt/kiln/mac-include` for compatibility stubs such as a minimal `<sys/syscall.h>` used by `jemalloc`
after disabling deprecated macOS `syscall(2)`, and defining `_LIBCPP_HAS_VENDOR_AVAILABILITY_ANNOTATIONS=1` for
C++), without Apple's headers.

**Failures that only the worker may cause (`classify_build_failure` in `worker/build.blood`).** Build scripts and
proc macros run on the x86-64 Linux worker, so a project that builds on a Mac can fail there. The worker reports
`broken`, and the client builds with its own Cargo, in two cases:

- A build script failed and rustc reported no error. zig's C headers are not Apple's, so C code can fail to compile
  only there.
- rustc refused inline assembly, because of an unknown register or because the assembler does not take the text. A
  proc macro such as `usdt`'s writes assembly for the machine that it runs on.

A project that is wrong by itself in one of these ways runs a second time and prints its error there too. Every other
Rust compile error ends as `failed` and is never built twice, because people make those all day. With
`--message-format=json`, the client holds error messages until the worker's build ends, and drops them on `broken`.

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
