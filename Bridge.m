#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dispatch/dispatch.h>
#include <notify.h>
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/stat.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>

// Experimental iOS 9 SpringBoard bridge. Only the two fixed test events
// can publish a fixed message for Gramify. No message content is accepted.
static __weak id observedServer;
static dispatch_queue_t observedInitQueue;
static __weak id queueOwner;
// Preserve the Objective-C init-family ownership convention under ARC.
typedef id (*QueueInitIMP)(id __attribute__((ns_consumed)), SEL, id) __attribute__((ns_returns_retained));
static QueueInitIMP oldQueueInit;
static void (*oldLoadProviders)(id,SEL);
static void (*oldInternalPublish)(id,SEL,id,id,uint64_t);
static void (*oldPublish)(id,SEL,id,uint64_t);
static void (*oldPublishRequest)(id,SEL,id,uint64_t);
static int token, directToken;
static NSTimeInterval lastTest, lastDirectTest;
static void BridgeLog(NSString *line) {
    NSLog(@"[GramifyBridge] %@", line);
    FILE *f = fopen("/var/mobile/GramifyBridge.log", "a");
    if (!f) return;
    fprintf(f, "%s %s\n", [[[NSDate date] description] UTF8String], [line UTF8String]);
    fclose(f);
}
static void RememberServer(id server, NSString *source) {
    if (!server) return;
    if (observedServer != server) {
        observedServer = server;
        BridgeLog([NSString stringWithFormat:@"Captured existing BBServer via %@", source]);
    }
}
static id __attribute__((ns_returns_retained)) CaptureQueueInit(id __attribute__((ns_consumed)) self, SEL cmd, id q) {
    id result = oldQueueInit(self,cmd,q);
    if (result) {
        if (q) { observedInitQueue = (dispatch_queue_t)q; queueOwner = result; }
        RememberServer(result,@"initWithQueue:");
    }
    return result;
}
static void CaptureLoadProviders(id self, SEL cmd) {
    RememberServer(self,@"loadDataProvidersAndSettings");
    oldLoadProviders(self,cmd);
}
static void CaptureInternalPublish(id self, SEL cmd, id request, id section, uint64_t destinations) {
    RememberServer(self,@"internal publish");
    oldInternalPublish(self,cmd,request,section,destinations);
}
static void Publish(id self, SEL cmd, id bulletin, uint64_t destinations) {
    RememberServer(self,@"publishBulletin:");
    oldPublish(self,cmd,bulletin,destinations);
}
static void PublishRequest(id self, SEL cmd, id bulletin, uint64_t destinations) {
    RememberServer(self,@"publishBulletinRequest:");
    oldPublishRequest(self,cmd,bulletin,destinations);
}
static BOOL SetObject(id obj, SEL selector, id val) {
    if (![obj respondsToSelector:selector]) return NO;
    ((void(*)(id,SEL,id))objc_msgSend)(obj,selector,val);
    return YES;
}
static void SetFlag(id obj, SEL selector, BOOL val) {
    if ([obj respondsToSelector:selector]) ((void(*)(id,SEL,BOOL))objc_msgSend)(obj,selector,val);
}
static dispatch_queue_t ServerQueue(id server) {
    Ivar ivar = class_getInstanceVariable([server class], "_queue");
    if (ivar && ivar_getTypeEncoding(ivar) && ivar_getTypeEncoding(ivar)[0]=='@') {
        id queue = object_getIvar(server,ivar);
        if (queue) return (dispatch_queue_t)queue;
    }
    if (server == queueOwner && observedInitQueue) return observedInitQueue;
    // iOS 9 uses this global queue in some builds. Do not publish on an unknown queue.
    __unsafe_unretained id *ptr = (__unsafe_unretained id *)dlsym(RTLD_DEFAULT,"__BBServerQueue");
    return ptr ? (dispatch_queue_t)*ptr : nil;
}
static id ObjGet(id obj,SEL sel) {
    Method m=obj?class_getInstanceMethod([obj class],sel):NULL;
    char enc[16]={0};
    if(!m || method_getNumberOfArguments(m)!=2) return nil;
    method_getReturnType(m,enc,sizeof(enc));
    if(enc[0]!='@') return nil;
    return ((id(*)(id,SEL))objc_msgSend)(obj,sel);
}
static int BoolGet(id obj,SEL sel) {
    Method m=obj?class_getInstanceMethod([obj class],sel):NULL;
    char enc[16]={0};
    if(!m || method_getNumberOfArguments(m)!=2) return -1;
    method_getReturnType(m,enc,sizeof(enc));
    if(enc[0]!='B' && enc[0]!='c') return -1;
    return ((BOOL(*)(id,SEL))objc_msgSend)(obj,sel)?1:0;
}
static void ApplyBadge(NSNumber *unread) {
    if(!unread) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        Class cls=objc_getClass("SBApplicationController");
        if(![cls respondsToSelector:@selector(sharedInstance)]) return;
        id ctl=((id(*)(id,SEL))objc_msgSend)(cls,@selector(sharedInstance));
        SEL lookup=@selector(applicationWithBundleIdentifier:);
        if(![ctl respondsToSelector:lookup]) return;
        id app=((id(*)(id,SEL,id))objc_msgSend)(ctl,lookup,@"com.samcejko.shutter");
        for(NSString *candidate in @[@"setBadgeValue:",@"setBadge:"]) {
            SEL sel=NSSelectorFromString(candidate);
            Method m=app?class_getInstanceMethod([app class],sel):NULL;
            char arg[16]={0},ret[16]={0};
            if(!m || method_getNumberOfArguments(m)!=3) continue;
            method_getArgumentType(m,2,arg,sizeof(arg));method_getReturnType(m,ret,sizeof(ret));
            if(arg[0]!='@' || ret[0]!='v') continue;
            ((void(*)(id,SEL,id))objc_msgSend)(app,sel,unread.intValue>0?unread.stringValue:nil);
            BridgeLog(@"Badge update requested");return;
        }
        BridgeLog(@"Badge setter unavailable");
    });
}
// Called only on the captured BBServer queue; inspect its current section map.
static id SectionSettings(id server) {
    Ivar iv=class_getInstanceVariable([server class],"_sectionInfoByID");
    id map=(iv && ivar_getTypeEncoding(iv) && ivar_getTypeEncoding(iv)[0]=='@') ? object_getIvar(server,iv) : nil;
    id section=[map isKindOfClass:[NSDictionary class]] ? map[@"com.samcejko.shutter"] : nil;
    if(!section) {
        Class cls=[server class];SEL sel=@selector(savedSectionInfo);
        Method m=class_getClassMethod(cls,sel);char ret[16]={0};
        if(m && method_getNumberOfArguments(m)==2) {
            method_getReturnType(m,ret,sizeof(ret));
            if(ret[0]=='@') {
                id saved=((id(*)(id,SEL))objc_msgSend)(cls,sel);
                if([saved isKindOfClass:[NSDictionary class]]) section=saved[@"com.samcejko.shutter"];
            }
        }
    }
    id readable=ObjGet(section,@selector(readableSettings));
    return BoolGet(readable,@selector(allowsNotifications))>=0 ? readable : section;
}
static void Test(BOOL direct, NSDictionary *payload) {
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    NSTimeInterval *last=direct ? &lastDirectTest : &lastTest;
    if (!payload && now-*last < 5) return;
    if(!payload) *last = now;
    BridgeLog(direct ? @"Incoming Direct test event received" : @"Independent test event received");
    id server = observedServer;
    Class cls = objc_getClass("BBServer");
    if (!server && [cls respondsToSelector:@selector(sharedInstance)]) server = ((id(*)(id,SEL))objc_msgSend)(cls,@selector(sharedInstance));
    if (!server) { BridgeLog(@"BBServer instance unavailable; no notification attempted"); return; }
    // The device log confirms the internal request method was hooked on iOS 9.
    SEL publishSelector = @selector(_publishBulletinRequest:forSectionID:forDestinations:);
    Method publishMethod = class_getInstanceMethod([server class], publishSelector);
    if (!publishMethod || method_getNumberOfArguments(publishMethod) != 5 || ![server respondsToSelector:publishSelector]) {
        BridgeLog(@"BBServer internal request selector unavailable; no notification attempted"); return;
    }
    char returnType[32] = {0}, requestType[32] = {0}, sectionType[32] = {0}, destinationType[32] = {0};
    method_getReturnType(publishMethod, returnType, sizeof(returnType));
    method_getArgumentType(publishMethod, 2, requestType, sizeof(requestType));
    method_getArgumentType(publishMethod, 3, sectionType, sizeof(sectionType));
    method_getArgumentType(publishMethod, 4, destinationType, sizeof(destinationType));
    if (returnType[0] != 'v' || requestType[0] != '@' || sectionType[0] != '@' || (destinationType[0] != 'Q' && destinationType[0] != 'I' && destinationType[0] != 'L')) {
        BridgeLog([NSString stringWithFormat:@"Unexpected request method signature: %s", method_getTypeEncoding(publishMethod)]); return;
    }
    BOOL destination32 = destinationType[0] == 'I';
    BridgeLog(@"BBServer instance found; internal request selector available; checking queue");
    dispatch_queue_t q = ServerQueue(server);
    if (!q) { BridgeLog(@"BBServer queue unavailable; no notification attempted"); return; }
    BridgeLog(@"BBServer queue found");
    Class bcls = objc_getClass("BBBulletinRequest");
    Class acls = objc_getClass("BBAction");
    if (!bcls || !acls || ![acls respondsToSelector:@selector(actionWithLaunchBundleID:callblock:)]) { BridgeLog(@"BBBulletinRequest or BBAction factory unavailable"); return; }
    dispatch_async(q, ^{
        id b = [[bcls alloc] init];
        NSString *section = @"com.samcejko.shutter";
        NSDate *date = [NSDate date];
        NSString *uid = [[NSProcessInfo processInfo] globallyUniqueString];
        NSString *message=direct ? @"New Direct message — Gramify is closed" : @"Daemon test 0.0.17 — Gramify is closed";
        NSNumber *unread=nil;
        id settings=nil;
        BOOL showPreview=!payload;
        if(payload) {
            settings=SectionSettings(server);
            int allows=BoolGet(settings,@selector(allowsNotifications));
            if(allows==0) {BridgeLog(@"Direct preview skipped: notifications disabled");return;}
            // If we cannot read the section's settings, retain generic delivery only.
            if(allows==1) {
                int preview=BoolGet(settings,@selector(showsMessagePreview));
                if(preview<0) preview=BoolGet(settings,@selector(showsPreview));
                if(preview!=0) { showPreview=YES; message=[NSString stringWithFormat:@"%@: %@",payload[@"name"],payload[@"body"]]; }
                int badge=BoolGet(settings,@selector(allowsBadging));
                if(badge<0) badge=BoolGet(settings,@selector(showsBadge));
                if(badge==1) unread=payload[@"unread"];
            } else {
                BridgeLog(@"Section settings unavailable; skipping preview for privacy");return;
            }
        }
        id action = ((id(*)(id,SEL,id,id))objc_msgSend)(acls,@selector(actionWithLaunchBundleID:callblock:),section,nil);
        if (!b || !action || !SetObject(b,@selector(setSectionID:),section) || !SetObject(b,@selector(setBulletinID:),uid) || !SetObject(b,@selector(setMessage:),message) || !SetObject(b,@selector(setDate:),date) || !SetObject(b,@selector(setDefaultAction:),action)) {
            BridgeLog(@"Required bulletin properties missing"); return;
        }
        SetObject(b,@selector(setTitle:),@"Gramify");
        SetObject(b,@selector(setRecordID:),uid);
        SetObject(b,@selector(setPublisherBulletinID:),uid);
        SetObject(b,@selector(setPublicationDate:),date);
        SetObject(b,@selector(setLastInterruptDate:),date);
        SetFlag(b,@selector(setClearable:),YES);
        SetFlag(b,@selector(setShowsMessagePreview:),showPreview);
        if(payload && BoolGet(settings,@selector(allowsSound))==1) {
            Class sc=objc_getClass("BBSound");
            SEL factory=@selector(soundWithSystemSoundID:);
            Method sm=sc?class_getClassMethod(sc,factory):NULL;
            char arg[16]={0},ret[16]={0};
            if(sm && method_getNumberOfArguments(sm)==3) {
                method_getArgumentType(sm,2,arg,sizeof(arg));method_getReturnType(sm,ret,sizeof(ret));
                if(arg[0]=='I' && ret[0]=='@') {
                    id sound=((id(*)(id,SEL,uint32_t))objc_msgSend)(sc,factory,1007);
                    if(sound) SetObject(b,@selector(setSound:),sound);
                }
            }
        }
        BridgeLog(@"Submitting BBBulletinRequest on BBServer queue");
        if (destination32) {
            ((void(*)(id,SEL,id,id,uint32_t))objc_msgSend)(server,publishSelector,b,section,15);
        } else {
            ((void(*)(id,SEL,id,id,uint64_t))objc_msgSend)(server,publishSelector,b,section,15);
        }
        if(unread) ApplyBadge(unread);
        BridgeLog(payload ? @"Direct preview bulletin submitted; verify display on device" : @"Test bulletin request submitted; verify display on device");
    });
}
// AF_UNIX datagrams are local to the device; no listener on Wi-Fi or 4G.
#define GN_SOCKET "/var/mobile/Library/Caches/gn-direct-v17.sock"
static dispatch_source_t previewSource;
static NSMutableOrderedSet *previewSeen;
static BOOL ShortString(id x,NSUInteger max) {return [x isKindOfClass:[NSString class]] && [x length]>0 && [x length]<=max;}
static void StartPreviewSocket(void) {
    if(geteuid()!=501) {BridgeLog(@"Preview IPC skipped: unexpected SpringBoard uid");return;}
    struct stat st;
    if(lstat(GN_SOCKET,&st)==0) {
        if(!S_ISSOCK(st.st_mode) || st.st_uid!=501 || unlink(GN_SOCKET)!=0) {BridgeLog(@"Preview IPC path not safe");return;}
    } else if(errno!=ENOENT) return;
    int fd=socket(AF_UNIX,SOCK_DGRAM,0);
    if(fd<0) return;
    struct sockaddr_un addr={0};addr.sun_family=AF_UNIX;addr.sun_len=sizeof(addr);
    strlcpy(addr.sun_path,GN_SOCKET,sizeof(addr.sun_path));
    if(fcntl(fd,F_SETFL,O_NONBLOCK)<0 || bind(fd,(struct sockaddr *)&addr,sizeof(addr))!=0) {close(fd);BridgeLog(@"Preview IPC bind failed");return;}
    if(chmod(GN_SOCKET,0600)!=0) {close(fd);unlink(GN_SOCKET);return;}
    previewSeen=[NSMutableOrderedSet orderedSet];
    previewSource=dispatch_source_create(DISPATCH_SOURCE_TYPE_READ,(uintptr_t)fd,0,dispatch_get_main_queue());
    if(!previewSource) {close(fd);unlink(GN_SOCKET);return;}
    dispatch_source_set_event_handler(previewSource, ^{
        for(int i=0;i<16;i++) {
            @autoreleasepool {
                unsigned char buf[4097];ssize_t n=recv(fd,buf,sizeof(buf),0);
                if(n<=0) break;
                if(n>4096) continue;
                id data=[NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:buf length:(NSUInteger)n] options:0 error:NULL];
                if(![data isKindOfClass:[NSDictionary class]]) continue;
                if(!ShortString(data[@"id"],200)||!ShortString(data[@"name"],128)||!ShortString(data[@"body"],360)) continue;
                id count=data[@"unread"];
                if(count && (![count isKindOfClass:[NSNumber class]] || [count doubleValue]<0 || [count doubleValue]>99999)) continue;
                NSString *ident=data[@"id"];
                if([previewSeen containsObject:ident]) continue;
                [previewSeen addObject:ident];if(previewSeen.count>512) [previewSeen removeObjectAtIndex:0];
                Test(YES,data);
            }
        }
    });
    dispatch_source_set_cancel_handler(previewSource,^{close(fd);unlink(GN_SOCKET);});
    dispatch_resume(previewSource);
    BridgeLog(@"0.0.18 local preview IPC ready");
}
__attribute__((constructor)) static void BridgeInit(void) {
    @autoreleasepool {
        if (![[NSBundle mainBundle].bundleIdentifier isEqualToString:@"com.apple.springboard"]) return;
        Class cls = objc_getClass("BBServer");
        if (!cls) {
            dlopen("/System/Library/PrivateFrameworks/BulletinBoard.framework/BulletinBoard", RTLD_LAZY | RTLD_LOCAL);
            cls = objc_getClass("BBServer");
        }
        if (cls) {
            Method m = class_getInstanceMethod(cls,@selector(initWithQueue:));
            if (m && method_getNumberOfArguments(m)==3) {
                oldQueueInit=(QueueInitIMP)method_getImplementation(m);
                class_replaceMethod(cls,@selector(initWithQueue:),(IMP)CaptureQueueInit,method_getTypeEncoding(m));
                BridgeLog(@"Hooked BBServer initWithQueue:");
            }
            m = class_getInstanceMethod(cls,@selector(loadDataProvidersAndSettings));
            if (m && method_getNumberOfArguments(m)==2) {
                oldLoadProviders=(void *)method_getImplementation(m);
                class_replaceMethod(cls,@selector(loadDataProvidersAndSettings),(IMP)CaptureLoadProviders,method_getTypeEncoding(m));
                BridgeLog(@"Hooked BBServer loadDataProvidersAndSettings");
            }
            m = class_getInstanceMethod(cls,@selector(_publishBulletinRequest:forSectionID:forDestinations:));
            if (m && method_getNumberOfArguments(m)==5) {
                oldInternalPublish=(void *)method_getImplementation(m);
                class_replaceMethod(cls,@selector(_publishBulletinRequest:forSectionID:forDestinations:),(IMP)CaptureInternalPublish,method_getTypeEncoding(m));
                BridgeLog(@"Hooked BBServer internal publish");
            }
            m = class_getInstanceMethod(cls,@selector(publishBulletin:destinations:));
            if (m && method_getNumberOfArguments(m)==4) {
                oldPublish=(void *)method_getImplementation(m);
                class_replaceMethod(cls,@selector(publishBulletin:destinations:),(IMP)Publish,method_getTypeEncoding(m));
            }
            m = class_getInstanceMethod(cls,@selector(publishBulletinRequest:destinations:));
            if (m && method_getNumberOfArguments(m)==4) {
                oldPublishRequest=(void *)method_getImplementation(m);
                class_replaceMethod(cls,@selector(publishBulletinRequest:destinations:),(IMP)PublishRequest,method_getTypeEncoding(m));
            }
        }
        uint32_t result=notify_register_dispatch("com.gramifynotifications.stage1.test", &token, dispatch_get_main_queue(), ^(int t){ (void)t; Test(NO,nil); });
        uint32_t directResult=notify_register_dispatch("com.gramifynotifications.direct.test", &directToken, dispatch_get_main_queue(), ^(int t){ (void)t; Test(YES,nil); });
        StartPreviewSocket();
        BridgeLog([NSString stringWithFormat:@"0.0.18 bridge loaded; BBServer=%d test registration=%u direct registration=%u",cls!=Nil,result,directResult]);
    }
}
