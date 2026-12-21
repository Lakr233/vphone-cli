/*
 * vphoned_benchmark.m — Native In-Guest Geekbench 6 + 3DMark-Class Benchmark Suite
 *
 * Pure Objective-C / C11 / ARM64 NEON / CommonCrypto / Metal (runtime-loaded).
 * Zero Python, zero third-party dependencies. Runs both inside vphoned
 * (benchmark.run RPC) and as a standalone iOS/iPadOS CLI (-DVPHONE_GUEST_BENCH_MAIN).
 */

#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonCryptor.h>
#import <CommonCrypto/CommonDigest.h>
#import <Metal/Metal.h>

#include "vphoned_benchmark.h"

#include <arm_neon.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <mach/mach_time.h>
#include <math.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/sysctl.h>
#include <unistd.h>

static double vp_ticks_to_sec(uint64_t ticks) {
    static mach_timebase_info_data_t tb = {0, 0};
    if (tb.denom == 0U) {
        if (mach_timebase_info(&tb) != KERN_SUCCESS || tb.denom == 0U) {
            tb.numer = 125U;
            tb.denom = 3U;
        }
    }
    return ((double)ticks * (double)tb.numer / (double)tb.denom) / 1e9;
}

static NSString *vp_sysctl_str(const char *name) {
    size_t len = 0;
    if (sysctlbyname(name, NULL, &len, NULL, 0) != 0 || len == 0) return @"unknown";
    char *buf = calloc(1, len + 1);
    if (!buf) return @"unknown";
    NSString *s = @"unknown";
    if (sysctlbyname(name, buf, &len, NULL, 0) == 0) {
        s = [NSString stringWithUTF8String:buf] ?: @"unknown";
    }
    free(buf);
    return s;
}

static uint64_t vp_sysctl_u64(const char *name) {
    uint64_t v = 0;
    size_t sz = sizeof(v);
    if (sysctlbyname(name, &v, &sz, NULL, 0) == 0) return v;
    uint32_t v32 = 0;
    sz = sizeof(v32);
    if (sysctlbyname(name, &v32, &sz, NULL, 0) == 0) return (uint64_t)v32;
    return 0ULL;
}

/* ==================== 1. CPU Integer & Crypto Kernels ==================== */

static double bench_aes128_ctr_mibs(size_t total_mb) {
    const size_t chunk = 1024U * 1024U;
    uint8_t *in_buf = malloc(chunk);
    uint8_t *out_buf = malloc(chunk);
    if (!in_buf || !out_buf) { free(in_buf); free(out_buf); return 0.0; }
    for (size_t i = 0; i < chunk; i++) in_buf[i] = (uint8_t)((i * 131U + 17U) & 0xffU);
    uint8_t key[16] = { 0x2b,0x7e,0x15,0x16,0x28,0xae,0xd2,0xa6,0xab,0xf7,0x15,0x88,0x09,0xcf,0x4f,0x3c };
    uint8_t iv[16]  = { 0xf0,0xf1,0xf2,0xf3,0xf4,0xf5,0xf6,0xf7,0xf8,0xf9,0xfa,0xfb,0xfc,0xfd,0xfe,0xff };

    CCCryptorRef cr = NULL;
    if (CCCryptorCreateWithMode(kCCEncrypt, kCCModeCTR, kCCAlgorithmAES128,
                                ccNoPadding, iv, key, sizeof(key),
                                NULL, 0, 0, kCCModeOptionCTR_BE, &cr) != kCCSuccess) {
        free(in_buf); free(out_buf);
        return 0.0;
    }
    size_t moved = 0;
    uint64_t t0 = mach_absolute_time();
    for (size_t i = 0; i < total_mb; i++) {
        (void)CCCryptorUpdate(cr, in_buf, chunk, out_buf, chunk, &moved);
    }
    uint64_t t1 = mach_absolute_time();
    CCCryptorRelease(cr);
    volatile uint8_t sink = out_buf[0]; (void)sink;
    free(in_buf); free(out_buf);
    double sec = vp_ticks_to_sec(t1 - t0);
    return (sec > 0.0) ? ((double)total_mb / sec) : 0.0;
}

