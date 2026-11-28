#include <objc/runtime.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <mach-o/dyld.h>
#include <limits.h>
#include <stdint.h>

// Only the explicitly launched diagnostic child runs this constructor.
// Do not instantiate classes, read account data, install hooks or make requests.
__attribute__((constructor)) static void GNProbe(void) {
    const char *flag=getenv("GN_HEADLESS_PROBE");
    if (!flag || strcmp(flag,"1")) return;
    char path[PATH_MAX];
    uint32_t size=sizeof(path);
    const char *actual=_NSGetExecutablePath(path,&size)==0 ? path : "unavailable";
    Class realtime=objc_getClass("SHRealtime");
    Class connection=objc_getClass("SHRealtimeConnection");
    Class socket=objc_getClass("SHTLSSocket");
    Class monitor=objc_getClass("SHDirectMonitor");
    Class settings=objc_getClass("SHSettings");
    int start=realtime && class_getInstanceMethod(realtime,sel_registerName("start"));
    int shared=realtime && class_getClassMethod(realtime,sel_registerName("shared"));
    int event=monitor && class_getInstanceMethod(monitor,sel_registerName("realtimeItem:"));
    fprintf(stderr,"GN standalone probe: %u-bit pid=%d uid=%d\n",(unsigned)(sizeof(void *)*8),getpid(),getuid());
    fprintf(stderr,"executable=%s\n",actual);
    fprintf(stderr,"classes: realtime=%d connection=%d tls=%d monitor=%d settings=%d\n",realtime!=0,connection!=0,socket!=0,monitor!=0,settings!=0);
    fprintf(stderr,"methods: start=%d shared=%d event=%d\n",start,shared,event);
    fflush(stderr);
    _exit(realtime && connection && socket && monitor && settings && start && shared && event ? 73 : 74);
}
