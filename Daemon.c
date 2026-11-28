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
    if (argc == 2 && !strcmp(argv[1], "--probe")) return probe();
    if (argc != 2 || strcmp(argv[1], "--test")) {
        fprintf(stderr, "Usage: gramifyd --test | --probe\n");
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
