mod socket;

use futures_util::future::{select, try_join4, Either};
use ring::digest::{digest, SHA256};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashMap};
use std::future::{pending, Future};
use std::pin::pin;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tauri::{AppHandle, Manager};
use tokio::sync::{mpsc, oneshot, watch, Notify, OwnedRwLockReadGuard, RwLock};
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;
use tungstenite::Message;

use self::socket::Socket;
use crate::network_monitor::ReconnectBackoff;

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HaSnapshot {
    areas: Value,
    devices: Value,
    entities: Value,
    states: Value,
}

#[derive(Deserialize)]
pub struct HaServiceCall {
    domain: String,
    service: String,
    entity_id: String,
    data: serde_json::Map<String, Value>,
}

pub(crate) const HA_STATE_CHANGED_EVENT: &str = "menumijia:ha-state-changed";
const STALE: &str = "Home Assistant connection is disabled or has changed";
const CANCELLED: &str = "Home Assistant request cancelled";
const STILL_DRAINING: &str = "Home Assistant connection still draining";
const SUSPENDED: &str = "Home Assistant connection suspended during sleep";
const DRAIN_TIMEOUT: Duration = Duration::from_secs(7);
const CONNECT_TOTAL_TIMEOUT: Duration = Duration::from_secs(8);
const CONNECT_PER_ADDRESS_TIMEOUT: Duration = Duration::from_secs(5);
const PROBE_CONNECT_TIMEOUT: Duration = Duration::from_secs(3);
const PROBE_PER_ADDRESS_TIMEOUT: Duration = Duration::from_secs(2);
const PROBE_HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(3);
const PROBE_TOTAL_TIMEOUT: Duration = Duration::from_secs(4);
const REGISTRY_CACHE_TTL: Duration = Duration::from_secs(300);
const MAX_QUEUED_STATE_EVENTS: usize = 128;
const STATE_EVENT_BATCH_WINDOW: Duration = Duration::from_millis(50);
const MAX_ACTIVE_STATE_EVENT_BATCH: usize = 256;
const MAX_DEFERRED_STATE_EVENTS: usize = 256;

#[derive(Clone, Debug, PartialEq, Serialize)]
pub(crate) struct HaStateChangedEvent {
    pub(crate) entity_id: String,
    pub(crate) new_state: Value,
    pub(crate) old_state: Value,
    pub(crate) generation: u64,
}

#[derive(Debug, PartialEq)]
enum HaWsEvent { StateChanged(HaStateChangedEvent), RegistryUpdated }

fn parse_ha_ws_event(packet: &Value, generation: u64) -> Option<HaWsEvent> {
    if packet.get("type")?.as_str()? != "event" { return None; }
    let event = packet.get("event")?;
    match event.get("event_type")?.as_str()? {
        "state_changed" => {
            let data = event.get("data")?.as_object()?;
            let new_state = data.get("new_state").cloned().unwrap_or(Value::Null);
            let old_state = data.get("old_state").cloned().unwrap_or(Value::Null);
            let entity_id = data.get("entity_id").and_then(Value::as_str)
                .or_else(|| new_state.get("entity_id").and_then(Value::as_str))
                .or_else(|| old_state.get("entity_id").and_then(Value::as_str))?
                .to_owned();
            (!entity_id.is_empty()).then_some(HaWsEvent::StateChanged(HaStateChangedEvent {
                entity_id, new_state, old_state, generation,
            }))
        }
        "area_registry_updated" | "device_registry_updated" | "entity_registry_updated" => {
            Some(HaWsEvent::RegistryUpdated)
        }
        _ => None,
    }
}

#[cfg(test)]
fn build_state_changed_dispatch_script(event: &HaStateChangedEvent) -> Option<String> {
    let json = serde_json::to_string(event).ok()?;
    let js_string = serde_json::to_string(&json).ok()?
        .replace('\u{2028}', "\\u2028")
        .replace('\u{2029}', "\\u2029");
    Some(format!(
        "window.dispatchEvent(new CustomEvent('{HA_STATE_CHANGED_EVENT}', {{ detail: JSON.parse({js_string}) }}))"
    ))
}

fn build_state_changed_batch_dispatch_script(events: &[HaStateChangedEvent]) -> Option<String> {
    if events.is_empty() {
        return None;
    }
    let json = serde_json::to_string(events)
        .ok()?
        .replace('\u{2028}', "\\u2028")
        .replace('\u{2029}', "\\u2029");
    Some(format!(
        "for (const __d of {json}) window.dispatchEvent(new CustomEvent('{HA_STATE_CHANGED_EVENT}', {{ detail: __d }}))"
    ))
}

#[derive(Clone, Debug)]
struct SequencedStateEvent {
    seq: u64,
    event: HaStateChangedEvent,
}

fn is_urgent_background_state_event(event: &HaStateChangedEvent) -> bool {
    event.entity_id.starts_with("event.")
        || event.entity_id.starts_with("binary_sensor.")
        || event.entity_id.starts_with("lock.")
}

fn coalesce_active_batch_event(
    batch: &mut HashMap<String, SequencedStateEvent>,
    latest_generation: &mut u64,
    item: SequencedStateEvent,
) {
    if item.event.generation < *latest_generation {
        return;
    }
    if item.event.generation > *latest_generation {
        batch.clear();
        *latest_generation = item.event.generation;
    }
    if batch.get(&item.event.entity_id).is_some_and(|prev| prev.seq > item.seq) {
        return;
    }
    batch.insert(item.event.entity_id.clone(), item);
}

fn coalesce_deferred_state_event(
    deferred: &mut HashMap<String, SequencedStateEvent>,
    latest_generation: &mut u64,
    item: SequencedStateEvent,
) {
    if item.event.generation < *latest_generation {
        return;
    }
    if item.event.generation > *latest_generation {
        deferred.clear();
        *latest_generation = item.event.generation;
    }
    if deferred.get(&item.event.entity_id).is_some_and(|prev| prev.seq > item.seq) {
        return;
    }
    if deferred.len() >= MAX_DEFERRED_STATE_EVENTS && !deferred.contains_key(&item.event.entity_id) {
        if let Some(evict_key) = deferred
            .iter()
            .find(|(_, entry)| !is_urgent_background_state_event(&entry.event))
            .map(|(k, _)| k.clone())
        {
            deferred.remove(&evict_key);
        } else {
            return;
        }
    }
    deferred.insert(item.event.entity_id.clone(), item);
}

fn prune_superseded_state_events(
    entries: &mut HashMap<String, SequencedStateEvent>,
    latest_generation: u64,
    invalidated_through: u64,
    keep_urgent: bool,
) {
    entries.retain(|_, item| {
        item.event.generation == latest_generation
            && ((keep_urgent && is_urgent_background_state_event(&item.event))
                || item.seq > invalidated_through)
    });
}

fn emit_state_changed_batch_to_webview(app: &AppHandle, events: &[HaStateChangedEvent]) {
    if let (Some(script), Some(window)) =
        (build_state_changed_batch_dispatch_script(events), app.get_webview_window("main"))
    {
        let _ = window.eval(&script);
    }
}

struct CachedRegistries {
    session_id: u64,
    invalidation_seq: u64,
    fetched_at: Instant,
    areas: Value,
    devices: Value,
    entities: Value,
}

#[derive(Default)]
struct RegistryCache {
    active_session_id: u64,
    invalidation_seq: u64,
    cached: Option<CachedRegistries>,
}

enum RegistryLookup {
    Hit { areas: Value, devices: Value, entities: Value },
    Miss { invalidation_seq: u64 },
}

impl RegistryCache {
    fn begin_session(&mut self, session_id: u64) {
        self.active_session_id = session_id;
        self.cached = None;
    }

    fn end_session(&mut self, session_id: u64) {
        if self.active_session_id == session_id {
            self.active_session_id = 0;
            self.cached = None;
        }
    }

    fn invalidate(&mut self) {
        self.invalidation_seq = self.invalidation_seq.wrapping_add(1);
        self.cached = None;
    }

    fn lookup(&self, now: Instant, ttl: Duration) -> RegistryLookup {
        if let Some(entry) = self.cached.as_ref().filter(|e| {
            self.active_session_id != 0
                && e.session_id == self.active_session_id
                && e.invalidation_seq == self.invalidation_seq
                && now.saturating_duration_since(e.fetched_at) < ttl
        }) {
            return RegistryLookup::Hit {
                areas: entry.areas.clone(),
                devices: entry.devices.clone(),
                entities: entry.entities.clone(),
            };
        }
        RegistryLookup::Miss { invalidation_seq: self.invalidation_seq }
    }

    fn store(&mut self, session_id: u64, inv_seq: u64, fetched_at: Instant, areas: Value, devices: Value, entities: Value) {
        if session_id != 0 && self.active_session_id == session_id && self.invalidation_seq == inv_seq {
            self.cached = Some(CachedRegistries {
                session_id, invalidation_seq: inv_seq, fetched_at, areas, devices, entities,
            });
        }
    }
}

struct SessionGuard { cache: Arc<Mutex<RegistryCache>>, session_id: u64 }

impl SessionGuard {
    fn enter(cache: Arc<Mutex<RegistryCache>>, session_id: u64) -> Self {
        if let Ok(mut guard) = cache.lock() { guard.begin_session(session_id); }
        Self { cache, session_id }
    }
}

impl Drop for SessionGuard {
    fn drop(&mut self) {
        if let Ok(mut guard) = self.cache.lock() { guard.end_session(self.session_id); }
    }
}

static NEXT_WS_SESSION_ID: AtomicU64 = AtomicU64::new(1);

fn next_ws_session_id() -> u64 {
    let id = NEXT_WS_SESSION_ID.fetch_add(1, Ordering::Relaxed);
    if id == 0 { NEXT_WS_SESSION_ID.fetch_add(1, Ordering::Relaxed).max(1) } else { id }
}

const MEDIA_ARTWORK_MAX_BYTES: usize = 4 * 1024 * 1024;
const MEDIA_ARTWORK_CACHE_CAPACITY: usize = 24;
const MEDIA_ARTWORK_TIMEOUT_MS: u64 = 8_000;

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HaMediaArtwork { pub mime_type: String, pub data_base64: String }

#[derive(Default)]
struct MediaArtworkCache { entries: std::collections::HashMap<String, HaMediaArtwork>, order: Vec<String> }

impl MediaArtworkCache {
    fn get(&mut self, key: &str) -> Option<HaMediaArtwork> {
        let item = self.entries.get(key)?.clone();
        self.order.retain(|k| k != key);
        self.order.push(key.to_string());
        Some(item)
    }
    fn insert(&mut self, key: String, value: HaMediaArtwork) {
        self.entries.insert(key.clone(), value);
        self.order.retain(|k| k != &key);
        self.order.push(key);
        while self.order.len() > MEDIA_ARTWORK_CACHE_CAPACITY {
            let oldest = self.order.remove(0);
            self.entries.remove(&oldest);
        }
    }
    fn clear(&mut self) { self.entries.clear(); self.order.clear(); }
}

pub(crate) struct HaConnections {
    registration: Mutex<HaRegistration>,
    network_epoch: watch::Sender<u64>,
    power_suspended: watch::Sender<bool>,
    state_events: Mutex<Option<mpsc::Sender<SequencedStateEvent>>>,
    state_event_seq: Arc<AtomicU64>,
    state_events_invalidated_through: Arc<AtomicU64>,
    state_flush_notify: Arc<Notify>,
    artwork_cache: Mutex<MediaArtworkCache>,
}

impl Default for HaConnections {
    fn default() -> Self {
        let (network_epoch, _) = watch::channel(0u64);
        let (power_suspended, _) = watch::channel(false);
        Self {
            registration: Mutex::default(),
            network_epoch,
            power_suspended,
            state_events: Mutex::default(),
            state_event_seq: Arc::new(AtomicU64::new(0)),
            state_events_invalidated_through: Arc::new(AtomicU64::new(0)),
            state_flush_notify: Arc::new(Notify::new()),
            artwork_cache: Mutex::default(),
        }
    }
}

#[derive(Default)]
struct HaRegistration {
    generation: u64,
    current: Option<Arc<HaConnection>>,
}

struct HaConnection {
    generation: u64,
    scope: String,
    cancel: CancellationToken,
    tasks: Arc<RwLock<()>>,
    websocket: Mutex<Option<HaChannel>>,
    registry_cache: Arc<Mutex<RegistryCache>>,
    network_epoch: watch::Sender<u64>,
    power_suspended: watch::Sender<bool>,
    state_events: Option<mpsc::Sender<SequencedStateEvent>>,
    state_event_seq: Arc<AtomicU64>,
    state_events_invalidated_through: Arc<AtomicU64>,
}

impl HaConnection {
    fn invalidate_deferred_state_events_through(&self, seq: u64) {
        self.state_events_invalidated_through
            .fetch_max(seq, Ordering::SeqCst);
    }
}

struct HaTask {
    cancel: CancellationToken,
    connection: Arc<HaConnection>,
    _running: OwnedRwLockReadGuard<()>,
}

impl HaConnections {
    /// Wakes the batched `state_changed` dispatcher so any events deferred while the tray
    /// panel was hidden flush immediately on panel show.
    pub(crate) fn flush_deferred_state_events(&self) {
        self.state_flush_notify.notify_one();
    }

