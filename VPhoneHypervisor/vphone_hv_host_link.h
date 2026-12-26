#pragma once

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/*
 * The Mac's own port on the guest network: a virtual CDC-ECM adapter offered to one USB/IP client
 * on 127.0.0.1. usbip-macos plugs it into macOS, which gets `mac_address` on it by DHCP and reaches
 * the guest at the guest's own address. `vphone-cli vm config <name> --host-link <port>` turns it
 * on; see Documents/en/networking/host-link.md.
 */
typedef struct {
    uint16_t port;           /* TCP port on 127.0.0.1; 0: no link */
    uint32_t mac_address;    /* what macOS gets by DHCP, host byte order */
    uint32_t server_address; /* the gateway, which answers the DHCP, host byte order */
    uint8_t  prefix_length;
} vphone_host_link_config_t;

/*
 * Puts a switch between the userspace network (`stack_fd`) and the guest's virtio-net when
 * `cfg->port` is set. Returns the descriptor virtio-net uses in place of `stack_fd`, which the
 * caller closes once virtio-net has its own copy, or -1 when there is no link and virtio-net keeps
 * `stack_fd`. vphone_host_link_detach() lets go of both ends when the engine goes away; the adapter
 * stays plugged in, and the next attach connects it to the guest that boots next.
 */
int  vphone_host_link_attach(int stack_fd, const uint8_t guest_mac[6], const vphone_host_link_config_t *cfg);
void vphone_host_link_detach(void);

/*
 * The port the link listens on, or 0 while it listens on none: before the first attach, or when the
 * port was taken, in which case the next attach tries again. A USB/IP client belongs on this port
 * only; on a port another process listens on it would take that process's adapter.
 */
uint16_t vphone_host_link_port(void);

#ifdef __cplusplus
}
#endif
