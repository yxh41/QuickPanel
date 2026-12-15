#import "QPVolumePanel.h"
#import "QPConfig.h"
#import "QPVolumeTimer.h"

#import <math.h>

/// 面板理想高度：上面三条竖滑块 + 下面两个定时小滑块。
/// 🔴 这只是"想要多高"：真实卡片高度是 `MIN(内容高, 屏高 × maxHeightPercent)`，
///    布局一律按拿到的 `bounds` 自适应（竖条该变矮就变矮），所以调大这里不会把内容顶出卡片。
const CGFloat QPVolumePanelHeight = 292.0;

static const CGFloat QPVolInset   = 16.0;   // 与网格同一套左右边距
static const CGFloat QPVolTopPad  = 14.0;
/// 🔴 0.1.12：两个倒计时行整体**下移 8pt**（用户「倒计时铃声的位置可以下移动一些」）。
///    做法是把底部留白 16→8 让出来，再在「竖条/提示」与第一个倒计时行之间插同样 8pt 的间隔
///    ⇒ `barH` 公式里两项一增一减正好抵消，**三条竖条高度不变**。
static const CGFloat QPVolBotPad  = 8.0;
static const CGFloat QPVolMiniTopGap = 8.0;
static const CGFloat QPVolGap     = 12.0;   // 三条之间的缝
static const CGFloat QPVolCorner  = 26.0;
static const CGFloat QPVolIconPt  = 22.0;
static const CGFloat QPVolMiniH   = 44.0;   // 一个定时行：图标 + 标题 + 细长横条 + 倒计时，**单行**
static const CGFloat QPVolMiniGap = 6.0;
/// 🔴 0.1.13：用户「铃声倒计时下移一点，锁屏倒计时上移一点」——两行**对向靠拢**：
///    第一行 +3pt、第二行 −3pt（缝隙 6pt 收掉一半多），竖条和整块内容的高度都不变。
static const CGFloat QPVolMiniRowOffsets[QPVolumeTimerKindCount] = { 3.0, -3.0 };
/// 步进（分钟）。松手时吸附到它的整数倍。
/// 上限 60 分钟铺在一条 ~150pt 的细条上（≈2.5pt/分钟），1 分钟一档还拖得准；
/// 若上限改回 120，这里再保持 1 就等于 1.2pt 一档 —— 一根手指根本分不出来，那时才该放大步进。
static const double  QPVolMiniStep = 1.0;

#pragma mark - 一条竖滑块

/// 0.1.16：深浅两态**唯一**的墨色出口。
/// 🔴 用动态颜色而不是在初始化时取一次 `traitCollection`：
///    ① 自动档下系统深浅模式切换会自己重画；
///    ② 固定深色档只要把外层 view 的 `overrideUserInterfaceStyle` 设成 Dark，
///       同一个出口自动解析到「深色那一支」，不需要再传一遍模式布尔进来。
/// 🔴 `covered` 指这一块被液面盖住：深色档液面是白的⇒盖住用深墨；
///    自动档浅色界面液面是黑的⇒盖住反而要用白墨。两者各自判自己。
static UIColor *QPVolInk(BOOL covered) {
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
        BOOL dark = (tc.userInterfaceStyle == UIUserInterfaceStyleDark);
        if (covered) {
            return dark ? [UIColor colorWithWhite:0.12 alpha:0.92]
                        : [UIColor colorWithWhite:1.0 alpha:0.95];
        }
        return dark ? [UIColor colorWithWhite:1.0 alpha:0.95]
                    : [UIColor colorWithWhite:0.12 alpha:0.92];
    }];
}

/// 槽底与液面也走同一个两态出口。写死白色就是这次「白底白字」的病根：
/// 薄磨砂在白色 App 页面上接近纯白，白 13% 的槽和白 88% 的液面都看不见。
static UIColor *QPVolTrackColor(void) {
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
        return (tc.userInterfaceStyle == UIUserInterfaceStyleDark)
             ? [UIColor colorWithWhite:1.0 alpha:0.14]
             : [UIColor colorWithWhite:0.0 alpha:0.12];
    }];
}

static UIColor *QPVolFillColor(void) {
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
        return (tc.userInterfaceStyle == UIUserInterfaceStyleDark)
             ? [UIColor colorWithWhite:1.0 alpha:0.90]
             : [UIColor colorWithWhite:0.12 alpha:0.88];
    }];
}

