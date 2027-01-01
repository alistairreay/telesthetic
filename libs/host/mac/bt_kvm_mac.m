#import "host_mac_internal.h"
#import <CoreBluetooth/CoreBluetooth.h>
#import <IOBluetooth/IOBluetooth.h>
#include <stdlib.h>
#include <string.h>

static NSString *const kTeleBleSvcUuid = @"74656c65-4B56-4D31-8000-000000000001";
static NSString *const kTeleBleTxUuid  = @"74656c65-4B56-4D31-8000-000000000002";
static NSString *const kTeleBleRxUuid  = @"74656c65-4B56-4D31-8000-000000000003";
static NSString *const kTeleBleTokUuid = @"74656c65-4B56-4D31-8000-000000000004";

#define BT_MAX_PEERS 8
#define BT_TX_CAP 16
#define BT_RX_CAP 256
#define BT_L2CAP_INFLIGHT_MAX 4

typedef struct {
    uint8_t used, l2cap_opening, l2cap_inflight, ble_connecting, ble_token_ok, tx_scheduled_lane;
    uint8_t peer_id[32];
    uint32_t peer_lo, peer_hi;
    TeleHostBtPeerConfig cfg;
    TeleHostBtPeerStats stats;
    uint64_t l2cap_next_try_us, l2cap_backoff_us, ble_connect_since_us;
    uint8_t tx_buf[BT_TX_CAP][20];
    unsigned tx_head, tx_count;
} TeleMacBtPeer;

@interface TeleMacBt : NSObject <CBCentralManagerDelegate, CBPeripheralDelegate,
                                 IOBluetoothL2CAPChannelDelegate, IOBluetoothDevicePairDelegate> {
  @public
    os_unfair_lock lock;
    BOOL live, stopped, scanning;
    uint64_t scan_started_us;
    uint8_t local_addr[6], ble_token[8], powered, authorized;
    TeleMacBtPeer peers[BT_MAX_PEERS];
    TeleHostBtFrame rx_ring[BT_RX_CAP];
    unsigned rx_head, rx_count;
    dispatch_queue_t cb_queue;
    dispatch_queue_t iobt_queue;
    CBCentralManager *central;
    NSMutableDictionary<NSNumber *, CBPeripheral *> *cbPeriphs;
    NSMutableDictionary<NSNumber *, CBCharacteristic *> *cbTx, *cbRx, *cbTok;
    NSMutableSet<NSUUID *> *cbRejected;
    NSMutableDictionary<NSNumber *, IOBluetoothL2CAPChannel *> *l2Chans;
    NSMutableDictionary<NSNumber *, IOBluetoothDevicePair *> *pairOps;
    dispatch_source_t timer;
}
@end

