use std::{
    collections::HashMap,
    io::{BufRead, BufReader, Write as _},
    net::{SocketAddr, TcpListener as StdTcpListener},
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};

use bytes::Bytes;
use futures_util::StreamExt;
use http::{Method, Request, Response, StatusCode, header::AUTHORIZATION};
use http_body_util::{BodyExt, Full, StreamBody};
use hyper::{
    body::{Frame, Incoming},
    server::conn::http1,
    service::service_fn,
};
use hyper_util::rt::TokioIo;
use iroh::Watcher;
use serde_json::Value;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    sync::mpsc,
};

const BIN: &str = env!("CARGO_BIN_EXE_kiln-net");

struct TempDir(PathBuf);

impl TempDir {
    fn new(tag: &str) -> Self {
        let dir = std::env::temp_dir().join(format!(
            "kiln-net-it-{tag}-{}-{}",
            std::process::id(),
            iroh::SecretKey::generate().public().fmt_short()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        Self(dir)
    }

    fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

struct ChildGuard(Child);

impl ChildGuard {
    #[cfg(unix)]
    fn id(&self) -> u32 {
        self.0.id()
    }
}

impl Drop for ChildGuard {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn free_tcp_addr() -> SocketAddr {
    let l = StdTcpListener::bind("127.0.0.1:0").unwrap();
    l.local_addr().unwrap()
}

fn run_kiln_net_key(path: &Path) -> String {
    let out = Command::new(BIN)
        .arg("key")
        .arg(path)
        .output()
        .expect("run kiln-net key");
    assert!(
        out.status.success(),
        "kiln-net key failed: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    String::from_utf8(out.stdout).unwrap().trim().to_string()
}

fn run_kiln_net_sign(key_file: &Path, input: &[u8]) -> String {
    let mut child = Command::new(BIN)
        .arg("sign")
        .arg(key_file)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn kiln-net sign");
    child.stdin.take().unwrap().write_all(input).unwrap();
    let out = child.wait_with_output().unwrap();
    assert!(
        out.status.success(),
        "kiln-net sign failed: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    String::from_utf8(out.stdout).unwrap().trim().to_string()
}

fn make_pass(team_key_file: &Path, role: &str, name: &str, net_pub: &str) -> String {
    let text = format!("kiln member 1\n{role}\n{name}\n{net_pub}\n");
    run_kiln_net_sign(team_key_file, text.as_bytes())
}

fn init_machine_home(dir: &Path, bearer: &str) -> String {
    std::fs::create_dir_all(dir).unwrap();
    std::fs::write(dir.join("key"), format!("{bearer}\n")).unwrap();
    run_kiln_net_key(&dir.join("net.key"))
}

// ---------------------------------------------------------------------------
// Shared HTTP helpers
// ---------------------------------------------------------------------------

type BoxBody = http_body_util::combinators::BoxBody<Bytes, std::io::Error>;

fn full_body(data: impl Into<Bytes>) -> BoxBody {
    Full::new(data.into())
        .map_err(|never| match never {})
        .boxed()
}

fn mpsc_stream_body(rx: mpsc::Receiver<Result<Frame<Bytes>, std::io::Error>>) -> BoxBody {
    let stream =
        futures_util::stream::unfold(rx, |mut rx| async move { rx.recv().await.map(|x| (x, rx)) });
    BodyExt::boxed(StreamBody::new(stream))
}

async fn http_request_bytes(
    method: Method,
    url: &str,
    body: Vec<u8>,
) -> (StatusCode, Vec<u8>) {
    let uri: http::Uri = url.parse().unwrap();
    let host = uri.host().unwrap();
    let port = uri.port_u16().unwrap();
    let stream = TcpStream::connect((host, port)).await.unwrap();
    let _ = stream.set_nodelay(true);
    let (mut sender, conn) = hyper::client::conn::http1::handshake(TokioIo::new(stream))
        .await
        .unwrap();
    tokio::spawn(async move {
        let _ = conn.await;
    });
    let req = Request::builder()
        .method(method)
        .uri(uri.path_and_query().map(|pq| pq.as_str()).unwrap_or("/"))
        .header("host", format!("{host}:{port}"))
        .body(Full::new(Bytes::from(body)))
        .unwrap();
    let resp = sender.send_request(req).await.unwrap();
    let status = resp.status();
    let data = resp.into_body().collect().await.unwrap().to_bytes().to_vec();
    (status, data)
}

async fn http_post_bytes(url: &str, body: Vec<u8>) -> (StatusCode, Vec<u8>) {
    http_request_bytes(Method::POST, url, body).await
}

async fn http_get_bytes(url: &str) -> (StatusCode, Vec<u8>) {
    http_request_bytes(Method::GET, url, Vec::new()).await
}

fn spawn_json_lines_reader(
    stdout: std::process::ChildStdout,
) -> mpsc::UnboundedReceiver<Value> {
    let (tx, rx) = mpsc::unbounded_channel::<Value>();
    std::thread::spawn(move || {
        let reader = BufReader::new(stdout);
        for line in reader.lines() {
            let Ok(line) = line else { break };
            if let Ok(v) = serde_json::from_str::<Value>(&line)
                && tx.send(v).is_err()
            {
                break;
            }
        }
    });
    rx
}

// ---------------------------------------------------------------------------
// Stand-in kiln server for `/v1/relay`, `/`, `/stream-echo`, `/cleartext`
// ---------------------------------------------------------------------------

#[derive(Default)]
struct ServerState {
    machines: HashMap<String, String>, // bearer -> pass
    udp_port: u16,
    cert: String,
}

async fn start_standin_server(state: Arc<Mutex<ServerState>>) -> SocketAddr {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move {
        loop {
            let Ok((stream, _)) = listener.accept().await else {
                break;
            };
            let _ = stream.set_nodelay(true);
            let state = state.clone();
            tokio::spawn(async move {
                let svc = service_fn(move |req: Request<Incoming>| {
                    let state = state.clone();
                    async move { handle_standin(req, state).await }
                });
                let _ = http1::Builder::new()
                    .serve_connection(TokioIo::new(stream), svc)
                    .await;
            });
        }
    });
    addr
}

async fn handle_standin(
    req: Request<Incoming>,
    state: Arc<Mutex<ServerState>>,
) -> Result<Response<BoxBody>, hyper::Error> {
    let path = req.uri().path().to_string();
    match (req.method(), path.as_str()) {
        (&Method::GET, "/") => Ok(Response::builder()
            .status(StatusCode::OK)
            .body(full_body("kiln\n"))
            .unwrap()),
        (&Method::GET, "/v1/relay") => {
            let token = req
                .headers()
                .get(AUTHORIZATION)
                .and_then(|v| v.to_str().ok())
                .and_then(|s| s.strip_prefix("Bearer "))
                .unwrap_or("");
            let guard = state.lock().unwrap();
            if let Some(pass) = guard.machines.get(token) {
                let body = serde_json::json!({
                    "udp_port": guard.udp_port,
                    "cert": guard.cert,
                    "pass": pass,
                })
                .to_string();
                Ok(Response::builder()
                    .status(StatusCode::OK)
                    .header("content-type", "application/json")
                    .body(full_body(body))
                    .unwrap())
            } else {
                Ok(Response::builder()
                    .status(StatusCode::FORBIDDEN)
                    .body(full_body(r#"{"error":"not approved"}"#))
                    .unwrap())
            }
        }
        (&Method::POST, "/stream-echo") => {
            // Streams response chunks back as request chunks arrive (before EOF).
            let (tx, rx) = mpsc::channel::<Result<Frame<Bytes>, std::io::Error>>(8);
            let mut incoming = req.into_body();
            tokio::spawn(async move {
                while let Some(frame) = incoming.frame().await {
                    match frame {
                        Ok(f) => {
                            if let Some(data) = f.data_ref() {
                                let mut out = Vec::with_capacity(5 + data.len());
                                out.extend_from_slice(b"echo:");
                                out.extend_from_slice(data);
                                if tx.send(Ok(Frame::data(Bytes::from(out)))).await.is_err() {
                                    break;
                                }
                            }
                        }
                        Err(e) => {
                            let _ = tx.send(Err(std::io::Error::other(e.to_string()))).await;
                            break;
                        }
                    }
                }
            });
            Ok(Response::builder()
                .status(StatusCode::OK)
                .body(mpsc_stream_body(rx))
                .unwrap())
        }
        (&Method::POST, "/cleartext") => {
            let bytes = req.into_body().collect().await?.to_bytes();
            Ok(Response::builder()
                .status(StatusCode::OK)
                .body(full_body(bytes))
                .unwrap())
        }
        _ => Ok(Response::builder()
            .status(StatusCode::NOT_FOUND)
            .body(full_body("not found"))
            .unwrap()),
    }
}

// ---------------------------------------------------------------------------
// Stand-in worker HTTP target with strict connection/byte counters (for C6)
// ---------------------------------------------------------------------------

#[derive(Default)]
struct TargetStats {
    connections: AtomicUsize,
    bytes_in: AtomicUsize,
}

async fn start_target_worker(stats: Arc<TargetStats>) -> SocketAddr {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move {
        loop {
            let Ok((stream, _)) = listener.accept().await else {
                break;
            };
            stats.connections.fetch_add(1, Ordering::SeqCst);
            let _ = stream.set_nodelay(true);
            let stats = stats.clone();
            tokio::spawn(async move {
                let svc = service_fn(move |req: Request<Incoming>| {
                    let stats = stats.clone();
                    async move {
                        let path = req.uri().path().to_string();
                        if path == "/reject-early" {
                            // Reject immediately without draining the upload body and close TCP.
                            return Ok::<_, hyper::Error>(
                                Response::builder()
                                    .status(StatusCode::PAYLOAD_TOO_LARGE)
                                    .header("connection", "close")
                                    .body(full_body("too large"))
                                    .unwrap(),
                            );
                        }
                        let bytes = req.into_body().collect().await?.to_bytes();
                        stats
                            .bytes_in
                            .fetch_add(bytes.len() + path.len(), Ordering::SeqCst);
                        if path == "/ping" {
                            return Ok(Response::builder()
                                .status(StatusCode::OK)
                                .body(full_body("pong"))
                                .unwrap());
                        }
                        if let Some(size_str) = path.strip_prefix("/blob/") {
                            let size: usize = size_str.parse().unwrap_or(0);
                            let (tx, rx) = mpsc::channel::<Result<Frame<Bytes>, std::io::Error>>(4);
                            tokio::spawn(async move {
                                let chunk = Bytes::from(vec![0x5Au8; 64 * 1024]);
                                let mut left = size;
                                while left > 0 {
                                    let n = left.min(chunk.len());
                                    if tx.send(Ok(Frame::data(chunk.slice(0..n)))).await.is_err() {
                                        break;
                                    }
                                    left -= n;
                                }
                            });
                            return Ok(Response::builder()
                                .status(StatusCode::OK)
                                .header("content-length", size.to_string())
                                .body(mpsc_stream_body(rx))
                                .unwrap());
                        }
                        Ok(Response::builder()
                            .status(StatusCode::OK)
                            .body(full_body(bytes))
                            .unwrap())
                    }
                });
                let _ = http1::Builder::new()
                    .serve_connection(TokioIo::new(stream), svc)
                    .await;
            });
        }
    });
    addr
}

// ---------------------------------------------------------------------------
// Transparent TCP byte-capturing tap (for C7)
// ---------------------------------------------------------------------------

async fn start_tcp_tap(target: SocketAddr) -> (SocketAddr, Arc<Mutex<Vec<u8>>>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let captured = Arc::new(Mutex::new(Vec::<u8>::new()));
    let cap_clone = captured.clone();
    tokio::spawn(async move {
        loop {
            let Ok((client, _)) = listener.accept().await else {
                break;
            };
            let _ = client.set_nodelay(true);
            let cap = cap_clone.clone();
            tokio::spawn(async move {
                let Ok(upstream) = TcpStream::connect(target).await else {
                    return;
                };
                let _ = upstream.set_nodelay(true);
                let (mut cr, mut cw) = client.into_split();
                let (mut ur, mut uw) = upstream.into_split();
                let cap1 = cap.clone();
                let a = async move {
                    let mut buf = [0u8; 64 * 1024];
                    loop {
                        let n = cr.read(&mut buf).await?;
                        if n == 0 {
                            break;
                        }
                        cap1.lock().unwrap().extend_from_slice(&buf[..n]);
                        uw.write_all(&buf[..n]).await?;
                    }
                    let _ = uw.shutdown().await;
                    Ok::<(), std::io::Error>(())
                };
                let b = async move {
                    let mut buf = [0u8; 64 * 1024];
                    loop {
                        let n = ur.read(&mut buf).await?;
                        if n == 0 {
                            break;
                        }
                        cap.lock().unwrap().extend_from_slice(&buf[..n]);
                        cw.write_all(&buf[..n]).await?;
                    }
                    let _ = cw.shutdown().await;
                    Ok::<(), std::io::Error>(())
                };
                let _ = tokio::join!(a, b);
            });
        }
    });
    (addr, captured)
}

fn contains_subslice(haystack: &[u8], needle: &[u8]) -> bool {
    haystack.windows(needle.len()).any(|w| w == needle)
}

// ---------------------------------------------------------------------------
// Process helpers waiting on stdout JSON lines (zero sleeps)
// ---------------------------------------------------------------------------

struct RunningRelay {
    child: ChildGuard,
    stdin: Option<std::process::ChildStdin>,
    listen: SocketAddr,
    udp_port: Option<u16>,
}

fn spawn_relay(
    listen: SocketAddr,
    server_url: &str,
    udp_port: Option<u16>,
    folder: Option<&Path>,
) -> RunningRelay {
    let mut cmd = Command::new(BIN);
    cmd.arg("relay")
        .arg("--listen")
        .arg(listen.to_string())
        .arg("--server")
        .arg(server_url)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit());
    if let Some(p) = udp_port {
        cmd.arg("--udp-port").arg(p.to_string());
    }
    if let Some(f) = folder {
        cmd.arg("--folder").arg(f);
    }
    let mut child = cmd.spawn().expect("spawn kiln-net relay");
    let stdin = child.stdin.take();
    let stdout = child.stdout.take().unwrap();
    let mut reader = BufReader::new(stdout);
    let mut line = String::new();
    reader.read_line(&mut line).expect("read relay ready line");
    let v: Value = serde_json::from_str(&line)
        .unwrap_or_else(|e| panic!("bad relay ready line `{line}`: {e}"));
    assert_eq!(v["ready"], Value::Bool(true));
    let bound: SocketAddr = v["listen"].as_str().unwrap().parse().unwrap();
    let udp = v["udp_port"].as_u64().map(|n| n as u16);
    RunningRelay {
        child: ChildGuard(child),
        stdin,
        listen: bound,
        udp_port: udp,
    }
}

struct RunningServe {
    child: ChildGuard,
    stdin: Option<std::process::ChildStdin>,
    lines_rx: mpsc::UnboundedReceiver<Value>,
}

async fn spawn_serve(
    relay_url: &str,
    team_pub: &str,
    folder: &Path,
    name: &str,
    target: SocketAddr,
    relay_only: bool,
) -> RunningServe {
    let mut cmd = Command::new(BIN);
    cmd.arg("serve")
        .arg("--relay")
        .arg(relay_url)
        .arg("--team")
        .arg(team_pub)
        .arg("--folder")
        .arg(folder)
        .arg("--name")
        .arg(name)
        .arg("--target")
        .arg(target.to_string())
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit());
    if relay_only {
        cmd.env("KILN_NET_RELAY_ONLY", "1");
    }
    let mut child = cmd.spawn().expect("spawn kiln-net serve");
    let stdin = child.stdin.take();
    let mut rx = spawn_json_lines_reader(child.stdout.take().unwrap());
    let ready = tokio::time::timeout(Duration::from_secs(15), rx.recv())
        .await
        .expect("serve ready timeout")
        .expect("serve exited before ready");
    assert_eq!(ready["ready"], Value::Bool(true), "serve ready: {ready}");
    RunningServe {
        child: ChildGuard(child),
        stdin,
        lines_rx: rx,
    }
}

async fn run_serve_expect_error(
    relay_url: &str,
    team_pub: &str,
    folder: &Path,
    name: &str,
    target: SocketAddr,
) -> String {
    let relay_url = relay_url.to_string();
    let team_pub = team_pub.to_string();
    let folder = folder.to_path_buf();
    let name = name.to_string();
    tokio::task::spawn_blocking(move || {
        let mut child = Command::new(BIN)
            .arg("serve")
            .arg("--relay")
            .arg(&relay_url)
            .arg("--team")
            .arg(&team_pub)
            .arg("--folder")
            .arg(&folder)
            .arg("--name")
            .arg(&name)
            .arg("--target")
            .arg(target.to_string())
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .expect("spawn kiln-net serve");
        // Keep stdin open while checking if `serve` prints a ready line or exits with an error.
        let keep_stdin = child.stdin.take();
        let mut stdout = BufReader::new(child.stdout.take().unwrap());
        let mut first_line = String::new();
        let _ = stdout.read_line(&mut first_line);
        if !first_line.is_empty() {
            drop(keep_stdin);
            let _ = child.kill();
            let _ = child.wait();
            panic!(
                "expected serve to refuse startup, but it became ready: {}",
                first_line.trim()
            );
        }
        drop(keep_stdin);
        let out = child.wait_with_output().expect("wait kiln-net serve");
        assert!(
            !out.status.success(),
            "expected serve to fail, stderr={}",
            String::from_utf8_lossy(&out.stderr)
        );
        String::from_utf8_lossy(&out.stderr).trim().to_string()
    })
    .await
    .unwrap()
}

struct RunningConnect {
    child: ChildGuard,
    stdin: Option<std::process::ChildStdin>,
    lines_rx: mpsc::UnboundedReceiver<Value>,
}

impl RunningConnect {
    fn send_worker(&mut self, worker: &str, net: &str, pass: &str) {
        let line = serde_json::json!({
            "worker": worker,
            "net": net,
            "pass": pass,
        })
        .to_string();
        let stdin = self.stdin.as_mut().unwrap();
        writeln!(stdin, "{line}").unwrap();
        stdin.flush().unwrap();
    }

    async fn next_for(&mut self, worker: &str) -> Value {
        loop {
            let v = tokio::time::timeout(Duration::from_secs(15), self.lines_rx.recv())
                .await
                .expect("connect response timeout")
                .expect("connect stdout closed");
            if v["worker"].as_str() == Some(worker)
                && (v.get("url").is_some() || v.get("error").is_some())
            {
                return v;
            }
        }
    }

    async fn next_path_for(&mut self, worker: &str) -> String {
        loop {
            let v = tokio::time::timeout(Duration::from_secs(15), self.lines_rx.recv())
                .await
                .expect("connect path timeout")
                .expect("connect stdout closed");
            if v["worker"].as_str() == Some(worker)
                && let Some(p) = v["path"].as_str()
            {
                return p.to_string();
            }
        }
    }
}

fn spawn_connect(
    relay_url: &str,
    team_pub: &str,
    folder: &Path,
    name: &str,
    relay_only: bool,
) -> RunningConnect {
    let mut cmd = Command::new(BIN);
    cmd.arg("connect")
        .arg("--relay")
        .arg(relay_url)
        .arg("--team")
        .arg(team_pub)
        .arg("--folder")
        .arg(folder)
        .arg("--name")
        .arg(name)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit());
    if relay_only {
        cmd.env("KILN_NET_RELAY_ONLY", "1");
    }
    let mut child = cmd.spawn().expect("spawn kiln-net connect");
    let stdin = child.stdin.take();
    let rx = spawn_json_lines_reader(child.stdout.take().unwrap());
    RunningConnect {
        child: ChildGuard(child),
        stdin,
        lines_rx: rx,
    }
}

// ===========================================================================
// Tests
// ===========================================================================

#[test]
fn test_key_and_sign_cli() {
    let tmp = TempDir::new("key-sign");
    let key_path = tmp.path().join("team.key");

    let pub1 = run_kiln_net_key(&key_path);
    let pub2 = run_kiln_net_key(&key_path);
    assert_eq!(pub1.len(), 64);
    assert_eq!(pub1, pub2);

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(&key_path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
    }

    let sig = run_kiln_net_sign(&key_path, b"kiln member 1\nworker\nbox\n00\n");
    assert_eq!(sig.len(), 128);
}

#[tokio::test]
async fn test_relay_proxy_streaming_auth_and_udp_cert() {
    let tmp = TempDir::new("relay-proxy");
    let server_state = Arc::new(Mutex::new(ServerState::default()));
    let server_addr = start_standin_server(server_state.clone()).await;
    let server_url = format!("http://{server_addr}");

    // 0. CLI validation: `--udp-port` without `--folder`, and schemeless `--server`.
    let no_folder = Command::new(BIN)
        .args(["relay", "--listen", "127.0.0.1:0", "--server", &server_url, "--udp-port", "0"])
        .output()
        .unwrap();
    assert!(!no_folder.status.success());
    assert!(String::from_utf8_lossy(&no_folder.stderr).contains("--folder"));

    let bad_server = Command::new(BIN)
        .args(["relay", "--listen", "127.0.0.1:0", "--server", "127.0.0.1:9"])
        .output()
        .unwrap();
    assert!(!bad_server.status.success());
    assert!(String::from_utf8_lossy(&bad_server.stderr).contains("scheme"));

    let relay_folder = tmp.path().join("relay-state");
    let relay = spawn_relay(
        "127.0.0.1:0".parse().unwrap(),
        &server_url,
        Some(0),
        Some(&relay_folder),
    );
    let udp_port = relay.udp_port.expect("expected QAD udp_port");
    assert!(udp_port > 0);
    let cert_path = relay_folder.join("relay-cert.pem");
    let key_path = relay_folder.join("relay-key.pem");
    let cert_pem_1 = std::fs::read_to_string(&cert_path).unwrap();
    assert!(cert_pem_1.contains("BEGIN CERTIFICATE"));
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(&key_path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
    }

    // 1. Relay's own paths + proxied root health check.
    let (st, body) = http_get_bytes(&format!("http://{}/", relay.listen)).await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(body, b"kiln\n");

    let (st, _) = http_get_bytes(&format!("http://{}/ping", relay.listen)).await;
    assert_eq!(st, StatusCode::OK);

    // Captive portal probe echoes challenge header.
    {
        let stream = TcpStream::connect(relay.listen).await.unwrap();
        let (mut sender, conn) = hyper::client::conn::http1::handshake(TokioIo::new(stream))
            .await
            .unwrap();
        tokio::spawn(async move {
            let _ = conn.await;
        });
        let req = Request::builder()
            .method(Method::GET)
            .uri("/generate_204")
            .header("host", relay.listen.to_string())
            .header("X-Iroh-Challenge", "ts_check_1")
            .body(Full::new(Bytes::new()))
            .unwrap();
        let resp = sender.send_request(req).await.unwrap();
        assert_eq!(resp.status(), StatusCode::NO_CONTENT);
        assert_eq!(
            resp.headers().get("X-Iroh-Response").unwrap(),
            "response ts_check_1"
        );
    }

    // 2. True bidirectional streaming through relay proxy:
    //    Write chunk 1 WITHOUT closing the request body, and assert we receive
    //    echoed chunk 1 back before we ever send chunk 2!
    {
        let stream = TcpStream::connect(relay.listen).await.unwrap();
        let _ = stream.set_nodelay(true);
        let (mut sender, conn) = hyper::client::conn::http1::handshake(TokioIo::new(stream))
            .await
            .unwrap();
        tokio::spawn(async move {
            let _ = conn.await;
        });
        let (req_tx, req_rx) = mpsc::channel::<Result<Frame<Bytes>, std::io::Error>>(4);
        let req = Request::builder()
            .method(Method::POST)
            .uri("/stream-echo")
            .header("host", relay.listen.to_string())
            .body(mpsc_stream_body(req_rx))
            .unwrap();

        let resp_fut = sender.send_request(req);
        req_tx
            .send(Ok(Frame::data(Bytes::from_static(b"chunk-one"))))
            .await
            .unwrap();

        let resp = tokio::time::timeout(Duration::from_secs(5), resp_fut)
            .await
            .expect("streaming response headers timed out")
            .unwrap();
        assert_eq!(resp.status(), StatusCode::OK);
        let mut resp_body = resp.into_body();
        let first = tokio::time::timeout(Duration::from_secs(5), resp_body.frame())
            .await
            .expect("streaming chunk 1 timed out (relay buffered request!)")
            .unwrap()
            .unwrap();
        assert_eq!(first.into_data().unwrap(), Bytes::from_static(b"echo:chunk-one"));

        // Now send chunk 2 and close the request body.
        req_tx
            .send(Ok(Frame::data(Bytes::from_static(b"chunk-two"))))
            .await
            .unwrap();
        drop(req_tx);

        let second = tokio::time::timeout(Duration::from_secs(5), resp_body.frame())
            .await
            .expect("streaming chunk 2 timed out")
            .unwrap()
            .unwrap();
        assert_eq!(second.into_data().unwrap(), Bytes::from_static(b"echo:chunk-two"));
    }

    // 3. Unapproved bearer secret is refused on `/relay` WebSocket directly (even bypassing `/v1/relay`).
    {
        let relay_url: iroh::RelayUrl = format!("http://{}", relay.listen).parse().unwrap();
        let relay_cfg =
            iroh_relay::RelayConfig::new(relay_url, None).with_auth_token("unapproved-secret");
        let ep = iroh::Endpoint::builder(iroh::endpoint::presets::Minimal)
            .portmapper_config(iroh::endpoint::PortmapperConfig::Disabled)
            .relay_mode(iroh::RelayMode::Custom(iroh_relay::RelayMap::from(relay_cfg)))
            .bind()
            .await
            .unwrap();
        let mut status = ep.home_relay_status().stream();
        let denied = tokio::time::timeout(Duration::from_secs(5), async {
            while let Some(relays) = status.next().await {
                if let Some(reason) = relays.iter().find_map(|r| r.auth_denied_reason()) {
                    return Some(reason.to_string());
                }
            }
            None
        })
        .await
        .expect("timed out waiting for relay auth denial");
        assert!(denied.is_some(), "expected relay to refuse unapproved bearer");
        ep.close().await;
    }

    // 4. Genuine QAD probe over UDP: verify `relay`'s UDP QAD server answers observed
    //    external address when verified against `relay-cert.pem`, and fails with a wrong root.
    {
        use rustls::pki_types::{CertificateDer, pem::PemObject};
        #[allow(deprecated)]
        let provider = Arc::new(rustls::crypto::ring::default_provider());
        let good_cert = CertificateDer::from_pem_slice(cert_pem_1.as_bytes()).unwrap();
        let good_tls = iroh_relay::tls::CaTlsConfig::custom_roots([good_cert])
            .client_config(provider.clone())
            .unwrap();

        let qad_addr: SocketAddr = format!("127.0.0.1:{udp_port}").parse().unwrap();
        let noq_ep = noq::Endpoint::client("127.0.0.1:0".parse().unwrap()).unwrap();
        let expected_client = noq_ep.local_addr().unwrap();
        let qad_client = iroh_relay::quic::QuicClient::new(noq_ep.clone(), good_tls);
        let qconn = tokio::time::timeout(
            Duration::from_secs(5),
            qad_client.create_conn(qad_addr, "127.0.0.1"),
        )
        .await
        .expect("QAD probe timed out")
        .expect("QAD probe with relay-cert.pem must succeed");
        let observed = tokio::time::timeout(
            Duration::from_secs(5),
            qconn.observed_external_addr().next(),
        )
        .await
        .expect("observed_external_addr timed out")
        .expect("expected observed external address from QAD");
        assert_eq!(observed.port(), expected_client.port());
        qconn.close(1u32.into(), b"done");

        // Negative control: a different self-signed cert must be rejected by QAD TLS.
        let wrong_cert = rcgen::generate_simple_self_signed(vec!["127.0.0.1".into()])
            .unwrap()
            .cert
            .der()
            .clone();
        let bad_tls = iroh_relay::tls::CaTlsConfig::custom_roots([wrong_cert])
            .client_config(provider)
            .unwrap();
        let bad_client = iroh_relay::quic::QuicClient::new(noq_ep.clone(), bad_tls);
        let bad_res = tokio::time::timeout(
            Duration::from_secs(5),
            bad_client.create_conn(qad_addr, "127.0.0.1"),
        )
        .await
        .expect("bad QAD probe timed out");
        assert!(bad_res.is_err(), "QAD with wrong cert must fail TLS verification");
        noq_ep.wait_idle().await;
    }

    // 5. End-to-end tunnel using the relay's QAD UDP port + cert from /v1/relay, plus
    //    direct loopback path reporting and early HTTP 413 error preservation.
    {
        let team_key = tmp.path().join("team.key");
        let team_pub = run_kiln_net_key(&team_key);
        let worker_home = tmp.path().join("worker");
        let worker_net = init_machine_home(&worker_home, "qad-worker");
        let worker_pass = make_pass(&team_key, "worker", "box", &worker_net);
        let client_home = tmp.path().join("client");
        let client_net = init_machine_home(&client_home, "qad-client");
        let client_pass = make_pass(&team_key, "client", "laptop", &client_net);
        {
            let mut s = server_state.lock().unwrap();
            s.udp_port = udp_port;
            s.cert = cert_pem_1.clone();
            s.machines.insert("qad-worker".into(), worker_pass.clone());
            s.machines.insert("qad-client".into(), client_pass.clone());
        }
        let target_addr = start_target_worker(Arc::new(TargetStats::default())).await;
        let relay_url = format!("http://{}", relay.listen);
        let _serve =
            spawn_serve(&relay_url, &team_pub, &worker_home, "box", target_addr, false).await;
        let mut conn = spawn_connect(&relay_url, &team_pub, &client_home, "laptop", false);
        conn.send_worker("box", &worker_net, &worker_pass);
        let url = conn.next_for("box").await["url"].as_str().unwrap().to_string();
        let (st, body) = http_post_bytes(&format!("{url}/echo"), b"qad-ok".to_vec()).await;
        assert_eq!(st, StatusCode::OK);
        assert_eq!(body, b"qad-ok");

        // On loopback with UDP enabled, path should reach "direct".
        let mut saw_direct = false;
        let direct_res = tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                let p = conn.next_path_for("box").await;
                if p == "direct" {
                    saw_direct = true;
                    break;
                }
            }
        })
        .await;
        assert!(direct_res.is_ok() && saw_direct, "expected loopback tunnel to report path=direct");

        // Early HTTP 413 response during a large upload must not be truncated by forward_quic_and_tcp.
        let big = vec![b'x'; 2 * 1024 * 1024];
        let (st, body) = http_post_bytes(&format!("{url}/reject-early"), big).await;
        assert_eq!(st, StatusCode::PAYLOAD_TOO_LARGE);
        assert_eq!(body, b"too large");
    }