/// 定时行文字（图标/标题/读数）共用的两态淡墨。
static UIColor *QPVolTextColor(double darkAlpha, double lightAlpha) {
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
        return (tc.userInterfaceStyle == UIUserInterfaceStyleDark)
             ? [UIColor colorWithWhite:1.0 alpha:(CGFloat)darkAlpha]
             : [UIColor colorWithWhite:0.0 alpha:(CGFloat)lightAlpha];
    }];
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
        self.backgroundColor = QPVolTrackColor();
        self.layer.cornerRadius = QPVolCorner;
        self.layer.cornerCurve = kCACornerCurveContinuous;
        self.clipsToBounds = YES;

        // 🔴 填充层铺满整个槽、靠 **高度** 表达液面，而不是靠改 frame 的 y。
        //    改 y 会让圆角跟着动（液面顶部出现两个圆角），看起来像两条独立的条叠在一起。
        _fill = [[UIView alloc] initWithFrame:CGRectZero];
        _fill.backgroundColor = QPVolFillColor();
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
        // 🔴 0.1.12：**只留拖动，不要点按改值** —— 用户「不然不小心点到就调整了」。
        //    点一下（没拖）什么都不发生是故意的：值只跟拖动走。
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
    // 🔴 0.1.14：左右侧面板卡片只有 182pt，三条竖条各 42pt —— 固定的 `QPVolCorner=26`
    //    比半宽(21pt)还大，`kCACornerCurveContinuous` 的超椭圆在 42×190 的长窄矩形上
    //    会把下沿拉成水滴尖角（用户截图「变尖了」），宽卡片(100pt)却正常。
    //    ⇒ 半径按实测宽度夹住；窄条再换回标准圆弧（超椭圆在长窄矩形上仍会显尖）。
    CGFloat radius = MIN(QPVolCorner, floor(b.size.width / 2.0) - 1.0);
    self.layer.cornerRadius = MAX(4.0, radius);
    self.layer.cornerCurve = (b.size.width < 70.0)
                           ? kCACornerCurveCircular : kCACornerCurveContinuous;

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

/// 图标和百分比数字：压在液面上时要用与液面相反方向的墨色，否则看不见。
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

/// 🔴 0.1.13：不让 UIControl 自己发 TouchUpInside/TouchUpOutside。
///    0.1.12 撤了 tap 手势后，**纯点按不改值**了，但 UIControl 仍在 touchesEnded 里
///    自己发 TouchUpInside ⇒ `barSettled:` 无条件补写一次 ⇒ 系统音量条照样弹出来
///    （用户「点击不会调节到了，不过音量点击的时候那个系统音量条会弹出来」）。
///    返回 NO 只是关掉 UIControl 的跟踪事件；pan 手势照常收到触摸，
///    写入仍只由 `handlePan:` 显式发的 ValueChanged / TouchUpInside 驱动。
- (BOOL)beginTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    (void)touch; (void)event;
    return NO;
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

@end

#pragma mark - 一个定时小滑块

/// 倒计时/时长文案，`mm:ss`。**唯一真源**：拖动预览、已设定时长、倒计时都读它。
/// 各写一套的下场是「拖动时写 30:00、松手后显示 30 分钟」。
///
/// 🔴 一律补零成两位：`9:5` 和 `09:05` 宽度差近一半，右对齐的数字会左右跳；
///    而 `00:00` 这种形状一眼就知道是"分:秒"，不用再找单位。
static NSString *QPClockText(double minutes) {
    if (!(minutes > 0.0)) minutes = 0.0;       // 连 NaN 一起挡掉（`!(x > 0)` 对 NaN 为真）
    long total = lround(minutes * 60.0);
    if (total < 0) total = 0;
    return [NSString stringWithFormat:@"%02ld:%02ld", total / 60, total % 60];
}

/// 横向定时条的轨道粗细。「细长」= 轨道 20pt，圆角半径取半高（正好是胶囊）。
/// 🔴 0.1.09：用户「下面两个倒计时可以再粗些，还有空间的」—— 粗是**轨道高度**这一条，
///    行高（`QPVolMiniH` 44）和触摸区（`barH` 34）都不动，只把槽画胖一点，
///    所以三条竖条的高度一分不让。圆角半径跟着走（取半高才是胶囊）。
/// 🔴 这一条是**长相**；手指点不点得中是控件高度（`barH` 34pt）那一条的事，两者分开。
static const CGFloat QPVolFillTrackH = 20.0;

/// 控件此刻是不是正被拖着。判据用手势的**实时状态**（可实测），
/// 不用自己维护的布尔 —— 那个一旦漏复位，这条滑块就永久不刷新了。
static BOOL QPVolDragging(UIControl *c) {
    for (UIGestureRecognizer *g in c.gestureRecognizers) {
        if (g.state == UIGestureRecognizerStateBegan ||
            g.state == UIGestureRecognizerStateChanged) return YES;
    }
    return NO;
}

/// 横向的「液面」条：跟上面三条竖条**同一套视觉**（圆角槽 + 液面填充，没有圆点），
/// 只是横过来、做细。定时条和音量条一共四种形状，只有一套画法才不会各长一个样。
///
/// 🔴 不用 `UISlider`：它的可见形状是「细轨道 + 一个圆点」，圆点在这里没人要；
///    而且上面三条竖条那种「整条被填满的液体」UISlider 根本表达不了，两套画法必然长得不一样。
///
/// 🔴 控件自身**比轨道高**：轨道 20pt（0.1.09 加粗），若把 bounds 也做成 20pt，手指几乎点不中、
///    拖两下就滑出手指。触摸区 34pt、轨道居中画在里面，手感按控件算、长相按轨道算。
@interface QPVolFillBar : UIControl
@property (nonatomic) float value;      // 0..1
@property (nonatomic) BOOL readOnly;    // 拖不了（比如静音铃声那条读不到音量层）
@end

