#import "QPTriggerZoneViewController.h"
#import "QPStore.h"
#import "QPConfig.h"

// 本地取值：文档可能被用户手写过，类型不对就回落，避免 NSNumber 当 NSString 用把进程带崩。
static double QPZoneDbl(NSDictionary *d, NSString *key, double fallback) {
    id v = d[key];
    return [v isKindOfClass:[NSNumber class]] ? [(NSNumber *)v doubleValue] : fallback;
}

@interface QPTriggerZoneViewController ()
@property (nonatomic, strong) UIView *screen;
@property (nonatomic, strong) UIView *topZone;
@property (nonatomic, strong) UIView *bottomZone;
@property (nonatomic, strong) UILabel *valueLabel;
@property (nonatomic, strong) UISlider *slider;
@end

@implementation QPTriggerZoneViewController

- (instancetype)init {
    return [super initWithNibName:nil bundle:nil];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"触发范围";
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];

    CGFloat dist = QPZoneDbl([QPStore shared].doc, @"triggerDistance", 70);

    // 屏幕示意图：固定 200×400， proportion 够看出区域占比即可，不追求真机比例。
    CGFloat w = 200.0, h = 400.0;
    _screen = [[UIView alloc] initWithFrame:CGRectZero];
    _screen.backgroundColor = [UIColor colorWithWhite:0.10 alpha:1.0];
    _screen.layer.cornerRadius = 26;
    _screen.layer.cornerCurve = kCACornerCurveContinuous;
    _screen.clipsToBounds = YES;
    _screen.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_screen];

    _topZone = [[UIView alloc] init];
    _topZone.backgroundColor = [[UIColor systemTealColor] colorWithAlphaComponent:0.45];
    [_screen addSubview:_topZone];
    _bottomZone = [[UIView alloc] init];
    _bottomZone.backgroundColor = [[UIColor systemOrangeColor] colorWithAlphaComponent:0.45];
    [_screen addSubview:_bottomZone];

    UILabel *topHint = [UILabel new];
    topHint.text = @"状态栏下拉";
    topHint.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
    topHint.textColor = [UIColor whiteColor];
    topHint.textAlignment = NSTextAlignmentCenter;
    [_topZone addSubview:topHint];
    topHint.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [topHint.centerXAnchor constraintEqualToAnchor:_topZone.centerXAnchor],
        [topHint.bottomAnchor constraintEqualToAnchor:_topZone.bottomAnchor constant:-2],
    ]];

    UILabel *bottomHint = [UILabel new];
    bottomHint.text = @"Home 条下拉";
    bottomHint.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
    bottomHint.textColor = [UIColor whiteColor];
    bottomHint.textAlignment = NSTextAlignmentCenter;
    [_bottomZone addSubview:bottomHint];
    bottomHint.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [bottomHint.centerXAnchor constraintEqualToAnchor:_bottomZone.centerXAnchor],
        [bottomHint.topAnchor constraintEqualToAnchor:_bottomZone.topAnchor constant:2],
    ]];

    [NSLayoutConstraint activateConstraints:@[
        [_screen.widthAnchor constraintEqualToConstant:w],
        [_screen.heightAnchor constraintEqualToConstant:h],
        [_screen.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [_screen.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:28],
    ]];

    _valueLabel = [[UILabel alloc] init];
    _valueLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    _valueLabel.textAlignment = NSTextAlignmentCenter;
    _valueLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_valueLabel];
    [NSLayoutConstraint activateConstraints:@[
        [_valueLabel.topAnchor constraintEqualToAnchor:_screen.bottomAnchor constant:24],
        [_valueLabel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:24],
        [_valueLabel.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-24],
    ]];

    _slider = [[UISlider alloc] init];
    _slider.minimumValue = 20;
    _slider.maximumValue = 400;
    _slider.value = (float)dist;
    [_slider addTarget:self action:@selector(sliderChanged:) forControlEvents:UIControlEventValueChanged];
    _slider.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_slider];
    [NSLayoutConstraint activateConstraints:@[
        [_slider.topAnchor constraintEqualToAnchor:_valueLabel.bottomAnchor constant:14],
        [_slider.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:36],
        [_slider.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-36],
    ]];

    UILabel *note = [UILabel new];
    note.text = @"从屏幕边缘往内数这么远：手势落在这段区域内才算下拉。\n调大 = 更容易触发；调小 = 更靠近边缘才触发。";
    note.numberOfLines = 0;
    note.font = [UIFont systemFontOfSize:12];
    note.textColor = [UIColor secondaryLabelColor];
    note.textAlignment = NSTextAlignmentCenter;
    note.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:note];
    [NSLayoutConstraint activateConstraints:@[
        [note.topAnchor constraintEqualToAnchor:_slider.bottomAnchor constant:18],
        [note.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:36],
        [note.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-36],
    ]];

    [self redrawWithDistance:dist];
}

/// triggerDistance(pt) 按屏高映射回示意图高度。用 844pt（常见 iPhone 屏高）当标尺，
/// 只求相对直观，不追求每台设备精确 1:1。
- (void)redrawWithDistance:(CGFloat)pt {
    CGFloat screenH = _screen.bounds.size.height ?: 400.0;
    CGFloat zoneH = MAX(14.0, MIN(screenH / 2.0, pt / 844.0 * screenH));
    CGRect b = _screen.bounds;
    _topZone.frame = CGRectMake(0, 0, b.size.width, zoneH);
    _bottomZone.frame = CGRectMake(0, b.size.height - zoneH, b.size.width, zoneH);
    _valueLabel.text = [NSString stringWithFormat:@"触发距离：%.0f pt", pt];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self redrawWithDistance:(CGFloat)QPZoneDbl([QPStore shared].doc, @"triggerDistance", 70)];
}

- (void)sliderChanged:(UISlider *)sl {
    // 🔴 不 reloadData / 不重建滑块：只更新数值和色块，否则正被按住的滑块会被销毁。
    [QPStore shared].doc[@"triggerDistance"] = @((NSInteger)sl.value);
    [[QPStore shared] commit];
    [self redrawWithDistance:(CGFloat)sl.value];
}

@end
