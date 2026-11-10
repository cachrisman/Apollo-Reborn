#import <Foundation/Foundation.h>
#import "ApolloRedditVideoAudio.h"
#import "ApolloCaptionTrack.h"
#import "ApolloAutoCaptionsPolicy.h"
#import "ApolloAutoCaptionsService.h"

static int sFailures = 0;

#define CHECK(cond, ...) do { \
    if (!(cond)) { sFailures++; fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, [NSString stringWithFormat:__VA_ARGS__].UTF8String); } \
} while (0)

static NSData *Fixture(NSString *dir, NSString *name) {
    return [NSData dataWithContentsOfFile:[dir stringByAppendingPathComponent:name]];
}

static void TestAssetID(void) {
    CHECK([ApolloRedditVideoAssetID([NSURL URLWithString:@"https://v.redd.it/z4e8boobmo0i1/HLSPlaylist.m3u8?a=1"]) isEqualToString:@"z4e8boobmo0i1"], @"v.redd.it HLS");
    CHECK([ApolloRedditVideoAssetID([NSURL URLWithString:@"https://packaged-media.redd.it/z4e8boobmo0i1/pb/m2-res_1280p.mp4?m=DASHPlaylist.mpd"]) isEqualToString:@"z4e8boobmo0i1"], @"packaged-media");
    CHECK(ApolloRedditVideoAssetID([NSURL URLWithString:@"https://i.imgur.com/abc.mp4"]) == nil, @"other host");
    CHECK(ApolloRedditVideoAssetID([NSURL URLWithString:@"https://v.redd.it/"]) == nil, @"no path");
    CHECK(ApolloRedditVideoAssetID([NSURL URLWithString:@"https://v.redd.it/..%2Fx/a"]) == nil, @"bad id");
    CHECK(ApolloRedditVideoAssetID(nil) == nil, @"nil");
    CHECK([ApolloRedditVideoManifestURL(@"abc123").absoluteString isEqualToString:@"https://v.redd.it/abc123/DASHPlaylist.mpd"], @"manifest url");
}
static void TestManifestLowestAudio(NSString *fixtures) {
    NSURL *m = [NSURL URLWithString:@"https://v.redd.it/abc123/DASHPlaylist.mpd"];
    CHECK([ApolloRedditVideoLowestAudioURL(Fixture(fixtures, @"dash_cmaf.mpd"), m).absoluteString isEqualToString:@"https://v.redd.it/abc123/CMAF_AUDIO_64.mp4"], @"lowest of two");
    CHECK([ApolloRedditVideoLowestAudioURL(Fixture(fixtures, @"dash_legacy.mpd"), m).absoluteString isEqualToString:@"https://v.redd.it/abc123/DASH_audio.mp4"], @"mimeType-only");
}
static void TestManifestVideoOnly(NSString *fixtures) {
    NSURL *m = [NSURL URLWithString:@"https://v.redd.it/abc123/DASHPlaylist.mpd"];
    CHECK(ApolloRedditVideoLowestAudioURL(Fixture(fixtures, @"dash_video_only.mpd"), m) == nil, @"no audio set");
    CHECK(ApolloRedditVideoLowestAudioURL([@"<MPD><AdaptationSet" dataUsingEncoding:NSUTF8StringEncoding], m) == nil, @"malformed");
    NSData *offHost = [@"<MPD><Period><AdaptationSet contentType=\"audio\"><Representation bandwidth=\"1\"><BaseURL>https://evil.example/a.mp4</BaseURL></Representation></AdaptationSet></Period></MPD>" dataUsingEncoding:NSUTF8StringEncoding];
    CHECK(ApolloRedditVideoLowestAudioURL(offHost, m) == nil, @"absolute off-host BaseURL rejected");
}

static void TestManifestFirstBaseURL(void) {
    NSURL *m = [NSURL URLWithString:@"https://v.redd.it/abc123/DASHPlaylist.mpd"];
    NSData *two = [@"<MPD><Period><AdaptationSet contentType=\"audio\"><Representation bandwidth=\"1\"><BaseURL>a.mp4</BaseURL><BaseURL>b.mp4</BaseURL></Representation></AdaptationSet></Period></MPD>" dataUsingEncoding:NSUTF8StringEncoding];
    CHECK([ApolloRedditVideoLowestAudioURL(two, m).absoluteString isEqualToString:@"https://v.redd.it/abc123/a.mp4"], @"first BaseURL alternative wins");
}
static void TestManifestCDATA(void) {
    NSURL *m = [NSURL URLWithString:@"https://v.redd.it/abc123/DASHPlaylist.mpd"];
    NSData *cdata = [@"<MPD><Period><AdaptationSet contentType=\"audio\"><Representation bandwidth=\"1\"><BaseURL><![CDATA[audio.mp4]]></BaseURL></Representation></AdaptationSet></Period></MPD>" dataUsingEncoding:NSUTF8StringEncoding];
    CHECK([ApolloRedditVideoLowestAudioURL(cdata, m).absoluteString isEqualToString:@"https://v.redd.it/abc123/audio.mp4"], @"CDATA BaseURL");
}

