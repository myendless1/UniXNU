// SPDX-License-Identifier: BSD-2-Clause-Patent
// Automatic display rotation daemon + toggle CLI for macOS 27 on UniXNU boards.
//
// Reads ShengOrient (0..3 -> 0/90/180/270 deg) and ShengOrientSeq from IODeviceTree:/chosen,
// rotates the built-in display via SkyLight's SLSSetDisplayRotation while preserving
// DisplayServices brightness, and exposes a simple preferences + Darwin notification +
// JSON state file + CLI contract for desktop apps and menu bar utilities.

#import <CoreFoundation/CoreFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>

#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <notify.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>

typedef CGError (*sls_set_display_rotation_fn)(CGDirectDisplayID, int);
typedef int (*ds_get_brightness_fn)(CGDirectDisplayID, float *);
typedef int (*ds_set_brightness_fn)(CGDirectDisplayID, float);

static const char kChangedNotify[] = "org.unixnu.auto-rotate.changed";
static const char kRunStatePath[] = "/var/run/unixnu/auto-rotate-state.json";
static const char kStatePath[] = "/tmp/unixnu-auto-rotate-state.json";
static const char kSkyLightPath[] =
    "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight";
static const char kDisplayServicesPath[] =
    "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices";
static const char kChosenPath[] = "IODeviceTree:/chosen";

static CFStringRef const kPrefsDomain = CFSTR("org.unixnu.auto-rotate");
static CFStringRef const kKeyEnabled = CFSTR("enabled");
static CFStringRef const kKeyOffset = CFSTR("offset");
static CFStringRef const kKeySwap90_270 = CFSTR("swap90_270");
static const int kDefaultOffset = 0; /* Board-agnostic; ShengOrient kernel publishes true 0..3 */

typedef struct {
    bool enabled;
    int offset;
    bool swap90_270;
} auto_rotate_prefs_t;

typedef struct {
    bool has_sensor;
    int orient;
    uint32_t seq;
} sensor_sample_t;

typedef struct {
    auto_rotate_prefs_t prefs;
    io_registry_entry_t chosen;
    void *sl_handle;
    sls_set_display_rotation_fn sls_set_rotation;
    void *ds_handle;
    ds_get_brightness_fn ds_get;
    ds_set_brightness_fn ds_set;

    bool verbose;
    bool was_enabled;
    bool has_last_seq;
    uint32_t last_seq;
    bool was_asleep;
    bool has_published_state;
    bool pub_enabled;
    int pub_orient;
    uint32_t pub_seq;
    int pub_cur_deg;
    int pub_offset;
    bool pub_swap;
    uint64_t timer_interval_ms;
    uint64_t brightness_gen;
    uint32_t daemon_pid;

    int notify_token;
    dispatch_source_t poll_timer;
    dispatch_source_t sigterm_source;
    dispatch_source_t sigint_source;
} auto_rotate_ctx_t;

static auto_rotate_ctx_t g_ctx = {
    .prefs = {true, kDefaultOffset, false},
    .chosen = MACH_PORT_NULL,
    .sl_handle = NULL,
    .sls_set_rotation = NULL,
    .ds_handle = NULL,
    .ds_get = NULL,
    .ds_set = NULL,
    .verbose = false,
    .was_enabled = false,
    .has_last_seq = false,
    .last_seq = 0,
    .was_asleep = false,
    .has_published_state = false,
    .pub_enabled = false,
    .pub_orient = -1,
    .pub_seq = 0,
    .pub_cur_deg = -1,
    .pub_offset = 0,
    .pub_swap = false,
    .timer_interval_ms = 0,
    .brightness_gen = 0,
    .daemon_pid = 0,
    .notify_token = NOTIFY_TOKEN_INVALID,
    .poll_timer = NULL,
    .sigterm_source = NULL,
    .sigint_source = NULL,
};

static int normalize_degrees(int deg) {
    if (deg % 90 != 0) {
        return -1;
    }
    int r = deg % 360;
    if (r < 0) {
        r += 360;
    }
    return r;
}

static int orient_to_degrees(int orient, int offset, bool swap90_270) {
    if (orient < 0 || orient > 3) {
        return -1;
    }
    int norm_offset = normalize_degrees(offset);
    if (norm_offset < 0) {
        return -1;
    }
    int deg = (orient & 3) * 90;
    if (swap90_270) {
        if (deg == 90) {
            deg = 270;
        } else if (deg == 270) {
            deg = 90;
        }
    }
    deg = (deg + norm_offset) % 360;
    if (deg < 0) {
        deg += 360;
    }
    return deg;
}

