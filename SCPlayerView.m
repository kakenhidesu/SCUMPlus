#import "SCPlayer.h"
#import "SCMetrics.h"
#import <QuartzCore/QuartzCore.h>

static const CGFloat SCMActionIconSize = 19;

static UIColor *SCMOrange(void) {
    return [UIColor colorWithRed:1 green:.37 blue:.085 alpha:1];
}
static NSString *SCMTime(double seconds) {
    if (!isfinite(seconds) || seconds < 0 || seconds > 864000) return @"—:—";
    int n = (int)seconds;
    return n >= 3600 ? [NSString stringWithFormat:@"%d:%02d:%02d",n/3600,n/60%60,n%60]
                     : [NSString stringWithFormat:@"%d:%02d",n/60,n%60];
}
static CGRect SCMRect(UIView *item, UIView *overlay) {
    if (!item.window || item.window != overlay.window) return CGRectZero;
    return [item convertRect:item.bounds toView:overlay];
}
static UILabel *SCMLabel(UIView *parent, CGFloat size, CGFloat weight) {
    UILabel *l = [UILabel new];
    l.font = [UIFont systemFontOfSize:size weight:weight];
    l.textColor = UIColor.whiteColor;
    l.userInteractionEnabled = NO;
    [parent addSubview:l];
    return l;
}
static void SCMIcon(UIButton *b, NSString *symbol, CGFloat size) {
    if ([b.accessibilityIdentifier isEqual:symbol]) return;
    b.accessibilityIdentifier = symbol;
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:size weight:UIImageSymbolWeightSemibold];
    [b setImage:[UIImage systemImageNamed:symbol withConfiguration:config] forState:UIControlStateNormal];
}

@interface SCMPlayerView () <UIGestureRecognizerDelegate>
@end
@implementation SCMPlayerView {
    UILabel *_quality;
    UIView *_custom;
    UILabel *_timedComment;
    NSArray<UIButton *> *_actions;
    SCMWaveform *_waveform;
    SCMNativeTimeline *_nativeTimeline;
    UIButton *_titleLink, *_artistLink, *_behind;
    UIPanGestureRecognizer *_pagePan;
    id _swipeItem;
    UIView *_pullArea;
    NSUInteger _pendingAction;
    SCMCoverPager *_covers;
    CAGradientLayer *_shade;
    UILabel *_title, *_artist, *_source, *_elapsed, *_duration;
    UIButton *_down, *_settings, *_previous, *_toggle, *_next, *_shuffle, *_repeat;
    SCMPlayback *_state;
    BOOL _usingCustom;
}

