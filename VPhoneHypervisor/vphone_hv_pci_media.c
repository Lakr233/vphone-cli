#define _DARWIN_C_SOURCE
#include "vphone_hv_pci_internal.h"

#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

/* ---- VirtIO-input Backend (Touch & Keyboard) ---- */
static void input_refresh_cfg_locked(vphone_pci_dev_t *dev) {
    struct virtio_input_config *c = &dev->u.input.cfg;
    bool touch = dev->u.input.is_touch;
    c->size = 0U;
    memset(&c->u, 0, sizeof(c->u));
    switch (c->select) {
    case INPUT_CFG_ID_NAME: {
        const char *name = touch ? "VirtIO Multi-Touch" : "VirtIO Keyboard";
        size_t len = strlen(name);
        memcpy(c->u.string, name, len);
        c->size = (uint8_t)len;
        break;
    }
    case INPUT_CFG_ID_SERIAL: {
        const char *ser = touch ? "virtio-mt-0" : "virtio-kbd-0";
        size_t len = strlen(ser);
        memcpy(c->u.string, ser, len);
        c->size = (uint8_t)len;
        break;
    }
    case INPUT_CFG_ID_DEVIDS:
        c->u.ids = (struct virtio_input_devids){ .bustype = 0x06U, .vendor = VIRTIO_PCI_VENDOR,
                                                 .product = touch ? 0x0002U : 0x0001U, .version = 0x0001U };
        c->size = (uint8_t)sizeof(c->u.ids);
        break;
    case INPUT_CFG_PROP_BITS:
        if (touch) {
            c->u.bitmap[0] = (uint8_t)(1U << INPUT_PROP_DIRECT);
            c->size = 1U;
        }
        break;
    case INPUT_CFG_EV_BITS:
        if (c->subsel == EV_SYN) {
            c->u.bitmap[0] = (uint8_t)(1U << SYN_REPORT);
            c->size = 1U;
        } else if (c->subsel == EV_KEY) {
            if (touch) {
                c->u.bitmap[BTN_TOUCH / 8U] = (uint8_t)(1U << (BTN_TOUCH % 8U));
                c->size = (uint8_t)((BTN_TOUCH / 8U) + 1U);
            } else {
                c->u.bitmap[0] = 0xfeU;
                memset(c->u.bitmap + 1, 0xff, 30);
                c->u.bitmap[31] = 0x01U;
                c->size = 32U;
            }
        } else if (c->subsel == EV_ABS && touch) {
            c->u.bitmap[0] = (uint8_t)((1U << ABS_X) | (1U << ABS_Y));
            c->size = 1U;
        }
        break;
    case INPUT_CFG_ABS_INFO:
        if (touch && (c->subsel == ABS_X || c->subsel == ABS_Y)) {
            c->u.abs = (struct virtio_input_absinfo){ .min = 0U, .max = 32767U };
            c->size = (uint8_t)sizeof(c->u.abs);
        }
        break;
    default:
        break;
    }
}

void vphone_pci_int_input_cfg_write_locked(vphone_pci_dev_t *dev, uint32_t coff, uint32_t sz, uint64_t val) {
    bool changed = false;
    for (uint32_t i = 0; i < sz; i++) {
        uint8_t b = (uint8_t)(val >> (i * 8U));
        if (coff + i == 0U) { dev->u.input.cfg.select = b; changed = true; }
        else if (coff + i == 1U) { dev->u.input.cfg.subsel = b; changed = true; }
    }
    if (changed) input_refresh_cfg_locked(dev);
}

void vphone_pci_int_input_drain_events_locked(vphone_pci_dev_t *dev, pending_irq_t *irq) {
    if (!(dev->device_status & 0x04U) || !dev->vqs[0].enable) return;
    virtq_t *evq = &dev->vqs[0];
    bool notify = false;
    while (dev->u.input.pending_head != dev->u.input.pending_tail) {
        uint16_t head = 0; vq_chain_t chain;
        if (!vphone_pci_int_vq_pop(dev->bus, evq, &head, &chain)) break;
        struct virtio_input_event ev = dev->u.input.pending[dev->u.input.pending_head % INPUT_PENDING_MAX];
        dev->u.input.pending_head++;
        uint32_t wlen = 0U;
        if (chain.w_bytes >= sizeof(ev)) {
            vphone_pci_int_iov_copy(chain.w, chain.nw, 0U, &ev, (uint32_t)sizeof(ev), true);
            wlen = (uint32_t)sizeof(ev);
        }
        vphone_pci_int_vq_push(dev->bus, evq, head, wlen, &notify);
    }
    if (notify) vphone_pci_int_dev_prepare_irq_locked(dev, evq->msix_vector, 1U, irq);
}

void vphone_pci_int_input_handle_statusq_locked(vphone_pci_dev_t *dev, pending_irq_t *irq) {
    virtq_t *stq = &dev->vqs[1]; uint16_t head = 0; vq_chain_t chain; bool notify = false;
    while (vphone_pci_int_vq_pop(dev->bus, stq, &head, &chain)) vphone_pci_int_vq_push(dev->bus, stq, head, 0U, &notify);
    if (notify) vphone_pci_int_dev_prepare_irq_locked(dev, stq->msix_vector, 1U, irq);
}

