#ifndef GRINDOW_OBJC_EXCEPTION_CATCHER_H
#define GRINDOW_OBJC_EXCEPTION_CATCHER_H

#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

/// Safely reads `NSTouch.normalizedPosition`, catching any Objective-C
/// `NSInternalInconsistencyException` (which AppKit can throw for indirect
/// touches forwarded over Universal Control). Returns `YES` on success.
BOOL grindow_touch_normalized_position(NSTouch *touch, NSPoint *outPoint);

NS_ASSUME_NONNULL_END

#endif /* GRINDOW_OBJC_EXCEPTION_CATCHER_H */
