#import "SCPlayer.h"
#import "SCMetrics.h"
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>

@protocol SCMArtworkItem <NSObject>
- (id)urn;
- (id)artworkUrn;
@end
@protocol SCMArtworkLoader <NSObject>
- (void)setArtworkDelegate:(id)delegate;
- (void)setupWithUrn:(id)urn;
@end
static BOOL SCMArtMethod(Class cls,SEL selector,const char *types) {
    Method m = cls ? class_getInstanceMethod(cls,selector) : NULL;
    return m && !strcmp(method_getTypeEncoding(m),types);
}
static id SCMArtKey(id<SCMArtworkItem> item) {
    return [item respondsToSelector:@selector(urn)] ? item.urn : nil;
}

// A tile never changes its identity. A late callback cannot paint another song.
@interface SCMCoverTile : UIImageView
@property(nonatomic,strong) id<SCMArtworkItem> item;
@property(nonatomic,strong) UIView<SCMArtworkLoader> *loader;
@end
@implementation SCMCoverTile
- (instancetype)initWithItem:(id<SCMArtworkItem>)item bounds:(CGRect)bounds image:(UIImage *)image {
    if (!(self = [super initWithFrame:bounds])) return nil;
    self.item = item;
    self.contentMode = UIViewContentModeScaleAspectFill;
    self.clipsToBounds = YES;
    self.backgroundColor = [UIColor colorWithRed:.10 green:.105 blue:.13 alpha:1];
    self.image = image;
    // Use only SoundCloud's standalone artwork component for image resolution.
    // Its own blur and animation layers never enter the custom view hierarchy.
    Class cls = NSClassFromString(@"PlayerArtworkView");
    if (!image && SCMArtMethod([item class],@selector(artworkUrn),"@16@0:8") &&
        [cls isSubclassOfClass:UIView.class] &&
        SCMArtMethod(cls,@selector(setupWithUrn:),"v24@0:8@16") &&
        SCMArtMethod(cls,@selector(setArtworkDelegate:),"v24@0:8@16")) {
        id urn = item.artworkUrn;
        if (urn) {
            self.loader = [[cls alloc] initWithFrame:bounds];
            [self.loader setNeedsLayout];
            [self.loader layoutIfNeeded];
            [self.loader setArtworkDelegate:self];
            [self.loader setupWithUrn:urn];
        }
    }
    return self;
}
- (void)didDownloadArtworkImage:(UIImage *)image {
    if (![image isKindOfClass:UIImage.class]) return;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        SCMCoverTile *tile = weakSelf;
        if (!tile) return;
        [tile.loader setArtworkDelegate:nil];
        tile.loader = nil;
        if (!tile.image) {
            tile.image = image;
            if (tile.window && !UIAccessibilityIsReduceMotionEnabled()) {
                CATransition *fade = [CATransition animation];
                fade.type = kCATransitionFade;
                fade.duration = .14;
                [tile.layer addAnimation:fade forKey:@"artwork"];
            }
        }
    });
}
@end

