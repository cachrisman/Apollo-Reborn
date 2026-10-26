// ApolloYouTubePiP.xm
//
// System Picture in Picture for Apollo's fullscreen YouTube player, gated on the
// existing "Enable PiP When Leaving App" setting (sPiPNativeEnabled). With the
// setting off this module changes nothing.
//
// Apollo's YouTube player is a YouTubeWebView (WKWebView) driven by
// YouTubePlayerController. Three things stand between it and system PiP, all
// proven on a device by a spike:
//   1. Apollo builds the web view's configuration with
//      allowsPictureInPictureMediaPlayback = NO, which is why WebKit's native
//      fullscreen player has no PiP button. We flip it to YES. We leave
//      allowsInlineMediaPlayback alone (the video stays in WebKit's fullscreen
//      player) and leave YouTube's own disablePictureInPicture attribute alone.
//   2. When PiP starts, WebKit hides its fullscreen window. The controller
//      listens for that (windowBecameHidden) and tears the player down, which
//      ends PiP at once. We hold that handler while the video is in PiP and run
//      it when PiP closes back to inline.
//   3. The audio session has to be Playback while in PiP (Apollo defaults to
//      Ambient, which the ring/silent switch mutes), and Ambient again after.
//
// WebKit reports the video's presentation mode (inline / fullscreen /
// picture-in-picture) to a user script we inject into every frame (YouTube's
// player lives in an iframe); the script posts it to a message handler.
//
// The in-app PiP sound settings (ApolloPictureInPicture.xm) do not apply here:
// system PiP is the web view's own, not an AVPlayer we own.
//
// Logs: os_log subsystem "apollofix", tag [YTPiP].

#import <WebKit/WebKit.h>
#import <AVFoundation/AVFoundation.h>
#import <AVKit/AVKit.h>
#import "ApolloClasses.h"
#import "ApolloCommon.h"
#import "ApolloState.h"

static NSString *const kYTPiPMessageName = @"apolloYouTubePiP";

// How long after the window hides to decide whether the video went into PiP.
// WebKit's presentation-mode event can arrive after the window-hidden
// notification; the spike measured it landing within this window.
static const NSTimeInterval kYTPiPModeSettleDelay = 0.6;

// The video's last reported presentation mode. The message handler cannot see
// the controller, and there is only one fullscreen YouTube player at a time, so
// one global is enough. Reset to inline whenever a new YouTube player is built.
static NSString *sYTPiPMode = @"inline";

// Apollo's window-hidden teardown for one controller. It goes into the map the
// moment the notification arrives (so a new player starting inside the settle
// window still sees and runs it) and is "decided" once the settle delay has
// confirmed the video is in PiP. The presentation-mode events only act on
// decided entries: a transient mode report while PiP is still starting must
// not run the teardown that PiP depends on being held.
@interface ApolloYTPiPHeldTeardown : NSObject
@property (nonatomic, copy) dispatch_block_t block;
@property (nonatomic, assign) BOOL decided;
@end

@implementation ApolloYTPiPHeldTeardown
@end

// Weak controller keys (a controller that goes away drops its entry) to strong
// entries. At most one per controller, the FIRST kept (the spike's device-proven
// behaviour). Only touched on the main thread.
static NSMapTable<id, ApolloYTPiPHeldTeardown *> *sYTPiPHeld;

// YES while PiP needs the audio session at Playback; it drives the downgrade
// veto in ApolloYTPiP_ShouldBlockAudioSessionDowngrade.
static BOOL sYTPiPSessionRaised = NO;

// YES only when we ourselves moved the category from something else to
// Playback (setCategory: succeeded), so the restore sets Ambient only for a
// category we changed and never under someone else's Playback session.
static BOOL sYTPiPCategoryChanged = NO;

// The YouTube web view built most recently; presentation-mode reports from any
// other view are stale. Weak, so it clears when that view goes away.
static __weak WKWebView *sYTPiPCurrentWebView;

// Present in kYTPiPScript's source; lets a reused content controller be checked
// for an existing copy. Keep the two in step.
static NSString *const kYTPiPScriptMarker = @"window.__apolloYTPiP = true;";

