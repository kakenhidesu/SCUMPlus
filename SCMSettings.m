#import "SCMSettings.h"
#import "SCMetrics.h"
#import <objc/runtime.h>
#import <substrate.h>
#import <dlfcn.h>
#import <QuartzCore/QuartzCore.h>

// The stored keys keep the former name, so that nobody loses settings.
static NSString *const styleKey = @"SCMusicPlusRevanced.playerStyle";
static NSString *const optionKeys[SCMOptionCount] = {
    @"SCMusicPlusRevanced.suppressUpdates", @"SCMusicPlusRevanced.hideAds", @"SCMusicPlusRevanced.hideGoLite"
};

void SCMRegisterDefaults(void) {
    [NSUserDefaults.standardUserDefaults registerDefaults:@{
        optionKeys[SCMOptionUpdates]: @YES, optionKeys[SCMOptionAds]: @YES, optionKeys[SCMOptionGoLite]: @YES
    }];
}
BOOL SCMEnabled(SCMOption option) {
    return option >= 0 && option < SCMOptionCount &&
        [NSUserDefaults.standardUserDefaults boolForKey:optionKeys[option]];
}
BOOL SCMCustom(void) {
    return [NSUserDefaults.standardUserDefaults integerForKey:styleKey] == 1;
}

static BOOL SCMSettingsMethod(Class cls, SEL name, const char *encoding) {
    Method m = cls ? class_getInstanceMethod(cls,name) : NULL;
    return m && strcmp(method_getTypeEncoding(m),encoding)==0;
}

@protocol SCMNativeBar <NSObject>
- (instancetype)initWithTitle:(NSString *)title;
- (void)addCustomNavigationBar:(UIViewController *)bar;
- (void)trackScrollView:(UIScrollView *)scroll;
@end
@protocol SCMNativeIcon <NSObject>
+ (id)chevronRight;
+ (UIImage *)imageWithImageID:(id)imageID;
@end

static UIImage *SCMSettingsArrow(void) {
    Class<SCMNativeIcon> assets = NSClassFromString(@"SCUIAssetMonoIcons");
    Class<SCMNativeIcon> images = (Class)UIImage.class;
    if (SCMSettingsMethod(object_getClass(assets),@selector(chevronRight),"@16@0:8") &&
        SCMSettingsMethod(object_getClass(images),@selector(imageWithImageID:),"@24@0:8@16")) {
        id name = [assets chevronRight];
        UIImage *image = name ? [images imageWithImageID:name] : nil;
        if ([image isKindOfClass:UIImage.class]) return [image imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    }
    return [UIImage systemImageNamed:@"chevron.forward" withConfiguration:
        [UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightLight]];
}
UIColor *SCMSurface(CGFloat dark, CGFloat light) {
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *traits) {
        return [UIColor colorWithWhite:(traits.userInterfaceStyle == UIUserInterfaceStyleLight ? light : dark)/255. alpha:1];
    }];
}
UIColor *SCMAccent(void) { return [UIColor colorWithRed:1 green:.34 blue:.06 alpha:1]; }
UIColor *SCMSwitchTint(void) { return [UIColor colorWithRed:110/255. green:195/255. blue:142/255. alpha:1]; }
UILabel *SCMSettingsLabel(NSString *text, CGFloat size, UIFontWeight weight) {
    UILabel *label = [UILabel new];
    label.font = [UIFont systemFontOfSize:size weight:weight];
    label.textColor = UIColor.labelColor;
    label.text = text;
    label.adjustsFontSizeToFitWidth = YES;
    label.minimumScaleFactor = .78;
    return label;
}

// Use SCCollection's real table data source and selection handler. The launcher
// normally pops the Library stack, so obtain its module without calling launch.
@protocol SCMQualityStore <NSObject>
- (NSString *)stringForKey:(NSString *)key;
@end
typedef void * __attribute__((swiftcall)) (*SCMMakeQuality)(void * __attribute__((swift_context)));

