#import "SCPlayer.h"
#import "SCMetrics.h"
#import <objc/runtime.h>
#import <substrate.h>


// Objective-C entry points verified in build 1260641. Instantiate only the
// queue service and action-specific controllers, never the native player page.
@protocol SCM873Queue <NSObject>
- (id)currentPlayQueueItem;
- (id)playQueueItemAfter:(id)item;
- (id)playQueueItemBefore:(id)item;
- (void)swipeForwardsToItem:(id)item withInteraction:(NSUInteger)value;
- (void)swipeBackwardsToItem:(id)item withInteraction:(NSUInteger)value;
- (BOOL)shouldMoveToPreviousInsteadOfRestartingCurrentItem;
- (void)moveToPreviousItemWithInteraction:(NSUInteger)value;
- (void)moveToNextItemWithInteraction:(NSUInteger)value;
- (void)rewind;
- (void)pause;
- (void)play;
@end
@protocol SCM873Item <NSObject>
- (id)urn;
- (NSString *)title;
- (NSString *)artistName;
- (id)artistUrn;
- (NSURL *)waveformURL;
- (NSURL *)permalinkURL;
- (BOOL)isShareable;
- (double)fullDuration;
@end
@protocol SCM873Transport <NSObject>
- (id)initWithPlayQueueItem:(id)item;
- (BOOL)ourTrackIsCurrent;
- (NSInteger)playerState;
- (id)playStateSignal;
- (id)subscribeNext:(void (^)(id))next error:(void (^)(NSError *))error;
- (void)dispose;
@end
@protocol SCM873Engagement <NSObject>
- (id)urn;
- (BOOL)isLiked;
- (BOOL)displayLikeCount;
- (BOOL)revealComments;
- (NSUInteger)likeCount;
- (NSUInteger)commentsCount;
- (id)subscribeTrackEngagementChangesFor:(id)urn callback:(void (^)(id value))callback;
- (void)dispose;
@end
@protocol SCM873Buttons <NSObject>
+ (id)fullScreenPlayerWithTrackUrn:(id)urn;
+ (UIViewController *)createNewPlayQueueView;
- (void)launchWithTrack:(id)urn trackingUIComponent:(id)component;
- (void)launchTrackDetailsForTrack:(id)urn;
- (id)initWithUrn:(id)urn;
- (void)launchFromSourceViewController:(UIViewController *)source animated:(BOOL)animated completion:(void (^)(void))completion;
- (id)initWithUrn:(id)urn promotedState:(id)promoted;
- (void)setUrn:(id)urn;
- (void)setViewModel:(id)model;
- (UIControl *)likeButton;
- (UILabel *)trackTitleLabel;
- (UIView *)labelContainerView;
@end

static BOOL SCMTypes(id instance, SEL selector, const char *types) {
    Method m = instance ? class_getInstanceMethod(object_getClass(instance),selector) : NULL;
    return m && strcmp(method_getTypeEncoding(m),types)==0;
}
static Class SCMSwiftClass(NSString *module, NSString *name) {
    NSString *mangled = [NSString stringWithFormat:@"_TtC%lu%@%lu%@",(unsigned long)module.length,module,
        (unsigned long)name.length,name];
    return NSClassFromString(mangled) ?: NSClassFromString([NSString stringWithFormat:@"%@.%@",module,name]);
}

static UIViewController<SCM873Buttons> *SCMMiniOwner(UIView *v) {
    Class cls = SCMSwiftClass(@"SCPlayerKit",@"NewMiniplayerItemViewController");
    if (!cls) return nil;
    for (UIResponder *r = v; r && ![r isKindOfClass:UIWindow.class]; r=r.nextResponder) {
        if ([r isKindOfClass:cls]) return (UIViewController<SCM873Buttons> *)r;
    }
    return nil;
}

// The SCUI wrappers have a designated initWithCoder: that creates their own
// SwiftUI root. Supply a locally generated, empty keyed archive. No storyboard
// player scene is instantiated, no external archive or user data is decoded.
static UIViewController<SCM873Buttons> *SCMButtonComponent(NSString *name, SEL setter) {
    Class cls = SCMSwiftClass(@"SCUI",name);
    if (!cls || ![cls isSubclassOfClass:UIViewController.class] ||
        ![cls instancesRespondToSelector:setter]) return nil;
    @try {
        NSKeyedArchiver *encoder = [[NSKeyedArchiver alloc] initRequiringSecureCoding:YES];
        [encoder finishEncoding];
        NSError *error = nil;
        NSKeyedUnarchiver *decoder = [[NSKeyedUnarchiver alloc] initForReadingFromData:encoder.encodedData error:&error];
        if (error || !decoder) return nil;
        UIViewController<SCM873Buttons> *vc = [[cls alloc] initWithCoder:decoder];
        [decoder finishDecoding];
        return vc;
    } @catch (NSException *exception) { return nil; }
}

// This controller owns its view independently of SoundCloud's full player.
// Never call -view or -loadViewIfNeeded on a rejected destination.
@interface SCMDirectController : UIViewController
@property(nonatomic,weak) UIView *mini;
@property(nonatomic,weak) UIViewController *origin;
@property(nonatomic,strong) UIViewController *alreadyLoaded;
@property(nonatomic,copy) NSString *route;
@property(nonatomic,strong) NSTimer *timer;
@property(nonatomic,strong) id<SCM873Queue> queue;
@property(nonatomic,strong) id<SCM873Buttons> comments, details, profile;
@property(nonatomic) double lastPageTurn;
@property(nonatomic,strong) UIViewController<SCM873Buttons> *share, *more;
@property(nonatomic,strong) id boundURN, transportURN;
@property(nonatomic,strong) id<SCM873Transport> stateSubscription;
@property(nonatomic) NSUInteger transportGeneration;
@property(nonatomic,strong) id<SCM873Engagement> bridge, engagement, subscription;
@property(nonatomic) NSUInteger engagementVersion;
@property(nonatomic,weak) UIViewController<SCM873Buttons> *miniOwner;
@property(nonatomic) BOOL triedComponents;
@property(nonatomic,strong) SCMPlayerView *page;
@property(nonatomic) BOOL pushed, navHidden;
@end

