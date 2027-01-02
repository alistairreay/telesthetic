use crate::{
    ffi::{
        TELE_EV_LAN_DATAGRAM, TELE_IROH_ERR_ARG, TELE_IROH_ERR_IO, TELE_IROH_ERR_NOTFOUND,
        TeleIrohEvent,
    },
    runtime::Events,
};
use bytes::Bytes;
use std::{
    collections::HashMap,
    net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr, SocketAddrV4, SocketAddrV6, UdpSocket},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    thread::{self, JoinHandle},
};

pub(crate) const LAN_KVM_FRAME_LEN: usize = 36;

pub(crate) fn is_lan_ipv4(ip: Ipv4Addr) -> bool {
    ip.is_private() || ip.is_link_local() || ip.is_loopback()
}

pub(crate) fn is_same_lan_src(src: IpAddr, expected: IpAddr) -> bool {
    let src = src.to_canonical();
    let expected = expected.to_canonical();
    if src == expected {
        return true;
    }
    match (src, expected) {
        // Same on-link /64 LAN subnet handles IPv6 RFC 4941 privacy address rotation.
        (IpAddr::V6(a), IpAddr::V6(b)) => a.octets()[..8] == b.octets()[..8],
        _ => false,
    }
}

fn peer_tag(id: &[u8; 32]) -> u64 {
    u64::from_le_bytes(id[..8].try_into().unwrap())
}

#[cfg(unix)]
fn bind_udp(prefer_dual_stack: bool) -> Option<(UdpSocket, bool)> {
    use std::os::fd::FromRawFd;
    if prefer_dual_stack {
        unsafe {
            let fd = libc::socket(libc::AF_INET6, libc::SOCK_DGRAM, 0);
            if fd >= 0 {
                let zero: libc::c_int = 0;
                let ok = libc::setsockopt(
                    fd,
                    libc::IPPROTO_IPV6,
                    libc::IPV6_V6ONLY,
                    (&zero as *const libc::c_int).cast(),
                    std::mem::size_of::<libc::c_int>() as libc::socklen_t,
                ) == 0;
                if ok {
                    let mut addr: libc::sockaddr_in6 = std::mem::zeroed();
                    addr.sin6_family = libc::AF_INET6 as libc::sa_family_t;
                    addr.sin6_addr = libc::in6_addr { s6_addr: [0; 16] };
                    addr.sin6_port = 0;
                    #[cfg(target_os = "macos")]
                    {
                        addr.sin6_len = std::mem::size_of::<libc::sockaddr_in6>() as u8;
                    }
                    if libc::bind(
                        fd,
                        (&addr as *const libc::sockaddr_in6).cast(),
                        std::mem::size_of::<libc::sockaddr_in6>() as libc::socklen_t,
                    ) == 0
                    {
                        return Some((UdpSocket::from_raw_fd(fd), true));
                    }
                }
                libc::close(fd);
            }
        }
    }
    UdpSocket::bind((Ipv4Addr::UNSPECIFIED, 0))
        .ok()
        .map(|s| (s, false))
}

#[cfg(not(unix))]
fn bind_udp(_prefer_dual_stack: bool) -> Option<(UdpSocket, bool)> {
    UdpSocket::bind((Ipv4Addr::UNSPECIFIED, 0))
        .ok()
        .map(|s| (s, false))
}

#[derive(Default)]
struct LanPeers {
    by_id: HashMap<[u8; 32], SocketAddr>,
    by_tag: HashMap<u64, ([u8; 32], IpAddr)>,
}

pub(crate) struct LanFast {
    port: u16,
    tx: UdpSocket,
    tx6: Option<UdpSocket>,
    peers: Mutex<LanPeers>,
    stop: AtomicBool,
    rx_thread: Mutex<Option<JoinHandle<()>>>,
}

