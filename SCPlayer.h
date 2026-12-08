#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <MediaPlayer/MediaPlayer.h>
#import "SCMEqualizerCore.h"

void SCMObservePlayer(AVPlayer *player);
void SCMObserveFilePlayer(AVAudioPlayer *player);
void SCMStartPlaybackObservers(void);
void SCMControllerAppeared(UIViewController *controller);
void SCMRememberGraph(id title, id artist, id url, double length);

// Equaliser. Gains and preamp are in dB; SCMEqualizerCore.h holds the filters. The
// faders and the parametric points are kept apart, only one of them is heard.
typedef struct {
    BOOL enabled, parametric;
    double preamp, gains[SCMEQBands];
    SCMEQPoint points[SCMEQBands];
} SCMEQSettings;
SCMEQSettings SCMEQCurrent(void);
void SCMEQApply(SCMEQSettings settings); // audible at once, not stored
void SCMEQSave(SCMEQSettings settings);
void SCMEQPageVisible(BOOL visible);
void SCMEQPlaybackStarted(void);
NSString *SCMEQReadout(void);
void SCMInstallEqualizer(void);
void SCMObserveRedirect(AVAssetResourceLoadingRequest *loading, NSURLRequest *redirect);
float SCMReportedVolume(AVPlayer *player, float actual, const void *caller);
float SCMAppliedVolume(AVPlayer *player, float requested);
AVPlayer *SCMAudiblePlayer(AVPlayer *current);
NSUInteger SCMSoundingPlayers(void);

@interface SCMPlayback : NSObject
@property(nonatomic, copy) NSString *quality, *title, *artist;
@property(nonatomic, copy) NSString *diagnostics, *pageStatus, *graphStatus, *actionStatus;
@property(nonatomic, strong) UIImage *artwork;
@property(nonatomic) double elapsed, duration;
@property(nonatomic) BOOL playing;
@property(nonatomic, readonly) NSUInteger trackToken;
- (NSString *)qualityReadout;
- (NSString *)transportReadout;
- (BOOL)seekRatio:(double)ratio token:(NSUInteger)token;
+ (instancetype)current;
- (void)refresh;
@end

// References to SoundCloud's visible controls never keep a dismissed screen alive.
@interface SCMAnchors : NSObject
@property(nonatomic, weak) UIView *behind, *wave, *author, *art, *clock;
@property(nonatomic, weak) UIView *previous, *toggle, *next, *collapse, *shuffle, *repeatButton;
@property(nonatomic, copy) NSString *title, *artist;
@property(nonatomic, strong) NSHashTable<UIView *> *comments;
@property(nonatomic, strong) NSHashTable<UIView *> *footerViews;
@property(nonatomic, weak) UIView *nativeRoot;
@property(nonatomic, strong) NSPointerArray *actions;
@property(nonatomic, copy) NSString *likes, *replies, *timedComment;
@property(nonatomic) BOOL liked;
@property(nonatomic) double position, length;
@property(nonatomic) BOOL player;
@end

BOOL SCMCustom(void);
void SCMInstallLaunchHooks(void);
NSString *SCMRouteStatus(void);
void SCMInstallMiniRoute(UIWindow *window);
BOOL SCMDirectActive(void);
UIViewController *SCMRouteDestination(UIViewController *source, UIViewController *destination, BOOL push);
typedef NS_ENUM(NSInteger, SCMOption) {
    SCMOptionUpdates, SCMOptionAds, SCMOptionGoLite, SCMOptionCount
};
@interface SCMPage : UIViewController
@end
@interface SCMPreferences : SCMPage
@end
void SCMRegisterDefaults(void);
void SCMInstallSettingsRow(void);
BOOL SCMEnabled(SCMOption option);
void SCMOpenPreferences(UIViewController *host);
SCMAnchors *SCMExistingTargets(UIView *root);

typedef id (^SCMNeighborLookup)(NSInteger direction, id item);
@interface SCMCoverPager : UIView
@property(nonatomic,copy) SCMNeighborLookup neighbor;
@property(nonatomic,readonly) BOOL busy;
- (void)syncItem:(id)item image:(UIImage *)image paused:(BOOL)paused;
- (void)beginDrag;
- (void)dragTo:(CGFloat)dx;
- (id)targetForDirection:(NSInteger)direction;
- (void)settle:(NSInteger)direction velocity:(CGFloat)velocity completion:(void (^)(void))completion;
- (void)reset;
@end

@interface SCMPlayerView : UIView
@property(nonatomic,readonly) BOOL dragging;
@property(nonatomic,copy) void (^closePage)(void);
@property(nonatomic,copy) BOOL (^invoke)(NSUInteger action, UIButton *sender);
@property(nonatomic) BOOL standalone;
@property(nonatomic,strong) id timelineTrack, itemService;
@property(nonatomic,strong) NSNumber *transportState;
@property(nonatomic,copy) SCMNeighborLookup neighbor;
@property(nonatomic,copy) BOOL (^turnPage)(NSInteger direction, id startingItem, id targetItem);
@property(nonatomic,weak) UIView *shareComponent, *moreComponent;
@property(nonatomic, copy) void (^openSettings)(void);
@property(nonatomic, copy) void (^refreshTargets)(void);
@property(nonatomic, strong) SCMAnchors *anchors;
- (void)updateWithPlayback:(SCMPlayback *)state custom:(BOOL)custom;
@end

@interface SCMNativeTimeline : UIView
@property(nonatomic,readonly) BOOL scrubbing;
@property(nonatomic,readonly) double position, duration;
@property(nonatomic,copy) void (^preview)(double position);
- (BOOL)syncTrack:(id)track service:(id)service playing:(BOOL)playing;
- (void)detach;
@end

@interface SCMWaveform : UIControl
@property(nonatomic,readonly) BOOL scrubbing;
@property(nonatomic,readonly) double fraction;
@property(nonatomic,copy) void (^preview)(double position);
- (void)sync:(SCMPlayback *)playback title:(NSString *)title artist:(NSString *)artist;
- (void)resetInteraction;
@end
