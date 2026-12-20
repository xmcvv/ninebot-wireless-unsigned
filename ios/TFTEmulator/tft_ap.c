/* SPDX-License-Identifier: GPL-2.0-or-later */
/* In-process counterpart of the dashboard's RPMsg transport. The guest
 * gets a small set of local services, with no access to host files or BLE. */
#include "tft_ap.h"
#include <stdlib.h>
#include <string.h>
#include <time.h>

enum {
    PSRAM = 0x38000000, SHARED = 0x7e2400, SHARED_SIZE = 0x6400,
    NUM = 8, BUFFER = 0x600, HEADER = 16, NS = 0x35, FIRST_ENDPOINT = 0x400,
    AVAIL = 16 * NUM, USED = (AVAIL + 6 + 2 * NUM + 7) & ~7,
    RING_SIZE = (USED + 6 + 8 * NUM + 7) & ~7,
    RX = 0xd0, TX = RX + RING_SIZE, POOL = TX + RING_SIZE,
};
_Static_assert(POOL + 2 * NUM * BUFFER <= SHARED_SIZE, "RPMsg buffer layout");

typedef enum { OTHER, BUS, RTC, FS } Service;
typedef struct { uint32_t key, value; } Property;
static const Property defaults[] = {
    {0x58288860, 1}, /* wifidrv_init_ok selects the dedicated LCD memory bank. */
    {0xf6a5c3ac, 1}, {0x17b28d98, 1}, {0xb99b3395, 1}, /* power, parked, ready */
    {0xced8cd19, 4}, {0xb6d29684, 0x3f00},             /* gear */
    {0xb3e2e070, 78}, {0xa4f6d064, 78}, {0xac440ac5, 1330},
    {0xddaa7a89, 1287000}, {0x7ff07632, 1}, {0xcf64f87e, 3000},
    {0x1b019a97, 1000}, {0x42416f9f, 1}, {0x5ef58eda, 255},
    {0x822f979a, 95}, {0xe52f9bca, 2}, {0xed2ecc64, 2},
    {0x18cc0d78, 150}, {0x36ff0b70, 150}, {0xd623336f, 135},
    {0x424a48ed, 125}, {0x32c47670, 607}, {0x244b1a47, 2},
};

struct TFTAP {
    uint8_t *mem;
    TFTAPDoorbell ring;
    void *opaque;
    uint16_t received, reclaimed;
    uint8_t free_tx;
    Service services[32];
    unsigned endpoints;
    Property properties[128];
    TFTInput strings[4];
    size_t count;
    uint32_t bus, remote_bus;
    time_t next_clock;
    uint32_t display_time;
    unsigned unacknowledged;
};

/* The guest, arm64 and x86_64 are little endian. Do not dereference
 * unaligned guest pointers or accept guest-supplied host offsets. */
static uint16_t read16(const uint8_t *p) { uint16_t v; memcpy(&v, p, 2); return v; }
static uint32_t read32(const uint8_t *p) { uint32_t v; memcpy(&v, p, 4); return v; }
static void put16(uint8_t *p, uint16_t v) { memcpy(p, &v, 2); }
static void put32(uint8_t *p, uint32_t v) { memcpy(p, &v, 4); }

static void offer(TFTAP *ap, unsigned ring, unsigned index, size_t size)
{
    uint8_t *base = ap->mem + ring;
    uint8_t *desc = base + 16 * index;
    unsigned buffer = index + (ring == TX ? NUM : 0);
    put32(desc, PSRAM + SHARED + POOL + buffer * BUFFER);
    put32(desc + 4, 0);
    put32(desc + 8, size);
    put32(desc + 12, 0);
    uint16_t available = read16(base + AVAIL + 2);
    put16(base + AVAIL + 4 + 2 * (available % NUM), index);
    put16(base + AVAIL + 2, available + 1);
}

TFTAP *tft_ap_new(uint8_t *psram, size_t size, TFTAPDoorbell ring, void *opaque, bool play_intro)
{
    if (!psram || size < SHARED + SHARED_SIZE || !ring) return NULL;
    TFTAP *ap = calloc(1, sizeof(*ap));
    if (!ap) return NULL;
    ap->ring = ring;
    ap->opaque = opaque;
    ap->free_tx = 0xff;
    ap->display_time = UINT32_MAX; /* Follow the host clock until the user pins a time. */
    memcpy(ap->properties, defaults, sizeof(defaults));
    ap->count = sizeof(defaults) / sizeof(defaults[0]);
    /* 0 plays the intro. 2 is the firmware's completed state, which also
     * enables the theme's framebuffer handoff. No image patch is needed. */
    ap->properties[ap->count++] = (Property){0x98e7f0f4, play_intro ? 0 : 2};
    uint8_t *table = ap->mem = psram + SHARED;
    memset(table, 0, SHARED_SIZE);
    put32(table, 1);
    put32(table + 4, 1);
    put32(table + 0x10, 0x48);
    put32(table + 0x48, 3); /* RSC_VDEV */
    put32(table + 0x4c, 7); /* VIRTIO_ID_RPMSG */
    put32(table + 0x50, UINT32_MAX);
    put32(table + 0x54, 7);
    put32(table + 0x58, 7);
    put32(table + 0x5c, 0x40);
    table[0x61] = 2;
    for (unsigned i = 0; i < 2; ++i) {
        uint8_t *vr = table + 0x64 + i * 20;
        put32(vr, PSRAM + SHARED + (i ? TX : RX));
        put32(vr + 4, 8);
        put32(vr + 8, NUM);
        put32(vr + 12, UINT32_MAX);
        put32(table + 0x8c + i * 4, BUFFER);
    }
    for (unsigned i = 0; i < NUM; ++i) offer(ap, RX, i, BUFFER);
    table[0x60] = 7; /* DRIVER_OK must be published last. */
    return ap;
}

