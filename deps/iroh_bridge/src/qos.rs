use std::net::SocketAddr;
#[cfg(unix)]
use std::{
    net::{Ipv4Addr, Ipv6Addr, SocketAddrV4, SocketAddrV6},
    os::fd::RawFd,
};

/// DSCP EF (46 << 2 = 0xB8) for ultra-low-latency interactive KVM traffic.
pub(crate) const DSCP_EF_TOS: libc::c_int = 0xB8;

/// Apple `<sys/socket.h>`: `SO_NET_SERVICE_TYPE` (0x1116) and `NET_SERVICE_TYPE_VO` (4).
/// Marks the UDP socket for WMM `AC_VO` (Interactive Voice) priority, matching Universal Control.
#[cfg(target_os = "macos")]
pub(crate) const SO_NET_SERVICE_TYPE: libc::c_int = 0x1116;
#[cfg(target_os = "macos")]
pub(crate) const NET_SERVICE_TYPE_VO: libc::c_int = 4;

/// Linux `SO_PRIORITY = 6` (`TC_PRIO_INTERACTIVE`), mapped to UP 6 / WMM `AC_VO` in `mac80211`.
#[cfg(target_os = "linux")]
pub(crate) const TC_PRIO_INTERACTIVE: libc::c_int = 6;

#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub(crate) struct QosReport {
    pub service_ok: bool,
    pub dscp_ok: bool,
    pub service_val: i32,
    pub dscp_val: i32,
}

#[cfg(unix)]
pub(crate) fn setsockopt_int(fd: RawFd, level: libc::c_int, opt: libc::c_int, val: libc::c_int) -> bool {
    unsafe {
        libc::setsockopt(
            fd,
            level,
            opt,
            (&val as *const libc::c_int).cast(),
            std::mem::size_of::<libc::c_int>() as libc::socklen_t,
        ) == 0
    }
}

#[cfg(unix)]
pub(crate) fn getsockopt_int(fd: RawFd, level: libc::c_int, opt: libc::c_int) -> Option<libc::c_int> {
    let mut val: libc::c_int = 0;
    let mut len = std::mem::size_of::<libc::c_int>() as libc::socklen_t;
    let rc = unsafe {
        libc::getsockopt(
            fd,
            level,
            opt,
            (&mut val as *mut libc::c_int).cast(),
            &mut len,
        )
    };
    (rc == 0).then_some(val)
}

/// Best-effort WMM `AC_VO` + DSCP EF (`0xB8`) configuration on a bound UDP socket FD.
///
/// Order matters on Linux: `setsockopt(IP_TOS)` resets `sk_priority` via `rt_tos2priority`,
/// so we set `IP_TOS`/`IPV6_TCLASS` first and `SO_PRIORITY`/`SO_NET_SERVICE_TYPE` second.
#[cfg(unix)]
pub(crate) fn apply_voice_qos_fd(fd: RawFd, is_ipv6: bool) -> QosReport {
    if is_ipv6 {
        let _ = setsockopt_int(fd, libc::IPPROTO_IPV6, libc::IPV6_TCLASS, DSCP_EF_TOS);
    } else {
        let _ = setsockopt_int(fd, libc::IPPROTO_IP, libc::IP_TOS, DSCP_EF_TOS);
    }

    #[cfg(target_os = "macos")]
    let _ = setsockopt_int(
        fd,
        libc::SOL_SOCKET,
        SO_NET_SERVICE_TYPE,
        NET_SERVICE_TYPE_VO,
    );
    #[cfg(target_os = "linux")]
    let _ = setsockopt_int(fd, libc::SOL_SOCKET, libc::SO_PRIORITY, TC_PRIO_INTERACTIVE);

    inspect_voice_qos_fd(fd, is_ipv6)
}

#[cfg(unix)]
pub(crate) fn inspect_voice_qos_fd(fd: RawFd, is_ipv6: bool) -> QosReport {
    let mut report = QosReport::default();
    #[cfg(target_os = "macos")]
    if let Some(val) = getsockopt_int(fd, libc::SOL_SOCKET, SO_NET_SERVICE_TYPE) {
        report.service_val = val;
        report.service_ok = val == NET_SERVICE_TYPE_VO;
    }
    #[cfg(target_os = "linux")]
    if let Some(val) = getsockopt_int(fd, libc::SOL_SOCKET, libc::SO_PRIORITY) {
        report.service_val = val;
        report.service_ok = val == TC_PRIO_INTERACTIVE;
    }
    let dscp = if is_ipv6 {
        getsockopt_int(fd, libc::IPPROTO_IPV6, libc::IPV6_TCLASS)
    } else {
        getsockopt_int(fd, libc::IPPROTO_IP, libc::IP_TOS)
    };
    if let Some(val) = dscp {
        report.dscp_val = val;
        report.dscp_ok = (val & 0xFC) == (DSCP_EF_TOS & 0xFC);
    }
    report
}

