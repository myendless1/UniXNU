// SPDX-License-Identifier: BSD-2-Clause-Patent
// Event-driven Low Power Mode <-> 60/120 Hz display refresh sync agent for macOS 27 on UniXNU boards.
//
// Subscribes to powerd's Darwin notifications (zero polling, 0% idle CPU), switches the built-in
// display between 60 Hz (Low Power Mode ON) and 120 Hz (Low Power Mode OFF) using CoreGraphics'
// persistent configuration API with fade disabled, and preserves the pre-switch DisplayServices
// brightness across mode reconfiguration so the panel does not jump bright on refresh changes.

#import <CoreFoundation/CoreFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <math.h>
#include <notify.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

typedef int (*ds_get_brightness_fn)(CGDirectDisplayID, float *);
typedef int (*ds_set_brightness_fn)(CGDirectDisplayID, float);

typedef struct {
    size_t logical_w;
    size_t logical_h;
    size_t pixel_w;
    size_t pixel_h;
    uint32_t io_flags;
    double hz;
} lpm_mode_candidate_t;

typedef struct {
    bool once;
    bool dry_run;
    bool verbose;
    int lpm_override;  // -1 = auto, 0 = off (120 Hz), 1 = on (60 Hz)

    int low_token;
    int pm_token;
    int mode_token;
    uint64_t sync_gen;
    uint64_t brightness_gen;

    void *ds_handle;
    ds_get_brightness_fn ds_get;
    ds_set_brightness_fn ds_set;

    dispatch_source_t sigterm_source;
    dispatch_source_t sigint_source;

    char last_state_json[128];
} lpm_refresh_ctx_t;

static lpm_refresh_ctx_t g_ctx = {
    .once = false,
    .dry_run = false,
    .verbose = false,
    .lpm_override = -1,
    .low_token = NOTIFY_TOKEN_INVALID,
    .pm_token = NOTIFY_TOKEN_INVALID,
    .mode_token = NOTIFY_TOKEN_INVALID,
    .sync_gen = 0,
    .brightness_gen = 0,
    .ds_handle = NULL,
    .ds_get = NULL,
    .ds_set = NULL,
    .sigterm_source = NULL,
    .sigint_source = NULL,
    .last_state_json = "",
};

static const char kLowPowerNotify[] = "com.apple.system.lowpowermode";
static const char kPowerModeNotify[] = "com.apple.system.powermanagement.powermode";
static const char kRefreshModeNotify[] = "org.unixnu.refresh-mode.changed";
static const CFStringRef kRefreshDefaultsDomain = CFSTR("org.unixnu.refresh-rate");
static const CFStringRef kRefreshModeKey = CFSTR("mode");
static const char kRunRefreshStatePath[] = "/var/run/unixnu/refresh-state.json";
static const char kRefreshStatePath[] = "/tmp/unixnu-refresh-state.json";
static const char kDisplayServicesPath[] =
    "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices";

static bool is_valid_mode_str(const char *mode) {
    return mode && (strcmp(mode, "60") == 0 || strcmp(mode, "120") == 0 ||
                    strcmp(mode, "manual") == 0 || strcmp(mode, "auto") == 0);
}

static bool resolve_target_hz(const char *mode, bool lpm, int lpm_override, double *out_hz) {
    if (lpm_override == 0 || lpm_override == 1) {
        if (out_hz) *out_hz = lpm_override ? 60.0 : 120.0;
        return true;
    }
    if (mode && strcmp(mode, "60") == 0) {
        if (out_hz) *out_hz = 60.0;
        return true;
    }
    if (mode && strcmp(mode, "120") == 0) {
        if (out_hz) *out_hz = 120.0;
        return true;
    }
    if (mode && strcmp(mode, "manual") == 0) {
        return false;
    }
    if (mode && strcmp(mode, "auto") == 0) {
        if (out_hz) *out_hz = lpm ? 60.0 : 120.0;
        return true;
    }
    if (out_hz) *out_hz = 60.0;
    return true;
}

