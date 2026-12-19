#!/usr/bin/env python3
"""Built-in StikJIT integration step for transform.py.

Reuses the existing LiveProcess app extension as the StikJIT helper
(no new appex, no new App ID):

  - copies appnext/jithelper/{AppNextJITHelper.swift,
    AppNextJITRunner.h, AppNextJITRunner.m} into the tree's
    LiveProcess/ folder (a PBXFileSystemSynchronizedRootGroup, so
    the files join the LiveProcess target with no pbxproj source
    entries);
  - copies the pinned StikJIT.xcframework (fetched and SHA-256
    verified by the workflow) into Dependencies/ and wires it in
    pbxproj: weak-linked into LiveProcess only, embedded
    (CodeSignOnCopy) into the host app's Frameworks/ where the
    appex rpath @executable_path/../../Frameworks resolves it.
    The host binary never links it;
  - branches both LiveProcess entry paths (classic NSExtension
    userInfo in main.m, LivePlugIn launch-configuration envelope
    in LivePlugIn.m) into AppNextJITRunRequest when the request
    carries an "appnextJIT" dictionary;
  - extends LivePlugInServer with a JIT event command, an event
    handler, and a server-running probe so the host can pick the
    transport that will actually reach the helper;
  - exposes LivePlugInServer.h to the host SwiftUI target through
    its bridging header.

Every replacement is count-asserted, like the rest of transform.py:
upstream drift fails the build loudly instead of shipping a
half-wired JIT helper. Bundle IDs, app-group IDs and the
LiveProcess deployment target (iOS 15.0) are unchanged; StikJIT
(minimum iOS 17.4) is weak-linked and availability-gated.
"""
import os
import shutil

# pbxproj object IDs for the StikJIT wiring (24 hex chars, checked
# absent before insertion).
_ID_FILE_REF = 'A11100000000000000000001'
_ID_BUILD_WEAK = 'A11100000000000000000002'
_ID_BUILD_EMBED = 'A11100000000000000000003'


def _replace(text, old, new, expected, label, fail):
    count = text.count(old)
    if count != expected:
        fail(f'jit: {label}: anchor count {count} != {expected}')
    return text.replace(old, new)


def _edit_file(path, pairs, label, fail, log):
    text = open(path, encoding='utf-8').read()
    for old, new, expected in pairs:
        text = _replace(text, old, new, expected, label, fail)
    open(path, 'w', encoding='utf-8').write(text)
    log(f'  jit: {label} patched')


def patch_liveplugin_server_h(text, fail):
    if 'LCLivePlugInCommandJITEvent' in text:
        fail('jit: LivePlugInServer.h already patched')
    text = _replace(
        text,
        """typedef NS_ENUM(int64_t, LCLivePlugInCommand) {
    LCLivePlugInCommandLaunchConfiguration = 1,
    LCLivePlugInCommandError = 2,
    LCLivePlugInCommandConnect = 3,
};""",
        """typedef NS_ENUM(int64_t, LCLivePlugInCommand) {
    LCLivePlugInCommandLaunchConfiguration = 1,
    LCLivePlugInCommandError = 2,
    LCLivePlugInCommandConnect = 3,
    // AppNext built-in JIT: helper -> host progress/result event,
    // payload is a UTF-8 JSON string in the "payload" data field.
    LCLivePlugInCommandJITEvent = 4,
};

// AppNext built-in JIT, classic transport: the helper connects to
// the host's anonymous NSXPCListener endpoint (passed in the
// NSExtensionItem userInfo) and reports one JSON event per call.
@protocol AppNextJITHelperEvents <NSObject>
- (void)jitEvent:(NSString *)json;
@end""",
        1, 'LivePlugInServer.h command enum', fail)
    text = _replace(
        text,
        """@interface LCLivePlugIn : NSObject
@property(nonatomic) pid_t pid;
+ (void)startServer;""",
        """@interface LCLivePlugIn : NSObject
@property(nonatomic) pid_t pid;
// AppNext built-in JIT: receives @{@"json": NSString} events from
// a helper launched through the LivePlugIn envelope transport.
@property(nonatomic, copy, nullable) void (^jitEventHandler)(NSDictionary *event);
+ (void)startServer;
// AppNext built-in JIT: YES when this process already runs the
// LivePlugIn bootstrap server. The host must then use the envelope
// transport, because LiveProcess's NSExtensionMain diverts new
// instances into LivePlugInMain whenever the service exists and
// classic inputItems userInfo would never be delivered. The host
// never starts the server just for JIT: registering it in the UI
// process would divert later classic LiveProcess launches
// (multitask guests, builtin-store refresh) and hang them.
+ (BOOL)livePlugInServerIsRunning;""",
        1, 'LivePlugInServer.h interface', fail)
    return text


