// SPDX-License-Identifier: BSD-2-Clause-Patent
// Passwordless unified CLI for UniXNU performance, refresh rate, and rotation control.
// Talks to root daemon unixnu-perfd over /var/run/unixnu-perf.sock (kernel sysctls)
// and invokes unixnu-lpm-refresh / unixnu-auto-rotate directly in the caller's Aqua session.

#import <Foundation/Foundation.h>

#include <errno.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

static const char kSocketPath[] = "/var/run/unixnu-perf.sock";
static const char kRefreshBin[] = "/private/var/ngpu/bin/unixnu-lpm-refresh";
static const char kRotateBin[] = "/private/var/ngpu/bin/unixnu-auto-rotate";

static int run_helper(const char *path, char *const argv[]) {
    pid_t pid = 0;
    int rc = posix_spawn(&pid, path, NULL, NULL, argv, environ);
    if (rc != 0) return rc;
    int status = 0;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
    return WIFEXITED(status) ? WEXITSTATUS(status) : 1;
}

static NSString *socket_rpc(NSDictionary *req) {
    NSData *payload = [NSJSONSerialization dataWithJSONObject:req options:0 error:nil];
    if (!payload) return nil;
    NSMutableData *line = [payload mutableCopy];
    [line appendBytes:"\n" length:1];

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return nil;
    struct timeval tv = {.tv_sec = 3, .tv_usec = 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strlcpy(addr.sun_path, kSocketPath, sizeof(addr.sun_path));
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return nil;
    }

    const uint8_t *p = (const uint8_t *)line.bytes;
    size_t left = line.length;
    while (left > 0) {
        ssize_t n = send(fd, p, left, 0);
        if (n <= 0) { close(fd); return nil; }
        p += n;
        left -= (size_t)n;
    }

    NSMutableData *resp = [NSMutableData data];
    char buf[4096];
    for (;;) {
        ssize_t n = recv(fd, buf, sizeof(buf), 0);
        if (n <= 0) break;
        [resp appendBytes:buf length:(NSUInteger)n];
        if (memchr(buf, '\n', (size_t)n) != NULL) break;
    }
    close(fd);
    if (resp.length == 0) return nil;
    return [[NSString alloc] initWithData:resp encoding:NSUTF8StringEncoding];
}

static int parse_int_arg(const char *s, int min_v, int max_v, int *out) {
    if (!s || !*s || !out) return -1;
    char *end = NULL;
    long v = strtol(s, &end, 10);
    if (!end || *end != '\0' || v < min_v || v > max_v) return -1;
    *out = (int)v;
    return 0;
}

