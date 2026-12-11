#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Runs `block` and returns NO, filling `error`, if it raises an Objective-C
/// exception. Swift cannot catch NSException: one thrown through Swift code
/// skips its `defer` blocks, so a lock taken there stays held.
BOOL ParleyCatchException(NS_NOESCAPE void (^block)(void), NSError *_Nullable *_Nullable error);

NS_ASSUME_NONNULL_END