    // 6. Restarting relay with the same `--folder` reuses the existing certificate.
    drop(relay);
    let relay2 = spawn_relay(
        "127.0.0.1:0".parse().unwrap(),
        &server_url,
        Some(0),
        Some(&relay_folder),
    );
    let cert_pem_2 = std::fs::read_to_string(&cert_path).unwrap();
    assert_eq!(
        cert_pem_1, cert_pem_2,
        "QAD certificate must be created once and reused"
    );
    drop(relay2);
}

#[tokio::test]
async fn test_c6_pass_and_key_enforcement() {
    let tmp = TempDir::new("c6");
    let team_key = tmp.path().join("team.key");
    let team_pub = run_kiln_net_key(&team_key);
    let other_team_key = tmp.path().join("other-team.key");
    let _other_team_pub = run_kiln_net_key(&other_team_key);

    let worker_home = tmp.path().join("worker");
    let worker_net = init_machine_home(&worker_home, "worker-bearer-1");
    let worker_pass = make_pass(&team_key, "worker", "box", &worker_net);

    let client_home = tmp.path().join("client");
    let client_net = init_machine_home(&client_home, "client-bearer-1");
    let client_pass = make_pass(&team_key, "client", "laptop", &client_net);

    // Extra keypair for "genuine pass but wrong network key" cases.
    let rogue_client_home = tmp.path().join("rogue-client");
    let rogue_client_net = init_machine_home(&rogue_client_home, "rogue-client-bearer");

    // Genuine second worker (`rogue`) that must never receive traffic addressed to `box`.
    let rogue_worker_home = tmp.path().join("rogue-worker");
    let rogue_worker_net = init_machine_home(&rogue_worker_home, "rogue-worker-bearer");
    let rogue_worker_pass = make_pass(&team_key, "worker", "rogue", &rogue_worker_net);

    let server_state = Arc::new(Mutex::new(ServerState::default()));
    {
        let mut s = server_state.lock().unwrap();
        s.machines.insert("worker-bearer-1".into(), worker_pass.clone());
        s.machines.insert("client-bearer-1".into(), client_pass.clone());
        // Genuine pass for `client_net`, handed to a peer holding `rogue_client_net`!
        s.machines.insert("rogue-client-bearer".into(), client_pass.clone());
        s.machines.insert("rogue-worker-bearer".into(), rogue_worker_pass);
    }
    let server_addr = start_standin_server(server_state.clone()).await;
    let relay = spawn_relay(
        "127.0.0.1:0".parse().unwrap(),
        &format!("http://{server_addr}"),
        None,
        None,
    );
    let relay_url = format!("http://{}", relay.listen);

    let target_stats = Arc::new(TargetStats::default());
    let target_addr = start_target_worker(target_stats.clone()).await;

    // `serve` itself refuses startup if its own pass does not match `--name` or `--team`.
    let bad_serve_err = run_serve_expect_error(&relay_url, &team_pub, &worker_home, "wrong-name", target_addr).await;
    assert!(
        bad_serve_err.contains("the pass does not match this team"),
        "expected serve startup refusal for wrong name, got: {bad_serve_err}"
    );

    let _serve = spawn_serve(&relay_url, &team_pub, &worker_home, "box", target_addr, false).await;

    // --- Part A: Worker pass refusal cases (checked by `connect`) ---
    let mut conn = spawn_connect(&relay_url, &team_pub, &client_home, "laptop", false);
    let worker_cases = [
        ("worker-no-pass", "".to_string()),
        (
            "worker-other-team",
            make_pass(&other_team_key, "worker", "box", &worker_net),
        ),
        (
            "worker-role-client",
            make_pass(&team_key, "client", "box", &worker_net),
        ),
        (
            "worker-other-name",
            make_pass(&team_key, "worker", "den", &worker_net),
        ),
    ];
    for (label, bad_pass) in &worker_cases {
        conn.send_worker("box", &worker_net, bad_pass);
        let resp = conn.next_for("box").await;
        assert!(
            resp.get("url").is_none(),
            "C6 FAIL ({label}): expected refusal, got {resp}"
        );
        assert_eq!(
            resp["error"].as_str(),
            Some("the pass does not match this team"),
            "C6 FAIL ({label}): unexpected error {resp}"
        );
        assert_eq!(
            target_stats.connections.load(Ordering::SeqCst),
            0,
            "C6 FAIL ({label}): bytes reached worker target"
        );
        eprintln!("C6 ok {label}: refused with {}", resp["error"]);
    }

    // Worker with genuine pass for `worker_net`, but presented with `rogue_client_net`.
    conn.send_worker("box", &rogue_client_net, &worker_pass);
    let resp = conn.next_for("box").await;
    assert!(
        resp.get("url").is_none(),
        "C6 FAIL (worker-wrong-net-key): {resp}"
    );
    assert_eq!(
        resp["error"].as_str(),
        Some("the pass does not match this team")
    );
    assert_eq!(target_stats.connections.load(Ordering::SeqCst), 0);
    eprintln!("C6 ok worker-wrong-net-key: refused with {}", resp["error"]);

    // Rogue worker running `serve` with `rogue_worker_net` cannot receive traffic intended for
    // an offline worker key with a genuine pass (iroh TLS checks the remote holds that exact key).
    let rogue_target_stats = Arc::new(TargetStats::default());
    let rogue_target_addr = start_target_worker(rogue_target_stats.clone()).await;
    let _rogue_serve = spawn_serve(
        &relay_url,
        &team_pub,
        &rogue_worker_home,
        "rogue",
        rogue_target_addr,
        false,
    )
    .await;
    let unattached_worker_net = iroh::SecretKey::generate().public().to_string();
    let unattached_worker_pass = make_pass(&team_key, "worker", "box", &unattached_worker_net);
    conn.send_worker("box", &unattached_worker_net, &unattached_worker_pass);
    let resp = conn.next_for("box").await;
    assert!(
        resp.get("url").is_none(),
        "C6 FAIL (rogue-worker-cannot-impersonate): {resp}"
    );
    assert_eq!(
        resp["error"].as_str(),
        Some("no worker with this key connected")
    );
    assert_eq!(rogue_target_stats.connections.load(Ordering::SeqCst), 0);
    eprintln!(
        "C6 ok worker-genuine-pass-wrong-key (impersonator): refused with {}",
        resp["error"]
    );
    drop(conn);

    // --- Part B: Client pass refusal cases (checked by `serve`) ---
    let client_cases = [
        ("client-no-pass", "".to_string()),
        (
            "client-other-team",
            make_pass(&other_team_key, "client", "laptop", &client_net),
        ),
        (
            "client-role-worker",
            make_pass(&team_key, "worker", "laptop", &client_net),
        ),
        (
            "client-other-name",
            make_pass(&team_key, "client", "other-laptop", &client_net),
        ),
    ];
    for (label, bad_pass) in &client_cases {
        // Clear any relay.json kept from Part A so this client only holds the bad pass.
        let _ = std::fs::remove_file(client_home.join("relay.json"));
        server_state
            .lock()
            .unwrap()
            .machines
            .insert("client-bearer-1".into(), bad_pass.clone());
        let mut c = spawn_connect(&relay_url, &team_pub, &client_home, "laptop", false);
        c.send_worker("box", &worker_net, &worker_pass);
        let resp = c.next_for("box").await;
        assert!(
            resp.get("url").is_none(),
            "C6 FAIL ({label}): expected refusal, got {resp}"
        );
        assert_eq!(
            resp["error"].as_str(),
            Some("the pass does not match this team"),
            "C6 FAIL ({label}): unexpected error {resp}"
        );
        assert_eq!(
            target_stats.connections.load(Ordering::SeqCst),
            0,
            "C6 FAIL ({label}): connection reached worker target"
        );
        assert_eq!(
            target_stats.bytes_in.load(Ordering::SeqCst),
            0,
            "C6 FAIL ({label}): bytes reached worker target"
        );
        eprintln!("C6 ok {label}: refused with {}", resp["error"]);
    }

    // --- Part C: Peer holding a genuine client pass but NOT the network key it names ---
    // C1: real `kiln-net connect` using `rogue_client_home` (net.key = rogue_client_net) with `client_pass`.
    {
        let mut c = spawn_connect(&relay_url, &team_pub, &rogue_client_home, "laptop", false);
        c.send_worker("box", &worker_net, &worker_pass);
        let resp = c.next_for("box").await;
        assert!(resp.get("url").is_none(), "C6 FAIL (rogue-connect): {resp}");
        assert_eq!(
            resp["error"].as_str(),
            Some("the pass does not match this team")
        );
        assert_eq!(target_stats.connections.load(Ordering::SeqCst), 0);
        eprintln!(
            "C6 ok client-genuine-pass-wrong-key (helper): refused with {}",
            resp["error"]
        );
    }

    // C2: raw rogue peer claiming `net = client_net` + genuine `client_pass`, but signing proof with `rogue_sk`.
    {
        let rogue_sk = iroh::SecretKey::generate();
        let ep_sk = iroh::SecretKey::generate();
        let parsed_relay: iroh::RelayUrl = relay_url.parse().unwrap();
        let relay_cfg = iroh_relay::RelayConfig::new(parsed_relay.clone(), None)
            .with_auth_token("rogue-client-bearer");
        let ep = iroh::Endpoint::builder(iroh::endpoint::presets::Minimal)
            .secret_key(ep_sk)
            .portmapper_config(iroh::endpoint::PortmapperConfig::Disabled)
            .relay_mode(iroh::RelayMode::Custom(iroh_relay::RelayMap::from(relay_cfg)))
            .bind()
            .await
            .unwrap();
        ep.online().await;

        let worker_pk: iroh::PublicKey = worker_net.parse().unwrap();
        let addr =
            iroh::EndpointAddr::from_parts(worker_pk, [iroh::TransportAddr::Relay(parsed_relay)]);
        let qconn = ep.connect(addr, b"kiln-tunnel/1").await.unwrap();
        let (mut send, mut recv) = qconn.open_bi().await.unwrap();
        let fake_binding = format!("kiln tunnel 1\n{}\n{}\n", ep.id(), worker_pk);
        let fake_proof =
            data_encoding::HEXLOWER.encode(&rogue_sk.sign(fake_binding.as_bytes()).to_bytes());
        let msg = serde_json::json!({
            "name": "laptop",
            "net": client_net,
            "pass": client_pass,
            "proof": fake_proof,
        })
        .to_string()
            + "\n";
        send.write_all(msg.as_bytes()).await.unwrap();
        send.finish().unwrap();
        let reply = recv.read_to_end(4096).await.unwrap();
        let v: Value = serde_json::from_slice(&reply).unwrap();
        assert_eq!(v["ok"], Value::Bool(false), "C6 FAIL (forged proof): {v}");
        assert_eq!(
            v["error"].as_str(),
            Some("the pass does not match this team"),
            "C6 FAIL (forged proof error): {v}"
        );

        // Even if the rogue peer attempts to open a data stream, zero bytes reach target.
        if let Ok((mut s2, _)) = qconn.open_bi().await {
            let _ = s2.write_all(b"GET /ping HTTP/1.1\r\nHost: x\r\n\r\n").await;
            let _ = s2.finish();
        }
        qconn.closed().await;
        assert_eq!(target_stats.connections.load(Ordering::SeqCst), 0);
        assert_eq!(target_stats.bytes_in.load(Ordering::SeqCst), 0);
        ep.close().await;
        eprintln!(
            "C6 ok client-genuine-pass-wrong-key (forged binding): refused with {}",
            v["error"]
        );
    }

    // --- Positive control: restore valid client pass and verify transfer succeeds ---
    server_state
        .lock()
        .unwrap()
        .machines
        .insert("client-bearer-1".into(), client_pass.clone());
    let mut good = spawn_connect(&relay_url, &team_pub, &client_home, "laptop", false);
    good.send_worker("box", &worker_net, &worker_pass);
    let resp = good.next_for("box").await;
    let local_url = resp["url"].as_str().expect("expected valid local url");
    let (st, body) = http_post_bytes(&format!("{local_url}/echo"), b"hello-c6".to_vec()).await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(body, b"hello-c6");
    assert_eq!(target_stats.connections.load(Ordering::SeqCst), 1);
    eprintln!("C6 ok positive control: valid passes and keys transferred hello-c6");
}

