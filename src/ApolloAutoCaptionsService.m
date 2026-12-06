#import "ApolloAutoCaptionsService.h"
#include <stdlib.h>
#include <string.h>
#import "ApolloRedditVideoAudio.h"

#ifdef APOLLO_AUTOCAPTIONS_HOST_TESTS
#define CaptionLog(...) ((void)0)
#else
#import "ApolloCommon.h"
#define CaptionLog(fmt, ...) ApolloLog(@"AutoCaptions: " fmt, ##__VA_ARGS__)
#endif

#ifndef APOLLO_AUTOCAPTIONS_HOST_TESTS
#if __has_include("ApolloReborn-Swift.h")
#import "ApolloReborn-Swift.h"
#define APOLLO_CAPTIONS_HAS_SPEECH 1
#endif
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

#pragma mark - Unsupported transcriber (fallback when the Swift bridge is unavailable)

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

#ifdef APOLLO_CAPTIONS_HAS_SPEECH
@interface ApolloCaptionSpeechTranscriber : NSObject <ApolloCaptionTranscribing>
@end
@implementation ApolloCaptionSpeechTranscriber
- (void)checkSupport:(void (^)(BOOL))completion { [ApolloCaptionTranscriber.shared checkSupport:completion]; }
- (void)modelState:(void (^)(ApolloCaptionModelState))completion {
    [ApolloCaptionTranscriber.shared modelState:^(NSInteger raw) { completion((ApolloCaptionModelState)raw); }];
}
- (void)installModel:(void (^)(BOOL))completion { [ApolloCaptionTranscriber.shared installModel:completion]; }
- (void)transcribeFileAtURL:(NSURL *)fileURL jobID:(NSString *)jobID
                      words:(void (^)(NSArray<NSString *> *, NSArray<NSNumber *> *, NSArray<NSNumber *> *))words
                 completion:(void (^)(BOOL))completion {
    [ApolloCaptionTranscriber.shared transcribeFileAt:fileURL jobID:jobID words:words completion:completion];
}
- (void)cancelJobID:(NSString *)jobID { [ApolloCaptionTranscriber.shared cancelJob:jobID]; }
@end
#endif

#pragma mark - Manifest classification

// Records the root element and whether any audio set/representation exists, mirroring the audio
// rules in ApolloRedditVideoAudio.m. URL extraction stays in ApolloRedditVideoLowestAudioURL.
@interface ApolloCaptionManifestScanner : NSObject <NSXMLParserDelegate>
@property (nonatomic) NSString *rootName;
@property (nonatomic) BOOL sawAudio;
@end

@implementation ApolloCaptionManifestScanner {
    BOOL _setIsAudio;
}
- (void)parser:(NSXMLParser *)parser didStartElement:(NSString *)elementName namespaceURI:(NSString *)namespaceURI qualifiedName:(NSString *)qName attributes:(NSDictionary<NSString *, NSString *> *)attributeDict {
    if (!_rootName) _rootName = elementName;
    NSString *name = [elementName componentsSeparatedByString:@":"].lastObject;
    if ([name isEqualToString:@"AdaptationSet"]) {
        _setIsAudio = [attributeDict[@"contentType"] isEqualToString:@"audio"] || [attributeDict[@"mimeType"] hasPrefix:@"audio/"];
        if (_setIsAudio) _sawAudio = YES;
    } else if ([name isEqualToString:@"Representation"]) {
        if (_setIsAudio || [attributeDict[@"mimeType"] hasPrefix:@"audio/"]) _sawAudio = YES;
    }
}
@end

ApolloCaptionManifestKind ApolloCaptionClassifyManifest(NSData *data, NSURL *manifestURL, NSURL **audioURL) {
    if (audioURL) *audioURL = nil;
    if (data.length == 0) return ApolloCaptionManifestKindInvalid;
    NSXMLParser *parser = [[NSXMLParser alloc] initWithData:data];
    ApolloCaptionManifestScanner *scanner = [ApolloCaptionManifestScanner new];
    parser.delegate = scanner;
    if (![parser parse] || parser.parserError) return ApolloCaptionManifestKindInvalid;
    NSString *root = scanner.rootName;
    if (!([root isEqualToString:@"MPD"] || [root hasSuffix:@":MPD"])) return ApolloCaptionManifestKindInvalid;
    NSURL *url = ApolloRedditVideoLowestAudioURL(data, manifestURL);
    if (url) {
        if (audioURL) *audioURL = url;
        return ApolloCaptionManifestKindAudio;
    }
    return scanner.sawAudio ? ApolloCaptionManifestKindInvalid : ApolloCaptionManifestKindNoAudio;
}

NSURL *ApolloCaptionDownloadFileURL(NSURL *directory, NSString *assetID, NSString *token) {
    return [directory URLByAppendingPathComponent:[NSString stringWithFormat:@"%@-%@.mp4", assetID, token]];
}

#pragma mark - Production audio fetcher