    /// Installs a bounded, coalescing dispatcher for incremental HA `state_changed` events.
    /// Bursts are coalesced per `entity_id` over `STATE_EVENT_BATCH_WINDOW` into a single
    /// `window.eval`, and non-urgent UI updates defer while the panel is hidden until shown.
    pub(crate) fn attach_app_handle(&self, app: AppHandle) {
        let (tx, mut rx) = mpsc::channel::<SequencedStateEvent>(MAX_QUEUED_STATE_EVENTS);
        if let Ok(mut guard) = self.state_events.lock() { *guard = Some(tx); }
        let flush_notify = Arc::clone(&self.state_flush_notify);
        let state_events_invalidated_through = Arc::clone(&self.state_events_invalidated_through);
        tauri::async_runtime::spawn(async move {
            let mut deferred: HashMap<String, SequencedStateEvent> = HashMap::new();
            let mut latest_generation: u64 = 0;

            loop {
                let first_event = if deferred.is_empty() {
                    match rx.recv().await {
                        Some(ev) => Some(ev),
                        None => break,
                    }
                } else {
                    match select(pin!(rx.recv()), pin!(flush_notify.notified())).await {
                        Either::Left((Some(ev), _)) => Some(ev),
                        Either::Left((None, _)) => break,
                        Either::Right(((), _)) => None,
                    }
                };

                let mut batch: HashMap<String, SequencedStateEvent> = HashMap::new();
                if let Some(ev) = first_event {
                    coalesce_active_batch_event(&mut batch, &mut latest_generation, ev);
                    let deadline = Instant::now() + STATE_EVENT_BATCH_WINDOW;
                    while batch.len() < MAX_ACTIVE_STATE_EVENT_BATCH {
                        match select(pin!(rx.recv()), pin!(tokio::time::sleep_until(deadline))).await {
                            Either::Left((Some(next_ev), _)) => {
                                coalesce_active_batch_event(&mut batch, &mut latest_generation, next_ev);
                            }
                            Either::Left((None, _)) => {
                                let invalidated_through =
                                    state_events_invalidated_through.load(Ordering::SeqCst);
                                prune_superseded_state_events(
                                    &mut batch,
                                    latest_generation,
                                    invalidated_through,
                                    true,
                                );
                                if !batch.is_empty() {
                                    let to_send: Vec<HaStateChangedEvent> =
                                        batch.into_values().map(|item| item.event).collect();
                                    emit_state_changed_batch_to_webview(&app, &to_send);
                                }
                                return;
                            }
                            Either::Right(((), _)) => break,
                        }
                    }
                }

                let invalidated_through = state_events_invalidated_through.load(Ordering::SeqCst);
                prune_superseded_state_events(
                    &mut deferred,
                    latest_generation,
                    invalidated_through,
                    false,
                );
                prune_superseded_state_events(
                    &mut batch,
                    latest_generation,
                    invalidated_through,
                    true,
                );
                let panel_visible = app
                    .get_webview_window("main")
                    .and_then(|win| win.is_visible().ok())
                    .unwrap_or(false);

                if panel_visible {
                    for (k, item) in batch {
                        if !deferred.get(&k).is_some_and(|prev| prev.seq > item.seq) {
                            deferred.insert(k, item);
                        }
                    }
                    if !deferred.is_empty() {
                        let to_send: Vec<HaStateChangedEvent> =
                            deferred.drain().map(|(_, item)| item.event).collect();
                        emit_state_changed_batch_to_webview(&app, &to_send);
                    }
                } else {
                    let mut urgent: Vec<HaStateChangedEvent> = Vec::new();
                    for (_, item) in batch {
                        if is_urgent_background_state_event(&item.event) {
                            urgent.push(item.event);
                        } else {
                            coalesce_deferred_state_event(&mut deferred, &mut latest_generation, item);
                        }
                    }
                    if !urgent.is_empty() {
                        emit_state_changed_batch_to_webview(&app, &urgent);
                    }
                }
            }
        });
    }

    #[cfg(test)]
    fn attach_state_event_sender(&self, tx: mpsc::Sender<HaStateChangedEvent>) {
        let (seq_tx, mut seq_rx) = mpsc::channel::<SequencedStateEvent>(MAX_QUEUED_STATE_EVENTS);
        if let Ok(mut guard) = self.state_events.lock() {
            *guard = Some(seq_tx);
        }
        tauri::async_runtime::spawn(async move {
            while let Some(item) = seq_rx.recv().await {
                if tx.send(item.event).await.is_err() {
                    break;
                }
            }
        });
    }

    /// Signals a network topology change or system resume so any active/handshaking
    /// WebSocket drops immediately and reconnect backoff resets to 0.
    pub(crate) fn handle_network_or_resume(&self) {
        self.invalidate_current_registry_cache();
        self.network_epoch.send_modify(|epoch| *epoch = epoch.wrapping_add(1));
    }

    fn invalidate_current_registry_cache(&self) {
        if let Some(conn) = self.registration.lock().ok().and_then(|s| s.current.clone()) {
            if let Ok(mut cache) = conn.registry_cache.lock() { cache.invalidate(); }
        }
    }

    pub(crate) fn set_power_suspended(&self, suspended: bool) {
        let entered_suspend = self.power_suspended.send_if_modified(|cur| {
            if *cur == suspended { false } else { *cur = suspended; true }
        }) && suspended;
        if entered_suspend {
            self.invalidate_current_registry_cache();
        }
    }

    async fn configure(&self, scope: Option<String>) -> Result<u64, String> {
        self.configure_with_timeout(scope, DRAIN_TIMEOUT).await
    }

    async fn configure_with_timeout(
        &self,
        scope: Option<String>,
        drain_timeout: Duration,
    ) -> Result<u64, String> {
        let (generation, retiring) = {
            let mut state = self.registration.lock().map_err(|_| STALE)?;
            state.generation = state.generation.checked_add(1).ok_or(STALE)?;
            let generation = state.generation;
            if let Some(current) = &state.current {
                current.cancel.cancel();
            }
            (generation, state.current.clone())
        };
        if let Some(connection) = retiring {
            // Keep the retiring connection registered until its last task exits.
            // Concurrent configurations wait on the same connection up to `drain_timeout`.
            let _drained = tokio::time::timeout(drain_timeout, connection.tasks.write())
                .await
                .map_err(|_| STILL_DRAINING.to_string())?;
        }
        let mut state = self.registration.lock().map_err(|_| STALE)?;
        if state.generation == generation {
            let network_epoch = self.network_epoch.clone();
            let power_suspended = self.power_suspended.clone();
            let state_events = self.state_events.lock().ok().and_then(|g| g.clone());
            let state_event_seq = Arc::clone(&self.state_event_seq);
            let state_events_invalidated_through = Arc::clone(&self.state_events_invalidated_through);
            state.current = scope.map(|scope| {
                Arc::new(HaConnection {
                    generation,
                    scope,
                    cancel: CancellationToken::new(),
                    tasks: Arc::default(),
                    websocket: Mutex::default(),
                    registry_cache: Arc::default(),
                    network_epoch,
                    power_suspended,
                    state_events,
                    state_event_seq,
                    state_events_invalidated_through,
                })
            });
            if let Ok(mut cache) = self.artwork_cache.lock() { cache.clear(); }
        }
        Ok(generation)
    }

    fn acquire(&self, base_url: &str, generation: u64) -> Result<HaTask, String> {
        let scope = connection_scope(base_url)?;
        let state = self.registration.lock().map_err(|_| STALE)?;
        let current = state.current.as_ref().filter(|current| {
            state.generation == generation
                && current.generation == generation
                && current.scope == scope
        }).ok_or(STALE)?;
        Ok(HaTask {
            cancel: current.cancel.clone(),
            connection: current.clone(),
            _running: current.tasks.clone().try_read_owned().map_err(|_| STALE)?,
        })
    }

    /// Acquires a shared read guard on the active connection's generation without
    /// requiring `base_url` to match `current.scope` and without tearing down the
    /// live WebSocket, caches, or camera proxy. Used for out-of-band primary
    /// reachability probes while actively connected on the remote endpoint.
    fn acquire_generation(&self, generation: u64) -> Result<HaTask, String> {
        let state = self.registration.lock().map_err(|_| STALE)?;
        let current = state.current.as_ref().filter(|current| {
            state.generation == generation && current.generation == generation
        }).ok_or(STALE)?;
        Ok(HaTask {
            cancel: current.cancel.clone(),
            connection: current.clone(),
            _running: current.tasks.clone().try_read_owned().map_err(|_| STALE)?,
        })
    }

    async fn probe_endpoint_for_generation(
        &self,
        base_url: &str,
        token: &str,
        generation: u64,
    ) -> Result<(), String> {
        let task = self.acquire_generation(generation)?;
        let url = endpoint(base_url, token)?;
        let probe = async {
            tokio::time::timeout(
                PROBE_TOTAL_TIMEOUT,
                authenticated_with_timeouts(
                    &url,
                    token,
                    PROBE_CONNECT_TIMEOUT,
                    PROBE_PER_ADDRESS_TIMEOUT,
                    PROBE_HANDSHAKE_TIMEOUT,
                ),
            )
            .await
            .map_err(|_| "Home Assistant connection timed out".to_string())??;
            Ok(())
        };
        task.cancel.run_until_cancelled(probe).await.ok_or(CANCELLED)?
    }
}

fn connection_scope(base_url: &str) -> Result<String, String> {
    let (_, path) = crate::network::parse_ha_endpoint_parts(base_url, false)?;
    let url = reqwest::Url::parse(base_url.trim()).map_err(|_| "Invalid Home Assistant URL")?;
    let prefix = path.strip_suffix("/api/websocket").ok_or("Invalid Home Assistant URL")?;
    Ok(format!("{}{}", url.origin().ascii_serialization(), prefix))
}

#[tauri::command]
pub(crate) async fn ha_set_connection(
    connections: tauri::State<'_, HaConnections>,
    base_url: Option<String>,
) -> Result<u64, String> {
    crate::ha_camera_proxy::shutdown_ha_camera_proxy();
    let scope = base_url.as_deref().map(connection_scope).transpose()?;
    connections.configure(scope).await
}

#[tauri::command]
pub(crate) async fn ha_probe_endpoint(
    connections: tauri::State<'_, HaConnections>,
    base_url: String,
    token: String,
    generation: u64,
) -> Result<(), String> {
    connections
        .probe_endpoint_for_generation(&base_url, &token, generation)
        .await
}

fn describe_connect_io_error(error: &std::io::Error) -> String {
    match error.kind() {
        std::io::ErrorKind::ConnectionRefused => "connection refused".into(),
        std::io::ErrorKind::ConnectionReset => "connection reset".into(),
        std::io::ErrorKind::ConnectionAborted => "connection aborted".into(),
        std::io::ErrorKind::TimedOut => "timed out".into(),
        std::io::ErrorKind::AddrNotAvailable => "address not available".into(),
        std::io::ErrorKind::PermissionDenied => "permission denied".into(),
        _ => error.to_string(),
    }
}

fn format_connect_failures(failures: &[(std::net::SocketAddr, String)], timed_out: bool) -> String {
    if failures.is_empty() {
        if timed_out {
            return "Home Assistant connection timed out".into();
        }
        return "Home Assistant connection failed: no resolved addresses".into();
    }
    let summary = failures
        .iter()
        .map(|(addr, reason)| format!("{addr} ({reason})"))
        .collect::<Vec<_>>()
        .join("; ");
    if timed_out {
        format!("Home Assistant connection timed out after trying {summary}")
    } else {
        format!("Home Assistant connection failed: {summary}")
    }
}

async fn connect_addresses_with_budget<A, F, Fut>(
    addresses: A,
    total_budget: Duration,
    per_address_timeout: Duration,
    mut dial: F,
) -> Result<tokio::net::TcpStream, String>
where
    A: IntoIterator<Item = std::net::SocketAddr>,
    F: FnMut(std::net::SocketAddr) -> Fut,
    Fut: Future<Output = std::io::Result<tokio::net::TcpStream>>,
{
    let deadline = tokio::time::Instant::now() + total_budget;
    let mut failures: Vec<(std::net::SocketAddr, String)> = Vec::new();
    let mut budget_exhausted = false;

    for address in addresses {
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        if remaining.is_zero() {
            budget_exhausted = true;
            break;
        }
        let attempt_timeout = remaining.min(per_address_timeout);
        match tokio::time::timeout(attempt_timeout, dial(address)).await {
            Ok(Ok(stream)) => return Ok(stream),
            Ok(Err(error)) => failures.push((address, describe_connect_io_error(&error))),
            Err(_) => {
                failures.push((address, "timed out".into()));
                if tokio::time::Instant::now() >= deadline {
                    budget_exhausted = true;
                    break;
                }
            }
        }
    }

    Err(format_connect_failures(&failures, budget_exhausted))
}

impl HaTask {
    async fn http<T>(self, request: impl Future<Output = Result<T, String>>) -> Result<T, String> {
        self.cancel.run_until_cancelled(request).await.ok_or(CANCELLED)?
    }

    fn websocket(&self, url: String, token: &str) -> Result<mpsc::Sender<HaRequest>, String> {
        let mut session = self.connection.websocket.lock().map_err(|_| STALE)?;
        if self.cancel.is_cancelled() {
            return Err(CANCELLED.into());
        }
        let token_digest = digest(&SHA256, token.as_bytes());
        if let Some(channel) = session.as_ref() {
            if channel.token_digest.as_ref() != token_digest.as_ref() || channel.url != url {
                return Err(STALE.into());
            }
            return Ok(channel.sender.clone());
        }

        let worker = self.connection.tasks.clone().try_read_owned().map_err(|_| CANCELLED)?;
        let cancel = self.cancel.clone();
        let (sender, receiver) = mpsc::channel(MAX_PENDING);
        let ws_worker = HaWebSocketWorker::for_connection(url.clone(), receiver, &self.connection);
        tauri::async_runtime::spawn(async move {
            let _running = worker;
            let _ = select(pin!(cancel.cancelled()), pin!(ws_worker.run())).await;
        });
        *session = Some(HaChannel { url, token_digest, sender: sender.clone() });
        Ok(sender)
    }
}

#[tauri::command]
pub(crate) async fn ha_http(
    connections: tauri::State<'_, HaConnections>,
    base_url: String,
    generation: u64,
    url: String,
    headers: Option<std::collections::HashMap<String, String>>,
    timeout_ms: Option<u64>,
) -> Result<crate::network::NativeHttpResponse, String> {
    let task = connections.acquire(&base_url, generation)?;
    let scope = connection_scope(&base_url)?;
    task.http(crate::network::native_http_with_scope(
        url, None, headers, None, None, timeout_ms, Some(scope),
    )).await
}

/// SHA-256 of HA scope + artwork path, so `?token=` never enters cache keys or logs.
pub(crate) fn media_artwork_cache_key(scope: &str, artwork_path: &str) -> String {
    let raw = format!("{scope}|{}", artwork_path.trim());
    digest(&SHA256, raw.as_bytes()).as_ref().iter().map(|b| format!("{b:02x}")).collect()
}

/// Enforces same-origin HA `/api/media_player_proxy/` artwork paths (mirrors macOS `MediaArtworkLoader`).
pub(crate) fn resolve_ha_media_artwork_url(base_url: &str, artwork_path: &str) -> Result<(reqwest::Url, String, bool), String> {
    let scope = connection_scope(base_url)?;
    let base_parsed = reqwest::Url::parse(base_url.trim()).map_err(|_| "Invalid Home Assistant URL")?;
    let base_origin = crate::network::url_origin(&base_parsed).ok_or("Invalid Home Assistant URL")?;
    let base_ascii = base_parsed.origin().ascii_serialization();
    let base_prefix = scope.strip_prefix(&base_ascii).unwrap_or("");
    let trimmed = artwork_path.trim();
    if trimmed.is_empty() || trimmed.starts_with("//") || trimmed.contains('\\') || trimmed.contains('#')
        || trimmed.chars().any(|c| c.is_control()) || crate::network::has_bad_url_path(trimmed.split('?').next().unwrap_or("")) {
        return Err("Invalid Home Assistant artwork path".into());
    }
    let resolved = if trimmed.starts_with("http://") || trimmed.starts_with("https://") {
        reqwest::Url::parse(trimmed).map_err(|_| "Invalid Home Assistant artwork URL")?
    } else if trimmed.starts_with('/') {
        let joined = if !base_prefix.is_empty() && trimmed.starts_with(&format!("{base_prefix}/api/media_player_proxy/")) {
            format!("{base_ascii}{trimmed}")
        } else {
            format!("{scope}{trimmed}")
        };
        reqwest::Url::parse(&joined).map_err(|_| "Invalid Home Assistant artwork URL")?
    } else {
        return Err("Home Assistant artwork path must stay on /api/media_player_proxy/".into());
    };
    if !resolved.username().is_empty() || resolved.password().is_some() || resolved.fragment().is_some()
        || crate::network::url_origin(&resolved).as_deref() != Some(base_origin.as_str())
        || crate::network::has_bad_url_path(resolved.path()) {
        return Err("Home Assistant artwork URL must match the configured HA origin".into());
    }
    let target = format!("{}{}", resolved.origin().ascii_serialization(), resolved.path());
    let Some(tail) = target.strip_prefix(&format!("{scope}/api/media_player_proxy/")) else {
        return Err("Home Assistant artwork path must start with /api/media_player_proxy/".into());
    };
    if tail.trim().is_empty() { return Err("Home Assistant artwork path is missing entity segment".into()); }
    let has_entity_token = resolved.query_pairs().any(|(k, v)| k == "token" && !v.is_empty());
    Ok((resolved, scope, has_entity_token))
}

