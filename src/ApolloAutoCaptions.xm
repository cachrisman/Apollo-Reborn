// ApolloAutoCaptions.xm
//
// Auto captions in Apollo's fullscreen video viewer (`MediaViewerController`).
//
// The viewer gets a CC button and a caption overlay over the video. The button sits next to the
// mute button when that slot is free; else next to the AirPlay button; else, as a last resort, just
// above the bar's trailing end. No native control is ever moved. Both are owned by one
// `ApolloAutoCaptionsPageController` per MediaViewerController page, stored as an associated
// object, so every page keeps its own CC override (the user's tap on the CC button). A player or
// item swap tears the page down and re-runs the install gate; settings changes arrive through
// `ApolloAutoCaptionsSettingsDidChangeNotification`.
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
static void *kItemContext = &kItemContext;

typedef NS_ENUM(NSInteger, ApolloCCPlacement) {
    ApolloCCPlacementNone = 0,
    ApolloCCPlacementBesideMute,
    ApolloCCPlacementBesideAirPlay,
    ApolloCCPlacementAboveBar,
};

@interface ApolloAutoCaptionsPageController : NSObject
@property (nonatomic, weak) UIViewController *mediaViewer;
@property (nonatomic) BOOL appeared;
- (void)attemptInstall;
- (void)scheduleInstallAttempt;
- (void)didAppear;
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
    AVPlayerItem *_playerItem;                // identity only: detects an item swap
    BOOL _observingItem;
    BOOL _swapCheckPending;
    BOOL _installAttemptPending;
    BOOL _loggedModelUnsupported;
    BOOL _notRedditVideo;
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
    ApolloCCPlacement _placement;
    NSArray<NSLayoutConstraint *> *_buttonConstraints;
}

- (void)dealloc {
    [self teardown];
}

#pragma mark - Install

// viewDidAppear: a fresh appearance re-evaluates a page previously judged not v.redd.it.
- (void)didAppear {
    self.appeared = YES;
    _notRedditVideo = NO;
    [self attemptInstall];
}

// Coalesced, deferred install retry (follows scheduleSwapCheck). Main queue only.
- (void)scheduleInstallAttempt {
    if (_installAttemptPending) return;
    _installAttemptPending = YES;
    NSUInteger gen = _generation;
    __weak __typeof__(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        __strong __typeof__(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf->_installAttemptPending = NO;
        if (strongSelf->_generation != gen || !strongSelf.appeared) return;
        [strongSelf attemptInstall];
    });
}

- (void)attemptInstall {
    if (_installed || _checking) return;
    if (!(sAutoCaptionsEnabled && sAutoCaptionsFullscreen)) return;
    if (![ApolloAutoCaptionsService shared].supported) return;
    if ([ApolloAutoCaptionsService shared].modelState == ApolloCaptionModelStateUnsupported) {
        if (!_loggedModelUnsupported) {
            _loggedModelUnsupported = YES;
            ApolloLog(@"AutoCaptions: speech model unsupported; no CC button");
        }
        return;
    }
    // A player whose asset isn't v.redd.it stays that way until the next viewDidAppear.
    if (_notRedditVideo) return;

    UIViewController *mvc = self.mediaViewer;
    if (!(mvc.isViewLoaded && mvc.view.window)) return;

    AVPlayer *player = ApolloMediaViewerPlayer(mvc);
    if (!player || !player.currentItem) return;

    AVAsset *asset = player.currentItem.asset;
    NSURL *url = [asset isKindOfClass:[AVURLAsset class]] ? ((AVURLAsset *)asset).URL : nil;
    NSString *assetID = ApolloRedditVideoAssetID(url);
    if (!assetID) {
        _notRedditVideo = YES;   // player and item exist, so this is definitively not v.redd.it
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
        if (!current.currentItem) return;   // no item yet; the layout pass covers it
        if (![ApolloRedditVideoAssetID(currentURL) isEqualToString:assetID]) {
            // The item was replaced while the manifest request was in flight and nothing observes
            // item changes before install, so recheck once for the new asset. This only fires when
            // the current asset differs from the one just checked, so it cannot loop on one video.
            ApolloLog(@"AutoCaptions: asset changed during audio check; rechecking");
            NSUInteger retryGen = strongSelf->_generation;
            __weak __typeof__(self) retryWeak = strongSelf;
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong __typeof__(self) retrySelf = retryWeak;
                if (!retrySelf || retrySelf->_generation != retryGen || !retrySelf.appeared) return;
                [retrySelf attemptInstall];
            });
            return;
        }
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

    // CC button: next to the mute button when that slot is free; else next to the AirPlay button;
    // else, as a last resort, just above the bar's trailing end, aligned with the mute button.
    // No native control is moved or modified.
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
    _playerItem = player.currentItem;

    [player addObserver:self forKeyPath:@"muted" options:0 context:kMutedContext];
    _observingMuted = YES;
    [player addObserver:self forKeyPath:@"currentItem" options:0 context:kItemContext];
    _observingItem = YES;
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
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(settingsChanged:)
                                                 name:ApolloAutoCaptionsSettingsDidChangeNotification object:nil];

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

