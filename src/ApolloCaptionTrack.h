#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

static const NSUInteger kApolloCaptionMaxLineLength __attribute__((unused)) = 42;   // characters per line, 2 lines max
static const NSTimeInterval kApolloCaptionMaxCueDuration __attribute__((unused)) = 7.0;
static const NSTimeInterval kApolloCaptionHold __attribute__((unused)) = 0.5;       // linger after a cue ends, never past the next cue's start

typedef NS_ENUM(NSInteger, ApolloCaptionTrackState) {
    ApolloCaptionTrackStatePending,
    ApolloCaptionTrackStateTranscribing,
    ApolloCaptionTrackStateFinished,
    ApolloCaptionTrackStateNoAudio,
    ApolloCaptionTrackStateFailed,
};

@interface ApolloCaptionCue : NSObject
@property (nonatomic, readonly) NSTimeInterval start, end;
@property (nonatomic, readonly, copy) NSString *text;       // already line-broken, at most one "\n"
@end

@interface ApolloCaptionTrack : NSObject
@property (nonatomic, readonly, copy) NSString *assetID;
@property (nonatomic) ApolloCaptionTrackState state;
@property (nonatomic, readonly) NSArray<ApolloCaptionCue *> *cues;      // sorted by start
@property (nonatomic, readonly) NSTimeInterval transcribedThrough;      // max word end seen
- (instancetype)initWithAssetID:(NSString *)assetID;
// One call = one phrase from the engine. A cue never spans two calls. Returns NO (and changes nothing)
// when the three arrays differ in length. Blank words are skipped.
- (BOOL)appendWords:(NSArray<NSString *> *)words starts:(NSArray<NSNumber *> *)starts ends:(NSArray<NSNumber *> *)ends;
- (nullable ApolloCaptionCue *)cueAtTime:(NSTimeInterval)time;
@end

FOUNDATION_EXPORT NSString *ApolloCaptionBreakLines(NSString *text, NSUInteger maxLineLength);

NS_ASSUME_NONNULL_END
