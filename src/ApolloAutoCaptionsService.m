#import "ApolloAutoCaptionsService.h"
#import "ApolloRedditVideoAudio.h"

#ifdef APOLLO_AUTOCAPTIONS_HOST_TESTS
#define CaptionLog(...) ((void)0)
#else
#import "ApolloCommon.h"
#define CaptionLog(fmt, ...) ApolloLog(@"AutoCaptions: " fmt, ##__VA_ARGS__)
#endif

NSNotificationName const ApolloCaptionTrackDidChangeNotification = @"ApolloCaptionTrackDidChangeNotification";
NSNotificationName const ApolloAutoCaptionsServiceStateDidChangeNotification = @"ApolloAutoCaptionsServiceStateDidChangeNotification";

static void CaptionRunOnMain(dispatch_block_t block) {
    if ([NSThread isMainThread]) {
        block();
    } else {
        dispatch_async(dispatch_get_main_queue(), block);
    }
}

#pragma mark - Unsupported transcriber (placeholder until the Swift-backed adapter lands)

@interface ApolloCaptionUnsupportedTranscriber : NSObject <ApolloCaptionTranscribing>
@end

@implementation ApolloCaptionUnsupportedTranscriber
- (void)checkSupport:(void (^)(BOOL))completion {
    CaptionRunOnMain(^{ completion(NO); });
}
- (void)modelState:(void (^)(ApolloCaptionModelState))completion {
    CaptionRunOnMain(^{ completion(ApolloCaptionModelStateUnsupported); });
}
- (void)installModel:(void (^)(BOOL))completion {
    CaptionRunOnMain(^{ completion(NO); });
}
- (void)transcribeFileAtURL:(NSURL *)fileURL jobID:(NSString *)jobID
                      words:(void (^)(NSArray<NSString *> *, NSArray<NSNumber *> *, NSArray<NSNumber *> *))words
                 completion:(void (^)(BOOL))completion {
    CaptionRunOnMain(^{ completion(NO); });
}
- (void)cancelJobID:(NSString *)jobID {
}
@end

#pragma mark - Production audio fetcher

@implementation ApolloCaptionAudioFetcher {
    NSMutableDictionary<NSString *, NSNumber *> *_hasAudioCache;               // assetID -> BOOL, main only
    NSMutableDictionary<NSString *, NSMutableArray<NSURLSessionTask *> *> *_tasks; // main only
    NSMutableDictionary<NSString *, NSString *> *_tokens;                      // assetID -> current job token, main only
}

- (instancetype)init {
    if ((self = [super init])) {
        _hasAudioCache = [NSMutableDictionary dictionary];
        _tasks = [NSMutableDictionary dictionary];
        _tokens = [NSMutableDictionary dictionary];
    }
    return self;
}

+ (BOOL)statusIsOK:(NSURLResponse *)response {
    if (![response isKindOfClass:NSHTTPURLResponse.class]) return NO;
    NSInteger status = ((NSHTTPURLResponse *)response).statusCode;
    return status >= 200 && status < 300;
}

+ (BOOL)assetIDIsSafe:(NSString *)assetID {
    return assetID.length > 0 && [assetID rangeOfString:@"/"].location == NSNotFound && [assetID rangeOfString:@".."].location == NSNotFound;
}

+ (NSURL *)captionsDirectoryURL {
    NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject ?: NSTemporaryDirectory();
    return [[NSURL fileURLWithPath:caches isDirectory:YES] URLByAppendingPathComponent:@"ApolloReborn/Captions" isDirectory:YES];
}

- (void)fetchHasAudioForAssetID:(NSString *)assetID completion:(void (^)(BOOL, BOOL))completion {
    if (![ApolloCaptionAudioFetcher assetIDIsSafe:assetID]) {
        completion(NO, NO);
        return;
    }
    NSNumber *cached = _hasAudioCache[assetID];
    if (cached) {
        completion(YES, cached.boolValue);
        return;
    }
    NSURL *manifestURL = ApolloRedditVideoManifestURL(assetID);
    __weak __typeof__(self) weakSelf = self;
    [[[NSURLSession sharedSession] dataTaskWithURL:manifestURL completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (error || ![ApolloCaptionAudioFetcher statusIsOK:response] || data.length == 0) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, NO); });
            return;
        }
        NSURL *audio = ApolloRedditVideoLowestAudioURL(data, manifestURL);
        dispatch_async(dispatch_get_main_queue(), ^{
            ApolloCaptionAudioFetcher *strongSelf = weakSelf;
            if (strongSelf) strongSelf->_hasAudioCache[assetID] = @(audio != nil);
            completion(YES, audio != nil);
        });
    }] resume];
}

