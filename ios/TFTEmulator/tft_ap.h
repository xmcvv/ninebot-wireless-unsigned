/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef NINEBOT_TFT_AP_H
#define NINEBOT_TFT_AP_H

#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>

typedef struct TFTAP TFTAP;
typedef void (*TFTAPDoorbell)(void *opaque);

typedef struct {
    uint32_t key, value;
    char text[64];
    size_t size;
} TFTInput;

/* Called only when a descriptor is available on the virtual AP bus. */
bool tft_input_next(TFTInput *input);

TFTAP *tft_ap_new(uint8_t *psram, size_t size, TFTAPDoorbell ring, void *opaque, bool play_intro);
void tft_ap_free(TFTAP *ap);
void tft_ap_poll(TFTAP *ap);

#endif