static int hexNib(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static BOOL parseAddr(NSString *str, uint8_t out[6]) {
    const char *s = str.UTF8String;
    if (!s) return NO;
    unsigned idx = 0;
    while (*s && idx < 6) {
        while (*s == ':' || *s == '-' || *s == ' ') ++s;
        int hi = hexNib(s[0]), lo = s[0] ? hexNib(s[1]) : -1;
        if (hi < 0 || lo < 0) return NO;
        out[idx++] = (uint8_t)((hi << 4) | lo);
        s += 2;
    }
    return idx == 6;
}

static BOOL zeroAddr(const uint8_t a[6]) { return (a[0] | a[1] | a[2] | a[3] | a[4] | a[5]) == 0; }
static uint32_t u32Le(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}
static void syncLane(TeleMacBtPeer *p) {
    p->stats.active_lane = p->stats.l2cap_connected ? TELE_BT_LANE_L2CAP
                         : p->stats.ble_connected ? TELE_BT_LANE_BLE_GATT : TELE_BT_LANE_NONE;
}
static int findPeer(TeleMacBt *bt, const uint8_t id[32]) {
    for (int i = 0; i < BT_MAX_PEERS; ++i)
        if (bt->peers[i].used && memcmp(bt->peers[i].peer_id, id, 32) == 0) return i;
    return -1;
}
static void pushRx(TeleMacBt *bt, int slot, uint8_t lane, const uint8_t data[20]) {
    if (bt->rx_count == BT_RX_CAP) { bt->rx_head = (bt->rx_head + 1) % BT_RX_CAP; --bt->rx_count; }
    TeleHostBtFrame *f = &bt->rx_ring[(bt->rx_head + bt->rx_count++) % BT_RX_CAP];
    memcpy(f->data, data, 20);
    f->len = 20; f->lane = lane; f->_pad[0] = f->_pad[1] = 0;
    if (slot >= 0 && slot < BT_MAX_PEERS && bt->peers[slot].used) {
        f->peer_lo = bt->peers[slot].peer_lo; f->peer_hi = bt->peers[slot].peer_hi;
        bt->peers[slot].stats.rx_frames++;
    } else { f->peer_lo = f->peer_hi = 0; }
    f->timestamp_us = tele_mac_now_us();
}
static void pushTx(TeleMacBtPeer *p, const uint8_t frame[20]) {
    if (p->tx_count == BT_TX_CAP) {
        unsigned drop = 0;
        for (unsigned i = 0; i < p->tx_count; ++i) {
            uint8_t k = p->tx_buf[(p->tx_head + i) % BT_TX_CAP][0] & 0x0Fu;
            if (k == 1u || k == 2u) { drop = i; break; }
        }
        for (unsigned i = drop; i + 1 < p->tx_count; ++i)
            memcpy(p->tx_buf[(p->tx_head + i) % BT_TX_CAP], p->tx_buf[(p->tx_head + i + 1) % BT_TX_CAP], 20);
        --p->tx_count;
        p->stats.tx_drops++;
    }
    memcpy(p->tx_buf[(p->tx_head + p->tx_count++) % BT_TX_CAP], frame, 20);
}
static BOOL popTx(TeleMacBtPeer *p, uint8_t out[20]) {
    if (!p->tx_count) return NO;
    memcpy(out, p->tx_buf[p->tx_head], 20);
    p->tx_head = (p->tx_head + 1) % BT_TX_CAP;
    --p->tx_count;
    return YES;
}
static int slotInDict(NSDictionary<NSNumber *, id> *d, id obj) {
    for (NSNumber *k in d) if (d[k] == obj) return k.intValue;
    return -1;
}

@implementation TeleMacBt

- (void)refreshScan {
    if (stopped || !central || central.state != CBManagerStatePoweredOn) return;
    CBUUID *svcU = [CBUUID UUIDWithString:kTeleBleSvcUuid];
    uint64_t now = tele_mac_now_us();
    NSMutableArray<CBPeripheral *> *stale = [NSMutableArray array];
    BOOL need = NO;
    os_unfair_lock_lock(&lock);
    for (int i = 0; i < BT_MAX_PEERS; ++i) {
        TeleMacBtPeer *s = &peers[i];
        if (!s->used || !s->cfg.enable_ble_gatt || s->stats.ble_connected) continue;
        if (s->ble_connecting && s->ble_connect_since_us && now - s->ble_connect_since_us > 10000000ULL) {
            s->ble_connecting = 0; s->ble_connect_since_us = 0;
            if (cbPeriphs[@(i)]) { [stale addObject:cbPeriphs[@(i)]]; [cbPeriphs removeObjectForKey:@(i)]; }
            [cbTx removeObjectForKey:@(i)]; [cbRx removeObjectForKey:@(i)]; [cbTok removeObjectForKey:@(i)];
        }
        if (!s->ble_connecting) need = YES;
    }
    os_unfair_lock_unlock(&lock);
    for (CBPeripheral *p in stale) [central cancelPeripheralConnection:p];
    if (need) {
        if (scanning && now - scan_started_us > 8000000ULL) {
            [cbRejected removeAllObjects]; [central stopScan]; scanning = NO;
        }
        NSArray<CBPeripheral *> *conn = [central retrieveConnectedPeripheralsWithServices:@[ svcU ]];
        for (CBPeripheral *p in conn) {
            if (slotInDict(cbPeriphs, p) >= 0 || [cbRejected containsObject:p.identifier]) continue;
            int slot = -1;
            os_unfair_lock_lock(&lock);
            for (int i = 0; i < BT_MAX_PEERS; ++i) {
                TeleMacBtPeer *s = &peers[i];
                if (s->used && s->cfg.enable_ble_gatt && !s->stats.ble_connected && !s->ble_connecting) {
                    slot = i; s->ble_connecting = 1; s->ble_connect_since_us = now; s->ble_token_ok = 0; break;
                }
            }
            os_unfair_lock_unlock(&lock);
            if (slot < 0) break;
            cbPeriphs[@(slot)] = p; p.delegate = self;
            [central connectPeripheral:p options:nil];
        }
        need = NO;
        os_unfair_lock_lock(&lock);
        for (int i = 0; i < BT_MAX_PEERS; ++i)
            if (peers[i].used && peers[i].cfg.enable_ble_gatt && !peers[i].stats.ble_connected && !peers[i].ble_connecting) {
                need = YES; break;
            }
        os_unfair_lock_unlock(&lock);
    }
    if (need && !scanning) {
        [central scanForPeripheralsWithServices:@[ svcU ]
                                        options:@{ CBCentralManagerScanOptionAllowDuplicatesKey : @NO }];
        scanning = YES; scan_started_us = now;
    } else if (!need && scanning) {
        [central stopScan];
        scanning = NO;
    }
}

- (void)drainBle:(int)slot {
    if (stopped) return;
    CBPeripheral *p = cbPeriphs[@(slot)];
    CBCharacteristic *tx = cbTx[@(slot)];
    if (!p || !tx || p.state != CBPeripheralStateConnected) return;
    while (p.canSendWriteWithoutResponse) {
        uint8_t frame[20];
        BOOL have = NO;
        os_unfair_lock_lock(&lock);
        if (slot >= 0 && slot < BT_MAX_PEERS && peers[slot].used &&
            peers[slot].stats.ble_connected && !peers[slot].stats.l2cap_connected) {
            have = popTx(&peers[slot], frame);
            if (have) peers[slot].stats.tx_frames++;
        }
        if (!have && slot >= 0 && slot < BT_MAX_PEERS && peers[slot].tx_scheduled_lane == TELE_BT_LANE_BLE_GATT)
            peers[slot].tx_scheduled_lane = 0;
        os_unfair_lock_unlock(&lock);
        if (!have) break;
        [p writeValue:[NSData dataWithBytes:frame length:20] forCharacteristic:tx type:CBCharacteristicWriteWithoutResponse];
    }
}

- (void)drainL2cap:(int)slot {
    if (stopped) return;
    IOBluetoothL2CAPChannel *ch = l2Chans[@(slot)];
    if (!ch) return;
    for (;;) {
        uint8_t frame[20];
        BOOL have = NO;
        os_unfair_lock_lock(&lock);
        if (slot >= 0 && slot < BT_MAX_PEERS && peers[slot].used &&
            peers[slot].stats.l2cap_connected && peers[slot].l2cap_inflight < BT_L2CAP_INFLIGHT_MAX) {
            have = popTx(&peers[slot], frame);
            if (have) { peers[slot].l2cap_inflight++; peers[slot].stats.tx_frames++; }
        }
        if (!have && slot >= 0 && slot < BT_MAX_PEERS && peers[slot].tx_scheduled_lane == TELE_BT_LANE_L2CAP)
            peers[slot].tx_scheduled_lane = 0;
        os_unfair_lock_unlock(&lock);
        if (!have) break;
        if ([ch writeAsync:frame length:20 refcon:(void *)(intptr_t)slot] != kIOReturnSuccess) {
            os_unfair_lock_lock(&lock);
            if (peers[slot].l2cap_inflight) peers[slot].l2cap_inflight--;
            peers[slot].stats.tx_drops++; peers[slot].tx_scheduled_lane = 0;
            os_unfair_lock_unlock(&lock);
            break;
        }
    }
}

- (void)maybeConnectL2cap:(int)slot {
    if (stopped || !live) return;
    uint8_t addr[6]; uint16_t psm = 0; uint64_t now = tele_mac_now_us();
    os_unfair_lock_lock(&lock);
    TeleMacBtPeer *p = &peers[slot];
    if (!powered || !authorized || !p->used || !p->cfg.enable_l2cap || p->stats.l2cap_connected ||
        p->l2cap_opening || zeroAddr(p->cfg.bt_addr) || now < p->l2cap_next_try_us) {
        os_unfair_lock_unlock(&lock); return;
    }
    memcpy(addr, p->cfg.bt_addr, 6);
    psm = p->cfg.l2cap_psm ? p->cfg.l2cap_psm : TELE_BT_KVM_PSM_DEFAULT;
    os_unfair_lock_unlock(&lock);

    BluetoothDeviceAddress baddr; memcpy(baddr.data, addr, 6);
    IOBluetoothDevice *dev = [IOBluetoothDevice deviceWithAddress:&baddr];
    BOOL paired = dev && [dev isPaired];
    os_unfair_lock_lock(&lock);
    if (!peers[slot].used) { os_unfair_lock_unlock(&lock); return; }
    peers[slot].stats.classic_paired = paired ? 1 : 0;
    if (!paired) { peers[slot].l2cap_next_try_us = now + 5000000ULL; os_unfair_lock_unlock(&lock); return; }
    peers[slot].l2cap_opening = 1;
    os_unfair_lock_unlock(&lock);

    IOBluetoothL2CAPChannel *chan = nil;
    if ([dev openL2CAPChannelAsync:&chan withPSM:psm delegate:self] != kIOReturnSuccess || !chan) {
        os_unfair_lock_lock(&lock);
        if (peers[slot].used) {
            peers[slot].l2cap_opening = 0;
            uint64_t b = peers[slot].l2cap_backoff_us ? peers[slot].l2cap_backoff_us * 2 : 1000000ULL;
            peers[slot].l2cap_backoff_us = b > 15000000ULL ? 15000000ULL : b;
            peers[slot].l2cap_next_try_us = tele_mac_now_us() + peers[slot].l2cap_backoff_us;
        }
        os_unfair_lock_unlock(&lock);
    } else { l2Chans[@(slot)] = chan; }
}

- (void)startPair:(int)slot addr:(NSData *)addrData {
    if (stopped || !live || addrData.length != 6) return;
    BluetoothDeviceAddress baddr; memcpy(baddr.data, addrData.bytes, 6);
    IOBluetoothDevice *dev = [IOBluetoothDevice deviceWithAddress:&baddr];
    if (!dev) {
        os_unfair_lock_lock(&lock);
        if (peers[slot].used) peers[slot].stats.pairing_state = TELE_BT_PAIR_FAILED;
        os_unfair_lock_unlock(&lock); return;
    }
    if (pairOps[@(slot)]) { [pairOps[@(slot)] stop]; [pairOps removeObjectForKey:@(slot)]; }
    IOBluetoothDevicePair *pair = [IOBluetoothDevicePair pairWithDevice:dev];
    pair.delegate = self; pairOps[@(slot)] = pair;
    os_unfair_lock_lock(&lock);
    if (peers[slot].used) peers[slot].stats.pairing_state = TELE_BT_PAIR_IN_PROGRESS;
    os_unfair_lock_unlock(&lock);
    if ([pair start] != kIOReturnSuccess) {
        [pairOps removeObjectForKey:@(slot)];
        os_unfair_lock_lock(&lock);
        if (peers[slot].used) peers[slot].stats.pairing_state = TELE_BT_PAIR_FAILED;
        os_unfair_lock_unlock(&lock);
    }
}

- (void)devicePairingUserConfirmationRequest:(id)sender numericValue:(BluetoothNumericValue)val {
    (void)val;
    if ([sender respondsToSelector:@selector(replyUserConfirmation:)])
        [(IOBluetoothDevicePair *)sender replyUserConfirmation:YES];
}

- (void)devicePairingFinished:(id)sender error:(IOReturn)err {
    int slot = slotInDict(pairOps, sender);
    if (slot < 0) return;
    [pairOps removeObjectForKey:@(slot)];
    os_unfair_lock_lock(&lock);
    if (peers[slot].used) {
        if (err == kIOReturnSuccess) {
            peers[slot].stats.classic_paired = 1; peers[slot].stats.pairing_state = TELE_BT_PAIR_PAIRED;
            peers[slot].l2cap_backoff_us = 0; peers[slot].l2cap_next_try_us = 0;
        } else { peers[slot].stats.pairing_state = TELE_BT_PAIR_FAILED; }
    }
    os_unfair_lock_unlock(&lock);
    if (err == kIOReturnSuccess) [self maybeConnectL2cap:slot];
}

- (void)l2capChannelOpenComplete:(IOBluetoothL2CAPChannel *)ch status:(IOReturn)err {
    int slot = slotInDict(l2Chans, ch);
    if (slot < 0) return;
    os_unfair_lock_lock(&lock);
    if (peers[slot].used) {
        peers[slot].l2cap_opening = 0;
        if (err == kIOReturnSuccess) {
            peers[slot].stats.l2cap_connected = 1; peers[slot].l2cap_inflight = 0;
            peers[slot].l2cap_backoff_us = 0; peers[slot].l2cap_next_try_us = 0;
            peers[slot].tx_scheduled_lane = 0;
        } else {
            peers[slot].stats.l2cap_connected = 0;
            uint64_t b = peers[slot].l2cap_backoff_us ? peers[slot].l2cap_backoff_us * 2 : 1500000ULL;
            peers[slot].l2cap_backoff_us = b > 15000000ULL ? 15000000ULL : b;
            peers[slot].l2cap_next_try_us = tele_mac_now_us() + peers[slot].l2cap_backoff_us;
        }
        syncLane(&peers[slot]);
    }
    os_unfair_lock_unlock(&lock);
    if (err != kIOReturnSuccess) { [ch setDelegate:nil]; [l2Chans removeObjectForKey:@(slot)]; }
    else [self drainL2cap:slot];
}

- (void)l2capChannelData:(IOBluetoothL2CAPChannel *)ch data:(void *)ptr length:(size_t)len {
    if (!ptr || len != 20) return;
    int slot = slotInDict(l2Chans, ch);
    os_unfair_lock_lock(&lock);
    pushRx(self, slot, TELE_BT_LANE_L2CAP, (const uint8_t *)ptr);
    os_unfair_lock_unlock(&lock);
}

- (void)l2capChannelWriteComplete:(IOBluetoothL2CAPChannel *)ch refcon:(void *)refcon status:(IOReturn)err {
    (void)ch; (void)err;
    int slot = (int)(intptr_t)refcon;
    if (slot < 0 || slot >= BT_MAX_PEERS) return;
    os_unfair_lock_lock(&lock);
    if (peers[slot].used && peers[slot].l2cap_inflight) peers[slot].l2cap_inflight--;
    os_unfair_lock_unlock(&lock);
    [self drainL2cap:slot];
}

- (void)l2capChannelClosed:(IOBluetoothL2CAPChannel *)ch {
    int slot = slotInDict(l2Chans, ch);
    [ch setDelegate:nil];
    if (slot < 0) return;
    [l2Chans removeObjectForKey:@(slot)];
    os_unfair_lock_lock(&lock);
    if (peers[slot].used) {
        peers[slot].stats.l2cap_connected = 0; peers[slot].l2cap_opening = 0; peers[slot].l2cap_inflight = 0;
        peers[slot].l2cap_next_try_us = tele_mac_now_us() + 1000000ULL;
        syncLane(&peers[slot]);
    }
    os_unfair_lock_unlock(&lock);
}

- (void)refreshLocalControllerAsync {
    if (stopped || !live || !iobt_queue) return;
    __weak TeleMacBt *wbt = self;
    dispatch_async(iobt_queue, ^{
        TeleMacBt *s = wbt;
        if (!s || s->stopped) return;
        IOBluetoothHostController *hc = [IOBluetoothHostController defaultController];
        uint8_t addr[6] = {0};
        BOOL ok = hc && parseAddr([hc addressAsString], addr);
        uint8_t pwr = (hc && [hc powerState] == kBluetoothHCIPowerStateON) ? 1 : 0;
        os_unfair_lock_lock(&s->lock);
        if (ok) memcpy(s->local_addr, addr, 6);
        if (pwr) s->powered = 1;
        os_unfair_lock_unlock(&s->lock);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!s->stopped) for (int i = 0; i < BT_MAX_PEERS; ++i) [s maybeConnectL2cap:i];
        });
    });
}

