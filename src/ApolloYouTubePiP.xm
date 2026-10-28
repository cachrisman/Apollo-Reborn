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
// system PiP is the web view's own, not an AVPlayer we own. The two do share
// one process and one audio session, though, so they meet at three seams:
//   - Raising the session to Playback would make every Apollo AVPlayer that
//     reads muted == NO but was never deliberately unmuted (Apollo relies on
//     Ambient to keep those silent) audible at once: the raise mutes them
//     (ApolloVideoUnmute_MuteSilentPlayersForYouTubePiP, the card's
//     ApolloPiP_MuteSilentCardForYouTubePiP), and the inline visibility hooks
//     mute players that attach while the session stays raised.
//   - An Apollo video that deliberately takes the sound (a card claim, a feed
//     or header auto-unmute, a mute-button tap) pauses the YouTube PiP through
//     ApolloYTPiP_PauseForAppAudio, which posts a pause to the page script.
//   - The restore hands the session back (Ambient + inactive, notifying others)
//     unless another protector is live at that moment: a card holding the
//     sound, an auto-unmuted player, or an audible fullscreen player.
//
// Logs: os_log subsystem "apollofix", tag [YTPiP].

#import <WebKit/WebKit.h>
#import <AVFoundation/AVFoundation.h>
#import <AVKit/AVKit.h>
#import "ApolloClasses.h"
#import "ApolloCommon.h"
#import "ApolloState.h"
#import "ApolloPiPPolicy.h"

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

// The YouTube web view built most recently; presentation-mode reports from any
// other view are stale. Weak, so it clears when that view goes away.
static __weak WKWebView *sYTPiPCurrentWebView;

// YES while the current player's video is playing, from the page script's
// play/pause reports (phone pass F6). While it plays in PiP it holds back
// Apollo's automatic unmutes the way an audible card does under PiP Keeps
// Sound (ApolloYTPiP_HoldsBackAutomaticUnmute); its pause or the end of PiP
// releases them. Reset with every new player.
static BOOL sYTPiPPlaying = NO;

// YES while the current player is fullscreen after a restore from PiP; the
// hold-back continues through it, because that video is still the one the
// user is listening to.
static BOOL sYTPiPRestoredToFullscreen = NO;

// Provided by ApolloVideoUnmute.xm / ApolloPictureInPicture.xm (all three files
// are Logos/ObjC++, so these declarations mangle identically to the definitions).
// The raise mutes the Apollo players that Ambient alone kept silent; the restore
// asks whether anyone else still needs Playback before handing it back.
extern void ApolloVideoUnmute_MuteSilentPlayersForYouTubePiP(void);
extern BOOL ApolloVideoUnmute_ProtectsAudioSession(void);
extern void ApolloPiP_MuteSilentCardForYouTubePiP(void);
extern BOOL ApolloPiP_ShouldBlockAudioSessionDowngrade(void);
// The hold-back release: the card's release path re-applies the feed and a
// pending comments header (ApolloVideoUnmute.xm), unless a card holds the sound.
extern void ApolloVideoUnmute_PiPReleasedSound(void);
extern void ApolloVideoUnmute_PiPClaimedSound(void);
extern void ApolloVideoUnmute_YouTubePiPTookSound(void);
extern BOOL ApolloPiP_CardHoldsSound(void);
extern void ApolloPiP_YieldAudioToPlayer(AVPlayer *newAudiblePlayer, ApolloPiPSoundRequest request,
                                         BOOL cardHeldSound);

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
"    v.addEventListener('webkitpresentationmodechanged', function () { post('mode:' + v.webkitPresentationMode); post('play:' + (v.paused ? 0 : 1)); });"
"    v.addEventListener('playing', function () { post('play:1'); });"
"    v.addEventListener('pause', function () { post('play:0'); });"
"    v.addEventListener('ended', function () { post('play:0'); });"
"    if (!v.paused) { post('play:1'); }"
"  }"
"  function scan() { var vs = document.getElementsByTagName('video'); for (var i = 0; i < vs.length; i++) { wire(vs[i]); } }"
"  new MutationObserver(scan).observe(document, { childList: true, subtree: true });"
"  scan();"
// Pause bridge (ApolloYTPiP_PauseForAppAudio): the native side calls
// window.__apolloYTPiPPause() in the main frame; each frame pauses its own
// <video> elements and forwards the request to its iframes (YouTube's player
// lives one iframe down). Pausing a PiP video keeps the PiP window up, paused.
// Conditional at execution time, not at request time: evaluateJavaScript is
// asynchronous, so a request made while the video was in PiP can land after
// PiP ended, when the same element (or a new video) plays inline or
// fullscreen again. Only a video still in picture-in-picture is paused; the
// mode read is the one the mode reports above use.
"  function pauseAll() {"
"    var n = 0; var vs = document.getElementsByTagName('video');"
"    for (var i = 0; i < vs.length; i++) {"
"      try { if (!vs[i].paused && vs[i].webkitPresentationMode === 'picture-in-picture') { vs[i].pause(); n++; } } catch (e) {}"
"    }"
"    var fs = document.getElementsByTagName('iframe');"
"    for (var j = 0; j < fs.length; j++) { try { fs[j].contentWindow.postMessage('apolloYTPiP:pause', '*'); } catch (e) {} }"
"    return n;"
"  }"
"  window.__apolloYTPiPPause = pauseAll;"
"  window.addEventListener('message', function (e) { if (e && e.data === 'apolloYTPiP:pause') { pauseAll(); } });"
"})();";