static void input_push_events(vphone_pci_bus_t *bus, uint8_t slot,
                              const struct virtio_input_event *evs, uint32_t n) {
    if (!bus || slot >= MAX_PCI_SLOTS || !evs || n == 0U) return;
    vphone_pci_dev_t *dev = &bus->slots[slot];
    if (!dev->attached || dev->kind != DEV_KIND_INPUT) return;
    pending_irq_t irq = {0};
    pthread_mutex_lock(&dev->lock);
    for (uint32_t i = 0; i < n; i++) {
        if ((dev->u.input.pending_tail - dev->u.input.pending_head) >= INPUT_PENDING_MAX) {
            dev->u.input.pending_head++;
        }
        dev->u.input.pending[dev->u.input.pending_tail % INPUT_PENDING_MAX] = evs[i];
        dev->u.input.pending_tail++;
    }
    vphone_pci_int_input_drain_events_locked(dev, &irq);
    pthread_mutex_unlock(&dev->lock);
    vphone_pci_int_dispatch_irqs(bus, &irq, 1U);
}

static int pci_attach_input_common(vphone_pci_bus_t *bus, uint8_t slot, bool is_touch,
                                   uint32_t cls, uint32_t bar0, uint32_t bar1, uint32_t spi) {
    if (!bus) return -1;
    vphone_pci_int_dev_init_common(bus, slot, DEV_KIND_INPUT, VIRTIO_DEV_INPUT, VIRTIO_SUB_INPUT, cls,
                                   bar0, bar1, spi, 2U, VIRTIO_F_VERSION_1);
    vphone_pci_dev_t *dev = &bus->slots[slot];
    dev->u.input.is_touch = is_touch;
    dev->dev_cfg = &dev->u.input.cfg;
    dev->dev_cfg_len = sizeof(dev->u.input.cfg);
    input_refresh_cfg_locked(dev);
    return 0;
}

int vphone_pci_attach_input_touch(vphone_pci_bus_t *bus) {
    return pci_attach_input_common(bus, 5U, true, VIRTIO_CLASS_INPUT_TOUCH,
                                   0x50080000U, 0x50090000U, VPHONE_GICM_SPI_BASE + 4U);
}

int vphone_pci_attach_input_kbd(vphone_pci_bus_t *bus) {
    return pci_attach_input_common(bus, 6U, false, VIRTIO_CLASS_INPUT_KBD,
                                   0x500a0000U, 0x500b0000U, VPHONE_GICM_SPI_BASE + 5U);
}

void vphone_pci_input_touch(vphone_pci_bus_t *bus, uint16_t abs_x, uint16_t abs_y, bool down) {
    struct virtio_input_event evs[4] = {
        { .type = EV_ABS, .code = ABS_X,      .value = abs_x },
        { .type = EV_ABS, .code = ABS_Y,      .value = abs_y },
        { .type = EV_KEY, .code = BTN_TOUCH,  .value = down ? 1U : 0U },
        { .type = EV_SYN, .code = SYN_REPORT, .value = 0U },
    };
    input_push_events(bus, 5U, evs, 4U);
}

void vphone_pci_input_key(vphone_pci_bus_t *bus, uint16_t keycode, bool down) {
    struct virtio_input_event evs[2] = {
        { .type = EV_KEY, .code = keycode,    .value = down ? 1U : 0U },
        { .type = EV_SYN, .code = SYN_REPORT, .value = 0U },
    };
    input_push_events(bus, 6U, evs, 2U);
}

/* ---- VirtIO-snd Backend (AudioToolbox AudioQueue) ---- */
static const double k_snd_rates[14] = {
    5512.0, 8000.0, 11025.0, 16000.0, 22050.0, 32000.0, 44100.0,
    48000.0, 64000.0, 88200.0, 96000.0, 176400.0, 192000.0, 384000.0,
};

static void snd_aq_callback(void *user_data, AudioQueueRef aq, AudioQueueBufferRef buf) {
    (void)aq;
    snd_aq_ctx_t *ctx = user_data;
    uintptr_t idx = (uintptr_t)buf->mUserData;
    if (ctx && idx < SND_AQ_BUFS) {
        atomic_fetch_or_explicit(&ctx->free_mask, (uint32_t)(1U << idx), memory_order_release);
    }
}

void vphone_pci_int_snd_aq_dispose_list(snd_aq_ctx_t *list) {
    while (list) {
        snd_aq_ctx_t *next = list->next;
        if (list->aq) {
            AudioQueueStop(list->aq, true);
            AudioQueueDispose(list->aq, true);
        }
        free(list);
        list = next;
    }
}