- (UIButton *)button:(NSString *)name symbol:(NSString *)symbol size:(CGFloat)size {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.tintColor = UIColor.whiteColor;
    b.accessibilityLabel = name;
    [b addTarget:self action:@selector(pressed:) forControlEvents:UIControlEventTouchUpInside];
    if (symbol) SCMIcon(b,symbol,size);
    [_custom addSubview:b];
    return b;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.backgroundColor = UIColor.clearColor;
    _custom = [UIView new];
    _custom.backgroundColor = [UIColor colorWithRed:.03 green:.035 blue:.05 alpha:1];
    _custom.clipsToBounds = YES;
    [self addSubview:_custom];
    _covers = [SCMCoverPager new];
    [_custom addSubview:_covers];
    _shade = [CAGradientLayer layer];
    CAGradientLayer *shade = _shade;
    shade.colors = @[(id)[UIColor colorWithRed:3/255. green:6/255. blue:12/255. alpha:.5].CGColor,
                         (id)UIColor.clearColor.CGColor,(id)UIColor.clearColor.CGColor,
                         (id)[UIColor colorWithRed:5/255. green:7/255. blue:17/255. alpha:.2].CGColor,
                         (id)[UIColor colorWithRed:8/255. green:10/255. blue:17/255. alpha:.67].CGColor,
                         (id)[UIColor colorWithRed:8/255. green:9/255. blue:12/255. alpha:.78].CGColor];
    shade.locations = @[@0,@.31,@.48,@.59,@.81,@1];
    [_custom.layer addSublayer:_shade];
    _pullArea = [UIView new];
    UISwipeGestureRecognizer *down = [[UISwipeGestureRecognizer alloc] initWithTarget:self action:@selector(pullDown:)];
    down.direction = UISwipeGestureRecognizerDirectionDown;
    [_pullArea addGestureRecognizer:down];
    _pagePan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(turn:)];
    _pagePan.maximumNumberOfTouches = 1;
    _pagePan.delegate = self;
    [_pullArea addGestureRecognizer:_pagePan];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(tapCover:)];
    tap.delegate = self;
    [tap requireGestureRecognizerToFail:_pagePan];
    [tap requireGestureRecognizerToFail:down];
    [_pullArea addGestureRecognizer:tap];
    [_custom addSubview:_pullArea];
    _waveform = [[SCMWaveform alloc] initWithFrame:CGRectZero];
    [_custom addSubview:_waveform];
    _nativeTimeline = [SCMNativeTimeline new];
    _nativeTimeline.clipsToBounds = YES;
    _nativeTimeline.hidden = YES;
    [_custom addSubview:_nativeTimeline];
    _timedComment = SCMLabel(_custom,14,UIFontWeightMedium);
    _timedComment.backgroundColor = [UIColor colorWithWhite:0 alpha:.62];
    _timedComment.layer.cornerRadius = 8;
    _timedComment.clipsToBounds = YES;
    _timedComment.numberOfLines = 2;
    _source = SCMLabel(_custom,14,UIFontWeightSemibold);
    _source.textAlignment = NSTextAlignmentCenter;
    _title = SCMLabel(_custom,23,UIFontWeightBold);
    _title.numberOfLines = 2;
    _title.isAccessibilityElement = NO;
    _titleLink = [self button:@"曲目详情" symbol:nil size:0];
    _titleLink.accessibilityTraits = UIAccessibilityTraitLink;
    // Keep the button inside the pan surface. A swipe cancels the button tap.
    [_pullArea addSubview:_titleLink];
    _artist = SCMLabel(_custom,16,UIFontWeightMedium);
    _artist.textColor = [UIColor colorWithWhite:.91 alpha:1];
    _title.backgroundColor = _artist.backgroundColor = [UIColor colorWithWhite:.01 alpha:.93];
    _artistLink = [self button:@"打开歌手主页" symbol:nil size:0];
    _artistLink.accessibilityTraits = UIAccessibilityTraitLink;
    _artist.isAccessibilityElement = NO;
    _behind = [self button:@"Behind this track" symbol:@"waveform" size:11];
    [_behind setTitle:@"  Behind this track" forState:UIControlStateNormal];
    _behind.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
    _behind.tintColor = _artist.textColor;
    [_behind setTitleColor:_artist.textColor forState:UIControlStateNormal];
    _behind.backgroundColor = [UIColor colorWithWhite:.01 alpha:.85];
    _elapsed = SCMLabel(_custom,12,UIFontWeightSemibold);
    __weak UILabel *preview = _elapsed;
    _waveform.preview = ^(double position) { preview.text = SCMTime(position); };
    _nativeTimeline.preview = _waveform.preview;
    _duration = SCMLabel(_custom,12,UIFontWeightMedium);
    _duration.font = _elapsed.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
    _elapsed.textColor = SCMOrange();
    _duration.textAlignment = NSTextAlignmentRight;
    _duration.textColor = [UIColor colorWithWhite:.83 alpha:1];
    _down = [self button:@"收起播放器" symbol:@"chevron.down" size:20];
    _settings = [self button:@"SCUM+ 设置" symbol:@"slider.horizontal.3" size:18];
    _previous = [self button:@"上一首" symbol:@"backward.end.fill" size:22];
    _toggle = [self button:@"播放" symbol:@"play.fill" size:24];
    _toggle.backgroundColor = UIColor.whiteColor;
    _toggle.tintColor = UIColor.blackColor;
    _next = [self button:@"下一首" symbol:@"forward.end.fill" size:22];
    _shuffle = [self button:@"随机播放" symbol:@"shuffle" size:17];
    _repeat = [self button:@"循环播放" symbol:@"repeat" size:17];
    _actions = @[[self button:@"点赞" symbol:@"heart" size:SCMActionIconSize],
                 [self button:@"评论" symbol:@"text.bubble" size:SCMActionIconSize],
                 [self button:@"分享" symbol:@"square.and.arrow.up" size:SCMActionIconSize],
                 [self button:@"播放队列" symbol:@"list.bullet" size:SCMActionIconSize],
                 [self button:@"更多" symbol:@"ellipsis" size:SCMActionIconSize]];
    for (UIButton *b in _actions) {
        b.titleLabel.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightSemibold];
        b.titleLabel.adjustsFontSizeToFitWidth = YES;
        b.titleLabel.minimumScaleFactor = .75;
        [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    }
    _quality = SCMLabel(self,13,UIFontWeightMedium);
    _quality.adjustsFontSizeToFitWidth = YES;
    _quality.minimumScaleFactor = .76;
    _quality.textAlignment = NSTextAlignmentCenter;
    _quality.accessibilityTraits = UIAccessibilityTraitStaticText;
    return self;
}

