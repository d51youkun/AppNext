//
//  Notification.m
//  AppNext replacement for TweakLoader/Notification.m
//  (copied over by transform.py step_notification).
//
//  Guest local-notification forwarding. APNs pushes only ever
//  reach the real installed bundle ID, so a guest can never
//  receive its own pushes inside the container. What can be
//  forwarded is the guest's local notifications: point the
//  notification center at the host bundle and rewrite each
//  request so it is delivered as an AppNext notification
//  keeping the guest app name, title and body.
//
//  1.5.1 hardening (user report: test notification arrives but
//  guest notifications do not):
//  - Hooks are installed unconditionally and the toggle is
//    re-read on every request, so a constructor-time miss
//    (guest id not set yet, toggle file unreadable, load path
//    differences between classic / multitask / AppNext2) can
//    no longer silently disable forwarding for the process.
//  - The center bundle identifier is re-asserted on every
//    authorization request and every add, not only once in
//    the constructor.
//  - requestAuthorization is hooked so a guest asking for
//    permission actually asks for the host bundle.
//  - The guest's UNUserNotificationCenterDelegate is wrapped
//    so foreground presentation always shows banner/sound/
//    list instead of being suppressed by the guest returning
//    no presentation options.
//  - Content that makes the system drop the whole request
//    is normalized: attachments pointing into the guest
//    container (unreadable by the notification daemon) are
//    stripped, critical/time-sensitive interruption levels
//    (entitlement-gated) are lowered to active.
//  - Legacy UILocalNotification scheduling is converted.
//  - Every forward attempt and its error is appended to
//    LiveContainer/AppNextNotificationLog.txt in the app
//    group, shown in Settings > 通知, so a missing
//    notification can be diagnosed on device.
//

#import <objc/runtime.h>
#import <UIKit/UIKit.h>
#import "UserNotifications/UserNotifications.h"
#import "../LiveContainer/utils.h"

@interface UNUserNotificationCenter (private)
@property (nonatomic, copy) NSString *bundleIdentifier;
@end

static NSString *AppNextNotificationLogPath(void) {
    NSString *appGroupPath = [NSUserDefaults lcAppGroupPath];
    if (!appGroupPath) return nil;
    return [[appGroupPath stringByAppendingPathComponent:@"LiveContainer"]
        stringByAppendingPathComponent:@"AppNextNotificationLog.txt"];
}

static void AppNextNotificationLog(NSString *line) {
    @try {
        NSString *path = AppNextNotificationLogPath();
        if (!path) return;
        NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
        fmt.dateFormat = @"MM/dd HH:mm:ss";
        NSString *entry = [NSString stringWithFormat:@"%@ %@\n",
            [fmt stringFromDate:[NSDate date]], line];
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (!fh) {
            [entry writeToFile:path atomically:YES
                      encoding:NSUTF8StringEncoding error:nil];
            return;
        }
        unsigned long long size = [fh seekToEndOfFile];
        if (size > 64 * 1024) {
            [fh truncateFileAtOffset:0];
            [fh seekToFileOffset:0];
        }
        [fh writeData:[entry dataUsingEncoding:NSUTF8StringEncoding]];
        [fh closeFile];
    } @catch (NSException *e) {
    }
}

static BOOL AppNextNotificationForwardEnabled(void) {
    NSString *appGroupPath = [NSUserDefaults lcAppGroupPath];
    if (!appGroupPath) return YES;
    NSString *path = [[appGroupPath stringByAppendingPathComponent:@"LiveContainer"]
        stringByAppendingPathComponent:@"AppNextNotificationForward.txt"];
    NSString *value = [NSString stringWithContentsOfFile:path
                                                encoding:NSUTF8StringEncoding
                                                   error:nil];
    if (!value) return YES;
    return ![value hasPrefix:@"0"];
}

static BOOL AppNextIsGuest(void) {
    return NSUserDefaults.lcGuestAppId.length > 0;
}

