#pragma once

#include "vphone_hv.h"

/* PL061 GPIO Interrupt SPI from DeviceTree */
#define VPHONE_SPI_PL061        37U

/* ---------- VirtIO PCI Peripheral Extensions (vphone_hv_pci.c) ---------- */
int  vphone_pci_attach_net_fd(vphone_pci_bus_t *bus, const uint8_t mac[6], int dgram_fd);
int  vphone_pci_attach_rng(vphone_pci_bus_t *bus);
int  vphone_pci_attach_input_touch(vphone_pci_bus_t *bus);
int  vphone_pci_attach_input_kbd(vphone_pci_bus_t *bus);
int  vphone_pci_attach_snd(vphone_pci_bus_t *bus);
int  vphone_pci_attach_snd_ex(vphone_pci_bus_t *bus, bool headless);
int  vphone_pci_attach_balloon(vphone_pci_bus_t *bus, uint64_t min_dram_bytes);
int  vphone_pci_vsock_add_port(vphone_pci_bus_t *bus, uint32_t guest_port, const char *unix_sock);

int  vphone_pci_net_set_link(vphone_pci_bus_t *bus, bool up);
bool vphone_pci_net_get_link(vphone_pci_bus_t *bus);

void vphone_pci_balloon_query(vphone_pci_bus_t *bus, uint64_t *out_current_mb,
                              uint64_t *out_target_mb, uint64_t *out_min_mb,
                              uint64_t *out_inflated_pages, uint64_t *out_reclaimed_16k,
                              bool *out_auto);
int  vphone_pci_balloon_configure(vphone_pci_bus_t *bus, int64_t target_mb,
                                  int64_t min_mb, int auto_mode);

void vphone_pci_input_touch(vphone_pci_bus_t *bus, uint16_t abs_x, uint16_t abs_y, bool down);
void vphone_pci_input_key(vphone_pci_bus_t *bus, uint16_t keycode, bool down);

/* ---------- Platform MMIO Peripherals: PL011 UART, PL061 GPIO & pvpanic (vphone_hv_periph.c) ---------- */
typedef struct vphone_pl011 vphone_pl011_t;

vphone_pl011_t *vphone_pl011_create(uint32_t spi_intid, vphone_spi_fn spi_cb, void *spi_ctx,
                                    bool enable_stdin_rx);
void            vphone_pl011_destroy(vphone_pl011_t *u);
uint64_t        vphone_pl011_read(vphone_pl011_t *u, uint64_t off);
void            vphone_pl011_write(vphone_pl011_t *u, uint64_t off, uint64_t val, bool *out_tx_byte);
void            vphone_pl011_push_rx(vphone_pl011_t *u, const uint8_t *data, size_t len);
typedef struct vphone_pl061 vphone_pl061_t;

vphone_pl061_t *vphone_pl061_create(vphone_spi_fn spi_cb, void *spi_ctx);
void            vphone_pl061_destroy(vphone_pl061_t *g);
uint64_t        vphone_pl061_read(vphone_pl061_t *g, uint64_t off);
void            vphone_pl061_write(vphone_pl061_t *g, uint64_t off, uint64_t val);
void            vphone_pl061_set_pin(vphone_pl061_t *g, uint8_t pin, bool high);

uint64_t        vphone_pvpanic_read(uint64_t off);
void            vphone_pvpanic_write(uint64_t off, uint64_t val);
