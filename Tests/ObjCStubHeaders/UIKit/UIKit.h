#ifndef KIOSK_STUB_UIKIT_H
#define KIOSK_STUB_UIKIT_H

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, UITextAutocorrectionType) {
    UITextAutocorrectionTypeDefault = 0,
    UITextAutocorrectionTypeNo = 1,
    UITextAutocorrectionTypeYes = 2
};

typedef NS_ENUM(NSInteger, UITextSpellCheckingType) {
    UITextSpellCheckingTypeDefault = 0,
    UITextSpellCheckingTypeNo = 1,
    UITextSpellCheckingTypeYes = 2
};

typedef NS_ENUM(NSInteger, UITextSmartQuotesType) {
    UITextSmartQuotesTypeDefault = 0,
    UITextSmartQuotesTypeNo = 1,
    UITextSmartQuotesTypeYes = 2
};

typedef NS_ENUM(NSInteger, UITextSmartDashesType) {
    UITextSmartDashesTypeDefault = 0,
    UITextSmartDashesTypeNo = 1,
    UITextSmartDashesTypeYes = 2
};

typedef NS_ENUM(NSInteger, UITextSmartInsertDeleteType) {
    UITextSmartInsertDeleteTypeDefault = 0,
    UITextSmartInsertDeleteTypeNo = 1,
    UITextSmartInsertDeleteTypeYes = 2
};

typedef NS_ENUM(NSInteger, UITextInlinePredictionType) {
    UITextInlinePredictionTypeDefault = 0,
    UITextInlinePredictionTypeNo = 1,
    UITextInlinePredictionTypeYes = 2
};

typedef NS_ENUM(NSInteger, UIWritingToolsBehavior) {
    UIWritingToolsBehaviorNone = -1,
    UIWritingToolsBehaviorDefault = 0,
    UIWritingToolsBehaviorComplete = 1,
    UIWritingToolsBehaviorLimited = 2
};

typedef NSString *UITextContentType;

@interface UITextInputAssistantItem : NSObject
@property (nonatomic, copy) NSArray *leadingBarButtonGroups;
@property (nonatomic, copy) NSArray *trailingBarButtonGroups;
@end

@protocol UITextInputTraits <NSObject>
@optional
@property (nonatomic) UITextAutocorrectionType autocorrectionType;
@property (nonatomic) UITextSpellCheckingType spellCheckingType;
@property (nonatomic) UITextSmartQuotesType smartQuotesType;
@property (nonatomic) UITextSmartDashesType smartDashesType;
@property (nonatomic) UITextSmartInsertDeleteType smartInsertDeleteType;
@property (nullable, nonatomic, copy) UITextContentType textContentType;
@property (nonatomic) UITextInlinePredictionType inlinePredictionType API_AVAILABLE(ios(17.0));
@property (nonatomic) UIWritingToolsBehavior writingToolsBehavior API_AVAILABLE(ios(18.0));
@end

@interface UIResponder : NSObject
@property (nonatomic, readonly, strong) UITextInputAssistantItem *inputAssistantItem;
@end

@interface UIView : UIResponder
@property (nonatomic, readonly, copy) NSArray<__kindof UIView *> *subviews;
@property (nullable, nonatomic, readonly) UIView *superview;
@property (nullable, nonatomic, readonly) id window;
- (void)didMoveToWindow;
- (void)removeFromSuperview;
- (BOOL)endEditing:(BOOL)force;
@end

@interface UIWindow : UIView
@end

@interface UIViewController : UIResponder
@property (nonatomic, strong) UIView *view;
@end

@interface UITextField : UIView <UITextInputTraits>
@property (nonatomic) UITextAutocorrectionType autocorrectionType;
@property (nonatomic) UITextSpellCheckingType spellCheckingType;
@property (nonatomic) UITextSmartQuotesType smartQuotesType;
@property (nonatomic) UITextSmartDashesType smartDashesType;
@property (nonatomic) UITextSmartInsertDeleteType smartInsertDeleteType;
@property (nullable, nonatomic, copy) UITextContentType textContentType;
@property (nonatomic) UITextInlinePredictionType inlinePredictionType API_AVAILABLE(ios(17.0));
@property (nonatomic) UIWritingToolsBehavior writingToolsBehavior API_AVAILABLE(ios(18.0));
@end

@interface UITextView : UIView <UITextInputTraits>
@property (nonatomic) UITextAutocorrectionType autocorrectionType;
@property (nonatomic) UITextSpellCheckingType spellCheckingType;
@property (nonatomic) UITextSmartQuotesType smartQuotesType;
@property (nonatomic) UITextSmartDashesType smartDashesType;
@property (nonatomic) UITextSmartInsertDeleteType smartInsertDeleteType;
@property (nullable, nonatomic, copy) UITextContentType textContentType;
@property (nonatomic) UITextInlinePredictionType inlinePredictionType API_AVAILABLE(ios(17.0));
@property (nonatomic) UIWritingToolsBehavior writingToolsBehavior API_AVAILABLE(ios(18.0));
@end

NS_ASSUME_NONNULL_END

#endif /* KIOSK_STUB_UIKIT_H */