static void read_refresh_mode(char *buf, size_t len) {
    if (!buf || len == 0) return;
    strlcpy(buf, "60", len);
    CFPreferencesAppSynchronize(kRefreshDefaultsDomain);
    CFPropertyListRef val = CFPreferencesCopyAppValue(kRefreshModeKey, kRefreshDefaultsDomain);
    if (!val) return;
    if (CFGetTypeID(val) == CFStringGetTypeID()) {
        char tmp[32] = "";
        if (CFStringGetCString((CFStringRef)val, tmp, (CFIndex)sizeof(tmp), kCFStringEncodingUTF8) &&
            is_valid_mode_str(tmp)) {
            strlcpy(buf, tmp, len);
        }
    }
    CFRelease(val);
}

static void write_refresh_mode(const char *mode) {
    if (!is_valid_mode_str(mode)) return;
    CFStringRef val = CFStringCreateWithCString(kCFAllocatorDefault, mode, kCFStringEncodingUTF8);
    if (!val) return;
    CFPreferencesSetAppValue(kRefreshModeKey, val, kRefreshDefaultsDomain);
    CFPreferencesAppSynchronize(kRefreshDefaultsDomain);
    CFRelease(val);
}

static bool write_one_state_file(const char *path, const char *json, size_t n) {
    char tmp[160];
    int tn = snprintf(tmp, sizeof(tmp), "%s.tmp.%u", path, (unsigned)getpid());
    if (tn <= 0 || (size_t)tn >= sizeof(tmp)) return false;
    FILE *fp = fopen(tmp, "w");
    if (!fp) return false;
    bool ok = (fwrite(json, 1, n, fp) == n);
    if (fclose(fp) != 0) ok = false;
    if (ok) {
        (void)chmod(tmp, 0644);
        if (rename(tmp, path) == 0) return true;
    }
    (void)unlink(tmp);
    return false;
}

static void write_state_file(lpm_refresh_ctx_t *ctx, const char *mode, double hz, bool lpm, bool force) {
    int hz_int = (int)llround(hz);
    char json[128];
    int n = snprintf(json, sizeof(json), "{\"mode\":\"%s\",\"hz\":%d,\"lpm\":%d}\n",
                     is_valid_mode_str(mode) ? mode : "60", hz_int, lpm ? 1 : 0);
    if (n <= 0 || (size_t)n >= sizeof(json)) return;
    if (!force && ctx && strcmp(ctx->last_state_json, json) == 0 &&
        access(kRunRefreshStatePath, F_OK) == 0 && access(kRefreshStatePath, F_OK) == 0) {
        return;
    }
    bool ok_run = write_one_state_file(kRunRefreshStatePath, json, (size_t)n);
    bool ok_tmp = write_one_state_file(kRefreshStatePath, json, (size_t)n);
    if ((ok_run || ok_tmp) && ctx) {
        strlcpy(ctx->last_state_json, json, sizeof(ctx->last_state_json));
    }
}

static long select_best_mode_index(size_t logical_w,
                                   size_t logical_h,
                                   size_t pixel_w,
                                   size_t pixel_h,
                                   uint32_t cur_flags,
                                   const lpm_mode_candidate_t *candidates,
                                   size_t count,
                                   double target_hz) {
    long best = -1;
    bool best_same_flags = false;
    double best_diff = 1e9;

    for (size_t i = 0; i < count; ++i) {
        const lpm_mode_candidate_t *c = &candidates[i];
        if (c->logical_w != logical_w || c->logical_h != logical_h) {
            continue;
        }
        if (c->pixel_w != pixel_w || c->pixel_h != pixel_h) {
            continue;
        }
        double diff = fabs(c->hz - target_hz);
        if (!(diff < 1.5)) {
            continue;
        }
        bool same_flags = (c->io_flags == cur_flags);
        if (best < 0 || (same_flags && !best_same_flags) ||
            (same_flags == best_same_flags && diff < best_diff)) {
            best = (long)i;
            best_same_flags = same_flags;
            best_diff = diff;
        }
    }
    return best;
}

static float compute_brightness_nudge(float saved) {
    if (saved < 0.0f) {
        saved = 0.0f;
    } else if (saved > 1.0f) {
        saved = 1.0f;
    }
    float nudge = (saved > 0.01f) ? (saved - 0.001f) : (saved + 0.001f);
    if (nudge < 0.0f) {
        nudge = 0.0f;
    } else if (nudge > 1.0f) {
        nudge = 1.0f;
    }
    return nudge;
}