// Settings changes while paused: the time observer doesn't fire, so re-evaluate right away.
- (void)settingsChanged:(NSNotification *)note {
    [self tick];
}

#pragma mark - Player / item swaps

// Cheap identity check: the viewer's player is still the one our observers sit on, and its item is
// still the one installed. A nil viewer player (transient, e.g. during dismissal) is not a swap.
- (BOOL)playerSwapped {
    UIViewController *viewer = self.mediaViewer;
    AVPlayer *current = viewer ? ApolloMediaViewerPlayer(viewer) : nil;
    if (current && current != _player) return YES;
    return _player.currentItem != _playerItem;
}

// The swap is never handled inside a KVO callback or the time-observer block; removing those
// observers from inside their own callbacks is avoided. Main queue only.
- (void)scheduleSwapCheck {
    if (_swapCheckPending) return;
    _swapCheckPending = YES;
    NSUInteger gen = _generation;
    __weak __typeof__(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        __strong __typeof__(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf->_swapCheckPending = NO;
        if (strongSelf->_generation != gen || !strongSelf->_installed || ![strongSelf playerSwapped]) return;
        [strongSelf handlePlayerSwap];
    });
}

- (void)handlePlayerSwap {
    ApolloLog(@"AutoCaptions: player or item changed for %@; re-gating", _assetID);
    [self teardown];
    _override = ApolloAutoCaptionsOverrideNone;   // the new item is a new video and gets its own gate
    _loggedMissingAssetID = NO;
    _loggedControlsNotReady = NO;
    if (self.appeared) [self attemptInstall];     // viewDidLayoutSubviews also keeps retrying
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
    if ([self playerSwapped]) { [self scheduleSwapCheck]; return; }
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
        // In When Muted mode an unmute without an override keeps the track (re-muting brings
        // captions back), but an explicit CC Off stops an unfinished transcription; a later CC
        // tap re-acquires.
        if (_track.state == ApolloCaptionTrackStateFailed ||
            (_override == ApolloAutoCaptionsOverrideOff && _track &&
             _track.state != ApolloCaptionTrackStateFinished)) {
            [self releaseTrack];   // a later want retries
        }
        return;
    }

    if (service.modelState == ApolloCaptionModelStateFailed || service.modelState == ApolloCaptionModelStateUnsupported) {
        // Only an explicit CC On is answered with a message; the automatic When Muted / Always
        // path stays quiet and leaves the override alone.
        if (_override == ApolloAutoCaptionsOverrideOn) {
            [_button flashMessage:@"Captions aren't available right now"];
            _override = ApolloAutoCaptionsOverrideOff;
        }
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
    if ((track.state == ApolloCaptionTrackStateFinished && track.transcribedThrough <= 0) ||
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
    // One scalar read per tick (track.cues would copy the whole array under a lock).
    NSTimeInterval through = track.transcribedThrough;
    BOOL working = track.state == ApolloCaptionTrackStatePending ||
        (track.state == ApolloCaptionTrackStateTranscribing && (through <= 0 || through < t));
    _button.captionState = working ? ApolloCaptionButtonStateWorking : ApolloCaptionButtonStateOn;
}

- (void)captionButtonTapped:(id)sender {
    // A viewer that swaps its whole AVPlayer while paused is undetectable by
    // the currentItem KVO or the time observer, so the tap re-checks
    // synchronously (no polling by design). The new video gets its own gate;
    // handlePlayerSwap resets the override, so leave it untouched here.
    if (_installed && [self playerSwapped]) {
        ApolloLog(@"AutoCaptions: CC tap found a swapped player; re-gating");
        [self handlePlayerSwap];
        return;
    }
    // A failed model install is retried by an explicit CC tap; the serviceStateChanged -> tick
    // path acquires the track once the model is Ready (a repeat failure flashes once, override Off).
    if ([ApolloAutoCaptionsService shared].modelState == ApolloCaptionModelStateFailed) {
        _override = ApolloAutoCaptionsOverrideOn;
        ApolloLog(@"AutoCaptions: CC tap retrying model install");
        _modelInstallRequested = YES;
        [[ApolloAutoCaptionsService shared] installModelIfNeeded];
        _button.captionState = ApolloCaptionButtonStateWorking;
        [self tick];
        return;
    }
    BOOL wanted = [self captionsWanted];
    _override = wanted ? ApolloAutoCaptionsOverrideOff : ApolloAutoCaptionsOverrideOn;
    ApolloLog(@"AutoCaptions: CC tap override=%ld", (long)_override);
    [self tick];
}

#pragma mark - Button placement

// Pure read of native frames: is the 44x44 slot left of `anchor` free of every visible native
// control? Never reads the CC button's own frame, so the decision cannot oscillate.
- (BOOL)slotLeftOfAnchorIsFree:(UIView *)anchor {
    UIView *controls = _controlsView;
    UIView *row = anchor.superview;
    if (!controls || !anchor || !row || CGRectIsEmpty(anchor.bounds)) return NO;
    CGRect slot = CGRectMake(CGRectGetMinX(anchor.frame) - 4 - 44, CGRectGetMidY(anchor.frame) - 22, 44, 44);
    if (CGRectGetMinX(slot) < 0) return NO;
    static const char *kNames[] = {"timeRemainingLabel", "currentTimeLabel", "timeSlider", "playPauseButton",
                                   "back15Button", "forward15Button", "liveBroadcastLabel", "airPlayButton",
                                   "muteUnmuteButton"};
    for (size_t i = 0; i < sizeof(kNames) / sizeof(kNames[0]); i++) {
        UIView *v = ApolloObjectIvar(controls, kNames[i]);   // airPlayButton is optional (often nil)
        if (v == anchor) continue;
        if (![v isKindOfClass:[UIView class]] || !v.window || v.hidden || v.alpha < 0.01 || CGRectIsEmpty(v.bounds)) continue;
        CGRect r = CGRectInset([v convertRect:v.bounds toView:row], 1, 1);
        if (CGRectIntersectsRect(r, slot)) return NO;
    }
    return YES;
}

- (ApolloCCPlacement)desiredPlacement {
    UIView *mute = ApolloObjectIvar(_controlsView, "muteUnmuteButton");
    if ([mute isKindOfClass:[UIView class]] && [self slotLeftOfAnchorIsFree:mute]) return ApolloCCPlacementBesideMute;
    UIView *airPlay = ApolloObjectIvar(_controlsView, "airPlayButton");
    if ([airPlay isKindOfClass:[UIView class]] && airPlay.window && !airPlay.hidden && airPlay.alpha >= 0.01 &&
        !CGRectIsEmpty(airPlay.bounds) && airPlay.superview && [self slotLeftOfAnchorIsFree:airPlay]) {
        return ApolloCCPlacementBesideAirPlay;
    }
    return ApolloCCPlacementAboveBar;
}

// One-shot: runs from install, runTick and the rotation completion, never from a layout pass.
- (void)applyPlacement {
    ApolloCCPlacement placement = [self desiredPlacement];
    if (placement == _placement) return;
    UIView *controls = _controlsView;
    UIView *mute = ApolloObjectIvar(controls, "muteUnmuteButton");
    ApolloCaptionButton *button = _button;
    if (!button || !mute) return;

    NSArray<NSLayoutConstraint *> *constraints;
    if (placement == ApolloCCPlacementAboveBar) {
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
        UIView *anchor = placement == ApolloCCPlacementBesideMute ? mute : ApolloObjectIvar(controls, "airPlayButton");
        UIView *row = anchor.superview;   // the controls' content view, so the button stays inside the bar
        if (!row) return;
        [NSLayoutConstraint deactivateConstraints:_buttonConstraints];
        [button removeFromSuperview];
        [row addSubview:button];
        constraints = @[
            [button.widthAnchor constraintEqualToConstant:44],
            [button.heightAnchor constraintEqualToConstant:44],
            [button.centerYAnchor constraintEqualToAnchor:anchor.centerYAnchor],
            [button.trailingAnchor constraintEqualToAnchor:anchor.leadingAnchor constant:-4],
        ];
    }
    _buttonConstraints = constraints;
    [NSLayoutConstraint activateConstraints:constraints];
    _placement = placement;
    if (placement == ApolloCCPlacementAboveBar) {
        ApolloLog(@"AutoCaptions: CC placed above bar (no slot)");
    } else {
        ApolloLog(@"AutoCaptions: CC placement %@", placement == ApolloCCPlacementBesideMute ? @"beside-mute" : @"beside-airplay");
    }
    [self applyButtonVisibility];
    [self updateBottomInsetAnimated:NO];
}

// Above the bar the button isn't a descendant of the controls, so it mirrors their fade itself.
- (void)applyButtonVisibility {
    BOOL surfaceOn = sAutoCaptionsEnabled && sAutoCaptionsFullscreen;
    UIView *controls = _controlsView;
    if (_placement == ApolloCCPlacementAboveBar) {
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
    [_overlay refitToCurrentWidth];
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
        if (_placement == ApolloCCPlacementAboveBar && _button && !_button.hidden) inset += 52;   // 44 + 8: clear the floating CC button too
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
        // `muted` can change off the main thread; tick touches UIKit state, so hop to main.
        if ([NSThread isMainThread]) {
            [self tick];
        } else {
            __weak __typeof__(self) weakSelf = self;
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong __typeof__(self) strongSelf = weakSelf;
                [strongSelf tick];
            });
        }
    } else if (context == kItemContext) {
        if ([NSThread isMainThread]) {
            [self scheduleSwapCheck];
        } else {
            __weak __typeof__(self) weakSelf = self;
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong __typeof__(self) strongSelf = weakSelf;
                [strongSelf scheduleSwapCheck];
            });
        }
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
    if (_observingItem) {
        [_player removeObserver:self forKeyPath:@"currentItem" context:kItemContext];
        _observingItem = NO;
    }
    _player = nil;
    _playerItem = nil;
    if (_observingControls) {
        [_controlsView removeObserver:self forKeyPath:@"alpha" context:kControlsContext];
        [_controlsView removeObserver:self forKeyPath:@"hidden" context:kControlsContext];
        _observingControls = NO;
    }
    _controlsView = nil;
    [[NSNotificationCenter defaultCenter] removeObserver:self name:ApolloAutoCaptionsSettingsDidChangeNotification object:nil];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self releaseTrack];
    [_button removeFromSuperview];
    _buttonConstraints = nil;
    _placement = ApolloCCPlacementNone;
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
    [page didAppear];
}

// Retry while appeared: the controls/player may not exist yet at viewDidAppear (same approach as
// InstallHoldSpeed in ApolloVideoHoldSpeed.xm). The attempt is deferred to the next main-queue
// turn and coalesced, because the install adds subviews, activates constraints and calls
// layoutIfNeeded, none of which may happen inside the layout pass.
- (void)viewDidLayoutSubviews {
    %orig;
    ApolloAutoCaptionsPageController *page = AutoCaptionsPage((UIViewController *)self, NO);
    if (page.appeared) [page scheduleInstallAttempt];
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