def patch_liveplugin_server_m(text, fail):
    if 'livePlugInServerIsRunning' in text:
        fail('jit: LivePlugInServer.m already patched')
    text = _replace(
        text,
        """+ (void)startServer {""",
        """+ (BOOL)livePlugInServerIsRunning {
    if (listener) return YES;
    NSString *appGroup = LCSharedUtils.appGroupID;
    if (!appGroup.length) return NO;
    NSString *serviceName = LCLivePlugInServiceName(appGroup, getpid());
    mach_port_t port = MACH_PORT_NULL;
    kern_return_t status = bootstrap_look_up(bootstrap_port,
                                             serviceName.UTF8String,
                                             &port);
    if (status == KERN_SUCCESS && MACH_PORT_VALID(port)) {
        mach_port_deallocate(mach_task_self(), port);
        return YES;
    }
    return NO;
}

+ (void)startServer {""",
        1, 'LivePlugInServer.m server probe', fail)
    text = _replace(
        text,
        """                } else if (command == LCLivePlugInCommandError && process.connection == peer) {
                    const char *message = xpc_dictionary_get_string(event, "error");
                    xpc_object_t reply = xpc_dictionary_create_reply(event);
                    if (reply) xpc_connection_send_message(peer, reply);
                    [process failWithError:LCProcessError(message ? @(message) : @"LivePlugIn failed to launch")];""",
        """                } else if (command == LCLivePlugInCommandJITEvent && process.connection == peer && process.jitEventHandler) {
                    size_t length = 0;
                    const void *bytes = xpc_dictionary_get_data(event, "payload", &length);
                    xpc_object_t reply = xpc_dictionary_create_reply(event);
                    if (reply) xpc_connection_send_message(peer, reply);
                    if (bytes && length) {
                        NSString *json = [[NSString alloc] initWithBytes:bytes length:length encoding:NSUTF8StringEncoding];
                        if (json) process.jitEventHandler(@{@"json": json});
                        // The result event ends the launch record.
                        NSDictionary *parsed = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:bytes length:length] options:0 error:nil];
                        if ([parsed[@"type"] isEqualToString:@"result"]) {
                            [launches removeObjectForKey:process.identifier];
                        }
                    }
                } else if (command == LCLivePlugInCommandError && process.connection == peer) {
                    const char *message = xpc_dictionary_get_string(event, "error");
                    xpc_object_t reply = xpc_dictionary_create_reply(event);
                    if (reply) xpc_connection_send_message(peer, reply);
                    if (process.jitEventHandler) {
                        NSDictionary *result = @{@"type": @"result", @"ok": @NO,
                            @"error": message ? @(message) : @"LivePlugIn failed to launch"};
                        NSData *data = [NSJSONSerialization dataWithJSONObject:result options:0 error:nil];
                        NSString *json = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
                        process.jitEventHandler(@{@"json": json ?: @"{}"});
                        [launches removeObjectForKey:process.identifier];
                    } else {
                        [process failWithError:LCProcessError(message ? @(message) : @"LivePlugIn failed to launch")];
                    }""",
        1, 'LivePlugInServer.m JIT event routing', fail)
    return text


def patch_liveprocess_main_m(text, fail):
    if 'appnextJIT' in text:
        fail('jit: LiveProcess/main.m already patched')
    text = _replace(
        text,
        """#import "../LiveContainer/LCSharedUtils.h\"""",
        """#import "../LiveContainer/LCSharedUtils.h"
#import "AppNextJITRunner.h\"""",
        1, 'LiveProcess/main.m import', fail)
    text = _replace(
        text,
        """    // Check if we received a request to execute a custom payload""",
        """    // AppNext built-in JIT, classic transport: the host launched
    // us with an appnextJIT request and an anonymous NSXPCListener
    // endpoint for progress/result events. This branch must stay
    // ahead of guest-app handling; it never touches selected-app
    // state, bookmarks or HOME.
    NSDictionary *jitRequest = appInfo[@"appnextJIT"];
    if ([jitRequest isKindOfClass:NSDictionary.class]) {
        NSXPCListenerEndpoint *jitEndpoint =
            jitRequest[@"appnextJITEndpoint"];
        NSXPCConnection *jitConnection = nil;
        NSObject<AppNextJITHelperEvents> *jitProxy = nil;
        if (jitEndpoint) {
            jitConnection = [[NSXPCConnection alloc]
                initWithListenerEndpoint:jitEndpoint];
            jitConnection.remoteObjectInterface =
                [NSXPCInterface interfaceWithProtocol:
                    @protocol(AppNextJITHelperEvents)];
            [jitConnection activate];
            jitProxy = [jitConnection remoteObjectProxy];
        }
        int jitRC = AppNextJITRunRequest(jitRequest, ^(NSString *json) {
            [jitProxy jitEvent:json];
        });
        // Give the final event a moment to flush before exiting.
        [NSThread sleepForTimeInterval:0.2];
        [jitConnection invalidate];
        [LiveProcessHandler.extensionContext
            completeRequestReturningItems:nil completionHandler:nil];
        return jitRC;
    }

    // Check if we received a request to execute a custom payload""",
        1, 'LiveProcess/main.m JIT branch', fail)
    return text


def patch_liveplugin_m(text, fail):
    if 'appnextJIT' in text:
        fail('jit: LiveProcess/LivePlugIn.m already patched')
    text = _replace(
        text,
        """#import "../LiveContainer/LCSharedUtils.h\"""",
        """#import "../LiveContainer/LCSharedUtils.h"
#import "AppNextJITRunner.h\"""",
        1, 'LiveProcess/LivePlugIn.m import', fail)
    # Event sender on the existing host connection, next to the
    # existing error reporter.
    text = _replace(
        text,
        """+ (NSString*)retrieveLaunchConfiguration {""",
        """+ (void)sendJITEvent:(NSString *)json {
    if (!hostConnection) return;
    xpc_object_t message = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_int64(message, "cmd",
                             LCLivePlugInCommandJITEvent);
    NSData *data = [json dataUsingEncoding:NSUTF8StringEncoding];
    xpc_dictionary_set_data(message, "payload",
                            data.bytes, data.length);
    dispatch_semaphore_t delivered = dispatch_semaphore_create(0);
    xpc_connection_send_message_with_reply(
        hostConnection, message,
        dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0),
        ^(xpc_object_t reply) { dispatch_semaphore_signal(delivered); });
    // Bounded wait, like reportLivePlugInError: a dead host must
    // not wedge the helper. Progress loss is acceptable; the
    // result event gets the same bound and the host also watches
    // for helper exit.
    dispatch_semaphore_wait(
        delivered,
        dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
}

+ (NSString*)retrieveLaunchConfiguration {""",
        1, 'LiveProcess/LivePlugIn.m JIT event sender', fail)
    text = _replace(
        text,
        """    NSDictionary *appInfo = LivePlugInHandler.retrievedAppInfo;

    configError = LCRunGuestExtension(appInfo, argc, argv, envp, apple);""",
        """    NSDictionary *appInfo = LivePlugInHandler.retrievedAppInfo;

    // AppNext built-in JIT, envelope transport: the host already
    // ran the LivePlugIn server, so the request arrived as the
    // launch configuration instead of classic inputItems userInfo.
    NSDictionary *jitRequest = appInfo[@"appnextJIT"];
    if ([jitRequest isKindOfClass:NSDictionary.class]) {
        int jitRC = AppNextJITRunRequest(jitRequest, ^(NSString *json) {
            [LivePlugInHandler sendJITEvent:json];
        });
        return jitRC;
    }

    configError = LCRunGuestExtension(appInfo, argc, argv, envp, apple);""",
        1, 'LiveProcess/LivePlugIn.m JIT branch', fail)
    return text


