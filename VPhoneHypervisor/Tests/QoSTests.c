#define _DARWIN_C_SOURCE
#include "../vphone_hv_qos.h"

#include <assert.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdlib.h>
#include <unistd.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

static void check_vcpu(const vphone_hv_qos_topology_t *topo, const char *env,
                       uint32_t cpu, bool exp_apply, qos_class_t exp_cls,
                       int exp_rel, const char *exp_tier) {
    qos_class_t cls = QOS_CLASS_UNSPECIFIED;
    int rel = 99;
    const char *tier = NULL;
    bool ok = vphone_hv_qos_select_vcpu_for_topology(topo, env, cpu, &cls, &rel, &tier);
    assert(ok == exp_apply);
    assert(cls == exp_cls);
    assert(rel == exp_rel);
    assert(tier != NULL && strcmp(tier, exp_tier) == 0);
}

static void test_idle_budget(void) {
    const char *key = "VPHONE_HV_VPHONED_IDLE_CPU_PERCENT";
    const char *preview = "VPHONE_HV_VPHONED_PREVIEW_MS";
    vphone_hv_idle_budget_t b;
    unsetenv(key);
    assert(setenv(preview, "1700", 1) == 0);
    assert(!vphone_hv_qos_init_idle(&b));
    const char *bad[] = {"", "0", "1", "1.5", "2.50", "3.4", "5.5x", "-1", "51", "6.5", "7%", " 6", "18446744073709551616"};
    for (size_t i = 0; i < sizeof(bad) / sizeof(*bad); i++) {
        assert(setenv(key, bad[i], 1) == 0);
        assert(!vphone_hv_qos_init_idle(&b));
    }
    assert(setenv(key, "50", 1) == 0);
    assert(vphone_hv_qos_init_idle(&b) && b.permille == 500);
    assert(setenv(key, "6", 1) == 0);
    assert(vphone_hv_qos_init_idle(&b) && b.permille == 60);
    unsetenv(preview);
    assert(!vphone_hv_qos_init_idle(&b));
    unsetenv(key);

    const uint64_t t = b.next_sample;
    // Ignore the first six seconds, sample frames at most once per
    // 22 ms, and cancel outstanding debt on a static or stalled display.
    vphone_hv_idle_budget_t watch = b;
    watch.last_sample = t - 1;
    watch.debt_ns = 120000;
    assert(!vphone_hv_qos_idle_motion(&watch, t - 1, 1));
    assert(vphone_hv_qos_idle_motion(&watch, t, 1));
    assert(vphone_hv_qos_idle_motion(&watch, t + 10000000, 2));
    assert(watch.frame_count == 1);
    assert(vphone_hv_qos_idle_motion(&watch, t + 40000000, 2));
    assert(watch.frame_count == 2);
    assert(!vphone_hv_qos_idle_motion(&watch, t + 290000000, 2));
    assert(!watch.last_sample && !watch.debt_ns);
    assert(watch.next_sample == t + 1090000000ULL);
    assert(!vphone_hv_qos_idle_motion(&watch, watch.next_sample - 1, 3));
    assert(vphone_hv_qos_idle_motion(&watch, watch.next_sample, 3));
    assert(watch.frame_count == 3);
    assert(t > 0 && !vphone_hv_qos_idle_delay(&b, t - 1, 1));
    assert(!b.window_start);
    assert(!vphone_hv_qos_idle_delay(&b, t, 1));
    assert(!vphone_hv_qos_idle_delay(&b, t + 1000000000, 40000001));
    assert(!b.sustained);
    const uint64_t start = t + 2000000000, cpu = 120000001;
    assert(!vphone_hv_qos_idle_delay(&b, start, cpu) && b.sustained);
    // A short burst may continue. Further execution yields, bounded at 12 ms.
    assert(!vphone_hv_qos_idle_delay(&b, start + 1000000, cpu + 100000));
    assert(vphone_hv_qos_idle_delay(&b, start + 2000000, cpu + 660000) == 9000000);
    assert(!vphone_hv_qos_idle_delay(&b, start + 11000000, cpu + 660000));
    assert(!b.debt_ns);
    assert(vphone_hv_qos_idle_delay(&b, start + 16000000, cpu + 4660000) == 12000000);
    assert(!vphone_hv_qos_idle_delay(&b, start + 56000000, cpu + 4660000));
    assert(!vphone_hv_qos_idle_delay(&b, start + 57000000, 1));
    assert(!b.debt_ns);
    assert(!vphone_hv_qos_idle_delay(&b, start + 5000000000ULL, 300000000));
    assert(!b.sustained && !b.last_sample);
}

