use std::{
    fs::{self, OpenOptions},
    future::Future,
    io::{self, Read as _, Write},
    net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr},
    path::{Path, PathBuf},
    pin::Pin,
    sync::{Arc, OnceLock},
    task::{Context as TaskContext, Poll},
    time::Duration,
};

use anyhow::{Context, Result, anyhow, bail};
use bytes::Bytes;
use http::{
    HeaderMap, HeaderValue, Method, Request, Response, StatusCode, Uri,
    header::{AUTHORIZATION, CONNECTION, HOST},
};
use http_body_util::{BodyExt, Full};
use hyper::{
    body::{Body, Frame, Incoming, SizeHint},
    server::conn::http1,
    service::Service,
};
use hyper_rustls::HttpsConnector;
use hyper_util::{
    client::legacy::{Client, connect::HttpConnector},
    rt::{TokioExecutor, TokioIo, TokioTimer},
};
use iroh_relay::server::{
    self as rs, Access, AccessControl, ClientRequest,
    http_server::{BytesBody, RelayService, RelayServiceWithNotify},
    streams::MaybeTlsStream,
};
use rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer, pem::PemObject};
use serde::Serialize;
use tokio::{net::TcpListener, sync::Notify};
use tokio_util::sync::CancellationToken;

use crate::auth::ERR_REFUSED_BY_RELAY;

/// Filename of the persisted QAD certificate inside `--folder`.
pub const RELAY_CERT_FILE: &str = "relay-cert.pem";
/// Filename of the persisted QAD private key inside `--folder` (mode 0600).
pub const RELAY_KEY_FILE: &str = "relay-key.pem";

/// Matches iroh-relay's `ESTABLISH_TIMEOUT` (`iroh-relay/src/server/http_server.rs`, 30 s):
/// bounds slow header reads on un-upgraded connections while streaming bodies run freely.
const HEADER_READ_TIMEOUT: Duration = Duration::from_secs(30);

/// Loopback tripwire for `GET <server>/v1/relay` during WebSocket upgrade. Small requests
/// to the relay process measured 0.20–0.35 ms median (<= 2.8 ms p99) in the 30 Dec 2026
/// relay-load benchmark; 5 s keeps an unresponsive server from stalling upgrades indefinitely.
const AUTH_CHECK_TIMEOUT: Duration = Duration::from_secs(5);

/// Backoff after a transient `accept()` error (such as `EMFILE`/`ENFILE`) to avoid
/// a tight CPU spin while file descriptors free up.
const ACCEPT_ERROR_BACKOFF: Duration = Duration::from_millis(50);

/// Mirrors `iroh-relay 1.7.0`'s `serve_no_content_handler` challenge length cap
/// (`iroh-relay/src/server.rs`), bounding header reflection size.
const MAX_CHALLENGE_LEN: usize = 64;

/// Bounds draining the `GET /v1/relay` JSON response body (typically <1 KiB with a
/// self-signed ECDSA P-256 PEM cert and 128-hex pass) during `on_connect` so HTTP/1.1
/// keep-alive connections are reused without unbounded reads.
const MAX_AUTH_CHECK_BODY: usize = 64 << 10;

/// Matches `ROOTS` in `core/remote.blood`: system CA bundle present on macOS and most Linux hosts.
const SYSTEM_CERT_FILE: &str = "/etc/ssl/cert.pem";

const NO_CONTENT_CHALLENGE_HEADER: &str = "X-Iroh-Challenge";
const NO_CONTENT_RESPONSE_HEADER: &str = "X-Iroh-Response";

pub type HttpClient = Client<HttpsConnector<HttpConnector>, ProxyBody>;

#[allow(deprecated)]
pub fn ring_provider() -> rustls::crypto::CryptoProvider {
    rustls::crypto::ring::default_provider()
}

