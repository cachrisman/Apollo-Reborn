// ApolloAutoCaptions.xm
//
// Auto captions in Apollo's fullscreen video viewer (`MediaViewerController`).
//
// The viewer gets a CC button and a caption overlay over the video. The button sits next to the
// mute button inside the controls bar when that slot is free (portrait), otherwise just above the
// bar's trailing end (landscape's single-row layout); no native control is moved. Both are owned by one
// `ApolloAutoCaptionsPageController` per MediaViewerController page, stored as an associated
// object, so every page keeps its own CC override (the user's tap on the CC button).
//
// Captions follow the player's time through a periodic time observer. The mute state is observed
// with KVO only: this module never calls `setMuted:` and never touches AVAudioSession.
//
// The shareable v.redd.it AVPlayer outlives the viewer (it is shared with the feed/comments), so
// EVERY observer added to the player or the controls is removed in `-teardown`, from the exact
// objects it was added to (hence the strong `player` / `controlsView` references).

#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>

#import "ApolloCommon.h"
#import "ApolloState.h"
#import "ApolloClasses.h"
#import "ApolloSwiftRuntime.h"
#import "ApolloMediaViewerPlayer.h"
#import "ApolloAutoCaptionsViews.h"
#import "ApolloRedditVideoAudio.h"
#import "ApolloCaptionTrack.h"
#import "ApolloAutoCaptionsPolicy.h"
#import "ApolloAutoCaptionsService.h"

static void *kMutedContext = &kMutedContext;
static void *kControlsContext = &kControlsContext;

@interface ApolloAutoCaptionsPageController : NSObject
@property (nonatomic, weak) UIViewController *mediaViewer;
@property (nonatomic) BOOL appeared;
- (void)attemptInstall;
- (void)layoutChanged;
- (void)teardown;
@end

@implementation ApolloAutoCaptionsPageController {
    ApolloAutoCaptionsOverride _override;     // belongs to the page; survives teardown
    BOOL _installed, _checking, _inTick;
    NSUInteger _generation;                   // bumped by teardown; stale async answers compare against it
    NSString *_assetID, *_declinedAssetID;
    BOOL _loggedMissingAssetID, _loggedControlsNotReady;
    AVPlayer *_player;                        // strong: observers must come off the exact player they were added to
    id _timeObserver;
    BOOL _observingMuted;
    UIView *_controlsView;                    // strong, same reason (cf. ApolloPiPFullscreenButtonMirror)
    BOOL _observingControls;
    ApolloCaptionTrack *_track;
    ApolloCaptionTrackState _lastLoggedState;
    BOOL _hasLoggedState;
    ApolloCaptionOverlayView *_overlay;
    ApolloCaptionButton *_button;
    BOOL _modelInstallRequested;
    BOOL _buttonAboveBar;
    BOOL _hasPlacement;
    NSArray<NSLayoutConstraint *> *_buttonConstraints;
}

- (void)dealloc {
    [self teardown];
}

#pragma mark - Install