static void TestManifestClassification(NSString *fixtures) {
    NSURL *m = [NSURL URLWithString:@"https://v.redd.it/abc123/DASHPlaylist.mpd"];
    NSURL *audio = nil;
    NSData *cmaf = Fixture(fixtures, @"dash_cmaf.mpd");
    CHECK(ApolloCaptionClassifyManifest(cmaf, m, &audio) == ApolloCaptionManifestKindAudio && audio != nil, @"valid audio");
    audio = nil;
    CHECK(ApolloCaptionClassifyManifest(Fixture(fixtures, @"dash_video_only.mpd"), m, &audio) == ApolloCaptionManifestKindNoAudio && audio == nil, @"video only is NoAudio");
    NSData *half = [cmaf subdataWithRange:NSMakeRange(0, cmaf.length / 2)];
    CHECK(ApolloCaptionClassifyManifest(half, m, NULL) == ApolloCaptionManifestKindInvalid, @"truncated is Invalid");
    CHECK(ApolloCaptionClassifyManifest(nil, m, NULL) == ApolloCaptionManifestKindInvalid, @"nil is Invalid");
    CHECK(ApolloCaptionClassifyManifest([NSData data], m, NULL) == ApolloCaptionManifestKindInvalid, @"empty is Invalid");
    CHECK(ApolloCaptionClassifyManifest([@"<html><body>oops</body></html>" dataUsingEncoding:NSUTF8StringEncoding], m, NULL) == ApolloCaptionManifestKindInvalid, @"non-MPD root is Invalid");
    NSData *offHost = [@"<MPD><Period><AdaptationSet contentType=\"audio\"><Representation bandwidth=\"1\"><BaseURL>https://evil.example/a.mp4</BaseURL></Representation></AdaptationSet></Period></MPD>" dataUsingEncoding:NSUTF8StringEncoding];
    CHECK(ApolloCaptionClassifyManifest(offHost, m, NULL) == ApolloCaptionManifestKindInvalid, @"rejected audio URL is Invalid, not NoAudio");
}
static void TestDownloadFileURL(void) {
    NSURL *dir = [NSURL fileURLWithPath:@"/tmp/caps" isDirectory:YES];
    NSURL *one = ApolloCaptionDownloadFileURL(dir, @"a", @"T1");
    NSURL *two = ApolloCaptionDownloadFileURL(dir, @"a", @"T2");
    CHECK([one.lastPathComponent isEqualToString:@"a-T1.mp4"], @"file name, got %@", one.lastPathComponent);
    CHECK(![one isEqual:two], @"two jobs of one asset never share a file");
    CHECK([one.URLByDeletingLastPathComponent.path isEqualToString:@"/tmp/caps"], @"directory");
}
static void TestFetcherRejectsUnsafeAssetID(void) {
    ApolloCaptionAudioFetcher *fetcher = [ApolloCaptionAudioFetcher new];
    __block int audioCalls = 0, hasCalls = 0;
    [fetcher fetchAudioForAssetID:@"../x" completion:^(NSURL *file, BOOL hasAudio) { audioCalls++; CHECK(file == nil && hasAudio, @"unsafe id -> (nil, YES)"); }];
    [fetcher fetchHasAudioForAssetID:@"../x" completion:^(BOOL known, BOOL hasAudio) { hasCalls++; CHECK(!known && !hasAudio, @"unsafe id -> (NO, NO)"); }];
    CHECK(audioCalls == 1 && hasCalls == 1, @"completed synchronously");
}