// One download of one asset. Owns exactly one file path (unique per job), so a superseded job can
// never delete or overwrite the file of its successor. Main thread only.
@interface ApolloCaptionFetchJob : NSObject
@property (nonatomic, copy) NSString *token;
@property (nonatomic) NSMutableArray<NSURLSessionTask *> *tasks;
@property (nonatomic, nullable) NSURL *fileURL;
@property (nonatomic) BOOL done;
@end
@implementation ApolloCaptionFetchJob
@end

@implementation ApolloCaptionAudioFetcher {
    NSMutableDictionary<NSString *, NSNumber *> *_hasAudioCache;               // assetID -> BOOL, main only
    NSMutableDictionary<NSString *, ApolloCaptionFetchJob *> *_jobs;           // main only
}

- (instancetype)init {
    if ((self = [super init])) {
        _hasAudioCache = [NSMutableDictionary dictionary];
        _jobs = [NSMutableDictionary dictionary];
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
        if (error || ![ApolloCaptionAudioFetcher statusIsOK:response]) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, NO); });
            return;
        }
        ApolloCaptionManifestKind kind = ApolloCaptionClassifyManifest(data, manifestURL, NULL);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (kind == ApolloCaptionManifestKindInvalid) {
                // A truncated/garbled manifest says nothing about audio: report unknown, cache nothing.
                completion(NO, NO);
                return;
            }
            ApolloCaptionAudioFetcher *strongSelf = weakSelf;
            BOOL hasAudio = kind == ApolloCaptionManifestKindAudio;
            if (strongSelf) strongSelf->_hasAudioCache[assetID] = @(hasAudio);
            completion(YES, hasAudio);
        });
    }] resume];
}

- (void)fetchAudioForAssetID:(NSString *)assetID completion:(void (^)(NSURL *, BOOL))completion {
    if (![ApolloCaptionAudioFetcher assetIDIsSafe:assetID]) {
        completion(nil, YES);
        return;
    }
    [self cancelAssetID:assetID];
    ApolloCaptionFetchJob *job = [ApolloCaptionFetchJob new];
    job.token = [NSUUID UUID].UUIDString;
    job.tasks = [NSMutableArray array];
    NSURL *dir = [ApolloCaptionAudioFetcher captionsDirectoryURL];
    NSURL *jobFile = ApolloCaptionDownloadFileURL(dir, assetID, job.token);
    job.fileURL = jobFile;
    _jobs[assetID] = job;

    __weak __typeof__(self) weakSelf = self;
    // Hops to main; a stale job (cancelled/superseded) deletes only the file it produced and drops the result.
    void (^finish)(NSURL *, BOOL) = ^(NSURL *file, BOOL hasAudio) {
        dispatch_async(dispatch_get_main_queue(), ^{
            ApolloCaptionAudioFetcher *strongSelf = weakSelf;
            if (!strongSelf || strongSelf->_jobs[assetID] != job) {
                if (file) [[NSFileManager defaultManager] removeItemAtURL:file error:nil];
                return;
            }
            job.done = YES;
            [job.tasks removeAllObjects];
            // No file produced (NoAudio / failure): nothing for cancelAssetID: to clean up, so drop the job now
            // (identity check above passed), before completion so a synchronous re-fetch isn't clobbered.
            if (!file) [strongSelf->_jobs removeObjectForKey:assetID];
            completion(file, hasAudio);
        });
    };

    NSURL *manifestURL = ApolloRedditVideoManifestURL(assetID);
    NSURLSessionTask *manifestTask = [[NSURLSession sharedSession] dataTaskWithURL:manifestURL completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (error || ![ApolloCaptionAudioFetcher statusIsOK:response]) {
            finish(nil, YES);
            return;
        }
        NSURL *audio = nil;
        ApolloCaptionManifestKind kind = ApolloCaptionClassifyManifest(data, manifestURL, &audio);
        dispatch_async(dispatch_get_main_queue(), ^{
            ApolloCaptionAudioFetcher *strongSelf = weakSelf;
            if (!strongSelf || strongSelf->_jobs[assetID] != job) return;
            if (kind == ApolloCaptionManifestKindInvalid) {
                finish(nil, YES);
                return;
            }
            strongSelf->_hasAudioCache[assetID] = @(kind == ApolloCaptionManifestKindAudio);
            if (kind == ApolloCaptionManifestKindNoAudio) {
                finish(nil, NO);
                return;
            }
            NSURLSessionTask *download = [[NSURLSession sharedSession] downloadTaskWithURL:audio completionHandler:^(NSURL *location, NSURLResponse *dlResponse, NSError *dlError) {
                if (dlError || !location || ![ApolloCaptionAudioFetcher statusIsOK:dlResponse]) {
                    finish(nil, YES);
                    return;
                }
                // The temp file only lives for the duration of this handler, so move it now, to this job's own path.
                NSFileManager *fm = [NSFileManager defaultManager];
                if (![fm createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil]) {
                    finish(nil, YES);
                    return;
                }
                [fm removeItemAtURL:jobFile error:nil];
                if (![fm moveItemAtURL:location toURL:jobFile error:nil]) {
                    finish(nil, YES);
                    return;
                }
                finish(jobFile, YES);
            }];
            [job.tasks addObject:download];
            [download resume];
        });
    }];
    [job.tasks addObject:manifestTask];
    [manifestTask resume];
}