static int64_t now_epoch_ms(void) {
    struct timeval tv;
    if (gettimeofday(&tv, NULL) != 0) {
        return 0;
    }
    return (int64_t)tv.tv_sec * 1000LL + (int64_t)(tv.tv_usec / 1000);
}

static int format_state_json(char *buf,
                             size_t cap,
                             const auto_rotate_prefs_t *prefs,
                             const sensor_sample_t *sample,
                             int sensor_deg,
                             int current_deg,
                             CGDirectDisplayID display_id,
                             uint32_t daemon_pid,
                             int64_t updated_ms) {
    if (!buf || cap == 0 || !prefs || !sample) {
        return -1;
    }
    int n = snprintf(buf,
                     cap,
                     "{\"enabled\":%s,\"sensor_orient\":%d,\"sensor_seq\":%u,"
                     "\"sensor_degrees\":%d,\"current_degrees\":%d,\"display_id\":%u,"
                     "\"offset\":%d,\"swap90_270\":%s,\"daemon_pid\":%u,\"updated_ms\":%lld}\n",
                     prefs->enabled ? "true" : "false",
                     sample->has_sensor ? sample->orient : -1,
                     sample->has_sensor ? sample->seq : 0u,
                     sensor_deg,
                     current_deg,
                     (unsigned)display_id,
                     prefs->offset,
                     prefs->swap90_270 ? "true" : "false",
                     daemon_pid,
                     (long long)updated_ms);
    if (n < 0 || (size_t)n >= cap) {
        return -1;
    }
    return n;
}

static void write_one_state_file_atomic(const char *path, const char *json, size_t len) {
    if (!path || !json || len == 0) {
        return;
    }
    char tmp_path[160];
    int tn = snprintf(tmp_path, sizeof(tmp_path), "%s.tmp.%u", path, (unsigned)getpid());
    if (tn < 0 || (size_t)tn >= sizeof(tmp_path)) {
        return;
    }
    int fd = open(tmp_path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0644);
    if (fd < 0) {
        return;
    }
    size_t off = 0;
    bool ok = true;
    while (off < len) {
        ssize_t w = write(fd, json + off, len - off);
        if (w < 0) {
            if (errno == EINTR) {
                continue;
            }
            ok = false;
            break;
        }
        off += (size_t)w;
    }
    if (close(fd) != 0) {
        ok = false;
    }
    if (ok) {
        (void)chmod(tmp_path, 0644);
        if (rename(tmp_path, path) != 0) {
            (void)unlink(tmp_path);
        }
    } else {
        (void)unlink(tmp_path);
    }
}

static void write_state_file_atomic(const char *json, size_t len) {
    write_one_state_file_atomic(kRunStatePath, json, len);
    write_one_state_file_atomic(kStatePath, json, len);
}

static void load_prefs(auto_rotate_prefs_t *prefs) {
    prefs->enabled = true;
    prefs->offset = kDefaultOffset;
    prefs->swap90_270 = false;

    CFPreferencesAppSynchronize(kPrefsDomain);

    CFPropertyListRef en_ref = CFPreferencesCopyAppValue(kKeyEnabled, kPrefsDomain);
    if (en_ref) {
        if (CFGetTypeID(en_ref) == CFBooleanGetTypeID()) {
            prefs->enabled = CFBooleanGetValue((CFBooleanRef)en_ref);
        } else if (CFGetTypeID(en_ref) == CFNumberGetTypeID()) {
            int val = 1;
            if (CFNumberGetValue((CFNumberRef)en_ref, kCFNumberIntType, &val)) {
                prefs->enabled = (val != 0);
            }
        }
        CFRelease(en_ref);
    }

    CFPropertyListRef off_ref = CFPreferencesCopyAppValue(kKeyOffset, kPrefsDomain);
    if (off_ref) {
        if (CFGetTypeID(off_ref) == CFNumberGetTypeID()) {
            int val = 0;
            if (CFNumberGetValue((CFNumberRef)off_ref, kCFNumberIntType, &val)) {
                int norm = normalize_degrees(val);
                if (norm >= 0) {
                    prefs->offset = norm;
                }
            }
        }
        CFRelease(off_ref);
    }

    CFPropertyListRef swap_ref = CFPreferencesCopyAppValue(kKeySwap90_270, kPrefsDomain);
    if (swap_ref) {
        if (CFGetTypeID(swap_ref) == CFBooleanGetTypeID()) {
            prefs->swap90_270 = CFBooleanGetValue((CFBooleanRef)swap_ref);
        } else if (CFGetTypeID(swap_ref) == CFNumberGetTypeID()) {
            int val = 0;
            if (CFNumberGetValue((CFNumberRef)swap_ref, kCFNumberIntType, &val)) {
                prefs->swap90_270 = (val != 0);
            }
        }
        CFRelease(swap_ref);
    }
}