#[tokio::test]
async fn test_c7_relay_capture_encrypted_with_cleartext_control() {
    let tmp = TempDir::new("c7");
    let team_key = tmp.path().join("team.key");
    let team_pub = run_kiln_net_key(&team_key);

    let worker_home = tmp.path().join("worker");
    let worker_net = init_machine_home(&worker_home, "worker-c7");
    let worker_pass = make_pass(&team_key, "worker", "box", &worker_net);

    let client_home = tmp.path().join("client");
    let client_net = init_machine_home(&client_home, "client-c7");
    let client_pass = make_pass(&team_key, "client", "laptop", &client_net);

    let server_state = Arc::new(Mutex::new(ServerState::default()));
    {
        let mut s = server_state.lock().unwrap();
        s.machines.insert("worker-c7".into(), worker_pass.clone());
        s.machines.insert("client-c7".into(), client_pass.clone());
    }
    let server_addr = start_standin_server(server_state).await;
    let relay = spawn_relay(
        "127.0.0.1:0".parse().unwrap(),
        &format!("http://{server_addr}"),
        None,
        None,
    );

    // Interpose a full TCP byte capture in front of the relay so EVERY byte entering
    // and leaving the relay process is recorded.
    let (tap_addr, captured) = start_tcp_tap(relay.listen).await;
    let tapped_relay_url = format!("http://{tap_addr}");

    let target_stats = Arc::new(TargetStats::default());
    let target_addr = start_target_worker(target_stats).await;

    // Force relay-only so loopback UDP cannot bypass the relay during C7.
    let _serve =
        spawn_serve(&tapped_relay_url, &team_pub, &worker_home, "box", target_addr, true).await;
    let mut conn = spawn_connect(&tapped_relay_url, &team_pub, &client_home, "laptop", true);
    conn.send_worker("box", &worker_net, &worker_pass);
    let resp = conn.next_for("box").await;
    let local_url = resp["url"].as_str().expect("expected local url");
    let path_kind = conn.next_path_for("box").await;
    assert_eq!(path_kind, "relayed", "C7 transfer must traverse the relay");

    let secret = b"KILN-C7-SECRET-CONTENT-8f4c2a19e6b3d075";
    let mut payload = Vec::with_capacity(1024 * 1024);
    while payload.len() < 1024 * 1024 {
        payload.extend_from_slice(secret);
    }

    let bytes_before = captured.lock().unwrap().len();
    let (st, echoed) = http_post_bytes(&format!("{local_url}/echo"), payload.clone()).await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(echoed, payload);
    let bytes_after_tunnel = captured.lock().unwrap().len();
    let tunnel_wire_bytes = bytes_after_tunnel - bytes_before;
    assert!(
        tunnel_wire_bytes >= payload.len() * 2,
        "expected relayed capture to carry full upload + download (>= {} bytes), saw {tunnel_wire_bytes}",
        payload.len() * 2
    );

    {
        let cap = captured.lock().unwrap();
        assert!(
            !contains_subslice(&cap, secret),
            "C7 FAIL: secret content appeared in relay capture!"
        );
    }
    eprintln!(
        "C7 ok encrypted transfer: captured {tunnel_wire_bytes} wire bytes at relay, 0 matches for secret marker"
    );

    // Clear-text control through the EXACT same capture tap -> relay -> stand-in server.
    let (st, clear_resp) =
        http_post_bytes(&format!("{tapped_relay_url}/cleartext"), secret.to_vec()).await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(clear_resp, secret);
    {
        let cap = captured.lock().unwrap();
        assert!(
            contains_subslice(&cap, secret),
            "C7 CONTROL FAIL: clear-text marker was not found in relay capture (capture is broken!)"
        );
    }
    eprintln!("C7 ok cleartext control: capture found secret marker when sent in the clear");
}

