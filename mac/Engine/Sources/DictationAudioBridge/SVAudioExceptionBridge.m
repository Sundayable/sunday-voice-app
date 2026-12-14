#import "SVAudioExceptionBridge.h"

BOOL SVAudioTryCatch(void (NS_NOESCAPE ^block)(void), NSError * _Nullable * _Nullable error) {
    @try {
        block();
        return YES;
    } @catch (NSException *exception) {
        if (error) {
            NSString *name = exception.name ?: @"NSException";
            NSString *reason = exception.reason ?: @"Unknown Objective-C exception";
            *error = [NSError errorWithDomain:@"DictationAudioException"
                                         code:1
                                     userInfo:@{
                                         NSLocalizedDescriptionKey: [NSString stringWithFormat:@"%@: %@", name, reason],
                                         @"exceptionName": name,
                                     }];
        }
        return NO;
    }
}