/// Restricts artwork responses to safe raster image types (never SVG/HTML).
pub(crate) fn validate_artwork_mime(content_type: Option<&str>, body: &[u8]) -> Result<String, String> {
    if body.is_empty() { return Err("Home Assistant artwork response is empty".into()); }
    let raw = content_type.and_then(|v| v.split(';').next()).map(|v| v.trim().to_ascii_lowercase()).unwrap_or_default();
    match raw.as_str() {
        "image/jpeg" | "image/jpg" => return Ok("image/jpeg".into()),
        "image/png" | "image/webp" | "image/gif" | "image/avif" => return Ok(raw),
        "" | "application/octet-stream" => {}
        _ => return Err("Unsupported Home Assistant artwork content type".into()),
    }
    if body.starts_with(&[0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A]) { Ok("image/png".into()) }
    else if body.starts_with(&[0xFF, 0xD8, 0xFF]) { Ok("image/jpeg".into()) }
    else if body.starts_with(b"GIF87a") || body.starts_with(b"GIF89a") { Ok("image/gif".into()) }
    else if body.len() >= 12 && &body[..4] == b"RIFF" && &body[8..12] == b"WEBP" { Ok("image/webp".into()) }
    else { Err("Unsupported Home Assistant artwork payload".into()) }
}

#[tauri::command]
pub(crate) async fn ha_media_artwork(
    connections: tauri::State<'_, HaConnections>, base_url: String, generation: u64, token: Option<String>, artwork_path: String,
) -> Result<HaMediaArtwork, String> {
    let task = connections.acquire(&base_url, generation)?;
    let (url, scope, has_entity_token) = resolve_ha_media_artwork_url(&base_url, &artwork_path)?;
    let cache_key = media_artwork_cache_key(&scope, &artwork_path);
    if let Some(hit) = connections.artwork_cache.lock().ok().and_then(|mut c| c.get(&cache_key)) { return Ok(hit); }
    let mut headers = std::collections::HashMap::new();
    if !has_entity_token {
        if let Some(bearer) = token.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
            headers.insert("Authorization".into(), format!("Bearer {bearer}"));
        }
    }
    let resp = task.http(crate::network::native_http_bytes_with_scope(
        url.to_string(), Some("GET".into()), (!headers.is_empty()).then_some(headers), None,
        Some(false), Some(MEDIA_ARTWORK_TIMEOUT_MS), Some(scope), MEDIA_ARTWORK_MAX_BYTES,
    )).await?;
    if !(200..300).contains(&resp.status) { return Err(format!("Home Assistant artwork HTTP {}", resp.status)); }
    let mime_type = validate_artwork_mime(resp.headers.get("content-type").map(String::as_str), &resp.body)?;
    let artwork = HaMediaArtwork { mime_type, data_base64: crate::network::base64_encode(&resp.body) };
    if let Ok(mut cache) = connections.artwork_cache.lock() { cache.insert(cache_key, artwork.clone()); }
    Ok(artwork)
}

fn endpoint(base_url: &str, token: &str) -> Result<String, String> {
    if token.trim().is_empty() {
        return Err("Home Assistant token is required".into());
    }
    websocket_endpoint(base_url, |origin| Ok(crate::allowed_origins_snapshot()?.contains(origin)))
}

fn websocket_endpoint(
    base_url: &str, approved: impl FnOnce(&str) -> Result<bool, String>,
) -> Result<String, String> {
    let (origin, ws_path) = crate::network::parse_ha_endpoint_parts(base_url, false)?;
    if !approved(&origin)? {
        return Err("Home Assistant endpoint has not been approved".into());
    }
    let mut url = reqwest::Url::parse(base_url.trim()).map_err(|_| "Invalid Home Assistant URL")?;
    let scheme = if url.scheme() == "https" { "wss" } else { "ws" };
    url.set_scheme(scheme)
        .map_err(|_| "Invalid Home Assistant URL")?;
    url.set_path(&ws_path);
    Ok(url.to_string())
}

const MAX_PENDING: usize = 32;
const REQUEST_TIMEOUT: Duration = Duration::from_secs(15);
const CALL_TIMEOUT: Duration = Duration::from_secs(35);
const PING_INTERVAL: Duration = Duration::from_secs(25);
const PONG_TIMEOUT: Duration = Duration::from_secs(3);
const FAST_BACKOFF_WAIT_LIMIT: Duration = Duration::from_secs(10);
const USER_RECONNECT_BYPASS_INTERVAL: Duration = Duration::from_secs(5);
const REQUEST_TIMED_OUT: &str = "Home Assistant request timed out";
const PING_TIMED_OUT: &str = "Home Assistant ping timed out";
const NETWORK_CHANGED: &str = "Home Assistant network changed";
const BACKING_OFF: &str = "Home Assistant reconnect backing off";

#[derive(Clone, Copy)]
struct WebSocketTimings {
    ping_interval: Duration,
    pong_timeout: Duration,
    fast_backoff_wait_limit: Duration,
}

impl Default for WebSocketTimings {
    fn default() -> Self {
        Self {
            ping_interval: PING_INTERVAL,
            pong_timeout: PONG_TIMEOUT,
            fast_backoff_wait_limit: FAST_BACKOFF_WAIT_LIMIT,
        }
    }
}

#[derive(Debug, PartialEq, Eq)]
enum ReconnectDecision {
    Wait,
    Bypass,
    Reject,
}

fn reconnect_decision(
    remaining: Duration,
    fast_wait_limit: Duration,
    user_initiated: bool,
    since_last_bypass: Option<Duration>,
) -> ReconnectDecision {
    if remaining <= fast_wait_limit {
        ReconnectDecision::Wait
    } else if user_initiated
        && since_last_bypass.is_none_or(|elapsed| elapsed >= USER_RECONNECT_BYPASS_INTERVAL)
    {
        ReconnectDecision::Bypass
    } else {
        ReconnectDecision::Reject
    }
}

fn jitter_unit_now() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .subsec_nanos() as f64
        / 1_000_000_000.0
}

struct HaChannel {
    url: String,
    token_digest: ring::digest::Digest,
    sender: mpsc::Sender<HaRequest>,
}

struct HaReply {
    value: Value,
    session_id: u64,
    state_event_seq: u64,
}

type Reply = oneshot::Sender<Result<HaReply, String>>;

struct HaRequest {
    packet: Value,
    token: String,
    user_initiated: bool,
    reply: Reply,
}

struct InFlight {
    deadline: Instant,
    reply: Reply,
}

async fn authenticated(url: &str, token: &str) -> Result<Socket, String> {
    authenticated_with_timeouts(
        url,
        token,
        CONNECT_TOTAL_TIMEOUT,
        CONNECT_PER_ADDRESS_TIMEOUT,
        REQUEST_TIMEOUT,
    )
    .await
}

async fn authenticated_with_timeouts(
    url: &str,
    token: &str,
    connect_total: Duration,
    connect_per_address: Duration,
    handshake_timeout: Duration,
) -> Result<Socket, String> {
    let parsed = reqwest::Url::parse(url).map_err(|_| "Invalid Home Assistant URL")?;
    let host = parsed.host_str().ok_or("Invalid Home Assistant host")?
        .trim_start_matches('[').trim_end_matches(']');
    let port = parsed.port_or_known_default().ok_or("Invalid Home Assistant port")?;
    let deadline = Instant::now() + connect_total;
    let addresses = tokio::time::timeout_at(deadline, tokio::net::lookup_host((host, port)))
        .await
        .map_err(|_| "Home Assistant address lookup timed out")?
        .map_err(|_| "Home Assistant address lookup failed")?;
    let addresses = crate::network::EndpointAddressPolicy::for_endpoint(host, port, parsed.scheme())
        .validate(addresses)
        .map_err(|error| error.to_string())?;
    let tcp = connect_addresses_with_budget(
        addresses,
        deadline.saturating_duration_since(Instant::now()),
        connect_per_address,
        tokio::net::TcpStream::connect,
    ).await?;
    let tls_host = (parsed.scheme() == "wss").then_some(host);
    tokio::time::timeout(handshake_timeout, async {
        let mut socket = Socket::upgrade(url, tls_host, tcp).await?;
        if auth_packet(&mut socket).await?["type"] != "auth_required" {
            return Err("Home Assistant authentication handshake failed".into());
        }
        send_packet(&mut socket, json!({"type":"auth", "access_token":token})).await?;
        if auth_packet(&mut socket).await?["type"] != "auth_ok" {
            return Err("Home Assistant authentication rejected".into());
        }
        Ok(socket)
    }).await.map_err(|_| "Home Assistant handshake timed out")?
}

async fn auth_packet(socket: &mut Socket) -> Result<Value, String> {
    for _ in 0..64 {
        if let Message::Text(text) = socket.read().await? {
            return serde_json::from_str(&text).map_err(|_| "Invalid Home Assistant response".into());
        }
    }
    Err("Home Assistant sent too many control frames".into())
}

async fn send_packet(socket: &mut Socket, packet: Value) -> Result<(), String> {
    socket.send(Message::Text(packet.to_string().into())).await
}

enum ServeOutcome {
    Shutdown,
    Disconnected,
    NetworkReset,
    Suspended,
}

async fn wait_for_suspend(rx: &mut watch::Receiver<bool>) -> bool {
    if *rx.borrow_and_update() {
        return true;
    }
    loop {
        if rx.changed().await.is_err() {
            return false;
        }
        if *rx.borrow_and_update() {
            return true;
        }
    }
}

struct HaWebSocketWorker {
    url: String,
    requests: mpsc::Receiver<HaRequest>,
    network_epoch: watch::Receiver<u64>,
    seen_epoch: u64,
    power_suspended: watch::Receiver<bool>,
    was_suspended: bool,
    registry_cache: Arc<Mutex<RegistryCache>>,
    generation: u64,
    state_events: Option<mpsc::Sender<SequencedStateEvent>>,
    state_event_seq: Arc<AtomicU64>,
    timings: WebSocketTimings,
    backoff: ReconnectBackoff,
}

impl HaWebSocketWorker {
    fn for_connection(
        url: String,
        requests: mpsc::Receiver<HaRequest>,
        connection: &HaConnection,
    ) -> Self {
        let mut network_epoch = connection.network_epoch.subscribe();
        let mut power_suspended = connection.power_suspended.subscribe();
        let seen_epoch = *network_epoch.borrow_and_update();
        let was_suspended = *power_suspended.borrow_and_update();
        Self {
            url,
            requests,
            network_epoch,
            seen_epoch,
            power_suspended,
            was_suspended,
            registry_cache: connection.registry_cache.clone(),
            generation: connection.generation,
            state_events: connection.state_events.clone(),
            state_event_seq: Arc::clone(&connection.state_event_seq),
            timings: WebSocketTimings::default(),
            backoff: ReconnectBackoff::new(std::time::Instant::now()),
        }
    }

