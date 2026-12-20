/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef NINEBOT_TFT_BOARD_H
#define NINEBOT_TFT_BOARD_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/* Called on the QEMU main loop with the virtual CPUs stopped. */
bool tft_board_boot(const uint8_t *xip, size_t xip_size, const uint8_t *data, size_t data_size, bool play_intro);
void tft_board_clear(void);
/* Called by the LCDC on the vCPU thread for a complete 480 x 854 BGR888 scanout. */
void tft_display_update(const uint8_t *scanout);

#endif
