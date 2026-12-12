// AppNextJITRunner.m
// See AppNextJITRunner.h. The actual StikJIT calls live in
// AppNextJITHelper.swift behind the C entry point AppNextJITRun;
// this file only marshals the request dictionary to JSON and
// forwards progress/result events to the host transport.

#import "AppNextJITRunner.h"
#include <stdlib.h>
#include <string.h>

extern char *AppNextJITRun(const char *requestJSON,
                           void (*progress)(const char *json));

// AppNextJITRun's progress callback is a plain C function pointer,
// so the current event block travels through a static. Runs are
// serialized with a lock: one JIT operation at a time, ever.
static void (^currentEventBlock)(NSString *) = nil;

static void AppNextJITProgressTrampoline(const char *json) {
    if (!json || !currentEventBlock) return;
    currentEventBlock([NSString stringWithUTF8String:json]);
}

static NSString *AppNextJSONString(NSDictionary *object) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:object
                                                   options:0
                                                     error:nil];
    if (!data) return @"{\"type\":\"result\",\"ok\":false,"
                      @"\"error\":\"event encode failed\"}";
    return [[NSString alloc] initWithData:data
                                 encoding:NSUTF8StringEncoding];
}

int AppNextJITRunRequest(NSDictionary *request,
                         void (^event)(NSString *json)) {
    static NSLock *runLock = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ runLock = [NSLock new]; });
    [runLock lock];

    NSMutableDictionary *wire = [NSMutableDictionary dictionary];
    wire[@"command"] = request[@"command"] ?: @"";
    if (request[@"targetPID"]) wire[@"targetPID"] = request[@"targetPID"];
    wire[@"forceScript"] = request[@"forceScript"] ?: @NO;
    NSData *pairingData = request[@"pairingData"];
    if ([pairingData isKindOfClass:NSData.class] && pairingData.length) {
        // The pairing file is a secret: base64 only for the JSON
        // hop into Swift, never logged here or there.
        wire[@"pairingDataBase64"] =
            [pairingData base64EncodedStringWithOptions:0];
    }

    NSData *requestData = [NSJSONSerialization dataWithJSONObject:wire
                                                          options:0
                                                            error:nil];
    NSString *requestJSON = requestData
        ? [[NSString alloc] initWithData:requestData
                                encoding:NSUTF8StringEncoding]
        : @"{}";

    currentEventBlock = event;
    char *resultCString =
        AppNextJITRun(requestJSON.UTF8String,
                      AppNextJITProgressTrampoline);
    currentEventBlock = nil;

    NSDictionary *result = nil;
    if (resultCString) {
        NSData *resultData = [NSData dataWithBytes:resultCString
                                            length:strlen(resultCString)];
        free(resultCString);
        result = [NSJSONSerialization JSONObjectWithData:resultData
                                                 options:0
                                                   error:nil];
    }
    if (![result isKindOfClass:NSDictionary.class]) {
        result = @{@"ok": @NO, @"error": @"ヘルパーが結果を返しませんでした"};
    }
    NSMutableDictionary *resultEvent = [result mutableCopy];
    resultEvent[@"type"] = @"result";
    event(AppNextJSONString(resultEvent));

    int rc = [result[@"ok"] boolValue] ? 0 : 1;
    [runLock unlock];
    return rc;
}