def patch_bridging_header(text, fail):
    if 'LivePlugInServer.h' in text:
        fail('jit: bridging header already patched')
    return _replace(
        text,
        '#include "../LiveContainer/FoundationPrivate.h"',
        '#include "../LiveContainer/FoundationPrivate.h"\n'
        '#include "../LiveContainer/LivePlugInSupport/LivePlugInServer.h"',
        1, 'bridging header LivePlugInServer', fail)


def patch_pbxproj(text, fail):
    for object_id in (_ID_FILE_REF, _ID_BUILD_WEAK, _ID_BUILD_EMBED):
        if object_id in text:
            fail(f'jit: pbxproj already contains {object_id}')
    if 'StikJIT.xcframework' in text:
        fail('jit: pbxproj already mentions StikJIT.xcframework; '
             'upstream drift?')
    # Build files: weak link for LiveProcess, embed for the host.
    text = _replace(
        text,
        '/* End PBXBuildFile section */',
        f'\t\t{_ID_BUILD_WEAK} /* StikJIT.xcframework in Frameworks */ = '
        f'{{isa = PBXBuildFile; fileRef = {_ID_FILE_REF} '
        f'/* StikJIT.xcframework */; settings = '
        f'{{ATTRIBUTES = (Weak, ); }}; }};\n'
        f'\t\t{_ID_BUILD_EMBED} /* StikJIT.xcframework in Embed '
        f'Frameworks */ = {{isa = PBXBuildFile; fileRef = '
        f'{_ID_FILE_REF} /* StikJIT.xcframework */; settings = '
        f'{{ATTRIBUTES = (CodeSignOnCopy, RemoveHeadersOnCopy, ); }}; }};\n'
        '/* End PBXBuildFile section */',
        1, 'pbxproj build files', fail)
    # File reference, in the Frameworks group.
    text = _replace(
        text,
        '/* End PBXFileReference section */',
        f'\t\t{_ID_FILE_REF} /* StikJIT.xcframework */ = '
        f'{{isa = PBXFileReference; lastKnownFileType = '
        f'wrapper.xcframework; name = StikJIT.xcframework; '
        f'path = Dependencies/StikJIT.xcframework; '
        f'sourceTree = "<group>"; }};\n'
        '/* End PBXFileReference section */',
        1, 'pbxproj file reference', fail)
    text = _replace(
        text,
        '\t\t\t\tE1946AD63041BFDD005CBEDD /* IOKit.framework */,\n',
        '\t\t\t\tE1946AD63041BFDD005CBEDD /* IOKit.framework */,\n'
        f'\t\t\t\t{_ID_FILE_REF} /* StikJIT.xcframework */,\n',
        1, 'pbxproj Frameworks group', fail)
    # LiveProcess Frameworks phase: weak-link StikJIT. The appex
    # deployment target stays 15.0; the framework (17.4+) is only
    # touched behind availability checks.
    text = _replace(
        text,
        """\t\tE1292AE22DCA3A660065E12D /* Frameworks */ = {
\t\t\tisa = PBXFrameworksBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
\t\t\t\tE1292C052DCA3EF00065E12D /* LiveContainerShared.framework in Frameworks */,
\t\t\t);""",
        f"""\t\tE1292AE22DCA3A660065E12D /* Frameworks */ = {{
\t\t\tisa = PBXFrameworksBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
\t\t\t\tE1292C052DCA3EF00065E12D /* LiveContainerShared.framework in Frameworks */,
\t\t\t\t{_ID_BUILD_WEAK} /* StikJIT.xcframework in Frameworks */,
\t\t\t);""",
        1, 'pbxproj LiveProcess frameworks phase', fail)
    # Host Embed Frameworks phase: the framework physically lives
    # in the host app's Frameworks/ (signed with the app, resolved
    # by the appex through @executable_path/../../Frameworks).
    # The host binary does not link it.
    text = _replace(
        text,
        '\t\t\t\t17413FBC2D9C0BAE00F3F928 /* LiveContainerSwiftUI.framework in Embed Frameworks */,\n',
        '\t\t\t\t17413FBC2D9C0BAE00F3F928 /* LiveContainerSwiftUI.framework in Embed Frameworks */,\n'
        f'\t\t\t\t{_ID_BUILD_EMBED} /* StikJIT.xcframework in Embed Frameworks */,\n',
        1, 'pbxproj host embed frameworks phase', fail)
    return text


