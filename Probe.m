#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dispatch/dispatch.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <mach-o/dyld.h>
#include <limits.h>
#include <stdint.h>

// This library has an inert Substrate filter. Only the explicit test child
// uses it. No session tokens or message bodies are read or exported here.
static void Say(const char *s) { fprintf(stderr, "%s\n", s); fflush(stderr); }
static BOOL HasMethod(Class cls, SEL sel, BOOL classMethod, char ret, unsigned args) {
    Method m = cls ? (classMethod ? class_getClassMethod(cls,sel) : class_getInstanceMethod(cls,sel)) : NULL;
    if (!m || method_getNumberOfArguments(m) != args) return NO;
    char type[32] = {0}; method_getReturnType(m,type,sizeof(type));
    return type[0] == ret || (ret == 'c' && type[0] == 'B');
}
static id Get(id obj, SEL sel) { return ((id(*)(id,SEL))objc_msgSend)(obj,sel); }
static BOOL Flag(id obj, SEL sel) { return ((BOOL(*)(id,SEL))objc_msgSend)(obj,sel); }
static void Invoke(id obj, SEL sel) { ((void(*)(id,SEL))objc_msgSend)(obj,sel); }
static BOOL HeadlessActive(id obj, SEL cmd) { (void)obj; (void)cmd; return YES; }
static void IdleSource(void *info) { (void)info; }

static int ConnectionTest(Class realtime, Class settings) {
    // Do not guess credentials or create a new login. Only use the existing
    // session through the original app's own API in this manually started child.
    if (getuid()!=501 || geteuid()!=501) { Say("run as mobile"); return 74; }
    if (![[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.samcejko.shutter"] ||
        ![[[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] isEqualToString:@"0.3.21"]) {
        Say("unexpected app bundle/version; stopped"); return 74;
    }
    Class api = objc_getClass("SHInstagram");
    SEL inbox = @selector(directInboxWithCursor:completion:);
    if (!HasMethod(settings,@selector(isLoggedIn),YES,'c',2) ||
        !HasMethod(realtime,@selector(shared),YES,'@',2) ||
        !HasMethod(realtime,@selector(start),NO,'v',2) ||
        !HasMethod(realtime,@selector(stop),NO,'v',2) ||
        !HasMethod(realtime,@selector(live),NO,'c',2) ||
        !HasMethod(realtime,@selector(appActive),NO,'c',2) ||
        !HasMethod(api,inbox,YES,'@',4)) { Say("required method missing or ABI mismatch"); return 74; }
    Method im = class_getClassMethod(api,inbox);
    char a[16]={0}, b[16]={0};
    method_getArgumentType(im,2,a,sizeof(a)); method_getArgumentType(im,3,b,sizeof(b));
    if (a[0]!='@' || b[0]!='@' || b[1]!='?') { Say("inbox ABI mismatch"); return 74; }
    if (!Flag((id)settings,@selector(isLoggedIn))) { Say("existing session unavailable in this process; no network request made"); return 77; }
    Say("existing session available (no credentials displayed)");
    // SHRealtime otherwise consults UIApplication.applicationState. Override
    // only in this test child; never install this hook in the normal app.
    Method active=class_getInstanceMethod(realtime,@selector(appActive));
    IMP prior=method_setImplementation(active,(IMP)HeadlessActive);
    id rt=Get((id)realtime,@selector(shared));
    if (!rt) { method_setImplementation(active,prior); Say("realtime singleton unavailable"); return 74; }
    __block BOOL event=NO, inboxDone=NO, inboxOK=NO;
    NSNotificationCenter *nc=[NSNotificationCenter defaultCenter];
    id obs=[nc addObserverForName:@"SHRealtimeDirectItemNotification" object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note){
        (void)note; event=YES; Say("Direct event received (content not logged)");
    }];
    // The original inbox API parses seq_id/snapshot and notifies SHRealtime.
    // Completion ABI verified in Gramify 0.3.21: threads, cursor, error.
    void (^reply)(id,id,id)=^(id threads,id cursor,id error){
        (void)cursor;
        dispatch_async(dispatch_get_main_queue(),^{
            inboxDone=YES; inboxOK=!error && [threads isKindOfClass:[NSArray class]];
            Say(inboxOK ? "initial Direct inbox OK" : "initial Direct inbox failed");
        });
    };
    CFRunLoopSourceContext ctx={0}; ctx.perform=IdleSource;
    CFRunLoopSourceRef source=CFRunLoopSourceCreate(kCFAllocatorDefault,0,&ctx);
    if (!source) { [nc removeObserver:obs]; method_setImplementation(active,prior); return 74; }
    CFRunLoopAddSource(CFRunLoopGetCurrent(),source,kCFRunLoopDefaultMode);
    Say("starting original MQTT client; test only, up to 60 seconds");
    CFAbsoluteTime end=CFAbsoluteTimeGetCurrent()+60.0;
    Invoke(rt,@selector(start));
    id task=((id(*)(id,SEL,id,id))objc_msgSend)((id)api,inbox,nil,reply);
    BOOL everLive=NO;
    while (CFAbsoluteTimeGetCurrent()<end && !event) {
        @autoreleasepool {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode,0.5,false);
            if (Flag(rt,@selector(live)) && !everLive) {
                everLive=YES; Say("MQTT LIVE; send a test Direct message now");
            }
        }
        if (inboxDone && !inboxOK && !everLive) break;
    }
    [nc removeObserver:obs];
    if (!inboxDone && [task respondsToSelector:@selector(cancel)]) Invoke(task,@selector(cancel));
    Invoke(rt,@selector(stop));
    method_setImplementation(active,prior);
    CFRunLoopRemoveSource(CFRunLoopGetCurrent(),source,kCFRunLoopDefaultMode); CFRelease(source);
    Say("connection test stopped");
    return event ? 75 : everLive ? 76 : 78;
}
__attribute__((constructor)) static void GNProbe(void) {
    const char *probe=getenv("GN_HEADLESS_PROBE"), *connect=getenv("GN_HEADLESS_CONNECT");
    BOOL runProbe=probe && !strcmp(probe,"1"), runConnect=connect && !strcmp(connect,"1");
    if (!runProbe && !runConnect) return;
    @autoreleasepool {
        char path[PATH_MAX]; uint32_t size=sizeof(path);
        const char *actual=_NSGetExecutablePath(path,&size)==0 ? path : "unavailable";
        Class rt=objc_getClass("SHRealtime"), conn=objc_getClass("SHRealtimeConnection"), tls=objc_getClass("SHTLSSocket"), mon=objc_getClass("SHDirectMonitor"), settings=objc_getClass("SHSettings");
        BOOL start=HasMethod(rt,@selector(start),NO,'v',2), shared=HasMethod(rt,@selector(shared),YES,'@',2), event=HasMethod(mon,@selector(realtimeItem:),NO,'v',3);
        fprintf(stderr,"GN standalone probe: %u-bit pid=%d uid=%d\nexecutable=%s\n",(unsigned)(sizeof(void *)*8),getpid(),getuid(),actual);
        fprintf(stderr,"classes: realtime=%d connection=%d tls=%d monitor=%d settings=%d\nmethods: start=%d shared=%d event=%d\n",rt!=Nil,conn!=Nil,tls!=Nil,mon!=Nil,settings!=Nil,start,shared,event); fflush(stderr);
        if (!(rt && conn && tls && mon && settings && start && shared && event)) _exit(74);
        if (!runConnect) _exit(73);
        _exit(ConnectionTest(rt,settings));
    }
}