#[tokio::test]
async fn test_f7_two_concurrent_connects_same_network_key() {
    let tmp = TempDir::new("f7");
    let team_key = tmp.path().join("team.key");
    let team_pub = run_kiln_net_key(&team_key);

    let worker_home = tmp.path().join("worker");
    let worker_net = init_machine_home(&worker_home, "worker-f7");
    let worker_pass = make_pass(&team_key, "worker", "box", &worker_net);

    let client_home = tmp.path().join("client");
    let client_net = init_machine_home(&client_home, "client-f7");
    let client_pass = make_pass(&team_key, "client", "laptop", &client_net);

    let server_state = Arc::new(Mutex::new(ServerState::default()));
    {
        let mut s = server_state.lock().unwrap();
        s.machines.insert("worker-f7".into(), worker_pass.clone());
        s.machines.insert("client-f7".into(), client_pass.clone());
    }
    let server_addr = start_standin_server(server_state).await;
    let relay = spawn_relay(
        "127.0.0.1:0".parse().unwrap(),
        &format!("http://{server_addr}"),
        None,
        None,
    );
    let relay_url = format!("http://{}", relay.listen);
    let target_addr = start_target_worker(Arc::new(TargetStats::default())).await;
    // Relay-only specifically exercises F7 (iroh-relay allows only one active connection per endpoint key).
    let _serve = spawn_serve(&relay_url, &team_pub, &worker_home, "box", target_addr, true).await;

    let mut c1 = spawn_connect(&relay_url, &team_pub, &client_home, "laptop", true);
    let mut c2 = spawn_connect(&relay_url, &team_pub, &client_home, "laptop", true);
    c1.send_worker("box", &worker_net, &worker_pass);
    c2.send_worker("box", &worker_net, &worker_pass);

    let url1 = c1.next_for("box").await["url"].as_str().unwrap().to_string();
    let url2 = c2.next_for("box").await["url"].as_str().unwrap().to_string();

    let p1 = vec![0x11u8; 2 * 1024 * 1024];
    let p2 = vec![0x22u8; 2 * 1024 * 1024];

    let u1 = format!("{url1}/echo");
    let u2 = format!("{url2}/echo");
    let ((s1, r1), (s2, r2)) = tokio::join!(
        http_post_bytes(&u1, p1.clone()),
        http_post_bytes(&u2, p2.clone()),
    );
    assert_eq!(s1, StatusCode::OK);
    assert_eq!(s2, StatusCode::OK);
    assert_eq!(r1, p1);
    assert_eq!(r2, p2);
}