static __weak SCMDirectController *active;
BOOL SCMDirectActive(void) { return active != nil; }

static BOOL SCMNamedMini(UIView *v) {
    NSString *name = NSStringFromClass(v.class).lowercaseString;
    return [name containsString:@"miniplayer"] || [name containsString:@"compactplayer"] ||
        [name containsString:@"playerbar"] || [name containsString:@"smallplayer"];
}

static NSArray<UIView *> *SCMChildren(UIView *v) {
    if (!v) return @[];
    NSMutableArray *result = [NSMutableArray arrayWithObject:v];
    for (NSUInteger i=0; i<result.count && i<96; ++i) {
        UIView *child = result[i];
        if (!child.hidden && child.alpha > .02) [result addObjectsFromArray:child.subviews];
    }
    return result;
}

static BOOL SCMTitleMatch(UIView *v) {
    NSString *title = MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo[MPMediaItemPropertyTitle];
    if (!title.length) return NO;
    for (UIView *child in SCMChildren(v))
        if ([child isKindOfClass:UILabel.class] && [((UILabel *)child).text isEqualToString:title]) return YES;
    return NO;
}

static UIView *SCMMiniAt(UIView *leaf, CGPoint point, UIWindow *window) {
    CGFloat w = window.bounds.size.width, h = window.bounds.size.height;
    if (point.y < h*.60 || point.x<w*.13 || point.x>w*.78) return nil;
    UIViewController<SCM873Buttons> *item = SCMMiniOwner(leaf);
    if (item && [item respondsToSelector:@selector(labelContainerView)]) {
        UIView *label = [item labelContainerView];
        if (label.window == window && CGRectContainsPoint([label convertRect:label.bounds toView:window],point))
            return item.viewIfLoaded;
    }
    for (UIView *v=leaf; v && v != window; v=v.superview) {
        if ([v isKindOfClass:SCMPlayerView.class] || [v isKindOfClass:UITableViewCell.class] ||
            [v isKindOfClass:UICollectionViewCell.class] || [v isKindOfClass:UITabBar.class]) break;
        CGRect r = [v convertRect:v.bounds toView:window];
        if (r.size.height > 110) break;
        if (r.size.width < w*.70 || r.size.height < 36) continue;
        BOOL named = SCMNamedMini(v);
        if (SCMMiniTitleHit(r.size.width,r.size.height,CGRectGetMidY(r),w,h,point.x-r.origin.x,
                            named,!named && SCMTitleMatch(v))) return v;
    }
    return nil;
}

static UIView *SCMFindMini(UIWindow *w) {
    if (!w) return nil;
    for (int step=0; step<4; step++) {
        CGPoint p = CGPointMake(w.bounds.size.width*.43, w.bounds.size.height-w.safeAreaInsets.bottom-90+step*19);
        UIView *mini = SCMMiniAt([w hitTest:p withEvent:nil],p,w);
        if (mini) return mini;
    }
    return nil;
}

static UIViewController *SCMTop(UIWindow *w) {
    UIViewController *v = w.rootViewController;
    for (int i=0;i<16;i++) {
        UIViewController *next = v.presentedViewController;
        if (!next && [v isKindOfClass:UINavigationController.class]) next = ((UINavigationController *)v).visibleViewController;
        if (!next && [v isKindOfClass:UITabBarController.class]) next = ((UITabBarController *)v).selectedViewController;
        if (!next || next==v) break;
        v = next;
    }
    return v;
}

static SCMDirectController *SCMNewPage(UIView *mini, NSString *route) {
    SCMDirectController *page = [SCMDirectController new];
    page.mini = mini;
    page.miniOwner = SCMMiniOwner(mini);
    page.route = route;
    page.modalPresentationStyle = UIModalPresentationOverFullScreen;
    page.modalPresentationCapturesStatusBarAppearance = YES;
    return page;
}


// A full-screen navigation stack lets the player shortcut push settings
// with the same back gesture as the app's settings list.
static UINavigationController *SCMPlayerStack(SCMDirectController *page) {
    UINavigationController *stack = [[UINavigationController alloc] initWithRootViewController:page];
    stack.navigationBarHidden = YES;
    stack.modalPresentationStyle = UIModalPresentationOverFullScreen;
    stack.modalPresentationCapturesStatusBarAppearance = YES;
    return stack;
}

// 8.73.0 (1260641): keep presentPlayerFrom: intact. It also handles
// mini-player-only launches. Intercept just its fullscreen branch.
static unsigned routeMask;
static __weak SCMDirectController *opening;
static BOOL SCM873(void) {
    NSBundle *b = NSBundle.mainBundle;
    return [b.bundleIdentifier isEqual:@"com.soundcloud.TouchApp"] &&
        [[b objectForInfoDictionaryKey:@"CFBundleShortVersionString"] isEqual:@"8.73.0"] &&
        [[b objectForInfoDictionaryKey:@"CFBundleVersion"] isEqual:@"1260641"];
}

