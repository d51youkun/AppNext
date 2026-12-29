// AppNext 1.6.4/1.6.5: GrandSlam client-identity injection.
//
// Since 2026-12-25 Apple's GrandSlam endpoint
// (gsa.apple.com/grandslam/GsService2) rejects the SRP init
// request with -20970 ("Your account information was entered
// incorrectly") before the password is even checked, unless
// the request carries a recognised client identity.
//
// 1.6.3 injected a minimal identity (SideStore name / bundle
// id + capp=SideStore) from NSURLSession dataTaskWithRequest:
// swizzles, but the device still got -20970. Two likely gaps:
// SideSign sends via Swift concurrency session.data(for:),
// which does not reliably pass through the public ObjC
// dataTaskWithRequest: entry points, so the swizzle may
// never see the SRP init; and the minimal identity may not
// be enough. The complete identity verified upstream
// (SideStore/SideSign#13, isideload 476ca113) is the Xcode
// identity below, including X-Apple-App-Info, the Xcode
// version, a serial number and capp=Xcode in the cpd
// payload. The old anisette client-info label
// (<MacBookPro13,3> <Mac OS X;10.12.6;16G29>) is also
// reported to be refused by Apple's environment gate, so
// GSA requests (only) are modernised to a current Mac /
// akd label; the anisette provisioning seed values are not
// changed.
//
// Interception is therefore an NSURLProtocol subclass that
// only claims gsa.apple.com requests, so it sees the SRP
// init regardless of which NSURLSession API created the
// task. The legacy dataTask/uploadTask swizzles stay as a
// second layer. Every other request passes through
// unchanged; the certificate and stored login are never
// touched here.
//
// Diagnostics: one request line and one response line per
// GSA request go to NSLog and Documents/AppNextGrandSlam.log
// (date, method, path, plist Request.o, capp presence,
// client-info/UA modernisation, client-info class, serial
// placeholder/present, anisette host, seed generation, HTTP
// status, Status.ec/hsc, transport error description, plus
// repair lines). Passwords, tokens, Apple IDs, serial
// values and one-time codes are never recorded.
//
// 1.6.5: with the identity injection in place the device
// moved from -20970 to -29004 (environment mismatch), i.e.
// Apple now refuses the anisette identity itself. The seed
// (transform marker 4) provisions with the modern
// client-info and the placeholder serial, and a -29004
// rebuilds the identity (adi.pb + identifier) instead of
// keeping a refused one.
//
// 1.6.6: the 1.6.5 device log shows the failure moved
// before SRP init entirely: only GsService2/lookup and
// MidService/startMachineProvisioning ran (all HTTP 200,
// no Status.ec), never a GsService2 POST, and the store
// reported an invalid response. That is the anisette
// provisioning exchange, whose requests are composed by
// the anisette server (v3) and forwarded verbatim; this
// hook was rewriting their bodies (cpd capp/cbid/serial)
// and identity headers, so Apple's provisioning reply no
// longer matched what the server/client expected and
// parsing failed before finishMachineProvisioning.
// Identity injection is therefore scoped to the SRP
// endpoint (POST /grandslam/GsService2) only; lookup and
// MidService provisioning pass through byte-for-byte and
// are only logged (with response size / plist key names,
// never values, so the next failure names its stage).
//
// 1.6.7: the anisette server itself was down (502 from
// new.ani.sidestore.io and ani.sidestore.io while
// mac-ani.jkcoxson.com answered 200, 2026-12-29). Until
// now that ended the sign-in attempt and rotation only
// applied to the next attempt. Requests to a known
// anisette server are now intercepted as well: on a 5xx
// reply or a transport failure the same request is
// retried against the next known server inside the same
// sign-in attempt, the failed host is remembered as dead
// for a while, and a successful fallback becomes the
// stored server so later attempts start on a live one.
// The ADI identity is never touched by a server switch.
//
// 1.6.8: the 1.6.7 device log shows that fallback working
// for /v3/client_info, then startMachineProvisioning
// returning spim, then /v3/provisioning_session answering
// HTTP 101 -- that endpoint is a WebSocket upgrade, and
// forwarding it through an NSURLProtocol data task hands
// the client a plain 101 response instead of an upgraded
// connection, so provisioning dies as "network connection
// lost" and retries from lookup. WebSocket requests are
// therefore never intercepted (native passthrough); to
// keep the native session aimed at a live server, the
// stored server is health-probed at hook install and
// switched before sign-in starts if it answers 5xx.

static NSString *const SSGrandSlamForwardedKey =
    @"AppNextGrandSlamForwarded";
static NSString *const SSGrandSlamAppliedKey =
    @"AppNextGrandSlamIdentityApplied";
static NSString *const SSGrandSlamLoggedKey =
    @"AppNextGrandSlamRequestLogged";
static NSString *const SSGrandSlamModernClientInfo =
    @"<MacBookPro17,1> <Mac OS X;26.2.2;25C56> "
    @"<com.apple.AuthKit/1 (com.apple.akd/1.0)>";
static NSString *const SSGrandSlamModernUserAgent =
    @"akd/1.0 CFNetwork/3896.200.61 Darwin/27.2.0";
static NSString *const SSGrandSlamDefaultSerial =
    @"C02000000000";
// Known anisette servers, live one first (2026-12-29:
// mac-ani answered while both sidestore.io hosts were
// 502). Order is only a starting point; hosts that fail
// are skipped while their dead mark is fresh.
static NSArray<NSString *> *SSAnisetteServers(void) {
    return @[
        @"https://mac-ani.jkcoxson.com",
        @"https://new.ani.sidestore.io",
        @"https://ani.sidestore.io",
    ];
}
static NSString *const SSAnisetteDeadHostsKey =
    @"AppNextAnisetteDeadHosts";

// MARK: - Diagnostic log (no secrets, ever)

static NSObject *SSGrandSlamLogLock(void) {
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [[NSObject alloc] init]; });
    return lock;
}

// Keep only log-safe characters so a stray value can never
// inject extra lines or carry unexpected content.
static NSString *SSGrandSlamLogToken(NSString *value,
                                     NSUInteger maxLength) {
    if (!value.length) return @"-";
    NSMutableString *out = [NSMutableString string];
    for (NSUInteger i = 0;
         i < value.length && out.length < maxLength; i++) {
        unichar c = [value characterAtIndex:i];
        if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
            (c >= '0' && c <= '9') || c == '-' || c == '_' ||
            c == '.' || c == '/') {
            [out appendFormat:@"%C", c];
        } else {
            [out appendString:@"_"];
        }
    }
    return out.length ? out : @"-";
}

