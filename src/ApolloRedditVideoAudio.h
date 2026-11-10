// Shared v.redd.it helpers: asset-ID extraction from a video URL and lowest-bandwidth audio
// lookup in a DASH manifest. This is the shared replacement for the private asset-ID / DASH-audio
// copies in ApolloShareAsVideo.xm, ApolloGalleryVideoExport.xm and ApolloInlineImages.xm; those
// callers are NOT migrated yet. Foundation-only so host tests can compile it.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// First path component of a v.redd.it / packaged-media.redd.it URL when it is purely
// alphanumeric; nil otherwise.
FOUNDATION_EXTERN NSString *_Nullable ApolloRedditVideoAssetID(NSURL *_Nullable url);

// https://v.redd.it/<assetID>/DASHPlaylist.mpd
FOUNDATION_EXTERN NSURL *ApolloRedditVideoManifestURL(NSString *assetID);

// The lowest-bandwidth audio Representation's BaseURL resolved against manifestURL. nil when the
// manifest has no audio, is malformed, or the result is not https://v.redd.it/...
FOUNDATION_EXTERN NSURL *_Nullable ApolloRedditVideoLowestAudioURL(NSData *manifestData, NSURL *manifestURL);

NS_ASSUME_NONNULL_END
