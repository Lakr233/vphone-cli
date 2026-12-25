#define _DARWIN_C_SOURCE
#include "vphone_hv_pci_internal.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <unistd.h>

/* ---- VirtIO-net Backend ---- */
void vphone_pci_int_net_wakeup_worker(vphone_pci_dev_t *dev) {
    if (dev->u.net.wakeup_pipe[1] >= 0) {
        uint8_t b = 1; ssize_t ignored = write(dev->u.net.wakeup_pipe[1], &b, 1); (void)ignored;
    }
}

static void *net_worker_main(void *arg) {
    vphone_hv_qos_apply_role(VPHONE_HV_QOS_ROLE_IO_FAST);
    vphone_pci_dev_t *dev = arg;
    uint8_t *rxbuf = malloc(65536U);
    if (!rxbuf) return NULL;
    while (1) {
        vphone_pci_worker_quiesce_point(dev->bus);
        struct pollfd pfds[2];
        nfds_t nfds = 0;
        pthread_mutex_lock(&dev->lock);
        if (dev->u.net.stop) {
            pthread_cond_broadcast(&dev->u.net.fd_cv);
            pthread_mutex_unlock(&dev->lock);
            break;
        }
        pfds[nfds++] = (struct pollfd){ .fd = dev->u.net.wakeup_pipe[0], .events = POLLIN };
        if (dev->u.net.dgram_fd >= 0 && (dev->device_status & 0x04U) &&
            dev->vqs[0].enable && vphone_pci_int_vq_has_avail(dev->bus, &dev->vqs[0])) {
            pfds[nfds++] = (struct pollfd){ .fd = dev->u.net.dgram_fd, .events = POLLIN };
            dev->u.net.polled_fd = dev->u.net.dgram_fd;
        }
        pthread_mutex_unlock(&dev->lock);
        int prc = poll(pfds, nfds, -1);
        if (nfds > 1) {
            pthread_mutex_lock(&dev->lock);
            dev->u.net.polled_fd = -1;
            pthread_cond_broadcast(&dev->u.net.fd_cv);
            pthread_mutex_unlock(&dev->lock);
        }
        if (prc <= 0) continue;
        if (pfds[0].revents & POLLIN) {
            uint8_t drain[32];
            while (read(dev->u.net.wakeup_pipe[0], drain, sizeof(drain)) > 0) {}
        }
        if (atomic_load_explicit(&dev->bus->quiesce_req, memory_order_acquire)) continue;
        if (nfds > 1 && (pfds[1].revents & POLLIN)) {
            pending_irq_t irq = {0};
            bool notify = false;
            pthread_mutex_lock(&dev->lock);
            while (!dev->u.net.stop &&
                   !atomic_load_explicit(&dev->bus->quiesce_req, memory_order_acquire) &&
                   dev->u.net.dgram_fd >= 0 && (dev->device_status & 0x04U) &&
                   dev->vqs[0].enable && vphone_pci_int_vq_has_avail(dev->bus, &dev->vqs[0])) {
                ssize_t n = recv(dev->u.net.dgram_fd, rxbuf, 65536U, MSG_DONTWAIT);
                if (n <= 0) break;
                if (!(dev->u.net.cfg.status & NET_S_LINK_UP)) continue;
                uint32_t flen = (uint32_t)n;
                bool mrg = (dev->driver_features & VIRTIO_NET_F_MRG_RXBUF) != 0ULL;
                uint16_t head = 0; vq_chain_t chain;
                if (!vphone_pci_int_vq_pop(dev->bus, &dev->vqs[0], &head, &chain)) break;
                struct virtio_net_hdr_v1 hdr;
                memset(&hdr, 0, sizeof(hdr));
                uint32_t hlen = (uint32_t)sizeof(hdr);
                if (chain.w_bytes >= hlen + flen) {
                    if (mrg) hdr.num_buffers = 1U;
                    vphone_pci_int_iov_copy(chain.w, chain.nw, 0U, &hdr, hlen, true);
                    vphone_pci_int_iov_copy(chain.w, chain.nw, hlen, rxbuf, flen, true);
                    vphone_pci_int_vq_push(dev->bus, &dev->vqs[0], head, hlen + flen, &notify);
                    dev->u.net.rx_packets++;
                } else if (mrg && chain.w_bytes >= hlen) {
                    uint16_t heads[32]; vq_chain_t chains[32];
                    uint32_t nbuf = 0, cap = 0;
                    heads[nbuf] = head; chains[nbuf] = chain; cap += chain.w_bytes; nbuf++;
                    while (cap < hlen + flen && nbuf < 32U &&
                           vphone_pci_int_vq_pop(dev->bus, &dev->vqs[0], &heads[nbuf], &chains[nbuf])) {
                        cap += chains[nbuf].w_bytes;
                        nbuf++;
                    }
                    if (cap >= hlen + flen) {
                        hdr.num_buffers = (uint16_t)nbuf;
                        vphone_pci_int_iov_copy(chains[0].w, chains[0].nw, 0U, &hdr, hlen, true);
                        uint32_t foff = 0;
                        for (uint32_t b = 0; b < nbuf; b++) {
                            uint32_t boff = (b == 0U) ? hlen : 0U;
                            uint32_t space = chains[b].w_bytes - boff;
                            uint32_t chunk = (flen - foff < space) ? (flen - foff) : space;
                            if (chunk > 0U) {
                                vphone_pci_int_iov_copy(chains[b].w, chains[b].nw, boff, rxbuf + foff, chunk, true);
                                foff += chunk;
                            }
                            vphone_pci_int_vq_push(dev->bus, &dev->vqs[0], heads[b], boff + chunk, &notify);
                        }
                        dev->u.net.rx_packets++;
                    } else {
                        for (uint32_t b = 0; b < nbuf; b++) vphone_pci_int_vq_push(dev->bus, &dev->vqs[0], heads[b], 0U, &notify);
                    }
                } else {
                    vphone_pci_int_vq_push(dev->bus, &dev->vqs[0], head, 0U, &notify);
                }
            }
            if (notify) vphone_pci_int_dev_prepare_irq_locked(dev, dev->vqs[0].msix_vector, 1U, &irq);
            pthread_mutex_unlock(&dev->lock);
            vphone_pci_int_dispatch_irqs(dev->bus, &irq, 1U);
        }
    }
    free(rxbuf);
    return NULL;
}