static int run_self_test(void) {
    int passed = 0;
    const lpm_mode_candidate_t modes[] = {
        // Different resolution (must be ignored)
        {1920, 1200, 1920, 1200, 0x2000003u, 60.0},
        // Same resolution, 59.94 Hz, same flags as current
        {1524, 1016, 3048, 2032, 0x2000007u, 59.94},
        // Same resolution, exact 60.0 Hz, different default flag bit (0x2000003 vs 0x2000007)
        {1524, 1016, 3048, 2032, 0x2000003u, 60.0},
        // Same resolution, 120.0 Hz, default flag bit
        {1524, 1016, 3048, 2032, 0x2000007u, 120.0},
        // Same resolution, 50.0 Hz (out of +/-1.5 Hz tolerance)
        {1524, 1016, 3048, 2032, 0x2000003u, 50.0},
        // Same resolution, exact 60.0 Hz, identical flags as 0x2000003
        {2064, 1347, 4128, 2694, 0x3u, 60.0},
        {2064, 1347, 4128, 2694, 0x3u, 59.94},
        {2064, 1347, 4128, 2694, 0x3u, 120.0},
    };
    const size_t n = sizeof(modes) / sizeof(modes[0]);

    // 1. sameFlags preference: 0x2000007 prefers 59.94 (index 1) over 60.0 (index 2) when flags differ
    long idx = select_best_mode_index(1524, 1016, 3048, 2032, 0x2000007u, modes, n, 60.0);
    if (idx != 1) {
        fprintf(stderr, "FAIL test 1: expected 1, got %ld\n", idx);
        return 1;
    }
    passed++;

    // 2. Different flags still matches 120 Hz from 60 Hz (0x2000003 -> index 3 with 0x2000007)
    idx = select_best_mode_index(1524, 1016, 3048, 2032, 0x2000003u, modes, n, 120.0);
    if (idx != 3) {
        fprintf(stderr, "FAIL test 2: expected 3, got %ld\n", idx);
        return 1;
    }
    passed++;

    // 3. Exact 60.0 beats 59.94 when flags tie
    idx = select_best_mode_index(2064, 1347, 4128, 2694, 0x3u, modes, n, 60.0);
    if (idx != 5) {
        fprintf(stderr, "FAIL test 3: expected 5, got %ld\n", idx);
        return 1;
    }
    passed++;

    // 4. Exact 120.0 match
    idx = select_best_mode_index(2064, 1347, 4128, 2694, 0x3u, modes, n, 120.0);
    if (idx != 7) {
        fprintf(stderr, "FAIL test 4: expected 7, got %ld\n", idx);
        return 1;
    }
    passed++;

    // 5. Reject mismatched pixel dimensions
    idx = select_best_mode_index(1524, 1016, 1524, 1016, 0x3u, modes, n, 60.0);
    if (idx != -1) {
        fprintf(stderr, "FAIL test 5: expected -1, got %ld\n", idx);
        return 1;
    }
    passed++;

    // 6. Reject out-of-tolerance refresh rate
    idx = select_best_mode_index(1524, 1016, 3048, 2032, 0x2000003u, modes, n, 50.0);
    if (idx != 4) {
        fprintf(stderr, "FAIL test 6: expected 4, got %ld\n", idx);
        return 1;
    }
    idx = select_best_mode_index(1524, 1016, 3048, 2032, 0x2000003u, modes, n, 75.0);
    if (idx != -1) {
        fprintf(stderr, "FAIL test 7: expected -1, got %ld\n", idx);
        return 1;
    }
    passed++;

    // 7. Brightness nudge cases
    if (fabsf(compute_brightness_nudge(0.44f) - 0.439f) > 1e-6f) {
        fprintf(stderr, "FAIL test 8: normal nudge mismatch\n");
        return 1;
    }
    if (fabsf(compute_brightness_nudge(0.005f) - 0.006f) > 1e-6f) {
        fprintf(stderr, "FAIL test 9: low nudge mismatch\n");
        return 1;
    }
    if (fabsf(compute_brightness_nudge(0.0f) - 0.001f) > 1e-6f) {
        fprintf(stderr, "FAIL test 10: zero nudge mismatch\n");
        return 1;
    }
    if (fabsf(compute_brightness_nudge(1.0f) - 0.999f) > 1e-6f) {
        fprintf(stderr, "FAIL test 11: max nudge mismatch\n");
        return 1;
    }
    if (fabsf(compute_brightness_nudge(-0.5f) - 0.001f) > 1e-6f ||
        fabsf(compute_brightness_nudge(1.5f) - 0.999f) > 1e-6f) {
        fprintf(stderr, "FAIL test 12: clamp nudge mismatch\n");
        return 1;
    }
    passed += 5;

    // 8. Refresh policy resolution (decoupled 60/120/manual/auto + explicit --lpm override)
    double hz = 0.0;
    if (!resolve_target_hz("60", false, -1, &hz) || fabs(hz - 60.0) > 0.1 ||
        !resolve_target_hz("60", true, -1, &hz) || fabs(hz - 60.0) > 0.1) {
        fprintf(stderr, "FAIL test 13: mode=60 must ignore LPM\n");
        return 1;
    }
    if (!resolve_target_hz("120", false, -1, &hz) || fabs(hz - 120.0) > 0.1 ||
        !resolve_target_hz("120", true, -1, &hz) || fabs(hz - 120.0) > 0.1) {
        fprintf(stderr, "FAIL test 14: mode=120 must ignore LPM\n");
        return 1;
    }
    if (resolve_target_hz("manual", false, -1, &hz) || resolve_target_hz("manual", true, -1, &hz)) {
        fprintf(stderr, "FAIL test 15: mode=manual must be no-op\n");
        return 1;
    }
    if (!resolve_target_hz("auto", false, -1, &hz) || fabs(hz - 120.0) > 0.1 ||
        !resolve_target_hz("auto", true, -1, &hz) || fabs(hz - 60.0) > 0.1) {
        fprintf(stderr, "FAIL test 16: mode=auto must track LPM\n");
        return 1;
    }
    if (!resolve_target_hz("60", false, 0, &hz) || fabs(hz - 120.0) > 0.1 ||
        !resolve_target_hz("120", false, 1, &hz) || fabs(hz - 60.0) > 0.1) {
        fprintf(stderr, "FAIL test 17: --lpm override must win\n");
        return 1;
    }
    if (!resolve_target_hz("bogus", false, -1, &hz) || fabs(hz - 60.0) > 0.1) {
        fprintf(stderr, "FAIL test 18: unknown mode must default to 60 Hz\n");
        return 1;
    }
    passed += 6;

    fprintf(stdout, "PASS: unixnu-lpm-refresh self-test (%d checks)\n", passed);
    return 0;
}

