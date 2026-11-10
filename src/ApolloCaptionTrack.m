#import "ApolloCaptionTrack.h"

@interface ApolloCaptionCue ()
- (instancetype)initWithStart:(NSTimeInterval)start end:(NSTimeInterval)end text:(NSString *)text;
@end

@implementation ApolloCaptionCue
- (instancetype)initWithStart:(NSTimeInterval)start end:(NSTimeInterval)end text:(NSString *)text {
    if ((self = [super init])) {
        _start = start;
        _end = end;
        _text = [text copy];
    }
    return self;
}
@end

NSString *ApolloCaptionBreakLines(NSString *text, NSUInteger maxLineLength) {
    if (text.length <= maxLineLength) return text;
    double middle = text.length / 2.0;
    NSInteger best = -1;
    double bestDistance = 0;
    for (NSUInteger i = 0; i < text.length; i++) {
        if ([text characterAtIndex:i] != ' ') continue;
        double distance = fabs((double)i - middle);
        // Strict < keeps the earlier space on ties.
        if (best < 0 || distance < bestDistance) {
            best = (NSInteger)i;
            bestDistance = distance;
        }
    }
    if (best < 0) return text;
    return [NSString stringWithFormat:@"%@\n%@", [text substringToIndex:(NSUInteger)best], [text substringFromIndex:(NSUInteger)best + 1]];
}

// A token made only of trailing-punctuation characters attaches to the previous word without a space.
static BOOL ApolloCaptionIsPunctuationToken(NSString *token) {
    if (token.length == 0) return NO;
    NSCharacterSet *punct = [NSCharacterSet characterSetWithCharactersInString:@".,!?;:'"];
    return [token rangeOfCharacterFromSet:punct.invertedSet].location == NSNotFound;
}

@implementation ApolloCaptionTrack {
    NSMutableArray<ApolloCaptionCue *> *_cues;
    NSTimeInterval _transcribedThrough;
}

- (instancetype)initWithAssetID:(NSString *)assetID {
    if ((self = [super init])) {
        _assetID = [assetID copy];
        _cues = [NSMutableArray array];
        _state = ApolloCaptionTrackStatePending;
    }
    return self;
}

- (NSArray<ApolloCaptionCue *> *)cues {
    @synchronized (self) {
        return [_cues copy];
    }
}

- (NSTimeInterval)transcribedThrough {
    @synchronized (self) {
        return _transcribedThrough;
    }
}

// Inserts after any existing cues with an equal start. Caller holds the lock.
- (void)insertCueLocked:(ApolloCaptionCue *)cue {
    NSUInteger low = 0, high = _cues.count;
    while (low < high) {
        NSUInteger mid = (low + high) / 2;
        if (_cues[mid].start <= cue.start) {
            low = mid + 1;
        } else {
            high = mid;
        }
    }
    [_cues insertObject:cue atIndex:low];
}

- (BOOL)appendWords:(NSArray<NSString *> *)words starts:(NSArray<NSNumber *> *)starts ends:(NSArray<NSNumber *> *)ends {
    if (words.count != starts.count || words.count != ends.count) return NO;

    NSCharacterSet *whitespace = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    NSMutableArray<ApolloCaptionCue *> *built = [NSMutableArray array];
    NSMutableString *joined = nil;
    NSTimeInterval cueStart = 0, cueEnd = 0, maxEnd = 0;
    BOOL sawWord = NO;

    for (NSUInteger i = 0; i < words.count; i++) {
        NSString *word = [words[i] stringByTrimmingCharactersInSet:whitespace];
        if (word.length == 0) continue;
        NSTimeInterval start = starts[i].doubleValue;
        NSTimeInterval end = ends[i].doubleValue;
        maxEnd = sawWord ? MAX(maxEnd, end) : end;
        sawWord = YES;

        if (joined.length > 0) {
            NSString *candidate = ApolloCaptionIsPunctuationToken(word)
                ? [joined stringByAppendingString:word]
                : [NSString stringWithFormat:@"%@ %@", joined, word];
            if (candidate.length > 2 * kApolloCaptionMaxLineLength || end - cueStart > kApolloCaptionMaxCueDuration) {
                [built addObject:[[ApolloCaptionCue alloc] initWithStart:cueStart end:cueEnd text:ApolloCaptionBreakLines(joined, kApolloCaptionMaxLineLength)]];
                joined = nil;
            } else {
                joined = [candidate mutableCopy];
                cueEnd = end;
                continue;
            }
        }
        joined = [word mutableCopy];
        cueStart = start;
        cueEnd = end;
    }
    if (joined.length > 0) {
        [built addObject:[[ApolloCaptionCue alloc] initWithStart:cueStart end:cueEnd text:ApolloCaptionBreakLines(joined, kApolloCaptionMaxLineLength)]];
    }

    @synchronized (self) {
        if (sawWord) _transcribedThrough = MAX(_transcribedThrough, maxEnd);
        for (ApolloCaptionCue *cue in built) {
            [self insertCueLocked:cue];
        }
    }
    return YES;
}

- (nullable ApolloCaptionCue *)cueAtTime:(NSTimeInterval)time {
    @synchronized (self) {
        // Binary search for the last cue with start <= time.
        NSUInteger low = 0, high = _cues.count;
        while (low < high) {
            NSUInteger mid = (low + high) / 2;
            if (_cues[mid].start <= time) {
                low = mid + 1;
            } else {
                high = mid;
            }
        }
        if (low == 0) return nil;
        ApolloCaptionCue *cue = _cues[low - 1];
        NSTimeInterval limit = cue.end + kApolloCaptionHold;
        if (low < _cues.count) limit = MIN(limit, _cues[low].start);
        return time < limit ? cue : nil;
    }
}

@end
