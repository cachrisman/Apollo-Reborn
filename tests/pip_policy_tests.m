#import <Foundation/Foundation.h>
#import "ApolloPiPPolicy.h"

static int sFailures = 0;
static int sChecks = 0;

#define CHECK(cond, name) do { \
    sChecks++; \
    if (!(cond)) { sFailures++; fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, (name)); } \
} while (0)

// Does a card hold the sound? Unmuted + playing + not a GIF + active.
static void TestCardHoldsSound(void) {
    CHECK(ApolloPiPCardHoldsSound(YES, NO, YES, NO), "audible playing card holds");
    CHECK(!ApolloPiPCardHoldsSound(YES, YES, YES, NO), "muted card does not");
    CHECK(!ApolloPiPCardHoldsSound(YES, NO, NO, NO), "paused or ended card does not");
    CHECK(!ApolloPiPCardHoldsSound(YES, NO, YES, YES), "GIF card does not");
    CHECK(!ApolloPiPCardHoldsSound(NO, NO, YES, NO), "inactive card does not");
}

static void TestConflictTable(void) {
    CHECK(ApolloPiPConflictActionFor(ApolloPiPSoundConflictKeepSound, ApolloPiPSoundRequestAutomatic, YES) == ApolloPiPConflictActionHoldBack, "keep: automatic held back");
    CHECK(ApolloPiPConflictActionFor(ApolloPiPSoundConflictKeepSound, ApolloPiPSoundRequestManualTap, YES) == ApolloPiPConflictActionPauseCard, "keep: tap pauses card");
    CHECK(ApolloPiPConflictActionFor(ApolloPiPSoundConflictKeepSound, ApolloPiPSoundRequestFullscreen, YES) == ApolloPiPConflictActionPauseCard, "keep: fullscreen pauses card");
    CHECK(ApolloPiPConflictActionFor(ApolloPiPSoundConflictOtherTakesSound, ApolloPiPSoundRequestAutomatic, YES) == ApolloPiPConflictActionMuteCard, "other: automatic mutes card");
    CHECK(ApolloPiPConflictActionFor(ApolloPiPSoundConflictOtherTakesSound, ApolloPiPSoundRequestManualTap, YES) == ApolloPiPConflictActionMuteCard, "other: tap mutes card");
    CHECK(ApolloPiPConflictActionFor(ApolloPiPSoundConflictOtherTakesSound, ApolloPiPSoundRequestFullscreen, YES) == ApolloPiPConflictActionMuteCard, "other: fullscreen mutes card");
    CHECK(ApolloPiPConflictActionFor(ApolloPiPSoundConflictKeepSound, ApolloPiPSoundRequestAutomatic, NO) == ApolloPiPConflictActionAllow, "keep: silent card never blocks");
    CHECK(ApolloPiPConflictActionFor(ApolloPiPSoundConflictOtherTakesSound, ApolloPiPSoundRequestManualTap, NO) == ApolloPiPConflictActionAllow, "other: silent card untouched");
    // Close PiP is today's behaviour: Yield closed the card without checking its mute state.
    CHECK(ApolloPiPConflictActionFor(ApolloPiPSoundConflictClosePiP, ApolloPiPSoundRequestAutomatic, NO) == ApolloPiPConflictActionCloseCard, "close: automatic closes even if muted");
    CHECK(ApolloPiPConflictActionFor(ApolloPiPSoundConflictClosePiP, ApolloPiPSoundRequestManualTap, NO) == ApolloPiPConflictActionCloseCard, "close: tap closes even if muted");
    CHECK(ApolloPiPConflictActionFor(ApolloPiPSoundConflictClosePiP, ApolloPiPSoundRequestFullscreen, YES) == ApolloPiPConflictActionCloseCard, "close: fullscreen closes an audible card");
    CHECK(ApolloPiPConflictActionFor(ApolloPiPSoundConflictClosePiP, ApolloPiPSoundRequestFullscreen, NO) == ApolloPiPConflictActionAllow, "close: fullscreen leaves a silent card");
}

static void TestUnmuteOnOpen(void) {
    CHECK(ApolloPiPShouldUnmuteOnOpen(ApolloPiPUnmuteOnOpenAlways, NO, NO), "always: scroll-away card unmutes");
    CHECK(ApolloPiPShouldUnmuteOnOpen(ApolloPiPUnmuteOnOpenExplicitOnly, YES, NO), "explicit: long-press/button unmutes");
    CHECK(!ApolloPiPShouldUnmuteOnOpen(ApolloPiPUnmuteOnOpenExplicitOnly, NO, NO), "explicit: scroll-away keeps state");
    CHECK(!ApolloPiPShouldUnmuteOnOpen(ApolloPiPUnmuteOnOpenNever, YES, NO), "never");
    CHECK(!ApolloPiPShouldUnmuteOnOpen(ApolloPiPUnmuteOnOpenAlways, YES, YES), "GIF never unmutes");
}

static void TestRemember(void) {
    CHECK(ApolloPiPTapCountsTowardFeedRemember(ApolloPiPCardOriginFeed), "feed-origin taps count");
    CHECK(!ApolloPiPTapCountsTowardFeedRemember(ApolloPiPCardOriginComments), "comments-origin taps don't");
    CHECK(!ApolloPiPTapCountsTowardFeedRemember(ApolloPiPCardOriginFullscreen), "fullscreen-origin taps don't");
}

// Comments header mute state after a comments-origin card closes.
static void TestHeaderAfterCardClose(void) {
    CHECK(ApolloPiPHeaderMutedAfterCardClose(0, NO), "Default: muted");
    CHECK(!ApolloPiPHeaderMutedAfterCardClose(2, YES), "Always: unmuted");
    CHECK(ApolloPiPHeaderMutedAfterCardClose(1, YES) && !ApolloPiPHeaderMutedAfterCardClose(1, NO), "Remember from Full Screen: copies the card");
}

static void TestStoredValues(void) {
    CHECK(ApolloPiPSoundConflictFromStored(7) == ApolloPiPSoundConflictClosePiP && ApolloPiPSoundConflictFromStored(-1) == ApolloPiPSoundConflictClosePiP, "bad conflict value → default");
    CHECK(ApolloPiPUnmuteOnOpenFromStored(9) == ApolloPiPUnmuteOnOpenNever, "bad unmute value → default");
}

int main(void) {
    @autoreleasepool {
        TestCardHoldsSound();
        TestConflictTable();
        TestUnmuteOnOpen();
        TestRemember();
        TestHeaderAfterCardClose();
        TestStoredValues();
    }
    if (sFailures) {
        fprintf(stderr, "pip_policy_tests: %d of %d check(s) failed\n", sFailures, sChecks);
        return 1;
    }
    printf("pip_policy_tests: all %d checks passed\n", sChecks);
    return 0;
}
