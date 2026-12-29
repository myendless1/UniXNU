// SPDX-License-Identifier: BSD-2-Clause-Patent
// Event-driven root LaunchDaemon exposing passwordless Unix Domain Socket control
// (/var/run/unixnu-perf.sock) for UniXNU CPU cluster caps, boost/turbo switches,
// X3 core profile, platform power mode, and live telemetry.

#import <Foundation/Foundation.h>

#include <errno.h>
#include <notify.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>

static const char kSocketPath[] = "/var/run/unixnu-perf.sock";
static const char kRunDir[] = "/var/run/unixnu";
static const char kRunRefreshStatePath[] = "/var/run/unixnu/refresh-state.json";
static const char kRunAutoRotateStatePath[] = "/var/run/unixnu/auto-rotate-state.json";
static const char kConfigPath[] = "/Library/Preferences/org.unixnu.perf-control.plist";
static const char kRefreshStatePath[] = "/tmp/unixnu-refresh-state.json";
static const char kAutoRotateStatePath[] = "/tmp/unixnu-auto-rotate-state.json";
enum { kMaxRequestBytes = 8192 };

static volatile sig_atomic_t g_running = 1;

typedef struct {
    bool has_power_mode;
    int power_mode;
    bool has_cpu_profile;
    int cpu_profile;
    bool has_max_khz[3];
    int max_khz[3];
    bool has_boost[3];
    int boost[3];
} perf_changes_t;

static void on_signal(int sig) {
    (void)sig;
    g_running = 0;
}

static bool valid_max_khz(int khz) {
    return khz == 0 || (khz >= 300000 && khz <= 4000000);
}

static bool parse_named_int(id obj, const char *s0, const char *s1, const char *s2, int *out) {
    if (!obj || !out) return false;
    if ([obj isKindOfClass:[NSNumber class]]) {
        int v = [obj intValue];
        if (v < 0 || v > 2) return false;
        *out = v;
        return true;
    }
    if ([obj isKindOfClass:[NSString class]]) {
        const char *str = [(NSString *)obj UTF8String];
        if (!str) return false;
        if (s0 && strcasecmp(str, s0) == 0) { *out = 0; return true; }
        if (s1 && strcasecmp(str, s1) == 0) { *out = 1; return true; }
        if (s2 && strcasecmp(str, s2) == 0) { *out = 2; return true; }
        if (strcmp(str, "0") == 0) { *out = 0; return true; }
        if (strcmp(str, "1") == 0) { *out = 1; return true; }
        if (strcmp(str, "2") == 0) { *out = 2; return true; }
    }
    return false;
}

static bool parse_bool_int(id obj, int *out) {
    if (!obj || !out) return false;
    if ([obj isKindOfClass:[NSNumber class]]) {
        *out = ([obj intValue] != 0) ? 1 : 0;
        return true;
    }
    if ([obj isKindOfClass:[NSString class]]) {
        const char *s = [(NSString *)obj UTF8String];
        if (!s) return false;
        if (strcasecmp(s, "1") == 0 || strcasecmp(s, "true") == 0 || strcasecmp(s, "on") == 0) { *out = 1; return true; }
        if (strcasecmp(s, "0") == 0 || strcasecmp(s, "false") == 0 || strcasecmp(s, "off") == 0) { *out = 0; return true; }
    }
    return false;
}

static bool parse_khz_value(id obj, bool is_mhz, int *out_khz) {
    if (!obj || !out_khz) return false;
    long long raw = -1;
    if ([obj isKindOfClass:[NSNumber class]]) {
        raw = [obj longLongValue];
    } else if ([obj isKindOfClass:[NSString class]]) {
        char *end = NULL;
        const char *s = [(NSString *)obj UTF8String];
        if (!s || !*s) return false;
        raw = strtoll(s, &end, 10);
        if (!end || *end != '\0') return false;
    } else {
        return false;
    }
    if (raw < 0) return false;
    long long khz = is_mhz ? (raw * 1000LL) : raw;
    if (khz > 4000000LL) return false;
    if (!valid_max_khz((int)khz)) return false;
    *out_khz = (int)khz;
    return true;
}