- (BOOL)dragging { return _usingCustom && (_nativeTimeline.scrubbing || _waveform.scrubbing); }

// Sibling hit regions own a touch for its entire lifetime. In particular,
// the cover pan is not installed on the waveform's parent or on the window.
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gesture shouldReceiveTouch:(UITouch *)touch {
    return ![gesture isKindOfClass:UITapGestureRecognizer.class] || ![touch.view isDescendantOfView:_titleLink];
}
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gesture {
    if (gesture != _pagePan) return [super gestureRecognizerShouldBegin:gesture];
    CGPoint velocity = [_pagePan velocityInView:_pullArea];
    return _usingCustom && !_covers.busy && !self.dragging && self.timelineTrack &&
        fabs(velocity.x) > 1.45*fabs(velocity.y);
}
- (void)turn:(UIPanGestureRecognizer *)pan {
    CGPoint distance = [pan translationInView:_pullArea];
    if (pan.state == UIGestureRecognizerStateBegan) {
        _swipeItem = self.timelineTrack;
        [_covers beginDrag];
    }
    if (!_swipeItem) return;
    if (pan.state == UIGestureRecognizerStateBegan || pan.state == UIGestureRecognizerStateChanged) {
        [_covers dragTo:distance.x];
        return;
    }
    id start = _swipeItem;
    _swipeItem = nil;
    CGFloat velocity = [pan velocityInView:_pullArea].x;
    int direction = 0;
    if (!self.dragging && pan.state == UIGestureRecognizerStateEnded && self.turnPage)
        direction = SCMPageDirection(distance.x,distance.y,velocity,_pullArea.bounds.size.width);
    id target = [_covers targetForDirection:direction];
    if (direction && target && self.turnPage(direction,start,target)) {
        _pendingAction++;
        [[[UISelectionFeedbackGenerator alloc] init] selectionChanged];
    } else direction = 0;
    __weak typeof(self) owner = self;
    [_covers settle:direction velocity:velocity completion:^{
        SCMPlayerView *page = owner;
        if (direction && page.window && page.refreshTargets) page.refreshTargets();
        [page setNeedsLayout];
    }];
}
- (void)tapCover:(UITapGestureRecognizer *)tap {
    if (_usingCustom && !_covers.busy && !self.dragging && tap.state == UIGestureRecognizerStateRecognized)
        [self pressed:_toggle];
}
- (void)pullDown:(UISwipeGestureRecognizer *)gesture {
    if (gesture.state == UIGestureRecognizerStateRecognized && !self.dragging) [self pressed:_down];
}

// The native style has only a passive quality label. The replacement owns
// the entire touch surface, including the five controls in the action row.
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    return _usingCustom && !_custom.hidden ? [super hitTest:point withEvent:event] : nil;
}

- (void)willMoveToSuperview:(UIView *)superview {
    if (!superview) { [_waveform resetInteraction]; [_nativeTimeline detach]; [_covers reset]; _swipeItem = nil; }
    [super willMoveToSuperview:superview];
}

- (void)setHidden:(BOOL)hidden {
    [super setHidden:hidden];
    if (hidden) [_waveform resetInteraction];
    else [self setNeedsLayout];
}

- (void)pressed:(UIButton *)button {
    if (button == _settings) {
        if (self.openSettings) self.openSettings();
        return;
    }
    if (button == _down && self.closePage) { self.closePage(); return; }
    _state.actionStatus = nil;
    if (button == _artistLink || button == _behind || button == _titleLink) {
        if (!self.invoke || !self.invoke(button == _artistLink ? 8 : 9,button)) {
            _state.actionStatus = button == _artistLink ? @"歌手主页不可用" : @"曲目详情不可用";
            UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification,_state.actionStatus);
        }
        return;
    }
    NSUInteger action = ++_pendingAction;
    [self forwardButton:button action:action retries:2];
}

