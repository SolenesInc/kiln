use std::{
    ffi::OsStr,
    fs::{self, OpenOptions},
    io::{self, BufRead, Write},
    net::SocketAddr,
    path::{Path, PathBuf},
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
    time::Duration,
};

use anyhow::{Context, Result, anyhow};
use bytes::Bytes;
use futures_util::StreamExt;
use http::{
    Method, Request, StatusCode,
    header::{AUTHORIZATION, HeaderValue},
};
use http_body_util::{BodyExt, Full};
use iroh::{
    Endpoint, EndpointAddr, PublicKey, RelayMode, RelayUrl, SecretKey, TransportAddr, Watcher,
    endpoint::{Connection, PortmapperConfig, QuicTransportConfig, VarInt, presets},
};
use iroh_relay::{RelayConfig, RelayMap, RelayQuicConfig, tls::CaTlsConfig};
use rustls::{
    DigitallySignedStruct, Error as TlsError, SignatureScheme,
    client::{
        WebPkiServerVerifier,
        danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier},
    },
    pki_types::{CertificateDer, ServerName, UnixTime, pem::PemObject},
};
use serde::{Deserialize, Serialize};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    sync::{OnceCell, mpsc},
};
use tokio_util::sync::CancellationToken;

use crate::{
    auth::{
        self, ERR_NO_ANSWER_FROM_RELAY, ERR_NO_WORKER_CONNECTED, ERR_PASS_MISMATCH,
        ERR_REFUSED_BY_RELAY, Role,
    },
    relay::{
        build_http_client, load_root_store, ring_provider, spawn_stdin_eof_watcher,
        wait_shutdown_signal,
    },
};

const ALPN: &[u8] = b"kiln-tunnel/1";

/// Filename of the kept `GET /v1/relay` answer inside `--folder` (mode 0600).
const RELAY_CACHE_FILE: &str = "relay.json";

/// From the 30 Dec 2026 spike (`netspike-main.rs`), which sustained 107–109 MB/s
/// direct at 1 ms / 1 Gbit/s and 8.8 MB/s at 150 ms / 200 Mbit/s (BDP = 3.75 MB),
/// leaving headroom for 8 MB kiln piece uploads.
const STREAM_RECEIVE_WINDOW: u32 = 32_000_000;
const SEND_WINDOW: u64 = 64_000_000;

/// Copy buffer size from the 30 Dec 2026 spike (`netspike-main.rs`), which sustained
/// 107–109 MB/s direct and 83 MB/s relayed transfers.
const STREAM_BUF_SIZE: usize = 256 << 10;

/// A valid `ClientAuthMsg` JSON line (`name` + 64-hex `net` + 128-hex `pass` +
/// 128-hex `proof`) is 365 + `name.len()` bytes (~429 bytes for a 64-byte hostname);
/// 4 KiB is a ~9.5x tripwire against unbounded reads from an unauthenticated peer.
const MAX_AUTH_LINE: usize = 4096;

/// `GET /v1/relay` returns `{udp_port, cert, pass}` (typically <1 KiB with a
/// self-signed ECDSA P-256 PEM cert and 128-hex pass); 64 KiB is a >60x tripwire.
const MAX_RELAY_INFO_BODY: usize = 64 << 10;

/// Tripwire covering headers + body of `GET /v1/relay` (see `RELAY_READY_TIMEOUT`
/// for the 40 ms RTT baseline).
const RELAY_INFO_TIMEOUT: Duration = Duration::from_secs(10);

/// First relayed reply at 40 ms RTT took 228 ms in the 30 Dec 2026 measurements;
/// 10 s is >40x past that as a tripwire for relay startup.
const RELAY_READY_TIMEOUT: Duration = Duration::from_secs(10);

/// First relayed reply at 40 ms RTT took 228 ms in the 30 Dec 2026 measurements;
/// 5 s is >20x past that while still failing promptly when no worker with the
/// requested key is connected.
const CONNECT_TIMEOUT: Duration = Duration::from_secs(5);

/// First relayed reply at 40 ms RTT took 228 ms in the 30 Dec 2026 measurements;
/// 10 s is >40x past that for the single-line client auth stream exchange.
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(10);

/// Below iroh's default 30 s idle timeout and common 30–60 s NAT UDP mapping timeouts,
/// keeping direct tunnels alive across quiet compilation phases.
const KEEP_ALIVE_INTERVAL: Duration = Duration::from_secs(10);

/// Caps graceful `Endpoint::close()` on shutdown so exiting never stalls when the
/// relay or peer is unreachable.
const SHUTDOWN_TIMEOUT: Duration = Duration::from_secs(1);

/// Short grace window after writing an auth refusal on the control stream so the peer
/// receives the JSON error line before QUIC `CONNECTION_CLOSE` tears down the connection;
/// 200 ms covers a typical WAN round trip without holding an unauthorized peer open.
const REFUSAL_FLUSH_WAIT: Duration = Duration::from_millis(200);