static NSString *AppNextGuestAppName(void) {
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    NSString *name = info[@"CFBundleDisplayName"] ?: info[@"CFBundleName"];
    return name.length ? name : NSUserDefaults.lcGuestAppId;
}

static void AppNextAssertCenterBundleId(UNUserNotificationCenter *center) {
    @try {
        NSString *hostId = [NSUserDefaults.lcMainBundle bundleIdentifier];
        if (hostId.length &&
            ![center.bundleIdentifier isEqualToString:hostId]) {
            center.bundleIdentifier = hostId;
        }
    } @catch (NSException *e) {
    }
}

// MARK: - Delegate proxy (foreground presentation)

@interface AppNextNotificationDelegateProxy : NSObject <UNUserNotificationCenterDelegate>
@property (nonatomic, weak) id<UNUserNotificationCenterDelegate> target;
@end

@implementation AppNextNotificationDelegateProxy
- (BOOL)respondsToSelector:(SEL)sel {
    if (sel == @selector(userNotificationCenter:willPresentNotification:withCompletionHandler:)) {
        return YES;
    }
    return [self.target respondsToSelector:sel] || [super respondsToSelector:sel];
}
- (id)forwardingTargetForSelector:(SEL)sel {
    if ([self.target respondsToSelector:sel]) return self.target;
    return [super forwardingTargetForSelector:sel];
}
- (void)userNotificationCenter:(UNUserNotificationCenter *)center
       willPresentNotification:(UNNotification *)notification
         withCompletionHandler:(void (^)(UNNotificationPresentationOptions))completionHandler {
    AppNextNotificationLog([NSString stringWithFormat:
        @"前面表示: %@ / %@",
        notification.request.content.title ?: @"",
        notification.request.content.body ?: @""]);
    completionHandler(UNNotificationPresentationOptionBanner |
                      UNNotificationPresentationOptionSound |
                      UNNotificationPresentationOptionBadge |
                      UNNotificationPresentationOptionList);
}
@end

static AppNextNotificationDelegateProxy *AppNextDelegateProxy = nil;

// MARK: - Hooks

static void (*orig_addNotificationRequest)(id, SEL, UNNotificationRequest *,
                                           void (^)(NSError *_Nullable));
static void (*orig_requestAuthorization)(id, SEL, UNAuthorizationOptions,
                                         void (^)(BOOL, NSError *_Nullable));
static void (*orig_setDelegate)(id, SEL, id<UNUserNotificationCenterDelegate>);
static void (*orig_scheduleLocalNotification)(id, SEL, UILocalNotification *);
static void (*orig_presentLocalNotificationNow)(id, SEL, UILocalNotification *);

static UNNotificationRequest *AppNextForwardedRequest(UNNotificationRequest *request) {
    UNMutableNotificationContent *content = [request.content mutableCopy];
    NSString *appName = AppNextGuestAppName();
    if (appName.length && ![content.title hasPrefix:appName]) {
        content.title = content.title.length
            ? [NSString stringWithFormat:@"%@：%@", appName, content.title]
            : appName;
    }
    if (!content.body.length && !content.title.length) {
        content.title = appName ?: @"AppNext";
    }
    NSMutableDictionary *userInfo =
        [content.userInfo mutableCopy] ?: [NSMutableDictionary dictionary];
    if (NSUserDefaults.lcGuestAppId) {
        userInfo[@"appnextGuestBundleId"] = NSUserDefaults.lcGuestAppId;
    }
    content.userInfo = userInfo;
    if (!content.sound) {
        content.sound = UNNotificationSound.defaultSound;
    }
    if (content.attachments.count) {
        content.attachments = @[];
    }
    if (@available(iOS 15.0, *)) {
        if (content.interruptionLevel == UNNotificationInterruptionLevelCritical ||
            content.interruptionLevel == UNNotificationInterruptionLevelTimeSensitive) {
            content.interruptionLevel = UNNotificationInterruptionLevelActive;
        }
    }
    return [UNNotificationRequest requestWithIdentifier:request.identifier
                                                content:content
                                                trigger:request.trigger];
}