#[tokio::test]
async fn test_relay_restart_serve_reconnects() {
    let tmp = TempDir::new("restart");
    let team_key = tmp.path().join("team.key");
    let team_pub = run_kiln_net_key(&team_key);

    let worker_home = tmp.path().join("worker");
    let worker_net = init_machine_home(&worker_home, "worker-r");
    let worker_pass = make_pass(&team_key, "worker", "box", &worker_net);

    let client_home = tmp.path().join("client");
    let client_net = init_machine_home(&client_home, "client-r");
    let client_pass = make_pass(&team_key, "client", "laptop", &client_net);

    let server_state = Arc::new(Mutex::new(ServerState::default()));
    {
        let mut s = server_state.lock().unwrap();
        s.machines.insert("worker-r".into(), worker_pass.clone());
        s.machines.insert("client-r".into(), client_pass.clone());
    }
    let server_addr = start_standin_server(server_state).await;
    let server_url = format!("http://{server_addr}");

    let relay1 = spawn_relay("127.0.0.1:0".parse().unwrap(), &server_url, None, None);
    let fixed_relay_addr = relay1.listen;
    let relay_url = format!("http://{fixed_relay_addr}");

    let target_addr = start_target_worker(Arc::new(TargetStats::default())).await;
    let mut serve =
        spawn_serve(&relay_url, &team_pub, &worker_home, "box", target_addr, true).await;

    // Verify transfer before restart.
    {
        let mut c = spawn_connect(&relay_url, &team_pub, &client_home, "laptop", true);
        c.send_worker("box", &worker_net, &worker_pass);
        let url = c.next_for("box").await["url"].as_str().unwrap().to_string();
        let (st, body) = http_get_bytes(&format!("{url}/ping")).await;
        assert_eq!(st, StatusCode::OK);
        assert_eq!(body, b"pong");
    }

    // Stop the relay and wait for `serve` to report disconnect.
    drop(relay1);
    let disc = tokio::time::timeout(Duration::from_secs(15), async {
        while let Some(v) = serve.lines_rx.recv().await {
            if v["relay"].as_str() == Some("disconnected") {
                return true;
            }
        }
        false
    })
    .await
    .expect("timed out waiting for serve disconnect line");
    assert!(disc, "serve did not emit disconnected");

    // Start a fresh relay on the exact same address and wait for `serve` to reconnect by itself.
    let _relay2 = spawn_relay(fixed_relay_addr, &server_url, None, None);
    let reconn = tokio::time::timeout(Duration::from_secs(15), async {
        while let Some(v) = serve.lines_rx.recv().await {
            if v["relay"].as_str() == Some("connected") {
                return true;
            }
        }
        false
    })
    .await
    .expect("timed out waiting for serve reconnect line");
    assert!(reconn, "serve did not reconnect after relay restart");

    // Verify a new client connects through the restarted relay.
    let mut c2 = spawn_connect(&relay_url, &team_pub, &client_home, "laptop", true);
    c2.send_worker("box", &worker_net, &worker_pass);
    let url = c2.next_for("box").await["url"].as_str().unwrap().to_string();
    let (st, body) = http_get_bytes(&format!("{url}/ping")).await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(body, b"pong");
}

