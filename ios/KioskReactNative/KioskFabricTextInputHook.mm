#import "KioskFabricTextInputHook.h"

#import <objc/runtime.h>
#import <React/RCTTextInputComponentView.h>

#if __has_include(<KioskHost/KioskHost-Swift.h>)
#import <KioskHost/KioskHost-Swift.h>
#elif __has_include("KioskHost-Swift.h")
#import "KioskHost-Swift.h"
#endif

static void KioskApplySanitizedInputTraits(UIView *view) {
    if ([view isKindOfClass:[UITextField class]]) {
        UITextField *field = (UITextField *)view;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
        field.spellCheckingType = UITextSpellCheckingTypeNo;
        field.smartQuotesType = UITextSmartQuotesTypeNo;
        field.smartDashesType = UITextSmartDashesTypeNo;
        field.smartInsertDeleteType = UITextSmartInsertDeleteTypeNo;
        field.textContentType = nil;
        field.inputAssistantItem.leadingBarButtonGroups = @[];
        field.inputAssistantItem.trailingBarButtonGroups = @[];
        if (@available(iOS 17.0, *)) {
            field.inlinePredictionType = UITextInlinePredictionTypeNo;
        }
        if (@available(iOS 18.0, *)) {
            field.writingToolsBehavior = UIWritingToolsBehaviorNone;
        }
    } else if ([view isKindOfClass:[UITextView class]]) {
        UITextView *textView = (UITextView *)view;
        textView.autocorrectionType = UITextAutocorrectionTypeNo;
        textView.spellCheckingType = UITextSpellCheckingTypeNo;
        textView.smartQuotesType = UITextSmartQuotesTypeNo;
        textView.smartDashesType = UITextSmartDashesTypeNo;
        textView.smartInsertDeleteType = UITextSmartInsertDeleteTypeNo;
        textView.textContentType = nil;
        textView.inputAssistantItem.leadingBarButtonGroups = @[];
        textView.inputAssistantItem.trailingBarButtonGroups = @[];
        if (@available(iOS 17.0, *)) {
            textView.inlinePredictionType = UITextInlinePredictionTypeNo;
        }
        if (@available(iOS 18.0, *)) {
            textView.writingToolsBehavior = UIWritingToolsBehaviorNone;
        }
    }
}

static void KioskSanitizeRecursive(UIView *rootView) {
    if (rootView == nil) {
        return;
    }
    KioskApplySanitizedInputTraits(rootView);
    NSArray<UIView *> *subviews = rootView.subviews;
    for (NSUInteger i = 0; i < subviews.count; i++) {
        KioskSanitizeRecursive(subviews[i]);
    }
}

static void KioskSwizzleMethod(Class targetClass, SEL selector, IMP (*wrapperFactory)(IMP)) {
    if (targetClass == nil) {
        return;
    }
    Method method = class_getInstanceMethod(targetClass, selector);
    if (method == NULL) {
        return;
    }
    IMP original = method_getImplementation(method);
    IMP replacement = wrapperFactory(original);
    // Attempt class_addMethod first so inherited methods (e.g., UIView.didMoveToWindow)
    // are overridden strictly on targetClass without mutating the superclass IMP table.
    // When class_addMethod returns YES, `original` is the superclass IMP and invoking it
    // calls super cleanly. When it returns NO, targetClass directly implements `selector`,
    // so method_setImplementation replaces only targetClass's own method entry.
    if (!class_addMethod(targetClass, selector, replacement, method_getTypeEncoding(method))) {
        method_setImplementation(method, replacement);
    }
}

template <typename Fn>
static Fn KioskCastIMP(IMP imp) {
    return reinterpret_cast<Fn>(reinterpret_cast<void *>(imp));
}

template <typename Fn>
static IMP KioskMakeIMP(Fn fn) {
    return reinterpret_cast<IMP>(reinterpret_cast<void *>(fn));
}