- (void)attemptInstall {
    if (_installed || _checking) return;
    if (!(sAutoCaptionsEnabled && sAutoCaptionsFullscreen)) return;
    if (![ApolloAutoCaptionsService shared].supported) return;

    UIViewController *mvc = self.mediaViewer;
    if (!(mvc.isViewLoaded && mvc.view.window)) return;

    AVPlayer *player = ApolloMediaViewerPlayer(mvc);
    if (!player || !player.currentItem) return;

    AVAsset *asset = player.currentItem.asset;
    NSURL *url = [asset isKindOfClass:[AVURLAsset class]] ? ((AVURLAsset *)asset).URL : nil;
    NSString *assetID = ApolloRedditVideoAssetID(url);
    if (!assetID) {
        if (!_loggedMissingAssetID) {
            _loggedMissingAssetID = YES;
            ApolloLog(@"AutoCaptions: no v.redd.it asset (host=%@)", url.host ?: @"(none)");
        }
        return;
    }
    if ([assetID isEqualToString:_declinedAssetID]) return;

    // The completion may run synchronously, so the flag is set before the call.
    _checking = YES;
    NSUInteger gen = _generation;
    ApolloLog(@"AutoCaptions: asset %@ checking audio", assetID);
    __weak __typeof__(self) weakSelf = self;
    [[ApolloAutoCaptionsService shared] hasAudioForAssetID:assetID completion:^(BOOL known, BOOL hasAudio) {
        __strong __typeof__(self) strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_generation != gen) return;
        strongSelf->_checking = NO;
        ApolloLog(@"AutoCaptions: asset %@ hasAudio=%d known=%d", assetID, hasAudio, known);
        if (!known || !hasAudio) {
            strongSelf->_declinedAssetID = assetID;
            return;
        }
        UIViewController *viewer = strongSelf.mediaViewer;
        if (!viewer || !strongSelf.appeared) return;
        AVPlayer *current = ApolloMediaViewerPlayer(viewer);
        AVAsset *currentAsset = current.currentItem.asset;
        NSURL *currentURL = [currentAsset isKindOfClass:[AVURLAsset class]] ? ((AVURLAsset *)currentAsset).URL : nil;
        if (!current || ![ApolloRedditVideoAssetID(currentURL) isEqualToString:assetID]) return;   // a later pass retries
        [strongSelf installWithMediaViewer:viewer player:current assetID:assetID];
    }];
}

- (void)installWithMediaViewer:(UIViewController *)mvc player:(AVPlayer *)player assetID:(NSString *)assetID {
    UIView *controls = ApolloObjectIvar(mvc, "videoControlsView");
    UIButton *mute = ApolloObjectIvar(controls, "muteUnmuteButton");
    if (![controls isKindOfClass:[UIView class]] || ![mute isKindOfClass:[UIButton class]] || !mute.superview) {
        if (!_loggedControlsNotReady) {
            _loggedControlsNotReady = YES;
            ApolloLog(@"AutoCaptions: controls not ready");
        }
        return;   // not declined; a later layout pass retries
    }

    // CC button: next to the mute button when that slot is free, otherwise just above the bar's
    // trailing end, aligned with the mute button. No native control is moved or modified.
    ApolloCaptionButton *button = [[ApolloCaptionButton alloc] initWithFrame:CGRectZero];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [button addTarget:self action:@selector(captionButtonTapped:) forControlEvents:UIControlEventTouchUpInside];
    _button = button;
    _controlsView = controls;   // applyPlacement reads it
    [self applyPlacement];

    // Caption overlay over the video, below the controls bar when it lives in the same host.
    UIView *host = ApolloMediaViewerVideoView(mvc);
    ApolloCaptionOverlayView *overlay = [[ApolloCaptionOverlayView alloc] initWithFrame:host.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    UIView *child = controls;
    while (child && child.superview != host) child = child.superview;
    if (host && child) [host insertSubview:overlay belowSubview:child];
    else [host addSubview:overlay];
    _overlay = overlay;

    _player = player;
    _assetID = assetID;

    [player addObserver:self forKeyPath:@"muted" options:0 context:kMutedContext];
    _observingMuted = YES;
    [controls addObserver:self forKeyPath:@"alpha" options:0 context:kControlsContext];
    [controls addObserver:self forKeyPath:@"hidden" options:0 context:kControlsContext];
    _observingControls = YES;

    __weak __typeof__(self) weakSelf = self;
    _timeObserver = [player addPeriodicTimeObserverForInterval:CMTimeMakeWithSeconds(0.1, NSEC_PER_SEC)
                                                         queue:dispatch_get_main_queue()
                                                    usingBlock:^(CMTime time) {
        __strong __typeof__(self) strongSelf = weakSelf;
        [strongSelf tick];
    }];

    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(serviceStateChanged:)
                                                 name:ApolloAutoCaptionsServiceStateDidChangeNotification object:nil];

    _installed = YES;
    ApolloLog(@"AutoCaptions: installed CC button for %@", assetID);
    [self updateBottomInsetAnimated:NO];
    [self tick];
}