@implementation QPVolFillBar {
    UIView *_track;
    UIView *_fill;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _track = [[UIView alloc] initWithFrame:CGRectZero];
        _track.backgroundColor = QPVolTrackColor();
        _track.layer.cornerRadius = QPVolFillTrackH / 2.0;
        _track.layer.cornerCurve = kCACornerCurveContinuous;
        // 填充贴到两端时靠它裁出圆角，否则会露出两个直角、看着像条从槽里溢出来。
        _track.clipsToBounds = YES;
        _track.userInteractionEnabled = NO;
        [self addSubview:_track];

        // 填充：**宽度**表达液面、x 固定 0。改 x 的话左端那两个圆角会跟着走，
        // 看起来像一条独立的小条在槽里滑动，而不是「已经过去的那一截」。
        _fill = [[UIView alloc] initWithFrame:CGRectZero];
        _fill.backgroundColor = QPVolFillColor();
        _fill.userInteractionEnabled = NO;
        [_track addSubview:_fill];

        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc]
                                        initWithTarget:self action:@selector(handlePan:)];
        [self addGestureRecognizer:pan];
        // 🔴 0.1.12：倒计时横条同样**只留拖动**，点一下不改值（防误触）。
    }
    return self;
}

- (void)setValue:(float)value {
    _value = MAX(0.0f, MIN(1.0f, value));
    [self setNeedsLayout];
}

- (void)setReadOnly:(BOOL)readOnly {
    _readOnly = readOnly;
    self.userInteractionEnabled = !readOnly;
    self.alpha = readOnly ? 0.55 : 1.0;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    _track.frame = CGRectMake(0, (b.size.height - QPVolFillTrackH) / 2.0,
                              b.size.width, QPVolFillTrackH);
    CGFloat w = round(b.size.width * _value);
    _fill.hidden = (w < 1.0);       // 0 宽度也会留一条亮边
    _fill.frame = CGRectMake(0, 0, w, QPVolFillTrackH);
}

/// 手指 x 换算成 0..1：**左端 0、右端满**，和竖条「底部 0、顶部满」是同一个直觉。
/// 🔴 整条等比、**不留死区**：留一段「拖到头还是满」的死区，用户会觉得右端那截是坏的。
- (float)valueAtPoint:(CGPoint)p {
    CGFloat w = self.bounds.size.width;
    if (w < 1.0) return 0.0f;
    return MAX(0.0f, MIN(1.0f, p.x / w));
}

/// 🔴 0.1.13：不让 UIControl 自己发 TouchUpInside/TouchUpOutside。
///    0.1.12 撤了 tap 手势后，**纯点按不改值**了，但 UIControl 仍在 touchesEnded 里
///    自己发 TouchUpInside ⇒ `barSettled:` 无条件补写一次 ⇒ 系统音量条照样弹出来
///    （用户「点击不会调节到了，不过音量点击的时候那个系统音量条会弹出来」）。
///    返回 NO 只是关掉 UIControl 的跟踪事件；pan 手势照常收到触摸，
///    写入仍只由 `handlePan:` 显式发的 ValueChanged / TouchUpInside 驱动。
- (BOOL)beginTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    (void)touch; (void)event;
    return NO;
}

- (void)handlePan:(UIPanGestureRecognizer *)g {
    if (self.readOnly) return;
    if (g.state == UIGestureRecognizerStateBegan || g.state == UIGestureRecognizerStateChanged) {
        self.value = [self valueAtPoint:[g locationInView:self]];
        [self sendActionsForControlEvents:UIControlEventValueChanged];
    }
    if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) {
        [self sendActionsForControlEvents:UIControlEventTouchUpInside];   // 松手 ⇒ 由外面真正设定时器
    }
}

@end

/// 「拖动定时」的一行：**单行**排 图标 → 标题 → 细长横条 → 倒计时。
/// 横条是 `QPVolFillBar`（和上面三条竖条同一套视觉），不是 `UISlider`。
@interface QPVolumeMiniRow : UIView
- (instancetype)initWithKind:(QPVolumeTimerKind)kind;
/// 从定时器模块同步（条的位置 + 读数）。面板每 0.5 秒刷一次，也在我自己松手时刷。
- (void)refresh;
@end

@implementation QPVolumeMiniRow {
    QPVolumeTimerKind _kind;
    UIImageView *_icon;
    UILabel *_title;
    UILabel *_detail;
    QPVolFillBar *_bar;
}

- (instancetype)initWithKind:(QPVolumeTimerKind)kind {
    if ((self = [super initWithFrame:CGRectZero])) {
        _kind = kind;
        UIImageSymbolConfiguration *cfg =
            [UIImageSymbolConfiguration configurationWithPointSize:13.0
                                                            weight:UIImageSymbolWeightSemibold];
        _icon = [[UIImageView alloc] initWithFrame:CGRectZero];
        _icon.image = [UIImage systemImageNamed:QPVolumeTimerSymbol(kind) withConfiguration:cfg];
        _icon.tintColor = QPVolTextColor(0.85, 0.75);
        _icon.contentMode = UIViewContentModeScaleAspectFit;
        [self addSubview:_icon];

        _title = [[UILabel alloc] initWithFrame:CGRectZero];
        _title.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
        _title.textColor = QPVolTextColor(0.92, 0.88);
        _title.text = QPVolumeTimerTitle(kind);
        _title.adjustsFontSizeToFitWidth = YES;     // 窄卡片（侧边竖排）上不让它被裁掉
        _title.minimumScaleFactor = 0.8;
        [self addSubview:_title];

        // 倒计时读数：**固定位宽 + 右对齐**。宽度跟着内容变的话，条右端会随时间左右抖，
        // 看起来像条自己变长变短。等宽数字管住"每一位一样宽"，固定位宽管住"整块不挪"。
        _detail = [[UILabel alloc] initWithFrame:CGRectZero];
        // 12pt semibold：`mm:ss` 是这一行里唯一的数字读数，太小会看成装饰。
        _detail.font = [UIFont monospacedDigitSystemFontOfSize:12.0 weight:UIFontWeightSemibold];
        _detail.textColor = QPVolTextColor(0.62, 0.55);
        _detail.textAlignment = NSTextAlignmentRight;
        _detail.adjustsFontSizeToFitWidth = YES;
        _detail.minimumScaleFactor = 0.72;
        [self addSubview:_detail];

        _bar = [[QPVolFillBar alloc] initWithFrame:CGRectZero];
        // 拖动时只改读数（便宜）；松手才真正设定时器 —— 拖过去经过的每一格都起一次
        // 定时器没有任何意义，还会因为频繁写盘 + 频繁 IPC 把面板拖卡。
        [_bar addTarget:self action:@selector(barChanging:) forControlEvents:UIControlEventValueChanged];
        [_bar addTarget:self action:@selector(barSettled:)
         forControlEvents:(UIControlEventTouchUpInside | UIControlEventTouchUpOutside)];
        [self addSubview:_bar];

        [self refresh];
    }
    return self;
}