static NSString *const kYTPiPScript = @""
"(function () {"
"  if (window.__apolloYTPiP) { return; }"
"  window.__apolloYTPiP = true;"
"  function post(m) { try { window.webkit.messageHandlers.apolloYouTubePiP.postMessage(m); } catch (e) {} }"
"  function wire(v) {"
"    if (v.__apolloYTPiP) { return; }"
"    v.__apolloYTPiP = true;"
"    v.addEventListener('webkitpresentationmodechanged', function () { post('mode:' + v.webkitPresentationMode); });"
"  }"
"  function scan() { var vs = document.getElementsByTagName('video'); for (var i = 0; i < vs.length; i++) { wire(vs[i]); } }"
"  new MutationObserver(scan).observe(document, { childList: true, subtree: true });"
"  scan();"
"})();";

#pragma mark - Audio session

// Playback + active for the duration of PiP. Apollo keeps the session in
// Ambient, which the ring/silent switch mutes.
static void ApolloYTPiPRaiseSession(void) {
    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSString *before = session.category;
    NSError *error = nil;
    [session setCategory:AVAudioSessionCategoryPlayback error:&error];
    NSError *activeError = nil;
    [session setActive:YES error:&activeError];
    BOOL nowPlayback = [session.category isEqualToString:AVAudioSessionCategoryPlayback];
    // "We need Playback for PiP": drives the downgrade veto. It follows the
    // category, not setActive, and is set even when Playback was already there
    // (another video's), because PiP needs it kept either way.
    sYTPiPSessionRaised = nowPlayback;
    // "Ambient is ours to restore": only when this call moved the category from
    // something else to Playback. A category that was already Playback belongs
    // to whoever set it, and a failed setCategory changed nothing. A failed
    // setActive with a successful category still needs the restore.
    // Sticky until the restore runs: PiP restored to fullscreen deliberately
    // keeps Playback (and this flag), so re-entering PiP finds Playback already
    // set, and that must not hand ownership away and leave Playback stuck.
    sYTPiPCategoryChanged = sYTPiPCategoryChanged
        || (nowPlayback && !error && ![before isEqualToString:AVAudioSessionCategoryPlayback]);
    ApolloLog(@"[YTPiP] audio session %@ -> %@ for PiP (setCategory error=%@, setActive error=%@, raised=%d, categoryChanged=%d)",
              before, session.category, error, activeError, (int)sYTPiPSessionRaised, (int)sYTPiPCategoryChanged);
}

// Back to Apollo's Ambient default, but only if we raised it. The call goes
// through ApolloVideoUnmute's AVAudioSession hook, which vetoes Ambient while it
// protects an auto-unmuted feed player (sAutoUnmutedPlayer); in that case that
// path owns the session, the veto stands, and the log shows it.
static void ApolloYTPiPRestoreSession(NSString *reason) {
    if (!sYTPiPSessionRaised) return;
    // Cleared BEFORE the Ambient call: ApolloVideoUnmute's AVAudioSession hook
    // consults ApolloYTPiP_ShouldBlockAudioSessionDowngrade(), which would
    // otherwise veto this very restore.
    sYTPiPSessionRaised = NO;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSString *before = session.category;
    if (!sYTPiPCategoryChanged) {
        ApolloLog(@"[YTPiP] audio session restore (%@): category %@ was not ours to restore, leaving it", reason, before);
        return;
    }
    sYTPiPCategoryChanged = NO;
    NSError *error = nil;
    [session setCategory:AVAudioSessionCategoryAmbient error:&error];
    ApolloLog(@"[YTPiP] audio session restore (%@): %@ -> %@ (error=%@)", reason, before, session.category, error);
}

#pragma mark - Held teardown bookkeeping

