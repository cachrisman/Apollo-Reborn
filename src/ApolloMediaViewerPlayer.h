#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>

NS_ASSUME_NONNULL_BEGIN

// The AVPlayer of Apollo's fullscreen MediaViewerController (_TtC6Apollo21MediaViewerController):
// the `player` ivar for non-shareable media, else the AVPlayerLayer under `playerLayerContainerView`
// (shareable v.redd.it), else a view-tree scan. nil when none is found.
FOUNDATION_EXTERN AVPlayer *_Nullable ApolloMediaViewerPlayer(UIViewController *_Nullable mediaViewer);
// The view whose bounds the video fills (the `playerLayerContainerView` ivar, else the deepest view whose
// layer or an immediate sublayer is an AVPlayerLayer, else the controller's view). nil when the view isn't loaded.
FOUNDATION_EXTERN UIView *_Nullable ApolloMediaViewerVideoView(UIViewController *_Nullable mediaViewer);

NS_ASSUME_NONNULL_END