static double bench_sha256_mibs(size_t total_mb) {
    const size_t chunk = 1024U * 1024U;
    uint8_t *buf = malloc(chunk);
    if (!buf) return 0.0;
    for (size_t i = 0; i < chunk; i++) buf[i] = (uint8_t)((i * 73U + 9U) & 0xffU);
    uint8_t dig[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_CTX ctx;
    uint64_t t0 = mach_absolute_time();
    CC_SHA256_Init(&ctx);
    for (size_t i = 0; i < total_mb; i++) {
        CC_SHA256_Update(&ctx, buf, (CC_LONG)chunk);
    }
    CC_SHA256_Final(dig, &ctx);
    uint64_t t1 = mach_absolute_time();
    volatile uint8_t sink = dig[0]; (void)sink;
    free(buf);
    double sec = vp_ticks_to_sec(t1 - t0);
    return (sec > 0.0) ? ((double)total_mb / sec) : 0.0;
}

/* Fast self-contained LZ4-style hash-table block compressor (zero external deps). */
static size_t lz_fast_compress(const uint8_t *src, size_t len, uint8_t *dst) {
    uint32_t ht[4096];
    memset(ht, 0, sizeof(ht));
    size_t ip = 0, op = 0;
    while (ip + 8 < len) {
        uint32_t v = 0;
        memcpy(&v, src + ip, 4);
        uint32_t h = (v * 2654435761U) >> 20;
        uint32_t ref = ht[h];
        ht[h] = (uint32_t)ip;
        uint32_t rv = 0;
        if (ref < ip && ip - ref < 65535U) memcpy(&rv, src + ref, 4);
        if (ref < ip && ip - ref < 65535U && rv == v) {
            size_t m = 4;
            while (ip + m < len && m < 255U && src[ref + m] == src[ip + m]) m++;
            uint16_t dist = (uint16_t)(ip - ref);
            dst[op++] = 0xffU;
            dst[op++] = (uint8_t)(dist & 0xffU);
            dst[op++] = (uint8_t)(dist >> 8);
            dst[op++] = (uint8_t)m;
            ip += m;
        } else {
            dst[op++] = src[ip++];
        }
    }
    while (ip < len) dst[op++] = src[ip++];
    return op;
}

static double bench_lz_mibs(size_t passes) {
    const size_t sz = 1024U * 1024U;
    uint8_t *src = malloc(sz);
    uint8_t *dst = malloc(sz * 2U);
    if (!src || !dst) { free(src); free(dst); return 0.0; }
    /* Semi-structured text-like corpus */
    for (size_t i = 0; i < sz; i++) {
        src[i] = (uint8_t)(((i & 63U) < 48U) ? ('a' + ((i * 7U + (i >> 6)) % 26U)) : ((i * 13U) & 0x7fU));
    }
    size_t out_tot = 0;
    uint64_t t0 = mach_absolute_time();
    for (size_t p = 0; p < passes; p++) {
        out_tot += lz_fast_compress(src, sz, dst);
    }
    uint64_t t1 = mach_absolute_time();
    volatile size_t sink = out_tot; (void)sink;
    free(src); free(dst);
    double sec = vp_ticks_to_sec(t1 - t0);
    return (sec > 0.0) ? ((double)passes / sec) : 0.0;
}

static int cmp_u32(const void *a, const void *b) {
    uint32_t x = *(const uint32_t *)a, y = *(const uint32_t *)b;
    return (x > y) - (x < y);
}

static double bench_sort_mkeys_s(size_t nkeys, size_t rounds) {
    uint32_t *arr = malloc(nkeys * sizeof(uint32_t));
    if (!arr) return 0.0;
    uint64_t t0 = mach_absolute_time();
    uint64_t sink = 0;
    for (size_t r = 0; r < rounds; r++) {
        uint32_t s = (uint32_t)(0x9e3779b9U ^ (uint32_t)r);
        for (size_t i = 0; i < nkeys; i++) {
            s ^= s << 13; s ^= s >> 17; s ^= s << 5;
            arr[i] = s;
        }
        qsort(arr, nkeys, sizeof(uint32_t), cmp_u32);
        sink += arr[nkeys >> 1];
    }
    uint64_t t1 = mach_absolute_time();
    volatile uint64_t vs = sink; (void)vs;
    free(arr);
    double sec = vp_ticks_to_sec(t1 - t0);
    return (sec > 0.0) ? (((double)nkeys * (double)rounds / 1e6) / sec) : 0.0;
}

/* ==================== 2. CPU Floating-Point & NEON SIMD Kernels ==================== */

static double bench_neon_gemm_gflops(size_t N, size_t reps) {
    float *A = aligned_alloc(64, N * N * sizeof(float));
    float *B = aligned_alloc(64, N * N * sizeof(float));
    float *C = aligned_alloc(64, N * N * sizeof(float));
    if (!A || !B || !C) { free(A); free(B); free(C); return 0.0; }
    for (size_t i = 0; i < N * N; i++) {
        A[i] = (float)((i % 97U) + 1U) * 0.01f;
        B[i] = (float)((i % 89U) + 1U) * 0.01f;
        C[i] = 0.0f;
    }
    uint64_t t0 = mach_absolute_time();
    for (size_t r = 0; r < reps; r++) {
        for (size_t i = 0; i < N; i += 4) {
            for (size_t j = 0; j < N; j += 4) {
                float32x4_t c0 = vdupq_n_f32(0.0f);
                float32x4_t c1 = vdupq_n_f32(0.0f);
                float32x4_t c2 = vdupq_n_f32(0.0f);
                float32x4_t c3 = vdupq_n_f32(0.0f);
                const float *a0 = A + (i + 0) * N;
                const float *a1 = A + (i + 1) * N;
                const float *a2 = A + (i + 2) * N;
                const float *a3 = A + (i + 3) * N;
                for (size_t k = 0; k < N; k++) {
                    float32x4_t bv = vld1q_f32(B + k * N + j);
                    c0 = vfmaq_n_f32(c0, bv, a0[k]);
                    c1 = vfmaq_n_f32(c1, bv, a1[k]);
                    c2 = vfmaq_n_f32(c2, bv, a2[k]);
                    c3 = vfmaq_n_f32(c3, bv, a3[k]);
                }
                vst1q_f32(C + (i + 0) * N + j, c0);
                vst1q_f32(C + (i + 1) * N + j, c1);
                vst1q_f32(C + (i + 2) * N + j, c2);
                vst1q_f32(C + (i + 3) * N + j, c3);
            }
        }
    }
    uint64_t t1 = mach_absolute_time();
    volatile float sink = C[0]; (void)sink;
    free(A); free(B); free(C);
    double sec = vp_ticks_to_sec(t1 - t0);
    double flops = 2.0 * (double)N * (double)N * (double)N * (double)reps;
    return (sec > 0.0) ? ((flops / 1e9) / sec) : 0.0;
}

static double bench_fft_mflops(size_t N, size_t reps) {
    float *re = malloc(N * sizeof(float));
    float *im = malloc(N * sizeof(float));
    if (!re || !im) { free(re); free(im); return 0.0; }
    for (size_t i = 0; i < N; i++) {
        re[i] = sinf((float)i * 0.01f);
        im[i] = cosf((float)i * 0.01f);
    }
    uint64_t t0 = mach_absolute_time();
    for (size_t r = 0; r < reps; r++) {
        /* Bit-reversal */
        for (size_t i = 1, j = 0; i < N; i++) {
            size_t bit = N >> 1;
            for (; j & bit; bit >>= 1) j ^= bit;
            j ^= bit;
            if (i < j) {
                float tr = re[i]; re[i] = re[j]; re[j] = tr;
                float ti = im[i]; im[i] = im[j]; im[j] = ti;
            }
        }
        /* Cooley-Tukey butterflies */
        for (size_t len = 2; len <= N; len <<= 1) {
            float ang = -2.0f * (float)M_PI / (float)len;
            float wlen_r = cosf(ang), wlen_i = sinf(ang);
            for (size_t i = 0; i < N; i += len) {
                float wr = 1.0f, wi = 0.0f;
                size_t half = len >> 1;
                for (size_t j = 0; j < half; j++) {
                    float ur = re[i + j], ui = im[i + j];
                    float vr = re[i + j + half] * wr - im[i + j + half] * wi;
                    float vi = re[i + j + half] * wi + im[i + j + half] * wr;
                    re[i + j] = ur + vr; im[i + j] = ui + vi;
                    re[i + j + half] = ur - vr; im[i + j + half] = ui - vi;
                    float nwr = wr * wlen_r - wi * wlen_i;
                    wi = wr * wlen_i + wi * wlen_r;
                    wr = nwr;
                }
            }
        }
    }
    uint64_t t1 = mach_absolute_time();
    volatile float sink = re[0]; (void)sink;
    free(re); free(im);
    double sec = vp_ticks_to_sec(t1 - t0);
    double flops = 5.0 * (double)N * log2((double)N) * (double)reps;
    return (sec > 0.0) ? ((flops / 1e6) / sec) : 0.0;
}

static double bench_raytrace_mrays_s(size_t nrays) {
    const int nsph = 16;
    float sx[16], sy[16], sz[16], sr2[16];
    for (int i = 0; i < nsph; i++) {
        sx[i] = (float)(i % 4) * 1.5f - 2.25f;
        sy[i] = (float)(i / 4) * 1.5f - 2.25f;
        sz[i] = 4.0f + (float)(i & 3) * 0.7f;
        sr2[i] = 0.49f;
    }
    float acc = 0.0f;
    uint64_t t0 = mach_absolute_time();
    for (size_t r = 0; r < nrays; r++) {
        float dx = ((float)(r & 255U) - 128.0f) * 0.006f;
        float dy = ((float)((r >> 8) & 255U) - 128.0f) * 0.006f;
        float dz = 1.0f;
        float inv = 1.0f / sqrtf(dx * dx + dy * dy + dz * dz);
        dx *= inv; dy *= inv; dz *= inv;
        float best = 1e9f;
        for (int s = 0; s < nsph; s++) {
            float ocx = -sx[s], ocy = -sy[s], ocz = -sz[s];
            float b = ocx * dx + ocy * dy + ocz * dz;
            float c = ocx * ocx + ocy * ocy + ocz * ocz - sr2[s];
            float disc = b * b - c;
            if (disc > 0.0f) {
                float t = -b - sqrtf(disc);
                if (t > 0.0f && t < best) best = t;
            }
        }
        acc += (best < 1e8f) ? best : 0.0f;
    }
    uint64_t t1 = mach_absolute_time();
    volatile float sink = acc; (void)sink;
    double sec = vp_ticks_to_sec(t1 - t0);
    return (sec > 0.0) ? (((double)nrays / 1e6) / sec) : 0.0;
}

/* ==================== 3. Memory Subsystem ==================== */

static void bench_memory(size_t stream_mb, double *out_bw_gibs, double *out_lat_ns) {
    *out_bw_gibs = 0.0;
    *out_lat_ns = 0.0;
    size_t bytes = stream_mb * 1024U * 1024U;
    uint8_t *a = aligned_alloc(64, bytes);
    uint8_t *b = aligned_alloc(64, bytes);
    if (a && b) {
        memset(a, 0x5a, bytes);
        memset(b, 0xa5, bytes);
        const int passes = 6;
        uint64_t t0 = mach_absolute_time();
        for (int p = 0; p < passes; p++) {
            memcpy(b, a, bytes);
            a[p] ^= b[p];
        }
        uint64_t t1 = mach_absolute_time();
        double sec = vp_ticks_to_sec(t1 - t0);
        if (sec > 0.0) {
            /* 2x bytes moved (read + write) per memcpy */
            *out_bw_gibs = ((double)passes * 2.0 * (double)bytes / (1024.0 * 1024.0 * 1024.0)) / sec;
        }
    }
    free(a); free(b);

    /* 16 MiB pointer-chase latency (cache-line stride 64B = 262,144 nodes) */
    const size_t n = 262144U;
    uint32_t *next = aligned_alloc(64, n * sizeof(uint32_t));
    if (next) {
        /* Single full-period LCG cycle: stride 131071 is coprime to 2^18 */
        for (size_t i = 0; i < n; i++) next[i] = (uint32_t)((i + 131071U) & (n - 1U));
        uint32_t cur = 0;
        const size_t hops = 4000000U;
        uint64_t t0 = mach_absolute_time();
        for (size_t h = 0; h < hops; h++) cur = next[cur];
        uint64_t t1 = mach_absolute_time();
        volatile uint32_t sink = cur; (void)sink;
        *out_lat_ns = (vp_ticks_to_sec(t1 - t0) * 1e9) / (double)hops;
    }
    free(next);
}

/* ==================== 4. Metal GPU (3DMark-Class, Runtime Loaded) ==================== */

static NSString *const k_guest_metal_src = @""
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct VSOut { float4 pos [[position]]; float3 nrm; float3 wp; float2 uv; };\n"
"vertex VSOut pbr_vs(uint vid [[vertex_id]], uint iid [[instance_id]], constant float &t [[buffer(0)]]) {\n"
"    const float3 cube[36] = {\n"
"        {-1,-1, 1},{ 1,-1, 1},{ 1, 1, 1},{-1,-1, 1},{ 1, 1, 1},{-1, 1, 1},\n"
"        { 1,-1,-1},{-1,-1,-1},{-1, 1,-1},{ 1,-1,-1},{-1, 1,-1},{ 1, 1,-1},\n"
"        {-1, 1, 1},{ 1, 1, 1},{ 1, 1,-1},{-1, 1, 1},{ 1, 1,-1},{-1, 1,-1},\n"
"        {-1,-1,-1},{ 1,-1,-1},{ 1,-1, 1},{-1,-1,-1},{ 1,-1, 1},{-1,-1, 1},\n"
"        { 1,-1, 1},{ 1,-1,-1},{ 1, 1,-1},{ 1,-1, 1},{ 1, 1,-1},{ 1, 1, 1},\n"
"        {-1,-1,-1},{-1,-1, 1},{-1, 1, 1},{-1,-1,-1},{-1, 1, 1},{-1, 1,-1}\n"
"    };\n"
"    uint gx = iid & 31u; uint gy = (iid >> 5) & 31u;\n"
"    float3 p = cube[vid % 36u] * 0.045f;\n"
"    float a = t + float(iid) * 0.017f;\n"
"    float ca = cos(a), sa = sin(a);\n"
"    float3 rp = float3(p.x * ca - p.z * sa, p.y, p.x * sa + p.z * ca);\n"
"    float3 off = float3((float(gx) - 15.5f) * 0.062f, (float(gy) - 15.5f) * 0.062f, 0.35f + 0.25f * sin(a * 0.5f));\n"
"    VSOut o; float3 wp = rp + off; o.wp = wp; o.nrm = normalize(rp);\n"
"    o.uv = float2(float(gx) / 31.0f, float(gy) / 31.0f);\n"
"    o.pos = float4(wp.x / (0.6f + wp.z), wp.y / (0.6f + wp.z), clamp(wp.z * 0.5f, 0.01f, 0.99f), 1.0f);\n"
"    return o;\n"
"}\n"
"fragment float4 pbr_fs(VSOut in [[stage_in]], constant float &t [[buffer(0)]]) {\n"
"    float3 N = normalize(in.nrm);\n"
"    float3 V = normalize(float3(0.0f, 0.0f, -1.5f) - in.wp);\n"
"    float3 L0 = normalize(float3(sin(t), 0.7f, -cos(t)));\n"
"    float3 albedo = float3(0.25f + 0.65f * in.uv.x, 0.35f + 0.5f * in.uv.y, 0.75f - 0.4f * in.uv.x);\n"
"    float3 H = normalize(L0 + V);\n"
"    float ndl = max(dot(N, L0), 0.0f);\n"
"    float spec = pow(max(dot(N, H), 0.0f), 32.0f) * 0.6f;\n"
"    return float4(albedo * (0.1f + ndl) + float3(spec), 1.0f);\n"
"}\n"
"kernel void fp32_fma(device float4 *out [[buffer(0)]], constant uint &reps [[buffer(1)]], uint gid [[thread_position_in_grid]]) {\n"
"    float4 a = float4(1.0001f + float(gid & 63u) * 1e-4f, 1.0002f, 1.0003f, 1.0004f);\n"
"    float4 b = float4(0.9997f, 0.9998f, 0.9999f, 0.9996f);\n"
"    float4 c = float4(0.0003f, 0.0002f, 0.0001f, 0.0004f);\n"
"    float4 d = a;\n"
"    for (uint i = 0; i < reps; i++) {\n"
"        a = fma(a, b, c); d = fma(d, b, c);\n"
"        a = fma(a, b, c); d = fma(d, b, c);\n"
"        a = fma(a, b, c); d = fma(d, b, c);\n"
"        a = fma(a, b, c); d = fma(d, b, c);\n"
"    }\n"
"    out[gid] = a + d;\n"
"}\n";

static NSDictionary *bench_metal_gpu(BOOL isQuick) {
    void *h = dlopen("/System/Library/Frameworks/Metal.framework/Metal", RTLD_LAZY);
    if (!h) return @{ @"available": @NO, @"reason": @"Metal.framework unavailable" };
    typedef id<MTLDevice> (*create_dev_fn)(void);
    create_dev_fn create_dev = (create_dev_fn)dlsym(h, "MTLCreateSystemDefaultDevice");
    if (!create_dev) return @{ @"available": @NO, @"reason": @"MTLCreateSystemDefaultDevice missing" };

    id<MTLDevice> dev = create_dev();
    if (!dev) return @{ @"available": @NO, @"reason": @"No Metal device (headless guest)" };

    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:k_guest_metal_src options:nil error:&err];
    id<MTLCommandQueue> q = lib ? [dev newCommandQueue] : nil;
    if (!lib || !q) {
        return @{ @"available": @NO, @"device_name": dev.name ?: @"Metal",
                  @"reason": err.localizedDescription ?: @"shader compile failed" };
    }

    double render_fps = 0.0, render_ms = 0.0, gtex_s = 0.0, mtris_s = 0.0, compute_gflops = 0.0, blit_gibs = 0.0;
    const NSUInteger W = 1488, H = 2266, INST = 1024;

    /* 3D PBR Rasterization */
    {
        Class rpdCls = NSClassFromString(@"MTLRenderPipelineDescriptor");
        Class dsdCls = NSClassFromString(@"MTLDepthStencilDescriptor");
        Class tdCls  = NSClassFromString(@"MTLTextureDescriptor");
        Class passCls = NSClassFromString(@"MTLRenderPassDescriptor");
        MTLRenderPipelineDescriptor *pd = [rpdCls new];
        pd.vertexFunction = [lib newFunctionWithName:@"pbr_vs"];
        pd.fragmentFunction = [lib newFunctionWithName:@"pbr_fs"];
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
        id<MTLRenderPipelineState> rps = [dev newRenderPipelineStateWithDescriptor:pd error:&err];

        MTLDepthStencilDescriptor *dsd = [dsdCls new];
        dsd.depthCompareFunction = MTLCompareFunctionLess;
        dsd.depthWriteEnabled = YES;
        id<MTLDepthStencilState> dss = [dev newDepthStencilStateWithDescriptor:dsd];

        MTLTextureDescriptor *cd = [tdCls texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:NO];
        cd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        cd.storageMode = MTLStorageModePrivate;
        id<MTLTexture> colorTex = [dev newTextureWithDescriptor:cd];
        id<MTLTexture> colorTex2 = [dev newTextureWithDescriptor:cd];

        MTLTextureDescriptor *dd = [tdCls texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:W height:H mipmapped:NO];
        dd.usage = MTLTextureUsageRenderTarget;
        dd.storageMode = MTLStorageModePrivate;
        id<MTLTexture> depthTex = [dev newTextureWithDescriptor:dd];

        if (rps && dss && colorTex && depthTex) {
            const int warmup = 4;
            const int frames = isQuick ? 30 : 90;
            for (int f = 0; f < warmup; f++) {
                @autoreleasepool {
                    id<MTLCommandBuffer> cb = [q commandBuffer];
                    MTLRenderPassDescriptor *rpd = [passCls renderPassDescriptor];
                    rpd.colorAttachments[0].texture = colorTex;
                    rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
                    rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
                    rpd.depthAttachment.texture = depthTex;
                    rpd.depthAttachment.loadAction = MTLLoadActionClear;
                    rpd.depthAttachment.storeAction = MTLStoreActionDontCare;
                    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rpd];
                    [enc setRenderPipelineState:rps];
                    [enc setDepthStencilState:dss];
                    float tv = (float)f * 0.03f;
                    [enc setVertexBytes:&tv length:sizeof(tv) atIndex:0];
                    [enc setFragmentBytes:&tv length:sizeof(tv) atIndex:0];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:36 instanceCount:INST];
                    [enc endEncoding];
                    [cb commit];
                    if (f == warmup - 1) [cb waitUntilCompleted];
                }
            }
            uint64_t t0 = mach_absolute_time();
            for (int f = 0; f < frames; f++) {
                @autoreleasepool {
                    id<MTLCommandBuffer> cb = [q commandBuffer];
                    MTLRenderPassDescriptor *rpd = [passCls renderPassDescriptor];
                    rpd.colorAttachments[0].texture = colorTex;
                    rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
                    rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
                    rpd.depthAttachment.texture = depthTex;
                    rpd.depthAttachment.loadAction = MTLLoadActionClear;
                    rpd.depthAttachment.storeAction = MTLStoreActionDontCare;
                    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rpd];
                    [enc setRenderPipelineState:rps];
                    [enc setDepthStencilState:dss];
                    float tv = (float)f * 0.03f;
                    [enc setVertexBytes:&tv length:sizeof(tv) atIndex:0];
                    [enc setFragmentBytes:&tv length:sizeof(tv) atIndex:0];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:36 instanceCount:INST];
                    [enc endEncoding];
                    [cb commit];
                    if (f == frames - 1) [cb waitUntilCompleted];
                }
            }
            uint64_t t1 = mach_absolute_time();
            double sec = vp_ticks_to_sec(t1 - t0);
            if (sec > 0.0) {
                render_fps = (double)frames / sec;
                render_ms = (sec * 1e3) / (double)frames;
                gtex_s = ((double)W * (double)H * render_fps) / 1e9;
                mtris_s = ((double)(INST * 12U) * render_fps) / 1e6;
            }
        }

        /* GPU Texture-to-Texture Blit */
        if (colorTex && colorTex2) {
            const int blits = isQuick ? 40 : 120;
            uint64_t t0 = mach_absolute_time();
            for (int b = 0; b < blits; b++) {
                @autoreleasepool {
                    id<MTLCommandBuffer> cb = [q commandBuffer];
                    id<MTLBlitCommandEncoder> enc = [cb blitCommandEncoder];
                    [enc copyFromTexture:colorTex sourceSlice:0 sourceLevel:0
                            sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W, H, 1)
                               toTexture:colorTex2 destinationSlice:0 destinationLevel:0
                       destinationOrigin:MTLOriginMake(0, 0, 0)];
                    [enc endEncoding];
                    [cb commit];
                    if (b == blits - 1) [cb waitUntilCompleted];
                }
            }
            uint64_t t1 = mach_absolute_time();
            double sec = vp_ticks_to_sec(t1 - t0);
            if (sec > 0.0) {
                double bytes = (double)blits * 2.0 * (double)W * (double)H * 4.0;
                blit_gibs = (bytes / (1024.0 * 1024.0 * 1024.0)) / sec;
            }
        }
    }

    /* Metal FP32 Compute */
    {
        id<MTLFunction> fn = [lib newFunctionWithName:@"fp32_fma"];
        id<MTLComputePipelineState> cps = fn ? [dev newComputePipelineStateWithFunction:fn error:&err] : nil;
        if (cps) {
            const uint32_t nthreads = 131072U;
            const uint32_t reps = isQuick ? 256U : 512U;
            const int dispatches = isQuick ? 8 : 16;
            id<MTLBuffer> buf = [dev newBufferWithLength:(NSUInteger)nthreads * 16U options:MTLResourceStorageModePrivate];
            MTLSize tg = MTLSizeMake(MIN((NSUInteger)256, cps.maxTotalThreadsPerThreadgroup), 1, 1);
            MTLSize grid = MTLSizeMake(nthreads, 1, 1);
            {
                id<MTLCommandBuffer> cb = [q commandBuffer];
                id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
                [enc setComputePipelineState:cps];
                [enc setBuffer:buf offset:0 atIndex:0];
                [enc setBytes:&reps length:sizeof(reps) atIndex:1];
                [enc dispatchThreads:grid threadsPerThreadgroup:tg];
                [enc endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
            }
            uint64_t t0 = mach_absolute_time();
            for (int d = 0; d < dispatches; d++) {
                id<MTLCommandBuffer> cb = [q commandBuffer];
                id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
                [enc setComputePipelineState:cps];
                [enc setBuffer:buf offset:0 atIndex:0];
                [enc setBytes:&reps length:sizeof(reps) atIndex:1];
                [enc dispatchThreads:grid threadsPerThreadgroup:tg];
                [enc endEncoding];
                [cb commit];
                if (d == dispatches - 1) [cb waitUntilCompleted];
            }
            uint64_t t1 = mach_absolute_time();
            double sec = vp_ticks_to_sec(t1 - t0);
            if (sec > 0.0) {
                double flops = (double)dispatches * (double)nthreads * (double)reps * 64.0;
                compute_gflops = (flops / 1e9) / sec;
            }
        }
    }

    /* 3DMark-style composite score normalized around 100 FPS @ 1488x2266 + 1000 GFLOPS = 1000 pts */
    double gpu_score = (render_fps * 5.0) + (compute_gflops * 0.5);
    return @{
        @"available": @YES,
        @"device_name": dev.name ?: @"Apple Paravirtual GPU",
        @"render_fps": @(render_fps),
        @"render_ms": @(render_ms),
        @"gtexels_s": @(gtex_s),
        @"mtris_s": @(mtris_s),
        @"compute_gflops": @(compute_gflops),
        @"blit_gibs": @(blit_gibs),
        @"score": @((int)llround(gpu_score)),
    };
}