def patch_jit_enabler_type(text, fail):
    # New JIT enabler choice: AppNext built-in StikJIT. Raw values
    # of existing cases are stored in app-group defaults, so the
    # new case appends at 7 and nothing is renumbered.
    if 'AppNextBuiltIn' in text:
        fail('jit: LCSettingsView.swift already patched')
    text = _replace(
        text,
        "    case StosDebugLC = 6\n",
        "    case StosDebugLC = 6\n"
        "    case AppNextBuiltIn = 7\n",
        1, 'LCSettingsView JITEnablerType case', fail)
    text = _replace(
        text,
        '        case .SideJITServer: "SideJITServer/JITStreamer 2.0"\n',
        '        case .SideJITServer: "SideJITServer/JITStreamer 2.0"\n'
        '        case .AppNextBuiltIn: "AppNext内蔵JIT"\n',
        1, 'LCSettingsView JITEnablerType displayName', fail)
    return text


def patch_ask_for_jit(text, fail):
    # Guest-launch JIT acquisition through the built-in helper.
    # Timing is the fix for the 2026-12-13 device video: on TXM
    # hardware the script only completes while a guest JIT
    # allocator is starting and answering the brk protocol, so
    # the helper must start here, right before the guest, with
    # the guest's own JIT launch script -- not standalone against
    # the idle host.
    if 'AppNextBuiltIn' in text:
        fail('jit: LCUtilsExtensions.swift already patched')
    text = _replace(
        text,
        "        if(jitEnabler == .SideJITServer){",
        """        if jitEnabler == .AppNextBuiltIn {
            await AppNextJITCoordinator.shared.runForGuest(
                scriptBase64: script, appName: appName)
            onServerMessage?("AppNext内蔵JITで接続しています。デバッガ接続後にアプリが起動します。")
            return false
        } else if(jitEnabler == .SideJITServer){""",
        1, 'LCUtilsExtensions askForJIT built-in branch', fail)
    return text


def patch_jit_launch_modal(text, fail):
    # In-process guest launch: auto-confirm the JIT waiting modal
    # once the built-in helper is attached and its script is
    # waiting, so the guest starts while the script can still
    # answer its brk calls (no manual tap timing). Multitask
    # guests get the helper targeted at their LiveProcess PID.
    if 'AppNextBuiltIn' in text or 'runForGuest' in text:
        fail('jit: LCAppListView.swift already patched')
    # 2026-12-17実機: JITセッション不成立時に待機ダイアログが
    # 無期限に残り、ゲストが起動しなかった。失敗をダイアログへ
    # 出し、60秒で時間切れ案内（JITを待たずに起動／やめる）を
    # 出す。StikDebugイネーブラーでも同じ監視を回し、外部経路で
    # デバッガ接続したら自動フラグを立てる。
    text = _replace(
        text,
        "        guard let result = await jitAlert.open(), result else {",
        """        Task {
            var failureShown = false
            var timeoutShown = false
            var modalSeen = false
            for tick in 0..<720 {
                let state = await MainActor.run { () -> (Bool, Bool, String, Bool) in
                    let coordinator = AppNextJITCoordinator.shared
                    return (jitAlert.show,
                            coordinator.sessionEnabled
                                || (coordinator.running
                                    && AppNextJITCoordinator.isDebugged),
                            coordinator.running
                                ? "" : coordinator.lastFailure,
                            AppNextJITCoordinator.isDebugged)
                }
                if state.0 {
                    modalSeen = true
                } else if modalSeen || tick > 20 {
                    return
                } else {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    continue
                }
                let enabler = LCUtils.appGroupUserDefault
                    .integer(forKey: "LCJITEnablerType")
                if enabler == 7 && state.1 {
                    await MainActor.run { jitAlert.close(result: true) }
                    return
                }
                if enabler != 7 && state.3 {
                    await MainActor.run {
                        AppNextJITCoordinator.shared
                            .noteExternalJITSuccess()
                    }
                    return
                }
                if enabler == 7 && !failureShown
                    && !state.2.isEmpty {
                    failureShown = true
                    await MainActor.run {
                        self.jitLog += "⚠️ JIT取得に失敗しました: "
                            + state.2
                            + "\\n下の「JITを待たずに起動」で"
                            + "JITなし起動、「やめる」で中止できます。\\n"
                    }
                }
                if tick == 120 && !timeoutShown {
                    timeoutShown = true
                    await MainActor.run {
                        self.jitLog += "⏰ 60秒待ってもJITが成立"
                            + "しませんでした。StikDebug側が進んで"
                            + "いない場合は、下の「JITを待たずに"
                            + "起動」でJITなし起動するか、「やめる」"
                            + "で中止して設定→JIT有効化の診断ログを"
                            + "確認してください。\\n"
                    }
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        guard let result = await jitAlert.open(), result else {""",
        1, 'LCAppListView jitLaunch auto-confirm', fail)
    # Modal escape buttons (launch without waiting / abort), so a
    # failed or stuck JIT session never blocks the guest forever.
    text = _replace(
        text,
        """                    HStack {
                        Text(jitLog)""",
        """                    VStack(spacing: 8) {
                        Button {
                            jitAlert.close(result: true)
                        } label: {
                            Text("JITを待たずに起動")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        Button(role: .cancel) {
                            jitAlert.close(result: false)
                        } label: {
                            Text("やめる（起動しない）")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(.vertical)
                    HStack {
                        Text(jitLog)""",
        1, 'LCAppListView JIT modal escape buttons', fail)
    text = _replace(
        text,
        """    func jitLaunch(withPID pid: Int, withScript script: String? = nil, appName: String) async {
        await MainActor.run {""",
        """    func jitLaunch(withPID pid: Int, withScript script: String? = nil, appName: String) async {
        await MainActor.run {
            if LCUtils.appGroupUserDefault.integer(forKey: "LCJITEnablerType") == 7 {
                AppNextJITCoordinator.shared.runForGuest(
                    scriptBase64: script, appName: appName,
                    targetPID: pid_t(pid))
                return
            }""",
        1, 'LCAppListView jitLaunch withPID built-in branch', fail)
    return text


