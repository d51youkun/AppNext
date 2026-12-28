// AppNext 1.6.3: GrandSlam client-identity headers.
//
// Since 2026-12-25 Apple's GrandSlam endpoint
// (gsa.apple.com/grandslam/GsService2) rejects the SRP init
// request with -20970 ("Your account information was entered
// incorrectly") before the password is even checked, unless
// the request names the client app. Verified upstream
// (SideStore/SideSign#15, isideload 476ca113 + d5c6e65d,
// SideInstaller 2.7.1): sending X-Apple-Client-App-Name and
// X-Apple-I-Client-Bundle-Id (plus capp in the cpd payload)
// passes the gate and sign-in completes, 2FA included.
//
// The builtin store is a prebuilt guest, so inject the
// identity at the NSURLSession layer inside the store
// process. Only gsa.apple.com requests are touched; every
// other request passes through unchanged. The certificate
// and stored login are never touched here.

static NSURLRequest *SSGrandSlamIdentityRequest(NSURLRequest *request) {
    NSString *host = request.URL.host.lowercaseString;
    if (![host isEqualToString:@"gsa.apple.com"]) return request;
    NSMutableURLRequest *mutable = [request mutableCopy];
    if (![mutable valueForHTTPHeaderField:@"X-Apple-Client-App-Name"]) {
        [mutable setValue:@"SideStore"
            forHTTPHeaderField:@"X-Apple-Client-App-Name"];
    }
    if (![mutable valueForHTTPHeaderField:@"X-Apple-I-Client-Bundle-Id"]) {
        [mutable setValue:@"com.SideStore.SideStore"
            forHTTPHeaderField:@"X-Apple-I-Client-Bundle-Id"];
    }
    // A "<macOS;" client-info label is refused at Apple's edge
    // (503); the accepted spelling is "<Mac OS X;".
    NSString *clientInfo =
        [mutable valueForHTTPHeaderField:@"X-MMe-Client-Info"];
    if ([clientInfo containsString:@"<macOS;"]) {
        [mutable setValue:[clientInfo
            stringByReplacingOccurrencesOfString:@"<macOS;"
            withString:@"<Mac OS X;"]
            forHTTPHeaderField:@"X-MMe-Client-Info"];
    }
    // capp inside the cpd payload names the app as well.
    NSData *body = mutable.HTTPBody;
    if (body.length) {
        NSPropertyListFormat format = 0;
        id plist = [NSPropertyListSerialization
            propertyListWithData:body
            options:NSPropertyListMutableContainersAndLeaves
            format:&format error:nil];
        if ([plist isKindOfClass:NSMutableDictionary.class]) {
            NSMutableDictionary *req = plist[@"Request"];
            if ([req isKindOfClass:NSMutableDictionary.class]) {
                NSMutableDictionary *cpd = req[@"cpd"];
                if ([cpd isKindOfClass:NSMutableDictionary.class] &&
                    !cpd[@"capp"]) {
                    cpd[@"capp"] = @"SideStore";
                    NSData *rewritten = [NSPropertyListSerialization
                        dataWithPropertyList:plist format:format
                        options:0 error:nil];
                    if (rewritten.length) {
                        mutable.HTTPBody = rewritten;
                        [mutable setValue:
                            [NSString stringWithFormat:@"%lu",
                                (unsigned long)rewritten.length]
                            forHTTPHeaderField:@"Content-Length"];
                    }
                }
            }
        }
    }
    return mutable;
}

@interface NSURLSession (AppNextGrandSlam)
@end

@implementation NSURLSession (AppNextGrandSlam)

- (NSURLSessionDataTask *)hook_dataTaskWithRequest:(NSURLRequest *)request
    completionHandler:(void (^)(NSData *, NSURLResponse *,
                                NSError *))completionHandler {
    return [self hook_dataTaskWithRequest:
        SSGrandSlamIdentityRequest(request)
        completionHandler:completionHandler];
}

- (NSURLSessionDataTask *)hook_dataTaskWithRequest:(NSURLRequest *)request {
    return [self hook_dataTaskWithRequest:
        SSGrandSlamIdentityRequest(request)];
}

- (NSURLSessionUploadTask *)hook_uploadTaskWithRequest:(NSURLRequest *)request
    fromData:(NSData *)bodyData
    completionHandler:(void (^)(NSData *, NSURLResponse *,
                                NSError *))completionHandler {
    return [self hook_uploadTaskWithRequest:
        SSGrandSlamIdentityRequest(request)
        fromData:bodyData completionHandler:completionHandler];
}

- (NSURLSessionUploadTask *)hook_uploadTaskWithRequest:(NSURLRequest *)request
    fromData:(NSData *)bodyData {
    return [self hook_uploadTaskWithRequest:
        SSGrandSlamIdentityRequest(request) fromData:bodyData];
}

@end

// One-time repair after a -20970 / -29004 sign-in failure:
// re-apply the known-good anisette settings and drop the
// stuck ADI blob so the next single retry provisions fresh.
// Guarded to once a day so a genuinely wrong password does
// not reset the session on every attempt. The signing
// certificate slots are not touched.
void SSGrandSlamFailureResetOnce(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSTimeInterval last = [defaults doubleForKey:
        @"AppNextGrandSlamResetAt"];
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    if (now - last < 24 * 60 * 60) return;
    [defaults setDouble:now forKey:@"AppNextGrandSlamResetAt"];
    [defaults setBool:NO forKey:@"useOnDeviceAnisette"];
    [defaults setBool:YES forKey:@"disableAnisetteRotation"];
    [defaults setObject:@"https://new.ani.sidestore.io"
                 forKey:@"menuAnisetteURL"];
    [defaults setObject:@"<MacBookPro13,3> <Mac OS X;10.12.6;16G29> "
                         "<com.apple.AuthKit/1 (com.apple.akd/1.0)>"
                 forKey:@"customAnisetteClientInfo"];
    [defaults setObject:@"akd/1.0 CFNetwork/811.5.4 Darwin/16.7.0"
                 forKey:@"customAnisetteUserAgent"];
    SSKeychainWrite(@"adiPb", nil);
    [defaults synchronize];
    NSLog(@"[AppNext] GrandSlam failure repair: anisette settings "
          @"re-seeded, adi.pb reset (once a day at most)");
}

void SSInstallGrandSlamIdentityHook(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        swizzle(NSURLSession.class,
            @selector(dataTaskWithRequest:completionHandler:),
            @selector(hook_dataTaskWithRequest:completionHandler:));
        swizzle(NSURLSession.class,
            @selector(dataTaskWithRequest:),
            @selector(hook_dataTaskWithRequest:));
        swizzle(NSURLSession.class,
            @selector(uploadTaskWithRequest:fromData:completionHandler:),
            @selector(hook_uploadTaskWithRequest:fromData:completionHandler:));
        swizzle(NSURLSession.class,
            @selector(uploadTaskWithRequest:fromData:),
            @selector(hook_uploadTaskWithRequest:fromData:));
        NSLog(@"[AppNext] GrandSlam client-identity hook installed "
              @"(X-Apple-Client-App-Name / "
              @"X-Apple-I-Client-Bundle-Id / capp)");
    });
}