static void hook_addNotificationRequest(id self, SEL cmd,
                                        UNNotificationRequest *request,
                                        void (^completion)(NSError *_Nullable)) {
    if (!AppNextIsGuest() || !AppNextNotificationForwardEnabled()) {
        orig_addNotificationRequest(self, cmd, request, completion);
        return;
    }
    AppNextAssertCenterBundleId(self);
    UNNotificationRequest *forwarded = request;
    @try {
        forwarded = AppNextForwardedRequest(request);
    } @catch (NSException *e) {
        forwarded = request;
    }
    NSString *title = forwarded.content.title ?: @"";
    NSString *body = forwarded.content.body ?: @"";
    orig_addNotificationRequest(self, cmd, forwarded, ^(NSError *error) {
        AppNextNotificationLog([NSString stringWithFormat:
            @"転送%@: %@ / %@%@",
            error ? @"失敗" : @"登録",
            title, body,
            error ? [NSString stringWithFormat:@"（%@）",
                        error.localizedDescription ?: @""] : @""]);
        if (completion) completion(error);
    });
}

static void hook_requestAuthorization(id self, SEL cmd,
                                      UNAuthorizationOptions options,
                                      void (^completion)(BOOL, NSError *_Nullable)) {
    if (AppNextIsGuest() && AppNextNotificationForwardEnabled()) {
        AppNextAssertCenterBundleId(self);
        options |= UNAuthorizationOptionAlert |
                   UNAuthorizationOptionBadge |
                   UNAuthorizationOptionSound;
    }
    orig_requestAuthorization(self, cmd, options, ^(BOOL granted, NSError *error) {
        AppNextNotificationLog([NSString stringWithFormat:
            @"許可リクエスト: %@%@",
            granted ? @"許可" : @"未許可",
            error ? [NSString stringWithFormat:@"（%@）",
                        error.localizedDescription ?: @""] : @""]);
        if (completion) completion(granted, error);
    });
}

static void hook_setDelegate(id self, SEL cmd,
                             id<UNUserNotificationCenterDelegate> delegate) {
    if (!AppNextIsGuest() || !delegate ||
        [delegate isKindOfClass:AppNextNotificationDelegateProxy.class]) {
        orig_setDelegate(self, cmd, delegate);
        return;
    }
    if (!AppNextDelegateProxy) {
        AppNextDelegateProxy = [[AppNextNotificationDelegateProxy alloc] init];
    }
    AppNextDelegateProxy.target = delegate;
    orig_setDelegate(self, cmd, AppNextDelegateProxy);
}

static void AppNextForwardLegacy(UILocalNotification *notification, BOOL immediate) {
    @try {
        UNMutableNotificationContent *content =
            [[UNMutableNotificationContent alloc] init];
        NSString *appName = AppNextGuestAppName();
        NSString *alertBody = notification.alertBody ?: @"";
        content.title = appName ?: @"AppNext";
        content.body = alertBody;
        content.sound = UNNotificationSound.defaultSound;
        content.badge = @(notification.applicationIconBadgeNumber);
        if (NSUserDefaults.lcGuestAppId) {
            content.userInfo = @{@"appnextGuestBundleId":
                                     NSUserDefaults.lcGuestAppId};
        }
        UNNotificationTrigger *trigger = nil;
        if (!immediate && notification.fireDate &&
            notification.fireDate.timeIntervalSinceNow > 1) {
            trigger = [UNTimeIntervalNotificationTrigger
                triggerWithTimeInterval:notification.fireDate.timeIntervalSinceNow
                                repeats:NO];
        }
        NSString *identifier = [NSString stringWithFormat:
            @"appnext-legacy-%@", NSUUID.UUID.UUIDString];
        UNNotificationRequest *request =
            [UNNotificationRequest requestWithIdentifier:identifier
                                                 content:content
                                                 trigger:trigger];
        UNUserNotificationCenter *center =
            UNUserNotificationCenter.currentNotificationCenter;
        AppNextAssertCenterBundleId(center);
        orig_addNotificationRequest(center,
            @selector(addNotificationRequest:withCompletionHandler:),
            request, ^(NSError *error) {
                AppNextNotificationLog([NSString stringWithFormat:
                    @"旧形式転送%@: %@%@",
                    error ? @"失敗" : @"登録", alertBody,
                    error ? [NSString stringWithFormat:@"（%@）",
                                error.localizedDescription ?: @""] : @""]);
            });
    } @catch (NSException *e) {
    }
}

