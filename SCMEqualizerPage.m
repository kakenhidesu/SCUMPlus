#import "SCMSettings.h"
#import "SCMetrics.h"
#import "SCMEqualizerCore.h"

static NSString *SCMDecibels(double value) {
    return fabs(value) < .05 ? @"0" : [NSString stringWithFormat:@"%+g",value];
}

// A vertical gain control in half-decibel steps. Drags are relative, so touching
// a narrow column never makes its gain jump. Double-tap returns to zero.
@interface SCMFader : UIControl
@property(nonatomic) double value;
- (instancetype)initWithFrequency:(double)frequency;
@end
@implementation SCMFader {
    UILabel *_gain, *_name;
    UIView *_rail, *_fill, *_knob;
    CGFloat _grabY;
    double _grabValue;
}
- (instancetype)initWithFrequency:(double)frequency {
    if (!(self = [super initWithFrame:CGRectZero])) return nil;
    _gain = SCMSettingsLabel(@"0",11,UIFontWeightMedium);
    _name = SCMSettingsLabel(frequency < 1000 ? [NSString stringWithFormat:@"%g",frequency] :
        [NSString stringWithFormat:@"%gk",frequency/1000],11,UIFontWeightRegular);
    _name.textColor = UIColor.secondaryLabelColor;
    _gain.textAlignment = _name.textAlignment = NSTextAlignmentCenter;
    _rail = [UIView new];
    _rail.backgroundColor = SCMSurface(72,214);
    _fill = [UIView new];
    _fill.backgroundColor = SCMAccent();
    _knob = [UIView new];
    _knob.backgroundColor = UIColor.whiteColor;
    _knob.layer.cornerRadius = 9;
    _knob.layer.shadowOpacity = .3;
    _knob.layer.shadowRadius = 2;
    _knob.layer.shadowOffset = CGSizeMake(0,1);
    _rail.layer.cornerRadius = _fill.layer.cornerRadius = 1.5;
    for (UIView *view in @[_rail,_fill,_knob,_gain,_name]) {
        view.userInteractionEnabled = NO;
        [self addSubview:view];
    }
    self.isAccessibilityElement = YES;
    self.accessibilityTraits = UIAccessibilityTraitAdjustable;
    self.accessibilityLabel = [NSString stringWithFormat:@"%g 赫兹",frequency];
    return self;
}
- (CGRect)travel { return CGRectInset(CGRectMake(0,24,self.bounds.size.width,self.bounds.size.height-48),0,9); }
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat width = self.bounds.size.width, middle = width/2;
    CGRect travel = self.travel;
    CGFloat zero = CGRectGetMidY(travel), y = zero-_value/SCMEQLimit*travel.size.height/2;
    _gain.frame = CGRectMake(0,0,width,18);
    _name.frame = CGRectMake(0,self.bounds.size.height-18,width,18);
    _rail.frame = CGRectMake(middle-1.5,CGRectGetMinY(travel),3,travel.size.height);
    _fill.frame = CGRectMake(middle-1.5,MIN(zero,y),3,fabs(zero-y));
    _knob.frame = CGRectMake(middle-9,y-9,18,18);
}
- (void)setValue:(double)value {
    _value = round(SCMEQClamp(value)*2)/2+0.; // no negative zero
    _gain.text = SCMDecibels(_value);
    self.accessibilityValue = [NSString stringWithFormat:@"%g 分贝",_value];
    [self setNeedsLayout];
}
- (void)change:(double)value {
    double before = _value;
    self.value = value;
    if (_value != before) [self sendActionsForControlEvents:UIControlEventValueChanged];
}
- (BOOL)beginTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    _grabY = [touch locationInView:self].y;
    _grabValue = _value;
    if (touch.tapCount == 2) { [self change:0]; _grabValue = 0; }
    return YES;
}
- (BOOL)continueTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    CGFloat height = MAX(1,self.travel.size.height);
    [self change:_grabValue+(_grabY-[touch locationInView:self].y)/height*2*SCMEQLimit];
    return YES;
}
- (void)endTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    [self sendActionsForControlEvents:UIControlEventEditingDidEnd];
}
- (void)cancelTrackingWithEvent:(UIEvent *)event {
    [self sendActionsForControlEvents:UIControlEventEditingDidEnd];
}
- (void)accessibilityIncrement { [self change:_value+1]; [self sendActionsForControlEvents:UIControlEventEditingDidEnd]; }
- (void)accessibilityDecrement { [self change:_value-1]; [self sendActionsForControlEvents:UIControlEventEditingDidEnd]; }
@end