static NSString *SSGrandSlamErrorToken(NSError *error) {
    if (!error) return @"-";
    NSString *description = error.localizedDescription ?: @"";
    // A description embedding a URL could carry a query
    // string; drop it rather than risk recording a token.
    if ([description containsString:@"://"]) {
        description = @"(url omitted)";
    }
    NSRange query = [description rangeOfString:@"?"];
    if (query.location != NSNotFound) {
        description =
            [description substringToIndex:query.location];
    }
    NSMutableString *clean = [NSMutableString string];
    for (NSUInteger i = 0;
         i < description.length && clean.length < 160; i++) {
        unichar c = [description characterAtIndex:i];
        [clean appendFormat:@"%C",
            (c < 0x20 || c == 0x7f) ? (unichar)' ' : c];
    }
    return [NSString stringWithFormat:@"%@:%ld %@",
        SSGrandSlamLogToken(error.domain, 64),
        (long)error.code, clean];
}

// Append one dated line to NSLog and, synchronously, to
// Documents/AppNextGrandSlam.log. The file is cut back
// (keeping the newest tail) once it passes 256 KB.
static void SSGrandSlamLogLine(NSString *line) {
    static NSDateFormatter *formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formatter = [[NSDateFormatter alloc] init];
        formatter.locale =
            [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        formatter.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss.SSSZZZZZ";
    });
    NSString *dated = [NSString stringWithFormat:@"%@ %@",
        [formatter stringFromDate:NSDate.date], line];
    NSLog(@"[AppNextGrandSlam] %@", dated);
    @synchronized (SSGrandSlamLogLock()) {
        NSArray<NSString *> *dirs =
            NSSearchPathForDirectoriesInDomains(
                NSDocumentDirectory, NSUserDomainMask, YES);
        if (!dirs.count) return;
        NSString *path = [dirs.firstObject
            stringByAppendingPathComponent:
                @"AppNextGrandSlam.log"];
        NSFileManager *fm = NSFileManager.defaultManager;
        if (![fm fileExistsAtPath:path]) {
            [fm createFileAtPath:path contents:nil
                      attributes:nil];
        }
        NSFileHandle *handle =
            [NSFileHandle fileHandleForWritingAtPath:path];
        if (!handle) return;
        @try {
            unsigned long long size = [handle seekToEndOfFile];
            if (size > 256 * 1024) {
                NSFileHandle *reader =
                    [NSFileHandle fileHandleForReadingAtPath:path];
                NSData *tail = nil;
                if (reader) {
                    [reader seekToFileOffset:size - 128 * 1024];
                    tail = [reader readDataToEndOfFile];
                    [reader closeFile];
                }
                // Align the kept tail to a line boundary.
                const char *bytes = tail.bytes;
                NSUInteger start = 0;
                for (NSUInteger i = 0; i < tail.length; i++) {
                    if (bytes[i] == '\n') { start = i + 1; break; }
                }
                if (start && start < tail.length) {
                    tail = [tail subdataWithRange:
                        NSMakeRange(start, tail.length - start)];
                }
                [handle truncateFileAtOffset:0];
                if (tail.length) [handle writeData:tail];
                [handle seekToEndOfFile];
            }
            [handle writeData:[[dated
                stringByAppendingString:@"\n"]
                dataUsingEncoding:NSUTF8StringEncoding]];
            [handle synchronizeFile];
        } @catch (NSException *exception) {
            // Diagnostics must never break sign-in.
        }
        [handle closeFile];
    }
}

// MARK: - Anisette server health (1.6.7)

// A host that answered 5xx / timed out stays marked dead
// for six hours; after that it may be tried again (the
// public servers come and go). Marks are host -> epoch.
static BOOL SSAnisetteHostIsDead(NSString *host) {
    if (!host.length) return NO;
    NSDictionary *dead = [NSUserDefaults.standardUserDefaults
        dictionaryForKey:SSAnisetteDeadHostsKey];
    NSNumber *at = dead[host.lowercaseString];
    if (![at isKindOfClass:NSNumber.class]) return NO;
    return NSDate.date.timeIntervalSince1970 -
        at.doubleValue < 6 * 60 * 60;
}

static void SSAnisetteMarkHostDead(NSString *host) {
    if (!host.length) return;
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSMutableDictionary *dead = [[defaults
        dictionaryForKey:SSAnisetteDeadHostsKey] mutableCopy]
        ?: [NSMutableDictionary dictionary];
    dead[host.lowercaseString] =
        @(NSDate.date.timeIntervalSince1970);
    [defaults setObject:dead forKey:SSAnisetteDeadHostsKey];
    [defaults synchronize];
}

static void SSAnisetteMarkHostAlive(NSString *host) {
    if (!host.length) return;
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSMutableDictionary *dead = [[defaults
        dictionaryForKey:SSAnisetteDeadHostsKey] mutableCopy];
    if (!dead[host.lowercaseString]) return;
    [dead removeObjectForKey:host.lowercaseString];
    [defaults setObject:dead forKey:SSAnisetteDeadHostsKey];
    [defaults synchronize];
}

static BOOL SSAnisetteIsKnownHost(NSString *host) {
    for (NSString *server in SSAnisetteServers()) {
        if ([[NSURL URLWithString:server].host
                isEqualToString:host.lowercaseString]) {
            return YES;
        }
    }
    return NO;
}

// Server to seed / start from: the stored one while it is
// known and not marked dead, otherwise the first known
// server that is not marked dead. Never hands back a
// freshly-dead server, so reseeding cannot undo a
// fallback (1.6.7).
static NSString *SSAnisettePreferredServer(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSString *current = [defaults stringForKey:@"menuAnisetteURL"];
    if (SSAnisetteIsKnownHost(
            [NSURL URLWithString:current].host) &&
        !SSAnisetteHostIsDead(
            [NSURL URLWithString:current].host)) {
        return current;
    }
    for (NSString *server in SSAnisetteServers()) {
        if (!SSAnisetteHostIsDead(
                [NSURL URLWithString:server].host)) {
            return server;
        }
    }
    return SSAnisetteServers().firstObject;
}

// MARK: - Identity injection