#[tokio::test]
async fn test_multi_worker_errors_and_lifecycle() {
    let tmp = TempDir::new("multi");
    let team_key = tmp.path().join("team.key");
    let team_pub = run_kiln_net_key(&team_key);

    let box_home = tmp.path().join("box");
    let box_net = init_machine_home(&box_home, "box-bearer");
    let box_pass = make_pass(&team_key, "worker", "box", &box_net);

    let den_home = tmp.path().join("den");
    let den_net = init_machine_home(&den_home, "den-bearer");
    let den_pass = make_pass(&team_key, "worker", "den", &den_net);

    let ghost_net = iroh::SecretKey::generate().public().to_string();
    let ghost_pass = make_pass(&team_key, "worker", "ghost", &ghost_net);

    let client_home = tmp.path().join("client");
    let client_net = init_machine_home(&client_home, "client-bearer");
    let client_pass = make_pass(&team_key, "client", "laptop", &client_net);

    let bad_home = tmp.path().join("bad-machine");
    let _bad_net = init_machine_home(&bad_home, "unapproved-bearer");

    let server_state = Arc::new(Mutex::new(ServerState::default()));
    {
        let mut s = server_state.lock().unwrap();
        s.machines.insert("box-bearer".into(), box_pass.clone());
        s.machines.insert("den-bearer".into(), den_pass.clone());
        s.machines.insert("client-bearer".into(), client_pass.clone());
    }
    let server_addr = start_standin_server(server_state).await;
    let mut relay = spawn_relay(
        "127.0.0.1:0".parse().unwrap(),
        &format!("http://{server_addr}"),
        None,
        None,
    );
    let relay_addr = relay.listen;
    let relay_url = format!("http://{relay_addr}");

    let box_target = start_target_worker(Arc::new(TargetStats::default())).await;
    let den_target = start_target_worker(Arc::new(TargetStats::default())).await;
    let mut serve_box =
        spawn_serve(&relay_url, &team_pub, &box_home, "box", box_target, false).await;
    let mut serve_den =
        spawn_serve(&relay_url, &team_pub, &den_home, "den", den_target, false).await;

    // 1. One `connect` process talks to `box`, fails cleanly on offline `ghost`, then moves to `den`.
    let mut conn = spawn_connect(&relay_url, &team_pub, &client_home, "laptop", false);
    conn.send_worker("box", &box_net, &box_pass);
    let box_url = conn.next_for("box").await["url"].as_str().unwrap().to_string();
    let (st, body) = http_post_bytes(&format!("{box_url}/echo"), b"on-box".to_vec()).await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(body, b"on-box");

    conn.send_worker("ghost", &ghost_net, &ghost_pass);
    let ghost_resp = conn.next_for("ghost").await;
    assert_eq!(
        ghost_resp["error"].as_str(),
        Some("no worker with this key connected")
    );

    conn.send_worker("den", &den_net, &den_pass);
    let den_url = conn.next_for("den").await["url"].as_str().unwrap().to_string();
    let (st, body) = http_post_bytes(&format!("{den_url}/echo"), b"on-den".to_vec()).await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(body, b"on-den");

    // 2. Unapproved machine gets "refused by the relay" on both `connect` and `serve`.
    {
        let mut bad = spawn_connect(&relay_url, &team_pub, &bad_home, "bad", false);
        bad.send_worker("box", &box_net, &box_pass);
        let resp = bad.next_for("box").await;
        assert_eq!(resp["error"].as_str(), Some("refused by the relay"));

        let err = run_serve_expect_error(&relay_url, &team_pub, &bad_home, "bad", box_target).await;
        assert!(
            err.contains("refused by the relay"),
            "expected serve refused error, got: {err}"
        );
    }

    // 3. Dead relay address gets "no answer from the relay" on both `connect` and `serve`.
    {
        let dead_addr = free_tcp_addr();
        let dead_url = format!("http://{dead_addr}");
        let mut dead = spawn_connect(&dead_url, &team_pub, &client_home, "laptop", false);
        dead.send_worker("box", &box_net, &box_pass);
        let resp = dead.next_for("box").await;
        assert_eq!(resp["error"].as_str(), Some("no answer from the relay"));

        let err = run_serve_expect_error(&dead_url, &team_pub, &box_home, "box", box_target).await;
        assert!(
            err.contains("no answer from the relay"),
            "expected serve unreachable error, got: {err}"
        );
    }

    // 4. Closing stdin terminates `connect` and `serve_box` cleanly with exit status 0.
    drop(conn.stdin.take());
    drop(serve_box.stdin.take());
    for (label, mut guard) in [("connect", conn.child), ("serve_box", serve_box.child)] {
        let status = tokio::time::timeout(
            Duration::from_secs(5),
            tokio::task::spawn_blocking(move || guard.0.wait()),
        )
        .await
        .expect("stdin EOF exit timed out")
        .unwrap()
        .unwrap();
        assert!(
            status.success(),
            "{label} did not exit cleanly on stdin EOF: {status}"
        );
    }

    // 5. SIGTERM while stdin is STILL OPEN must terminate `serve` and `connect` promptly
    //    (proving stdin reads run outside Tokio's blocking pool).
    #[cfg(unix)]
    {
        let mut conn_sig = spawn_connect(&relay_url, &team_pub, &client_home, "laptop", false);
        conn_sig.send_worker("den", &den_net, &den_pass);
        let _ = conn_sig.next_for("den").await;

        let serve_pid = serve_den.child.id();
        let conn_pid = conn_sig.child.id();
        // Keep both stdins open while sending SIGTERM.
        let _keep_serve_stdin = serve_den.stdin.take();
        let _keep_conn_stdin = conn_sig.stdin.take();

        for pid in [serve_pid, conn_pid] {
            let st = Command::new("kill")
                .args(["-TERM", &pid.to_string()])
                .status()
                .unwrap();
            assert!(st.success());
        }

        for (label, mut guard) in [("serve_den", serve_den.child), ("conn_sig", conn_sig.child)] {
            let status = tokio::time::timeout(
                Duration::from_secs(5),
                tokio::task::spawn_blocking(move || guard.0.wait()),
            )
            .await
            .unwrap_or_else(|_| panic!("{label} hung on SIGTERM with open stdin"))
            .unwrap()
            .unwrap();
            assert!(status.success(), "{label} SIGTERM exit status: {status}");
        }
    }

    // 6. Closing `relay`'s stdin terminates `relay` cleanly and releases its listen port.
    drop(relay.stdin.take());
    let mut relay_guard = relay.child;
    let status = tokio::time::timeout(
        Duration::from_secs(5),
        tokio::task::spawn_blocking(move || relay_guard.0.wait()),
    )
    .await
    .expect("relay did not exit on stdin EOF")
    .unwrap()
    .unwrap();
    assert!(status.success(), "relay stdin EOF exit status: {status}");
    // Port must be immediately re-bindable after relay exits.
    let rebind = StdTcpListener::bind(relay_addr);
    assert!(rebind.is_ok(), "relay listen port {relay_addr} was not released");
}

async fn start_tls_proxy(
    target: SocketAddr,
    cert_chain: Vec<rustls::pki_types::CertificateDer<'static>>,
    key: rustls::pki_types::PrivateKeyDer<'static>,
) -> SocketAddr {
    #[allow(deprecated)]
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let server_cfg = rustls::ServerConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .unwrap()
        .with_no_client_auth()
        .with_single_cert(cert_chain, key)
        .unwrap();
    let acceptor = tokio_rustls::TlsAcceptor::from(Arc::new(server_cfg));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move {
        loop {
            let Ok((tcp, _)) = listener.accept().await else {
                break;
            };
            let _ = tcp.set_nodelay(true);
            let acceptor = acceptor.clone();
            tokio::spawn(async move {
                let Ok(mut tls) = acceptor.accept(tcp).await else {
                    return;
                };
                let Ok(mut up) = TcpStream::connect(target).await else {
                    return;
                };
                let _ = up.set_nodelay(true);
                let _ = tokio::io::copy_bidirectional(&mut tls, &mut up).await;
            });
        }
    });
    addr
}

#[tokio::test]
async fn test_https_relay_with_private_ca() {
    let tmp = TempDir::new("private-ca");

    // Generate a private CA and sign a server leaf certificate for 127.0.0.1 / localhost.
    let mut ca_params = rcgen::CertificateParams::new(vec![]).unwrap();
    ca_params.is_ca = rcgen::IsCa::Ca(rcgen::BasicConstraints::Unconstrained);
    let ca_key = rcgen::KeyPair::generate().unwrap();
    let ca_cert = ca_params.self_signed(&ca_key).unwrap();
    let ca_pem_path = tmp.path().join("private-ca.pem");
    std::fs::write(&ca_pem_path, ca_cert.pem()).unwrap();
    let ca_issuer = rcgen::Issuer::new(ca_params, ca_key);

    let leaf_params =
        rcgen::CertificateParams::new(vec!["127.0.0.1".into(), "localhost".into()]).unwrap();
    let leaf_key = rcgen::KeyPair::generate().unwrap();
    let leaf_cert = leaf_params.signed_by(&leaf_key, &ca_issuer).unwrap();

    let team_key = tmp.path().join("team.key");
    let team_pub = run_kiln_net_key(&team_key);

    let worker_home = tmp.path().join("worker");
    let worker_net = init_machine_home(&worker_home, "ca-worker");
    let worker_pass = make_pass(&team_key, "worker", "box", &worker_net);

    let client_home = tmp.path().join("client");
    let client_net = init_machine_home(&client_home, "ca-client");
    let client_pass = make_pass(&team_key, "client", "laptop", &client_net);

    let server_state = Arc::new(Mutex::new(ServerState::default()));
    {
        let mut s = server_state.lock().unwrap();
        s.machines.insert("ca-worker".into(), worker_pass.clone());
        s.machines.insert("ca-client".into(), client_pass.clone());
    }
    let server_addr = start_standin_server(server_state).await;
    let _relay = spawn_relay(
        "127.0.0.1:0".parse().unwrap(),
        &format!("http://{server_addr}"),
        None,
        None,
    );

    let tls_addr = start_tls_proxy(
        _relay.listen,
        vec![leaf_cert.der().clone()],
        rustls::pki_types::PrivateKeyDer::Pkcs8(
            rustls::pki_types::PrivatePkcs8KeyDer::from(leaf_key.serialize_der()),
        ),
    )
    .await;
    let https_relay_url = format!("https://{tls_addr}");
    let target_addr = start_target_worker(Arc::new(TargetStats::default())).await;

    // 1. Without the private CA trusted, both `serve` and `connect` must fail TLS verification.
    let serve_err =
        run_serve_expect_error(&https_relay_url, &team_pub, &worker_home, "box", target_addr).await;
    assert!(
        serve_err.contains("no answer from the relay"),
        "expected untrusted private CA to fail serve, got: {serve_err}"
    );
    let mut bad_conn = spawn_connect(&https_relay_url, &team_pub, &client_home, "laptop", true);
    bad_conn.send_worker("box", &worker_net, &worker_pass);
    let bad_resp = bad_conn.next_for("box").await;
    assert_eq!(bad_resp["error"].as_str(), Some("no answer from the relay"));

    // 2. With `SSL_CERT_FILE` pointing at the private CA, BOTH the HTTP client (`GET /v1/relay`)
    //    AND iroh's `wss://.../relay` WebSocket trust the private CA and transfer end to end.
    let mut serve_cmd = Command::new(BIN);
    serve_cmd
        .args([
            "serve",
            "--relay",
            &https_relay_url,
            "--team",
            &team_pub,
            "--folder",
            worker_home.to_str().unwrap(),
            "--name",
            "box",
            "--target",
            &target_addr.to_string(),
        ])
        .env("SSL_CERT_FILE", &ca_pem_path)
        .env("KILN_NET_RELAY_ONLY", "1")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit());
    let mut serve_child = serve_cmd.spawn().unwrap();
    let _serve_stdin = serve_child.stdin.take();
    let mut serve_rx = spawn_json_lines_reader(serve_child.stdout.take().unwrap());
    let _serve_guard = ChildGuard(serve_child);
    let ready = tokio::time::timeout(Duration::from_secs(15), serve_rx.recv())
        .await
        .expect("HTTPS serve ready timeout")
        .expect("HTTPS serve exited before ready");
    assert_eq!(ready["ready"], Value::Bool(true));

    let mut conn_cmd = Command::new(BIN);
    conn_cmd
        .args([
            "connect",
            "--relay",
            &https_relay_url,
            "--team",
            &team_pub,
            "--folder",
            client_home.to_str().unwrap(),
            "--name",
            "laptop",
        ])
        .env("SSL_CERT_FILE", &ca_pem_path)
        .env("KILN_NET_RELAY_ONLY", "1")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit());
    let mut conn_child = conn_cmd.spawn().unwrap();
    let conn_stdin = conn_child.stdin.take();
    let conn_rx = spawn_json_lines_reader(conn_child.stdout.take().unwrap());
    let mut conn = RunningConnect {
        child: ChildGuard(conn_child),
        stdin: conn_stdin,
        lines_rx: conn_rx,
    };

    conn.send_worker("box", &worker_net, &worker_pass);
    let resp = conn.next_for("box").await;
    let local_url = resp["url"]
        .as_str()
        .unwrap_or_else(|| panic!("expected HTTPS tunnel url with private CA, got {resp}"));
    let (st, body) = http_post_bytes(&format!("{local_url}/echo"), b"private-ca-ok".to_vec()).await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(body, b"private-ca-ok");
}