static snd_aq_ctx_t *snd_aq_open(uint8_t format, uint8_t rate_idx, uint8_t channels) {
    double srate = (rate_idx < 14U) ? k_snd_rates[rate_idx] : 48000.0;
    uint32_t ch = (channels >= 1U && channels <= 2U) ? channels : 2U;
    uint32_t bits = 16U;
    bool is_float = false;
    if (format == SND_PCM_FMT_FLOAT) { bits = 32U; is_float = true; }
    else if (format == SND_PCM_FMT_S32) { bits = 32U; }

    AudioStreamBasicDescription desc;
    memset(&desc, 0, sizeof(desc));
    desc.mSampleRate       = srate;
    desc.mFormatID         = kAudioFormatLinearPCM;
    desc.mFormatFlags      = is_float
        ? (kLinearPCMFormatFlagIsFloat | kLinearPCMFormatFlagIsPacked)
        : (kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked);
    desc.mBitsPerChannel   = bits;
    desc.mChannelsPerFrame = ch;
    desc.mFramesPerPacket  = 1U;
    desc.mBytesPerFrame    = (bits / 8U) * ch;
    desc.mBytesPerPacket   = desc.mBytesPerFrame;

    snd_aq_ctx_t *ctx = calloc(1, sizeof(*ctx));
    if (!ctx) return NULL;
    if (AudioQueueNewOutput(&desc, snd_aq_callback, ctx, NULL, NULL, 0U, &ctx->aq) != noErr || !ctx->aq) {
        free(ctx);
        return NULL;
    }
    for (uint32_t i = 0; i < SND_AQ_BUFS; i++) {
        if (AudioQueueAllocateBuffer(ctx->aq, SND_AQ_BUF_SZ, &ctx->bufs[i]) != noErr) {
            AudioQueueDispose(ctx->aq, true);
            free(ctx);
            return NULL;
        }
        ctx->bufs[i]->mUserData = (void *)(uintptr_t)i;
    }
    atomic_store_explicit(&ctx->free_mask, (1U << SND_AQ_BUFS) - 1U, memory_order_relaxed);
    if (AudioQueueStart(ctx->aq, NULL) != noErr) {
        AudioQueueDispose(ctx->aq, true);
        free(ctx);
        return NULL;
    }
    return ctx;
}

static void snd_aq_enqueue_chain(snd_aq_ctx_t *ctx, const vq_chain_t *chain, uint32_t start_off, uint32_t pcm_len) {
    if (!ctx || !ctx->aq || pcm_len == 0U) return;
    uint32_t off = 0U;
    while (off < pcm_len) {
        uint32_t mask = atomic_load_explicit(&ctx->free_mask, memory_order_acquire);
        uint32_t idx = 0U;
        bool got = false;
        while (mask != 0U) {
            idx = (uint32_t)__builtin_ctz(mask);
            uint32_t desired = mask & ~(1U << idx);
            if (atomic_compare_exchange_weak_explicit(&ctx->free_mask, &mask, desired,
                                                      memory_order_acq_rel, memory_order_acquire)) {
                got = true;
                break;
            }
        }
        if (!got) break; /* Drop overflow audio gracefully without blocking vCPU */
        uint32_t chunk = (pcm_len - off < SND_AQ_BUF_SZ) ? (pcm_len - off) : SND_AQ_BUF_SZ;
        AudioQueueBufferRef buf = ctx->bufs[idx];
        vphone_pci_int_iov_copy(chain->r, chain->nr, start_off + off, buf->mAudioData, chunk, false);
        buf->mAudioDataByteSize = chunk;
        if (AudioQueueEnqueueBuffer(ctx->aq, buf, 0U, NULL) != noErr) {
            atomic_fetch_or_explicit(&ctx->free_mask, (uint32_t)(1U << idx), memory_order_release);
            break;
        }
        off += chunk;
    }
}

_Static_assert((SND_CAP_RING_SZ & (SND_CAP_RING_SZ - 1U)) == 0U, "SND_CAP_RING_SZ must be power of two");

static void snd_aq_in_callback(void *user_data, AudioQueueRef aq, AudioQueueBufferRef buf,
                               const AudioTimeStamp *inStartTime, UInt32 inNumPackets,
                               const AudioStreamPacketDescription *inPacketDesc) {
    (void)inStartTime; (void)inNumPackets; (void)inPacketDesc;
    snd_aq_ctx_t *ctx = user_data;
    if (!ctx || !buf) return;
    uint32_t n = buf->mAudioDataByteSize;
    if (n > 0U && ctx->cap_lock && ctx->cap_ring && ctx->cap_head && ctx->cap_tail && ctx->cap_count) {
        const uint8_t *src = (const uint8_t *)buf->mAudioData;
        const uint32_t mask = SND_CAP_RING_SZ - 1U;
        if (n > SND_CAP_RING_SZ) {
            src += (n - SND_CAP_RING_SZ);
            n = SND_CAP_RING_SZ;
        }
        pthread_mutex_lock(ctx->cap_lock);
        uint32_t count = *ctx->cap_count;
        uint32_t head = *ctx->cap_head;
        uint32_t tail = *ctx->cap_tail;
        if (count + n > SND_CAP_RING_SZ) {
            uint32_t drop = (count + n) - SND_CAP_RING_SZ;
            head = (head + drop) & mask;
            count -= drop;
        }
        uint32_t first = SND_CAP_RING_SZ - tail;
        if (first > n) first = n;
        memcpy(ctx->cap_ring + tail, src, first);
        if (n > first) memcpy(ctx->cap_ring, src + first, n - first);
        *ctx->cap_head = head;
        *ctx->cap_tail = (tail + n) & mask;
        *ctx->cap_count = count + n;
        pthread_mutex_unlock(ctx->cap_lock);
    }
    AudioQueueEnqueueBuffer(aq, buf, 0U, NULL);
}