def patch_auto_guest_jit(text, fail):
    # Guests whose per-app 「JITで起動」 is ON (isJITNeeded in
    # LCAppInfo.plist: explicit toggle ON, or shipped that way
    # like Kernarium) launch with JIT automatically, with no
    # script menu. A guest that was never turned ON -- notably
    # a freshly installed IPA on first launch -- launches
    # normally with no JIT menu (2026-12-19: 「初起動でJIT有効化
    # オプションONにしてなくてもJITメニューでる」). The old
    # global auto flag forced every unset guest into JIT launch
    # (and wrote isJITNeeded=true back), which is exactly that
    # menu; it no longer decides guest launches. Built-in
    # guests (store / StikDebug, bundleIdOverride set) stay
    # excluded from the diagnostic/write-back below.
    #
    # Explicit per-app OFF wins over every automatic path
    # (2026-12-17 video: YouTube's 「JITで起動」 was turned OFF
    # by hand, yet the global auto flag forced JIT on the next
    # launch and saved isJITNeeded=true again, so the toggle
    # flipped back ON and the guest black-screened). The toggle
    # now records AppNextJITExplicitOff in the guest's
    # LCAppInfo.plist; the launch decision excludes such guests
    # from the global auto flag and never writes isJITNeeded
    # back. Turning the toggle ON clears the explicit OFF.
    # A deep-link jit=true/false (forceJIT) still wins for that
    # one launch, without rewriting the saved setting.
    #
    # 1.5.8: a guest carrying its own injection (frida-gadget /
    # h5frida / H5GG in Frameworks/) exited ~30s after launch
    # with nothing turned on (2026-12-19). Such guests are
    # detected at launch, cached in LCAppInfo, kept out of
    # automatic JIT (a past automatic isJITNeeded=true is
    # migrated off unless the toggle was explicitly turned
    # ON, recorded as AppNextJITExplicitOn), and prefer
    # multitask launch so they do not inherit this host's
    # debugger attachment. The launch is recorded through
    # AppNextJITCoordinator.noteGuestLaunch for diagnosis.
    #
    # 1.5.9 (still crashing, and no diagnostic log at all):
    # the 1.5.8 record was queued on the main queue and
    # written from a detached task, so it never landed.
    # Now: detection also runs in LCAppModel.init (list
    # display rescan for already-installed guests, applying
    # the JIT migration + minimal-footprint settings before
    # any launch), multitask is forced for detected guests
    # (classic mode / per-app OFF / explicit parameter no
    # longer fall back to in-process; the override is noted
    # in the launch record), detected guests get the
    # minimal footprint (dontInjectTweakLoader +
    # dontLoadTweakLoader so neither TweakLoader's
    # non-essential hooks nor SideStoreSupport load, and
    # hideLiveContainer so the dyld image list shows the
    # guest's own images), a pre-launch port-27042 conflict
    # stops the launch with guidance, and the launch record
    # is written synchronously before the guest starts.
    if 'AppNextJITExplicitOff' in text:
        fail('jit: LCAppModel.swift already patched')
    text = _replace(
        text,
        "    @Published var uiIsJITNeeded : Bool {\n"
        "        didSet {\n"
        "            appInfo.isJITNeeded = uiIsJITNeeded\n"
        "        }\n"
        "    }\n",
        "    @Published var uiIsJITNeeded : Bool {\n"
        "        didSet {\n"
        "            appInfo.isJITNeeded = uiIsJITNeeded\n"
        "            // 明示OFFは自動JITより優先する（自動でONに"
        "戻さない）。\n"
        "            appInfo.info().setValue(\n"
        "                NSNumber(value: !uiIsJITNeeded),\n"
        "                forKey: \"AppNextJITExplicitOff\")\n"
        "            appInfo.info().setValue(\n"
        "                NSNumber(value: uiIsJITNeeded),\n"
        "                forKey: \"AppNextJITExplicitOn\")\n"
        "            appInfo.save()\n"
        "        }\n"
        "    }\n",
        1, 'LCAppModel JIT explicit off toggle', fail)
    # 1.5.9: rescan already-installed guests when the list
    # model is built, so detection / JIT migration /
    # minimal-footprint settings are in place before the
    # first launch under the new version (not only for
    # freshly installed guests). Frameworks/ listing only.
    text = _replace(
        text,
        "        for container in uiContainers {\n",
        "        // 既存注入ゲストの再スキャン（一覧表示時）。\n"
        "        // 検出したら自動JIT移行と最小フットプリント\n"
        "        // （非必須フックを読み込まない設定）を先に適用する。\n"
        "        do {\n"
        "            let frameworksPath = (appInfo.bundlePath()\n"
        "                as NSString).appendingPathComponent(\n"
        "                    \"Frameworks\")\n"
        "            let entries = (try? FileManager.default\n"
        "                .contentsOfDirectory(\n"
        "                    atPath: frameworksPath)) ?? []\n"
        "            let injectionNames = entries.filter { entry in\n"
        "                let lower = entry.lowercased()\n"
        "                return lower.hasPrefix(\"frida-gadget\")\n"
        "                    || lower.hasPrefix(\"h5frida\")\n"
        "                    || lower.hasPrefix(\"h5gg\")\n"
        "            }.sorted()\n"
        "            if !injectionNames.isEmpty {\n"
        "                appInfo.info().setValue(\n"
        "                    NSNumber(value: true),\n"
        "                    forKey: \"AppNextExistingInjection\")\n"
        "                appInfo.info().setValue(\n"
        "                    injectionNames,\n"
        "                    forKey: \"AppNextExistingInjectionNames\")\n"
        "                let explicitOn = (appInfo.info()\n"
        "                    [\"AppNextJITExplicitOn\"] as? Bool)\n"
        "                    ?? false\n"
        "                if appInfo.isJITNeeded && !explicitOn\n"
        "                    && !appInfo.is32bit {\n"
        "                    appInfo.isJITNeeded = false\n"
        "                    self.uiIsJITNeeded = false\n"
        "                    appInfo.info().setValue(\n"
        "                        NSNumber(value: true),\n"
        "                        forKey: \"AppNextJITExplicitOff\")\n"
        "                }\n"
        "                if !appInfo.dontInjectTweakLoader {\n"
        "                    appInfo.dontInjectTweakLoader = true\n"
        "                    self.uiDontInjectTweakLoader = true\n"
        "                }\n"
        "                if !appInfo.dontLoadTweakLoader {\n"
        "                    appInfo.dontLoadTweakLoader = true\n"
        "                    self.uiDontLoadTweakLoader = true\n"
        "                }\n"
        "                if !appInfo.hideLiveContainer {\n"
        "                    appInfo.hideLiveContainer = true\n"
        "                    self.uiHideLiveContainer = true\n"
        "                }\n"
        "                appInfo.save()\n"
        "            }\n"
        "        }\n"
        "        for container in uiContainers {\n",
        1, 'LCAppModel existing injection rescan', fail)
    text = _replace(
        text,
        "        let multitask = classicMode == 0 ? "
        "(multitask ?? shouldLaunchInMultitaskMode) : false\n",
        "        let appNextMultitaskParam = multitask\n"
        "        var multitask = classicMode == 0 ? "
        "(appNextMultitaskParam ?? shouldLaunchInMultitaskMode)"
        " : false\n"
        "        // 既存注入（frida-gadget / h5frida / H5GG）の検出。\n"
        "        let appNextInjectionNames: [String] = {\n"
        "            let frameworksPath = (appInfo.bundlePath()"
        " as NSString).appendingPathComponent(\"Frameworks\")\n"
        "            let entries = (try? FileManager.default"
        ".contentsOfDirectory(atPath: frameworksPath)) ?? []\n"
        "            return entries.filter { entry in\n"
        "                let lower = entry.lowercased()\n"
        "                return lower.hasPrefix(\"frida-gadget\")\n"
        "                    || lower.hasPrefix(\"h5frida\")\n"
        "                    || lower.hasPrefix(\"h5gg\")\n"
        "            }.sorted()\n"
        "        }()\n"
        "        let appNextHasExistingInjection =\n"
        "            !appNextInjectionNames.isEmpty\n"
        "        var appNextLaunchModeNote = \"\"\n"
        "        if bundleIdOverride == nil {\n"
        "            appInfo.info().setValue(\n"
        "                NSNumber(value: appNextHasExistingInjection),\n"
        "                forKey: \"AppNextExistingInjection\")\n"
        "            appInfo.info().setValue(\n"
        "                appNextInjectionNames,\n"
        "                forKey: \"AppNextExistingInjectionNames\")\n"
        "            if appNextHasExistingInjection {\n"
        "                // 最小フットプリント: 非必須フック\n"
        "                // （通知転送・URL/シーン・ファイル選択・\n"
        "                // ブランド置換等）を読み込まず、dyldの\n"
        "                // イメージ一覧はゲスト自身のものにする。\n"
        "                if !appInfo.dontInjectTweakLoader {\n"
        "                    appInfo.dontInjectTweakLoader = true\n"
        "                }\n"
        "                if !appInfo.dontLoadTweakLoader {\n"
        "                    appInfo.dontLoadTweakLoader = true\n"
        "                }\n"
        "                if !appInfo.hideLiveContainer {\n"
        "                    appInfo.hideLiveContainer = true\n"
        "                }\n"
        "            }\n"
        "            // ブートストラップ側が読む前に必ず保存する\n"
        "            // （1.5.8は保存されず検出が伝わらない場合があった）。\n"
        "            appInfo.save()\n"
        "        }\n"
        "        // 既存注入ゲストは、デバッガ接続を引き継ぐ\n"
        "        // インプロセス起動を避けてマルチタスクを強制する\n"
        "        // （クラシックモード・アプリ別OFF・明示指定でも\n"
        "        // 上書きし、理由は起動記録に残す）。\n"
        "        if appNextHasExistingInjection && !appInfo.is32bit {\n"
        "            if #available(iOS 16.0, *) {\n"
        "                if !multitask {\n"
        "                    appNextLaunchModeNote =\n"
        "                        \"既存注入のためマルチタスク強制\"\n"
        "                        + (classicMode != 0\n"
        "                            ? \"（クラシック指定を上書き）\"\n"
        "                            : appNextMultitaskParam == false\n"
        "                            ? \"（明示指定を上書き）\"\n"
        "                            : uiIsMultitaskModeSpecificed == .no\n"
        "                            ? \"（アプリ別OFFを上書き）\" : \"\")\n"
        "                }\n"
        "                multitask = true\n"
        "            }\n"
        "        }\n",
        1, 'LCAppModel existing injection detection', fail)
    # 1.5.9: an already-running multitask window is brought to
    # front without reaching the launch record below; log that
    # synchronously too. And if port 27042 already answers for
    # a detected guest (leftover guest), stop before launch
    # with guidance instead of letting frida's
    # on_port_conflict=fail kill the new guest ~30s in.
    text = _replace(
        text,
        "            if await bringExistingMultitaskWindowIfNeeded"
        "(dataUUID: currentDataFolder, urlScheme: urlStr) {\n"
        "                return\n"
        "            }\n",
        "            if await bringExistingMultitaskWindowIfNeeded"
        "(dataUUID: currentDataFolder, urlScheme: urlStr) {\n"
        "                if bundleIdOverride == nil {\n"
        "                    AppNextJITCoordinator"
        ".appendDiagnosticSync(\n"
        "                        \"ゲスト起動記録 \"\n"
        "                        + (appInfo.displayName() ?? \"アプリ\")\n"
        "                        + \": 既存のマルチタスクウィンドウを\"\n"
        "                        + \"前面化（新規起動なし） / 既存注入=\"\n"
        "                        + (appNextInjectionNames.isEmpty\n"
        "                            ? \"なし\"\n"
        "                            : appNextInjectionNames\n"
        "                                .joined(separator: \", \")))\n"
        "                }\n"
        "                return\n"
        "            }\n",
        1, 'LCAppModel existing window log', fail)
    text = _replace(
        text,
        "        // this is rerouted to bringing app to front, "
        "so not needed here?\n",
        "        if appNextHasExistingInjection\n"
        "            && bundleIdOverride == nil\n"
        "            && AppNextJITCoordinator.port27042Responds() {\n"
        "            AppNextJITCoordinator.appendDiagnosticSync(\n"
        "                \"ゲスト起動中止 \"\n"
        "                + (appInfo.displayName() ?? \"アプリ\")\n"
        "                + \": 起動前ポート27042応答あり\"\n"
        "                + \"（前回ゲスト残存の疑い）\")\n"
        "            throw \"前回のゲストが残っている可能性が\"\n"
        "                + \"あります。マルチタスク画面でこのアプリを\"\n"
        "                + \"完全に終了してから、もう一度起動して\"\n"
        "                + \"ください。\"\n"
        "        }\n"
        "        // this is rerouted to bringing app to front, "
        "so not needed here?\n",
        1, 'LCAppModel port conflict guard', fail)
    return _replace(
        text,
        "        var jitNeeded = appInfo.isJITNeeded || appInfo.is32bit\n",
        "        var jitNeeded = appInfo.isJITNeeded || appInfo.is32bit\n"
        "        let appNextJITExplicitOff =\n"
        "            (appInfo.info()[\"AppNextJITExplicitOff\"]"
        " as? Bool) ?? false\n"
        "        let appNextJITExplicitOn =\n"
        "            (appInfo.info()[\"AppNextJITExplicitOn\"]"
        " as? Bool) ?? false\n"
        "        var appNextJITReason = appInfo.isJITNeeded\n"
        "            ? (appNextJITExplicitOn ? \"明示ON\" : \"アプリ設定ON\")\n"
        "            : \"通常（JITオプション未設定のためメニューなし）\"\n"
        "        if appNextJITExplicitOff && !appInfo.is32bit {\n"
        "            jitNeeded = false\n"
        "            appNextJITReason = \"明示OFF\"\n"
        "        }\n"
        "        // 既存注入ゲストは自動JITの対象外。過去の自動JITで\n"
        "        // 書かれたisJITNeeded=trueは、明示ONでなければ\n"
        "        // 自動由来とみなして解除する（移行）。\n"
        "        if appNextHasExistingInjection\n"
        "            && !appNextJITExplicitOn && !appInfo.is32bit\n"
        "            && forceJIT != true {\n"
        "            if appInfo.isJITNeeded {\n"
        "                appInfo.isJITNeeded = false\n"
        "                appInfo.info().setValue(\n"
        "                    NSNumber(value: true),\n"
        "                    forKey: \"AppNextJITExplicitOff\")\n"
        "                appNextJITReason = \"既存注入のため自動JITなし\"\n"
        "                    + \"（過去の自動設定を解除）\"\n"
        "            } else {\n"
        "                appNextJITReason = \"既存注入のため自動JITなし\"\n"
        "            }\n"
        "            jitNeeded = false\n"
        "            appInfo.save()\n"
        "        }\n"
        # 一度JITで起動したアプリは次回から自動でJIT起動
        # (2026-12-17)。従来の自動フラグは内蔵JITの成功時だけ
        # 立ち、StikDebug経由や手動「JITで起動」では立たなかった
        # ため、ゲスト単位でも保持する。明示OFFのゲストには
        # 書き戻さない。
        "        if jitNeeded && bundleIdOverride == nil\n"
        "            && !appNextJITExplicitOff\n"
        "            && !appNextHasExistingInjection {\n"
        "            if !appInfo.isJITNeeded {\n"
        "                appInfo.isJITNeeded = true\n"
        "                appInfo.save()\n"
        "            }\n"
        # 全体自動フラグは試行開始では立てない（失敗した1回で
        # 全ゲストがJIT待ちになるため）。成功時（coordinator
        # finish）かCS_DEBUGGED検知でだけ立てる。
        "        }\n"
        "        if let forceJIT {\n"
        "            appNextJITReason = forceJIT"
        " ? \"指定ON\" : \"指定OFF\"\n"
        "        }\n"
        "        if bundleIdOverride == nil {\n"
        "            let appNextGuestName =\n"
        "                appInfo.displayName() ?? \"アプリ\"\n"
        "            let appNextJITLogLine = \"JIT判定 \"\n"
        "                + appNextGuestName + \": \"\n"
        "                + appNextJITReason\n"
        "            let appNextInjectionText =\n"
        "                appNextInjectionNames.isEmpty\n"
        "                ? \"なし\"\n"
        "                : appNextInjectionNames"
        ".joined(separator: \", \")\n"
        "            let appNextEffectiveJIT = forceJIT ?? jitNeeded\n"
        "            // 同期で記録してからゲストを起動する\n"
        "            // （非同期だとブートストラップに追い越されて\n"
        "            // ログが残らない。1.5.8の「ログなし」対策）。\n"
        "            AppNextJITCoordinator.appendDiagnosticSync(\n"
        "                appNextJITLogLine)\n"
        "            AppNextJITCoordinator.noteGuestLaunchSync(\n"
        "                name: appNextGuestName,\n"
        "                reason: appNextJITReason,\n"
        "                injection: appNextInjectionText,\n"
        "                multitask: multitask,\n"
        "                jit: appNextEffectiveJIT,\n"
        "                modeNote: appNextLaunchModeNote)\n"
        "        }\n",
        1, 'LCAppModel auto guest JIT', fail)