- (void)cancelAssetID:(NSString *)assetID {
    if (![ApolloCaptionAudioFetcher assetIDIsSafe:assetID]) return;
    ApolloCaptionFetchJob *job = _jobs[assetID];
    if (!job) return;
    for (NSURLSessionTask *task in job.tasks) {
        [task cancel];
    }
    if (job.fileURL) [[NSFileManager defaultManager] removeItemAtURL:job.fileURL error:nil];
    [_jobs removeObjectForKey:assetID];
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
    // Set when installModelIfNeeded is called while the model state is still Unknown (the async
    // modelState: callback has not landed); honored when it lands.
    BOOL _installWhenStateKnown;
    // Bumped when a modelState: query is issued and when an install starts or completes. A query
    // reply that finds the generation moved on is older than the current state and is dropped.
    NSUInteger _modelStateGeneration;
    NSMutableDictionary<NSString *, ApolloCaptionEntry *> *_entries;
    NSMutableArray<NSString *> *_cacheOrder;   // unheld Finished/NoAudio entries, oldest first
    NSMutableDictionary<NSString *, NSNumber *> *_hasAudioKnown;
}

+ (instancetype)shared {
    static ApolloAutoCaptionsService *service;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
#ifdef APOLLO_CAPTIONS_HAS_SPEECH
        id<ApolloCaptionTranscribing> transcriber = [ApolloCaptionSpeechTranscriber new];
#else
        id<ApolloCaptionTranscribing> transcriber = [ApolloCaptionUnsupportedTranscriber new];
#endif
        service = [[ApolloAutoCaptionsService alloc] initWithFetcher:[ApolloCaptionAudioFetcher new]
                                                         transcriber:transcriber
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
#if APOLLO_SIM_BUILD
    // The simulator has no SpeechAnalyzer model; let tests force the supported/ready path.
    const char *forceSupported = getenv("APOLLO_AUTOCAPTIONS_FORCE_SUPPORTED");
    if (forceSupported && strcmp(forceSupported, "1") == 0) {
        _supported = YES;
        _modelState = ApolloCaptionModelStateReady;
        _installWhenStateKnown = NO;
        CaptionLog(@"support forced by sim env");
        [self postStateChange];
        return;
    }
#endif
    __weak __typeof__(self) weakSelf = self;
    [_transcriber checkSupport:^(BOOL supported) {
        ApolloAutoCaptionsService *strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf->_supported = supported;
        if (!supported) {
            strongSelf->_modelState = ApolloCaptionModelStateUnsupported;
            strongSelf->_installWhenStateKnown = NO;
            [strongSelf postStateChange];
            return;
        }
        [strongSelf postStateChange];
        NSUInteger generation = ++strongSelf->_modelStateGeneration;
        [strongSelf->_transcriber modelState:^(ApolloCaptionModelState state) {
            ApolloAutoCaptionsService *inner = weakSelf;
            if (!inner) return;
            // A newer query, or an install starting/finishing, supersedes this answer. Drop it but
            // leave _installWhenStateKnown set so the current query's reply still honours it.
            if (generation != inner->_modelStateGeneration) {
                CaptionLog(@"model state %ld ignored (stale)", (long)state);
                return;
            }
            inner->_modelState = state;
            CaptionLog(@"model state %ld", (long)state);
            [inner postStateChange];
            BOOL installRequested = inner->_installWhenStateKnown;
            inner->_installWhenStateKnown = NO;
            if (installRequested && (state == ApolloCaptionModelStateNotInstalled || state == ApolloCaptionModelStateFailed)) {
                [inner installModelIfNeeded];
            }
        }];
    }];
}

- (void)installModelIfNeeded {
    if (_modelState == ApolloCaptionModelStateUnknown) {
        _installWhenStateKnown = YES;
        CaptionLog(@"model install deferred until state is known");
        return;
    }
    if (_modelState != ApolloCaptionModelStateNotInstalled && _modelState != ApolloCaptionModelStateFailed) return;
    _modelState = ApolloCaptionModelStateDownloading;
    _modelStateGeneration++;
    [self postStateChange];
    __weak __typeof__(self) weakSelf = self;
    [_transcriber installModel:^(BOOL success) {
        ApolloAutoCaptionsService *strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf->_modelState = success ? ApolloCaptionModelStateReady : ApolloCaptionModelStateFailed;
        strongSelf->_modelStateGeneration++;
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
    CaptionLog(@"fetchAudio start for %@", assetID);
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
