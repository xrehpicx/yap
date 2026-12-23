#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// The domain of an error made from an Objective-C exception. Its description is the reason the
/// exception gave, and `YapObjCExceptionNameKey` its name.
FOUNDATION_EXPORT NSErrorDomain const YapObjCExceptionDomain;
FOUNDATION_EXPORT NSErrorUserInfoKey const YapObjCExceptionNameKey;

/// Runs `block` and returns YES. Returns NO, with the exception as an error, when it raised one:
/// Swift cannot catch those, and AVFAudio raises them for a format the hardware has just left.
///
/// What the block was in the middle of is not undone, and what it held may leak. For single calls
/// into a framework, not for code of Yap's own.
FOUNDATION_EXPORT BOOL YapTryObjC(
    void (NS_NOESCAPE ^block)(void), NSError *_Nullable __autoreleasing *_Nullable outError);

NS_ASSUME_NONNULL_END
