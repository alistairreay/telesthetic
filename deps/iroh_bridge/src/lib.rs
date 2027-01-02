mod ffi;
mod lan_fast;
mod peer;
mod qos;
mod runtime;
mod ticket;

pub use ffi::*;

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        mem::{offset_of, size_of},
        ptr::{null, null_mut},
        time::{Duration, Instant},
    };

    #[test]
    fn abi_layout() {
        macro_rules! layout {
            ($ty:ty,$size:expr,$($field:ident=$offset:expr),+) => {{
                assert_eq!(size_of::<$ty>(),$size);
                $(assert_eq!(offset_of!($ty,$field),$offset,stringify!($field));)+
            }};
        }
        layout!(
            TeleIrohConfig,
            48,
            secret_key = 0,
            has_secret_key = 32,
            enable_ble = 33,
            enable_mdns = 34,
            enable_relay = 35,
            udp_port = 36,
            _pad0 = 38,
            max_datagram_bytes = 40,
            _pad1 = 44
        );
        layout!(TeleIrohIdentity, 64, secret_key = 0, public_key = 32);
        layout!(
            TeleIrohPeerStats,
            88,
            peer_id = 0,
            path_mask = 32,
            rtt_us = 36,
            jitter_us = 40,
            loss_ppm = 44,
            ble_rssi_dbm = 48,
            tx_datagrams = 52,
            rx_datagrams = 56,
            _pad0 = 60,
            bytes_tx = 64,
            bytes_rx = 72,
            connected = 80,
            away_from_desk = 81,
            _pad1 = 82
        );
        layout!(
            TeleIrohEvent,
            64,
            kind = 0,
            channel = 4,
            peer_id = 8,
            rssi_dbm = 40,
            rtt_us = 44,
            payload_len = 48,
            _pad = 52,
            timestamp_us = 56
        );
    }

    #[test]
    fn bounded_queue() {
        let events = runtime::Events::new();
        let control = TeleIrohEvent::new(TELE_EV_PEER_CONNECTED, 0, [1; 32]);
        events.push(control, bytes::Bytes::new());
        for i in 0..2048 {
            events.push(
                TeleIrohEvent::new(TELE_EV_DATAGRAM, i, [2; 32]),
                bytes::Bytes::new(),
            );
        }
        assert_eq!(events.poll(0).unwrap().0.kind, TELE_EV_PEER_CONNECTED);
        assert_eq!(events.poll(0).unwrap().0.channel, 1);
        for _ in 0..2046 {
            assert!(events.poll(0).is_some());
        }
        assert!(events.poll(1).is_none());
    }

    #[test]
    fn lan_fast_enforces_lan_only_and_delivers_loopback() {
        use std::net::{Ipv4Addr, Ipv6Addr, SocketAddr, SocketAddrV4, SocketAddrV6};
        let ev_a = std::sync::Arc::new(runtime::Events::new());
        let ev_b = std::sync::Arc::new(runtime::Events::new());
        let a = lan_fast::LanFast::start(ev_a.clone()).unwrap();
        let b = lan_fast::LanFast::start(ev_b.clone()).unwrap();
        assert!(a.port() != 0 && b.port() != 0);
        let id_a = [0x11u8; 32];
        let id_b = [0x22u8; 32];
        // Public WAN IPv4 MUST be rejected by LAN fast-lane!
        assert!(!a.configure_peer(
            id_b,
            Some(SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::new(8, 8, 8, 8), 0))),
            b.port()
        ));
        // IPv4 loopback succeeds on dual-stack socket!
        let lo4 = SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::LOCALHOST, 0));
        assert!(a.configure_peer(id_b, Some(lo4), b.port()));
        assert!(b.configure_peer(id_a, Some(lo4), a.port()));
        let mut frame = [0u8; lan_fast::LAN_KVM_FRAME_LEN];
        frame[0] = 0x21;
        frame[4..12].copy_from_slice(&id_a[..8]);
        frame[20] = 0xAB;
        a.send(&id_b, &frame).unwrap();
        let (ev, payload) = ev_b.poll(500).expect("lan v4 frame delivered");
        assert_eq!(ev.kind, TELE_EV_LAN_DATAGRAM);
        assert_eq!(ev.peer_id, id_a);
        assert_eq!(payload.as_ref(), &frame);

        // IPv6 loopback succeeds on the exact same dual-stack socket!
        let lo6 = SocketAddr::V6(SocketAddrV6::new(Ipv6Addr::LOCALHOST, 0, 0, 0));
        assert!(a.configure_peer(id_b, Some(lo6), b.port()));
        assert!(b.configure_peer(id_a, Some(lo6), a.port()));
        frame[20] = 0xCD;
        a.send(&id_b, &frame).unwrap();
        let (ev6, payload6) = ev_b.poll(500).expect("lan v6 frame delivered");
        assert_eq!(ev6.kind, TELE_EV_LAN_DATAGRAM);
        assert_eq!(ev6.peer_id, id_a);
        assert_eq!(payload6.as_ref(), &frame);

        // Same-LAN /64 IPv6 source check allows privacy address rotation and rejects other /64s.
        assert!(lan_fast::is_same_lan_src(
            "2a0d:3344:1f9:cd00:4532:86be:c278:17d5".parse().unwrap(),
            "2a0d:3344:1f9:cd00:1ca6:32b2:e6fa:b343".parse().unwrap(),
        ));
        assert!(!lan_fast::is_same_lan_src(
            "2606:4700:4700::1111".parse().unwrap(),
            "2a0d:3344:1f9:cd00:1ca6:32b2:e6fa:b343".parse().unwrap(),
        ));

        // Unknown peer tag is silently dropped.
        let mut spoof = frame;
        spoof[4] ^= 0xFF;
        a.send(&id_b, &spoof).unwrap();
        assert!(ev_b.poll(50).is_none());

        // Regression guard: tx is non-blocking and separate from blocking rx (verified via fcntl in start()).
        #[cfg(unix)]
        {
            assert!(a.tx_is_nonblocking());
            assert!(b.tx_is_nonblocking());
        }

        a.stop();
        b.stop();
    }

    #[test]
    fn tickets() {
        use iroh::{EndpointAddr, SecretKey, TransportAddr};
        let id = SecretKey::generate().public();
        let addr = EndpointAddr::from_parts(
            id,
            [
                TransportAddr::Ip("10.1.2.3:123".parse().unwrap()),
                TransportAddr::Ip("[2001:db8::2]:234".parse().unwrap()),
                TransportAddr::Relay("https://relay.example.com/".parse().unwrap()),
            ],
        );
        let text = ticket::encode(&addr, vec![]);
        assert_eq!(ticket::decode(text.as_bytes()).unwrap(), addr);
        let bare = ticket::encode(&EndpointAddr::new(id), vec![]);
        assert_eq!(bare.len(), 70);
        assert_eq!(ticket::decode(bare.as_bytes()).unwrap().id, id);
        for suffix in [
            "|a=",
            "|a=bad",
            "|a=1.2.3.4:0",
            "|r=bad",
            "|x=1",
            "|a=[::1]:1|a=[::1]:2",
            "0",
        ] {
            assert!(ticket::decode(format!("{bare}{suffix}").as_bytes()).is_none());
        }
        for bad in [b"".as_slice(), b"tele1:00", b"tele2:bad", &[255]] {
            assert!(ticket::decode(bad).is_none());
        }
        let text = ticket::encode(
            &addr,
            vec!["0.0.0.0:42".parse().unwrap(), "[::]:43".parse().unwrap()],
        );
        assert!(text.contains("127.0.0.1:42") && text.contains("[::1]:43"));
    }

    struct Node {
        h: u32,
        id: [u8; 32],
    }
    impl Node {
        fn new(ble: u8) -> Self {
            let cfg = TeleIrohConfig {
                enable_ble: ble,
                ..Default::default()
            };
            let mut identity = TeleIrohIdentity::default();
            let h = unsafe { tele_iroh_create(&cfg, &mut identity) };
            assert_ne!(h, 0);
            let mut id = [0; 32];
            assert_eq!(unsafe { tele_iroh_local_id(h, id.as_mut_ptr(), 32) }, 0);
            assert_eq!(id, identity.public_key);
            Self { h, id }
        }
        fn wait(&self, kind: u32, other: &Node) -> (TeleIrohEvent, Vec<u8>) {
            let end = Instant::now() + Duration::from_secs(5);
            loop {
                assert!(Instant::now() < end, "timed out waiting for event {kind}");
                let mut event = TeleIrohEvent::default();
                let mut data = vec![0; 4096];
                let rc = unsafe {
                    tele_iroh_poll_event(self.h, 200, &mut event, data.as_mut_ptr(), data.len())
                };
                assert!(rc >= 0);
                if rc == 1 && event.kind == kind && event.peer_id == other.id {
                    data.truncate(event.payload_len as usize);
                    return (event, data);
                }
            }
        }
        fn stats(&self, other: &Node) -> TeleIrohPeerStats {
            let mut s = TeleIrohPeerStats::default();
            assert_eq!(
                unsafe { tele_iroh_peer_stats(self.h, other.id.as_ptr(), 32, &mut s) },
                0
            );
            s
        }
    }
    impl Drop for Node {
        fn drop(&mut self) {
            let rc = unsafe { tele_iroh_destroy(self.h) };
            if !std::thread::panicking() {
                assert_eq!(rc, 0);
            }
        }
    }

    #[test]
    fn deterministic_identity() {
        let cfg = TeleIrohConfig {
            secret_key: [42; 32],
            has_secret_key: 1,
            ..Default::default()
        };
        let mut first = TeleIrohIdentity::default();
        let mut second = TeleIrohIdentity::default();
        unsafe {
            for identity in [&mut first, &mut second] {
                let h = tele_iroh_create(&cfg, identity);
                assert_ne!(h, 0);
                assert_eq!(tele_iroh_destroy(h), 0);
                assert_eq!(identity.secret_key, cfg.secret_key);
            }
            assert_eq!(first.public_key, second.public_key);
            let h = tele_iroh_create(&cfg, null_mut());
            assert_ne!(h, 0);
            let mut id = [0; 32];
            assert_eq!(tele_iroh_local_id(h, id.as_mut_ptr(), id.len()), 0);
            assert_eq!(tele_iroh_destroy(h), 0);
            assert_eq!(id, first.public_key);
        }
    }

    #[test]
    fn telemetry_heuristics() {
        use peer::{compute_away_from_desk as away, should_duplicate};
        let ip = TELE_PATH_DIRECT_IP;
        let relay = TELE_PATH_RELAY;
        let ble = TELE_PATH_BLE;
        assert!(!away(true, ip, true, -127));
        assert!(away(true, relay, false, -127));
        assert!(away(true, ip, false, -88));
        assert!(!away(true, ip, false, -87));
        assert!(!away(true, relay, false, -50));
        assert!(!away(true, ble, false, -127));
        assert!(!away(true, relay | ble, false, -127));
        assert!(!away(false, relay, false, -127));
        assert!(!away(true, TELE_PATH_NONE, false, -127));

        for (path_mask, loss_ppm, jitter_us, rtt_us, expected) in [
            (ip, 4999, 4999, 29999, false),
            (relay, 0, 0, 0, false),
            (ble, 0, 0, 0, true),
            (ip | ble, 0, 0, 0, false),
            (ip, 5000, 0, 0, true),
            (ip, 0, 5000, 0, true),
            (ip, 0, 0, 30000, true),
        ] {
            let stats = TeleIrohPeerStats {
                path_mask,
                loss_ppm,
                jitter_us,
                rtt_us,
                connected: 1,
                ..Default::default()
            };
            assert_eq!(should_duplicate(&stats, true), expected);
            assert!(!should_duplicate(&stats, false));
        }
        assert!(!should_duplicate(&TeleIrohPeerStats::default(), true));

        let local_ips = [
            "100.116.16.28".parse().unwrap(),
            "2601:db8:1:2::10".parse().unwrap(),
        ];
        assert!(peer::nearby("127.0.0.1".parse().unwrap(), &[]));
        assert!(peer::nearby("192.168.1.5".parse().unwrap(), &[]));
        assert!(peer::nearby("100.116.16.28".parse().unwrap(), &local_ips));
        assert!(!peer::nearby("100.116.16.99".parse().unwrap(), &local_ips));
        assert!(peer::nearby(
            "2601:db8:1:2::99".parse().unwrap(),
            &local_ips
        ));
        assert!(!peer::nearby(
            "2601:db8:9:9::99".parse().unwrap(),
            &local_ips
        ));
    }

    #[test]
    fn invalid_arguments() {
        unsafe {
            assert_eq!(tele_iroh_create(null(), null_mut()), 0);
            assert!(tele_iroh_destroy(0) < 0);
            assert!(tele_iroh_ble_status(0) < 0);
            let node = Node::new(0);
            let h = node.h;
            let mut buf = [0; 128];
            let ptr = buf.as_mut_ptr();
            assert_eq!(tele_iroh_local_id(h, null_mut(), 32), TELE_IROH_ERR_ARG);
            assert_eq!(tele_iroh_local_id(h, ptr, 31), TELE_IROH_ERR_FULL);
            assert_eq!(tele_iroh_export_ticket(h, ptr, 1), TELE_IROH_ERR_FULL);
            assert!(tele_iroh_last_error(h, ptr, 128) > 0);
            assert!(tele_iroh_connect_ticket(h, null(), 32, ptr, 32) < 0);
            assert!(tele_iroh_connect_ticket(h, b"bad".as_ptr(), 3, ptr, 32) < 0);
            assert!(tele_iroh_connect_peer(h, ptr, 31) < 0);
            assert!(tele_iroh_set_peer_authorized(h, null(), 32, 1) < 0);
            assert!(tele_iroh_peer_stats(h, ptr, 32, null_mut()) < 0);
            assert!(tele_iroh_poll_event(h, 0, null_mut(), null_mut(), 0) < 0);
            assert_eq!(
                tele_iroh_poll_event(h, 0, &mut TeleIrohEvent::default(), null_mut(), 0),
                0
            );
            assert!(tele_iroh_send_stream(h, ptr, 32, 4, null(), 0) < 0);
            assert!(tele_iroh_send_datagram(h, ptr, 32, null(), 1, 0) < 0);
            drop(node);
            assert!(tele_iroh_destroy(h) < 0);
        }
    }

    #[test]
    fn ble_optional() {
        let node = Node::new(1);
        assert!((0..=2).contains(&unsafe { tele_iroh_ble_status(node.h) }));
    }

    #[test]
    fn loopback() {
        let a = Node::new(0);
        let b = Node::new(0);
        let mut ticket = [0; 4096];
        let mut remote = [0; 32];
        unsafe {
            let n = tele_iroh_export_ticket(a.h, ticket.as_mut_ptr(), ticket.len());
            assert!(n > 0);
            assert_eq!(
                tele_iroh_connect_ticket(b.h, ticket.as_ptr(), n as usize, remote.as_mut_ptr(), 32),
                0
            );
            assert_eq!(remote, a.id);
            a.wait(TELE_EV_PEER_CONNECTED, &b);
            b.wait(TELE_EV_PEER_CONNECTED, &a);
            for (tx, rx) in [(&a, &b), (&b, &a)] {
                let payload = tx.id;
                assert_eq!(
                    tele_iroh_send_datagram(tx.h, rx.id.as_ptr(), 32, payload.as_ptr(), 32, 1),
                    0
                );
                assert_eq!(rx.wait(TELE_EV_DATAGRAM, tx).1, payload);
                for channel in [
                    TELE_STREAM_CONTROL,
                    TELE_STREAM_CLIPBOARD,
                    TELE_STREAM_FILES,
                    TELE_STREAM_MEDIA_CTRL,
                ] {
                    assert_eq!(
                        tele_iroh_send_stream(tx.h, rx.id.as_ptr(), 32, channel, null(), 0),
                        0
                    );
                    let (event, data) = rx.wait(TELE_EV_STREAM_DATA, tx);
                    assert_eq!(event.channel, channel);
                    assert_eq!(event.payload_len, 0);
                    assert!(data.is_empty());
                    for seq in [0, 1] {
                        let frame = [channel as u8, 0, 255, seq];
                        assert_eq!(
                            tele_iroh_send_stream(
                                tx.h,
                                rx.id.as_ptr(),
                                32,
                                channel,
                                frame.as_ptr(),
                                frame.len()
                            ),
                            0
                        );
                        let (event, data) = rx.wait(TELE_EV_STREAM_DATA, tx);
                        assert_eq!(event.channel, channel);
                        assert_eq!(data, frame);
                    }
                }
            }
            for (tx, rx) in [(&a, &b), (&b, &a)] {
                let s = tx.stats(rx);
                assert_eq!(s.connected, 1);
                assert_ne!(s.path_mask & TELE_PATH_DIRECT_IP, 0);
                assert_eq!(s.away_from_desk, 0);
                assert_eq!(s.ble_rssi_dbm, -127);
                assert!(
                    s.bytes_tx > 0 && s.bytes_rx > 0 && s.tx_datagrams > 0 && s.rx_datagrams > 0
                );
            }
            assert_eq!(tele_iroh_set_peer_authorized(a.h, b.id.as_ptr(), 32, 0), 0);
            a.wait(TELE_EV_PEER_DISCONNECTED, &b);
            b.wait(TELE_EV_PEER_DISCONNECTED, &a);
            // Non-blocking connect returns immediately; unauthorized dial must never connect on server.
            assert_eq!(tele_iroh_connect_peer(b.h, a.id.as_ptr(), 32), 0);
            let mut e = TeleIrohEvent::default();
            while tele_iroh_poll_event(a.h, 150, &mut e, null_mut(), 0) == 1 {
                assert_ne!(e.kind, TELE_EV_PEER_CONNECTED);
            }
            let mut b_connected = false;
            let mut b_disconnected = false;
            while tele_iroh_poll_event(b.h, 50, &mut e, null_mut(), 0) == 1 {
                if e.peer_id == a.id && e.kind == TELE_EV_PEER_CONNECTED {
                    b_connected = true;
                } else if e.peer_id == a.id && e.kind == TELE_EV_PEER_DISCONNECTED {
                    b_disconnected = true;
                }
            }
            if b_connected && !b_disconnected {
                b.wait(TELE_EV_PEER_DISCONNECTED, &a);
            }
            assert_eq!(tele_iroh_set_peer_authorized(a.h, b.id.as_ptr(), 32, 1), 0);
            assert_eq!(tele_iroh_connect_peer(b.h, a.id.as_ptr(), 32), 0);
            a.wait(TELE_EV_PEER_CONNECTED, &b);
            b.wait(TELE_EV_PEER_CONNECTED, &a);
            assert_eq!(tele_iroh_disconnect_peer(b.h, a.id.as_ptr(), 32), 0);
            a.wait(TELE_EV_PEER_DISCONNECTED, &b);
        }
    }

    #[test]
    fn connect_peer_non_blocking_and_dedup() {
        let a = Node::new(0);
        let offline = *iroh::SecretKey::generate().public().as_bytes();
        unsafe {
            assert_eq!(
                tele_iroh_connect_peer(a.h, a.id.as_ptr(), 32),
                TELE_IROH_ERR_ARG
            );
            let t0 = Instant::now();
            assert_eq!(
                tele_iroh_connect_peer(a.h, offline.as_ptr(), 32),
                TELE_IROH_OK
            );
            assert_eq!(
                tele_iroh_connect_peer(a.h, offline.as_ptr(), 32),
                TELE_IROH_OK
            );
            assert!(
                t0.elapsed() < Duration::from_millis(50),
                "tele_iroh_connect_peer blocked for {:?}",
                t0.elapsed()
            );
        }
    }

    #[cfg(unix)]
    #[test]
    fn voice_qos_getsockopt_and_live_endpoint() {
        use std::os::fd::AsRawFd;
        // Direct IPv4 UDP socket verification via getsockopt.
        let v4 = std::net::UdpSocket::bind("127.0.0.1:0").expect("bind v4");
        let r4 = qos::apply_voice_qos_fd(v4.as_raw_fd(), false);
        assert!(
            r4.service_ok,
            "expected AC_VO service/priority on IPv4 socket, got {r4:?}"
        );
        assert!(
            r4.dscp_ok,
            "expected DSCP EF (0xB8) on IPv4 socket, got {r4:?}"
        );
        assert_eq!(r4.dscp_val & 0xFC, qos::DSCP_EF_TOS & 0xFC);

        // Direct IPv6 UDP socket verification via getsockopt (when IPv6 loopback is available).
        if let Ok(v6) = std::net::UdpSocket::bind("[::1]:0") {
            let r6 = qos::apply_voice_qos_fd(v6.as_raw_fd(), true);
            assert!(
                r6.service_ok,
                "expected AC_VO service/priority on IPv6 socket, got {r6:?}"
            );
            assert!(
                r6.dscp_ok,
                "expected DSCP EF (0xB8) IPV6_TCLASS on IPv6 socket, got {r6:?}"
            );
        }

        // Live iroh::Endpoint bound UDP socket verification via getsockopt!
        let node = Node::new(0);
        let bridge = runtime::get(node.h).expect("bridge");
        let bound = bridge.state.endpoint.bound_sockets();
        assert!(!bound.is_empty(), "endpoint should have bound UDP sockets");
        let reports = qos::inspect_bound_addrs(&bound);
        assert!(
            !reports.is_empty(),
            "expected to inspect live bound iroh UDP sockets for {bound:?}"
        );
        for (addr, rep) in &reports {
            assert!(
                rep.service_ok && rep.dscp_ok,
                "live iroh socket {addr} missing AC_VO/DSCP EF QoS: {rep:?}"
            );
        }
    }

    #[test]
    fn rfc3550_jitter_no_explosion_on_heartbeat_echo_or_awdl() {
        let make_pkt = |kind: u8, seq: u32, tx_us: u64| -> Vec<u8> {
            let mut b = Vec::with_capacity(26);
            b.push(1); // PROTO_VERSION
            b.push(kind);
            b.extend_from_slice(&seq.to_be_bytes());
            b.extend_from_slice(&tx_us.to_be_bytes());
            b.extend_from_slice(&[0u8; 12]);
            b
        };

        // 1. Reproduce the exact idle Heartbeat + Echo pattern (6 ms then 994 ms gaps!)
        // Previously this exploded jitter_us to 565,475–829,602 us!
        let mut m = peer::Metrics::default();
        let base = Instant::now();
        let mut tx = 10_000_000u64;
        let mut rx = 0u64;
        for i in 0u32..30 {
            let hb = make_pkt(10, i * 2 + 1, tx);
            m.receive(&hb, base + Duration::from_micros(rx));
            // Echo sent 6ms later, arrives with 0.3ms transit variation.
            let echo = make_pkt(10, i * 2 + 2, tx + 6_000);
            m.receive(&echo, base + Duration::from_micros(rx + 6_300));
            // Duplicate packet (same tx_us) must be ignored.
            m.receive(&echo, base + Duration::from_micros(rx + 6_600));
            tx += 1_000_000;
            rx += 1_000_100;
        }
        assert!(
            m.counters.jitter_us < 1_000,
            "idle heartbeat+echo jitter exploded: {} us",
            m.counters.jitter_us
        );

        // 2. Simulate 120 Hz motion under real macOS AWDL (5 ms baseline + 75 ms stall every 500 ms).
        let mut awdl = peer::Metrics::default();
        for i in 0u64..360 {
            let tx_us = 1_000_000 + i * 8_333;
            let phase = (i * 8_333) % 500_000;
            let delay = 75_000_u64.saturating_sub(phase);
            let rx_us = i * 8_333 + 5_000 + delay;
            let pkt = make_pkt(2, (i + 1) as u32, tx_us);
            awdl.receive(&pkt, base + Duration::from_micros(rx_us));
        }
        assert!(
            awdl.counters.jitter_us > 1_000 && awdl.counters.jitter_us < 35_000,
            "AWDL RFC 3550 jitter out of realistic range (1..35ms): {} us",
            awdl.counters.jitter_us
        );

        // 3. Long pause (> 2.5s) and single huge spike must stay clamped <= 150ms / 16.
        let mut paused = peer::Metrics::default();
        paused.receive(&make_pkt(2, 1, 100_000), base);
        paused.receive(
            &make_pkt(2, 2, 10_100_000),
            base + Duration::from_secs(10),
        );
        assert_eq!(paused.counters.jitter_us, 0);
        // Out-of-order older packet must not corrupt baseline or jitter.
        paused.receive(
            &make_pkt(2, 3, 5_000_000),
            base + Duration::from_secs(10) + Duration::from_millis(5),
        );
        assert_eq!(paused.counters.jitter_us, 0);
    }
}
