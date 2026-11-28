#include <notify.h>
#include <stdio.h>
#include <unistd.h>
#include <string.h>
#include <time.h>
#include <errno.h>
// Explicitly invoked, finite test only. No account data, network, or power assertions.
int main(int argc, char **argv) {
    if (argc != 2 || strcmp(argv[1], "--test")) {
        fprintf(stderr, "Usage: gramifyd --test\n");
        return 2;
    }
    fprintf(stderr, "gramifyd stage1: test in 30 seconds (pid %d)\n", getpid());
    struct timespec remaining = {30, 0};
    while (nanosleep(&remaining, &remaining) != 0) {
        if (errno != EINTR) return 1;
    }
    unsigned int result = notify_post("com.gramifynotifications.stage1.test");
    fprintf(stderr, "gramifyd stage1: notify_post=%u; exiting\n", result);
    return result == NOTIFY_STATUS_OK ? 0 : 1;
}
