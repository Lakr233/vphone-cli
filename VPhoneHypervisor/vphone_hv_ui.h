#pragma once

#include "vphone_hv.h"
#include <stdbool.h>
#include <stdint.h>

/* Logical button identifiers passed to vphone_ui_button_fn */
#define VPHONE_UI_BTN_HOME      0U
#define VPHONE_UI_BTN_POWER     1U
#define VPHONE_UI_BTN_VOL_UP    2U
#define VPHONE_UI_BTN_VOL_DOWN  3U

typedef void (*vphone_ui_touch_fn)(uint16_t abs_x, uint16_t abs_y, bool down, void *ctx);
typedef void (*vphone_ui_key_fn)(uint16_t linux_keycode, bool down, void *ctx);
typedef void (*vphone_ui_button_fn)(uint8_t button_pin, bool down, void *ctx);
typedef void (*vphone_ui_close_fn)(void *ctx);

/* Must be called on the main thread when running windowed (!headless).
   Opens a crisp dark-neutral NSWindow with a CAMetalLayer/MTKView bound to `pg`,
   rendering live `PGDisplay` frames directly on GPU (zero CPU readback),
   forwarding mouse press/drag/release to `touch_cb` (normalized 0..32767),
   keyDown/keyUp to `key_cb` (macOS virtual keycode -> Linux evdev keycode),
   and menu/shortcut buttons (Cmd+H Home, Cmd+L Lock/Power, Vol+/Vol-) to `btn_cb`.
   Runs `[NSApp run]` until closed or `vphone_ui_stop()` is called! */
void vphone_ui_run_window(vphone_pg_bridge_t *pg, const char *title,
                          vphone_ui_touch_fn touch_cb, vphone_ui_key_fn key_cb,
                          vphone_ui_button_fn btn_cb, vphone_ui_close_fn close_cb, void *ctx);
void vphone_ui_stop(void);
void vphone_ui_rebind_pg(vphone_pg_bridge_t *pg);
