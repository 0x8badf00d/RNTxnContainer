#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Structural iOS Fabric & UIKit text input sanitizer (PRD §4 FR-7).
///
/// Hooks `RCTTextInputComponentView` (`updateProps:oldProps:`, `prepareForRecycle`, `didMoveToWindow`)
/// as well as `UITextField` and `UITextView` (`didMoveToWindow`) so React Native JS props cannot
/// re-enable keyboard learning, AutoFill, shortcut bar suggestions, iOS 17 inline predictions,
/// or iOS 18 Writing Tools.
@interface KioskFabricTextInputHook : NSObject

/// Idempotently installs runtime hooks on `RCTTextInputComponentView`, `UITextField`, and `UITextView`.
+ (void)install;

/// Directly enforces all kiosk `UITextInputTraits` on a view and its subview hierarchy.
+ (void)sanitizeViewHierarchy:(UIView *)rootView;

@end

NS_ASSUME_NONNULL_END
