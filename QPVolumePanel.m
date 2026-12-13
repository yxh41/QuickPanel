#import "QPVolumePanel.h"
#import "QPConfig.h"

#import <math.h>

const CGFloat QPVolumePanelHeight = 268.0;

static const CGFloat QPVolInset   = 16.0;   // 与网格同一套左右边距
static const CGFloat QPVolTopPad  = 14.0;
static const CGFloat QPVolBotPad  = 16.0;
static const CGFloat QPVolGap     = 12.0;   // 三条之间的缝
static const CGFloat QPVolCorner  = 26.0;
static const CGFloat QPVolIconPt  = 22.0;

#pragma mark - 一条竖滑块

/// 压在白色液面上就必须是深色，否则白底白字看不见。
/// 图标和百分比数字共用这一个出口 —— 两处各写一套，迟早一处改了另一处没改。
static UIColor *QPVolInk(BOOL covered) {
    return covered ? [UIColor colorWithWhite:0.12 alpha:0.92]
                   : [UIColor colorWithWhite:1.0 alpha:0.95];
}

/// 竖着的「液面」滑块：圆角槽 + 从底部往上填的白面 + 底部一个图标（其上方是百分比）。
///
/// 🔴 为什么不用转 90° 的 `UISlider`：它的可见形状是「细轨道 + 一个圆钮」，
///    跟参考图那种整条被填满的液体条完全不是一个东西；而且旋转之后
///    frame/bounds 互换，布局要按"长边是 bounds.width"另写一套，反而更绕。
///    自己画一个 UIControl，`value` 一个属性、一次 pan 换算，逻辑一共几十行。
@interface QPVolumeBar : UIControl
@property (nonatomic) float value;                 // 0..1
@property (nonatomic, copy) NSString *symbolName;  // 底部图标
@property (nonatomic) BOOL readOnly;               // 读不到系统音量时置 YES：不给拖
@property (nonatomic) BOOL showsPercent;           // 要不要显示百分比数字
- (instancetype)initWithSymbol:(NSString *)symbol;
@end

@implementation QPVolumeBar {
    UIView *_fill;
    UIImageView *_icon;
    UILabel *_pct;
}

- (instancetype)initWithSymbol:(NSString *)symbol {
    if ((self = [super initWithFrame:CGRectZero])) {
        self.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.13];
        self.layer.cornerRadius = QPVolCorner;
        self.layer.cornerCurve = kCACornerCurveContinuous;
        self.clipsToBounds = YES;

        // 🔴 填充层铺满整个槽、靠 **高度** 表达液面，而不是靠改 frame 的 y。
        //    改 y 会让圆角跟着动（液面顶部出现两个圆角），看起来像两条独立的条叠在一起。
        _fill = [[UIView alloc] initWithFrame:CGRectZero];
        _fill.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.88];
        _fill.userInteractionEnabled = NO;
        [self addSubview:_fill];

        _icon = [[UIImageView alloc] initWithFrame:CGRectZero];
        _icon.contentMode = UIViewContentModeScaleAspectFit;
        _icon.userInteractionEnabled = NO;
        [self addSubview:_icon];

        // 百分比数字：压在图标**上方**（图标已经占掉槽底那 18pt，只有上面还有位置）。
        // 🔴 等宽数字：拖动时 "9%" → "10% → 100%" 宽度会变，普通字体下居中会左右抖，
        //    看起来像条在晃。等宽数字每一位一样宽，跳动只发生在位数变化那一刻。
        _pct = [[UILabel alloc] initWithFrame:CGRectZero];
        _pct.font = [UIFont monospacedDigitSystemFontOfSize:12.0 weight:UIFontWeightSemibold];
        _pct.textAlignment = NSTextAlignmentCenter;
        _pct.userInteractionEnabled = NO;
        _pct.adjustsFontSizeToFitWidth = YES;   // 槽特别窄时缩字，别被裁成 "10…"
        _pct.minimumScaleFactor = 0.75;
        [self addSubview:_pct];
        [self refreshPctText];

        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc]
                                        initWithTarget:self action:@selector(handlePan:)];
        [self addGestureRecognizer:pan];
        // 点一下也要能设：只有 pan 的话"点在中段"什么都不发生，用户会以为条坏了。
        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
                                        initWithTarget:self action:@selector(handleTap:)];
        [self addGestureRecognizer:tap];
    }
    return self;
}

