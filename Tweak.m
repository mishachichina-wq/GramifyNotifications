#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dispatch/dispatch.h>
#include <stdio.h>

// v0.0.5 stage 1: retain the proven bounded UIKit background task.
// Does not modify Gramify files, SpringBoard, credentials or notification servers.
static UIBackgroundTaskIdentifier taskID;
static void (*originalBackground)(id, SEL);
static BOOL (*originalAppActive)(id, SEL);
static void (*originalItem)(id, SEL, NSNotification *);
static NSMutableOrderedSet *seen;
// Account-scoped local names only; never log names or credentials.
static NSMutableDictionary *senderNames;
static NSString *cacheAccount;
static NSString *const GNNamesKey = @"GN_LocalSenderNames_v1";
static BOOL cacheSavePending;
static id (*originalThreadFromJSON)(id, SEL, id);
static BOOL threadHooked;
static BOOL requestedThisProcess, realtimeHooked, itemHooked, checkingPermission;

// Diagnostics never include account identifiers, credentials or message contents.
static void Log(NSString *message) {
    NSLog(@"[GramifyNotifications] %@", message);
    NSString *line = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], message];
    const char *utf8 = [line UTF8String];
    if (!utf8) return;
    NSArray *paths = @[@"/var/mobile/GramifyNotifications.log",
        [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/GramifyNotifications.log"],
        [NSTemporaryDirectory() stringByAppendingPathComponent:@"GramifyNotifications.log"]];
    for (NSString *path in paths) {
        const char *filename = [path fileSystemRepresentation];
        if (!filename) continue;
        FILE *handle = fopen(filename, "a");
        if (!handle) continue;
        int result = fputs(utf8, handle);
        int closed = fclose(handle);
        if (result != EOF && closed == 0) return;
    }
    NSLog(@"[GramifyNotifications] Could not write diagnostic log");
}