#pragma mark - Audio session

// Playback + MixWithOthers + active for the duration of PiP. Apollo keeps the
// session in Ambient, which the ring/silent switch mutes.
//
// Mixable on purpose (phone pass F3/F3b, phone4.logarchive): YouTube's audio
// plays from WebKit's GPU-process session, not this one, and a non-mixable
// Playback activation here interrupted it — the PiP paused itself under a
// second after entering, the first play tap was undone by the interruption,
// and from then on any Apollo player starting (even muted) paused YouTube and
// YouTube resuming froze Apollo's players. Mixable, neither interrupts the
// other. An Apollo video that deliberately takes the sound still goes
// non-mixable (ActivatePlaybackAudioSession, the card's claim) and pauses the
// YouTube PiP through ApolloYTPiP_PauseForAppAudio; once it lets go, the
// vetoed downgrade comes back here (ApolloYTPiP_ReassertMixableSession).
static void ApolloYTPiPRaiseSession(void) {
    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSString *before = session.category;
    NSError *error = nil;
    [session setCategory:AVAudioSessionCategoryPlayback
                    mode:AVAudioSessionModeDefault
                 options:AVAudioSessionCategoryOptionMixWithOthers
                   error:&error];
    NSError *activeError = nil;
    [session setActive:YES error:&activeError];
    BOOL nowPlayback = [session.category isEqualToString:AVAudioSessionCategoryPlayback];
    // "We need Playback for PiP": drives the downgrade veto. It follows the
    // category, not setActive, and is set even when Playback was already there
    // (another video's), because PiP needs it kept either way. Who set
    // Playback first does not matter to the restore either: it hands the
    // session back whenever nobody else needs it at that moment.
    sYTPiPSessionRaised = nowPlayback;
    ApolloLog(@"[YTPiP] audio session %@ -> %@ (mixable=%d) for PiP (setCategory error=%@, setActive error=%@, raised=%d)",
              before, session.category, (int)((session.categoryOptions & AVAudioSessionCategoryOptionMixWithOthers) != 0),
              error, activeError, (int)sYTPiPSessionRaised);
    if (nowPlayback) {
        // Playback (mixable or not, the silent switch no longer applies) makes every Apollo AVPlayer that reads
        // muted == NO audible, including the ones Ambient alone kept silent (a
        // fresh comments header player, a card that adopted one). Mute those
        // now; players with a deliberate-unmute record (an auto-unmuted
        // player, a card that claimed the session) keep their sound. Players
        // that attach while the session stays raised are muted by the inline
        // visibility hooks in ApolloVideoUnmute.xm.
        ApolloVideoUnmute_MuteSilentPlayersForYouTubePiP();
        ApolloPiP_MuteSilentCardForYouTubePiP();
    }
}