- (void)centralManagerDidUpdateState:(CBCentralManager *)c {
    uint8_t pwr = c.state == CBManagerStatePoweredOn ? 1 : 0;
    uint8_t auth = CBManager.authorization == CBManagerAuthorizationAllowedAlways ? 1 : 0;
    os_unfair_lock_lock(&lock);
    powered = pwr; authorized = auth;
    if (!pwr) {
        for (int i = 0; i < BT_MAX_PEERS; ++i)
            if (peers[i].used) { peers[i].stats.ble_connected = 0; peers[i].ble_connecting = 0; syncLane(&peers[i]); }
    }
    os_unfair_lock_unlock(&lock);
    if (!pwr) scanning = NO;
    else {
        [self refreshScan];
        [self refreshLocalControllerAsync];
    }
}

- (void)centralManager:(CBCentralManager *)c didDiscoverPeripheral:(CBPeripheral *)p
     advertisementData:(NSDictionary<NSString *, id> *)adv RSSI:(NSNumber *)rssi {
    (void)c; if (stopped) return;
    NSData *mfg = [adv[CBAdvertisementDataManufacturerDataKey] isKindOfClass:NSData.class]
                      ? adv[CBAdvertisementDataManufacturerDataKey] : nil;
    const uint8_t *mb = (mfg.length >= 6) ? (const uint8_t *)mfg.bytes : NULL;
    BOOL hasTok = mb && mb[0] == 0xFF && mb[1] == 0xFF;
    int match = -1, fallback = -1, cands = 0;
    os_unfair_lock_lock(&lock);
    for (int i = 0; i < BT_MAX_PEERS; ++i) {
        TeleMacBtPeer *s = &peers[i];
        if (!s->used || !s->cfg.enable_ble_gatt || s->stats.ble_connected || s->ble_connecting) continue;
        cands++; fallback = i;
        if (hasTok && memcmp(mb + 2, s->cfg.ble_token, 4) == 0) { match = i; break; }
    }
    if (match < 0 && !hasTok && cands == 1) match = fallback;
    if (match >= 0) {
        peers[match].ble_connecting = 1; peers[match].ble_connect_since_us = tele_mac_now_us(); peers[match].ble_token_ok = 0;
        if (rssi && rssi.intValue < 0 && rssi.intValue > -127) peers[match].stats.rssi_dbm = rssi.intValue;
    }
    os_unfair_lock_unlock(&lock);
    if (match < 0) return;
    cbPeriphs[@(match)] = p; p.delegate = self;
    [central connectPeripheral:p options:nil];
    [self refreshScan];
}

