#include "vphone_hv_periph.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* ARM PrimeCell PL061 GPIO Controller (0x20060000..0x20061000, SPI 37) */
static const uint8_t k_pl061_id[8] = {
    0x61U, 0x10U, 0x04U, 0x00U, 0x0dU, 0xf0U, 0x05U, 0xb1U,
};

struct vphone_pl061 {
    pthread_mutex_t lock;
    vphone_spi_fn   spi_cb;
    void           *spi_ctx;
    uint8_t         data;      /* Output data latch */
    uint8_t         in;        /* External input pin state */
    uint8_t         dir;       /* 0 = input, 1 = output */
    uint8_t         is;        /* Interrupt sense: 0 = edge, 1 = level */
    uint8_t         ibe;       /* Interrupt both edges */
    uint8_t         iev;       /* Interrupt event: 0 = falling/low, 1 = rising/high */
    uint8_t         ie;        /* Interrupt mask/enable */
    uint8_t         ris;       /* Raw interrupt status */
    uint8_t         afsel;     /* Alternate function select */
    bool            irq_level; /* Current asserted SPI level */
};

static inline uint8_t pl061_effective_pins_locked(const vphone_pl061_t *g) {
    return (uint8_t)((g->data & g->dir) | (g->in & (uint8_t)~g->dir));
}

static bool pl061_eval_irq_locked(vphone_pl061_t *g, uint8_t prev_eff, bool *out_level) {
    uint8_t cur_eff = pl061_effective_pins_locked(g);
    uint8_t changed = (uint8_t)(prev_eff ^ cur_eff);
    uint8_t rising  = (uint8_t)(changed & cur_eff);
    uint8_t falling = (uint8_t)(changed & prev_eff);

    /* Edge-sensitive bits latch on matching transitions. */
    uint8_t edge_mask = (uint8_t)~g->is;
    uint8_t edge_trig = (uint8_t)(edge_mask &
        ((g->ibe & changed) |
         ((uint8_t)~g->ibe & ((g->iev & rising) | ((uint8_t)~g->iev & falling)))));
    uint8_t edge_ris = (uint8_t)((g->ris & edge_mask) | edge_trig);

    /* Level-sensitive bits continuously track whether pin level matches GPIOIEV. */
    uint8_t level_ris = (uint8_t)(g->is & (uint8_t)~(cur_eff ^ g->iev));
    g->ris = (uint8_t)(edge_ris | level_ris);

    bool new_level = ((g->ris & g->ie) != 0U);
    if (new_level != g->irq_level) {
        g->irq_level = new_level;
        *out_level = new_level;
        return true;
    }
    return false;
}

vphone_pl061_t *vphone_pl061_create(vphone_spi_fn spi_cb, void *spi_ctx) {
    vphone_pl061_t *g = calloc(1, sizeof(*g));
    if (!g) return NULL;
    pthread_mutex_init(&g->lock, NULL);
    g->spi_cb = spi_cb;
    g->spi_ctx = spi_ctx;
    return g;
}

void vphone_pl061_destroy(vphone_pl061_t *g) {
    if (!g) return;
    pthread_mutex_destroy(&g->lock);
    free(g);
}

uint64_t vphone_pl061_read(vphone_pl061_t *g, uint64_t off) {
    if (!g) return 0ULL;
    uint64_t val = 0ULL;
    pthread_mutex_lock(&g->lock);
    if (off < 0x400ULL) {
        uint8_t mask = (uint8_t)((off >> 2) & 0xffU);
        val = (uint64_t)(pl061_effective_pins_locked(g) & mask);
    } else if (off >= 0xfe0ULL && off < 0x1000ULL && ((off & 3ULL) == 0ULL)) {
        val = k_pl061_id[(off - 0xfe0ULL) >> 2];
    } else {
        switch (off) {
        case 0x400ULL: val = g->dir; break;
        case 0x404ULL: val = g->is; break;
        case 0x408ULL: val = g->ibe; break;
        case 0x40cULL: val = g->iev; break;
        case 0x410ULL: val = g->ie; break;
        case 0x414ULL: val = g->ris; break;
        case 0x418ULL: val = (uint8_t)(g->ris & g->ie); break;
        case 0x420ULL: val = g->afsel; break;
        default:       val = 0ULL; break;
        }
    }
    pthread_mutex_unlock(&g->lock);
    return val;
}

void vphone_pl061_write(vphone_pl061_t *g, uint64_t off, uint64_t val) {
    if (!g) return;
    bool notify = false, level = false;
    vphone_spi_fn cb = NULL;
    void *ctx = NULL;
    uint8_t v8 = (uint8_t)(val & 0xffU);

    pthread_mutex_lock(&g->lock);
    uint8_t prev_eff = pl061_effective_pins_locked(g);
    if (off < 0x400ULL) {
        uint8_t mask = (uint8_t)((off >> 2) & 0xffU);
        g->data = (uint8_t)((g->data & (uint8_t)~mask) | (v8 & mask));
        notify = pl061_eval_irq_locked(g, prev_eff, &level);
    } else {
        switch (off) {
        case 0x400ULL:
            g->dir = v8;
            notify = pl061_eval_irq_locked(g, prev_eff, &level);
            break;
        case 0x404ULL:
            g->is = v8;
            notify = pl061_eval_irq_locked(g, prev_eff, &level);
            break;
        case 0x408ULL:
            g->ibe = v8;
            notify = pl061_eval_irq_locked(g, prev_eff, &level);
            break;
        case 0x40cULL:
            g->iev = v8;
            notify = pl061_eval_irq_locked(g, prev_eff, &level);
            break;
        case 0x410ULL:
            g->ie = v8;
            notify = pl061_eval_irq_locked(g, prev_eff, &level);
            break;
        case 0x41cULL: /* GPIOIC: clear edge-triggered raw interrupt bits */
            g->ris &= (uint8_t)~(v8 & (uint8_t)~g->is);
            notify = pl061_eval_irq_locked(g, prev_eff, &level);
            break;
        case 0x420ULL:
            g->afsel = v8;
            break;
        default:
            break;
        }
    }
    cb = g->spi_cb;
    ctx = g->spi_ctx;
    pthread_mutex_unlock(&g->lock);

    if (notify && cb) cb(VPHONE_SPI_PL061, level, ctx);
}

void vphone_pl061_set_pin(vphone_pl061_t *g, uint8_t pin, bool high) {
    if (!g || pin >= 8U) return;
    bool notify = false, level = false;
    vphone_spi_fn cb = NULL;
    void *ctx = NULL;

    pthread_mutex_lock(&g->lock);
    uint8_t prev_eff = pl061_effective_pins_locked(g);
    uint8_t bit = (uint8_t)(1U << pin);
    if (high) g->in |= bit;
    else      g->in &= (uint8_t)~bit;
    notify = pl061_eval_irq_locked(g, prev_eff, &level);
    cb = g->spi_cb;
    ctx = g->spi_ctx;
    pthread_mutex_unlock(&g->lock);

    if (notify && cb) cb(VPHONE_SPI_PL061, level, ctx);
}

/* pvpanic MMIO device (0x20070000..0x20070010) */
uint64_t vphone_pvpanic_read(uint64_t off) {
    return (off == 0ULL) ? 0x1ULL : 0ULL;
}

void vphone_pvpanic_write(uint64_t off, uint64_t val) {
    (void)off;
    fprintf(stderr, "[VMM] pvpanic event: 0x%llx\n", (unsigned long long)val);
    fflush(stderr);
}