    async fn run(mut self) {
        let mut last_bypass: Option<std::time::Instant> = None;

        enum IdleWake {
            Request(HaRequest),
            NetworkChanged,
            PowerChanged,
            Shutdown,
        }

        loop {
            let wake = {
                let next_req = pin!(self.requests.recv());
                let net_chg = pin!(self.network_epoch.changed());
                let pwr_chg = pin!(self.power_suspended.changed());
                match select(next_req, select(net_chg, pwr_chg)).await {
                    Either::Left((Some(req), _)) => IdleWake::Request(req),
                    Either::Left((None, _)) => IdleWake::Shutdown,
                    Either::Right((Either::Left((Ok(()), _)), _)) => IdleWake::NetworkChanged,
                    Either::Right((Either::Left((Err(_), _)), _)) => IdleWake::Shutdown,
                    Either::Right((Either::Right((Ok(()), _)), _)) => IdleWake::PowerChanged,
                    Either::Right((Either::Right((Err(_), _)), _)) => IdleWake::Shutdown,
                }
            };
            let first = match wake {
                IdleWake::Request(req) => req,
                IdleWake::NetworkChanged => {
                    self.seen_epoch = *self.network_epoch.borrow_and_update();
                    self.backoff.reset(std::time::Instant::now());
                    continue;
                }
                IdleWake::PowerChanged => {
                    let suspended = *self.power_suspended.borrow_and_update();
                    if !suspended {
                        self.backoff.reset(std::time::Instant::now());
                    }
                    self.was_suspended = suspended;
                    continue;
                }
                IdleWake::Shutdown => return,
            };

            if first.reply.is_closed() {
                continue;
            }
            let power_changed = self.power_suspended.has_changed().unwrap_or(false);
            let suspended = *self.power_suspended.borrow_and_update();
            if (self.was_suspended || power_changed) && !suspended {
                self.backoff.reset(std::time::Instant::now());
            }
            self.was_suspended = suspended;
            if suspended {
                let _ = first.reply.send(Err(SUSPENDED.into()));
                continue;
            }
            if *self.network_epoch.borrow() != self.seen_epoch {
                self.seen_epoch = *self.network_epoch.borrow_and_update();
                self.backoff.reset(std::time::Instant::now());
            }

            let now = std::time::Instant::now();
            let remaining = self.backoff.remaining(now);
            let decision = reconnect_decision(
                remaining,
                self.timings.fast_backoff_wait_limit,
                first.user_initiated,
                last_bypass.map(|last| now.saturating_duration_since(last)),
            );
            if decision == ReconnectDecision::Reject {
                let _ = first.reply.send(Err(BACKING_OFF.into()));
                continue;
            }
            if decision == ReconnectDecision::Wait && !remaining.is_zero() {
                enum BackoffWake {
                    Ready,
                    NetworkChanged,
                    Suspended,
                    Shutdown,
                }
                let wake_at = Instant::from_std(self.backoff.ready_at());
                let backoff_wake = match select(
                    pin!(tokio::time::sleep_until(wake_at)),
                    select(
                        pin!(self.network_epoch.changed()),
                        pin!(wait_for_suspend(&mut self.power_suspended)),
                    ),
                )
                .await
                {
                    Either::Left(_) => BackoffWake::Ready,
                    Either::Right((Either::Left((Ok(()), _)), _)) => BackoffWake::NetworkChanged,
                    Either::Right((Either::Left((Err(_), _)), _)) => BackoffWake::Shutdown,
                    Either::Right((Either::Right((true, _)), _)) => BackoffWake::Suspended,
                    Either::Right((Either::Right((false, _)), _)) => BackoffWake::Shutdown,
                };
                match backoff_wake {
                    BackoffWake::Ready => {}
                    BackoffWake::NetworkChanged => {
                        self.seen_epoch = *self.network_epoch.borrow_and_update();
                        self.backoff.reset(std::time::Instant::now());
                    }
                    BackoffWake::Suspended => {
                        self.was_suspended = true;
                        self.backoff.reset(std::time::Instant::now());
                        let _ = first.reply.send(Err(SUSPENDED.into()));
                        continue;
                    }
                    BackoffWake::Shutdown => return,
                }
            }
            if first.reply.is_closed() {
                continue;
            }

            if decision == ReconnectDecision::Bypass {
                last_bypass = Some(std::time::Instant::now());
            }

            enum DialOutcome {
                Result(Result<Socket, String>),
                NetworkReset,
                Suspended,
                Shutdown,
            }

            let dial_outcome = {
                let auth = pin!(authenticated(&self.url, &first.token));
                let net_chg = pin!(self.network_epoch.changed());
                let pwr_susp = pin!(wait_for_suspend(&mut self.power_suspended));
                match select(auth, select(net_chg, pwr_susp)).await {
                    Either::Left((result, _)) => DialOutcome::Result(result),
                    Either::Right((Either::Left((Ok(()), _)), _)) => DialOutcome::NetworkReset,
                    Either::Right((Either::Left((Err(_), _)), _)) => DialOutcome::Shutdown,
                    Either::Right((Either::Right((true, _)), _)) => DialOutcome::Suspended,
                    Either::Right((Either::Right((false, _)), _)) => DialOutcome::Shutdown,
                }
            };

            match dial_outcome {
                DialOutcome::Shutdown => return,
                DialOutcome::NetworkReset => {
                    self.seen_epoch = *self.network_epoch.borrow_and_update();
                    self.backoff.reset(std::time::Instant::now());
                    let _ = first.reply.send(Err(NETWORK_CHANGED.into()));
                }
                DialOutcome::Suspended => {
                    self.was_suspended = true;
                    self.backoff.reset(std::time::Instant::now());
                    let _ = first.reply.send(Err(SUSPENDED.into()));
                }
                DialOutcome::Result(Ok(socket)) => match self.serve(socket, first).await {
                    ServeOutcome::Shutdown => return,
                    ServeOutcome::NetworkReset => {
                        self.backoff.reset(std::time::Instant::now());
                    }
                    ServeOutcome::Suspended => {
                        self.was_suspended = true;
                        self.backoff.reset(std::time::Instant::now());
                    }
                    ServeOutcome::Disconnected => {
                        self.backoff.record_failure(std::time::Instant::now(), jitter_unit_now());
                    }
                },
                DialOutcome::Result(Err(error)) => {
                    let _ = first.reply.send(Err(error));
                    if decision != ReconnectDecision::Bypass {
                        self.backoff.record_failure(std::time::Instant::now(), jitter_unit_now());
                    }
                }
            }
        }
    }
}

async fn write_request(
    socket: &mut Socket,
    id: u64,
    mut request: HaRequest,
) -> Result<Option<InFlight>, String> {
    if request.reply.is_closed() {
        return Ok(None);
    }
    request.packet["id"] = json!(id);
    let deadline = Instant::now() + REQUEST_TIMEOUT;
    let result = tokio::time::timeout_at(deadline, send_packet(socket, request.packet)).await;
    let error = match result {
        Ok(Ok(())) => return Ok(Some(InFlight { deadline, reply: request.reply })),
        Ok(Err(error)) => error,
        Err(_) => REQUEST_TIMED_OUT.into(),
    };
    let _ = request.reply.send(Err(error.clone()));
    Err(error)
}

fn command_result(packet: Value) -> Option<(u64, Result<Value, String>)> {
    if packet["type"] != "result" {
        return None;
    }
    let id = packet["id"].as_u64()?;
    let result = if packet["success"] == true {
        Ok(packet["result"].clone())
    } else {
        Err("Home Assistant request failed".into())
    };
    Some((id, result))
}

#[derive(Clone, Copy)]
enum TimerAction {
    RequestTimedOut,
    SendPing,
    PongTimedOut,
}

enum SocketEvent {
    NetworkChanged(bool),
    PowerSuspended(bool),
    Timer(TimerAction),
    Request(Option<HaRequest>),
    Message(Result<Message, String>),
}

fn fail_outstanding(outstanding: BTreeMap<u64, InFlight>, failure: &str) {
    for (_, sent) in outstanding {
        let _ = sent.reply.send(Err(failure.to_string()));
    }
}

impl HaWebSocketWorker {
    async fn serve(&mut self, mut socket: Socket, first: HaRequest) -> ServeOutcome {
        let session_id = next_ws_session_id();
        let _session_guard = SessionGuard::enter(self.registry_cache.clone(), session_id);
        let mut outstanding = BTreeMap::new();
        let mut id = 1u64;
        let mut last_activity = Instant::now();
        let mut pending_ping: Option<(u64, Instant)> = None;

        match write_request(&mut socket, id, first).await {
            Ok(Some(sent)) => {
                outstanding.insert(id, sent);
            }
            Ok(None) => {}
            Err(_) => return ServeOutcome::Disconnected,
        }
        let sub_types: &[&str] = if self.state_events.is_some() {
            &[
                "area_registry_updated",
                "device_registry_updated",
                "entity_registry_updated",
                "state_changed",
            ]
        } else {
            &[
                "area_registry_updated",
                "device_registry_updated",
                "entity_registry_updated",
            ]
        };
        for event_type in sub_types {
            id += 1;
            let packet = json!({
                "id": id,
                "type": "subscribe_events",
                "event_type": event_type,
            });
            let deadline = Instant::now() + REQUEST_TIMEOUT;
            match tokio::time::timeout_at(deadline, send_packet(&mut socket, packet)).await {
                Ok(Ok(())) => {}
                Ok(Err(error)) => {
                    fail_outstanding(outstanding, &error);
                    return ServeOutcome::Disconnected;
                }
                Err(_) => {
                    fail_outstanding(outstanding, REQUEST_TIMED_OUT);
                    return ServeOutcome::Disconnected;
                }
            }
        }
        let (failure, outcome) = loop {
            let req_deadline = outstanding.first_key_value().map(|(_, sent)| sent.deadline);
            let (timer_at, timer_action) = match (req_deadline, pending_ping) {
                (Some(req_at), Some((_, pong_at))) if req_at <= pong_at => {
                    (req_at, TimerAction::RequestTimedOut)
                }
                (_, Some((_, pong_at))) => (pong_at, TimerAction::PongTimedOut),
                (Some(req_at), None) if req_at <= last_activity + self.timings.ping_interval => {
                    (req_at, TimerAction::RequestTimedOut)
                }
                (_, None) => (last_activity + self.timings.ping_interval, TimerAction::SendPing),
            };
            let can_accept = outstanding.len() < MAX_PENDING;
            let event = {
                let requests = &mut self.requests;
                let outgoing = async move {
                    if can_accept {
                        requests.recv().await
                    } else {
                        pending::<Option<HaRequest>>().await
                    }
                };
                let network = pin!(self.network_epoch.changed());
                let power = pin!(wait_for_suspend(&mut self.power_suspended));
                let timer = pin!(tokio::time::sleep_until(timer_at));
                let outgoing = pin!(outgoing);
                let incoming = pin!(socket.read());
                let lifecycle = select(network, power);
                let control = select(lifecycle, timer);
                let io = select(outgoing, incoming);
                match select(control, io).await {
                    Either::Left((Either::Left((Either::Left((changed, _)), _)), _)) => {
                        SocketEvent::NetworkChanged(changed.is_ok())
                    }
                    Either::Left((Either::Left((Either::Right((suspended, _)), _)), _)) => {
                        SocketEvent::PowerSuspended(suspended)
                    }
                    Either::Left((Either::Right(_), _)) => SocketEvent::Timer(timer_action),
                    Either::Right((Either::Left((request, _)), _)) => SocketEvent::Request(request),
                    Either::Right((Either::Right((message, _)), _)) => SocketEvent::Message(message),
                }
            };
            match event {
                SocketEvent::NetworkChanged(true) => {
                    self.seen_epoch = *self.network_epoch.borrow_and_update();
                    break (NETWORK_CHANGED.to_string(), ServeOutcome::NetworkReset);
                }
                SocketEvent::NetworkChanged(false) => {
                    break (CANCELLED.to_string(), ServeOutcome::Shutdown);
                }
                SocketEvent::PowerSuspended(true) => {
                    break (SUSPENDED.to_string(), ServeOutcome::Suspended);
                }
                SocketEvent::PowerSuspended(false) => {
                    break (CANCELLED.to_string(), ServeOutcome::Shutdown);
                }
                SocketEvent::Timer(TimerAction::RequestTimedOut) => {
                    break (REQUEST_TIMED_OUT.to_string(), ServeOutcome::Disconnected);
                }
                SocketEvent::Timer(TimerAction::PongTimedOut) => {
                    break (PING_TIMED_OUT.to_string(), ServeOutcome::Disconnected);
                }
                SocketEvent::Timer(TimerAction::SendPing) => {
                    id += 1;
                    let ping_id = id;
                    let pong_deadline = Instant::now() + self.timings.pong_timeout;
                    match tokio::time::timeout_at(
                        pong_deadline,
                        send_packet(&mut socket, json!({"id": ping_id, "type": "ping"})),
                    )
                    .await
                    {
                        Ok(Ok(())) => {
                            pending_ping = Some((ping_id, pong_deadline));
                        }
                        Ok(Err(error)) => break (error, ServeOutcome::Disconnected),
                        Err(_) => break (PING_TIMED_OUT.to_string(), ServeOutcome::Disconnected),
                    }
                }
                SocketEvent::Request(None) => return ServeOutcome::Shutdown,
                SocketEvent::Request(Some(request)) => {
                    id += 1;
                    match write_request(&mut socket, id, request).await {
                        Ok(Some(sent)) => {
                            outstanding.insert(id, sent);
                        }
                        Ok(None) => {}
                        Err(error) => break (error, ServeOutcome::Disconnected),
                    }
                }
                SocketEvent::Message(Ok(Message::Text(text))) => {
                    last_activity = Instant::now();
                    let Ok(packet) = serde_json::from_str::<Value>(&text) else {
                        break ("Invalid Home Assistant response".into(), ServeOutcome::Disconnected);
                    };
                    if packet["type"] == "pong" {
                        if pending_ping.is_some_and(|(pid, _)| packet["id"].as_u64() == Some(pid)) {
                            pending_ping = None;
                        }
                        continue;
                    }
                    if let Some(ws_event) = parse_ha_ws_event(&packet, self.generation) {
                        match ws_event {
                            HaWsEvent::StateChanged(state_event) => {
                                let seq = self.state_event_seq.fetch_add(1, Ordering::SeqCst) + 1;
                                if let Some(tx) = &self.state_events {
                                    let _ = tx.try_send(SequencedStateEvent { seq, event: state_event });
                                }
                            }
                            HaWsEvent::RegistryUpdated => {
                                if let Ok(mut cache) = self.registry_cache.lock() {
                                    cache.invalidate();
                                }
                            }
                        }
                        continue;
                    }
                    if let Some((reply_id, result)) = command_result(packet) {
                        if let Some(sent) = outstanding.remove(&reply_id) {
                            self.backoff.reset(std::time::Instant::now());
                            let state_event_seq = self.state_event_seq.load(Ordering::SeqCst);
                            let _ = sent.reply.send(result.map(|value| HaReply {
                                value,
                                session_id,
                                state_event_seq,
                            }));
                        }
                    }
                }
                SocketEvent::Message(Ok(Message::Pong(_))) => {
                    last_activity = Instant::now();
                }
                SocketEvent::Message(Err(error)) => break (error, ServeOutcome::Disconnected),
                SocketEvent::Message(Ok(_)) => {}
            }
        };
        // Commands already written may have taken effect. Fail their callers without replaying them.
        fail_outstanding(outstanding, &failure);
        outcome
    }
}

impl HaTask {
    async fn request_with_session(
        &self,
        sender: &mpsc::Sender<HaRequest>,
        token: &str,
        packet: Value,
        user_initiated: bool,
    ) -> Result<HaReply, String> {
        let (reply, response) = oneshot::channel();
        let request = async {
            sender.send(HaRequest {
                packet,
                token: token.to_owned(),
                user_initiated,
                reply,
            }).await
                .map_err(|_| CANCELLED)?;
            response.await.map_err(|_| CANCELLED)?
        };
        self.cancel.run_until_cancelled(tokio::time::timeout(CALL_TIMEOUT, request)).await
            .ok_or(CANCELLED)?
            .map_err(|_| REQUEST_TIMED_OUT)?
    }

    async fn request(
        &self,
        sender: &mpsc::Sender<HaRequest>,
        token: &str,
        packet: Value,
        user_initiated: bool,
    ) -> Result<Value, String> {
        self.request_with_session(sender, token, packet, user_initiated)
            .await
            .map(|reply| reply.value)
    }

    async fn snapshot(&self, url: String, token: &str, user_initiated: bool) -> Result<HaSnapshot, String> {
        let sender = self.websocket(url, token)?;
        let lookup = self.connection.registry_cache.lock()
            .map(|c| c.lookup(Instant::now(), REGISTRY_CACHE_TTL))
            .unwrap_or(RegistryLookup::Miss { invalidation_seq: 0 });
        match lookup {
            RegistryLookup::Hit { areas, devices, entities } => {
                let states = self.request_with_session(&sender, token, json!({"type": "get_states"}), user_initiated).await?;
                self.connection.invalidate_deferred_state_events_through(states.state_event_seq);
                Ok(HaSnapshot { areas, devices, entities, states: states.value })
            }
            RegistryLookup::Miss { invalidation_seq } => {
                let (areas, devices, entities, states) = try_join4(
                    self.request_with_session(&sender, token, json!({"type": "config/area_registry/list"}), user_initiated),
                    self.request_with_session(&sender, token, json!({"type": "config/device_registry/list"}), false),
                    self.request_with_session(&sender, token, json!({"type": "config/entity_registry/list"}), false),
                    self.request_with_session(&sender, token, json!({"type": "get_states"}), false),
                ).await?;
                if areas.session_id == devices.session_id && devices.session_id == entities.session_id {
                    if let Ok(mut cache) = self.connection.registry_cache.lock() {
                        cache.store(
                            areas.session_id, invalidation_seq, Instant::now(),
                            areas.value.clone(), devices.value.clone(), entities.value.clone(),
                        );
                    }
                }
                self.connection.invalidate_deferred_state_events_through(states.state_event_seq);
                Ok(HaSnapshot { areas: areas.value, devices: devices.value, entities: entities.value, states: states.value })
            }
        }
    }