// Removes held teardowns, and runs them when `run` is YES. `decidedOnly` limits
// it to entries the settle delay confirmed as in PiP (what the inline event and
// a fullscreen entered from somewhere other than PiP act on); a PiP restored to
// fullscreen and a new player flush everything, pending entries included.
// Each entry is taken out of the map before any block runs, so a block runs at
// most once however the entry points interleave. Returns how many were flushed.
static NSUInteger ApolloYTPiPFlushHeld(BOOL run, BOOL decidedOnly, NSString *reason) {
    NSMutableArray<id> *keys = [NSMutableArray array];
    NSMutableArray<dispatch_block_t> *blocks = [NSMutableArray array];
    for (id key in sYTPiPHeld.keyEnumerator.allObjects) {
        ApolloYTPiPHeldTeardown *entry = [sYTPiPHeld objectForKey:key];
        if (!entry || (decidedOnly && !entry.decided)) continue;
        [keys addObject:key];
        if (entry.block) [blocks addObject:entry.block];
    }
    for (id key in keys) [sYTPiPHeld removeObjectForKey:key];
    if (keys.count == 0) return 0;
    ApolloLog(@"[YTPiP] %@ — %@ %lu held teardown(s)", reason, run ? @"running" : @"dropping", (unsigned long)keys.count);
    if (run) {
        for (dispatch_block_t block in blocks) block();
        ApolloYTPiPRestoreSession(reason);
    }
    return keys.count;
}

// Consulted by ApolloVideoUnmute's AVAudioSession hooks. Apollo's mute dance for
// a feed video leaving the screen sets Ambient then deactivates the session,
// which would silence the Playback session YouTube's PiP needs (and the ring/
// silent switch then mutes it). Vetoed only while we have raised the session
// and the video is in PiP; the restore clears sYTPiPSessionRaised first.
BOOL ApolloYTPiP_ShouldBlockAudioSessionDowngrade(void) {
    // Deliberately silent: the caller evaluates this before it looks at the
    // category, so it runs for non-downgrades too (including our own re-raise
    // to Playback). ApolloVideoUnmute's existing "Blocking setCategory:Ambient"
    // logs mark the actual vetoes.
    return sYTPiPSessionRaised && [sYTPiPMode isEqualToString:@"picture-in-picture"];
}

#pragma mark - Message handler

@interface ApolloYouTubePiPHandler : NSObject <WKScriptMessageHandler>
@end

@implementation ApolloYouTubePiPHandler

- (void)userContentController:(WKUserContentController *)userContentController
      didReceiveScriptMessage:(WKScriptMessage *)message {
    NSString *body = [message.body isKindOfClass:[NSString class]] ? message.body : nil;
    if (![body hasPrefix:@"mode:"]) return;
    // Only the current YouTube web view speaks for the player: a stale report
    // from an older view must not run a later video's teardown.
    if (message.webView != sYTPiPCurrentWebView) {
        ApolloLog(@"[YTPiP] ignoring %@ from a web view that is not the current YouTube player", body);
        return;
    }
    NSString *mode = [body substringFromIndex:5];
    if (mode.length > 40) mode = [mode substringToIndex:40];
    if ([mode isEqualToString:sYTPiPMode]) return;
    ApolloLog(@"[YTPiP] presentation mode %@ -> %@", sYTPiPMode, mode);
    // Captured before the update: the fullscreen branch must tell a PiP restore
    // from a plain inline -> fullscreen transition.
    NSString *previousMode = sYTPiPMode;
    sYTPiPMode = [mode copy];

    if ([mode isEqualToString:@"picture-in-picture"]) {
        ApolloYTPiPRaiseSession();
    } else if ([mode isEqualToString:@"inline"]) {
        // PiP closed straight back to inline: run the teardown Apollo wanted
        // when its fullscreen window hid.
        ApolloYTPiPFlushHeld(YES, YES, @"PiP ended inline");
        // Even with nothing held, a PiP that ends must not leave the session
        // at Playback.
        ApolloYTPiPRestoreSession(@"PiP ended inline");
    } else if ([mode isEqualToString:@"fullscreen"]) {
        // Fullscreen after PiP means the user restored PiP to the fullscreen
        // player: Apollo's window is showing again, so no held teardown
        // applies, decided or not. Drop every entry without running it
        // (decidedOnly NO): an undecided entry still inside its settle window
        // would otherwise run Apollo's teardown against the restored player;
        // its settle callback now finds the entry gone and skips. The later
        // exit from fullscreen hides the window again and takes Apollo's normal
        // path.
        // Fullscreen after anything else (a plain inline -> fullscreen
        // transition) is not a restore: a teardown that windowBecameHidden
        // registered inside its settle window is still Apollo's normal cleanup,
        // so only the entries already decided as PiP are dropped, as before.
        // The session is deliberately left at Playback while the restored
        // fullscreen video plays: it keeps its sound (the downgrade veto only
        // applies in PiP mode), and the later exit from fullscreen goes through
        // the settle path, which restores it.
        BOOL restoredFromPiP = [previousMode isEqualToString:@"picture-in-picture"];
        ApolloYTPiPFlushHeld(NO, !restoredFromPiP,
                             restoredFromPiP ? @"PiP restored to fullscreen" : @"fullscreen entered (not from PiP)");
    }
}

