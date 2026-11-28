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
#include <mach/machine.h>


// Read both thin and universal Mach-O headers without external utilities.
static uint32_t rd32(const unsigned char *b, int big) {
    if (big) return ((uint32_t)b[0]<<24)|((uint32_t)b[1]<<16)|((uint32_t)b[2]<<8)|b[3];
    return ((uint32_t)b[3]<<24)|((uint32_t)b[2]<<16)|((uint32_t)b[1]<<8)|b[0];
}
static void print_cpu(uint32_t cpu, uint32_t sub) {
    fprintf(stderr, "%s cpu=0x%x subtype=0x%x\n", cpu == 12 ? "ARM32" : cpu == 0x0100000cU ? "ARM64" : "other", (unsigned)cpu, (unsigned)sub);
}
// Returns an architecture mask, or -1 on invalid/unreadable header.
static int report_arch(const char *path) {
    unsigned char b[32];
    FILE *f = fopen(path, "rb");
    fprintf(stderr, "%s:\n", path);
    if (!f) { fprintf(stderr, "%s\n", strerror(errno)); return -1; }
    if (fread(b, 1, 8, f) != 8) { fclose(f); return -1; }
    uint32_t magic = rd32(b, 1);
    int mask = 0;
    if (magic == 0xcafebabeU || magic == 0xbebafecaU || magic == 0xcafebabfU || magic == 0xbfbafecaU) {
        int big = magic == 0xcafebabeU || magic == 0xcafebabfU;
        int wide = magic == 0xcafebabfU || magic == 0xbfbafecaU;
        uint32_t count = rd32(b+4, big);
        fprintf(stderr, "FAT slices=%u\n", (unsigned)count);
        if (!count || count > 64) { fclose(f); return -1; }
        for (uint32_t i=0; i<count; ++i) {
            size_t len = wide ? 32 : 20;
            if (fread(b, 1, len, f) != len) { fclose(f); return -1; }
            uint32_t cpu=rd32(b,big), sub=rd32(b+4,big);
            print_cpu(cpu,sub);
            if (cpu==12) mask|=1; else if (cpu==0x0100000cU) mask|=2;
        }
    } else if (magic == 0xcefaedfeU || magic == 0xcffaedfeU || magic == 0xfeedfaceU || magic == 0xfeedfacfU) {
        int big = magic == 0xfeedfaceU || magic == 0xfeedfacfU;
        uint32_t cpu=rd32(b+4,big);
        if (fread(b,1,4,f)!=4) { fclose(f); return -1; }
        print_cpu(cpu,rd32(b,big));
        mask=cpu==12 ? 1 : cpu==0x0100000cU ? 2 : 0;
    } else { fprintf(stderr,"Unknown magic 0x%08x\n",(unsigned)magic); fclose(f); return -1; }
    fclose(f);
    return mask;
}
static int report_all(void) {
    fprintf(stderr, "gramifyd 0.0.11: process=%u-bit\n", (unsigned)(sizeof(void *)*8));
    int app = report_arch("/Applications/Shutter.app/Shutter");
    int tweak = report_arch("/Library/MobileSubstrate/DynamicLibraries/GramifyNotifications.dylib");
    int daemon = report_arch("/usr/bin/gramifyd");
    if (app < 0 || tweak < 0 || daemon < 0) return 1;
    if (!(app & tweak & 1)) { fprintf(stderr,"No common ARM32 slice; probe skipped\n"); return 1; }
    return 0;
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
    posix_spawnattr_t attr;
    int rc = posix_spawnattr_init(&attr);
    if (rc) { fprintf(stderr,"spawnattr_init: %s (%d)\n",strerror(rc),rc); return 1; }
    cpu_type_t cpu = CPU_TYPE_ARM;
    size_t chosen = 0;
    rc = posix_spawnattr_setbinpref_np(&attr, 1, &cpu, &chosen);
    fprintf(stderr,"ARM32 spawn preference: rc=%d count=%u\n",rc,(unsigned)chosen);
    if (rc || chosen != 1) { posix_spawnattr_destroy(&attr); return 1; }
    rc = posix_spawn(&pid, path, NULL, &attr, args, env);
    posix_spawnattr_destroy(&attr);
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
