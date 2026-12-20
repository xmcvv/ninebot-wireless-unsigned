/* SPDX-License-Identifier: GPL-2.0-or-later */
#include "qemu/osdep.h"
#include "qemu/bswap.h"
#include "qemu/main-loop.h"
#include "qemu/rcu.h"
#include "qemu/timer.h"
#include "system/system.h"
#include "system/runstate.h"
#include "exec/tb-flush.h"
#include "hw/arm/tft_board.h"
#include "hw/arm/tft_ap.h"
#include "hw/arm/tft_qemu.h"
#include <TargetConditionals.h>

#define TFT_TB_MIB 16
#ifdef CONFIG_TCG_INTERPRETER
#define TFT_SPLIT_WX "off"
#else
#define TFT_SPLIT_WX "on"
extern bool tft_jit_reserve(size_t size);

static bool jit_allowed(void)
{
#if TARGET_OS_IOS && !TARGET_OS_SIMULATOR
    /* A development signature alone is not evidence that this process may
     * execute translated code. Check the process' dynamic-debugging status. */
    extern int csops(pid_t, unsigned int, void *, size_t) __attribute__((weak_import));
    enum { CS_OPS_STATUS = 0, CS_DEBUGGED = 0x10000000 };
    uint32_t flags = 0;
    return csops && csops(getpid(), CS_OPS_STATUS, &flags, sizeof(flags)) == 0 &&
           (flags & CS_DEBUGGED);
#else
    return true;
#endif
}
#endif

typedef struct {
    uint8_t *xip, *data;
    size_t xip_size, data_size;
    bool play_intro;
} BootImages;

/* QEMU's module registry and CPU threads are process-wide. Keep one paused
 * machine between sessions. Only the main loop performs transitions. */
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static BootImages pending;
static QEMUBH *control;
static bool started, terminated;
static int state;
static uint64_t generation, active_generation;
static uint8_t screens[3][TFT_LCD_WIDTH * TFT_LCD_HEIGHT * 3];
static int front, reading = -1;
static uint64_t sequence;
static int64_t last_flip;

static struct {
    TFTInput updates[64], buttons[12];
    unsigned count, head, presses;
    bool held;
    int64_t deadline, earliest_release;
    uint64_t release_frame;
} input;

static bool enqueue(TFTInput item)
{
    pthread_mutex_lock(&lock);
    bool accepted = state == TFT_VM_RUNNING;
    if (accepted) {
        unsigned i = 0;
        while (i < input.count && input.updates[i].key != item.key) ++i;
        accepted = i < ARRAY_SIZE(input.updates);
        if (accepted) {
            input.updates[i] = item;
            if (i == input.count) ++input.count;
        }
    }
    pthread_mutex_unlock(&lock);
    return accepted;
}

static bool tft_vm_set(uint32_t key, uint32_t value)
{
    return key && enqueue((TFTInput){.key = key, .value = value});
}

static bool tft_vm_text(uint32_t key, const char *text)
{
    TFTInput item = {.key = key};
    switch (key) {
    case 0xab8a0cc5: item.size = 20; break; /* incoming number */
    case 0x3c215092: case 0xadd55c3b: case 0x6dff5871: item.size = 64; break;
    default: return false;
    }
    if (!text) return false;
    size_t length = strnlen(text, item.size);
    if (length == item.size) return false;
    memcpy(item.text, text, length);
    return enqueue(item);
}

static bool tft_vm_press(uint32_t key, uint32_t value)
{
    unsigned limit = key == 0x2b66a67a ? 5 : key == 0x16875240 ? 2 :
                     (key == 0x4460951b || key == 0xa4090366) ? 1 : 0;
    if (!value || value > limit) return false;
    pthread_mutex_lock(&lock);
    bool accepted = state == TFT_VM_RUNNING && input.presses < ARRAY_SIZE(input.buttons);
    if (accepted) {
        unsigned i = (input.head + input.presses++) % ARRAY_SIZE(input.buttons);
        input.buttons[i] = (TFTInput){.key = key, .value = value};
    }
    pthread_mutex_unlock(&lock);
    return accepted;
}

static void tft_vm_cancel_presses(void)
{
    pthread_mutex_lock(&lock);
    input.presses = input.held ? 1 : 0;
    input.deadline = 0;
    pthread_mutex_unlock(&lock);
}