@end

#pragma mark - Hooks

%hook WKWebView

// YouTubeWebView's Swift initializer reaches WKWebView through super, so this
// base implementation is the reliable entry point (ApolloYouTubeCaptions.xm
// hooks the same method; both call %orig).
- (id)initWithFrame:(CGRect)frame configuration:(WKWebViewConfiguration *)configuration {
    // Every WKWebView in the process comes through here; only Apollo's YouTube
    // player is ours to touch.
    if (!ApolloClassYouTubeWebView || ![self isKindOfClass:ApolloClassYouTubeWebView]) return %orig;

    // A new player starts: a previous player still in PiP has to be torn down
    // first. Done regardless of the setting, since it only ever acts on a
    // teardown we held earlier.
    ApolloYTPiPFlushHeld(YES, NO, @"new YouTube player — ending the previous PiP");
    // The flush restores the session only when it ran a held teardown. A previous
    // player that left with nothing held (e.g. restored to fullscreen, then
    // dismissed) would otherwise keep Playback and the sticky ownership flag for
    // this one. A no-op when the session was never raised.
    ApolloYTPiPRestoreSession(@"new YouTube player");

    // A new player starts inline, whatever the setting: a stale mode from the
    // previous player must not survive turning the setting off.
    sYTPiPMode = @"inline";

    if (!sPiPNativeEnabled) {
        WKWebView *plain = %orig;
        sYTPiPCurrentWebView = plain;
        return plain;
    }

    ApolloLog(@"[YTPiP] YouTube web view: allowsPictureInPictureMediaPlayback was %d — forcing YES",
              configuration.allowsPictureInPictureMediaPlayback);
    configuration.allowsPictureInPictureMediaPlayback = YES;

    static ApolloYouTubePiPHandler *handler;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        handler = [ApolloYouTubePiPHandler new];
    });
    WKUserContentController *controller = configuration.userContentController;
    // Apollo may reuse one content controller across videos: add the script
    // only if an earlier video's copy isn't already there.
    BOOL scriptPresent = NO;
    for (WKUserScript *script in controller.userScripts) {
        if ([script.source containsString:kYTPiPScriptMarker]) { scriptPresent = YES; break; }
    }
    if (!scriptPresent) {
        [controller addUserScript:[[WKUserScript alloc] initWithSource:kYTPiPScript
                                                         injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                                      forMainFrameOnly:NO]];
    }
    // Remove-then-add keeps the handler registration safe on a reused
    // controller: adding a name that already exists raises in WebKit, and
    // removing one that doesn't is a no-op.
    [controller removeScriptMessageHandlerForName:kYTPiPMessageName];
    [controller addScriptMessageHandler:handler name:kYTPiPMessageName];
    WKWebView *result = %orig;
    sYTPiPCurrentWebView = result;
    return result;
}

%end

%hook _TtC6Apollo23YouTubePlayerController