- (void)setSymbolName:(NSString *)symbolName {
    _symbolName = [symbolName copy];
    UIImageSymbolConfiguration *cfg =
        [UIImageSymbolConfiguration configurationWithPointSize:QPVolIconPt
                                                        weight:UIImageSymbolWeightSemibold];
    _icon.image = [UIImage systemImageNamed:symbolName withConfiguration:cfg] ?:
                  [UIImage systemImageNamed:@"speaker.fill" withConfiguration:cfg];
    [self setNeedsLayout];
}

- (void)setValue:(float)value {
    _value = MAX(0.0f, MIN(1.0f, value));
    [self setNeedsLayout];
    [self updateInkTint];
    [self refreshPctText];
}

- (void)setShowsPercent:(BOOL)showsPercent {
    _showsPercent = showsPercent;
    [self refreshPctText];
    [self setNeedsLayout];      // 不留空档：隐藏时那一段也不占位（布局里跟着 hidden 走）
}

/// 百分比文本。三种状态各有各的说法，不许混：
///   不显示（开关关了） ⇒ 整个藏起来
///   读不到           ⇒ 「--」，**不是** 0%（否则「没读到」和「真静音」变成同一个数）
///   正常             ⇒ 四舍五入到整数百分比
- (void)refreshPctText {
    if (!_showsPercent) {
        _pct.hidden = YES;
        return;
    }
    _pct.hidden = NO;
    _pct.text = _readOnly ? @"--"
                          : [NSString stringWithFormat:@"%d%%", (int)lroundf(_value * 100.0f)];
}

- (void)setReadOnly:(BOOL)readOnly {
    _readOnly = readOnly;
    self.userInteractionEnabled = !readOnly;
    self.alpha = readOnly ? 0.55 : 1.0;
    [self refreshPctText];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    CGFloat fillH = round(b.size.height * _value);
    // 只有真的 > 0 才画，否则会留下一条 0.5pt 的亮边（0 高度的视图仍可能渲染边框）
    _fill.hidden = (fillH < 1.0);
    _fill.frame = CGRectMake(0, b.size.height - fillH, b.size.width, fillH);

    CGSize icon = CGSizeMake(QPVolIconPt + 8.0, QPVolIconPt + 8.0);
    _icon.frame = CGRectMake((b.size.width - icon.width) / 2.0,
                             b.size.height - icon.height - 18.0,
                             icon.width, icon.height);

    // 百分比在图标**上方**：槽底那 18pt + 图标本身已经占满了下半截。
    const CGFloat pctH = 15.0;
    _pct.frame = CGRectMake(0, _icon.frame.origin.y - 3.0 - pctH, b.size.width, pctH);
    [self updateInkTint];
}

/// 图标和百分比数字：压在白色液面上时必须是深色，否则白底白字看不见。
/// 🔴 判据用"液面是不是盖过这一块的底边"，不是"value 大于某个魔数" ——
///    魔数一改语序就错，而这条几何判据跟着布局走，不会漂。
///    两者**各自判自己**：液面正好夹在图标和数字之间时，本来就该一个深一个浅。
- (void)updateInkTint {
    CGFloat line = _fill.frame.origin.y;
    _icon.tintColor = QPVolInk(line <= CGRectGetMaxY(_icon.frame));
    _pct.textColor = QPVolInk(line <= CGRectGetMaxY(_pct.frame));
}