    async fn execute(
        &self,
        url: String,
        token: &str,
        command: HaServiceCall,
        user_initiated: bool,
    ) -> Result<(), String> {
        let sender = self.websocket(url, token)?;
        self.request(&sender, token, json!({
            "type":"call_service", "domain":command.domain, "service":command.service,
            "target":{"entity_id":command.entity_id}, "service_data":command.data
        }), user_initiated).await?;
        Ok(())
    }
}

fn validate_call(command: &HaServiceCall) -> Result<(), String> {
    let allowed: &[(&str, &[&str])] = &[
        ("light", &["turn_on", "turn_off"]),
        (
            "climate",
            &[
                "set_hvac_mode",
                "set_temperature",
                "set_fan_mode",
                "set_swing_mode",
            ],
        ),
        (
            "cover",
            &[
                "open_cover",
                "close_cover",
                "stop_cover",
                "set_cover_position",
            ],
        ),
        (
            "fan",
            &[
                "turn_on",
                "turn_off",
                "set_percentage",
                "set_preset_mode",
                "oscillate",
            ],
        ),
        ("switch", &["turn_on", "turn_off"]),
        ("input_boolean", &["turn_on", "turn_off"]),
        ("button", &["press"]),
        ("camera", &["turn_on", "turn_off"]),
        ("select", &["select_option"]),
        ("number", &["set_value"]),
        (
            "humidifier",
            &["turn_on", "turn_off", "set_humidity", "set_mode"],
        ),
        (
            "water_heater",
            &[
                "turn_on",
                "turn_off",
                "set_temperature",
                "set_operation_mode",
            ],
        ),
        (
            "valve",
            &[
                "open_valve",
                "close_valve",
                "stop_valve",
                "set_valve_position",
            ],
        ),
        (
            "media_player",
            &[
                "turn_on",
                "turn_off",
                "media_play_pause",
                "media_next_track",
                "media_previous_track",
                "media_seek",
                "volume_set",
                "volume_mute",
                "select_source",
            ],
        ),
        ("remote", &["send_command"]),
        ("vacuum", &["start", "pause", "return_to_base"]),
        ("scene", &["turn_on"]),
        ("script", &["turn_on"]),
    ];
    if !allowed.iter().any(|(domain, services)| {
        *domain == command.domain && services.contains(&command.service.as_str())
    }) || !command
        .entity_id
        .starts_with(&format!("{}.", command.domain))
        || command.entity_id.len() <= command.domain.len() + 1
        || !command.entity_id.chars().all(|character| {
            character.is_ascii_alphanumeric() || character == '_' || character == '.'
        })
    {
        return Err("Home Assistant service is not allowed".into());
    }
    let keys: &[&str] = match (command.domain.as_str(), command.service.as_str()) {
        ("light", "turn_on") => &["brightness_pct", "color_temp_kelvin", "effect"],
        ("climate", "set_hvac_mode") => &["hvac_mode"],
        ("climate", "set_temperature") => &["temperature"],
        ("climate", "set_fan_mode") => &["fan_mode"],
        ("climate", "set_swing_mode") => &["swing_mode"],
        ("cover", "set_cover_position") => &["position"],
        ("fan", "set_percentage") => &["percentage"],
        ("fan", "set_preset_mode") => &["preset_mode"],
        ("fan", "oscillate") => &["oscillating"],
        ("select", "select_option") => &["option"],
        ("number", "set_value") => &["value"],
        ("humidifier", "set_humidity") => &["humidity"],
        ("humidifier", "set_mode") => &["mode"],
        ("water_heater", "set_temperature") => &["temperature"],
        ("water_heater", "set_operation_mode") => &["operation_mode"],
        ("valve", "set_valve_position") => &["position"],
        ("media_player", "volume_set") => &["volume_level"],
        ("media_player", "volume_mute") => &["is_volume_muted"],
        ("media_player", "select_source") => &["source"],
        ("media_player", "media_seek") => &["seek_position"],
        ("remote", "send_command") => &["command"],
        _ => &[],
    };
    if command.data.keys().any(|key| !keys.contains(&key.as_str())) {
        return Err("Home Assistant service data is not allowed".into());
    }
    Ok(())
}

#[tauri::command]
pub(crate) async fn ha_verify_onboarding(
    window: tauri::WebviewWindow,
    connections: tauri::State<'_, HaConnections>,
    base_url: String,
    token: String,
    proof: String,
) -> Result<HaSnapshot, String> {
    if token.trim().is_empty() || proof.len() != 36 {
        return Err("Home Assistant token and verification proof are required".into());
    }
    let candidate = base_url.clone();
    let approved = tauri::async_runtime::spawn_blocking(move || {
        crate::network::confirm_onboarding_origin(&window, &candidate)
    }).await.map_err(|error| error.to_string())??;
    let url = websocket_endpoint(&base_url, |origin| Ok(origin == approved))?;

    // The candidate gets a read-only task with no live registration or event sink.
    let cancel = CancellationToken::new();
    let _cancel_on_exit = cancel.clone().drop_guard();
    let connection = Arc::new(HaConnection {
        scope: connection_scope(&base_url)?,
        generation: 0,
        cancel: cancel.clone(),
        tasks: Arc::default(),
        websocket: Mutex::default(),
        registry_cache: Arc::default(),
        network_epoch: connections.network_epoch.clone(),
        power_suspended: connections.power_suspended.clone(),
        state_events: None,
        state_event_seq: Arc::new(AtomicU64::new(0)),
        state_events_invalidated_through: Arc::new(AtomicU64::new(0)),
    });
    let task = HaTask {
        _running: connection.tasks.clone().try_read_owned().map_err(|_| STALE)?,
        connection,
        cancel,
    };
    let snapshot = task.snapshot(url, &token, true).await?;
    crate::network::remember_verified_onboarding_origin(approved, proof);
    Ok(snapshot)
}

#[tauri::command]
pub(crate) async fn ha_snapshot(
    connections: tauri::State<'_, HaConnections>,
    base_url: String,
    generation: u64,
    token: String,
    user_initiated: Option<bool>,
) -> Result<HaSnapshot, String> {
    let user_initiated = user_initiated.unwrap_or_default();
    if user_initiated {
        connections.set_power_suspended(false);
    }
    let task = connections.acquire(&base_url, generation)?;
    task.snapshot(endpoint(&base_url, &token)?, &token, user_initiated).await
}