static bool fill_preset(const char *name, perf_changes_t *out) {
    if (!name || !out) return false;
    memset(out, 0, sizeof(*out));
    out->has_power_mode = true;
    out->has_cpu_profile = true;
    for (int d = 0; d < 3; ++d) {
        out->has_max_khz[d] = true;
        out->has_boost[d] = true;
    }
    if (strcasecmp(name, "balanced") == 0) {
        out->power_mode = 0;
        out->cpu_profile = 0;
        out->max_khz[0] = 0; out->max_khz[1] = 0; out->max_khz[2] = 0;
        out->boost[0] = 1; out->boost[1] = 1; out->boost[2] = 1;
        return true;
    }
    if (strcasecmp(name, "video") == 0) {
        out->power_mode = 0;
        out->cpu_profile = 2;
        out->max_khz[0] = 0; out->max_khz[1] = 0; out->max_khz[2] = 0;
        out->boost[0] = 1; out->boost[1] = 1; out->boost[2] = 0;
        return true;
    }
    if (strcasecmp(name, "powersave") == 0) {
        out->power_mode = 0;
        out->cpu_profile = 1;
        out->max_khz[0] = 1600000; out->max_khz[1] = 1800000; out->max_khz[2] = 0;
        out->boost[0] = 0; out->boost[1] = 0; out->boost[2] = 0;
        return true;
    }
    if (strcasecmp(name, "performance") == 0) {
        out->power_mode = 2;
        out->cpu_profile = 2;
        out->max_khz[0] = 0; out->max_khz[1] = 0; out->max_khz[2] = 0;
        out->boost[0] = 1; out->boost[1] = 1; out->boost[2] = 1;
        return true;
    }
    return false;
}

static bool parse_set_dict(NSDictionary *req, perf_changes_t *out, NSString **err_out) {
    memset(out, 0, sizeof(*out));
    id pm = req[@"power_mode"];
    if (pm) {
        if (!parse_named_int(pm, "auto", "low", "high", &out->power_mode)) {
            if (err_out) *err_out = @"invalid power_mode (auto|low|high|0|1|2)";
            return false;
        }
        out->has_power_mode = true;
    }
    id xp = req[@"cpu_profile"] ?: req[@"x3"];
    if (xp) {
        if (!parse_named_int(xp, "auto", "off", "on", &out->cpu_profile)) {
            if (err_out) *err_out = @"invalid cpu_profile/x3 (auto|off|on|0|1|2)";
            return false;
        }
        out->has_cpu_profile = true;
    }
    static const char *const kMhzKeys[3] = {"little_max_mhz", "mid_max_mhz", "big_max_mhz"};
    static const char *const kKhzKeys[3] = {"d0_max_khz", "d1_max_khz", "d2_max_khz"};
    static const char *const kBoostKeys[3] = {"little_boost", "mid_boost", "big_boost"};
    static const char *const kBoostAltKeys[3] = {"d0_boost", "d1_boost", "d2_boost"};
    for (int d = 0; d < 3; ++d) {
        id mhz = req[[NSString stringWithUTF8String:kMhzKeys[d]]];
        id khz = req[[NSString stringWithUTF8String:kKhzKeys[d]]];
        if (khz) {
            if (!parse_khz_value(khz, false, &out->max_khz[d])) {
                if (err_out) *err_out = [NSString stringWithFormat:@"invalid %s (0 or 300000..4000000)", kKhzKeys[d]];
                return false;
            }
            out->has_max_khz[d] = true;
        } else if (mhz) {
            if (!parse_khz_value(mhz, true, &out->max_khz[d])) {
                if (err_out) *err_out = [NSString stringWithFormat:@"invalid %s (0 or 300..4000)", kMhzKeys[d]];
                return false;
            }
            out->has_max_khz[d] = true;
        }
        id b = req[[NSString stringWithUTF8String:kBoostKeys[d]]] ?: req[[NSString stringWithUTF8String:kBoostAltKeys[d]]];
        if (b) {
            if (!parse_bool_int(b, &out->boost[d])) {
                if (err_out) *err_out = [NSString stringWithFormat:@"invalid %s (0|1)", kBoostKeys[d]];
                return false;
            }
            out->has_boost[d] = true;
        }
    }
    return true;
}

