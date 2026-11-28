#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dispatch/dispatch.h>

// v0.0.1: deliberately uses only a bounded UIKit background task.
// Does not modify Gramify files, SpringBoard, credentials or notification servers.
static UIBackgroundTaskIdentifier taskID;
static void (*originalBackground)(id, SEL);
static BOOL (*originalAppActive)(id, SEL);
static void (*originalItem)(id, SEL, NSNotification *);
static BOOL (*originalLaunch)(id, SEL, UIApplication *, NSDictionary *);
static NSMutableOrderedSet *seen;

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
        NSLog(@"[GramifyNotifications] background time expired");
    }];
    if (taskID == UIBackgroundTaskInvalid) { originalBackground(self, cmd); return; }
    NSLog(@"[GramifyNotifications] background task started");
    Void0(self, @selector(connectIfPossible));
}
static void Register(UIApplication *app) {
    if (!app || ![app respondsToSelector:@selector(registerUserNotificationSettings:)]) return;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if ([defaults boolForKey:@"GN001DidRequestNotifications"]) return;
    [defaults setBool:YES forKey:@"GN001DidRequestNotifications"];
    [app registerUserNotificationSettings:[UIUserNotificationSettings settingsForTypes:(UIUserNotificationTypeAlert|UIUserNotificationTypeSound|UIUserNotificationTypeBadge) categories:nil]];
    NSLog(@"[GramifyNotifications] requested permission");
}
static BOOL Launch(id self, SEL cmd, UIApplication *app, NSDictionary *options) {
    BOOL result = originalLaunch(self, cmd, app, options);
    if (result) dispatch_async(dispatch_get_main_queue(), ^{ Register(app); });
    return result;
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
    NSString *name = String(Dict(item[@"user"])[@"username"]) ?: String(item[@"username"]);
    UILocalNotification *n = [[UILocalNotification alloc] init];
    n.alertTitle = name.length ? name : @"Gramify";
    n.alertBody = body;
    if (types & UIUserNotificationTypeSound) n.soundName = UILocalNotificationDefaultSoundName;
    if (types & UIUserNotificationTypeBadge) n.applicationIconBadgeNumber = (NSInteger)unread;
    [app presentLocalNotificationNow:n];
    NSLog(@"[GramifyNotifications] local notification delivered");
}
static void Item(id self, SEL cmd, NSNotification *note) {
    originalItem(self, cmd, note);
    NSDictionary *info = [Dict(note.userInfo) copy];
    NSUInteger count = ((NSUInteger(*)(id, SEL))objc_msgSend)(self, @selector(unreadCount));
    dispatch_async(dispatch_get_main_queue(), ^{ Deliver(info, count); });
}
__attribute__((constructor)) static void Init(void) {
    @autoreleasepool {
        NSBundle *bundle = [NSBundle mainBundle];
        if (![bundle.bundleIdentifier isEqualToString:@"com.samcejko.shutter"] || ![[bundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] isEqualToString:@"0.3.21"]) return;
        Class rt = objc_getClass("SHRealtime"), mon = objc_getClass("SHDirectMonitor"), delegate = objc_getClass("SHAppDelegate");
        if (!rt || !mon || !delegate || !class_getInstanceMethod(rt,@selector(appEnteredBackground)) || !class_getInstanceMethod(rt,@selector(appActive)) || !class_getInstanceMethod(mon,@selector(realtimeItem:)) || !class_getInstanceMethod(mon,@selector(unreadCount)) || !class_getInstanceMethod(delegate,@selector(application:didFinishLaunchingWithOptions:))) {
            NSLog(@"[GramifyNotifications] incompatible runtime; no hooks installed"); return;
        }
        taskID = UIBackgroundTaskInvalid;
        seen = [[NSMutableOrderedSet alloc] init];
        Hook(rt,@selector(appActive),(IMP)AppActive,(IMP *)&originalAppActive);
        Hook(rt,@selector(appEnteredBackground),(IMP)EnterBackground,(IMP *)&originalBackground);
        Hook(mon,@selector(realtimeItem:),(IMP)Item,(IMP *)&originalItem);
        Hook(delegate,@selector(application:didFinishLaunchingWithOptions:),(IMP)Launch,(IMP *)&originalLaunch);
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note){
            (void)note;
            EndTask();
            Register([UIApplication sharedApplication]);
        }];
        [[NSNotificationCenter defaultCenter] addObserverForName:@"SHDirectUnreadDidChangeNotification" object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note){
            (void)note;
            UIApplication *app = [UIApplication sharedApplication];
            id monitor = Call0((id)objc_getClass("SHDirectMonitor"), @selector(shared));
            if (monitor && (app.currentUserNotificationSettings.types & UIUserNotificationTypeBadge)) {
                app.applicationIconBadgeNumber = (NSInteger)((NSUInteger(*)(id, SEL))objc_msgSend)(monitor, @selector(unreadCount));
            }
        }];
        NSLog(@"[GramifyNotifications] installed hooks");
    }
}
