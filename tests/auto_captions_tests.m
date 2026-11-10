#import <Foundation/Foundation.h>
#import "ApolloRedditVideoAudio.h"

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

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSString *fixtures = argc > 1 ? [NSString stringWithUTF8String:argv[1]] : @"tests/fixtures/auto_captions";
        TestAssetID();
        TestManifestLowestAudio(fixtures);
        TestManifestVideoOnly(fixtures);
        TestManifestFirstBaseURL();
        TestManifestCDATA();
    }
    if (sFailures > 0) {
        fprintf(stderr, "%d failure(s)\n", sFailures);
        return 1;
    }
    printf("auto_captions_tests: all passed\n");
    return 0;
}