static id SCMQualityObject(id owner, const char *name, ptrdiff_t offset) {
    if (!owner) return nil;
    Ivar field = class_getInstanceVariable(object_getClass(owner),name);
    if (!field || ivar_getOffset(field)!=offset || class_getInstanceSize(object_getClass(owner))<offset+sizeof(id)) return nil;
    return object_getIvar(owner,field);
}
@interface SCMQualityPicker : UIView <UITableViewDelegate>
@property(nonatomic,strong) UIViewController *module;
@property(nonatomic,strong) UITableView *table;
@property(nonatomic,strong) id<UITableViewDelegate> handler;
@property(nonatomic,strong) id<SCMQualityStore> store;
@property(nonatomic,copy) void (^didChoose)(void);
@property(nonatomic,strong) NSLayoutConstraint *height;
- (NSString *)value;
- (BOOL)reload;
@end
@implementation SCMQualityPicker
- (instancetype)init {
    if (!(self = [super init])) return nil;
    NSBundle *bundle = NSBundle.mainBundle;
    if (![[bundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] isEqual:@"8.73.0"] ||
        ![[bundle objectForInfoDictionaryKey:@"CFBundleVersion"] isEqual:@"1260641"]) return nil;
    Class launcher = NSClassFromString(@"_TtC10SoundCloud25StreamingSettingsLauncher");
    Class factoryClass = NSClassFromString(@"_TtC12SCCollection36StreamingQualitySettingModuleFactory");
    Class controllerClass = NSClassFromString(@"_TtC12SCCollection37StreamingQualitySettingViewController");
    SCMMakeQuality make = (SCMMakeQuality)dlsym(RTLD_DEFAULT,
        "$s12SCCollection36StreamingQualitySettingModuleFactoryC4makeSo16UIViewControllerCyF");
    if (!make || !factoryClass || !controllerClass || !SCMSettingsMethod(launcher,@selector(init),"@16@0:8")) return nil;
    id owner = [launcher new];
    id factory = SCMQualityObject(owner,"streamingSettingsFactory",16);
    if (![factory isKindOfClass:factoryClass]) return nil;
    id store = SCMQualityObject(factory,"underlyingStore",16);
    if (SCMSettingsMethod([store class],@selector(stringForKey:),"@24@0:8@16")) self.store = store;
    UIViewController *module = (__bridge_transfer UIViewController *)make((__bridge void *)factory);
    if (![module isKindOfClass:controllerClass]) return nil;
    self.module = module;
    [module loadViewIfNeeded];
    // UIKit can slide Swift subclass fields at runtime. Read the actual table
    // field after viewDidLoad rather than assuming a particular view hierarchy.
    Ivar tableField = class_getInstanceVariable(controllerClass,"tableView");
    UITableView *table = tableField ? object_getIvar(module,tableField) : nil;
    if (![table isKindOfClass:UITableView.class] || ![table isDescendantOfView:module.view]) return nil;
    Class handler = NSClassFromString(@"_TtC12SCCollection38StreamingQualitySettingTableController");
    if (!handler || ![table.dataSource isKindOfClass:handler] || table.delegate != (id)table.dataSource ||
        !SCMSettingsMethod(handler,@selector(tableView:didSelectRowAtIndexPath:),"v32@0:8@16@24")) return nil;
    self.table = table;
    self.handler = table.delegate;
    [table removeFromSuperview];
    table.delegate = self;
    table.tableHeaderView = table.tableFooterView = nil;
    table.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    table.contentInset = UIEdgeInsetsZero;
    table.scrollEnabled = NO;
    table.rowHeight = SCMQualityRowHeight;
    table.estimatedRowHeight = table.estimatedSectionHeaderHeight = table.estimatedSectionFooterHeight = 0;
    table.sectionHeaderHeight = table.sectionFooterHeight = .01;
    table.sectionHeaderTopPadding = 0;
    table.backgroundColor = SCMSurface(32,235);
    // Own a viewport over just the rows. Keep the native grouped table fully
    // laid out so the last option remains both visible and hit-testable.
    self.clipsToBounds = YES;
    table.translatesAutoresizingMaskIntoConstraints = YES;
    table.autoresizingMask = UIViewAutoresizingNone;
    [self addSubview:table];
    self.height = [self.heightAnchor constraintEqualToConstant:0];
    self.height.priority = 999;
    self.height.active = YES;
    if (![self reload]) return nil;
    return self;
}
- (BOOL)reload {
    [self.table reloadData];
    if (self.table.numberOfSections != 1) return NO;
    NSInteger rows = [self.table numberOfRowsInSection:0];
    self.height.constant = SCMQualityHeight(rows);
    [self setNeedsLayout];
    return self.height.constant>0;
}
- (CGFloat)tableView:(UITableView *)table heightForHeaderInSection:(NSInteger)section { return .01; }
- (CGFloat)tableView:(UITableView *)table heightForFooterInSection:(NSInteger)section { return .01; }
- (void)layoutSubviews {
    [super layoutSubviews];
    UITableView *table = self.table;
    CGFloat width = CGRectGetWidth(self.bounds);
    if (self.hidden || width <= 0 || table.numberOfSections != 1) return;
    NSInteger rows = [table numberOfRowsInSection:0];
    if (!SCMQualityHeight(rows)) return;
    table.frame = CGRectMake(0,0,width,SCMQualityHeight(rows));
    [table layoutIfNeeded];
    CGRect first = [table rectForRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:0]];
    CGRect last = [table rectForRowAtIndexPath:[NSIndexPath indexPathForRow:rows-1 inSection:0]];
    CGFloat top = MAX(0,CGRectGetMinY(first));
    CGFloat span = SCMQualitySpan(rows,top,CGRectGetMaxY(last));
    if (self.height.constant != span) self.height.constant = span;
    table.frame = CGRectMake(0,-top,width,ceil(top+span));
    table.contentOffset = CGPointZero;
}
- (NSString *)value {
    if (!self.store) return @"选择音质";
    NSString *raw = [self.store stringForKey:@"StreamingQualitySettingStoreKey"];
    if (![raw isKindOfClass:NSString.class]) return @"标准";
    return @{@"standard":@"标准",@"best":@"最佳",@"auto":@"自动",@"low":@"低"}[raw] ?: @"选择音质";
}
- (void)tableView:(UITableView *)table willDisplayCell:(UITableViewCell *)cell forRowAtIndexPath:(NSIndexPath *)path {
    cell.backgroundColor = UIColor.clearColor;
    cell.contentView.backgroundColor = UIColor.clearColor;
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    if (table != self.table || path.section || path.row >= [table.dataSource tableView:table numberOfRowsInSection:0]) return;
    [self.handler tableView:table didSelectRowAtIndexPath:path];
    if (self.didChoose) self.didChoose();
}
@end