#pragma mark - Track holding

- (void)acquireTrack {
    ApolloAutoCaptionsService *service = [ApolloAutoCaptionsService shared];
    _track = [service acquireTrackForAssetID:_assetID];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(trackChanged:)
                                                 name:ApolloCaptionTrackDidChangeNotification object:_track];
    ApolloLog(@"AutoCaptions: acquired track for %@ (state=%ld cues=%lu)", _assetID, (long)_track.state, (unsigned long)_track.cues.count);
}

- (void)releaseTrack {
    if (!_track) return;
    [[NSNotificationCenter defaultCenter] removeObserver:self name:ApolloCaptionTrackDidChangeNotification object:_track];
    [[ApolloAutoCaptionsService shared] releaseTrackForAssetID:_assetID];
    _track = nil;
    _hasLoggedState = NO;
}

- (void)trackChanged:(NSNotification *)note {
    if (!_hasLoggedState || _track.state != _lastLoggedState) {
        _hasLoggedState = YES;
        _lastLoggedState = _track.state;
        ApolloLog(@"AutoCaptions: track %@ state=%ld cues=%lu", _assetID, (long)_track.state, (unsigned long)_track.cues.count);
    }
    [self tick];
}

- (void)serviceStateChanged:(NSNotification *)note {
    [self tick];
}

#pragma mark - Per-tick state

- (BOOL)captionsWanted {
    return ApolloAutoCaptionsWanted(sAutoCaptionsEnabled, sAutoCaptionsFullscreen,
                                    ApolloAutoCaptionsSanitizedSoundMode(sAutoCaptionsSoundMode),
                                    _player.muted, _override);
}

// Driven by the time observer, KVO on `muted`, track/service notifications and the CC tap.
- (void)tick {
    if (!_installed || _inTick) return;
    _inTick = YES;
    [self runTick];
    _inTick = NO;
}

- (void)runTick {
    ApolloAutoCaptionsService *service = [ApolloAutoCaptionsService shared];
    BOOL surfaceOn = sAutoCaptionsEnabled && sAutoCaptionsFullscreen;
    [self applyPlacement];                             // re-evaluated from native frames (rotation, layout changes)
    [self applyButtonVisibility];                      // Settings off hides the button within a tick
    if (!surfaceOn) [self releaseTrack];               // no transcription for a switched-off feature

    [self updateBottomInsetAnimated:YES];              // also covers rotation (frame changes, alpha doesn't)

    if (![self captionsWanted]) {
        [_overlay showText:nil];
        _button.captionState = ApolloCaptionButtonStateOff;
        if (_track.state == ApolloCaptionTrackStateFailed) [self releaseTrack];   // a later want retries
        return;
    }

    if (service.modelState == ApolloCaptionModelStateFailed || service.modelState == ApolloCaptionModelStateUnsupported) {
        [_button flashMessage:@"Captions aren't available right now"];
        _override = ApolloAutoCaptionsOverrideOff;
        [_overlay showText:nil];
        _button.captionState = ApolloCaptionButtonStateOff;
        return;
    }

    if (service.modelState != ApolloCaptionModelStateReady) {
        // Don't acquire a track (and start transcribing) before the model is ready.
        if (!_modelInstallRequested) {
            _modelInstallRequested = YES;
            [service installModelIfNeeded];
        }
        [_overlay showText:nil];
        _button.captionState = ApolloCaptionButtonStateWorking;
        return;
    }

    if (!_track) {
        [self acquireTrack];   // its notification may re-enter tick; _inTick makes that a no-op
    }
    ApolloCaptionTrack *track = _track;
    if (!track) return;

    if (track.state == ApolloCaptionTrackStateFailed) {
        [_button flashMessage:@"Captions aren't available right now"];
        _override = ApolloAutoCaptionsOverrideOff;
        [self releaseTrack];
        [_overlay showText:nil];
        _button.captionState = ApolloCaptionButtonStateOff;
        return;
    }
    if ((track.state == ApolloCaptionTrackStateFinished && track.cues.count == 0) ||
        track.state == ApolloCaptionTrackStateNoAudio) {
        [_button flashMessage:@"No speech found"];
        _override = ApolloAutoCaptionsOverrideOff;
        [_overlay showText:nil];
        _button.captionState = ApolloCaptionButtonStateOff;
        return;
    }

    NSTimeInterval t = CMTimeGetSeconds(_player.currentTime);
    if (!isfinite(t)) t = 0;
    [_overlay showText:[track cueAtTime:t].text];
    BOOL working = track.state == ApolloCaptionTrackStatePending ||
        (track.state == ApolloCaptionTrackStateTranscribing &&
         (track.cues.count == 0 || track.cues.lastObject.end < t));
    _button.captionState = working ? ApolloCaptionButtonStateWorking : ApolloCaptionButtonStateOn;
}

