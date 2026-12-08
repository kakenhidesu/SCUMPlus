#import "SCPlayer.h"
#import "SCMetrics.h"

@implementation SCMAnchors
@end

static BOOL SCMHas(NSString *string, NSArray<NSString *> *terms) {
    for (NSString *term in terms) if ([string containsString:term]) return YES;
    return NO;
}

static BOOL SCMSettingsTitle(NSString *text) {
    if (!text.length) return NO;
    NSString *title = [text.lowercaseString stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return [@[@"settings",@"settings & privacy",@"soundcloud settings",@"app settings",
              @"设置",@"設定",@"設置",@"设置与隐私",@"設定和隱私",@"einstellungen",@"réglages",
              @"paramètres",@"ajustes",@"configuración",@"impostazioni",@"설정"] containsObject:title];
}

// Inspect only this controller's visible content. A presenting controller's
// navigation title can be "Settings" while its screenshot sheet is on top.
static BOOL SCMSheet(UIViewController *vc) {
    if (!vc) return NO;
    UIView *v = vc.viewIfLoaded;
    UIWindow *win = v.window;
    NSString *name = NSStringFromClass(vc.class).lowercaseString;
    if ([vc isKindOfClass:UIActivityViewController.class] || [vc isKindOfClass:UIAlertController.class] ||
        SCMHas(name,@[@"screenshot",@"sharesheet",@"sharingview",@"shareview",@"activityviewcontroller",
                      @"sharemenu",@"sharecontroller",@"commentsviewcontroller"])) return YES;
    if (!win) return NO;
    CGRect frame = [v convertRect:v.bounds toView:win];
    return SCMPartialSheet(CGRectGetMinY(frame),frame.size.height,win.safeAreaInsets.top,win.bounds.size.height);
}

static BOOL SCMLooksLikePlayer(NSString *name) {
    return SCMHas(name,@[@"nowplaying",@"fullplayer",@"fullsizeplayer",@"expandedplayer",@"playerpage",
                         @"playbackviewcontroller",@"playercontainer",@"playercontroller",@"playerviewcontroller"])
        && !SCMHas(name,@[@"mini",@"smallplayer",@"video",@"preview",@"inline",@"adplayer"]);
}

static BOOL SCMTimeText(NSString *s) {
    if (s.length < 4 || s.length > 22 || ![s containsString:@":"]) return NO;
    return [s rangeOfCharacterFromSet:[NSCharacterSet letterCharacterSet]].location == NSNotFound &&
           [s rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet].location != NSNotFound;
}

static double SCMParseTime(NSString *value) {
    NSArray<NSString *> *parts = [value componentsSeparatedByString:@":"];
    if (parts.count != 2 && parts.count != 3) return -1;
    double seconds = 0;
    for (NSUInteger i = 0; i < parts.count; i++) {
        NSString *part = parts[i];
        if (!part.length || part.length > 3 || (i && part.integerValue >= 60) ||
            [part rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet.invertedSet].location != NSNotFound) return -1;
        seconds = seconds*60 + part.integerValue;
    }
    return seconds;
}

// No hard-coded private selectors. Only an on-screen, full-size player can own our view.
static void SCMReadActions(SCMAnchors *a, UIView *host) {
    a.actions = [NSPointerArray weakObjectsPointerArray];
    a.actions.count = 5;
    int scores[5] = {0};
    for (UIView *v in a.footerViews) {
        CGRect f = [v convertRect:v.bounds toView:host];
        unsigned i = SCMActionIndex(CGRectGetMidX(f) / MAX(1,host.bounds.size.width));
        UIControl *c = [v isKindOfClass:UIControl.class] ? (UIControl *)v : nil;
        NSString *text = [v isKindOfClass:UILabel.class] ? ((UILabel *)v).text :
            ([v isKindOfClass:UIButton.class] ? ((UIButton *)v).currentTitle : nil);
        if (i < 2 && text.length && text.length <= 12 &&
            [text rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet].location != NSNotFound) {
            if (!i) a.likes = text; else a.replies = text;
        }
        if (!i) {
            CGFloat r = 0,g = 0,b = 0,alpha = 0;
            if (c.selected || (v.accessibilityTraits & UIAccessibilityTraitSelected) ||
                ([v isKindOfClass:UIImageView.class] && [v.tintColor getRed:&r green:&g blue:&b alpha:&alpha] &&
                 r > .78 && g < .56 && b < .34 && alpha > .5)) a.liked = YES;
        }
        int score = (c.allControlEvents & (UIControlEventTouchUpInside|UIControlEventPrimaryActionTriggered)) ? 8 :
            c ? 5 : v.gestureRecognizers.count ? 4 : v.isAccessibilityElement && (v.accessibilityTraits & UIAccessibilityTraitButton) ? 3 : 0;
        if (score > scores[i]) {
            scores[i] = score;
            [a.actions replacePointerAtIndex:i withPointer:(__bridge void *)v];
        }
    }
}

static SCMAnchors *SCMFind(UIView *host, BOOL playerClass) {
    SCMAnchors *a = [SCMAnchors new];
    a.nativeRoot = host;
    a.footerViews = [NSHashTable weakObjectsHashTable];
    UIWindow *window = host.window;
    CGFloat rowY = window ? SCMFixedBand(window.bounds.size.height,window.safeAreaInsets.bottom).footer + 28 :
        host.bounds.size.height - 69;
    a.comments = [NSHashTable weakObjectsHashTable];
    a.position = -1;
    NSMutableArray<UIView *> *pending = [NSMutableArray arrayWithObject:host];
    CGFloat width = host.bounds.size.width, height = host.bounds.size.height;
    BOOL comment = NO, namedWave = NO;
    CGFloat firstY = CGFLOAT_MAX, lastY = 0, bestImage = 0;
    NSUInteger visited = 0;
    while (pending.count && visited++ < 850) {
        UIView *v = pending.lastObject;
        [pending removeLastObject];
        if ([v isKindOfClass:SCMPlayerView.class]) continue;
        if (v.hidden || v.alpha < .02) continue;
        CGRect r = [v convertRect:v.bounds toView:host];
        if (!CGRectIntersectsRect(host.bounds,r) && v.clipsToBounds) continue;
        [pending addObjectsFromArray:v.subviews];
        if (!CGRectIntersectsRect(host.bounds,r)) continue;
        CGFloat y = CGRectGetMidY(r)/height, x = CGRectGetMidX(r)/width;
        NSString *name = NSStringFromClass(v.class).lowercaseString;
        if ([name containsString:@"comment"] && !SCMHas(name,@[@"composer",@"field",@"input",@"button",@"counter",@"entry",@"form"]) &&
            r.size.height >= 12 && r.size.height < height*.20 && r.size.width >= 16 &&
            y > .22 && y < .73 && CGRectGetMaxY(r) < height*.76)
            [a.comments addObject:v];
        if (r.size.height > .65*height && r.size.width > .85*width && SCMLooksLikePlayer(name))
            playerClass = YES;
        if ([name containsString:@"waveform"] && r.size.width > width*.44 &&
            r.size.height > 14 && r.size.height < height*.29 && y > .45 && y < .84) {
            if (!a.wave || r.size.height > a.wave.bounds.size.height) a.wave = v;
            namedWave = YES;
        }
        if ([v isKindOfClass:UIImageView.class] && ((UIImageView *)v).image &&
            r.size.width > width*.72 && r.size.height > height*.37 && r.size.height > bestImage) {
            a.art = v;
            bestImage = r.size.height;
        }
        BOOL label = [v isKindOfClass:UILabel.class];
        BOOL control = [v isKindOfClass:UIControl.class];
        // Scope target discovery to the original action row, including the detached model.
        if (y > .78 && r.size.height >= 6 && r.size.height <= 68 && r.size.width >= 4 &&
            r.size.width < width*.31 && (control || label || [v isKindOfClass:UIImageView.class] ||
            [name containsString:@"button"] || v.gestureRecognizers.count ||
            (v.isAccessibilityElement && (v.accessibilityTraits & UIAccessibilityTraitButton)))) {
            CGRect screen = window ? [v convertRect:v.bounds toView:window] : r;
            if (fabs(CGRectGetMidY(screen)-rowY) < (window ? 21 : 27) &&
                CGRectIntersectsRect(screen,window ? window.bounds : host.bounds))
                [a.footerViews addObject:v];
        }
        NSString *text = label ? ((UILabel *)v).text : nil;
        if ([v isKindOfClass:UITextField.class]) text = ((UITextField *)v).placeholder;
        if ([v isKindOfClass:UIButton.class]) text = ((UIButton *)v).currentTitle;
        NSString *key = text.lowercaseString;
        if (y < .45 && x < .78 && ([name containsString:@"behindthetrack"] ||
            [name containsString:@"behindthistrack"] ||
            SCMHas(key,@[@"behind this",@"behind the tra",@"曲目背后",@"幕后故事",@"創作幕後",@"歌曲背后"]))) {
            if (r.size.height < 65 && (!a.behind || control)) a.behind = v;
        }
        if (y > .64 && y < .92 && ([name containsString:@"comment"] ||
            SCMHas(key,@[@"comment",@"评论",@"評論",@"留言"]))) comment = YES;
        if (y > .45 && y < .85 && label && SCMTimeText(text)) {
            a.clock = v;
            NSArray *times = [text componentsSeparatedByCharactersInSet:
                [NSCharacterSet characterSetWithCharactersInString:@" |/｜\t"]];
            for (NSString *time in times) {
                double value = SCMParseTime(time);
                if (value < 0) continue;
                if (times.count == 1 ? (x <= .5) : (a.position < 0)) a.position = value;
                else a.length = value;
            }
            if (!a.wave) {
                for (UIView *p = v.superview; p && p != host; p = p.superview) {
                    CGRect f = [p convertRect:p.bounds toView:host];
                    if (f.size.height > height*.22) break;
                    if (f.size.width >= width*.63 && f.size.height > 44 &&
                        CGRectGetMinY(f) > height*.48 && CGRectGetMaxY(f) < height*.79 &&
                        ![p isKindOfClass:UIControl.class]) { a.wave = p; break; }
                }
            }
        }
        if (label && text.length && y < .35 && x < .8 && r.origin.x < width*.28 &&
            ((UILabel *)v).font.pointSize >= 14 && v != a.behind && !SCMTimeText(text)) {
            if (r.origin.y < firstY) { firstY = r.origin.y; a.title = text; }
            if (r.origin.y > lastY) { lastY = r.origin.y; a.artist = text; a.author = v; }
        }
        if (!control && !v.gestureRecognizers.count) continue;
        if (r.size.height > 105 || r.size.width > 140 || r.size.height < 16) continue;
        NSString *action = [NSString stringWithFormat:@"%@ %@ %@",name,
            v.accessibilityIdentifier.lowercaseString ?: @"",v.accessibilityLabel.lowercaseString ?: @""];
        if (y < .22 && (x > .75 || x < .25) &&
            (SCMHas(action,@[@"collapse",@"dismiss",@"minimize",@"close",@"chevrondown",@"收起",@"关闭"]) ||
             (control && x > .85 && y < .16))) a.collapse = v;
        if (y < .27 || y > .86) continue;
        if (SCMHas(action,@[@"shuffle",@"随机播放"])) a.shuffle = v;
        else if (SCMHas(action,@[@"repeat",@"循环播放"])) a.repeatButton = v;
        else if (SCMHas(action,@[@"previous",@"skipback",@"上一首",@"上一曲",@"rewind"])) a.previous = v;
        else if (SCMHas(action,@[@"nexttrack",@"next track",@"skipforward",@"下一首",@"下一曲",@" next"])) a.next = v;
        else if (SCMHas(action,@[@"playpause",@"pause",@" play",@"播放",@"暂停"]) && fabs(x-.5) < .21) a.toggle = v;
        else if (control && fabs(y-.5)<.055 && r.size.width >= 32 && r.size.width <= 82) {
            if (fabs(x-.5)<.08) a.toggle = v;
            else if (x<.17) a.previous = v;
            else if (x>.83) a.next = v;
        }
    }
    SCMReadActions(a,host);
    for (UIView *commentView in a.comments) {
        if ([commentView isKindOfClass:UILabel.class]) {
            NSString *commentText = ((UILabel *)commentView).text;
            if (commentText.length > a.timedComment.length) a.timedComment = commentText;
        }
        for (UIView *v in commentView.subviews) if ([v isKindOfClass:UILabel.class]) {
            NSString *t = ((UILabel *)v).text;
            if (t.length > a.timedComment.length) a.timedComment = t;
        }
    }
    if ([a.title isEqual:a.artist]) a.artist = nil;
    a.player = (a.behind && (a.clock || a.wave || comment || playerClass || a.collapse))
        || (playerClass && (a.clock || namedWave || comment || (a.collapse && a.author)))
        || (comment && (a.clock || namedWave) && (a.collapse || a.author))
        || (namedWave && a.clock && a.author && a.collapse);
    return a;
}

@interface SCMCoordinator : NSObject
@property(nonatomic,weak) UIWindow *window;
@property(nonatomic,weak) UIViewController *host;
@property(nonatomic,strong) SCMPlayerView *playerView;
@property(nonatomic,strong) NSTimer *timer;
@property(nonatomic) NSInteger retries, ticks;
@property(nonatomic) BOOL keyboard;
@end

// The app can temporarily hide the entire native transport during playback.
// Look only for buttons with an explicit transport action in that central strip.
static void SCMRecoverControls(UIView *root, SCMAnchors *a) {
    if (!root || (a.previous && a.toggle && a.next)) return;
    NSMutableArray *nodes = [NSMutableArray arrayWithObject:root];
    NSUInteger remaining = 650;
    while (nodes.count && remaining--) {
        UIView *v = nodes.lastObject;
        [nodes removeLastObject];
        if ([v isKindOfClass:SCMPlayerView.class]) continue;
        [nodes addObjectsFromArray:v.subviews];
        if (![v isKindOfClass:UIControl.class]) continue;
        UIControl *control = (UIControl *)v;
        if (!control.enabled || !(control.allControlEvents & (UIControlEventTouchUpInside | UIControlEventPrimaryActionTriggered))) continue;
        CGRect rect = [control convertRect:control.bounds toView:root];
        CGFloat x = CGRectGetMidX(rect)/MAX(1,root.bounds.size.width);
        CGFloat y = CGRectGetMidY(rect)/MAX(1,root.bounds.size.height);
        if (x < 0 || x > 1 || y < .34 || y > .64 || rect.size.width > 110 || rect.size.height > 110) continue;
        NSMutableString *key = [NSMutableString stringWithFormat:@"%@ %@ %@",NSStringFromClass(v.class),
                                v.accessibilityIdentifier ?: @"",v.accessibilityLabel ?: @""];
        for (id receiver in control.allTargets) {
            if (receiver == NSNull.null) continue;
            for (NSString *selector in [control actionsForTarget:receiver forControlEvent:UIControlEventTouchUpInside])
                [key appendFormat:@" %@",selector];
        }
        NSString *s = key.lowercaseString;
        if (!a.previous && x < .33 && SCMHas(s,@[@"previous",@"skipback",@"上一首",@"上一曲"])) a.previous = v;
        if (!a.next && x > .67 && SCMHas(s,@[@"next",@"skipforward",@"下一首",@"下一曲"])) a.next = v;
        if (!a.toggle && fabs(x-.5) < .15 && SCMHas(s,@[@"playpause",@"toggleplay",@"pause",@"playbutton",@" play",@"播放",@"暂停"])) a.toggle = v;
    }
}

SCMAnchors *SCMExistingTargets(UIView *root) {
    if (!root || root.bounds.size.width < 1 || root.bounds.size.height < 1) return nil;
    SCMAnchors *a = SCMFind(root,YES);
    SCMRecoverControls(root,a);
    return a;
}

@implementation SCMCoordinator
- (instancetype)init {
    if ((self = [super init])) {
        NSNotificationCenter *n = NSNotificationCenter.defaultCenter;
        [n addObserver:self selector:@selector(keyboardChanged:) name:UIKeyboardWillShowNotification object:nil];
        [n addObserver:self selector:@selector(keyboardChanged:) name:UIKeyboardDidHideNotification object:nil];
        [n addObserver:self selector:@selector(stop:) name:UIApplicationDidEnterBackgroundNotification object:nil];
        [n addObserver:self selector:@selector(start:) name:UIApplicationDidBecomeActiveNotification object:nil];
    }
    return self;
}
- (void)keyboardChanged:(NSNotification *)n {
    self.keyboard = [n.name isEqual:UIKeyboardWillShowNotification];
    self.playerView.hidden = self.keyboard;
    if (!self.keyboard) [self start:nil];
}
- (void)stop:(NSNotification *)n {
    [self.timer invalidate];
    self.timer = nil;
}
- (void)start:(NSNotification *)n {
    self.retries = 5;
    self.ticks = 0;
    if (!self.timer) {
        self.timer = [NSTimer scheduledTimerWithTimeInterval:.45 target:self
            selector:@selector(tick:) userInfo:nil repeats:YES];
        self.timer.tolerance = .08;
    }
    [self tick:nil];
}
- (void)unmount {
    [self.playerView removeFromSuperview];
    self.playerView = nil;
}
- (void)tick:(NSTimer *)timer {
    UIWindow *window = self.window;
    if (!window || window.hidden || !window.isKeyWindow || UIApplication.sharedApplication.applicationState != UIApplicationStateActive) {
        [self stop:nil]; return;
    }
    if (SCMDirectActive()) { [self stop:nil]; return; }
    UIViewController *vc = window.rootViewController;
    for (int j=0; j<18; j++) {
        UIViewController *child = vc.presentedViewController;
        if (!child && [vc isKindOfClass:UINavigationController.class]) child = ((UINavigationController *)vc).topViewController;
        if (!child && [vc isKindOfClass:UITabBarController.class]) child = ((UITabBarController *)vc).selectedViewController;
        if (!child) {
            for (UIViewController *c in vc.childViewControllers.reverseObjectEnumerator) {
                UIView *view = c.viewIfLoaded;
                if (view.window == window && !view.hidden && view.alpha > .1 &&
                    view.bounds.size.height > window.bounds.size.height*.82 &&
                    (SCMLooksLikePlayer(NSStringFromClass(c.class).lowercaseString) ||
                     [c isKindOfClass:UINavigationController.class] ||
                     SCMSettingsTitle(c.title) || [NSStringFromClass(c.class).lowercaseString containsString:@"settings"])) { child = c; break; }
            }
        }
        if (!child || child == vc) break;
        vc = child;
    }
    if ([vc isKindOfClass:SCMPage.class]) return;
    // A modal is not a replacement for the player. Leave the view and its
    // custom theme attached until SoundCloud dismisses the presentation.
    BOOL presented = vc.presentingViewController || vc.navigationController.presentingViewController;
    if (SCMSheet(vc) || (self.playerView && self.host.viewIfLoaded.window == window && vc != self.host &&
        presented && (self.host.presentedViewController || self.host.navigationController.presentedViewController ||
                      self.host.tabBarController.presentedViewController))) {
        if (self.playerView.window == window) {
            [SCMPlayback.current refresh];
            [self.playerView updateWithPlayback:SCMPlayback.current custom:NO];
        }
        return;
    }
    if (vc != self.host) {
        [self unmount];
        self.host = vc;

        self.retries = 5;
    }
    UIView *host = vc.viewIfLoaded;
    if (self.keyboard || vc.isBeingDismissed) return;
    if (!host.window) {
        [self unmount];
        if (--self.retries <= 0) [self stop:nil];
        return;
    }
    if (host.bounds.size.height < window.bounds.size.height*.76 || host.bounds.size.width < window.bounds.size.width*.85) {
        [self unmount];
        [self stop:nil]; return;
    }
    if (!self.playerView || self.ticks++ % 3 == 0) {
        SCMAnchors *a = SCMFind(host,SCMLooksLikePlayer(NSStringFromClass(vc.class).lowercaseString));
        if (!a.player) {
            [self unmount];
            if (--self.retries <= 0) [self stop:nil];
            return;
        }

        self.retries = 5;
        if (!self.playerView) {
            self.playerView = [[SCMPlayerView alloc] initWithFrame:host.bounds];
            self.playerView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            [host addSubview:self.playerView];
        }
        self.playerView.anchors = a;
        if (SCMCustom()) {
            SCMPlayback.current.pageStatus = [NSString stringWithFormat:@"入口未命中 · %@\n视图 %@",NSStringFromClass(vc.class),NSStringFromClass(host.class)];
        } else SCMPlayback.current.pageStatus = @"原生模式";
    }
    [SCMPlayback.current refresh];
    [self.playerView updateWithPlayback:SCMPlayback.current custom:NO];
}
@end

void SCMControllerAppeared(UIViewController *controller) {
    if ([controller isKindOfClass:SCMPage.class]) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *window = controller.viewIfLoaded.window;
        if (!window.isKeyWindow || window.windowLevel != UIWindowLevelNormal) return;
        SCMInstallMiniRoute(window);
        if (SCMDirectActive()) return;
        static SCMCoordinator *owner;
        if (!owner) owner = [SCMCoordinator new];
        if (owner.playerView.window && owner.playerView.window != window && SCMSheet(controller)) return;
        owner.window = window;
        [owner start:nil];
    });
}