static void hook_scheduleLocalNotification(id self, SEL cmd,
                                           UILocalNotification *notification) {
    if (AppNextIsGuest() && AppNextNotificationForwardEnabled()) {
        AppNextForwardLegacy(notification, NO);
        return;
    }
    orig_scheduleLocalNotification(self, cmd, notification);
}

static void hook_presentLocalNotificationNow(id self, SEL cmd,
                                             UILocalNotification *notification) {
    if (AppNextIsGuest() && AppNextNotificationForwardEnabled()) {
        AppNextForwardLegacy(notification, YES);
        return;
    }
    orig_presentLocalNotificationNow(self, cmd, notification);
}

static void AppNextInstallHook(Class cls, SEL sel, IMP hook, void **orig) {
    Method method = class_getInstanceMethod(cls, sel);
    if (!method) return;
    *orig = (void *)method_getImplementation(method);
    method_setImplementation(method, hook);
}

__attribute__((constructor))
static void UNHooksInit(void) {
    // 1.5.9 minimal footprint: a guest carrying its own
    // injection (frida-gadget / h5frida / H5GG, detected by
    // the host and recorded in LCAppInfo) gets no
    // non-essential guest hooks at all. Notification
    // forwarding is non-essential for such guests.
    if ([NSUserDefaults.guestAppInfo[@"AppNextExistingInjection"]
            boolValue]) {
        return;
    }
    // Install unconditionally; each hook checks guest state
    // and the toggle at call time. The old constructor-time
    // early return could disable forwarding for the whole
    // process depending on load order.
    AppNextInstallHook(UNUserNotificationCenter.class,
        @selector(addNotificationRequest:withCompletionHandler:),
        (IMP)hook_addNotificationRequest,
        (void **)&orig_addNotificationRequest);
    AppNextInstallHook(UNUserNotificationCenter.class,
        @selector(requestAuthorizationWithOptions:completionHandler:),
        (IMP)hook_requestAuthorization,
        (void **)&orig_requestAuthorization);
    AppNextInstallHook(UNUserNotificationCenter.class,
        @selector(setDelegate:),
        (IMP)hook_setDelegate,
        (void **)&orig_setDelegate);
    AppNextInstallHook(UIApplication.class,
        @selector(scheduleLocalNotification:),
        (IMP)hook_scheduleLocalNotification,
        (void **)&orig_scheduleLocalNotification);
    AppNextInstallHook(UIApplication.class,
        @selector(presentLocalNotificationNow:),
        (IMP)hook_presentLocalNotificationNow,
        (void **)&orig_presentLocalNotificationNow);

    if (AppNextIsGuest() &&
        (AppNextNotificationForwardEnabled() ||
         [NSUserDefaults.guestAppInfo[@"fixLocalNotification"] boolValue] ||
         NSUserDefaults.isSideStore)) {
        AppNextAssertCenterBundleId(
            UNUserNotificationCenter.currentNotificationCenter);
    }
    if (AppNextIsGuest()) {
        AppNextNotificationLog([NSString stringWithFormat:
            @"転送フック設置: %@（転送%@）",
            NSUserDefaults.lcGuestAppId,
            AppNextNotificationForwardEnabled() ? @"ON" : @"OFF"]);
    }
}