static NSString *SCMHertz(double value) {
    return value < 1000 ? [NSString stringWithFormat:@"%g",value] : [NSString stringWithFormat:@"%gk",value/1000];
}

// One value on a slider, with buttons for single steps that repeat while held.
@interface SCMDial : UIStackView
@property(nonatomic) double value;
@property(nonatomic,copy) void (^changed)(double value);
@property(nonatomic,copy) void (^finished)(void);
- (instancetype)initWithName:(NSString *)name low:(double)low high:(double)high logarithmic:(BOOL)logarithmic
                        step:(double (*)(double))step text:(NSString *(*)(double))text;
@end
@implementation SCMDial {
    UISlider *_slider;
    UILabel *_label;
    double _low, _high;
    BOOL _logarithmic;
    double (*_step)(double);
    NSString *(*_text)(double);
}
- (UIButton *)button:(NSString *)symbol name:(NSString *)name way:(NSInteger)way {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setImage:[UIImage systemImageNamed:symbol withConfiguration:
        [UIImageSymbolConfiguration configurationWithPointSize:13 weight:UIImageSymbolWeightMedium]] forState:UIControlStateNormal];
    button.tintColor = UIColor.secondaryLabelColor;
    button.accessibilityLabel = name;
    button.tag = way;
    [button addTarget:self action:@selector(press:) forControlEvents:UIControlEventTouchDown];
    [button addTarget:self action:@selector(release:) forControlEvents:
        UIControlEventTouchUpInside|UIControlEventTouchUpOutside|UIControlEventTouchCancel];
    [button.widthAnchor constraintEqualToConstant:32].active = YES;
    [button.heightAnchor constraintEqualToConstant:44].active = YES;
    return button;
}
- (instancetype)initWithName:(NSString *)name low:(double)low high:(double)high logarithmic:(BOOL)logarithmic
                        step:(double (*)(double))step text:(NSString *(*)(double))text {
    if (!(self = [super initWithFrame:CGRectZero])) return nil;
    _low = low; _high = high; _logarithmic = logarithmic; _step = step; _text = text;
    _slider = [UISlider new];
    _slider.minimumValue = (float)[self place:low];
    _slider.maximumValue = (float)[self place:high];
    _slider.minimumTrackTintColor = SCMAccent();
    _slider.accessibilityLabel = name;
    [_slider addTarget:self action:@selector(slide) forControlEvents:UIControlEventValueChanged];
    [_slider addTarget:self action:@selector(finish) forControlEvents:
        UIControlEventTouchUpInside|UIControlEventTouchUpOutside|UIControlEventTouchCancel];
    _label = SCMSettingsLabel(@"",13,UIFontWeightMedium);
    _label.textAlignment = NSTextAlignmentRight;
    self.alignment = UIStackViewAlignmentCenter;
    for (UIView *view in @[[self button:@"minus" name:[name stringByAppendingString:@"减"] way:-1],_slider,
                           [self button:@"plus" name:[name stringByAppendingString:@"加"] way:1],_label])
        [self addArrangedSubview:view];
    NSLayoutConstraint *width = [_slider.widthAnchor constraintEqualToConstant:118];
    width.priority = 740; // narrow screens
    [NSLayoutConstraint activateConstraints:@[width,[_slider.widthAnchor constraintGreaterThanOrEqualToConstant:60],
        [_label.widthAnchor constraintEqualToConstant:46]]];
    return self;
}
- (double)place:(double)value { return _logarithmic ? log(value) : value; }
- (void)setValue:(double)value {
    _value = value;
    _label.text = _slider.accessibilityValue = _text(value);
    if (!_slider.isTracking) _slider.value = (float)[self place:value];
}
- (void)change:(double)value {
    value = MAX(_low,MIN(_high,SCMEQSnap(value,_step(value))));
    if (fabs(value-_value) < 1e-9) return;
    self.value = value;
    if (self.changed) self.changed(value);
}
- (void)slide { [self change:_logarithmic ? exp(_slider.value) : _slider.value]; }
- (void)finish {
    self.value = _value; // the knob moves to the step
    if (self.finished) self.finished();
}
- (void)nudge:(UIButton *)button { [self change:_value+button.tag*_step(_value)]; }
- (void)press:(UIButton *)button {
    [self nudge:button];
    [self performSelector:@selector(repeat:) withObject:button afterDelay:.4 inModes:@[NSRunLoopCommonModes]];
}
- (void)repeat:(UIButton *)button {
    if (!button.isTracking || !self.window) return;
    [self nudge:button];
    [self performSelector:@selector(repeat:) withObject:button afterDelay:.07 inModes:@[NSRunLoopCommonModes]];
}
- (void)release:(UIButton *)button {
    [NSObject cancelPreviousPerformRequestsWithTarget:self];
    [self finish];
}
@end