// A usable serial is a non-empty string other than "0"
// (cpd sometimes carries an empty / zero placeholder).
static NSString *SSGrandSlamValidSerial(id value) {
    NSString *text = nil;
    if ([value isKindOfClass:NSString.class]) {
        text = [value stringByTrimmingCharactersInSet:
            NSCharacterSet.whitespaceAndNewlineCharacterSet];
    } else if ([value isKindOfClass:NSNumber.class]) {
        text = [(NSNumber *)value stringValue];
    }
    if (!text.length || [text isEqualToString:@"0"]) return nil;
    return text;
}

// Drain an HTTPBodyStream into data so the cpd payload can
// be rewritten. GSA bodies are small plists; a stream that
// errors mid-read yields whatever was read (the original
// stream is consumed either way).
static NSData *SSGrandSlamDrainStream(NSInputStream *stream) {
    if (!stream) return nil;
    NSMutableData *data = [NSMutableData data];
    if (stream.streamStatus == NSStreamStatusNotOpen) {
        [stream open];
    }
    uint8_t buffer[8192];
    NSInteger read = 0;
    while ((read = [stream read:buffer
                      maxLength:sizeof(buffer)]) > 0) {
        [data appendBytes:buffer length:(NSUInteger)read];
    }
    [stream close];
    if (read < 0 && !data.length) return nil;
    return data;
}

// Only the SRP endpoint gets identity injection. The URL
// bag lookup and the MidService provisioning exchange are
// composed by the anisette server and must reach Apple
// exactly as issued (1.6.6, see header comment).
static BOOL SSGrandSlamIsSRPRequest(NSURLRequest *request) {
    return [request.URL.path isEqualToString:
        @"/grandslam/GsService2"];
}

static void SSGrandSlamLogRequest(NSURLRequest *request,
                                  NSString *operation,
                                  BOOL cappPresent,
                                  BOOL modernized,
                                  BOOL passthrough) {
    NSUserDefaults *defaults =
        NSUserDefaults.standardUserDefaults;
    NSString *anisetteHost = [NSURL URLWithString:
        [defaults stringForKey:@"menuAnisetteURL"]].host;
    NSString *serial = SSGrandSlamValidSerial(
        [request valueForHTTPHeaderField:@"X-Apple-I-SRL-NO"]);
    SSGrandSlamLogLine([NSString stringWithFormat:
        @"req method=%@ path=%@ o=%@ capp=%@ modernized=%@ "
        @"passthrough=%@ ci=%@ serial=%@ anisette=%@ seed=%ld",
        SSGrandSlamLogToken(request.HTTPMethod, 16),
        SSGrandSlamLogToken(request.URL.path, 128),
        SSGrandSlamLogToken(operation, 32),
        cappPresent ? @"yes" : @"no",
        modernized ? @"yes" : @"no",
        passthrough ? @"yes" : @"no",
        [[request valueForHTTPHeaderField:
            @"X-MMe-Client-Info"] isEqualToString:
            SSGrandSlamModernClientInfo]
            ? @"modern" : @"other",
        [serial isEqualToString:SSGrandSlamDefaultSerial]
            ? @"placeholder" : (serial ? @"present" : @"none"),
        SSGrandSlamLogToken(anisetteHost, 64),
        (long)[defaults integerForKey:
            @"AppNextAnisetteSeedVersion"]]);
}

static NSURLRequest *SSGrandSlamIdentityRequestInternal(
        NSURLRequest *request, BOOL logRequest) {
    NSString *host = request.URL.host.lowercaseString;
    if (![host isEqualToString:@"gsa.apple.com"]) return request;
    BOOL alreadyLogged =
        [NSURLProtocol propertyForKey:SSGrandSlamLoggedKey
                            inRequest:request] != nil;
    NSMutableURLRequest *mutable = [request mutableCopy];

    if (!SSGrandSlamIsSRPRequest(request)) {
        // Lookup / provisioning: byte-for-byte passthrough.
        [NSURLProtocol setProperty:@YES
                            forKey:SSGrandSlamAppliedKey
                         inRequest:mutable];
        if (logRequest && !alreadyLogged) {
            [NSURLProtocol setProperty:@YES
                                forKey:SSGrandSlamLoggedKey
                             inRequest:mutable];
            SSGrandSlamLogRequest(mutable, nil, NO, NO, YES);
        }
        return mutable;
    }

    // Body: materialise a stream body so cpd can be edited.
    NSData *body = mutable.HTTPBody;
    BOOL streamDrained = NO;
    if (!body.length && mutable.HTTPBodyStream) {
        NSData *drained =
            SSGrandSlamDrainStream(mutable.HTTPBodyStream);
        if (drained) {
            mutable.HTTPBody = drained;
            mutable.HTTPBodyStream = nil;
            body = drained;
            streamDrained = YES;
        }
    }

    NSString *serial = SSGrandSlamValidSerial(
        [mutable valueForHTTPHeaderField:@"X-Apple-I-SRL-NO"]);
    NSString *operation = nil;
    BOOL cappPresent = NO;
    BOOL bodyRewritten = NO;
    if (body.length) {
        NSPropertyListFormat format = 0;
        id plist = [NSPropertyListSerialization
            propertyListWithData:body
            options:NSPropertyListMutableContainersAndLeaves
            format:&format error:nil];
        if ([plist isKindOfClass:NSMutableDictionary.class]) {
            NSMutableDictionary *req = plist[@"Request"];
            if ([req isKindOfClass:NSMutableDictionary.class]) {
                id op = req[@"o"];
                if ([op isKindOfClass:NSString.class]) {
                    operation = op;
                }
                NSMutableDictionary *cpd = req[@"cpd"];
                if (![cpd isKindOfClass:
                        NSMutableDictionary.class]) {
                    cpd = [NSMutableDictionary dictionary];
                    req[@"cpd"] = cpd;
                }
                cappPresent =
                    [cpd[@"capp"] isKindOfClass:NSString.class] &&
                    [(NSString *)cpd[@"capp"] length] > 0;
                NSString *cpdSerial =
                    SSGrandSlamValidSerial(cpd[@"X-Apple-I-SRL-NO"]);
                if (cpdSerial) serial = cpdSerial;
                if (!serial) serial = SSGrandSlamDefaultSerial;
                cpd[@"capp"] = @"Xcode";
                cpd[@"cbid"] = @"com.apple.dt.Xcode";
                cpd[@"X-Apple-I-SRL-NO"] = serial;
                NSData *rewritten = [NSPropertyListSerialization
                    dataWithPropertyList:plist format:format
                    options:0 error:nil];
                if (rewritten.length) {
                    mutable.HTTPBody = rewritten;
                    body = rewritten;
                    bodyRewritten = YES;
                    cappPresent = YES;
                }
            }
        }
    }
    if (!serial) serial = SSGrandSlamDefaultSerial;
    if (bodyRewritten || streamDrained) {
        [mutable setValue:[NSString stringWithFormat:@"%lu",
                (unsigned long)mutable.HTTPBody.length]
            forHTTPHeaderField:@"Content-Length"];
    }

    // Complete Xcode identity, always overwritten (a partial
    // or stale identity is what 1.6.3 may have sent).
    [mutable setValue:@"Xcode"
        forHTTPHeaderField:@"X-Apple-Client-App-Name"];
    [mutable setValue:@"com.apple.dt.Xcode"
        forHTTPHeaderField:@"X-Apple-I-Client-Bundle-Id"];
    [mutable setValue:@"com.apple.gs.xcode.auth"
        forHTTPHeaderField:@"X-Apple-App-Info"];
    [mutable setValue:@"27.0 (27A5218g)"
        forHTTPHeaderField:@"X-Xcode-Version"];
    [mutable setValue:serial
        forHTTPHeaderField:@"X-Apple-I-SRL-NO"];

    // Modernise the anisette labels on the SRP request only;
    // provisioning keeps the server-issued labels.
    BOOL modernized = NO;
    NSString *clientInfo =
        [mutable valueForHTTPHeaderField:@"X-MMe-Client-Info"];
    if (![clientInfo isEqualToString:
            SSGrandSlamModernClientInfo]) {
        [mutable setValue:SSGrandSlamModernClientInfo
            forHTTPHeaderField:@"X-MMe-Client-Info"];
        modernized = YES;
    }
    NSString *userAgent =
        [mutable valueForHTTPHeaderField:@"User-Agent"];
    if (!userAgent.length ||
        [userAgent containsString:@"akd/"] ||
        [userAgent containsString:@"CFNetwork/811"]) {
        if (![userAgent isEqualToString:
                SSGrandSlamModernUserAgent]) {
            [mutable setValue:SSGrandSlamModernUserAgent
                forHTTPHeaderField:@"User-Agent"];
            modernized = YES;
        }
    }

    [NSURLProtocol setProperty:@YES
                        forKey:SSGrandSlamAppliedKey
                     inRequest:mutable];
    if (logRequest && !alreadyLogged) {
        [NSURLProtocol setProperty:@YES
                            forKey:SSGrandSlamLoggedKey
                         inRequest:mutable];
        SSGrandSlamLogRequest(mutable, operation, cappPresent,
                              modernized, NO);
    }
    return mutable;
}