#[cfg(target_os = "linux")]
fn read_proc_memory_kb(pid: u32) -> (Option<u64>, Option<u64>) {
    let Ok(text) = std::fs::read_to_string(format!("/proc/{pid}/status")) else {
        return (None, None);
    };
    let mut hwm = None;
    let mut rss = None;
    for line in text.lines() {
        if let Some(rest) = line.strip_prefix("VmHWM:") {
            hwm = rest.split_whitespace().next().and_then(|n| n.parse().ok());
        } else if let Some(rest) = line.strip_prefix("VmRSS:") {
            rss = rest.split_whitespace().next().and_then(|n| n.parse().ok());
        }
    }
    (hwm, rss)
}

#[tokio::test]
async fn test_f4_slow_receiver_while_others_transfer() {
    let tmp = TempDir::new("f4-slow");
    let team_key = tmp.path().join("team.key");
    let team_pub = run_kiln_net_key(&team_key);

    let worker_home = tmp.path().join("worker");
    let worker_net = init_machine_home(&worker_home, "worker-f4");
    let worker_pass = make_pass(&team_key, "worker", "box", &worker_net);

    let client_home = tmp.path().join("client");
    let client_net = init_machine_home(&client_home, "client-f4");
    let client_pass = make_pass(&team_key, "client", "laptop", &client_net);

    let server_state = Arc::new(Mutex::new(ServerState::default()));
    {
        let mut s = server_state.lock().unwrap();
        s.machines.insert("worker-f4".into(), worker_pass.clone());
        s.machines.insert("client-f4".into(), client_pass.clone());
    }
    let server_addr = start_standin_server(server_state).await;
    let relay = spawn_relay(
        "127.0.0.1:0".parse().unwrap(),
        &format!("http://{server_addr}"),
        None,
        None,
    );
    #[cfg(target_os = "linux")]
    let relay_pid = relay.child.id();
    let relay_url = format!("http://{}", relay.listen);

    let target_addr = start_target_worker(Arc::new(TargetStats::default())).await;
    let _serve = spawn_serve(&relay_url, &team_pub, &worker_home, "box", target_addr, true).await;

    // 48 MiB exceeds the 32 MB QUIC stream receive window, so pausing after the first
    // frame genuinely fills the receiver's QUIC window and exerts backpressure across
    // the relay while other clients transfer.
    let mut slow_conn = spawn_connect(&relay_url, &team_pub, &client_home, "laptop", true);
    slow_conn.send_worker("box", &worker_net, &worker_pass);
    let slow_url = slow_conn.next_for("box").await["url"]
        .as_str()
        .unwrap()
        .to_string();

    let slow_size: usize = 48 * 1024 * 1024;
    let uri: http::Uri = format!("{slow_url}/blob/{slow_size}").parse().unwrap();
    let stream = TcpStream::connect((uri.host().unwrap(), uri.port_u16().unwrap()))
        .await
        .unwrap();
    let (mut sender, conn_driver) =
        hyper::client::conn::http1::handshake(TokioIo::new(stream))
            .await
            .unwrap();
    tokio::spawn(async move {
        let _ = conn_driver.await;
    });
    let req = Request::builder()
        .method(Method::GET)
        .uri(uri.path())
        .header(
            "host",
            format!("{}:{}", uri.host().unwrap(), uri.port_u16().unwrap()),
        )
        .body(Full::new(Bytes::new()))
        .unwrap();
    let slow_resp = sender.send_request(req).await.unwrap();
    assert_eq!(slow_resp.status(), StatusCode::OK);
    let mut slow_body = slow_resp.into_body();
    let first_frame = slow_body
        .frame()
        .await
        .unwrap()
        .unwrap()
        .into_data()
        .unwrap();
    let mut slow_read = first_frame.len();
    assert!(slow_read > 0);

    // While the slow receiver is paused (not reading), 3 other clients transfer 4 MiB each
    // through the same relay concurrently.
    let mut fast_tasks = Vec::new();
    for _ in 0..3 {
        let mut fc = spawn_connect(&relay_url, &team_pub, &client_home, "laptop", true);
        fc.send_worker("box", &worker_net, &worker_pass);
        let url = fc.next_for("box").await["url"].as_str().unwrap().to_string();
        fast_tasks.push(tokio::spawn(async move {
            let _keep_alive = fc;
            let want = 4 * 1024 * 1024;
            let (st, data) = http_get_bytes(&format!("{url}/blob/{want}")).await;
            assert_eq!(st, StatusCode::OK);
            assert_eq!(data.len(), want);
            assert!(data.iter().all(|&b| b == 0x5A));
        }));
    }

    for task in fast_tasks {
        tokio::time::timeout(Duration::from_secs(30), task)
            .await
            .expect("fast client timed out while slow receiver was paused")
            .unwrap();
    }

    #[cfg(target_os = "linux")]
    let (hwm_paused, rss_paused) = read_proc_memory_kb(relay_pid);

    // Now resume the slow receiver and verify it finishes with all 48 MiB intact.
    while let Some(frame) = tokio::time::timeout(Duration::from_secs(30), slow_body.frame())
        .await
        .expect("slow receiver stalled on resume")
    {
        let data = frame.unwrap().into_data().unwrap();
        assert!(data.iter().all(|&b| b == 0x5A));
        slow_read += data.len();
    }
    assert_eq!(slow_read, slow_size);

    #[cfg(target_os = "linux")]
    {
        let (hwm_final, rss_final) = read_proc_memory_kb(relay_pid);
        eprintln!(
            "F4 relay memory (pid={relay_pid}, slow=48MiB, fast=3x4MiB): paused VmHWM={hwm_paused:?} KiB VmRSS={rss_paused:?} KiB; final VmHWM={hwm_final:?} KiB VmRSS={rss_final:?} KiB"
        );
        if let Some(hwm_kb) = hwm_final {
            // Measured on 30 Dec 2026: relay VmHWM stayed ~27–40 MiB across 5 runs (bounded by
            // iroh-relay's PER_CLIENT_SEND_QUEUE_DEPTH=512 + QUIC flow control); 256 MiB is a
            // >6x tripwire against unbounded relay buffering.
            assert!(
                hwm_kb < 256 * 1024,
                "relay peak memory unexpectedly high: {hwm_kb} KiB"
            );
        }
    }
}

struct RelayGate {
    hold_v1_relay: std::sync::atomic::AtomicBool,
    release_v1_relay: tokio::sync::Notify,
    v1_relay_done: tokio::sync::Notify,
    v1_relay_hits: AtomicUsize,
    relay_dials: AtomicUsize,
}

impl Default for RelayGate {
    fn default() -> Self {
        Self {
            hold_v1_relay: std::sync::atomic::AtomicBool::new(false),
            release_v1_relay: tokio::sync::Notify::new(),
            v1_relay_done: tokio::sync::Notify::new(),
            v1_relay_hits: AtomicUsize::new(0),
            relay_dials: AtomicUsize::new(0),
        }
    }
}

/// Transparent TCP gate in front of `kiln-net relay` that counts `GET /relay`
/// WebSocket dials and can deterministically hold `GET /v1/relay` responses.
async fn start_relay_gate(target: SocketAddr, gate: Arc<RelayGate>) -> SocketAddr {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move {
        loop {
            let Ok((mut client, _)) = listener.accept().await else {
                break;
            };
            let _ = client.set_nodelay(true);
            let gate = gate.clone();
            tokio::spawn(async move {
                let mut head = [0u8; 4096];
                let Ok(n) = client.read(&mut head).await else {
                    return;
                };
                if n == 0 {
                    return;
                }
                let is_v1_relay = head[..n].starts_with(b"GET /v1/relay");
                let is_relay_ws = head[..n].starts_with(b"GET /relay");
                if is_relay_ws {
                    gate.relay_dials.fetch_add(1, Ordering::SeqCst);
                }
                if is_v1_relay {
                    gate.v1_relay_hits.fetch_add(1, Ordering::SeqCst);
                    while gate.hold_v1_relay.load(Ordering::SeqCst) {
                        let notified = gate.release_v1_relay.notified();
                        if !gate.hold_v1_relay.load(Ordering::SeqCst) {
                            break;
                        }
                        let mut peek = [0u8; 1];
                        tokio::select! {
                            _ = notified => {}
                            // Stop holding if the client disconnects on shutdown.
                            r = client.read(&mut peek) => {
                                if matches!(r, Ok(0) | Err(_)) {
                                    return;
                                }
                            }
                        }
                    }
                }
                let Ok(mut upstream) = TcpStream::connect(target).await else {
                    return;
                };
                let _ = upstream.set_nodelay(true);
                if upstream.write_all(&head[..n]).await.is_err() {
                    return;
                }
                if is_v1_relay {
                    // Forward the single /v1/relay response then notify waiters once it finishes.
                    let _ = tokio::io::copy_bidirectional(&mut client, &mut upstream).await;
                    gate.v1_relay_done.notify_waiters();
                } else {
                    let _ = tokio::io::copy_bidirectional(&mut client, &mut upstream).await;
                }
            });
        }
    });
    addr
}