void tft_ap_free(TFTAP *ap) { free(ap); }

static void reply(TFTAP *ap, uint32_t src, uint32_t dst, const uint8_t *payload, size_t size)
{
    if (!ap->free_tx || size > BUFFER - HEADER) return;
    unsigned index = __builtin_ctz(ap->free_tx);
    ap->free_tx &= ~(1u << index);
    uint8_t *out = ap->mem + POOL + (NUM + index) * BUFFER;
    put32(out, src);
    put32(out + 4, dst);
    put32(out + 8, 0);
    put16(out + 12, size);
    put16(out + 14, 0);
    memcpy(out + HEADER, payload, size);
    offer(ap, TX, index, size + HEADER);
}

static void bind_service(TFTAP *ap, const uint8_t *payload)
{
    if (read32(payload + 36) != 0 || ap->endpoints >= sizeof(ap->services) / sizeof(Service)) return;
    uint32_t local = FIRST_ENDPOINT + ap->endpoints;
    Service service = OTHER;
    if (!memcmp(payload, "rpmsg-nbbus", 11)) {
        service = BUS;
        ap->bus = local;
        ap->remote_bus = read32(payload + 32);
    } else if (!memcmp(payload, "rpmsg-rtc", 9)) {
        service = RTC;
    } else if (!memcmp(payload, "rpmsgfs-", 8)) {
        service = FS;
    }
    ap->services[ap->endpoints++] = service;
    uint8_t ack[40];
    memcpy(ack, payload, 32);
    put32(ack + 32, local);
    put32(ack + 36, 2); /* NS_CREATE_ACK */
    reply(ap, local, NS, ack, sizeof(ack));
}

static uint32_t clock_property(const TFTAP *ap, uint32_t key)
{
    if (key == 0x179e08bc && ap->display_time != UINT32_MAX) return ap->display_time;
    time_t now = time(NULL);
    struct tm local;
    localtime_r(&now, &local);
    if (key == 0x179e08bc) return local.tm_hour << 16 | local.tm_min << 8 | local.tm_sec;
    return (local.tm_year % 100) << 16 | (local.tm_mon + 1) << 8 | local.tm_mday;
}

static void set_property(TFTAP *ap, uint32_t key, uint32_t value)
{
    size_t i = 0;
    while (i < ap->count && ap->properties[i].key != key) ++i;
    if (i < sizeof(ap->properties) / sizeof(Property)) {
        ap->properties[i] = (Property){key, value};
        if (i == ap->count) ++ap->count;
    }
}

static void property(TFTAP *ap, uint8_t *p, size_t n)
{
    uint32_t command = read32(p), key = read32(p + 16);
    if (command == 1) {
        set_property(ap, key, read32(p + 20));
    } else if (command == 2) {
        size_t i = 0;
        while (i < ap->count && ap->properties[i].key != key) ++i;
        uint32_t value = i < ap->count ? ap->properties[i].value : 0;
        if (key == 0x179e08bc || key == 0x2f9f217b) value = clock_property(ap, key);
        put32(p + 20, value);
    } else if (command == 4) {
        const char *value = key == 0xe33e9390 ? "SIM00000000001" : key == 0x48d15b04 ? "2.5.15" : "";
        for (unsigned i = 0; i < 4; ++i) {
            if (ap->strings[i].key == key) value = ap->strings[i].text;
        }
        memset(p + 24, 0, n - 24);
        size_t length = strlen(value);
        memcpy(p + 24, value, length < n - 24 ? length : n - 24);
    }
}

static void push_input(TFTAP *ap, const TFTInput *item)
{
    uint8_t message[24 + sizeof(item->text)] = {0};
    put32(message + 16, item->key);
    if (item->size) {
        for (unsigned i = 0; i < 4; ++i) {
            if (!ap->strings[i].key || ap->strings[i].key == item->key) {
                ap->strings[i] = *item;
                break;
            }
        }
        put32(message, 7);
        put32(message + 20, item->size);
        memcpy(message + 24, item->text, item->size);
    } else {
        uint32_t value = item->value;
        if (item->key == 0x179e08bc) {
            ap->display_time = value;
            value = clock_property(ap, item->key);
        }
        set_property(ap, item->key, value);
        put32(message, 5);
        put32(message + 20, value);
    }
    reply(ap, ap->bus, ap->remote_bus, message, item->size ? 24 + item->size : 28);
}