static void TestTrackCueAtTime(void) {
    ApolloCaptionTrack *t = [[ApolloCaptionTrack alloc] initWithAssetID:@"a"];
    CHECK(([t appendWords:@[@"Hello", @"world."] starts:@[@1.0, @1.5] ends:@[@1.4, @2.0]]), @"append");
    CHECK([t cueAtTime:0.5] == nil, @"before first");
    CHECK([[t cueAtTime:1.2].text isEqualToString:@"Hello world."], @"inside");
    CHECK([[t cueAtTime:2.3].text isEqualToString:@"Hello world."], @"hold");
    CHECK([t cueAtTime:2.6] == nil, @"after hold");
    CHECK(t.transcribedThrough == 2.0, @"through");
}
static void TestTrackHoldStopsAtNextCue(void) {
    ApolloCaptionTrack *t = [[ApolloCaptionTrack alloc] initWithAssetID:@"a"];
    [t appendWords:@[@"One."] starts:@[@1.0] ends:@[@2.0]];
    [t appendWords:@[@"Two."] starts:@[@2.2] ends:@[@3.0]];
    CHECK([[t cueAtTime:2.1].text isEqualToString:@"One."], @"held");
    CHECK([[t cueAtTime:2.3].text isEqualToString:@"Two."], @"next wins");
}
static void TestTrackSeekBackwards(void) {   // Review Focus 2
    ApolloCaptionTrack *t = [[ApolloCaptionTrack alloc] initWithAssetID:@"a"];
    [t appendWords:@[@"Late."] starts:@[@5.0] ends:@[@6.0]];
    [t appendWords:@[@"Early."] starts:@[@1.0] ends:@[@2.0]];   // out of order
    CHECK([[t cueAtTime:5.5].text isEqualToString:@"Late."], @"forward");
    CHECK([[t cueAtTime:1.5].text isEqualToString:@"Early."], @"jump back");
    CHECK([t cueAtTime:0.2] == nil, @"before everything");
    CHECK([[t cueAtTime:5.1].text isEqualToString:@"Late."], @"forward again");
}
static void TestTrackSplitsLongPhrase(void) {
    NSMutableArray *w = [NSMutableArray array], *s = [NSMutableArray array], *e = [NSMutableArray array];
    for (int i = 0; i < 40; i++) { [w addObject:[NSString stringWithFormat:@"word%02d", i + 1]]; [s addObject:@(i * 0.2)]; [e addObject:@((i + 1) * 0.2)]; }
    ApolloCaptionTrack *t = [[ApolloCaptionTrack alloc] initWithAssetID:@"a"];
    [t appendWords:w starts:s ends:e];
    CHECK(t.cues.count > 1, @"split");
    for (ApolloCaptionCue *c in t.cues) {
        NSString *flat = [c.text stringByReplacingOccurrencesOfString:@"\n" withString:@""];
        CHECK(flat.length <= 84 && [c.text componentsSeparatedByString:@"\n"].count <= 2 && c.end - c.start <= 7.0, @"cue %@", c.text);
    }
    CHECK(t.cues.firstObject.start == 0.0 && fabs(t.cues.lastObject.end - 8.0) < 1e-9, @"span");
}
static void TestTrackSplitsLongDuration(void) {
    // Ten short words, 1 s apart: far below the 84-char limit, so only the 7 s duration rule can split.
    NSMutableArray *w = [NSMutableArray array], *s = [NSMutableArray array], *e = [NSMutableArray array];
    for (int k = 1; k <= 10; k++) { [w addObject:[NSString stringWithFormat:@"w%d", k]]; [s addObject:@((k - 1) * 1.0)]; [e addObject:@((k - 1) * 1.0 + 0.5)]; }
    ApolloCaptionTrack *t = [[ApolloCaptionTrack alloc] initWithAssetID:@"a"];
    BOOL ok = [t appendWords:w starts:s ends:e];
    CHECK(ok, @"append returns YES");
    CHECK(t.cues.count == 2, @"two cues, got %lu", (unsigned long)t.cues.count);
    for (ApolloCaptionCue *c in t.cues) {
        CHECK(c.end - c.start <= kApolloCaptionMaxCueDuration, @"cue within max duration: %@ (%.2f)", c.text, c.end - c.start);
    }
    if (t.cues.count == 2) {
        ApolloCaptionCue *c1 = t.cues[0], *c2 = t.cues[1];
        CHECK([c1.text isEqualToString:@"w1 w2 w3 w4 w5 w6 w7"], @"cue 1 text: %@", c1.text);
        CHECK([c2.text isEqualToString:@"w8 w9 w10"], @"cue 2 text: %@", c2.text);
        CHECK(fabs(c1.end - 6.5) < 1e-9, @"cue 1 end 6.5, got %f", c1.end);
        CHECK(fabs(c2.start - 7.0) < 1e-9, @"cue 2 start 7.0, got %f", c2.start);
    }
}
static void TestTrackRejectsBadInput(void) {
    ApolloCaptionTrack *t = [[ApolloCaptionTrack alloc] initWithAssetID:@"a"];
    CHECK((![t appendWords:@[@"a", @"b"] starts:@[@0] ends:@[@1, @2]]), @"mismatch -> NO");
    CHECK(([t appendWords:@[@"  ", @""] starts:@[@0, @1] ends:@[@1, @2]] && t.cues.count == 0), @"blank -> no cue");
}
static void TestTrackPunctuation(void) {
    ApolloCaptionTrack *t = [[ApolloCaptionTrack alloc] initWithAssetID:@"a"];
    [t appendWords:@[@"Wait", @",", @"what", @"?"] starts:@[@0, @0.3, @0.4, @0.8] ends:@[@0.3, @0.4, @0.8, @0.9]];
    CHECK([t.cues.firstObject.text isEqualToString:@"Wait, what?"], @"%@", t.cues.firstObject.text);
}
static void TestBreakLines(void) {
    CHECK([ApolloCaptionBreakLines(@"Short line.", 42) isEqualToString:@"Short line."], @"short");
    NSArray *lines = [ApolloCaptionBreakLines(@"This sentence is long enough that it has to wrap onto two lines", 42) componentsSeparatedByString:@"\n"];
    CHECK(lines.count == 2 && [lines[0] length] <= 42 && [lines[1] length] <= 42, @"%@", lines);
    NSString *w = [@"" stringByPaddingToLength:50 withString:@"x" startingAtIndex:0];
    CHECK([ApolloCaptionBreakLines(w, 42) isEqualToString:w], @"unbreakable");
}
static void TestPolicy(void) {
    CHECK(!ApolloAutoCaptionsWanted(NO, YES, 1, YES, ApolloAutoCaptionsOverrideOn), @"feature off beats override");
    CHECK(!ApolloAutoCaptionsWanted(YES, NO, 1, YES, ApolloAutoCaptionsOverrideNone), @"surface off");
    CHECK(ApolloAutoCaptionsWanted(YES, YES, 0, YES, ApolloAutoCaptionsOverrideNone), @"when muted, muted");
    CHECK(!ApolloAutoCaptionsWanted(YES, YES, 0, NO, ApolloAutoCaptionsOverrideNone), @"when muted, unmuted");
    CHECK(ApolloAutoCaptionsWanted(YES, YES, 1, NO, ApolloAutoCaptionsOverrideNone), @"always");
    CHECK(!ApolloAutoCaptionsWanted(YES, YES, 2, YES, ApolloAutoCaptionsOverrideNone), @"tap only");
    CHECK(ApolloAutoCaptionsWanted(YES, YES, 2, NO, ApolloAutoCaptionsOverrideOn), @"override on");
    CHECK(!ApolloAutoCaptionsWanted(YES, YES, 1, YES, ApolloAutoCaptionsOverrideOff), @"override off");
    CHECK(ApolloAutoCaptionsSanitizedSoundMode(7) == ApolloAutoCaptionsSoundModeWhenMuted, @"sanitize");
}