- (void)registerTask:(NSURLSessionTask *)task forAssetID:(NSString *)assetID {
    NSMutableArray *list = _tasks[assetID];
    if (!list) {
        list = [NSMutableArray array];
        _tasks[assetID] = list;
    }
    [list addObject:task];
}

- (void)fetchAudioForAssetID:(NSString *)assetID completion:(void (^)(NSURL *, BOOL))completion {
    if (![ApolloCaptionAudioFetcher assetIDIsSafe:assetID]) {
        completion(nil, YES);
        return;
    }
    [self cancelAssetID:assetID];
    NSString *token = [NSUUID UUID].UUIDString;
    _tokens[assetID] = token;

    __weak __typeof__(self) weakSelf = self;
    // Hops to main; a stale token (cancelled/superseded) deletes any produced file and drops the result.
    void (^finish)(NSURL *, BOOL) = ^(NSURL *file, BOOL hasAudio) {
        dispatch_async(dispatch_get_main_queue(), ^{
            ApolloCaptionAudioFetcher *strongSelf = weakSelf;
            if (!strongSelf || ![strongSelf->_tokens[assetID] isEqualToString:token]) {
                if (file) [[NSFileManager defaultManager] removeItemAtURL:file error:nil];
                return;
            }
            [strongSelf->_tasks removeObjectForKey:assetID];
            [strongSelf->_tokens removeObjectForKey:assetID];
            completion(file, hasAudio);
        });
    };

    NSURL *manifestURL = ApolloRedditVideoManifestURL(assetID);
    NSURLSessionTask *manifestTask = [[NSURLSession sharedSession] dataTaskWithURL:manifestURL completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (error || ![ApolloCaptionAudioFetcher statusIsOK:response] || data.length == 0) {
            finish(nil, YES);
            return;
        }
        NSURL *audio = ApolloRedditVideoLowestAudioURL(data, manifestURL);
        dispatch_async(dispatch_get_main_queue(), ^{
            ApolloCaptionAudioFetcher *strongSelf = weakSelf;
            if (!strongSelf || ![strongSelf->_tokens[assetID] isEqualToString:token]) return;
            strongSelf->_hasAudioCache[assetID] = @(audio != nil);
            if (!audio) {
                finish(nil, NO);
                return;
            }
            NSURLSessionTask *download = [[NSURLSession sharedSession] downloadTaskWithURL:audio completionHandler:^(NSURL *location, NSURLResponse *dlResponse, NSError *dlError) {
                if (dlError || !location || ![ApolloCaptionAudioFetcher statusIsOK:dlResponse]) {
                    finish(nil, YES);
                    return;
                }
                // The temp file only lives for the duration of this handler, so move it now.
                NSFileManager *fm = [NSFileManager defaultManager];
                NSURL *dir = [ApolloCaptionAudioFetcher captionsDirectoryURL];
                NSURL *dest = [dir URLByAppendingPathComponent:[assetID stringByAppendingPathExtension:@"mp4"]];
                if (![fm createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil]) {
                    finish(nil, YES);
                    return;
                }
                [fm removeItemAtURL:dest error:nil];
                if (![fm moveItemAtURL:location toURL:dest error:nil]) {
                    finish(nil, YES);
                    return;
                }
                finish(dest, YES);
            }];
            [strongSelf registerTask:download forAssetID:assetID];
            [download resume];
        });
    }];
    [self registerTask:manifestTask forAssetID:assetID];
    [manifestTask resume];
}

- (void)cancelAssetID:(NSString *)assetID {
    if (![ApolloCaptionAudioFetcher assetIDIsSafe:assetID]) return;
    for (NSURLSessionTask *task in _tasks[assetID]) {
        [task cancel];
    }
    [_tasks removeObjectForKey:assetID];
    [_tokens removeObjectForKey:assetID];
    NSURL *file = [[ApolloCaptionAudioFetcher captionsDirectoryURL] URLByAppendingPathComponent:[assetID stringByAppendingPathExtension:@"mp4"]];
    [[NSFileManager defaultManager] removeItemAtURL:file error:nil];
}
@end

#pragma mark - Service