static bool sysctl_get_int(const char *name, int *out) {
    size_t len = sizeof(*out);
    return sysctlbyname(name, out, &len, NULL, 0) == 0;
}

static bool sysctl_set_int(const char *name, int value) {
    return sysctlbyname(name, NULL, NULL, &value, sizeof(value)) == 0;
}

static NSString *sysctl_get_string(const char *name) {
    size_t len = 0;
    if (sysctlbyname(name, NULL, &len, NULL, 0) != 0 || len == 0 || len > 16384) return nil;
    char *buf = (char *)calloc(1, len + 1);
    if (!buf) return nil;
    NSString *res = nil;
    if (sysctlbyname(name, buf, &len, NULL, 0) == 0) {
        res = [NSString stringWithUTF8String:buf];
    }
    free(buf);
    return res;
}

static unsigned long long parse_kv_ull(const char *line, const char *key, unsigned long long defval) {
    if (!line || !key) return defval;
    size_t klen = strlen(key);
    const char *p = line;
    while ((p = strstr(p, key)) != NULL) {
        bool left_ok = (p == line || p[-1] == ' ' || p[-1] == '\t');
        if (left_ok && p[klen] == '=') {
            const char *v = p + klen + 1;
            if (strncmp(v, "0x", 2) == 0 || strncmp(v, "0X", 2) == 0) {
                return strtoull(v, NULL, 16);
            }
            return strtoull(v, NULL, 10);
        }
        p += klen;
    }
    return defval;
}

