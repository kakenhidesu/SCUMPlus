#import "SCPlayer.h"
#import "SCMetrics.h"
#import <objc/runtime.h>

// Standalone SoundCloud 8.73 WaveformView. Its UIScrollView owns scrolling,
// deceleration, VoiceOver adjustments and the centered playback position.
@protocol SCMItemTimeline <NSObject>
- (id)urn;
- (id)initWithPlayQueueItem:(id)item;
- (BOOL)ourTrackIsCurrent;
- (double)fullDuration;
- (double)playableDuration;
- (double)currentProgress;
- (void)seekToProgress:(double)progress;
- (id)waveformSignal;
@end
@protocol SCMWaveSignal <NSObject>
- (id)subscribeNext:(void (^)(id))next error:(void (^)(NSError *))error;
- (void)dispose;
@end
@protocol SCMWaveDisplay <NSObject>
- (void)setDelegate:(id)owner;
- (void)updateSamplesWithWaveform:(id)wave;
- (void)updateProgress:(double)progress;
- (void)resetScrollViewContentSize;
- (void)showPausedAppearanceAnimated:(BOOL)animated;
- (void)showPlayingAppearanceAnimated:(BOOL)animated;
- (void)stopAnimating;
- (void)startAnimating;
- (BOOL)isScrubbing;
- (void)setIsScrubbing:(BOOL)scrubbing;
- (UIScrollView *)scrollView;
@end
static BOOL SCMHasMethod(Class c, SEL sel, const char *types) {
    Method m = c ? class_getInstanceMethod(c,sel) : NULL;
    return m && strcmp(method_getTypeEncoding(m),types)==0;
}
static BOOL SCMCanBindTimeline(Class service,Class wave) {
    return [wave isSubclassOfClass:UIView.class] &&
        SCMHasMethod(service,@selector(initWithPlayQueueItem:),"@24@0:8@16") &&
        SCMHasMethod(service,@selector(ourTrackIsCurrent),"B16@0:8") &&
        SCMHasMethod(service,@selector(currentProgress),"d16@0:8") &&
        SCMHasMethod(service,@selector(fullDuration),"d16@0:8") &&
        SCMHasMethod(service,@selector(playableDuration),"d16@0:8") &&
        SCMHasMethod(service,@selector(seekToProgress:),"v24@0:8d16") &&
        SCMHasMethod(service,@selector(waveformSignal),"@16@0:8") &&
        SCMHasMethod(wave,@selector(updateProgress:),"v24@0:8d16") &&
        SCMHasMethod(wave,@selector(updateSamplesWithWaveform:),"v24@0:8@16") &&
        SCMHasMethod(wave,@selector(setDelegate:),"v24@0:8@16") &&
        SCMHasMethod(wave,@selector(scrollView),"@16@0:8") &&
        SCMHasMethod(wave,@selector(resetScrollViewContentSize),"v16@0:8") &&
        SCMHasMethod(wave,@selector(isScrubbing),"B16@0:8") &&
        SCMHasMethod(wave,@selector(startAnimating),"v16@0:8") &&
        SCMHasMethod(wave,@selector(stopAnimating),"v16@0:8") &&
        SCMHasMethod(wave,@selector(showPlayingAppearanceAnimated:),"v20@0:8B16") &&
        SCMHasMethod(wave,@selector(showPausedAppearanceAnimated:),"v20@0:8B16");
}

