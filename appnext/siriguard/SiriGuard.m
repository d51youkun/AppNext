//
//  SiriGuard.m
//  LiveContainer (AppNext addition, copied into TweakLoader/ by
//  transform.py; the TweakLoader target is a file-system
//  synchronized group, so the new file is picked up as-is)
//
//  Guest Siri Intents guard (2026-12-12, LINE RUIN入り crash).
//
//  Guests run under the AppNext host signature. The host is
//  signed with a free Apple ID / imported certificate, and
//  com.apple.developer.siri cannot be added there:
//  SiriKit is not available with free provisioning, AltSign's
//  free-developer entitlement allowlist excludes it, and an
//  entitlement that is not in the provisioning profile makes
//  installd reject the app. So any guest that touches
//  INVocabulary dies with
//    "requires the entitlement com.apple.developer.siri"
//  (Intents _INStringFromVocabularyStringType ->
//  objc_exception_throw), e.g. LINE at launch.
//
//  This guard makes the SiriKit entry points fail soft inside
//  guests when (and only when) the host process really lacks
//  the entitlement: vocabulary registration becomes a no-op,
//  authorization requests report "denied" without throwing,
//  and intent donation swallows the exception. If a future
//  host signature does carry the entitlement, nothing is
//  hooked and Siri works as the guest expects.
//
//  Marker for verify.py: AppNextSiriGuard
//

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#import "../LiveContainer/utils.h"

// INAuthorizationStatus values (Intents framework).
enum {
    AppNextINAuthorizationStatusNotDetermined = 0,
    AppNextINAuthorizationStatusRestricted = 1,
    AppNextINAuthorizationStatusDenied = 2,
    AppNextINAuthorizationStatusAuthorized = 3,
};

static BOOL AppNextHostHasSiriEntitlement(void) {
    // Resolve SecTask dynamically so TweakLoader does not gain
    // a hard Security.framework link dependency.
    void *security = dlopen("/System/Library/Frameworks/Security.framework/Security",
                            RTLD_LAZY);
    if (!security) return NO;
    typedef void *(*SecTaskCreateFromSelfFn)(void *);
    typedef void *(*SecTaskCopyValueFn)(void *, void *, void **);
    SecTaskCreateFromSelfFn createFromSelf =
        (SecTaskCreateFromSelfFn)dlsym(security, "SecTaskCreateFromSelf");
    SecTaskCopyValueFn copyValue =
        (SecTaskCopyValueFn)dlsym(security, "SecTaskCopyValueForEntitlement");
    if (!createFromSelf || !copyValue) return NO;
    void *task = createFromSelf(NULL);
    if (!task) return NO;
    void *value = copyValue(task,
                            (__bridge void *)@"com.apple.developer.siri",
                            NULL);
    BOOL has = value != NULL &&
        [(__bridge id)value isEqual:@YES];
    if (value) CFRelease(value);
    CFRelease(task);
    return has;
}

// --- INVocabulary -------------------------------------------------
// Registration is the crash site; make it a silent no-op.

static id hook_sharedVocabulary(id self, SEL _cmd) {
    // Return a real instance if possible so callers chaining
    // messages do not trip over nil-specific assumptions, but
    // never let construction throw.
    static id shared = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        @try {
            shared = [[NSClassFromString(@"INVocabulary") alloc] init];
        } @catch (NSException *e) {
            shared = nil;
        }
    });
    return shared;
}

static void hook_noop2(id self, SEL _cmd, id a, NSInteger b) {
    // setVocabularyStrings:ofType: / setVocabulary:ofType:
}

static void hook_noop0(id self, SEL _cmd) {
    // removeAllVocabularyStrings
}

// --- INPreferences ------------------------------------------------

static NSInteger hook_siriAuthorizationStatus(id self, SEL _cmd) {
    return AppNextINAuthorizationStatusDenied;
}

static void hook_requestSiriAuthorization(id self, SEL _cmd,
                                          void (^completion)(NSInteger)) {
    if (completion) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(AppNextINAuthorizationStatusDenied);
        });
    }
}

// --- INInteraction / INIntent donation ----------------------------
// Wrap the original in @try/@catch and report success-ish
// completion instead of letting the entitlement exception
// escape into guest code.

static void (*orig_donateInteraction)(id, SEL, void (^)(NSError *_Nullable));
static void hook_donateInteraction(id self, SEL _cmd,
                                   void (^completion)(NSError *_Nullable)) {
    @try {
        orig_donateInteraction(self, _cmd, completion);
    } @catch (NSException *e) {
        if (completion) completion(nil);
    }
}