// Back to Apollo's Ambient default once PiP no longer needs Playback, whoever
// set Playback first: Ambient + inactive with NotifyOthersOnDeactivation (the
// user's interrupted music gets its resume cue), the same hand-back the card's
// teardown does. Not while another protector is live at this moment: a card
// holding the sound (or its System PiP / inline shield), or a live audible
// player with a deliberate-unmute record (auto-unmuted, a feed or comments-
// header video the user unmuted, the fullscreen viewer's) — the session is theirs then, and
// they hand it back on their own paths. ApolloVideoUnmute's AVAudioSession
// hooks veto the same cases independently, so the check here mostly decides
// what the log says.
static void ApolloYTPiPRestoreSession(NSString *reason) {
    if (!sYTPiPSessionRaised) return;
    // Cleared BEFORE the Ambient call: ApolloVideoUnmute's AVAudioSession hook
    // consults ApolloYTPiP_ShouldBlockAudioSessionDowngrade(), which would
    // otherwise veto this very restore.
    sYTPiPSessionRaised = NO;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSString *before = session.category;
    BOOL cardProtects = ApolloPiP_ShouldBlockAudioSessionDowngrade();
    BOOL unmuteProtects = ApolloVideoUnmute_ProtectsAudioSession();
    if (cardProtects || unmuteProtects) {
        ApolloLog(@"[YTPiP] audio session restore (%@): leaving %@ — another protector holds it (card=%d, unmute=%d)",
                  reason, before, (int)cardProtects, (int)unmuteProtects);
        return;
    }
    NSError *error = nil;
    [session setCategory:AVAudioSessionCategoryAmbient error:&error];
    NSError *activeError = nil;
    [session setActive:NO
           withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                 error:&activeError];
    ApolloLog(@"[YTPiP] audio session restore (%@): %@ -> %@ (setCategory error=%@, setActive error=%@)",
              reason, before, session.category, error, activeError);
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

// Consulted by ApolloPictureInPicture.xm's PiPPlayerIsDeliberatelyAudible: a
// Playback category is that function's evidence of a deliberate unmute, which
// our raise would fake for every Apollo player. YES from the raise until the
// restore, in any presentation mode (a PiP restored to fullscreen keeps it).
BOOL ApolloYTPiP_SessionRaised(void) {
    return sYTPiPSessionRaised;
}

// An Ambient downgrade was vetoed only because the video is in PiP (no Apollo
// video holds the sound any more), or a card handed back silently under the
// raise: keep Playback, but mixable again, as the raise set it. A card or an
// unmuted video that had the sound made it non-mixable, and a non-mixable
// Apollo session and WebKit's own YouTube session interrupt each other.
void ApolloYTPiP_ReassertMixableSession(NSString *why) {
    if (!sYTPiPSessionRaised) return;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    BOOL mixable = (session.categoryOptions & AVAudioSessionCategoryOptionMixWithOthers) != 0;
    if ([session.category isEqualToString:AVAudioSessionCategoryPlayback] && mixable) return;
    NSError *error = nil;
    [session setCategory:AVAudioSessionCategoryPlayback
                    mode:AVAudioSessionModeDefault
                 options:AVAudioSessionCategoryOptionMixWithOthers
                   error:&error];
    ApolloLog(@"[YTPiP] %@ — Playback mixable again for the YouTube PiP (error=%@)", why, error);
}

// A YouTube video playing in system PiP holds back Apollo's automatic unmutes
// (feed auto-unmute, a comments header's), the way an audible card does under
// PiP Keeps Sound: Apollo's videos keep playing muted beside it until the user
// taps a speaker, which pauses YouTube (ApolloYTPiP_PauseForAppAudio). A PiP
// restored to fullscreen keeps holding until it is paused or exits fullscreen.
// Paused in PiP, it holds nothing back. No setting: the YouTube rules are fixed.
BOOL ApolloYTPiP_HoldsBackAutomaticUnmute(void) {
    return sYTPiPPlaying && ([sYTPiPMode isEqualToString:@"picture-in-picture"]
        || ([sYTPiPMode isEqualToString:@"fullscreen"] && sYTPiPRestoredToFullscreen));
}

// Call after any change to sYTPiPPlaying or sYTPiPMode, with what
// ApolloYTPiP_HoldsBackAutomaticUnmute() returned before it.
//   - Starts holding: the YouTube PiP now has the sound, so an Apollo video
//     that had it goes quiet (muted and marked, as for a card's claim). If a
//     card holds the sound, it yields as for a deliberate request (starting or
//     resuming YouTube PiP is never automatic): the user's "When Another Video
//     Gets Sound" setting decides (pause / mute / close), so two videos are
//     never audible together. The card's claim had made the session
//     non-mixable Playback, which interrupts WebKit's YouTube session (F3), so
//     the session is made mixable again afterwards. When the card stops
//     holding as a result (muted/rate KVO -> noteSoundHoldingChanged ->
//     ApolloVideoUnmute_PiPReleasedSound), no feed or header auto-unmute is
//     re-applied: sYTPiPPlaying/sYTPiPMode are already updated here, so
//     AutomaticUnmuteHeldBack() (which includes
//     ApolloYTPiP_HoldsBackAutomaticUnmute) is true, and the release path's
//     header and feed re-applies bail out and keep their records for the
//     YouTube PiP's own release.
//     With no card, every audible Apollo video goes quiet: the feed's audible
//     video, the tweak's auto-unmuted player, a comments header the user
//     unmuted by hand and the fullscreen viewer's player
//     (ApolloVideoUnmute_YouTubePiPTookSound). None of them is re-unmuted when
//     YouTube stops holding; the sound returns on a speaker tap.
//   - Stops holding (paused, or PiP ended): what it held back is re-applied
//     through the card's release path, unless a card holds the sound (that
//     card's release re-applies it later).
static void ApolloYTPiPNoteHoldChanged(BOOL wasHolding, NSString *why) {
    BOOL holds = ApolloYTPiP_HoldsBackAutomaticUnmute();
    if (holds == wasHolding) return;
    if (holds) {
        ApolloLog(@"[YTPiP] YouTube PiP playing (%@) — Apollo videos stay muted until a speaker tap", why);
        if (ApolloPiP_CardHoldsSound()) {
            ApolloLog(@"[YTPiP] a PiP card holds the sound — it yields to the YouTube PiP per the user's setting");
            // nil player: no Apollo video is taking the sound, the YouTube PiP is.
            ApolloPiP_YieldAudioToPlayer(nil, ApolloPiPSoundRequestManualTap, YES);
            // The card's claim made the session non-mixable Playback; mix again
            // so WebKit's YouTube session is not interrupted (F3).
            ApolloYTPiP_ReassertMixableSession(@"a PiP card yielded to the YouTube PiP");
        } else {
            // No card: silence every Apollo video that is audible, not just
            // the feed's and the auto-unmuted one - also a comments header the
            // user unmuted by hand and the fullscreen viewer's player, so none
            // is audible next to the YouTube PiP.
            ApolloVideoUnmute_YouTubePiPTookSound();
        }
        return;
    }
    if (ApolloPiP_CardHoldsSound()) {
        ApolloLog(@"[YTPiP] YouTube PiP stopped holding the sound (%@) — a card holds it, its release re-applies the feed", why);
        return;
    }
    ApolloLog(@"[YTPiP] YouTube PiP stopped holding the sound (%@) — re-applying what it held back", why);
    ApolloVideoUnmute_PiPReleasedSound();
}

// An Apollo video deliberately took the sound (a card claim, a feed or header
// auto-unmute, a mute-button tap): pause the YouTube PiP so the two never play
// together — same process, same session, so iOS does not arbitrate for us.
// Only while the video is actually in PiP; a fullscreen or inline YouTube
// player is on screen, where the user is looking, and keeps its own controls.
// The page script's pause runs in the main frame and fans out to the iframes
// (see kYTPiPScript). The request is asynchronous, so the script itself checks
// at execution time that each video is still in picture-in-picture: a request
// that lands after PiP ended must not pause a video playing inline or
// fullscreen again. No setting: the ruling is fixed (design doc).
void ApolloYTPiP_PauseForAppAudio(NSString *why) {
    if (![sYTPiPMode isEqualToString:@"picture-in-picture"]) return;
    WKWebView *webView = sYTPiPCurrentWebView;
    if (!webView) {
        ApolloLog(@"[YTPiP] %@ — would pause the YouTube PiP, but its web view is gone", why);
        return;
    }
    ApolloLog(@"[YTPiP] %@ — pausing the YouTube PiP", why);
    NSString *script = @"(function(){ try { return window.__apolloYTPiPPause ? window.__apolloYTPiPPause() : -1; } catch (e) { return -2; } })();";
    // The mode at request time, for the log: a completion that reports no
    // paused video while the mode has moved on is the stale case the script
    // guards against, not a missing player.
    NSString *modeAtRequest = sYTPiPMode;
    [webView evaluateJavaScript:script completionHandler:^(id result, NSError *error) {
        ApolloLog(@"[YTPiP] pause for app audio: main-frame videos paused=%@ (error=%@; -1 = script missing; mode %@ -> %@)",
                  result, error, modeAtRequest, sYTPiPMode);
    }];
}

#pragma mark - Message handler

@interface ApolloYouTubePiPHandler : NSObject <WKScriptMessageHandler>
@end

@implementation ApolloYouTubePiPHandler

- (void)userContentController:(WKUserContentController *)userContentController
      didReceiveScriptMessage:(WKScriptMessage *)message {
    NSString *body = [message.body isKindOfClass:[NSString class]] ? message.body : nil;
    BOOL isPlayReport = [body hasPrefix:@"play:"];
    if (![body hasPrefix:@"mode:"] && !isPlayReport) return;
    // Only the current YouTube web view speaks for the player: a stale report
    // from an older view must not run a later video's teardown.
    if (message.webView != sYTPiPCurrentWebView) {
        if (!isPlayReport) ApolloLog(@"[YTPiP] ignoring %@ from a web view that is not the current YouTube player", body);
        return;
    }
    if (isPlayReport) {
        BOOL playing = [body isEqualToString:@"play:1"];
        if (playing == sYTPiPPlaying) return;
        BOOL wasHolding = ApolloYTPiP_HoldsBackAutomaticUnmute();
        sYTPiPPlaying = playing;
        ApolloYTPiPNoteHoldChanged(wasHolding, playing ? @"play" : @"pause");
        // Resuming in PiP: an Apollo video may have taken the sound while
        // YouTube was paused, leaving the session non-mixable Playback
        // (ActivatePlaybackAudioSession uses options 0). A non-mixable Apollo
        // session and WebKit's YouTube session interrupt each other (F3), so
        // make it mixable again. Order matters: NoteHoldChanged above has
        // silenced whatever Apollo video had the sound first.
        if (playing && [sYTPiPMode isEqualToString:@"picture-in-picture"]) {
            if (sYTPiPSessionRaised) {
                ApolloYTPiP_ReassertMixableSession(@"YouTube PiP resumed");
            } else {
                ApolloYTPiPRaiseSession();
            }
        }
        return;
    }
    NSString *mode = [body substringFromIndex:5];
    if (mode.length > 40) mode = [mode substringToIndex:40];
    if ([mode isEqualToString:sYTPiPMode]) return;
    ApolloLog(@"[YTPiP] presentation mode %@ -> %@", sYTPiPMode, mode);
    // Captured before the update: the fullscreen branch must tell a PiP restore
    // from a plain inline -> fullscreen transition.
    NSString *previousMode = sYTPiPMode;
    BOOL wasHolding = ApolloYTPiP_HoldsBackAutomaticUnmute();
    sYTPiPMode = [mode copy];

    if ([mode isEqualToString:@"picture-in-picture"]) {
        sYTPiPRestoredToFullscreen = NO;
        ApolloYTPiPRaiseSession();
    } else if ([mode isEqualToString:@"inline"]) {
        sYTPiPRestoredToFullscreen = NO;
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
        // Hold-back continues through a PiP restore to fullscreen (set before
        // NoteHoldChanged below).
        sYTPiPRestoredToFullscreen = restoredFromPiP;
        ApolloYTPiPFlushHeld(NO, !restoredFromPiP,
                             restoredFromPiP ? @"PiP restored to fullscreen" : @"fullscreen entered (not from PiP)");
    } else {
        sYTPiPRestoredToFullscreen = NO;
    }
    // Entering PiP while playing starts the hold-back; leaving PiP ends it.
    // After the session raise or restore above, so a re-applied feed unmute
    // sets its own session on top.
    ApolloYTPiPNoteHoldChanged(wasHolding, [@"mode " stringByAppendingString:mode]);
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
    BOOL wasHolding = ApolloYTPiP_HoldsBackAutomaticUnmute();
    sYTPiPMode = @"inline";
    sYTPiPPlaying = NO;
    sYTPiPRestoredToFullscreen = NO;
    ApolloYTPiPNoteHoldChanged(wasHolding, @"new YouTube player");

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