@implementation SCMNativeTimeline {
    UIView<SCMWaveDisplay> *_wave;
    id<SCMItemTimeline> _service;
    id<SCMWaveSignal> _subscription;
    id _urn, _samples;
    NSUInteger _generation;
    double _fraction, _duration, _playable, _settleUntil, _lastBuzz;
    BOOL _dragging, _playing, _expanded, _needsSamples, _updating, _cancelled;
    CGSize _renderSize;
    UIImpactFeedbackGenerator *_haptic;
    NSString *_lastSeek;
}
- (double)duration { return _duration; }
- (double)position { return _duration*_fraction; }
- (BOOL)scrubbing {
    UIScrollView *scroll = _wave.scrollView;
    return _dragging || _wave.isScrubbing || scroll.tracking || scroll.dragging || scroll.decelerating;
}
- (void)detach {
    _generation++;
    _dragging = NO;
    _cancelled = YES;
    [_wave setDelegate:nil];
    [_wave.scrollView.panGestureRecognizer removeTarget:self action:@selector(panState:)];
    [_wave stopAnimating];
    [_wave removeFromSuperview];
    _wave = nil;
    if ([_subscription respondsToSelector:@selector(dispose)]) [_subscription dispose];
    _subscription = nil;
    _service = nil; _urn = nil; _samples = nil; _haptic = nil;
    _duration = _playable = _fraction = _settleUntil = 0;
    _expanded = _needsSamples = _updating = NO;
    _renderSize = CGSizeZero;
    _lastSeek = nil;
}
- (void)dealloc { [self detach]; }
- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (!self.window) [self detach];
}
- (void)subscribe {
    id<SCMWaveSignal> signal = [_service waveformSignal];
    if (![signal respondsToSelector:@selector(subscribeNext:error:)]) return;
    NSUInteger generation = _generation;
    __weak typeof(self) weakSelf = self;
    _subscription = [signal subscribeNext:^(id data) {
        dispatch_async(dispatch_get_main_queue(), ^{
            SCMNativeTimeline *owner = weakSelf;
            if (!owner || owner->_generation != generation || ![data respondsToSelector:@selector(normalizedSamplesOfLength:)]) return;
            owner->_samples = data;
            owner->_needsSamples = YES;
            [owner setNeedsLayout];
        });
    } error:^(NSError *error) {
        // A missing graph must not disable the app's own progress control.
    }];
}
- (BOOL)bindItem:(id)item urn:(id)urn service:(id)shared {
    [self detach];
    Class service = NSClassFromString(@"PlayerItemService");
    Class display = NSClassFromString(@"WaveformView");
    if (!SCMCanBindTimeline(service,display)) return NO;
    _service = shared ?: [(id<SCMItemTimeline>)[service alloc] initWithPlayQueueItem:item];
    _duration = _service.fullDuration;
    _playable = _service.playableDuration;
    if (!_service.ourTrackIsCurrent || !isfinite(_duration) || _duration<=0 ||
        !isfinite(_playable) || _playable<=0) { [self detach]; return NO; }
    _urn = urn;
    _cancelled = NO;
    _wave = [[display alloc] initWithFrame:self.bounds];
    if (!_wave || ![_wave.scrollView isKindOfClass:UIScrollView.class]) { [self detach]; return NO; }
    _wave.translatesAutoresizingMaskIntoConstraints = YES;
    [_wave setDelegate:self];
    [self addSubview:_wave];
    [_wave.scrollView.panGestureRecognizer addTarget:self action:@selector(panState:)];
    [_wave showPausedAppearanceAnimated:NO];
    [self setNeedsLayout];
    [self layoutIfNeeded];
    [self subscribe];
    return YES;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    if (!_wave || self.scrubbing || CGRectIsEmpty(self.bounds)) return;
    BOOL resized = !CGSizeEqualToSize(self.bounds.size,_renderSize);
    if (!resized && !_needsSamples) return;
    _updating = YES;
    _renderSize = self.bounds.size;
    _wave.frame = self.bounds;
    [_wave setNeedsLayout];
    [_wave layoutIfNeeded];
    if (_samples) [_wave updateSamplesWithWaveform:_samples];
    else [_wave resetScrollViewContentSize];
    _needsSamples = NO;
    [_wave updateProgress:_fraction];
    _updating = NO;
}
- (void)appearance:(BOOL)expanded {
    if (_expanded == expanded) return;
    _expanded = expanded;
    if (expanded) [_wave showPlayingAppearanceAnimated:YES];
    else [_wave showPausedAppearanceAnimated:YES];
}
- (BOOL)syncTrack:(id)item service:(id)shared playing:(BOOL)playing {
    id urn = [item respondsToSelector:@selector(urn)] ? [item urn] : nil;
    if (!urn || !self.window || CGRectIsEmpty(self.bounds)) {
        if (_wave) [self detach];
        return NO;
    }
    if ((![_urn isEqual:urn] || (shared && shared != _service)) && ![self bindItem:item urn:urn service:shared]) return NO;
    if (!_service.ourTrackIsCurrent) { [self detach]; return NO; }
    _playing = playing;
    if (!self.scrubbing) {
        if (_needsSamples || !CGSizeEqualToSize(self.bounds.size,_renderSize)) [self setNeedsLayout];
        [self layoutIfNeeded];
        [self appearance:_samples && _playing];
        if (NSProcessInfo.processInfo.systemUptime >= _settleUntil) {
            _fraction = SCMPlayableFraction(_service.currentProgress,_playable,_duration);
            _updating = YES;
            if (!_playing) [_wave stopAnimating];
            [_wave updateProgress:_fraction];
            if (_playing) [_wave startAnimating];
            _updating = NO;
        }
    }
    SCMPlayback.current.graphStatus = [NSString stringWithFormat:@"原生 WaveformView · %@\n定位 %@",
        _samples ? @"波形已载入" : @"进度线",_lastSeek ?: @"等待拖动"];
    return YES;
}