static void test_dense_idle_budget(void) {
    const char *key = "VPHONE_HV_VPHONED_IDLE_CPU_PERCENT";
    const char *preview = "VPHONE_HV_VPHONED_PREVIEW_MS";
    vphone_hv_idle_budget_t b;
    const char *values[] = {"2", "3", "4.5", "5", "5.5", "2.5"};
    const unsigned rates[] = {20, 30, 45, 50, 55, 25};
    for (unsigned i = 0; i < sizeof(rates) / sizeof(*rates); i++) {
        assert(setenv(key, values[i], 1) == 0);
        unsetenv(preview);
        assert(!vphone_hv_qos_init_idle(&b));
        assert(setenv(preview, "1700", 1) == 0);
        assert(vphone_hv_qos_init_idle(&b) && b.permille == rates[i]);
    }
    unsetenv(preview);
    unsetenv(key);

    vphone_hv_idle_budget_t watch = b;
    uint64_t now = watch.next_sample;
    assert(!vphone_hv_qos_idle_motion(&watch, now, 88));
    assert(!vphone_hv_qos_idle_motion(&watch, watch.next_sample, 88));
    assert(!watch.last_sample && !watch.frame_time);
    now = watch.next_sample;
    assert(vphone_hv_qos_idle_motion(&watch, now, 89));
    assert(vphone_hv_qos_idle_motion(&watch, now + 3200000000ULL, 89));
    watch.debt_ns = 100000;
    watch.last_sample = now;
    assert(!vphone_hv_qos_idle_motion(&watch, now + 3800000000ULL, 89));
    assert(!watch.last_sample && !watch.debt_ns);
    assert(vphone_hv_qos_idle_motion(&watch, watch.next_sample, 90));

    /* 2.5% allows 250 us in 10 ms. The excess 150 us needs a 6 ms wait. */
    now = b.next_sample;
    assert(!vphone_hv_qos_idle_delay(&b, now, 1000000));
    now += 1000000000;
    assert(!vphone_hv_qos_idle_delay(&b, now, 9000000) && !b.sustained);
    now += 1000000000;
    assert(!vphone_hv_qos_idle_delay(&b, now, 34000000) && b.sustained);
    assert(vphone_hv_qos_idle_delay(&b, now + 10000000, 34400000) == 6000000);
    assert(!vphone_hv_qos_idle_delay(&b, now + 16000000, 34400000) && !b.debt_ns);
    assert(vphone_hv_qos_idle_delay(&b, now + 18000000, 36400000) == 12000000);
    assert(!vphone_hv_qos_idle_delay(&b, now + 900000000, 36400000) && !b.debt_ns);
}