// ---- Auto captions service fakes ----
@interface FakeFetcher : NSObject <ApolloCaptionAudioFetching>
@property (nonatomic) NSMutableArray<NSString *> *audioFetches;
@property (nonatomic) NSMutableArray<NSString *> *cancelledAssets;
@property (nonatomic) NSMutableArray *audioCompletions;   // void (^)(NSURL *, BOOL)
@end
@implementation FakeFetcher
- (instancetype)init { if ((self = [super init])) { _audioFetches = [NSMutableArray array]; _cancelledAssets = [NSMutableArray array]; _audioCompletions = [NSMutableArray array]; } return self; }
- (void)fetchHasAudioForAssetID:(NSString *)assetID completion:(void (^)(BOOL, BOOL))completion { completion(YES, YES); }
- (void)fetchAudioForAssetID:(NSString *)assetID completion:(void (^)(NSURL *, BOOL))completion { [self.audioFetches addObject:assetID]; [self.audioCompletions addObject:[completion copy]]; }
- (void)cancelAssetID:(NSString *)assetID { [self.cancelledAssets addObject:assetID]; }
@end

@interface FakeTranscriber : NSObject <ApolloCaptionTranscribing>
@property (nonatomic) ApolloCaptionModelState reportedState;
@property (nonatomic) BOOL deferModelState;
@property (nonatomic) void (^modelStateCompletion)(ApolloCaptionModelState);
@property (nonatomic) NSMutableArray *modelStateCompletions;
@property (nonatomic) NSMutableArray<NSString *> *jobIDs, *cancelledJobs;
@property (nonatomic) NSMutableArray *wordsBlocks, *completionBlocks;
@property (nonatomic) NSInteger installCalls;
@property (nonatomic) void (^installCompletion)(BOOL);
@end
@implementation FakeTranscriber
- (instancetype)init { if ((self = [super init])) { _reportedState = ApolloCaptionModelStateNotInstalled; _jobIDs = [NSMutableArray array]; _cancelledJobs = [NSMutableArray array]; _wordsBlocks = [NSMutableArray array]; _completionBlocks = [NSMutableArray array]; _modelStateCompletions = [NSMutableArray array]; } return self; }
- (void)checkSupport:(void (^)(BOOL))completion { completion(YES); }
- (void)modelState:(void (^)(ApolloCaptionModelState))completion {
    if (self.deferModelState) { self.modelStateCompletion = [completion copy]; [self.modelStateCompletions addObject:[completion copy]]; return; }
    completion(self.reportedState);
}
- (void)installModel:(void (^)(BOOL))completion { self.installCalls++; self.installCompletion = [completion copy]; }
- (void)transcribeFileAtURL:(NSURL *)fileURL jobID:(NSString *)jobID words:(void (^)(NSArray<NSString *> *, NSArray<NSNumber *> *, NSArray<NSNumber *> *))words completion:(void (^)(BOOL))completion {
    [self.jobIDs addObject:jobID]; [self.wordsBlocks addObject:[words copy]]; [self.completionBlocks addObject:[completion copy]];
}
- (void)cancelJobID:(NSString *)jobID { [self.cancelledJobs addObject:jobID]; }
@end

