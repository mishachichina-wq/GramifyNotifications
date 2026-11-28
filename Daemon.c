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
#include <sys/stat.h>
#include <limits.h>
#include "GNService.h"

#define APP_PATH "/Applications/Shutter.app/Shutter"
#define STASH_APP_PATH "/var/stash/appsstash/Shutter.app/Shutter"
#define PROBE_PATH "/Library/MobileSubstrate/DynamicLibraries/GramifyProbe.dylib"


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
    char resolved[PATH_MAX];
    struct stat st;
    if (realpath(path,resolved)) fprintf(stderr,"resolved=%s\n",resolved);
    if (!fstat(fileno(f),&st)) fprintf(stderr,"size=%lld bytes\n",(long long)st.st_size);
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
// Pick a slice shared by the executable and the dedicated probe library.
// A 32-bit parent is allowed to request a 64-bit child on a 64-bit device.
static int report_all(cpu_type_t *selected, const char **app_path) {
    fprintf(stderr, "gramifyd 0.0.20: process=%u-bit\n", (unsigned)(sizeof(void *)*8));
    int normal = report_arch(APP_PATH);
    int stashed = -1;
    struct stat normal_st, stash_st;
    // Stashing leaves a small launcher at APP_PATH and the real executable here.
    // Prefer the stashed file only if it exists, is executable and is distinct.
    if (!stat(STASH_APP_PATH, &stash_st) && S_ISREG(stash_st.st_mode) &&
        !access(STASH_APP_PATH, R_OK | X_OK) &&
        (stat(APP_PATH, &normal_st) || normal_st.st_dev != stash_st.st_dev ||
         normal_st.st_ino != stash_st.st_ino)) {
        stashed = report_arch(STASH_APP_PATH);
    }
    *app_path = APP_PATH;
    int app = normal;
    if (stashed > 0) {
        *app_path = STASH_APP_PATH;
        app = stashed;
    }
    fprintf(stderr, "Selected executable: %s\n", *app_path);
    int tweak = report_arch("/Library/MobileSubstrate/DynamicLibraries/GramifyNotifications.dylib");
    int lib = report_arch(PROBE_PATH);
    int daemon = report_arch("/usr/bin/gramifyd");
    if (app < 0 || tweak < 0 || lib < 0 || daemon < 0) return 1;
    int common=app & lib;
    if (!common) { fprintf(stderr,"No common probe slice; probe skipped\n"); return 1; }
    *selected=(common & 2) ? CPU_TYPE_ARM64 : CPU_TYPE_ARM;
    fprintf(stderr,"Selected probe architecture: %s\n",*selected==CPU_TYPE_ARM64 ? "ARM64" : "ARM32");
    return 0;
}
// A finite runtime probe or explicitly requested connection test.
// Only the spawned child gets the opt-in environment and injected library.
static volatile sig_atomic_t stop_requested;
static volatile sig_atomic_t active_child;
static void request_stop(int sig) {
    (void)sig; stop_requested=1;
    // Wake waitpid even when a signal arrives just before the blocking call.
    if(active_child>0) kill((pid_t)active_child,SIGKILL);
}
static void idle_signals(void) {
    // No child is running while blocked on the app lock or backing off.
    signal(SIGTERM,SIG_DFL); signal(SIGINT,SIG_DFL); signal(SIGALRM,SIG_DFL);
}
static int wait_for_app_exit(void) {
    int fd=GNOpenLock(GN_APP_LOCK);
    if(fd<0) return -1;
    if(flock(fd,LOCK_EX|LOCK_NB)!=0) {
        if(errno!=EWOULDBLOCK && errno!=EAGAIN) {close(fd);return -1;}
        GNStatus("Normal Gramify running; supervisor waiting for app exit");
        int rc;
        do {rc=flock(fd,LOCK_EX);} while(rc<0 && errno==EINTR);
        if(rc<0){close(fd);return -1;}
        GNStatus("App lifetime lock released; resuming MQTT");
    }
    flock(fd,LOCK_UN);close(fd);return 0;
}
static int probe(cpu_type_t cpu, const char *app_path, int connect_test) {
    if (getuid() != 501 || geteuid() != 501) {
        fprintf(stderr, "Run --probe, --connect-test or --notify-test as mobile (uid 501), not root.\n");
        return 2;
    }
    char path[PATH_MAX];
    if (snprintf(path, sizeof(path), "%s", app_path) >= (int)sizeof(path)) return 1;
    const char *lib = PROBE_PATH;
    if (access(path, X_OK) || access(lib, R_OK)) {
        fprintf(stderr, "Shutter executable or tweak library unavailable\n");
        return 1;
    }
    char dyld[256];
    int n = snprintf(dyld, sizeof(dyld), "DYLD_INSERT_LIBRARIES=%s", lib);
    if (n < 0 || (size_t)n >= sizeof(dyld)) return 1;
    char *args[] = {path, NULL};
    char *env[] = {"PATH=/usr/bin:/bin", "HOME=/var/mobile", "USER=mobile", connect_test==3 ? "GN_HEADLESS_SERVICE=1" : connect_test==2 ? "GN_HEADLESS_NOTIFY=1" : connect_test ? "GN_HEADLESS_CONNECT=1" : "GN_HEADLESS_PROBE=1", dyld, NULL};
    pid_t pid = -1;
    posix_spawnattr_t attr;
    int rc = posix_spawnattr_init(&attr);
    if (rc) { fprintf(stderr,"spawnattr_init: %s (%d)\n",strerror(rc),rc); return 1; }
    size_t chosen = 0;
    rc = posix_spawnattr_setbinpref_np(&attr, 1, &cpu, &chosen);
    fprintf(stderr,"%s spawn preference: rc=%d count=%u\n",cpu==CPU_TYPE_ARM64 ? "ARM64" : "ARM32",rc,(unsigned)chosen);
    if (rc || chosen != 1) { posix_spawnattr_destroy(&attr); return 1; }
    struct sigaction action={0};
    action.sa_handler=request_stop; sigemptyset(&action.sa_mask);
    sigaction(SIGALRM,&action,NULL);sigaction(SIGINT,&action,NULL);sigaction(SIGTERM,&action,NULL);
    if(stop_requested) {posix_spawnattr_destroy(&attr);return 1;}
    rc = posix_spawn(&pid, path, NULL, &attr, args, env);
    posix_spawnattr_destroy(&attr);
    if (rc) {
        fprintf(stderr, "probe spawn failed: %s (%d)\n", strerror(rc), rc);
        return 1;
    }
    active_child=(sig_atomic_t)pid;
    if(stop_requested) kill(pid,SIGKILL);
    int limit = connect_test==3 ? 0 : connect_test==2 ? 640 : connect_test ? 80 : 5;
    fprintf(stderr, "child pid=%d; waiting up to %d seconds\n", pid, limit);
    alarm((unsigned)limit);
    if(connect_test==3) GNStatus("Service child launched");
    while (!stop_requested) {
        int status=0;
        pid_t ret=waitpid(pid,&status,0);
        if(ret==pid) {
            active_child=0;
            alarm(0);
            if(WIFEXITED(status)) {
                if(connect_test==3) {
                    char msg[64]; snprintf(msg,sizeof(msg),"Service child exited: %d",WEXITSTATUS(status)); GNStatus(msg);
                }
                int code=WEXITSTATUS(status);
                const char *result=code==73?"runtime classes found":code==74?"runtime incomplete":code==75?"Direct event(s) sent to local bridge":code==76?"MQTT live, no Direct event":code==77?"no existing session in this process":code==78?"MQTT not live during test":"test not confirmed";
                fprintf(stderr,"child exit=%d (%s)\n",code,result);
                if(connect_test==3) return code;
                return (code==73 || code==75 || code==76)?0:1;
            }
            if(WIFSIGNALED(status)) { fprintf(stderr,"probe child signal=%d\n",WTERMSIG(status)); if(connect_test==3) GNStatus("Service child terminated by signal"); }
            return 1;
        }
        if(ret<0 && errno!=EINTR) {active_child=0;alarm(0);fprintf(stderr,"waitpid: %s\n",strerror(errno));return 1;}
    }
    alarm(0);
    // Kill only our own child, never the existing Gramify process or SpringBoard.
    kill(pid, SIGKILL);
    while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) {}
    active_child=0;
    fprintf(stderr, "test stopped or timed out; child stopped\n");
    return 1;
}