static void load_display_services(lpm_refresh_ctx_t *ctx) {
    ctx->ds_handle = dlopen(kDisplayServicesPath, RTLD_LAZY);
    if (!ctx->ds_handle) {
        return;
    }
    void *get_sym = dlsym(ctx->ds_handle, "DisplayServicesGetBrightness");
    void *set_sym = dlsym(ctx->ds_handle, "DisplayServicesSetBrightness");
    if (get_sym && set_sym) {
        memcpy(&ctx->ds_get, &get_sym, sizeof(ctx->ds_get));
        memcpy(&ctx->ds_set, &set_sym, sizeof(ctx->ds_set));
    }
}

static CGDirectDisplayID select_builtin_display(void) {
    CGDirectDisplayID displays[16];
    uint32_t count = 0;
    if (CGGetOnlineDisplayList(16, displays, &count) == kCGErrorSuccess) {
        for (uint32_t i = 0; i < count; ++i) {
            if (CGDisplayIsBuiltin(displays[i])) {
                return displays[i];
            }
        }
    }
    return CGMainDisplayID();
}

static bool resolve_lpm(const lpm_refresh_ctx_t *ctx) {
    if (ctx->lpm_override == 0 || ctx->lpm_override == 1) {
        return ctx->lpm_override != 0;
    }
    if (ctx->low_token != NOTIFY_TOKEN_INVALID) {
        uint64_t state = 0;
        if (notify_get_state(ctx->low_token, &state) == NOTIFY_STATUS_OK) {
            return state != 0;
        }
    }
    return [[NSProcessInfo processInfo] isLowPowerModeEnabled] ? true : false;
}