/// Response from `GET <relay>/v1/relay`.
#[derive(Debug, Default, Clone, PartialEq, Eq, Deserialize)]
pub struct RelayInfo {
    #[serde(default)]
    pub udp_port: u16,
    #[serde(default)]
    pub cert: String,
    #[serde(default)]
    pub pass: String,
}

#[derive(Debug, Serialize, Deserialize)]
struct CachedRelayInfo {
    relay: String,
    #[serde(default)]
    udp_port: u16,
    #[serde(default)]
    cert: String,
    #[serde(default)]
    pass: String,
}

fn read_cached_relay_info(folder: &Path, relay_url: &str) -> Option<RelayInfo> {
    let raw = fs::read_to_string(folder.join(RELAY_CACHE_FILE)).ok()?;
    let cached: CachedRelayInfo = serde_json::from_str(&raw).ok()?;
    if cached.relay.trim_end_matches('/') != relay_url.trim_end_matches('/') {
        return None;
    }
    Some(RelayInfo {
        udp_port: cached.udp_port,
        cert: cached.cert,
        pass: cached.pass,
    })
}

fn write_cached_relay_info(folder: &Path, relay_url: &str, info: &RelayInfo) {
    static NEXT_TMP: AtomicU64 = AtomicU64::new(0);
    let cached = CachedRelayInfo {
        relay: relay_url.trim_end_matches('/').to_string(),
        udp_port: info.udp_port,
        cert: info.cert.clone(),
        pass: info.pass.clone(),
    };
    let Ok(bytes) = serde_json::to_vec(&cached) else {
        return;
    };
    let seq = NEXT_TMP.fetch_add(1, Ordering::Relaxed);
    let tmp_path = folder.join(format!(
        ".{RELAY_CACHE_FILE}.tmp.{}.{seq}",
        std::process::id()
    ));
    let mut opts = OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let write_res = opts.open(&tmp_path).and_then(|mut f| f.write_all(&bytes));
    if write_res.is_err() {
        let _ = fs::remove_file(&tmp_path);
        return;
    }
    if fs::rename(&tmp_path, folder.join(RELAY_CACHE_FILE)).is_err() {
        let _ = fs::remove_file(&tmp_path);
    }
}

/// Fetches relay UDP/certificate metadata and this machine's pass from `GET <relay>/v1/relay`.
///
/// The timeout covers both headers and body so a stalled server cannot hang startup.
pub async fn fetch_relay_info(relay_url: &str, bearer: &str) -> Result<RelayInfo, String> {
    let client = build_http_client::<Full<Bytes>>().map_err(|e| e.to_string())?;
    let base = relay_url.trim_end_matches('/');
    let uri = format!("{base}/v1/relay");
    let auth_val =
        HeaderValue::from_str(&format!("Bearer {bearer}")).map_err(|_| ERR_REFUSED_BY_RELAY)?;
    let req = Request::builder()
        .method(Method::GET)
        .uri(&uri)
        .header(AUTHORIZATION, auth_val)
        .body(Full::new(Bytes::new()))
        .map_err(|e| format!("invalid relay URL {relay_url}: {e}"))?;

    let fetch = async {
        let resp = client
            .request(req)
            .await
            .map_err(|_| ERR_NO_ANSWER_FROM_RELAY.to_string())?;
        match resp.status() {
            StatusCode::OK => {
                let mut body = resp.into_body();
                let mut buf = Vec::new();
                while let Some(frame) = body.frame().await {
                    let frame = frame.map_err(|_| ERR_NO_ANSWER_FROM_RELAY.to_string())?;
                    if let Some(chunk) = frame.data_ref() {
                        if buf.len() + chunk.len() > MAX_RELAY_INFO_BODY {
                            return Err("relay info response exceeded 64 KiB".to_string());
                        }
                        buf.extend_from_slice(chunk);
                    }
                }
                serde_json::from_slice(&buf)
                    .map_err(|e| format!("invalid /v1/relay JSON: {e}"))
            }
            StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN => {
                Err(ERR_REFUSED_BY_RELAY.to_string())
            }
            _ => Err(ERR_NO_ANSWER_FROM_RELAY.to_string()),
        }
    };

    match tokio::time::timeout(RELAY_INFO_TIMEOUT, fetch).await {
        Ok(res) => res,
        Err(_) => Err(ERR_NO_ANSWER_FROM_RELAY.to_string()),
    }
}

/// TLS server certificate verifier that trusts the configured root store
/// (`SSL_CERT_FILE` or `/etc/ssl/cert.pem`) AND pins the exact self-signed QAD
/// certificate returned by `GET /v1/relay` (regardless of whether the relay is
/// reached by domain or IP).
#[derive(Debug)]
struct PinnedOrWebPkiVerifier {
    webpki: Arc<dyn ServerCertVerifier>,
    pinned_cert: CertificateDer<'static>,
}