/// 条上的位置（0..1）→ 分钟。**步长在这里吸附**，松手才生效。
- (double)minutesForValue:(float)v {
    double m = round((double)v * QPVolumeTimerMaxMinutes / QPVolMiniStep) * QPVolMiniStep;
    return MAX(0.0, MIN(QPVolumeTimerMaxMinutes, m));
}

/// 分钟 → 条上的位置。倒过来换算，和 `minutesForValue:` 必须是一对 ——
/// 各写一遍的话「设了 30 分钟，松手后条自己挪到 31」。
- (float)valueForMinutes:(double)m {
    if (QPVolumeTimerMaxMinutes < 0.5) return 0.0f;
    return (float)MAX(0.0, MIN(1.0, m / QPVolumeTimerMaxMinutes));
}

- (void)barChanging:(QPVolFillBar *)bar {
    // 只改字，不设值：拖动过程中显示「你正在选多久」。
    _detail.text = QPClockText([self minutesForValue:bar.value]);
}

- (void)barSettled:(QPVolFillBar *)bar {
    double mins = [self minutesForValue:bar.value];
    bar.value = [self valueForMinutes:mins];      // 视觉吸附。程序性赋值**不**触发 ValueChanged，不会打环。
    BOOL ok = QPVolumeTimerSet(_kind, mins);
    if (!ok) {
        // 🔴 设不上必须当场说：否则条停在一个"看起来已经设好"的位置，
        //    而十分钟后铃声根本没恢复 —— 用户没有任何线索知道哪一步没成。
        QPLog(@"[volume] %@ 设定失败（原因见上一行 [timer] 日志）", QPVolumeTimerTitle(_kind));
        UINotificationFeedbackGenerator *fb = [[UINotificationFeedbackGenerator alloc] init];
        [fb notificationOccurred:UINotificationFeedbackTypeError];
    }
    // 松手后一律按**模块里的真实状态**重画：设定失败时条会自己弹回原位，
    // 而不是留在一个假的"已设定"位置上。
    bar.value = [self valueForMinutes:QPVolumeTimerSetMinutes(_kind)];
    // 这一格是**倒计时**：从"你选的总时长"一格一格往下走。
    _detail.text = QPClockText(QPVolumeTimerRemainingMinutes(_kind));
}