static double read_current_hz(CGDirectDisplayID display) {
    CGDisplayModeRef cur = CGDisplayCopyDisplayMode(display);
    if (!cur) return 0.0;
    double hz = CGDisplayModeGetRefreshRate(cur);
    CGDisplayModeRelease(cur);
    return hz;
}

static void apply_refresh_for_lpm(lpm_refresh_ctx_t *ctx, const char *trigger) {
    CGDirectDisplayID display = select_builtin_display();
    CGDisplayModeRef cur = CGDisplayCopyDisplayMode(display);
    if (!cur) {
        fprintf(stderr, "unixnu-lpm-refresh: trigger=%s display=%u no current mode\n",
                trigger, (unsigned)display);
        fflush(stderr);
        return;
    }

    char mode[32] = "60";
    read_refresh_mode(mode, sizeof(mode));
    bool lpm = resolve_lpm(ctx);
    double cur_hz = CGDisplayModeGetRefreshRate(cur);

    bool is_lpm_notify = (strncmp(trigger, "notify:lowpowermode", 19) == 0 ||
                          strncmp(trigger, "notify:powermode", 16) == 0);
    if (is_lpm_notify && ctx->lpm_override < 0 && strcmp(mode, "auto") != 0) {
        CFRelease(cur);
        write_state_file(ctx, mode, cur_hz, lpm, false);
        if (ctx->verbose) {
            fprintf(stderr, "unixnu-lpm-refresh: trigger=%s mode=%s lpm=%d ignored (decoupled)\n",
                    trigger, mode, lpm ? 1 : 0);
            fflush(stderr);
        }
        return;
    }

    double target_hz = 60.0;
    if (!resolve_target_hz(mode, lpm, ctx->lpm_override, &target_hz)) {
        CFRelease(cur);
        write_state_file(ctx, mode, cur_hz, lpm, false);
        if (ctx->verbose || ctx->once) {
            fprintf(stderr, "unixnu-lpm-refresh: trigger=%s display=%u mode=%s lpm=%d keep=%.2f (manual)\n",
                    trigger, (unsigned)display, mode, lpm ? 1 : 0, cur_hz);
            fflush(stderr);
        }
        return;
    }

    size_t clw = CGDisplayModeGetWidth(cur);
    size_t clh = CGDisplayModeGetHeight(cur);
    size_t cpw = CGDisplayModeGetPixelWidth(cur);
    size_t cph = CGDisplayModeGetPixelHeight(cur);
    uint32_t cflags = CGDisplayModeGetIOFlags(cur);
    CGDisplayModeRelease(cur);

    if (fabs(cur_hz - target_hz) < 1.0) {
        write_state_file(ctx, mode, cur_hz, lpm, false);
        if (ctx->verbose || ctx->once) {
            fprintf(stderr, "unixnu-lpm-refresh: trigger=%s display=%u mode=%s lpm=%d keep=%.2f\n",
                    trigger, (unsigned)display, mode, lpm ? 1 : 0, cur_hz);
            fflush(stderr);
        }
        return;
    }

    NSDictionary *opts = @{
        (__bridge NSString *)kCGDisplayShowDuplicateLowResolutionModes: @YES,
    };
    CFArrayRef modes = CGDisplayCopyAllDisplayModes(display, (__bridge CFDictionaryRef)opts);
    if (!modes) {
        fprintf(stderr, "unixnu-lpm-refresh: trigger=%s display=%u no mode list\n",
                trigger, (unsigned)display);
        fflush(stderr);
        return;
    }

    CFIndex cf_count = CFArrayGetCount(modes);
    size_t count = (cf_count > 0) ? (size_t)cf_count : 0;
    lpm_mode_candidate_t *candidates = count ? calloc(count, sizeof(lpm_mode_candidate_t)) : NULL;
    if (count && !candidates) {
        CFRelease(modes);
        return;
    }
    for (size_t i = 0; i < count; ++i) {
        CGDisplayModeRef m = (CGDisplayModeRef)CFArrayGetValueAtIndex(modes, (CFIndex)i);
        candidates[i].logical_w = CGDisplayModeGetWidth(m);
        candidates[i].logical_h = CGDisplayModeGetHeight(m);
        candidates[i].pixel_w = CGDisplayModeGetPixelWidth(m);
        candidates[i].pixel_h = CGDisplayModeGetPixelHeight(m);
        candidates[i].io_flags = CGDisplayModeGetIOFlags(m);
        candidates[i].hz = CGDisplayModeGetRefreshRate(m);
    }

    long best_idx = select_best_mode_index(clw, clh, cpw, cph, cflags, candidates, count, target_hz);
    free(candidates);

    if (best_idx < 0) {
        fprintf(stderr, "unixnu-lpm-refresh: trigger=%s display=%u lpm=%d no match for %.0fHz (%zux%zu px=%zux%zu)\n",
                trigger, (unsigned)display, lpm ? 1 : 0, target_hz, clw, clh, cpw, cph);
        fflush(stderr);
        CFRelease(modes);
        return;
    }

    CGDisplayModeRef best = (CGDisplayModeRef)CFArrayGetValueAtIndex(modes, (CFIndex)best_idx);
    double best_hz = CGDisplayModeGetRefreshRate(best);
    uint32_t best_flags = CGDisplayModeGetIOFlags(best);

    float saved_b = -1.0f;
    if (ctx->ds_get) {
        float val = -1.0f;
        if (ctx->ds_get(display, &val) == 0 && val >= 0.0f && val <= 1.0f) {
            saved_b = val;
        }
    }

    if (ctx->dry_run) {
        fprintf(stderr,
                "unixnu-lpm-refresh: dry-run trigger=%s display=%u lpm=%d %.2f->%.2f flags=0x%x->0x%x same_flags=%d b=%.3f\n",
                trigger, (unsigned)display, lpm ? 1 : 0, cur_hz, best_hz,
                cflags, best_flags, (cflags == best_flags) ? 1 : 0, saved_b);
        fflush(stderr);
        CFRelease(modes);
        return;
    }

    // Do not call CGConfigureDisplayFadeEffect: macOS 27.3 WindowServer unconditionally rejects
    // config opcode 4 with kCGErrorNotImplemented (1006), aborting the entire mode transaction.
    CGDisplayConfigRef cfg = NULL;
    CGError r1 = CGBeginDisplayConfiguration(&cfg);
    CGError r2 = (r1 == kCGErrorSuccess) ? CGConfigureDisplayWithDisplayMode(cfg, display, best, NULL)
                                         : kCGErrorFailure;
    CGError r3 = kCGErrorFailure;
    if (r2 == kCGErrorSuccess) {
        r3 = CGCompleteDisplayConfiguration(cfg, kCGConfigurePermanently);
    } else if (r1 == kCGErrorSuccess) {
        CGCancelDisplayConfiguration(cfg);
    }
    CFRelease(modes);

    if (r3 == kCGErrorSuccess && ctx->ds_set && saved_b >= 0.0f && saved_b <= 1.0f) {
        uint64_t my_gen = ++ctx->brightness_gen;
        float nudge = compute_brightness_nudge(saved_b);
        if (ctx->once) {
            usleep(200000);
            if (ctx->brightness_gen == my_gen) {
                ctx->ds_set(display, nudge);
                ctx->ds_set(display, saved_b);
            }
            usleep(400000);
            if (ctx->brightness_gen == my_gen) {
                ctx->ds_set(display, nudge);
                ctx->ds_set(display, saved_b);
            }
        } else {
            const int64_t delays_ms[] = {200, 600};
            for (size_t i = 0; i < sizeof(delays_ms) / sizeof(delays_ms[0]); ++i) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delays_ms[i] * NSEC_PER_MSEC),
                               dispatch_get_main_queue(), ^{
                    if (g_ctx.brightness_gen == my_gen && g_ctx.ds_set) {
                        g_ctx.ds_set(display, nudge);
                        g_ctx.ds_set(display, saved_b);
                    }
                });
            }
        }
    }

    fprintf(stderr, "unixnu-lpm-refresh: trigger=%s display=%u mode=%s lpm=%d %.2f->%.2f r=%d/%d/%d b=%.3f\n",
            trigger, (unsigned)display, mode, lpm ? 1 : 0, cur_hz, best_hz,
            (int)r1, (int)r2, (int)r3, saved_b);
    fflush(stderr);
    write_state_file(ctx, mode, (r3 == kCGErrorSuccess) ? best_hz : cur_hz, lpm, ctx->once);
}