// One phase and mask renderer for the list entry and the navigation title.
// Both derive hue from the same monotonic time, including during transitions.
@interface SCMSpectrumText : UIView
@property(nonatomic,strong) UILabel *glyphs;
@property(nonatomic,strong) CAGradientLayer *gradient;
@property(nonatomic,strong) CADisplayLink *clock;
- (instancetype)initWithFont:(UIFont *)font;
@end
@implementation SCMSpectrumText
- (instancetype)initWithFont:(UIFont *)font {
    if (!(self = [super initWithFrame:CGRectZero])) return nil;
    self.userInteractionEnabled = NO;
    _glyphs = [UILabel new];
    _glyphs.font = font;
    _glyphs.text = @"SCUM+";
    _glyphs.textColor = UIColor.whiteColor;
    _glyphs.textAlignment = NSTextAlignmentCenter;
    self.maskView = _glyphs;
    _gradient = [CAGradientLayer layer];
    _gradient.startPoint = CGPointMake(0,.5);
    _gradient.endPoint = CGPointMake(1,.5);
    [self.layer addSublayer:_gradient];
    [self updateGradient];
    return self;
}
- (CGSize)intrinsicContentSize {
    CGSize size = _glyphs.intrinsicContentSize;
    return CGSizeMake(ceil(size.width)+1,ceil(size.height)+2);
}
- (void)layoutSubviews {
    [super layoutSubviews];
    _glyphs.frame = self.bounds;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _gradient.frame = self.bounds;
    [CATransaction commit];
}
- (NSArray *)colorsAt:(CGFloat)shift {
    BOOL light = self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleLight;
    NSMutableArray *colors = [NSMutableArray array];
    NSUInteger count = self.glyphs.text.length;
    for (NSUInteger i=0;i<count;i++) {
        CGFloat hue = fmod(1+SCMEntryHue(i,count)+shift,1.);
        UIColor *color = [UIColor colorWithHue:hue saturation:light ? .92 : .68 brightness:light ? .58 : 1 alpha:1];
        [colors addObject:(id)color.CGColor];
    }
    return colors;
}
- (void)updateGradient {
    // Advance the whole spectrum at a constant speed, even while scrolling.
    CFTimeInterval now = _clock.timestamp > 0 ? _clock.timestamp : CACurrentMediaTime();
    CGFloat phase = SCMGradientPhase(now);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _gradient.colors = [self colorsAt:phase];
    [CATransaction commit];
}
- (void)frameTick:(CADisplayLink *)clock {
    if (!self.window || UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    CGRect visible = [self convertRect:self.bounds toView:self.window];
    if (SCMEntryVisible(CGRectGetMinY(visible),CGRectGetMaxY(visible),self.window.bounds.size.height))
        [self updateGradient];
}
- (void)didMoveToWindow {
    [super didMoveToWindow];
    [_clock invalidate];
    _clock = nil;
    if (self.window) {
        _clock = [CADisplayLink displayLinkWithTarget:self selector:@selector(frameTick:)];
        _clock.preferredFramesPerSecond = 24;
        [_clock addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
        [self updateGradient];
    }
}
- (void)traitCollectionDidChange:(UITraitCollection *)old {
    [super traitCollectionDidChange:old];
    if ([self.traitCollection hasDifferentColorAppearanceComparedToTraitCollection:old]) [self updateGradient];
}
@end

static void SCMAddTitle(UIView *header) {
    SCMSpectrumText *title = [[SCMSpectrumText alloc] initWithFont:[UIFont boldSystemFontOfSize:15]];
    title.isAccessibilityElement = YES;
    title.accessibilityTraits = UIAccessibilityTraitHeader;
    title.accessibilityLabel = @"SCUM+";
    title.translatesAutoresizingMaskIntoConstraints = NO;
    [header addSubview:title];
    // SCUI includes the status bar inset at the top. Anchor to the actual
    // 56 pt navigation strip at the bottom of both header implementations.
    [NSLayoutConstraint activateConstraints:@[
        [title.centerXAnchor constraintEqualToAnchor:header.centerXAnchor],
        [title.centerYAnchor constraintEqualToAnchor:header.bottomAnchor constant:-SCMHeaderHeight/2.]
    ]];
}

@interface SCMPreferences ()
@property(nonatomic,strong) SCMQualityPicker *picker;
@property(nonatomic,strong) UIButton *qualityValue;
@property(nonatomic,strong) UIControl *qualityRow, *equalizerRow;
@property(nonatomic,strong) UILabel *featureHeading, *transportHint, *equalizerValue;
@property(nonatomic,strong) UIStackView *styles;
@end

void SCMOpenPreferences(UIViewController *host) {
    UINavigationController *nav = host.navigationController;
    if (!nav || !host.viewIfLoaded.window || host.presentedViewController ||
        [nav.topViewController isKindOfClass:SCMPreferences.class] || nav.transitionCoordinator) return;
    SCMPreferences *prefs = [SCMPreferences new];
    prefs.hidesBottomBarWhenPushed = NO;
    [nav pushViewController:prefs animated:YES];
}

// Rows and buttons give way to a scroll. Sliders, faders and the curve do not.
@interface SCMPageScroll : UIScrollView
@end
@implementation SCMPageScroll
- (BOOL)touchesShouldCancelInContentView:(UIView *)view {
    return [view isMemberOfClass:UIControl.class] || [view isKindOfClass:UIButton.class] ||
        [super touchesShouldCancelInContentView:view];
}
@end

@implementation SCMPage
- (void)goBack { [self.navigationController popViewControllerAnimated:YES]; }

// SettingsViewController installs a child SCUI controller above its scroll view.
// SoundCloud keeps the system navigation bar hidden throughout this navigation stack.
- (UIView *)installHeader {
    Class cls = NSClassFromString(@"_TtC4SCUI19CustomNavigationBar");
    if ([cls isSubclassOfClass:UIViewController.class] &&
        SCMSettingsMethod(cls,@selector(initWithTitle:),"@24@0:8@16") &&
        SCMSettingsMethod(self.class,@selector(addCustomNavigationBar:),"v24@0:8@16")) {
        UIViewController<SCMNativeBar> *bar = [(UIViewController<SCMNativeBar> *)[cls alloc] initWithTitle:@"\u200B"];
        if (bar) {
            [(id<SCMNativeBar>)self addCustomNavigationBar:bar];
            if (SCMSettingsMethod(cls,@selector(trackScrollView:),"v24@0:8@16"))
                [bar trackScrollView:self.scroll];
            if (bar.view.superview == self.view) {
                SCMAddTitle(bar.view);
                return bar.view;
            }
        }
    }
    UIView *header = [UIView new];
    header.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:header];
    SCMAddTitle(header);
    UIButton *back = [UIButton buttonWithType:UIButtonTypeSystem];
    back.accessibilityLabel = @"返回";
    back.tintColor = UIColor.labelColor;
    UIBackgroundConfiguration *background = [UIBackgroundConfiguration clearConfiguration];
    background.backgroundColor = SCMSurface(48,232);
    background.backgroundInsets = NSDirectionalEdgeInsetsMake(6,6,6,6);
    background.cornerRadius = 16;
    UIButtonConfiguration *config = [UIButtonConfiguration plainButtonConfiguration];
    config.background = background;
    config.image = [UIImage systemImageNamed:@"chevron.backward"];
    back.configuration = config;
    [back addTarget:self action:@selector(goBack) forControlEvents:UIControlEventTouchUpInside];
    back.translatesAutoresizingMaskIntoConstraints = NO;
    [header addSubview:back];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [header.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [header.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [header.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [header.heightAnchor constraintEqualToConstant:SCMHeaderHeight],
        [back.leadingAnchor constraintEqualToAnchor:header.leadingAnchor constant:10],
        [back.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],
        [back.widthAnchor constraintEqualToConstant:44], [back.heightAnchor constraintEqualToConstant:44]
    ]];
    return header;
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.navigationController setNavigationBarHidden:YES animated:animated];
}
- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    // Both callers already provide their own header. Restoring UIKit's
    // navigation bar on pop creates a second, blue back button above SCUI.
    if (self.isMovingFromParentViewController)
        [self.navigationController setNavigationBarHidden:YES animated:NO];
}
- (UIStackView *)card:(NSString *)name heading:(UILabel * __strong *)result {
    UILabel *heading = SCMSettingsLabel(name,15,UIFontWeightRegular);
    if (result) *result = heading;
    heading.accessibilityTraits = UIAccessibilityTraitHeader;
    [heading.heightAnchor constraintEqualToConstant:SCMGroupTitleHeight].active = YES;
    [self.stack addArrangedSubview:heading];
    [self.stack setCustomSpacing:SCMGroupTitleGap afterView:heading];
    UIStackView *card = [UIStackView new];
    card.axis = UILayoutConstraintAxisVertical;
    card.layer.cornerRadius = SCMCardRadius;
    card.clipsToBounds = YES;
    card.backgroundColor = SCMSurface(39,243);
    [self.stack addArrangedSubview:card];
    return card;
}
- (UIControl *)row:(NSString *)name inCard:(UIStackView *)card icon:(NSString *)icon accessory:(UIView *)accessory {
    UIControl *row = [UIControl new];
    [card addArrangedSubview:row];
    // Just below required, so that a hidden row can collapse.
    NSLayoutConstraint *height = [row.heightAnchor constraintEqualToConstant:SCMCardRowHeight];
    height.priority = 999;
    height.active = YES;
    UILabel *label = SCMSettingsLabel(name,15,UIFontWeightMedium);
    label.isAccessibilityElement = NO;
    row.isAccessibilityElement = ![accessory isKindOfClass:UISwitch.class];
    row.accessibilityLabel = name;
    row.accessibilityTraits = UIAccessibilityTraitButton;
    [row addSubview:label]; [row addSubview:accessory];
    label.translatesAutoresizingMaskIntoConstraints = accessory.translatesAutoresizingMaskIntoConstraints = NO;
    CGFloat leading = SCMCardLeading;
    if (icon) {
        UIImageView *glyph = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:icon]];
        glyph.translatesAutoresizingMaskIntoConstraints = NO;
        glyph.tintColor = SCMAccent();
        glyph.contentMode = UIViewContentModeScaleAspectFit;
        [row addSubview:glyph];
        [NSLayoutConstraint activateConstraints:@[
            [glyph.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:leading],
            [glyph.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
            [glyph.widthAnchor constraintEqualToConstant:19], [glyph.heightAnchor constraintEqualToConstant:19]
        ]];
        leading += 31;
    }
    [accessory setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [NSLayoutConstraint activateConstraints:@[
        [label.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:leading],
        [label.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [label.trailingAnchor constraintLessThanOrEqualToAnchor:accessory.leadingAnchor constant:-8],
        [accessory.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-SCMCardTrailing],
        [accessory.centerYAnchor constraintEqualToAnchor:row.centerYAnchor]
    ]];
    return row;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"SCUM+";
    self.view.backgroundColor = SCMSurface(18,255);
    self.scroll = [SCMPageScroll new];
    self.scroll.translatesAutoresizingMaskIntoConstraints = NO;
    self.scroll.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    self.scroll.alwaysBounceVertical = YES;
    [self.view addSubview:self.scroll];
    UIView *header = [self installHeader];
    UIStackView *stack = [UIStackView new];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = SCMNextGroupTop;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.scroll addSubview:stack];
    self.stack = stack;
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    UILayoutGuide *content = self.scroll.contentLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.scroll.topAnchor constraintEqualToAnchor:header.bottomAnchor],
        [self.scroll.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [self.scroll.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [self.scroll.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
        [stack.topAnchor constraintEqualToAnchor:content.topAnchor constant:SCMFirstGroupTop],
        [stack.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:SCMCardMargin],
        [stack.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-SCMCardMargin],
        [stack.widthAnchor constraintEqualToAnchor:self.scroll.frameLayoutGuide.widthAnchor constant:-2*SCMCardMargin],
        [stack.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-104]
    ]];
}
@end