static snd_aq_ctx_t *snd_aq_open_input(uint8_t format, uint8_t rate_idx, uint8_t channels, vphone_pci_dev_t *dev) {
    double srate = (rate_idx < 14U) ? k_snd_rates[rate_idx] : 48000.0;
    uint32_t ch = (channels >= 1U && channels <= 2U) ? channels : 2U;
    uint32_t bits = 16U;
    bool is_float = false;
    if (format == SND_PCM_FMT_FLOAT) { bits = 32U; is_float = true; }
    else if (format == SND_PCM_FMT_S32) { bits = 32U; }

    AudioStreamBasicDescription desc;
    memset(&desc, 0, sizeof(desc));
    desc.mSampleRate       = srate;
    desc.mFormatID         = kAudioFormatLinearPCM;
    desc.mFormatFlags      = is_float
        ? (kLinearPCMFormatFlagIsFloat | kLinearPCMFormatFlagIsPacked)
        : (kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked);
    desc.mBitsPerChannel   = bits;
    desc.mChannelsPerFrame = ch;
    desc.mFramesPerPacket  = 1U;
    desc.mBytesPerFrame    = (bits / 8U) * ch;
    desc.mBytesPerPacket   = desc.mBytesPerFrame;

    snd_aq_ctx_t *ctx = calloc(1, sizeof(*ctx));
    if (!ctx) return NULL;
    ctx->is_input  = true;
    ctx->cap_lock  = &dev->u.snd.cap_lock;
    ctx->cap_ring  = dev->u.snd.cap_ring;
    ctx->cap_head  = &dev->u.snd.cap_head;
    ctx->cap_tail  = &dev->u.snd.cap_tail;
    ctx->cap_count = &dev->u.snd.cap_count;

    if (AudioQueueNewInput(&desc, snd_aq_in_callback, ctx, NULL, NULL, 0U, &ctx->aq) != noErr || !ctx->aq) {
        free(ctx);
        return NULL;
    }
    for (uint32_t i = 0; i < SND_CAP_AQ_BUFS; i++) {
        if (AudioQueueAllocateBuffer(ctx->aq, SND_CAP_AQ_BUF_SZ, &ctx->bufs[i]) != noErr) {
            AudioQueueDispose(ctx->aq, true);
            free(ctx);
            return NULL;
        }
        AudioQueueEnqueueBuffer(ctx->aq, ctx->bufs[i], 0U, NULL);
    }
    if (AudioQueueStart(ctx->aq, NULL) != noErr) {
        AudioQueueDispose(ctx->aq, true);
        free(ctx);
        return NULL;
    }
    return ctx;
}

static uint64_t snd_mono_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

static uint32_t snd_stream_bytes_per_sec(const snd_stream_state_t *st) {
    double srate = (st->rate < 14U) ? k_snd_rates[st->rate] : 48000.0;
    uint32_t ch = (st->channels >= 1U && st->channels <= 2U) ? st->channels : 2U;
    uint32_t bps = (st->format == SND_PCM_FMT_S32 || st->format == SND_PCM_FMT_FLOAT) ? 4U : 2U;
    return (uint32_t)(srate * (double)(ch * bps));
}

static void snd_drain_rxq_locked(vphone_pci_dev_t *dev, pending_irq_t *irq) {
    virtq_t *rxq = &dev->vqs[3];
    if (!rxq->enable) return;
    uint16_t head = 0; vq_chain_t chain; bool notify = false;
    while (vphone_pci_int_vq_pop(dev->bus, rxq, &head, &chain)) {
        struct virtio_snd_pcm_status st = { .status = SND_S_OK, .latency_bytes = 0U };
        uint32_t wlen = 0U;
        if (chain.w_bytes >= sizeof(st)) {
            uint32_t pcm_len = chain.w_bytes - (uint32_t)sizeof(st);
            if (pcm_len > 0U) {
                uint8_t zbuf[512];
                memset(zbuf, 0, sizeof(zbuf));
                for (uint32_t off = 0; off < pcm_len;) {
                    uint32_t chunk = (pcm_len - off < sizeof(zbuf)) ? (pcm_len - off) : (uint32_t)sizeof(zbuf);
                    vphone_pci_int_iov_copy(chain.w, chain.nw, off, zbuf, chunk, true);
                    off += chunk;
                }
            }
            vphone_pci_int_iov_copy(chain.w, chain.nw, pcm_len, &st, (uint32_t)sizeof(st), true);
            wlen = pcm_len + (uint32_t)sizeof(st);
        }
        vphone_pci_int_vq_push(dev->bus, rxq, head, wlen, &notify);
    }
    if (notify) vphone_pci_int_dev_prepare_irq_locked(dev, rxq->msix_vector, 1U, irq);
}