/// 把手指的 y 换算成 0..1。**顶部是 1、底部是 0**（液体越高越响）。
- (float)valueAtPoint:(CGPoint)p {
    CGFloat h = self.bounds.size.height;
    if (h < 1.0) return 0.0f;
    // 🔴 整条等比，**不留死区**：留一段"拖到头还是 1"的死区，用户会觉得上面那截条是坏的。
    //    位置 → 值就是一条直线，顶=1 底=0，手指在哪液面就在哪。
    CGFloat v = (h - p.y) / h;
    return MAX(0.0f, MIN(1.0f, v));
}

- (void)handlePan:(UIPanGestureRecognizer *)g {
    if (self.readOnly) return;
    if (g.state == UIGestureRecognizerStateBegan || g.state == UIGestureRecognizerStateChanged) {
        self.value = [self valueAtPoint:[g locationInView:self]];
        [self sendActionsForControlEvents:UIControlEventValueChanged];
    }
    if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) {
        [self sendActionsForControlEvents:UIControlEventTouchUpInside];   // 松手 ⇒ 由外面回读校验
    }
}

- (void)handleTap:(UITapGestureRecognizer *)g {
    if (self.readOnly) return;
    if (g.state != UIGestureRecognizerStateEnded) return;
    self.value = [self valueAtPoint:[g locationInView:self]];
    [self sendActionsForControlEvents:UIControlEventValueChanged];
    [self sendActionsForControlEvents:UIControlEventTouchUpInside];
}

@end

#pragma mark - 整张盘

@implementation QPVolumePanelView {
    QPVolumeBar *_bars[QPVolumeChannelCount];
    UILabel *_hint;
    id<NSObject> _observer;
    BOOL _available;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = [UIColor clearColor];

        NSArray<NSString *> *symbols = @[ @"speaker.wave.2.fill", @"bell.fill", @"alarm.fill" ];
        for (NSInteger i = 0; i < QPVolumeChannelCount; i++) {
            QPVolumeBar *bar = [[QPVolumeBar alloc] initWithSymbol:symbols[(NSUInteger)i]];
            bar.symbolName = symbols[(NSUInteger)i];
            bar.tag = i;
            [bar addTarget:self action:@selector(barChanged:)
          forControlEvents:UIControlEventValueChanged];
            // 松手才回读一次：拖动过程中每次都读回来是白花几百次 IPC，
            // 而"写出去 ≠ 系统照做"这件事只有在松手时确认才有意义。
            [bar addTarget:self action:@selector(barSettled:)
          forControlEvents:UIControlEventTouchUpInside];
            [self addSubview:bar];
            _bars[i] = bar;
        }

        _hint = [[UILabel alloc] initWithFrame:CGRectZero];
        _hint.font = [UIFont systemFontOfSize:11.0];
        _hint.textColor = [UIColor secondaryLabelColor];
        _hint.textAlignment = NSTextAlignmentCenter;
        _hint.numberOfLines = 2;
        _hint.hidden = YES;
        [self addSubview:_hint];

        // 🔴 这里**不做**音量层探测：`AVSystemController` 可能还没加载，探一次要 dlopen，
        //    放在面板窗口初始化上就是「第一次开面板慢半拍」。
        //    探测挪到 `reloadFromSystem`（= 用户真的进音量面板那一刻），一次之后全局缓存。
        _available = NO;
        for (NSInteger i = 0; i < QPVolumeChannelCount; i++) _bars[i].readOnly = YES;

        [self startObserving];
    }
    return self;
}

- (void)dealloc {
    QPVolumeUnobserve(_observer);
}