bool tft_input_next(TFTInput *item)
{
    bool ready = false;
    pthread_mutex_lock(&lock);
    if (active_generation == generation && state == TFT_VM_RUNNING) {
        int64_t now = qemu_clock_get_ms(QEMU_CLOCK_REALTIME);
        bool redrawn = input.held && now >= input.earliest_release && sequence >= input.release_frame;
        if (input.presses && (now >= input.deadline || redrawn)) {
            *item = input.buttons[input.head];
            if (input.held) {
                item->value = 0;
                input.head = (input.head + 1) % ARRAY_SIZE(input.buttons);
                --input.presses;
                input.deadline = now + 250;
            } else {
                /* A pending animation may already be drawing the next frame.
                 * Allow an extra flip in that case. Keys without visible feedback
                 * still release after a bounded interval. */
                input.release_frame = sequence + (now - last_flip < 500 ? 2 : 1);
                input.earliest_release = now + 180;
                input.deadline = now + 850;
            }
            input.held = !input.held;
            ready = true;
        } else if (input.count) {
            *item = input.updates[0];
            memmove(input.updates, input.updates + 1, --input.count * sizeof(*item));
            ready = true;
        }
    }
    pthread_mutex_unlock(&lock);
    return ready;
}

static void free_images(BootImages *images)
{
    free(images->xip);
    free(images->data);
    *images = (BootImages){0};
}

static void transition(void *opaque)
{
    static bool loaded;
    pthread_mutex_lock(&lock);
    BootImages images = pending;
    pending = (BootImages){0};
    uint64_t request = generation;
    pthread_mutex_unlock(&lock);

    if (loaded) {
        vm_stop(RUN_STATE_PAUSED);
        tb_flush__exclusive_or_serial();
        tft_board_clear();
        qemu_system_reset(SHUTDOWN_CAUSE_HOST_QMP_SYSTEM_RESET);
        loaded = false;
    }
    if (!images.xip) return;
    loaded = tft_board_boot(images.xip, images.xip_size, images.data, images.data_size, images.play_intro);
    free_images(&images);
    pthread_mutex_lock(&lock);
    bool launch = request == generation && loaded;
    if (request == generation && !loaded) state = TFT_VM_FAILED;
    active_generation = request;
    pthread_mutex_unlock(&lock);
    if (launch) vm_start();
}

static void *run_machine(void *opaque)
{
    const char *options[] = {
        "NinebotTFTQEMU", "-M", "bes2600", "-accel",
        "tcg,thread=single,tb-size=" stringify(TFT_TB_MIB) ",split-wx=" TFT_SPLIT_WX,
        "-display", "none", "-serial", "null", "-monitor", "none", "-nodefaults",
        "-no-user-config", "-no-shutdown", "-S", NULL
    };
    char *args[ARRAY_SIZE(options)] = {0};
    for (size_t i = 0; options[i]; ++i) args[i] = g_strdup(options[i]);
    pthread_setname_np("TFT QEMU");
    rcu_register_thread();
    qemu_init(ARRAY_SIZE(args) - 1, args);
    pthread_mutex_lock(&lock);
    control = qemu_bh_new(transition, NULL);
    if (pending.xip) qemu_bh_schedule(control);
    pthread_mutex_unlock(&lock);
    qemu_main_loop();
    /* Never use the command-line exit path in the host application. */
    pthread_mutex_lock(&lock);
    control = NULL;
    terminated = true;
    state = TFT_VM_FAILED;
    free_images(&pending);
    pthread_mutex_unlock(&lock);
    rcu_unregister_thread();
    return NULL;
}

static int tft_vm_start(const uint8_t *xip, size_t xip_size, const uint8_t *data, size_t data_size, bool play_intro)
{
    if (!xip || !data || xip_size < 0x145e8 || xip_size > (8 << 20) + 4 ||
        data_size < 8 || data_size > (0x7e2400 + 4) ||
        ldl_be_p(xip) != xip_size - 4 || ldl_be_p(data) != data_size - 4 ||
        ldl_le_p(xip + 4) != 0xe59ff018 || ldl_le_p(xip + 36) != 0x341145e0) return -1;
#ifndef CONFIG_TCG_INTERPRETER
    pthread_mutex_lock(&lock);
    bool ready = jit_allowed() && (started || tft_jit_reserve(TFT_TB_MIB * 1024 * 1024));
    pthread_mutex_unlock(&lock);
    if (!ready) return TFT_JIT_UNAVAILABLE;
#endif
    BootImages images = {malloc(xip_size - 4), malloc(data_size - 4), xip_size - 4, data_size - 4, play_intro};
    if (!images.xip || !images.data) {
        free_images(&images);
        return -1;
    }
    memcpy(images.xip, xip + 4, images.xip_size);
    memcpy(images.data, data + 4, images.data_size);
    pthread_mutex_lock(&lock);
    free_images(&pending);
    pending = images;
    memset(&input, 0, sizeof(input));
    ++generation;
    state = TFT_VM_STARTING;
    if (!started) {
        pthread_t worker;
        if (pthread_create(&worker, NULL, run_machine, NULL) == 0) {
            pthread_detach(worker);
            started = true;
        }
    }
    if (!started || terminated) {
        free_images(&pending);
        state = TFT_VM_FAILED;
    } else if (control) {
        qemu_bh_schedule(control);
    }
    int result = state == TFT_VM_FAILED ? -1 : 0;
    pthread_mutex_unlock(&lock);
    return result;
}