impl ServerCertVerifier for PinnedOrWebPkiVerifier {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        intermediates: &[CertificateDer<'_>],
        server_name: &ServerName<'_>,
        ocsp_response: &[u8],
        now: UnixTime,
    ) -> std::result::Result<ServerCertVerified, TlsError> {
        match self.webpki.verify_server_cert(
            end_entity,
            intermediates,
            server_name,
            ocsp_response,
            now,
        ) {
            Ok(ok) => Ok(ok),
            Err(err) => {
                if end_entity.as_ref() == self.pinned_cert.as_ref() {
                    Ok(ServerCertVerified::assertion())
                } else {
                    Err(err)
                }
            }
        }
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> std::result::Result<HandshakeSignatureValid, TlsError> {
        self.webpki.verify_tls12_signature(message, cert, dss)
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> std::result::Result<HandshakeSignatureValid, TlsError> {
        self.webpki.verify_tls13_signature(message, cert, dss)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.webpki.supported_verify_schemes()
    }
}

fn ca_tls_config_for(cert_pem: &str) -> Result<CaTlsConfig> {
    let trimmed = cert_pem.trim();
    let pinned = if trimmed.is_empty() {
        None
    } else {
        Some(
            CertificateDer::from_pem_slice(trimmed.as_bytes())
                .map_err(|e| anyhow!("invalid QAD certificate PEM: {e}"))?,
        )
    };
    Ok(CaTlsConfig::custom_server_cert_verifier(Arc::new(
        move |crypto_provider| {
            let webpki: Arc<dyn ServerCertVerifier> =
                WebPkiServerVerifier::builder_with_provider(load_root_store(), crypto_provider)
                    .build()
                    .map_err(io::Error::other)?;
            match &pinned {
                Some(cert) => Ok(Arc::new(PinnedOrWebPkiVerifier {
                    webpki,
                    pinned_cert: cert.clone(),
                })),
                None => Ok(webpki),
            }
        },
    )))
}

async fn build_endpoint(
    secret_key: SecretKey,
    relay_url: RelayUrl,
    bearer: &str,
    relay_info: &RelayInfo,
) -> Result<Endpoint> {
    let qad = (relay_info.udp_port != 0).then(|| RelayQuicConfig::new(relay_info.udp_port));
    let relay_cfg = RelayConfig::new(relay_url, qad).with_auth_token(bearer);

    // BBRv3 chosen over Cubic by the 31 Dec 2026 release-build measurements across four
    // direct-UDP NAT conditions (5 cold builds each, 54.3 MB debug binary, new tunnel per command):
    // slowest cold build was 24.88 s for BBRv3 vs 33.24 s for Cubic (40 ms / 100 Mbit/s / 1% loss),
    // and 8.82 s vs 12.15 s at 8 ms / 1 Gbit/s / 1% loss, at a +2.5 s (40 ms) / +0.5 s (8 ms)
    // cost on 0%-loss links.
    let transport = QuicTransportConfig::builder()
        .stream_receive_window(VarInt::from_u32(STREAM_RECEIVE_WINDOW))
        .send_window(SEND_WINDOW)
        .keep_alive_interval(KEEP_ALIVE_INTERVAL)
        .congestion_controller_factory(Arc::new(noq_proto::congestion::Bbr3Config::default()))
        .build();

    let mut builder = Endpoint::builder(presets::Minimal)
        .secret_key(secret_key)
        .alpns(vec![ALPN.to_vec()])
        .portmapper_config(PortmapperConfig::Disabled)
        .transport_config(transport)
        .relay_mode(RelayMode::Custom(RelayMap::from(relay_cfg)))
        .ca_tls_config(ca_tls_config_for(&relay_info.cert)?);

    // Loopback integration tests (C7, F4, F7) set KILN_NET_RELAY_ONLY=1 so UDP
    // cannot bypass the relay on 127.0.0.1.
    if std::env::var_os("KILN_NET_RELAY_ONLY").as_deref() == Some(OsStr::new("1")) {
        builder = builder.clear_ip_transports();
    }

    builder
        .bind()
        .await
        .map_err(|e| anyhow!("failed to bind iroh endpoint: {e}"))
}

/// Watches `home_relay_status` for relay failures while `ep.connect()` runs
/// without waiting for a separate `wait_relay_ready` round trip.
///
/// Always returns immediately on auth denial (`401`/`403`). When `fail_on_any_error`
/// is true (used for the kept `relay.json` attempt), any relay dial failure also
/// returns immediately so stale settings fall back to the fresh `/v1/relay` answer.
async fn wait_relay_failure(ep: &Endpoint, fail_on_any_error: bool) -> &'static str {
    let mut stream = ep.home_relay_status().stream();
    while let Some(relays) = stream.next().await {
        for r in &relays {
            if r.auth_denied_reason().is_some() {
                return ERR_REFUSED_BY_RELAY;
            }
            if fail_on_any_error && !r.is_connected() && r.last_error().is_some() {
                return ERR_NO_ANSWER_FROM_RELAY;
            }
        }
    }
    ERR_NO_ANSWER_FROM_RELAY
}

async fn wait_relay_ready(ep: &Endpoint) -> Result<(), String> {
    let mut stream = ep.home_relay_status().stream();
    let res = tokio::time::timeout(RELAY_READY_TIMEOUT, async move {
        while let Some(relays) = stream.next().await {
            for r in &relays {
                if r.is_connected() {
                    return Ok(());
                }
                if r.auth_denied_reason().is_some() {
                    return Err(ERR_REFUSED_BY_RELAY.to_string());
                }
            }
        }
        Err(ERR_NO_ANSWER_FROM_RELAY.to_string())
    })
    .await;

    match res {
        Ok(inner) => inner,
        Err(_) => Err(ERR_NO_ANSWER_FROM_RELAY.to_string()),
    }
}

/// Reads stdin lines on a detached OS thread outside Tokio's blocking pool so
/// SIGINT/SIGTERM shutdown exits promptly even when stdin stays open.
fn spawn_stdin_line_reader() -> mpsc::UnboundedReceiver<String> {
    let (tx, rx) = mpsc::unbounded_channel();
    std::thread::spawn(move || {
        let stdin = io::stdin();
        for line in stdin.lock().lines() {
            match line {
                Ok(l) => {
                    if tx.send(l).is_err() {
                        break;
                    }
                }
                Err(_) => break,
            }
        }
    });
    rx
}

/// Emits one complete JSON line atomically to stdout.
fn write_stdout_json(value: &impl Serialize) {
    if let Ok(json) = serde_json::to_string(value) {
        let stdout = io::stdout();
        let mut lock = stdout.lock();
        let _ = writeln!(lock, "{json}");
        let _ = lock.flush();
    }
}

#[derive(Debug, Serialize, Deserialize)]
struct ClientAuthMsg {
    name: String,
    net: String,
    pass: String,
    proof: String,
}

#[derive(Debug, Serialize, Deserialize)]
struct AuthReplyMsg {
    ok: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    error: Option<String>,
}

async fn read_bounded_line(recv: &mut iroh::endpoint::RecvStream, limit: usize) -> Result<String> {
    let mut buf = Vec::with_capacity(512);
    let mut chunk = [0u8; 512];
    loop {
        let Some(n) = recv.read(&mut chunk).await? else {
            break;
        };
        if buf.len() + n > limit {
            anyhow::bail!("handshake message exceeded {limit} bytes");
        }
        buf.extend_from_slice(&chunk[..n]);
        if buf.contains(&b'\n') {
            break;
        }
    }
    let text = String::from_utf8(buf).context("handshake message is not UTF-8")?;
    let line = text.lines().next().unwrap_or("").trim().to_string();
    Ok(line)
}

/// Copies bytes bidirectionally between a QUIC stream and a local TCP socket.
///
/// Uses `tokio::join!` (not `try_join!`) so that if the HTTP target rejects an upload
/// early and closes its read side before draining the request body, the error response
/// still finishes draining back over `q_send`.
async fn forward_quic_and_tcp(
    mut q_recv: iroh::endpoint::RecvStream,
    mut q_send: iroh::endpoint::SendStream,
    tcp: TcpStream,
) {
    let _ = tcp.set_nodelay(true);
    let (mut t_recv, mut t_send) = tcp.into_split();

    let to_tcp = async {
        let mut buf = vec![0u8; STREAM_BUF_SIZE];
        while let Ok(Some(n)) = q_recv.read(&mut buf).await {
            if t_send.write_all(&buf[..n]).await.is_err() {
                let _ = q_recv.stop(0u32.into());
                break;
            }
        }
        let _ = t_send.shutdown().await;
    };

    let to_quic = async {
        let mut buf = vec![0u8; STREAM_BUF_SIZE];
        loop {
            match t_recv.read(&mut buf).await {
                Ok(0) | Err(_) => break,
                Ok(n) => {
                    if q_send.write_all(&buf[..n]).await.is_err() {
                        break;
                    }
                }
            }
        }
        let _ = q_send.finish();
    };

    tokio::join!(to_tcp, to_quic);
}

fn relay_failure_reason(ep: &Endpoint) -> &'static str {
    let statuses = ep.home_relay_status().get();
    if statuses.iter().any(|s| s.auth_denied_reason().is_some()) {
        ERR_REFUSED_BY_RELAY
    } else if !statuses.iter().any(|s| s.is_connected()) {
        ERR_NO_ANSWER_FROM_RELAY
    } else {
        ERR_NO_WORKER_CONNECTED
    }
}