- (void)captionButtonTapped:(id)sender {
    BOOL wanted = [self captionsWanted];
    _override = wanted ? ApolloAutoCaptionsOverrideOff : ApolloAutoCaptionsOverrideOn;
    ApolloLog(@"AutoCaptions: CC tap override=%ld", (long)_override);
    [self tick];
}

#pragma mark - Button placement

// Pure read of native frames: is the 44x44 slot left of the mute button free of every visible
// native control? Never reads the CC button's own frame, so the decision cannot oscillate.
- (BOOL)inBarSlotIsFree {
    UIView *controls = _controlsView;
    UIView *mute = ApolloObjectIvar(controls, "muteUnmuteButton");
    UIView *row = mute.superview;
    if (!controls || !mute || !row || CGRectIsEmpty(mute.bounds)) return NO;
    CGRect slot = CGRectMake(CGRectGetMinX(mute.frame) - 4 - 44, CGRectGetMidY(mute.frame) - 22, 44, 44);
    if (CGRectGetMinX(slot) < 0) return NO;
    static const char *kNames[] = {"timeRemainingLabel", "currentTimeLabel", "timeSlider", "playPauseButton",
                                   "back15Button", "forward15Button", "liveBroadcastLabel", "airPlayButton"};
    for (size_t i = 0; i < sizeof(kNames) / sizeof(kNames[0]); i++) {
        UIView *v = ApolloObjectIvar(controls, kNames[i]);   // airPlayButton is optional (often nil)
        if (![v isKindOfClass:[UIView class]] || !v.window || v.hidden || v.alpha < 0.01 || CGRectIsEmpty(v.bounds)) continue;
        CGRect r = CGRectInset([v convertRect:v.bounds toView:row], 1, 1);
        if (CGRectIntersectsRect(r, slot)) return NO;
    }
    return YES;
}