- (void)centralManager:(CBCentralManager *)c didConnectPeripheral:(CBPeripheral *)p {
    (void)c;
    if (slotInDict(cbPeriphs, p) < 0) { [central cancelPeripheralConnection:p]; return; }
    [p discoverServices:@[ [CBUUID UUIDWithString:kTeleBleSvcUuid] ]];
}

- (void)dropBle:(CBPeripheral *)p {
    int slot = slotInDict(cbPeriphs, p);
    if (slot < 0) return;
    [cbPeriphs removeObjectForKey:@(slot)]; [cbTx removeObjectForKey:@(slot)];
    [cbRx removeObjectForKey:@(slot)]; [cbTok removeObjectForKey:@(slot)];
    os_unfair_lock_lock(&lock);
    if (peers[slot].used) {
        peers[slot].ble_connecting = 0; peers[slot].stats.ble_connected = 0; peers[slot].ble_token_ok = 0;
        syncLane(&peers[slot]);
    }
    os_unfair_lock_unlock(&lock);
    [self refreshScan];
}

- (void)centralManager:(CBCentralManager *)c didFailToConnectPeripheral:(CBPeripheral *)p error:(NSError *)e {
    (void)c; (void)e; [self dropBle:p];
}
- (void)centralManager:(CBCentralManager *)c didDisconnectPeripheral:(CBPeripheral *)p error:(NSError *)e {
    (void)c; (void)e; [self dropBle:p];
}

