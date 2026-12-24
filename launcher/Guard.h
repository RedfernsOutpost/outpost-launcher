#import <Foundation/Foundation.h>
/// Runs a block and returns false if it raised an Objective-C exception, which Swift cannot catch (AVFAudio raises them).
static inline BOOL ranWithoutException(void (NS_NOESCAPE ^ _Nonnull block)(void)) {
    @try { block(); return YES; } @catch (NSException *e) { NSLog(@"launcher: %@", e.reason); return NO; }
}