#[tauri::command]
pub(crate) async fn ha_execute(
    connections: tauri::State<'_, HaConnections>,
    base_url: String,
    generation: u64,
    token: String,
    command: HaServiceCall,
    user_initiated: Option<bool>,
) -> Result<(), String> {
    let user_initiated = user_initiated.unwrap_or_default();
    if user_initiated {
        connections.set_power_suspended(false);
    }
    let task = connections.acquire(&base_url, generation)?;
    validate_call(&command)?;
    task.execute(endpoint(&base_url, &token)?, &token, command, user_initiated).await
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpStream;
    use tungstenite::WebSocket;
    #[test]
    fn authenticates_to_an_explicit_loopback_websocket() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let server = std::thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            stream.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
            let mut socket = tungstenite::accept(stream).unwrap();
            send_fixture(&mut socket, "auth_required");
            let message = socket.read().unwrap();
            let auth: Value = serde_json::from_str(message.to_text().unwrap()).unwrap();
            assert_eq!(auth, json!({"type": "auth", "access_token": "fixture-token"}));
            send_fixture(&mut socket, "auth_ok");
        });
        let result = tauri::async_runtime::block_on(authenticated(
            &format!("ws://{addr}/api/websocket"),
            "fixture-token",
        ));
        assert!(result.is_ok());
        server.join().unwrap();
    }

    #[test]
    fn short_backoff_uses_the_normal_wait_even_for_user_requests() {
        for user_initiated in [false, true] {
            assert_eq!(
                reconnect_decision(
                    FAST_BACKOFF_WAIT_LIMIT,
                    FAST_BACKOFF_WAIT_LIMIT,
                    user_initiated,
                    None,
                ),
                ReconnectDecision::Wait,
            );
        }
    }

    #[test]
    fn only_user_requests_can_bypass_long_backoff_once_per_interval() {
        let remaining = FAST_BACKOFF_WAIT_LIMIT + Duration::from_millis(1);
        for (user_initiated, elapsed, decision) in [
            (false, None, ReconnectDecision::Reject),
            (true, None, ReconnectDecision::Bypass),
            (true, Some(Duration::from_millis(4999)), ReconnectDecision::Reject),
            (true, Some(Duration::from_secs(5)), ReconnectDecision::Bypass),
        ] {
            assert_eq!(
                reconnect_decision(remaining, FAST_BACKOFF_WAIT_LIMIT, user_initiated, elapsed),
                decision,
            );
        }
    }

    #[test]
    fn rejects_missing_tokens_and_non_http_origins() {
        assert!(endpoint("http://localhost:8123", "").is_err());
        assert!(endpoint("file:///tmp/ha", "example").is_err());
        assert!(endpoint("ws://localhost:8123", "example").is_err());
        assert!(endpoint("http://localhost:8123", "example").is_err());
    }
    #[test]
    fn restricts_service_commands_and_target_overrides() {
        let mut call = HaServiceCall {
            domain: "light".into(),
            service: "turn_on".into(),
            entity_id: "light.study".into(),
            data: Default::default(),
        };
        assert!(validate_call(&call).is_ok());
        call.service = "delete".into();
        assert!(validate_call(&call).is_err());
        call.service = "turn_on".into();
        call.data.insert("entity_id".into(), json!("all"));
        assert!(validate_call(&call).is_err());
    }

    #[test]
    fn allows_number_set_value_for_fridge_targets() {
        let mut call = HaServiceCall {
            domain: "number".into(),
            service: "set_value".into(),
            entity_id: "number.fridge_target_temperature_p_3".into(),
            data: Default::default(),
        };
        call.data.insert("value".into(), json!(4));
        assert!(validate_call(&call).is_ok());
        call.data.insert("entity_id".into(), json!("all"));
        assert!(validate_call(&call).is_err());
    }

    #[test]
    fn allows_media_player_volume_set_for_speakers() {
        let mut call = HaServiceCall {
            domain: "media_player".into(),
            service: "volume_set".into(),
            entity_id: "media_player.living_room_speaker".into(),
            data: Default::default(),
        };
        call.data.insert("volume_level".into(), json!(0.5));
        assert!(validate_call(&call).is_ok());
        call.data.insert("entity_id".into(), json!("all"));
        assert!(validate_call(&call).is_err());
    }

    #[test]
    fn allows_cover_and_climate_swing_services_and_rejects_extra_keys() {
        let mut swing = HaServiceCall {
            domain: "climate".into(),
            service: "set_swing_mode".into(),
            entity_id: "climate.living_room_ac".into(),
            data: Default::default(),
        };
        swing.data.insert("swing_mode".into(), json!("vertical"));
        assert!(validate_call(&swing).is_ok());
        swing.data.insert("entity_id".into(), json!("all"));
        assert!(validate_call(&swing).is_err());

        for service in ["open_cover", "close_cover", "stop_cover"] {
            let mut motor = HaServiceCall {
                domain: "cover".into(),
                service: service.into(),
                entity_id: "cover.living_room_curtain".into(),
                data: Default::default(),
            };
            assert!(validate_call(&motor).is_ok());
            motor.data.insert("position".into(), json!(50));
            assert!(validate_call(&motor).is_err());
        }

        let mut pos = HaServiceCall {
            domain: "cover".into(),
            service: "set_cover_position".into(),
            entity_id: "cover.living_room_curtain".into(),
            data: Default::default(),
        };
        pos.data.insert("position".into(), json!(45));
        assert!(validate_call(&pos).is_ok());
        pos.data.insert("tilt_position".into(), json!(20));
        assert!(validate_call(&pos).is_err());
    }

    #[test]
    fn allows_subpath_websocket_endpoints_once_origin_is_authorized() {
        let _guard = crate::ORIGIN_TEST_LOCK.lock().unwrap();
        let origins = [
            crate::normalize_extra_origin("https://home.example.com").unwrap(),
            crate::normalize_extra_origin("http://192.168.1.8:8123").unwrap(),
        ];
        for origin in &origins {
            Arc::make_mut(&mut *crate::EXTRA_ALLOWED_ORIGINS.write().unwrap())
                .insert(origin.clone());
        }
        assert_eq!(
            endpoint("https://home.example.com/hass", "tok").unwrap(),
            "wss://home.example.com/hass/api/websocket"
        );
        assert_eq!(
            endpoint("https://home.example.com/hass/api/", "tok").unwrap(),
            "wss://home.example.com/hass/api/websocket"
        );
        assert_eq!(
            endpoint("http://192.168.1.8:8123/ha/", "tok").unwrap(),
            "ws://192.168.1.8:8123/ha/api/websocket"
        );
        assert!(endpoint("https://home.example.com/hass?token=abc", "tok").is_err());
        assert!(endpoint("https://home.example.com/hass#frag", "tok").is_err());
        assert!(endpoint("https://user:pw@home.example.com/hass", "tok").is_err());
        assert!(endpoint("https://unapproved.example.com/hass", "tok").is_err());
        for origin in &origins {
            Arc::make_mut(&mut *crate::EXTRA_ALLOWED_ORIGINS.write().unwrap()).remove(origin);
        }
    }

    #[test]
    fn allows_humidifier_water_heater_valve_media_player_input_boolean_and_blocks_lock() {
        let valid_cases: &[(&str, &str, &str, Option<(&str, Value)>)] = &[
            ("humidifier", "turn_on", "humidifier.living", None),
            ("humidifier", "turn_off", "humidifier.living", None),
            ("humidifier", "set_humidity", "humidifier.living", Some(("humidity", json!(55)))),
            ("humidifier", "set_mode", "humidifier.living", Some(("mode", json!("sleep")))),
            ("water_heater", "turn_on", "water_heater.boiler", None),
            ("water_heater", "turn_off", "water_heater.boiler", None),
            ("water_heater", "set_temperature", "water_heater.boiler", Some(("temperature", json!(56)))),
            ("water_heater", "set_operation_mode", "water_heater.boiler", Some(("operation_mode", json!("eco")))),
            ("valve", "open_valve", "valve.water_main", None),
            ("valve", "close_valve", "valve.water_main", None),
            ("valve", "stop_valve", "valve.water_main", None),
            ("valve", "set_valve_position", "valve.water_main", Some(("position", json!(50)))),
            ("media_player", "turn_on", "media_player.speaker", None),
            ("media_player", "turn_off", "media_player.speaker", None),
            ("media_player", "media_play_pause", "media_player.speaker", None),
            ("media_player", "volume_mute", "media_player.speaker", Some(("is_volume_muted", json!(true)))),
            ("media_player", "select_source", "media_player.speaker", Some(("source", json!("HDMI 1")))),
            ("input_boolean", "turn_on", "input_boolean.guest_mode", None),
            ("input_boolean", "turn_off", "input_boolean.guest_mode", None),
        ];
        for (domain, service, entity_id, payload) in valid_cases {
            let mut call = HaServiceCall {
                domain: (*domain).into(),
                service: (*service).into(),
                entity_id: (*entity_id).into(),
                data: Default::default(),
            };
            if let Some((k, v)) = payload {
                call.data.insert((*k).into(), v.clone());
            }
            assert!(validate_call(&call).is_ok(), "{domain}.{service}");
            call.data.insert("unexpected".into(), json!(1));
            assert!(validate_call(&call).is_err(), "{domain}.{service} rejected unexpected key");
        }

        // Locks stay strictly read-only per ADR-0001.
        for lock_service in ["unlock", "lock", "open"] {
            let lock_call = HaServiceCall {
                domain: "lock".into(),
                service: lock_service.into(),
                entity_id: "lock.front_door".into(),
                data: Default::default(),
            };
            assert!(validate_call(&lock_call).is_err(), "lock.{lock_service} must be blocked");
        }
    }

    #[test]
    fn registration_rejects_old_scope_and_generation_until_drain_finishes() {
        tauri::async_runtime::block_on(async {
            let a = "https://home.example/first";
            let b = "https://home.example/second";
            let connections = Arc::new(HaConnections::default());
            assert!(connections.acquire(a, 1).is_err());
            let gen1 = connections.configure(Some(connection_scope(a).unwrap())).await.unwrap();
            assert_eq!(gen1, 1);
            let task = connections.acquire("https://HOME.example:443/first/api/websocket/", gen1).unwrap();
            assert!(connections.acquire(b, gen1).is_err());

            let stop = {
                let connections = connections.clone();
                tauri::async_runtime::spawn(async move { connections.configure(None).await })
            };
            tokio::time::timeout(Duration::from_secs(2), task.cancel.cancelled()).await.unwrap();
            assert!(connections.acquire(a, gen1).is_err());

            let switch = connections.configure(Some(connection_scope(b).unwrap()));
            let mut switch = std::pin::pin!(switch);
            std::future::poll_fn(|cx| {
                assert!(switch.as_mut().poll(cx).is_pending());
                std::task::Poll::Ready(())
            }).await;
            assert!(connections.acquire(b, 3).is_err());
            assert!(!stop.inner().is_finished());
            drop(task);
            let gen3 = switch.await.unwrap();
            let gen2 = stop.await.unwrap().unwrap();
            assert!(gen2 > gen1 && gen3 > gen2);

            assert!(connections.acquire(b, gen3).is_ok());
            assert!(connections.acquire(a, gen3).is_err());
            assert!(connections.acquire(b, gen1).is_err());
            assert!(connections.acquire(b, gen2).is_err());
            let gen4 = connections.configure(Some(connection_scope(b).unwrap())).await.unwrap();
            assert!(gen4 > gen3);
            assert!(connections.acquire(b, gen3).is_err());
            assert!(connections.acquire(b, gen4).is_ok());
        });
    }

    #[test]
    fn configure_times_out_with_still_draining_when_worker_blocks() {
        tauri::async_runtime::block_on(async {
            let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            let base = format!("http://{}", listener.local_addr().unwrap());
            let connections = Arc::new(HaConnections::default());
            let gen1 = connections
                .configure_with_timeout(Some(connection_scope(&base).unwrap()), Duration::from_secs(2))
                .await
                .unwrap();
            let task = connections.acquire(&base, gen1).unwrap();
            let (release_tx, release_rx) = tokio::sync::oneshot::channel::<()>();
            let (started_tx, started_rx) = tokio::sync::oneshot::channel::<()>();

            // Simulate a worker that holds the `HaTask` read guard even after cancellation.
            let stuck_worker = tauri::async_runtime::spawn(async move {
                let _task = task;
                let _ = started_tx.send(());
                let _ = release_rx.await;
            });
            tokio::time::timeout(Duration::from_secs(2), started_rx)
                .await
                .unwrap()
                .unwrap();

            let err = connections
                .configure_with_timeout(None, Duration::from_millis(60))
                .await
                .unwrap_err();
            assert_eq!(err, STILL_DRAINING);
            assert!(connections.acquire(&base, gen1).is_err());

            // Once the blocked worker exits, a subsequent configure drains and succeeds cleanly.
            let _ = release_tx.send(());
            stuck_worker.await.unwrap();
            let next_base = "https://home.example/recovered";
            let gen3 = connections
                .configure_with_timeout(
                    Some(connection_scope(next_base).unwrap()),
                    Duration::from_secs(2),
                )
                .await
                .unwrap();
            assert!(gen3 > gen1);
            assert!(connections.acquire(next_base, gen3).is_ok());
        });
    }

    #[test]
    fn multi_address_connect_aggregates_failures_and_enforces_total_budget() {
        tauri::async_runtime::block_on(async {
            let addrs: [std::net::SocketAddr; 3] = [
                "127.0.0.1:1".parse().unwrap(),
                "127.0.0.1:2".parse().unwrap(),
                "127.0.0.1:3".parse().unwrap(),
            ];
            let err = connect_addresses_with_budget(
                addrs,
                Duration::from_secs(2),
                Duration::from_secs(1),
                |addr| async move {
                    match addr.port() {
                        1 => Err(std::io::Error::new(
                            std::io::ErrorKind::ConnectionRefused,
                            "refused",
                        )),
                        2 => Err(std::io::Error::new(
                            std::io::ErrorKind::ConnectionReset,
                            "reset",
                        )),
                        _ => Err(std::io::Error::new(
                            std::io::ErrorKind::TimedOut,
                            "timed out",
                        )),
                    }
                },
            )
            .await
            .unwrap_err();
            assert!(err.contains("127.0.0.1:1 (connection refused)"), "unexpected err: {err}");
            assert!(err.contains("127.0.0.1:2 (connection reset)"), "unexpected err: {err}");
            assert!(err.contains("127.0.0.1:3 (timed out)"), "unexpected err: {err}");

            // Total budget stops serial fallback before exhausting every slow address.
            let slow_addrs: [std::net::SocketAddr; 4] = [
                "127.0.0.1:11".parse().unwrap(),
                "127.0.0.1:12".parse().unwrap(),
                "127.0.0.1:13".parse().unwrap(),
                "127.0.0.1:14".parse().unwrap(),
            ];
            let attempts = Arc::new(std::sync::atomic::AtomicUsize::new(0));
            let attempts_clone = attempts.clone();
            let started = Instant::now();
            let budget_err = connect_addresses_with_budget(
                slow_addrs,
                Duration::from_millis(90),
                Duration::from_millis(60),
                move |_addr| {
                    let attempts = attempts_clone.clone();
                    async move {
                        attempts.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                        tokio::time::sleep(Duration::from_secs(1)).await;
                        Err(std::io::Error::new(
                            std::io::ErrorKind::TimedOut,
                            "slow",
                        ))
                    }
                },
            )
            .await
            .unwrap_err();
            assert!(
                started.elapsed() < Duration::from_secs(1),
                "total budget took too long: {:?}",
                started.elapsed()
            );
            assert!(
                attempts.load(std::sync::atomic::Ordering::SeqCst) < slow_addrs.len(),
                "expected total budget to stop before all {} addresses",
                slow_addrs.len()
            );
            assert!(
                budget_err.contains("timed out"),
                "expected timeout diagnostic, got: {budget_err}"
            );

            // Falls back past a refused address to a reachable loopback listener.
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let live_addr = listener.local_addr().unwrap();
            let failed_addr: std::net::SocketAddr = "127.0.0.1:1".parse().unwrap();
            let stream = connect_addresses_with_budget(
                [failed_addr, live_addr],
                Duration::from_secs(2),
                Duration::from_secs(1),
                move |addr| async move {
                    if addr == failed_addr {
                        Err(std::io::Error::new(
                            std::io::ErrorKind::ConnectionRefused,
                            "refused",
                        ))
                    } else {
                        tokio::net::TcpStream::connect(addr).await
                    }
                },
            )
            .await
            .unwrap();
            assert_eq!(stream.peer_addr().unwrap(), live_addr);
        });
    }

    #[test]
    fn cancellation_wakes_upgrade_and_websocket_read_and_joins_worker() {
        for complete_upgrade in [false, true] {
            let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            let base = format!("http://{}", listener.local_addr().unwrap());
            let (waiting, ready) = tokio::sync::oneshot::channel();
            let peer = std::thread::spawn(move || {
                use std::io::Read;
                let (mut stream, _) = listener.accept().unwrap();
                stream.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
                if complete_upgrade {
                    let mut socket = tungstenite::accept(stream).unwrap();
                    send_fixture(&mut socket, "auth_required");
                    assert!(socket.read().unwrap().is_text());
                    send_fixture(&mut socket, "auth_ok");
                    assert!(socket.read().unwrap().is_text()); // Snapshot's first request.
                    waiting.send(()).unwrap();
                    let mut disconnected = false;
                    for _ in 0..8 {
                        match socket.read() {
                            Ok(msg) => assert!(msg.is_text()),
                            Err(err) => {
                                let timed_out = matches!(
                                    &err,
                                    tungstenite::Error::Io(io_err)
                                        if matches!(
                                            io_err.kind(),
                                            std::io::ErrorKind::TimedOut | std::io::ErrorKind::WouldBlock
                                        )
                                );
                                assert!(!timed_out, "expected cancelled websocket to close: {err:?}");
                                disconnected = true;
                                break;
                            }
                        }
                    }
                    assert!(disconnected, "expected cancelled websocket to close");
                } else {
                    // Leave the WebSocket upgrade pending after receiving its HTTP headers.
                    let mut byte = [0];
                    let mut headers = Vec::new();
                    while !headers.ends_with(b"\r\n\r\n") {
                        stream.read_exact(&mut byte).unwrap();
                        headers.push(byte[0]);
                    }
                    waiting.send(()).unwrap();
                    assert_peer_disconnected(stream.read(&mut byte));
                }
            });
            tauri::async_runtime::block_on(async {
                let connections = HaConnections::default();
                let gen1 = connections.configure(Some(connection_scope(&base).unwrap())).await.unwrap();
                let task = connections.acquire(&base, gen1).unwrap();
                let url = format!("{}/api/websocket", base.replacen("http:", "ws:", 1));
                let operation = tauri::async_runtime::spawn(async move {
                    task.snapshot(url, "fixture-token", false).await
                });
                tokio::time::timeout(Duration::from_secs(2), ready).await.unwrap().unwrap();
                tokio::time::timeout(Duration::from_secs(2), connections.configure(None))
                    .await.unwrap().unwrap();
                assert!(operation.await.unwrap().is_err());
                assert!(connections.acquire(&base, gen1).is_err());
            });
            peer.join().unwrap();
        }
    }

    fn assert_peer_disconnected(read: std::io::Result<usize>) {
        match read {
            Ok(0) => (),
            Err(ref error) if matches!(error.kind(), std::io::ErrorKind::ConnectionReset | std::io::ErrorKind::ConnectionAborted) => (),
            _ => panic!("expected cancelled connection to close, got {read:?}"),
        }
    }

    fn send_fixture(socket: &mut WebSocket<TcpStream>, packet_type: &str) {
        socket.send(Message::Text(json!({"type":packet_type}).to_string().into())).unwrap();
    }

    #[test]
    fn cancellation_closes_http_request_and_streaming_response_body() {
        let _guard = crate::ORIGIN_TEST_LOCK.lock().unwrap();
        for send_headers in [false, true] {
            let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            let base = format!("http://{}", listener.local_addr().unwrap());
            let origin = crate::normalize_extra_origin(&base).unwrap();
            Arc::make_mut(&mut *crate::EXTRA_ALLOWED_ORIGINS.write().unwrap()).insert(origin.clone());
            let (waiting, ready) = tokio::sync::oneshot::channel();
            let peer = std::thread::spawn(move || {
                use std::io::{BufRead, BufReader, Read, Write};
                let (mut socket, _) = listener.accept().unwrap();
                socket.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
                let mut request = BufReader::new(&mut socket);
                loop {
                    let mut header = String::new();
                    assert!(request.read_line(&mut header).unwrap() > 0);
                    if header == "\r\n" {
                        break;
                    }
                }
                if send_headers {
                    // Start an SSE body, leaving it open after the first event.
                    socket.write_all(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n9\r\ndata: 1\n\n\r\n").unwrap();
                }
                waiting.send(()).unwrap();
                assert_peer_disconnected(socket.read(&mut [0]));
            });
            tauri::async_runtime::block_on(async {
                let connections = HaConnections::default();
                let gen1 = connections.configure(Some(connection_scope(&base).unwrap())).await.unwrap();
                let task = connections.acquire(&base, gen1).unwrap();
                let operation = tauri::async_runtime::spawn(task.http(crate::network::native_http_with_scope(
                    format!("{base}/api/stream"), None, None, None, None, Some(10_000),
                    Some(connection_scope(&base).unwrap()),
                )));
                tokio::time::timeout(Duration::from_secs(2), ready).await.unwrap().unwrap();
                tokio::time::timeout(Duration::from_secs(2), connections.configure(None))
                    .await.unwrap().unwrap();
                assert_eq!(operation.await.unwrap().err().as_deref(), Some(CANCELLED));
            });
            peer.join().unwrap();
            Arc::make_mut(&mut *crate::EXTRA_ALLOWED_ORIGINS.write().unwrap()).remove(&origin);
        }
    }

    #[test]
    fn command_results_ignore_events_and_keep_server_errors_private() {
        assert!(command_result(json!({"id":1,"type":"event"})).is_none());
        assert!(command_result(json!({"id":"1","type":"result"})).is_none());
        assert_eq!(
            command_result(json!({"id":1,"type":"result","success":false,
                "error":{"message":"fixture-token"}})),
            Some((1, Err("Home Assistant request failed".into())))
        );
    }

    fn fixture_request(socket: &mut WebSocket<TcpStream>) -> Value {
        serde_json::from_str(socket.read().unwrap().to_text().unwrap()).unwrap()
    }

    fn fixture_socket(listener: &std::net::TcpListener, token: &str) -> WebSocket<TcpStream> {
        let (stream, _) = listener.accept().unwrap();
        stream.set_read_timeout(Some(Duration::from_secs(4))).unwrap();
        let mut socket = tungstenite::accept(stream).unwrap();
        send_fixture(&mut socket, "auth_required");
        let auth = fixture_request(&mut socket);
        assert_eq!(auth["type"], "auth");
        assert!(auth["access_token"] == token, "unexpected fixture credential");
        socket
    }

    fn fixture_result(socket: &mut WebSocket<TcpStream>, id: &Value, value: Value) {
        socket.send(Message::Text(
            json!({"id":id, "type":"result", "success":true, "result":value}).to_string().into(),
        )).unwrap();
    }

    fn next_non_sub_request(socket: &mut WebSocket<TcpStream>) -> Value {
        loop {
            let packet = fixture_request(socket);
            if packet["type"] == "subscribe_events" {
                fixture_result(socket, &packet["id"], Value::Null);
                continue;
            }
            return packet;
        }
    }

    fn assert_socket_closes(socket: &mut WebSocket<TcpStream>) {
        for _ in 0..8 {
            match socket.read() {
                Ok(Message::Text(text)) => {
                    let packet: Value = serde_json::from_str(&text).unwrap();
                    assert_eq!(packet["type"], "subscribe_events");
                }
                Ok(other) => panic!("unexpected frame before close: {other:?}"),
                Err(err) => {
                    let timed_out = matches!(
                        &err,
                        tungstenite::Error::Io(io_err)
                            if matches!(io_err.kind(), std::io::ErrorKind::TimedOut | std::io::ErrorKind::WouldBlock)
                    );
                    assert!(!timed_out, "expected websocket to close, timed out: {err:?}");
                    return;
                }
            }
        }
        panic!("expected websocket to close");
    }

    #[test]
    fn persistent_websocket_routes_reordered_replies_and_reconnects_without_replaying() {
        const TOKEN: &str = "fixture-token";
        const ROTATED: &str = "rotated-fixture-token";
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let base = format!("http://{address}");
        let url = format!("ws://{address}/api/websocket");
        let fixture: Value =
            serde_json::from_str(include_str!("../../../Tests/Fixtures/ha_snapshot.json")).unwrap();
        let peer = std::thread::spawn(move || {
            let mut first = fixture_socket(&listener, TOKEN);
            send_fixture(&mut first, "auth_ok");
            let mut batch: Vec<Value> = (0..5).map(|_| next_non_sub_request(&mut first)).collect();
            let mut seen_ids = std::collections::HashSet::new();
            for packet in &batch {
                assert!(seen_ids.insert(packet["id"].as_u64().unwrap()));
            }
            batch.reverse();
            for packet in batch {
                let value = match packet["type"].as_str().unwrap() {
                    "call_service" => {
                        assert_eq!(packet["target"]["entity_id"], "light.study");
                        Value::Null
                    }
                    "config/area_registry/list" => fixture["areas"].clone(),
                    "config/device_registry/list" => fixture["devices"].clone(),
                    "config/entity_registry/list" => fixture["entities"].clone(),
                    "get_states" => fixture["states"].clone(),
                    other => panic!("unexpected packet type: {other}"),
                };
                fixture_result(&mut first, &packet["id"], value);
            }
            assert_eq!(next_non_sub_request(&mut first)["target"]["entity_id"], "light.dropped");
            drop(first);

            let mut second = fixture_socket(&listener, TOKEN);
            send_fixture(&mut second, "auth_ok");
            let packet = next_non_sub_request(&mut second);
            assert_eq!(packet["target"]["entity_id"], "light.after_drop");
            fixture_result(&mut second, &packet["id"], Value::Null);
            assert_socket_closes(&mut second);

            let mut rotated = fixture_socket(&listener, ROTATED);
            rotated.send(Message::Text(
                json!({"type":"auth_invalid","message":ROTATED}).to_string().into(),
            )).unwrap();
        });
        let command = |entity: &str| HaServiceCall {
            domain: "light".into(),
            service: "turn_off".into(),
            entity_id: entity.into(),
            data: Default::default(),
        };
        tauri::async_runtime::block_on(async {
            let connections = HaConnections::default();
            let scope = connection_scope(&base).unwrap();
            let generation = connections.configure(Some(scope.clone())).await.unwrap();
            let (snapshot, control) = futures_util::future::join(
                async {
                    connections.acquire(&base, generation).unwrap().snapshot(url.clone(), TOKEN, false).await
                },
                async {
                    connections.acquire(&base, generation).unwrap()
                        .execute(url.clone(), TOKEN, command("light.study"), false).await
                },
            ).await;
            assert_eq!(snapshot.unwrap().states.as_array().unwrap().len(), 6);
            assert!(control.is_ok());

            let task = connections.acquire(&base, generation).unwrap();
            assert!(task.execute(url.clone(), TOKEN, command("light.dropped"), false).await.is_err());
            task.execute(url.clone(), TOKEN, command("light.after_drop"), false).await.unwrap();
            drop(task);

            let generation = connections.configure(Some(scope)).await.unwrap();
            let error = connections.acquire(&base, generation).unwrap()
                .execute(url, ROTATED, command("light.study"), false).await.unwrap_err();
            assert_eq!(error, "Home Assistant authentication rejected");
            connections.configure(None).await.unwrap();
        });
        peer.join().unwrap();
    }

    #[test]
    fn network_change_drops_idle_websocket_immediately_and_reestablishes_on_next_request() {
        const TOKEN: &str = "fixture-token";
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let base = format!("http://{address}");
        let url = format!("ws://{address}/api/websocket");
        let (first_dropped_tx, first_dropped_rx) = tokio::sync::oneshot::channel();
        let peer = std::thread::spawn(move || {
            let mut first = fixture_socket(&listener, TOKEN);
            send_fixture(&mut first, "auth_ok");
            let req = next_non_sub_request(&mut first);
            fixture_result(&mut first, &req["id"], Value::Null);
            // Expect the client to drop this socket promptly on network change.
            assert_socket_closes(&mut first);
            let _ = first_dropped_tx.send(());

            let mut second = fixture_socket(&listener, TOKEN);
            send_fixture(&mut second, "auth_ok");
            let req2 = next_non_sub_request(&mut second);
            fixture_result(&mut second, &req2["id"], Value::Null);
            assert_socket_closes(&mut second);
        });

        let command = |entity: &str| HaServiceCall {
            domain: "light".into(),
            service: "turn_off".into(),
            entity_id: entity.into(),
            data: Default::default(),
        };
        tauri::async_runtime::block_on(async {
            let connections = HaConnections::default();
            let scope = connection_scope(&base).unwrap();
            let generation = connections.configure(Some(scope)).await.unwrap();
            let task = connections.acquire(&base, generation).unwrap();
            task.execute(url.clone(), TOKEN, command("light.before"), false).await.unwrap();

            // Trigger network change; idle socket must drop immediately without waiting for timeout.
            connections.handle_network_or_resume();
            tokio::time::timeout(Duration::from_secs(2), first_dropped_rx)
                .await
                .unwrap()
                .unwrap();

            // Next request re-establishes immediately (0ms backoff after network reset).
            let started = Instant::now();
            task.execute(url, TOKEN, command("light.after"), false).await.unwrap();
            assert!(
                started.elapsed() < Duration::from_secs(2),
                "re-establish after network change took too long: {:?}",
                started.elapsed()
            );
            drop(task);
            connections.configure(None).await.unwrap();
        });
        peer.join().unwrap();
    }

    #[test]
    fn ping_pong_liveness_drops_dead_socket_when_pong_times_out() {
        const TOKEN: &str = "fixture-token";
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let url = format!("ws://{address}/api/websocket");
        let (closed_tx, closed_rx) = tokio::sync::oneshot::channel();
        let peer = std::thread::spawn(move || {
            let mut sock = fixture_socket(&listener, TOKEN);
            send_fixture(&mut sock, "auth_ok");
            let first = next_non_sub_request(&mut sock);
            fixture_result(&mut sock, &first["id"], Value::Null);

            // Expect a ping packet; intentionally withhold the pong to simulate a half-open socket.
            let ping = next_non_sub_request(&mut sock);
            assert_eq!(ping["type"], "ping");
            assert!(ping["id"].as_u64().is_some());
            assert_socket_closes(&mut sock);
            let _ = closed_tx.send(());
        });

        tauri::async_runtime::block_on(async {
            let (tx, rx) = mpsc::channel(4);
            let (_epoch_tx, epoch_rx) = watch::channel(0u64);
            let (_power_tx, power_rx) = watch::channel(false);
            let timings = WebSocketTimings {
                ping_interval: Duration::from_millis(80),
                pong_timeout: Duration::from_millis(120),
                fast_backoff_wait_limit: Duration::from_secs(10),
            };
            let worker = tauri::async_runtime::spawn(async move {
                HaWebSocketWorker {
                    url,
                    requests: rx,
                    network_epoch: epoch_rx,
                    seen_epoch: 0,
                    power_suspended: power_rx,
                    was_suspended: false,
                    registry_cache: Arc::default(),
                    generation: 0,
                    state_events: None,
                    state_event_seq: Arc::new(AtomicU64::new(0)),
                    timings,
                    backoff: ReconnectBackoff::new(std::time::Instant::now()),
                }
                .run()
                .await;
            });

            let (reply_tx, reply_rx) = oneshot::channel();
            tx.send(HaRequest {
                packet: json!({"type": "get_states"}),
                token: TOKEN.into(),
                user_initiated: false,
                reply: reply_tx,
            })
            .await
            .unwrap();
            assert!(reply_rx.await.unwrap().is_ok());

            // Dead socket must be detected and dropped well within 2 seconds.
            tokio::time::timeout(Duration::from_secs(2), closed_rx)
                .await
                .unwrap()
                .unwrap();

            drop(tx);
            worker.await.unwrap();
        });
        peer.join().unwrap();
    }

    #[test]
    fn media_artwork_enforces_same_origin_proxy_path_mime_and_redacted_cache_key() {
        let base = "http://ha.local:8123";
        let path = "/api/media_player_proxy/media_player.tv?token=secret-token&cache=1";
        let (url, scope, has_token) = resolve_ha_media_artwork_url(base, path).unwrap();
        assert_eq!(url.as_str(), "http://ha.local:8123/api/media_player_proxy/media_player.tv?token=secret-token&cache=1");
        assert!(has_token && scope == "http://ha.local:8123");
        let key = media_artwork_cache_key(&scope, path);
        assert!(key.len() == 64 && !key.contains("secret-token"));
        assert!(!resolve_ha_media_artwork_url("https://home.example.com/hass", "/api/media_player_proxy/media_player.sp").unwrap().2);
        for bad in ["http://evil.example/api/media_player_proxy/media_player.tv", "/api/camera_proxy/camera.front?token=abc", "/api/media_player_proxy/../states", "/api/media_player_proxy/%2e%2e/states", "/api/media_player_proxy/", "//evil.example/api/media_player_proxy/x"] {
            assert!(resolve_ha_media_artwork_url(base, bad).is_err(), "expected reject: {bad}");
        }
        assert_eq!(validate_artwork_mime(Some("image/jpeg; charset=binary"), &[0xFF, 0xD8, 0xFF]).unwrap(), "image/jpeg");
        assert_eq!(validate_artwork_mime(None, &[0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A]).unwrap(), "image/png");
        assert!(validate_artwork_mime(Some("image/svg+xml"), b"<svg/>").is_err());
        assert!(validate_artwork_mime(Some("image/png"), &[]).is_err());
    }

    #[test]
    fn allows_media_transport_seek_and_remote_send_command() {
        for service in ["media_play_pause", "media_next_track", "media_previous_track"] {
            assert!(validate_call(&HaServiceCall { domain: "media_player".into(), service: service.into(), entity_id: "media_player.living_speaker".into(), data: Default::default() }).is_ok());
        }
        let mut seek = HaServiceCall { domain: "media_player".into(), service: "media_seek".into(), entity_id: "media_player.living_tv".into(), data: Default::default() };
        seek.data.insert("seek_position".into(), json!(42.5));
        assert!(validate_call(&seek).is_ok());
        let mut remote = HaServiceCall { domain: "remote".into(), service: "send_command".into(), entity_id: "remote.apple_tv".into(), data: Default::default() };
        remote.data.insert("command".into(), json!("select"));
        assert!(validate_call(&remote).is_ok());
        remote.data.insert("device".into(), json!("bad"));
        assert!(validate_call(&remote).is_err());
    }

    fn reply_snapshot_batch(socket: &mut WebSocket<TcpStream>, count: usize, fixture: &Value) -> Vec<String> {
        let mut packets: Vec<Value> = (0..count).map(|_| fixture_request(socket)).collect();
        let types: Vec<String> = packets.iter().map(|p| p["type"].as_str().unwrap().to_string()).collect();
        packets.reverse();
        for packet in packets {
            let value = match packet["type"].as_str().unwrap() {
                "subscribe_events" => Value::Null,
                "config/area_registry/list" => fixture["areas"].clone(),
                "config/device_registry/list" => fixture["devices"].clone(),
                "config/entity_registry/list" => fixture["entities"].clone(),
                "get_states" => fixture["states"].clone(),
                other => panic!("unexpected packet type: {other}"),
            };
            fixture_result(socket, &packet["id"], value);
        }
        types
    }

    #[test]
    fn snapshot_parallelizes_rpcs_caches_registries_and_invalidates_on_event_or_reconnect() {
        const TOKEN: &str = "fixture-token";
        let now = Instant::now();
        let mut unit_cache = RegistryCache::default();
        unit_cache.begin_session(1);
        unit_cache.store(1, 0, now, json!([]), json!([]), json!([]));
        assert!(matches!(unit_cache.lookup(now, REGISTRY_CACHE_TTL), RegistryLookup::Hit { .. }));
        assert!(matches!(unit_cache.lookup(now + REGISTRY_CACHE_TTL, REGISTRY_CACHE_TTL), RegistryLookup::Miss { .. }));

        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let (base, url) = (format!("http://{address}"), format!("ws://{address}/api/websocket"));
        let fixture: Value = serde_json::from_str(include_str!("../../../Tests/Fixtures/ha_snapshot.json")).unwrap();
        let (first_dropped_tx, first_dropped_rx) = tokio::sync::oneshot::channel();
        let peer = std::thread::spawn(move || {
            let mut first = fixture_socket(&listener, TOKEN);
            send_fixture(&mut first, "auth_ok");
            let initial_types = reply_snapshot_batch(&mut first, 8, &fixture);
            assert_eq!(initial_types.iter().filter(|t| t.as_str() == "subscribe_events").count(), 4);
            let cached_req = fixture_request(&mut first);
            assert_eq!(cached_req["type"], "get_states");
            first.send(Message::Text(json!({
                "id": 4, "type": "event", "event": {"event_type": "entity_registry_updated", "data": {}}
            }).to_string().into())).unwrap();
            fixture_result(&mut first, &cached_req["id"], fixture["states"].clone());
            let refreshed = reply_snapshot_batch(&mut first, 4, &fixture);
            assert!(refreshed.iter().any(|t| t == "config/entity_registry/list"));
            assert!(first.read().is_err());
            let _ = first_dropped_tx.send(());

            let mut second = fixture_socket(&listener, TOKEN);
            send_fixture(&mut second, "auth_ok");
            let reconnected = reply_snapshot_batch(&mut second, 8, &fixture);
            assert!(reconnected.iter().any(|t| t == "config/area_registry/list"));
            let _ = second.read();
        });
        tauri::async_runtime::block_on(async {
            let connections = HaConnections::default();
            let (event_tx, _event_rx) = mpsc::channel(16);
            connections.attach_state_event_sender(event_tx);
            let generation = connections.configure(Some(connection_scope(&base).unwrap())).await.unwrap();
            let task = connections.acquire(&base, generation).unwrap();
            for _ in 0..3 {
                assert_eq!(task.snapshot(url.clone(), TOKEN, false).await.unwrap().states.as_array().unwrap().len(), 6);
            }
            connections.handle_network_or_resume();
            tokio::time::timeout(Duration::from_secs(2), first_dropped_rx).await.unwrap().unwrap();
            assert_eq!(task.snapshot(url, TOKEN, false).await.unwrap().states.as_array().unwrap().len(), 6);
            drop(task);
            connections.configure(None).await.unwrap();
        });
        peer.join().unwrap();
    }

    #[test]
    fn state_changed_events_dispatch_incrementally_without_blocking_rpcs() {
        const TOKEN: &str = "fixture-token";
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let (base, url) = (format!("http://{address}"), format!("ws://{address}/api/websocket"));
        let peer = std::thread::spawn(move || {
            let mut sock = fixture_socket(&listener, TOKEN);
            send_fixture(&mut sock, "auth_ok");
            let first = fixture_request(&mut sock);
            assert_eq!(first["type"], "call_service");
            let subs: Vec<String> = (0..4).map(|_| {
                let sub = fixture_request(&mut sock);
                assert_eq!(sub["type"], "subscribe_events");
                fixture_result(&mut sock, &sub["id"], Value::Null);
                sub["event_type"].as_str().unwrap().to_string()
            }).collect();
            assert!(subs.iter().any(|t| t == "state_changed"));
            for ev in [
                json!({"id": 2, "type": "event", "event": {"event_type": "state_changed", "data": {
                    "entity_id": "light.study",
                    "old_state": {"entity_id": "light.study", "state": "off", "attributes": {}},
                    "new_state": {"entity_id": "light.study", "state": "on", "attributes": {"friendly_name": "Line\u{2028}Sep"}}
                }}}),
                json!({"id": 2, "type": "event", "event": {"event_type": "state_changed", "data": {
                    "old_state": {"entity_id": "sensor.temp", "state": "22", "attributes": {}},
                    "new_state": null
                }}}),
            ] {
                sock.send(Message::Text(ev.to_string().into())).unwrap();
            }
            fixture_result(&mut sock, &first["id"], Value::Null);
            let _ = sock.read();
        });
        tauri::async_runtime::block_on(async {
            let connections = HaConnections::default();
            let (event_tx, mut event_rx) = mpsc::channel(8);
            connections.attach_state_event_sender(event_tx);
            let generation = connections.configure(Some(connection_scope(&base).unwrap())).await.unwrap();
            let task = connections.acquire(&base, generation).unwrap();
            task.execute(url, TOKEN, HaServiceCall {
                domain: "light".into(), service: "turn_on".into(), entity_id: "light.study".into(), data: Default::default(),
            }, false).await.unwrap();

            let ev1 = tokio::time::timeout(Duration::from_secs(2), event_rx.recv()).await.unwrap().unwrap();
            assert_eq!((ev1.entity_id.as_str(), ev1.new_state["state"].as_str(), ev1.old_state["state"].as_str(), ev1.generation), ("light.study", Some("on"), Some("off"), generation));
            let script = build_state_changed_dispatch_script(&ev1).unwrap();
            assert!(script.contains(HA_STATE_CHANGED_EVENT) && script.contains("JSON.parse(") && !script.contains('\u{2028}'));
            let batch_script = build_state_changed_batch_dispatch_script(&[ev1.clone()]).unwrap();
            assert!(batch_script.contains(HA_STATE_CHANGED_EVENT) && !batch_script.contains("JSON.parse(") && !batch_script.contains('\u{2028}'));
            let mut coalesced = HashMap::new();
            let mut latest_gen = 0u64;
            coalesce_active_batch_event(&mut coalesced, &mut latest_gen, SequencedStateEvent { seq: 1, event: ev1.clone() });
            let mut ev1_newer = ev1.clone();
            ev1_newer.new_state = json!({"entity_id": "light.study", "state": "off", "attributes": {}});
            coalesce_active_batch_event(&mut coalesced, &mut latest_gen, SequencedStateEvent { seq: 2, event: ev1_newer });
            assert_eq!(coalesced.len(), 1);
            assert_eq!(coalesced["light.study"].event.new_state["state"], "off");

            let ev2 = tokio::time::timeout(Duration::from_secs(2), event_rx.recv()).await.unwrap().unwrap();
            assert_eq!(ev2.entity_id, "sensor.temp");
            assert!(ev2.new_state.is_null() && ev2.old_state["entity_id"] == "sensor.temp");
            drop(task);
            connections.configure(None).await.unwrap();
        });
        peer.join().unwrap();
    }

    #[test]
    fn state_event_batch_preserves_overflow_and_bypasses_urgent_domains() {
        let make_event = |seq: u64, entity_id: &str, state: &str, generation: u64| SequencedStateEvent {
            seq,
            event: HaStateChangedEvent {
                entity_id: entity_id.to_string(),
                new_state: json!({"entity_id": entity_id, "state": state, "attributes": {}}),
                old_state: Value::Null,
                generation,
            },
        };

        assert!(is_urgent_background_state_event(&make_event(1, "event.front_doorbell", "2026-12-05T10:00:00Z", 1).event));
        assert!(is_urgent_background_state_event(&make_event(2, "binary_sensor.kitchen_smoke", "on", 1).event));
        assert!(is_urgent_background_state_event(&make_event(3, "lock.front_door", "unlocked", 1).event));
        assert!(!is_urgent_background_state_event(&make_event(4, "light.study", "on", 1).event));
        assert!(!is_urgent_background_state_event(&make_event(5, "sensor.living_room_temp", "24.5", 1).event));

        let mut active = HashMap::new();
        let mut active_gen = 0u64;
        for i in 0..(MAX_ACTIVE_STATE_EVENT_BATCH + 8) {
            let entity_id = format!("event.urgent_{i}");
            coalesce_active_batch_event(&mut active, &mut active_gen, make_event((i + 1) as u64, &entity_id, "ring", 1));
        }
        assert_eq!(active.len(), MAX_ACTIVE_STATE_EVENT_BATCH + 8);

        let mut deferred = HashMap::new();
        let mut deferred_gen = 0u64;
        for i in 0..(MAX_DEFERRED_STATE_EVENTS + 8) {
            let entity_id = format!("light.lamp_{i}");
            coalesce_deferred_state_event(&mut deferred, &mut deferred_gen, make_event((i + 1) as u64, &entity_id, "on", 1));
        }
        assert_eq!(deferred.len(), MAX_DEFERRED_STATE_EVENTS);
        assert!(deferred.contains_key(&format!("light.lamp_{}", MAX_DEFERRED_STATE_EVENTS + 7)));

        // Snapshot at seq = 1000 supersedes all prior deferred non-urgent events, while keeping
        // events that arrive strictly after the snapshot.
        coalesce_deferred_state_event(&mut deferred, &mut deferred_gen, make_event(1001, "light.after_snapshot", "on", 1));
        prune_superseded_state_events(&mut deferred, deferred_gen, 1000, false);
        assert_eq!(deferred.len(), 1);
        assert!(deferred.contains_key("light.after_snapshot"));

        // Active batch pruning drops stale non-urgent events superseded by a snapshot but keeps
        // urgent safety/doorbell events.
        let mut mixed_batch = HashMap::new();
        let mut mixed_gen = 1u64;
        coalesce_active_batch_event(&mut mixed_batch, &mut mixed_gen, make_event(50, "light.stale", "on", 1));
        coalesce_active_batch_event(&mut mixed_batch, &mut mixed_gen, make_event(51, "event.doorbell", "ring", 1));
        coalesce_active_batch_event(&mut mixed_batch, &mut mixed_gen, make_event(105, "light.fresh", "off", 1));
        prune_superseded_state_events(&mut mixed_batch, mixed_gen, 100, true);
        assert!(!mixed_batch.contains_key("light.stale"));
        assert!(mixed_batch.contains_key("event.doorbell"));
        assert!(mixed_batch.contains_key("light.fresh"));

        coalesce_deferred_state_event(&mut deferred, &mut deferred_gen, make_event(1002, "light.new_gen", "off", 2));
        assert_eq!(deferred.len(), 1);
        assert_eq!(deferred_gen, 2);
        assert!(deferred.contains_key("light.new_gen"));
    }

    #[test]
    fn system_sleep_suspends_websocket_and_wake_resumes_cleanly() {
        const TOKEN: &str = "fixture-token";
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let (base, url) = (format!("http://{address}"), format!("ws://{address}/api/websocket"));
        let (sleep_dropped_tx, sleep_dropped_rx) = tokio::sync::oneshot::channel();
        let peer = std::thread::spawn(move || {
            for signal in [Some(sleep_dropped_tx), None] {
                let mut sock = fixture_socket(&listener, TOKEN);
                send_fixture(&mut sock, "auth_ok");
                let req = next_non_sub_request(&mut sock);
                fixture_result(&mut sock, &req["id"], Value::Null);
                assert_socket_closes(&mut sock);
                if let Some(tx) = signal {
                    let _ = tx.send(());
                }
            }
        });
        let cmd = |entity: &str| HaServiceCall {
            domain: "light".into(), service: "turn_off".into(), entity_id: entity.into(), data: Default::default(),
        };
        tauri::async_runtime::block_on(async {
            let connections = HaConnections::default();
            let generation = connections.configure(Some(connection_scope(&base).unwrap())).await.unwrap();
            let task = connections.acquire(&base, generation).unwrap();
            task.execute(url.clone(), TOKEN, cmd("light.before_sleep"), false).await.unwrap();

            connections.set_power_suspended(true);
            tokio::time::timeout(Duration::from_secs(2), sleep_dropped_rx).await.unwrap().unwrap();
            assert_eq!(task.execute(url.clone(), TOKEN, cmd("light.while_sleeping"), false).await.unwrap_err(), SUSPENDED);
            connections.set_power_suspended(false);
            task.execute(url, TOKEN, cmd("light.after_wake"), false).await.unwrap();
            drop(task);
            connections.configure(None).await.unwrap();
        });
        peer.join().unwrap();
    }

    #[test]
    fn power_wake_resets_slow_backoff_even_when_request_races_wake() {
        const TOKEN: &str = "fixture-token";
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let url = format!("ws://{address}/api/websocket");
        let peer = std::thread::spawn(move || {
            let mut failed = fixture_socket(&listener, TOKEN);
            send_fixture(&mut failed, "auth_invalid");
            drop(failed);

            let mut recovered = fixture_socket(&listener, TOKEN);
            send_fixture(&mut recovered, "auth_ok");
            let req = next_non_sub_request(&mut recovered);
            fixture_result(&mut recovered, &req["id"], json!([]));
            assert_socket_closes(&mut recovered);
        });
        tauri::async_runtime::block_on(async {
            let (tx, rx) = mpsc::channel(4);
            let (_epoch_tx, epoch_rx) = watch::channel(0u64);
            let (power_tx, power_rx) = watch::channel(false);
            let worker = tauri::async_runtime::spawn(async move {
                HaWebSocketWorker {
                    url,
                    requests: rx,
                    network_epoch: epoch_rx,
                    seen_epoch: 0,
                    power_suspended: power_rx,
                    was_suspended: false,
                    registry_cache: Arc::default(),
                    generation: 0,
                    state_events: None,
                    state_event_seq: Arc::new(AtomicU64::new(0)),
                    timings: WebSocketTimings {
                        ping_interval: Duration::from_secs(25),
                        pong_timeout: Duration::from_secs(3),
                        fast_backoff_wait_limit: Duration::ZERO,
                    },
                    backoff: ReconnectBackoff::new(std::time::Instant::now()),
                }
                .run()
                .await;
            });
            async fn send_probe(tx: &mpsc::Sender<HaRequest>, token: &str) -> Result<HaReply, String> {
                let (reply, resp) = oneshot::channel();
                tx.send(HaRequest {
                    packet: json!({"type": "get_states"}),
                    token: token.into(),
                    user_initiated: false,
                    reply,
                }).await.unwrap();
                resp.await.unwrap()
            }
            assert!(send_probe(&tx, TOKEN).await.is_err());
            assert_eq!(send_probe(&tx, TOKEN).await.err().as_deref(), Some(BACKING_OFF));

            let _ = power_tx.send(true);
            let _ = power_tx.send(false);
            assert!(send_probe(&tx, TOKEN).await.is_ok());

            drop(tx);
            worker.await.unwrap();
        });
        peer.join().unwrap();
    }

    #[test]
    fn probe_endpoint_does_not_disrupt_active_connection_and_cancels_on_disable() {
        let _origin_guard = crate::ORIGIN_TEST_LOCK.lock().unwrap();
        const TOKEN: &str = "fixture-probe-token";
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let primary_url = format!("http://{address}");
        let remote_url = "https://remote-probe-test.example.com";

        let mut allowed = std::collections::HashSet::new();
        allowed.insert(format!("http://127.0.0.1:{}", address.port()));
        allowed.insert("https://remote-probe-test.example.com:443".to_string());
        crate::network::store_authorized(&allowed).unwrap();

        let peer = std::thread::spawn(move || {
            let mut socket = fixture_socket(&listener, TOKEN);
            send_fixture(&mut socket, "auth_ok");
            assert_socket_closes(&mut socket);
        });

        tauri::async_runtime::block_on(async {
            let connections = HaConnections::default();
            let remote_scope = connection_scope(remote_url).unwrap();
            let gen = connections.configure(Some(remote_scope)).await.unwrap();

            // Holding an active remote task concurrently with an out-of-band primary probe must succeed.
            let active_remote_task = connections.acquire(remote_url, gen).unwrap();
            connections
                .probe_endpoint_for_generation(&primary_url, TOKEN, gen)
                .await
                .unwrap();

            // Active remote connection generation and cancellation token must remain untouched.
            assert!(!active_remote_task.cancel.is_cancelled());
            let still_active = connections.acquire(remote_url, gen).unwrap();
            drop(still_active);
            drop(active_remote_task);

            // Disabling HA (`configure(None)`) cancels any in-flight `acquire_generation` task cleanly.
            let probe_task = connections.acquire_generation(gen).unwrap();
            let cancel_token = probe_task.cancel.clone();
            drop(probe_task);
            connections.configure(None).await.unwrap();
            assert!(cancel_token.is_cancelled());
            assert_eq!(
                connections.acquire_generation(gen).err().as_deref(),
                Some(STALE)
            );
        });
        peer.join().unwrap();
        crate::network::store_authorized(&std::collections::HashSet::new()).unwrap();
    }
}