- (void)peripheral:(CBPeripheral *)p didDiscoverServices:(NSError *)e {
    if (e) { [central cancelPeripheralConnection:p]; return; }
    CBUUID *svcU = [CBUUID UUIDWithString:kTeleBleSvcUuid];
    for (CBService *s in p.services) {
        if ([s.UUID isEqual:svcU]) {
            [p discoverCharacteristics:@[ [CBUUID UUIDWithString:kTeleBleTxUuid],
                [CBUUID UUIDWithString:kTeleBleRxUuid], [CBUUID UUIDWithString:kTeleBleTokUuid] ] forService:s];
            return;
        }
    }
    [central cancelPeripheralConnection:p];
}

- (void)peripheral:(CBPeripheral *)p didDiscoverCharacteristicsForService:(CBService *)s error:(NSError *)e {
    int slot = slotInDict(cbPeriphs, p);
    if (e || slot < 0) { [central cancelPeripheralConnection:p]; return; }
    CBCharacteristic *tx = nil, *rx = nil, *tok = nil;
    for (CBCharacteristic *ch in s.characteristics) {
        if ([ch.UUID isEqual:[CBUUID UUIDWithString:kTeleBleTxUuid]]) tx = ch;
        else if ([ch.UUID isEqual:[CBUUID UUIDWithString:kTeleBleRxUuid]]) rx = ch;
        else if ([ch.UUID isEqual:[CBUUID UUIDWithString:kTeleBleTokUuid]]) tok = ch;
    }
    if (!tx) { [central cancelPeripheralConnection:p]; return; }
    cbTx[@(slot)] = tx;
    if (rx) { cbRx[@(slot)] = rx; [p setNotifyValue:YES forCharacteristic:rx]; }
    if (tok) { cbTok[@(slot)] = tok; [p readValueForCharacteristic:tok]; }
    else {
        os_unfair_lock_lock(&lock);
        if (peers[slot].used) {
            peers[slot].ble_connecting = 0; peers[slot].ble_token_ok = 1; peers[slot].stats.ble_connected = 1;
            syncLane(&peers[slot]);
        }
        os_unfair_lock_unlock(&lock);
        [self drainBle:slot];
    }
}