@interface ApolloCaptionEntry : NSObject
@property (nonatomic) ApolloCaptionTrack *track;
@property (nonatomic) NSUInteger users;
@property (nonatomic, copy, nullable) NSString *jobID;
@end
@implementation ApolloCaptionEntry
@end

@implementation ApolloAutoCaptionsService {
    id<ApolloCaptionAudioFetching> _fetcher;
    id<ApolloCaptionTranscribing> _transcriber;
    NSUInteger _cacheLimit;
    NSMutableDictionary<NSString *, ApolloCaptionEntry *> *_entries;
    NSMutableArray<NSString *> *_cacheOrder;   // unheld Finished/NoAudio entries, oldest first
    NSMutableDictionary<NSString *, NSNumber *> *_hasAudioKnown;
}

+ (instancetype)shared {
    static ApolloAutoCaptionsService *service;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // Task 4 swaps in the Swift-backed adapter here.
        service = [[ApolloAutoCaptionsService alloc] initWithFetcher:[ApolloCaptionAudioFetcher new]
                                                         transcriber:[ApolloCaptionUnsupportedTranscriber new]
                                                          cacheLimit:10];
    });
    return service;
}

- (instancetype)initWithFetcher:(id<ApolloCaptionAudioFetching>)fetcher transcriber:(id<ApolloCaptionTranscribing>)transcriber cacheLimit:(NSUInteger)cacheLimit {
    if ((self = [super init])) {
        _fetcher = fetcher;
        _transcriber = transcriber;
        _cacheLimit = cacheLimit;
        _entries = [NSMutableDictionary dictionary];
        _cacheOrder = [NSMutableArray array];
        _hasAudioKnown = [NSMutableDictionary dictionary];
        _supported = NO;
        _modelState = ApolloCaptionModelStateUnknown;
    }
    return self;
}

- (void)postStateChange {
    [[NSNotificationCenter defaultCenter] postNotificationName:ApolloAutoCaptionsServiceStateDidChangeNotification object:self];
}

- (void)refreshSupport {
    __weak __typeof__(self) weakSelf = self;
    [_transcriber checkSupport:^(BOOL supported) {
        ApolloAutoCaptionsService *strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf->_supported = supported;
        if (!supported) {
            strongSelf->_modelState = ApolloCaptionModelStateUnsupported;
            [strongSelf postStateChange];
            return;
        }
        [strongSelf postStateChange];
        [strongSelf->_transcriber modelState:^(ApolloCaptionModelState state) {
            ApolloAutoCaptionsService *inner = weakSelf;
            if (!inner) return;
            inner->_modelState = state;
            CaptionLog(@"model state %ld", (long)state);
            [inner postStateChange];
        }];
    }];
}

- (void)installModelIfNeeded {
    if (_modelState != ApolloCaptionModelStateNotInstalled && _modelState != ApolloCaptionModelStateFailed) return;
    _modelState = ApolloCaptionModelStateDownloading;
    [self postStateChange];
    __weak __typeof__(self) weakSelf = self;
    [_transcriber installModel:^(BOOL success) {
        ApolloAutoCaptionsService *strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf->_modelState = success ? ApolloCaptionModelStateReady : ApolloCaptionModelStateFailed;
        CaptionLog(@"model install %@", success ? @"succeeded" : @"failed");
        [strongSelf postStateChange];
    }];
}

- (void)hasAudioForAssetID:(NSString *)assetID completion:(void (^)(BOOL, BOOL))completion {
    ApolloCaptionEntry *entry = _entries[assetID];
    if (entry) {
        switch (entry.track.state) {
            case ApolloCaptionTrackStateNoAudio:
                completion(YES, NO);
                return;
            case ApolloCaptionTrackStateFinished:
            case ApolloCaptionTrackStateTranscribing:
                completion(YES, YES);
                return;
            default:
                break;
        }
    }
    NSNumber *known = _hasAudioKnown[assetID];
    if (known) {
        completion(YES, known.boolValue);
        return;
    }
    __weak __typeof__(self) weakSelf = self;
    [_fetcher fetchHasAudioForAssetID:assetID completion:^(BOOL isKnown, BOOL hasAudio) {
        ApolloAutoCaptionsService *strongSelf = weakSelf;
        if (isKnown && strongSelf) {
            if (strongSelf->_hasAudioKnown.count >= 200) [strongSelf->_hasAudioKnown removeAllObjects];
            strongSelf->_hasAudioKnown[assetID] = @(hasAudio);
        }
        completion(isKnown, hasAudio);
    }];
}

