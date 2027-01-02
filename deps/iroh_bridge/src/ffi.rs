use crate::{
    runtime::{self, BridgeInstance},
    ticket,
};
use std::{
    panic::{AssertUnwindSafe, catch_unwind},
    sync::Arc,
};

pub const TELE_IROH_OK: i32 = 0;
pub const TELE_IROH_ERR_ARG: i32 = -1;
pub const TELE_IROH_ERR_STATE: i32 = -2;
pub const TELE_IROH_ERR_IO: i32 = -3;
pub const TELE_IROH_ERR_AUTH: i32 = -4;
pub const TELE_IROH_ERR_FULL: i32 = -5;
pub const TELE_IROH_ERR_TIMEOUT: i32 = -6;
pub const TELE_IROH_ERR_NOTFOUND: i32 = -7;
pub const TELE_STREAM_CONTROL: u32 = 0;
pub const TELE_STREAM_CLIPBOARD: u32 = 1;
pub const TELE_STREAM_FILES: u32 = 2;
pub const TELE_STREAM_MEDIA_CTRL: u32 = 3;
pub const TELE_PATH_NONE: u32 = 0;
pub const TELE_PATH_DIRECT_IP: u32 = 1;
pub const TELE_PATH_RELAY: u32 = 2;
pub const TELE_PATH_BLE: u32 = 4;
pub const TELE_DISC_MDNS: u32 = 1;
pub const TELE_DISC_BLE: u32 = 2;
pub const TELE_DISC_MANUAL: u32 = 3;
pub const TELE_EV_NONE: u32 = 0;
pub const TELE_EV_PEER_DISCOVERED: u32 = 1;
pub const TELE_EV_PEER_CONNECTED: u32 = 2;
pub const TELE_EV_PEER_DISCONNECTED: u32 = 3;
pub const TELE_EV_DATAGRAM: u32 = 4;
pub const TELE_EV_STREAM_DATA: u32 = 5;
pub const TELE_EV_PATH_CHANGED: u32 = 6;
pub const TELE_EV_BLE_STATE: u32 = 7;
pub const TELE_EV_LAN_DATAGRAM: u32 = 8;
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct TeleIrohConfig {
    pub secret_key: [u8; 32],
    pub has_secret_key: u8,
    pub enable_ble: u8,
    pub enable_mdns: u8,
    pub enable_relay: u8,
    pub udp_port: u16,
    pub _pad0: u16,
    pub max_datagram_bytes: u32,
    pub _pad1: u32,
}
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct TeleIrohIdentity {
    pub secret_key: [u8; 32],
    pub public_key: [u8; 32],
}
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct TeleIrohPeerStats {
    pub peer_id: [u8; 32],
    pub path_mask: u32,
    pub rtt_us: u32,
    pub jitter_us: u32,
    pub loss_ppm: u32,
    pub ble_rssi_dbm: i32,
    pub tx_datagrams: u32,
    pub rx_datagrams: u32,
    pub _pad0: u32,
    pub bytes_tx: u64,
    pub bytes_rx: u64,
    pub connected: u8,
    pub away_from_desk: u8,
    pub _pad1: [u8; 6],
}
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct TeleIrohEvent {
    pub kind: u32,
    pub channel: u32,
    pub peer_id: [u8; 32],
    pub rssi_dbm: i32,
    pub rtt_us: u32,
    pub payload_len: u32,
    pub _pad: u32,
    pub timestamp_us: u64,
}

type Status = Result<i32, i32>;

fn guarded(f: impl FnOnce() -> Status) -> i32 {
    catch_unwind(AssertUnwindSafe(f))
        .unwrap_or(Err(TELE_IROH_ERR_STATE))
        .unwrap_or_else(|e| e)
}