static void *test_activity(void *arg) {
    (void)arg;
    vphone_hv_qos_activity_t activity = {0};
    assert(vphone_hv_qos_tracks_vphoned());
    vphone_hv_qos_apply_vcpu(0);
    vphone_hv_qos_register_vcpu(&activity);
    assert(vphone_hv_qos_note_request(1338) == 0);
    assert(!activity.override && vphone_hv_qos_poll_timeout(-1, 0, false) == -1);
    vphone_hv_qos_note_request(1339);
    assert(activity.override);
    const int wait = vphone_hv_qos_poll_timeout(-1, 0, false);
    assert(wait > 0 && wait <= 380);
    assert(vphone_hv_qos_poll_timeout(0, 0, false) == 0);
    pthread_override_t first = activity.override;
    uint64_t deadline = vphone_hv_qos_note_request(1339);
    assert(deadline && activity.override == first);
    usleep(460000);
    assert(vphone_hv_qos_poll_timeout(25, deadline, false) == 25 && activity.override == first);
    usleep(460000);
    assert(vphone_hv_qos_poll_timeout(25, 1, false) == 25 && !activity.override);
    deadline = vphone_hv_qos_note_request(1339);
    assert(activity.override);
    usleep(460000);
    assert(vphone_hv_qos_poll_timeout(-1, 0, false) == -1 && !activity.override);
    vphone_hv_qos_note_request(1339);
    assert(activity.override);
    vphone_hv_qos_unregister_vcpu(&activity);
    assert(!activity.override);
    vphone_hv_qos_register_vcpu(&activity);
    assert(activity.override);
    assert(vphone_hv_qos_poll_timeout(-1, deadline, true) == -1 && !activity.override);

    int chan[2];
    assert(pipe(chan) == 0);
    const char *preview = "VPHONE_HV_VPHONED_PREVIEW_MS";
    assert(setenv(preview, "120", 1) == 0);
    vphone_hv_qos_register_preview(chan[1]);
    vphone_hv_qos_note_preview();
    assert(!activity.override); /* Never write a blocking pipe under the lock. */
    assert(fcntl(chan[0], F_SETFL, O_NONBLOCK) == 0);
    assert(fcntl(chan[1], F_SETFL, O_NONBLOCK) == 0);
    const char *bad_preview[] = {"0", "5001", "120ms", "+35", "", "-20"};
    for (size_t i = 0; i < sizeof(bad_preview) / sizeof(bad_preview[0]); ++i) {
        assert(setenv(preview, bad_preview[i], 1) == 0);
        vphone_hv_qos_register_preview(chan[1]);
        vphone_hv_qos_note_preview();
        assert(!activity.override);
    }
    assert(setenv(preview, "120", 1) == 0);
    vphone_hv_qos_register_preview(chan[1]);
    vphone_hv_qos_note_preview();
    assert(activity.override);
    vphone_hv_qos_note_preview();
    uint8_t buf[8];
    assert(read(chan[0], buf, sizeof(buf)) == 1);
    int remaining = vphone_hv_qos_poll_timeout(-1, 0, false);
    assert(remaining > 0 && remaining <= 120);
    usleep(190000);
    assert(vphone_hv_qos_poll_timeout(-1, 0, false) == -1 && !activity.override);
    vphone_hv_qos_note_preview();
    assert(activity.override && read(chan[0], buf, sizeof(buf)) == 1);
    vphone_hv_qos_note_request(1339);
    vphone_hv_qos_note_preview();
    assert(vphone_hv_qos_poll_timeout(-1, 0, false) > 120);
    // A real request cancels computed debt even before another frame arrives.
    uint64_t current = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    vphone_hv_idle_budget_t idle = {
        .permille = 60, .sustained = true, .debt_ns = 1000000,
        .window_start = current, .last_sample = current,
        .last_cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID),
    };
    vphone_hv_qos_pace_idle(&idle, 1);
    assert(idle.next_sample > current && !idle.debt_ns && !idle.last_sample);
    assert(vphone_hv_qos_poll_timeout(-1, 0, true) == -1 && !activity.override);
    vphone_hv_qos_note_preview();
    assert(read(chan[0], buf, sizeof(buf)) < 0 && !activity.override);
    vphone_hv_qos_unregister_vcpu(&activity);
    activity.dense = true;
    vphone_hv_qos_register_vcpu(&activity);
    /* Without a wakeup channel a small target cannot shorten RPC boosts. */
    vphone_hv_qos_note_request(1339);
    assert(vphone_hv_qos_poll_timeout(-1, 0, false) > 120);
    assert(vphone_hv_qos_poll_timeout(-1, 0, true) == -1 && !activity.override);
    assert(setenv(preview, "1700", 1) == 0);
    vphone_hv_qos_register_preview(chan[1]);
    deadline = vphone_hv_qos_note_request(1339);
    remaining = vphone_hv_qos_poll_timeout(-1, deadline, false);
    assert(remaining > 0 && remaining <= 25 && activity.override);
    /* An immediate RPC reply must leave enough time for the guest to
     * process the input and present a frame after the override expires. */
    current = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    idle = (vphone_hv_idle_budget_t) {
        .permille = 25, .frame_check = current, .frame_count = 8, .frame_time = current,
        .sustained = true, .debt_ns = 500000, .window_start = current,
        .last_sample = current, .last_cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID),
    };
    vphone_hv_qos_pace_idle(&idle, 9);
    assert(idle.next_sample == deadline - 5800000000ULL + 275000000ULL);
    assert(!idle.debt_ns && !idle.last_sample);
    usleep(155000);
    /* The worker renews a pending request after its first window. */
    remaining = vphone_hv_qos_poll_timeout(-1, deadline, false);
    assert(remaining > 0 && remaining <= 25 && activity.override);
    vphone_hv_qos_note_preview();
    assert(vphone_hv_qos_poll_timeout(-1, 0, false) > 120);
    assert(vphone_hv_qos_poll_timeout(-1, 0, true) == -1 && !activity.override);
    close(chan[0]);
    close(chan[1]);
    unsetenv(preview);
    vphone_hv_qos_unregister_vcpu(&activity);
    return NULL;
}