static void *snd_cap_worker_main(void *arg) {
    vphone_pci_dev_t *dev = arg;
    uint8_t pbuf[4096];
    while (1) {
        vphone_pci_worker_quiesce_point(dev->bus);
        pending_irq_t irq = {0};
        pthread_mutex_lock(&dev->lock);
        while (!dev->u.snd.stop &&
               !atomic_load_explicit(&dev->bus->quiesce_req, memory_order_acquire) &&
               (!dev->u.snd.streams[1].running || !dev->vqs[3].enable || !vphone_pci_int_vq_has_avail(dev->bus, &dev->vqs[3]))) {
            if (!dev->u.snd.streams[1].running) {
                pthread_cond_wait(&dev->u.snd.cap_cv, &dev->lock);
            } else {
                struct timespec rel = { .tv_sec = 0, .tv_nsec = 50000000L };
                pthread_cond_timedwait_relative_np(&dev->u.snd.cap_cv, &dev->lock, &rel);
            }
        }
        if (dev->u.snd.stop) { pthread_mutex_unlock(&dev->lock); break; }
        if (atomic_load_explicit(&dev->bus->quiesce_req, memory_order_acquire)) {
            pthread_mutex_unlock(&dev->lock);
            continue;
        }

        uint64_t now = snd_mono_ns();
        uint32_t bps = snd_stream_bytes_per_sec(&dev->u.snd.streams[1]);
        if (bps == 0U) bps = 192000U;
        if (dev->u.snd.cap_last_ns == 0ULL || now < dev->u.snd.cap_last_ns) {
            dev->u.snd.cap_last_ns = now;
            dev->u.snd.cap_budget_rem_ns = 0ULL;
        } else {
            uint64_t delta = now - dev->u.snd.cap_last_ns;
            if (delta > 100000000ULL) delta = 100000000ULL;
            dev->u.snd.cap_last_ns = now;
            uint64_t num = delta * (uint64_t)bps + dev->u.snd.cap_budget_rem_ns;
            dev->u.snd.cap_budget_bytes += num / 1000000000ULL;
            dev->u.snd.cap_budget_rem_ns = num % 1000000000ULL;
            if (dev->u.snd.cap_budget_bytes > SND_CAP_RING_SZ) dev->u.snd.cap_budget_bytes = SND_CAP_RING_SZ;
        }

        virtq_t *rxq = &dev->vqs[3];
        bool notify = false;
        while (!dev->u.snd.stop && dev->u.snd.streams[1].running && rxq->enable && vphone_pci_int_vq_has_avail(dev->bus, rxq)) {
            uint32_t period = dev->u.snd.streams[1].period_bytes ? dev->u.snd.streams[1].period_bytes : 4096U;
            if (dev->u.snd.cap_budget_bytes < period) break;
            uint16_t head = 0; vq_chain_t chain;
            if (!vphone_pci_int_vq_pop(dev->bus, rxq, &head, &chain)) break;
            struct virtio_snd_pcm_status st = { .status = SND_S_BAD_MSG, .latency_bytes = 0U };
            uint32_t wlen = 0U;
            if (chain.r_bytes >= sizeof(struct virtio_snd_pcm_xfer) && chain.w_bytes >= sizeof(st)) {
                struct virtio_snd_pcm_xfer xfer;
                vphone_pci_int_iov_copy(chain.r, chain.nr, 0U, &xfer, (uint32_t)sizeof(xfer), false);
                uint32_t pcm_len = chain.w_bytes - (uint32_t)sizeof(st);
                if (xfer.stream_id == 1U) {
                    if (dev->u.snd.cap_budget_bytes >= pcm_len) dev->u.snd.cap_budget_bytes -= pcm_len;
                    else dev->u.snd.cap_budget_bytes = 0ULL;
                    for (uint32_t off = 0; off < pcm_len;) {
                        uint32_t chunk = (pcm_len - off < sizeof(pbuf)) ? (pcm_len - off) : (uint32_t)sizeof(pbuf);
                        pthread_mutex_lock(&dev->u.snd.cap_lock);
                        uint32_t avail = dev->u.snd.cap_count;
                        uint32_t got = (avail < chunk) ? avail : chunk;
                        if (got > 0U && dev->u.snd.cap_ring) {
                            uint32_t head_pos = dev->u.snd.cap_head;
                            uint32_t first = SND_CAP_RING_SZ - head_pos;
                            if (first > got) first = got;
                            memcpy(pbuf, dev->u.snd.cap_ring + head_pos, first);
                            if (got > first) memcpy(pbuf + first, dev->u.snd.cap_ring, got - first);
                            dev->u.snd.cap_head = (head_pos + got) & (SND_CAP_RING_SZ - 1U);
                            dev->u.snd.cap_count = avail - got;
                        }
                        pthread_mutex_unlock(&dev->u.snd.cap_lock);
                        if (got < chunk) memset(pbuf + got, 0, chunk - got);
                        vphone_pci_int_iov_copy(chain.w, chain.nw, off, pbuf, chunk, true);
                        off += chunk;
                    }
                    st.status = SND_S_OK;
                    wlen = pcm_len + (uint32_t)sizeof(st);
                } else {
                    st.status = SND_S_BAD_MSG;
                    wlen = (uint32_t)sizeof(st);
                }
                vphone_pci_int_iov_copy(chain.w, chain.nw, pcm_len, &st, (uint32_t)sizeof(st), true);
            }
            vphone_pci_int_vq_push(dev->bus, rxq, head, wlen, &notify);
        }
        if (notify) vphone_pci_int_dev_prepare_irq_locked(dev, rxq->msix_vector, 1U, &irq);
        if (irq.fire) {
            pthread_mutex_unlock(&dev->lock);
            vphone_pci_int_dispatch_irqs(dev->bus, &irq, 1U);
            pthread_mutex_lock(&dev->lock);
        }
        if (!dev->u.snd.stop &&
            !atomic_load_explicit(&dev->bus->quiesce_req, memory_order_acquire) &&
            dev->u.snd.streams[1].running) {
            struct timespec rel = { .tv_sec = 0, .tv_nsec = 5000000L };
            pthread_cond_timedwait_relative_np(&dev->u.snd.cap_cv, &dev->lock, &rel);
        }
        pthread_mutex_unlock(&dev->lock);
    }
    return NULL;
}

