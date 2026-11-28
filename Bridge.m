#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dispatch/dispatch.h>
#include <notify.h>
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>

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
static void Test(BOOL direct) {
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    NSTimeInterval *last=direct ? &lastDirectTest : &lastTest;
    if (now-*last < 5) return;
    *last = now;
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
        id action = ((id(*)(id,SEL,id,id))objc_msgSend)(acls,@selector(actionWithLaunchBundleID:callblock:),section,nil);
        if (!b || !action || !SetObject(b,@selector(setSectionID:),section) || !SetObject(b,@selector(setBulletinID:),uid) || !SetObject(b,@selector(setMessage:),(direct ? @"New Direct message — Gramify is closed" : @"Daemon test 0.0.16 — Gramify is closed")) || !SetObject(b,@selector(setDate:),date) || !SetObject(b,@selector(setDefaultAction:),action)) {
            BridgeLog(@"Required bulletin properties missing"); return;
        }
        SetObject(b,@selector(setTitle:),@"Gramify");
        SetObject(b,@selector(setRecordID:),uid);
        SetObject(b,@selector(setPublisherBulletinID:),uid);
        SetObject(b,@selector(setPublicationDate:),date);
        SetObject(b,@selector(setLastInterruptDate:),date);
        SetFlag(b,@selector(setClearable:),YES);
        SetFlag(b,@selector(setShowsMessagePreview:),YES);
        BridgeLog(@"Submitting BBBulletinRequest on BBServer queue");
        if (destination32) {
            ((void(*)(id,SEL,id,id,uint32_t))objc_msgSend)(server,publishSelector,b,section,15);
        } else {
            ((void(*)(id,SEL,id,id,uint64_t))objc_msgSend)(server,publishSelector,b,section,15);
        }
        BridgeLog(@"Test bulletin request submitted; verify display on device");
    });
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
        uint32_t result=notify_register_dispatch("com.gramifynotifications.stage1.test", &token, dispatch_get_main_queue(), ^(int t){ (void)t; Test(NO); });
        uint32_t directResult=notify_register_dispatch("com.gramifynotifications.direct.test", &directToken, dispatch_get_main_queue(), ^(int t){ (void)t; Test(YES); });
        BridgeLog([NSString stringWithFormat:@"0.0.16 bridge loaded; BBServer=%d test registration=%u direct registration=%u",cls!=Nil,result,directResult]);
    }
}
