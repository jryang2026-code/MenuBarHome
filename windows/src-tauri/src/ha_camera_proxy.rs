use crate::network::{
    allowed_origins_snapshot, normalize_host, parse_ha_endpoint_parts, url_origin,
    EndpointAddressPolicy,
};
use futures_util::future::{select, Either};
use reqwest::header::{self, HeaderValue};
use reqwest::{Client, Url};
use ring::constant_time::verify_slices_are_equal;
use ring::rand::{SecureRandom, SystemRandom};
use serde::Serialize;
use std::net::SocketAddr;
use std::pin::pin;
use std::sync::{Arc, LazyLock, Mutex};
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream};
use tokio::task::JoinSet;
use tokio::time::timeout;
use tokio_util::sync::CancellationToken;

const DNS_TIMEOUT: Duration = Duration::from_secs(3);
const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
const READ_TIMEOUT: Duration = Duration::from_secs(30);
const WRITE_TIMEOUT: Duration = Duration::from_secs(10);
const REQUEST_HEADER_TIMEOUT: Duration = Duration::from_secs(2);
const MAX_REQUEST_HEAD_BYTES: u64 = 16 * 1024;
const MAX_SNAPSHOT_BYTES: usize = 16 * 1024 * 1024;
const MAX_CONCURRENT_REQUESTS: usize = 4;

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct HaCameraProxySession {
    pub(crate) generation: u64,
    pub(crate) stream_url: String,
    pub(crate) snapshot_url: String,
}

struct HaCameraProxy {
    generation: u64,
    port: u16,
    cancel: CancellationToken,
}
impl Drop for HaCameraProxy { fn drop(&mut self) { self.cancel.cancel(); } }

#[derive(Default)]
struct ProxyRegistry {
    shutdown_epoch: u64,
    highest_generation: u64,
    cancelled_through: u64,
    active: Option<HaCameraProxy>,
}

static ACTIVE_CAMERA_PROXY: LazyLock<Mutex<ProxyRegistry>> =
    LazyLock::new(|| Mutex::new(ProxyRegistry::default()));

fn reserve_proxy_generation(client_generation: Option<u64>) -> Result<(u64, u64), String> {
    let mut reg = ACTIVE_CAMERA_PROXY
        .lock()
        .map_err(|_| "Home Assistant 摄像机代理状态不可用".to_string())?;
    let generation = match client_generation {
        Some(0) => return Err("摄像机实时画面会话代次无效".into()),
        Some(requested) => {
            if requested <= reg.highest_generation || requested <= reg.cancelled_through {
                return Err("摄像机实时画面会话已过期".into());
            }
            reg.highest_generation = requested;
            requested
        }
        None => {
            let mut next = reg.highest_generation.max(reg.cancelled_through).wrapping_add(1);
            if next == 0 {
                next = 1;
            }
            reg.highest_generation = next;
            next
        }
    };
    Ok((reg.shutdown_epoch, generation))
}

fn is_current_generation(epoch: u64, generation: u64) -> bool {
    ACTIVE_CAMERA_PROXY
        .lock()
        .map(|reg| {
            reg.shutdown_epoch == epoch
                && reg.highest_generation == generation
                && generation > reg.cancelled_through
        })
        .unwrap_or(false)
}

fn commit_proxy(epoch: u64, generation: u64, proxy: HaCameraProxy) -> Result<(), String> {
    let previous = {
        let mut reg = ACTIVE_CAMERA_PROXY
            .lock()
            .map_err(|_| "Home Assistant 摄像机代理状态不可用".to_string())?;
        if reg.shutdown_epoch != epoch
            || reg.highest_generation != generation
            || generation <= reg.cancelled_through
        {
            drop(reg);
            drop(proxy);
            return Err("摄像机实时画面会话已过期".into());
        }
        reg.active.replace(proxy)
    };
    drop(previous);
    Ok(())
}

