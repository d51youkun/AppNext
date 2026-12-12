// AppNextJITRunner.h
// Shared entry for the built-in StikJIT helper inside LiveProcess.
// Both LiveProcess entry paths (classic NSExtension userInfo in
// main.m and the LivePlugIn launch-configuration envelope in
// LivePlugIn.m) funnel into this runner; only the event transport
// differs. Copied into LiveProcess/ by transform.py.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// request: {command, targetPID, pairingData (NSData), forceScript}
/// event: called with one JSON string per progress/result event.
///        Result is always the last event: {"type":"result",...}.
/// Blocks the calling thread until the operation finishes.
/// Returns 0 when the helper reported ok, 1 otherwise.
int AppNextJITRunRequest(NSDictionary *request,
                         void (^event)(NSString *json));

NS_ASSUME_NONNULL_END
