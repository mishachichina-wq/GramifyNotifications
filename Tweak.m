#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dispatch/dispatch.h>
#include <stdio.h>

// v0.0.4 ECO: bounded real-time window + system-scheduled background fetch.
// No permanent assertions, audio, daemon or external server. Requires UIBackgroundModes=fetch.
static UIBackgroundTaskIdentifier taskID;
static void (*originalBackground)(id, SEL);
static BOOL (*originalAppActive)(id, SEL);
static void (*originalItem)(id, SEL, NSNotification *);
static NSMutableOrderedSet *seen;
// In-memory only; the user IDs and names are not written to diagnostic logs.
static NSMutableDictionary *senderNames;
static NSString *cacheAccount;
static id (*originalThreadFromJSON)(id, SEL, id);
static BOOL threadHooked;
static BOOL fetchHooked, fetchInFlight, wasActive;
static NSUInteger fetchGeneration;
static id fetchTask;
static NSString *const EcoKey = @"GN_EcoState_v1";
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
    if (![cacheAccount isEqualToString:account]) {
        [senderNames removeAllObjects];
        [seen removeAllObjects];
        cacheAccount = [account copy];
    }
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
            if (senderNames.count + names.count > 4096) [senderNames removeAllObjects];
            [senderNames addEntriesFromDictionary:names];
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
    return name;
}
// Store only the account scope, time boundary and recently delivered item IDs.
// Never store message bodies, names or authentication data here.
static NSDictionary *EcoState(NSString *account) {
    NSDictionary *state = Dict([[NSUserDefaults standardUserDefaults] objectForKey:EcoKey]);
    return account.length && [String(state[@"account"]) isEqualToString:account] ? state : nil;
}
static void SaveEcoState(NSString *account, NSTimeInterval boundary, NSArray *ids) {
    if (!account.length || boundary <= 0) return;
    if (ids.count > 256) ids = [ids subarrayWithRange:NSMakeRange(ids.count - 256, 256)];
    [[NSUserDefaults standardUserDefaults] setObject:@{@"account":account,@"boundary":@(boundary),@"ids":ids ?: @[]} forKey:EcoKey];
    [[NSUserDefaults standardUserDefaults] synchronize];
}
static NSString *CurrentAccount(void) {
    return String(Call0((id)objc_getClass("SHSettings"), @selector(userId)));
}
static NSArray *EcoIDs(NSDictionary *state) {
    id ids = state[@"ids"];
    return [ids isKindOfClass:[NSArray class]] ? ids : @[];
}
static void StartEcoWindow(void) {
    NSString *account = CurrentAccount();
    if (!account.length) return;
    NSDictionary *state = EcoState(account);
    SaveEcoState(account, [[NSDate date] timeIntervalSince1970], EcoIDs(state));
}
static void RememberDelivered(NSString *itemID, NSString *account) {
    NSDictionary *state = EcoState(account);
    NSTimeInterval boundary = [state[@"boundary"] doubleValue];
    if (!boundary || !itemID.length) return;
    NSMutableOrderedSet *ids = [NSMutableOrderedSet orderedSetWithArray:EcoIDs(state)];
    [ids addObject:itemID];
    SaveEcoState(account, boundary, [ids array]);
}
static BOOL IsUnread(id thread) {
    return [thread respondsToSelector:@selector(unread)] && ((BOOL(*)(id,SEL))objc_msgSend)(thread,@selector(unread));
}
static NSTimeInterval MessageTime(id msg) {
    id date = Call0(msg,@selector(timestamp));
    return [date isKindOfClass:[NSDate class]] ? [date timeIntervalSince1970] : 0;
}
static BOOL ProcessFetchedThreads(NSArray *threads, NSString *account, NSTimeInterval requestStart) {
    UIApplication *app = [UIApplication sharedApplication];
    if (app.applicationState != UIApplicationStateBackground || ![CurrentAccount() isEqualToString:account]) return NO;
    EnsureAccountCache();
    NSDictionary *state = EcoState(account);
    NSTimeInterval boundary = [state[@"boundary"] doubleValue];
    NSMutableOrderedSet *ids = [NSMutableOrderedSet orderedSetWithArray:EcoIDs(state)];
    NSUInteger delivered = 0;
    UIUserNotificationType types = app.currentUserNotificationSettings.types;
    id monitor = Call0((id)objc_getClass("SHDirectMonitor"), @selector(shared));
    NSInteger unread = [monitor respondsToSelector:@selector(unreadCount)] ? (NSInteger)((NSUInteger(*)(id,SEL))objc_msgSend)(monitor,@selector(unreadCount)) : app.applicationIconBadgeNumber;
    if (types & UIUserNotificationTypeBadge) app.applicationIconBadgeNumber = unread;
    if (boundary > 0 && (types & UIUserNotificationTypeAlert)) {
        for (id thread in threads) {
            if (!IsUnread(thread)) continue;
            NSArray *messages = Call0(thread,@selector(messages));
            if (![messages isKindOfClass:[NSArray class]]) continue;
            NSDictionary *names = NamesFromThread(thread);
            for (id msg in messages) {
                NSString *pk = String(Call0(msg,@selector(pk)));
                NSString *sender = String(Call0(msg,@selector(senderPk)));
                NSString *kind = String(Call0(msg,@selector(type)));
                NSTimeInterval stamp = MessageTime(msg);
                if (!pk.length || !sender.length || [sender isEqualToString:account] || stamp < boundary || stamp > requestStart + 60 || [ids containsObject:pk] || [seen containsObject:pk]) continue;
                if ([kind isEqualToString:@"action_log"] || [kind isEqualToString:@"video_call_event"]) continue;
                NSString *body = String(Call0(msg,@selector(text)));
                if (!body.length) body = @"New Direct message";
                if (body.length > 200) body = [body substringToIndex:200];
                NSString *name = String(names[sender]);
                UILocalNotification *n = [[UILocalNotification alloc] init];
                n.alertTitle = @"Gramify";
                n.alertBody = name.length ? [NSString stringWithFormat:@"%@: %@", name, body] : body;
                if (types & UIUserNotificationTypeSound) n.soundName = UILocalNotificationDefaultSoundName;
                if (types & UIUserNotificationTypeBadge) n.applicationIconBadgeNumber = unread;
                [app presentLocalNotificationNow:n];
                [ids addObject:pk];
                [seen addObject:pk];
                if (seen.count > 256) [seen removeObjectAtIndex:0];
                delivered++;
            }
        }
    }
    // Small overlap handles items that arrive while the request is in flight.
    NSTimeInterval next = MAX(boundary, requestStart - 10);
    SaveEcoState(account, next, [ids array]);
    Log([NSString stringWithFormat:@"ECO fetch completed; threads=%lu; delivered=%lu",(unsigned long)threads.count,(unsigned long)delivered]);
    return delivered > 0;
}
static void PerformFetch(id self, SEL cmd, UIApplication *app, void (^completion)(UIBackgroundFetchResult)) {
    (void)self; (void)cmd;
    if (!completion) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ PerformFetch(self,cmd,app,completion); });
        return;
    }
    if (fetchInFlight || app.applicationState != UIApplicationStateBackground || !app.currentUserNotificationSettings.types) { completion(UIBackgroundFetchResultNoData); return; }
    NSString *account = CurrentAccount();
    Class api = objc_getClass("SHInstagram");
    SEL inbox = @selector(directInboxWithCursor:completion:);
    if (!account.length || ![(id)api respondsToSelector:inbox]) { completion(UIBackgroundFetchResultFailed); return; }
    fetchInFlight = YES;
    NSUInteger generation = ++fetchGeneration;
    NSTimeInterval start = [[NSDate date] timeIntervalSince1970];
    Log(@"ECO fetch started by iOS");
    void (^finish)(UIBackgroundFetchResult) = ^(UIBackgroundFetchResult result) {
        if (!fetchInFlight || generation != fetchGeneration) return;
        fetchInFlight = NO;
        fetchTask = nil;
        completion(result);
    };
    // The 0.3.21 ARMv7 implementation invokes the completion with three objects:
    // threads, next cursor, error (error path passes nil,nil,error).
    void (^reply)(id,id,id) = ^(id threads, id cursor, id error) {
        (void)cursor;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!fetchInFlight || generation != fetchGeneration) return;
            if (error || ![threads isKindOfClass:[NSArray class]]) { Log(@"ECO fetch failed"); finish(UIBackgroundFetchResultFailed); return; }
            BOOL changed = ProcessFetchedThreads(threads,account,start);
            finish(changed ? UIBackgroundFetchResultNewData : UIBackgroundFetchResultNoData);
        });
    };
    fetchTask = ((id(*)(id,SEL,id,id))objc_msgSend)((id)api,inbox,nil,reply);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (!fetchInFlight || generation != fetchGeneration) return;
        id task = fetchTask;
        Log(@"ECO fetch timed out");
        Void0(task,@selector(cancel));
        finish(UIBackgroundFetchResultFailed);
    });
}
static void InstallFetchHook(void) {
    if (fetchHooked || ![[[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] isEqualToString:@"0.3.21"]) return;
    Class delegate = objc_getClass("SHAppDelegate");
    if (!delegate) return;
    SEL selector = @selector(application:performFetchWithCompletionHandler:);
    // The original 0.3.21 delegate does not implement this optional method.
    if (class_getInstanceMethod(delegate,selector)) return;
    fetchHooked = class_addMethod(delegate,selector,(IMP)PerformFetch,"v16@0:4@8@?12");
}
static void ConfigureEco(UIApplication *app) {
    NSArray *modes = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"UIBackgroundModes"];
    if (!fetchHooked || ![modes isKindOfClass:[NSArray class]] || ![modes containsObject:@"fetch"]) {
        Log(@"ECO unavailable: fetch hook or UIBackgroundModes=fetch missing"); return;
    }
    [app setMinimumBackgroundFetchInterval:300.0];
    Log([NSString stringWithFormat:@"ECO registered; refresh status=%ld; requested minimum=300s",(long)app.backgroundRefreshStatus]);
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
    EnsureAccountCache();
    if ([seen containsObject:itemID] || [EcoIDs(EcoState(ownID)) containsObject:itemID]) return;
    // Reject delayed historical replays. Missing timestamp is allowed for initial compatibility tests.
    double stamp = [String(item[@"timestamp"]) doubleValue];
    while (stamp > 100000000000.0) stamp /= 1000.0;
    if (stamp > 0 && [[NSDate date] timeIntervalSince1970] - stamp > 120.0) return;
    [seen addObject:itemID];
    if (seen.count > 256) [seen removeObjectAtIndex:0];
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
    RememberDelivered(itemID,ownID);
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
    wasActive = YES;
    InstallFetchHook();
    InstallHooks();
    EndTask();
    Register([UIApplication sharedApplication]);
    ConfigureEco([UIApplication sharedApplication]);
}
__attribute__((constructor)) static void Init(void) {
    @autoreleasepool {
        NSBundle *bundle = [NSBundle mainBundle];
        if (![bundle.bundleIdentifier isEqualToString:@"com.samcejko.shutter"]) return;
        taskID = UIBackgroundTaskInvalid;
        seen = [[NSMutableOrderedSet alloc] init];
        senderNames = [[NSMutableDictionary alloc] init];
        if ([[bundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] isEqualToString:@"0.3.21"]) InstallFetchHook();
        Log([NSString stringWithFormat:@"0.0.4 ECO loaded; bundle=%@ version=%@", bundle.bundleIdentifier, [bundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"]]);
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note){
            (void)note;
            Activate();
        }];
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note){
            (void)note;
            if (wasActive) { wasActive = NO; StartEcoWindow(); }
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