pub(crate) fn is_camera_proxy_port(port: u16) -> bool {
    ACTIVE_CAMERA_PROXY
        .lock()
        .ok()
        .and_then(|reg| reg.active.as_ref().map(|p| p.port == port))
        .unwrap_or(false)
}

pub(crate) fn shutdown_ha_camera_proxy() {
    let previous = ACTIVE_CAMERA_PROXY.lock().ok().and_then(|mut reg| {
        reg.shutdown_epoch = reg.shutdown_epoch.wrapping_add(1);
        reg.cancelled_through = reg.cancelled_through.max(reg.highest_generation);
        reg.active.take()
    });
    drop(previous);
}

fn stop_ha_camera_proxy_generation(generation: Option<u64>) {
    match generation {
        None => shutdown_ha_camera_proxy(),
        Some(target) => {
            let previous = ACTIVE_CAMERA_PROXY.lock().ok().and_then(|mut reg| {
                reg.cancelled_through = reg.cancelled_through.max(target);
                if reg.active.as_ref().is_some_and(|p| p.generation <= target) {
                    reg.active.take()
                } else {
                    None
                }
            });
            drop(previous);
        }
    }
}

#[cfg(test)]
fn reset_proxy_registry_for_test() {
    let previous = ACTIVE_CAMERA_PROXY.lock().ok().and_then(|mut reg| {
        reg.shutdown_epoch = 0;
        reg.highest_generation = 0;
        reg.cancelled_through = 0;
        reg.active.take()
    });
    drop(previous);
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct HaCameraTargets { origin: String, stream_url: Url, snapshot_url: Url }

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum ProxyRoute { Stream, Snapshot }

struct ProxySource {
    token: String,
    stream_url: Url,
    snapshot_url: Url,
    auth_header: Option<HeaderValue>,
    policy: EndpointAddressPolicy,
    client: Client,
}

fn has_bad_path(raw: &str) -> bool {
    let lower = raw.to_ascii_lowercase();
    raw.chars().any(|c| c.is_control())
        || raw.contains('\\')
        || lower.contains("%2e") || lower.contains("%2f") || lower.contains("%5c")
        || raw.split('/').any(|seg| seg == "." || seg == "..")
}

fn is_valid_camera_entity(entity: &str) -> bool {
    !entity.is_empty() && entity.len() <= 256
        && entity.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'-'))
}

fn parse_ha_camera_targets(base_url: &str, path: &str) -> Result<HaCameraTargets, String> {
    let (origin, ws_path) = parse_ha_endpoint_parts(base_url, false)?;
    let base_parsed = Url::parse(base_url.trim()).map_err(|_| "Invalid Home Assistant URL")?;
    let base_ascii = base_parsed.origin().ascii_serialization();
    let base_prefix = ws_path.strip_suffix("/api/websocket").ok_or("Invalid Home Assistant URL")?;
    let scope = format!("{base_ascii}{base_prefix}");

    let trimmed = path.trim();
    if trimmed.is_empty() || trimmed.starts_with("//") || trimmed.contains(['\\', '#'])
        || trimmed.chars().any(|c| c.is_control())
        || has_bad_path(trimmed.split('?').next().unwrap_or(""))
    {
        return Err("Invalid Home Assistant camera path".into());
    }
    let resolved = if trimmed.starts_with("http://") || trimmed.starts_with("https://") {
        Url::parse(trimmed).map_err(|_| "Invalid Home Assistant camera URL")?
    } else if trimmed.starts_with('/') {
        let has_prefix = !base_prefix.is_empty()
            && (trimmed.starts_with(&format!("{base_prefix}/api/camera_proxy/"))
                || trimmed.starts_with(&format!("{base_prefix}/api/camera_proxy_stream/")));
        let joined = if has_prefix { format!("{base_ascii}{trimmed}") } else { format!("{scope}{trimmed}") };
        Url::parse(&joined).map_err(|_| "Invalid Home Assistant camera URL")?
    } else {
        return Err("Home Assistant camera path must start with /".into());
    };
    if !resolved.username().is_empty() || resolved.password().is_some() || resolved.fragment().is_some()
        || url_origin(&resolved).as_deref() != Some(origin.as_str())
        || has_bad_path(resolved.path())
    {
        return Err("Home Assistant camera URL must match the configured HA origin".into());
    }
    let target = format!("{}{}", resolved.origin().ascii_serialization(), resolved.path());
    let entity = target
        .strip_prefix(&format!("{scope}/api/camera_proxy_stream/"))
        .or_else(|| target.strip_prefix(&format!("{scope}/api/camera_proxy/")))
        .ok_or("Home Assistant camera path must stay on /api/camera_proxy/ or /api/camera_proxy_stream/")?;
    if !is_valid_camera_entity(entity) {
        return Err("Home Assistant camera entity is invalid".into());
    }
    let entity_token = resolved.query_pairs()
        .find(|(k, v)| k == "token" && !v.is_empty() && !v.chars().any(|c| c.is_control()))
        .map(|(_, v)| v.into_owned());
    let mut stream_url = Url::parse(&format!("{scope}/api/camera_proxy_stream/{entity}"))
        .map_err(|_| "Invalid Home Assistant camera stream URL")?;
    let mut snapshot_url = Url::parse(&format!("{scope}/api/camera_proxy/{entity}"))
        .map_err(|_| "Invalid Home Assistant camera snapshot URL")?;
    if let Some(tok) = entity_token.as_deref() {
        stream_url.query_pairs_mut().append_pair("token", tok);
        snapshot_url.query_pairs_mut().append_pair("token", tok);
    }
    Ok(HaCameraTargets { origin, stream_url, snapshot_url })
}