- (void)startObserving {
    if (_observer) return;          // 幂等：每次进面板都调，不能越挂越多
    // 外部变化（音量键 / 控制中心 / 别的 App）要跟着动，
    // 否则滑块显示的是「打开那一刻」的旧值，而用户刚在面板外调过。
    __weak typeof(self) ws = self;
    _observer = QPVolumeObserve(^(QPVolumeChannel c, float v) {
        QPVolumePanelView *s = ws;
        if (!s) return;
        QPVolumeBar *bar = s->_bars[c];
        if (bar == nil) return;
        // 正拖着这一条时别被回声顶回去：通知是我们刚写出去引起的。
        // 判据用**手势当前状态**（可实测），不用一个要自己维护生命周期的布尔。
        for (UIGestureRecognizer *g in bar.gestureRecognizers) {
            if (g.state == UIGestureRecognizerStateBegan ||
                g.state == UIGestureRecognizerStateChanged) return;
        }
        bar.value = v;
    });
}

- (void)stopObserving {
    QPVolumeUnobserve(_observer);
    _observer = nil;
}

- (void)reloadFromSystem {
    // 探测 + 读数在这里发生（幂等，结果进程内缓存）。
    _available = QPVolumeAvailable();
    // 百分比开关每次进面板读一次：设置页改完不用 respring，下次打开就是新状态。
    // 🔴 这一行必须排在下面 `!_available` 早退**之前**：读不到音量时照样要按开关
    //    决定那三个「--」露不露面，早退之后再设就等于这个开关在这条路上失效。
    BOOL pct = [QPConfig shared].showVolumePercent;
    for (NSInteger i = 0; i < QPVolumeChannelCount; i++) _bars[i].showsPercent = pct;
    _hint.hidden = _available;
    if (!_available) {
        // 🔴 不支持就明说，别让三条拖不动的灰条杵在那里 ——
        //    用户只会觉得"这个功能做坏了"，而真实原因是这台系统上没挑到那把刀（见 qp.log 的选刀行）。
        _hint.text = @"这台系统读不到系统音量（详见 qp.log）";
        [self setNeedsLayout];
        return;
    }
    for (NSInteger i = 0; i < QPVolumeChannelCount; i++) {
        float v = QPVolumeGet((QPVolumeChannel)i);
        // 🔴 只读标记跟着**这一次读数**走，不做成一次性的：
        //    写成"读不到就永久只读"，一次偶发失败会让这条滑块在本次进程里再也拖不动。
        _bars[i].readOnly = (v < 0.0f);
        if (v >= 0.0f) _bars[i].value = v;
    }
}

- (void)barChanged:(QPVolumeBar *)bar {
    QPVolumeChannel c = (QPVolumeChannel)bar.tag;
    QPVolumeSet(c, bar.value);
}

- (void)barSettled:(QPVolumeBar *)bar {
    QPVolumeChannel c = (QPVolumeChannel)bar.tag;
    float real = QPVolumeGet(c);
    if (real < 0.0f) return;                 // 读不到就不动，别把用户的拖动抹掉
    if (fabsf(real - bar.value) > 0.01f) {
        // 写出去但系统没照做 ⇒ 滑块必须显示**真实值**，不能让界面替系统说谎。
        QPLog(@"[volume] %@ 写入 %.2f 但系统只有 %.2f ⇒ 滑块回读值",
              QPVolumeChannelTitle(c), bar.value, real);
        bar.value = real;
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    CGFloat barH = b.size.height - QPVolTopPad - QPVolBotPad - (_hint.hidden ? 0 : 22.0);
    CGFloat totalW = b.size.width - QPVolInset * 2 - QPVolGap * (QPVolumeChannelCount - 1);
    CGFloat barW = MAX(24.0, totalW / (CGFloat)QPVolumeChannelCount);
    CGFloat y = QPVolTopPad;
    for (NSInteger i = 0; i < QPVolumeChannelCount; i++) {
        _bars[i].frame = CGRectMake(QPVolInset + (barW + QPVolGap) * (CGFloat)i, y, barW, barH);
    }
    if (!_hint.hidden) {
        _hint.frame = CGRectMake(QPVolInset, CGRectGetMaxY(_bars[0].frame) + 2.0,
                                 b.size.width - QPVolInset * 2, 20.0);
    }
}

@end