static void tft_vm_stop(void)
{
    pthread_mutex_lock(&lock);
    ++generation;
    free_images(&pending);
    memset(&input, 0, sizeof(input));
    state = TFT_VM_IDLE;
    if (control) qemu_bh_schedule(control);
    pthread_mutex_unlock(&lock);
}

static int tft_vm_state(void)
{
    pthread_mutex_lock(&lock);
    int result = state;
    pthread_mutex_unlock(&lock);
    return result;
}

void tft_display_update(const uint8_t *scanout)
{
    /* Single LCD writer. Keep the frame being read immutable, even if the
     * consumer misses several page flips. Never rotate on the vCPU thread. */
    pthread_mutex_lock(&lock);
    bool first = state == TFT_VM_STARTING;
    int back = (front + 1) % 3;
    if (back == reading) back = (back + 1) % 3;
    pthread_mutex_unlock(&lock);
    if (first) {
        if (!scanout[0] && !memcmp(scanout, scanout + 1, sizeof(screens[0]) - 1)) return;
    } else if (!memcmp(screens[front], scanout, sizeof(screens[0]))) {
        return;
    }
    memcpy(screens[back], scanout, sizeof(screens[0]));
    pthread_mutex_lock(&lock);
    if (active_generation == generation && (state == TFT_VM_RUNNING || state == TFT_VM_STARTING)) {
        front = back;
        ++sequence;
        last_flip = qemu_clock_get_ms(QEMU_CLOCK_REALTIME);
        state = TFT_VM_RUNNING;
    }
    pthread_mutex_unlock(&lock);
}

static uint64_t tft_vm_frame(uint64_t last, uint8_t *pixels, size_t size, int *width, int *height)
{
    if (!pixels || !width || !height) return 0;
    uint64_t result = 0;
    pthread_mutex_lock(&lock);
    uint64_t request = generation;
    if (state == TFT_VM_RUNNING && last != sequence && TFT_LCD_BYTES <= size && reading < 0) {
        reading = front;
        result = sequence;
    }
    pthread_mutex_unlock(&lock);
    if (!result) return 0;
    /* Rotate in tiles to keep the output rows in cache. */
    const uint8_t *source = screens[reading];
    for (int row = 0; row < TFT_LCD_HEIGHT; row += 32) {
        for (int x = TFT_LCD_WIDTH - 1; x >= 0; --x) {
            const uint8_t *p = source + 3 * ((TFT_LCD_WIDTH - 1 - x) * TFT_LCD_HEIGHT + row);
            for (int y = row; y < MIN(row + 32, TFT_LCD_HEIGHT); ++y, p += 3) {
                uint32_t color = 0xff000000u | p[0] | (p[1] << 8) | (p[2] << 16);
                memcpy(pixels + 4 * (y * TFT_LCD_WIDTH + x), &color, 4);
            }
        }
    }
    pthread_mutex_lock(&lock);
    reading = -1;
    if (state != TFT_VM_RUNNING || generation != request) result = 0;
    pthread_mutex_unlock(&lock);
    *width = TFT_LCD_WIDTH;
    *height = TFT_LCD_HEIGHT;
    return result;
}

#ifdef CONFIG_TCG_INTERPRETER
const TFTBackend tft_vm_tci = {
#else
const TFTBackend tft_vm_jit = {
#endif
    .start = tft_vm_start, .stop = tft_vm_stop, .state = tft_vm_state,
    .set = tft_vm_set, .text = tft_vm_text, .press = tft_vm_press,
    .cancel_presses = tft_vm_cancel_presses, .frame = tft_vm_frame,
};