static NSURLRequest *SSGrandSlamIdentityRequest(
        NSURLRequest *request) {
    return SSGrandSlamIdentityRequestInternal(request, YES);
}

// Status.ec / Status.hsc from a GrandSlam plist response.
static NSString *SSGrandSlamStatusField(NSData *data,
                                        NSString *field) {
    if (!data.length) return nil;
    id plist = [NSPropertyListSerialization
        propertyListWithData:data options:0 format:nil
        error:nil];
    if (![plist isKindOfClass:NSDictionary.class]) return nil;
    id status = [(NSDictionary *)plist objectForKey:@"Status"];
    if (![status isKindOfClass:NSDictionary.class]) return nil;
    id value = [(NSDictionary *)status objectForKey:field];
    if ([value isKindOfClass:NSNumber.class]) {
        return [(NSNumber *)value stringValue];
    }
    if ([value isKindOfClass:NSString.class]) return value;
    return nil;
}

// Response shape for stage diagnosis: size and plist key
// names only (top level + Response), plus which
// provisioning blobs are present. Values are never logged.
static NSString *SSGrandSlamResponseSummary(NSData *data) {
    if (!data.length) return @"bytes=0 keys=- respkeys=-";
    id plist = [NSPropertyListSerialization
        propertyListWithData:data options:0 format:nil
        error:nil];
    if (![plist isKindOfClass:NSDictionary.class]) {
        return [NSString stringWithFormat:
            @"bytes=%lu keys=nonplist respkeys=-",
            (unsigned long)data.length];
    }
    NSDictionary *dict = plist;
    NSMutableArray *keys = [NSMutableArray array];
    for (id key in dict.allKeys) {
        if ([key isKindOfClass:NSString.class]) {
            [keys addObject:SSGrandSlamLogToken(key, 32)];
        }
        if (keys.count >= 8) break;
    }
    NSString *respKeys = @"-";
    id response = dict[@"Response"];
    if ([response isKindOfClass:NSDictionary.class]) {
        NSMutableArray *inner = [NSMutableArray array];
        for (id key in [(NSDictionary *)response allKeys]) {
            if ([key isKindOfClass:NSString.class]) {
                [inner addObject:SSGrandSlamLogToken(key, 32)];
            }
            if (inner.count >= 8) break;
        }
        if (inner.count) {
            respKeys = [inner componentsJoinedByString:@","];
        }
    }
    return [NSString stringWithFormat:
        @"bytes=%lu keys=%@ respkeys=%@ spim=%@ ptm=%@ tk=%@",
        (unsigned long)data.length,
        keys.count ? [keys componentsJoinedByString:@","]
                   : @"-",
        respKeys,
        dict[@"spim"] ||
            ([response isKindOfClass:NSDictionary.class] &&
             response[@"spim"]) ? @"yes" : @"no",
        dict[@"ptm"] ||
            ([response isKindOfClass:NSDictionary.class] &&
             response[@"ptm"]) ? @"yes" : @"no",
        dict[@"tk"] ||
            ([response isKindOfClass:NSDictionary.class] &&
             response[@"tk"]) ? @"yes" : @"no"];
}

// MARK: - NSURLProtocol interception

@interface AppNextGrandSlamProtocol : NSURLProtocol
@property (nonatomic, strong) NSURLSessionDataTask *forwardTask;
@property (nonatomic, assign) BOOL stopped;
@end

@implementation AppNextGrandSlamProtocol

