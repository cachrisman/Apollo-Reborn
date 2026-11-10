#import <Foundation/Foundation.h>
#import "ApolloRedditVideoAudio.h"
#import "ApolloCaptionTrack.h"
#import "ApolloAutoCaptionsPolicy.h"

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

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSString *fixtures = argc > 1 ? [NSString stringWithUTF8String:argv[1]] : @"tests/fixtures/auto_captions";
        TestAssetID();
        TestManifestLowestAudio(fixtures);
        TestManifestVideoOnly(fixtures);
        TestManifestFirstBaseURL();
        TestManifestCDATA();
        TestTrackCueAtTime(); TestTrackHoldStopsAtNextCue(); TestTrackSeekBackwards(); TestTrackSplitsLongPhrase(); TestTrackRejectsBadInput(); TestTrackPunctuation(); TestBreakLines(); TestPolicy();
    }
    if (sFailures > 0) {
        fprintf(stderr, "%d failure(s)\n", sFailures);
        return 1;
    }
    printf("auto_captions_tests: all passed\n");
    return 0;
}