static id Call0(id obj, SEL sel) {
    return [obj respondsToSelector:sel] ? ((id(*)(id, SEL))objc_msgSend)(obj, sel) : nil;
}
static void Void0(id obj, SEL sel) {
    if ([obj respondsToSelector:sel]) ((void(*)(id, SEL))objc_msgSend)(obj, sel);
}
static NSString *String(id obj) {
    if ([obj isKindOfClass:[NSString class]]) return obj;
    if ([obj isKindOfClass:[NSNumber class]]) return [obj stringValue];
    return nil;
}
static NSDictionary *Dict(id obj) { return [obj isKindOfClass:[NSDictionary class]] ? obj : nil; }
static BOOL Hook(Class cls, SEL sel, IMP replacement, IMP *previous) {
    if (!cls) return NO;
    Method method = class_getInstanceMethod(cls, sel);
    if (!method) return NO;
    *previous = method_getImplementation(method);
    class_replaceMethod(cls, sel, replacement, method_getTypeEncoding(method));
    return YES;
}
// Only call cache routines on the main queue. A thread contains SHUser models
// (pk, fullName, username), not necessarily the complete user in each MQTT item.
static void EnsureAccountCache(void) {
    NSString *account = String(Call0((id)objc_getClass("SHSettings"), @selector(userId)));
    if (!account.length) {
        [senderNames removeAllObjects];
        [seen removeAllObjects];
        cacheAccount = nil;
        return;
    }
    if ([cacheAccount isEqualToString:account]) return;
    [senderNames removeAllObjects];
    [seen removeAllObjects];
    cacheAccount = [account copy];
    NSDictionary *saved = Dict([[NSUserDefaults standardUserDefaults] objectForKey:GNNamesKey]);
    if ([String(saved[@"account"]) isEqualToString:account]) {
        NSDictionary *names = Dict(saved[@"names"]);
        if (names.count <= 1024) {
            for (id key in names) {
                NSString *name = String(names[key]);
                if ([key isKindOfClass:[NSString class]] && name.length && name.length <= 256) senderNames[key] = name;
            }
        }
        Log([NSString stringWithFormat:@"Sender cache restored: %lu", (unsigned long)senderNames.count]);
    } else if (saved) {
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:GNNamesKey];
    }
}
static void SaveNames(void) {
    cacheSavePending = NO;
    NSString *account = String(Call0((id)objc_getClass("SHSettings"), @selector(userId)));
    if (!account.length || ![cacheAccount isEqualToString:account]) return;
    [[NSUserDefaults standardUserDefaults] setObject:@{@"account":account,@"names":[senderNames copy]} forKey:GNNamesKey];
    [[NSUserDefaults standardUserDefaults] synchronize];
}
static void ScheduleNameSave(void) {
    if (cacheSavePending) return;
    cacheSavePending = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2*NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (cacheSavePending) SaveNames();
    });
}
static NSDictionary *NamesFromThread(id thread) {
    id users = Call0(thread, @selector(users));
    if (![users isKindOfClass:[NSArray class]]) return nil;
    NSMutableDictionary *names = [NSMutableDictionary dictionary];
    for (id user in users) {
        NSDictionary *json = Dict(user);
        NSString *pk = json ? (String(json[@"pk"]) ?: String(json[@"id"])) : String(Call0(user, @selector(pk)));
        NSString *fullName = json ? String(json[@"full_name"]) : String(Call0(user, @selector(fullName)));
        NSString *username = json ? String(json[@"username"]) : String(Call0(user, @selector(username)));
        NSString *name = fullName.length ? fullName : username;
        if (pk.length && name.length) names[pk] = name;
    }
    return [names copy];
}
static id ThreadFromJSON(id self, SEL cmd, id json) {
    id thread = originalThreadFromJSON(self, cmd, json);
    NSDictionary *names = NamesFromThread(thread);
    if (names.count) {
        NSString *account = [String(Call0((id)objc_getClass("SHSettings"), @selector(userId))) copy];
        void (^store)(void) = ^{
            EnsureAccountCache();
            if (!account.length || ![cacheAccount isEqualToString:account]) return;
            BOOL changed = NO;
            for (NSString *key in names) {
                NSString *name = names[key];
                if (name.length > 256 || [senderNames[key] isEqualToString:name]) continue;
                if (!senderNames[key] && senderNames.count >= 1024) {
                    NSString *old = senderNames.allKeys.firstObject;
                    if (old) [senderNames removeObjectForKey:old];
                }
                senderNames[key] = name;
                changed = YES;
            }
            if (changed) ScheduleNameSave();
        };
        if ([NSThread isMainThread]) store();
        else dispatch_async(dispatch_get_main_queue(), store);
    }
    return thread;
}
static NSString *SenderName(NSDictionary *item, NSString *senderID) {
    EnsureAccountCache();
    NSDictionary *user = Dict(item[@"user"]);
    NSString *userPK = String(user[@"pk"]) ?: String(user[@"id"]);
    NSString *name = nil;
    if (!userPK.length || [userPK isEqualToString:senderID]) {
        name = String(user[@"full_name"]);
        if (!name.length) name = String(user[@"username"]);
    }
    if (!name.length) name = String(item[@"username"]);
    if (!name.length) name = String(senderNames[senderID]);
    if (name.length && name.length <= 256 && senderID.length && cacheAccount.length && ![senderNames[senderID] isEqualToString:name]) {
        if (!senderNames[senderID] && senderNames.count >= 1024) {
            NSString *old = senderNames.allKeys.firstObject;
            if (old) [senderNames removeObjectForKey:old];
        }
        senderNames[senderID] = name;
        ScheduleNameSave();
    }
    return name;
}
static void EndTask(void) {
    UIBackgroundTaskIdentifier old = taskID;
    taskID = UIBackgroundTaskInvalid;
    if (old != UIBackgroundTaskInvalid) [[UIApplication sharedApplication] endBackgroundTask:old];
}
static BOOL AppActive(id self, SEL cmd) {
    if (taskID != UIBackgroundTaskInvalid && [UIApplication sharedApplication].applicationState == UIApplicationStateBackground) return YES;
    return originalAppActive(self, cmd);
}
static void EnterBackground(id self, SEL cmd) {
    UIApplication *app = [UIApplication sharedApplication];
    if (taskID != UIBackgroundTaskInvalid) return;
    if (!(app.currentUserNotificationSettings.types & (UIUserNotificationTypeAlert | UIUserNotificationTypeBadge | UIUserNotificationTypeSound))) {
        originalBackground(self, cmd);
        return;
    }
    taskID = [app beginBackgroundTaskWithName:@"GramifyNotifications" expirationHandler:^{
        UIBackgroundTaskIdentifier old = taskID;
        taskID = UIBackgroundTaskInvalid;
        if (app.applicationState == UIApplicationStateBackground) originalBackground(self, cmd);
        if (old != UIBackgroundTaskInvalid) [app endBackgroundTask:old];
        Log(@"Background time expired");
    }];
    if (taskID == UIBackgroundTaskInvalid) { originalBackground(self, cmd); return; }
    Log(@"Background task started");
    Void0(self, @selector(connectIfPossible));
}
static void CheckPermission(NSUInteger attempts) {
    UIApplication *app = [UIApplication sharedApplication];
    UIUserNotificationType types = app.currentUserNotificationSettings.types;
    if (types & UIUserNotificationTypeAlert) {
        checkingPermission = NO;
        Log([NSString stringWithFormat:@"Permission granted: %lu", (unsigned long)types]);
        return;
    }
    if (!attempts) {
        checkingPermission = NO;
        Log([NSString stringWithFormat:@"No alert permission after registration; types=%lu", (unsigned long)types]);
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        CheckPermission(attempts - 1);
    });
}
static void Register(UIApplication *app) {
    if (!app || app.applicationState != UIApplicationStateActive) return;
    if (![app respondsToSelector:@selector(registerUserNotificationSettings:)]) { Log(@"Registration API missing"); return; }
    if (!requestedThisProcess) {
        requestedThisProcess = YES;
        Log([NSString stringWithFormat:@"Requesting permission; current types=%lu", (unsigned long)app.currentUserNotificationSettings.types]);
        [app registerUserNotificationSettings:[UIUserNotificationSettings settingsForTypes:(UIUserNotificationTypeAlert|UIUserNotificationTypeSound|UIUserNotificationTypeBadge) categories:nil]];
    }
    if (!checkingPermission) { checkingPermission = YES; CheckPermission(45); }
}
static void Deliver(NSDictionary *info, NSUInteger unread) {
    UIApplication *app = [UIApplication sharedApplication];
    UIUserNotificationType types = app.currentUserNotificationSettings.types;
    if (types & UIUserNotificationTypeBadge) app.applicationIconBadgeNumber = (NSInteger)unread;
    if (app.applicationState != UIApplicationStateBackground || taskID == UIBackgroundTaskInvalid) return;
    if (!(types & UIUserNotificationTypeAlert)) return;
    if (![String(info[@"op"]) isEqualToString:@"add"]) return;
    NSDictionary *item = Dict(info[@"item"]);
    NSString *senderID = String(item[@"user_id"]);
    NSString *itemID = String(item[@"item_id"]) ?: String(info[@"itemId"]);
    id own = Call0((id)objc_getClass("SHSettings"), @selector(userId));
    NSString *ownID = String(own);
    if (!item || !senderID.length || !ownID.length || [senderID isEqualToString:ownID] || !itemID.length) return;
    NSString *kind = String(item[@"item_type"]);
    if ([kind isEqualToString:@"action_log"] || [kind isEqualToString:@"video_call_event"]) return;
    if ([seen containsObject:itemID]) return;
    [seen addObject:itemID];
    if (seen.count > 256) [seen removeObjectAtIndex:0];
    // Reject delayed historical replays. Missing timestamp is allowed for initial compatibility tests.
    double stamp = [String(item[@"timestamp"]) doubleValue];
    while (stamp > 100000000000.0) stamp /= 1000.0;
    if (stamp > 0 && [[NSDate date] timeIntervalSince1970] - stamp > 120.0) return;
    NSString *body = String(item[@"text"]);
    if (!body.length) body = @"New Direct message";
    if (body.length > 200) body = [body substringToIndex:200];
    NSString *name = SenderName(item, senderID);
    UILocalNotification *n = [[UILocalNotification alloc] init];
    n.alertTitle = @"Gramify";
    // iOS 9 may display the app name rather than the alert title on its lock screen.
    n.alertBody = name.length ? [NSString stringWithFormat:@"%@: %@", name, body] : body;
    Log([NSString stringWithFormat:@"Sender lookup: %@; cached entries=%lu", name.length ? @"resolved" : @"not found", (unsigned long)senderNames.count]);
    if (types & UIUserNotificationTypeSound) n.soundName = UILocalNotificationDefaultSoundName;
    if (types & UIUserNotificationTypeBadge) n.applicationIconBadgeNumber = (NSInteger)unread;
    [app presentLocalNotificationNow:n];
    Log(@"Direct notification delivered");
}
static void Item(id self, SEL cmd, NSNotification *note) {
    originalItem(self, cmd, note);
    NSDictionary *info = [Dict(note.userInfo) copy];
    NSUInteger count = ((NSUInteger(*)(id, SEL))objc_msgSend)(self, @selector(unreadCount));
    dispatch_async(dispatch_get_main_queue(), ^{ Deliver(info, count); });
}
static void InstallHooks(void) {
    NSBundle *bundle = [NSBundle mainBundle];
    if (![[bundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] isEqualToString:@"0.3.21"]) {
        Log(@"Unexpected app version: only permission/test enabled");
        return;
    }
    Class rt = objc_getClass("SHRealtime"), mon = objc_getClass("SHDirectMonitor");
    Class threadClass = objc_getClass("SHDirectThread");
    if (!threadHooked && threadClass) {
        threadHooked = Hook(object_getClass(threadClass), @selector(fromJSON:), (IMP)ThreadFromJSON, (IMP *)&originalThreadFromJSON);
        Log(threadHooked ? @"Thread sender-cache hook installed" : @"Thread sender-cache hook unavailable");
    }
    if (!realtimeHooked && rt && class_getInstanceMethod(rt,@selector(appEnteredBackground)) && class_getInstanceMethod(rt,@selector(appActive))) {
        Hook(rt,@selector(appActive),(IMP)AppActive,(IMP *)&originalAppActive);
        Hook(rt,@selector(appEnteredBackground),(IMP)EnterBackground,(IMP *)&originalBackground);
        realtimeHooked = YES;
        Log(@"Realtime hooks installed");
    }
    if (!itemHooked && mon && class_getInstanceMethod(mon,@selector(realtimeItem:)) && class_getInstanceMethod(mon,@selector(unreadCount))) {
        Hook(mon,@selector(realtimeItem:),(IMP)Item,(IMP *)&originalItem);
        itemHooked = YES;
        Log(@"Direct hook installed");
    }
    if (!realtimeHooked || !itemHooked) Log([NSString stringWithFormat:@"Hook availability: realtime=%d direct=%d", realtimeHooked, itemHooked]);
}
static void Activate(void) {
    EnsureAccountCache();
    InstallHooks();
    EndTask();
    Register([UIApplication sharedApplication]);
}
__attribute__((constructor)) static void Init(void) {
    @autoreleasepool {
        NSBundle *bundle = [NSBundle mainBundle];
        if (![bundle.bundleIdentifier isEqualToString:@"com.samcejko.shutter"]) return;
        taskID = UIBackgroundTaskInvalid;
        seen = [[NSMutableOrderedSet alloc] init];
        senderNames = [[NSMutableDictionary alloc] init];
        Log([NSString stringWithFormat:@"0.0.5 stage1 loaded; bundle=%@ version=%@", bundle.bundleIdentifier, [bundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"]]);
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note){
            (void)note;
            Activate();
        }];
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note){
            (void)note;
            if (cacheSavePending) SaveNames();
        }];
        [[NSNotificationCenter defaultCenter] addObserverForName:@"SHDirectUnreadDidChangeNotification" object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note){
            (void)note;
            UIApplication *app = [UIApplication sharedApplication];
            id monitor = Call0((id)objc_getClass("SHDirectMonitor"), @selector(shared));
            if ([monitor respondsToSelector:@selector(unreadCount)] && (app.currentUserNotificationSettings.types & UIUserNotificationTypeBadge)) {
                app.applicationIconBadgeNumber = (NSInteger)((NSUInteger(*)(id, SEL))objc_msgSend)(monitor, @selector(unreadCount));
            }
        }];
        dispatch_async(dispatch_get_main_queue(), ^{
            InstallHooks();
            if ([UIApplication sharedApplication].applicationState == UIApplicationStateActive) Activate();
        });
    }
}