#[cfg(unix)]
fn tune_udp(socket: &UdpSocket, ipv6: bool) {
    use crate::qos::{apply_voice_qos_fd, setsockopt_int};
    use std::os::fd::AsRawFd;

    let fd = socket.as_raw_fd();
    // OS caps vary, especially on embedded Linux. Keep the kernel default
    // if a larger buffer is refused.
    for opt in [libc::SO_SNDBUF, libc::SO_RCVBUF] {
        let _ = setsockopt_int(fd, libc::SOL_SOCKET, opt, 256 * 1024);
    }
    let _ = apply_voice_qos_fd(fd, false);
    if ipv6 {
        let _ = apply_voice_qos_fd(fd, true);
    }

    #[cfg(test)]
    {
        for opt in [libc::SO_SNDBUF, libc::SO_RCVBUF] {
            assert!(crate::qos::getsockopt_int(fd, libc::SOL_SOCKET, opt).unwrap() >= 65536);
        }
        let report = crate::qos::inspect_voice_qos_fd(fd, ipv6);
        assert!(report.service_ok && report.dscp_ok, "{report:?}");
        // Darwin rejects IP_TOS on AF_INET6 sockets.
        #[cfg(target_os = "linux")]
        assert!(crate::qos::inspect_voice_qos_fd(fd, false).dscp_ok);
    }
}

impl LanFast {
    pub(crate) fn start(events: Arc<Events>) -> Option<Arc<Self>> {
        // Keep RX and TX on separate FDs: try_clone() shares O_NONBLOCK on the same
        // open file description, which would turn rx.recv_from() into a 100% busy loop.
        let (rx, dual_stack) = bind_udp(true)?;
        rx.set_nonblocking(false).ok()?;
        #[cfg(all(test, unix))]
        {
            use std::os::fd::AsRawFd;
            let flags = unsafe { libc::fcntl(rx.as_raw_fd(), libc::F_GETFL) };
            assert!(flags >= 0 && (flags & libc::O_NONBLOCK) == 0, "rx socket must be blocking");
        }
        let local = rx.local_addr().ok()?;
        // Darwin sends mapped IPv4 packets with TOS 0 even when IPV6_TCLASS
        // reads back as EF. Send through the corresponding native family.
        let tx = UdpSocket::bind((Ipv4Addr::UNSPECIFIED, 0)).ok()?;
        let tx6 = if dual_stack {
            UdpSocket::bind((Ipv6Addr::UNSPECIFIED, 0)).ok()
        } else {
            None
        };
        if let Some(socket) = &tx6 {
            socket.set_nonblocking(true).ok()?;
            #[cfg(unix)]
            tune_udp(socket, true);
        }
        tx.set_nonblocking(true).ok()?;
        #[cfg(all(test, unix))]
        {
            use std::os::fd::AsRawFd;
            // Verify setting O_NONBLOCK on tx did NOT leak to rx!
            let rx_flags = unsafe { libc::fcntl(rx.as_raw_fd(), libc::F_GETFL) };
            assert!(rx_flags >= 0 && (rx_flags & libc::O_NONBLOCK) == 0, "tx nonblocking leaked to rx");
        }
        #[cfg(unix)]
        {
            tune_udp(&rx, dual_stack);
            tune_udp(&tx, false);
        }
        let fast = Arc::new(Self {
            port: local.port(),
            tx,
            tx6,
            peers: Mutex::default(),
            stop: AtomicBool::new(false),
            rx_thread: Mutex::new(None),
        });
        let worker = fast.clone();
        let handle = thread::Builder::new()
            .name("tele-lan-rx".into())
            .spawn(move || worker.rx_loop(rx, events))
            .ok()?;
        *fast.rx_thread.lock().unwrap() = Some(handle);
        Some(fast)
    }

    pub(crate) fn port(&self) -> u16 {
        self.port
    }

    #[cfg(all(test, unix))]
    pub(crate) fn tx_is_nonblocking(&self) -> bool {
        use std::os::fd::AsRawFd;
        std::iter::once(&self.tx).chain(self.tx6.iter()).all(|socket| {
            let flags = unsafe { libc::fcntl(socket.as_raw_fd(), libc::F_GETFL) };
            flags >= 0 && (flags & libc::O_NONBLOCK) != 0
        })
    }

