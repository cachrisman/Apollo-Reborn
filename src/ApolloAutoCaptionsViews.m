#import "ApolloAutoCaptionsViews.h"
#import <MediaAccessibility/MediaAccessibility.h>
#import <CoreText/CoreText.h>

static NSString *const kPulseAnimationKey = @"apolloCaptionPulse";

#pragma mark - Overlay

@implementation ApolloCaptionOverlayView {
    UILabel *_label;
    NSLayoutConstraint *_bottomConstraint;
    NSString *_shownText;
    UIFont *_font;
    UIColor *_foreground;
    UIColor *_background;
}

// MediaAccessibility posts this on any change to the user's caption style.
static void CaptionStyleChanged(CFNotificationCenterRef center, void *observer, CFNotificationName name,
                                const void *object, CFDictionaryRef userInfo) {
    __weak ApolloCaptionOverlayView *weakView = (__bridge ApolloCaptionOverlayView *)observer;
    dispatch_async(dispatch_get_main_queue(), ^{
        [weakView reloadCaptionStyle];
    });
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.userInteractionEnabled = NO;
        self.backgroundColor = [UIColor clearColor];
        self.clipsToBounds = NO;
        self.accessibilityElementsHidden = NO;

        _label = [[UILabel alloc] init];
        _label.translatesAutoresizingMaskIntoConstraints = NO;
        _label.numberOfLines = 2;
        _label.textAlignment = NSTextAlignmentCenter;
        _label.lineBreakMode = NSLineBreakByTruncatingTail;
        _label.alpha = 0;
        [self addSubview:_label];

        _bottomConstraint = [_label.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-12];
        [NSLayoutConstraint activateConstraints:@[
            [_label.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.leadingAnchor constant:16],
            [_label.trailingAnchor constraintLessThanOrEqualToAnchor:self.trailingAnchor constant:-16],
            [_label.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            _bottomConstraint,
        ]];

        [self reloadCaptionStyle];
        CFNotificationCenterAddObserver(CFNotificationCenterGetLocalCenter(), (__bridge const void *)self,
                                        CaptionStyleChanged, kMACaptionAppearanceSettingsChangedNotification,
                                        NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    }
    return self;
}

- (void)dealloc {
    CFNotificationCenterRemoveObserver(CFNotificationCenterGetLocalCenter(), (__bridge const void *)self,
                                       kMACaptionAppearanceSettingsChangedNotification, NULL);
}

- (void)setBottomInset:(CGFloat)bottomInset {
    _bottomInset = MAX(0, bottomInset);
    // The caller animates and calls layoutIfNeeded.
    _bottomConstraint.constant = -(_bottomInset + 12);
}

// MACaptionAppearance colour with its alpha replaced by the user's opacity.
static UIColor *CaptionColor(CGColorRef _Nullable cg, CGFloat opacity, UIColor *fallback) {
    if (!cg) return fallback;
    UIColor *c = [[UIColor colorWithCGColor:cg] colorWithAlphaComponent:opacity];
    CGColorRelease(cg);
    return c;
}

- (void)reloadCaptionStyle {
    MACaptionAppearanceDomain domain = kMACaptionAppearanceDomainUser;
    CGFloat relative = MACaptionAppearanceGetRelativeCharacterSize(domain, NULL);
    CGFloat pointSize = 17.0 * (relative > 0 ? relative : 1.0);

    UIFont *font = nil;
    CTFontDescriptorRef desc = MACaptionAppearanceCopyFontDescriptorForStyle(domain, NULL, kMACaptionAppearanceFontStyleDefault);
    if (desc) {
        font = [UIFont fontWithDescriptor:(__bridge UIFontDescriptor *)desc size:pointSize];
        CFRelease(desc);
    }
    _font = font ?: [UIFont systemFontOfSize:pointSize weight:UIFontWeightSemibold];

    _foreground = CaptionColor(MACaptionAppearanceCopyForegroundColor(domain, NULL),
                               MACaptionAppearanceGetForegroundOpacity(domain, NULL),
                               [UIColor whiteColor]);
    _background = CaptionColor(MACaptionAppearanceCopyBackgroundColor(domain, NULL),
                               MACaptionAppearanceGetBackgroundOpacity(domain, NULL),
                               [UIColor colorWithWhite:0 alpha:0.75]);

    if (_shownText.length) _label.attributedText = [self attributedTextFor:_shownText];
}

- (NSAttributedString *)attributedTextFor:(NSString *)text {
    NSMutableParagraphStyle *para = [[NSMutableParagraphStyle alloc] init];
    para.alignment = NSTextAlignmentCenter;
    return [[NSAttributedString alloc] initWithString:text attributes:@{
        NSFontAttributeName: _font,
        NSForegroundColorAttributeName: _foreground,
        NSBackgroundColorAttributeName: _background,
        NSParagraphStyleAttributeName: para,
    }];
}

- (void)showText:(NSString *)text {
    if ((!_shownText && !text) || [_shownText isEqualToString:text]) return;
    if (text.length == 0) {
        _shownText = nil;
        [UIView animateWithDuration:0.15 delay:0 options:UIViewAnimationOptionBeginFromCurrentState animations:^{
            self->_label.alpha = 0;
        } completion:nil];
        return;
    }
    _shownText = [text copy];
    _label.accessibilityLabel = text;
    [UIView transitionWithView:_label duration:0.15
                       options:UIViewAnimationOptionTransitionCrossDissolve | UIViewAnimationOptionBeginFromCurrentState
                    animations:^{
        self->_label.attributedText = [self attributedTextFor:text];
    } completion:nil];
    if (_label.alpha < 1) {
        [UIView animateWithDuration:0.15 delay:0 options:UIViewAnimationOptionBeginFromCurrentState animations:^{
            self->_label.alpha = 1;
        } completion:nil];
    }
}

@end

#pragma mark - Button

@implementation ApolloCaptionButton {
    NSUInteger _flashToken;
    UIView *_flashCapsule;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.tintColor = [UIColor whiteColor];
        self.accessibilityLabel = @"Captions";
        if (@available(iOS 13.4, *)) {
            self.pointerInteractionEnabled = YES;
        }
        self.clipsToBounds = NO;
        _captionState = ApolloCaptionButtonStateOn;   // so the first assignment below applies
        self.captionState = ApolloCaptionButtonStateOff;
    }
    return self;
}