@implementation SCMPreferences
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.equalizerValue.text = SCMEQCurrent().enabled ? @"开" : @"关";
    self.equalizerRow.accessibilityValue = self.equalizerValue.text;
}
- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    self.featureHeading.text = @"功能设置";
    self.transportHint.hidden = YES;
}
- (void)openEqualizer {
    UINavigationController *nav = self.navigationController;
    if (nav.topViewController != self || nav.transitionCoordinator) return;
    SCMEqualizerPage *page = [SCMEqualizerPage new];
    page.hidesBottomBarWhenPushed = NO;
    [nav pushViewController:page animated:YES];
}
- (void)changeOption:(UISwitch *)sender {
    NSInteger i = sender.tag;
    if (i>=0 && i<SCMOptionCount) [NSUserDefaults.standardUserDefaults setBool:sender.isOn forKey:optionKeys[i]];
}
- (void)updateStyles {
    for (UIControl *row in self.styles.arrangedSubviews) {
        BOOL chosen = row.tag == SCMCustom();
        [row viewWithTag:101].hidden = !chosen;
        row.accessibilityTraits = UIAccessibilityTraitButton | (chosen ? UIAccessibilityTraitSelected : 0);
    }
}
- (void)chooseStyle:(UIControl *)sender {
    [NSUserDefaults.standardUserDefaults setInteger:sender.tag forKey:styleKey];
    [self updateStyles];
}
- (void)updateQuality {
    NSString *value = self.picker ? self.picker.value : @"暂不可用";
    self.qualityRow.accessibilityValue = value;
    UIButtonConfiguration *config = self.qualityValue.configuration;
    config.title = value;
    config.image = !self.picker ? nil : [UIImage systemImageNamed:self.picker.hidden ? @"chevron.down" : @"chevron.up"
        withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:11 weight:UIImageSymbolWeightMedium]];
    self.qualityValue.configuration = config;
}
// A momentary readout above the pressed row leaves both the selected
// preference and the source visible without adding another settings section.
- (void)updatePeek {
    SCMPlayback *state = SCMPlayback.current;
    self.featureHeading.text = [state qualityReadout];
    self.transportHint.text = [state transportReadout];
}
- (void)peekQuality:(UILongPressGestureRecognizer *)press {
    if (press.state == UIGestureRecognizerStateBegan) {
        [self updatePeek];
        self.transportHint.hidden = NO;
        UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification,
            [NSString stringWithFormat:@"%@，%@",self.featureHeading.text,self.transportHint.text]);
        // Give AVFoundation one chance to complete its asynchronous metadata
        // query. No polling, and no delayed UI after release or navigation.
        __weak typeof(self) owner = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,750*NSEC_PER_MSEC),dispatch_get_main_queue(), ^{
            SCMPreferences *prefs = owner;
            if (prefs.viewIfLoaded.window && !prefs.transportHint.hidden &&
                (press.state == UIGestureRecognizerStateBegan || press.state == UIGestureRecognizerStateChanged))
                [prefs updatePeek];
        });
    } else if (press.state != UIGestureRecognizerStateChanged) {
        self.featureHeading.text = @"功能设置";
        self.transportHint.hidden = YES;
    }
}
- (void)quality {
    if (!self.picker) return;
    SCMQualityPicker *options = self.picker;
    if (options.hidden && ![self.picker reload]) return;
    options.hidden = !options.hidden;
    [self updateQuality];
    [self.view layoutIfNeeded];
    if (!options.hidden) {
        CGRect rect = [options convertRect:options.bounds toView:self.scroll];
        rect.size.height += 90;
        [self.scroll scrollRectToVisible:rect animated:YES];
    }
    UIAccessibilityPostNotification(UIAccessibilityLayoutChangedNotification,options.hidden ? self.qualityRow : options);
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.styles = [self card:@"播放器样式" heading:NULL];
    for (NSInteger i=0;i<2;i++) {
        UIImageView *check = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"checkmark"]];
        check.tintColor = SCMAccent();
        check.tag = 101;
        UIControl *row = [self row:i ? @"自定义" : @"原生" inCard:self.styles icon:i ? @"waveform" : @"text.alignleft" accessory:check];
        row.tag = i;
        [row addTarget:self action:@selector(chooseStyle:) forControlEvents:UIControlEventTouchUpInside];
    }
    [self updateStyles];
    UILabel *heading = nil;
    UIStackView *settings = [self card:@"功能设置" heading:&heading];
    self.featureHeading = heading;
    // Use the existing 22 pt group gap so no button moves under the finger.
    self.transportHint = SCMSettingsLabel(nil,12,UIFontWeightRegular);
    self.transportHint.textColor = UIColor.secondaryLabelColor;
    self.transportHint.hidden = YES;
    self.transportHint.translatesAutoresizingMaskIntoConstraints = NO;
    [self.scroll addSubview:self.transportHint];
    [NSLayoutConstraint activateConstraints:@[
        [self.transportHint.leadingAnchor constraintEqualToAnchor:self.featureHeading.leadingAnchor],
        [self.transportHint.trailingAnchor constraintEqualToAnchor:self.featureHeading.trailingAnchor],
        [self.transportHint.bottomAnchor constraintEqualToAnchor:self.featureHeading.topAnchor constant:-1],
        [self.transportHint.heightAnchor constraintEqualToConstant:SCMNextGroupTop-3]
    ]];
    self.picker = [SCMQualityPicker new];
    UIButtonConfiguration *config = [UIButtonConfiguration tintedButtonConfiguration];
    config.baseForegroundColor = UIColor.labelColor;
    config.baseBackgroundColor = UIColor.secondaryLabelColor;
    config.buttonSize = UIButtonConfigurationSizeSmall;
    config.imagePlacement = NSDirectionalRectEdgeTrailing;
    config.imagePadding = 7;
    config.cornerStyle = UIButtonConfigurationCornerStyleMedium;
    self.qualityValue = [UIButton buttonWithConfiguration:config primaryAction:nil];
    self.qualityValue.userInteractionEnabled = NO;
    self.qualityValue.isAccessibilityElement = NO;
    self.qualityRow = [self row:@"HQ 音频" inCard:settings icon:nil accessory:self.qualityValue];
    [self.qualityRow addTarget:self action:@selector(quality) forControlEvents:UIControlEventTouchUpInside];
    self.qualityRow.accessibilityHint = @"轻点选择音质，长按查看码率来源、播放协议和档位";
    UILongPressGestureRecognizer *peek = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(peekQuality:)];
    peek.minimumPressDuration = .5;
    peek.cancelsTouchesInView = YES;
    [self.qualityRow addGestureRecognizer:peek];
    self.qualityRow.enabled = self.picker != nil;
    if (self.picker) {
        self.picker.hidden = YES;
        [settings addArrangedSubview:self.picker];
        __weak typeof(self) owner = self;
        self.picker.didChoose = ^{
            SCMPreferences *prefs = owner;
            if (!prefs) return;
            prefs.picker.hidden = YES;
            [prefs updateQuality];
            UIAccessibilityPostNotification(UIAccessibilityLayoutChangedNotification,prefs.qualityRow);
        };
    }
    [self updateQuality];
    self.equalizerValue = SCMSettingsLabel(nil,15,UIFontWeightRegular);
    self.equalizerValue.textColor = UIColor.secondaryLabelColor;
    UIImageView *arrow = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"chevron.forward"
        withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:12 weight:UIImageSymbolWeightMedium]]];
    arrow.tintColor = UIColor.secondaryLabelColor;
    UIStackView *accessory = [[UIStackView alloc] initWithArrangedSubviews:@[self.equalizerValue,arrow]];
    accessory.alignment = UIStackViewAlignmentCenter;
    accessory.spacing = 7;
    accessory.userInteractionEnabled = NO;
    self.equalizerRow = [self row:@"均衡器" inCard:settings icon:nil accessory:accessory];
    [self.equalizerRow addTarget:self action:@selector(openEqualizer) forControlEvents:UIControlEventTouchUpInside];
    NSArray *names = @[@"屏蔽更新提示",@"去广告",@"隐藏 Go Lite 推广"];
    for (SCMOption i=0;i<SCMOptionCount;i++) {
        UISwitch *toggle = [UISwitch new];
        toggle.tag = i;
        toggle.onTintColor = SCMSwitchTint();
        toggle.on = SCMEnabled(i);
        toggle.accessibilityLabel = names[i];
        [toggle addTarget:self action:@selector(changeOption:) forControlEvents:UIControlEventValueChanged];
        [self row:names[i] inCard:settings icon:nil accessory:toggle];
    }
}
@end