    pub(crate) fn configure_peer(
        &self,
        peer_id: [u8; 32],
        lan_addr: Option<SocketAddr>,
        remote_port: u16,
    ) -> bool {
        let mut p = self.peers.lock().unwrap();
        let tag = peer_tag(&peer_id);
        match lan_addr {
            Some(addr) if remote_port != 0 => {
                let canon_ip = addr.ip().to_canonical();
                if canon_ip.is_ipv6() && self.tx6.is_none() {
                    p.by_id.remove(&peer_id);
                    if p.by_tag.get(&tag).is_some_and(|(id, _)| id == &peer_id) {
                        p.by_tag.remove(&tag);
                    }
                    return false;
                }
                let target = match (addr, canon_ip) {
                    (SocketAddr::V6(v6), IpAddr::V6(ip6)) => {
                        SocketAddr::V6(SocketAddrV6::new(ip6, remote_port, 0, v6.scope_id()))
                    }
                    (_, IpAddr::V4(ip4)) => {
                        if !is_lan_ipv4(ip4) {
                            p.by_id.remove(&peer_id);
                            if p.by_tag.get(&tag).is_some_and(|(id, _)| id == &peer_id) {
                                p.by_tag.remove(&tag);
                            }
                            return false;
                        }
                        SocketAddr::V4(SocketAddrV4::new(ip4, remote_port))
                    }
                    (_, IpAddr::V6(ip6)) => {
                        SocketAddr::V6(SocketAddrV6::new(ip6, remote_port, 0, 0))
                    }
                };
                p.by_id.insert(peer_id, target);
                p.by_tag.insert(tag, (peer_id, canon_ip));
                true
            }
            _ => {
                p.by_id.remove(&peer_id);
                if p.by_tag.get(&tag).is_some_and(|(id, _)| id == &peer_id) {
                    p.by_tag.remove(&tag);
                }
                false
            }
        }
    }

    pub(crate) fn remove_peer(&self, peer_id: &[u8; 32]) {
        let mut p = self.peers.lock().unwrap();
        p.by_id.remove(peer_id);
        let tag = peer_tag(peer_id);
        if p.by_tag.get(&tag).is_some_and(|(id, _)| id == peer_id) {
            p.by_tag.remove(&tag);
        }
    }

    pub(crate) fn send(&self, peer_id: &[u8; 32], data: &[u8]) -> Result<(), i32> {
        if data.len() != LAN_KVM_FRAME_LEN {
            return Err(TELE_IROH_ERR_ARG);
        }
        let target = {
            let p = self.peers.lock().unwrap();
            *p.by_id.get(peer_id).ok_or(TELE_IROH_ERR_NOTFOUND)?
        };
        let socket = match target {
            SocketAddr::V4(_) => &self.tx,
            SocketAddr::V6(_) => self.tx6.as_ref().ok_or(TELE_IROH_ERR_IO)?,
        };
        socket
            .send_to(data, target)
            .map_err(|_| TELE_IROH_ERR_IO)?;
        Ok(())
    }

    fn rx_loop(&self, rx: UdpSocket, events: Arc<Events>) {
        let mut buf = [0u8; 64];
        while !self.stop.load(Ordering::Relaxed) {
            let Ok((n, src)) = rx.recv_from(&mut buf) else {
                if self.stop.load(Ordering::Relaxed) {
                    break;
                }
                continue;
            };
            if self.stop.load(Ordering::Relaxed) {
                break;
            }
            if n != LAN_KVM_FRAME_LEN {
                continue;
            }
            let src_ip = src.ip().to_canonical();
            let tag = u64::from_le_bytes(buf[4..12].try_into().unwrap());
            let matched = {
                let p = self.peers.lock().unwrap();
                p.by_tag
                    .get(&tag)
                    .and_then(|(id, expected_ip)| is_same_lan_src(src_ip, *expected_ip).then_some(*id))
            };
            let Some(peer_id) = matched else {
                continue;
            };
            events.push(
                TeleIrohEvent::new(TELE_EV_LAN_DATAGRAM, 0, peer_id),
                Bytes::copy_from_slice(&buf[..n]),
            );
        }
    }

    pub(crate) fn stop(&self) {
        self.stop.store(true, Ordering::Relaxed);
        let wake = (Ipv4Addr::LOCALHOST, self.port);
        let _ = self.tx.send_to(&[0u8], wake);
        if let Some(handle) = self.rx_thread.lock().unwrap().take() {
            let _ = handle.join();
        }
    }
}