+ (BOOL)canInitWithRequest:(NSURLRequest *)request {
    NSString *scheme = request.URL.scheme.lowercaseString;
    if (![scheme isEqualToString:@"https"] &&
        ![scheme isEqualToString:@"http"]) {
        return NO;
    }
    NSString *host = request.URL.host.lowercaseString;
    if (![host isEqualToString:@"gsa.apple.com"] &&
        !SSAnisetteIsKnownHost(host)) {
        return NO;
    }
    // The store owns this JSON POST. Keep its body/stream intact and
    // never replay provisioning data against another host.
    if (SSAnisetteIsKnownHost(host) &&
        [request.URL.path hasSuffix:@"/v3/get_headers"]) {
        SSGrandSlamLogLine(@"anisette-get-headers transport=native");
        return NO;
    }
    // 1.6.8: never intercept a WebSocket upgrade. The
    // anisette provisioning session (/v3/provisioning_session)
    // answers HTTP 101 and then speaks WebSocket frames;
    // an NSURLProtocol data task cannot hand that upgraded
    // connection to the client, so claiming it cuts the
    // connection ("network connection lost" on device).
    // Native passthrough lets NSURLSessionWebSocketTask
    // own the upgrade. Logged (deduplicated) so the stage
    // is visible in the diagnostic log.
    NSString *upgrade = [request
        valueForHTTPHeaderField:@"Upgrade"].lowercaseString;
    if ([request.URL.path hasSuffix:
            @"/provisioning_session"] ||
        [upgrade containsString:@"websocket"] ||
        [request valueForHTTPHeaderField:
            @"Sec-WebSocket-Key"].length) {
        static NSTimeInterval lastLogAt = 0;
        static NSString *lastLogHost = nil;
        NSTimeInterval now =
            NSDate.date.timeIntervalSince1970;
        @synchronized (AppNextGrandSlamProtocol.class) {
            if (now - lastLogAt > 2 ||
                ![lastLogHost isEqualToString:host]) {
                lastLogAt = now;
                lastLogHost = host;
                SSGrandSlamLogLine([NSString
                    stringWithFormat:
                    @"anisette-ws host=%@ path=%@ "
                    @"websocket-passthrough=native",
                    SSGrandSlamLogToken(host, 64),
                    SSGrandSlamLogToken(request.URL.path,
                                        128)]);
            }
        }
        return NO;
    }
    // Requests this protocol forwards itself are tagged so
    // they are not intercepted again.
    return [NSURLProtocol propertyForKey:SSGrandSlamForwardedKey
                               inRequest:request] == nil;
}

+ (NSURLRequest *)canonicalRequestForRequest:
        (NSURLRequest *)request {
    return SSGrandSlamIdentityRequest(request);
}

// 1.6.7: forward an anisette-server request, retrying
// the identical request (same path/query/headers/body)
// against the next known server on 5xx or transport
// failure, inside the same sign-in attempt. A successful
// fallback is stored as the anisette server; failed
// hosts are marked dead. Identity is never touched.
- (void)startAnisetteLoadingWithHosts:
        (NSArray<NSString *> *)hosts
        index:(NSUInteger)index
        body:(NSData *)body {
    NSString *server = hosts[index];
    NSURLComponents *components = [NSURLComponents
        componentsWithURL:self.request.URL
        resolvingAgainstBaseURL:NO];
    NSURL *serverURL = [NSURL URLWithString:server];
    components.scheme = serverURL.scheme;
    components.host = serverURL.host;
    components.port = serverURL.port;
    NSMutableURLRequest *forwarded =
        [self.request mutableCopy];
    forwarded.URL = components.URL;
    if (body) {
        forwarded.HTTPBody = body;
        [forwarded setValue:[NSString stringWithFormat:@"%lu",
                (unsigned long)body.length]
            forHTTPHeaderField:@"Content-Length"];
    }
    // A dead server must not hang the attempt: cap each
    // try so the fallback still happens promptly.
    if (forwarded.timeoutInterval <= 0 ||
        forwarded.timeoutInterval > 20) {
        forwarded.timeoutInterval = 20;
    }
    [NSURLProtocol setProperty:@YES
                        forKey:SSGrandSlamForwardedKey
                     inRequest:forwarded];
    NSString *host = serverURL.host;
    NSString *path = SSGrandSlamLogToken(
        forwarded.URL.path, 128);
    NSURLSessionDataTask *task =
        [[NSURLSession sharedSession]
            dataTaskWithRequest:forwarded
            completionHandler:^(NSData *data,
                                NSURLResponse *response,
                                NSError *error) {
        NSInteger httpStatus = 0;
        if ([response isKindOfClass:NSHTTPURLResponse.class]) {
            httpStatus =
                [(NSHTTPURLResponse *)response statusCode];
        }
        BOOL serverDown = httpStatus >= 500 ||
            (error && error.code != NSURLErrorCancelled &&
             error.code != NSURLErrorNotConnectedToInternet);
        SSGrandSlamLogLine([NSString stringWithFormat:
            @"anisette host=%@ path=%@ http=%@ error=%@ "
            @"fallback=%@",
            SSGrandSlamLogToken(host, 64), path,
            httpStatus ? [NSString stringWithFormat:@"%ld",
                (long)httpStatus] : @"-",
            SSGrandSlamErrorToken(error),
            serverDown && index + 1 < hosts.count
                ? @"yes" : @"no"]);
        self.forwardTask = nil;
        BOOL stopped;
        @synchronized (self) { stopped = self.stopped; }
        if (stopped) return;
        if (serverDown) {
            SSAnisetteMarkHostDead(host);
            if (index + 1 < hosts.count) {
                [self startAnisetteLoadingWithHosts:hosts
                    index:index + 1 body:body];
                return;
            }
        } else if (!error && httpStatus > 0 &&
                   httpStatus < 500) {
            SSAnisetteMarkHostAlive(host);
            NSUserDefaults *defaults =
                NSUserDefaults.standardUserDefaults;
            if (![[defaults stringForKey:@"menuAnisetteURL"]
                    isEqualToString:server]) {
                [defaults setObject:server
                             forKey:@"menuAnisetteURL"];
                [defaults synchronize];
                SSGrandSlamLogLine([NSString stringWithFormat:
                    @"repair kind=anisette "
                    @"action=anisette-fallback host=%@ "
                    @"identity=kept",
                    SSGrandSlamLogToken(host, 64)]);
            }
        }
        id<NSURLProtocolClient> client = self.client;
        if (error) {
            [client URLProtocol:self didFailWithError:error];
        } else if (response) {
            [client URLProtocol:self
                didReceiveResponse:response
                cacheStoragePolicy:NSURLCacheStorageNotAllowed];
            if (data.length) {
                [client URLProtocol:self didLoadData:data];
            }
            [client URLProtocolDidFinishLoading:self];
        } else {
            [client URLProtocol:self didFailWithError:
                [NSError errorWithDomain:@"AppNextGrandSlam"
                    code:-1 userInfo:@{
                        NSLocalizedDescriptionKey:
                            @"Empty anisette response"}]];
        }
    }];
    self.forwardTask = task;
    [task resume];
}

