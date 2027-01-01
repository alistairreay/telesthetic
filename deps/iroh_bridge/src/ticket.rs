use iroh::{EndpointAddr, EndpointId, RelayUrl, TransportAddr};
use std::fmt::Write;
use std::net::{Ipv4Addr, Ipv6Addr, SocketAddr};

pub(crate) fn encode(addr: &EndpointAddr, bound: Vec<SocketAddr>) -> String {
    let mut ticket = String::from("tele1:");
    for byte in addr.id.as_bytes() {
        write!(ticket, "{byte:02x}").unwrap();
    }
    let mut ips: Vec<_> = addr.ip_addrs().copied().collect();
    for mut socket in bound {
        if socket.ip().is_unspecified() {
            socket.set_ip(if socket.is_ipv4() {
                Ipv4Addr::LOCALHOST.into()
            } else {
                Ipv6Addr::LOCALHOST.into()
            });
        }
        if !ips.contains(&socket) {
            ips.push(socket);
        }
    }
    if !ips.is_empty() {
        ticket.push_str("|a=");
        ticket.push_str(
            &ips.iter()
                .map(ToString::to_string)
                .collect::<Vec<_>>()
                .join(","),
        );
    }
    let relays: Vec<_> = addr
        .relay_urls()
        .map(|r| r.to_string().replace(',', "%2C").replace('|', "%7C"))
        .collect();
    if !relays.is_empty() {
        ticket.push_str("|r=");
        ticket.push_str(&relays.join(","));
    }
    ticket
}

pub(crate) fn decode(input: &[u8]) -> Option<EndpointAddr> {
    let mut parts = std::str::from_utf8(input)
        .ok()?
        .strip_prefix("tele1:")?
        .split('|');
    let hex = parts.next()?;
    if hex.len() != 64 || !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    let mut key = [0; 32];
    for (idx, byte) in key.iter_mut().enumerate() {
        *byte = u8::from_str_radix(&hex[idx * 2..idx * 2 + 2], 16).ok()?;
    }
    let id = EndpointId::from_bytes(&key).ok()?;
    let mut addrs = Vec::new();
    let mut seen_ip = false;
    let mut seen_relay = false;
    for part in parts {
        match part.split_once('=')? {
            ("a", list) if !seen_ip && !seen_relay => {
                seen_ip = true;
                for value in list.split(',') {
                    let socket = value.parse::<SocketAddr>().ok()?;
                    if socket.port() == 0 || socket.ip().is_unspecified() {
                        return None;
                    }
                    addrs.push(TransportAddr::Ip(socket));
                }
            }
            ("r", list) if !seen_relay => {
                seen_relay = true;
                for value in list.split(',') {
                    if !value.starts_with("https://") && !value.starts_with("http://") {
                        return None;
                    }
                    addrs.push(TransportAddr::Relay(value.parse::<RelayUrl>().ok()?));
                }
            }
            _ => return None,
        }
    }
    Some(EndpointAddr::from_parts(id, addrs))
}
