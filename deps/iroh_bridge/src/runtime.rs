use crate::{ffi::*, lan_fast::LanFast, peer::Peers};
use bytes::Bytes;
use futures_lite::{FutureExt, StreamExt};
use iroh::{
    Endpoint, EndpointAddr, EndpointId, RelayMode, SecretKey, TransportAddr,
    address_lookup::MemoryLookup,
    endpoint::{QuicTransportConfig, presets},
};
use iroh_ble_transport::{BleAdapterState, BleTransport, Central, CentralEvent, DeviceId};
use std::panic::AssertUnwindSafe;
use std::{
    collections::{HashMap, HashSet, VecDeque},
    net::{Ipv4Addr, SocketAddr},
    sync::{
        Arc, Condvar, LazyLock, Mutex,
        atomic::{AtomicU8, AtomicU32, Ordering},
    },
    time::{Duration, Instant},
};
use tokio::{
    runtime::{Handle, Runtime},
    task::JoinHandle,
    time::{interval, timeout},
};

pub(crate) const ALPN: &[u8] = b"telesthetic/1";
type Registry = HashMap<u32, Arc<BridgeInstance>>;
static REGISTRY: LazyLock<Mutex<Registry>> = LazyLock::new(Default::default);
static NEXT: AtomicU32 = AtomicU32::new(1);

pub(crate) struct BridgeInstance {
    pub state: Arc<State>,
    pub handle: Handle,
    runtime: Mutex<Option<Runtime>>,
    tasks: Vec<JoinHandle<()>>,
}

pub(crate) struct State {
    pub endpoint: Endpoint,
    pub lookup: MemoryLookup,
    pub ble: Option<Arc<BleTransport>>,
    ble_rssi: Mutex<HashMap<DeviceId, (i32, Instant)>>,
    pub ble_status: AtomicU8,
    pub error: Mutex<String>,
    pub peers: Mutex<Peers>,
    pub max_datagram: usize,
    pub events: Arc<Events>,
    pub lan: Option<Arc<LanFast>>,
}

const RSSI_TTL: Duration = Duration::from_secs(30);

impl State {
    fn record_ble_rssi(&self, device_id: DeviceId, rssi_dbm: i32) {
        self.ble_rssi
            .lock()
            .unwrap()
            .insert(device_id, (rssi_dbm, Instant::now()));
    }

    pub(crate) fn ble_rssi(&self, device_id: &DeviceId) -> Option<i32> {
        self.ble_rssi
            .lock()
            .unwrap()
            .get(device_id)
            .filter(|(_, seen)| seen.elapsed() <= RSSI_TTL)
            .map(|(rssi, _)| *rssi)
    }
}

type Entry = (TeleIrohEvent, Bytes);
#[derive(Default)]
struct Pending {
    items: VecDeque<Entry>,
    bytes: usize,
    closed: bool,
}

pub(crate) struct Events {
    origin: Instant,
    queue: Mutex<Pending>,
    ready: Condvar,
}

impl Events {
    pub fn new() -> Self {
        Self {
            origin: Instant::now(),
            queue: Mutex::default(),
            ready: Condvar::new(),
        }
    }

    pub fn push(&self, mut event: TeleIrohEvent, payload: Bytes) {
        let mut q = self.queue.lock().unwrap();
        if q.closed {
            return;
        }
        while q.items.len() >= 2048 || q.bytes + payload.len() > 64 * 1024 * 1024 {
            let index = q.items.iter().position(|(e, _)| e.kind == TELE_EV_DATAGRAM);
            if index.is_none() && event.kind == TELE_EV_DATAGRAM {
                return;
            }
            let Some((_, old)) = q.items.remove(index.unwrap_or(0)) else {
                return;
            };
            q.bytes -= old.len();
        }
        event.timestamp_us = self.origin.elapsed().as_micros() as u64;
        q.bytes += payload.len();
        q.items.push_back((event, payload));
        self.ready.notify_one();
    }

