/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef NINEBOT_TFT_QEMU_H
#define NINEBOT_TFT_QEMU_H

#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>

#define TFT_LCD_WIDTH 854
#define TFT_LCD_HEIGHT 480
#define TFT_LCD_BYTES (TFT_LCD_WIDTH * TFT_LCD_HEIGHT * 4)

enum {
    TFT_VM_IDLE,
    TFT_VM_STARTING,
    TFT_VM_RUNNING,
    TFT_VM_FAILED,
};

// Only this result permits retrying with TCI. No worker has started.
#define TFT_JIT_UNAVAILABLE (-2)

// Each framework exports one table. Keep all operations for a boot, including
// pending frame reads and shutdown, on the same QEMU instance.
typedef struct {
    // Both images include their length header and are copied before returning.
    int (*_Nonnull start)(const uint8_t *_Nullable xip, size_t xip_size,
                          const uint8_t *_Nullable data, size_t data_size, bool play_intro);
    void (*_Nonnull stop)(void);
    int (*_Nonnull state)(void);
    bool (*_Nonnull set)(uint32_t key, uint32_t value);
    bool (*_Nonnull text)(uint32_t key, const char *_Nullable text);
    // Queue a complete press/release pair. Cancellation also releases a held key.
    bool (*_Nonnull press)(uint32_t key, uint32_t value);
    void (*_Nonnull cancel_presses)(void);
    // Pass the last delivered sequence to avoid repeat BGRA copies.
    uint64_t (*_Nonnull frame)(uint64_t sequence, uint8_t *_Nullable pixels, size_t size,
                               int *_Nullable width, int *_Nullable height);
} TFTBackend;

extern const TFTBackend tft_vm_tci;
extern const TFTBackend tft_vm_jit;

#endif