static bool save_bool_pref(CFStringRef key, bool value) {
    CFPreferencesSetAppValue(key, value ? kCFBooleanTrue : kCFBooleanFalse, kPrefsDomain);
    return CFPreferencesAppSynchronize(kPrefsDomain);
}

static bool save_int_pref(CFStringRef key, int value) {
    CFNumberRef num = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &value);
    if (!num) {
        return false;
    }
    CFPreferencesSetAppValue(key, num, kPrefsDomain);
    CFRelease(num);
    return CFPreferencesAppSynchronize(kPrefsDomain);
}

static bool read_cf_u32(io_registry_entry_t entry, CFStringRef key, uint32_t *out) {
    if (!entry || !out) {
        return false;
    }
    CFTypeRef val = IORegistryEntryCreateCFProperty(entry, key, kCFAllocatorDefault, 0);
    if (!val) {
        return false;
    }
    bool ok = false;
    if (CFGetTypeID(val) == CFNumberGetTypeID()) {
        int32_t v32 = 0;
        int64_t v64 = 0;
        if (CFNumberGetValue((CFNumberRef)val, kCFNumberSInt32Type, &v32)) {
            *out = (uint32_t)v32;
            ok = true;
        } else if (CFNumberGetValue((CFNumberRef)val, kCFNumberSInt64Type, &v64)) {
            *out = (uint32_t)v64;
            ok = true;
        }
    }
    CFRelease(val);
    return ok;
}

static void release_chosen(auto_rotate_ctx_t *ctx) {
    if (ctx->chosen != MACH_PORT_NULL) {
        IOObjectRelease(ctx->chosen);
        ctx->chosen = MACH_PORT_NULL;
    }
}

static bool read_sensor(auto_rotate_ctx_t *ctx, sensor_sample_t *sample) {
    sample->has_sensor = false;
    sample->orient = -1;
    sample->seq = 0;

    if (ctx->chosen == MACH_PORT_NULL) {
        ctx->chosen = IORegistryEntryFromPath(kIOMainPortDefault, kChosenPath);
    }
    if (ctx->chosen == MACH_PORT_NULL) {
        return false;
    }
    uint32_t orient_u32 = 0;
    uint32_t seq_u32 = 0;
    if (!read_cf_u32(ctx->chosen, CFSTR("ShengOrient"), &orient_u32)) {
        // Re-acquire once in case the handle became stale.
        release_chosen(ctx);
        ctx->chosen = IORegistryEntryFromPath(kIOMainPortDefault, kChosenPath);
        if (ctx->chosen == MACH_PORT_NULL ||
            !read_cf_u32(ctx->chosen, CFSTR("ShengOrient"), &orient_u32)) {
            return false;
        }
    }
    (void)read_cf_u32(ctx->chosen, CFSTR("ShengOrientSeq"), &seq_u32);
    if ((int32_t)orient_u32 < 0 || (int32_t)orient_u32 > 3) {
        return false;
    }
    sample->has_sensor = true;
    sample->orient = (int)orient_u32;
    sample->seq = seq_u32;
    return true;
}

