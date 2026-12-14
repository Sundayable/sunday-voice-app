#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Runs an Objective-C block (such as AVAudioEngine graph mutations) and converts
/// any NSException into an NSError so Swift callers can recover instead of aborting.
BOOL SVAudioTryCatch(void (NS_NOESCAPE ^block)(void), NSError * _Nullable * _Nullable error);

NS_ASSUME_NONNULL_END