fn build_bearer_header(token: Option<&str>) -> Result<Option<HeaderValue>, String> {
    let Some(raw) = token.map(str::trim).filter(|s| !s.is_empty()) else { return Ok(None); };
    if raw.chars().any(|c| c.is_control()) {
        return Err("Home Assistant token contains invalid characters".into());
    }
    HeaderValue::from_str(&format!("Bearer {raw}"))
        .map(Some)
        .map_err(|_| "Home Assistant token contains invalid header characters".to_string())
}

fn validate_upstream_content_type(route: ProxyRoute, raw: Option<&str>) -> Option<String> {
    let value = raw?.trim();
    if value.is_empty() || value.len() > 256 || value.bytes().any(|b| b < 0x20 || b == 0x7f) {
        return None;
    }
    let mime = value.split(';').next().unwrap_or_default().trim().to_ascii_lowercase();
    let is_image = matches!(mime.as_str(), "image/jpeg" | "image/jpg" | "image/png" | "image/webp" | "image/gif" | "image/avif");
    let allowed = match route {
        ProxyRoute::Stream => is_image || mime == "multipart/x-mixed-replace",
        ProxyRoute::Snapshot => is_image,
    };
    allowed.then(|| value.to_string())
}

fn generate_path_token() -> Result<String, String> {
    let mut random = [0u8; 16];
    SystemRandom::new().fill(&mut random).map_err(|_| "无法创建摄像机会话令牌".to_string())?;
    Ok(random.iter().map(|b| format!("{b:02x}")).collect())
}