static int parse_set_args(int argc, const char *argv[], NSMutableDictionary *kernel_req,
                          const char **refresh_arg, const char **auto_rot_arg, const char **rot_deg_arg) {
    for (int i = 0; i < argc; ++i) {
        const char *flag = argv[i];
        if (i + 1 >= argc) {
            fprintf(stderr, "unixnu-perf: missing value for %s\n", flag);
            return 2;
        }
        const char *val = argv[++i];
        if (strcmp(flag, "--refresh") == 0) {
            if (strcmp(val, "60") != 0 && strcmp(val, "120") != 0 &&
                strcmp(val, "manual") != 0 && strcmp(val, "auto") != 0 &&
                strcmp(val, "toggle") != 0) {
                fprintf(stderr, "unixnu-perf: invalid --refresh '%s'\n", val);
                return 2;
            }
            if (refresh_arg) *refresh_arg = val;
        } else if (strcmp(flag, "--auto-rotate") == 0) {
            if (strcmp(val, "on") != 0 && strcmp(val, "off") != 0 && strcmp(val, "toggle") != 0) {
                fprintf(stderr, "unixnu-perf: invalid --auto-rotate '%s'\n", val);
                return 2;
            }
            if (auto_rot_arg) *auto_rot_arg = val;
        } else if (strcmp(flag, "--rotate") == 0) {
            if (strcmp(val, "0") != 0 && strcmp(val, "90") != 0 &&
                strcmp(val, "180") != 0 && strcmp(val, "270") != 0) {
                fprintf(stderr, "unixnu-perf: invalid --rotate '%s'\n", val);
                return 2;
            }
            if (rot_deg_arg) *rot_deg_arg = val;
        } else if (strcmp(flag, "--power") == 0) {
            kernel_req[@"power_mode"] = [NSString stringWithUTF8String:val];
        } else if (strcmp(flag, "--x3") == 0) {
            kernel_req[@"x3"] = [NSString stringWithUTF8String:val];
        } else if (strcmp(flag, "--little-max") == 0 || strcmp(flag, "--mid-max") == 0 || strcmp(flag, "--big-max") == 0) {
            int mhz = 0;
            if (parse_int_arg(val, 0, 4000, &mhz) != 0 || (mhz != 0 && mhz < 300)) {
                fprintf(stderr, "unixnu-perf: invalid %s '%s' (0 or 300..4000)\n", flag, val);
                return 2;
            }
            NSString *key = strcmp(flag, "--little-max") == 0 ? @"little_max_mhz" :
                            strcmp(flag, "--mid-max") == 0 ? @"mid_max_mhz" : @"big_max_mhz";
            kernel_req[key] = @(mhz);
        } else if (strcmp(flag, "--little-boost") == 0 || strcmp(flag, "--mid-boost") == 0 || strcmp(flag, "--big-boost") == 0) {
            int b = 0;
            if (parse_int_arg(val, 0, 1, &b) != 0) {
                fprintf(stderr, "unixnu-perf: invalid %s '%s' (0 or 1)\n", flag, val);
                return 2;
            }
            NSString *key = strcmp(flag, "--little-boost") == 0 ? @"little_boost" :
                            strcmp(flag, "--mid-boost") == 0 ? @"mid_boost" : @"big_boost";
            kernel_req[key] = @(b);
        } else {
            fprintf(stderr, "unixnu-perf: unknown option '%s'\n", flag);
            return 2;
        }
    }
    return 0;
}

static void apply_refresh_helper(const char *mode) {
    if (!mode) return;
    if (strcmp(mode, "toggle") == 0) {
        char *args[] = {(char *)kRefreshBin, (char *)"--toggle", NULL};
        (void)run_helper(kRefreshBin, args);
    } else {
        char *args[] = {(char *)kRefreshBin, (char *)"--mode", (char *)mode, NULL};
        (void)run_helper(kRefreshBin, args);
    }
}

static void apply_rotate_helper(const char *auto_rot, const char *deg) {
    if (auto_rot) {
        const char *flag = strcmp(auto_rot, "on") == 0 ? "--enable" :
                           strcmp(auto_rot, "off") == 0 ? "--disable" : "--toggle";
        char *args[] = {(char *)kRotateBin, (char *)flag, NULL};
        (void)run_helper(kRotateBin, args);
    }
    if (deg) {
        char *args[] = {(char *)kRotateBin, (char *)"--rotate", (char *)deg, NULL};
        (void)run_helper(kRotateBin, args);
    }
}

static void usage(FILE *out) {
    fprintf(out,
            "Usage: unixnu-perf <command> [options]\n"
            "Commands:\n"
            "  status\n"
            "  set [--refresh 60|120|manual|auto|toggle]\n"
            "      [--auto-rotate on|off|toggle] [--rotate 0|90|180|270]\n"
            "      [--power auto|low|high] [--x3 auto|off|on]\n"
            "      [--little-max MHz|0] [--mid-max MHz|0] [--big-max MHz|0]\n"
            "      [--little-boost 0|1] [--mid-boost 0|1] [--big-boost 0|1]\n"
            "  preset balanced|video|powersave|performance\n"
            "  reset\n"
            "  --self-test\n");
}