// ---------------------------------------------------------------------------
// `kiln-net serve`
// ---------------------------------------------------------------------------

#[derive(Serialize)]
struct ServeReady {
    ready: bool,
    net: String,
}

#[derive(Serialize)]
struct RelayStateLine {
    relay: &'static str,
}

pub async fn run_serve(
    relay_url: String,
    team_pub_str: String,
    folder: PathBuf,
    name: String,
    target: SocketAddr,
) -> Result<()> {
    let _ = ring_provider().install_default();
    auth::validate_name(&name)?;
    let team_pub = auth::parse_public_key(&team_pub_str)?;
    let bearer = auth::read_bearer_token(&folder)?;
    let net_key = auth::read_key_file(&folder.join("net.key"))?;
    let parsed_relay: RelayUrl = relay_url
        .parse()
        .map_err(|e| anyhow!("invalid relay URL {relay_url}: {e}"))?;

    // Start stdin EOF and signal watchers before network startup so a killed parent
    // never leaves `serve` hanging during startup timeouts.
    let cancel = CancellationToken::new();
    spawn_stdin_eof_watcher(cancel.clone());
    let cancel_sig = cancel.clone();
    tokio::spawn(async move {
        wait_shutdown_signal().await;
        cancel_sig.cancel();
    });

    let relay_info = tokio::select! {
        biased;
        _ = cancel.cancelled() => return Ok(()),
        res = fetch_relay_info(&relay_url, &bearer) => res.map_err(|e| anyhow!("{e}"))?,
    };

    // Verify this worker's own pass matches `--team`, `--name`, and `net.key`.
    auth::verify_pass(&team_pub, Role::Worker, &name, &net_key.public(), &relay_info.pass)?;

    let ep = build_endpoint(net_key, parsed_relay, &bearer, &relay_info).await?;
    tokio::select! {
        biased;
        _ = cancel.cancelled() => {
            let _ = tokio::time::timeout(SHUTDOWN_TIMEOUT, ep.close()).await;
            return Ok(());
        }
        res = wait_relay_ready(&ep) => {
            if let Err(err) = res {
                let _ = tokio::time::timeout(SHUTDOWN_TIMEOUT, ep.close()).await;
                return Err(anyhow!("{err}"));
            }
        }
    }

    write_stdout_json(&ServeReady {
        ready: true,
        net: ep.id().to_string(),
    });

    // Report relay disconnect/reconnect transitions on stdout so the worker
    // can toggle Beat.tunnel and tests can wait on real events with zero sleeps.
    let status_ep = ep.clone();
    let status_cancel = cancel.clone();
    tokio::spawn(async move {
        let mut stream = status_ep.home_relay_status().stream();
        let mut was_connected = true;
        loop {
            tokio::select! {
                biased;
                _ = status_cancel.cancelled() => break,
                maybe = stream.next() => {
                    let Some(relays) = maybe else { break };
                    let connected = relays.iter().any(|r| r.is_connected());
                    if connected != was_connected {
                        was_connected = connected;
                        write_stdout_json(&RelayStateLine {
                            relay: if connected { "connected" } else { "disconnected" },
                        });
                    }
                }
            }
        }
    });

    loop {
        tokio::select! {
            biased;
            _ = cancel.cancelled() => break,
            incoming = ep.accept() => {
                let Some(incoming) = incoming else { break };
                let worker_ep_id = ep.id();
                tokio::spawn(async move {
                    let Ok(conn) = incoming.await else { return };
                    if let Err(err) = handle_worker_conn(conn, team_pub, worker_ep_id, target).await {
                        eprintln!("kiln-net serve: {err}");
                    }
                });
            }
        }
    }

    let _ = tokio::time::timeout(SHUTDOWN_TIMEOUT, ep.close()).await;
    Ok(())
}