def step_jit(tree, jithelper_dir, xcframework, fail, log):
    """Apply the built-in StikJIT integration to an upstream tree."""
    if not jithelper_dir or not os.path.isdir(jithelper_dir):
        fail('--jithelper is required (appnext/jithelper)')
    if not xcframework or not os.path.isdir(xcframework):
        fail('--stikjit-xcframework is required '
             '(workflow fetches the pinned release asset)')
    for rel in ('ios-arm64/StikJIT.framework/StikJIT',
                'ios-arm64/StikJIT.framework/Info.plist',
                'ios-arm64/StikJIT.framework/universal.js'):
        if not os.path.isfile(os.path.join(xcframework, rel)):
            fail(f'StikJIT.xcframework missing {rel}')

    # Helper sources into LiveProcess/ (synchronized group).
    dest = os.path.join(tree, 'LiveProcess')
    for name in ('AppNextJITHelper.swift', 'AppNextJITRunner.h',
                 'AppNextJITRunner.m'):
        src = os.path.join(jithelper_dir, name)
        if not os.path.isfile(src):
            fail(f'jithelper source missing: {src}')
        shutil.copyfile(src, os.path.join(dest, name))
    log('  jit: helper sources installed into LiveProcess/')

    # Pinned framework into Dependencies/ (pbxproj path above).
    deps = os.path.join(tree, 'Dependencies')
    os.makedirs(deps, exist_ok=True)
    target = os.path.join(deps, 'StikJIT.xcframework')
    if os.path.exists(target):
        shutil.rmtree(target)
    shutil.copytree(xcframework, target, symlinks=True)
    log('  jit: StikJIT.xcframework installed into Dependencies/')

    # LiveProcess gains its first Swift file; pin the language
    # version in its xcconfig instead of touching both configs.
    xcconfig = os.path.join(tree, 'xcconfigs', 'LiveProcess.xcconfig')
    text = open(xcconfig, encoding='utf-8').read()
    if 'SWIFT_VERSION' in text:
        fail('jit: LiveProcess.xcconfig already sets SWIFT_VERSION')
    with open(xcconfig, 'a', encoding='utf-8') as f:
        f.write('\n// AppNext built-in JIT helper (Swift in LiveProcess)\n'
                'SWIFT_VERSION = 5.0\n')
    log('  jit: LiveProcess SWIFT_VERSION pinned')

    edits = [
        (os.path.join(tree, 'LiveContainer', 'LivePlugInSupport',
                      'LivePlugInServer.h'),
         patch_liveplugin_server_h, 'LivePlugInServer.h'),
        (os.path.join(tree, 'LiveContainer', 'LivePlugInSupport',
                      'LivePlugInServer.m'),
         patch_liveplugin_server_m, 'LivePlugInServer.m'),
        (os.path.join(tree, 'LiveProcess', 'main.m'),
         patch_liveprocess_main_m, 'LiveProcess/main.m'),
        (os.path.join(tree, 'LiveProcess', 'LivePlugIn.m'),
         patch_liveplugin_m, 'LiveProcess/LivePlugIn.m'),
        (os.path.join(tree, 'LiveContainerSwiftUI',
                      'LiveContainerSwiftUI-Bridging-Header.h'),
         patch_bridging_header, 'bridging header'),
        (os.path.join(tree, 'LiveContainerSwiftUI', 'Views',
                      'Settings', 'LCSettingsView.swift'),
         patch_jit_enabler_type, 'LCSettingsView.swift'),
        (os.path.join(tree, 'LiveContainerSwiftUI', 'Utilities',
                      'LCUtilsExtensions.swift'),
         patch_ask_for_jit, 'LCUtilsExtensions.swift'),
        (os.path.join(tree, 'LiveContainerSwiftUI', 'Views',
                      'AppList', 'LCAppListView.swift'),
         patch_jit_launch_modal, 'LCAppListView.swift'),
        (os.path.join(tree, 'LiveContainerSwiftUI', 'Models',
                      'LCAppModel.swift'),
         patch_auto_guest_jit, 'LCAppModel.swift'),
        (os.path.join(tree, 'LiveContainer.xcodeproj',
                      'project.pbxproj'),
         patch_pbxproj, 'project.pbxproj'),
    ]
    for path, patch, label in edits:
        text = open(path, encoding='utf-8').read()
        open(path, 'w', encoding='utf-8').write(patch(text, fail))
        log(f'  jit: {label} patched')
    log('  jit: built-in StikJIT wired into LiveProcess '
        '(weak link, host-embedded, no new App ID)')
