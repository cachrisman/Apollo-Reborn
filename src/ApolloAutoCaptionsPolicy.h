#import <Foundation/Foundation.h>

// Auto captions policy: captions are shown for a video only when the master feature switch and the
// per-surface switch (feed / comments / fullscreen) are both on. A per-video override (the user tapped
// the CC button) then wins; otherwise the sound mode decides: "When muted" follows the player's mute
// state, "Always" shows them regardless, "Tap only" never shows them automatically.
typedef NS_ENUM(NSInteger, ApolloAutoCaptionsSoundMode) {
    ApolloAutoCaptionsSoundModeWhenMuted = 0,
    ApolloAutoCaptionsSoundModeAlways = 1,
    ApolloAutoCaptionsSoundModeTapOnly = 2,
};

typedef NS_ENUM(NSInteger, ApolloAutoCaptionsOverride) {
    ApolloAutoCaptionsOverrideNone = 0,
    ApolloAutoCaptionsOverrideOn,
    ApolloAutoCaptionsOverrideOff,
};

// Out-of-range stored values fall back to WhenMuted.
FOUNDATION_EXPORT ApolloAutoCaptionsSoundMode ApolloAutoCaptionsSanitizedSoundMode(NSInteger raw);
FOUNDATION_EXPORT BOOL ApolloAutoCaptionsWanted(BOOL featureOn, BOOL surfaceOn, ApolloAutoCaptionsSoundMode mode, BOOL muted, ApolloAutoCaptionsOverride override);

// Posted (object nil, main thread) after any Auto Captions setting changes: the main switch, a
// surface switch, or the sound mode. Open viewers re-evaluate immediately.
FOUNDATION_EXPORT NSNotificationName const ApolloAutoCaptionsSettingsDidChangeNotification;