static NSDictionary *parse_cpufreq_text(NSString *text) {
    if (!text) return @{};
    NSMutableDictionary *res = [NSMutableDictionary dictionary];
    NSMutableDictionary *domains = [NSMutableDictionary dictionary];
    NSArray<NSString *> *lines = [text componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    for (NSString *line in lines) {
        const char *s = [line UTF8String];
        if (!s || !*s) continue;
        if (strncmp(s, "version=", 8) == 0) {
            res[@"power_mode_num"] = @((int)parse_kv_ull(s, "power_mode", 0));
            res[@"thermal_level"] = @((int)parse_kv_ull(s, "thermal_level", 0));
            res[@"cpu_profile_num"] = @((int)parse_kv_ull(s, "cpu_profile", 0));
            res[@"boost_enabled"] = @((int)parse_kv_ull(s, "boost_enabled", 1) != 0);
            res[@"rec_mask"] = [NSString stringWithFormat:@"0x%llx", parse_kv_ull(s, "rec_mask", 0xff)];
            res[@"panel_off"] = @((int)parse_kv_ull(s, "panel_off", 0) != 0);
            res[@"gold_shed"] = @((int)parse_kv_ull(s, "gold_shed", 0));
        } else if ((s[0] == 'd') && (s[1] >= '0' && s[1] <= '2') && s[2] == ' ') {
            int d = s[1] - '0';
            NSString *key = (d == 0) ? @"little" : ((d == 1) ? @"mid" : @"big");
            unsigned long long state_khz = parse_kv_ull(s, "state_khz", 0);
            unsigned long long vote_khz = parse_kv_ull(s, "vote_khz", 0);
            unsigned long long lut_min = parse_kv_ull(s, "lut_min_khz", 0);
            unsigned long long lut_max = parse_kv_ull(s, "lut_max_khz", 0);
            unsigned long long boost_khz = parse_kv_ull(s, "boost_khz", 0);
            domains[key] = [@{
                @"domain": @(d),
                @"state_mhz": @(state_khz / 1000ULL),
                @"vote_mhz": @(vote_khz / 1000ULL),
                @"busy_pm": @((int)parse_kv_ull(s, "busy_pm", 0)),
                @"lut_min_mhz": @(lut_min / 1000ULL),
                @"lut_max_mhz": @(lut_max / 1000ULL),
                @"boost_mhz": @(boost_khz / 1000ULL),
                @"boost_active": @((int)parse_kv_ull(s, "boost_active", 0) != 0),
            } mutableCopy];
        } else if (strncmp(s, "mem_bcm ", 8) == 0) {
            res[@"mem_bcm"] = @{
                @"tier": @((int)parse_kv_ull(s, "tier", 0)),
                @"want": @((int)parse_kv_ull(s, "want", 0)),
                @"cap": @((int)parse_kv_ull(s, "cap", 0)),
                @"clamps": @((unsigned long long)parse_kv_ull(s, "clamps", 0)),
            };
        } else if (strncmp(s, "cpu_busy_pm=", 12) == 0) {
            NSString *vals = [line substringFromIndex:12];
            NSMutableArray *arr = [NSMutableArray array];
            for (NSString *part in [vals componentsSeparatedByString:@","]) {
                [arr addObject:@([part intValue])];
            }
            res[@"cpu_busy_pm"] = arr;
        }
    }
    res[@"domains"] = domains;
    return res;
}

static NSDictionary *read_json_file(const char *path) {
    NSData *data = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:path]];
    if (!data || data.length == 0) return nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [obj isKindOfClass:[NSDictionary class]] ? obj : nil;
}

static NSDictionary *load_saved_config(void) {
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:[NSString stringWithUTF8String:kConfigPath]];
    return [d isKindOfClass:[NSDictionary class]] ? d : @{};
}

static void save_merged_config(const perf_changes_t *c) {
    NSMutableDictionary *cfg = [load_saved_config() mutableCopy];
    if (c->has_power_mode) cfg[@"power_mode"] = @(c->power_mode);
    if (c->has_cpu_profile) cfg[@"cpu_profile"] = @(c->cpu_profile);
    static const char *const kMaxKeys[3] = {"d0_max_khz", "d1_max_khz", "d2_max_khz"};
    static const char *const kBoostKeys[3] = {"d0_boost", "d1_boost", "d2_boost"};
    for (int d = 0; d < 3; ++d) {
        if (c->has_max_khz[d]) cfg[[NSString stringWithUTF8String:kMaxKeys[d]]] = @(c->max_khz[d]);
        if (c->has_boost[d]) cfg[[NSString stringWithUTF8String:kBoostKeys[d]]] = @(c->boost[d]);
    }
    NSData *plist = [NSPropertyListSerialization dataWithPropertyList:cfg
                                                               format:NSPropertyListXMLFormat_v1_0
                                                              options:0
                                                                error:nil];
    if (!plist) return;
    NSString *tmp = [[NSString stringWithUTF8String:kConfigPath] stringByAppendingString:@".tmp"];
    if ([plist writeToFile:tmp atomically:NO]) {
        chmod([tmp UTF8String], 0644);
        rename([tmp UTF8String], kConfigPath);
    }
}