- (void)peripheral:(CBPeripheral *)p didUpdateValueForCharacteristic:(CBCharacteristic *)ch error:(NSError *)e {
    if (e) return;
    int slot = slotInDict(cbPeriphs, p);
    if (slot < 0) return;
    NSData *val = ch.value;
    if (ch == cbTok[@(slot)]) {
        int matched = -1;
        os_unfair_lock_lock(&lock);
        if (val.length == 8) {
            if (peers[slot].used && memcmp(val.bytes, peers[slot].cfg.ble_token, 8) == 0) {
                matched = slot;
            } else {
                for (int j = 0; j < BT_MAX_PEERS; ++j) {
                    if (j != slot && peers[j].used && peers[j].cfg.enable_ble_gatt &&
                        !peers[j].stats.ble_connected && !peers[j].ble_connecting &&
                        memcmp(val.bytes, peers[j].cfg.ble_token, 8) == 0) {
                        peers[slot].ble_connecting = 0;
                        matched = j; break;
                    }
                }
            }
            if (matched >= 0) {
                peers[matched].ble_connecting = 0; peers[matched].ble_token_ok = 1;
                peers[matched].stats.ble_connected = 1; syncLane(&peers[matched]);
            }
        }
        os_unfair_lock_unlock(&lock);
        if (matched >= 0 && matched != slot) {
            cbPeriphs[@(matched)] = cbPeriphs[@(slot)]; [cbPeriphs removeObjectForKey:@(slot)];
            if (cbTx[@(slot)]) { cbTx[@(matched)] = cbTx[@(slot)]; [cbTx removeObjectForKey:@(slot)]; }
            if (cbRx[@(slot)]) { cbRx[@(matched)] = cbRx[@(slot)]; [cbRx removeObjectForKey:@(slot)]; }
            cbTok[@(matched)] = cbTok[@(slot)]; [cbTok removeObjectForKey:@(slot)];
        }
        if (matched >= 0) [self drainBle:matched];
        else { [cbRejected addObject:p.identifier]; [central cancelPeripheralConnection:p]; }
    } else if (ch == cbRx[@(slot)] && val.length == 20) {
        os_unfair_lock_lock(&lock);
        pushRx(self, slot, TELE_BT_LANE_BLE_GATT, (const uint8_t *)val.bytes);
        os_unfair_lock_unlock(&lock);
    }
}

- (void)peripheralIsReadyToSendWriteWithoutResponse:(CBPeripheral *)p {
    int slot = slotInDict(cbPeriphs, p);
    if (slot >= 0) [self drainBle:slot];
}

@end