/* ==================== 5. Storage (VirtIO-blk / APFS) ==================== */

static NSDictionary *bench_storage(BOOL isQuick) {
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:
                      [NSString stringWithFormat:@"vphone_bench_%d_%u.bin", (int)getpid(), arc4random()]];
    int fd = open(path.UTF8String, O_RDWR | O_CREAT | O_TRUNC, 0600);
    if (fd < 0) return @{ @"available": @NO };
    (void)fcntl(fd, F_NOCACHE, 1);

    const size_t total_mb = isQuick ? 16U : 32U;
    const size_t blk = 256U * 1024U;
    const size_t nblks = (total_mb * 1024U * 1024U) / blk;
    uint8_t *buf = aligned_alloc(4096, blk);
    double seq_w_mibs = 0.0, seq_r_mibs = 0.0, rand4k_iops = 0.0, rand4k_us = 0.0;

    if (buf) {
        for (size_t i = 0; i < blk; i++) buf[i] = (uint8_t)((i * 29U + 3U) & 0xffU);
        uint64_t t0 = mach_absolute_time();
        for (size_t i = 0; i < nblks; i++) {
            (void)pwrite(fd, buf, blk, (off_t)(i * blk));
        }
        fsync(fd);
        uint64_t t1 = mach_absolute_time();
        double wsec = vp_ticks_to_sec(t1 - t0);
        if (wsec > 0.0) seq_w_mibs = (double)total_mb / wsec;

        uint64_t t2 = mach_absolute_time();
        for (size_t i = 0; i < nblks; i++) {
            (void)pread(fd, buf, blk, (off_t)(i * blk));
        }
        uint64_t t3 = mach_absolute_time();
        double rsec = vp_ticks_to_sec(t3 - t2);
        if (rsec > 0.0) seq_r_mibs = (double)total_mb / rsec;

        const size_t ops = isQuick ? 1024U : 2048U;
        const size_t pages = (total_mb * 1024U * 1024U) / 4096U;
        uint32_t rng = 0x12345678U;
        uint64_t t4 = mach_absolute_time();
        for (size_t i = 0; i < ops; i++) {
            rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5;
            off_t off = (off_t)((rng % pages) * 4096U);
            (void)pread(fd, buf, 4096U, off);
        }
        uint64_t t5 = mach_absolute_time();
        double r4sec = vp_ticks_to_sec(t5 - t4);
        if (r4sec > 0.0) {
            rand4k_iops = (double)ops / r4sec;
            rand4k_us = (r4sec * 1e6) / (double)ops;
        }
        free(buf);
    }
    close(fd);
    unlink(path.UTF8String);
    return @{
        @"available": @YES,
        @"seq_write_mibs": @(seq_w_mibs),
        @"seq_read_mibs": @(seq_r_mibs),
        @"rand4k_read_iops": @(rand4k_iops),
        @"rand4k_read_us": @(rand4k_us),
    };
}