// The curve of all points. Drag a point, or drag anywhere to move the chosen one.
// Double-tap returns its gain to zero. The dials below hold the same values, so
// VoiceOver does not need this view.
static const double curveRange = 15;
@interface SCMCurve : UIControl
@property(nonatomic) NSInteger chosen;
- (SCMEQPoint)point;
- (void)showPoints:(const SCMEQPoint *)points;
@end
@implementation SCMCurve {
    SCMEQPoint _points[SCMEQBands];
    SCMEQPoint _grab;
    CGPoint _start;
    BOOL _sideways, _upright;
}
- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.backgroundColor = UIColor.clearColor;
    self.contentMode = UIViewContentModeRedraw;
    return self;
}
- (CGRect)plot { return CGRectInset(self.bounds,14,12); }
- (CGFloat)x:(double)frequency {
    CGRect plot = self.plot;
    return CGRectGetMinX(plot)+log(frequency/SCMEQLowest)/log(SCMEQTop/SCMEQLowest)*plot.size.width;
}
- (CGFloat)y:(double)gain {
    CGRect plot = self.plot;
    return CGRectGetMidY(plot)-MAX(-curveRange,MIN(curveRange,gain))/curveRange*plot.size.height/2;
}
- (SCMEQPoint)point { return _points[self.chosen]; }
- (void)setChosen:(NSInteger)chosen {
    _chosen = chosen;
    [self setNeedsDisplay];
}
- (void)showPoints:(const SCMEQPoint *)points {
    memcpy(_points,points,sizeof _points);
    [self setNeedsDisplay];
}
- (void)drawRect:(CGRect)dirty {
    CGRect plot = self.plot;
    NSDictionary *small = @{NSFontAttributeName:[UIFont systemFontOfSize:9],NSForegroundColorAttributeName:UIColor.tertiaryLabelColor};
    UIBezierPath *grid = [UIBezierPath bezierPath];
    for (NSNumber *f in @[@100,@1000,@10000]) {
        CGFloat x = [self x:f.doubleValue];
        [grid moveToPoint:CGPointMake(x,CGRectGetMinY(plot))];
        [grid addLineToPoint:CGPointMake(x,CGRectGetMaxY(plot))];
        [SCMHertz(f.doubleValue) drawAtPoint:CGPointMake(x+3,CGRectGetMaxY(plot)-11) withAttributes:small];
    }
    for (NSNumber *gain in @[@12,@6,@0,@(-6),@(-12)]) {
        CGFloat y = [self y:gain.doubleValue];
        [grid moveToPoint:CGPointMake(CGRectGetMinX(plot),y)];
        [grid addLineToPoint:CGPointMake(CGRectGetMaxX(plot),y)];
        [SCMDecibels(gain.doubleValue) drawAtPoint:CGPointMake(CGRectGetMinX(plot)+1,y-12) withAttributes:small];
    }
    grid.lineWidth = .5;
    [SCMSurface(72,214) setStroke];
    [grid stroke];

    SCMEqualizer eq;
    for (int i = 0; i < SCMEQBands; i++) SCMEQMake(&eq.filter[i],44100,_points[i]);
    UIBezierPath *curve = [UIBezierPath bezierPath];
    for (CGFloat x = 0; x <= plot.size.width; x += 1) {
        double f = SCMEQLowest*pow(SCMEQTop/SCMEQLowest,x/plot.size.width);
        CGPoint at = CGPointMake(CGRectGetMinX(plot)+x,[self y:SCMEQResponse(&eq,44100,f)]);
        if (curve.isEmpty) [curve moveToPoint:at]; else [curve addLineToPoint:at];
    }
    curve.lineWidth = 2;
    curve.lineJoinStyle = kCGLineJoinRound;
    [SCMAccent() setStroke];
    [curve stroke];

    for (NSInteger k = 0; k <= SCMEQBands; k++) { // the chosen one last, on top
        NSInteger i = k < SCMEQBands ? k : self.chosen;
        if (k < SCMEQBands && k == self.chosen) continue;
        BOOL chosen = k == SCMEQBands;
        CGPoint at = CGPointMake([self x:_points[i].frequency],[self y:_points[i].gain]);
        CGFloat radius = chosen ? 11 : 8.5;
        [(chosen ? UIColor.whiteColor : SCMSurface(96,190)) setFill];
        UIBezierPath *dot = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(at.x-radius,at.y-radius,2*radius,2*radius)];
        [dot fill];
        if (chosen) { dot.lineWidth = 2; [dot stroke]; }
        NSString *name = [NSString stringWithFormat:@"%ld",(long)i+1];
        NSDictionary *style = @{NSFontAttributeName:[UIFont systemFontOfSize:chosen ? 12 : 10 weight:UIFontWeightSemibold],
            NSForegroundColorAttributeName:chosen ? UIColor.blackColor : UIColor.labelColor};
        CGSize size = [name sizeWithAttributes:style];
        [name drawAtPoint:CGPointMake(at.x-size.width/2,at.y-size.height/2) withAttributes:style];
    }
}
- (BOOL)beginTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    _start = [touch locationInView:self];
    if (touch.tapCount < 2) {
        NSInteger nearest = self.chosen;
        CGFloat best = 32;
        for (NSInteger i = 0; i < SCMEQBands; i++) {
            CGFloat away = hypot([self x:_points[i].frequency]-_start.x,[self y:_points[i].gain]-_start.y)-(i == self.chosen ? 6 : 0);
            if (away < best) { best = away; nearest = i; }
        }
        if (nearest != self.chosen) {
            self.chosen = nearest;
            [self sendActionsForControlEvents:UIControlEventPrimaryActionTriggered];
        }
    } else if (_points[self.chosen].gain != 0) {
        _points[self.chosen].gain = 0;
        [self setNeedsDisplay];
        [self sendActionsForControlEvents:UIControlEventValueChanged];
    }
    _grab = _points[self.chosen];
    _sideways = _upright = NO;
    return YES;
}
- (BOOL)continueTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    CGPoint now = [touch locationInView:self];
    CGRect plot = self.plot;
    if (plot.size.width < 1 || plot.size.height < 1) return YES;
    // Each direction starts after a few points, so a straight drag changes one value.
    const CGFloat slack = 7;
    CGFloat dx = now.x-_start.x, dy = now.y-_start.y;
    if (!_sideways && fabs(dx) > slack) { _sideways = YES; _start.x += copysign(slack,dx); }
    if (!_upright && fabs(dy) > slack) { _upright = YES; _start.y += copysign(slack,dy); }
    SCMEQPoint p = _points[self.chosen];
    if (_sideways) {
        double f = _grab.frequency*pow(SCMEQTop/SCMEQLowest,(now.x-_start.x)/plot.size.width);
        p.frequency = SCMEQSnap(f,SCMEQFrequencyStep(f));
    }
    if (_upright) p.gain = SCMEQSnap(_grab.gain-(now.y-_start.y)/plot.size.height*2*curveRange,SCMEQGainStep(0));
    p = SCMEQClampPoint(p);
    if (p.frequency == _points[self.chosen].frequency && p.gain == _points[self.chosen].gain) return YES;
    _points[self.chosen] = p;
    [self setNeedsDisplay];
    [self sendActionsForControlEvents:UIControlEventValueChanged];
    return YES;
}
- (void)endTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    [self sendActionsForControlEvents:UIControlEventEditingDidEnd];
}
- (void)cancelTrackingWithEvent:(UIEvent *)event {
    [self sendActionsForControlEvents:UIControlEventEditingDidEnd];
}
@end
static NSString *SCMWidth(double q) { return [NSString stringWithFormat:@"%.2f",q]; }
static const int shapeOrder[] = {SCMEQLowShelf,SCMEQPeak,SCMEQHighShelf};
typedef struct { const char *name; double gains[SCMEQBands]; } SCMPreset;
static const SCMPreset presets[] = {
    {"平直",{0}},
    {"低音增强",{5,6,5,2,0,0,0,0,0,0}},
    {"低音减弱",{-6,-5,-4,-2,0,0,0,0,0,0}},
    {"高音增强",{0,0,0,0,0,0,2,4,5,6}},
    {"人声",{-3,-2,-1,1,3,4,4,2,0,-1}},
    {"电子",{5,4,1,0,-2,1,0,1,4,5}},
    {"摇滚",{4,3,2,0,-1,-1,1,2,3,4}},
    {"原声",{3,3,2,1,1,1,2,2,3,2}},
    {"响度",{6,4,1,0,-1,0,0,1,4,5}},
};
enum { SCMPresetCount = sizeof presets/sizeof *presets };