// Use a scrolling table header rather than inserting an extra index into the
// native Swift model. Even the first toggle keeps its original index path.
// The app re-themes its standard textLabel after willDisplay. Use a mask
// owned by this row so theme changes cannot replace the spectrum with white.
@interface SCMEntryHeader : UIControl
@property(nonatomic,weak) UIViewController *host;
@property(nonatomic,weak) UITableView *table;
@property(nonatomic,strong) SCMSpectrumText *ink;
@property(nonatomic,strong) UIImageView *arrow;
@property(nonatomic) CGRect arrowRect, labelRect;
@end
@implementation SCMEntryHeader
- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    self.backgroundColor = UIColor.clearColor;
    [self addTarget:self action:@selector(openSettings) forControlEvents:UIControlEventTouchUpInside];
    self.accessibilityLabel = @"SCUM+";
    self.accessibilityTraits = UIAccessibilityTraitButton;
    self.accessibilityIdentifier = @"SCUMPlus.settings";
    self.isAccessibilityElement = YES;
    _ink = [[SCMSpectrumText alloc] initWithFont:[UIFont systemFontOfSize:16 weight:UIFontWeightRegular]];
    [self addSubview:_ink];
    _arrow = [[UIImageView alloc] initWithImage:SCMSettingsArrow()];
    _arrow.tintColor = UIColor.labelColor;
    _arrow.contentMode = UIViewContentModeScaleAspectFit;
    [self addSubview:_arrow];
    return self;
}
- (void)openSettings { SCMOpenPreferences(self.host); }
- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    self.alpha = highlighted ? .55 : 1;
}
- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (self.window) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf matchNativeRow]; });
    }
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    CGFloat mid = CGRectGetMidY(b);
    CGFloat w = _ink.intrinsicContentSize.width;
    CGRect title = _labelRect;
    if (CGRectIsEmpty(title)) title = CGRectMake(16,mid-16,w,32);
    title.size.width = w;
    _ink.frame = title;
    CGRect arrow = _arrowRect;
    if (CGRectIsEmpty(arrow)) arrow = CGRectMake(CGRectGetWidth(self.bounds)-40,mid-12,24,24);
    _arrow.frame = arrow;
}
- (void)matchNativeRow {
    SCMEntryHeader *entry = self;
    UITableView *table = self.table;
    // Read the complete native accessory bounds, including the asset's own padding.
    for (UITableViewCell *other in table.visibleCells) {
        if (![other.accessoryView isKindOfClass:UIImageView.class]) continue;
        UIImageView *accessory = (UIImageView *)other.accessoryView;
        CGRect ar = [accessory convertRect:accessory.bounds toView:other];
        CGRect title = [other.textLabel convertRect:other.textLabel.bounds toView:other];
        if (CGRectIsEmpty(ar) || CGRectIsEmpty(title) || fabs(other.bounds.size.height-SCMEntryHeight)>.5) continue;
        entry.arrowRect = ar;
        entry.labelRect = title;
        entry.arrow.contentMode = accessory.contentMode;
        if (other.textLabel.font) entry.ink.glyphs.font = other.textLabel.font;
        if (accessory.image) entry.arrow.image = accessory.image;
        entry.arrow.tintColor = accessory.tintColor;
        break;
    }
    [entry.ink updateGradient];
    [entry setNeedsLayout];
}
@end