/* ==================== Orchestrator ==================== */

static void vp_bench_warmup_ms(double ms) {
    uint64_t t0 = mach_absolute_time();
    uint64_t x = 0x9e3779b97f4a7c15ULL;
    while (vp_ticks_to_sec(mach_absolute_time() - t0) * 1e3 < ms) {
        for (int i = 0; i < 4096; i++) {
            x = x * 6364136223846793005ULL + 1442695040888963407ULL;
        }
    }
    volatile uint64_t sink = x;
    (void)sink;
}

typedef struct {
    const char *profile;
    char *json_out;
} vp_bench_run_ctx_t;

static NSDictionary *benchmarkReport(
    NSString *profile,
    double totalSec,
    NSDictionary *guest,
    NSDictionary *cpu,
    NSDictionary *gpu,
    NSDictionary *storage
) {
    return @{
        @"profile": profile,
        @"duration_sec": @(totalSec),
        @"guest": guest,
        @"cpu": cpu,
        @"gpu": gpu,
        @"storage": storage,
    };
}

static void *vp_benchmark_worker(void *arg) {
    vp_bench_run_ctx_t *ctx = (vp_bench_run_ctx_t *)arg;
    (void)pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    @autoreleasepool {
        BOOL isQuick = (ctx->profile && strcmp(ctx->profile, "quick") == 0);
        uint64_t ncpu = vp_sysctl_u64("hw.ncpu");
        if (ncpu == 0ULL) ncpu = 1ULL;

        uint64_t t_all_0 = mach_absolute_time();

        /* Ramp guest/host vCPU frequency & promote onto primary S/P core before timing */
        vp_bench_warmup_ms(25.0);

        /* Single-core CPU workloads (on dedicated QOS_CLASS_USER_INTERACTIVE thread) */
        double aes_sc   = bench_aes128_ctr_mibs(isQuick ? 32U : 96U);
        double sha_sc   = bench_sha256_mibs(isQuick ? 32U : 96U);
        double lz_sc    = bench_lz_mibs(isQuick ? 6U : 16U);
        double sort_sc  = bench_sort_mkeys_s(isQuick ? 131072U : 262144U, isQuick ? 4U : 8U);
        double gemm_sc  = bench_neon_gemm_gflops(192U, isQuick ? 4U : 12U);
        double fft_sc   = bench_fft_mflops(16384U, isQuick ? 16U : 48U);
        double ray_sc   = bench_raytrace_mrays_s(isQuick ? 250000U : 750000U);

        /* Dedicated USER_INTERACTIVE concurrent queue + all-vCPU WFI wakeup warmup */
        dispatch_queue_attr_t qattr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_CONCURRENT, QOS_CLASS_USER_INTERACTIVE, 0);
        dispatch_queue_t q = dispatch_queue_create("com.vphone.benchmark.mc", qattr);
        dispatch_apply((size_t)ncpu, q, ^(size_t idx) {
            (void)idx;
            (void)pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
            vp_bench_warmup_ms(20.0);
        });
        __block double aes_mc = 0, sha_mc = 0, gemm_mc = 0, ray_mc = 0;
        {
            const size_t mb = isQuick ? 24U : 64U;
            uint64_t t0 = mach_absolute_time();
            dispatch_apply((size_t)ncpu, q, ^(size_t idx) { (void)idx; (void)bench_aes128_ctr_mibs(mb); });
            double sec = vp_ticks_to_sec(mach_absolute_time() - t0);
            if (sec > 0.0) aes_mc = ((double)ncpu * (double)mb) / sec;
        }
        {
            const size_t mb = isQuick ? 24U : 64U;
            uint64_t t0 = mach_absolute_time();
            dispatch_apply((size_t)ncpu, q, ^(size_t idx) { (void)idx; (void)bench_sha256_mibs(mb); });
            double sec = vp_ticks_to_sec(mach_absolute_time() - t0);
            if (sec > 0.0) sha_mc = ((double)ncpu * (double)mb) / sec;
        }
        {
            const size_t N = 192U, reps = isQuick ? 3U : 8U;
            uint64_t t0 = mach_absolute_time();
            dispatch_apply((size_t)ncpu, q, ^(size_t idx) { (void)idx; (void)bench_neon_gemm_gflops(N, reps); });
            double sec = vp_ticks_to_sec(mach_absolute_time() - t0);
            if (sec > 0.0) gemm_mc = ((double)ncpu * 2.0 * N * N * N * (double)reps / 1e9) / sec;
        }
        {
            const size_t nr = isQuick ? 200000U : 600000U;
            uint64_t t0 = mach_absolute_time();
            dispatch_apply((size_t)ncpu, q, ^(size_t idx) { (void)idx; (void)bench_raytrace_mrays_s(nr); });
            double sec = vp_ticks_to_sec(mach_absolute_time() - t0);
            if (sec > 0.0) ray_mc = ((double)ncpu * (double)nr / 1e6) / sec;
        }

        double mem_bw = 0.0, mem_lat = 0.0;
        bench_memory(isQuick ? 32U : 64U, &mem_bw, &mem_lat);

        NSDictionary *gpu = bench_metal_gpu(isQuick);
        NSDictionary *storage = bench_storage(isQuick);

        /* Geometric-mean composite Geekbench-style CPU scores (anchored so 1000 = reference baseline) */
        double sc_geo = pow(
            fmax(aes_sc / 1000.0, 0.01) *
            fmax(sha_sc / 800.0, 0.01) *
            fmax(lz_sc / 80.0, 0.01) *
            fmax(sort_sc / 10.0, 0.01) *
            fmax(gemm_sc / 25.0, 0.01) *
            fmax(fft_sc / 1500.0, 0.01) *
            fmax(ray_sc / 12.0, 0.01),
            1.0 / 7.0
        ) * 1000.0;

        double mc_geo = pow(
            fmax(aes_mc / 1000.0, 0.01) *
            fmax(sha_mc / 800.0, 0.01) *
            fmax(gemm_mc / 25.0, 0.01) *
            fmax(ray_mc / 12.0, 0.01),
            1.0 / 4.0
        ) * 1000.0;

        double total_sec = vp_ticks_to_sec(mach_absolute_time() - t_all_0);

        NSDictionary *guest = @{
            @"machine": vp_sysctl_str("hw.machine"),
            @"model": vp_sysctl_str("hw.model"),
            @"os_version": vp_sysctl_str("kern.osproductversion"),
            @"os_build": vp_sysctl_str("kern.osversion"),
            @"ncpu": @(ncpu),
            @"mem_mb": @(vp_sysctl_u64("hw.memsize") >> 20),
        };
        NSDictionary *cpu = @{
            @"single_core_score": @((int)llround(sc_geo)),
            @"multi_core_score": @((int)llround(mc_geo)),
            @"scaling_ratio": @((sc_geo > 0.0) ? (mc_geo / sc_geo) : 0.0),
            @"single_core": @{
                @"aes128_ctr_mibs": @(aes_sc),
                @"sha256_mibs": @(sha_sc),
                @"lz_compress_mibs": @(lz_sc),
                @"sort_mkeys_s": @(sort_sc),
                @"neon_gemm_gflops": @(gemm_sc),
                @"fft_mflops": @(fft_sc),
                @"raytrace_mrays_s": @(ray_sc),
            },
            @"multi_core": @{
                @"aes128_ctr_mibs": @(aes_mc),
                @"sha256_mibs": @(sha_mc),
                @"neon_gemm_gflops": @(gemm_mc),
                @"raytrace_mrays_s": @(ray_mc),
            },
            @"memory": @{
                @"stream_bw_gibs": @(mem_bw),
                @"pointer_chase_ns": @(mem_lat),
            },
        };
        NSDictionary *result = benchmarkReport(
            isQuick ? @"quick" : @"standard", total_sec, guest, cpu, gpu, storage);

        NSDictionary *envelope = @{ @"ok": @YES, @"result": result };
        NSData *jdata = [NSJSONSerialization dataWithJSONObject:envelope
                                                        options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                                          error:nil];
        if (!jdata) return NULL;
        char *out = malloc(jdata.length + 1);
        if (!out) return NULL;
        memcpy(out, jdata.bytes, jdata.length);
        out[jdata.length] = '\0';
        ctx->json_out = out;
        return NULL;
    }
}

char *vp_benchmark_copy_json(const char *profile) {
    if (getpriority(PRIO_DARWIN_PROCESS, 0) == PRIO_DARWIN_BG) {
        (void)setpriority(PRIO_DARWIN_PROCESS, 0, 0);
    }
    vp_bench_run_ctx_t ctx = { .profile = profile, .json_out = NULL };
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    (void)pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INTERACTIVE, 0);
    pthread_t th;
    if (pthread_create(&th, &attr, vp_benchmark_worker, &ctx) == 0) {
        pthread_join(th, NULL);
    } else {
        (void)vp_benchmark_worker(&ctx);
    }
    pthread_attr_destroy(&attr);
    return ctx.json_out;
}

#ifdef VPHONE_GUEST_BENCH_MAIN
int main(int argc, char **argv) {
    const char *profile = "standard";
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--quick")) profile = "quick";
        else if (!strcmp(argv[i], "--standard")) profile = "standard";
    }
    char *json = vp_benchmark_copy_json(profile);
    if (!json) {
        fprintf(stderr, "{\"ok\":false,\"error\":\"benchmark failed\"}\n");
        return 1;
    }
    fputs(json, stdout);
    fputc('\n', stdout);
    free(json);
    return 0;
}
#endif
