#include <notify.h>
#include <stdio.h>
#include <unistd.h>
#include <string.h>
#include <time.h>
#include <errno.h>
#include <spawn.h>
#include <sys/wait.h>
#include <signal.h>
#include <stdlib.h>
#include <stdint.h>


// Inspect installed binaries without requiring file, od or other utilities.
static int report_arch(const char *path) {
    unsigned char b[12];
    FILE *f = fopen(path, "rb");
    if (!f) {
        fprintf(stderr, "%s: %s\n", path, strerror(errno));
        return 1;
    }
    size_t n = fread(b, 1, sizeof(b), f);
    fclose(f);
    if (n != sizeof(b)) {
        fprintf(stderr, "%s: short header\n", path);
        return 1;
    }
    uint32_t magic = (uint32_t)b[0] | ((uint32_t)b[1]<<8) | ((uint32_t)b[2]<<16) | ((uint32_t)b[3]<<24);
    uint32_t cpu = (uint32_t)b[4] | ((uint32_t)b[5]<<8) | ((uint32_t)b[6]<<16) | ((uint32_t)b[7]<<24);
    uint32_t sub = (uint32_t)b[8] | ((uint32_t)b[9]<<8) | ((uint32_t)b[10]<<16) | ((uint32_t)b[11]<<24);
    if (magic == 0xfeedfaceU || magic == 0xfeedfacfU) {
        const char *arch = cpu == 12 ? "ARM32" : cpu == 0x0100000cU ? "ARM64" : "other";
        fprintf(stderr, "%s: %s cpu=0x%x subtype=0x%x\n", path, arch, (unsigned)cpu, (unsigned)sub);
    } else {
        fprintf(stderr, "%s: magic=0x%08x (fat or other format)\n", path, (unsigned)magic);
    }
    return 0;
}
static int report_all(void) {
    fprintf(stderr, "gramifyd 0.0.10: process=%u-bit\n", (unsigned)(sizeof(void *)*8));
    int rc = report_arch("/Applications/Shutter.app/Shutter");
    rc |= report_arch("/Library/MobileSubstrate/DynamicLibraries/GramifyNotifications.dylib");
    rc |= report_arch("/usr/bin/gramifyd");
    return rc;
}

// A finite runtime probe; do not start an authenticated connection.
// Only the spawned child gets the opt-in environment and injected library.
static int probe(void) {
    if (getuid() != 501 || geteuid() != 501) {
        fprintf(stderr, "Run --probe as mobile (uid 501), not root.\n");
        return 2;
    }
    char path[] = "/Applications/Shutter.app/Shutter";
    const char *lib = "/Library/MobileSubstrate/DynamicLibraries/GramifyNotifications.dylib";
    if (access(path, X_OK) || access(lib, R_OK)) {
        fprintf(stderr, "Shutter executable or tweak library unavailable\n");
        return 1;
    }
    char dyld[256];
    int n = snprintf(dyld, sizeof(dyld), "DYLD_INSERT_LIBRARIES=%s", lib);
    if (n < 0 || (size_t)n >= sizeof(dyld)) return 1;
    char *args[] = {path, NULL};
    char *env[] = {"PATH=/usr/bin:/bin", "HOME=/var/mobile", "USER=mobile", "GN_HEADLESS_PROBE=1", dyld, NULL};
    pid_t pid = -1;
    int rc = posix_spawn(&pid, path, NULL, NULL, args, env);
    if (rc) {
        fprintf(stderr, "probe spawn failed: %s (%d)\n", strerror(rc), rc);
        return 1;
    }
    fprintf(stderr, "probe child pid=%d; waiting up to 5 seconds\n", pid);
    for (int i = 0; i < 50; i++) {
        int status = 0;
        pid_t ret = waitpid(pid, &status, WNOHANG);
        if (ret == pid) {
            if (WIFEXITED(status)) {
                int code = WEXITSTATUS(status);
                fprintf(stderr, "probe exit=%d (%s)\n", code, code == 73 ? "runtime classes found" : code == 74 ? "runtime incomplete" : "probe not confirmed");
                return code == 73 ? 0 : 1;
            }
            if (WIFSIGNALED(status)) fprintf(stderr, "probe child signal=%d\n", WTERMSIG(status));
            return 1;
        }
        if (ret < 0 && errno != EINTR) {
            fprintf(stderr, "waitpid: %s\n", strerror(errno));
            return 1;
        }
        usleep(100000);
    }
    // Kill only our own child, never the existing Gramify process or SpringBoard.
    kill(pid, SIGKILL);
    while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) {}
    fprintf(stderr, "probe timed out; child stopped; no headless runtime confirmed\n");
    return 1;
}

int main(int argc, char **argv) {
    if (argc == 2 && !strcmp(argv[1], "--arch")) return report_all();
    if (argc == 2 && !strcmp(argv[1], "--probe")) {
        if (report_all()) return 1;
        return probe();
    }
    if (argc != 2 || strcmp(argv[1], "--test")) {
        fprintf(stderr, "Usage: gramifyd --test | --probe | --arch\n");
        return 2;
    }
    fprintf(stderr, "gramifyd: test in 30 seconds (pid %d)\n", getpid());
    struct timespec remaining = {30, 0};
    while (nanosleep(&remaining, &remaining) != 0) {
        if (errno != EINTR) return 1;
    }
    unsigned int result = notify_post("com.gramifynotifications.stage1.test");
    fprintf(stderr, "gramifyd: notify_post=%u; exiting\n", result);
    return result == NOTIFY_STATUS_OK ? 0 : 1;
}