async fn handle_worker_conn(
    conn: Connection,
    team_pub: PublicKey,
    worker_ep_id: PublicKey,
    target: SocketAddr,
) -> Result<()> {
    let (mut auth_send, mut auth_recv) =
        match tokio::time::timeout(HANDSHAKE_TIMEOUT, conn.accept_bi()).await {
            Ok(Ok(pair)) => pair,
            _ => {
                conn.close(1u32.into(), b"missing auth handshake");
                return Ok(());
            }
        };

    let line = match tokio::time::timeout(
        HANDSHAKE_TIMEOUT,
        read_bounded_line(&mut auth_recv, MAX_AUTH_LINE),
    )
    .await
    {
        Ok(Ok(line)) => line,
        _ => {
            conn.close(1u32.into(), b"invalid auth handshake");
            return Ok(());
        }
    };

    let check = (|| -> Result<()> {
        let msg: ClientAuthMsg =
            serde_json::from_str(&line).map_err(|_| anyhow!(ERR_PASS_MISMATCH))?;
        let client_net =
            auth::parse_public_key(&msg.net).map_err(|_| anyhow!(ERR_PASS_MISMATCH))?;
        auth::verify_pass(&team_pub, Role::Client, &msg.name, &client_net, &msg.pass)?;
        auth::verify_binding(&client_net, &conn.remote_id(), &worker_ep_id, &msg.proof)?;
        Ok(())
    })();

    if let Err(err) = check {
        let reply = AuthReplyMsg {
            ok: false,
            error: Some(err.to_string()),
        };
        if let Ok(mut json) = serde_json::to_string(&reply) {
            json.push('\n');
            let _ = tokio::time::timeout(REFUSAL_FLUSH_WAIT, async {
                let _ = auth_send.write_all(json.as_bytes()).await;
                let _ = auth_send.finish();
                let _ = auth_send.stopped().await;
            })
            .await;
        }
        conn.close(1u32.into(), b"unauthorized");
        return Ok(());
    }

    let ok_line = serde_json::to_string(&AuthReplyMsg {
        ok: true,
        error: None,
    })? + "\n";
    let write_ok = tokio::time::timeout(HANDSHAKE_TIMEOUT, async {
        auth_send.write_all(ok_line.as_bytes()).await?;
        auth_send.finish()?;
        Ok::<(), anyhow::Error>(())
    })
    .await;
    if !matches!(write_ok, Ok(Ok(()))) {
        conn.close(1u32.into(), b"handshake write failed");
        return Ok(());
    }

    // Only after client pass + endpoint-key binding pass may any stream reach `--target`.
    while let Ok((q_send, q_recv)) = conn.accept_bi().await {
        tokio::spawn(async move {
            let tcp = match TcpStream::connect(target).await {
                Ok(t) => t,
                Err(err) => {
                    eprintln!("kiln-net serve: failed to reach target {target}: {err}");
                    return;
                }
            };
            forward_quic_and_tcp(q_recv, q_send, tcp).await;
        });
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// `kiln-net connect`
// ---------------------------------------------------------------------------

#[derive(Debug, Deserialize)]
struct ConnectWorkerReq {
    worker: String,
    #[serde(default)]
    net: String,
    #[serde(default)]
    pass: String,
}

#[derive(Serialize)]
struct ConnectOut {
    worker: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    url: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    path: Option<&'static str>,
}

struct ReadyClient {
    ep: Endpoint,
    relay_url: RelayUrl,
    client_pass: String,
}

struct ConnectShared {
    team_pub: PublicKey,
    client_name: String,
    client_net_key: SecretKey,
    parsed_relay: RelayUrl,
    bearer: String,
    /// Populated at startup when `<folder>/relay.json` matches `--relay`.
    cached: Option<(RelayInfo, Result<Arc<ReadyClient>, String>)>,
    /// Background `GET /v1/relay` started at process boot.
    fresh_rx: tokio::sync::watch::Receiver<Option<Result<RelayInfo, String>>>,
    /// Built from `fresh_rx` (eagerly on cold start, lazily on cached-attempt failure).
    fresh_client: OnceCell<Result<Arc<ReadyClient>, String>>,
    cancel: CancellationToken,
}

impl ConnectShared {
    async fn wait_fresh_info(&self) -> Option<Result<RelayInfo, String>> {
        let mut rx = self.fresh_rx.clone();
        loop {
            if let Some(res) = rx.borrow().clone() {
                return Some(res);
            }
            tokio::select! {
                biased;
                _ = self.cancel.cancelled() => return None,
                changed = rx.changed() => {
                    if changed.is_err() {
                        return Some(Err(ERR_NO_ANSWER_FROM_RELAY.to_string()));
                    }
                }
            }
        }
    }

    async fn get_fresh_client(&self, info: &RelayInfo) -> Result<Arc<ReadyClient>, String> {
        self.fresh_client
            .get_or_init(|| async {
                build_client_endpoint(self.parsed_relay.clone(), &self.bearer, info).await
            })
            .await
            .clone()
    }
}

pub async fn run_connect(
    relay_url: String,
    team_pub_str: String,
    folder: PathBuf,
    name: String,
) -> Result<()> {
    let _ = ring_provider().install_default();
    auth::validate_name(&name)?;
    let team_pub = auth::parse_public_key(&team_pub_str)?;
    let bearer = auth::read_bearer_token(&folder)?;
    let client_net_key = auth::read_key_file(&folder.join("net.key"))?;
    let parsed_relay: RelayUrl = relay_url
        .parse()
        .map_err(|e| anyhow!("invalid relay URL {relay_url}: {e}"))?;

    let cancel = CancellationToken::new();
    let cancel_sig = cancel.clone();
    tokio::spawn(async move {
        wait_shutdown_signal().await;
        cancel_sig.cancel();
    });

    // Always start refreshing GET /v1/relay in the background at startup.
    let (fresh_tx, fresh_rx) =
        tokio::sync::watch::channel::<Option<Result<RelayInfo, String>>>(None);
    let fresh_relay_url = relay_url.clone();
    let fresh_bearer = bearer.clone();
    let fresh_folder = folder.clone();
    let fresh_cancel = cancel.clone();
    tokio::spawn(async move {
        let res = tokio::select! {
            biased;
            _ = fresh_cancel.cancelled() => return,
            res = fetch_relay_info(&fresh_relay_url, &fresh_bearer) => res,
        };
        if let Ok(ref info) = res {
            write_cached_relay_info(&fresh_folder, &fresh_relay_url, info);
        }
        let _ = fresh_tx.send(Some(res));
    });

    // If a kept answer in `<folder>/relay.json` matches `--relay`, bind an endpoint
    // immediately so dialing begins without waiting for GET /v1/relay.
    let cached = match read_cached_relay_info(&folder, &relay_url) {
        Some(info) => {
            let client_res = build_client_endpoint(parsed_relay.clone(), &bearer, &info).await;
            Some((info, client_res))
        }
        None => None,
    };

    let shared = Arc::new(ConnectShared {
        team_pub,
        client_name: name,
        client_net_key,
        parsed_relay,
        bearer,
        cached,
        fresh_rx,
        fresh_client: OnceCell::new(),
        cancel: cancel.clone(),
    });

    // On cold start, build the endpoint as soon as GET /v1/relay returns so the
    // relay dial overlaps with stdin input.
    if shared.cached.is_none() {
        let pre = shared.clone();
        tokio::spawn(async move {
            if let Some(Ok(info)) = pre.wait_fresh_info().await {
                let _ = pre.get_fresh_client(&info).await;
            }
        });
    }

    let mut stdin_lines = spawn_stdin_line_reader();
    loop {
        tokio::select! {
            biased;
            _ = cancel.cancelled() => break,
            line = stdin_lines.recv() => {
                let Some(line) = line else {
                    // stdin closed -> kiln exited, tear down cleanly.
                    cancel.cancel();
                    break;
                };
                let trimmed = line.trim();
                if trimmed.is_empty() {
                    continue;
                }
                let req: ConnectWorkerReq = match serde_json::from_str(trimmed) {
                    Ok(r) => r,
                    Err(err) => {
                        eprintln!("kiln-net connect: invalid request line: {err}");
                        continue;
                    }
                };
                let shared = shared.clone();
                tokio::spawn(async move {
                    let worker = req.worker.clone();
                    if let Err(err) = handle_connect_worker(req, shared.clone()).await
                        && !shared.cancel.is_cancelled()
                    {
                        write_stdout_json(&ConnectOut {
                            worker,
                            url: None,
                            error: Some(err),
                            path: None,
                        });
                    }
                });
            }
        }
    }

    // Close any initialized iroh endpoints gracefully.
    if let Some((_, Ok(ref client))) = shared.cached {
        let _ = tokio::time::timeout(SHUTDOWN_TIMEOUT, client.ep.close()).await;
    }
    if let Some(Ok(client)) = shared.fresh_client.get() {
        let _ = tokio::time::timeout(SHUTDOWN_TIMEOUT, client.ep.close()).await;
    }
    Ok(())
}

async fn build_client_endpoint(
    parsed_url: RelayUrl,
    bearer: &str,
    relay_info: &RelayInfo,
) -> Result<Arc<ReadyClient>, String> {
    // Ephemeral endpoint key in memory only (F7): concurrent commands never collide on the relay.
    let ep_key = SecretKey::generate();
    let ep = build_endpoint(ep_key, parsed_url.clone(), bearer, relay_info)
        .await
        .map_err(|e| e.to_string())?;
    Ok(Arc::new(ReadyClient {
        ep,
        relay_url: parsed_url,
        client_pass: relay_info.pass.clone(),
    }))
}

async fn connect_and_handshake(
    ready: &ReadyClient,
    worker_net: PublicKey,
    shared: &ConnectShared,
    fail_on_any_relay_error: bool,
) -> Result<Option<Connection>, String> {
    // Dial the worker by its verified public network key; TLS 1.3 proves the worker holds it.
    let target_addr =
        EndpointAddr::from_parts(worker_net, [TransportAddr::Relay(ready.relay_url.clone())]);
    let conn = tokio::select! {
        biased;
        _ = shared.cancel.cancelled() => return Ok(None),
        relay_err = wait_relay_failure(&ready.ep, fail_on_any_relay_error) => {
            return Err(relay_err.to_string());
        }
        res = tokio::time::timeout(CONNECT_TIMEOUT, ready.ep.connect(target_addr, ALPN)) => {
            match res {
                Ok(Ok(conn)) => conn,
                Ok(Err(_)) | Err(_) => return Err(relay_failure_reason(&ready.ep).to_string()),
            }
        }
    };

    // Send our client pass and our network key's signature binding both endpoint keys (F7).
    let proof = auth::sign_binding(&shared.client_net_key, &ready.ep.id(), &worker_net);
    let hello = ClientAuthMsg {
        name: shared.client_name.clone(),
        net: shared.client_net_key.public().to_string(),
        pass: ready.client_pass.clone(),
        proof,
    };
    let mut hello_json = serde_json::to_string(&hello).map_err(|e| e.to_string())?;
    hello_json.push('\n');

    let handshake = async {
        let (mut auth_send, mut auth_recv) = conn
            .open_bi()
            .await
            .map_err(|_| relay_failure_reason(&ready.ep).to_string())?;
        auth_send
            .write_all(hello_json.as_bytes())
            .await
            .map_err(|_| relay_failure_reason(&ready.ep).to_string())?;
        auth_send
            .finish()
            .map_err(|_| relay_failure_reason(&ready.ep).to_string())?;
        read_bounded_line(&mut auth_recv, MAX_AUTH_LINE)
            .await
            .map_err(|_| relay_failure_reason(&ready.ep).to_string())
    };

    let reply_line = tokio::select! {
        biased;
        _ = shared.cancel.cancelled() => {
            conn.close(0u32.into(), b"cancelled");
            return Ok(None);
        }
        res = tokio::time::timeout(HANDSHAKE_TIMEOUT, handshake) => {
            match res {
                Ok(Ok(line)) if !line.is_empty() => line,
                Ok(Err(err)) => {
                    conn.close(1u32.into(), b"handshake failed");
                    return Err(err);
                }
                Ok(Ok(_)) | Err(_) => {
                    conn.close(1u32.into(), b"handshake timed out");
                    return Err(relay_failure_reason(&ready.ep).to_string());
                }
            }
        }
    };

    let reply: AuthReplyMsg = match serde_json::from_str(&reply_line) {
        Ok(r) => r,
        Err(_) => {
            conn.close(1u32.into(), b"invalid handshake reply");
            return Err(ERR_PASS_MISMATCH.to_string());
        }
    };
    if !reply.ok {
        conn.close(1u32.into(), b"refused");
        return Err(reply.error.unwrap_or_else(|| ERR_PASS_MISMATCH.to_string()));
    }

    Ok(Some(conn))
}

async fn handle_connect_worker(
    req: ConnectWorkerReq,
    shared: Arc<ConnectShared>,
) -> Result<(), String> {
    // 1. Check the worker's pass against the team key BEFORE dialing or sending a single byte.
    let worker_net =
        auth::parse_public_key(&req.net).map_err(|_| ERR_PASS_MISMATCH.to_string())?;
    auth::verify_pass(
        &shared.team_pub,
        Role::Worker,
        &req.worker,
        &worker_net,
        &req.pass,
    )
    .map_err(|_| ERR_PASS_MISMATCH.to_string())?;

    // 2. Dial and authenticate. On warm start, try the kept answer first; if it fails
    //    for any reason, wait for the fresh GET /v1/relay answer and try once more.
    let conn = if let Some(fresh_res) = shared.fresh_client.get() {
        let ready = fresh_res.clone()?;
        match connect_and_handshake(&ready, worker_net, &shared, false).await? {
            Some(c) => c,
            None => return Ok(()),
        }
    } else if let Some((ref cached_info, ref cached_res)) = shared.cached {
        let first_attempt = match cached_res {
            Ok(ready) => connect_and_handshake(ready, worker_net, &shared, true).await,
            Err(err) => Err(err.clone()),
        };
        match first_attempt {
            Ok(Some(c)) => c,
            Ok(None) => return Ok(()),
            Err(first_err) => {
                let Some(fresh_res) = shared.wait_fresh_info().await else {
                    return Ok(());
                };
                // A fresh "refused" (or unreachable) is final.
                let fresh_info = fresh_res?;
                if fresh_info == *cached_info && first_err != ERR_NO_ANSWER_FROM_RELAY {
                    return Err(first_err);
                }
                let fresh_ready = shared.get_fresh_client(&fresh_info).await?;
                match connect_and_handshake(&fresh_ready, worker_net, &shared, false).await? {
                    Some(c) => c,
                    None => return Ok(()),
                }
            }
        }
    } else {
        let Some(fresh_res) = shared.wait_fresh_info().await else {
            return Ok(());
        };
        let fresh_info = fresh_res?;
        let fresh_ready = shared.get_fresh_client(&fresh_info).await?;
        match connect_and_handshake(&fresh_ready, worker_net, &shared, false).await? {
            Some(c) => c,
            None => return Ok(()),
        }
    };

    // 5. Only after both sides verified passes do we open the local loopback listener.
    let listener = TcpListener::bind("127.0.0.1:0")
        .await
        .map_err(|e| format!("failed to bind local port: {e}"))?;
    let local_addr = listener.local_addr().map_err(|e| e.to_string())?;

    write_stdout_json(&ConnectOut {
        worker: req.worker.clone(),
        url: Some(format!("http://{local_addr}")),
        error: None,
        path: None,
    });

    // 6. Report initial path and every path change via iroh's event stream (no polling sleeps).
    let path_conn = conn.clone();
    let path_worker = req.worker;
    let path_cancel = shared.cancel.clone();
    tokio::spawn(async move {
        let mut last: Option<&'static str> = None;
        let mut stream = path_conn.paths_stream();
        loop {
            tokio::select! {
                biased;
                _ = path_cancel.cancelled() => break,
                maybe = stream.next() => {
                    let Some(paths) = maybe else { break };
                    let current = paths
                        .iter()
                        .find(|p| p.is_selected())
                        .map(|p| if p.is_relay() { "relayed" } else { "direct" });
                    if current.is_some() && current != last {
                        last = current;
                        write_stdout_json(&ConnectOut {
                            worker: path_worker.clone(),
                            url: None,
                            error: None,
                            path: current,
                        });
                    }
                }
            }
        }
    });

    // 7. Forward each local TCP connection from kiln over a new QUIC bi-stream.
    loop {
        tokio::select! {
            biased;
            _ = shared.cancel.cancelled() => break,
            _ = conn.closed() => break,
            accepted = listener.accept() => {
                let Ok((tcp, _)) = accepted else { break };
                let c = conn.clone();
                tokio::spawn(async move {
                    let Ok((q_send, q_recv)) = c.open_bi().await else { return };
                    forward_quic_and_tcp(q_recv, q_send, tcp).await;
                });
            }
        }
    }

    conn.close(0u32.into(), b"done");
    Ok(())
}