static void load_frameworks(auto_rotate_ctx_t *ctx) {
    if (!ctx->sl_handle) {
        ctx->sl_handle = dlopen(kSkyLightPath, RTLD_LAZY);
        if (ctx->sl_handle) {
            void *sym = dlsym(ctx->sl_handle, "SLSSetDisplayRotation");
            if (sym) {
                memcpy(&ctx->sls_set_rotation, &sym, sizeof(ctx->sls_set_rotation));
            }
        }
    }
    if (!ctx->ds_handle) {
        ctx->ds_handle = dlopen(kDisplayServicesPath, RTLD_LAZY);
        if (ctx->ds_handle) {
            void *get_sym = dlsym(ctx->ds_handle, "DisplayServicesGetBrightness");
            void *set_sym = dlsym(ctx->ds_handle, "DisplayServicesSetBrightness");
            if (get_sym && set_sym) {
                memcpy(&ctx->ds_get, &get_sym, sizeof(ctx->ds_get));
                memcpy(&ctx->ds_set, &set_sym, sizeof(ctx->ds_set));
            }
        }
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

static int current_display_degrees(CGDirectDisplayID display) {
    double raw = CGDisplayRotation(display);
    int deg = (int)llround(raw) % 360;
    if (deg < 0) {
        deg += 360;
    }
    return deg;
}

static bool apply_display_rotation(auto_rotate_ctx_t *ctx,
                                   CGDirectDisplayID display,
                                   int target_deg,
                                   bool allow_async_restore) {
    load_frameworks(ctx);
    if (!ctx->sls_set_rotation) {
        fprintf(stderr, "unixnu-auto-rotate: SLSSetDisplayRotation unavailable\n");
        return false;
    }
    if (CGDisplayIsAsleep(display)) {
        if (ctx->verbose) {
            fprintf(stderr, "unixnu-auto-rotate: display=%u asleep, skip rotate=%d\n",
                    (unsigned)display, target_deg);
        }
        return false;
    }
    int cur_deg = current_display_degrees(display);
    if (cur_deg == target_deg) {
        return true;
    }

    float saved_brightness = -1.0f;
    if (ctx->ds_get && ctx->ds_set) {
        float b = 0.0f;
        if (ctx->ds_get(display, &b) == 0 && b >= 0.0f && b <= 1.0f) {
            saved_brightness = b;
        }
    }

    CGError err = ctx->sls_set_rotation(display, target_deg);
    if (err != kCGErrorSuccess) {
        fprintf(stderr,
                "unixnu-auto-rotate: SLSSetDisplayRotation(display=%u, deg=%d) failed err=%d\n",
                (unsigned)display, target_deg, (int)err);
        return false;
    }

    if (ctx->verbose) {
        fprintf(stderr,
                "unixnu-auto-rotate: rotated display=%u %d->%d b=%.3f\n",
                (unsigned)display, cur_deg, target_deg,
                saved_brightness >= 0.0f ? saved_brightness : -1.0f);
    }

    if (allow_async_restore && saved_brightness >= 0.0f && ctx->ds_get && ctx->ds_set) {
        uint64_t gen = ++ctx->brightness_gen;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 150 * NSEC_PER_MSEC),
                       dispatch_get_main_queue(),
                       ^{
                           if (g_ctx.brightness_gen != gen) {
                               return;
                           }
                           float now_b = 0.0f;
                           if (g_ctx.ds_get && g_ctx.ds_set &&
                               g_ctx.ds_get(display, &now_b) == 0 &&
                               fabsf(now_b - saved_brightness) > 0.01f) {
                               (void)g_ctx.ds_set(display, saved_brightness);
                           }
                       });
    }
    return true;
}

static void publish_state_snapshot(auto_rotate_ctx_t *ctx,
                                   const sensor_sample_t *sample,
                                   CGDirectDisplayID display,
                                   char *out_json,
                                   size_t out_cap) {
    int sensor_deg = sample->has_sensor
                         ? orient_to_degrees(sample->orient, ctx->prefs.offset, ctx->prefs.swap90_270)
                         : -1;
    int cur_deg = current_display_degrees(display);
    char stack_buf[512];
    char *buf = out_json ? out_json : stack_buf;
    size_t cap = out_json ? out_cap : sizeof(stack_buf);
    int n = format_state_json(buf,
                              cap,
                              &ctx->prefs,
                              sample,
                              sensor_deg,
                              cur_deg,
                              display,
                              ctx->daemon_pid,
                              now_epoch_ms());
    if (n > 0) {
        write_state_file_atomic(buf, (size_t)n);
    }
}