- (void)forwardButton:(UIButton *)button action:(NSUInteger)action retries:(int)retries {
    if (!self.window || _custom.hidden || action != _pendingAction) return;
    if (self.refreshTargets) self.refreshTargets();
    SCMAnchors *a = self.anchors;
    UIView *target = button == _previous ? a.previous : button == _next ? a.next :
        button == _toggle ? a.toggle : button == _down ? a.collapse :
        button == _shuffle ? a.shuffle : a.repeatButton;
    NSUInteger index = [_actions indexOfObjectIdenticalTo:button];
    if (index != NSNotFound)
        target = index < a.actions.count ? (__bridge UIView *)[a.actions pointerAtIndex:index] : nil;
    NSUInteger operation = button == _previous ? 5 : button == _toggle ? 6 : button == _next ? 7 : index;
    if (self.invoke && operation != NSNotFound && self.invoke(operation,button)) return;
    if (target && a.nativeRoot && [target isDescendantOfView:a.nativeRoot]) {
        if ([target isKindOfClass:UIControl.class]) {
            UIControl *control = (UIControl *)target;
            UIControlEvents events = control.enabled ? control.allControlEvents : 0;
            if (events & UIControlEventTouchUpInside) {
                [control sendActionsForControlEvents:UIControlEventTouchUpInside]; return;
            }
            if (events & UIControlEventPrimaryActionTriggered) {
                [control sendActionsForControlEvents:UIControlEventPrimaryActionTriggered]; return;
            }
            if (events & UIControlEventTouchDown) {
                [control sendActionsForControlEvents:UIControlEventTouchDown]; return;
            }
        }
        if ([target accessibilityActivate]) return;
    }
    if (retries > 0) {
        __weak typeof(self) owner = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,160*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
            [owner forwardButton:button action:action retries:retries-1];
        });
        return;
    }
    // Never switch themes because a control target disappeared during a transition.
    _state.actionStatus = [NSString stringWithFormat:@"未匹配操作 · %@",button.accessibilityLabel];
    UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification,@"该操作暂不可用");
    if (button == _down && self.openSettings) self.openSettings();
}