static void (*nativeSettingsAppear)(UIViewController *,SEL,BOOL);
static void SCMSettingsAppear(UIViewController *host, SEL cmd, BOOL animated) {
    nativeSettingsAppear(host,cmd,animated);
    Class cls = NSClassFromString(@"_TtC12SCCollection22SettingsViewController");
    Ivar field = class_getInstanceVariable(cls,"tableView");
    UITableView *table = field ? object_getIvar(host,field) : nil;
    if (![table isKindOfClass:UITableView.class] ||
        ![table.dataSource isKindOfClass:NSClassFromString(@"_TtC12SCCollection23SettingsTableController")]) return;
    UIView *prior = table.tableHeaderView;
    if ([prior isKindOfClass:SCMEntryHeader.class]) {
        [(SCMEntryHeader *)prior matchNativeRow];
        return;
    }
    for (UIView *child in prior.subviews)
        if ([child isKindOfClass:SCMEntryHeader.class]) return;
    CGFloat width = CGRectGetWidth(table.bounds);
    if (width <= 0) width = CGRectGetWidth(host.view.bounds);
    SCMEntryHeader *entry = [[SCMEntryHeader alloc] initWithFrame:CGRectMake(0,0,width,SCMEntryHeight)];
    entry.host = host;
    entry.table = table;
    if (!prior) {
        table.tableHeaderView = entry;
    } else {
        // Preserve an app-provided banner if the account has one.
        CGFloat h = CGRectGetHeight(prior.frame);
        UIView *container = [[UIView alloc] initWithFrame:CGRectMake(0,0,width,SCMEntryHeight+h)];
        container.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        table.tableHeaderView = nil;
        prior.frame = CGRectMake(0,SCMEntryHeight,width,h);
        [container addSubview:entry];
        [container addSubview:prior];
        table.tableHeaderView = container;
    }
}

void SCMInstallSettingsRow(void) {
    static BOOL installed;
    if (installed) return;
    Class cls = NSClassFromString(@"_TtC12SCCollection22SettingsViewController");
    SEL appear = @selector(viewWillAppear:);
    if (!SCMSettingsMethod(cls,appear,"v20@0:8B16") || !class_getInstanceVariable(cls,"tableView")) return;
    installed = YES;
    MSHookMessageEx(cls,appear,(IMP)SCMSettingsAppear,(IMP *)&nativeSettingsAppear);
}