int main(void) {
    test_idle_budget();
    test_dense_idle_budget();
    /* 1. Apple M3 Ultra: 20P + 8E */
    const vphone_hv_qos_topology_t m3u = { .total_cpus = 28, .n_levels = 2, .n_super = 0, .n_perf = 20, .n_eff = 8 };
    for (uint32_t c = 0; c < 8; c++)
        check_vcpu(&m3u, NULL, c, true, QOS_CLASS_USER_INTERACTIVE, 0, "P");
    check_vcpu(&m3u, NULL, 19, true, QOS_CLASS_USER_INTERACTIVE, 0, "P");
    check_vcpu(&m3u, NULL, 20, true, QOS_CLASS_USER_INITIATED, -8, "E-spill");

    /* 2. Apple M4: 4P + 6E */
    const vphone_hv_qos_topology_t m4 = { .total_cpus = 10, .n_levels = 2, .n_super = 0, .n_perf = 4, .n_eff = 6 };
    for (uint32_t c = 0; c < 4; c++)
        check_vcpu(&m4, NULL, c, true, QOS_CLASS_USER_INTERACTIVE, 0, "P");
    for (uint32_t c = 4; c < 8; c++)
        check_vcpu(&m4, NULL, c, true, QOS_CLASS_USER_INITIATED, -8, "E-spill");

    /* 3. Apple M5 Pro: 6S + 12P */
    const vphone_hv_qos_topology_t m5p = { .total_cpus = 18, .n_levels = 2, .n_super = 6, .n_perf = 12, .n_eff = 0 };
    for (uint32_t c = 0; c < 6; c++)
        check_vcpu(&m5p, NULL, c, true, QOS_CLASS_USER_INTERACTIVE, 0, "S");
    for (uint32_t c = 6; c < 18; c++)
        check_vcpu(&m5p, NULL, c, true, QOS_CLASS_USER_INTERACTIVE, -8, "P");

    /* 4. Apple M6: 2S + 4P + 6E */
    const vphone_hv_qos_topology_t m6 = { .total_cpus = 12, .n_levels = 3, .n_super = 2, .n_perf = 4, .n_eff = 6 };
    for (uint32_t c = 0; c < 2; c++)
        check_vcpu(&m6, NULL, c, true, QOS_CLASS_USER_INTERACTIVE, 0, "S");
    for (uint32_t c = 2; c < 6; c++)
        check_vcpu(&m6, NULL, c, true, QOS_CLASS_USER_INTERACTIVE, -8, "P");
    for (uint32_t c = 6; c < 8; c++)
        check_vcpu(&m6, NULL, c, true, QOS_CLASS_USER_INITIATED, -8, "E-spill");

    /* 5. Environment overrides */
    check_vcpu(&m6, "off", 0, false, QOS_CLASS_UNSPECIFIED, 0, "inherit");
    check_vcpu(&m6, "inherit", 0, false, QOS_CLASS_UNSPECIFIED, 0, "inherit");
    check_vcpu(&m6, "utility", 0, true, QOS_CLASS_UTILITY, 0, "util");
    check_vcpu(&m6, "user_interactive", 7, true, QOS_CLASS_USER_INTERACTIVE, 0, "ux");
    check_vcpu(&m6, "auto", 0, true, QOS_CLASS_USER_INTERACTIVE, 0, "S");
    check_vcpu(&m6, "auto", 2, true, QOS_CLASS_USER_INTERACTIVE, -8, "P");
    check_vcpu(&m6, "auto", 6, true, QOS_CLASS_USER_INITIATED, -8, "E-spill");

    /* 6. Live host topology query sanity */
    vphone_hv_qos_topology_t live = vphone_hv_qos_get_topology();
    assert(live.total_cpus >= 1U);
    assert(live.n_super + live.n_perf + live.n_eff >= 1U);
    char summary[64] = {0};
    vphone_hv_qos_summary(summary, sizeof(summary));
    assert(summary[0] != '\0');
    check_vcpu(&m6, "vphoned", 0, true, QOS_CLASS_DEFAULT, 0, "vphoned");
    check_vcpu(&m6, "vphoned", 7, true, QOS_CLASS_DEFAULT, 0, "vphoned");
    assert(setenv("VPHONE_HV_VCPU_QOS", "default", 1) == 0);
    assert(!vphone_hv_qos_tracks_vphoned());
    assert(setenv("VPHONE_HV_VCPU_QOS", "vphoned", 1) == 0);
    pthread_t t;
    assert(pthread_create(&t, NULL, test_activity, NULL) == 0);
    assert(pthread_join(t, NULL) == 0);
    printf("QoSTests passed (live host: %s, total=%u S=%u P=%u E=%u)\n",
           summary, live.total_cpus, live.n_super, live.n_perf, live.n_eff);
    return 0;
}