static void apply_changes(const perf_changes_t *c, NSMutableArray *errors) {
    if (c->has_power_mode && !sysctl_set_int("kern.unixnu_power_mode", c->power_mode)) {
        [errors addObject:@"kern.unixnu_power_mode"];
    }
    if (c->has_cpu_profile && !sysctl_set_int("kern.unixnu_cpu_profile", c->cpu_profile)) {
        [errors addObject:@"kern.unixnu_cpu_profile"];
    }
    static const char *const kMaxSysctls[3] = {
        "kern.unixnu_cpu_d0_max_khz", "kern.unixnu_cpu_d1_max_khz", "kern.unixnu_cpu_d2_max_khz"
    };
    static const char *const kBoostSysctls[3] = {
        "kern.unixnu_cpu_d0_boost", "kern.unixnu_cpu_d1_boost", "kern.unixnu_cpu_d2_boost"
    };
    for (int d = 0; d < 3; ++d) {
        if (c->has_max_khz[d] && !sysctl_set_int(kMaxSysctls[d], c->max_khz[d])) {
            [errors addObject:[NSString stringWithUTF8String:kMaxSysctls[d]]];
        }
        if (c->has_boost[d] && !sysctl_set_int(kBoostSysctls[d], c->boost[d])) {
            [errors addObject:[NSString stringWithUTF8String:kBoostSysctls[d]]];
        }
    }
}

static void restore_saved_config(void) {
    NSDictionary *cfg = load_saved_config();
    if (cfg.count == 0) return;
    perf_changes_t c;
    NSString *err = nil;
    if (parse_set_dict(cfg, &c, &err)) {
        NSMutableArray *errors = [NSMutableArray array];
        apply_changes(&c, errors);
        if (errors.count > 0) {
            fprintf(stderr, "unixnu-perfd: restore warnings: %s\n",
                    [[errors componentsJoinedByString:@","] UTF8String]);
            fflush(stderr);
        }
    }
}

static NSString *power_mode_name(int v) {
    if (v == 1) return @"low";
    if (v == 2) return @"high";
    return @"auto";
}

static NSString *cpu_profile_name(int v) {
    if (v == 1) return @"off";
    if (v == 2) return @"on";
    return @"auto";
}

static NSDictionary *build_status(void) {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    out[@"ok"] = @YES;
    out[@"socket"] = [NSString stringWithUTF8String:kSocketPath];

    int ubwc = 0;
    if (sysctl_get_int("hw.unixnu_dpu_ubwc_scanout", &ubwc)) {
        out[@"dpu_ubwc_scanout"] = @(ubwc);
    }

    NSString *cpufreq_text = sysctl_get_string("kern.unixnu_cpufreq");
    NSDictionary *parsed = parse_cpufreq_text(cpufreq_text);
    int pm = parsed[@"power_mode_num"] ? [parsed[@"power_mode_num"] intValue] : 0;
    int cp = parsed[@"cpu_profile_num"] ? [parsed[@"cpu_profile_num"] intValue] : 0;
    if (sysctl_get_int("kern.unixnu_power_mode", &pm)) {}
    if (sysctl_get_int("kern.unixnu_cpu_profile", &cp)) {}
    out[@"power_mode"] = power_mode_name(pm);
    out[@"x3"] = cpu_profile_name(cp);
    out[@"cpu_profile"] = @(cp);
    if (parsed[@"thermal_level"]) out[@"thermal_level"] = parsed[@"thermal_level"];
    if (parsed[@"rec_mask"]) out[@"rec_mask"] = parsed[@"rec_mask"];
    if (parsed[@"boost_enabled"]) out[@"boost_enabled"] = parsed[@"boost_enabled"];
    if (parsed[@"panel_off"]) out[@"panel_off"] = parsed[@"panel_off"];
    if (parsed[@"gold_shed"]) out[@"gold_shed"] = parsed[@"gold_shed"];
    if (parsed[@"mem_bcm"]) out[@"mem_bcm"] = parsed[@"mem_bcm"];
    if (parsed[@"cpu_busy_pm"]) out[@"cpu_busy_pm"] = parsed[@"cpu_busy_pm"];

    NSMutableDictionary *clusters = [NSMutableDictionary dictionary];
    NSDictionary *parsedDomains = parsed[@"domains"];
    static const char *const kNames[3] = {"little", "mid", "big"};
    static const char *const kMaxSysctls[3] = {
        "kern.unixnu_cpu_d0_max_khz", "kern.unixnu_cpu_d1_max_khz", "kern.unixnu_cpu_d2_max_khz"
    };
    static const char *const kBoostSysctls[3] = {
        "kern.unixnu_cpu_d0_boost", "kern.unixnu_cpu_d1_boost", "kern.unixnu_cpu_d2_boost"
    };
    for (int d = 0; d < 3; ++d) {
        NSString *name = [NSString stringWithUTF8String:kNames[d]];
        NSMutableDictionary *info = parsedDomains[name] ? [parsedDomains[name] mutableCopy] : [NSMutableDictionary dictionary];
        int max_khz = 0;
        int boost_en = 1;
        info[@"sysctls_available"] = @(sysctl_get_int(kMaxSysctls[d], &max_khz) &&
                                       sysctl_get_int(kBoostSysctls[d], &boost_en));
        info[@"max_khz"] = @(max_khz);
        info[@"max_mhz"] = @(max_khz / 1000);
        info[@"boost"] = @(boost_en != 0);
        clusters[name] = info;
    }
    out[@"clusters"] = clusters;

    NSDictionary *refresh = read_json_file(kRunRefreshStatePath) ?: read_json_file(kRefreshStatePath);
    NSDictionary *rotate = read_json_file(kRunAutoRotateStatePath) ?: read_json_file(kAutoRotateStatePath);
    if (!refresh || !rotate) {
        if (!refresh) (void)notify_post("org.unixnu.refresh-mode.changed");
        if (!rotate) (void)notify_post("org.unixnu.auto-rotate.changed");
        usleep(50000);
        if (!refresh) refresh = read_json_file(kRunRefreshStatePath) ?: read_json_file(kRefreshStatePath);
        if (!rotate) rotate = read_json_file(kRunAutoRotateStatePath) ?: read_json_file(kAutoRotateStatePath);
    }
    out[@"refresh"] = refresh ?: @{};
    out[@"rotate"] = rotate ?: @{};
    return out;
}