void tele_mac_bt_init(TeleMacHost *h) {
    TeleMacBt *bt = [TeleMacBt new];
    bt->lock = OS_UNFAIR_LOCK_INIT;
    bt->cbPeriphs = [NSMutableDictionary dictionary]; bt->cbTx = [NSMutableDictionary dictionary];
    bt->cbRx = [NSMutableDictionary dictionary]; bt->cbTok = [NSMutableDictionary dictionary];
    bt->cbRejected = [NSMutableSet set];
    bt->l2Chans = [NSMutableDictionary dictionary]; bt->pairOps = [NSMutableDictionary dictionary];
    arc4random_buf(bt->ble_token, sizeof(bt->ble_token));
    const char *env = getenv("TELE_BT_ALLOW_HEADLESS");
    bt->live = (!h->headless) || (env && env[0] == '1');
    h->bt = bt;
    if (!bt->live) return;

    bt->authorized = CBManager.authorization == CBManagerAuthorizationAllowedAlways ? 1 : 0;
    dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
    bt->cb_queue = dispatch_queue_create("io.telesthetic.bt-ble", attr);
    bt->iobt_queue = dispatch_queue_create("io.telesthetic.bt-iobt", DISPATCH_QUEUE_SERIAL);
    bt->central = [[CBCentralManager alloc] initWithDelegate:bt queue:bt->cb_queue
                                                     options:@{ CBCentralManagerOptionShowPowerAlertKey : @NO }];
    __weak TeleMacBt *wbt = bt;
    bt->timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(bt->timer, dispatch_time(DISPATCH_TIME_NOW, 1000 * NSEC_PER_MSEC),
                              2000 * NSEC_PER_MSEC, 250 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(bt->timer, ^{
        TeleMacBt *s = wbt; if (!s || s->stopped) return;
        BOOL needBle = NO;
        os_unfair_lock_lock(&s->lock);
        for (int i = 0; i < BT_MAX_PEERS; ++i)
            if (s->peers[i].used && s->peers[i].cfg.enable_ble_gatt && !s->peers[i].stats.ble_connected) { needBle = YES; break; }
        os_unfair_lock_unlock(&s->lock);
        for (int i = 0; i < BT_MAX_PEERS; ++i) [s maybeConnectL2cap:i];
        if (needBle && s->cb_queue) dispatch_async(s->cb_queue, ^{ [s refreshScan]; });
    });
    dispatch_resume(bt->timer);
}

void tele_mac_bt_shutdown(TeleMacHost *h) {
    TeleMacBt *bt = h->bt; if (!bt) return;
    os_unfair_lock_lock(&bt->lock); bt->stopped = YES; os_unfair_lock_unlock(&bt->lock);
    if (bt->timer) { dispatch_source_cancel(bt->timer); bt->timer = nil; }
    if (bt->live) {
        if (bt->cb_queue) dispatch_sync(bt->cb_queue, ^{
            if (bt->scanning) { [bt->central stopScan]; bt->scanning = NO; }
            for (CBPeripheral *p in bt->cbPeriphs.allValues) { p.delegate = nil; [bt->central cancelPeripheralConnection:p]; }
            [bt->cbPeriphs removeAllObjects]; [bt->cbTx removeAllObjects];
            [bt->cbRx removeAllObjects]; [bt->cbTok removeAllObjects]; [bt->cbRejected removeAllObjects];
            bt->central.delegate = nil; bt->central = nil;
        });
        tele_mac_main(^{
            for (IOBluetoothDevicePair *op in bt->pairOps.allValues) { op.delegate = nil; [op stop]; }
            [bt->pairOps removeAllObjects];
            for (IOBluetoothL2CAPChannel *ch in bt->l2Chans.allValues) { [ch setDelegate:nil]; [ch closeChannel]; }
            [bt->l2Chans removeAllObjects];
        });
    }
    h->bt = nil;
}

int32_t tele_host_bt_local_info(uint32_t handle, TeleHostBtLocalInfo *out_info) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    if (!out_info) return TELE_HOST_ERR_ARG;
    TeleMacBt *bt = h->bt; *out_info = (TeleHostBtLocalInfo){0};
    if (!bt) return TELE_HOST_OK;
    os_unfair_lock_lock(&bt->lock);
    memcpy(out_info->bt_addr, bt->local_addr, 6);
    memcpy(out_info->ble_token, bt->ble_token, 8);
    out_info->caps = bt->live ? (TELE_BT_CAP_L2CAP_CLIENT | TELE_BT_CAP_BLE_CENTRAL | TELE_BT_CAP_SSP_PAIR) : 0;
    if (bt->live && !bt->authorized && CBManager.authorization == CBManagerAuthorizationAllowedAlways)
        bt->authorized = 1;
    out_info->powered = bt->powered; out_info->authorized = bt->authorized;
    os_unfair_lock_unlock(&bt->lock);
    return TELE_HOST_OK;
}

int32_t tele_host_bt_set_peer(uint32_t handle, const uint8_t *peer_id, size_t len, const TeleHostBtPeerConfig *cfg) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    if (!peer_id || len != 32 || !cfg) return TELE_HOST_ERR_ARG;
    TeleMacBt *bt = h->bt; if (!bt) return TELE_HOST_ERR_UNSUP;
    os_unfair_lock_lock(&bt->lock);
    int slot = findPeer(bt, peer_id);
    if (slot < 0) for (int i = 0; i < BT_MAX_PEERS; ++i) if (!bt->peers[i].used) { slot = i; break; }
    if (slot < 0) { os_unfair_lock_unlock(&bt->lock); return TELE_HOST_ERR_BUSY; }
    TeleMacBtPeer *p = &bt->peers[slot];
    if (!p->used) {
        memset(p, 0, sizeof(*p)); p->used = 1; memcpy(p->peer_id, peer_id, 32);
        p->peer_lo = u32Le(peer_id); p->peer_hi = u32Le(peer_id + 4); p->stats.rssi_dbm = -127;
    }
    BOOL tokChanged = memcmp(p->cfg.ble_token, cfg->ble_token, 8) != 0;
    p->cfg = *cfg; p->l2cap_next_try_us = 0; p->l2cap_backoff_us = 0;
    os_unfair_lock_unlock(&bt->lock);
    if (bt->live) {
        if (bt->cb_queue) dispatch_async(bt->cb_queue, ^{
            [bt->cbRejected removeAllObjects];
            if (tokChanged && bt->cbPeriphs[@(slot)]) [bt->central cancelPeripheralConnection:bt->cbPeriphs[@(slot)]];
            [bt refreshScan];
        });
        dispatch_async(dispatch_get_main_queue(), ^{ [bt maybeConnectL2cap:slot]; });
    }
    return TELE_HOST_OK;
}

