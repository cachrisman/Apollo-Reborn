#import "ApolloMediaViewerPlayer.h"
#import "ApolloSwiftRuntime.h"
#import <objc/message.h>

// Same lookups as ApolloVideoHoldSpeed.xm, shared so captions find the fullscreen player identically.

static AVPlayer *PlayerFromLayer(CALayer *layer) {
    if (!layer) return nil;
    if ([layer isKindOfClass:[AVPlayerLayer class]]) {
        AVPlayer *p = [(AVPlayerLayer *)layer player];
        if (p) return p;
    }
    for (CALayer *sub in layer.sublayers) {
        AVPlayer *p = PlayerFromLayer(sub);
        if (p) return p;
    }
    return nil;
}

static AVPlayer *PlayerFromView(UIView *view) {
    if (!view) return nil;
    SEL playerLayerSel = @selector(playerLayer);
    if ([view respondsToSelector:playerLayerSel]) {
        id pl = ((id (*)(id, SEL))objc_msgSend)(view, playerLayerSel);
        if ([pl isKindOfClass:[AVPlayerLayer class]]) {
            AVPlayer *p = [(AVPlayerLayer *)pl player];
            if (p) return p;
        }
    }
    AVPlayer *p = PlayerFromLayer(view.layer);
    if (p) return p;
    for (UIView *sub in view.subviews) {
        p = PlayerFromView(sub);
        if (p) return p;
    }
    return nil;
}

static BOOL LayerHostsPlayer(CALayer *layer) {
    if ([layer isKindOfClass:[AVPlayerLayer class]]) return YES;
    for (CALayer *s in layer.sublayers) {     // shallow: immediate sublayers only
        if ([s isKindOfClass:[AVPlayerLayer class]]) return YES;
    }
    return NO;
}

static UIView *DeepestViewHostingPlayer(UIView *view) {
    if (!view) return nil;
    for (UIView *sub in view.subviews) {
        UIView *deep = DeepestViewHostingPlayer(sub);
        if (deep) return deep;
    }
    return LayerHostsPlayer(view.layer) ? view : nil;
}

AVPlayer *ApolloMediaViewerPlayer(UIViewController *mediaViewer) {
    if (!mediaViewer) return nil;

    id player = ApolloObjectIvar(mediaViewer, "player");
    if ([player isKindOfClass:[AVPlayer class]]) return (AVPlayer *)player;

    id container = ApolloObjectIvar(mediaViewer, "playerLayerContainerView");
    if ([container isKindOfClass:[UIView class]]) {
        AVPlayer *p = PlayerFromView((UIView *)container);
        if (p) return p;
    }

    return PlayerFromView(mediaViewer.isViewLoaded ? mediaViewer.view : nil);
}

UIView *ApolloMediaViewerVideoView(UIViewController *mediaViewer) {
    if (!mediaViewer) return nil;
    id c = ApolloObjectIvar(mediaViewer, "playerLayerContainerView");
    if ([c isKindOfClass:[UIView class]]) return (UIView *)c;
    UIView *host = DeepestViewHostingPlayer(mediaViewer.isViewLoaded ? mediaViewer.view : nil);
    return host ?: (mediaViewer.isViewLoaded ? mediaViewer.view : nil);
}