static NSData *encode_json_line(NSDictionary *dict) {
    NSError *err = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:dict options:0 error:&err];
    if (!data) {
        const char *fallback = "{\"ok\":false,\"error\":\"json_encode_failed\"}\n";
        return [NSData dataWithBytes:fallback length:strlen(fallback)];
    }
    NSMutableData *line = [data mutableCopy];
    [line appendBytes:"\n" length:1];
    return line;
}

static NSData *handle_request(NSData *raw) {
    NSError *jerr = nil;
    id obj = [NSJSONSerialization JSONObjectWithData:raw options:0 error:&jerr];
    if (![obj isKindOfClass:[NSDictionary class]]) {
        return encode_json_line(@{@"ok": @NO, @"error": @"invalid_json"});
    }
    NSDictionary *req = (NSDictionary *)obj;
    NSString *op = [req[@"op"] isKindOfClass:[NSString class]] ? req[@"op"] : @"status";
    if ([op isEqualToString:@"status"]) {
        return encode_json_line(build_status());
    }
    if ([op isEqualToString:@"set"]) {
        perf_changes_t c;
        NSString *err = nil;
        if (!parse_set_dict(req, &c, &err)) {
            return encode_json_line(@{@"ok": @NO, @"error": err ?: @"invalid_params"});
        }
        NSMutableArray *errors = [NSMutableArray array];
        apply_changes(&c, errors);
        save_merged_config(&c);
        NSMutableDictionary *resp = [build_status() mutableCopy];
        if (errors.count > 0) {
            resp[@"ok"] = @NO;
            resp[@"failed_sysctls"] = errors;
        }
        return encode_json_line(resp);
    }
    if ([op isEqualToString:@"preset"]) {
        NSString *name = [req[@"name"] isKindOfClass:[NSString class]] ? req[@"name"] : nil;
        perf_changes_t c;
        if (!name || !fill_preset([name UTF8String], &c)) {
            return encode_json_line(@{@"ok": @NO, @"error": @"invalid preset (balanced|video|powersave|performance)"});
        }
        NSMutableArray *errors = [NSMutableArray array];
        apply_changes(&c, errors);
        save_merged_config(&c);
        NSMutableDictionary *resp = [build_status() mutableCopy];
        resp[@"preset"] = name;
        if (errors.count > 0) {
            resp[@"ok"] = @NO;
            resp[@"failed_sysctls"] = errors;
        }
        return encode_json_line(resp);
    }
    if ([op isEqualToString:@"reset"]) {
        perf_changes_t c;
        fill_preset("balanced", &c);
        NSMutableArray *errors = [NSMutableArray array];
        apply_changes(&c, errors);
        unlink(kConfigPath);
        NSMutableDictionary *resp = [build_status() mutableCopy];
        resp[@"reset"] = @YES;
        if (errors.count > 0) {
            resp[@"ok"] = @NO;
            resp[@"failed_sysctls"] = errors;
        }
        return encode_json_line(resp);
    }
    return encode_json_line(@{@"ok": @NO, @"error": @"unknown_op"});
}