@implementation SCMCoverPager {
    UIView *_strip, *_dim;
    SCMCoverTile *_left, *_center, *_right;
    BOOL _tracking, _settling, _hasState;
    NSUInteger _generation;
    id _leaving;
    double _waitUntil;
}
- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.userInteractionEnabled = NO;
    self.clipsToBounds = YES;
    _strip = [UIView new];
    [self addSubview:_strip];
    _dim = [UIView new];
    _dim.backgroundColor = UIColor.blackColor;
    _dim.alpha = 0;
    [self addSubview:_dim];
    return self;
}
- (BOOL)busy { return _tracking || _settling || (_leaving && CACurrentMediaTime() < _waitUntil); }
- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect page = self.bounds;
    // Keep the drag transform separate from geometry updates on playback ticks.
    _strip.bounds = page;
    _strip.center = CGPointMake(CGRectGetMidX(page),CGRectGetMidY(page));
    _left.frame = CGRectOffset(page,-page.size.width,0);
    _center.frame = page;
    _right.frame = CGRectOffset(page,page.size.width,0);
    _dim.frame = page;
}
- (void)reset {
    ++_generation;
    [_strip.layer removeAllAnimations];
    _strip.transform = CGAffineTransformIdentity;
    [_dim.layer removeAllAnimations];
    _tracking = _settling = _hasState = NO;
    _leaving = nil;
    [_left removeFromSuperview]; [_center removeFromSuperview]; [_right removeFromSuperview];
    _left = _center = _right = nil;
}
- (SCMCoverTile *)tile:(SCMCoverTile *)old forItem:(id)item {
    id key = SCMArtKey(item);
    if (key && [key isEqual:SCMArtKey(old.item)]) return old;
    [old removeFromSuperview];
    if (!key) return nil;
    SCMCoverTile *tile = [[SCMCoverTile alloc] initWithItem:item bounds:self.bounds image:nil];
    [_strip addSubview:tile];
    return tile;
}
- (void)prepareNeighbors {
    if (!_center.item || !_neighbor) return;
    _left = [self tile:_left forItem:_neighbor(-1,_center.item)];
    _right = [self tile:_right forItem:_neighbor(1,_center.item)];
    [self setNeedsLayout];
    [self layoutIfNeeded];
}
- (void)syncItem:(id)item image:(UIImage *)image paused:(BOOL)paused {
    CGFloat alpha = paused ? .18 : 0;
    if (!_hasState || UIAccessibilityIsReduceMotionEnabled()) _dim.alpha = alpha;
    else if (fabs(_dim.alpha-alpha)>.001) {
        [UIView animateWithDuration:.22 delay:0 options:UIViewAnimationOptionBeginFromCurrentState |
            UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionCurveEaseInOut
            animations:^{ self->_dim.alpha = alpha; } completion:nil];
    }
    _hasState = YES;
    if (_tracking || _settling || CGRectIsEmpty(self.bounds)) return;
    id key = SCMArtKey(item);
    if (_leaving && (!key || [_leaving isEqual:key]) && CACurrentMediaTime() < _waitUntil) return;
    _leaving = nil;
    if (!_center || !(key == SCMArtKey(_center.item) || [key isEqual:SCMArtKey(_center.item)])) {
        SCMCoverTile *tile = [key isEqual:SCMArtKey(_right.item)] ? _right :
                             [key isEqual:SCMArtKey(_left.item)] ? _left : nil;
        [_center removeFromSuperview]; [_left removeFromSuperview]; [_right removeFromSuperview];
        _left = _right = nil;
        _center = tile ?: [[SCMCoverTile alloc] initWithItem:item bounds:self.bounds image:image];
        [_strip addSubview:_center];
        [self prepareNeighbors];
        [self setNeedsLayout];
    }
    if (image && _center.image != image) _center.image = image;
}
- (void)beginDrag {
    if (self.busy) return;
    [self prepareNeighbors];
    _tracking = YES;
}
- (void)dragTo:(CGFloat)dx {
    if (!_tracking || UIAccessibilityIsReduceMotionEnabled()) return;
    CGFloat x = SCMCoverOffset(dx,self.bounds.size.width,_left != nil,_right != nil);
    _strip.transform = CGAffineTransformMakeTranslation(x,0);
}
- (id)targetForDirection:(NSInteger)direction {
    return direction > 0 ? _right.item : direction < 0 ? _left.item : nil;
}
- (void)settle:(NSInteger)direction velocity:(CGFloat)velocity completion:(void (^)(void))completion {
    if (!_tracking) return;
    _tracking = NO;
    _settling = YES;
    NSUInteger generation = ++_generation;
    CGFloat width = self.bounds.size.width;
    CGFloat target = -direction * width;
    double duration = SCMCoverDuration(_strip.transform.tx,target,velocity,width);
    void (^finish)(BOOL) = ^(BOOL finished) {
        if (generation != self->_generation) return;
        self->_settling = NO;
        if (direction) {
            self->_leaving = SCMArtKey(self->_center.item);
            self->_waitUntil = CACurrentMediaTime()+.7;
            if (direction > 0) {
                [self->_left removeFromSuperview];
                self->_left = self->_center; self->_center = self->_right; self->_right = nil;
            } else {
                [self->_right removeFromSuperview];
                self->_right = self->_center; self->_center = self->_left; self->_left = nil;
            }
        }
        [UIView performWithoutAnimation:^{
            self->_strip.transform = CGAffineTransformIdentity;
            [self setNeedsLayout];
            [self layoutIfNeeded];
        }];
        if (direction) [self prepareNeighbors];
        if (completion) completion();
    };
    if (!duration || UIAccessibilityIsReduceMotionEnabled()) { finish(YES); return; }
    [UIView animateWithDuration:duration delay:0 options:UIViewAnimationOptionCurveEaseOut |
        UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
        animations:^{ self->_strip.transform = CGAffineTransformMakeTranslation(target,0); } completion:finish];
}
@end