#[tokio::test]
async fn test_kept_relay_info_cache_and_recovery() {
    let tmp = TempDir::new("relay-cache");
    let team_key = tmp.path().join("team.key");
    let team_pub = run_kiln_net_key(&team_key);
    let other_team_key = tmp.path().join("other-team.key");
    let _other_team_pub = run_kiln_net_key(&other_team_key);

    let worker_home = tmp.path().join("worker");
    let worker_net = init_machine_home(&worker_home, "cache-worker");
    let worker_pass = make_pass(&team_key, "worker", "box", &worker_net);

    let client_home = tmp.path().join("client");
    let client_net = init_machine_home(&client_home, "cache-client");
    let client_pass = make_pass(&team_key, "client", "laptop", &client_net);

    let server_state = Arc::new(Mutex::new(ServerState::default()));
    let server_addr = start_standin_server(server_state.clone()).await;

    let relay_folder = tmp.path().join("relay-state");
    let _relay = spawn_relay(
        "127.0.0.1:0".parse().unwrap(),
        &format!("http://{server_addr}"),
        Some(0),
        Some(&relay_folder),
    );
    let real_udp_port = _relay.udp_port.expect("expected QAD udp_port");
    let real_cert = std::fs::read_to_string(relay_folder.join("relay-cert.pem")).unwrap();

    {
        let mut s = server_state.lock().unwrap();
        s.udp_port = real_udp_port;
        s.cert = real_cert.clone();
        s.machines.insert("cache-worker".into(), worker_pass.clone());
        s.machines.insert("cache-client".into(), client_pass.clone());
    }

    let gate = Arc::new(RelayGate::default());
    let gate_addr = start_relay_gate(_relay.listen, gate.clone()).await;
    let relay_url = format!("http://{gate_addr}");

    let target_addr = start_target_worker(Arc::new(TargetStats::default())).await;
    let _serve = spawn_serve(
        &format!("http://{}", _relay.listen),
        &team_pub,
        &worker_home,
        "box",
        target_addr,
        false,
    )
    .await;

    let cache_path = client_home.join("relay.json");
    assert!(!cache_path.exists());

    // 1. Cold start writes `<folder>/relay.json` with mode 0600.
    {
        let mut conn = spawn_connect(&relay_url, &team_pub, &client_home, "laptop", true);
        conn.send_worker("box", &worker_net, &worker_pass);
        let resp = conn.next_for("box").await;
        let url = resp["url"].as_str().unwrap_or_else(|| panic!("cold connect: {resp}"));
        let (st, body) = http_post_bytes(&format!("{url}/echo"), b"cold-ok".to_vec()).await;
        assert_eq!(st, StatusCode::OK);
        assert_eq!(body, b"cold-ok");
    }
    assert!(cache_path.exists(), "relay.json was not written on cold start");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(&cache_path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600, "relay.json must be mode 0600");
    }
    let cached_val: Value =
        serde_json::from_str(&std::fs::read_to_string(&cache_path).unwrap()).unwrap();
    assert_eq!(cached_val["relay"].as_str(), Some(relay_url.as_str()));
    assert_eq!(cached_val["udp_port"].as_u64(), Some(real_udp_port as u64));
    assert_eq!(cached_val["cert"].as_str(), Some(real_cert.as_str()));
    assert_eq!(cached_val["pass"].as_str(), Some(client_pass.as_str()));

    // 2. Second `connect` uses the kept answer: the gate sees the `/relay` dial and the full
    //    tunnel succeeds WITHOUT releasing `GET /v1/relay`.
    gate.relay_dials.store(0, Ordering::SeqCst);
    gate.hold_v1_relay.store(true, Ordering::SeqCst);
    {
        let mut conn = spawn_connect(&relay_url, &team_pub, &client_home, "laptop", true);
        conn.send_worker("box", &worker_net, &worker_pass);
        let resp = conn.next_for("box").await;
        let url = resp["url"]
            .as_str()
            .unwrap_or_else(|| panic!("warm connect with held /v1/relay failed: {resp}"));
        assert!(
            gate.relay_dials.load(Ordering::SeqCst) >= 1,
            "expected relay dial while GET /v1/relay was held"
        );
        let (st, body) = http_post_bytes(&format!("{url}/echo"), b"warm-cached-ok".to_vec()).await;
        assert_eq!(st, StatusCode::OK);
        assert_eq!(body, b"warm-cached-ok");

        // Closing stdin must still exit promptly even though GET /v1/relay is still held.
        drop(conn.stdin.take());
        let mut guard = conn.child;
        let status = tokio::time::timeout(
            Duration::from_secs(5),
            tokio::task::spawn_blocking(move || guard.0.wait()),
        )
        .await
        .expect("warm connect hung on exit with held /v1/relay")
        .unwrap()
        .unwrap();
        assert!(status.success());
    }
    gate.hold_v1_relay.store(false, Ordering::SeqCst);
    gate.release_v1_relay.notify_waiters();

    // 3. Kept answer with an old pass recovers via the fresh GET /v1/relay answer.
    let stale_pass = make_pass(&other_team_key, "client", "laptop", &client_net);
    std::fs::write(
        &cache_path,
        serde_json::json!({
            "relay": relay_url,
            "udp_port": real_udp_port,
            "cert": real_cert,
            "pass": stale_pass,
        })
        .to_string(),
    )
    .unwrap();
    {
        let mut conn = spawn_connect(&relay_url, &team_pub, &client_home, "laptop", true);
        conn.send_worker("box", &worker_net, &worker_pass);
        let resp = conn.next_for("box").await;
        let url = resp["url"]
            .as_str()
            .unwrap_or_else(|| panic!("old pass recovery failed: {resp}"));
        let (st, body) =
            http_post_bytes(&format!("{url}/echo"), b"recovered-old-pass".to_vec()).await;
        assert_eq!(st, StatusCode::OK);
        assert_eq!(body, b"recovered-old-pass");
    }
    let refreshed: Value =
        serde_json::from_str(&std::fs::read_to_string(&cache_path).unwrap()).unwrap();
    assert_eq!(refreshed["pass"].as_str(), Some(client_pass.as_str()));

    // 4a. Kept answer with a corrupt certificate PEM fails cached endpoint build and recovers
    //     immediately from the fresh GET /v1/relay answer.
    std::fs::write(
        &cache_path,
        serde_json::json!({
            "relay": relay_url,
            "udp_port": real_udp_port,
            "cert": "-----BEGIN CERTIFICATE-----\nnot-valid-pem\n-----END CERTIFICATE-----\n",
            "pass": client_pass,
        })
        .to_string(),
    )
    .unwrap();
    {
        let mut conn = spawn_connect(&relay_url, &team_pub, &client_home, "laptop", true);
        conn.send_worker("box", &worker_net, &worker_pass);
        let resp = conn.next_for("box").await;
        let url = resp["url"]
            .as_str()
            .unwrap_or_else(|| panic!("corrupt cert recovery failed: {resp}"));
        let (st, body) =
            http_post_bytes(&format!("{url}/echo"), b"recovered-corrupt-cert".to_vec()).await;
        assert_eq!(st, StatusCode::OK);
        assert_eq!(body, b"recovered-corrupt-cert");
    }
    let refreshed: Value =
        serde_json::from_str(&std::fs::read_to_string(&cache_path).unwrap()).unwrap();
    assert_eq!(refreshed["cert"].as_str(), Some(real_cert.as_str()));

    // 4b. Kept answer with an old (different keypair) QAD certificate + stale UDP port still
    //     connects and refreshes relay.json in the background so direct UDP recovers.
    let old_qad = rcgen::generate_simple_self_signed(vec!["kiln-relay".to_string()]).unwrap();
    let old_cert_pem = old_qad.cert.pem();
    assert_ne!(old_cert_pem, real_cert);
    std::fs::write(
        &cache_path,
        serde_json::json!({
            "relay": relay_url,
            "udp_port": 1,
            "cert": old_cert_pem,
            "pass": client_pass,
        })
        .to_string(),
    )
    .unwrap();
    {
        let v1_done = gate.v1_relay_done.notified();
        let mut conn = spawn_connect(&relay_url, &team_pub, &client_home, "laptop", false);
        conn.send_worker("box", &worker_net, &worker_pass);
        let resp = conn.next_for("box").await;
        let url = resp["url"]
            .as_str()
            .unwrap_or_else(|| panic!("old QAD cert connect failed: {resp}"));
        let (st, body) =
            http_post_bytes(&format!("{url}/echo"), b"recovered-old-qad-cert".to_vec()).await;
        assert_eq!(st, StatusCode::OK);
        assert_eq!(body, b"recovered-old-qad-cert");
        // Wait for the background GET /v1/relay response to complete, then exit cleanly.
        tokio::time::timeout(Duration::from_secs(5), v1_done)
            .await
            .expect("background GET /v1/relay did not finish");
        drop(conn.stdin.take());
        let mut guard = conn.child;
        let status = tokio::time::timeout(
            Duration::from_secs(5),
            tokio::task::spawn_blocking(move || guard.0.wait()),
        )
        .await
        .expect("connect exit timeout")
        .unwrap()
        .unwrap();
        assert!(status.success());
    }
    let refreshed_qad: Value =
        serde_json::from_str(&std::fs::read_to_string(&cache_path).unwrap()).unwrap();
    assert_eq!(refreshed_qad["cert"].as_str(), Some(real_cert.as_str()));
    assert_eq!(
        refreshed_qad["udp_port"].as_u64(),
        Some(real_udp_port as u64)
    );
    // Next connect uses the refreshed QAD cert and upgrades to direct path.
    {
        let mut conn = spawn_connect(&relay_url, &team_pub, &client_home, "laptop", false);
        conn.send_worker("box", &worker_net, &worker_pass);
        let resp = conn.next_for("box").await;
        assert!(resp["url"].as_str().is_some(), "direct follow-up failed: {resp}");
        let mut saw_direct = false;
        for _ in 0..3 {
            if conn.next_path_for("box").await == "direct" {
                saw_direct = true;
                break;
            }
        }
        assert!(saw_direct, "expected direct path after QAD cert refresh");
    }

    // 5. Fresh "refused by the relay" is final even with a valid kept relay.json.
    {
        server_state
            .lock()
            .unwrap()
            .machines
            .remove("cache-client");
        let mut conn = spawn_connect(&relay_url, &team_pub, &client_home, "laptop", true);
        conn.send_worker("box", &worker_net, &worker_pass);
        let resp = conn.next_for("box").await;
        assert_eq!(
            resp["error"].as_str(),
            Some("refused by the relay"),
            "expected final refusal for revoked client, got {resp}"
        );
        server_state
            .lock()
            .unwrap()
            .machines
            .insert("cache-client".into(), client_pass.clone());
    }

    // 6. Corrupt JSON, unreadable file (mode 000), and mismatched relay URL count as missing.
    std::fs::write(&cache_path, "{not valid json").unwrap();
    {
        let mut conn = spawn_connect(&relay_url, &team_pub, &client_home, "laptop", true);
        conn.send_worker("box", &worker_net, &worker_pass);
        let resp = conn.next_for("box").await;
        assert!(resp["url"].as_str().is_some(), "corrupt JSON recovery failed: {resp}");
    }

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&cache_path, std::fs::Permissions::from_mode(0o000)).unwrap();
        let mut conn = spawn_connect(&relay_url, &team_pub, &client_home, "laptop", true);
        conn.send_worker("box", &worker_net, &worker_pass);
        let resp = conn.next_for("box").await;
        assert!(resp["url"].as_str().is_some(), "unreadable relay.json recovery failed: {resp}");
        let mode = std::fs::metadata(&cache_path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600, "replaced relay.json must be mode 0600");
    }

    std::fs::write(
        &cache_path,
        serde_json::json!({
            "relay": "http://127.0.0.1:9",
            "udp_port": 1,
            "cert": "invalid",
            "pass": "invalid",
        })
        .to_string(),
    )
    .unwrap();
    {
        let mut conn = spawn_connect(&relay_url, &team_pub, &client_home, "laptop", true);
        conn.send_worker("box", &worker_net, &worker_pass);
        let resp = conn.next_for("box").await;
        assert!(resp["url"].as_str().is_some(), "mismatched relay URL fallback failed: {resp}");
    }
    let final_cache: Value =
        serde_json::from_str(&std::fs::read_to_string(&cache_path).unwrap()).unwrap();
    assert_eq!(final_cache["relay"].as_str(), Some(relay_url.as_str()));
}