void vphone_pci_int_snd_handle_controlq_locked(vphone_pci_dev_t *dev, pending_irq_t *irqs, uint32_t *nirq,
                                              uint32_t max_irqs, snd_aq_ctx_t **dispose_aq) {
    virtq_t *cq = &dev->vqs[0]; uint16_t head = 0; vq_chain_t chain; bool notify = false;
    while (vphone_pci_int_vq_pop(dev->bus, cq, &head, &chain)) {
        uint32_t wlen = 0U;
        struct virtio_snd_hdr resp = { .code = SND_S_BAD_MSG };
        if (chain.r_bytes >= sizeof(struct virtio_snd_hdr) && chain.w_bytes >= sizeof(resp)) {
            struct virtio_snd_hdr req;
            vphone_pci_int_iov_copy(chain.r, chain.nr, 0U, &req, (uint32_t)sizeof(req), false);
            wlen = (uint32_t)sizeof(resp);
            switch (req.code) {
            case SND_R_JACK_INFO:
            case SND_R_PCM_INFO:
            case SND_R_CHMAP_INFO: {
                if (chain.r_bytes < sizeof(struct virtio_snd_query_info)) break;
                struct virtio_snd_query_info q;
                vphone_pci_int_iov_copy(chain.r, chain.nr, 0U, &q, (uint32_t)sizeof(q), false);
                uint32_t elem_sz = (req.code == SND_R_PCM_INFO) ? (uint32_t)sizeof(struct virtio_snd_pcm_info)
                                 : (req.code == SND_R_JACK_INFO) ? (uint32_t)sizeof(struct virtio_snd_jack_info)
                                 : (uint32_t)sizeof(struct virtio_snd_chmap_info);
                uint32_t total_items = (req.code == SND_R_PCM_INFO) ? dev->u.snd.cfg.streams
                                     : (req.code == SND_R_JACK_INFO) ? dev->u.snd.cfg.jacks
                                     : dev->u.snd.cfg.chmaps;
                if (q.count == 0U || q.start_id > total_items || q.count > total_items - q.start_id ||
                    q.size < elem_sz || chain.w_bytes < sizeof(resp) + (uint64_t)q.count * q.size) break;
                resp.code = SND_S_OK;
                vphone_pci_int_iov_copy(chain.w, chain.nw, 0U, &resp, (uint32_t)sizeof(resp), true);
                for (uint32_t i = 0; i < q.count; i++) {
                    uint32_t id = q.start_id + i;
                    uint32_t woff = (uint32_t)sizeof(resp) + i * q.size;
                    if (req.code == SND_R_JACK_INFO) {
                        struct virtio_snd_jack_info ji;
                        memset(&ji, 0, sizeof(ji));
                        ji.hda_fn_nid = id;
                        ji.connected = 1U;
                        vphone_pci_int_iov_copy(chain.w, chain.nw, woff, &ji, (uint32_t)sizeof(ji), true);
                    } else if (req.code == SND_R_PCM_INFO) {
                        struct virtio_snd_pcm_info pi;
                        memset(&pi, 0, sizeof(pi));
                        pi.hda_fn_nid = id;
                        pi.formats      = (1ULL << SND_PCM_FMT_S16);
                        pi.rates        = (1ULL << SND_PCM_RATE_48000);
                        pi.direction    = (id == 0U) ? SND_D_OUTPUT : SND_D_INPUT;
                        pi.channels_min = (id == 0U) ? 2U : 1U;
                        pi.channels_max = 2U;
                        vphone_pci_int_iov_copy(chain.w, chain.nw, woff, &pi, (uint32_t)sizeof(pi), true);
                    } else {
                        struct virtio_snd_chmap_info ci;
                        memset(&ci, 0, sizeof(ci));
                        ci.hda_fn_nid = id;
                        ci.direction    = (id == 0U) ? SND_D_OUTPUT : SND_D_INPUT;
                        ci.channels     = 2U;
                        ci.positions[0] = SND_CHMAP_FL;
                        ci.positions[1] = SND_CHMAP_FR;
                        vphone_pci_int_iov_copy(chain.w, chain.nw, woff, &ci, (uint32_t)sizeof(ci), true);
                    }
                }
                wlen = (uint32_t)sizeof(resp) + q.count * q.size;
                goto push_done;
            }
            case SND_R_PCM_SET_PARAMS: {
                if (chain.r_bytes < sizeof(struct virtio_snd_pcm_set_params)) break;
                struct virtio_snd_pcm_set_params p;
                vphone_pci_int_iov_copy(chain.r, chain.nr, 0U, &p, (uint32_t)sizeof(p), false);
                if (p.hdr.stream_id >= dev->u.snd.cfg.streams) break;
                snd_stream_state_t *st = &dev->u.snd.streams[p.hdr.stream_id];
                st->buffer_bytes = p.buffer_bytes;
                st->period_bytes = p.period_bytes;
                st->channels     = p.channels ? p.channels : 2U;
                st->format       = p.format;
                st->rate         = p.rate;
                resp.code = SND_S_OK;
                break;
            }
            case SND_R_PCM_PREPARE: {
                if (chain.r_bytes < sizeof(struct virtio_snd_pcm_hdr)) break;
                struct virtio_snd_pcm_hdr ph;
                vphone_pci_int_iov_copy(chain.r, chain.nr, 0U, &ph, (uint32_t)sizeof(ph), false);
                if (ph.stream_id < dev->u.snd.cfg.streams) resp.code = SND_S_OK;
                break;
            }
            case SND_R_PCM_START: {
                if (chain.r_bytes < sizeof(struct virtio_snd_pcm_hdr)) break;
                struct virtio_snd_pcm_hdr ph;
                vphone_pci_int_iov_copy(chain.r, chain.nr, 0U, &ph, (uint32_t)sizeof(ph), false);
                if (ph.stream_id == 0U) {
                    snd_stream_state_t *st = &dev->u.snd.streams[0];
                    if (!dev->u.snd.out_aq) {
                        dev->u.snd.out_aq = snd_aq_open(st->format, st->rate, st->channels);
                    }
                    st->running = true;
                    resp.code = SND_S_OK;
                } else if (ph.stream_id == 1U && dev->u.snd.cfg.streams > 1U) {
                    snd_stream_state_t *st = &dev->u.snd.streams[1];
                    pthread_mutex_lock(&dev->u.snd.cap_lock);
                    dev->u.snd.cap_head = dev->u.snd.cap_tail = dev->u.snd.cap_count = 0U;
                    pthread_mutex_unlock(&dev->u.snd.cap_lock);
                    dev->u.snd.cap_last_ns = snd_mono_ns();
                    dev->u.snd.cap_budget_rem_ns = 0ULL;
                    dev->u.snd.cap_budget_bytes = 0ULL;
                    if (!dev->u.snd.headless && !dev->u.snd.in_aq) {
                        dev->u.snd.in_aq = snd_aq_open_input(st->format, st->rate, st->channels, dev);
                    }
                    st->running = true;
                    pthread_cond_signal(&dev->u.snd.cap_cv);
                    resp.code = SND_S_OK;
                }
                break;
            }
            case SND_R_PCM_STOP:
            case SND_R_PCM_RELEASE: {
                if (chain.r_bytes < sizeof(struct virtio_snd_pcm_hdr)) break;
                struct virtio_snd_pcm_hdr ph;
                vphone_pci_int_iov_copy(chain.r, chain.nr, 0U, &ph, (uint32_t)sizeof(ph), false);
                if (ph.stream_id == 0U) {
                    dev->u.snd.streams[0].running = false;
                    if (dev->u.snd.out_aq) {
                        dev->u.snd.out_aq->next = *dispose_aq;
                        *dispose_aq = dev->u.snd.out_aq;
                        dev->u.snd.out_aq = NULL;
                    }
                    resp.code = SND_S_OK;
                } else if (ph.stream_id == 1U && dev->u.snd.cfg.streams > 1U) {
                    dev->u.snd.streams[1].running = false;
                    if (dev->u.snd.in_aq) {
                        dev->u.snd.in_aq->next = *dispose_aq;
                        *dispose_aq = dev->u.snd.in_aq;
                        dev->u.snd.in_aq = NULL;
                    }
                    pending_irq_t rx_irq = {0};
                    snd_drain_rxq_locked(dev, &rx_irq);
                    if (rx_irq.fire && *nirq < max_irqs) irqs[(*nirq)++] = rx_irq;
                    pthread_cond_signal(&dev->u.snd.cap_cv);
                    resp.code = SND_S_OK;
                }
                break;
            }
            default:
                resp.code = SND_S_NOT_SUPP;
                break;
            }
            vphone_pci_int_iov_copy(chain.w, chain.nw, 0U, &resp, (uint32_t)sizeof(resp), true);
        }
push_done:
        vphone_pci_int_vq_push(dev->bus, cq, head, wlen, &notify);
    }
    if (notify && *nirq < max_irqs) {
        pending_irq_t cq_irq = {0};
        vphone_pci_int_dev_prepare_irq_locked(dev, cq->msix_vector, 1U, &cq_irq);
        if (cq_irq.fire) irqs[(*nirq)++] = cq_irq;
    }
}