@implementation SCMEqualizerPage {
    SCMEQSettings _settings;
    NSMutableArray<SCMFader *> *_faders;
    UIButton *_preset;
    UISlider *_preamp;
    UILabel *_preampValue;
    SCMCurve *_curve;
    UISegmentedControl *_number, *_shape;
    SCMDial *_frequency, *_gain, *_width;
    NSArray<UIView *> *_fadersOnly, *_pointsOnly;
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    SCMEQPageVisible(YES);
}
- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    SCMEQPageVisible(NO);
}
- (void)save { SCMEQSave(_settings); }
- (void)show {
    NSInteger chosen = -1;
    for (NSInteger p = 0; p < SCMPresetCount && chosen < 0; p++) {
        BOOL same = YES;
        for (int i = 0; i < SCMEQBands; i++) if (fabs(presets[p].gains[i]-_settings.gains[i]) > .05) same = NO;
        if (same) chosen = p;
    }
    for (int i = 0; i < SCMEQBands; i++) _faders[i].value = _settings.gains[i];
    _preamp.value = (float)_settings.preamp;
    _preampValue.text = SCMDecibels(_settings.preamp);
    _preamp.accessibilityValue = [NSString stringWithFormat:@"%g 分贝",_settings.preamp];
    NSMutableArray *actions = [NSMutableArray array];
    __weak typeof(self) owner = self;
    for (NSInteger p = 0; p < SCMPresetCount; p++) {
        UIAction *action = [UIAction actionWithTitle:@(presets[p].name) image:nil identifier:nil
            handler:^(UIAction *sender) { [owner choosePreset:p]; }];
        action.state = p == chosen ? UIMenuElementStateOn : UIMenuElementStateOff;
        [actions addObject:action];
    }
    _preset.menu = [UIMenu menuWithChildren:actions];
    UIButtonConfiguration *config = _preset.configuration;
    config.title = chosen < 0 ? @"自定义" : @(presets[chosen].name);
    _preset.configuration = config;
}
- (void)showPoint {
    SCMEQPoint p = _settings.points[_curve.chosen];
    [_curve showPoints:_settings.points];
    _number.selectedSegmentIndex = _curve.chosen;
    for (NSInteger i = 0; i < 3; i++) if (shapeOrder[i] == p.shape) _shape.selectedSegmentIndex = i;
    _frequency.value = p.frequency;
    _gain.value = p.gain;
    _width.value = p.q;
}
- (void)showMode {
    for (UIView *view in _fadersOnly) view.hidden = _settings.parametric;
    for (UIView *view in _pointsOnly) view.hidden = !_settings.parametric;
}
- (void)chooseMode:(UISegmentedControl *)sender {
    _settings.parametric = sender.selectedSegmentIndex == 1;
    [self showMode];
    [self save];
}
- (void)chooseNumber:(UISegmentedControl *)sender {
    _curve.chosen = sender.selectedSegmentIndex;
    [self showPoint];
}
- (void)chooseShape:(UISegmentedControl *)sender {
    SCMEQPoint *p = &_settings.points[_curve.chosen];
    BOOL peak = p->shape == SCMEQPeak;
    p->shape = shapeOrder[sender.selectedSegmentIndex];
    // A shelf overshoots with the usual width of a peak. Leave other values alone.
    if (peak && p->shape != SCMEQPeak && fabs(p->q-1.4) < .01) p->q = .7;
    if (!peak && p->shape == SCMEQPeak && fabs(p->q-.7) < .01) p->q = 1.4;
    [self showPoint];
    [self save];
}
- (void)movePoint {
    _settings.points[_curve.chosen] = _curve.point;
    [self showPoint];
    SCMEQApply(_settings);
}
- (void)resetPoints {
    for (int i = 0; i < SCMEQBands; i++) _settings.points[i] = SCMEQDefaultPoint(i);
    [self showPoint];
    [self save];
}
- (SCMDial *)dial:(NSString *)name low:(double)low high:(double)high logarithmic:(BOOL)logarithmic
             step:(double (*)(double))step text:(NSString *(*)(double))text set:(void (^)(SCMEQPoint *p, double value))set {
    SCMDial *dial = [[SCMDial alloc] initWithName:name low:low high:high logarithmic:logarithmic step:step text:text];
    __weak typeof(self) weakOwner = self;
    dial.changed = ^(double value) {
        __strong typeof(self) owner = weakOwner;
        if (!owner) return;
        set(&owner->_settings.points[owner->_curve.chosen],value);
        [owner showPoint];
        SCMEQApply(owner->_settings);
    };
    dial.finished = ^{ [weakOwner save]; };
    return dial;
}
- (UIView *)panel:(UIView *)content height:(CGFloat)height insets:(UIEdgeInsets)insets inCard:(UIStackView *)card {
    UIView *panel = [UIView new];
    [card addArrangedSubview:panel];
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [panel addSubview:content];
    // Both just below required, so that a hidden panel can collapse.
    NSLayoutConstraint *tall = [panel.heightAnchor constraintEqualToConstant:height];
    NSLayoutConstraint *bottom = [content.bottomAnchor constraintEqualToAnchor:panel.bottomAnchor constant:-insets.bottom];
    tall.priority = bottom.priority = 999;
    [NSLayoutConstraint activateConstraints:@[tall,bottom,
        [content.topAnchor constraintEqualToAnchor:panel.topAnchor constant:insets.top],
        [content.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor constant:insets.left],
        [content.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor constant:-insets.right]
    ]];
    return panel;
}
- (void)choosePreset:(NSInteger)index {
    memcpy(_settings.gains,presets[index].gains,sizeof _settings.gains);
    [self show];
    [self save];
}
- (void)toggle:(UISwitch *)sender {
    _settings.enabled = sender.isOn;
    [self save];
}
// Heard while dragging, stored on release.
- (void)moveBand:(SCMFader *)sender {
    _settings.gains[sender.tag] = sender.value;
    SCMEQApply(_settings);
}
- (void)movePreamp:(UISlider *)sender {
    double value = round(sender.value*2)/2+0.;
    if (value == _settings.preamp) return;
    _settings.preamp = value;
    SCMEQApply(_settings);
    _preampValue.text = SCMDecibels(_settings.preamp);
    _preamp.accessibilityValue = [NSString stringWithFormat:@"%g 分贝",_settings.preamp];
}
- (void)finishChange {
    [self show];
    [self save];
}
- (void)viewDidLoad {
    [super viewDidLoad];
    _settings = SCMEQCurrent();
    // Deliver touches at once, so a vertical drag on a fader never scrolls the page.
    self.scroll.delaysContentTouches = NO;

    UIStackView *card = [self card:@"SoundCloud 均衡器" heading:NULL];
    UISwitch *power = [UISwitch new];
    power.onTintColor = SCMSwitchTint();
    power.on = _settings.enabled;
    power.accessibilityLabel = @"启用均衡器";
    [power addTarget:self action:@selector(toggle:) forControlEvents:UIControlEventValueChanged];
    [self row:@"启用" inCard:card icon:nil accessory:power];
    UISegmentedControl *mode = [[UISegmentedControl alloc] initWithItems:@[@"十段",@"参数"]];
    mode.selectedSegmentIndex = _settings.parametric;
    [mode addTarget:self action:@selector(chooseMode:) forControlEvents:UIControlEventValueChanged];
    [mode.widthAnchor constraintEqualToConstant:132].active = YES;
    [self row:@"模式" inCard:card icon:nil accessory:mode].isAccessibilityElement = NO;
    UIButtonConfiguration *config = [UIButtonConfiguration tintedButtonConfiguration];
    config.baseForegroundColor = UIColor.labelColor;
    config.baseBackgroundColor = UIColor.secondaryLabelColor;
    config.buttonSize = UIButtonConfigurationSizeSmall;
    config.cornerStyle = UIButtonConfigurationCornerStyleMedium;
    config.image = [UIImage systemImageNamed:@"chevron.up.chevron.down"
        withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:11 weight:UIImageSymbolWeightMedium]];
    config.imagePlacement = NSDirectionalRectEdgeTrailing;
    config.imagePadding = 7;
    _preset = [UIButton buttonWithConfiguration:config primaryAction:nil];
    _preset.showsMenuAsPrimaryAction = YES;
    // Let VoiceOver reach the button itself instead of the row around it.
    UIControl *presetRow = [self row:@"预设" inCard:card icon:nil accessory:_preset];
    presetRow.isAccessibilityElement = NO;
    config.title = @"重置";
    UIButton *reset = [UIButton buttonWithConfiguration:config primaryAction:nil];
    reset.showsMenuAsPrimaryAction = YES;
    __weak typeof(self) owner = self;
    UIAction *clear = [UIAction actionWithTitle:@"恢复默认频段" image:nil identifier:nil
        handler:^(UIAction *sender) { [owner resetPoints]; }];
    clear.attributes = UIMenuElementAttributesDestructive;
    reset.menu = [UIMenu menuWithChildren:@[clear]];
    UIControl *resetRow = [self row:@"频段参数" inCard:card icon:nil accessory:reset];
    resetRow.isAccessibilityElement = NO;

    card = [self card:@"频段 (Hz / dB)" heading:NULL];
    UIStackView *columns = [UIStackView new];
    columns.distribution = UIStackViewDistributionFillEqually;
    UIView *panel = [self panel:columns height:250 insets:UIEdgeInsetsMake(14,6,8,6) inCard:card];
    _faders = [NSMutableArray array];
    for (int i = 0; i < SCMEQBands; i++) {
        SCMFader *fader = [[SCMFader alloc] initWithFrequency:SCMEQFrequency[i]];
        fader.tag = i;
        [fader addTarget:self action:@selector(moveBand:) forControlEvents:UIControlEventValueChanged];
        [fader addTarget:self action:@selector(finishChange) forControlEvents:UIControlEventEditingDidEnd];
        [columns addArrangedSubview:fader];
        [_faders addObject:fader];
    }
    _curve = [SCMCurve new];
    [_curve addTarget:self action:@selector(showPoint) forControlEvents:UIControlEventPrimaryActionTriggered];
    [_curve addTarget:self action:@selector(movePoint) forControlEvents:UIControlEventValueChanged];
    [_curve addTarget:self action:@selector(save) forControlEvents:UIControlEventEditingDidEnd];
    NSMutableArray *numbers = [NSMutableArray array];
    for (int i = 1; i <= SCMEQBands; i++) [numbers addObject:[NSString stringWithFormat:@"%d",i]];
    _number = [[UISegmentedControl alloc] initWithItems:numbers];
    [_number addTarget:self action:@selector(chooseNumber:) forControlEvents:UIControlEventValueChanged];
    _shape = [[UISegmentedControl alloc] initWithItems:@[@"低架",@"峰值",@"高架"]];
    [_shape addTarget:self action:@selector(chooseShape:) forControlEvents:UIControlEventValueChanged];
    [_shape.widthAnchor constraintEqualToConstant:186].active = YES;
    _frequency = [self dial:@"频率" low:SCMEQLowest high:SCMEQTop logarithmic:YES step:SCMEQFrequencyStep text:SCMHertz
        set:^(SCMEQPoint *p, double value) { p->frequency = value; }];
    _gain = [self dial:@"增益" low:-SCMEQLimit high:SCMEQLimit logarithmic:NO step:SCMEQGainStep text:SCMDecibels
        set:^(SCMEQPoint *p, double value) { p->gain = value; }];
    _width = [self dial:@"Q" low:SCMEQWide high:SCMEQNarrow logarithmic:YES step:SCMEQWidthStep text:SCMWidth
        set:^(SCMEQPoint *p, double value) { p->q = value; }];
    NSMutableArray *pointViews = [NSMutableArray arrayWithObjects:resetRow,
        [self panel:_curve height:220 insets:UIEdgeInsetsMake(6,4,0,4) inCard:card],
        [self panel:_number height:46 insets:UIEdgeInsetsMake(6,12,8,12) inCard:card],nil];
    NSDictionary *rows = @{@"类型":_shape,@"频率":_frequency,@"增益":_gain,@"Q":_width};
    for (NSString *name in @[@"类型",@"频率",@"增益",@"Q"]) {
        UIControl *row = [self row:name inCard:card icon:nil accessory:rows[name]];
        row.isAccessibilityElement = NO;
        [pointViews addObject:row];
    }
    _pointsOnly = pointViews;
    _fadersOnly = @[presetRow,panel];
    _preamp = [UISlider new];
    _preamp.minimumValue = -SCMEQLimit;
    _preamp.maximumValue = SCMEQLimit;
    _preamp.minimumTrackTintColor = SCMAccent();
    _preamp.accessibilityLabel = @"前级增益";
    [_preamp addTarget:self action:@selector(movePreamp:) forControlEvents:UIControlEventValueChanged];
    [_preamp addTarget:self action:@selector(finishChange) forControlEvents:
        UIControlEventTouchUpInside|UIControlEventTouchUpOutside|UIControlEventTouchCancel];
    _preampValue = SCMSettingsLabel(@"0",13,UIFontWeightMedium);
    _preampValue.textAlignment = NSTextAlignmentRight;
    UIStackView *preamp = [[UIStackView alloc] initWithArrangedSubviews:@[_preamp,_preampValue]];
    preamp.alignment = UIStackViewAlignmentCenter;
    preamp.spacing = 8;
    [self row:@"前级增益" inCard:card icon:nil accessory:preamp].isAccessibilityElement = NO;
    [NSLayoutConstraint activateConstraints:@[
        [_preamp.widthAnchor constraintEqualToConstant:150],
        [_preampValue.widthAnchor constraintEqualToConstant:36]
    ]];

    [self show];
    [self showPoint];
    [self showMode];
}
@end