/// Loads TLS root certificates once per process, matching `ROOTS` in `core/remote.blood`:
///
/// - When `SSL_CERT_FILE` is set and non-empty, loads PEM roots from that file.
/// - Otherwise loads `/etc/ssl/cert.pem`, falling back to Mozilla's embedded roots
///   only when `/etc/ssl/cert.pem` cannot be read.
pub fn load_root_store() -> Arc<rustls::RootCertStore> {
    static STORE: OnceLock<Arc<rustls::RootCertStore>> = OnceLock::new();
    STORE
        .get_or_init(|| {
            let mut roots = rustls::RootCertStore::empty();
            if let Some(path) = std::env::var_os("SSL_CERT_FILE").filter(|v| !v.is_empty()) {
                if let Ok(iter) = CertificateDer::pem_file_iter(Path::new(&path)) {
                    let certs: Vec<_> = iter.flatten().collect();
                    roots.add_parsable_certificates(certs);
                }
            } else if let Ok(iter) = CertificateDer::pem_file_iter(SYSTEM_CERT_FILE) {
                let certs: Vec<_> = iter.flatten().collect();
                roots.add_parsable_certificates(certs);
            } else {
                roots.extend(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
            }
            Arc::new(roots)
        })
        .clone()
}

/// Builds an HTTP/HTTPS client using `ring` and the system + private root store.
pub fn build_http_client<B>() -> Result<Client<HttpsConnector<HttpConnector>, B>>
where
    B: Body + Send + 'static + Unpin,
    B::Data: Send,
    B::Error: Into<Box<dyn std::error::Error + Send + Sync>>,
{
    let tls_cfg = rustls::ClientConfig::builder_with_provider(Arc::new(ring_provider()))
        .with_safe_default_protocol_versions()
        .context("failed to configure TLS versions")?
        .with_root_certificates(load_root_store())
        .with_no_client_auth();

    let mut http = HttpConnector::new();
    http.enforce_http(false);
    http.set_nodelay(true);

    let https = hyper_rustls::HttpsConnectorBuilder::new()
        .with_tls_config(tls_cfg)
        .https_or_http()
        .enable_http1()
        .wrap_connector(http);

    Ok(Client::builder(TokioExecutor::new()).build(https))
}

/// Watches stdin for EOF on a detached OS thread outside Tokio's blocking pool,
/// so SIGINT/SIGTERM shutdown never blocks on `Runtime::drop` waiting for `read(0)`.
pub fn spawn_stdin_eof_watcher(cancel: CancellationToken) {
    std::thread::spawn(move || {
        let mut stdin = io::stdin();
        let mut buf = [0u8; 64];
        loop {
            match stdin.read(&mut buf) {
                Ok(0) | Err(_) => {
                    cancel.cancel();
                    break;
                }
                Ok(_) => {}
            }
        }
    });
}

/// Unified streaming HTTP body: either a small local response/request body or a
/// zero-copy streamed upstream/downstream `hyper::body::Incoming` body.
pub enum ProxyBody {
    Local(BytesBody),
    Upstream(Incoming),
}

impl ProxyBody {
    pub fn empty() -> Self {
        Self::Local(Box::new(Full::new(Bytes::new())))
    }

    pub fn from_bytes(bytes: impl Into<Bytes>) -> Self {
        Self::Local(Box::new(Full::new(bytes.into())))
    }
}

impl Body for ProxyBody {
    type Data = Bytes;
    type Error = hyper::Error;

    fn poll_frame(
        self: Pin<&mut Self>,
        cx: &mut TaskContext<'_>,
    ) -> Poll<Option<Result<Frame<Self::Data>, Self::Error>>> {
        match self.get_mut() {
            ProxyBody::Local(body) => match Pin::new(body).poll_frame(cx) {
                Poll::Ready(Some(Ok(frame))) => Poll::Ready(Some(Ok(frame))),
                Poll::Ready(Some(Err(never))) => match never {},
                Poll::Ready(None) => Poll::Ready(None),
                Poll::Pending => Poll::Pending,
            },
            ProxyBody::Upstream(body) => Pin::new(body).poll_frame(cx),
        }
    }

    fn is_end_stream(&self) -> bool {
        match self {
            ProxyBody::Local(b) => b.is_end_stream(),
            ProxyBody::Upstream(b) => b.is_end_stream(),
        }
    }

    fn size_hint(&self) -> SizeHint {
        match self {
            ProxyBody::Local(b) => b.size_hint(),
            ProxyBody::Upstream(b) => b.size_hint(),
        }
    }
}

fn local_response(status: StatusCode, body: impl Into<Bytes>) -> Response<ProxyBody> {
    Response::builder()
        .status(status)
        .body(ProxyBody::from_bytes(body))
        .expect("valid local response")
}

/// Authorizes relay WebSocket connections by checking the caller's
/// `Authorization: Bearer <secret>` against `GET <server>/v1/relay`.
#[derive(Debug)]
struct ServerAccessControl {
    check_uri: Uri,
    client: HttpClient,
}

impl ServerAccessControl {
    fn deny() -> Access {
        Access::Deny {
            reason: Some(ERR_REFUSED_BY_RELAY.into()),
        }
    }
}

impl AccessControl for ServerAccessControl {
    async fn on_connect(&self, request: &ClientRequest) -> Access {
        let Some(token) = request.auth_token().filter(|t| !t.is_empty()) else {
            return Self::deny();
        };
        let Ok(auth_value) = HeaderValue::from_str(&format!("Bearer {token}")) else {
            return Self::deny();
        };
        let Ok(req) = Request::builder()
            .method(Method::GET)
            .uri(self.check_uri.clone())
            .header(AUTHORIZATION, auth_value)
            .body(ProxyBody::empty())
        else {
            return Self::deny();
        };

        let check = async {
            let resp = self.client.request(req).await.ok()?;
            let status = resp.status();
            // Drain the small JSON body so the loopback HTTP/1.1 connection can be reused.
            let mut body = resp.into_body();
            let mut seen = 0usize;
            while let Some(Ok(frame)) = body.frame().await {
                if let Some(chunk) = frame.data_ref() {
                    seen += chunk.len();
                    if seen > MAX_AUTH_CHECK_BODY {
                        break;
                    }
                }
            }
            Some(status)
        };

        match tokio::time::timeout(AUTH_CHECK_TIMEOUT, check).await {
            Ok(Some(StatusCode::OK)) => Access::Allow,
            _ => Self::deny(),
        }
    }
}

#[derive(Clone)]
struct RelayProxyService {
    relay: RelayServiceWithNotify,
    server_base: Arc<str>,
    client: HttpClient,
}

impl Service<Request<Incoming>> for RelayProxyService {
    type Response = Response<ProxyBody>;
    type Error = Box<dyn std::error::Error + Send + Sync>;
    type Future = Pin<Box<dyn Future<Output = Result<Self::Response, Self::Error>> + Send>>;

    fn call(&self, req: Request<Incoming>) -> Self::Future {
        let method = req.method();
        let path = req.uri().path();

        // Relay's own paths: WebSocket relay endpoint, latency probe, captive-portal probe.
        if *method == Method::GET && path == "/relay" {
            let fut = self.relay.call(req);
            return Box::pin(async move {
                let resp = fut.await?;
                Ok(resp.map(ProxyBody::Local))
            });
        }
        if *method == Method::GET && path == "/ping" {
            return Box::pin(async move {
                let resp = Response::builder()
                    .status(StatusCode::OK)
                    .header("Access-Control-Allow-Origin", "*")
                    .body(ProxyBody::empty())
                    .expect("valid /ping response");
                Ok(resp)
            });
        }
        if *method == Method::GET && path == "/generate_204" {
            return Box::pin(async move { Ok(handle_generate_204(&req)) });
        }

        // Everything else streams to `--server` in both directions.
        let server_base = self.server_base.clone();
        let client = self.client.clone();
        Box::pin(async move { Ok(proxy_to_server(req, &server_base, &client).await) })
    }
}

fn is_challenge_char(c: char) -> bool {
    c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_')
}

fn handle_generate_204(req: &Request<Incoming>) -> Response<ProxyBody> {
    let mut builder = Response::builder().status(StatusCode::NO_CONTENT);
    if let Some(challenge) = req.headers().get(NO_CONTENT_CHALLENGE_HEADER)
        && let Ok(s) = challenge.to_str()
        && !s.is_empty()
        && s.len() < MAX_CHALLENGE_LEN
        && s.chars().all(is_challenge_char)
    {
        builder = builder.header(NO_CONTENT_RESPONSE_HEADER, format!("response {s}"));
    }
    builder
        .body(ProxyBody::empty())
        .expect("valid 204 response")
}

/// Strips RFC 7230 hop-by-hop headers (plus any header named in `Connection`).
fn strip_hop_by_hop_headers(headers: &mut HeaderMap) {
    let mut extra: Vec<String> = Vec::new();
    for val in headers.get_all(CONNECTION) {
        if let Ok(s) = val.to_str() {
            for name in s.split(',') {
                let name = name.trim();
                if !name.is_empty() {
                    extra.push(name.to_ascii_lowercase());
                }
            }
        }
    }
    for name in [
        "connection",
        "keep-alive",
        "proxy-authenticate",
        "proxy-authorization",
        "te",
        "trailer",
        "transfer-encoding",
        "upgrade",
    ] {
        headers.remove(name);
    }
    for name in extra {
        headers.remove(name.as_str());
    }
}

async fn proxy_to_server(
    req: Request<Incoming>,
    server_base: &str,
    client: &HttpClient,
) -> Response<ProxyBody> {
    let (mut parts, body) = req.into_parts();
    let path_and_query = parts
        .uri
        .path_and_query()
        .map(|pq| pq.as_str())
        .unwrap_or("/");
    let target_str = format!("{server_base}{path_and_query}");
    let target_uri: Uri = match target_str.parse() {
        Ok(u) => u,
        Err(_) => {
            return local_response(
                StatusCode::BAD_REQUEST,
                r#"{"error":"invalid request target"}"#,
            );
        }
    };
    parts.uri = target_uri;
    strip_hop_by_hop_headers(&mut parts.headers);
    parts.headers.remove(HOST);

    let upstream_req = Request::from_parts(parts, ProxyBody::Upstream(body));
    match client.request(upstream_req).await {
        Ok(resp) => {
            let (mut resp_parts, resp_body) = resp.into_parts();
            strip_hop_by_hop_headers(&mut resp_parts.headers);
            Response::from_parts(resp_parts, ProxyBody::Upstream(resp_body))
        }
        Err(err) => {
            eprintln!("kiln-net relay: upstream request failed: {err}");
            local_response(
                StatusCode::BAD_GATEWAY,
                r#"{"error":"kiln server unavailable"}"#,
            )
        }
    }
}

/// Loads or creates the persistent self-signed certificate for QAD UDP in `folder`.
///
/// The key is written first with mode 0600, then the certificate is committed
/// atomically via rename so a partial write converges cleanly on restart.
pub fn ensure_qad_cert(
    folder: &Path,
) -> Result<(CertificateDer<'static>, PrivateKeyDer<'static>)> {
    fs::create_dir_all(folder)
        .with_context(|| format!("failed to create folder {}", folder.display()))?;
    let cert_path = folder.join(RELAY_CERT_FILE);
    let key_path = folder.join(RELAY_KEY_FILE);

    if cert_path.exists() && key_path.exists() {
        let cert = CertificateDer::from_pem_file(&cert_path)
            .map_err(|e| anyhow!("failed to read {}: {e}", cert_path.display()))?;
        let key = PrivateKeyDer::from_pem_file(&key_path)
            .map_err(|e| anyhow!("failed to read {}: {e}", key_path.display()))?;
        return Ok((cert, key));
    }

    let generated = rcgen::generate_simple_self_signed(vec![
        "kiln-relay".to_string(),
        "localhost".to_string(),
        "127.0.0.1".to_string(),
        "::1".to_string(),
    ])
    .context("failed to generate QAD certificate")?;

    let key_pem = generated.signing_key.serialize_pem();
    let cert_pem = generated.cert.pem();

    let key_tmp = folder.join(format!("{RELAY_KEY_FILE}.tmp.{}", std::process::id()));
    let cert_tmp = folder.join(format!("{RELAY_CERT_FILE}.tmp.{}", std::process::id()));

    {
        let mut opts = OpenOptions::new();
        opts.write(true).create(true).truncate(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        let mut f = opts
            .open(&key_tmp)
            .with_context(|| format!("failed to create {}", key_tmp.display()))?;
        f.write_all(key_pem.as_bytes())?;
        f.sync_all()?;
    }
    fs::rename(&key_tmp, &key_path)
        .with_context(|| format!("failed to install {}", key_path.display()))?;

    {
        let mut f = OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .open(&cert_tmp)
            .with_context(|| format!("failed to create {}", cert_tmp.display()))?;
        f.write_all(cert_pem.as_bytes())?;
        f.sync_all()?;
    }
    fs::rename(&cert_tmp, &cert_path)
        .with_context(|| format!("failed to install {}", cert_path.display()))?;

    let cert_der = generated.cert.der().clone();
    let key_der = PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(
        generated.signing_key.serialize_der(),
    ));
    Ok((cert_der, key_der))
}

#[derive(Serialize)]
struct RelayReady {
    ready: bool,
    listen: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    udp_port: Option<u16>,
}

fn validate_server_url(raw: &str) -> Result<(Arc<str>, Uri)> {
    let base = raw.trim_end_matches('/');
    let uri: Uri = base
        .parse()
        .with_context(|| format!("invalid --server URL: {raw}"))?;
    match uri.scheme_str() {
        Some("http" | "https") => {}
        _ => bail!("invalid --server URL {raw}: scheme must be http or https"),
    }
    if uri.authority().is_none() {
        bail!("invalid --server URL {raw}: missing host");
    }
    let check_uri: Uri = format!("{base}/v1/relay")
        .parse()
        .with_context(|| format!("invalid --server URL: {raw}"))?;
    Ok((Arc::from(base), check_uri))
}

pub async fn run_relay(
    listen: SocketAddr,
    server: String,
    udp_port: Option<u16>,
    folder: Option<PathBuf>,
) -> Result<()> {
    let _ = ring_provider().install_default();

    let (server_base, check_uri) = validate_server_url(&server)?;
    let client: HttpClient = build_http_client()?;

    let access = Arc::new(ServerAccessControl {
        check_uri,
        client: client.clone(),
    });
    let relay_service = RelayService::builder()
        .access(access)
        .build()
        .map_err(|e| anyhow!("failed to build relay service: {e}"))?;

    let listener = TcpListener::bind(listen)
        .await
        .with_context(|| format!("failed to bind relay HTTP listener on {listen}"))?;
    let bound_addr = listener.local_addr()?;

    let mut qad_server: Option<rs::Server> = None;
    let mut bound_udp_port: Option<u16> = None;

    if let Some(port) = udp_port {
        let dir = folder
            .as_deref()
            .ok_or_else(|| anyhow!("--folder is required when --udp-port is set"))?;
        let (cert, key) = ensure_qad_cert(dir)?;
        let sc = rustls::ServerConfig::builder_with_provider(Arc::new(ring_provider()))
            .with_safe_default_protocol_versions()
            .context("failed to configure QAD TLS")?
            .with_no_client_auth()
            .with_single_cert(vec![cert], key)
            .context("failed to load QAD certificate")?;

        // When HTTP listens on loopback (e.g. behind a local TLS reverse proxy),
        // QAD UDP still needs to be reachable from remote peers on the wildcard address.
        let qad_ip = match bound_addr.ip() {
            IpAddr::V4(ip) if ip.is_loopback() => IpAddr::V4(Ipv4Addr::UNSPECIFIED),
            IpAddr::V6(ip) if ip.is_loopback() => IpAddr::V6(Ipv6Addr::UNSPECIFIED),
            other => other,
        };
        let mut cfg = rs::ServerConfig::default();
        let mut qc = rs::QuicConfig::new(SocketAddr::new(qad_ip, port));
        qc.server_config = Some(sc);
        cfg.quic = Some(qc);

        let srv = rs::Server::spawn(cfg)
            .await
            .map_err(|e| anyhow!("failed to start QAD UDP listener: {e:?}"))?;
        bound_udp_port = srv.quic_addr().map(|a| a.port());
        qad_server = Some(srv);
    }

    // Print readiness line on stdout so callers wait for a real signal instead of sleeping.
    let ready = RelayReady {
        ready: true,
        listen: bound_addr.to_string(),
        udp_port: bound_udp_port,
    };
    println!("{}", serde_json::to_string(&ready)?);
    std::io::stdout().flush()?;

    let cancel = CancellationToken::new();
    spawn_stdin_eof_watcher(cancel.clone());
    let cancel_sig = cancel.clone();
    tokio::spawn(async move {
        wait_shutdown_signal().await;
        cancel_sig.cancel();
    });

    let base_svc = RelayProxyService {
        relay: RelayServiceWithNotify::with_timeout(
            relay_service.clone(),
            Arc::new(Notify::new()),
            HEADER_READ_TIMEOUT,
        ),
        server_base,
        client,
    };

    loop {
        tokio::select! {
            biased;
            _ = cancel.cancelled() => break,
            accepted = listener.accept() => {
                let (stream, _) = match accepted {
                    Ok(v) => v,
                    Err(err) => {
                        eprintln!("kiln-net relay: accept failed: {err}");
                        tokio::time::sleep(ACCEPT_ERROR_BACKOFF).await;
                        continue;
                    }
                };
                let _ = stream.set_nodelay(true);
                let svc = base_svc.clone();
                tokio::spawn(async move {
                    let io = TokioIo::new(MaybeTlsStream::Plain(stream));
                    let conn = http1::Builder::new()
                        .timer(TokioTimer::new())
                        .header_read_timeout(HEADER_READ_TIMEOUT)
                        .serve_connection(io, svc)
                        .with_upgrades();
                    if let Err(err) = conn.await
                        && !err.is_incomplete_message()
                    {
                        eprintln!("kiln-net relay: connection error: {err}");
                    }
                });
            }
        }
    }

    relay_service.shutdown().await;
    if let Some(qad) = qad_server {
        let _ = qad.shutdown().await;
    }
    Ok(())
}

pub async fn wait_shutdown_signal() {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{SignalKind, signal};
        let mut sigterm = signal(SignalKind::terminate()).ok();
        tokio::select! {
            _ = tokio::signal::ctrl_c() => {}
            _ = async {
                if let Some(ref mut s) = sigterm {
                    let _ = s.recv().await;
                } else {
                    std::future::pending::<()>().await;
                }
            } => {}
        }
    }
    #[cfg(not(unix))]
    {
        let _ = tokio::signal::ctrl_c().await;
    }
}