async fn start_pinned_proxy(
    generation: u64,
    targets: HaCameraTargets,
    auth_header: Option<HeaderValue>,
    addresses: Vec<SocketAddr>,
) -> Result<(HaCameraProxy, HaCameraProxySession), String> {
    let host = targets.stream_url.host_str().ok_or("Home Assistant camera URL is missing host")?;
    let port = targets.stream_url.port_or_known_default().ok_or("Home Assistant camera URL is missing port")?;
    let policy = EndpointAddressPolicy::for_endpoint(host, port, targets.stream_url.scheme());
    let pinned = policy.validate(addresses)
        .map_err(|_| "Home Assistant camera endpoint violates network policy".to_string())?;

    let token = generate_path_token()?;
    let client = Client::builder()
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .resolve_to_addrs(host, &pinned)
        .connect_timeout(CONNECT_TIMEOUT)
        .read_timeout(READ_TIMEOUT)
        .build()
        .map_err(|_| "无法创建 Home Assistant 摄像机连接".to_string())?;

    let listener = TcpListener::bind(("127.0.0.1", 0)).await
        .map_err(|_| "无法启动本地摄像机代理监听".to_string())?;
    let local_addr = listener.local_addr().map_err(|_| "无法读取本地摄像机代理端口".to_string())?;
    let session = HaCameraProxySession {
        generation,
        stream_url: format!("http://127.0.0.1:{}/{token}/stream", local_addr.port()),
        snapshot_url: format!("http://127.0.0.1:{}/{token}/snapshot", local_addr.port()),
    };
    let source = Arc::new(ProxySource {
        token, stream_url: targets.stream_url, snapshot_url: targets.snapshot_url, auth_header, policy, client,
    });

    let cancel = CancellationToken::new();
    let worker_cancel = cancel.clone();
    tauri::async_runtime::spawn(async move {
        worker_cancel.run_until_cancelled(async {
            let mut requests = JoinSet::new();
            loop {
                if requests.len() >= MAX_CONCURRENT_REQUESTS {
                    requests.join_next().await;
                    continue;
                }
                let incoming = if requests.is_empty() {
                    listener.accept().await
                } else {
                    match select(pin!(listener.accept()), pin!(requests.join_next())).await {
                        Either::Left((incoming, _)) => incoming,
                        Either::Right(_) => continue,
                    }
                };
                let (stream, _) = match incoming {
                    Ok(pair) => pair,
                    Err(_) => { tokio::time::sleep(Duration::from_millis(50)).await; continue; }
                };
                let source = source.clone();
                requests.spawn(async move { let _ = serve(stream, &source).await; });
            }
        }).await;
    });
    Ok((HaCameraProxy { generation, port: local_addr.port(), cancel }, session))
}

#[tauri::command]
pub(crate) async fn start_ha_camera_proxy(
    base_url: String,
    path: String,
    token: Option<String>,
    generation: Option<u64>,
) -> Result<HaCameraProxySession, String> {
    let targets = parse_ha_camera_targets(&base_url, &path)?;
    if !allowed_origins_snapshot()?.contains(&targets.origin) {
        return Err("Home Assistant endpoint has not been approved".into());
    }
    let auth_header = build_bearer_header(token.as_deref())?;
    let host = normalize_host(targets.stream_url.host_str().ok_or("Home Assistant camera URL is missing host")?);
    let port = targets.stream_url.port_or_known_default().ok_or("Home Assistant camera URL is missing port")?;
    let (epoch, generation) = reserve_proxy_generation(generation)?;
    let resolved = timeout(DNS_TIMEOUT, tokio::net::lookup_host((host.as_str(), port)))
        .await
        .map_err(|_| "解析 Home Assistant 摄像机地址超时".to_string())?
        .map_err(|_| "无法解析 Home Assistant 摄像机地址".to_string())?;
    if !is_current_generation(epoch, generation) {
        return Err("摄像机实时画面会话已过期".into());
    }
    let (proxy, session) = start_pinned_proxy(generation, targets, auth_header, resolved.collect()).await?;
    commit_proxy(epoch, generation, proxy)?;
    Ok(session)
}

#[tauri::command]
pub(crate) fn stop_ha_camera_proxy(generation: Option<u64>) {
    stop_ha_camera_proxy_generation(generation);
}

async fn write_bytes(stream: &mut TcpStream, bytes: &[u8]) -> Option<()> {
    timeout(WRITE_TIMEOUT, stream.write_all(bytes)).await.ok()?.ok()
}