static int run_self_test(void) {
    int passed = 0;
    NSString *sample =
        @"version=1 available=1 sequence=100 sample_ns=1 age_ns=2 interval_ns=9 mode=4 busy_valid=1 touch_boost=0 frame_floor=1 boost_enabled=1 power_mode=0 panel_off=0 thermal_level=1 gold_shed=0 rec_mask=0xff panel_park=1 bright_save=1 cpu_profile=2\n"
        @"d0 cpus=0-2 cores=A510/E mapped=1 enabled=1 ready=1 state_khz=1017600 vote_khz=1017600 vote_valid=1 busy_pm=300 lut_min_khz=307200 lut_max_khz=2016000 min_khz=307200 max_khz=2016000 boost_khz=0 boost_active=0\n"
        @"d1 cpus=3-6 cores=A715+A710/M mapped=1 enabled=1 ready=1 state_khz=1536000 vote_khz=1536000 vote_valid=1 busy_pm=800 lut_min_khz=499200 lut_max_khz=2803200 min_khz=499200 max_khz=2803200 boost_khz=0 boost_active=0\n"
        @"d2 cpus=7 cores=X3/P mapped=1 enabled=1 ready=1 state_khz=2956800 vote_khz=3187200 vote_valid=1 busy_pm=950 lut_min_khz=595200 lut_max_khz=2956800 min_khz=595200 max_khz=2956800 boost_khz=3187200 boost_active=1\n"
        @"mem_bcm enabled=1 ready=1 tier=2 mc0_vote=1 sh0_vote=1 acv_vote=0 mc0_unit=1 sh0_unit=1 sends=1 want=2 cap=2 clamps=0 fails=0\n"
        @"cpu_busy_pm=100,200,300,800,800,800,800,950\n";
    NSDictionary *p = parse_cpufreq_text(sample);
    if ([p[@"thermal_level"] intValue] != 1 || [p[@"cpu_profile_num"] intValue] != 2) return 1;
    if ([p[@"domains"][@"big"][@"boost_active"] boolValue] != YES) return 2;
    if ([p[@"domains"][@"big"][@"boost_mhz"] intValue] != 3187) return 3;
    if ([p[@"mem_bcm"][@"tier"] intValue] != 2) return 4;
    if ([p[@"cpu_busy_pm"] count] != 8) return 5;
    passed += 5;

    perf_changes_t c;
    NSString *err = nil;
    if (!parse_set_dict(@{@"power_mode": @"high", @"x3": @"off", @"big_max_mhz": @2400, @"big_boost": @NO, @"little_boost": @1}, &c, &err)) return 6;
    if (!c.has_power_mode || c.power_mode != 2 || !c.has_cpu_profile || c.cpu_profile != 1) return 7;
    if (!c.has_max_khz[2] || c.max_khz[2] != 2400000 || !c.has_boost[2] || c.boost[2] != 0 || c.boost[0] != 1) return 8;
    if (parse_set_dict(@{@"big_max_mhz": @100}, &c, &err)) return 9;
    if (!fill_preset("video", &c) || c.cpu_profile != 2 || c.boost[2] != 0 || c.boost[1] != 1) return 10;
    if (!fill_preset("powersave", &c) || c.cpu_profile != 1 || c.max_khz[0] != 1600000 || c.max_khz[1] != 1800000) return 11;
    if (fill_preset("bogus", &c)) return 12;
    passed += 7;

    fprintf(stdout, "PASS: unixnu-perfd self-test (%d checks)\n", passed);
    return 0;
}