- (void)startLoading {
    if (SSAnisetteIsKnownHost(
            self.request.URL.host.lowercaseString)) {
        // Try the addressed server first, then the rest
        // in priority order (skipping freshly-dead hosts
        // other than the addressed one).
        NSString *addressed = [NSString stringWithFormat:
            @"https://%@", self.request.URL.host.lowercaseString];
        NSMutableArray<NSString *> *hosts =
            [NSMutableArray arrayWithObject:addressed];
        for (NSString *server in SSAnisetteServers()) {
            if (![server isEqualToString:addressed] &&
                !SSAnisetteHostIsDead(
                    [NSURL URLWithString:server].host)) {
                [hosts addObject:server];
            }
        }
        NSData *body = self.request.HTTPBody;
        if (!body.length && self.request.HTTPBodyStream) {
            body = SSGrandSlamDrainStream(
                self.request.HTTPBodyStream);
        }
        [self startAnisetteLoadingWithHosts:hosts index:0
                                       body:body];
        return;
    }
    // Identity was injected in canonicalRequestForRequest:;
    // re-applying is idempotent and covers any path that
    // skipped it, without logging the request twice.
    NSMutableURLRequest *forwarded =
        [SSGrandSlamIdentityRequestInternal(self.request, NO)
            mutableCopy];
    [NSURLProtocol setProperty:@YES
                        forKey:SSGrandSlamForwardedKey
                     inRequest:forwarded];
    NSString *method = SSGrandSlamLogToken(
        forwarded.HTTPMethod, 16);
    NSString *path = SSGrandSlamLogToken(forwarded.URL.path, 128);
    NSURLSessionDataTask *task =
        [[NSURLSession sharedSession]
            dataTaskWithRequest:forwarded
            completionHandler:^(NSData *data,
                                NSURLResponse *response,
                                NSError *error) {
        NSInteger httpStatus = 0;
        if ([response isKindOfClass:NSHTTPURLResponse.class]) {
            httpStatus =
                [(NSHTTPURLResponse *)response statusCode];
        }
        SSGrandSlamLogLine([NSString stringWithFormat:
            @"resp method=%@ path=%@ http=%@ ec=%@ hsc=%@ "
            @"%@ error=%@",
            method, path,
            httpStatus ? [NSString stringWithFormat:@"%ld",
                (long)httpStatus] : @"-",
            SSGrandSlamLogToken(
                SSGrandSlamStatusField(data, @"ec"), 16),
            SSGrandSlamLogToken(
                SSGrandSlamStatusField(data, @"hsc"), 16),
            SSGrandSlamResponseSummary(data),
            SSGrandSlamErrorToken(error)]);
        self.forwardTask = nil;
        BOOL stopped;
        @synchronized (self) { stopped = self.stopped; }
        if (stopped) return;
        id<NSURLProtocolClient> client = self.client;
        if (error) {
            [client URLProtocol:self didFailWithError:error];
        } else if (response) {
            [client URLProtocol:self
                didReceiveResponse:response
                cacheStoragePolicy:NSURLCacheStorageNotAllowed];
            if (data.length) {
                [client URLProtocol:self didLoadData:data];
            }
            [client URLProtocolDidFinishLoading:self];
        } else {
            [client URLProtocol:self didFailWithError:
                [NSError errorWithDomain:@"AppNextGrandSlam"
                    code:-1 userInfo:@{
                        NSLocalizedDescriptionKey:
                            @"Empty GrandSlam response"}]];
        }
    }];
    self.forwardTask = task;
    [task resume];
}

- (void)stopLoading {
    @synchronized (self) { self.stopped = YES; }
    [self.forwardTask cancel];
}

@end

// MARK: - Session / configuration hooks

static void SSGrandSlamInsertProtocol(
        NSURLSessionConfiguration *config) {
    NSMutableArray *classes =
        [config.protocolClasses mutableCopy]
            ?: [NSMutableArray array];
    if (![classes containsObject:AppNextGrandSlamProtocol.class]) {
        [classes insertObject:AppNextGrandSlamProtocol.class
                      atIndex:0];
        config.protocolClasses = classes;
    }
}

@interface NSURLSessionConfiguration (AppNextGrandSlam)
@end

@implementation NSURLSessionConfiguration (AppNextGrandSlam)

+ (NSURLSessionConfiguration *)
        hook_defaultSessionConfiguration {
    NSURLSessionConfiguration *config =
        [self hook_defaultSessionConfiguration];
    SSGrandSlamInsertProtocol(config);
    return config;
}

+ (NSURLSessionConfiguration *)
        hook_ephemeralSessionConfiguration {
    NSURLSessionConfiguration *config =
        [self hook_ephemeralSessionConfiguration];
    SSGrandSlamInsertProtocol(config);
    return config;
}

@end

@interface NSURLSession (AppNextGrandSlam)
@end

@implementation NSURLSession (AppNextGrandSlam)

- (NSURLSessionDataTask *)hook_dataTaskWithRequest:(NSURLRequest *)request
    completionHandler:(void (^)(NSData *, NSURLResponse *,
                                NSError *))completionHandler {
    return [self hook_dataTaskWithRequest:
        SSGrandSlamIdentityRequestInternal(request, NO)
        completionHandler:completionHandler];
}

- (NSURLSessionDataTask *)hook_dataTaskWithRequest:(NSURLRequest *)request {
    return [self hook_dataTaskWithRequest:
        SSGrandSlamIdentityRequestInternal(request, NO)];
}

- (NSURLSessionUploadTask *)hook_uploadTaskWithRequest:(NSURLRequest *)request
    fromData:(NSData *)bodyData
    completionHandler:(void (^)(NSData *, NSURLResponse *,
                                NSError *))completionHandler {
    return [self hook_uploadTaskWithRequest:
        SSGrandSlamIdentityRequestInternal(request, NO)
        fromData:bodyData completionHandler:completionHandler];
}

- (NSURLSessionUploadTask *)hook_uploadTaskWithRequest:(NSURLRequest *)request
    fromData:(NSData *)bodyData {
    return [self hook_uploadTaskWithRequest:
        SSGrandSlamIdentityRequestInternal(request, NO) fromData:bodyData];
}

@end

