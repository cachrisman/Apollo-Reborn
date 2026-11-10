#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface ApolloCaptionOverlayView : UIView          // userInteractionEnabled = NO
@property (nonatomic) CGFloat bottomInset;           // lift above the controls; set from KVO/notification handlers, never from layoutSubviews
- (void)showText:(nullable NSString *)text;          // nil hides; 0.15 s cross-fade on change
- (void)reloadCaptionStyle;                          // re-reads MACaptionAppearance (user domain)
- (void)refitToCurrentWidth;   // re-fits the shown caption after a size change; call from rotation completion, never from layoutSubviews
@end

typedef NS_ENUM(NSInteger, ApolloCaptionButtonState) { ApolloCaptionButtonStateOff, ApolloCaptionButtonStateOn, ApolloCaptionButtonStateWorking };

@interface ApolloCaptionButton : UIButton            // SF Symbols captions.bubble (off) / captions.bubble.fill (on); working = fill at 0.5 alpha, pulsing
@property (nonatomic) ApolloCaptionButtonState captionState;
- (void)flashMessage:(NSString *)message;            // small capsule above the button for 2 s
@end

NS_ASSUME_NONNULL_END