- (void)refresh {
    // 🔴 正拖着这一条就什么都不动：每秒一次的刷新会把用户拖到的位置弹回去，
    //    症状是「拖到一半自己跳一下」。判据用手势的实时状态，不用自己维护的布尔。
    if (QPVolDragging(_bar)) return;

    if (_kind == QPVolumeTimerKindMuteRingtone) {
        // 静音铃声：静音模式能开就够了，不必要求音量层（真静音走的是静音开关，
        // 根本不碰铃声音量）。只有两条路都不通时才置灰。
        // 这里读的是**已缓存**的探测结论，不是每半秒去 dlopen。
        BOOL ok = QPVolumeAvailable() || QPSilentModeAvailable();
        _bar.readOnly = !ok;
        self.alpha = ok ? 1.0 : 0.55;
    }
    // 条摆的是「设了多久」，读数是「还剩多久」—— 两个量，不能互相顶替。
    _bar.value = [self valueForMinutes:QPVolumeTimerSetMinutes(_kind)];
    _detail.text = QPClockText(QPVolumeTimerRemainingMinutes(_kind));

    // 静音真在生效时，图标亮成强调色。🔴 不是装饰：0.0.91 真机上用户设了静音却
    // 「看不出有任何静音的样子」，因为铃声音量最低只到 1/16（6%），看起来只是矮一点。
    // 而 iOS 本身不会因为音量低显示任何静音图标（那是侧边静音拨片的事），
    // 所以这一行必须自己把「正在静音」这件事说出来。
    BOOL running = QPVolumeTimerRemainingMinutes(_kind) > 0.0;
    _icon.tintColor = (_kind == QPVolumeTimerKindMuteRingtone && running)
        ? QPTintForAction(@"volume")
        : QPVolTextColor(0.85, 0.75);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    // 单行：图标 | 标题 | 细长横条 | 倒计时。四段从左往右排，横条吃掉剩下的宽度。
    // 🔴 倒计时那一段是**固定宽**：`mm:ss` 虽然长度恒定，但位宽定死才能和三条竖条一样
    //    在拖动/倒计时之间一动不动；靠内容自适应的话，将来文案一改条右端就跟着挪。
    // `00:00` 五个等宽字符 ≈36pt，48pt 留出余量（再靠 minimumScaleFactor 兜底）。
    // 🔴 0.1.13：左/右侧面板的卡片只有 ~182pt，内区 ~150pt，下面这套固定宽度相加会超过
    //    可用宽度 —— `MAX(56, ...)` 把横条顶到倒计时数字上面，看着就是「滑条变形/叠字」。
    //    ⇒ 窄卡片整套收紧（图标/标题/读数/缝都缩），横条下限也跟着降，保证互不重叠。
    BOOL narrow = (b.size.width < 230.0);
    const CGFloat iconPt  = narrow ? 13.0 : 15.0;
    const CGFloat gap     = narrow ? 5.0  : 7.0;
    const CGFloat titleW  = narrow ? 42.0 : 52.0;    // 4 字标题缩到 10.5pt/字仍够
    const CGFloat detailW = narrow ? 38.0 : 48.0;    // 00:00 等宽 12pt ≈36pt
    const CGFloat barH    = 34.0;    // 横条的**触摸区**；20pt 轨道居中画在里面

    _icon.frame = CGRectMake(0, (b.size.height - iconPt) / 2.0, iconPt, iconPt);
    _title.frame = CGRectMake(iconPt + gap, 0, titleW, b.size.height);

    CGFloat bx = CGRectGetMaxX(_title.frame) + gap;
    CGFloat bw = MAX(narrow ? 24.0 : 56.0, b.size.width - bx - gap - detailW);
    _bar.frame = CGRectMake(bx, (b.size.height - barH) / 2.0, bw, barH);
    _detail.frame = CGRectMake(b.size.width - detailW, 0, detailW, b.size.height);
}

@end

#pragma mark - 整张盘

@implementation QPVolumePanelView {
    /// 0.1.16：整盘背板。固定深色档用 ThickMaterialDark，自动档回到卡片原来的薄磨砂。
    /// 🔴 必须插在 index 0：音量条/定时行都是 subview，背板压上去会把它们盖住。
    UIVisualEffectView *_backdrop;
    BOOL _forceDarkApplied;     // 只是上次应用过的模式缓存（判据一律重读 QPConfig）
    QPVolumeBar *_bars[QPVolumeChannelCount];
    QPVolumeMiniRow *_minis[QPVolumeTimerKindCount];
    UILabel *_hint;
    id<NSObject> _observer;
    NSTimer *_uiTimer;              // 只在面板显示期间跑：倒计时和"该不该还能拖"都靠它
    BOOL _available;
    CFTimeInterval _lastWrite[QPVolumeChannelCount];  // 每条上次写系统的时刻（拖动节流用）
    /// 🔴 0.1.07：每条**上一次看到的系统真值**。轮询只在它变化时才动条 ——
    ///    铃声系统有 1/16 硬下限，用户拖到 3% 时系统存的是 0.0625：
    ///    若每 0.5 秒按真值重画，条会被刷回 6%，而对照对象 Ring 不重读、条停在手指位置。
    ///    -2 = 还没量过（-1 是"读不到"、0 是合法值，不能复用）。
    float _lastRaw[QPVolumeChannelCount];
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = [UIColor clearColor];

        // 🔴 0.1.16：背板先插到最底层（index 0），再挂内容。
        //    固定深色档同时把整个音量盘 override 成 Dark —— 上面那些动态颜色
        //    据此自动解析成白槽/白液面/白字，深浅两态共用一份代码。
        BOOL forceDark = [QPConfig shared].volumePanelForceDark;
        UIBlurEffectStyle style = forceDark ? UIBlurEffectStyleSystemThickMaterialDark
                                            : UIBlurEffectStyleSystemThinMaterial;
        _backdrop = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:style]];
        _backdrop.userInteractionEnabled = NO;   // 触摸穿过背板，归上面的滑块
        _backdrop.hidden = !forceDark;            // 自动档不叠第二层磨砂，沿用卡片那一层
        [self insertSubview:_backdrop atIndex:0];
        self.overrideUserInterfaceStyle = forceDark ? UIUserInterfaceStyleDark
                                                    : UIUserInterfaceStyleUnspecified;
        _forceDarkApplied = forceDark;

        // 第三条 0.0.98 起是屏幕亮度（sun.max.fill），不再是闹钟音量。
        NSArray<NSString *> *symbols = @[ @"speaker.wave.2.fill", @"bell.fill", @"sun.max.fill" ];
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

        for (NSInteger i = 0; i < QPVolumeTimerKindCount; i++) {
            QPVolumeMiniRow *row = [[QPVolumeMiniRow alloc] initWithKind:(QPVolumeTimerKind)i];
            [self addSubview:row];
            _minis[i] = row;
        }

        // 🔴 这里**不做**音量层探测：`AVSystemController` 可能还没加载，探一次要 dlopen，
        //    放在面板窗口初始化上就是「第一次开面板慢半拍」。
        //    探测挪到 `reloadFromSystem`（= 用户真的进音量面板那一刻），一次之后全局缓存。
        _available = NO;
        for (NSInteger i = 0; i < QPVolumeChannelCount; i++) _bars[i].readOnly = YES;
        for (NSInteger i = 0; i < QPVolumeChannelCount; i++) _lastRaw[i] = -2.0f;

        [self startObserving];
    }
    return self;
}

