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

// Apollo's window-hidden teardown, held back while the video is in PiP.
// Weak controller keys (a controller that goes away drops its entry) to strong
// blocks. Only touched on the main thread.
static NSMapTable<id, dispatch_block_t> *sYTPiPHeld;

// YES while we have raised the audio session to Playback for PiP, so we only
// restore Ambient if we changed it.
static BOOL sYTPiPSessionRaised = NO;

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
    sYTPiPSessionRaised = YES;
    ApolloLog(@"[YTPiP] audio session %@ -> %@ for PiP (setCategory error=%@, setActive error=%@)",
              before, session.category, error, activeError);
}

// Back to Apollo's Ambient default, but only if we raised it. The call goes
// through ApolloVideoUnmute's AVAudioSession hook, which vetoes Ambient only
// while it protects an auto-unmuted feed player (sAutoUnmutedPlayer); in that
// case that path owns the session, the veto stands, and the log shows it.
static void ApolloYTPiPRestoreSession(NSString *reason) {
    if (!sYTPiPSessionRaised) return;
    sYTPiPSessionRaised = NO;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSString *before = session.category;
    NSError *error = nil;
    [session setCategory:AVAudioSessionCategoryAmbient error:&error];
    ApolloLog(@"[YTPiP] audio session restore (%@): %@ -> %@ (error=%@)", reason, before, session.category, error);
}

#pragma mark - Held teardown bookkeeping

// Removes every held teardown, and runs them when `run` is YES. Each block is
// taken out of the map before any runs, so a block runs at most once however
// the entry points interleave. Returns how many were held.
static NSUInteger ApolloYTPiPFlushHeld(BOOL run, NSString *reason) {
    NSArray<dispatch_block_t> *blocks = sYTPiPHeld.objectEnumerator.allObjects;
    [sYTPiPHeld removeAllObjects];
    if (blocks.count == 0) return 0;
    ApolloLog(@"[YTPiP] %@ — %@ %lu held teardown(s)", reason, run ? @"running" : @"dropping", (unsigned long)blocks.count);
    if (run) {
        for (dispatch_block_t block in blocks) block();
        ApolloYTPiPRestoreSession(reason);
    }
    return blocks.count;
}

#pragma mark - Message handler

@interface ApolloYouTubePiPHandler : NSObject <WKScriptMessageHandler>
@end

@implementation ApolloYouTubePiPHandler

- (void)userContentController:(WKUserContentController *)userContentController
      didReceiveScriptMessage:(WKScriptMessage *)message {
    NSString *body = [message.body isKindOfClass:[NSString class]] ? message.body : nil;
    if (![body hasPrefix:@"mode:"]) return;
    NSString *mode = [body substringFromIndex:5];
    if (mode.length > 40) mode = [mode substringToIndex:40];
    if ([mode isEqualToString:sYTPiPMode]) return;
    ApolloLog(@"[YTPiP] presentation mode %@ -> %@", sYTPiPMode, mode);
    sYTPiPMode = [mode copy];

    if ([mode isEqualToString:@"picture-in-picture"]) {
        ApolloYTPiPRaiseSession();
    } else if ([mode isEqualToString:@"inline"]) {
        // PiP closed straight back to inline: run the teardown Apollo wanted
        // when its fullscreen window hid.
        ApolloYTPiPFlushHeld(YES, @"PiP ended inline");
    } else if ([mode isEqualToString:@"fullscreen"]) {
        // PiP restored to the fullscreen player: Apollo's window is visible
        // again, so the held teardown no longer applies. Drop it without
        // running; the later exit from fullscreen hides the window again and
        // takes Apollo's normal path.
        ApolloYTPiPFlushHeld(NO, @"PiP restored to fullscreen");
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
    ApolloYTPiPFlushHeld(YES, @"new YouTube player — ending the previous PiP");

    if (!sPiPNativeEnabled) return %orig;

    ApolloLog(@"[YTPiP] YouTube web view: allowsPictureInPictureMediaPlayback was %d — forcing YES",
              configuration.allowsPictureInPictureMediaPlayback);
    configuration.allowsPictureInPictureMediaPlayback = YES;

    static ApolloYouTubePiPHandler *handler;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        handler = [ApolloYouTubePiPHandler new];
    });
    WKUserContentController *controller = configuration.userContentController;
    [controller addUserScript:[[WKUserScript alloc] initWithSource:kYTPiPScript
                                                     injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                                  forMainFrameOnly:NO]];
    [controller removeScriptMessageHandlerForName:kYTPiPMessageName];
    [controller addScriptMessageHandler:handler name:kYTPiPMessageName];
    sYTPiPMode = @"inline";
    return %orig;
}

%end

%hook _TtC6Apollo23YouTubePlayerController

- (void)windowBecameHiddenNotificationWithNotification:(NSNotification *)notification {
    if (!sPiPNativeEnabled) {
        %orig;
        return;
    }
    ApolloLog(@"[YTPiP] windowBecameHidden (mode=%@)", sYTPiPMode);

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

    // WebKit's presentation-mode event may arrive after the window hides, so
    // decide a beat later.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kYTPiPModeSettleDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong id controller = weakController;
        if (!controller) return;
        if ([sYTPiPMode isEqualToString:@"picture-in-picture"]) {
            // The notification can fire more than once per PiP session; one
            // entry per controller keeps the teardown to a single run.
            BOOL replacing = [sYTPiPHeld objectForKey:controller] != nil;
            ApolloLog(@"[YTPiP] video is in PiP — %@ Apollo's teardown until PiP closes",
                      replacing ? @"still holding (replacing the earlier entry for)" : @"holding");
            [sYTPiPHeld setObject:teardown forKey:controller];
        } else {
            teardown();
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
