#import "ObjCExceptionCatcher.h"

BOOL grindow_touch_normalized_position(NSTouch *touch, NSPoint *outPoint) {
    @try {
        *outPoint = touch.normalizedPosition;
        return YES;
    } @catch (NSException *exception) {
        (void)exception;
        return NO;
    }
}
