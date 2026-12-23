#import "YapObjCException.h"

NSErrorDomain const YapObjCExceptionDomain = @"com.yap-dictate.objc-exception";
NSErrorUserInfoKey const YapObjCExceptionNameKey = @"YapObjCExceptionName";

BOOL YapTryObjC(void (NS_NOESCAPE ^block)(void), NSError **outError) {
    @try {
        block();
        return YES;
    } @catch (NSException *exception) {
        if (outError != NULL) {
            NSString *name = exception.name ?: @"NSException";
            *outError = [NSError errorWithDomain:YapObjCExceptionDomain
                                            code:1
                                        userInfo:@{
                                            NSLocalizedDescriptionKey : exception.reason ?: name,
                                            YapObjCExceptionNameKey : name,
                                        }];
        }
        return NO;
    }
}