    pub fn poll(&self, ms: u32) -> Option<Entry> {
        let mut q = self.queue.lock().unwrap();
        if ms != 0 {
            q = self
                .ready
                .wait_timeout_while(q, Duration::from_millis(ms.into()), |q| {
                    !q.closed && q.items.is_empty()
                })
                .unwrap()
                .0;
        }
        let item = q.items.pop_front()?;
        q.bytes -= item.1.len();
        Some(item)
    }

    fn close(&self) {
        self.queue.lock().unwrap().closed = true;
        self.ready.notify_all();
    }
}

impl TeleIrohEvent {
    pub(crate) fn new(kind: u32, channel: u32, peer_id: [u8; 32]) -> Self {
        Self {
            kind,
            channel,
            peer_id,
            rssi_dbm: -127,
            ..Default::default()
        }
    }
}

pub(crate) fn get(id: u32) -> Result<Arc<BridgeInstance>, i32> {
    REGISTRY
        .lock()
        .unwrap()
        .get(&id)
        .cloned()
        .ok_or(TELE_IROH_ERR_STATE)
}

pub(crate) fn create(cfg: TeleIrohConfig) -> Option<(u32, TeleIrohIdentity)> {
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(if cfg!(target_arch = "arm") { 1 } else { 2 })
        .enable_all()
        .build()
        .ok()?;
    let key = if cfg.has_secret_key == 1 {
        SecretKey::from_bytes(&cfg.secret_key)
    } else {
        SecretKey::generate()
    };
    let identity = TeleIrohIdentity {
        secret_key: key.to_bytes(),
        public_key: *key.public().as_bytes(),
    };
    let (state, tasks) = runtime.block_on(start(cfg, key))?;
    let instance = Arc::new(BridgeInstance {
        state,
        handle: runtime.handle().clone(),
        runtime: Mutex::new(Some(runtime)),
        tasks,
    });
    let mut map = REGISTRY.lock().unwrap();
    loop {
        let id = NEXT.fetch_add(1, Ordering::Relaxed);
        if id != 0 && !map.contains_key(&id) {
            map.insert(id, instance);
            return Some((id, identity));
        }
    }
}