static NSURL *FakeAudioURL(void) { return [NSURL fileURLWithPath:@"/tmp/fake-audio.mp4"]; }
static void FireAudio(FakeFetcher *f, NSUInteger index, NSURL *url, BOOL hasAudio) { void (^b)(NSURL *, BOOL) = f.audioCompletions[index]; b(url, hasAudio); }
static void FireWords(FakeTranscriber *t, NSUInteger index, NSArray *words, NSArray *starts, NSArray *ends) { void (^b)(NSArray *, NSArray *, NSArray *) = t.wordsBlocks[index]; b(words, starts, ends); }
static void FireDone(FakeTranscriber *t, NSUInteger index, BOOL ok) { void (^b)(BOOL) = t.completionBlocks[index]; b(ok); }
static ApolloAutoCaptionsService *MakeService(FakeFetcher *f, FakeTranscriber *t, NSUInteger limit) {
    return [[ApolloAutoCaptionsService alloc] initWithFetcher:f transcriber:t cacheLimit:limit];
}
static void FinishAsset(ApolloAutoCaptionsService *s, FakeFetcher *f, FakeTranscriber *t, NSString *assetID) {
    [s acquireTrackForAssetID:assetID];
    FireAudio(f, f.audioCompletions.count - 1, FakeAudioURL(), YES);
    FireWords(t, t.wordsBlocks.count - 1, @[@"Hi."], @[@1.0], @[@1.5]);
    FireDone(t, t.completionBlocks.count - 1, YES);
    [s releaseTrackForAssetID:assetID];
}

