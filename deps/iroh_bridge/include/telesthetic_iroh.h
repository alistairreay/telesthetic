#ifndef TELESTHETIC_IROH_H
#define TELESTHETIC_IROH_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ============================================================================
 * Telesthetic Iroh + BLE Bridge C ABI
 *
 * Portable across 64-bit (macOS arm64/x86_64, Linux x86_64) and 32-bit
 * (Linux armv7 NEON via alistairreay/blood v0.0.28-linux-armv7-neon):
 *   - All opaque handles are uint32_t (0 = invalid/error).
 *   - All slice lengths use size_t.
 *   - All 64-bit counters/timestamps travel inside @repr(C) structs.
 *   - No bare u64/i64 function parameters or return values.
 * ============================================================================ */

/* Status codes returned by all tele_iroh_* functions. */
#define TELE_IROH_OK            0
#define TELE_IROH_ERR_ARG      -1
#define TELE_IROH_ERR_STATE    -2
#define TELE_IROH_ERR_IO       -3
#define TELE_IROH_ERR_AUTH     -4
#define TELE_IROH_ERR_FULL     -5
#define TELE_IROH_ERR_TIMEOUT  -6
#define TELE_IROH_ERR_NOTFOUND -7

/* Logical stream channels over an Iroh peer connection. */
#define TELE_STREAM_CONTROL    0u
#define TELE_STREAM_CLIPBOARD  1u
#define TELE_STREAM_FILES      2u
#define TELE_STREAM_MEDIA_CTRL 3u

/* Active transport path bitmask. */
#define TELE_PATH_NONE         0u
#define TELE_PATH_DIRECT_IP    1u
#define TELE_PATH_RELAY        2u
#define TELE_PATH_BLE          4u

/* Discovery source kinds. */
#define TELE_DISC_MDNS         1u
#define TELE_DISC_BLE          2u
#define TELE_DISC_MANUAL       3u

/* Event types emitted by tele_iroh_poll_event. */
#define TELE_EV_NONE              0u
#define TELE_EV_PEER_DISCOVERED   1u
#define TELE_EV_PEER_CONNECTED    2u
#define TELE_EV_PEER_DISCONNECTED 3u
#define TELE_EV_DATAGRAM          4u
#define TELE_EV_STREAM_DATA       5u
#define TELE_EV_PATH_CHANGED      6u
#define TELE_EV_BLE_STATE         7u
#define TELE_EV_LAN_DATAGRAM      8u

typedef struct TeleIrohConfig {
    /* Optional 32-byte Ed25519 secret key; if has_secret_key == 0, generates one. */
    uint8_t secret_key[32];
    uint8_t has_secret_key;
    uint8_t enable_ble;          /* 1 = attach iroh-ble-transport concurrently with IP */
    uint8_t enable_mdns;         /* 1 = enable LAN mDNS discovery */
    uint8_t enable_relay;        /* 1 = enable n0 relay for away-from-desk */
    uint16_t udp_port;           /* 0 = ephemeral OS port */
    uint16_t _pad0;
    uint32_t max_datagram_bytes; /* 0 = default (1200) */
    uint32_t _pad1;
} TeleIrohConfig;

typedef struct TeleIrohIdentity {
    uint8_t secret_key[32];
    uint8_t public_key[32];
} TeleIrohIdentity;

typedef struct TeleIrohPeerStats {
    uint8_t peer_id[32];
    uint32_t path_mask;          /* TELE_PATH_* bitmask */
    uint32_t rtt_us;             /* Smoothed RTT in microseconds */
    uint32_t jitter_us;          /* EWMA inter-arrival jitter in microseconds */
    uint32_t loss_ppm;           /* Packet loss in parts-per-million */
    int32_t ble_rssi_dbm;        /* Last BLE RSSI in dBm (-127 if unavailable) */
    uint32_t tx_datagrams;
    uint32_t rx_datagrams;
    uint32_t _pad0;
    uint64_t bytes_tx;
    uint64_t bytes_rx;
    uint8_t connected;
    uint8_t away_from_desk;      /* 1 if no LAN/BLE proximity and path is relay/WAN */
    uint8_t _pad1[6];
} TeleIrohPeerStats;

typedef struct TeleIrohEvent {
    uint32_t kind;               /* TELE_EV_* */
    uint32_t channel;            /* TELE_STREAM_* or discovery kind or path_mask */
    uint8_t peer_id[32];
    int32_t rssi_dbm;            /* For PEER_DISCOVERED / PATH_CHANGED / BLE_STATE */
    uint32_t rtt_us;
    uint32_t payload_len;        /* Actual bytes copied into caller's payload buffer */
    uint32_t _pad;
    uint64_t timestamp_us;       /* Monotonic host microsecond timestamp */
} TeleIrohEvent;