#[cfg(unix)]
fn udp_socket_local_addr(fd: RawFd) -> Option<SocketAddr> {
    if getsockopt_int(fd, libc::SOL_SOCKET, libc::SO_TYPE) != Some(libc::SOCK_DGRAM) {
        return None;
    }
    let mut storage: libc::sockaddr_storage = unsafe { std::mem::zeroed() };
    let mut len = std::mem::size_of::<libc::sockaddr_storage>() as libc::socklen_t;
    let rc = unsafe { libc::getsockname(fd, (&mut storage as *mut libc::sockaddr_storage).cast(), &mut len) };
    if rc != 0 {
        return None;
    }
    match libc::c_int::from(storage.ss_family) {
        libc::AF_INET if (len as usize) >= std::mem::size_of::<libc::sockaddr_in>() => {
            let sin = unsafe {
                std::ptr::read_unaligned(
                    (&storage as *const libc::sockaddr_storage).cast::<libc::sockaddr_in>(),
                )
            };
            let ip = Ipv4Addr::from(sin.sin_addr.s_addr.to_ne_bytes());
            let port = u16::from_be(sin.sin_port);
            Some(SocketAddr::V4(SocketAddrV4::new(ip, port)))
        }
        libc::AF_INET6 if (len as usize) >= std::mem::size_of::<libc::sockaddr_in6>() => {
            let sin6 = unsafe {
                std::ptr::read_unaligned(
                    (&storage as *const libc::sockaddr_storage).cast::<libc::sockaddr_in6>(),
                )
            };
            let ip = Ipv6Addr::from(sin6.sin6_addr.s6_addr);
            let port = u16::from_be(sin6.sin6_port);
            Some(SocketAddr::V6(SocketAddrV6::new(
                ip,
                port,
                sin6.sin6_flowinfo,
                sin6.sin6_scope_id,
            )))
        }
        _ => None,
    }
}

#[cfg(unix)]
fn matching_udp_fds(addrs: &[SocketAddr]) -> Vec<(RawFd, SocketAddr)> {
    if addrs.is_empty() {
        return Vec::new();
    }
    #[cfg(target_os = "macos")]
    let fd_dir = "/dev/fd";
    #[cfg(not(target_os = "macos"))]
    let fd_dir = "/proc/self/fd";

    let Ok(entries) = std::fs::read_dir(fd_dir) else {
        return Vec::new();
    };
    let mut matched = Vec::new();
    for entry in entries.flatten() {
        let Some(name) = entry.file_name().to_str().and_then(|s| s.parse::<RawFd>().ok()) else {
            continue;
        };
        if name < 0 {
            continue;
        }
        let Some(local) = udp_socket_local_addr(name) else {
            continue;
        };
        if addrs
            .iter()
            .any(|target| target.port() == local.port() && target.ip() == local.ip())
        {
            matched.push((name, local));
        }
    }
    matched
}

/// Apply WMM `AC_VO` + DSCP EF QoS to every UDP socket bound by an `iroh::Endpoint`.
/// Non-fatal best-effort: returns the number of sockets configured.
pub(crate) fn apply_voice_qos_to_bound_addrs(addrs: &[SocketAddr]) -> usize {
    #[cfg(unix)]
    {
        let mut applied = 0;
        for (fd, addr) in matching_udp_fds(addrs) {
            let r = apply_voice_qos_fd(fd, addr.is_ipv6());
            if r.service_ok || r.dscp_ok {
                applied += 1;
            }
        }
        applied
    }
    #[cfg(not(unix))]
    {
        let _ = addrs;
        0
    }
}

#[cfg(all(test, unix))]
pub(crate) fn inspect_bound_addrs(addrs: &[SocketAddr]) -> Vec<(SocketAddr, QosReport)> {
    matching_udp_fds(addrs)
        .into_iter()
        .map(|(fd, addr)| (addr, inspect_voice_qos_fd(fd, addr.is_ipv6())))
        .collect()
}