static void read_existing_daemon_pid(auto_rotate_ctx_t *ctx) {
    FILE *fp = fopen(kRunStatePath, "r");
    if (!fp) {
        fp = fopen(kStatePath, "r");
    }
    if (!fp) {
        return;
    }
    char buf[512];
    size_t n = fread(buf, 1, sizeof(buf) - 1, fp);
    fclose(fp);
    buf[n] = '\0';
    const char *p = strstr(buf, "\"daemon_pid\":");
    if (!p) {
        return;
    }
    p += strlen("\"daemon_pid\":");
    char *end = NULL;
    unsigned long pid = strtoul(p, &end, 10);
    if (end != p && pid > 0 && pid < 0x7fffffffUL && kill((pid_t)pid, 0) == 0) {
        ctx->daemon_pid = (uint32_t)pid;
    }
}

static void update_timer_interval(auto_rotate_ctx_t *ctx, uint64_t interval_ms, uint64_t leeway_ms) {
    if (!ctx->poll_timer || ctx->timer_interval_ms == interval_ms) {
        return;
    }
    ctx->timer_interval_ms = interval_ms;
    dispatch_source_set_timer(ctx->poll_timer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)interval_ms * (int64_t)NSEC_PER_MSEC),
                              interval_ms * NSEC_PER_MSEC,
                              leeway_ms * NSEC_PER_MSEC);
}

static void daemon_tick(auto_rotate_ctx_t *ctx, bool force_sync) {
    if (force_sync) {
        load_prefs(&ctx->prefs);
    } else {
        // Pick up raw `defaults write org.unixnu.auto-rotate ...` even without notification.
        load_prefs(&ctx->prefs);
    }

    sensor_sample_t sample;
    (void)read_sensor(ctx, &sample);
    CGDirectDisplayID display = select_builtin_display();
    bool asleep = CGDisplayIsAsleep(display);
    bool woke_up = ctx->was_asleep && !asleep;
    ctx->was_asleep = asleep;

    int target_deg = sample.has_sensor
                         ? orient_to_degrees(sample.orient, ctx->prefs.offset, ctx->prefs.swap90_270)
                         : -1;
    bool enabled_now = ctx->prefs.enabled;
    bool became_enabled = enabled_now && !ctx->was_enabled;
    bool seq_changed = sample.has_sensor && (!ctx->has_last_seq || sample.seq != ctx->last_seq);

    if (enabled_now && !asleep && sample.has_sensor && target_deg >= 0) {
        if (force_sync || became_enabled || seq_changed || woke_up) {
            (void)apply_display_rotation(ctx, display, target_deg, true);
            ctx->has_last_seq = true;
            ctx->last_seq = sample.seq;
        }
    } else if (sample.has_sensor && !ctx->has_last_seq) {
        ctx->has_last_seq = true;
        ctx->last_seq = sample.seq;
    }

    ctx->was_enabled = enabled_now;
    int cur_deg = current_display_degrees(display);
    int sample_orient = sample.has_sensor ? sample.orient : -1;
    uint32_t sample_seq = sample.has_sensor ? sample.seq : 0u;
    bool state_changed = !ctx->has_published_state ||
                         ctx->pub_enabled != enabled_now ||
                         ctx->pub_orient != sample_orient ||
                         ctx->pub_seq != sample_seq ||
                         ctx->pub_cur_deg != cur_deg ||
                         ctx->pub_offset != ctx->prefs.offset ||
                         ctx->pub_swap != ctx->prefs.swap90_270;
    if (force_sync || state_changed) {
        publish_state_snapshot(ctx, &sample, display, NULL, 0);
        ctx->has_published_state = true;
        ctx->pub_enabled = enabled_now;
        ctx->pub_orient = sample_orient;
        ctx->pub_seq = sample_seq;
        ctx->pub_cur_deg = cur_deg;
        ctx->pub_offset = ctx->prefs.offset;
        ctx->pub_swap = ctx->prefs.swap90_270;
    }

    if (enabled_now && !asleep && sample.has_sensor) {
        update_timer_interval(ctx, 250, 50);
    } else {
        update_timer_interval(ctx, 2000, 500);
    }
}

