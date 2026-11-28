#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <CFNetwork/CFNetwork.h>
#include <sys/socket.h>
#include <notify.h>
#include <signal.h>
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
// uses it. No session tokens or message bodies are exported here.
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

static NSString *TextValue(id obj) {
    if ([obj isKindOfClass:[NSString class]]) return obj;
    if ([obj isKindOfClass:[NSNumber class]]) return [obj stringValue];
    return nil;
}
static NSDictionary *DictionaryValue(id obj) { return [obj isKindOfClass:[NSDictionary class]] ? obj : nil; }
static BOOL Hook(Class cls, SEL sel, IMP replacement, IMP *previous) {
    Method method = cls ? class_getInstanceMethod(cls,sel) : NULL;
    if (!method) return NO;
    *previous = method_getImplementation(method);
    class_replaceMethod(cls,sel,replacement,method_getTypeEncoding(method));
    return YES;
}
static void Log(NSString *message) { Say([message UTF8String]); }

// A non-owning CFStream pair marks the existing TCP connection. Gramify remains
// the only reader/writer; these streams never read or write application data.
static volatile int wakeRegistrations;
static BOOL wakeHooksInstalled;
static char wakeAssociation;
static BOOL (*originalTLSConnect)(id,SEL,id,int,BOOL,int,int,id __autoreleasing *);
static void (*originalTLSClose)(id,SEL);
static BOOL WakeModeConfigured(void) {
    id modes = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"UIBackgroundModes"];
    return [modes isKindOfClass:[NSArray class]] && [modes containsObject:@"voip"];
}
@interface GNWakeStreams : NSObject {
    CFReadStreamRef input;
    CFWriteStreamRef output;
    BOOL registered;
}
- (BOOL)attach:(int)fd;
@end
@implementation GNWakeStreams
- (BOOL)attach:(int)fd {
    if(fd<0) return NO;
    struct sockaddr_storage peer;
    socklen_t len=sizeof(peer);
    if(getpeername(fd,(struct sockaddr *)&peer,&len)!=0) return NO;
    CFStreamCreatePairWithSocket(kCFAllocatorDefault,fd,&input,&output);
    if(!input || !output) return NO;
    if(!CFReadStreamSetProperty(input,kCFStreamPropertyShouldCloseNativeSocket,kCFBooleanFalse) ||
       !CFWriteStreamSetProperty(output,kCFStreamPropertyShouldCloseNativeSocket,kCFBooleanFalse)) return NO;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    BOOL readOK=CFReadStreamSetProperty(input,kCFStreamNetworkServiceType,kCFStreamNetworkServiceTypeVoIP);
    BOOL writeOK=CFWriteStreamSetProperty(output,kCFStreamNetworkServiceType,kCFStreamNetworkServiceTypeVoIP);
#pragma clang diagnostic pop
    Log([NSString stringWithFormat:@"MQTT VoIP properties: read=%d write=%d",readOK,writeOK]);
    if(!readOK || !writeOK) return NO;
    BOOL openRead=CFReadStreamOpen(input);
    BOOL openWrite=CFWriteStreamOpen(output);
    Log([NSString stringWithFormat:@"MQTT VoIP streams opened: read=%d write=%d",openRead,openWrite]);
    if(!openRead || !openWrite) return NO;
    registered=YES;
    __sync_add_and_fetch(&wakeRegistrations,1);
    return YES;
}
- (void)dealloc {
    if(registered) __sync_sub_and_fetch(&wakeRegistrations,1);
    if(input){CFReadStreamClose(input);CFRelease(input);}
    if(output){CFWriteStreamClose(output);CFRelease(output);}
}
@end
static void DropWakeStreams(id socket) {
    if(objc_getAssociatedObject(socket,&wakeAssociation)) {
        objc_setAssociatedObject(socket,&wakeAssociation,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        Log(@"MQTT VoIP registration released");
    }
}
static BOOL TLSConnect(id self,SEL cmd,id host,int port,BOOL verify,int ct,int rt,id __autoreleasing *error) {
    // Do not change any original connection arguments or certificate checks.
    DropWakeStreams(self);
    BOOL ok=originalTLSConnect(self,cmd,host,port,verify,ct,rt,error);
    if(!ok || ![host isKindOfClass:[NSString class]] || ![host isEqualToString:@"edge-mqtt.facebook.com"]) return ok;
    if(!WakeModeConfigured()){Log(@"MQTT direct wake disabled: voip missing from Info.plist");return ok;}
    SEL descriptor=@selector(fileDescriptor);
    if(![self respondsToSelector:descriptor]) return ok;
    int fd=((int(*)(id,SEL))objc_msgSend)(self,descriptor);
    GNWakeStreams *streams=[[GNWakeStreams alloc] init];
    if([streams attach:fd]) {
        objc_setAssociatedObject(self,&wakeAssociation,streams,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        Log(@"MQTT wake registration accepted (wake not yet verified)");
    } else Log(@"MQTT wake registration failed; using normal connection");
    return ok;
}
static void TLSClose(id self,SEL cmd) {
    DropWakeStreams(self);
    originalTLSClose(self,cmd);
}
static void InstallWakeHooks(void) {
    if(wakeHooksInstalled) return;
    if(!WakeModeConfigured()) {Log(@"Headless wake not configured in Info.plist");return;}
    Class cls=objc_getClass("SHTLSSocket");
    SEL connect=@selector(connectToHost:port:verify:connectTimeoutMs:readTimeoutMs:error:);
    Method cm=class_getInstanceMethod(cls,connect), close=class_getInstanceMethod(cls,@selector(close));
    Method fd=class_getInstanceMethod(cls,@selector(fileDescriptor));
    if(!cm || !close || !fd || method_getNumberOfArguments(cm)!=8 || method_getNumberOfArguments(close)!=2 || method_getNumberOfArguments(fd)!=2) {
        Log(@"MQTT socket hook methods missing");return;
    }
    char enc[16]; method_getReturnType(cm,enc,sizeof(enc));
    if(enc[0]!='c' && enc[0]!='B') {Log(@"MQTT socket hook return mismatch");return;}
    // Exact armv7 method encoding inspected in Gramify 0.3.21.
    const char expected[]={'@','i','c','i','i','^'};
    for(unsigned i=0;i<6;i++) {
        method_getArgumentType(cm,i+2,enc,sizeof(enc));
        if(enc[0]!=expected[i] && !(i==2 && enc[0]=='B')) {Log(@"MQTT socket hook argument mismatch");return;}
    }
    method_getReturnType(fd,enc,sizeof(enc)); if(enc[0]!='i') return;
    method_getReturnType(close,enc,sizeof(enc)); if(enc[0]!='v') return;
    Hook(cls,@selector(close),(IMP)TLSClose,(IMP *)&originalTLSClose);
    Hook(cls,connect,(IMP)TLSConnect,(IMP *)&originalTLSConnect);
    wakeHooksInstalled=YES;
    Log(@"MQTT native socket wake hooks installed");
}


static int ConnectionTest(Class realtime, Class settings, BOOL deliverTest) {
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
    NSString *ownID = nil;
    if (deliverTest) {
        if (!HasMethod(settings,@selector(userId),YES,'@',2)) { Say("userId method unavailable; test stopped"); return 74; }
        ownID = TextValue(Get((id)settings,@selector(userId)));
        if (!ownID.length) { Say("account identity unavailable; test stopped"); return 77; }
        InstallWakeHooks();
    }
    // SHRealtime otherwise consults UIApplication.applicationState. Override
    // only in this test child; never install this hook in the normal app.
    Method active=class_getInstanceMethod(realtime,@selector(appActive));
    IMP prior=method_setImplementation(active,(IMP)HeadlessActive);
    id rt=Get((id)realtime,@selector(shared));
    if (!rt) { method_setImplementation(active,prior); Say("realtime singleton unavailable"); return 74; }
    __block BOOL event=NO, inboxDone=NO, inboxOK=NO;
    NSNotificationCenter *nc=[NSNotificationCenter defaultCenter];
    id obs=[nc addObserverForName:@"SHRealtimeDirectItemNotification" object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note){
        if (!deliverTest) { event=YES; Say("Direct event received (content not logged)"); return; }
        // Only a new incoming Direct item triggers the test, not read receipts,
        // outgoing messages or old replayed events. Do not copy content to IPC.
        if (event) return;
        NSDictionary *info=DictionaryValue(note.userInfo), *item=DictionaryValue(info[@"item"]);
        NSString *sender=TextValue(item[@"user_id"]), *itemID=TextValue(item[@"item_id"]) ?: TextValue(info[@"itemId"]);
        NSString *kind=TextValue(item[@"item_type"]);
        if (![TextValue(info[@"op"]) isEqualToString:@"add"] || !sender.length || !itemID.length || [sender isEqualToString:ownID]) return;
        if ([kind isEqualToString:@"action_log"] || [kind isEqualToString:@"video_call_event"]) return;
        double stamp=[TextValue(item[@"timestamp"]) doubleValue];
        while(stamp > 100000000000.0) stamp/=1000.0;
        if(stamp>0 && [[NSDate date] timeIntervalSince1970]-stamp>120.0) return;
        uint32_t status=notify_post("com.gramifynotifications.direct.test");
        fprintf(stderr,"Incoming Direct event; bridge notify_post=%u (no content logged)\n",status); fflush(stderr);
        event=(status==NOTIFY_STATUS_OK);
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
    Say(deliverTest ? "starting MQTT notification test; up to 600 seconds" : "starting original MQTT client; test only, up to 60 seconds");
    CFAbsoluteTime end=CFAbsoluteTimeGetCurrent()+(deliverTest?600.0:60.0);
    Invoke(rt,@selector(start));
    id task=((id(*)(id,SEL,id,id))objc_msgSend)((id)api,inbox,nil,reply);
    BOOL everLive=NO;
    while (CFAbsoluteTimeGetCurrent()<end && !event) {
        @autoreleasepool {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode,deliverTest?2.0:0.5,false);
            if (Flag(rt,@selector(live)) && !everLive) {
                everLive=YES; Say(deliverTest ? "MQTT LIVE; lock screen now or send a Direct test" : "MQTT LIVE; send a test Direct message now");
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
    const char *delivery=getenv("GN_HEADLESS_NOTIFY");
    BOOL runProbe=probe && !strcmp(probe,"1"), runConnect=connect && !strcmp(connect,"1"), runNotify=delivery && !strcmp(delivery,"1");
    if (!runProbe && !runConnect && !runNotify) return;
    @autoreleasepool {
        char path[PATH_MAX]; uint32_t size=sizeof(path);
        const char *actual=_NSGetExecutablePath(path,&size)==0 ? path : "unavailable";
        Class rt=objc_getClass("SHRealtime"), conn=objc_getClass("SHRealtimeConnection"), tls=objc_getClass("SHTLSSocket"), mon=objc_getClass("SHDirectMonitor"), settings=objc_getClass("SHSettings");
        BOOL start=HasMethod(rt,@selector(start),NO,'v',2), shared=HasMethod(rt,@selector(shared),YES,'@',2), event=HasMethod(mon,@selector(realtimeItem:),NO,'v',3);
        fprintf(stderr,"GN standalone probe: %u-bit pid=%d uid=%d\nexecutable=%s\n",(unsigned)(sizeof(void *)*8),getpid(),getuid(),actual);
        fprintf(stderr,"classes: realtime=%d connection=%d tls=%d monitor=%d settings=%d\nmethods: start=%d shared=%d event=%d\n",rt!=Nil,conn!=Nil,tls!=Nil,mon!=Nil,settings!=Nil,start,shared,event); fflush(stderr);
        if (!(rt && conn && tls && mon && settings && start && shared && event)) _exit(74);
        if (!runConnect && !runNotify) _exit(73);
        // Additional hard watchdog; no persistent service in this build.
        if (runNotify) { signal(SIGALRM,SIG_DFL); alarm(630); }
        _exit(ConnectionTest(rt,settings,runNotify));
    }
}