// One-shot: runs from install, runTick and the rotation completion, never from a layout pass.
- (void)applyPlacement {
    BOOL aboveBar = ![self inBarSlotIsFree];
    if (_hasPlacement && aboveBar == _buttonAboveBar) return;
    UIView *controls = _controlsView;
    UIView *mute = ApolloObjectIvar(controls, "muteUnmuteButton");
    ApolloCaptionButton *button = _button;
    if (!button || !mute) return;

    NSArray<NSLayoutConstraint *> *constraints;
    if (aboveBar) {
        UIView *outer = controls.superview;
        if (!outer) return;
        [NSLayoutConstraint deactivateConstraints:_buttonConstraints];
        [button removeFromSuperview];
        [outer addSubview:button];
        constraints = @[
            [button.widthAnchor constraintEqualToConstant:44],
            [button.heightAnchor constraintEqualToConstant:44],
            [button.centerXAnchor constraintEqualToAnchor:mute.centerXAnchor],
            [button.bottomAnchor constraintEqualToAnchor:controls.topAnchor constant:-8],
        ];
    } else {
        UIView *row = mute.superview;
        if (!row) return;
        [NSLayoutConstraint deactivateConstraints:_buttonConstraints];
        [button removeFromSuperview];
        [row addSubview:button];
        constraints = @[
            [button.widthAnchor constraintEqualToConstant:44],
            [button.heightAnchor constraintEqualToConstant:44],
            [button.centerYAnchor constraintEqualToAnchor:mute.centerYAnchor],
            [button.trailingAnchor constraintEqualToAnchor:mute.leadingAnchor constant:-4],
        ];
    }
    _buttonConstraints = constraints;
    [NSLayoutConstraint activateConstraints:constraints];
    _buttonAboveBar = aboveBar;
    _hasPlacement = YES;
    ApolloLog(@"AutoCaptions: CC placement %@", aboveBar ? @"above-bar" : @"in-bar");
    [self applyButtonVisibility];
    [self updateBottomInsetAnimated:NO];
}

// Above the bar the button isn't a descendant of the controls, so it mirrors their fade itself.
- (void)applyButtonVisibility {
    BOOL surfaceOn = sAutoCaptionsEnabled && sAutoCaptionsFullscreen;
    UIView *controls = _controlsView;
    if (_buttonAboveBar) {
        _button.hidden = !surfaceOn || controls.hidden;
        _button.alpha = controls.alpha;          // mirrors the controls' fade (KVO fires inside their animation block)
    } else {
        _button.hidden = !surfaceOn;
        _button.alpha = 1;                       // inside the bar it fades with its superview
    }
}

// After a size transition (the time observer doesn't fire while paused).
- (void)layoutChanged {
    if (!_installed) return;
    [self applyPlacement];
    [self applyButtonVisibility];
    [self updateBottomInsetAnimated:YES];
}

#pragma mark - Overlay inset

// Lifts the captions above the controls bar while it is visible. Called from KVO / tick, never
// from a layout pass.
- (void)updateBottomInsetAnimated:(BOOL)animated {
    UIView *controls = _controlsView;
    ApolloCaptionOverlayView *overlay = _overlay;
    if (!overlay) return;
    BOOL visible = controls && controls.window && !controls.hidden && controls.alpha > 0.01;
    CGFloat inset = 0;
    if (visible) {
        CGRect r = [controls convertRect:controls.bounds toView:overlay];
        inset = MAX(0, CGRectGetMaxY(overlay.bounds) - CGRectGetMinY(r));
        if (_buttonAboveBar && _button && !_button.hidden) inset += 52;   // 44 + 8: clear the floating CC button too
    }
    if (fabs(inset - overlay.bottomInset) < 0.5) return;
    overlay.bottomInset = inset;
    if (animated) {
        [UIView animateWithDuration:0.2 delay:0 options:UIViewAnimationOptionBeginFromCurrentState animations:^{
            [overlay layoutIfNeeded];
        } completion:nil];
    } else {
        [overlay layoutIfNeeded];
    }
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    if (context == kMutedContext) {
        [self tick];
    } else if (context == kControlsContext) {
        [self applyButtonVisibility];
        [self updateBottomInsetAnimated:YES];
    } else {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
    }
}

#pragma mark - Teardown