static int run_self_test(void) {
    int passed = 0;

    // normalize_degrees
    if (normalize_degrees(0) != 0 || normalize_degrees(90) != 90 ||
        normalize_degrees(180) != 180 || normalize_degrees(270) != 270 ||
        normalize_degrees(360) != 0 || normalize_degrees(-90) != 270 ||
        normalize_degrees(-180) != 180 || normalize_degrees(45) != -1 ||
        normalize_degrees(1) != -1) {
        fprintf(stderr, "FAIL: normalize_degrees\n");
        return 1;
    }
    passed += 9;

    // orient_to_degrees across all 4 orientations and all 4 offsets
    for (int orient = 0; orient < 4; ++orient) {
        for (int oi = 0; oi < 4; ++oi) {
            int offset = oi * 90;
            int got = orient_to_degrees(orient, offset, false);
            int want = (orient * 90 + offset) % 360;
            if (got != want) {
                fprintf(stderr, "FAIL: orient=%d offset=%d got=%d want=%d\n", orient, offset, got, want);
                return 1;
            }
            passed++;
        }
    }

    // swap90_270 checks
    if (orient_to_degrees(0, 0, true) != 0 ||
        orient_to_degrees(1, 0, true) != 270 ||
        orient_to_degrees(2, 0, true) != 180 ||
        orient_to_degrees(3, 0, true) != 90 ||
        orient_to_degrees(1, 90, true) != 0 ||
        orient_to_degrees(3, 90, true) != 180) {
        fprintf(stderr, "FAIL: swap90_270 mapping\n");
        return 1;
    }
    passed += 6;

    // Default board-agnostic mapping with kDefaultOffset (0 deg):
    // ShengOrient 0 -> 0, 1 -> 90, 2 -> 180, 3 -> 270.
    if (orient_to_degrees(0, kDefaultOffset, false) != 0 ||
        orient_to_degrees(1, kDefaultOffset, false) != 90 ||
        orient_to_degrees(2, kDefaultOffset, false) != 180 ||
        orient_to_degrees(3, kDefaultOffset, false) != 270) {
        fprintf(stderr, "FAIL: default offset mapping\n");
        return 1;
    }
    passed += 4;

    // Invalid inputs
    if (orient_to_degrees(-1, 0, false) != -1 ||
        orient_to_degrees(4, 0, false) != -1 ||
        orient_to_degrees(0, 45, false) != -1) {
        fprintf(stderr, "FAIL: invalid input handling\n");
        return 1;
    }
    passed += 3;

    // State JSON formatting
    auto_rotate_prefs_t prefs = {true, 90, false};
    sensor_sample_t sample = {true, 3, 7};
    char json[512];
    int n = format_state_json(json, sizeof(json), &prefs, &sample, 0, 270, 1, 4242, 1700000000123LL);
    if (n <= 0 ||
        !strstr(json, "\"enabled\":true") ||
        !strstr(json, "\"sensor_orient\":3") ||
        !strstr(json, "\"sensor_seq\":7") ||
        !strstr(json, "\"sensor_degrees\":0") ||
        !strstr(json, "\"current_degrees\":270") ||
        !strstr(json, "\"display_id\":1") ||
        !strstr(json, "\"offset\":90") ||
        !strstr(json, "\"swap90_270\":false") ||
        !strstr(json, "\"daemon_pid\":4242") ||
        !strstr(json, "\"updated_ms\":1700000000123")) {
        fprintf(stderr, "FAIL: state JSON format: %s\n", json);
        return 1;
    }
    passed += 10;

    // Missing sensor JSON formatting
    sensor_sample_t empty = {false, -1, 0};
    prefs.enabled = false;
    n = format_state_json(json, sizeof(json), &prefs, &empty, -1, 0, 1, 0, 100LL);
    if (n <= 0 || !strstr(json, "\"enabled\":false") || !strstr(json, "\"sensor_orient\":-1") ||
        !strstr(json, "\"sensor_degrees\":-1")) {
        fprintf(stderr, "FAIL: empty sensor JSON format: %s\n", json);
        return 1;
    }
    passed += 3;

    fprintf(stdout, "PASS: unixnu-auto-rotate self-test (%d checks)\n", passed);
    return 0;
}

static void print_usage(FILE *out) {
    fprintf(out,
            "Usage: unixnu-auto-rotate [options]\n"
            "  (no args)              Run background auto-rotation LaunchAgent\n"
            "  --status               Print live JSON status snapshot\n"
            "  --enable               Enable auto-rotation and apply sensor orientation\n"
            "  --disable              Disable auto-rotation (lock current orientation)\n"
            "  --toggle               Toggle auto-rotation on/off\n"
            "  --rotate <0|90|180|270> Rotate built-in display (disables auto unless --keep-auto)\n"
            "  --keep-auto            Keep auto-rotation enabled when used with --rotate\n"
            "  --set-offset <0|90|180|270> Set sensor angular offset (default 0)\n"
            "  --swap-90-270 <0|1>    Swap 90 and 270 degree sensor mappings\n"
            "  --once                 One-shot read and apply if enabled\n"
            "  --verbose              Log rotations and skips to stderr\n"
            "  --self-test            Run pure unit tests\n"
            "  --help                 Show this help\n");
}

