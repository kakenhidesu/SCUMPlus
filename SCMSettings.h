#import "SCPlayer.h"

// Shared by the SCUM+ settings page and the equaliser page.
UIColor *SCMSurface(CGFloat dark, CGFloat light);
UIColor *SCMAccent(void);
UIColor *SCMSwitchTint(void);
UILabel *SCMSettingsLabel(NSString *text, CGFloat size, UIFontWeight weight);

@interface SCMPage ()
@property(nonatomic,strong) UIScrollView *scroll;
@property(nonatomic,strong) UIStackView *stack;
- (UIStackView *)card:(NSString *)name heading:(UILabel * __strong *)heading;
- (UIControl *)row:(NSString *)name inCard:(UIStackView *)card icon:(NSString *)icon accessory:(UIView *)accessory;
@end

@interface SCMEqualizerPage : SCMPage
@end