static bool directory_exists(const uint8_t *path, size_t size)
{
    static const char *dirs[] = {"/res", "/res/fonts", "/data", "/proc/net"};
    size_t length = strnlen((const char *)path, size);
    if (length && path[length - 1] == '/') --length;
    for (size_t i = 0; i < sizeof(dirs) / sizeof(dirs[0]); ++i) {
        if (length == strlen(dirs[i]) && !memcmp(path, dirs[i], length)) return true;
    }
    return false;
}

static void dispatch_message(TFTAP *ap, const uint8_t *packet, uint32_t size)
{
    if (size < HEADER || size > BUFFER) return;
    size_t n = read16(packet + 12);
    uint32_t src = read32(packet), dst = read32(packet + 4);
    if (n > size - HEADER) return;
    const uint8_t *payload = packet + HEADER;
    if (dst == NS) {
        if (n >= 40) bind_service(ap, payload);
        return;
    }
    if (dst - FIRST_ENDPOINT >= ap->endpoints || n < 16) return;
    uint32_t cmd = read32(payload);
    uint8_t p[BUFFER - HEADER] = {0};
    memcpy(p, payload, 16);
    put32(p + 4, 0);
    switch (ap->services[dst - FIRST_ENDPOINT]) {
    case BUS:
        if (cmd < 1 || cmd > 4 || n < 24) return;
        memcpy(p + 16, payload + 16, n - 16);
        property(ap, p, n);
        break;
    case RTC:
        n = cmd == 1 ? 32 : 16;
        if (cmd == 1) {
            time_t now = time(NULL);
            struct tm local;
            localtime_r(&now, &local);
            int64_t seconds = now + local.tm_gmtoff;
            memcpy(p + 16, &seconds, 8);
        }
        break;
    case FS:
        /* Empty, read-only volume. Never resolve a path on the phone. */
        if (cmd == 20 && n > 112 && directory_exists(payload + 112, n - 112)) {
            n = 112;
            put16(p + 20, 040555);
            put32(p + 24, 1);
            put16(p + 96, 512);
        } else if (cmd == 15) {
            n = 80;
            put32(p + 16, 0x58465342);
            put32(p + 20, 4096);
            put32(p + 24, 1 << 18);
        } else {
            n = 16;
            put32(p + 4, -2); /* ENOENT */
        }
        break;
    default:
        return;
    }
    reply(ap, dst, src, p, n);
}

void tft_ap_poll(TFTAP *ap)
{
    if (!ap) return;
    uint8_t *tx = ap->mem + TX + USED, *rx = ap->mem + RX + USED;
    for (unsigned i = 0; i < NUM && ap->reclaimed != read16(tx + 2); ++i) {
        unsigned id = read32(tx + 4 + 8 * (ap->reclaimed++ % NUM));
        if (id < NUM) ap->free_tx |= 1u << id;
    }
    /* Apply backpressure before consuming the next request. At most one
     * response is produced per RX descriptor, so replies cannot be lost. */
    bool notify = false;
    for (unsigned i = 0; i < NUM && ap->free_tx && ap->received != read16(rx + 2); ++i) {
        uint8_t *entry = rx + 4 + 8 * (ap->received++ % NUM);
        unsigned id = read32(entry);
        if (id >= NUM) continue;
        dispatch_message(ap, ap->mem + POOL + id * BUFFER, read32(entry + 4));
        offer(ap, RX, id, BUFFER);
        notify = true;
    }
    /* Process guest requests first. Keep two descriptors free for replies. */
    TFTInput item;
    while (ap->bus && __builtin_popcount(ap->free_tx) > 2 && tft_input_next(&item)) {
        push_input(ap, &item);
        notify = true;
    }
    if (ap->bus && __builtin_popcount(ap->free_tx) >= 4 && time(NULL) >= ap->next_clock) {
        static const uint32_t keys[] = {0x179e08bc, 0x2f9f217b};
        for (unsigned i = 0; i < 2; ++i) {
            uint8_t message[28] = {5};
            put32(message + 16, keys[i]);
            put32(message + 20, clock_property(ap, keys[i]));
            reply(ap, ap->bus, ap->remote_bus, message, sizeof(message));
        }
        ap->next_clock = time(NULL) + 5;
        notify = true;
    }
    if (notify || (read16(ap->mem + TX + AVAIL + 2) != read16(tx + 2) && ++ap->unacknowledged >= 17)) {
        ap->unacknowledged = 0;
        ap->ring(ap->opaque);
    }
}