static void print_status_json(auto_rotate_ctx_t *ctx) {
    load_prefs(&ctx->prefs);
    read_existing_daemon_pid(ctx);
    sensor_sample_t sample;
    (void)read_sensor(ctx, &sample);
    CGDirectDisplayID display = select_builtin_display();
    char json[512];
    publish_state_snapshot(ctx, &sample, display, json, sizeof(json));
    fputs(json, stdout);
}

static void cleanup_and_exit(int code) {
    if (g_ctx.poll_timer) {
        dispatch_source_cancel(g_ctx.poll_timer);
        g_ctx.poll_timer = NULL;
    }
    if (g_ctx.notify_token != NOTIFY_TOKEN_INVALID) {
        notify_cancel(g_ctx.notify_token);
        g_ctx.notify_token = NOTIFY_TOKEN_INVALID;
    }
    release_chosen(&g_ctx);
    exit(code);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        bool do_status = false;
        bool do_enable = false;
        bool do_disable = false;
        bool do_toggle = false;
        bool do_once = false;
        bool do_rotate = false;
        bool keep_auto = false;
        int rotate_deg = -1;
        bool do_set_offset = false;
        int offset_deg = 0;
        bool do_set_swap = false;
        bool swap_val = false;

        for (int i = 1; i < argc; ++i) {
            const char *arg = argv[i];
            if (strcmp(arg, "--help") == 0 || strcmp(arg, "-h") == 0) {
                print_usage(stdout);
                return 0;
            } else if (strcmp(arg, "--self-test") == 0) {
                return run_self_test();
            } else if (strcmp(arg, "--verbose") == 0 || strcmp(arg, "-v") == 0) {
                g_ctx.verbose = true;
            } else if (strcmp(arg, "--status") == 0) {
                do_status = true;
            } else if (strcmp(arg, "--enable") == 0) {
                do_enable = true;
            } else if (strcmp(arg, "--disable") == 0) {
                do_disable = true;
            } else if (strcmp(arg, "--toggle") == 0) {
                do_toggle = true;
            } else if (strcmp(arg, "--once") == 0) {
                do_once = true;
            } else if (strcmp(arg, "--keep-auto") == 0) {
                keep_auto = true;
            } else if (strcmp(arg, "--rotate") == 0) {
                if (i + 1 >= argc) {
                    fprintf(stderr, "unixnu-auto-rotate: --rotate requires 0|90|180|270\n");
                    return 2;
                }
                char *end = NULL;
                long v = strtol(argv[++i], &end, 10);
                if (end == argv[i] || *end != '\0' || (rotate_deg = normalize_degrees((int)v)) < 0) {
                    fprintf(stderr, "unixnu-auto-rotate: invalid --rotate angle (expected 0|90|180|270)\n");
                    return 2;
                }
                do_rotate = true;
            } else if (strcmp(arg, "--set-offset") == 0) {
                if (i + 1 >= argc) {
                    fprintf(stderr, "unixnu-auto-rotate: --set-offset requires 0|90|180|270\n");
                    return 2;
                }
                char *end = NULL;
                long v = strtol(argv[++i], &end, 10);
                if (end == argv[i] || *end != '\0' || (offset_deg = normalize_degrees((int)v)) < 0) {
                    fprintf(stderr, "unixnu-auto-rotate: invalid --set-offset angle (expected 0|90|180|270)\n");
                    return 2;
                }
                do_set_offset = true;
            } else if (strcmp(arg, "--swap-90-270") == 0) {
                if (i + 1 >= argc ||
                    (strcmp(argv[i + 1], "0") != 0 && strcmp(argv[i + 1], "1") != 0)) {
                    fprintf(stderr, "unixnu-auto-rotate: --swap-90-270 requires 0 or 1\n");
                    return 2;
                }
                swap_val = (strcmp(argv[++i], "1") == 0);
                do_set_swap = true;
            } else {
                fprintf(stderr, "unixnu-auto-rotate: unknown option: %s\n", arg);
                print_usage(stderr);
                return 2;
            }
        }

        int cli_actions = (do_status ? 1 : 0) + (do_enable ? 1 : 0) + (do_disable ? 1 : 0) +
                          (do_toggle ? 1 : 0) + (do_rotate ? 1 : 0) + (do_set_offset ? 1 : 0) +
                          (do_set_swap ? 1 : 0) + (do_once ? 1 : 0);
        if (cli_actions > 0) {
            int rc = 0;
            load_prefs(&g_ctx.prefs);
            bool modified = false;
            bool should_sync_sensor = false;

            if (do_set_offset) {
                if (!save_int_pref(kKeyOffset, offset_deg)) {
                    rc = 1;
                }
                g_ctx.prefs.offset = offset_deg;
                modified = true;
                should_sync_sensor = g_ctx.prefs.enabled;
            }
            if (do_set_swap) {
                if (!save_bool_pref(kKeySwap90_270, swap_val)) {
                    rc = 1;
                }
                g_ctx.prefs.swap90_270 = swap_val;
                modified = true;
                should_sync_sensor = g_ctx.prefs.enabled;
            }
            if (do_enable) {
                if (!save_bool_pref(kKeyEnabled, true)) {
                    rc = 1;
                }
                g_ctx.prefs.enabled = true;
                modified = true;
                should_sync_sensor = true;
            } else if (do_disable) {
                if (!save_bool_pref(kKeyEnabled, false)) {
                    rc = 1;
                }
                g_ctx.prefs.enabled = false;
                modified = true;
            } else if (do_toggle) {
                bool next = !g_ctx.prefs.enabled;
                if (!save_bool_pref(kKeyEnabled, next)) {
                    rc = 1;
                }
                g_ctx.prefs.enabled = next;
                modified = true;
                should_sync_sensor = next;
            }

            if (do_rotate) {
                if (!keep_auto) {
                    if (!save_bool_pref(kKeyEnabled, false)) {
                        rc = 1;
                    }
                    g_ctx.prefs.enabled = false;
                    modified = true;
                }
                CGDirectDisplayID display = select_builtin_display();
                if (!apply_display_rotation(&g_ctx, display, rotate_deg, false)) {
                    rc = 1;
                }
                should_sync_sensor = false;
            } else if (do_once || should_sync_sensor) {
                sensor_sample_t sample;
                if (read_sensor(&g_ctx, &sample) && g_ctx.prefs.enabled) {
                    int target_deg = orient_to_degrees(sample.orient, g_ctx.prefs.offset, g_ctx.prefs.swap90_270);
                    CGDirectDisplayID display = select_builtin_display();
                    if (target_deg >= 0 && !CGDisplayIsAsleep(display)) {
                        if (!apply_display_rotation(&g_ctx, display, target_deg, false) && do_once) {
                            rc = 1;
                        }
                    }
                }
            }

            if (modified || do_rotate) {
                notify_post(kChangedNotify);
            }
            print_status_json(&g_ctx);
            release_chosen(&g_ctx);
            return rc;
        }

        // Daemon mode.
        g_ctx.daemon_pid = (uint32_t)getpid();
        load_prefs(&g_ctx.prefs);
        load_frameworks(&g_ctx);

        signal(SIGTERM, SIG_IGN);
        signal(SIGINT, SIG_IGN);
        g_ctx.sigterm_source = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
        g_ctx.sigint_source = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGINT, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(g_ctx.sigterm_source, ^{ cleanup_and_exit(0); });
        dispatch_source_set_event_handler(g_ctx.sigint_source, ^{ cleanup_and_exit(0); });
        dispatch_resume(g_ctx.sigterm_source);
        dispatch_resume(g_ctx.sigint_source);

        (void)notify_register_dispatch(kChangedNotify,
                                       &g_ctx.notify_token,
                                       dispatch_get_main_queue(),
                                       ^(int token __unused) {
                                           daemon_tick(&g_ctx, true);
                                       });

        g_ctx.poll_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(g_ctx.poll_timer, ^{
            daemon_tick(&g_ctx, false);
        });
        g_ctx.timer_interval_ms = 250;
        dispatch_source_set_timer(g_ctx.poll_timer,
                                  dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC),
                                  250 * NSEC_PER_MSEC,
                                  50 * NSEC_PER_MSEC);
        dispatch_resume(g_ctx.poll_timer);

        // Initial startup sync and state snapshot.
        daemon_tick(&g_ctx, true);

        dispatch_main();
    }
    return 0;
}