static void TestServiceReusesTrack(void) {
    FakeFetcher *f = [FakeFetcher new]; FakeTranscriber *t = [FakeTranscriber new];
    ApolloAutoCaptionsService *s = MakeService(f, t, 10);
    ApolloCaptionTrack *a = [s acquireTrackForAssetID:@"a"];
    ApolloCaptionTrack *b = [s acquireTrackForAssetID:@"a"];
    CHECK(a == b, @"same track");
    CHECK(f.audioFetches.count == 1, @"one fetch, got %lu", (unsigned long)f.audioFetches.count);
    CHECK(a.state == ApolloCaptionTrackStatePending, @"pending");
    [s releaseTrackForAssetID:@"a"];
    CHECK(f.cancelledAssets.count == 0, @"still one user, not cancelled");
    [s releaseTrackForAssetID:@"a"];
    CHECK([f.cancelledAssets containsObject:@"a"], @"cancelled at zero");
}
static void TestServiceStreamsBeforeCompletion(void) {
    FakeFetcher *f = [FakeFetcher new]; FakeTranscriber *t = [FakeTranscriber new];
    ApolloAutoCaptionsService *s = MakeService(f, t, 10);
    __block int posts = 0;
    id obs = [[NSNotificationCenter defaultCenter] addObserverForName:ApolloCaptionTrackDidChangeNotification object:nil queue:nil usingBlock:^(NSNotification *n) { (void)n; posts++; }];
    ApolloCaptionTrack *track = [s acquireTrackForAssetID:@"a"];
    FireAudio(f, 0, FakeAudioURL(), YES);
    CHECK(track.state == ApolloCaptionTrackStateTranscribing, @"transcribing once audio arrives");
    CHECK(t.jobIDs.count == 1, @"one transcribe call");
    FireWords(t, 0, @[@"Hello", @"world."], @[@1.0, @1.5], @[@1.4, @2.0]);
    CHECK(track.cues.count == 1, @"cue before completion, got %lu", (unsigned long)track.cues.count);
    CHECK(track.state == ApolloCaptionTrackStateTranscribing, @"still transcribing");
    FireDone(t, 0, YES);
    CHECK(track.state == ApolloCaptionTrackStateFinished, @"finished");
    CHECK(posts >= 2, @"notifications posted, got %d", posts);
    [[NSNotificationCenter defaultCenter] removeObserver:obs];
}
static void TestServiceNoAudio(void) {
    FakeFetcher *f = [FakeFetcher new]; FakeTranscriber *t = [FakeTranscriber new];
    ApolloAutoCaptionsService *s = MakeService(f, t, 10);
    ApolloCaptionTrack *track = [s acquireTrackForAssetID:@"a"];
    FireAudio(f, 0, nil, NO);
    CHECK(track.state == ApolloCaptionTrackStateNoAudio, @"no audio");
    CHECK(t.jobIDs.count == 0, @"no transcribe call");
    [s releaseTrackForAssetID:@"a"];
    [s acquireTrackForAssetID:@"a"];
    CHECK(f.audioFetches.count == 1, @"NoAudio is cached");
}
static void TestServiceFetchFailureNotCached(void) {
    FakeFetcher *f = [FakeFetcher new]; FakeTranscriber *t = [FakeTranscriber new];
    ApolloAutoCaptionsService *s = MakeService(f, t, 10);
    ApolloCaptionTrack *track = [s acquireTrackForAssetID:@"a"];
    FireAudio(f, 0, nil, YES);
    CHECK(track.state == ApolloCaptionTrackStateFailed, @"failed");
    [s releaseTrackForAssetID:@"a"];
    ApolloCaptionTrack *again = [s acquireTrackForAssetID:@"a"];
    CHECK(f.audioFetches.count == 2, @"second fetch, got %lu", (unsigned long)f.audioFetches.count);
    CHECK(again != track && again.state == ApolloCaptionTrackStatePending, @"fresh track");
}
static void TestServiceTranscriptionFailureNotCached(void) {
    FakeFetcher *f = [FakeFetcher new]; FakeTranscriber *t = [FakeTranscriber new];
    ApolloAutoCaptionsService *s = MakeService(f, t, 10);
    ApolloCaptionTrack *track = [s acquireTrackForAssetID:@"a"];
    FireAudio(f, 0, FakeAudioURL(), YES);
    FireDone(t, 0, NO);
    CHECK(track.state == ApolloCaptionTrackStateFailed, @"failed");
    [s releaseTrackForAssetID:@"a"];
    [s acquireTrackForAssetID:@"a"];
    CHECK(f.audioFetches.count == 2, @"failed transcription is not cached");
}
static void TestServiceReleaseCancels(void) {
    FakeFetcher *f = [FakeFetcher new]; FakeTranscriber *t = [FakeTranscriber new];
    ApolloAutoCaptionsService *s = MakeService(f, t, 10);
    [s acquireTrackForAssetID:@"a"];
    FireAudio(f, 0, FakeAudioURL(), YES);
    NSString *firstJob = t.jobIDs[0];
    [s releaseTrackForAssetID:@"a"];
    CHECK([t.cancelledJobs containsObject:firstJob], @"job cancelled");
    CHECK([f.cancelledAssets containsObject:@"a"], @"asset cancelled");
    [s acquireTrackForAssetID:@"a"];
    FireAudio(f, 1, FakeAudioURL(), YES);
    CHECK(t.jobIDs.count == 2 && ![t.jobIDs[1] isEqualToString:firstJob], @"new job id");
}
static void TestServiceIgnoresLateCallbacks(void) {
    FakeFetcher *f = [FakeFetcher new]; FakeTranscriber *t = [FakeTranscriber new];
    ApolloAutoCaptionsService *s = MakeService(f, t, 10);
    [s acquireTrackForAssetID:@"a"];
    FireAudio(f, 0, FakeAudioURL(), YES);
    [s releaseTrackForAssetID:@"a"];
    ApolloCaptionTrack *second = [s acquireTrackForAssetID:@"a"];
    FireAudio(f, 1, FakeAudioURL(), YES);
    FireWords(t, 0, @[@"Stale."], @[@1.0], @[@1.5]);
    FireDone(t, 0, YES);
    CHECK(second.cues.count == 0, @"no cues from the old job");
    CHECK(second.state == ApolloCaptionTrackStateTranscribing, @"not finished by the old job");
    // A late fetch completion of a cancelled first job must not move the new track either.
    FakeFetcher *f2 = [FakeFetcher new]; FakeTranscriber *t2 = [FakeTranscriber new];
    ApolloAutoCaptionsService *s2 = MakeService(f2, t2, 10);
    [s2 acquireTrackForAssetID:@"b"];
    [s2 releaseTrackForAssetID:@"b"];
    ApolloCaptionTrack *b2 = [s2 acquireTrackForAssetID:@"b"];
    FireAudio(f2, 0, FakeAudioURL(), YES);
    CHECK(b2.state == ApolloCaptionTrackStatePending && t2.jobIDs.count == 0, @"stale fetch ignored");
}
static void TestServiceLRU(void) {
    FakeFetcher *f = [FakeFetcher new]; FakeTranscriber *t = [FakeTranscriber new];
    ApolloAutoCaptionsService *s = MakeService(f, t, 2);
    FinishAsset(s, f, t, @"a"); FinishAsset(s, f, t, @"b"); FinishAsset(s, f, t, @"c");
    CHECK(f.audioFetches.count == 3, @"three fetches");
    [s acquireTrackForAssetID:@"a"];
    CHECK(f.audioFetches.count == 4, @"a was evicted, got %lu", (unsigned long)f.audioFetches.count);
    ApolloCaptionTrack *c = [s acquireTrackForAssetID:@"c"];
    CHECK(f.audioFetches.count == 4 && c.state == ApolloCaptionTrackStateFinished, @"c still cached");
}
static void TestServiceModelInstall(void) {
    FakeFetcher *f = [FakeFetcher new]; FakeTranscriber *t = [FakeTranscriber new];
    ApolloAutoCaptionsService *s = MakeService(f, t, 10);
    CHECK(!s.supported && s.modelState == ApolloCaptionModelStateUnknown, @"initial");
    __block int stateNotes = 0;
    id obs = [[NSNotificationCenter defaultCenter] addObserverForName:ApolloAutoCaptionsServiceStateDidChangeNotification object:s queue:nil usingBlock:^(NSNotification *n) { (void)n; stateNotes++; }];
    [s refreshSupport];
    CHECK(s.supported && s.modelState == ApolloCaptionModelStateNotInstalled, @"refreshed");
    int before = stateNotes;
    [s installModelIfNeeded];
    CHECK(s.modelState == ApolloCaptionModelStateDownloading, @"downloading");
    CHECK(stateNotes > before, @"state notification posted");
    [s installModelIfNeeded];
    CHECK(t.installCalls == 1, @"no second install, got %ld", (long)t.installCalls);
    t.installCompletion(YES);
    CHECK(s.modelState == ApolloCaptionModelStateReady, @"ready");
    [s installModelIfNeeded];
    CHECK(t.installCalls == 1, @"ready needs no install");
    [[NSNotificationCenter defaultCenter] removeObserver:obs];
}
static void TestServiceHasAudio(void) {
    FakeFetcher *f = [FakeFetcher new]; FakeTranscriber *t = [FakeTranscriber new];
    ApolloAutoCaptionsService *s = MakeService(f, t, 10);
    __block BOOL known = NO, has = NO;
    [s hasAudioForAssetID:@"a" completion:^(BOOL k, BOOL h) { known = k; has = h; }];
    CHECK(known && has, @"manifest answer forwarded");
}

