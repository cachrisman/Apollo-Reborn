#import "ApolloAutoCaptionsPolicy.h"

NSNotificationName const ApolloAutoCaptionsSettingsDidChangeNotification = @"ApolloAutoCaptionsSettingsDidChangeNotification";

ApolloAutoCaptionsSoundMode ApolloAutoCaptionsSanitizedSoundMode(NSInteger raw) {
    switch (raw) {
        case ApolloAutoCaptionsSoundModeWhenMuted:
        case ApolloAutoCaptionsSoundModeAlways:
        case ApolloAutoCaptionsSoundModeTapOnly:
            return (ApolloAutoCaptionsSoundMode)raw;
        default:
            return ApolloAutoCaptionsSoundModeWhenMuted;
    }
}

BOOL ApolloAutoCaptionsWanted(BOOL featureOn, BOOL surfaceOn, ApolloAutoCaptionsSoundMode mode, BOOL muted, ApolloAutoCaptionsOverride override) {
    if (!featureOn || !surfaceOn) return NO;
    if (override == ApolloAutoCaptionsOverrideOn) return YES;
    if (override == ApolloAutoCaptionsOverrideOff) return NO;
    switch (mode) {
        case ApolloAutoCaptionsSoundModeAlways: return YES;
        case ApolloAutoCaptionsSoundModeWhenMuted: return muted;
        case ApolloAutoCaptionsSoundModeTapOnly: return NO;
    }
    return NO;
}