- (void)dealloc {
    QPVolumeUnobserve(_observer);
    [_uiTimer invalidate];          // 面板销毁时 runloop 会 retain timer ⇒ 不主动停就永远跳下去
}

- (void)startObserving {
    [self startUITimer];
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
        // 外部（控制中心/音量键）报的是系统原始值；显示层 0.1.07 起是恒等。
        // 🔴 同步记进 `_lastRaw`：否则轮询会认为"真值变了"，把条再设一遍（白刷一次）。
        s->_lastRaw[c] = v;
        bar.value = QPVolumeDisplayValue(c, v);
    });
}

/// 面板显示期间每 0.5 秒刷一次：两个定时滑块的倒计时在走，静音行还可能因为音量层不可用而变灰。
/// 🔴 只在面板开着时跑 —— 面板收起后这些数字没人看，白起一个 2Hz 的循环等于耗电。
- (void)startUITimer {
    if (_uiTimer) return;
    __weak typeof(self) ws = self;
    _uiTimer = [NSTimer timerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *t) {
        QPVolumePanelView *s = ws;
        if (!s) return;
        [s refreshMiniRows];
    }];
    [[NSRunLoop mainRunLoop] addTimer:_uiTimer forMode:NSRunLoopCommonModes];
}

- (void)stopUITimer {
    if (!_uiTimer) return;
    [_uiTimer invalidate];
    _uiTimer = nil;
}

- (void)stopObserving {
    [self stopUITimer];
    QPVolumeUnobserve(_observer);
    _observer = nil;
}

/// 深色/自动开关每次进面板重读一次（设置页 commit 已让 QPConfig 重载）。
/// 🔴 只在模式**真的变了**才改 effect/style：每次开面板都重新赋 effect 会让磨砂层
///    重绘一次，看起来像卡片闪一下 —— 那会被误认成亮度/频闪问题。
- (void)applyAppearance {
    BOOL forceDark = [QPConfig shared].volumePanelForceDark;
    if (forceDark == _forceDarkApplied) return;
    UIBlurEffectStyle style = forceDark ? UIBlurEffectStyleSystemThickMaterialDark
                                        : UIBlurEffectStyleSystemThinMaterial;
    _backdrop.effect = [UIBlurEffect effectWithStyle:style];
    _backdrop.hidden = !forceDark;                // 自动档不叠第二层磨砂
    self.overrideUserInterfaceStyle = forceDark ? UIUserInterfaceStyleDark
                                                : UIUserInterfaceStyleUnspecified;
    _forceDarkApplied = forceDark;
    QPLog(@"[volume] 盘外观 ⇒ %@（深色底=%d）", forceDark ? @"固定深色" : @"自动", (int)forceDark);
}

- (void)reloadFromSystem {
    // 外观开关排在读数前面：一次进面板就把背板/墨色切到新档，再画数值。
    [self applyAppearance];

    // 探测 + 读数在这里发生（幂等，结果进程内缓存）。
    _available = QPVolumeAvailable();
    // 百分比开关每次进面板读一次：设置页改完不用 respring，下次打开就是新状态。
    // 🔴 这一行必须排在下面 `!_available` 早退**之前**：读不到音量时照样要按开关
    //    决定那三个「--」露不露面，早退之后再设就等于这个开关在这条路上失效。
    BOOL pct = [QPConfig shared].showVolumePercent;
    for (NSInteger i = 0; i < QPVolumeChannelCount; i++) _bars[i].showsPercent = pct;

    // 兜底恢复：构造函数的恢复是延迟几秒跑的，万一用户在启动那一瞬间就开了面板，
    // 读到的会是「关闭」—— 而盘上其实还有个没到点的定时器。幂等，催一次不花钱。
    if (!QPVolumeTimerDidRestore()) QPVolumeTimerRestoreAll();

    _hint.hidden = _available;
    if (!_available) {
        // 🔴 不支持就明说，别让三条拖不动的灰条杵在那里 ——
        //    用户只会觉得"这个功能做坏了"，而真实原因是这台系统上没挑到那把刀（见 qp.log 的选刀行）。
        _hint.text = @"这台系统读不到系统音量（详见 qp.log）";
        // 定时锁屏那行不依赖音量层，照常刷出来（它靠的是锁屏，不是音量）。
        [self refreshMiniRows];
        [self setNeedsLayout];
        return;
    }
    for (NSInteger i = 0; i < QPVolumeChannelCount; i++) {
        float v = QPVolumeGet((QPVolumeChannel)i);
        // 🔴 只读标记跟着**这一次读数**走，不做成一次性的：
        //    写成"读不到就永久只读"，一次偶发失败会让这条滑块在本次进程里再也拖不动。
        _bars[i].readOnly = (v < 0.0f);
        // 读数走同一个出口（0.1.07 起是恒等：显示值就是原始值）。
        // 打开面板读一次是必须的 —— Ring 也是在这个时机读一次 `getVolume:forCategory:`；
        // 之后两边都只由用户拖动 / 系统广播驱动，谁也不反复重读。
        if (v >= 0.0f) {
            _lastRaw[i] = v;
            _bars[i].value = QPVolumeDisplayValue((QPVolumeChannel)i,
                                                   QPVolumeSnap((QPVolumeChannel)i, v));
        }
    }
    [self refreshMiniRows];

    // 🔴 0.1.04 只读诊断：面板打开这一刻，把「我们读到的值 / 换成显示百分比 /
    //   控制中心缓存的 effectiveVolume / 此刻的活动通道」打成一行。
    //   用户拿它跟控制中心条上的数字逐位对，就能定位"不一致"到底差在哪一号量上，
    //   而不是继续在映射曲线上试。不写系统。
    QPVolumeLogSnapshot(@"面板打开");
}

