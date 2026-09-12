// Swift cannot catch Objective-C exceptions; an NSException thrown by an
// AVFoundation call unwinds straight past every Swift `catch` and aborts the
// process. This shim runs a block inside an ObjC @try and hands the exception
// back as a plain string. Built by build.sh and linked into audiotap.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Runs `block`. Returns nil on success, or "<name>: <reason>" if it threw.
NSString *_Nullable AudioTapObjCTry(void (^block)(void));

NS_ASSUME_NONNULL_END