- (void)updateWithPlayback:(SCMPlayback *)state custom:(BOOL)custom {
    _state = state;
    if (_usingCustom != custom) _pendingAction++;
    _usingCustom = custom;
    NSString *quality = state.quality ?: @"编码未知 · 码率未知";
    if (![_quality.text isEqual:quality]) _quality.text = quality;
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height;
    UIEdgeInsets safe = self.safeAreaInsets;
    SCMAnchors *a = self.anchors;
    SCMPlayback *p = _state;
    if (!p || w < 1 || h < 1) return;
    BOOL custom = _usingCustom && (self.standalone || (h >= 510 && h > w));
    _custom.hidden = !custom;
    double duration = p.duration > 0 ? p.duration : a.length;
    double elapsed = (p.duration <= 0 && a.position >= 0) ? a.position : p.elapsed;
    _quality.font = [UIFont monospacedDigitSystemFontOfSize:custom ? 13 : 13.5
                                                               weight:custom ? UIFontWeightSemibold : UIFontWeightMedium];
    if (!custom) {
        if (!_nativeTimeline.hidden) { [_nativeTimeline detach]; _nativeTimeline.hidden = YES; }
        [_waveform resetInteraction];
        if (!_covers.hidden) { [_covers reset]; _covers.hidden = YES; _swipeItem = nil; }
        CGRect behind = SCMRect(a.behind,self), author = SCMRect(a.author,self);
        CGFloat x = MAX(16,safe.left+16), y = safe.top + 128;
        if (behind.size.height > 0) {
            y = CGRectGetMaxY(behind) + MAX(4,(24-behind.size.height)*.5+4);
        } else if (author.size.height > 0) {
            y = CGRectGetMaxY(author)+8;
        }
        CGFloat textWidth = [_quality.text sizeWithAttributes:@{NSFontAttributeName:_quality.font}].width;
        CGFloat width = MIN(w-x-62,ceil(textWidth)+14);
        _quality.frame = CGRectMake(x,MIN(y,h*.43),width,24);
        BOOL artworkVisible = p.playing || (a.wave && !a.toggle);
        _quality.backgroundColor = artworkVisible ? UIColor.blackColor : UIColor.clearColor;
        _quality.textColor = [UIColor colorWithWhite:.79 alpha:1];
        return;
    }

    CGFloat top = MAX(4,safe.top);
    SCMPlayerBand band = SCMFixedBand(h,safe.bottom);
    CGFloat lower = band.bottom, upper = band.top, foot = band.footer;
    _custom.frame = self.bounds;
    // The full-width waveform band, including its margins, is never a page-turn target.
    _pullArea.frame = CGRectMake(0,top+44,w,MAX(0,upper-top-44-10));
    _nativeTimeline.frame = CGRectMake(0,upper,w,lower-upper);
    _waveform.frame = CGRectMake(0,upper,w,lower-upper);
    UIImageView *native = [a.art isKindOfClass:UIImageView.class] ? (UIImageView *)a.art : nil;
    _covers.hidden = NO;
    _covers.frame = _custom.bounds;
    _covers.neighbor = self.neighbor;
    // Now Playing can lag one item behind the queue during a page transition.
    BOOL same = !self.timelineTrack || (a.title.length && [p.title isEqual:a.title] &&
        (!p.artist.length || !a.artist.length || [p.artist isEqual:a.artist]));
    UIImage *image = same ? p.artwork : nil;
    if (!image && !self.timelineTrack) image = native.image;
    NSInteger transport = self.transportState ? self.transportState.integerValue :
        (self.timelineTrack ? SCMTransportUnknown : (p.playing ? SCMTransportPlaying : SCMTransportPaused));
    BOOL playing = transport == SCMTransportPlaying;
    SCMTransportCommand command = SCMCommandForState(transport);
    BOOL canPause = command == SCMPauseCommand;
    [_covers syncItem:self.timelineTrack image:image paused:!canPause];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _shade.frame = CGRectMake(0,0,w,h);
    [CATransaction commit];
    _timedComment.text = a.timedComment.length ? [NSString stringWithFormat:@"  %@  ",a.timedComment] : nil;
    _timedComment.hidden = !_timedComment.text.length;
    CGSize box = [_timedComment sizeThatFits:CGSizeMake(w-36,48)];
    _timedComment.frame = CGRectMake(18,upper-box.height-22,MIN(w-36,ceil(box.width)+4),ceil(box.height)+8);
    SCMIcon(_actions[0],a.liked ? @"heart.fill" : @"heart",SCMActionIconSize);
    _actions[0].tintColor = a.liked ? SCMOrange() : UIColor.whiteColor;
    _actions[0].accessibilityLabel = a.liked ? @"取消点赞" : @"点赞";
    CGFloat edges[] = { .025, .26, .46, .63, .81, .975 };
    for (NSUInteger i = 0; i < _actions.count; i++) {
        UIButton *b = _actions[i];
        UIView *target = i < a.actions.count ? (__bridge UIView *)[a.actions pointerAtIndex:i] : nil;
        UIButton *source = [target isKindOfClass:UIButton.class] ? (UIButton *)target : nil;
        if (b.menu != source.menu) b.menu = source.menu;
        b.showsMenuAsPrimaryAction = source.menu && source.showsMenuAsPrimaryAction;
        b.frame = CGRectMake(round(w*edges[i]),foot+1,round(w*edges[i+1])-round(w*edges[i]),54);
        UIView *component = i == 2 ? self.shareComponent : i == 4 ? self.moreComponent : nil;
        // The two SCUI hosts still handle taps, accessibility and menu anchoring.
        // Mask only their artwork so every visible icon uses our same SF Symbols style.
        BOOL hosted = component && !component.hidden;
        b.userInteractionEnabled = !hosted;
        b.isAccessibilityElement = !hosted;
        if (hosted) {
            component.frame = b.frame;
            if (!component.layer.mask) {
                CALayer *clearMask = [CALayer layer];
                clearMask.backgroundColor = UIColor.clearColor.CGColor;
                component.layer.mask = clearMask;
            }
            component.layer.mask.frame = component.bounds;
        }
        if (i < 2) {
            NSString *count = i ? a.replies : a.likes;
            [b setTitle:count.length ? [@"  " stringByAppendingString:count] : nil forState:UIControlStateNormal];
            b.accessibilityValue = count;
        }
    }
    _down.frame = CGRectMake(5,top,44,44);
    _settings.frame = CGRectMake(w-49,top,44,44);
    _source.frame = CGRectMake(54,top,w-108,44);
    switch (transport) {
        case SCMTransportLoading: _source.text = @"加载中"; break;
        case SCMTransportPlaying: _source.text = @"正在播放"; break;
        case SCMTransportPaused: _source.text = @"已暂停"; break;
        case SCMTransportEnded: _source.text = @"已结束"; break;
        case SCMTransportError: _source.text = @"播放失败，轻点重试"; break;
        case SCMTransportUnavailable: _source.text = @"暂不可用"; break;
        default: _source.text = @"正在同步"; break;
    }
    NSString *title = (self.timelineTrack && a.title.length) || !p.title.length ? a.title : p.title;
    NSString *artist = (self.timelineTrack && a.artist.length) || !p.artist.length ? a.artist : p.artist;
    BOOL nativeWave = [_nativeTimeline syncTrack:self.timelineTrack service:self.itemService playing:playing];
    _nativeTimeline.hidden = !nativeWave;
    if (nativeWave) {
        if (!_waveform.hidden) [_waveform resetInteraction];
        _waveform.hidden = YES;
        elapsed = _nativeTimeline.position;
        duration = _nativeTimeline.duration;
    } else {
        _waveform.hidden = NO;
        [_waveform sync:p title:title artist:artist];
        if (p.duration > 0) elapsed = _waveform.fraction * p.duration;
    }
    _title.text = title.length ? [NSString stringWithFormat:@" %@ ",title] : nil;
    _artist.text = artist.length ? [NSString stringWithFormat:@" %@ ",artist] : nil;
    CGFloat maxWidth = w-36;
    CGSize titleSize = [_title sizeThatFits:CGSizeMake(maxWidth,65)];
    _title.frame = CGRectMake(18,top+64,MIN(maxWidth,ceil(titleSize.width)+3),ceil(titleSize.height)+5);
    _titleLink.hidden = !title.length || !self.timelineTrack;
    _title.isAccessibilityElement = _titleLink.hidden;
    _titleLink.accessibilityLabel = [NSString stringWithFormat:@"%@，曲目详情",title ?: @""];
    _titleLink.frame = [_custom convertRect:_title.frame toView:_pullArea];
    CGSize artistSize = [_artist sizeThatFits:CGSizeMake(maxWidth,24)];
    _artist.frame = CGRectMake(18,CGRectGetMaxY(_title.frame)+3,MIN(maxWidth,ceil(artistSize.width)+3),ceil(artistSize.height)+5);
    _artistLink.hidden = !artist.length;
    _artistLink.frame = CGRectMake(18,_artist.frame.origin.y,MAX(72,_artist.frame.size.width),MAX(32,_artist.frame.size.height));
    _artistLink.accessibilityLabel = [NSString stringWithFormat:@"打开 %@ 的主页",artist ?: @""];
    _behind.hidden = !self.timelineTrack;
    CGFloat y = artist.length ? CGRectGetMaxY(_artistLink.frame)+2 : CGRectGetMaxY(_title.frame)+6;
    _behind.frame = CGRectMake(18,y,MIN(w-36,ceil([_behind sizeThatFits:CGSizeMake(w-36,34)].width)+16),34);
    _elapsed.text = (nativeWave || p.duration > 0 || a.position >= 0 || elapsed > 0) ? SCMTime(elapsed) : @"—:—";
    _duration.text = duration > 0 ? SCMTime(duration) : @"—:—";
    CGFloat gutter = (duration >= 3600 || elapsed >= 3600) ? 76 : 58;
    _elapsed.frame = CGRectMake(16,lower,gutter-16,42);
    _duration.frame = CGRectMake(w-gutter,lower,gutter-16,42);
    _quality.frame = CGRectMake(gutter,lower,w-2*gutter,42);
    _quality.backgroundColor = UIColor.clearColor;
    _quality.textColor = UIColor.whiteColor;
    CGFloat cy = (lower+42+foot)/2, diameter = MIN(58,foot-lower-48);
    _toggle.frame = CGRectMake((w-diameter)/2,cy-diameter/2,diameter,diameter);
    _toggle.layer.cornerRadius = diameter/2;
    _toggle.enabled = command != SCMNoCommand;
    SCMIcon(_toggle,canPause ? @"pause.fill" : @"play.fill",24);
    _toggle.accessibilityLabel = canPause ? @"暂停" : @"播放";
    _previous.frame = CGRectMake(w*.28-23,cy-23,46,46);
    _next.frame = CGRectMake(w*.72-23,cy-23,46,46);
    _shuffle.frame = CGRectMake(w*.103-22,cy-22,44,44);
    _repeat.frame = CGRectMake(w*.897-22,cy-22,44,44);
    _shuffle.hidden = !a.shuffle;
    _repeat.hidden = !a.repeatButton;
    _shuffle.tintColor = [a.shuffle isKindOfClass:UIControl.class] && ((UIControl *)a.shuffle).selected ? SCMOrange() : UIColor.whiteColor;
    _repeat.tintColor = [a.repeatButton isKindOfClass:UIControl.class] && ((UIControl *)a.repeatButton).selected ? SCMOrange() : UIColor.whiteColor;
}
@end