- (void)refreshMiniRows {
    // 兜底催一次到点检查：心跳万一被 runloop 顶掉，面板开着的时候还有这条路
    // （否则会看到「倒计时到了 00:00、铃声却一直不恢复」）。
    QPVolumeTimerPollNow();
    for (NSInteger i = 0; i < QPVolumeTimerKindCount; i++) [_minis[i] refresh];

    // 🔴 三条音量条也要按**系统真值**重读，不能只等那条广播。
    //    症状（0.0.91 真机）：在这里设了「静音铃声」一分钟，日志明明写着
    //    「请求 0.000 | 发出了 | 回读 0.062 ⇒ 已静音」，可屏幕上铃声那条一直不动 ——
    //    用户看到的就是「显示成功，但铃声音量没变化，也没有任何静音的样子」。
    //    病因不在写入，在**视图没跟**：程序写 Ringtone 类时系统那条
    //    `SystemVolumeDidChange` 不一定发得回来，广播不来条就停在旧位置。
    //    所以这里读一次系统真值兜住；正在被拖的那条跳过（否则会跟手指抢位置）。
    if (QPVolumeAvailable()) {
        for (NSInteger i = 0; i < QPVolumeChannelCount; i++) {
            QPVolumeBar *bar = _bars[i];
            if (bar == nil || QPVolDragging(bar)) continue;
            float v = QPVolumeGet((QPVolumeChannel)i);
            if (v < 0.0f) continue;      // 读不到就保留现状，别把条打成 0
            // 🔴 0.1.07：**只有系统真值真的变了才动条**，不是每次重画。
            //    病因：铃声有 1/16 硬下限，用户把条拖到 3% 时系统存的是 0.0625；
            //    旧代码每 0.5 秒按真值重画 ⇒ 条被刷回 6%，而对照对象 Ring 不重读、
            //    条就停在手指位置。用户看到的"还是会有不一致"正是这一下。
            //    判据用"真值变了"（可实测），不是"松手后第几秒"那种要自己维护的状态。
            if (fabsf(v - _lastRaw[i]) < 1e-4f) continue;
            _lastRaw[i] = v;
            bar.value = QPVolumeDisplayValue((QPVolumeChannel)i, v);
        }
    }
}

/// 拖动写系统的最小间隔（秒）。`handlePan:` 的 Changed 一秒来几十次，
/// 每次都 `QPVolumeSet` = 几十次同步 IPC 到 mediaserverd ⇒ 用户感到"拖着卡"。
/// 80ms 相当于每秒最多 12 次，UI 仍每帧跟手（value 在 handlePan 里已更新），
/// 只是把"写系统"降频。最后那一下由 `barSettled:` 无条件补写，不会丢最终值。
static const CFTimeInterval QPVolWriteInterval = 0.08;

- (void)barChanged:(QPVolumeBar *)bar {
    QPVolumeChannel c = (QPVolumeChannel)bar.tag;
    // 🔴 0.1.03：bar.value 是「控制中心口径」的显示值，写系统前必须换回原始值。
    //   铃声显示 0 ⇒ 原始 1/16：直接写系统下限，不再写 0 被弹回 6%。
    float rawTarget = QPVolumeSnap(c, QPVolumeTargetValue(c, bar.value));

    // 🔴 0.1.08：静音同步**不放这里**（0.1.05~0.1.07 放在这里，是"每帧写一次静音"的放大器）。
    //    `handlePan:` 的 Changed 一秒几十次 ⇒ 跨到底部那条线时每次都试着写 `setRingerMuted:`，
    //    系统每写一次就弹一次「静音模式」提示。现在只在 `barSettled:`（松手）判一次：
    //    拖动过程中条正常跟手，松手才真的静音/复原 —— 跟 Ring 一样只在"0 的两端"各响一次。
    // 🔴 0.1.15：亮度**不节流**。ReachDeck 源码 `rbBrightnessChanged:` 每次 touch move
    //    都直接 `rbq_brightnessSet`（每秒几十次），所以持续滑动跟 CC 一样顺。
    //    我们 0.1.04 起给三条通道统一套了 80ms 节流（每秒最多 12 次）⇒ 亮度按 12 级台阶跳，
    //    用户看到的就是「轻微频闪/一顿一顿」。音量/铃声保留节流（那是 mediaserverd IPC，
    //    一秒几十次会拖慢整个 SpringBoard），只有亮度这条走 BKS 本地调用，可以每次都写。
    if (c == QPVolumeChannelBrightness) {
        QPVolumeSet(c, rawTarget);
        return;
    }
    CFTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
    if (now - _lastWrite[c] < QPVolWriteInterval) return;   // 节流：只让 UI 跟手，不写系统
    _lastWrite[c] = now;
    QPVolumeSet(c, rawTarget);
}