async fn start(cfg: TeleIrohConfig, key: SecretKey) -> Option<(Arc<State>, Vec<JoinHandle<()>>)> {
    let lookup = MemoryLookup::new();
    let configure = || {
        let quic = QuicTransportConfig::builder()
            .datagram_receive_buffer_size(Some(2 * 1024 * 1024))
            .datagram_send_buffer_size(512 * 1024)
            .keep_alive_interval(Duration::from_secs(5))
            .max_concurrent_multipath_paths(4)
            .build();
        let mut builder = if cfg.enable_relay == 1 {
            Endpoint::builder(presets::N0)
        } else {
            Endpoint::builder(presets::Minimal).relay_mode(RelayMode::Disabled)
        }
        .secret_key(key.clone())
        .alpns(vec![ALPN.to_vec()])
        .transport_config(quic)
        .address_lookup(lookup.clone());
        if cfg.udp_port != 0 {
            builder = builder
                .bind_addr(SocketAddr::from(([0, 0, 0, 0], cfg.udp_port)))
                .ok()?;
        }
        Some(builder)
    };
    let mut builder = configure()?;
    let mut note = String::new();
    let mut ble = None;
    if cfg.enable_ble == 1 {
        // Retry once only if failure was fast/transient (never stack multi-second TCC timeouts).
        for attempt in 0..2u32 {
            let t0 = Instant::now();
            if attempt > 0 {
                tokio::time::sleep(Duration::from_millis(300)).await;
            }
            match AssertUnwindSafe(async {
                let central = Arc::new(Central::new().await?);
                let adapter = BleTransport::builder()
                    .central(central.clone())
                    .build(key.public())
                    .await?;
                Ok::<_, iroh_ble_transport::BleError>((adapter, central))
            })
            .catch_unwind()
            .await
            {
                Ok(Ok((adapter, central))) => {
                    builder = builder
                        .hooks(adapter.dedup_hook())
                        .add_custom_transport(adapter.as_custom_transport())
                        .address_lookup(adapter.address_lookup());
                    ble = Some((adapter, central));
                    note.clear();
                    break;
                }
                Ok(Err(e)) => {
                    note = format!("BLE unavailable: {e}");
                    if t0.elapsed() >= Duration::from_secs(2) {
                        break;
                    }
                }
                Err(_) => {
                    note = "BLE backend panicked during initialization".into();
                    break;
                }
            }
        }
    }
    let endpoint = match builder.bind().await {
        Ok(endpoint) => endpoint,
        Err(error) if ble.is_some() => {
            note = format!("BLE transport bind failed: {error}");
            ble = None;
            configure()?.bind().await.ok()?
        }
        Err(_) => return None,
    };
    let _ = crate::qos::apply_voice_qos_to_bound_addrs(&endpoint.bound_sockets());
    let (ble, central) = ble.unzip();
    let status = match &ble {
        Some(adapter) => u8::from(matches!(
            adapter.adapter_state(),
            BleAdapterState::PoweredOn
        )),
        None if note.is_empty() => 0,
        None => 2,
    };
    let events = Arc::new(Events::new());
    let lan = LanFast::start(events.clone());
    let state = Arc::new(State {
        endpoint,
        lookup,
        ble,
        ble_rssi: Mutex::default(),
        ble_status: AtomicU8::new(status),
        error: Mutex::new(note),
        peers: Mutex::default(),
        max_datagram: match cfg.max_datagram_bytes {
            0 => 1200,
            n => n as usize,
        },
        events,
        lan,
    });
    let mut tasks = vec![tokio::spawn(state.clone().accept())];
    if let (Some(adapter), Some(central)) = (&state.ble, central) {
        tasks.push(tokio::spawn(watch_ble(
            state.clone(),
            adapter.clone(),
            central,
        )));
    } else if status == 2 {
        state.events.push(
            TeleIrohEvent::new(TELE_EV_BLE_STATE, 2, [0; 32]),
            Bytes::new(),
        );
        if cfg.enable_ble == 1 {
            tasks.push(tokio::spawn(watch_ble_recovery(state.clone())));
        }
    }
    if cfg.enable_mdns == 1 {
        tasks.push(tokio::spawn(beacon(state.clone())));
    }
    Some((state, tasks))
}

pub(crate) fn destroy(id: u32) -> Result<i32, i32> {
    let bridge = REGISTRY
        .lock()
        .unwrap()
        .remove(&id)
        .ok_or(TELE_IROH_ERR_STATE)?;
    let state = &bridge.state;
    state.events.close();
    if let Some(lan) = &state.lan {
        lan.stop();
    }
    for task in &bridge.tasks {
        task.abort();
    }
    state.peers.lock().unwrap().shutdown();
    let runtime = bridge.runtime.lock().unwrap().take().unwrap();
    runtime.block_on(async {
        let _ = timeout(Duration::from_secs(2), state.endpoint.close()).await;
    });
    drop(bridge);
    runtime.shutdown_timeout(Duration::from_secs(2));
    Ok(TELE_IROH_OK)
}

async fn watch_ble_recovery(state: Arc<State>) {
    // Low-frequency recovery probe when Bluetooth permission or power settles after launch.
    let mut tick = interval(Duration::from_secs(12));
    tick.tick().await;
    loop {
        tick.tick().await;
        let ready = AssertUnwindSafe(async {
            let central: Central = Central::new().await.ok()?;
            central.wait_ready(Duration::from_secs(2)).await.ok()?;
            Some(())
        })
        .catch_unwind()
        .await
        .ok()
        .flatten()
        .is_some();
        if ready {
            state.ble_status.store(1, Ordering::Relaxed);
            state.events.push(
                TeleIrohEvent::new(TELE_EV_BLE_STATE, 1, [0; 32]),
                Bytes::new(),
            );
            return;
        }
    }
}