/* Create an Iroh endpoint with concurrent IP + BLE transports. Returns handle (>0) or 0 on error. */
uint32_t tele_iroh_create(const TeleIrohConfig *cfg, TeleIrohIdentity *out_id);

/* Gracefully close all peer connections, BLE transport, and Tokio runtime. */
int32_t tele_iroh_destroy(uint32_t handle);

/* Copy local 32-byte Ed25519 NodeId public key into out_id (must be >= 32 bytes). */
int32_t tele_iroh_local_id(uint32_t handle, uint8_t *out_id, size_t out_cap);

/* Export a compact UTF-8 ticket string for manual/QR pairing. Returns bytes written or <0. */
int32_t tele_iroh_export_ticket(uint32_t handle, uint8_t *out_buf, size_t out_cap);

/* Connect to a peer by UTF-8 ticket string; writes 32-byte peer NodeId into out_peer_id (>= 32 B). */
int32_t tele_iroh_connect_ticket(
    uint32_t handle,
    const uint8_t *ticket,
    size_t ticket_len,
    uint8_t *out_peer_id,
    size_t out_peer_id_cap
);

/* Connect to a peer by raw 32-byte NodeId (uses BLE discovery, mDNS, or relay lookup). */
int32_t tele_iroh_connect_peer(uint32_t handle, const uint8_t *peer_id, size_t peer_id_len);

/* Immediately disconnect and revoke a peer. */
int32_t tele_iroh_disconnect_peer(uint32_t handle, const uint8_t *peer_id, size_t peer_id_len);

/* Authorize or deauthorize a peer's 32-byte NodeId in the inbound allowlist. */
int32_t tele_iroh_set_peer_authorized(
    uint32_t handle,
    const uint8_t *peer_id,
    size_t peer_id_len,
    uint8_t authorized
);

/* Send an unreliable low-latency QUIC datagram (with optional loss-redundancy hint). */
int32_t tele_iroh_send_datagram(
    uint32_t handle,
    const uint8_t *peer_id,
    size_t peer_id_len,
    const uint8_t *data,
    size_t data_len,
    uint8_t duplicate_on_loss
);

/* Send a length-prefixed message on a reliable QUIC bi-stream (TELE_STREAM_*). */
int32_t tele_iroh_send_stream(
    uint32_t handle,
    const uint8_t *peer_id,
    size_t peer_id_len,
    uint32_t channel,
    const uint8_t *data,
    size_t data_len
);

/* Poll next inbound event (non-blocking if timeout_ms == 0, bounded wait otherwise).
 * Returns 1 if an event was written, 0 on timeout/empty, <0 on error. */
int32_t tele_iroh_poll_event(
    uint32_t handle,
    uint32_t timeout_ms,
    TeleIrohEvent *out_event,
    uint8_t *out_payload,
    size_t out_payload_cap
);

/* Query live telemetry for a specific peer. */
int32_t tele_iroh_peer_stats(
    uint32_t handle,
    const uint8_t *peer_id,
    size_t peer_id_len,
    TeleIrohPeerStats *out_stats
);

/* Query current BLE adapter state (0=off/unavailable, 1=ready/scanning+advertising, 2=error). */
int32_t tele_iroh_ble_status(uint32_t handle);

/* Direct LAN UDP fast-lane port (1..65535, or 0 if unavailable). */
int32_t tele_iroh_lan_port(uint32_t handle);

/* Bind a peer's direct LAN fast-lane UDP port using the authenticated Iroh peer's LAN IPv4.
 * Returns 1 if direct LAN UDP is armed, 0 if peer is WAN/relay or disabled, <0 on error. */
int32_t tele_iroh_lan_configure_peer(
    uint32_t handle,
    const uint8_t *peer_id,
    size_t peer_id_len,
    uint16_t remote_port
);

/* Send a 36-byte authenticated/encrypted LAN KVM UDP frame directly to a peer on the same LAN. */
int32_t tele_iroh_lan_send(
    uint32_t handle,
    const uint8_t *peer_id,
    size_t peer_id_len,
    const uint8_t *data,
    size_t data_len
);

/* Get last human-readable error message for diagnostics. Returns bytes written. */
int32_t tele_iroh_last_error(uint32_t handle, uint8_t *out_buf, size_t out_cap);

#ifdef __cplusplus
}
#endif

#endif /* TELESTHETIC_IROH_H */