fn call(handle: u32, f: impl FnOnce(&Arc<BridgeInstance>) -> Status) -> i32 {
    guarded(|| {
        let bridge = runtime::get(handle)?;
        let result = f(&bridge);
        if let Err(code) = result {
            let mut message = bridge.state.error.lock().unwrap();
            if code != TELE_IROH_ERR_IO || !message.starts_with("Connect failed") {
                *message = match code {
                    TELE_IROH_ERR_ARG => "Invalid argument",
                    TELE_IROH_ERR_FULL => "Output buffer too small",
                    TELE_IROH_ERR_AUTH => "Unauthorized peer",
                    TELE_IROH_ERR_TIMEOUT => "Operation timed out",
                    TELE_IROH_ERR_NOTFOUND => "Peer not connected",
                    _ => "Transport I/O failed",
                }
                .into();
            }
        }
        result
    })
}

unsafe fn input<'a>(ptr: *const u8, len: usize) -> Result<&'a [u8], i32> {
    if len == 0 {
        return Ok(&[]);
    }
    if ptr.is_null() || len > isize::MAX as usize {
        return Err(TELE_IROH_ERR_ARG);
    }
    Ok(unsafe { std::slice::from_raw_parts(ptr, len) })
}

unsafe fn peer(ptr: *const u8, len: usize) -> Result<[u8; 32], i32> {
    if len != 32 {
        return Err(TELE_IROH_ERR_ARG);
    }
    unsafe { input(ptr, len) }?
        .try_into()
        .map_err(|_| TELE_IROH_ERR_ARG)
}

fn check(ptr: *mut u8, cap: usize, needed: usize) -> Result<(), i32> {
    if ptr.is_null() {
        Err(TELE_IROH_ERR_ARG)
    } else if cap < needed {
        Err(TELE_IROH_ERR_FULL)
    } else {
        Ok(())
    }
}