static BOOL SCMOpenInstead(id source, BOOL animated, void (^completion)(void), NSString *route) {
    if (!NSThread.isMainThread || !SCMCustom()) return NO;
    if (active || opening) {
        if (completion) dispatch_async(dispatch_get_main_queue(),completion);
        return YES;
    }
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return NO;
    UIWindow *window = [source isKindOfClass:UIViewController.class] ? ((UIViewController *)source).viewIfLoaded.window : nil;
    if ([source isKindOfClass:UIView.class]) window = ((UIView *)source).window;
    if (!window.isKeyWindow) {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class] || scene.activationState != UISceneActivationStateForegroundActive) continue;
            for (UIWindow *w in ((UIWindowScene *)scene).windows)
                if (w.isKeyWindow && w.windowLevel == UIWindowLevelNormal) { window = w; break; }
            if (window.isKeyWindow) break;
        }
    }
    UIViewController *from = SCMTop(window);
    if (!window.isKeyWindow || !from.viewIfLoaded.window || from.isBeingDismissed ||
        from.presentedViewController || [from isKindOfClass:UIAlertController.class]) return NO;
    UIView *bar = [source isKindOfClass:UIView.class] ? source : SCMFindMini(window);
    SCMDirectController *page = SCMNewPage(bar,route);
    opening = page;
    page.origin = from;
    [from presentViewController:SCMPlayerStack(page) animated:animated completion:completion];
    return YES;
}

typedef void (*SCMLaunchIMP)(id,SEL,id,BOOL,void (^)(void));
static SCMLaunchIMP originalObjC, originalSwift;
static void (*originalNotice)(id,SEL);
static void (*originalRouter)(id,SEL,id);
static void SCMRouter(id obj, SEL cmd, id notice) {
    if (!SCMOpenInstead(nil,YES,nil,@"迷你栏路由拦截 · NewMiniplayerRouter")) originalRouter(obj,cmd,notice);
}

static void SCMObjCLaunch(id obj,SEL cmd,id source,BOOL animated,void (^done)(void)) {
    if (!SCMOpenInstead(source,animated,done,@"启动前拦截 · PlayerLauncher"))
        originalObjC(obj,cmd,source,animated,done);
}
static void SCMSwiftLaunch(id obj,SEL cmd,id source,BOOL animated,void (^done)(void)) {
    if (!SCMOpenInstead(source,animated,done,@"启动前拦截 · FullScreenPlayerLauncher"))
        originalSwift(obj,cmd,source,animated,done);
}
static void SCMNotice(id obj,SEL cmd) {
    if (!SCMOpenInstead(nil,YES,nil,@"展示通知拦截 · PlayerNotificationCenter")) originalNotice(obj,cmd);
}

static BOOL SCMHookExact(Class cls, NSString *name, const char *encoding, IMP replacement, IMP *original) {
    SEL sel = NSSelectorFromString(name);
    Method m = cls ? class_getInstanceMethod(cls,sel) : NULL;
    if (!m || strcmp(method_getTypeEncoding(m),encoding) != 0) return NO;
    MSHookMessageEx(cls,sel,replacement,original);
    return *original != NULL;
}

void SCMInstallLaunchHooks(void) {
    if (!SCM873()) return;
    if (SCMHookExact(NSClassFromString(@"_TtC11SCPlayerKit19NewMiniplayerRouter"),
        @"showFullscreenPlayerFromNotificationWithNotification:","v24@0:8@16",(IMP)SCMRouter,(IMP *)&originalRouter)) routeMask |= 8;
    if (SCMHookExact(NSClassFromString(@"PlayerLauncher"),@"presentFullScreenPlayerFrom:animated:completion:",
        "v36@0:8@16B24@?28",(IMP)SCMObjCLaunch,(IMP *)&originalObjC)) routeMask |= 1;
    if (SCMHookExact(NSClassFromString(@"_TtC10SoundCloud24FullScreenPlayerLauncher"),
        @"launchFromSourceViewController:animated:completion:","v36@0:8@16B24@?28",
        (IMP)SCMSwiftLaunch,(IMP *)&originalSwift)) routeMask |= 2;
    if (SCMHookExact(NSClassFromString(@"_TtC11SCPlayerKit24PlayerNotificationCenter"),
        @"showFullscreenPlayer","v16@0:8",(IMP)SCMNotice,(IMP *)&originalNotice)) routeMask |= 4;
}
NSString *SCMRouteStatus(void) {
    return [NSString stringWithFormat:@"入口 · ObjC %@  Swift %@  通知 %@  路由 %@",
        routeMask&1 ? @"✓":@"–",routeMask&2 ? @"✓":@"–",routeMask&4 ? @"✓":@"–",routeMask&8 ? @"✓":@"–"];
}