static void TestServiceInstallBeforeStateKnown(void) {
    FakeFetcher *f = [FakeFetcher new]; FakeTranscriber *t = [FakeTranscriber new]; t.deferModelState = YES;
    ApolloAutoCaptionsService *s = MakeService(f, t, 10);
    [s refreshSupport];
    CHECK(s.supported && s.modelState == ApolloCaptionModelStateUnknown, @"supported, state unknown");
    [s installModelIfNeeded];
    CHECK(t.installCalls == 0, @"deferred, got %ld", (long)t.installCalls);
    t.modelStateCompletion(ApolloCaptionModelStateNotInstalled);
    CHECK(t.installCalls == 1, @"install once state is known, got %ld", (long)t.installCalls);
    CHECK(s.modelState == ApolloCaptionModelStateDownloading, @"downloading");

    FakeTranscriber *t2 = [FakeTranscriber new]; t2.deferModelState = YES;
    ApolloAutoCaptionsService *s2 = MakeService(f, t2, 10);
    [s2 refreshSupport];
    [s2 installModelIfNeeded];
    t2.modelStateCompletion(ApolloCaptionModelStateReady);
    CHECK(t2.installCalls == 0, @"already ready, got %ld", (long)t2.installCalls);
    CHECK(s2.modelState == ApolloCaptionModelStateReady, @"ready");
}