void vphone_pci_int_snd_handle_txq_locked(vphone_pci_dev_t *dev, pending_irq_t *irq) {
    virtq_t *txq = &dev->vqs[2]; uint16_t head = 0; vq_chain_t chain; bool notify = false;
    while (vphone_pci_int_vq_pop(dev->bus, txq, &head, &chain)) {
        struct virtio_snd_pcm_status st = { .status = SND_S_BAD_MSG, .latency_bytes = 0U };
        uint32_t wlen = 0U;
        if (chain.r_bytes >= sizeof(struct virtio_snd_pcm_xfer) && chain.w_bytes >= sizeof(st)) {
            struct virtio_snd_pcm_xfer xfer;
            vphone_pci_int_iov_copy(chain.r, chain.nr, 0U, &xfer, (uint32_t)sizeof(xfer), false);
            if (xfer.stream_id == 0U) {
                uint32_t pcm_len = chain.r_bytes - (uint32_t)sizeof(xfer);
                if (pcm_len > 0U && dev->u.snd.out_aq) {
                    snd_aq_enqueue_chain(dev->u.snd.out_aq, &chain, (uint32_t)sizeof(xfer), pcm_len);
                }
                st.status = SND_S_OK;
            }
            vphone_pci_int_iov_copy(chain.w, chain.nw, 0U, &st, (uint32_t)sizeof(st), true);
            wlen = (uint32_t)sizeof(st);
        }
        vphone_pci_int_vq_push(dev->bus, txq, head, wlen, &notify);
    }
    if (notify) vphone_pci_int_dev_prepare_irq_locked(dev, txq->msix_vector, 1U, irq);
}

