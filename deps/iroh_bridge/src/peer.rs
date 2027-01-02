use crate::{
    ffi::*,
    runtime::{ALPN, State},
};
use bytes::Bytes;
use futures_lite::StreamExt;
use iroh::{
    EndpointAddr, TransportAddr,
    endpoint::{Connection, RecvStream, SendStream, VarInt},
};
use iroh_ble_transport::BlePeerPhase;
use std::{
    collections::{HashMap, HashSet},
    net::{IpAddr, SocketAddr, SocketAddrV4, SocketAddrV6},
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use tokio::{sync::Mutex as AsyncMutex, time::timeout};

pub(crate) fn should_duplicate(stats: &TeleIrohPeerStats, hint: bool) -> bool {
    hint && (stats.loss_ppm >= 5000
        || stats.jitter_us >= 5000
        || stats.rtt_us >= 30000
        || stats.path_mask == TELE_PATH_BLE)
}

pub(crate) fn compute_away_from_desk(
    connected: bool,
    path_mask: u32,
    lan: bool,
    ble_rssi_dbm: i32,
) -> bool {
    connected && path_mask != 0 && !lan && path_mask & TELE_PATH_BLE == 0 && ble_rssi_dbm <= -88
}

type Id = [u8; 32];
pub(crate) const MAX_FRAME: usize = 16 * 1024 * 1024;

#[derive(Default)]
pub(crate) struct Peers {
    auth_map: HashMap<Id, bool>,
    active: HashMap<Id, Arc<Peer>>,
    connecting: HashSet<Id>,
    stopped: bool,
}

struct ConnectingGuard {
    state: Arc<State>,
    id: Id,
}

impl Drop for ConnectingGuard {
    fn drop(&mut self) {
        self.state.peers.lock().unwrap().connecting.remove(&self.id);
    }
}

impl Peers {
    pub fn authorize(&mut self, id: Id, allow: bool) {
        self.auth_map.insert(id, allow);
        if !allow && let Some(peer) = self.active.remove(&id) {
            peer.conn.close(VarInt::from_u32(403), b"unauthorized");
            peer.event(TELE_EV_PEER_DISCONNECTED, 0, Bytes::new());
        }
    }

    pub fn shutdown(&mut self) {
        self.stopped = true;
        for (_, peer) in self.active.drain() {
            peer.conn.close(VarInt::from_u32(0), b"shutdown");
        }
    }
}

impl State {
    pub fn peer(&self, id: Id) -> Result<Arc<Peer>, i32> {
        self.peers
            .lock()
            .unwrap()
            .active
            .get(&id)
            .cloned()
            .ok_or(TELE_IROH_ERR_NOTFOUND)
    }

    pub async fn accept(self: Arc<Self>) {
        while let Some(incoming) = self.endpoint.accept().await {
            let state = self.clone();
            tokio::spawn(async move {
                if let Ok(conn) = incoming.await {
                    let _ = state.register(conn);
                }
            });
        }
    }

    pub fn start_connect(
        self: &Arc<Self>,
        handle: &tokio::runtime::Handle,
        addr: EndpointAddr,
    ) -> Result<i32, i32> {
        let id = *addr.id.as_bytes();
        if addr.id == self.endpoint.id() {
            return Err(TELE_IROH_ERR_ARG);
        }
        if !addr.addrs.is_empty() {
            self.lookup.add_endpoint_info(addr.clone());
        }
        {
            let mut peers = self.peers.lock().unwrap();
            if peers.stopped {
                return Err(TELE_IROH_ERR_STATE);
            }
            peers.authorize(id, true);
            if peers
                .active
                .get(&id)
                .is_some_and(|p| p.conn.close_reason().is_none())
            {
                return Ok(TELE_IROH_OK);
            }
            if !peers.connecting.insert(id) {
                return Ok(TELE_IROH_OK);
            }
        }
        let state = self.clone();
        handle.spawn(async move {
            let _guard = ConnectingGuard {
                state: state.clone(),
                id,
            };
            let _ = state.dial_authorized(addr).await;
        });
        Ok(TELE_IROH_OK)
    }

    async fn dial_authorized(self: &Arc<Self>, addr: EndpointAddr) -> Result<i32, i32> {
        let id = *addr.id.as_bytes();
        {
            let peers = self.peers.lock().unwrap();
            if peers.stopped || peers.auth_map.get(&id) == Some(&false) {
                return Err(TELE_IROH_ERR_AUTH);
            }
            if peers
                .active
                .get(&id)
                .is_some_and(|p| p.conn.close_reason().is_none())
            {
                return Ok(TELE_IROH_OK);
            }
        }
        let conn = timeout(Duration::from_secs(15), self.endpoint.connect(addr, ALPN))
            .await
            .map_err(|_| TELE_IROH_ERR_TIMEOUT)?
            .map_err(|e| {
                *self.error.lock().unwrap() = format!("Connect failed: {e}");
                TELE_IROH_ERR_IO
            })?;
        self.register(conn)
    }

    pub async fn connect(self: &Arc<Self>, addr: EndpointAddr) -> Result<i32, i32> {
        let id = *addr.id.as_bytes();
        if addr.id == self.endpoint.id() {
            return Err(TELE_IROH_ERR_ARG);
        }
        if !addr.addrs.is_empty() {
            self.lookup.add_endpoint_info(addr.clone());
        }
        self.peers.lock().unwrap().authorize(id, true);
        self.dial_authorized(addr).await
    }

    fn register(self: &Arc<Self>, conn: Connection) -> Result<i32, i32> {
        let id = *conn.remote_id().as_bytes();
        let mut peers = self.peers.lock().unwrap();
        if peers.stopped || peers.auth_map.get(&id) == Some(&false) {
            conn.close(VarInt::from_u32(403), b"unauthorized");
            return Err(TELE_IROH_ERR_AUTH);
        }
        if conn.close_reason().is_some() {
            return Err(TELE_IROH_ERR_IO);
        }
        if let Some(old) = peers.active.get(&id) {
            if old.conn.close_reason().is_none() {
                // Simultaneous dials must select the same connection on both ends.
                let keep_client = self.endpoint.id().as_bytes() < &id;
                if matches!(old.conn.side(), iroh::endpoint::Side::Client) == keep_client
                    || old.conn.side() == conn.side()
                {
                    conn.close(VarInt::from_u32(0), b"duplicate");
                    return Ok(0);
                }
                old.conn.close(VarInt::from_u32(0), b"duplicate");
            }
            old.event(TELE_EV_PEER_DISCONNECTED, 0, Bytes::new());
        }
        let peer = Arc::new(Peer {
            id,
            conn,
            state: self.clone(),
            metrics: Mutex::default(),
            streams: Default::default(),
        });
        peers.active.insert(id, peer.clone());
        peer.event(TELE_EV_PEER_CONNECTED, 0, Bytes::new());
        tokio::spawn(peer.run());
        Ok(0)
    }
}

const MAX_JITTER_SAMPLE_US: u32 = 150_000;
const MAX_TX_GAP_US: u64 = 2_000_000;
const MAX_RX_GAP_US: u64 = 2_500_000;
const PROTO_VERSION: u8 = 1;
const MIN_PROTO_DATAGRAM_LEN: usize = 14;

pub(crate) fn parse_datagram_tx_us(data: &[u8]) -> Option<u64> {
    if data.len() < MIN_PROTO_DATAGRAM_LEN
        || data[0] != PROTO_VERSION
        || !(1..=10).contains(&data[1])
    {
        return None;
    }
    let ts = u64::from_be_bytes(data[6..14].try_into().ok()?);
    (ts > 0).then_some(ts)
}

#[derive(Default)]
pub(crate) struct Metrics {
    pub(crate) counters: TeleIrohPeerStats,
    last_rx: Option<Instant>,
    last_tx_us: Option<u64>,
    has_dgram_jitter: bool,
    last_rtt_us: Option<u32>,
    last_rtt_at: Option<Instant>,
    rtt_jitter_us: u32,
}

impl Metrics {
    pub(crate) fn receive(&mut self, data: &[u8], now: Instant) {
        let s = &mut self.counters;
        s.rx_datagrams = s.rx_datagrams.saturating_add(1);
        s.bytes_rx += data.len() as u64;
        let Some(tx_us) = parse_datagram_tx_us(data) else {
            return;
        };
        if let (Some(prev_rx), Some(prev_tx)) = (self.last_rx, self.last_tx_us) {
            let Some(dt_tx) = tx_us.checked_sub(prev_tx) else {
                return;
            };
            if dt_tx == 0 {
                return;
            }
            let dt_rx = now.duration_since(prev_rx).as_micros().min(u64::MAX as u128) as u64;
            self.last_rx = Some(now);
            self.last_tx_us = Some(tx_us);
            if dt_tx <= MAX_TX_GAP_US && dt_rx <= MAX_RX_GAP_US {
                let transit_diff = dt_rx.abs_diff(dt_tx).min(u64::from(MAX_JITTER_SAMPLE_US));
                // RFC 3550 Section 6.4.1 EWMA: J += (|D| - J) / 16 on attack;
                // time-bounded slow decay (~2 s tau) so 120 Hz streams don't erase
                // periodic 500 ms macOS AWDL bursts between dwells.
                let prev_j = u64::from(s.jitter_us);
                let next_j = if transit_diff >= prev_j {
                    (15 * prev_j + transit_diff) / 16
                } else {
                    let delta = prev_j - transit_diff;
                    let step = if dt_tx >= 125_000 {
                        delta / 16
                    } else {
                        ((delta * dt_tx) / 2_000_000).max(u64::from(delta > 0))
                    };
                    prev_j - step
                };
                s.jitter_us = next_j as u32;
                self.has_dgram_jitter = true;
            }
        } else {
            self.last_rx = Some(now);
            self.last_tx_us = Some(tx_us);
        }
    }

    pub(crate) fn observe_rtt(&mut self, rtt_us: u32, now: Instant) {
        if rtt_us == 0 {
            return;
        }
        if let (Some(prev_rtt), Some(prev_at)) = (self.last_rtt_us, self.last_rtt_at) {
            if now.duration_since(prev_at) < Duration::from_millis(200) && rtt_us == prev_rtt {
                return;
            }
            // Skip the synthetic RFC 9002 initial 333ms RTT -> first real LAN RTT drop.
            if !(prev_rtt == 333_000 && rtt_us < 100_000) {
                let diff = rtt_us.abs_diff(prev_rtt).min(MAX_JITTER_SAMPLE_US);
                self.rtt_jitter_us =
                    ((15 * u64::from(self.rtt_jitter_us) + u64::from(diff)) / 16) as u32;
            }
        }
        self.last_rtt_us = Some(rtt_us);
        self.last_rtt_at = Some(now);
        if !self.has_dgram_jitter {
            self.counters.jitter_us = self.rtt_jitter_us;
        }
    }
}

fn micros(d: Duration) -> u32 {
    d.as_micros().min(u32::MAX.into()) as u32
}

pub(crate) fn nearby(ip: IpAddr, local_ips: &[IpAddr]) -> bool {
    let ip = ip.to_canonical();
    if local_ips.iter().any(|local| {
        let local = local.to_canonical();
        local == ip
            || match (ip, local) {
                (IpAddr::V6(a), IpAddr::V6(b)) => a.octets()[..8] == b.octets()[..8],
                _ => false,
            }
    }) {
        return true;
    }
    match ip {
        IpAddr::V4(ip) => ip.is_loopback() || ip.is_private() || ip.is_link_local(),
        IpAddr::V6(ip) => ip.is_loopback() || ip.is_unique_local() || ip.is_unicast_link_local(),
    }
}

pub(crate) struct Peer {
    id: Id,
    conn: Connection,
    state: Arc<State>,
    metrics: Mutex<Metrics>,
    streams: [AsyncMutex<Option<SendStream>>; 4],
}

impl Peer {
    fn event(&self, kind: u32, channel: u32, data: Bytes) {
        self.state
            .events
            .push(TeleIrohEvent::new(kind, channel, self.id), data);
    }

    async fn run(self: Arc<Self>) {
        tokio::select! {
            _=self.conn.closed()=>{},
            _=self.read_datagrams()=>{},
            _=self.accept_streams()=>{},
            _=self.watch_paths()=>{},
        }
        let mut peers = self.state.peers.lock().unwrap();
        if peers
            .active
            .get(&self.id)
            .is_some_and(|peer| Arc::ptr_eq(peer, &self))
        {
            peers.active.remove(&self.id);
            if let Some(lan) = &self.state.lan {
                lan.remove_peer(&self.id);
            }
            self.event(TELE_EV_PEER_DISCONNECTED, 0, Bytes::new());
        }
    }

    pub fn direct_lan_addr(&self) -> Option<SocketAddr> {
        let local_ips: Vec<IpAddr> = self
            .state
            .endpoint
            .addr()
            .ip_addrs()
            .map(|a| a.ip())
            .collect();
        let mut fallback: Option<SocketAddr> = None;
        for path in self.conn.paths().iter() {
            if !path.is_ip() {
                continue;
            }
            if let TransportAddr::Ip(sock) = path.remote_addr() {
                let canon = sock.ip().to_canonical();
                if nearby(canon, &local_ips) {
                    let normalized = match (sock, canon) {
                        (SocketAddr::V6(v6), IpAddr::V6(ip6)) => {
                            SocketAddr::V6(SocketAddrV6::new(ip6, 0, 0, v6.scope_id()))
                        }
                        (_, IpAddr::V4(ip4)) => SocketAddr::V4(SocketAddrV4::new(ip4, 0)),
                        (_, IpAddr::V6(ip6)) => SocketAddr::V6(SocketAddrV6::new(ip6, 0, 0, 0)),
                    };
                    if path.is_selected() {
                        return Some(normalized);
                    }
                    if fallback.is_none() {
                        fallback = Some(normalized);
                    }
                }
            }
        }
        fallback
    }

    pub fn stats(&self) -> TeleIrohPeerStats {
        let mut s = self.metrics.lock().unwrap().counters;
        s.peer_id = self.id;
        s.connected = u8::from(self.conn.close_reason().is_none());
        s.ble_rssi_dbm = -127;
        let local_ips: Vec<IpAddr> = self
            .state
            .endpoint
            .addr()
            .ip_addrs()
            .map(|a| a.ip())
            .collect();
        let mut lan = false;
        let mut selected = false;
        for path in self.conn.paths().iter() {
            s.path_mask |= if path.is_ip() {
                if let TransportAddr::Ip(ip) = path.remote_addr() {
                    lan |= nearby(ip.ip(), &local_ips);
                }
                TELE_PATH_DIRECT_IP
            } else if path.is_relay() {
                TELE_PATH_RELAY
            } else {
                TELE_PATH_BLE
            };
            let rtt = micros(path.rtt());
            if path.is_selected() || (!selected && (s.rtt_us == 0 || rtt < s.rtt_us)) {
                selected = path.is_selected();
                s.rtt_us = rtt;
                let stats = path.stats();
                s.loss_ppm = ((u128::from(stats.lost_packets) * 1_000_000
                    / u128::from(stats.sent_packets.max(1)))
                .min(1_000_000)) as u32;
            }
        }
        let mut m = self.metrics.lock().unwrap();
        m.observe_rtt(s.rtt_us, Instant::now());
        s.jitter_us = m.counters.jitter_us;
        drop(m);
        if let Some(ble) = &self.state.ble {
            let remote = self.conn.remote_id();
            if let Some(dev) = ble.device_for_endpoint(&remote) {
                s.ble_rssi_dbm = self.state.ble_rssi(&dev).unwrap_or(-127);
            }
            if ble
                .snapshot_peers()
                .iter()
                .any(|p| p.verified_endpoint == Some(remote) && p.phase == BlePeerPhase::Connected)
            {
                s.path_mask |= TELE_PATH_BLE;
            }
        }
        s.away_from_desk = u8::from(compute_away_from_desk(
            s.connected == 1,
            s.path_mask,
            lan,
            s.ble_rssi_dbm,
        ));
        s
    }

    async fn watch_paths(&self) {
        let mut events = self.conn.path_events();
        let mut mask = TELE_PATH_NONE;
        let mut bound = self.state.endpoint.bound_sockets();
        loop {
            let current_bound = self.state.endpoint.bound_sockets();
            if current_bound != bound {
                crate::qos::apply_voice_qos_to_bound_addrs(&current_bound);
                bound = current_bound;
            }
            let s = self.stats();
            if s.path_mask != mask {
                mask = s.path_mask;
                let mut event = TeleIrohEvent::new(TELE_EV_PATH_CHANGED, mask, self.id);
                event.rtt_us = s.rtt_us;
                event.rssi_dbm = s.ble_rssi_dbm;
                self.state.events.push(event, Bytes::new());
            }
            tokio::select! {
                event=events.next()=>if event.is_none(){return;},
                _=tokio::time::sleep(Duration::from_secs(5)),if self.state.ble.is_some()=>{}
            }
        }
    }

    pub fn datagram(&self, data: &[u8], duplicate: bool) -> Result<i32, i32> {
        if data.len() > self.state.max_datagram
            || self.conn.max_datagram_size().is_none_or(|n| data.len() > n)
        {
            return Err(TELE_IROH_ERR_ARG);
        }
        let twice = duplicate && should_duplicate(&self.stats(), duplicate);
        let payload = Bytes::copy_from_slice(data);
        for _ in 0..=u8::from(twice) {
            self.conn
                .send_datagram(payload.clone())
                .map_err(|_| TELE_IROH_ERR_IO)?;
            let mut m = self.metrics.lock().unwrap();
            m.counters.tx_datagrams = m.counters.tx_datagrams.saturating_add(1);
            m.counters.bytes_tx += data.len() as u64;
        }
        Ok(0)
    }

    async fn read_datagrams(&self) {
        while let Ok(data) = self.conn.read_datagram().await {
            self.metrics
                .lock()
                .unwrap()
                .receive(&data, Instant::now());
            self.event(TELE_EV_DATAGRAM, 0, data);
        }
    }

    pub async fn stream(&self, channel: u32, data: &[u8]) -> Result<i32, i32> {
        let mut slot = self.streams[channel as usize].lock().await;
        for _ in 0..2 {
            let cached = slot.take();
            if let Ok(stream) = self.write_frame(cached, channel, data).await {
                *slot = Some(stream);
                self.metrics.lock().unwrap().counters.bytes_tx += data.len() as u64;
                return Ok(0);
            }
        }
        Err(TELE_IROH_ERR_IO)
    }

    async fn write_frame(
        &self,
        cached: Option<SendStream>,
        channel: u32,
        data: &[u8],
    ) -> Result<SendStream, ()> {
        let mut stream = match cached {
            Some(stream) => stream,
            None => {
                let (mut send, _) = self.conn.open_bi().await.map_err(|_| ())?;
                send.write_all(&[b'T', b'S', 1, channel as u8])
                    .await
                    .map_err(|_| ())?;
                send
            }
        };
        stream
            .write_all(&(data.len() as u32).to_be_bytes())
            .await
            .map_err(|_| ())?;
        stream.write_all(data).await.map_err(|_| ())?;
        Ok(stream)
    }

    async fn accept_streams(self: &Arc<Self>) {
        while let Ok((_, recv)) = self.conn.accept_bi().await {
            let peer = self.clone();
            tokio::spawn(async move { peer.read_stream(recv).await });
        }
    }

    async fn read_stream(&self, mut recv: RecvStream) {
        let mut header = [0; 4];
        if recv.read_exact(&mut header).await.is_err()
            || header[..3] != *b"TS\x01"
            || u32::from(header[3]) > TELE_STREAM_MEDIA_CTRL
        {
            return;
        }
        let channel = u32::from(header[3]);
        while recv.read_exact(&mut header).await.is_ok() {
            let len = u32::from_be_bytes(header) as usize;
            if len > MAX_FRAME {
                return;
            }
            let mut data = vec![0; len];
            if recv.read_exact(&mut data).await.is_err() {
                return;
            }
            self.metrics.lock().unwrap().counters.bytes_rx += len as u64;
            self.event(TELE_EV_STREAM_DATA, channel, data.into());
        }
    }
}