static int run_self_test(void) {
    NSMutableDictionary *req = [NSMutableDictionary dictionary];
    const char *ref = NULL, *arot = NULL, *rdeg = NULL;
    const char *args[] = {
        "--refresh", "60", "--x3", "on", "--big-boost", "0", "--big-max", "2400",
        "--mid-max", "2000", "--little-boost", "1", "--auto-rotate", "on", "--rotate", "90"
    };
    if (parse_set_args((int)(sizeof(args) / sizeof(args[0])), args, req, &ref, &arot, &rdeg) != 0) return 1;
    if (!ref || strcmp(ref, "60") != 0 || !arot || strcmp(arot, "on") != 0 || !rdeg || strcmp(rdeg, "90") != 0) return 2;
    if ([req[@"big_max_mhz"] intValue] != 2400 || [req[@"big_boost"] intValue] != 0 || [req[@"little_boost"] intValue] != 1) return 3;
    const char *bad[] = {"--big-max", "100"};
    if (parse_set_args(2, bad, req, NULL, NULL, NULL) == 0) return 4;
    fprintf(stdout, "PASS: unixnu-perf self-test (4 checks)\n");
    return 0;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 2 || strcmp(argv[1], "--help") == 0 || strcmp(argv[1], "-h") == 0) {
            usage(stdout);
            return (argc < 2) ? 2 : 0;
        }
        const char *cmd = argv[1];
        if (strcmp(cmd, "--self-test") == 0) {
            return run_self_test();
        }
        if (strcmp(cmd, "status") == 0) {
            NSString *resp = socket_rpc(@{@"op": @"status"});
            if (!resp) {
                fprintf(stdout, "{\"ok\":false,\"error\":\"daemon_unreachable\",\"socket\":\"%s\"}\n", kSocketPath);
                return 1;
            }
            fputs([resp UTF8String], stdout);
            return 0;
        }
        if (strcmp(cmd, "set") == 0) {
            NSMutableDictionary *kreq = [NSMutableDictionary dictionaryWithObject:@"set" forKey:@"op"];
            const char *refresh_arg = NULL;
            const char *auto_rot_arg = NULL;
            const char *rot_deg_arg = NULL;
            int rc = parse_set_args(argc - 2, argv + 2, kreq, &refresh_arg, &auto_rot_arg, &rot_deg_arg);
            if (rc != 0) return rc;
            apply_refresh_helper(refresh_arg);
            apply_rotate_helper(auto_rot_arg, rot_deg_arg);
            NSString *resp = socket_rpc((kreq.count > 1) ? kreq : @{@"op": @"status"});
            if (!resp) {
                fprintf(stdout, "{\"ok\":false,\"error\":\"daemon_unreachable\",\"socket\":\"%s\"}\n", kSocketPath);
                return 1;
            }
            fputs([resp UTF8String], stdout);
            return 0;
        }
        if (strcmp(cmd, "preset") == 0) {
            if (argc < 3) {
                fprintf(stderr, "unixnu-perf: preset requires balanced|video|powersave|performance\n");
                return 2;
            }
            const char *name = argv[2];
            if (strcmp(name, "balanced") != 0 && strcmp(name, "video") != 0 &&
                strcmp(name, "powersave") != 0 && strcmp(name, "performance") != 0) {
                fprintf(stderr, "unixnu-perf: invalid preset '%s'\n", name);
                return 2;
            }
            apply_refresh_helper(strcmp(name, "performance") == 0 ? "120" : "60");
            NSString *resp = socket_rpc(@{@"op": @"preset", @"name": [NSString stringWithUTF8String:name]});
            if (!resp) {
                fprintf(stdout, "{\"ok\":false,\"error\":\"daemon_unreachable\",\"socket\":\"%s\"}\n", kSocketPath);
                return 1;
            }
            fputs([resp UTF8String], stdout);
            return 0;
        }
        if (strcmp(cmd, "reset") == 0) {
            apply_refresh_helper("60");
            NSString *resp = socket_rpc(@{@"op": @"reset"});
            if (!resp) {
                fprintf(stdout, "{\"ok\":false,\"error\":\"daemon_unreachable\",\"socket\":\"%s\"}\n", kSocketPath);
                return 1;
            }
            fputs([resp UTF8String], stdout);
            return 0;
        }
        fprintf(stderr, "unixnu-perf: unknown command '%s'\n", cmd);
        usage(stderr);
        return 2;
    }
}