void vphone_pci_int_snd_handle_rxq_locked(vphone_pci_dev_t *dev, pending_irq_t *irq) {
    (void)irq;
    if (dev->u.snd.streams[1].running) {
        pthread_cond_signal(&dev->u.snd.cap_cv);
    }
}

int vphone_pci_attach_snd_ex(vphone_pci_bus_t *bus, bool headless) {
    if (!bus) return -1;
    vphone_pci_int_dev_init_common(bus, 7U, DEV_KIND_SND, VIRTIO_DEV_SND, VIRTIO_SUB_SND, VIRTIO_CLASS_SND,
                                   0x500c0000U, 0x500d0000U, VPHONE_GICM_SPI_BASE + 6U, 4U, VIRTIO_F_VERSION_1);
    vphone_pci_dev_t *dev = &bus->slots[7];
    dev->u.snd.headless = headless;
    dev->u.snd.cfg.jacks   = 2U;
    dev->u.snd.cfg.streams = 2U;
    dev->u.snd.cfg.chmaps  = 2U;
    for (int i = 0; i < 2; i++) {
        dev->u.snd.streams[i].channels     = 2U;
        dev->u.snd.streams[i].format       = SND_PCM_FMT_S16;
        dev->u.snd.streams[i].rate         = SND_PCM_RATE_48000;
        dev->u.snd.streams[i].period_bytes = 4096U;
        dev->u.snd.streams[i].buffer_bytes = 16384U;
    }
    dev->dev_cfg     = &dev->u.snd.cfg;
    dev->dev_cfg_len = sizeof(dev->u.snd.cfg);
    dev->u.snd.cap_ring = calloc(1U, SND_CAP_RING_SZ);
    if (!dev->u.snd.cap_ring) {
        dev->attached = false;
        pthread_mutex_destroy(&dev->lock);
        return -1;
    }
    pthread_mutex_init(&dev->u.snd.cap_lock, NULL);
    pthread_cond_init(&dev->u.snd.cap_cv, NULL);
    if (pthread_create(&dev->u.snd.cap_thread, NULL, snd_cap_worker_main, dev) == 0) {
        dev->u.snd.cap_thread_running = true;
    }
    return 0;
}

int vphone_pci_attach_snd(vphone_pci_bus_t *bus) {
    return vphone_pci_attach_snd_ex(bus, false);
}

void vphone_pci_int_snd_restore_queues(vphone_pci_dev_t *d) {
    if (!d) return;
    if (d->u.snd.streams[0].running && !d->u.snd.out_aq) {
        d->u.snd.out_aq = snd_aq_open(d->u.snd.streams[0].format, d->u.snd.streams[0].rate, d->u.snd.streams[0].channels);
    }
    if (d->u.snd.streams[1].running) {
        if (!d->u.snd.headless && !d->u.snd.in_aq) {
            d->u.snd.in_aq = snd_aq_open_input(d->u.snd.streams[1].format, d->u.snd.streams[1].rate, d->u.snd.streams[1].channels, d);
        }
        pthread_cond_broadcast(&d->u.snd.cap_cv);
    }
}