// WaveformViewDelegate selectors, as implemented by TrackPlayerViewController.
- (double)minimumWidthOfWaveformInWaveformView:(UIView *)view { return MAX(1,self.bounds.size.width); }
- (double)fullDurationForWaveformView:(UIView *)view { return _duration; }
- (double)playableDurationForWaveformView:(UIView *)view { return _playable; }
- (void)previewFraction:(double)value {
    _fraction = SCMPlayableFraction(value,_playable,_duration);
    if (_preview) _preview(self.position);
}
- (void)waveformView:(UIView *)view didStartScrollingWithProgress:(double)progress {
    if (view != _wave || _updating || !_service.ourTrackIsCurrent) return;
    _dragging = YES; _cancelled = NO; _settleUntil = 0;
    [_wave stopAnimating];
    [self appearance:_samples != nil];
    _haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [_haptic prepare];
    _lastBuzz = NSProcessInfo.processInfo.systemUptime;
    [self previewFraction:progress];
}
- (void)waveformView:(UIView *)view didScrollWithProgress:(double)progress {
    if (view != _wave || !_dragging || _updating || _cancelled) return;
    double before = self.position;
    [self previewFraction:progress];
    double now = NSProcessInfo.processInfo.systemUptime;
    if (floor(before)!=floor(self.position) && now-_lastBuzz>=.09) {
        [_haptic impactOccurredWithIntensity:.45];
        _lastBuzz = now;
    }
}
- (void)panState:(UIPanGestureRecognizer *)pan {
    if (pan.state != UIGestureRecognizerStateCancelled && pan.state != UIGestureRecognizerStateFailed) return;
    if (!_dragging) return;
    _dragging = NO; _cancelled = YES; _haptic = nil;
    if (SCMHasMethod(_wave.class,@selector(setIsScrubbing:),"v20@0:8B16")) [_wave setIsScrubbing:NO];
    [self previewFraction:_service.currentProgress];
    [self setNeedsLayout];
    _lastSeek = @"已取消";
}
- (void)waveformView:(UIView *)view didFinishScrollingWithProgress:(double)progress {
    if (view != _wave || _updating) return;
    BOOL cancelled = _cancelled || _wave.scrollView.panGestureRecognizer.state == UIGestureRecognizerStateCancelled;
    _dragging = NO; _haptic = nil; _cancelled = NO;
    if (cancelled || !isfinite(progress) || !_service.ourTrackIsCurrent) {
        _lastSeek = @"已取消或曲目已变更";
        return;
    }
    [self previewFraction:progress];
    _settleUntil = NSProcessInfo.processInfo.systemUptime+.5;
    [_service seekToProgress:_fraction];
    _lastSeek = [NSString stringWithFormat:@"已提交 %.1f 秒",self.position];
    [self appearance:_samples && _playing];
    [self setNeedsLayout];
}
@end