int32_t tele_host_bt_request_pair(uint32_t handle, const uint8_t *peer_id, size_t len,
                                  const uint8_t *bt_addr, size_t alen, uint32_t timeout_sec) {
    (void)timeout_sec;
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    if (!peer_id || len != 32 || !bt_addr || alen != 6 || zeroAddr(bt_addr)) return TELE_HOST_ERR_ARG;
    TeleMacBt *bt = h->bt; if (!bt) return TELE_HOST_ERR_UNSUP;
    os_unfair_lock_lock(&bt->lock);
    int slot = findPeer(bt, peer_id);
    if (slot >= 0) memcpy(bt->peers[slot].cfg.bt_addr, bt_addr, 6);
    os_unfair_lock_unlock(&bt->lock);
    if (slot < 0) return TELE_HOST_ERR_ARG;
    if (bt->live) {
        NSData *ad = [NSData dataWithBytes:bt_addr length:6];
        dispatch_async(dispatch_get_main_queue(), ^{ [bt startPair:slot addr:ad]; });
    }
    return TELE_HOST_OK;
}

int32_t tele_host_bt_send_frame(uint32_t handle, const uint8_t *peer_id, size_t len, const uint8_t *frame, size_t flen) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    if (!peer_id || len != 32 || !frame || flen != 20) return TELE_HOST_ERR_ARG;
    TeleMacBt *bt = h->bt; if (!bt) return TELE_BT_LANE_NONE;
    uint8_t lane = TELE_BT_LANE_NONE; BOOL sched = NO;
    os_unfair_lock_lock(&bt->lock);
    int slot = findPeer(bt, peer_id);
    if (slot >= 0) {
        TeleMacBtPeer *p = &bt->peers[slot];
        lane = p->stats.l2cap_connected ? TELE_BT_LANE_L2CAP : p->stats.ble_connected ? TELE_BT_LANE_BLE_GATT : TELE_BT_LANE_NONE;
        if (lane != TELE_BT_LANE_NONE) {
            pushTx(p, frame);
            if (p->tx_scheduled_lane != lane) { p->tx_scheduled_lane = lane; sched = YES; }
        }
    }
    os_unfair_lock_unlock(&bt->lock);
    if (sched && bt->live) {
        if (lane == TELE_BT_LANE_L2CAP) dispatch_async(dispatch_get_main_queue(), ^{ [bt drainL2cap:slot]; });
        else if (bt->cb_queue) dispatch_async(bt->cb_queue, ^{ [bt drainBle:slot]; });
    }
    return (int32_t)lane;
}

int32_t tele_host_bt_poll_frame(uint32_t handle, TeleHostBtFrame *out, size_t max_frames) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    if (!out && max_frames) return TELE_HOST_ERR_ARG;
    TeleMacBt *bt = h->bt; if (!bt || !max_frames) return 0;
    if (bt->live && h->headless) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0, true);
    os_unfair_lock_lock(&bt->lock);
    size_t n = max_frames < bt->rx_count ? max_frames : bt->rx_count;
    for (size_t i = 0; i < n; ++i) out[i] = bt->rx_ring[(bt->rx_head + i) % BT_RX_CAP];
    bt->rx_head = (bt->rx_head + (unsigned)n) % BT_RX_CAP;
    bt->rx_count -= (unsigned)n;
    os_unfair_lock_unlock(&bt->lock);
    return (int32_t)n;
}

int32_t tele_host_bt_peer_stats(uint32_t handle, const uint8_t *peer_id, size_t len, TeleHostBtPeerStats *out) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    if (!peer_id || len != 32 || !out) return TELE_HOST_ERR_ARG;
    *out = (TeleHostBtPeerStats){.rssi_dbm = -127};
    TeleMacBt *bt = h->bt; if (!bt) return TELE_HOST_OK;
    os_unfair_lock_lock(&bt->lock);
    int slot = findPeer(bt, peer_id);
    if (slot >= 0) *out = bt->peers[slot].stats;
    os_unfair_lock_unlock(&bt->lock);
    return TELE_HOST_OK;
}

int32_t tele_host_bt_disconnect_peer(uint32_t handle, const uint8_t *peer_id, size_t len) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    if (!peer_id || len != 32) return TELE_HOST_ERR_ARG;
    TeleMacBt *bt = h->bt; if (!bt) return TELE_HOST_OK;
    os_unfair_lock_lock(&bt->lock);
    int slot = findPeer(bt, peer_id);
    if (slot >= 0) memset(&bt->peers[slot], 0, sizeof(bt->peers[slot]));
    os_unfair_lock_unlock(&bt->lock);
    if (slot >= 0 && bt->live) {
        if (bt->cb_queue) dispatch_async(bt->cb_queue, ^{
            if (bt->cbPeriphs[@(slot)]) { [bt->central cancelPeripheralConnection:bt->cbPeriphs[@(slot)]]; [bt->cbPeriphs removeObjectForKey:@(slot)]; }
            [bt->cbTx removeObjectForKey:@(slot)]; [bt->cbRx removeObjectForKey:@(slot)]; [bt->cbTok removeObjectForKey:@(slot)];
            [bt refreshScan];
        });
        dispatch_async(dispatch_get_main_queue(), ^{
            if (bt->l2Chans[@(slot)]) { [bt->l2Chans[@(slot)] setDelegate:nil]; [bt->l2Chans[@(slot)] closeChannel]; [bt->l2Chans removeObjectForKey:@(slot)]; }
            if (bt->pairOps[@(slot)]) { bt->pairOps[@(slot)].delegate = nil; [bt->pairOps[@(slot)] stop]; [bt->pairOps removeObjectForKey:@(slot)]; }
        });
    }
    return TELE_HOST_OK;
}
