// Auto-captions orchestration: owns one ApolloCaptionTrack per v.redd.it asset, drives the audio
// fetcher + on-device transcriber, and caches finished tracks. Foundation-only; main thread only.

#import <Foundation/Foundation.h>
#import "ApolloCaptionTrack.h"

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, ApolloCaptionModelState) {
    ApolloCaptionModelStateUnknown = -1, ApolloCaptionModelStateUnsupported = 0, ApolloCaptionModelStateNotInstalled = 1,
    ApolloCaptionModelStateDownloading = 2, ApolloCaptionModelStateReady = 3, ApolloCaptionModelStateFailed = 4,
};
// Every callback below is delivered on the main queue, and possibly synchronously. The service must tolerate both.
@protocol ApolloCaptionTranscribing <NSObject>
- (void)checkSupport:(void (^)(BOOL supported))completion;
- (void)modelState:(void (^)(ApolloCaptionModelState state))completion;
- (void)installModel:(void (^)(BOOL success))completion;
- (void)transcribeFileAtURL:(NSURL *)fileURL jobID:(NSString *)jobID
                      words:(void (^)(NSArray<NSString *> *words, NSArray<NSNumber *> *starts, NSArray<NSNumber *> *ends))words
                 completion:(void (^)(BOOL success))completion;
- (void)cancelJobID:(NSString *)jobID;
@end
@protocol ApolloCaptionAudioFetching <NSObject>
- (void)fetchHasAudioForAssetID:(NSString *)assetID completion:(void (^)(BOOL known, BOOL hasAudio))completion; // manifest only
- (void)fetchAudioForAssetID:(NSString *)assetID completion:(void (^)(NSURL *_Nullable fileURL, BOOL hasAudio))completion;
- (void)cancelAssetID:(NSString *)assetID;   // cancels in-flight work for the asset AND deletes its downloaded file
@end
FOUNDATION_EXPORT NSNotificationName const ApolloCaptionTrackDidChangeNotification;        // object = ApolloCaptionTrack
FOUNDATION_EXPORT NSNotificationName const ApolloAutoCaptionsServiceStateDidChangeNotification; // supported/modelState changed

typedef NS_ENUM(NSInteger, ApolloCaptionManifestKind) { ApolloCaptionManifestKindAudio, ApolloCaptionManifestKindNoAudio, ApolloCaptionManifestKindInvalid };
// Audio: *audioURL set to the lowest audio URL. NoAudio: the XML parsed, root is MPD, and there is no audio AdaptationSet/Representation.
// Invalid: nil/empty data, NSXMLParser fails (truncated/malformed), root element is not MPD, or an audio set exists but ApolloRedditVideoLowestAudioURL rejects it (off-host / not https / no BaseURL).
FOUNDATION_EXPORT ApolloCaptionManifestKind ApolloCaptionClassifyManifest(NSData *_Nullable data, NSURL *manifestURL, NSURL *_Nullable *_Nullable audioURL);
// <directory>/<assetID>-<token>.mp4 : the per-download file name.
FOUNDATION_EXPORT NSURL *ApolloCaptionDownloadFileURL(NSURL *directory, NSString *assetID, NSString *token);

@interface ApolloCaptionAudioFetcher : NSObject <ApolloCaptionAudioFetching>
@end

@interface ApolloAutoCaptionsService : NSObject
+ (instancetype)shared;
- (instancetype)initWithFetcher:(id<ApolloCaptionAudioFetching>)fetcher transcriber:(id<ApolloCaptionTranscribing>)transcriber cacheLimit:(NSUInteger)cacheLimit;
@property (nonatomic, readonly) BOOL supported;
@property (nonatomic, readonly) ApolloCaptionModelState modelState;
- (void)refreshSupport;
- (void)installModelIfNeeded;
- (void)hasAudioForAssetID:(NSString *)assetID completion:(void (^)(BOOL known, BOOL hasAudio))completion;
- (ApolloCaptionTrack *)acquireTrackForAssetID:(NSString *)assetID;
- (void)releaseTrackForAssetID:(NSString *)assetID;
@end

NS_ASSUME_NONNULL_END
