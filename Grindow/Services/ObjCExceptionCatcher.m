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

BOOL grindow_touch_device_size(NSTouch *touch, NSSize *outSize) {
    @try {
        *outSize = touch.deviceSize;
        return YES;
    } @catch (NSException *exception) {
        (void)exception;
        return NO;
    }
}