static void handle_client(int fd) {
    struct timeval tv = {.tv_sec = 2, .tv_usec = 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    char buf[kMaxRequestBytes + 1];
    size_t total = 0;
    while (total < kMaxRequestBytes) {
        ssize_t n = recv(fd, buf + total, kMaxRequestBytes - total, 0);
        if (n <= 0) break;
        total += (size_t)n;
        if (memchr(buf, '\n', total) != NULL) break;
    }
    buf[total] = '\0';
    NSData *raw = [NSData dataWithBytes:buf length:total];
    if (total > 0 && buf[total - 1] == '\n') {
        size_t len = total;
        while (len > 0 && (buf[len - 1] == '\n' || buf[len - 1] == '\r')) --len;
        raw = [NSData dataWithBytes:buf length:len];
    }
    NSData *resp = (raw.length == 0)
        ? encode_json_line(@{@"ok": @NO, @"error": @"empty_request"})
        : handle_request(raw);
    const uint8_t *p = (const uint8_t *)resp.bytes;
    size_t left = resp.length;
    while (left > 0) {
        ssize_t n = send(fd, p, left, 0);
        if (n <= 0) break;
        p += n;
        left -= (size_t)n;
    }
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc > 1 && strcmp(argv[1], "--self-test") == 0) {
            return run_self_test();
        }
        if (argc > 1 && (strcmp(argv[1], "--help") == 0 || strcmp(argv[1], "-h") == 0)) {
            fprintf(stdout, "Usage: unixnu-perfd [--self-test]\n");
            return 0;
        }

        signal(SIGTERM, on_signal);
        signal(SIGINT, on_signal);
        signal(SIGPIPE, SIG_IGN);

        restore_saved_config();

        (void)mkdir(kRunDir, 01777);
        (void)chmod(kRunDir, 01777);

        int sfd = socket(AF_UNIX, SOCK_STREAM, 0);
        if (sfd < 0) {
            perror("unixnu-perfd: socket");
            return 1;
        }
        struct sockaddr_un addr;
        memset(&addr, 0, sizeof(addr));
        addr.sun_family = AF_UNIX;
        strlcpy(addr.sun_path, kSocketPath, sizeof(addr.sun_path));
        unlink(kSocketPath);
        if (bind(sfd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
            perror("unixnu-perfd: bind");
            close(sfd);
            return 1;
        }
        chmod(kSocketPath, 0666);
        if (listen(sfd, 16) != 0) {
            perror("unixnu-perfd: listen");
            unlink(kSocketPath);
            close(sfd);
            return 1;
        }
        fprintf(stderr, "unixnu-perfd: listening on %s\n", kSocketPath);
        fflush(stderr);

        while (g_running) {
            int cfd = accept(sfd, NULL, NULL);
            if (cfd < 0) {
                if (errno == EINTR) continue;
                usleep(50000);
                continue;
            }
            @autoreleasepool {
                handle_client(cfd);
            }
            close(cfd);
        }

        close(sfd);
        unlink(kSocketPath);
    }
    return 0;
}