- (void)barSettled:(QPVolumeBar *)bar {
    QPVolumeChannel c = (QPVolumeChannel)bar.tag;
    // 🔴 松手无条件补写最终值：节流把最后 80ms 内的 ValueChanged 跳过了，
    //    不补写就会停在倒数第二次的位置（"松手跳回去"的另一种成因）。
    float rawTarget = QPVolumeSnap(c, QPVolumeTargetValue(c, bar.value));
    QPVolumeSet(c, rawTarget);
    _lastWrite[c] = 0;   // 复位：下次按下第一下就能立刻写

    // 🔴 0.1.08：这是静音同步的**唯一时机**（拖动路径已移除）。
    //    按松手时的最终位置判一次：拖到底 ⇒ 真静音，从底部拖离 ⇒ 复原响铃。
    //    系统每次真写 `setRingerMuted:` 都会弹一次「静音模式」提示，
    //    所以这里必须"一次翻转一次写"，靠 `QPRingtoneSliderMuteSync` 内部的接管标记幂等。
    if (c == QPVolumeChannelRingtone) QPRingtoneSliderMuteSync(bar.value <= 0.001f);

    float real = QPVolumeGet(c);
    if (real < 0.0f) return;                 // 读不到就不动，别把用户的拖动抹掉
    _lastRaw[c] = real;                      // 记下系统真值 ⇒ 轮询别再来"纠正"一次
    float realDisplay = QPVolumeDisplayValue(c, real);
    // 🔴 0.1.07：**底带例外**。铃声 0~1/16 被系统一律压到 1/16，这时让条停在用户按的位置
    //    （对照对象 Ring 就是这么做的：拖完不重读）；带外仍然按真值纠正，不替系统说谎。
    float floorV = QPVolumeRingtoneFloorValue();
    BOOL inFloorBand = (c == QPVolumeChannelRingtone)
                    && (real <= floorV + 1e-4f)
                    && (bar.value <= floorV + 1e-4f);
    if (inFloorBand) {
        if (fabsf(realDisplay - bar.value) > 0.01f) {
            QPLog(@"[volume] %@ 在底带：条停在 %.2f，系统存 %.3f ⇒ 不拽回（跟 Ring 一致）",
                  QPVolumeChannelTitle(c), bar.value, real);
        }
    } else if (fabsf(realDisplay - bar.value) > 0.01f) {
        // 带外写出去但系统没照做 ⇒ 滑块按真值回读，不能替系统说谎。
        QPLog(@"[volume] %@ 显示 %.2f 写入原始 %.3f 回读原始 %.3f ⇒ 滑块按真值回读",
              QPVolumeChannelTitle(c), bar.value, rawTarget, real);
        bar.value = realDisplay;
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    _backdrop.frame = b;        // 跟随卡片内容矩形；圆角由外层 card 的 clipsToBounds 裁出
    // 下面两个定时小滑块是固定高度（它们不是一个能被压扁的东西：滑块太矮就拖不准），
    // 所以反过来让**竖条**吃掉剩下的空间。竖条变矮只是好看不好看，滑块变矮就没法用了。
    CGFloat minisH = QPVolMiniH * (CGFloat)QPVolumeTimerKindCount
                   + QPVolMiniGap * (CGFloat)(QPVolumeTimerKindCount - 1);
    CGFloat hintH = _hint.hidden ? 0.0 : 22.0;
    // 🔴 0.1.12：`-QPVolMiniTopGap` 减掉的是「倒计时两行下移那 8pt」，跟 `QPVolBotPad` 的 16→8 抵消
    //    ⇒ 竖条高度和原来一模一样，只有倒计时两行真的往下走。
    CGFloat barH = MAX(40.0, b.size.height - QPVolTopPad - QPVolBotPad - minisH - hintH
                              - QPVolMiniTopGap);

    CGFloat totalW = b.size.width - QPVolInset * 2 - QPVolGap * (QPVolumeChannelCount - 1);
    CGFloat barW = MAX(24.0, totalW / (CGFloat)QPVolumeChannelCount);
    CGFloat y = QPVolTopPad;
    for (NSInteger i = 0; i < QPVolumeChannelCount; i++) {
        _bars[i].frame = CGRectMake(QPVolInset + (barW + QPVolGap) * (CGFloat)i, y, barW, barH);
    }
    y += barH;
    if (!_hint.hidden) {
        _hint.frame = CGRectMake(QPVolInset, y + 1.0, b.size.width - QPVolInset * 2, 20.0);
        y += hintH;
    }
    y += QPVolMiniTopGap;      // 0.1.12：两个倒计时行整体下移
    CGFloat miniW = MAX(0.0, b.size.width - QPVolInset * 2);
    for (NSInteger i = 0; i < QPVolumeTimerKindCount; i++) {
        // 0.1.13：两行各自相对 0.1.12 的位置对向挪（铃声↓3pt、锁屏↑3pt）。
        CGFloat rowY = y + (CGFloat)i * (QPVolMiniH + QPVolMiniGap)
                         + QPVolMiniRowOffsets[i];
        _minis[i].frame = CGRectMake(QPVolInset, rowY, miniW, QPVolMiniH);
    }
}

@end