async fn write_empty_status(stream: &mut TcpStream, code: u16, reason: &str) -> Option<()> {
    let head = format!("HTTP/1.1 {code} {reason}\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
    write_bytes(stream, head.as_bytes()).await
}

async fn read_request(stream: &mut TcpStream) -> Option<(String, String)> {
    let mut reader = BufReader::new(stream).take(MAX_REQUEST_HEAD_BYTES);
    let mut line = String::new();
    reader.read_line(&mut line).await.ok()?;
    let mut parts = line.trim_end_matches("\r\n").split(' ');
    let method = parts.next()?.to_string();
    let target = parts.next()?.to_string();
    let version = parts.next()?;
    if parts.next().is_some() || !matches!(version, "HTTP/1.1" | "HTTP/1.0") || target.bytes().any(|b| !b.is_ascii_graphic()) {
        return None;
    }
    loop {
        line.clear();
        if reader.read_line(&mut line).await.ok()? == 0 { return None; }
        if line == "\r\n" { return Some((method, target)); }
    }
}

fn match_proxy_route(target: &str, expected_token: &str) -> Option<ProxyRoute> {
    let (candidate_token, suffix) = target.split('?').next().unwrap_or("").strip_prefix('/')?.split_once('/')?;
    verify_slices_are_equal(candidate_token.as_bytes(), expected_token.as_bytes()).ok()?;
    match suffix { "stream" => Some(ProxyRoute::Stream), "snapshot" => Some(ProxyRoute::Snapshot), _ => None }
}

async fn serve(mut stream: TcpStream, source: &ProxySource) -> Option<()> {
    let (method, target) = timeout(REQUEST_HEADER_TIMEOUT, read_request(&mut stream)).await.ok()??;
    if method != "GET" { return write_empty_status(&mut stream, 405, "Method Not Allowed").await; }
    let Some(route) = match_proxy_route(&target, &source.token) else {
        return write_empty_status(&mut stream, 403, "Forbidden").await;
    };
    if source.policy.check_loopback_port().is_err() {
        return write_empty_status(&mut stream, 403, "Forbidden").await;
    }
    let upstream_url = match route { ProxyRoute::Stream => source.stream_url.clone(), ProxyRoute::Snapshot => source.snapshot_url.clone() };
    let mut req = source.client.get(upstream_url);
    if let Some(auth) = &source.auth_header { req = req.header(header::AUTHORIZATION, auth.clone()); }
    let Ok(mut resp) = req.send().await else { return write_empty_status(&mut stream, 502, "Bad Gateway").await; };
    let status = resp.status();
    if status.is_redirection() { return write_empty_status(&mut stream, 502, "Bad Gateway").await; }
    if !status.is_success() {
        return write_empty_status(&mut stream, status.as_u16(), status.canonical_reason().unwrap_or("Error")).await;
    }
    let raw_ct = resp.headers().get(header::CONTENT_TYPE).and_then(|v| v.to_str().ok());
    let Some(content_type) = validate_upstream_content_type(route, raw_ct) else {
        return write_empty_status(&mut stream, 502, "Bad Gateway").await;
    };
    match route {
        ProxyRoute::Snapshot => {
            let mut body = Vec::new();
            loop {
                match resp.chunk().await {
                    Ok(Some(chunk)) => {
                        if body.len().saturating_add(chunk.len()) > MAX_SNAPSHOT_BYTES {
                            return write_empty_status(&mut stream, 502, "Bad Gateway").await;
                        }
                        body.extend_from_slice(&chunk);
                    }
                    Ok(None) => break,
                    Err(_) => return write_empty_status(&mut stream, 502, "Bad Gateway").await,
                }
            }
            let head = format!("HTTP/1.1 200 OK\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n", body.len());
            write_bytes(&mut stream, head.as_bytes()).await?;
            write_bytes(&mut stream, &body).await
        }
        ProxyRoute::Stream => {
            let head = format!("HTTP/1.1 200 OK\r\nContent-Type: {content_type}\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n");
            write_bytes(&mut stream, head.as_bytes()).await?;
            while let Ok(Some(chunk)) = resp.chunk().await { write_bytes(&mut stream, &chunk).await?; }
            Some(())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_targets_enforces_same_origin_camera_proxy_paths_and_entity_format() {
        let ok = parse_ha_camera_targets("http://192.168.1.10:8123", "/api/camera_proxy/camera.living_room?token=ent123&extra=ignored").unwrap();
        assert_eq!(ok.stream_url.as_str(), "http://192.168.1.10:8123/api/camera_proxy_stream/camera.living_room?token=ent123");
        assert_eq!(ok.snapshot_url.as_str(), "http://192.168.1.10:8123/api/camera_proxy/camera.living_room?token=ent123");

        let sub = parse_ha_camera_targets("https://ha.example.com/hass/", "/api/camera_proxy_stream/camera.door").unwrap();
        assert_eq!(sub.stream_url.as_str(), "https://ha.example.com/hass/api/camera_proxy_stream/camera.door");
        assert_eq!(sub.snapshot_url.as_str(), "https://ha.example.com/hass/api/camera_proxy/camera.door");

        for bad in [
            "", "/api/states", "/api/camera_proxy/camera.door/../../config", "/api/camera_proxy/camera.door%2f..%2fconfig",
            "http://192.168.1.99:8123/api/camera_proxy/camera.door", "//attacker.example/api/camera_proxy/camera.door",
            "/api/camera_proxy/camera.door#frag", "/api/camera_proxy/camera.door\\evil",
            "/api/camera_proxy/camera.door?token=abc\r\nX-Injected: 1",
        ] {
            assert!(parse_ha_camera_targets("http://192.168.1.10:8123", bad).is_err(), "expected rejection for {bad:?}");
        }
    }

    #[test]
    fn proxy_policy_rejects_prohibited_ips_and_dns_rebinding() {
        tauri::async_runtime::block_on(async {
            for (base, addr) in [
                ("http://169.254.169.254:8123", "169.254.169.254:8123"),
                ("https://[64:ff9b::7f00:1]:8123", "[64:ff9b::7f00:1]:8123"),
            ] {
                let targets = parse_ha_camera_targets(base, "/api/camera_proxy/camera.door").unwrap();
                assert!(start_pinned_proxy(1, targets, None, vec![addr.parse().unwrap()]).await.is_err());
            }
            let targets = parse_ha_camera_targets("https://ha.local", "/api/camera_proxy/camera.door").unwrap();
            let rebound = vec!["192.168.1.10:443".parse().unwrap(), "[::1]:443".parse().unwrap()];
            assert!(start_pinned_proxy(1, targets, None, rebound).await.is_err());
        });
    }

    #[test]
    fn proxy_injects_bearer_server_side_rejects_bad_token_redirect_and_html_and_tears_down() {
        let _lock = crate::ORIGIN_TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        reset_proxy_registry_for_test();
        tauri::async_runtime::block_on(async {
            let upstream = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
            let origin = format!("http://127.0.0.1:{}", upstream.local_addr().unwrap().port());
            { let mut g = crate::network::EXTRA_ALLOWED_ORIGINS.write().unwrap(); g.clear(); g.insert(origin.clone()); }

            let server = tokio::spawn(async move {
                let responses: &[(&str, &[u8])] = &[
                    ("GET /api/camera_proxy/camera.front HTTP/1.1\r\n", b"HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\nContent-Length: 4\r\nConnection: close\r\n\r\n\xff\xd8\xff\xd9"),
                    ("GET /api/camera_proxy_stream/camera.front HTTP/1.1\r\n", b"HTTP/1.1 200 OK\r\nContent-Type: multipart/x-mixed-replace; boundary=frame\r\nConnection: close\r\n\r\n--frame\r\n\r\nJPEG"),
                    ("GET /api/camera_proxy/camera.front HTTP/1.1\r\n", b"HTTP/1.1 302 Found\r\nLocation: http://169.254.169.254/latest\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"),
                    ("GET /api/camera_proxy/camera.front HTTP/1.1\r\n", b"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: 9\r\nConnection: close\r\n\r\n<script/>"),
                ];
                for &(want_line, raw_resp) in responses {
                    let (mut peer, _) = upstream.accept().await.unwrap();
                    let head = read_upstream_head(&mut peer).await;
                    assert!(head.starts_with(want_line), "unexpected upstream head: {head:?}");
                    assert!(head.to_ascii_lowercase().contains("authorization: bearer secret-ha-token\r\n"));
                    peer.write_all(raw_resp).await.unwrap();
                }
            });

            let session = start_ha_camera_proxy(origin.clone(), "/api/camera_proxy/camera.front".into(), Some("secret-ha-token".into()), Some(1)).await.unwrap();
            assert_eq!(session.generation, 1);
            assert!(session.stream_url.starts_with("http://127.0.0.1:") && session.snapshot_url.starts_with("http://127.0.0.1:"));
            assert!(!session.stream_url.contains("secret-ha-token") && !session.snapshot_url.contains("secret-ha-token"));

            let proxy_port = Url::parse(&session.stream_url).unwrap().port().unwrap();
            assert!(is_camera_proxy_port(proxy_port));
            assert!(EndpointAddressPolicy::for_endpoint("127.0.0.1", proxy_port, "http").check_loopback_port().is_err());

            let client = Client::builder().no_proxy().redirect(reqwest::redirect::Policy::none()).timeout(Duration::from_secs(5)).build().unwrap();
            let bad = client.get(format!("http://127.0.0.1:{proxy_port}/{}/snapshot", "0".repeat(32))).send().await.unwrap();
            assert_eq!(bad.status(), reqwest::StatusCode::FORBIDDEN);

            let snap = client.get(&session.snapshot_url).send().await.unwrap();
            assert_eq!(snap.status(), reqwest::StatusCode::OK);
            assert_eq!(snap.bytes().await.unwrap().as_ref(), b"\xff\xd8\xff\xd9");

            let stream = client.get(&session.stream_url).send().await.unwrap();
            assert_eq!(stream.status(), reqwest::StatusCode::OK);
            assert!(stream.headers().get(header::CONTENT_TYPE).unwrap().to_str().unwrap().starts_with("multipart/x-mixed-replace"));
            assert_eq!(stream.bytes().await.unwrap().as_ref(), b"--frame\r\n\r\nJPEG");

            let redir = client.get(&session.snapshot_url).send().await.unwrap();
            assert_eq!(redir.status(), reqwest::StatusCode::BAD_GATEWAY);
            assert!(!redir.headers().contains_key(header::LOCATION));

            let html = client.get(&session.snapshot_url).send().await.unwrap();
            assert_eq!(html.status(), reqwest::StatusCode::BAD_GATEWAY);
            server.await.unwrap();

            let session2 = start_ha_camera_proxy(origin, "/api/camera_proxy/camera.front".into(), Some("secret-ha-token".into()), Some(2)).await.unwrap();
            assert_eq!(session2.generation, 2);
            assert_ne!(session2.stream_url, session.stream_url);
            assert!(!is_camera_proxy_port(proxy_port));
            let port2 = Url::parse(&session2.stream_url).unwrap().port().unwrap();
            assert!(is_camera_proxy_port(port2));
            stop_ha_camera_proxy(Some(session.generation));
            assert!(is_camera_proxy_port(port2));
            stop_ha_camera_proxy(Some(session2.generation));
            assert!(!is_camera_proxy_port(port2));
            crate::network::EXTRA_ALLOWED_ORIGINS.write().unwrap().clear();
        });
    }

    #[test]
    fn stale_start_and_delayed_stop_respect_host_generation_order() {
        let _lock = crate::ORIGIN_TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        reset_proxy_registry_for_test();
        tauri::async_runtime::block_on(async {
            let upstream = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
            let upstream_addr = upstream.local_addr().unwrap();
            let origin = format!("http://127.0.0.1:{}", upstream_addr.port());
            let server = tokio::spawn(async move {
                for _ in 0..3 {
                    let (mut peer, _) = upstream.accept().await.unwrap();
                    let head = read_upstream_head(&mut peer).await;
                    assert!(head.starts_with("GET /api/camera_proxy/camera.b HTTP/1.1\r\n"), "unexpected upstream head: {head:?}");
                    peer.write_all(b"HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\nContent-Length: 4\r\nConnection: close\r\n\r\n\xff\xd8\xff\xd9").await.unwrap();
                }
            });

            // 1. Out-of-order IPC entry: B (gen 2) enters Rust first, then older A (gen 1) arrives.
            let (epoch_b, gen_b) = reserve_proxy_generation(Some(2)).unwrap();
            assert_eq!(gen_b, 2);
            assert!(reserve_proxy_generation(Some(1)).is_err());

            // 2. While B (gen 2) is reserved and still starting, A's delayed stop(Some(1)) arrives:
            //    B must stay valid and commit cleanly.
            stop_ha_camera_proxy(Some(1));
            assert!(is_current_generation(epoch_b, gen_b));

            let targets_b = parse_ha_camera_targets(&origin, "/api/camera_proxy/camera.b").unwrap();
            let (proxy_b, session_b) = start_pinned_proxy(gen_b, targets_b, None, vec![upstream_addr]).await.unwrap();
            let port_b = proxy_b.port;
            commit_proxy(epoch_b, gen_b, proxy_b).unwrap();
            assert!(is_camera_proxy_port(port_b));

            let client = Client::builder().no_proxy().timeout(Duration::from_secs(5)).build().unwrap();
            assert_eq!(client.get(&session_b.snapshot_url).send().await.unwrap().status(), reqwest::StatusCode::OK);

            // 3. Stale commit from an earlier A (gen 1) must be rejected and leave B serving.
            let targets_a = parse_ha_camera_targets(&origin, "/api/camera_proxy/camera.a").unwrap();
            let (proxy_a, _) = start_pinned_proxy(1, targets_a, None, vec![upstream_addr]).await.unwrap();
            let port_a = proxy_a.port;
            assert!(commit_proxy(epoch_b, 1, proxy_a).is_err());
            assert!(!is_camera_proxy_port(port_a));
            assert!(is_camera_proxy_port(port_b));
            assert_eq!(client.get(&session_b.snapshot_url).send().await.unwrap().status(), reqwest::StatusCode::OK);

            // 4. Another delayed stop(Some(1)) still leaves B untouched; stop(Some(2)) tears B down.
            stop_ha_camera_proxy(Some(1));
            assert_eq!(client.get(&session_b.snapshot_url).send().await.unwrap().status(), reqwest::StatusCode::OK);
            server.await.unwrap();
            stop_ha_camera_proxy(Some(gen_b));
            assert!(!is_camera_proxy_port(port_b));

            // 5. stop(Some(3)) arriving before start(Some(3)) blocks gen 3 immediately.
            stop_ha_camera_proxy(Some(3));
            assert!(reserve_proxy_generation(Some(3)).is_err());

            // 6. Global shutdown invalidates an in-flight reserved start (gen 4).
            let (epoch_c, gen_c) = reserve_proxy_generation(Some(4)).unwrap();
            shutdown_ha_camera_proxy();
            assert!(!is_current_generation(epoch_c, gen_c));
            let targets_c = parse_ha_camera_targets(&origin, "/api/camera_proxy/camera.c").unwrap();
            let (proxy_c, _) = start_pinned_proxy(gen_c, targets_c, None, vec![upstream_addr]).await.unwrap();
            let port_c = proxy_c.port;
            assert!(commit_proxy(epoch_c, gen_c, proxy_c).is_err());
            assert!(!is_camera_proxy_port(port_c));
        });
    }

    async fn read_upstream_head(stream: &mut TcpStream) -> String {
        let mut reader = BufReader::new(stream);
        let mut out = String::new();
        loop {
            let mut line = String::new();
            if reader.read_line(&mut line).await.unwrap() == 0 { break; }
            out.push_str(&line);
            if line == "\r\n" { break; }
        }
        out
    }
}