async fn watch_ble(state: Arc<State>, ble: Arc<BleTransport>, central: Arc<Central>) {
    let mut central_events = central.events();
    let mut changes = ble.adapter_state_changes();
    let mut tick = interval(Duration::from_secs(5));
    let mut previous = HashSet::new();
    loop {
        let status = u8::from(matches!(
            *changes.borrow_and_update(),
            BleAdapterState::PoweredOn
        ));
        state.ble_status.store(status, Ordering::Relaxed);
        state.events.push(
            TeleIrohEvent::new(TELE_EV_BLE_STATE, status.into(), [0; 32]),
            Bytes::new(),
        );
        loop {
            tokio::select! {
                result = changes.changed() => {
                    if result.is_err() {
                        state.ble_status.store(0, Ordering::Relaxed);
                        state.events.push(TeleIrohEvent::new(TELE_EV_BLE_STATE, 0, [0;32]), Bytes::new());
                        return;
                    }
                    break;
                }
                Some(event) = central_events.next() => {
                    if let CentralEvent::DeviceDiscovered(device) = event
                        && let Some(rssi) = device.rssi
                    {
                        state.record_ble_rssi(device.id, i32::from(rssi));
                    }
                }
                _ = tick.tick() => {
                    state.ble_rssi.lock().unwrap().retain(|_, (_, seen)| seen.elapsed() <= RSSI_TTL);
                    let mut current = HashSet::new();
                    for p in ble.snapshot_peers() {
                        let Some(id) = p.verified_endpoint else { continue };
                        if current.insert(id) && !previous.contains(&id) {
                            let mut event = TeleIrohEvent::new(TELE_EV_PEER_DISCOVERED, TELE_DISC_BLE, *id.as_bytes());
                            event.rssi_dbm = state.ble_rssi(&p.device_id).unwrap_or(-127);
                            state.events.push(event, Bytes::new());
                        }
                    }
                    previous = current;
                }
            }
        }
    }
}

async fn beacon(state: Arc<State>) {
    const GROUP: Ipv4Addr = Ipv4Addr::new(239, 255, 77, 88);
    let Some(addr) = state
        .endpoint
        .bound_sockets()
        .into_iter()
        .find(SocketAddr::is_ipv4)
    else {
        return;
    };
    let Ok(socket) = tokio::net::UdpSocket::bind((Ipv4Addr::UNSPECIFIED, 41777)).await else {
        return;
    };
    if socket
        .join_multicast_v4(GROUP, Ipv4Addr::UNSPECIFIED)
        .is_err()
    {
        return;
    }
    let mut packet = [0; 38];
    packet[..4].copy_from_slice(b"TEL1");
    packet[4..36].copy_from_slice(state.endpoint.id().as_bytes());
    packet[36..].copy_from_slice(&addr.port().to_be_bytes());
    let mut buf = [0; 39];
    let mut tick = interval(Duration::from_secs(5));
    let mut seen: HashMap<EndpointId, (SocketAddr, Instant)> = HashMap::new();
    loop {
        tokio::select! {
            _ = tick.tick() => {
                let _ = socket.send_to(&packet, (GROUP, 41777)).await;
                seen.retain(|_, (_, time)| time.elapsed() < Duration::from_secs(20));
            }
            msg = socket.recv_from(&mut buf) => {
                let Ok((n, source)) = msg else { return };
                if n != 38 || buf[..4] != packet[..4] || buf[4..36] == packet[4..36] {
                    continue;
                }
                let Ok(id) = EndpointId::from_bytes(buf[4..36].try_into().unwrap()) else { continue };
                let port = u16::from_be_bytes([buf[36], buf[37]]);
                if port == 0 { continue; }
                let ip = SocketAddr::new(source.ip(), port);
                state.lookup.add_endpoint_info(EndpointAddr::from_parts(id, [TransportAddr::Ip(ip)]));
                let changed = match seen.insert(id, (ip, Instant::now())) {
                    None => true,
                    Some((prev_ip, _)) => prev_ip != ip,
                };
                if changed {
                    let event = TeleIrohEvent::new(TELE_EV_PEER_DISCOVERED, TELE_DISC_MDNS, *id.as_bytes());
                    state.events.push(event, Bytes::new());
                }
            }
        }
    }
}