void vphone_pci_int_net_handle_tx_locked(vphone_pci_dev_t *dev, pending_irq_t *irq) {
    virtq_t *txq = &dev->vqs[1]; uint16_t head = 0; vq_chain_t chain; bool notify = false;
    struct iovec iovs[VIRTIO_MAX_IOV];
    while (vphone_pci_int_vq_pop(dev->bus, txq, &head, &chain)) {
        dev->u.net.tx_packets++;
        if ((dev->u.net.cfg.status & NET_S_LINK_UP) &&
            dev->u.net.dgram_fd >= 0 && chain.r_bytes > sizeof(struct virtio_net_hdr_v1)) {
            uint32_t skip = (uint32_t)sizeof(struct virtio_net_hdr_v1);
            uint32_t flen = chain.r_bytes - skip;
            if (flen <= 65536U) {
                int niov = 0;
                for (uint32_t i = 0; i < chain.nr && niov < VIRTIO_MAX_IOV; i++) {
                    uint32_t slen = chain.r[i].len;
                    if (skip >= slen) { skip -= slen; continue; }
                    iovs[niov].iov_base = chain.r[i].base + skip;
                    iovs[niov].iov_len = slen - skip;
                    niov++;
                    skip = 0U;
                }
                if (niov > 0) {
                    struct msghdr msg;
                    memset(&msg, 0, sizeof(msg));
                    msg.msg_iov = iovs;
                    msg.msg_iovlen = niov;
                    ssize_t ignored = sendmsg(dev->u.net.dgram_fd, &msg, MSG_DONTWAIT);
                    (void)ignored;
                }
            }
        }
        vphone_pci_int_vq_push(dev->bus, txq, head, 0U, &notify);
    }
    if (notify) vphone_pci_int_dev_prepare_irq_locked(dev, txq->msix_vector, 1U, irq);
}