static IMP gOrigTextFieldDidMoveToWindow = NULL;
static void KioskTextFieldDidMoveToWindow(id self, SEL _cmd) {
    if (gOrigTextFieldDidMoveToWindow != NULL) {
        KioskCastIMP<void (*)(id, SEL)>(gOrigTextFieldDidMoveToWindow)(self, _cmd);
    }
    KioskApplySanitizedInputTraits((UIView *)self);
}

static IMP gOrigTextViewDidMoveToWindow = NULL;
static void KioskTextViewDidMoveToWindow(id self, SEL _cmd) {
    if (gOrigTextViewDidMoveToWindow != NULL) {
        KioskCastIMP<void (*)(id, SEL)>(gOrigTextViewDidMoveToWindow)(self, _cmd);
    }
    KioskApplySanitizedInputTraits((UIView *)self);
}

static IMP gOrigFabricDidMoveToWindow = NULL;
static void KioskFabricDidMoveToWindow(id self, SEL _cmd) {
    if (gOrigFabricDidMoveToWindow != NULL) {
        KioskCastIMP<void (*)(id, SEL)>(gOrigFabricDidMoveToWindow)(self, _cmd);
    }
    KioskSanitizeRecursive((UIView *)self);
}

static IMP gOrigFabricPrepareForRecycle = NULL;
static void KioskFabricPrepareForRecycle(id self, SEL _cmd) {
    if (gOrigFabricPrepareForRecycle != NULL) {
        KioskCastIMP<void (*)(id, SEL)>(gOrigFabricPrepareForRecycle)(self, _cmd);
    }
    KioskSanitizeRecursive((UIView *)self);
}

static IMP gOrigFabricUpdateProps = NULL;
static void KioskFabricUpdateProps(id self, SEL _cmd, const void *props, const void *oldProps) {
    if (gOrigFabricUpdateProps != NULL) {
        KioskCastIMP<void (*)(id, SEL, const void *, const void *)>(gOrigFabricUpdateProps)(self, _cmd, props, oldProps);
    }
    KioskSanitizeRecursive((UIView *)self);
    [KioskHostBridge.shared sanitizeTextInputView:(UIView *)self];
}

static IMP WrapTextFieldDidMove(IMP original) {
    gOrigTextFieldDidMoveToWindow = original;
    return KioskMakeIMP(KioskTextFieldDidMoveToWindow);
}

static IMP WrapTextViewDidMove(IMP original) {
    gOrigTextViewDidMoveToWindow = original;
    return KioskMakeIMP(KioskTextViewDidMoveToWindow);
}

static IMP WrapFabricDidMove(IMP original) {
    gOrigFabricDidMoveToWindow = original;
    return KioskMakeIMP(KioskFabricDidMoveToWindow);
}

static IMP WrapFabricPrepareForRecycle(IMP original) {
    gOrigFabricPrepareForRecycle = original;
    return KioskMakeIMP(KioskFabricPrepareForRecycle);
}

static IMP WrapFabricUpdateProps(IMP original) {
    gOrigFabricUpdateProps = original;
    return KioskMakeIMP(KioskFabricUpdateProps);
}

@implementation KioskFabricTextInputHook

+ (void)install {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        KioskSwizzleMethod([UITextField class], @selector(didMoveToWindow), WrapTextFieldDidMove);
        KioskSwizzleMethod([UITextView class], @selector(didMoveToWindow), WrapTextViewDidMove);

        Class fabricTextInputClass = objc_getClass("RCTTextInputComponentView");
        if (fabricTextInputClass != nil) {
            KioskSwizzleMethod(fabricTextInputClass, @selector(didMoveToWindow), WrapFabricDidMove);
            KioskSwizzleMethod(fabricTextInputClass, @selector(prepareForRecycle), WrapFabricPrepareForRecycle);
            KioskSwizzleMethod(fabricTextInputClass, @selector(updateProps:oldProps:), WrapFabricUpdateProps);
        }
    });
}

+ (void)sanitizeViewHierarchy:(UIView *)rootView {
    KioskSanitizeRecursive(rootView);
}

@end