// Re-apply the known-good anisette settings (1.6.5: modern
// client-info + matching UA + placeholder serial, the same
// combination the GSA injection sends, so provisioning and
// GrandSlam agree on the environment).
static void SSGrandSlamSeedAnisetteSettings(
        NSUserDefaults *defaults) {
    [defaults setBool:NO forKey:@"useOnDeviceAnisette"];
    [defaults setBool:YES forKey:@"disableAnisetteRotation"];
    // 1.6.7: seed a live server, never a freshly-dead
    // one (reseeding used to force new.ani back even
    // while it was answering 502).
    [defaults setObject:SSAnisettePreferredServer()
                 forKey:@"menuAnisetteURL"];
    [defaults setObject:SSGrandSlamModernClientInfo
                 forKey:@"customAnisetteClientInfo"];
    [defaults setObject:SSGrandSlamModernUserAgent
                 forKey:@"customAnisetteUserAgent"];
    [defaults setObject:SSGrandSlamDefaultSerial
                 forKey:@"customAnisetteSerialNumber"];
}

// One-time repair after a -20970 sign-in failure: re-apply
// the anisette settings only, keeping the ADI identity.
// Guarded to once a day so a genuinely wrong password does
// not churn settings on every attempt. The signing
// certificate slots are not touched.
void SSGrandSlamFailureResetOnce(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSTimeInterval last = [defaults doubleForKey:
        @"AppNextGrandSlamResetAt"];
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    if (now - last < 24 * 60 * 60) return;
    [defaults setDouble:now forKey:@"AppNextGrandSlamResetAt"];
    SSGrandSlamSeedAnisetteSettings(defaults);
    [defaults synchronize];
    SSGrandSlamLogLine(@"repair kind=-20970 settings-reseeded "
                       @"identity=kept");
}

// Repair after a -29004 (environment mismatch) failure.
// Apple is refusing the anisette identity itself, and a
// refused identity never passes later, so keeping it (the
// 1.6.4 approach) cannot recover. Drop adi.pb together
// with the identifier so the next sign-in provisions a
// fresh identity, now with the placeholder serial seeded
// above (identities provisioned without a serial are
// mostly refused since 2026-12-20; with one, upstream
// reports the first identity is accepted). At most five
// identity rebuilds a day; the certificate and any stored
// login token are not touched.
void SSGrandSlamEnvironmentReset(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    NSTimeInterval windowStart = [defaults doubleForKey:
        @"AppNextGrandSlamEnvResetWindowAt"];
    NSInteger count = [defaults integerForKey:
        @"AppNextGrandSlamEnvResetCount"];
    if (now - windowStart >= 24 * 60 * 60) {
        windowStart = now;
        count = 0;
    }
    if (count >= 5) {
        SSGrandSlamLogLine(@"repair kind=-29004 "
                           @"identity-reset=skipped-limit");
        return;
    }
    [defaults setDouble:windowStart
                 forKey:@"AppNextGrandSlamEnvResetWindowAt"];
    [defaults setInteger:count + 1
                  forKey:@"AppNextGrandSlamEnvResetCount"];
    SSGrandSlamSeedAnisetteSettings(defaults);
    SSKeychainWrite(@"adiPb", nil);
    SSKeychainWrite(@"identifier", nil);
    [defaults removeObjectForKey:@"identifier"];
    [defaults removeObjectForKey:@"customAnisetteDeviceID"];
    [defaults removeObjectForKey:@"customDeviceID"];
    [defaults synchronize];
    SSGrandSlamLogLine([NSString stringWithFormat:
        @"repair kind=-29004 identity-reset=yes count=%ld "
        @"serial=placeholder client-info=modern",
        (long)(count + 1)]);
}

// 1.6.5: repair dispatch for the remaining Apple ID
// sign-in / session errors, so every known failure either
// self-heals or gets Japanese guidance (transform side)
// without repeated password entry. Kinds:
//   adi        -45063 ADI provisioning refused: rebuild
//              the anisette identity like -29004.
//   ptm401     PTM/TK 401: stale Xcode token/session.
//              Drop the stored token (certificate kept)
//              and re-seed, so the next sign-in fetches a
//              fresh session instead of reusing a dead one.
//   session    session expired / token invalid: same as
//              ptm401.
//   spim503    SPIM / Apple server 5xx: re-seed only;
//              guidance says wait, do not hammer.
//   anisette   anisette server unreachable/timeout:
//              rotate to the next known anisette server
//              and re-seed the rest around it.
//   network    offline/DNS/connect/TLS (-1009/-1003/
//              -1004/-1200): re-seed only, guidance.
//   locked     account locked/disabled: log only, never
//              churn identity or retry (lock risk).
//   twofactor  2FA required/code rejected: log only,
//              guidance; identity and token untouched.
// Rate-limited per kind (max 5 repairs/day/kind) so a
// persistent failure cannot loop provisioning. Passwords,
// tokens and Apple IDs are never logged.
void SSGrandSlamAuthRepair(NSString *kind) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    NSString *windowKey = [NSString stringWithFormat:
        @"AppNextAuthRepairWindow-%@", kind];
    NSString *countKey = [NSString stringWithFormat:
        @"AppNextAuthRepairCount-%@", kind];
    NSTimeInterval windowStart = [defaults doubleForKey:windowKey];
    NSInteger count = [defaults integerForKey:countKey];
    if (now - windowStart >= 24 * 60 * 60) {
        windowStart = now;
        count = 0;
    }
    if (count >= 5) {
        SSGrandSlamLogLine([NSString stringWithFormat:
            @"repair kind=%@ action=skipped-limit", kind]);
        return;
    }
    [defaults setDouble:windowStart forKey:windowKey];
    [defaults setInteger:count + 1 forKey:countKey];

    NSString *action = @"reseed";
    if ([kind isEqualToString:@"adi"]) {
        SSGrandSlamSeedAnisetteSettings(defaults);
        SSKeychainWrite(@"adiPb", nil);
        SSKeychainWrite(@"identifier", nil);
        [defaults removeObjectForKey:@"identifier"];
        [defaults removeObjectForKey:@"customAnisetteDeviceID"];
        [defaults removeObjectForKey:@"customDeviceID"];
        action = @"identity-reset";
    } else if ([kind isEqualToString:@"ptm401"] ||
               [kind isEqualToString:@"session"]) {
        SSGrandSlamSeedAnisetteSettings(defaults);
        SSKeychainWrite(@"appleIDXcodeToken", nil);
        action = @"token-cleared+reseed";
    } else if ([kind isEqualToString:@"anisette"] ||
               [kind isEqualToString:@"invalidresponse"]) {
        NSString *current = [defaults
            stringForKey:@"menuAnisetteURL"];
        NSArray<NSString *> *servers = SSAnisetteServers();
        SSAnisetteMarkHostDead(
            [NSURL URLWithString:current].host);
        NSString *next = SSAnisettePreferredServer();
        if ([next isEqualToString:current]) {
            NSUInteger idx = [servers indexOfObject:current];
            next = servers[(idx == NSNotFound ? 0 : idx + 1) %
                           servers.count];
        }
        SSGrandSlamSeedAnisetteSettings(defaults);
        [defaults setObject:next forKey:@"menuAnisetteURL"];
        action = [NSString stringWithFormat:
            @"anisette-rotate host=%@ invalid-response-repair",
            [NSURL URLWithString:next].host];
    } else if ([kind isEqualToString:@"locked"] ||
               [kind isEqualToString:@"twofactor"]) {
        action = @"guidance-only";
    } else {
        SSGrandSlamSeedAnisetteSettings(defaults);
    }
    [defaults synchronize];
    SSGrandSlamLogLine([NSString stringWithFormat:
        @"repair kind=%@ action=%@ count=%ld",
        kind, action, (long)(count + 1)]);
}