int vphone_pci_attach_net_fd(vphone_pci_bus_t *bus, const uint8_t mac[6], int dgram_fd) {
    if (!bus) return -1;
    vphone_pci_int_dev_init_common(bus, 3U, DEV_KIND_NET, VIRTIO_DEV_NET, VIRTIO_SUB_NET, VIRTIO_CLASS_NET,
                                   0x50040000U, 0x50050000U, VPHONE_GICM_SPI_BASE + 2U, 2U,
                                   VIRTIO_F_VERSION_1 | VIRTIO_NET_F_MAC | VIRTIO_NET_F_STATUS | VIRTIO_NET_F_MRG_RXBUF);
    vphone_pci_dev_t *dev = &bus->slots[3];
    static const uint8_t def_mac[6] = {0x52, 0x54, 0x00, 0x12, 0x34, 0x56};
    memcpy(dev->u.net.cfg.mac, mac ? mac : def_mac, 6);
    dev->u.net.cfg.status = (dgram_fd >= 0) ? NET_S_LINK_UP : 0U;
    dev->u.net.cfg.max_virtqueue_pairs = 1U; dev->u.net.cfg.mtu = 1500U;
    dev->dev_cfg = &dev->u.net.cfg; dev->dev_cfg_len = sizeof(dev->u.net.cfg);
    dev->u.net.dgram_fd = -1;
    dev->u.net.polled_fd = -1;
    dev->u.net.wakeup_pipe[0] = dev->u.net.wakeup_pipe[1] = -1;
    bool fd_cv_ready = false;
    if (pthread_cond_init(&dev->u.net.fd_cv, NULL) != 0) goto fail;
    fd_cv_ready = true;
    if (dgram_fd >= 0) {
        int dfd = fcntl(dgram_fd, F_DUPFD_CLOEXEC, 0);
        if (dfd < 0) goto fail;
        dev->u.net.dgram_fd = dfd;
    }
    /* The worker exists in every mode so a backend socket can be attached and
     * removed while the guest runs: with no fd it waits only on the wakeup
     * pipe. */
    if (pipe(dev->u.net.wakeup_pipe) < 0) goto fail;
    for (int i = 0; i < 2; i++) {
        int fl = fcntl(dev->u.net.wakeup_pipe[i], F_GETFL, 0);
        if (fl >= 0) fcntl(dev->u.net.wakeup_pipe[i], F_SETFL, fl | O_NONBLOCK);
    }
    if (pthread_create(&dev->u.net.thread, NULL, net_worker_main, dev) != 0) goto fail;
    dev->u.net.thread_running = true;
    return 0;
fail:
    if (dev->u.net.dgram_fd >= 0) close(dev->u.net.dgram_fd);
    if (dev->u.net.wakeup_pipe[0] >= 0) close(dev->u.net.wakeup_pipe[0]);
    if (dev->u.net.wakeup_pipe[1] >= 0) close(dev->u.net.wakeup_pipe[1]);
    if (fd_cv_ready) pthread_cond_destroy(&dev->u.net.fd_cv);
    dev->attached = false; pthread_mutex_destroy(&dev->lock);
    return -1;
}

int vphone_pci_attach_net(vphone_pci_bus_t *bus, const uint8_t mac[6]) {
    return vphone_pci_attach_net_fd(bus, mac, -1);
}

/* Replaces the datagram socket behind the guest's NIC, or with -1 takes the
 * network away, without touching the device the guest sees. The caller keeps
 * `dgram_fd`; the device holds its own duplicate. Waits for the worker to stop
 * polling `oldfd` before closing it so no other thread can reuse the descriptor
 * number while poll(2) still references it. */
int vphone_pci_net_set_fd(vphone_pci_bus_t *bus, int dgram_fd) {
    if (!bus) return -1;
    vphone_pci_dev_t *dev = &bus->slots[3];
    if (!dev->attached || dev->kind != DEV_KIND_NET) return -1;
    int newfd = -1;
    if (dgram_fd >= 0) {
        newfd = fcntl(dgram_fd, F_DUPFD_CLOEXEC, 0);
        if (newfd < 0) return -1;
    }
    pthread_mutex_lock(&dev->lock);
    int oldfd = dev->u.net.dgram_fd;
    dev->u.net.dgram_fd = newfd;
    vphone_pci_int_net_wakeup_worker(dev);
    while (oldfd >= 0 && dev->u.net.thread_running && !dev->u.net.stop &&
           dev->u.net.polled_fd == oldfd) {
        vphone_pci_int_net_wakeup_worker(dev);
        pthread_cond_wait(&dev->u.net.fd_cv, &dev->lock);
    }
    pthread_mutex_unlock(&dev->lock);
    if (oldfd >= 0) close(oldfd);
    return 0;
}

int vphone_pci_net_set_link(vphone_pci_bus_t *bus, bool up) {
    if (!bus) return -1;
    vphone_pci_dev_t *dev = &bus->slots[3];
    if (!dev->attached || dev->kind != DEV_KIND_NET) return -1;
    pending_irq_t irq = {0};
    pthread_mutex_lock(&dev->lock);
    uint16_t ns = up ? (uint16_t)(dev->u.net.cfg.status | NET_S_LINK_UP)
                     : (uint16_t)(dev->u.net.cfg.status & ~NET_S_LINK_UP);
    if (ns != dev->u.net.cfg.status) {
        dev->u.net.cfg.status = ns;
        dev->config_generation++;
        vphone_pci_int_dev_prepare_irq_locked(dev, dev->msix_config_vec, 2U, &irq);
        vphone_pci_int_net_wakeup_worker(dev);
    }
    pthread_mutex_unlock(&dev->lock);
    vphone_pci_int_dispatch_irqs(bus, &irq, 1U);
    return 0;
}

bool vphone_pci_net_get_link(vphone_pci_bus_t *bus) {
    if (!bus) return false;
    vphone_pci_dev_t *dev = &bus->slots[3];
    if (!dev->attached || dev->kind != DEV_KIND_NET) return false;
    pthread_mutex_lock(&dev->lock);
    bool up = (dev->u.net.cfg.status & NET_S_LINK_UP) != 0U;
    pthread_mutex_unlock(&dev->lock);
    return up;
}