@interface SCMMiniRoute : NSObject <UIGestureRecognizerDelegate>
@property(nonatomic,weak) UIView *mini;
@end
@implementation SCMMiniRoute
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldReceiveTouch:(UITouch *)touch {
    self.mini = nil;
    if (!SCMCustom() || active || opening || !touch.window.isKeyWindow || g.view != touch.window) return NO;
    self.mini = SCMMiniAt(touch.view,[touch locationInView:touch.window],touch.window);
    return self.mini != nil;
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldBeRequiredToFailByGestureRecognizer:(UIGestureRecognizer *)other {
    return self.mini && [other isKindOfClass:UITapGestureRecognizer.class] &&
        ([other.view isDescendantOfView:self.mini] || [self.mini isDescendantOfView:other.view]);
}
- (void)open:(UITapGestureRecognizer *)tap {
    UIView *mini = self.mini;
    if (!SCMCustom() || active || !mini.window || tap.state != UIGestureRecognizerStateRecognized) return;
    UIViewController *from = SCMTop(mini.window);
    if (!from || from.isBeingDismissed || from.presentedViewController || [from isKindOfClass:UIAlertController.class]) return;
    SCMOpenInstead(mini,YES,nil,[NSString stringWithFormat:@"迷你栏直达 · %@",NSStringFromClass(mini.class)]);
}
@end

void SCMInstallMiniRoute(UIWindow *window) {
    static char key;
    if (!window || objc_getAssociatedObject(window,&key)) return;
    SCMMiniRoute *route = [SCMMiniRoute new];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:route action:@selector(open:)];
    tap.delegate = route;
    tap.cancelsTouchesInView = YES;
    tap.delaysTouchesEnded = YES;
    objc_setAssociatedObject(window,&key,route,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [window addGestureRecognizer:tap];
}

UIViewController *SCMRouteDestination(UIViewController *source, UIViewController *destination, BOOL push) {
    if (!destination || !NSThread.isMainThread || !SCMCustom() || active ||
        [destination isKindOfClass:SCMDirectController.class] || !source.viewIfLoaded.window) return destination;
    UIViewController *candidate = destination;
    if ([candidate isKindOfClass:UINavigationController.class])
        candidate = ((UINavigationController *)candidate).topViewController;
    if (!candidate || [candidate isKindOfClass:SCMDirectController.class]) return destination;
    NSString *name = NSStringFromClass(candidate.class);
    NSString *leaf = [name componentsSeparatedByString:@"."].lastObject.lowercaseString;
    if (![@[@"playerviewcontroller",@"fullplayerviewcontroller",
            @"playerpageviewcontroller",@"fullsizeplayerviewcontroller",@"expandedplayerviewcontroller",@"nowplayingviewcontroller",
            @"fullscreenplayerviewcontroller",@"scplayerviewcontroller",
            @"scnowplayingviewcontroller",@"scfullplayerviewcontroller"] containsObject:leaf]) return destination;
    if ([NSBundle bundleForClass:candidate.class] != NSBundle.mainBundle && ![name.lowercaseString containsString:@"soundcloud"]) return destination;
    NSString *route = [NSString stringWithFormat:@"%@拦截 · %@ · 原视图%@",
        push ? @"导航" : @"弹出",name,candidate.isViewLoaded ? @"已预载" : @"未加载"];
    SCMDirectController *page = SCMNewPage(SCMFindMini(source.viewIfLoaded.window),route);
    if (candidate.isViewLoaded) page.alreadyLoaded = candidate;
    page.origin = source;
    page.pushed = push;
    return push ? page : SCMPlayerStack(page);
}

// Only inspect controls already owned by the current track's compact player.
// Never search unrelated cells, invent taps or load an offscreen full player.
static NSString *SCMControlKey(UIControl *c) {
    NSMutableString *key = [NSMutableString stringWithFormat:@"%@ %@ %@",NSStringFromClass(c.class),
        c.accessibilityIdentifier ?: @"",c.accessibilityLabel ?: @""];
    for (id receiver in c.allTargets) {
        if (receiver == NSNull.null) continue;
        for (NSString *name in [c actionsForTarget:receiver forControlEvent:UIControlEventTouchUpInside])
            [key appendFormat:@" %@",name];
    }
    return key.lowercaseString;
}

static NSInteger SCMOperation(UIControl *c, UIView *mini) {
    NSString *key = SCMControlKey(c);
    if ([key containsString:@"dislike"] || [key containsString:@"related"]) return -1;
    NSArray *names = @[@[@"likebutton",@"liketrack",@"togglelike",@"unlike",@"favoritebutton",@"点赞",@"喜欢"],
                       @[@"comment",@"评论"],@[@"share",@"分享"],@[@"queue",@"upnext",@"队列"],
                       @[@"morebutton",@"optionsbutton",@"更多"],@[@"previoustrack",@"skipback",@"上一首"],
                       @[@"playpause",@"toggleplay",@"pausebutton",@"playbutton",@"暂停",@"播放按钮"],
                       @[@"nexttrack",@"skipforward",@"下一首"]];
    for (NSUInteger i=0; i<names.count; i++)
        for (NSString *s in names[i]) if ([key containsString:s]) return i;
    CGRect rect = [c convertRect:c.bounds toView:mini];
    CGFloat x = CGRectGetMidX(rect)/MAX(1,mini.bounds.size.width);
    if (rect.size.width >= 24 && rect.size.width <= 76 && x>.025 && x<.165) return 6;
    if (rect.size.width >= 24 && rect.size.width <= 70 && x>.863 && x<.985 &&
        ([key containsString:@" like"] || [key containsString:@"heart"] || [key containsString:@"收藏"])) return 0;
    return -1;
}

@implementation SCMDirectController
- (UIStatusBarStyle)preferredStatusBarStyle { return UIStatusBarStyleLightContent; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskPortrait; }
- (void)loadView {
    self.page = [[SCMPlayerView alloc] initWithFrame:CGRectZero];
    self.page.standalone = YES;
    if (SCM873()) {
        id queue = [NSClassFromString(@"PlayerPageService") new];
        if (SCMTypes(queue,@selector(currentPlayQueueItem),"@16@0:8") &&
            SCMTypes(queue,@selector(moveToPreviousItemWithInteraction:),"v24@0:8Q16") &&
            SCMTypes(queue,@selector(moveToNextItemWithInteraction:),"v24@0:8Q16") &&
            SCMTypes(queue,@selector(play),"v16@0:8") && SCMTypes(queue,@selector(pause),"v16@0:8") &&
            SCMTypes(queue,@selector(rewind),"v16@0:8")) self.queue = queue;
    }
    self.view = self.page;
    __weak typeof(self) owner = self;
    self.page.closePage = ^{ [owner close]; };
    self.page.refreshTargets = ^{ [owner refreshControls]; };
    self.page.neighbor = ^id(NSInteger direction,id item) {
        return [owner adjacentTrack:direction from:item];
    };
    self.page.turnPage = ^BOOL(NSInteger direction,id start,id target) {
        return [owner turnToAdjacentTrack:direction startingItem:start target:target];
    };
    self.page.openSettings = ^{ [owner preferences]; };
    self.page.invoke = ^BOOL(NSUInteger op,UIButton *sender) {
        return [owner invoke:op sender:sender];
    };
}
- (id<SCM873Item>)currentTrack {
    id<SCM873Item> track = self.queue.currentPlayQueueItem;
    if (![track respondsToSelector:@selector(urn)] || ![track respondsToSelector:@selector(title)] ||
        ![track respondsToSelector:@selector(artistName)] || ![track respondsToSelector:@selector(waveformURL)]) return nil;
    return track;
}
- (void)attachComponent:(UIViewController *)component {
    if (!component || component.parentViewController) return;
    [self addChildViewController:component];
    component.view.backgroundColor = UIColor.clearColor;
    component.view.opaque = NO;
    [self.page addSubview:component.view];
    [component didMoveToParentViewController:self];
}
// Re-read the same current item used by the waveform. MPNowPlaying and a
// previously observed AVPlayer can still report "playing" after a style switch.
- (void)clearTransport {
    ++_transportGeneration;
    if ([_stateSubscription respondsToSelector:@selector(dispose)]) [_stateSubscription dispose];
    _stateSubscription = nil;
    self.transportURN = nil;
    self.page.itemService = nil;
    self.page.transportState = nil;
}
- (NSInteger)readTransport:(id<SCM873Item>)track {
    id<SCM873Transport> service = self.page.itemService;
    if (![self.transportURN isEqual:track.urn] || !service.ourTrackIsCurrent) {
        [self clearTransport];
        Class cls = NSClassFromString(@"PlayerItemService");
        if (!track.urn || ![cls instancesRespondToSelector:@selector(initWithPlayQueueItem:)])
            return SCMTransportUnknown;
        id<SCM873Transport> candidate = (id)[cls alloc];
        if (!SCMTypes(candidate,@selector(initWithPlayQueueItem:),"@24@0:8@16")) return SCMTransportUnknown;
        service = [candidate initWithPlayQueueItem:track];
        if (!SCMTypes(service,@selector(ourTrackIsCurrent),"B16@0:8") ||
            !SCMTypes(service,@selector(playerState),"q16@0:8") || !service.ourTrackIsCurrent)
            return SCMTransportUnknown;
        self.transportURN = track.urn;
        self.page.itemService = service;
        id<SCM873Transport> signal = SCMTypes(service,@selector(playStateSignal),"@16@0:8") ? service.playStateSignal : nil;
        if ([signal respondsToSelector:@selector(subscribeNext:error:)]) {
            NSUInteger generation = _transportGeneration;
            __weak typeof(self) owner = self;
            self.stateSubscription = [signal subscribeNext:^(id event) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    SCMDirectController *page = owner;
                    if (page && page.transportGeneration == generation && page == active && SCMCustom())
                        [page refresh];
                });
            } error:^(NSError *error) {
                // The visible controller also polls playerState on its regular UI tick.
            }];
        }
    }
    NSInteger state = service.playerState;
    self.page.transportState = @(state);
    return state;
}
- (void)watchEngagement:(id)urn {
    NSUInteger version = ++_engagementVersion;
    if ([_subscription respondsToSelector:@selector(dispose)]) [_subscription dispose];
    _subscription = nil;
    _engagement = nil;
    if (!urn) return;
    if (!_bridge) _bridge = [NSClassFromString(@"EngagementServiceBridge") new];
    if (!SCMTypes(_bridge,@selector(subscribeTrackEngagementChangesFor:callback:),"@32@0:8@16@?24")) return;
    __weak typeof(self) owner = self;
    _subscription = [_bridge subscribeTrackEngagementChangesFor:urn callback:^(id value) {
        dispatch_async(dispatch_get_main_queue(), ^{
            SCMDirectController *page = owner;
            if (!page || page.engagementVersion != version || ![value isKindOfClass:NSClassFromString(@"TrackEngagement")]) return;
            id<SCM873Engagement> data = value;
            if ([data.urn isEqual:page.boundURN]) page.engagement = data;
        });
    }];
}
- (void)updateComponentsFor:(id<SCM873Item>)track {
    id urn = track.urn;
    BOOL canShare = [track respondsToSelector:@selector(isShareable)] && track.isShareable;
    if (!urn) {
        self.share.viewIfLoaded.hidden = self.more.viewIfLoaded.hidden = YES;
        if (self.boundURN) [self watchEngagement:nil];
        self.boundURN = nil;
        return;
    }
    if (!self.triedComponents) {
        self.triedComponents = YES;
        self.share = SCMButtonComponent(@"FullScreenPlayerShareButtonWrapper",@selector(setUrn:));
        self.more = SCMButtonComponent(@"FullScreenPlayerMoreButtonWrapper",@selector(setViewModel:));
        [self attachComponent:self.share];
        [self attachComponent:self.more];
        self.page.shareComponent = self.share.viewIfLoaded;
        self.page.moreComponent = self.more.viewIfLoaded;
    }
    self.share.viewIfLoaded.hidden = !canShare;
    if ([self.boundURN isEqual:urn]) return;
    self.boundURN = urn;
    [self watchEngagement:urn];
    if (SCMTypes(self.share,@selector(setUrn:),"v24@0:8@16")) [self.share setUrn:urn];
    Class modelClass = SCMSwiftClass(@"SCUI",@"FSPMoreButtonViewModel");
    self.more.viewIfLoaded.hidden = YES;
    if (SCMTypes(self.more,@selector(setViewModel:),"v24@0:8@16") &&
        [modelClass instancesRespondToSelector:@selector(initWithUrn:promotedState:)]) {
        id model = [(id<SCM873Buttons>)[modelClass alloc] initWithUrn:urn promotedState:nil];
        if (model) { [self.more setViewModel:model]; self.more.viewIfLoaded.hidden = NO; }
    }
    if ([track respondsToSelector:@selector(fullDuration)])
        SCMRememberGraph(track.title,track.artistName,track.waveformURL,track.fullDuration);
}
- (id<SCM873Item>)adjacentTrack:(NSInteger)direction from:(id<SCM873Item>)item {
    if (!item || !direction) return nil;
    SEL fetch = direction > 0 ? @selector(playQueueItemAfter:) : @selector(playQueueItemBefore:);
    if (!SCMTypes(self.queue,fetch,"@24@0:8@16")) return nil;
    id adjacent = direction > 0 ? [self.queue playQueueItemAfter:item] : [self.queue playQueueItemBefore:item];
    return [adjacent respondsToSelector:@selector(urn)] ? adjacent : nil;
}
- (BOOL)turnToAdjacentTrack:(NSInteger)direction startingItem:(id<SCM873Item>)start target:(id<SCM873Item>)target {
    if (!self.queue || !self.viewIfLoaded.window || self.presentedViewController ||
        self.page.dragging || !direction || !start) return NO;
    id<SCM873Item> current = [self currentTrack];
    if (![start.urn isEqual:current.urn] || ![current.urn isEqual:self.boundURN]) return NO;
    double now = NSProcessInfo.processInfo.systemUptime;
    if (now-self.lastPageTurn < .35) return NO;
    BOOL next = direction > 0;
    SEL swipe = next ? @selector(swipeForwardsToItem:withInteraction:) : @selector(swipeBackwardsToItem:withInteraction:);
    if (!SCMTypes(self.queue,swipe,"v32@0:8@16Q24")) return NO;
    id<SCM873Item> adjacent = [self adjacentTrack:direction from:current];
    if (!adjacent) {
        UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification,next ? @"没有下一首" : @"没有上一首");
        return NO;
    }
    if (![adjacent.urn isEqual:target.urn]) return NO;
    self.lastPageTurn = now;
    // PlayerPageViewController uses interaction 5 after an interactive transition.
    if (next) [self.queue swipeForwardsToItem:adjacent withInteraction:5];
    else [self.queue swipeBackwardsToItem:adjacent withInteraction:5];
    SCMPlayback.current.actionStatus = next ? @"封面左滑 · 下一首" : @"封面右滑 · 上一首";
    return YES;
}
- (BOOL)performPlayerAction:(NSUInteger)op sender:(UIButton *)sender {
    if (!self.queue || self.presentedViewController || !self.viewIfLoaded.window) return NO;
    id<SCM873Item> track = [self currentTrack];
    if (!track) return NO;
    if (op == 8 || op == 9) {
        if (![track.urn isEqual:self.boundURN]) return NO;
        if (op == 9) {
            if (!self.details) self.details = [SCMSwiftClass(@"SoundCloud",@"TrackPlayerTrackDetailsLauncher") new];
            if (!SCMTypes(self.details,@selector(launchTrackDetailsForTrack:),"v24@0:8@16")) return NO;
            [self.details launchTrackDetailsForTrack:track.urn];
        } else {
            if (![track respondsToSelector:@selector(artistUrn)] || !track.artistUrn) return NO;
            Class cls = SCMSwiftClass(@"SoundCloud",@"EntityLauncher");
            if (![cls instancesRespondToSelector:@selector(initWithUrn:)]) return NO;
            self.profile = [(id<SCM873Buttons>)[cls alloc] initWithUrn:track.artistUrn];
            if (!SCMTypes(self.profile,@selector(launchFromSourceViewController:animated:completion:),"v36@0:8@16B24@?28")) return NO;
            [self.profile launchFromSourceViewController:self animated:YES completion:nil];
        }
        return YES;
    }
    // 4 is the interaction value passed by PlayerPageViewController's two
    // tap handlers. A previous tap can rewind, depending on the current item.
    if (op == 5 && [self.queue respondsToSelector:@selector(shouldMoveToPreviousInsteadOfRestartingCurrentItem)]) {
        if (self.queue.shouldMoveToPreviousInsteadOfRestartingCurrentItem)
            [self.queue moveToPreviousItemWithInteraction:4];
        else [self.queue rewind];
        return YES;
    }
    if (op == 6) {
        NSInteger state = [self readTransport:track];
        SCMTransportCommand command = SCMCommandForState(state);
        if (command == SCMNoCommand || ![track.urn isEqual:self.boundURN]) {
            SCMPlayback.current.actionStatus = @"当前曲目暂不可操作";
            [self.page setNeedsLayout];
            return YES;
        }
        if (command == SCMPauseCommand) [self.queue pause]; else [self.queue play];
        SCMPlayback.current.actionStatus = [NSString stringWithFormat:@"原生状态 %ld · 已请求%@",
            (long)state,command == SCMPauseCommand ? @"暂停" : @"播放"];
        __weak typeof(self) owner = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,80*NSEC_PER_MSEC),dispatch_get_main_queue(),^{ [owner refresh]; });
        return YES;
    }
    if (op == 7) { [self.queue moveToNextItemWithInteraction:4]; return YES; }
    if (op == 3) {
        Class<SCM873Buttons> factory = SCMSwiftClass(@"SoundCloud",@"PlayQueueViewControllerFactory");
        if (!SCMTypes(factory,@selector(createNewPlayQueueView),"@16@0:8")) return NO;
        UIViewController *vc = [factory createNewPlayQueueView];
        if (![vc isKindOfClass:UIViewController.class]) return NO;
        vc.modalPresentationStyle = UIModalPresentationPageSheet;
        [self presentViewController:vc animated:YES completion:nil];
        return YES;
    }
    if (op == 1 && track.urn) {
        Class<SCM873Buttons> context = SCMSwiftClass(@"SCFoundation",@"TrackingUIComponent");
        if (!SCMTypes(context,@selector(fullScreenPlayerWithTrackUrn:),"@24@0:8@16")) return NO;
        if (!self.comments) self.comments = [SCMSwiftClass(@"SoundCloud",@"TrackPlayerCommentsLauncher") new];
        if (!SCMTypes(self.comments,@selector(launchWithTrack:trackingUIComponent:),"v32@0:8@16@24")) return NO;
        id component = [context fullScreenPlayerWithTrackUrn:track.urn];
        if (!component) return NO;
        [self.comments launchWithTrack:track.urn trackingUIComponent:component];
        return YES;
    }
    if (op == 2 && [track respondsToSelector:@selector(isShareable)] && track.isShareable &&
        [track respondsToSelector:@selector(permalinkURL)]) {
        NSURL *url = track.permalinkURL;
        if (![url isKindOfClass:NSURL.class] || ![url.scheme.lowercaseString isEqual:@"https"] ||
            !([url.host.lowercaseString isEqual:@"soundcloud.com"] || [url.host.lowercaseString hasSuffix:@".soundcloud.com"])) return NO;
        UIActivityViewController *sheet = [[UIActivityViewController alloc] initWithActivityItems:@[url] applicationActivities:nil];
        sheet.popoverPresentationController.sourceView = sender;
        sheet.popoverPresentationController.sourceRect = sender.bounds;
        [self presentViewController:sheet animated:YES completion:nil];
        return YES;
    }
    return NO;
}
- (void)refreshControls {
    SCMAnchors *a = SCMExistingTargets(self.alreadyLoaded.viewIfLoaded) ?: [SCMAnchors new];
    if (!a.actions) { a.actions = [NSPointerArray weakObjectsPointerArray]; a.actions.count = 5; }
    UIView *mini = self.mini;
    if (mini && !a.nativeRoot && !self.miniOwner) {
        a.nativeRoot = mini;
        for (UIView *v in SCMChildren(mini)) {
            if (v == mini || ![v isKindOfClass:UIControl.class] || v.hidden || v.alpha<.02) continue;
            UIControl *c = (UIControl *)v;
            NSInteger i = SCMOperation(c,mini);
            if (i < 0) continue;
            if (i==5) a.previous = c;
            else if (i==6) a.toggle = c;
            else if (i==7) a.next = c;
            else {
                [a.actions replacePointerAtIndex:i withPointer:(__bridge void *)c];
                if (!i) a.liked = c.selected || (c.accessibilityTraits & UIAccessibilityTraitSelected);
            }
        }
    }
    id<SCM873Item> track = [self currentTrack];
    if (track) {
        a.title = track.title;
        a.artist = track.artistName;
    }
    self.page.timelineTrack = track;
    NSInteger transport = [self readTransport:track];
    if (self.queue) [self updateComponentsFor:track];
    UIViewController<SCM873Buttons> *owner = self.miniOwner;
    if (track.title.length && ![owner.trackTitleLabel.text isEqual:track.title]) {
        // The mini player reuses its cells when the queue changes.
        UIViewController *parent = owner.parentViewController ?: self.origin;
        for (NSUInteger depth=0; parent && depth<4; ++depth,parent=parent.parentViewController) {
            NSMutableArray *nodes = [NSMutableArray arrayWithObject:parent];
            for (NSUInteger i=0;i<nodes.count && i<64;i++) {
                UIViewController *node = nodes[i];
                if (node == self || !node.isViewLoaded) continue;
                if ([node isKindOfClass:SCMSwiftClass(@"SCPlayerKit",@"NewMiniplayerItemViewController")]) {
                    UIViewController<SCM873Buttons> *item = (id)node;
                    if ([item.trackTitleLabel.text isEqual:track.title] && item.viewIfLoaded.window &&
                        CGRectIntersectsRect([item.viewIfLoaded convertRect:item.viewIfLoaded.bounds toView:item.viewIfLoaded.window],
                                             item.viewIfLoaded.window.bounds)) {
                        owner = self.miniOwner = item;
                        self.mini = item.viewIfLoaded;
                        break;
                    }
                }
                [nodes addObjectsFromArray:node.childViewControllers];
            }
            if ([owner.trackTitleLabel.text isEqual:track.title]) break;
        }
    }
    if (owner && owner.isViewLoaded && [owner respondsToSelector:@selector(likeButton)] &&
        [owner respondsToSelector:@selector(trackTitleLabel)] &&
        [owner.trackTitleLabel.text isEqualToString:track.title ?: SCMPlayback.current.title]) {
        UIControl *like = owner.likeButton;
        if ([like isKindOfClass:UIControl.class] && [like isDescendantOfView:owner.viewIfLoaded]) {
            a.nativeRoot = owner.viewIfLoaded;
            [a.actions replacePointerAtIndex:0 withPointer:(__bridge void *)like];
            a.liked = like.selected || (like.accessibilityTraits & UIAccessibilityTraitSelected);
        }
    }
    if (self.engagement && [self.engagement.urn isEqual:track.urn]) {
        a.liked = self.engagement.isLiked;
        if (self.engagement.displayLikeCount)
            a.likes = [NSString stringWithFormat:@"%lu",(unsigned long)self.engagement.likeCount];
        if (self.engagement.revealComments)
            a.replies = [NSString stringWithFormat:@"%lu",(unsigned long)self.engagement.commentsCount];
    }
    self.page.anchors = a;
    BOOL comment = track && [SCMSwiftClass(@"SoundCloud",@"TrackPlayerCommentsLauncher")
        instancesRespondToSelector:@selector(launchWithTrack:trackingUIComponent:)] &&
        [SCMSwiftClass(@"SCFoundation",@"TrackingUIComponent") respondsToSelector:@selector(fullScreenPlayerWithTrackUrn:)];
    BOOL list = track && [SCMSwiftClass(@"SoundCloud",@"PlayQueueViewControllerFactory")
        respondsToSelector:@selector(createNewPlayQueueView)];
    BOOL link = [track respondsToSelector:@selector(isShareable)] && track.isShareable &&
        [track respondsToSelector:@selector(permalinkURL)] && track.permalinkURL;
    SCMPlayback.current.pageStatus = [NSString stringWithFormat:
        @"%@\n原生状态 %ld · 媒体反馈 %@\n队列服务 %@ · 计数 %@\n点赞 %@ · 评论 %@ · 分享 %@\n队列 %@ · 更多 %@",
        self.route,(long)transport,SCMPlayback.current.playing ? @"播放":@"停",track ? @"✓":@"–",self.engagement ? @"✓":@"–",
        [a.actions pointerAtIndex:0] ? @"✓":@"–",comment || [a.actions pointerAtIndex:1] ? @"✓":@"–",
        self.share && !self.share.viewIfLoaded.hidden ? @"组件":link ? @"链接":@"–",
        list || [a.actions pointerAtIndex:3] ? @"✓":@"–",
        (self.more && !self.more.viewIfLoaded.hidden) || [a.actions pointerAtIndex:4] ? @"✓":@"–"];
}
- (BOOL)invoke:(NSUInteger)op sender:(UIButton *)sender {
    if (op >= 10) return NO;
    if ([self performPlayerAction:op sender:sender]) return YES;
    if (op >= 8) return NO;
    if (SCM873()) return NO;
    // Only dispatch zero-argument current-track commands exposed by a real
    // mini-player control target. Never call a selector requiring a track ID.
    NSArray *commands = @[@[@"toggleLikeForCurrentTrack",@"toggleCurrentTrackLike"],
        @[@"showCurrentTrackComments",@"showCommentsForCurrentTrack"],
        @[@"shareCurrentTrack"],@[@"showPlayQueue",@"showPlaybackQueue",@"showNextUp"],
        @[@"showCurrentTrackOptions",@"showMoreForCurrentTrack"],
        @[@"previousTrack",@"skipToPreviousTrack"],@[@"togglePlayPause",@"togglePlayback"],
        @[@"nextTrack",@"skipToNextTrack"]];
    NSMutableOrderedSet *receivers = [NSMutableOrderedSet orderedSet];
    if (self.mini) [receivers addObject:self.mini];
    for (UIView *v in SCMChildren(self.mini)) {
        if (![v isKindOfClass:UIControl.class]) continue;
        for (id target in ((UIControl *)v).allTargets) if (target != NSNull.null) [receivers addObject:target];
    }
    for (id target in receivers) {
        for (NSString *name in commands[op]) {
            SEL sel = NSSelectorFromString(name);
            Method method = class_getInstanceMethod([target class],sel);
            if (!method || method_getNumberOfArguments(method)!=2 || method_getTypeEncoding(method)[0]!='v') continue;
            if ([UIApplication.sharedApplication sendAction:sel to:target from:sender forEvent:nil]) return YES;
        }
    }
    return NO;
}
- (void)refresh {
    if (!self.viewIfLoaded.window || UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    [SCMPlayback.current refresh];
    if (!self.page.dragging || ![self.transportURN isEqual:[self currentTrack].urn]) [self refreshControls];
    else [self readTransport:self.page.timelineTrack];
    [self.page updateWithPlayback:SCMPlayback.current custom:YES];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    active = self;
    if (opening == self) opening = nil;
    if (self.pushed) {
        self.navHidden = self.navigationController.navigationBarHidden;
        [self.navigationController setNavigationBarHidden:YES animated:animated];
    }
    [SCMPlayback.current refresh];
    [self refreshControls];
    [self.page updateWithPlayback:SCMPlayback.current custom:YES];
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (!SCMCustom()) { [self close]; return; }
    [self.timer invalidate];
    __weak typeof(self) owner = self;
    self.timer = [NSTimer scheduledTimerWithTimeInterval:.4 repeats:YES block:^(NSTimer *timer) {
        if (!owner) { [timer invalidate]; return; }
        [owner refresh];
    }];
    [self refresh];
}
- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    if (self.pushed) [self.navigationController setNavigationBarHidden:self.navHidden animated:animated];
}
- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    [self.timer invalidate]; self.timer = nil;
    if (self.navigationController.topViewController != self &&
        [self.navigationController.viewControllers containsObject:self]) return;
    if (!self.presentedViewController && active == self) {
        [self clearTransport];
        active = nil;
        UIViewController *from = self.origin ?: self.presentingViewController;
        if (from && from != self) SCMControllerAppeared(from);
    }
}
- (void)dealloc {
    [_timer invalidate];
    if ([_stateSubscription respondsToSelector:@selector(dispose)]) [_stateSubscription dispose];
    if ([_subscription respondsToSelector:@selector(dispose)]) [_subscription dispose];
}
- (void)close {
    if (self.pushed && self.navigationController.topViewController==self)
        [self.navigationController popViewControllerAnimated:YES];
    else if (self.presentingViewController) [self dismissViewControllerAnimated:YES completion:nil];
}
- (void)preferences {
    SCMOpenPreferences(self);
}
@end