// 1.6.8: probe the stored anisette server before sign-in
// starts. The provisioning WebSocket is native (above) and
// cannot fall back mid-attempt, and the anisette client
// captures its base URL when an attempt begins, so a dead
// stored server must be swapped out up front. Probes
// /v3/client_info on each known server in priority order
// (stored first), marks 5xx hosts dead, and stores the
// first live one. Identity is never touched.
static void SSAnisetteProbeStoredServer(void) {
    NSUserDefaults *defaults =
        NSUserDefaults.standardUserDefaults;
    NSString *current =
        [defaults stringForKey:@"menuAnisetteURL"];
    NSArray<NSString *> *order = SSAnisetteServers();
    __block void (^probe)(NSUInteger);
    probe = ^(NSUInteger index) {
        if (index >= order.count) {
            SSGrandSlamLogLine(
                @"anisette-probe result=all-down "
                @"identity=kept");
            probe = nil;
            return;
        }
        NSString *server = order[index];
        NSURL *url = [NSURL URLWithString:
            [server stringByAppendingString:
                @"/v3/client_info"]];
        NSMutableURLRequest *request =
            [NSMutableURLRequest requestWithURL:url];
        request.timeoutInterval = 4;
        request.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        [NSURLProtocol setProperty:@YES
                            forKey:SSGrandSlamForwardedKey
                         inRequest:request];
        [[[NSURLSession sharedSession]
            dataTaskWithRequest:request
            completionHandler:^(NSData *data,
                                NSURLResponse *response,
                                NSError *error) {
            NSInteger httpStatus = 0;
            if ([response isKindOfClass:
                    NSHTTPURLResponse.class]) {
                httpStatus = [(NSHTTPURLResponse *)response
                    statusCode];
            }
            NSString *host = url.host;
            id json = data.length && !error && httpStatus == 200
                ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            BOOL down = ![json isKindOfClass:NSDictionary.class] ||
                ![json[@"client_info"] isKindOfClass:NSString.class] ||
                ![json[@"client_info"] length] ||
                ![json[@"user_agent"] isKindOfClass:NSString.class] ||
                ![json[@"user_agent"] length];
            SSGrandSlamLogLine([NSString stringWithFormat:
                @"anisette-probe host=%@ http=%@ error=%@ "
                @"result=%@",
                SSGrandSlamLogToken(host, 64),
                httpStatus ? [NSString stringWithFormat:
                    @"%ld", (long)httpStatus] : @"-",
                SSGrandSlamErrorToken(error),
                down ? @"down" : @"live"]);
            if (down) {
                if (error && (error.code == NSURLErrorCancelled ||
                              error.code == NSURLErrorNotConnectedToInternet)) {
                    probe = nil;
                    return;
                }
                SSAnisetteMarkHostDead(host);
                probe(index + 1);
                return;
            }
            probe = nil;
            if ([[defaults stringForKey:@"menuAnisetteURL"] isEqualToString:current] ||
                (!current && ![defaults stringForKey:@"menuAnisetteURL"])) {
                SSAnisetteMarkHostAlive(host);
                if (![current isEqualToString:server]) {
                    [defaults setObject:server
                                 forKey:@"menuAnisetteURL"];
                    [defaults synchronize];
                    SSGrandSlamLogLine([NSString
                        stringWithFormat:
                        @"repair kind=anisette "
                        @"action=anisette-probe-switch "
                        @"host=%@ identity=kept",
                        SSGrandSlamLogToken(host, 64)]);
                }
            }
        }] resume];
    };
    probe(0);
}

// ToastView assigns the detail label directly, bypassing UIAlertController.
@implementation UILabel (AppNextAnisetteMessage)
- (void)appNext_setStoreText:(NSString *)text {
    if ([text isKindOfClass:NSString.class] &&
        [text hasPrefix:@"Anisette server returned HTTP status"]) {
        BOOL invalid = [text localizedCaseInsensitiveContainsString:@"invalid JSON"];
        SSGrandSlamLogLine(invalid ? @"anisette-error kind=invalid-json"
                                   : @"anisette-error kind=server");
        text = invalid
            ? @"認証補助サーバーが送信データを読み取れませんでした。再入力せず、診断ログを確認してください。"
            : @"認証補助サーバーでエラーが発生しました。サインインを繰り返さないでください。";
    }
    [self appNext_setStoreText:text];
}
@end

void SSInstallGrandSlamIdentityHook(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // Protocol interception sees every gsa.apple.com
        // request, including Swift concurrency
        // session.data(for:) sends that may bypass the ObjC
        // dataTask entry points swizzled below.
        [NSURLProtocol registerClass:
            AppNextGrandSlamProtocol.class];
        swizzleClassMethod(NSURLSessionConfiguration.class,
            @selector(defaultSessionConfiguration),
            @selector(hook_defaultSessionConfiguration));
        swizzleClassMethod(NSURLSessionConfiguration.class,
            @selector(ephemeralSessionConfiguration),
            @selector(hook_ephemeralSessionConfiguration));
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
        swizzle(UILabel.class, @selector(setText:), @selector(appNext_setStoreText:));
        SSAnisetteProbeStoredServer();
        NSLog(@"[AppNext] GrandSlam Xcode-identity protocol "
              @"installed (NSURLProtocol + configuration / "
              @"dataTask hooks, capp/cbid/SRL, modern "
              @"client-info)");
    });
}