static int service(void) {
    if(getuid()!=501 || geteuid()!=501) return 2;
    // Parent holds the service lock; it is not inherited across exec.
    int lock=GNOpenLock(GN_SERVICE_LOCK);
    if(lock<0)return 1;
    if(flock(lock,LOCK_EX|LOCK_NB)!=0){close(lock);return 0;}
    GNStatus("0.0.20 persistent supervisor started");
    unsigned backoff=5;
    while(!stop_requested) {
        idle_signals();
        if(stop_requested) break;
        if(wait_for_app_exit()!=0) {
            GNStatus("App coordination lock unavailable; retry in 30 seconds");
            sleep(30); continue;
        }
        if(!GNAppAbsent()) continue;
        cpu_type_t cpu=0; const char *path=NULL;
        time_t started=time(NULL);
        int rc=report_all(&cpu,&path) ? 1 : probe(cpu,path,3);
        if(stop_requested) break;
        idle_signals();
        if(stop_requested) break;
        if(rc==79 || !GNAppAbsent()) {
            // Normal app took over. Block on its lifetime lock; no periodic
            // checks or second headless process while the app owns it.
            backoff=5; continue;
        }
        if(time(NULL)-started>=120) backoff=5;
        char msg[128];
        snprintf(msg,sizeof(msg),"Service connection ended (%d); retry in %u seconds",rc,backoff);
        GNStatus(msg);
        sleep(backoff);
        if(backoff<120) backoff=backoff>60?120:backoff*2;
    }
    close(lock);return 0;
}
int main(int argc, char **argv) {
    if(argc==2 && !strcmp(argv[1],"--service")) return service();
    cpu_type_t selected=0;
    const char *app_path = NULL;
    if (argc == 2 && !strcmp(argv[1], "--arch")) return report_all(&selected, &app_path);
    if (argc == 2 && (!strcmp(argv[1], "--probe") || !strcmp(argv[1], "--connect-test") || !strcmp(argv[1], "--notify-test"))) {
        if (report_all(&selected, &app_path)) return 1;
        int mode=!strcmp(argv[1],"--notify-test")?2:!strcmp(argv[1],"--connect-test");
        int lock=-1;
        if(mode){lock=GNOpenLock(GN_SERVICE_LOCK);if(lock<0 || flock(lock,LOCK_EX|LOCK_NB)!=0){if(lock>=0)close(lock);fprintf(stderr,"Automatic service already running or lock unavailable\n");return 2;}}
        int rc=probe(selected,app_path,mode);if(lock>=0)close(lock);return rc;
    }
    if (argc != 2 || strcmp(argv[1], "--test")) {
        fprintf(stderr, "Usage: gramifyd --test | --probe | --arch | --connect-test | --notify-test | --service\n");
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