- (void)setCaptionState:(ApolloCaptionButtonState)state {
    if (_captionState == state) return;
    _captionState = state;
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:18 weight:UIImageSymbolWeightMedium];
    NSString *symbol = (state == ApolloCaptionButtonStateOff) ? @"captions.bubble" : @"captions.bubble.fill";
    [self setImage:[UIImage systemImageNamed:symbol withConfiguration:config] forState:UIControlStateNormal];
    switch (state) {
        case ApolloCaptionButtonStateOff: self.accessibilityValue = @"Off"; break;
        case ApolloCaptionButtonStateOn: self.accessibilityValue = @"On"; break;
        case ApolloCaptionButtonStateWorking: self.accessibilityValue = @"Loading"; break;
    }
    CALayer *imageLayer = self.imageView.layer;
    if (state == ApolloCaptionButtonStateWorking) {
        self.imageView.alpha = 0.5;
        CABasicAnimation *pulse = [CABasicAnimation animationWithKeyPath:@"opacity"];
        pulse.fromValue = @0.5;
        pulse.toValue = @0.2;
        pulse.duration = 0.8;
        pulse.repeatCount = HUGE_VALF;
        pulse.autoreverses = YES;
        [imageLayer addAnimation:pulse forKey:kPulseAnimationKey];
    } else {
        [imageLayer removeAnimationForKey:kPulseAnimationKey];
        self.imageView.alpha = 1;
    }
}

- (void)flashMessage:(NSString *)message {
    [_flashCapsule removeFromSuperview];
    NSUInteger token = ++_flashToken;

    UILabel *label = [[UILabel alloc] init];
    label.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    label.textColor = [UIColor whiteColor];
    label.numberOfLines = 1;
    label.text = message;
    CGSize textSize = [label sizeThatFits:CGSizeMake(CGFLOAT_MAX, CGFLOAT_MAX)];

    CGSize size = CGSizeMake(ceil(textSize.width) + 20, ceil(textSize.height) + 12);
    UIView *capsule = [[UIView alloc] initWithFrame:CGRectMake(0, 0, size.width, size.height)];
    capsule.backgroundColor = [UIColor colorWithWhite:0 alpha:0.75];
    capsule.layer.cornerRadius = size.height / 2;
    capsule.userInteractionEnabled = NO;
    label.frame = CGRectMake(10, 6, ceil(textSize.width), ceil(textSize.height));
    [capsule addSubview:label];

    // Host the capsule outside any clipping ancestor (the controls bar is a rounded container that
    // clips): walk up to the window, find the OUTERMOST clipping ancestor and use its superview.
    UIView *clipper = nil;
    for (UIView *v = self.superview; v && ![v isKindOfClass:[UIWindow class]]; v = v.superview) {
        if (v.clipsToBounds || v.layer.masksToBounds) clipper = v;
    }
    UIView *host = (clipper && clipper.superview) ? clipper.superview : self.superview;
    capsule.alpha = 0;
    if (host) {
        // Centre on the button, 6 pt above its top (below it when there is no room); keep inside the host.
        CGRect b = [self convertRect:self.bounds toView:host];
        CGFloat x = CGRectGetMidX(b) - size.width / 2;
        CGFloat y = CGRectGetMinY(b) - 6 - size.height;
        x = MAX(8, MIN(x, host.bounds.size.width - 8 - size.width));
        if (y < host.safeAreaInsets.top + 4) y = CGRectGetMaxY(b) + 6;
        capsule.frame = CGRectMake(x, y, size.width, size.height);
        [host addSubview:capsule];
    } else {
        // No superview: old button-relative placement.
        capsule.frame = CGRectMake((self.bounds.size.width - size.width) / 2, -6 - size.height, size.width, size.height);
        [self addSubview:capsule];
    }
    _flashCapsule = capsule;

    [UIView animateWithDuration:0.2 animations:^{ capsule.alpha = 1; }];
    UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification, message);

    __weak __typeof__(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong ApolloCaptionButton *strongSelf = weakSelf;
        // A newer flash owns the capsule slot; this one was already removed with it. With the button
        // gone the (externally hosted) capsule is still faded and removed.
        if (strongSelf && strongSelf->_flashToken != token) return;
        [UIView animateWithDuration:0.2 animations:^{ capsule.alpha = 0; } completion:^(BOOL finished) {
            [capsule removeFromSuperview];
            if (strongSelf && strongSelf->_flashCapsule == capsule) strongSelf->_flashCapsule = nil;
        }];
    });
}

// The capsule may live outside the button, so it must not outlive it or a re-parenting.
- (void)willMoveToSuperview:(UIView *)newSuperview {
    [super willMoveToSuperview:newSuperview];
    if (!newSuperview) {
        [_flashCapsule removeFromSuperview];
        _flashCapsule = nil;
        _flashToken++;
    }
}

- (void)dealloc {
    [_flashCapsule removeFromSuperview];
}

@end
