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
int  vphone_pci_vsock_add_port(vphone_pci_bus_t *bus, uint32_t guest_port, const char *unix_sock);

void vphone_pci_input_touch(vphone_pci_bus_t *bus, uint16_t abs_x, uint16_t abs_y, bool down);
void vphone_pci_input_key(vphone_pci_bus_t *bus, uint16_t keycode, bool down);

/* ---------- Platform MMIO Peripherals: PL061 GPIO & pvpanic (vphone_hv_periph.c) ---------- */
typedef struct vphone_pl061 vphone_pl061_t;

vphone_pl061_t *vphone_pl061_create(vphone_spi_fn spi_cb, void *spi_ctx);
void            vphone_pl061_destroy(vphone_pl061_t *g);
uint64_t        vphone_pl061_read(vphone_pl061_t *g, uint64_t off);
void            vphone_pl061_write(vphone_pl061_t *g, uint64_t off, uint64_t val);
void            vphone_pl061_set_pin(vphone_pl061_t *g, uint8_t pin, bool high);

uint64_t        vphone_pvpanic_read(uint64_t off);
void            vphone_pvpanic_write(uint64_t off, uint64_t val);