static void (*orig_donateIntent)(id, SEL, id, void (^)(NSError *_Nullable));
static void hook_donateIntent(id self, SEL _cmd, id response,
                              void (^completion)(NSError *_Nullable)) {
    @try {
        orig_donateIntent(self, _cmd, response, completion);
    } @catch (NSException *e) {
        if (completion) completion(nil);
    }
}

static BOOL AppNextReplace(Class cls, SEL sel, IMP imp, IMP *origOut) {
    if (!cls) return NO;
    Method method = class_getInstanceMethod(cls, sel);
    if (!method) method = class_getClassMethod(cls, sel);
    if (!method) return NO;
    if (origOut) *origOut = method_getImplementation(method);
    method_setImplementation(method, imp);
    return YES;
}

__attribute__((constructor))
static void AppNextSiriGuardInit(void) {
    if (!NSUserDefaults.lcGuestAppId) return;
    if (NSUserDefaults.isSideStore) return;
    if (AppNextHostHasSiriEntitlement()) return;

    Class vocabulary = NSClassFromString(@"INVocabulary");
    if (vocabulary) {
        AppNextReplace(object_getClass(vocabulary),
                       @selector(sharedVocabulary),
                       (IMP)hook_sharedVocabulary, NULL);
        AppNextReplace(vocabulary,
                       @selector(setVocabularyStrings:ofType:),
                       (IMP)hook_noop2, NULL);
        // iOS 17+ spelling, harmless if absent.
        AppNextReplace(vocabulary,
                       NSSelectorFromString(@"setVocabulary:ofType:"),
                       (IMP)hook_noop2, NULL);
        AppNextReplace(vocabulary,
                       @selector(removeAllVocabularyStrings),
                       (IMP)hook_noop0, NULL);
    }

    Class preferences = NSClassFromString(@"INPreferences");
    if (preferences) {
        AppNextReplace(object_getClass(preferences),
                       @selector(siriAuthorizationStatus),
                       (IMP)hook_siriAuthorizationStatus, NULL);
        AppNextReplace(object_getClass(preferences),
                       @selector(requestSiriAuthorization:),
                       (IMP)hook_requestSiriAuthorization, NULL);
    }

    Class interaction = NSClassFromString(@"INInteraction");
    if (interaction) {
        AppNextReplace(interaction,
                       @selector(donateInteractionWithCompletion:),
                       (IMP)hook_donateInteraction,
                       (IMP *)&orig_donateInteraction);
    }
    Class intent = NSClassFromString(@"INIntent");
    if (intent) {
        AppNextReplace(intent,
                       NSSelectorFromString(
                           @"donateWithResponse:completion:"),
                       (IMP)hook_donateIntent,
                       (IMP *)&orig_donateIntent);
    }

    NSLog(@"[AppNextSiriGuard] host lacks com.apple.developer.siri; "
          @"guest SiriKit entry points guarded");
}

// --- StikDebug icon-fetch crash guard ---------------------------
// 2026-12-13 device crash (AppNext2 built-in StikDebug):
//   -[NSTaggedPointerString objectForKey:]: unrecognized selector
//   AppStoreIconFetcher.getIcon -> AppIconRepository
//   .fetchFromSource(bundleID:)
// The bundled StikDebug binary treats a source value that is a
// plain string as a dictionary during icon lookup. Icon fetch
// failure must never crash the guest, so dictionary-style lookup
// on non-dictionary Foundation values returns nil instead.
// Marker for verify.py: AppNextIconGuard

static id hook_objectForKeyNil(id self, SEL _cmd, id key) {
    return nil;
}

__attribute__((constructor))
static void AppNextIconGuardInit(void) {
    if (!NSUserDefaults.lcGuestAppId) return;
    Class classes[] = {
        [NSString class], [NSNumber class], [NSArray class],
        [NSData class], [NSDate class],
    };
    for (NSUInteger i = 0; i < sizeof(classes) / sizeof(classes[0]); i++) {
        Class cls = classes[i];
        if (![cls instancesRespondToSelector:@selector(objectForKey:)]) {
            class_addMethod(cls, @selector(objectForKey:),
                            (IMP)hook_objectForKeyNil, "@@:@");
        }
        if (![cls instancesRespondToSelector:
                  @selector(objectForKeyedSubscript:)]) {
            class_addMethod(cls, @selector(objectForKeyedSubscript:),
                            (IMP)hook_objectForKeyNil, "@@:@");
        }
    }
    NSLog(@"[AppNextIconGuard] non-dictionary objectForKey: guarded");
}
