mod ffi;
mod peer;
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
            // QUIC can finish the client handshake before the server's 403 arrives.
            if tele_iroh_connect_peer(b.h, a.id.as_ptr(), 32) == 0 {
                b.wait(TELE_EV_PEER_DISCONNECTED, &a);
            }
            let mut e = TeleIrohEvent::default();
            while tele_iroh_poll_event(a.h, 100, &mut e, null_mut(), 0) == 1 {
                assert_ne!(e.kind, TELE_EV_PEER_CONNECTED);
            }
            assert_eq!(tele_iroh_set_peer_authorized(a.h, b.id.as_ptr(), 32, 1), 0);
            assert_eq!(tele_iroh_connect_peer(b.h, a.id.as_ptr(), 32), 0);
            a.wait(TELE_EV_PEER_CONNECTED, &b);
            b.wait(TELE_EV_PEER_CONNECTED, &a);
            assert_eq!(tele_iroh_disconnect_peer(b.h, a.id.as_ptr(), 32), 0);
            a.wait(TELE_EV_PEER_DISCONNECTED, &b);
        }
    }
}