unsafe fn copy(ptr: *mut u8, cap: usize, data: &[u8]) -> Status {
    check(ptr, cap, data.len())?;
    unsafe { std::ptr::copy_nonoverlapping(data.as_ptr(), ptr, data.len()) };
    Ok(data.len() as i32)
}
/// # Safety
/// Non-null pointers must be aligned and valid for the declared sizes for the call.
/// Output storage must be writable and must not alias any other argument.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tele_iroh_create(
    cfg: *const TeleIrohConfig,
    out_id: *mut TeleIrohIdentity,
) -> u32 {
    catch_unwind(AssertUnwindSafe(|| {
        if cfg.is_null() {
            return 0;
        }
        let Some((id, identity)) = runtime::create(unsafe { cfg.read() }) else {
            return 0;
        };
        if !out_id.is_null() {
            unsafe { out_id.write(identity) };
        }
        id
    }))
    .unwrap_or(0)
}
/// # Safety
/// Non-null pointers must be aligned and valid for the declared sizes for the call.
/// Output storage must be writable and must not alias any other argument.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tele_iroh_destroy(handle: u32) -> i32 {
    guarded(|| runtime::destroy(handle))
}
/// # Safety
/// Non-null pointers must be aligned and valid for the declared sizes for the call.
/// Output storage must be writable and must not alias any other argument.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tele_iroh_local_id(handle: u32, out_id: *mut u8, out_cap: usize) -> i32 {
    call(handle, |b| {
        unsafe { copy(out_id, out_cap, b.state.endpoint.id().as_bytes()) }?;
        Ok(0)
    })
}
/// # Safety
/// Non-null pointers must be aligned and valid for the declared sizes for the call.
/// Output storage must be writable and must not alias any other argument.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tele_iroh_export_ticket(
    handle: u32,
    out_buf: *mut u8,
    out_cap: usize,
) -> i32 {
    call(handle, |b| {
        let ep = &b.state.endpoint;
        let ticket = ticket::encode(&ep.addr(), ep.bound_sockets());
        unsafe { copy(out_buf, out_cap, ticket.as_bytes()) }
    })
}
/// # Safety
/// Non-null pointers must be aligned and valid for the declared sizes for the call.
/// Output storage must be writable and must not alias any other argument.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tele_iroh_connect_ticket(
    handle: u32,
    ticket: *const u8,
    ticket_len: usize,
    out_peer_id: *mut u8,
    out_peer_id_cap: usize,
) -> i32 {
    call(handle, |b| {
        check(out_peer_id, out_peer_id_cap, 32)?;
        if ticket_len > 65536 {
            return Err(TELE_IROH_ERR_ARG);
        }
        let addr =
            ticket::decode(unsafe { input(ticket, ticket_len) }?).ok_or(TELE_IROH_ERR_ARG)?;
        let id = addr.id;
        b.handle.block_on(b.state.connect(addr))?;
        unsafe { copy(out_peer_id, out_peer_id_cap, id.as_bytes()) }?;
        Ok(0)
    })
}
/// # Safety
/// Non-null pointers must be aligned and valid for the declared sizes for the call.
/// Output storage must be writable and must not alias any other argument.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tele_iroh_connect_peer(
    handle: u32,
    peer_id: *const u8,
    peer_id_len: usize,
) -> i32 {
    call(handle, |b| {
        let id = unsafe { peer(peer_id, peer_id_len) }?;
        let remote = iroh::EndpointId::from_bytes(&id).map_err(|_| TELE_IROH_ERR_ARG)?;
        b.state
            .start_connect(&b.handle, iroh::EndpointAddr::new(remote))
    })
}
/// # Safety
/// Non-null pointers must be aligned and valid for the declared sizes for the call.
/// Output storage must be writable and must not alias any other argument.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tele_iroh_disconnect_peer(
    handle: u32,
    peer_id: *const u8,
    peer_id_len: usize,
) -> i32 {
    call(handle, |b| {
        let id = unsafe { peer(peer_id, peer_id_len) }?;
        b.state.peers.lock().unwrap().authorize(id, false);
        Ok(0)
    })
}
/// # Safety
/// Non-null pointers must be aligned and valid for the declared sizes for the call.
/// Output storage must be writable and must not alias any other argument.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tele_iroh_set_peer_authorized(
    handle: u32,
    peer_id: *const u8,
    peer_id_len: usize,
    authorized: u8,
) -> i32 {
    call(handle, |b| {
        let id = unsafe { peer(peer_id, peer_id_len) }?;
        if authorized > 1 {
            return Err(TELE_IROH_ERR_ARG);
        }
        b.state.peers.lock().unwrap().authorize(id, authorized == 1);
        if authorized == 0
            && let Some(lan) = &b.state.lan
        {
            lan.remove_peer(&id);
        }
        Ok(0)
    })
}
/// # Safety
/// Non-null pointers must be aligned and valid for the declared sizes for the call.
/// Output storage must be writable and must not alias any other argument.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tele_iroh_send_datagram(
    handle: u32,
    peer_id: *const u8,
    peer_id_len: usize,
    data: *const u8,
    data_len: usize,
    duplicate_on_loss: u8,
) -> i32 {
    call(handle, |b| {
        let id = unsafe { peer(peer_id, peer_id_len) }?;
        if data_len > b.state.max_datagram {
            return Err(TELE_IROH_ERR_ARG);
        }
        let payload = unsafe { input(data, data_len) }?;
        b.state.peer(id)?.datagram(payload, duplicate_on_loss != 0)
    })
}
/// # Safety
/// Non-null pointers must be aligned and valid for the declared sizes for the call.
/// Output storage must be writable and must not alias any other argument.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tele_iroh_send_stream(
    handle: u32,
    peer_id: *const u8,
    peer_id_len: usize,
    channel: u32,
    data: *const u8,
    data_len: usize,
) -> i32 {
    call(handle, |b| {
        let id = unsafe { peer(peer_id, peer_id_len) }?;
        if channel > TELE_STREAM_MEDIA_CTRL || data_len > crate::peer::MAX_FRAME {
            return Err(TELE_IROH_ERR_ARG);
        }
        let payload = unsafe { input(data, data_len) }?;
        let peer = b.state.peer(id)?;
        b.handle.block_on(async {
            tokio::time::timeout(
                std::time::Duration::from_secs(30),
                peer.stream(channel, payload),
            )
            .await
            .map_err(|_| TELE_IROH_ERR_TIMEOUT)?
        })
    })
}
/// # Safety
/// Non-null pointers must be aligned and valid for the declared sizes for the call.
/// Output storage must be writable and must not alias any other argument.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tele_iroh_poll_event(
    handle: u32,
    timeout_ms: u32,
    out_event: *mut TeleIrohEvent,
    out_payload: *mut u8,
    out_payload_cap: usize,
) -> i32 {
    call(handle, |b| {
        if out_event.is_null() {
            return Err(TELE_IROH_ERR_ARG);
        }
        let Some((mut event, data)) = b.state.events.poll(timeout_ms) else {
            return Ok(0);
        };
        if !out_payload.is_null() && out_payload_cap > 0 {
            let n = data.len().min(out_payload_cap);
            event.payload_len = unsafe { copy(out_payload, out_payload_cap, &data[..n]) }? as u32;
        }
        unsafe { out_event.write(event) };
        Ok(1)
    })
}
/// # Safety
/// Non-null pointers must be aligned and valid for the declared sizes for the call.
/// Output storage must be writable and must not alias any other argument.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tele_iroh_peer_stats(
    handle: u32,
    peer_id: *const u8,
    peer_id_len: usize,
    out_stats: *mut TeleIrohPeerStats,
) -> i32 {
    call(handle, |b| {
        let id = unsafe { peer(peer_id, peer_id_len) }?;
        if out_stats.is_null() {
            return Err(TELE_IROH_ERR_ARG);
        }
        let stats = b.state.peer(id)?.stats();
        unsafe { out_stats.write(stats) };
        Ok(0)
    })
}
/// # Safety
/// Non-null pointers must be aligned and valid for the declared sizes for the call.
/// Output storage must be writable and must not alias any other argument.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tele_iroh_ble_status(handle: u32) -> i32 {
    call(handle, |b| {
        Ok(i32::from(
            b.state
                .ble_status
                .load(std::sync::atomic::Ordering::Relaxed),
        ))
    })
}
/// # Safety
/// Handle must be a valid endpoint handle returned by `tele_iroh_create`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tele_iroh_lan_port(handle: u32) -> i32 {
    call(handle, |b| {
        Ok(b.state.lan.as_ref().map_or(0, |l| i32::from(l.port())))
    })
}
/// # Safety
/// Non-null pointers must be valid for `peer_id_len` bytes (32).
/// Returns 1 if direct LAN UDP fast-lane is armed, 0 if peer is WAN/relay or port == 0.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tele_iroh_lan_configure_peer(
    handle: u32,
    peer_id: *const u8,
    peer_id_len: usize,
    remote_port: u16,
) -> i32 {
    call(handle, |b| {
        let id = unsafe { peer(peer_id, peer_id_len) }?;
        let Some(lan) = &b.state.lan else {
            return Ok(0);
        };
        if remote_port == 0 {
            lan.remove_peer(&id);
            return Ok(0);
        }
        let lan_addr = b.state.peer(id).ok().and_then(|p| p.direct_lan_addr());
        Ok(i32::from(lan.configure_peer(id, lan_addr, remote_port)))
    })
}
/// # Safety
/// Non-null pointers must be valid for their declared lengths (`peer_id_len == 32`, `data_len == 36`).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tele_iroh_lan_send(
    handle: u32,
    peer_id: *const u8,
    peer_id_len: usize,
    data: *const u8,
    data_len: usize,
) -> i32 {
    call(handle, |b| {
        let id = unsafe { peer(peer_id, peer_id_len) }?;
        let payload = unsafe { input(data, data_len) }?;
        let lan = b.state.lan.as_ref().ok_or(TELE_IROH_ERR_STATE)?;
        lan.send(&id, payload)?;
        Ok(0)
    })
}
/// # Safety
/// Non-null pointers must be aligned and valid for the declared sizes for the call.
/// Output storage must be writable and must not alias any other argument.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tele_iroh_last_error(
    handle: u32,
    out_buf: *mut u8,
    out_cap: usize,
) -> i32 {
    guarded(|| {
        let bridge = runtime::get(handle)?;
        let message = bridge.state.error.lock().unwrap();
        unsafe { copy(out_buf, out_cap, message.as_bytes()) }
    })
}

#[test]
fn null_input_requires_zero_length() {
    let ptr = std::ptr::null();
    assert_eq!(unsafe { input(ptr, 0) }, Ok(&[][..]));
    assert_eq!(unsafe { input(ptr, 1) }, Err(TELE_IROH_ERR_ARG));
}
