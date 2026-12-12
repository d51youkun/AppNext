//
//  Notification.m
//  LiveContainer (AppNext replacement, copied over
//  TweakLoader/Notification.m by transform.py)
//
//  AppNext notification forwarding (2026-12-12 user direction:
//  「AppNextに来た通知を即iPadに転送」). APNs pushes only ever
//  reach the real installed bundle ID, so a guest can never receive
//  its own pushes inside the container. What can be forwarded is
//  the guest's local notifications: point the notification center
//  at the host bundle (the upstream fixLocalNotification trick,
//  now on by default) and rewrite each request so it is delivered
//  immediately as an AppNext notification keeping the guest app
//  name, title and body. The host-side toggle lives in the
//  AppNext store screen and is stored as a file in the app group
//  (LiveContainer/AppNextNotificationForward.txt, "1"/"0";
//  absent = ON).
//

#import <objc/runtime.h>
#import "UserNotifications/UserNotifications.h"
#import "../LiveContainer/utils.h"

@interface UNUserNotificationCenter (private)
@property (nonatomic, copy) NSString *bundleIdentifier;
@end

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

static NSString *AppNextGuestAppName(void) {
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    NSString *name = info[@"CFBundleDisplayName"] ?: info[@"CFBundleName"];
    return name.length ? name : NSUserDefaults.lcGuestAppId;
}

static void (*orig_addNotificationRequest)(id, SEL, UNNotificationRequest *,
                                           void (^)(NSError *_Nullable));

static void hook_addNotificationRequest(id self, SEL cmd,
                                        UNNotificationRequest *request,
                                        void (^completion)(NSError *_Nullable)) {
    @try {
        UNMutableNotificationContent *content =
            [request.content mutableCopy];
        NSString *appName = AppNextGuestAppName();
        if (appName.length &&
            ![content.title hasPrefix:appName]) {
            content.title = content.title.length
                ? [NSString stringWithFormat:@"%@：%@", appName, content.title]
                : appName;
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
        // Delivered as an AppNext notification at the moment it
        // fires: the original trigger is kept (a nil trigger fires
        // immediately), so scheduled notifications still arrive at
        // their scheduled time instead of spamming at schedule time.
        // The original identifier is kept so guest-side
        // pending-notification removal still matches.
        UNNotificationRequest *forwarded =
            [UNNotificationRequest requestWithIdentifier:request.identifier
                                                 content:content
                                                 trigger:request.trigger];
        orig_addNotificationRequest(self, cmd, forwarded, completion);
        return;
    } @catch (NSException *e) {
        // Fall through to the untouched request on any failure.
    }
    orig_addNotificationRequest(self, cmd, request, completion);
}

__attribute__((constructor))
static void UNHooksInit(void) {
    if (!NSUserDefaults.lcGuestAppId) return;
    BOOL forward = AppNextNotificationForwardEnabled();
    if (forward ||
        [NSUserDefaults.guestAppInfo[@"fixLocalNotification"] boolValue] ||
        NSUserDefaults.isSideStore) {
        [UNUserNotificationCenter.currentNotificationCenter
            setBundleIdentifier:[NSUserDefaults.lcMainBundle bundleIdentifier]];
    }
    if (!forward) return;
    Method method = class_getInstanceMethod(
        UNUserNotificationCenter.class,
        @selector(addNotificationRequest:withCompletionHandler:));
    if (!method) return;
    orig_addNotificationRequest =
        (void *)method_getImplementation(method);
    method_setImplementation(method,
                             (IMP)hook_addNotificationRequest);
}