static void TestServiceStaleModelStateDuringInstall(void) {
    FakeFetcher *f = [FakeFetcher new]; FakeTranscriber *t = [FakeTranscriber new]; t.deferModelState = YES;
    ApolloAutoCaptionsService *s = MakeService(f, t, 10);
    [s refreshSupport];
    [s refreshSupport];
    CHECK(t.modelStateCompletions.count == 2, @"two overlapping requests, got %lu", (unsigned long)t.modelStateCompletions.count);
    void (^first)(ApolloCaptionModelState) = t.modelStateCompletions[0];
    void (^second)(ApolloCaptionModelState) = t.modelStateCompletions[1];
    second(ApolloCaptionModelStateNotInstalled);
    [s installModelIfNeeded];
    CHECK(s.modelState == ApolloCaptionModelStateDownloading && t.installCalls == 1, @"installing");
    first(ApolloCaptionModelStateNotInstalled);
    CHECK(s.modelState == ApolloCaptionModelStateDownloading, @"stale answer ignored");
    [s installModelIfNeeded];
    CHECK(t.installCalls == 1, @"no second install, got %ld", (long)t.installCalls);
    t.installCompletion(YES);
    CHECK(s.modelState == ApolloCaptionModelStateReady, @"ready");
}

static void TestServiceStaleModelStateAfterInstall(void) {
    FakeFetcher *f = [FakeFetcher new]; FakeTranscriber *t = [FakeTranscriber new]; t.deferModelState = YES;
    ApolloAutoCaptionsService *s = MakeService(f, t, 10);
    [s refreshSupport];
    [s refreshSupport];
    CHECK(t.modelStateCompletions.count == 2, @"two overlapping requests, got %lu", (unsigned long)t.modelStateCompletions.count);
    void (^first)(ApolloCaptionModelState) = t.modelStateCompletions[0];
    void (^second)(ApolloCaptionModelState) = t.modelStateCompletions[1];
    [s installModelIfNeeded];
    CHECK(t.installCalls == 0, @"deferred until state known");
    second(ApolloCaptionModelStateNotInstalled);
    CHECK(s.modelState == ApolloCaptionModelStateDownloading && t.installCalls == 1, @"installing");
    t.installCompletion(YES);
    CHECK(s.modelState == ApolloCaptionModelStateReady, @"ready");
    first(ApolloCaptionModelStateNotInstalled);
    CHECK(s.modelState == ApolloCaptionModelStateReady, @"late stale answer must not overwrite Ready");
    [s installModelIfNeeded];
    CHECK(t.installCalls == 1, @"install ran once, got %ld", (long)t.installCalls);
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSString *fixtures = argc > 1 ? [NSString stringWithUTF8String:argv[1]] : @"tests/fixtures/auto_captions";
        TestAssetID();
        TestManifestLowestAudio(fixtures);
        TestManifestVideoOnly(fixtures);
        TestManifestFirstBaseURL();
        TestManifestCDATA();
        TestManifestClassification(fixtures); TestDownloadFileURL(); TestFetcherRejectsUnsafeAssetID();
        TestTrackCueAtTime(); TestTrackHoldStopsAtNextCue(); TestTrackSeekBackwards(); TestTrackSplitsLongPhrase(); TestTrackSplitsLongDuration(); TestTrackRejectsBadInput(); TestTrackPunctuation(); TestBreakLines(); TestPolicy();
        TestServiceReusesTrack(); TestServiceStreamsBeforeCompletion(); TestServiceNoAudio(); TestServiceFetchFailureNotCached(); TestServiceTranscriptionFailureNotCached(); TestServiceReleaseCancels(); TestServiceIgnoresLateCallbacks(); TestServiceLRU(); TestServiceModelInstall(); TestServiceInstallBeforeStateKnown(); TestServiceStaleModelStateDuringInstall(); TestServiceStaleModelStateAfterInstall(); TestServiceHasAudio();
    }
    if (sFailures > 0) {
        fprintf(stderr, "%d failure(s)\n", sFailures);
        return 1;
    }
    printf("auto_captions_tests: all passed\n");
    return 0;
}