// Idempotent; called from viewDidDisappear and dealloc.
- (void)teardown {
    BOOL hadState = _installed || _track != nil;
    _generation++;
    _checking = NO;
    if (_timeObserver) {
        [_player removeTimeObserver:_timeObserver];
        _timeObserver = nil;
    }
    if (_observingMuted) {
        [_player removeObserver:self forKeyPath:@"muted" context:kMutedContext];
        _observingMuted = NO;
    }
    _player = nil;
    if (_observingControls) {
        [_controlsView removeObserver:self forKeyPath:@"alpha" context:kControlsContext];
        [_controlsView removeObserver:self forKeyPath:@"hidden" context:kControlsContext];
        _observingControls = NO;
    }
    _controlsView = nil;
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self releaseTrack];
    [_button removeFromSuperview];
    _buttonConstraints = nil;
    _hasPlacement = NO;
    _buttonAboveBar = NO;
    _button = nil;
    [_overlay removeFromSuperview];
    _overlay = nil;
    _installed = NO;
    _modelInstallRequested = NO;
    _declinedAssetID = nil;
    _assetID = nil;
    if (hadState) ApolloLog(@"AutoCaptions: teardown");
}

@end

#pragma mark - Hooks

static char kAutoCaptionsPageKey;

static ApolloAutoCaptionsPageController *AutoCaptionsPage(UIViewController *mvc, BOOL create) {
    ApolloAutoCaptionsPageController *page = objc_getAssociatedObject(mvc, &kAutoCaptionsPageKey);
    if (!page && create) {
        page = [ApolloAutoCaptionsPageController new];
        page.mediaViewer = mvc;
        objc_setAssociatedObject(mvc, &kAutoCaptionsPageKey, page, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return page;
}

%hook _TtC6Apollo21MediaViewerController

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    ApolloAutoCaptionsPageController *page = AutoCaptionsPage((UIViewController *)self, YES);
    page.appeared = YES;
    [page attemptInstall];
}

// Retry while appeared: the controls/player may not exist yet at viewDidAppear (same approach as
// InstallHoldSpeed in ApolloVideoHoldSpeed.xm). Nothing here writes frames or constraints.
- (void)viewDidLayoutSubviews {
    %orig;
    ApolloAutoCaptionsPageController *page = AutoCaptionsPage((UIViewController *)self, NO);
    if (page.appeared) [page attemptInstall];
}

- (void)viewWillTransitionToSize:(CGSize)size withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    %orig;
    __weak UIViewController *weakViewer = (UIViewController *)self;
    [coordinator animateAlongsideTransition:nil completion:^(id<UIViewControllerTransitionCoordinatorContext> context) {
        __strong UIViewController *viewer = weakViewer;
        if (!viewer) return;
        ApolloAutoCaptionsPageController *page = AutoCaptionsPage(viewer, NO);
        [page layoutChanged];
    }];
}

- (void)viewDidDisappear:(BOOL)animated {
    %orig;
    ApolloAutoCaptionsPageController *page = AutoCaptionsPage((UIViewController *)self, NO);
    page.appeared = NO;
    [page teardown];
}

%end

%ctor {
    %init;
    if (!ApolloClassMediaViewerController) ApolloLog(@"AutoCaptions: MediaViewerController class missing");
    // Clear Library/Caches/ApolloReborn/Captions/ (stale per-download audio files from an earlier run).
    NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    if (caches) [[NSFileManager defaultManager] removeItemAtPath:[caches stringByAppendingPathComponent:@"ApolloReborn/Captions"] error:nil];
    ApolloLog(@"AutoCaptions: module loaded (enabled=%d fullscreen=%d)", sAutoCaptionsEnabled, sAutoCaptionsFullscreen);
    // Log every support/model-state change (the "support result").
    [[NSNotificationCenter defaultCenter] addObserverForName:ApolloAutoCaptionsServiceStateDidChangeNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        ApolloAutoCaptionsService *s = [ApolloAutoCaptionsService shared];
        ApolloLog(@"AutoCaptions: support=%d modelState=%ld", s.supported, (long)s.modelState);
    }];
    // The settings globals are read in Tweak.xm's %ctor; by the next main-queue turn every %ctor has run.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!sAutoCaptionsEnabled) return;
        [[ApolloAutoCaptionsService shared] refreshSupport];
        [[ApolloAutoCaptionsService shared] installModelIfNeeded];
    });
}