static void schedule_sync(lpm_refresh_ctx_t *ctx, const char *trigger, uint64_t delay_ms) {
    uint64_t my_gen = ++ctx->sync_gen;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay_ms * NSEC_PER_MSEC)),
                   dispatch_get_main_queue(), ^{
        if (g_ctx.sync_gen == my_gen) {
            apply_refresh_for_lpm(&g_ctx, trigger);
        }
    });
}

static void cleanup_and_exit(int code) {
    if (g_ctx.low_token != NOTIFY_TOKEN_INVALID) {
        notify_cancel(g_ctx.low_token);
        g_ctx.low_token = NOTIFY_TOKEN_INVALID;
    }
    if (g_ctx.pm_token != NOTIFY_TOKEN_INVALID) {
        notify_cancel(g_ctx.pm_token);
        g_ctx.pm_token = NOTIFY_TOKEN_INVALID;
    }
    if (g_ctx.mode_token != NOTIFY_TOKEN_INVALID) {
        notify_cancel(g_ctx.mode_token);
        g_ctx.mode_token = NOTIFY_TOKEN_INVALID;
    }
    if (g_ctx.ds_handle) {
        dlclose(g_ctx.ds_handle);
        g_ctx.ds_handle = NULL;
    }
    exit(code);
}

static void usage(FILE *out) {
    fprintf(out,
            "Usage: unixnu-lpm-refresh [options]\n"
            "  --status                   Print current mode, Hz, and LPM state\n"
            "  --mode 60|120|manual|auto  Persist refresh policy (default: 60) and apply now\n"
            "  --toggle                   Toggle between 60 Hz and 120 Hz and persist\n"
            "  --once                     Run a single sync pass and exit\n"
            "  --dry-run                  Resolve and log target mode without changing display\n"
            "  --lpm 0|1                  Override Low Power Mode state (testing)\n"
            "  --verbose                  Log no-op keep events\n"
            "  --self-test                Run pure unit tests and exit\n"
            "  --help                     Show this help\n");
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        bool want_status = false;
        bool want_toggle = false;
        const char *set_mode = NULL;

        for (int i = 1; i < argc; ++i) {
            const char *arg = argv[i];
            if (strcmp(arg, "--status") == 0) {
                want_status = true;
            } else if (strcmp(arg, "--toggle") == 0) {
                want_toggle = true;
            } else if (strcmp(arg, "--mode") == 0) {
                if (i + 1 >= argc) {
                    fprintf(stderr, "unixnu-lpm-refresh: --mode requires 60|120|manual|auto\n");
                    return 2;
                }
                const char *val = argv[++i];
                if (!is_valid_mode_str(val)) {
                    fprintf(stderr, "unixnu-lpm-refresh: invalid --mode '%s' (expected 60|120|manual|auto)\n", val);
                    return 2;
                }
                set_mode = val;
            } else if (strcmp(arg, "--once") == 0) {
                g_ctx.once = true;
            } else if (strcmp(arg, "--dry-run") == 0) {
                g_ctx.dry_run = true;
            } else if (strcmp(arg, "--verbose") == 0) {
                g_ctx.verbose = true;
            } else if (strcmp(arg, "--self-test") == 0) {
                return run_self_test();
            } else if (strcmp(arg, "--lpm") == 0) {
                if (i + 1 >= argc) {
                    fprintf(stderr, "unixnu-lpm-refresh: --lpm requires 0 or 1\n");
                    return 2;
                }
                const char *val = argv[++i];
                if (strcmp(val, "0") == 0) {
                    g_ctx.lpm_override = 0;
                } else if (strcmp(val, "1") == 0) {
                    g_ctx.lpm_override = 1;
                } else {
                    fprintf(stderr, "unixnu-lpm-refresh: invalid --lpm '%s' (expected 0 or 1)\n", val);
                    return 2;
                }
            } else if (strcmp(arg, "--help") == 0 || strcmp(arg, "-h") == 0) {
                usage(stdout);
                return 0;
            } else {
                fprintf(stderr, "unixnu-lpm-refresh: unknown option '%s'\n", arg);
                usage(stderr);
                return 2;
            }
        }

        load_display_services(&g_ctx);

        if (want_status || want_toggle || set_mode) {
            uint32_t st = notify_register_check(kLowPowerNotify, &g_ctx.low_token);
            if (st != NOTIFY_STATUS_OK) {
                g_ctx.low_token = NOTIFY_TOKEN_INVALID;
            }
            CGDirectDisplayID display = select_builtin_display();
            if (want_toggle) {
                double cur_hz = read_current_hz(display);
                set_mode = (cur_hz < 90.0) ? "120" : "60";
            }
            if (set_mode) {
                write_refresh_mode(set_mode);
                notify_post(kRefreshModeNotify);
                g_ctx.once = true;
                apply_refresh_for_lpm(&g_ctx, want_toggle ? "toggle" : "mode");
            }
            char mode[32] = "60";
            read_refresh_mode(mode, sizeof(mode));
            double cur_hz = read_current_hz(display);
            bool lpm = resolve_lpm(&g_ctx);
            write_state_file(&g_ctx, mode, cur_hz, lpm, true);
            fprintf(stdout, "mode=%s hz=%.0f lpm=%d\n", mode, cur_hz, lpm ? 1 : 0);
            fflush(stdout);
            cleanup_and_exit(0);
        }

        if (g_ctx.once) {
            uint32_t st = notify_register_check(kLowPowerNotify, &g_ctx.low_token);
            if (st != NOTIFY_STATUS_OK) {
                g_ctx.low_token = NOTIFY_TOKEN_INVALID;
            }
            apply_refresh_for_lpm(&g_ctx, "once");
            cleanup_and_exit(0);
        }

        signal(SIGTERM, SIG_IGN);
        signal(SIGINT, SIG_IGN);
        g_ctx.sigterm_source = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0,
                                                      dispatch_get_main_queue());
        if (g_ctx.sigterm_source) {
            dispatch_source_set_event_handler(g_ctx.sigterm_source, ^{ cleanup_and_exit(0); });
            dispatch_resume(g_ctx.sigterm_source);
        }
        g_ctx.sigint_source = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGINT, 0,
                                                     dispatch_get_main_queue());
        if (g_ctx.sigint_source) {
            dispatch_source_set_event_handler(g_ctx.sigint_source, ^{ cleanup_and_exit(0); });
            dispatch_resume(g_ctx.sigint_source);
        }

        uint32_t st = notify_register_dispatch(kLowPowerNotify, &g_ctx.low_token,
                                               dispatch_get_main_queue(), ^(int token) {
            (void)token;
            schedule_sync(&g_ctx, "notify:lowpowermode", 50);
        });
        if (st != NOTIFY_STATUS_OK) {
            g_ctx.low_token = NOTIFY_TOKEN_INVALID;
        }

        st = notify_register_dispatch(kPowerModeNotify, &g_ctx.pm_token,
                                      dispatch_get_main_queue(), ^(int token) {
            (void)token;
            schedule_sync(&g_ctx, "notify:powermode", 50);
        });
        if (st != NOTIFY_STATUS_OK) {
            g_ctx.pm_token = NOTIFY_TOKEN_INVALID;
        }

        st = notify_register_dispatch(kRefreshModeNotify, &g_ctx.mode_token,
                                      dispatch_get_main_queue(), ^(int token) {
            (void)token;
            schedule_sync(&g_ctx, "notify:mode", 50);
        });
        if (st != NOTIFY_STATUS_OK) {
            g_ctx.mode_token = NOTIFY_TOKEN_INVALID;
        }

        schedule_sync(&g_ctx, "startup", 1000);
        dispatch_main();
    }
    return 0;
}