- (void)setState:(ApolloCaptionTrackState)state forEntry:(ApolloCaptionEntry *)entry {
    if (entry.track.state == state) return;
    entry.track.state = state;
    [[NSNotificationCenter defaultCenter] postNotificationName:ApolloCaptionTrackDidChangeNotification object:entry.track];
}

- (void)postTrackChange:(ApolloCaptionTrack *)track {
    [[NSNotificationCenter defaultCenter] postNotificationName:ApolloCaptionTrackDidChangeNotification object:track];
}

- (ApolloCaptionTrack *)acquireTrackForAssetID:(NSString *)assetID {
    ApolloCaptionEntry *entry = _entries[assetID];
    if (entry) {
        entry.users++;
        [_cacheOrder removeObject:assetID];
        return entry.track;
    }
    entry = [ApolloCaptionEntry new];
    entry.track = [[ApolloCaptionTrack alloc] initWithAssetID:assetID];
    entry.users = 1;
    _entries[assetID] = entry;
    [self startJobForEntry:entry assetID:assetID];
    return entry.track;
}

- (void)startJobForEntry:(ApolloCaptionEntry *)entry assetID:(NSString *)assetID {
    NSString *jobID = [NSUUID UUID].UUIDString;
    entry.jobID = jobID;
    __weak __typeof__(self) weakSelf = self;
    BOOL (^isLive)(void) = ^BOOL {
        ApolloAutoCaptionsService *strongSelf = weakSelf;
        return strongSelf && strongSelf->_entries[assetID] == entry && [entry.jobID isEqualToString:jobID];
    };
    [_fetcher fetchAudioForAssetID:assetID completion:^(NSURL *fileURL, BOOL hasAudio) {
        ApolloAutoCaptionsService *strongSelf = weakSelf;
        if (!isLive()) return;
        if (!fileURL) {
            entry.jobID = nil;
            if (!hasAudio) {
                strongSelf->_hasAudioKnown[assetID] = @NO;
                [strongSelf setState:ApolloCaptionTrackStateNoAudio forEntry:entry];
            } else {
                CaptionLog(@"audio fetch failed for %@", assetID);
                [strongSelf setState:ApolloCaptionTrackStateFailed forEntry:entry];
            }
            return;
        }
        strongSelf->_hasAudioKnown[assetID] = @YES;
        [strongSelf setState:ApolloCaptionTrackStateTranscribing forEntry:entry];
        [strongSelf->_transcriber transcribeFileAtURL:fileURL jobID:jobID words:^(NSArray<NSString *> *words, NSArray<NSNumber *> *starts, NSArray<NSNumber *> *ends) {
            if (!isLive()) return;
            if ([entry.track appendWords:words starts:starts ends:ends]) {
                [weakSelf postTrackChange:entry.track];
            }
        } completion:^(BOOL success) {
            if (!isLive()) return;
            ApolloAutoCaptionsService *inner = weakSelf;
            entry.jobID = nil;
            CaptionLog(@"transcription %@ for %@", success ? @"finished" : @"failed", assetID);
            [inner setState:success ? ApolloCaptionTrackStateFinished : ApolloCaptionTrackStateFailed forEntry:entry];
            // Delete the downloaded audio file; the fetcher's cancel also removes the file.
            [inner->_fetcher cancelAssetID:assetID];
        }];
    }];
}

- (void)releaseTrackForAssetID:(NSString *)assetID {
    ApolloCaptionEntry *entry = _entries[assetID];
    if (!entry || entry.users == 0) return;
    entry.users--;
    if (entry.users > 0) return;
    ApolloCaptionTrackState state = entry.track.state;
    if (state == ApolloCaptionTrackStateFinished || state == ApolloCaptionTrackStateNoAudio) {
        [_cacheOrder removeObject:assetID];
        [_cacheOrder addObject:assetID];
        while (_cacheOrder.count > _cacheLimit) {
            NSString *oldest = _cacheOrder.firstObject;
            [_cacheOrder removeObjectAtIndex:0];
            [_entries removeObjectForKey:oldest];
        }
        return;
    }
    NSString *jobID = entry.jobID;
    entry.jobID = nil;
    [_entries removeObjectForKey:assetID];
    if (jobID) {
        [_transcriber cancelJobID:jobID];
        [_fetcher cancelAssetID:assetID];
    }
}
@end