- (void)windowBecameHiddenNotificationWithNotification:(NSNotification *)notification {
    if (!sPiPNativeEnabled) {
        %orig;
        return;
    }
    id notificationObject = notification.object;
    ApolloLog(@"[YTPiP] windowBecameHidden (mode=%@, object=%@ %p)", sYTPiPMode,
              NSStringFromClass([notificationObject class]), notificationObject);

    // The controller is only ever held weakly: a controller that goes away
    // while we wait or hold is simply not torn down (it already is). `self` in
    // a hook is __unsafe_unretained, so the blocks below capture a __weak copy
    // and re-strongify. The inner `self` shadows the hook's so %orig(...) calls
    // Apollo's handler on the strong reference.
    __weak id weakController = self;
    NSNotification *capturedNotification = notification;

    dispatch_block_t teardown = ^{
        __strong id strongController = weakController;
        if (!strongController) {
            ApolloLog(@"[YTPiP] held teardown skipped: controller already gone");
            return;
        }
        id self = strongController;
        ApolloLog(@"[YTPiP] running Apollo's window-hidden handler");
        %orig(capturedNotification);
    };

    // Register the teardown right away so a new player starting inside the
    // settle window below still finds and runs it. The notification can fire
    // more than once per PiP session: the FIRST entry per controller is kept
    // (the spike's device-proven behaviour) and later ones are dropped, so the
    // teardown runs exactly once.
    ApolloYTPiPHeldTeardown *registeredEntry = nil;
    {
        __strong id controllerNow = weakController;
        if (!controllerNow) {
            ApolloLog(@"[YTPiP] windowBecameHidden ignored: controller already gone");
            return;
        }
        if ([sYTPiPHeld objectForKey:controllerNow]) {
            // A dropped duplicate schedules no settle decision of its own: the
            // first entry's settle covers it, and a stale one could otherwise
            // act on a later entry for the same controller.
            ApolloLog(@"[YTPiP] duplicate windowBecameHidden dropped; keeping the first teardown (object=%@ %p)",
                      NSStringFromClass([notificationObject class]), notificationObject);
            return;
        }
        registeredEntry = [ApolloYTPiPHeldTeardown new];
        registeredEntry.block = teardown;
        [sYTPiPHeld setObject:registeredEntry forKey:controllerNow];
        ApolloLog(@"[YTPiP] teardown registered, deciding in %.1fs (object=%@ %p)", kYTPiPModeSettleDelay,
                  NSStringFromClass([notificationObject class]), notificationObject);
    }

    // WebKit's presentation-mode event may arrive after the window hides, so
    // decide a beat later. In PiP the entry stays held (and is marked decided so
    // the mode events may act on it); otherwise the teardown runs now.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kYTPiPModeSettleDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong id controller = weakController;
        if (!controller) {
            ApolloLog(@"[YTPiP] settle decision skipped: controller already gone");
            return;
        }
        // Act only on the entry this notification registered. If it was flushed
        // meanwhile (new player, PiP ended or restored) and the controller has
        // since registered a different one, that one belongs to its own settle.
        ApolloYTPiPHeldTeardown *entry = registeredEntry;
        if ([sYTPiPHeld objectForKey:controller] != entry) {
            ApolloLog(@"[YTPiP] settle decision skipped: its teardown was already flushed or replaced");
            return;
        }
        if ([sYTPiPMode isEqualToString:@"picture-in-picture"]) {
            entry.decided = YES;
            ApolloLog(@"[YTPiP] video is in PiP — holding Apollo's teardown until PiP closes");
        } else {
            [sYTPiPHeld removeObjectForKey:controller];
            entry.block();
            ApolloYTPiPRestoreSession(@"window hidden outside PiP");
        }
    });
}

// windowBecameVisible is deliberately left unhooked.

%end

%ctor {
    if (!ApolloClassYouTubeWebView || !ApolloClassYouTubePlayerController) {
        ApolloLog(@"[YTPiP] YouTube classes missing; not installed");
        return;
    }
    sYTPiPHeld = [NSMapTable weakToStrongObjectsMapTable];
    %init;
    ApolloLog(@"[YTPiP] installed (AVPiP supported=%d)", [AVPictureInPictureController isPictureInPictureSupported]);
}
