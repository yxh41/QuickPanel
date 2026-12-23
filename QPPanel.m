#import "QPPanel.h"
#import <objc/message.h>   // objc_msgSend 显式声明（C99 不允许隐式函数声明）
#import "QPAction.h"
#import "QPStore.h"
#import "QPSettings.h"
#import "QPAppIcon.h"
#import "QPVolumePanel.h"
#import <QuartzCore/QuartzCore.h>   // CAKeyframeAnimation（拒绝反馈的抖动），别指望 UIKit 顺手带进来
#import <math.h>                    // pow / cos / M_PI（果冻关键帧的衰减与相位）

static const CGFloat QPTileHeight = 78.0;
static const CGFloat QPGap        = 10.0;
static const CGFloat QPInset      = 14.0;
/// 0.1.29：一格最少要有这么宽。列数可容纳量按它反推，`QPTileSizeForWidth` 也用它兜底 ——
/// 两处各写一个 44，很容易「算列数时按 44、画格子时按别的数」，最后一格又会被裁。
static const CGFloat QPTileMinWidth = 44.0;
/// 子菜单返回条的高度。只在「进了子菜单」时占位 —— 根层不占，卡片不多出一块空白。
/// 44 而不是 38：返回键是个 30pt 的圆，上下各留 7pt 呼吸位，挤在 38 里会贴到卡片边。
static const CGFloat QPMenuHeaderHeight = 44.0;
/// 返回圆按钮的直径。**布局和圆角都用它**，各写一个数就会「改了大小、圆角没跟着变」。
static const CGFloat QPMenuBackSize = 30.0;
/// 0.1.26 分页：页码点占的高度。**只在多于一页时留出来** —— 只有一页时整条隐藏，
/// 卡片高度、内区高度都跟没分页时一模一样（不留一块空）。
static const CGFloat QPDotsHeight = 18.0;
/// 0.1.26 分页：判「这一下归翻页还是归收起」的主轴比。
/// 🔴 不能让两个轴「谁速度大谁赢」——拇指往左滑天然带一点向下的弧线，
///    1:1 判会让想翻页的那一下变成拖走卡片。水平要明显占优才算翻页。
static const CGFloat QPPageAxisRatio = 1.3;

#pragma mark - 弹出动画档位

// 「q 弹」不是靠加大时长做出来的，是靠 **阻尼比 < 1 的过冲**：
// UIView 的 spring 动画 damping 越小过冲越大 —— 0.90 几乎不弹，0.66 弹一下，0.44 明显回弹两下。
// 再叠加一个「起点缩小 + 从下方上移」，放大视觉上的张力。
//
// 🔴 果冻（jelly*）**不走这条 spring 路**：spring 只能从起点一次过冲到终点，而且是等比缩放。
//    果冻的肉感来自「压扁 ↔ 伸长」的**非等比形变** + 多拍衰减振荡，这两件事
//    `usingSpringWithDamping:` 都表达不了（把 damping 调小只是让等比缩放过冲得更夸张，
//    看着像橡皮球，不像果冻）。果冻走 `animateKeyframesWithDuration:`，见 QPJellyFrame。
typedef NS_ENUM(NSInteger, QPJellyKind) {
    QPJellyNone = 0,
    QPJellySoft,      // 竖向颤三下，幅度 7.5%，慢 —— 布丁
    QPJellyHard,      // 竖向颤两下，幅度 12.5%，快 —— 橡皮糖
    QPJellyWobble,    // 横向颤三下，幅度 6%，中速 —— 左右晃
};

/// 一档果冻的参数。三档必须在**肉眼上两两可分**，否则就是三个假选项。
typedef struct {
    CGFloat amp;         // 主轴形变振幅（0.075 = 7.5%）
    int     beats;       // 完整振荡周期数；每半个周期一帧 ⇒ 帧数 = beats*2 + 1
    double  minDuration; // 这一档自己的时长下限（秒）：颤 3 拍就不能只给 0.2s
    BOOL    axisX;       // YES = 横向主导；NO = 竖向主导（压扁）
} QPJellySpec;

static QPJellySpec QPJellySpecFor(QPJellyKind k) {
    switch (k) {
        case QPJellySoft:   return (QPJellySpec){ 0.075, 3, 0.42, NO  };
        case QPJellyHard:   return (QPJellySpec){ 0.125, 2, 0.36, NO  };
        case QPJellyWobble: return (QPJellySpec){ 0.060, 3, 0.40, YES };
        default:            return (QPJellySpec){ 0.0,   0, 0.00, NO  };
    }
}

typedef struct {
    CGFloat     damping;     // 阻尼比：1.0 = 不过冲
    CGFloat     velocity;    // 初始速度（1.0 ≈ 一拍到位）
    CGFloat     scaleFrom;   // 起点缩放
    CGFloat     shiftFrom;   // 起点下移 pt
    double      duration;    // 秒；<=0 表示不做动画
    QPJellyKind jelly;       // 非 None 时上面四个 spring 参数里只有 shiftFrom 还会被用到
} QPPopSpec;

static QPPopSpec QPPopSpecMake(NSString *style, double duration) {
    QPPopSpec s = { 0.66, 1.0, 0.92, 66.0, duration, QPJellyNone };   // bouncy（默认）
    if ([style isEqualToString:@"none"]) {
        s.damping = 1.0; s.velocity = 0; s.scaleFrom = 1.0; s.shiftFrom = 0; s.duration = 0;
    } else if ([style isEqualToString:@"soft"]) {
        s.damping = 0.90; s.velocity = 0.4;                        // 稳，几乎不回弹
    } else if ([style isEqualToString:@"elastic"]) {
        s.damping = 0.44; s.velocity = 1.8; s.scaleFrom = 0.84; s.shiftFrom = 56.0;
    } else if ([style isEqualToString:@"jelly"]) {
        s.jelly = QPJellySoft;
    } else if ([style isEqualToString:@"jellyhard"]) {
        s.jelly = QPJellyHard;
    } else if ([style isEqualToString:@"jellywob"]) {
        s.jelly = QPJellyWobble;
    }
    // 🔴 时长太短会把回弹「压掉」：0.15s 的弹性动画看起来和 soft 没区别。
    //    弹性/回弹档强制给到 0.30s 以上，否则这个开关等于没效果。
    if (s.duration > 0 && s.duration < 0.30) s.duration = 0.30;
    // 果冻同理，只是各档下限不同（颤 3 拍就不能只给 0.2s）。
    // 🔴 只抬下限、**不乘任何系数**：滑块上写着 0.40s，动画就该是 0.40s。
    //    我第一版给果冻乘了 1.0~1.3 的时长系数，结果「显示 0.40、实际跑 0.52」——
    //    这正是「提示语与判定不同源」，跟 v0.0.78 那个副标题说谎是同一个病。
    if (s.jelly != QPJellyNone) {
        double floor = QPJellySpecFor(s.jelly).minDuration;
        if (s.duration < floor) s.duration = floor;
    }
    return s;
}

/// 面板从哪一侧滑出去。方向必须跟锚点一致，否则「从状态栏出来」的卡片却往上收/往下滑，
/// 看着像另一块东西飞过去。
static CGPoint QPAnchorOffset(QPAnchor a, CGFloat dist) {
    switch (a) {
        case QPAnchorTop:   return CGPointMake(0, -dist);
        case QPAnchorLeft:  return CGPointMake(-dist, 0);
        case QPAnchorRight: return CGPointMake(dist, 0);
        default:            return CGPointMake(0, dist);
    }
}

/// UIView 的 transform 绕 anchorPoint（这里是中心）作用：
/// 先缩放再平移 ⇒ 位移量不会被缩放系数吃掉（反过来 66pt 会被缩成 66*0.86）。
static CGAffineTransform QPPopStartTransform(QPPopSpec s, QPAnchor a) {
    CGPoint o = QPAnchorOffset(a, s.shiftFrom);
    return CGAffineTransformConcat(CGAffineTransformMakeScale(s.scaleFrom, s.scaleFrom),
                                   CGAffineTransformMakeTranslation(o.x, o.y));
}

/// 果冻第 idx 帧的变换。idx 从 0 到 beats*2，**最后一帧必须正好是 identity** ——
/// keyframe 动画的收尾值会成为 model value，收在 identity 才能让 dismiss 读到干净的 tx/ty。
///
/// 🔴 面积守恒取「部分折算」而不是 `sx = 1/sy`：卡片宽 358pt（屏宽 390pt），
///    真按面积守恒，压 12.5% 时横向要涨 14% ⇒ 两侧各溢出屏幕 20pt 以上。
///    这里按 45% 折算，压 12.5% 只涨 5.6%（358→378），留在屏幕里。
static CGAffineTransform QPJellyFrame(QPPopSpec spec, QPAnchor anchor, int idx) {
    QPJellySpec js = QPJellySpecFor(spec.jelly);
    int n = (js.beats > 0) ? js.beats * 2 : 1;
    double t = (double)idx / (double)n;
    // 振幅衰减用 1.6 次幂：前两拍最明显，最后一拍刚好归零（不会「颤完了还带个尾巴」）。
    double decay = pow(1.0 - t, 1.6);
    // 相位从 cos(0)=1 起 ⇒ 第 0 帧就是**压扁**状态，正好是「果冻落地那一瞬」。
    double wave = cos(M_PI * 2.0 * js.beats * t);
    CGFloat amp = (CGFloat)(js.amp * wave * decay);

    CGFloat sx, sy;
    if (js.axisX) {
        sx = 1.0 - amp;               // 横向主导：左右颤
        sy = 1.0 + amp * 0.40;        // 竖向反向一点，才有「被拽长」的感觉
    } else {
        sy = 1.0 - amp;               // 竖向主导：压扁
        sx = 1.0 + amp * 0.45;        // 横向跟着胀，但不按面积守恒（会溢出屏幕）
    }
    // 位移跟形变共用一条衰减：收起时「从锚点方向弹出来」这件事才不会跟果冻打架。
    CGFloat move = spec.shiftFrom * (CGFloat)pow(1.0 - t, 1.8);
    CGPoint o = QPAnchorOffset(anchor, move);
    return CGAffineTransformConcat(CGAffineTransformMakeScale(sx, sy),
                                   CGAffineTransformMakeTranslation(o.x, o.y));
}

// 退出位移不再单独给常量函数：它必须叠在「手指已经拖出去的那段」上，
// 见 `dismissAnimatedWithCompletion:`。

static BOOL QPAnchorIsSide(QPAnchor a) {
    return a == QPAnchorLeft || a == QPAnchorRight;
}

static NSString *QPAnchorName(QPAnchor a) {
    switch (a) {
        case QPAnchorTop:    return @"top";
        case QPAnchorLeft:   return @"left";
        case QPAnchorRight:  return @"right";
        case QPAnchorBottom: return @"bottom";
        default:             return @"auto";
    }
}

/// 显式指定的锚点 > 配置里的 `anchorMode`；配置也是 auto 就落到 bottom。
/// 🔴 顺序不能反：用户在 Actra 里明确选了「从状态栏弹出」，配置里那句 auto 没有理由推翻它。
static QPAnchor QPResolveAnchor(QPAnchor requested, QPConfig *c) {
    if (requested != QPAnchorAuto) return requested;
    NSString *m = c.effectiveAnchorMode ?: @"auto";
    if ([m isEqualToString:@"top"])    return QPAnchorTop;
    if ([m isEqualToString:@"left"])   return QPAnchorLeft;
    if ([m isEqualToString:@"right"])  return QPAnchorRight;
    if ([m isEqualToString:@"bottom"]) return QPAnchorBottom;
    return QPAnchorBottom;   // auto 的最终归属：Home 条那一侧（原插件的主动作）
}

static UIWindowScene *QPActiveWindowScene(void) {
    UIApplication *app = [UIApplication sharedApplication];
    UIWindowScene *fallback = nil;
    for (UIScene *s in app.connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)s;
        if (!fallback) fallback = ws;
        if (ws.activationState == UISceneActivationStateForegroundActive) return ws;
    }
    return fallback;
}

#pragma mark - 一个格子

/// 格子里图标的边长。**布局和圆角都要用它** —— 两处各写一个 30 就会出现
/// 「改了图标大小、圆角半径没跟着变」。
static const CGFloat QPCellIconSide = 30.0;

/// 0.1.35：状态型开关（手电筒 / 定位）只留「开时整格描边」。
/// 🔴 0.1.32 加的右上角圆点已按用户要求撤掉（描边已经够醒目）。
///    判据是**有没有描边**（形状/有无），颜色只是加强 —— 不靠颜色单独表意；
///    「开/关」文字只走 VoiceOver（accessibilityLabel），视觉上不出现。
static const CGFloat QPStateOnBorder = 1.5;

/// 「动作色淡底」只有这一个出口：常态 12%，按下 24%。
/// 🔴 格子和返回键都走它 —— 两处各写一套 alpha，就会「格子 12%、返回键 14%」对不上；
///    注释里那个「和格子同一套」也会变成说谎（v0.0.67 就留下过这个谎）。
static UIColor *QPTintBackground(UIColor *tint, BOOL highlighted) {
    UIColor *base = tint ?: [UIColor systemGrayColor];
    return [base colorWithAlphaComponent:(highlighted ? 0.24 : 0.12)];
}

@interface QPCell : UICollectionViewCell
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *titleLabel;
/// 0.1.35：状态型开关（手电筒 / 定位）只靠「开时整格描边」表现，不另放角标视图。
/// 「开/关」文字只留给 VoiceOver（accessibilityLabel），视觉上不出现。
@property (nonatomic, strong) UIColor *actionTint;
/// v0.1.42：记住自己配的是哪个按钮 —— 异步 VPN 真值回来后只刷自己的描边，不 reload cell。
@property (nonatomic, strong) QPButton *qpButton;
- (void)configureWithButton:(QPButton *)b;
- (void)refreshVPNActionState;
@end

@implementation QPCell
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.contentView.layer.cornerRadius = 18;
        self.contentView.layer.cornerCurve = kCACornerCurveContinuous;
        self.contentView.backgroundColor = QPTintBackground(nil, NO);
        self.contentView.clipsToBounds = YES;

        _iconView = [[UIImageView alloc] init];
        _iconView.contentMode = UIViewContentModeScaleAspectFit;
        _iconView.tintColor = [UIColor labelColor];
        [self.contentView addSubview:_iconView];

        _titleLabel = [[UILabel alloc] init];
        _titleLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
        _titleLabel.textColor = [UIColor secondaryLabelColor];
        _titleLabel.textAlignment = NSTextAlignmentCenter;
        _titleLabel.adjustsFontSizeToFitWidth = YES;
        _titleLabel.minimumScaleFactor = 0.7;
        [self.contentView addSubview:_titleLabel];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.contentView.bounds.size.width;
    CGFloat h = self.contentView.bounds.size.height;
    _iconView.frame = CGRectMake((w - QPCellIconSide) / 2.0, 13, QPCellIconSide, QPCellIconSide);
    _titleLabel.frame = CGRectMake(6, h - 27, w - 12, 16);
}

- (void)configureWithButton:(QPButton *)b {
    self.qpButton = b;
    _titleLabel.text = b.title;
    // 🔴 图标只有一条解析路：手配的符号 > App 自己的图标 > nil（首字母兜底）。
    //    面板和设置页共用 `QPResolvedButtonIcon`，两处各写一遍就会出现
    //    「列表里是相机图标、面板上是个通用方块」。
    //
    // 🔴 圆角只给 **App 图标**切，符号图不切：
    //    App 图标是 bundle 里的直角 png（iOS 的圆角是渲染时加的遮罩，不在图里），
    //    不切就是方块；SF Symbol 本来就是带透明底的字形，套遮罩只会白算一遍图层，
    //    而且万一以后换成自己画的图，那个 0 半径还会把边角切掉。
    //    「这张图是不是 App 图标」由解析器自己回答，别在这里按 action/symbol 再猜一遍。
    BOOL isAppIcon = NO;
    UIImage *img = QPResolvedButtonIconEx(b, QPCellIconSide - 6.0, &isAppIcon);
    _iconView.image = img;
    _iconView.hidden = (img == nil);
    // 格子是复用的：符号格 → App 格很正常，所以每次都得重设，不能只在 isAppIcon 时设。
    _iconView.clipsToBounds = isAppIcon;
    _iconView.layer.cornerCurve = kCACornerCurveContinuous;   // 圆角走 iOS 的连续曲率，不是正圆角
    _iconView.layer.cornerRadius = isAppIcon ? QPAppIconCornerRadius(QPCellIconSide) : 0.0;
    // 🔴 语义配色只给 SF Symbol：App 图标在解析器里已标 AlwaysOriginal，
    //    给它套 tintColor 会把彩图变成单色剪影 ⇒ 这里明确放回中性色，不跟动作走。
    UIColor *tint = QPTintForAction(b.action);
    self.actionTint = tint;
    _iconView.tintColor = isAppIcon ? [UIColor labelColor] : tint;
    self.contentView.backgroundColor = QPTintBackground(tint, NO);
    // 0.1.35：状态型开关显示**真值回读**，不是「我上一次写进去的值」。
    //    表现只剩「开时整格描边」：右上角圆点按用户要求撤掉（描边已经够醒目）。
    //    和按下态（transform + 淡底）走不同图层属性，不互相覆盖。
    //    关态/无状态 = 没有描边，不是换一种颜色 ⇒ 判据是「有没有描边」，不靠颜色。
    //    🔴 「开/关」文字不画在格子上，只走 VoiceOver；只读文案，不碰 traits（眼睛≠耳朵）。
    //    🔴 格子是复用的：关态/普通格必须把描边、旁白文案全部复位，
    //       否则状态格 → 普通格滑过去时会留一圈绿边/旧旁白（复用泄漏）。
    BOOL hasState = QPActionHasState(b.action);
    BOOL on = QPActionStateOn(b.action);
    self.contentView.layer.borderWidth = on ? QPStateOnBorder : 0.0;
    self.contentView.layer.borderColor = on ? tint.CGColor : [UIColor clearColor].CGColor;
    // 🔴 UICollectionViewCell 默认不是 a11y element：不置 YES，上面那句旁白文案根本不会被念。
    //    只对有状态的格子开（普通格保持默认，子视图各自可读）；不碰 traits（眼睛≠耳朵）。
    self.isAccessibilityElement = hasState;
    self.accessibilityLabel = hasState
        ? [NSString stringWithFormat:@"%@，%@", (b.title.length ? b.title : @""), on ? @"开" : @"关"]
        : nil;
    // 图标取不到时别让格子变成一块空白：退回首字母。
    if (!img) _titleLabel.text = b.title.length ? b.title : @"?";
}

/// v0.1.42：VPN 真值异步回来后只改描边和旁白 —— 不 reload、不重建磨砂层（0.1.34 的坑）。
- (void)refreshVPNActionState {
    if (![[self.qpButton.action lowercaseString] isEqualToString:@"vpn"]) return;
    BOOL on = QPActionStateOn(@"vpn");
    self.contentView.layer.borderWidth = on ? QPStateOnBorder : 0.0;
    self.contentView.layer.borderColor = on ? self.actionTint.CGColor : [UIColor clearColor].CGColor;
    self.isAccessibilityElement = YES;
    self.accessibilityLabel = [NSString stringWithFormat:@"%@，%@",
        (self.qpButton.title.length ? self.qpButton.title : @""), on ? @"开" : @"关"];
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    [UIView animateWithDuration:0.12 animations:^{
        self.contentView.transform = highlighted ? CGAffineTransformMakeScale(0.94, 0.94) : CGAffineTransformIdentity;
        self.contentView.backgroundColor = QPTintBackground(self.actionTint, highlighted);
    }];
}
@end

#pragma mark - 面板本体

/// 🔴🔴 触摸透传这条路已经**被真机推翻**，别再试第二次（v0.0.24 → v0.0.25）：
///    `pointInside:` / `hitTest:` 返回 NO 只是「我不认领这个点」，
///    我们这块窗口仍然在 hit-test 队列的最上面 —— SpringBoard 那一层拿不到事件，
///    那片区域就是**死区**（用户原话：「面板外无法滑动跟点击」）。
///    唯一的正解是**窗口根本不要盖住那片区域** ⇒ 窗口在稳态下只占卡片矩形。
///    代价是：布局坐标、动画位移、全屏 modal 三处都要按「窗口 ≠ 屏幕」重算。
@interface QPPanelController : UIViewController <UICollectionViewDataSource, UICollectionViewDelegate, UIGestureRecognizerDelegate>

@property (nonatomic, strong) QPConfig *config;
@property (nonatomic, copy) void (^ _Nullable onDismiss)(void);
@property (nonatomic, readonly) BOOL isPresenting;

/// 屏幕（场景）坐标下的整屏矩形 + 真实安全区。
/// 🔴 必须缓存：窗口收成卡片大小之后，`window.safeAreaInsets` 就**不再是屏级安全区**了
///    （小窗口不贴边 ⇒ 量出来是 0），拿它算「离刘海/Home 条多远」会得到 0，
///    卡片就贴着屏幕物理边缘。所以只在窗口铺满时量一次，之后一直用这份缓存。
@property (nonatomic, assign) CGRect screenBounds;
@property (nonatomic, assign) UIEdgeInsets screenInsets;

/// 请求宿主把窗口切成「铺满」/「只占卡片」。
/// 需要铺满的三处：弹出动画（卡片要滑进来）、滑动跟手（卡片要滑出去）、全屏 modal（设置页）。
@property (nonatomic, copy) void (^ _Nullable onNeedFullScreenWindow)(BOOL fullScreen);

- (void)refreshWithConfig:(QPConfig *)config anchor:(QPAnchor)anchor;

/// v0.1.42：展开时异步读系统全部 VPN 状态，回来只刷可见格子的描边（不 reload）。
- (void)refreshVPNStateVisually;

/// 卡片在**屏幕坐标**下的矩形。这是布局的唯一来源 —— `layoutPanel` 和宿主的
/// 窗口定尺寸都读它，两处各算一遍迟早不一致（窗口比卡片大一圈 ⇒ 又是一圈死区）。
- (CGRect)cardScreenRect;

/// 窗口已铺满时调：量真安全区并重排（旋转、首次展开都要走一次）。
- (void)syncScreenMetrics;

- (void)presentAnimatedWithCompletion:(void (^ _Nullable)(void))completion;
- (void)presentSettings;
- (void)presentModalViewController:(UIViewController *)vc;   // 铺满窗口 → 弹
/// 设置页是磨砂透明的，面板不淡就会在它磨砂后面露出自己的格子 ⇒ 弹/关时浓淡面板自身。
- (void)setPanelFadedForModal:(BOOL)faded;
- (void)modalGone;                                            // 关掉 → 收回卡片大小
- (void)modalGoneAttempt:(NSInteger)attempt;                  // 内部：等一拍再确认是否真的收完了
- (NSInteger)effectiveColumns;      // 日志要打出来：竖排/横排用的是不同的列数来源
- (NSArray<QPButton *> *)displayedButtons;   // 当前这一级实际显示的按钮（根层或子菜单）
- (CGFloat)menuHeaderHeight;                 // 0 = 根层；>0 = 子菜单的返回条高度
- (CGFloat)gridContentHeight;                // 网格自身总高（卡片高度、是否可滚都从它来）
- (CGRect)cardRectInWindow;                  // 卡片在**窗口坐标**里的矩形（布局唯一出口）
- (void)layoutCardSubviews;                  // 卡片内部排布（返回条 + 网格）
- (void)pushMenu:(QPButton *)menu;           // 进子菜单（卡片内换一级，不弹窗）
- (void)popMenu;                             // 返回上一级
- (void)applyMenuLevelChange;                // 内部：换级后的重排 + 动画
- (void)enterVolumeModeAnimated:(BOOL)animated;   // 进音量面板（卡片内换内容，不弹窗）
- (void)exitVolumeMode;                      // 退出音量面板，回到网格
- (void)dismissAnimatedWithCompletion:(void (^ _Nullable)(void))completion;
/// 0.1.24：打断上一轮退场。只作废它的 completion（不再改卡片、不再调 finishHiding），
/// 动画本身交给随后那次 `presentAnimatedWithCompletion:` 用 BeginFromCurrentState 接管。
- (void)cancelDismissAnimation;

/// 0.1.26 分页：每页最多几行（按最大高度算，至少 1 行）。一页容量 = 列数 × 它。
- (NSInteger)rowsPerPage;
/// 一共几页。音量盘 / 子菜单 / 侧栏锚点一律算 1 页（不参与翻页）。
- (NSInteger)pageCount;
/// 页码点占的高度。**只有多于一页才留**，只有一页时是 0（卡片高度不变）。
- (CGFloat)dotsReservedHeight;
/// 当前这一级内容是否比可见区高（决定要不要竖向滚动 / 收起手势要不要让路）。
- (BOOL)gridNeedsVerticalScroll;
/// 按当前 contentOffset 刷新页码点；页号变了会留一行日志。
- (void)syncPageDots;
/// 分页拖动跟手：dx = 手指横向位移（往左为负）。
- (void)applyPagingDragDelta:(CGFloat)dx;
/// 松手：按位移或速度决定停在哪一页，动画归位。
- (void)settlePagingWithVelocityX:(CGFloat)vx translationX:(CGFloat)dx;
/// 把 contentOffset 夹回合法页（旋转 / 换级之后页数会变）。
- (void)clampPageOffset;
/// 屏级矩形（带兜底）。卡片矩形、每页行数、布局都必须读这一个，各算一份就会不一致。
- (CGRect)screenRectSafe;
/// 0.1.29：横排卡片的宽度（屏宽 − 左右各 16）。列数容纳量和 `cardScreenRect` 都读它，
/// 免得「按屏宽算列数、按另一个宽度画卡片」又把最后一格顶出卡片。
- (CGFloat)horizontalCardWidth;
@end

#pragma mark - 分页网格布局（0.1.26）

/// 每格尺寸。**唯一一份公式**：布局读它，别处不要再算一次。
static CGSize QPTileSizeForWidth(CGFloat w, NSInteger cols) {
    CGFloat usable = w - QPInset * 2 - QPGap * (cols - 1);
    CGFloat itemW = floor(usable / cols);
    return CGSizeMake(MAX(QPTileMinWidth, itemW), QPTileHeight);
}

/// 横向分页的网格布局。
/// 🔴 为什么不用 `UICollectionViewFlowLayout` 的 horizontal：flow 横向是「沿 x 排满再换行」，
///    跟要的「每页 columns×rows 的整页网格」不是一回事，格子顺序会被打乱。
///    这里只算几何：第 i 个格子落在第 i/perPage 页、页内第 i%perPage 格（行优先）。
/// 🔴 序号 = 配置数组下标（全局 indexPath.item），**不按页重排** ——
///    Actra 的 button.N 就是这个下标；按页重排会让「改最大高度/列数」时手势按到别的按钮。
@interface QPPageGridLayout : UICollectionViewLayout
@property (nonatomic, weak) QPPanelController *panel;
@end

@implementation QPPageGridLayout {
    CGFloat _preparedWidth;
}

- (void)setPanel:(QPPanelController *)panel {
    _panel = panel;
    [self invalidateLayout];
}

- (UICollectionViewLayoutAttributes *)attrsForItem:(NSInteger)i {
    QPPanelController *p = _panel;
    UICollectionView *cv = self.collectionView;
    if (!p || !cv) return nil;
    NSInteger cols = [p effectiveColumns];
    NSInteger per = MAX(1, cols * [p rowsPerPage]);
    CGFloat w = cv.bounds.size.width;
    CGSize item = QPTileSizeForWidth(w, cols);
    NSInteger page = i / per;
    NSInteger local = i % per;
    NSInteger row = local / cols;
    NSInteger col = local % cols;
    UICollectionViewLayoutAttributes *a =
        [UICollectionViewLayoutAttributes layoutAttributesForCellWithIndexPath:
            [NSIndexPath indexPathForItem:i inSection:0]];
    a.frame = CGRectMake(page * w + QPInset + col * (item.width + QPGap),
                         QPInset + row * (QPTileHeight + QPGap),
                         item.width, item.height);
    return a;
}

- (void)prepareLayout {
    [super prepareLayout];
    _preparedWidth = self.collectionView.bounds.size.width;
}

- (CGSize)collectionViewContentSize {
    QPPanelController *p = _panel;
    if (!p || !self.collectionView) return CGSizeZero;
    CGFloat w = self.collectionView.bounds.size.width;
    return CGSizeMake(w * MAX(1, [p pageCount]), [p gridContentHeight]);
}

- (NSArray<UICollectionViewLayoutAttributes *> *)layoutAttributesForElementsInRect:(CGRect)rect {
    NSInteger n = (NSInteger)[self.collectionView numberOfItemsInSection:0];
    NSMutableArray<UICollectionViewLayoutAttributes *> *out = [NSMutableArray array];
    for (NSInteger i = 0; i < n; i++) {
        UICollectionViewLayoutAttributes *a = [self attrsForItem:i];
        if (a && CGRectIntersectsRect(a.frame, rect)) [out addObject:a];
    }
    return out;
}

- (UICollectionViewLayoutAttributes *)layoutAttributesForItemAtIndexPath:(NSIndexPath *)ip {
    return [self attrsForItem:ip.item];
}

- (BOOL)shouldInvalidateLayoutForBoundsChange:(CGRect)newBounds {
    return fabs(newBounds.size.width - _preparedWidth) > 0.5;
}
@end

@implementation QPPanelController {
    UIView *_card;
    UIVisualEffectView *_blur;
    UICollectionView *_collection;
    UIPanGestureRecognizer *_cardPan;
    // 子菜单的返回条（只在子层级出现）。返回入口**不做成格子**：格子是用户自己配的，
    // 塞一个进去会打乱他的布局，而且那个位置还要参与 Actra 的 button.N 序号。
    UIView *_menuHeader;
    UIButton *_menuBack;
    UILabel *_menuTitle;
    UIView *_menuSep;
    NSMutableArray<QPButton *> *_menuPath;   // 展开路径，支持子菜单再嵌套
    // 音量面板：**同一张卡片换内容**，和子菜单平级。独立 ivar 而不是往 _menuPath 里塞哨兵 ——
    // 哨兵会污染「返回上一层」的语义，最后分不清"返回"该退回子菜单还是退回网格。
    QPVolumePanelView *_volumeView;
    BOOL _volumeMode;
    BOOL _presenting;
    QPAnchor _anchor;
    /// 退场动画的代次。新展开时 +1 ⇒ 旧退场 completion 知道自己已被打断，直接返回。
    NSUInteger _dismissToken;
    /// 0.1.26 分页：页码点。**只有多于一页时显示**，一页时整条隐藏（也不占高度）。
    UIPageControl *_pageDots;
    /// 0.1.26：这一下拖动归翻页（卡片不动、不收起）。每轮手势在 shouldBegin 里定、在 Ended 里清。
    BOOL _pagingDrag;
    /// 这一轮翻页拖动开始时 contentOffset.x（算「位移超过 1/4 页就翻」要用它，不能只看当下）。
    CGFloat _pagingStartOffset;
    /// 上一次打过日志的页号，避免拖动过程每一帧都打一行。
    NSInteger _lastLoggedPage;
    /// 0.1.27：从根层进子菜单时根层在第几页（0 基）。返回根层时按开关决定要不要回到它。
    NSInteger _menuRootPage;
}

- (void)loadView {
    // 根视图就是卡片坐的那张画布。稳态下窗口只有卡片那么大，所以这里不需要
    // 「只让卡片区域命中」的透传逻辑（那套已被真机推翻，见上面 QPPanelController 的注释）。
    UIView *root = [[UIView alloc] initWithFrame:[UIScreen mainScreen].bounds];
    root.backgroundColor = [UIColor clearColor];
    self.view = root;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor clearColor];

    _card = [[UIView alloc] init];
    _card.backgroundColor = [UIColor clearColor];
    _card.layer.cornerRadius = 28;
    _card.layer.cornerCurve = kCACornerCurveContinuous;
    _card.clipsToBounds = YES;
    [self.view addSubview:_card];

    // 🔴 薄材质挂在 card 的**最底层**：card 自己填实色就把玻璃盖住了。
    _blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterial]];
    _blur.userInteractionEnabled = YES;
    [_card addSubview:_blur];

    // 0.1.26：从竖向 flow layout 换成**分页网格布局**（横向一页页摆，序号仍是全局下标）。
    // 🔴 不用 flow 的 horizontal：它是「沿 x 排满再换行」，会把格子顺序打乱（见 QPPageGridLayout 注释）。
    QPPageGridLayout *layout = [[QPPageGridLayout alloc] init];
    layout.panel = self;
    _collection = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:layout];
    _collection.backgroundColor = [UIColor clearColor];
    _collection.dataSource = self;
    _collection.delegate = self;
    _collection.showsVerticalScrollIndicator = NO;
    _collection.showsHorizontalScrollIndicator = NO;
    [_collection registerClass:[QPCell class] forCellWithReuseIdentifier:@"QPCell"];
    [_card addSubview:_collection];

    // 0.1.26：页码点。**只有多于一页才显示**（`syncPageDots` 负责显隐），
    // 一页时不留空、不占高度。纯指示器：不接点击 —— 翻页只归横滑，
    // 少一个会跟格子抢触摸的入口。
    _pageDots = [[UIPageControl alloc] init];
    _pageDots.userInteractionEnabled = NO;
    _pageDots.hidden = YES;
    [_card addSubview:_pageDots];

    // 音量面板：盖在网格上方（网格这时只是隐藏，不销毁 —— 返回时不用重建 30 个格子状态）。
    // 加在 `_menuHeader` **之前**，这样返回条永远压在它上面。
    _volumeView = [[QPVolumePanelView alloc] initWithFrame:CGRectZero];
    _volumeView.hidden = YES;
    [_card addSubview:_volumeView];

    // 子菜单返回条：`‹ 返回` + 当前这一级的名字。默认隐藏，根层不占高度。
    _menuHeader = [[UIView alloc] init];
    _menuHeader.backgroundColor = [UIColor clearColor];
    _menuHeader.hidden = YES;
    [_card addSubview:_menuHeader];

    _menuBack = [UIButton buttonWithType:UIButtonTypeSystem];
    // 🔴 返回入口做成「圆形图标按钮 + 居中标题」，而不是一行 `‹ 返回` 文字：
    //    文字按钮在卡片里会跟标题连成一整条，看着像一行标签；
    //    圆形按钮有固定形状，标题才能在中间站住，两者一眼分得开。
    UIImageSymbolConfiguration *backCfg =
        [UIImageSymbolConfiguration configurationWithPointSize:13 weight:UIImageSymbolWeightSemibold];
    [_menuBack setImage:[UIImage systemImageNamed:@"chevron.left" withConfiguration:backCfg]
               forState:UIControlStateNormal];
    _menuBack.tintColor = [UIColor labelColor];
    // 返回键没有「动作」可认，走中性灰那一路（tint 传 nil）—— 但透明度跟格子同一出口，
    // 深浅模式也一起跟着变。写死 colorWithWhite:0.5 在深色壁纸上看不出边。
    _menuBack.backgroundColor = QPTintBackground(nil, NO);
    _menuBack.layer.cornerRadius = QPMenuBackSize / 2.0;
    _menuBack.layer.cornerCurve = kCACornerCurveContinuous;
    _menuBack.clipsToBounds = YES;
    [_menuBack addTarget:self action:@selector(handleMenuBack:) forControlEvents:UIControlEventTouchUpInside];
    // 按下 / 抬起都给一点形变：面板里所有可点元素都会「按下去」，只有这个不动会显得死。
    [_menuBack addTarget:self action:@selector(handleMenuBackPress:) forControlEvents:UIControlEventTouchDown];
    [_menuBack addTarget:self action:@selector(handleMenuBackRelease:)
                forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside |
                                 UIControlEventTouchCancel];
    // 只有图标没有文字 ⇒ 读屏会念成一串空白。这里只改「念什么」，不碰外观。
    _menuBack.accessibilityLabel = @"返回";
    _menuBack.accessibilityHint = @"回到上一层按钮";
    [_menuHeader addSubview:_menuBack];

    _menuTitle = [[UILabel alloc] init];
    _menuTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    _menuTitle.textColor = [UIColor labelColor];
    _menuTitle.textAlignment = NSTextAlignmentCenter;
    _menuTitle.lineBreakMode = NSLineBreakByTruncatingTail;
    // 名字长（用户自己起的）先缩一点，实在放不下才截断 —— 截断比缩成一团字更清楚。
    _menuTitle.adjustsFontSizeToFitWidth = YES;
    _menuTitle.minimumScaleFactor = 0.8;
    [_menuHeader addSubview:_menuTitle];

    _menuSep = [[UIView alloc] init];
    _menuSep.backgroundColor = [UIColor separatorColor];
    [_menuHeader addSubview:_menuSep];

    // 设置页入口：长按卡片 0.6s。
    // 🔴 不往网格里加"设置按钮" —— 格子是用户自己配的，塞一个进去会打乱他的布局，
    //    而且那个位置还要参与 Actra 的 button.N 序号。长按是零侵入的入口。
    UILongPressGestureRecognizer *lp =
        [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleCardLongPress:)];
    lp.minimumPressDuration = 0.6;
    lp.numberOfTouchesRequired = 1;
    // 长按成立后必须取消这次 touch，否则松手还会把格子点一下 ⇒ 动作和设置页同时来。
    lp.cancelsTouchesInView = YES;
    [_card addGestureRecognizer:lp];

    // 滑动收起：朝「回收方向」拖（下排面板向下、上排向上、左右面板向对应侧）。
    // 🔴 `delaysTouchesEnded` 必须显式关掉：它的默认值是 YES，会让格子里的点击
    //    都等一小会儿才判定 —— 表现就是「按钮发涩、点快了没反应」。
    _cardPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleCardPan:)];
    _cardPan.delegate = self;
    // 🔴🔴 `cancelsTouchesInView` 必须是 YES（v0.0.26 改回来的）：
    //    手势一旦成立，UIKit 会取消这次 touch ⇒ 格子收到 `touchesCancelled`，不会触发点击。
    //    设成 NO 的后果是真机上量到的：**拖动关闭时手指底下的按钮被一起执行了** ——
    //    因为格子照样收到 `touchesEnded`，对 UICollectionView 来说那就是一次正常点击。
    //    纯点击不受影响：pan 没有位移就不会成立，也就不会取消任何 touch。
    //    （`delaysTouchesBegan/Ended = NO` 保持，它们是「发涩」的原因，与取消无关。）
    _cardPan.cancelsTouchesInView = YES;
    _cardPan.delaysTouchesBegan = NO;
    _cardPan.delaysTouchesEnded = NO;
    [_card addGestureRecognizer:_cardPan];

    _config = [QPConfig shared];

    // 旋转时重排：横屏可能用不同的列数/锚点/按钮表。只重排，不动开关状态。
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleOrientationChanged:)
                                                 name:UIDeviceOrientationDidChangeNotification
                                               object:nil];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)handleOrientationChanged:(NSNotification *)n {
    if (!self.isViewLoaded || !_config) return;
    // 横竖屏换算的基准是**屏幕**，不是窗口 —— 窗口现在只有卡片那么大，
    // 它的 bounds 转过来也只是一张小卡片的尺寸。必须先铺满、量完安全区、再收回去。
    if (self.onNeedFullScreenWindow) self.onNeedFullScreenWindow(YES);
    [self syncScreenMetrics];
    [_collection reloadData];
    [self layoutPanel];
    // 0.1.26：横竖屏每页容量不同 ⇒ 页数会变，当下的页号可能已经越界，夹回合法页。
    [self clampPageOffset];
    if (self.onNeedFullScreenWindow) self.onNeedFullScreenWindow(NO);
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self layoutPanel];
}

- (void)refreshWithConfig:(QPConfig *)config anchor:(QPAnchor)anchor {
    _config = config ?: [QPConfig shared];
    _anchor = anchor;
    // 🔴 每次刷新都回到根层：上一次在子菜单里关掉面板，下次一拉还停在第 2 层
    //    会让人以为「面板打不开了/少了几个按钮」。展开、设置页返回都走这条路。
    [_menuPath removeAllObjects];
    // 音量面板也一样要复位：上次在音量面板里关掉，这次一拉还是音量面板会让人以为按钮没了。
    _volumeMode = NO;
    [_volumeView stopObserving];
    _menuTitle.text = @"";
    // 0.1.26：每次展开都从第 1 页起 —— 上次翻到第 2 页关掉，下次一拉还停在第 2 页
    // 会让人以为「少了几个按钮」（跟子菜单/音量盘复位同一条理由）。
    _collection.contentOffset = CGPointZero;
    _lastLoggedPage = 0;
    _menuRootPage = 0;
    [_collection reloadData];
    [self layoutPanel];
    [self syncPageDots];
}

#pragma mark - 子菜单（卡片内换一级）

- (void)handleMenuBack:(id)sender {
    UIImpactFeedbackGenerator *fb =
        [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [fb impactOccurred];
    // 音量面板是「更深一层」，所以先退它 —— 反过来的话，从音量面板返回会直接把子菜单退掉，
    // 用户一下跳两级，而他的手指只点了上面那个返回键。
    if (_volumeMode) { [self exitVolumeMode]; return; }
    [self popMenu];
}

/// 返回键按下 / 抬起的形变。用 `transform` 而不是改 frame：shape 变了布局就跟着抖。
- (void)handleMenuBackPress:(id)sender {
    [UIView animateWithDuration:0.12
                          delay:0
                        options:UIViewAnimationOptionBeginFromCurrentState |
                                UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        self->_menuBack.transform = CGAffineTransformMakeScale(0.9, 0.9);
        self->_menuBack.backgroundColor = QPTintBackground(nil, YES);
    } completion:nil];
}

- (void)handleMenuBackRelease:(id)sender {
    [UIView animateWithDuration:0.18
                          delay:0
                        options:UIViewAnimationOptionBeginFromCurrentState |
                                UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        self->_menuBack.transform = CGAffineTransformIdentity;
        self->_menuBack.backgroundColor = QPTintBackground(nil, NO);
    } completion:nil];
}

- (void)pushMenu:(QPButton *)menu {
    if (!menu.items.count) return;      // 没配子项的「menu」当普通按钮处理，不放空炮
    if (!_menuPath) _menuPath = [NSMutableArray array];
    // 0.1.27：记下「从根层的哪一页点开子菜单」—— 返回时开关开着就回这一页。
    // 🔴 只在根层（`_menuPath.count == 0`）记：子菜单自己不分页（offset 恒 0），
    //    嵌套进第二层再记一次就会把根层那页号覆盖成 0，开关等于失效。
    if (_menuPath.count == 0) {
        CGFloat w = _collection.bounds.size.width;
        NSInteger p = (w >= 1) ? (NSInteger)llround(_collection.contentOffset.x / w) : 0;
        _menuRootPage = MAX(0, p);
        QPLog(@"[panel] 从根层第 %ld 页进子菜单（返回%@）", (long)(_menuRootPage + 1),
              _config.restorePageOnMenuBack ? @"停在这一页" : @"一律回第 1 页");
    }
    // 🔴 别在这里铺满窗口：`applyMenuLevelChange` 要先把「旧矩形」冻住才铺满，
    //    这里提前铺满会先把 `_card.frame` 归一成新一级的矩形，动画起点就没了（见那里的注释）。
    [_menuPath addObject:menu];
    QPLog(@"[panel] 进入子菜单 %@（%lu 项，层数 %lu）",
          menu.title ?: @"?", (unsigned long)menu.items.count, (unsigned long)_menuPath.count);
    [self applyMenuLevelChange];
}

#pragma mark - 音量面板（卡片内换内容）

/// 进音量面板。和 `pushMenu:` 同一套机制：**同一张卡片换内容**，不新建窗口、不弹 alert。
/// 好处是磨砂、圆角、拖拽收起、锚点、外面的点击收起、窗口贴合全部白拿，
/// 而且「音量面板」和「按钮网格」不会出现两套状态（这正是本项目反复栽过的地方）。
- (void)enterVolumeModeAnimated:(BOOL)animated {
    if (_volumeMode) return;
    _volumeMode = YES;
    [_volumeView startObserving];
    [_volumeView reloadFromSystem];      // 别拿上次打开时的旧值开局
    // 先打"选刀"那一行（`QPVolumeAvailable` 内部探测时输出），再打三个通道的读数。
    // 🔴 拖不动的时候，第一个要能回答的问题就是"刀挑到了没有"，这两行必须出现在同一次进入里。
    (void)QPVolumeAvailable();
    QPVolumeLogOnce();
    QPLog(@"[volume] 进入音量面板（音量层%@）",
          QPVolumeAvailable() ? @"可用" : @"不可用 ⇒ 滑块只读");

    if (!animated) {
        // 面板正要弹出来：直接按最终尺寸排一次，卡片一出现就是音量面板的大小。
        // 这里**不能**调 applyMenuLevelChange —— 那会在弹出动画之前再播一次长高动画。
        [self layoutPanel];
        return;
    }
    // 卡片高度会变 ⇒ 由 `applyMenuLevelChange` 负责铺满窗口（它要先冻结旧矩形）。
    [self applyMenuLevelChange];
}

- (void)exitVolumeMode {
    if (!_volumeMode) return;
    _volumeMode = NO;
    // 离开就停止听：面板不在屏幕上时收音量通知只是白改一堆隐藏的滑块值，
    // 而且下次进来会先 reload，本来也不需要它维护。
    [_volumeView stopObserving];
    [self applyMenuLevelChange];
}

- (void)popMenu {
    if (!_menuPath.count) return;
    [_menuPath removeLastObject];
    QPLog(@"[panel] 子菜单返回（层数 %lu）", (unsigned long)_menuPath.count);
    [self applyMenuLevelChange];
}

/// 换级的动画：卡片高度（可能还有位置）平滑变到新矩形，网格做一次淡入，
/// 结束后统一走 `layoutPanel` 归一，再把窗口收回新卡片大小。
- (void)applyMenuLevelChange {
    // 🔴 先冻住「此刻这一帧的卡片矩形（屏幕坐标）」，再动数据、再铺满窗口。
    //    铺满走的是 `expandWindowToScreen`，它内部 `[_window layoutIfNeeded]` 是**同步**的
    //    ⇒ 立刻触发 `viewDidLayoutSubviews` ⇒ `layoutPanel` 按**新一级**的数据把
    //    `_card.frame` 直接写成最终矩形。等走到下面的 animate 块时起点已经等于终点，
    //    卡片不长高也不缩短，只剩两个视图交叉淡入 —— 用户看到的就是「展开没有动画」。
    //    返回方向一直没这个毛病：那时窗口**已经铺满**，`expandWindowToScreen` 在
    //    `CGRectEqualToRect` 处早退、不触发布局 ⇒ 起点还是那张高卡片 ⇒ 缩回有动画。
    //    这就是「只有返回有动画」的全部原因。
    CGPoint wo0 = self.view.window ? self.view.window.frame.origin : CGPointZero;
    CGRect fromScreen = CGRectOffset(_card.frame, wo0.x, wo0.y);

    QPButton *top = _menuPath.lastObject;
    // 标题：音量面板是自己的名字，不进 `_menuPath`（它不是一个按钮层级）。
    _menuTitle.text = _volumeMode ? @"音量" : (top.title ?: @"");

    // 数据先换：布局 / `gridContentHeight` / `pageCount` 都要按**新**的一级算。
    [_collection reloadData];
    // 0.1.27：回到根层且开关开着 ⇒ 回到「进子菜单之前那一页」，否则一律第 1 页。
    // 子菜单 / 音量盘自己不分页（pageCount == 1）⇒ 目标页恒 0，这条分支自然不会命中。
    NSInteger targetPage = 0;
    BOOL backToRoot = (_menuPath.count == 0 && !_volumeMode);
    NSInteger pages = [self pageCount];
    if (backToRoot && _config.restorePageOnMenuBack && pages > 1) {
        targetPage = MAX(0, MIN(pages - 1, _menuRootPage));
    }
    // 🔴 先把这一级的内容尺寸落定再设 offset：`reloadData` 之后 contentSize 是**惰性**更新的，
    //    此刻直接写 offset 会被上一条目的旧 contentSize 夹回 0（表现就是「开关开着却还在第 1 页」）。
    [_collection layoutIfNeeded];
    _collection.contentOffset = CGPointZero;
    _lastLoggedPage = 0;
    if (targetPage > 0) {
        CGFloat w = _collection.bounds.size.width;
        if (w >= 1) {
            CGPoint want = CGPointMake(targetPage * w, 0);
            _collection.contentOffset = want;
            // 🔴 写后回读：内容尺寸万一还没落定，写进去的 offset 会被**旧 contentSize**
            //    夹回去（表现是「开关开着却还在第 1 页」）。夹回去了就重排一次再写，
            //    并留痕 —— 「已写入」不等于「它生效了」。
            if (fabs(_collection.contentOffset.x - want.x) > 1.0) {
                [_collection layoutIfNeeded];
                _collection.contentOffset = want;
                QPLog(@"[panel] 返回恢复页偏移被夹回，重排后重写：want=%.0f got=%.0f",
                      (double)want.x, (double)_collection.contentOffset.x);
            }
            QPLog(@"[panel] 返回根层 → 停在进子菜单前那一页（第 %ld/%ld 页）",
                  (long)(targetPage + 1), (long)pages);
        }
    }
    _collection.alpha = 0;
    _volumeView.alpha = 0;
    _pageDots.alpha = 0;
    if (_menuPath.count || _volumeMode) {   // 进子菜单/音量面板：返回条淡入（回根层时直接隐藏）
        _menuHeader.hidden = NO;
        _menuHeader.alpha = 0;
    }

    // 铺满窗口：动画期间卡片会长高/变矮，窗口贴着旧尺寸会把新卡片裁掉一截。
    // 🔴 这一步必须排在**冻结之后**，而且只许在本函数里做 —— 让调用方各自先铺满，
    //    就正好把「旧矩形」这一刻抹掉了。`expandWindowToScreen` 幂等，多调不会坏事。
    if (self.onNeedFullScreenWindow) self.onNeedFullScreenWindow(YES);

    // 铺满后 `layoutPanel` 已经把卡片摆到新一级的最终矩形 ⇒ 把起点放回去，动画才有得走。
    //    坐标换算和 `cardRectInWindow` 同一套：窗口坐标 = 屏幕坐标 − 窗口原点。
    CGPoint wo1 = self.view.window ? self.view.window.frame.origin : CGPointZero;
    _card.frame = CGRectOffset(fromScreen, -wo1.x, -wo1.y);
    _blur.frame = _card.bounds;
    [self layoutCardSubviews];      // 返回条 + 网格按**新一级**排好，只是尺寸还是旧的

    CGRect target = [self cardRectInWindow];
    [UIView animateWithDuration:0.22
                          delay:0
                        options:UIViewAnimationOptionBeginFromCurrentState |
                                UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        self->_card.frame = target;
        self->_blur.frame = self->_card.bounds;
        [self layoutCardSubviews];      // 返回条 + 网格跟着卡片一起变
        self->_collection.alpha = 1;
        self->_volumeView.alpha = 1;
        self->_pageDots.alpha = 1;
        self->_menuHeader.alpha = 1;
    } completion:^(BOOL finished) {
        // 归一到唯一出口：动画值算出来的结果必须和静态布局一致，差一点都会在收尾时跳一下。
        [self layoutPanel];
        if (self.onNeedFullScreenWindow) self.onNeedFullScreenWindow(NO);
    }];
}

/// 量屏级尺寸。🔴 只有在窗口铺满整屏时调 —— 小窗口的 `safeAreaInsets` 是假的（贴不到边就报 0）。
/// v0.1.42：VPN 描边真值异步回来后只改可见格子，不 reload（0.1.34 的磨砂重建坑）。
- (void)refreshVPNStateVisually {
    __weak typeof(self) weakSelf = self;
    QPVPNRefreshState(^(BOOL on) {
        typeof(self) s = weakSelf;
        if (!s || !s.view.window) return;   // 面板已收起 ⇒ 不动不在屏上的 collectionView
        for (UICollectionViewCell *cell in _collection.visibleCells) {
            if ([cell isKindOfClass:[QPCell class]]) [(QPCell *)cell refreshVPNActionState];
        }
    });
}

- (void)syncScreenMetrics {
    UIWindow *w = self.view.window;
    if (!w) return;
    CGRect sb = w.windowScene.coordinateSpace.bounds;
    if (CGRectGetWidth(sb) < 1 || CGRectGetHeight(sb) < 1) sb = w.bounds;
    if (CGRectGetWidth(sb) > 1 && CGRectGetHeight(sb) > 1) _screenBounds = sb;

    UIEdgeInsets insets = w.safeAreaInsets;
    if (UIEdgeInsetsEqualToEdgeInsets(insets, UIEdgeInsetsZero)) {
        // 刚挂上去的那一帧偶尔量不到（返回 0，和「这台机器本来就没刘海」是同一个读数）。
        // 退一步问同场景里那块也铺满的窗口（SpringBoard 自己的），它一定量得到。
        for (UIWindow *other in w.windowScene.windows) {
            if (other == w || other.hidden) continue;
            if (!CGRectEqualToRect(other.frame, sb)) continue;
            insets = other.safeAreaInsets;
            if (!UIEdgeInsetsEqualToEdgeInsets(insets, UIEdgeInsetsZero)) break;
        }
    }
    _screenInsets = insets;
}

/// 当前锚点下实际用几列：横排用 `columns`，竖排用 `sideColumns`（窄卡片塞不下 4 列）。
/// 🔴 布局（`QPPageGridLayout`）、每页容量、高度都必须走**同一个**函数 ——
///    两处各算一次迟早不一致，表现是格子比卡片宽 / 右边溢出 / 行数算错（高度就跟着错）。
/// 0.1.29：横排还要按**真实卡片宽度**再夹一次。配置允许 2~8 列，但 390pt 屏的卡片只有
/// 358pt：7 列按 44pt 下限算需要 396pt，最后一格会被卡片裁成半截（用户现场）。
/// 这里只夹「实际用的列数」，不改配置值 —— 下次换宽屏同一个配置还能用回 7 列。
- (NSInteger)effectiveColumns {
    if (QPAnchorIsSide(_anchor)) return MAX(2, MIN(4, _config.effectiveSideColumns));
    NSInteger cfg = MAX(2, _config.effectiveColumns);
    CGFloat cardW = [self horizontalCardWidth];
    // cardW − 2*QPInset − QPGap*(cols−1) >= QPTileMinWidth*cols
    // ⇒ cols <= (cardW − 2*QPInset + QPGap) / (QPTileMinWidth + QPGap)
    NSInteger fit = (NSInteger)floor((cardW - QPInset * 2 + QPGap) / (QPTileMinWidth + QPGap));
    NSInteger cols = MIN(cfg, MAX(2, fit));
    // 🔴 一帧里 effectiveColumns 会被布局/页数/高度各调一次 ⇒ 无条件 QPLog 会把
    //    日志窗（约 50 行）刷满，挤掉一次性诊断。只在「夹取这件事变了」时打一行。
    static NSInteger sClampCfg = -1, sClampFit = -1;
    static CGFloat sClampWidth = -1.0;
    if (cols != cfg) {
        if (cfg != sClampCfg || fit != sClampFit || fabs(cardW - sClampWidth) > 0.5) {
            sClampCfg = cfg; sClampFit = fit; sClampWidth = cardW;
            QPLog(@"[panel] 配置 %ld 列，屏宽最多放得下 %ld 列 ⇒ 实际用 %ld 列",
                  (long)cfg, (long)fit, (long)cols);
        }
    } else {
        sClampCfg = -1; sClampFit = -1; sClampWidth = -1.0;
    }
    return cols;
}

/// 当前这一级实际显示的按钮：根层是配置里的按钮，子菜单是那一项自己的 `items`。
/// 🔴 数据源 / 点击 / 高度计算必须**都**读它。任何一处还读 `_config.effectiveButtons`，
///    表现就是「子菜单里格子数对不上高度 / 点到越界项」。
- (NSArray<QPButton *> *)displayedButtons {
    QPButton *top = _menuPath.lastObject;
    if (!top) return _config.effectiveButtons;
    return top.items ?: @[];
}

- (CGFloat)menuHeaderHeight { return (_menuPath.count || _volumeMode) ? QPMenuHeaderHeight : 0.0; }

#pragma mark - 0.1.26 分页

/// 屏级矩形（带兜底）。卡片矩形、每页行数、布局都读这一个 —— 各写一份兜底，
/// 就会在「还没量到屏级尺寸」那一帧对不上（卡片按一个高度、每页按另一个高度算）。
- (CGRect)screenRectSafe {
    CGRect sb = _screenBounds;
    if (CGRectGetWidth(sb) < 1 || CGRectGetHeight(sb) < 1) {
        sb = [UIScreen mainScreen].bounds;      // 兜底：还没量过屏级尺寸
    }
    return sb;
}

/// 横排卡片宽度。唯一出口：列数容纳量和卡片矩形都必须读它。
- (CGFloat)horizontalCardWidth {
    return MAX(0.0, [self screenRectSafe].size.width - 32.0);   // 左右各 16
}

/// 每页最多几行。🔴 按**卡片能长到多大**算，不是按屏高 ——
///    卡片上限是 `MIN(wanted, MAX(160, maxH))`，每页容量必须不超过这个上限，
///    否则会出现「一页里也放不下、还得竖着滚」的双层滚动（那种手感最糟）。
/// 多页时页码点会占一条高度 ⇒ 这里先按「有页码点」扣掉，宁可少算一行也不溢出。
- (NSInteger)rowsPerPage {
    CGRect sb = [self screenRectSafe];
    CGFloat capH = MAX(160.0, sb.size.height * _config.effectiveMaxHeightPercent);
    CGFloat avail = capH - [self menuHeaderHeight] - QPDotsHeight - QPInset * 2;
    if (avail < QPTileHeight) return 1;
    NSInteger rows = (NSInteger)floor((avail + QPGap) / (QPTileHeight + QPGap));
    return MAX(1, rows);
}

/// 一共几页。**只有根层的横排网格才翻页**：
///   · 音量盘：内容是三条滑块，翻页没有意义，而且拖滑块和翻页会串味；
///   · 子菜单：返回条已经有一套「上一级」，再来个「上一页」会打架；
///   · 侧栏（left/right）：左右滑那根轴就是**收起**，同轴不能两用。
/// 三者一律算 1 页 ⇒ 页码点、横向拖动、主轴判定全都自动不参与。
- (NSInteger)pageCount {
    if (_volumeMode || _menuPath.count > 0) return 1;
    if (QPAnchorIsSide(_anchor)) return 1;
    NSInteger n = (NSInteger)[self displayedButtons].count;
    if (n <= 0) return 1;
    NSInteger per = [self effectiveColumns] * [self rowsPerPage];
    if (per <= 0) return 1;
    return (n + per - 1) / per;
}

/// 页码点占的高度。**只有多于一页才留** —— 只有一页时整条隐藏、不占位，
/// 卡片高度与内区高度跟没分页时逐点一样（不留一块空）。
- (CGFloat)dotsReservedHeight { return ([self pageCount] > 1) ? QPDotsHeight : 0.0; }

/// 网格内容总高（不含返回条）。🔴 卡片高度和滚动判据都从这一个函数取 ——
///    各算一遍的后果是「卡片按 3 行算、滚动按 4 行判」，要么留白要么判错翻页/收起。
- (CGFloat)gridContentHeight {
    // 音量面板的高度是它自己定的（三条竖条 + 内边距），不随列数/按钮数变。
    if (_volumeMode) return QPVolumePanelHeight;
    NSInteger cols = [self effectiveColumns];
    NSInteger count = (NSInteger)[self displayedButtons].count;
    NSInteger rows = (count + cols - 1) / cols;
    if (rows < 1) rows = 1;   // 一个按钮都没有时也要给一块空盘，而不是高度 0 的幽灵
    // 0.1.26：多页时卡片按**一满页**的高度算 —— 翻到最后一页（格子少）卡片不能变矮，
    // 否则翻页时卡片忽高忽低，页码点也跟着跳。
    if ([self pageCount] > 1) rows = MIN(rows, [self rowsPerPage]);
    return QPInset * 2 + rows * QPTileHeight + MAX(0, rows - 1) * QPGap;
}

- (CGRect)cardScreenRect {
    CGRect sb = [self screenRectSafe];
    UIEdgeInsets safe = _screenInsets;

    NSInteger cols = [self effectiveColumns];
    // 进子菜单要额外让出返回条的高度，否则格子会被返回条压住；
    // 多页时还要给页码点留一条（只有一页时它是 0，卡片高度不变）。
    CGFloat wanted = [self menuHeaderHeight] + [self gridContentHeight] + [self dotsReservedHeight];
    CGFloat cardH;
    if (_volumeMode) {
        // 0.1.28：音量面板**不吃 `maxHeightPercent`**。它内部排布最少要
        //    14(上) + 40(竖条下限) + 8 + 44 + 6 + 44 + 8(下) ≈ 164pt；按 20% 上限
        //    （屏高 852 ⇒ 170，扣返回条 44 只剩 126）最底下「锁屏定时」那行会被卡片裁掉。
        //    改用「整屏减上下安全区再留 26」当它自己的上限：正常就是设计高度 292（含返回条 336），
        //    只有屏特别小 / 安全区特别大时才收。
        // 🔴 仍然只在**这一处**算：`layoutPanel` / 窗口定尺寸 / 换级动画都读 `cardScreenRect`，
        //    不许在 QPVolumePanel 里再写一份「我需要多高」。
        CGFloat ownMax = sb.size.height - safe.top - safe.bottom - 26.0;
        cardH = MIN(wanted, MAX(160.0, ownMax));
    } else {
        CGFloat maxH = sb.size.height * _config.effectiveMaxHeightPercent;
        cardH = MIN(wanted, MAX(160, maxH));
    }

    CGFloat cardW, cardX, cardY;
    if (QPAnchorIsSide(_anchor)) {
        // 竖排：窄卡片。宽度按列数算出来，别用屏宽 —— 窄卡片贴在侧边才像「从那侧长出来」。
        CGFloat tileW = 72.0;
        cardW = QPInset * 2 + cols * tileW + (cols - 1) * QPGap;
        cardW = MIN(cardW, sb.size.width - 32.0);
        cardX = (_anchor == QPAnchorLeft) ? 12.0 : (sb.size.width - cardW - 12.0);
        cardY = safe.top + 12.0;      // 音量键在左上，贴顶部更贴近手感
    } else {
        cardW = [self horizontalCardWidth];
        cardX = 16.0;
        if (_anchor == QPAnchorTop) {
            cardY = safe.top + 12.0;
        } else {
            cardY = sb.size.height - cardH - safe.bottom - 14.0;
        }
    }
    return CGRectMake(cardX, cardY, cardW, cardH);
}

/// 卡片在**窗口坐标**里的矩形 = 屏幕矩形 − 窗口原点。
/// 🔴 布局和菜单换级的动画都读它：窗口铺满时原点 0，窗口收成卡片大小时原点正好是卡片原点。
- (CGRect)cardRectInWindow {
    CGRect card = [self cardScreenRect];
    CGPoint wo = self.view.window ? self.view.window.frame.origin : CGPointZero;
    return CGRectMake(card.origin.x - wo.x, card.origin.y - wo.y,
                      card.size.width, card.size.height);
}

/// 卡片内部排布（返回条 + 网格）。`layoutPanel` 和菜单换级的动画块**都调它** ——
/// 各写一份 frame，迟早出现「动画结束时子视图跳到另一个位置」。
- (void)layoutCardSubviews {
    CGSize size = _card.bounds.size;
    CGFloat header = [self menuHeaderHeight];

    _menuHeader.hidden = (header < 1);
    _menuHeader.frame = CGRectMake(0, 0, size.width, header);

    // 返回圆按键：竖直居中，左边距与网格同一套 QPInset（和格子左沿对齐才不显歪）。
    _menuBack.frame = CGRectMake(QPInset, (header - QPMenuBackSize) / 2.0,
                                 QPMenuBackSize, QPMenuBackSize);

    // 🔴 标题居中 = **左右让出同样的宽度**。只让左边（返回键那一侧）会让标题整体偏右，
    //    看着像没对齐。窄卡片（侧边竖排）上让出的宽度还要缩水，否则标题只剩一条缝。
    CGFloat reserve = QPInset + QPMenuBackSize + 10.0;
    CGFloat side = MIN(reserve, MAX(QPInset, (size.width - 120.0) / 2.0));
    _menuTitle.frame = CGRectMake(side, 0, MAX(0, size.width - side * 2.0), header);

    // 分隔线内缩 + 真·发丝线：通栏的 1pt 线在大圆角卡片里像被「截断」，内缩才像分隔。
    CGFloat hair = 1.0 / MAX(1.0, [UIScreen mainScreen].scale);
    _menuSep.frame = CGRectMake(QPInset, MAX(0, header - hair),
                                MAX(0, size.width - QPInset * 2.0), hair);

    // 网格与音量面板**同一块矩形**、互斥显示：两处各算一份 frame，
    // 迟早出现「换回网格时格子偏了半个内边距」。
    // 0.1.26：多页时底部让出页码点那一条（只有一页时是 0，矩形与以前逐点相同）。
    CGFloat dots = [self dotsReservedHeight];
    CGRect content = CGRectMake(0, header, size.width, MAX(0, size.height - header - dots));
    _collection.frame = content;
    _collection.hidden = _volumeMode;
    _volumeView.hidden = !_volumeMode;
    _volumeView.frame = content;

    // 页码点：横向居中、贴在卡片底部那一条里。**一页时 `hidden`，整条不存在**。
    _pageDots.numberOfPages = [self pageCount];
    _pageDots.hidden = (dots <= 0) || _volumeMode;
    if (dots > 0) {
        CGSize fit = [_pageDots sizeThatFits:CGSizeMake(size.width, dots)];
        _pageDots.frame = CGRectMake(floor((size.width - fit.width) / 2.0),
                                     size.height - dots, fit.width, dots);
    }

    // 竖向滚动：只有「内容比可见区高」才允许（老的滚动态）。
    // 0.1.26：翻页态（多页）里每页按一满页高度算过 ⇒ 页内放得下，**不许**再竖向滚 ——
    //    `scrollEnabled = NO` 同时让 collection 自己的 pan 退场，横滑只由 `_cardPan` 接管，
    //    两个 pan 抢同一个手势的坑就不存在了。
    // 音量面板永远不该滚（拖滑块和拖卡片是两件事，别让手势串味）。
    _collection.scrollEnabled = (!_volumeMode) && ([self pageCount] <= 1) &&
        ([self gridContentHeight] > MAX(0, size.height - header - dots) + 0.5);

    // 页数 / 宽度变了 ⇒ 布局和页码点都要跟着重算（序号仍是全局下标，不重排）。
    [_collection.collectionViewLayout invalidateLayout];
    [self syncPageDots];
}

/// 当前这一级内容是否比可见区高（竖向滚动要不要开 / 收起手势要不要让路）。
/// 🔴 0.1.25 之前这里读的是 `_collection.scrollEnabled` —— 现在 `scrollEnabled` 还要表达
///    「翻页时不要自己滚」，一个布尔背两层意思必错，所以拆出来成为独立事实。
- (BOOL)gridNeedsVerticalScroll {
    if (_volumeMode) return NO;
    if ([self pageCount] > 1) return NO;
    return [self gridContentHeight] > MAX(0, _collection.bounds.size.height) + 0.5;
}

/// 按当前 contentOffset 刷新页码点；页号变化才打一行日志（拖动过程每帧都调它）。
- (void)syncPageDots {
    NSInteger pages = [self pageCount];
    _pageDots.numberOfPages = pages;
    _pageDots.hidden = (pages <= 1) || _volumeMode;
    if (pages <= 1) { _lastLoggedPage = 0; return; }
    CGFloat w = _collection.bounds.size.width;
    if (w < 1) return;
    NSInteger p = (NSInteger)llround(_collection.contentOffset.x / w);
    p = MAX(0, MIN(pages - 1, p));
    _pageDots.currentPage = p;
    if (p != _lastLoggedPage) {
        _lastLoggedPage = p;
        QPLog(@"[panel] 翻页 → 第 %ld/%ld 页", (long)(p + 1), (long)pages);
    }
}

/// 把 contentOffset 夹回合法页（旋转 / 换级之后页数会变）。
- (void)clampPageOffset {
    CGPoint o = _collection.contentOffset;
    CGSize cs = _collection.contentSize;
    CGFloat maxX = MAX(0, cs.width - _collection.bounds.size.width);
    if (o.x > maxX + 0.5 || o.x < -0.5) {
        _collection.contentOffset = CGPointMake(MIN(MAX(0, o.x), maxX), o.y);
    }
    [self syncPageDots];
}

/// 分页拖动跟手：dx = 手指横向位移（往左为负 ⇒ 去下一页）。
/// 到边界之后给三分之一阻力（跟手但不穿帮），松手再弹回。
- (void)applyPagingDragDelta:(CGFloat)dx {
    CGFloat w = _collection.bounds.size.width;
    NSInteger pages = [self pageCount];
    if (w < 1 || pages <= 1) return;
    CGFloat x = _pagingStartOffset - dx;
    CGFloat maxX = (pages - 1) * w;
    if (x < 0) x /= 3.0;
    else if (x > maxX) x = maxX + (x - maxX) / 3.0;
    _collection.contentOffset = CGPointMake(x, 0);
    [self syncPageDots];
}

/// 松手：位移超过 1/4 页或甩得够快就翻一页（方向优先看速度，其次看位移），
/// 否则弹回当前页。⚠️ 页码钳在 0…pages-1 —— 第一页往后拖、最后一页往前拖只会弹回。
- (void)settlePagingWithVelocityX:(CGFloat)vx translationX:(CGFloat)dx {
    CGFloat w = _collection.bounds.size.width;
    NSInteger pages = [self pageCount];
    if (w < 1 || pages <= 1) return;
    NSInteger cur = (NSInteger)llround(_pagingStartOffset / w);
    cur = MAX(0, MIN(pages - 1, cur));
    NSInteger page = cur;
    BOOL past = fabs(dx) > w * 0.25;
    BOOL flick = fabs(vx) > 700.0;
    if (past || flick) {
        NSInteger dir = (fabs(vx) > 100.0) ? (vx < 0 ? 1 : -1) : (dx < 0 ? 1 : -1);
        page = cur + dir;
    }
    page = MAX(0, MIN(pages - 1, page));
    [UIView animateWithDuration:0.26
                          delay:0
         usingSpringWithDamping:0.88
          initialSpringVelocity:0
                        options:UIViewAnimationOptionBeginFromCurrentState |
                                UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        self->_collection.contentOffset = CGPointMake(page * w, 0);
    } completion:^(BOOL finished) {
        [self syncPageDots];
    }];
}

- (void)layoutPanel {
    CGRect r = [self cardRectInWindow];
    if (CGRectGetWidth(r) < 1 || CGRectGetHeight(r) < 1) return;

    // 🔴 卡片坐标 = 屏幕矩形 − 窗口原点（`cardRectInWindow` 那一句）。窗口铺满时原点 0，
    //    窗口收成卡片大小时原点正好是卡片原点 ⇒ 卡片落在 (0,0)，视觉位置一动不动。
    //    两态共用一条路，就不会出现「收回窗口后卡片跳到左上角」。
    _card.frame = r;
    _blur.frame = _card.bounds;
    [self layoutCardSubviews];
    [_collection.collectionViewLayout invalidateLayout];
}

#pragma mark - 滑动收起

/// 这次拖动在「收起方向」上的位移。正值 = 正在往回收的方向走，负值 = 反方向。
static CGFloat QPCardDragDistance(QPAnchor anchor, CGPoint t) {
    switch (anchor) {
        case QPAnchorTop:   return -t.y;
        case QPAnchorLeft:  return -t.x;
        case QPAnchorRight: return  t.x;
        default:            return  t.y;      // bottom
    }
}

/// 只保留收起方向上的位移：反方向一律做不到 0，否则可以把面板拖到屏幕中间。
static CGAffineTransform QPCardDragTransform(QPAnchor anchor, CGPoint t) {
    CGFloat d = QPCardDragDistance(anchor, t);
    if (d < 0) d = 0;
    switch (anchor) {
        case QPAnchorTop:   return CGAffineTransformMakeTranslation(0, -d);
        case QPAnchorLeft:  return CGAffineTransformMakeTranslation(-d, 0);
        case QPAnchorRight: return CGAffineTransformMakeTranslation(d, 0);
        default:            return CGAffineTransformMakeTranslation(0, d);
    }
}

static CGFloat QPCardDragVelocity(QPAnchor anchor, CGPoint v) {
    switch (anchor) {
        case QPAnchorTop:   return -v.y;
        case QPAnchorLeft:  return -v.x;
        case QPAnchorRight: return  v.x;
        default:            return  v.y;
    }
}

/// 手势要不要开始。三条判据，缺一条就会出三种毛病：
///   ① 方向不对也让开始 ⇒ 面板能被拖离屏幕，松手又弹回来，看着像「面板在乱动」；
///   ② 不判网格滚动边界 ⇒ 内容多的时候向下拖是「翻页」，却被我们当成关闭，
///      用户想往上翻一格结果面板缩走了；
///   ③ 0.1.26：多页时不判主轴 ⇒ 拇指往左滑带一点向下弧线就被当成拖走关闭，
///      想翻页结果面板缩走了。
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)g {
    if (g != _cardPan) return YES;

    CGPoint v = [_cardPan velocityInView:self.view];

    // 0.1.26 翻页：横向**明显**占优 ⇒ 这一下归翻页（卡片不动、不收起、窗口不用铺满）。
    // 🔴 必须先判主轴再判收起方向 —— 反过来的话「往左滑」在 bottom/top 锚点上
    //    只要带一点向下分量就已经被 `QPCardDragVelocity` 判成收起方向了。
    if ([self pageCount] > 1 && fabs(v.x) > fabs(v.y) * QPPageAxisRatio) {
        _pagingDrag = YES;
        _pagingStartOffset = _collection.contentOffset.x;
        return YES;
    }
    _pagingDrag = NO;

    if (QPCardDragVelocity(_anchor, v) <= 0) return NO;

    if ([self gridNeedsVerticalScroll]) {
        if (_anchor == QPAnchorBottom) {
            CGFloat top = -_collection.adjustedContentInset.top;
            if (_collection.contentOffset.y > top + 0.5) return NO;    // 还没滚到顶 ⇒ 这一拖是翻页
        } else if (_anchor == QPAnchorTop) {
            CGFloat bottom = _collection.contentSize.height - _collection.bounds.size.height
                           + _collection.adjustedContentInset.bottom;
            if (_collection.contentOffset.y < bottom - 0.5) return NO;
        }
        // 竖排（left/right）：收起方向是水平、滚动是竖直，互不冲突 ⇒ 直接放行。
    }

    // 放行之前把窗口铺满：稳态窗口只有卡片那么大，卡片往外一滑就被窗口边界裁掉，
    // 表现是「拖不动 / 卡片被啃掉一块」。此刻手指还没产生位移，卡片视觉位置不变；
    // 之后 `translationInView:self.view` 量的是同一坐标系里两点的差，窗口变大不影响。
    if (self.onNeedFullScreenWindow) self.onNeedFullScreenWindow(YES);
    return YES;
}

- (void)handleCardPan:(UIPanGestureRecognizer *)g {
    switch (g.state) {
        case UIGestureRecognizerStateChanged: {
            // 0.1.26：翻页拖动只动内容、不动卡片。
            if (_pagingDrag) {
                [self applyPagingDragDelta:[g translationInView:self.view].x];
                break;
            }
            // 跟手移动：不跟手的话「滑动关闭」只是「滑动后等它自己关」，
            // 手指和卡片对不上，用户会以为手势没被接住。
            _card.transform = QPCardDragTransform(_anchor, [g translationInView:self.view]);
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled: {
            // 0.1.26：翻页拖动松手 ⇒ 按位移/速度停到某一页，卡片一个字都不动。
            if (_pagingDrag) {
                _pagingDrag = NO;
                [self settlePagingWithVelocityX:[g velocityInView:self.view].x
                                   translationX:[g translationInView:self.view].x];
                break;
            }
            CGFloat dist  = QPCardDragDistance(_anchor, [g translationInView:self.view]);
            CGFloat vel   = QPCardDragVelocity(_anchor, [g velocityInView:self.view]);
            CGFloat span  = QPAnchorIsSide(_anchor) ? _card.bounds.size.width : _card.bounds.size.height;
            BOOL far  = dist > MAX(60.0, span * 0.25);
            BOOL fast = vel > 700.0;      // 甩一下也算，别要求一定要拖够距离
            if (far || fast) {
                QPLog(@"[panel] 滑动收起 anchor=%@ dist=%.0f vel=%.0f", QPAnchorName(_anchor), dist, vel);
                if (self.onDismiss) self.onDismiss();
                // 收起的动画交给 dismissAnimatedWithCompletion：它从**当前 transform**
                // 接着往回收方向走，不会先跳回原位。
            } else {
                [UIView animateWithDuration:0.28
                                      delay:0
                     usingSpringWithDamping:0.82
                      initialSpringVelocity:0
                                    options:UIViewAnimationOptionBeginFromCurrentState |
                                            UIViewAnimationOptionAllowUserInteraction
                                 animations:^{
                    self->_card.transform = CGAffineTransformIdentity;
                } completion:^(BOOL finished) {
                    // 弹回原位之后窗口才能收回卡片大小。动画中途收会把还在外面的半张卡裁掉；
                    // finished == NO 说明这次回弹被下一次拖动接手了，那时候窗口必须保持铺满。
                    if (finished && self.onNeedFullScreenWindow) self.onNeedFullScreenWindow(NO);
                }];
            }
            break;
        }
        default:
            break;
    }
}

- (void)handleCardLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;   // 同上：每个状态都会回调
    UIImpactFeedbackGenerator *fb =
        [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [fb impactOccurred];
    [self presentSettings];
}

/// 「这一下没发出去」的反馈：卡片横向抖两下 + 错误触觉。
/// 不用弹窗：弹窗会盖住面板、还要用户再点一次关掉，为一句「值没填」太重。
- (void)cardDeniedFeedback {
    UINotificationFeedbackGenerator *fb = [[UINotificationFeedbackGenerator alloc] init];
    [fb notificationOccurred:UINotificationFeedbackTypeError];

    // 🔴 抖 `layer.position.x`（不是 view 的 transform）：卡片的 transform 归
    //    弹出/拖动动画所有，在这儿改它会被下一次动画按 BeginFromCurrentState 收走，抖到一半就停。
    //    position 的动画只作用在 presentation layer，模型值不动 ⇒ 动画结束自然回位。
    CGPoint p = _card.layer.position;
    CAKeyframeAnimation *shake = [CAKeyframeAnimation animationWithKeyPath:@"position.x"];
    shake.values = @[ @(p.x), @(p.x - 9.0), @(p.x + 8.0), @(p.x - 6.0), @(p.x + 4.0), @(p.x) ];
    shake.duration = 0.28;
    shake.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
    [_card.layer addAnimation:shake forKey:@"qp.denied"];
}

- (void)presentSettings {
    // 🔴 打开前先把内存拷贝对齐磁盘：config.plist 可能被 Filza / ssh 改过，
    //    拿着旧拷贝去写就会把外面的改动静默覆盖掉。
    [[QPStore shared] reload];

    // 🔴 上一轮如果留下东西（设置页 / 确认 alert / 孤儿键盘），这时候再 present 会**直接失败**：
    //    UIKit 只会打一行 "already presenting"，界面上什么都不发生 ——
    //    用户看到的就是「长按没弹出设置，只弹了个键盘」。先清干净再来。
    QPDismissKeyboard();
    if (self.presentedViewController) {
        [self dismissViewControllerAnimated:NO completion:nil];
    }

    QPSettingsViewController *vc = [[QPSettingsViewController alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    // 自定义 window 里 pageSheet 的高度算不准，用 fullScreen 最稳。
    nav.modalPresentationStyle = UIModalPresentationFullScreen;
    // 🔴 v0.0.69 磨砂页要透出底下的桌面：nav 容器本身必须透明。
    //    UINavigationController.view 默认带不透明底色，不设这一句，
    //    表格那层磨砂磨到的只是 nav 的实色 ⇒ 磨砂白做。
    nav.view.backgroundColor = [UIColor clearColor];

    __weak typeof(self) weakSelf = self;
    // v0.1.64：关闭转场起步时让面板同步淡入，与设置页向下滑落并行。
    vc.onWillDismiss = ^{
        QPPanelController *s = weakSelf;
        if (s) [s setPanelFadedForModal:NO];
    };
    vc.onFinish = ^{
        QPPanelController *s = weakSelf;
        if (!s) return;
        // 只刷新内容，不重放弹出动画：面板一直在，重播一次既打断视线也显得多余。
        QPLog(@"[settings] 设置页已关闭 ⇒ 刷新面板（不重放动画）");
        // 面板重新露出来：弹设置页时被淡掉了，这里必须复原，否则关掉设置页是空的。
        [s setPanelFadedForModal:NO];
        [s refreshWithConfig:[QPConfig shared] anchor:s->_anchor];
        // 🔴 关掉之后必须立刻把窗口收回卡片大小：设置页是全屏的，它要求窗口铺满，
        //    而窗口铺满 = 桌面那一圈又点不动了。这一步漏掉，用户就会看到「进过设置页之后
        //    面板外面点不动」，且只有 respring 能恢复。
        [s modalGone];
    };

    QPLog(@"[settings] 打开设置页 buttons=%lu", (unsigned long)[QPStore shared].buttons.count);
    // 和弹出同时进行：设置页是磨砂透明的，面板不淡就会在它磨砂后面露出自己的格子。
    [self setPanelFadedForModal:YES];
    [self presentModalViewController:nav];
}

/// 弹出 / 关闭设置页时浓淡面板自身。
/// 🔴 设置页全屏且磨砂半透明：它底下压着谁，磨砂就把谁糊出来 —— 和设置页内部「残影是主页」
///    是同一个病。面板不淡，用户在设置页背景里能看到自己的按钮格子。
/// 🔴 淡的是本 VC 的 `view`（卡片、格子、遮罩全在里面）；modal 的容器是系统另建的，
///    不在 self.view 里，所以不会被一起淡掉。
/// 🔴 弹的时候用动画，时长取 0.40s：系统 modal 的 coverVertical 约 0.5s，
///    比它略快一点才能保证「设置页盖满时面板已经不在」——慢了会在磨砂后面留残影，
///    快了（试过 0.28s）会先露出一截空桌面再被设置页盖上。
/// 🔴 v0.1.64：关的时候也走动画 —— `onWillDismiss` 在系统 dismiss 起步时触发，
///    0.36s 淡入与 coverVertical 滑落同步，和弹出时的 0.40s 淡出对称；
///    `onFinish` 里再调一次是兜底（BeginFromCurrentState，不会重播）。
- (void)setPanelFadedForModal:(BOOL)faded {
    [UIView animateWithDuration:faded ? 0.40 : 0.36
                          delay:0
                        options:UIViewAnimationOptionBeginFromCurrentState
                     animations:^{ self.view.alpha = faded ? 0.0 : 1.0; }
                     completion:nil];
}

/// 弹 modal 前把窗口铺满：全屏 modal 的容器就是这块窗口，窗口只有卡片大小时，
/// 设置页会被裁成卡片高度、周边的 padding 区也点不到。
/// 🔴 铺满 / 收回必须成对，收回走 `modalGone`（alert 是自己收的，没有 dismiss 回调可挂）。
- (void)presentModalViewController:(UIViewController *)vc {
    if (self.onNeedFullScreenWindow) self.onNeedFullScreenWindow(YES);
    [self presentViewController:vc animated:YES completion:nil];
}

/// modal 关掉之后把窗口收回卡片大小。
- (void)modalGone { [self modalGoneAttempt:0]; }

- (void)modalGoneAttempt:(NSInteger)attempt {
    if (!self.onNeedFullScreenWindow) return;
    if (self.presentedViewController) {
        // alert 的 action 回调理应在「已收起」之后，但真机上有排在收起动画中间的可能；
        // 那一帧收窗口会把正在消失的 alert 裁一刀。等一拍再确认，最多补两次。
        if (attempt >= 2) return;
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            QPPanelController *s = weakSelf;
            if (s) [s modalGoneAttempt:attempt + 1];
        });
        return;
    }
    self.onNeedFullScreenWindow(NO);
}

- (BOOL)isPresenting { return _presenting; }

- (void)presentAnimatedWithCompletion:(void (^ _Nullable)(void))completion {
    _presenting = YES;

    QPPopSpec spec = QPPopSpecMake(_config.popStyle, _config.popDuration);

    _card.alpha = 1;

    if (spec.duration <= 0) {          // none：直接到位，别留一帧「还在外面」的残影
        _card.transform = CGAffineTransformIdentity;
        if (completion) completion();
        return;
    }

    if (spec.jelly != QPJellyNone) {
        // 果冻：每帧一个**绝对**变换（含非等比缩放 + 位移），不用 spring。
        QPJellySpec js = QPJellySpecFor(spec.jelly);
        int n = (js.beats > 0) ? js.beats * 2 : 1;
        // 🔴 第 0 帧（压扁）必须和 `alpha = 1` 落在同一帧：先把 transform 跳过去，再起动画。
        //    否则会先看到一帧正常比例的卡片，然后才被压扁 —— 那一下很显眼。
        _card.transform = QPJellyFrame(spec, _anchor, 0);
        [UIView animateKeyframesWithDuration:spec.duration
                                       delay:0
                                     options:UIViewKeyframeAnimationOptionAllowUserInteraction |
                                             UIViewKeyframeAnimationOptionBeginFromCurrentState
                                  animations:^{
            // 🔴 别把这层写成 weakSelf/strongify：`addKeyframeWithRelativeStartTime:` 的块
            //    是**当帧同步执行**用来取目标值的，不存在「异步回来时 self 已经没了」的窗口；
            //    而 `__strong typeof(weakSelf)` 这种写法会把 __weak 和 __strong 叠在一个
            //    变量上，clang 直接报 ownership qualifier 冲突。
            //    块在循环里创建 ⇒ 每次迭代各自捕获当时的 `i`，不会全用最后一次的值。
            for (int i = 1; i <= n; i++) {
                [UIView addKeyframeWithRelativeStartTime:(double)(i - 1) / (double)n
                                        relativeDuration:1.0 / (double)n
                                              animations:^{
                    self->_card.transform = QPJellyFrame(spec, self->_anchor, i);
                }];
            }
        } completion:^(BOOL finished) {
            if (completion) completion();
        }];
        return;
    }

    _card.transform = QPPopStartTransform(spec, _anchor);

    [UIView animateWithDuration:spec.duration
                          delay:0
         usingSpringWithDamping:spec.damping
          initialSpringVelocity:spec.velocity
                        options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        self->_card.transform = CGAffineTransformIdentity;
    } completion:^(BOOL finished) {
        if (completion) completion();
    }];
}

/// 作废上一轮退场的 completion。不在这里动 `_card`：随后的入场动画会按当前值接着播。
- (void)cancelDismissAnimation {
    _dismissToken++;
    QPLog(@"[panel] 退场动画被打断 ⇒ 作废旧 completion token=%lu", (unsigned long)_dismissToken);
}

- (void)dismissAnimatedWithCompletion:(void (^ _Nullable)(void))completion {
    _presenting = NO;
    NSUInteger token = ++_dismissToken;
    // 🔴 这里不能先把 transform 归零：滑动收起时卡片已经被手指拖出去一截，
    //    从当前 transform 接着往回收方向走才连贯（BeginFromCurrentState）。
    //    而且目标位移要把「已经拖出去的这段」加上，否则拖过 90pt 的面板会先往回跳一下。
    CGPoint cur = CGPointMake(_card.transform.tx, _card.transform.ty);
    CGPoint out = QPAnchorOffset(_anchor, 90.0);
    _card.transform = CGAffineTransformMakeTranslation(cur.x, cur.y);   // 只留平移，退出时不带缩放

    [UIView animateWithDuration:0.22
                          delay:0
                        options:UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        self->_card.alpha = 0;
        self->_card.transform = CGAffineTransformMakeTranslation(cur.x + out.x, cur.y + out.y);
    } completion:^(BOOL finished) {
        // 🔴 0.1.24：收起到一半又触发展开时，这一轮已经被 `cancelDismissAnimation` 作废。
        //    旧 completion 若还把 alpha/transform 归位、再调 finishHiding，就会在**新入场动画
        //    进行中**把卡片闪回原位、甚至把窗口提前藏掉 —— 用户看到的就是「面板一闪没了」。
        if (token != self->_dismissToken) {
            QPLog(@"[panel] 旧退场 completion 作废（%lu≠%lu）",
                  (unsigned long)token, (unsigned long)self->_dismissToken);
            return;
        }
        self->_card.alpha = 1;
        self->_card.transform = CGAffineTransformIdentity;
        if (completion) completion();
    }];
}

#pragma mark - 数据源

- (NSInteger)collectionView:(UICollectionView *)cv numberOfItemsInSection:(NSInteger)section {
    return (NSInteger)[self displayedButtons].count;
}

- (UICollectionViewCell *)collectionView:(UICollectionView *)cv cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    QPCell *cell = [cv dequeueReusableCellWithReuseIdentifier:@"QPCell" forIndexPath:indexPath];
    NSArray<QPButton *> *items = [self displayedButtons];
    if (indexPath.item < (NSInteger)items.count) {
        [cell configureWithButton:items[(NSUInteger)indexPath.item]];
    }
    return cell;
}

// 0.1.26：`sizeForItemAtIndexPath:` 已删 —— 格子尺寸现在只在 `QPTileSizeForWidth` 里算一次
//（`QPPageGridLayout` 读它）。分页之后尺寸还跟页/页宽有关，留一个 delegate 方法在外面
// 必然和布局各算一份，而两处差一点的表现就是「右边溢出半个 gap」。

#pragma mark - 点击

/// 卡片是否处在「被手指拖出去」的状态（纯平移，没有缩放）。
/// 🔴 弹出动画的起点是「缩小 + 平移」（`scaleFrom` 0.92），`a`/`d` 分量一定 < 1；
///    拖动用的是纯平移，`a`/`d` 恒为 1。用这个差别把两种位移分开，
///    否则「刚弹出那 0.3 秒里点格子」也会被下面那道闸误拦。
static BOOL QPCardIsDraggedOut(UIView *card) {
    CGAffineTransform t = card.transform;
    if (CGAffineTransformIsIdentity(t)) return NO;
    return t.a > 0.999 && t.d > 0.999;
}

- (void)collectionView:(UICollectionView *)cv didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    [cv deselectItemAtIndexPath:indexPath animated:NO];

    // 🔴 点格子这一下顺手把键盘收掉。
    //    设置页留下的第一响应者如果还活着（输入框被 reload 移出视图树之后就成了孤儿），
    //    它会跟着下一次触摸把键盘重新顶起来 —— 用户看到的是「点哪个按钮都弹键盘」。
    //    在这里清一次是最靠近用户的那个点：能走到这一行，说明这一次点击真的到了格子上。
    QPDismissKeyboard();

    // 🔴 第二道闸（第一道是 `_cardPan.cancelsTouchesInView = YES`）：万一手势成立以后
    //    系统还是把「松手」补发给了格子，这里必须拦住 —— 否则「滑动关面板」会顺手把
    //    手指底下的功能执行掉（真机原话：「滑动关闭的时候，手指是碰到按钮，按钮会生效」）。
    //    判据用**物理事实**而不是标记位：拖动中卡片就是被推出去的状态，落位后就不是。
    //    标记位要自己维护生命周期，这种「看一眼当前状态」的闸门不会漏复位。
    if (QPCardIsDraggedOut(_card)) {
        QPLog(@"[panel] 拖动中忽略了一次格子点击（卡片未归位）");
        return;
    }

    NSArray<QPButton *> *items = [self displayedButtons];
    if (indexPath.item >= (NSInteger)items.count) return;
    QPButton *b = items[(NSUInteger)indexPath.item];

    // 子菜单：**不弹窗，直接在这张卡片里换一级**（v0.0.27）。
    // 旧版是把子项列成 alert 的按钮行 —— 结果子项只有文字、没有图标，跟面板的格子
    // 完全不是一个东西；而且 alert 会把窗口顶到全屏，关掉还要再把窗口收回来。
    if ([[b.action lowercaseString] isEqualToString:@"menu"] && b.items.count) {
        [self pushMenu:b];
        return;
    }

    // 音量面板同理：它在**卡片里**换内容，不弹窗、不收面板。
    // 🔴 放在 `canRunButton:` 之前：音量面板没有"发不发得出去"这回事（它不改前台的 App），
    //    拿 canRun 去问会得到"没有 value ⇒ 发不出去"的错误结论，然后卡片抖一下什么都不发生。
    if ([[b.action lowercaseString] isEqualToString:@"volume"]) {
        [self enterVolumeModeAnimated:YES];
        return;
    }

    if (![QPAction needsConfirmForButton:b]) {
        // 🔴 先问「发不发得出去」，再决定收不收面板。
        //    值没填 / URL 不合法这类情况，收起之后屏幕一片安静 —— 用户只会说「点了没反应」。
        //    保持展开 + 卡片抖一下 + 错误触觉，是这里唯一能给出的可读反馈。
        if (![QPAction canRunButton:b]) {
            QPLog(@"[panel] 动作发不出去 ⇒ 面板保持展开（action=%@ value=(%@)）",
                  b.action, b.value);
            [self cardDeniedFeedback];
            return;
        }
        // 🔴 先收起、再执行（见 QPAction 里的注释）：同步 IPC 放在收起动画之后，
        //    否则「开 App 慢」会变成「面板卡住 + 启动被打断」两件事叠在一起。
        __weak typeof(self) weakSelf = self;

        // ── v0.1.37：通知名动作等面板**真的从屏幕上消失**再发 ────────────────────
        // 用户用触发「冻结截图」的 Darwin 通知名当动作：通知在点下后 +0.05s 就发出了
        // （`performButtonDeferred:` 的固定延迟），而收起动画要 0.22s ⇒ 冻结到的画面里
        // 卡片还半透明、正往屏幕外滑。固定改成「+0.3s 再发」也是猜时长（动画 0.22s，
        // 兜底 0.6s），所以挂 `afterHidden:`：窗口 hidden 之后再让一帧提交完才发。
        if ([[b.action lowercaseString] isEqualToString:@"notify"]) {
            [[QPQuickPanel shared] afterHidden:^{
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    [QPAction performButton:b];
                });
            }];
            QPPanelController *s = weakSelf;
            if (s && s.onDismiss) s.onDismiss();
            return;
        }

        [QPAction performButtonDeferred:b afterDismiss:^{
            QPPanelController *s = weakSelf;
            if (s && s.onDismiss) s.onDismiss();
        }];
        return;
    }

    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:b.title
                                            message:@"这一步会重启桌面，确定继续？"
                                     preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel
                                            handler:^(UIAlertAction *a) {
        [weakSelf modalGone];       // 每个 action 都要把窗口收回来（alert 是自己收的）
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        QPPanelController *s = weakSelf;
        if (!s) return;
        [s modalGone];
        [QPAction performButton:b];
        if (s.onDismiss) s.onDismiss();
    }]];
    [self presentModalViewController:alert];
}

@end

#pragma mark - 顶部弹出后短暂抑制控制中心

// 状态栏下拉有两条 recognizer（statusBarPull / indirectStatusBarPull），
// 只拦 _handleStatusBarPullDownGesture: 时另一条会把控制中心弹出来 ⇒ 面板和控制中心同时出现。
// 用带超时的时间戳而不是 BOOL：任何早退路径都不会把闸门永久卡住。
static CFAbsoluteTime gQPTopSuppressUntil = 0;
static const CFAbsoluteTime QPTopSuppressWindow = 1.0;

/// 兜底：控制中心的 present 可能早于面板展开（两条 recognizer 并行识别），
/// 那时抑制窗口还没置位，拦不住。面板从顶部展开后若控制中心已经开着，主动关掉它。
/// 🔴 只在它确实展示着时才动，且只短路「展示控制中心」这一条路。
static void QPDismissControlCenterIfPresented(void) {
    Class cls = NSClassFromString(@"SBControlCenterController");
    if (!cls) return;
    id cc = nil;
    SEL sie = NSSelectorFromString(@"sharedInstanceIfExists");
    SEL si  = NSSelectorFromString(@"sharedInstance");
    if ([cls respondsToSelector:sie]) {
        cc = ((id (*)(Class, SEL))objc_msgSend)(cls, sie);
    } else if ([cls respondsToSelector:si]) {
        cc = ((id (*)(Class, SEL))objc_msgSend)(cls, si);
    }
    if (!cc) return;
    SEL isp = NSSelectorFromString(@"isPresented");
    if ([cc respondsToSelector:isp] && !((BOOL (*)(id, SEL))objc_msgSend)(cc, isp)) return;
    // 🔴 用 NO：真走到兜底时（控制中心已经下来了），带动画收起会让人看到
    //    「下来又缩回」的过程；瞬间收掉才不会露馅。
    SEL dis = NSSelectorFromString(@"dismissAnimated:");
    if ([cc respondsToSelector:dis]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(cc, dis, NO);
    }
}

#pragma mark - 窗口 + 开关

@interface QPQuickPanel ()
- (void)expandWindowToScreen;
- (void)tightenWindowToCard;
/// 收起的最后一步（幂等）。`hide` 里两路都会调它：动画完成 + 超时兜底。
- (void)finishHiding;
@end

/// 🔴 面板「开着没」只有这一份存储 —— `-[QPQuickPanel isOpen]` 也读它。
///    分两份（实例变量一份、热路径静态一份）就会在动画中途出现两种说法：
///    钩子以为还开着、面板以为已经关了，于是「点外面没反应」或者「点卡片里反而关了」。
///    代价是「全进程只能有一个面板」；哪天要开第二个面板，这里必须改回实例变量。
static BOOL gQPPanelOpen = NO;

/// `showVolume` 在调 `showFrom:` 之前置 YES，`showFrom:` 播弹出动画前读它一次。
/// 🔴 用一个"穿过 showFrom"的一次性标记，而不是给 showFrom 加参数：
///    showFrom 有 6 个调用点（音量键 / 状态栏 / Home 条 / Actra 四个位置 / 设置页返回），
///    加参数等于让每个调用点都表态一次「我要不要音量面板」——它们都不要，只会被抄错。
static BOOL gQPStartInVolume = NO;
/// 面板外那串触摸是否正在被我们吞掉（从第一下按下到所有手指抬起）。
static BOOL gQPSwallowTouch = NO;
/// 面板自己的窗口。**强引用**：它跟进程同寿（收起只是 hidden）。
/// 用弱引用的话，万一为空，「每个窗口都被当成面板外」⇒ 点卡片里也会把面板关掉。
static UIWindow *gQPPanelWindow = nil;

@implementation QPQuickPanel {
    UIWindow *_window;
    QPPanelController *_panel;
    __weak UIWindow *_previousKeyWindow;
    /// 正在收起的标记。**只防重入，不当状态用** —— `finishHiding` 和超时兜底都会清它。
    BOOL _hiding;
    /// 收起轮次。打断/再次 hide 都会 +1 ⇒ 上一轮的两条 `finishHiding` 路都自动失效，
    /// 不会在下一轮动画中途把窗口提前收掉。
    NSUInteger _hideSeq;
    /// 0.1.37：等「窗口已隐藏」再跑的回调（见 `afterHidden:`）。`finishHiding` / 重开面板放行后置 nil。
    void (^_afterHiddenBlock)(void);
}

+ (instancetype)shared {
    static QPQuickPanel *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[QPQuickPanel alloc] init]; });
    return s;
}

+ (BOOL)isSuppressingControlCenter {
    return CFAbsoluteTimeGetCurrent() < gQPTopSuppressUntil;
}

- (BOOL)ensureWindow {
    if (_window && _panel) return YES;
    UIWindowScene *scene = QPActiveWindowScene();
    if (!scene) {
        QPLog(@"[panel] 建窗口失败：当前没有可用 UIWindowScene");
        return NO;
    }
    _panel = [[QPPanelController alloc] initWithNibName:nil bundle:nil];
    _window = [[UIWindow alloc] initWithWindowScene:scene];
    _window.windowLevel = UIWindowLevelAlert + 1;
    _window.backgroundColor = [UIColor clearColor];
    // 🔴 建窗口时先铺满 —— 只有铺满才能量到真实的屏级安全区（刘海 / Home 条），
    //    之后热路径里一直用这份缓存，避免每次展开都要「铺满→量→收回」走一遍。
    _window.frame = scene.coordinateSpace.bounds;
    _panel.screenBounds = scene.coordinateSpace.bounds;
    _window.rootViewController = _panel;
    _window.hidden = YES;
    gQPPanelWindow = _window;      // 面板外触摸的钩子靠它区分「这是我们自己的窗口」

    __weak typeof(self) weakSelf = self;
    _panel.onDismiss = ^{
        QPQuickPanel *s = weakSelf;
        if (s) [s hide];
    };
    // 面板需要「铺满」的三处都从这里回调：弹出动画、滑动跟手、全屏 modal。
    _panel.onNeedFullScreenWindow = ^(BOOL fullScreen) {
        QPQuickPanel *s = weakSelf;
        if (!s) return;
        if (fullScreen) [s expandWindowToScreen];
        else [s tightenWindowToCard];
    };
    QPLog(@"[panel] 窗口已建 level=%.0f", _window.windowLevel);
    return YES;
}

/// 窗口铺满整屏（＝屏幕上没有任何一块属于我们）。动画和 modal 期间才需要。
- (void)expandWindowToScreen {
    if (!_window || !_panel) return;
    CGRect sb = _panel.screenBounds;
    if (CGRectGetWidth(sb) < 1 || CGRectGetHeight(sb) < 1) {
        sb = _window.windowScene.coordinateSpace.bounds;
    }
    if (CGRectGetWidth(sb) < 1 || CGRectGetHeight(sb) < 1) return;
    if (CGRectEqualToRect(_window.frame, sb)) return;
    _window.frame = sb;
    // 🔴 让**窗口**走布局，不是让面板视图走：根视图的 frame 由窗口这一层更新，
    //    只对面板视图 `layoutIfNeeded` 的话它自己的 bounds 还是旧尺寸。
    [_window setNeedsLayout];
    [_window layoutIfNeeded];
}

/// 窗口只占卡片矩形（＝桌面其余区域的事件不再经过我们）。
/// 🔴 这是稳态必须的形态：窗口盖住的地方就是死区，`pointInside:` 救不回来（真机已证）。
- (void)tightenWindowToCard {
    if (!_window || !_panel) return;
    CGRect card = [_panel cardScreenRect];
    if (CGRectGetWidth(card) < 1 || CGRectGetHeight(card) < 1) return;
    // 取整只影响窗口原点；卡片 frame 会按「屏幕矩形 − 窗口原点」重算，视觉位置分毫不动。
    _window.frame = CGRectIntegral(card);
    [_window setNeedsLayout];
    [_window layoutIfNeeded];
}

- (BOOL)isOpen { return gQPPanelOpen; }

- (BOOL)show { return [self showFrom:QPAnchorAuto]; }

- (BOOL)showVolume {
    if (!_window || _window.hidden) gQPPanelOpen = NO;
    if (!gQPPanelOpen) {
        // 面板还没开：让「音量模式」在弹出动画**之前**就设好，卡片一出来就是最终尺寸。
        gQPStartInVolume = YES;
        BOOL ok = [self showFrom:QPAnchorAuto];
        gQPStartInVolume = NO;
        return ok;
    }
    // 已经开着（Actra 手势又触发一次）：就地换内容，走动画。
    [_panel enterVolumeModeAnimated:YES];
    return YES;
}

- (BOOL)showFrom:(QPAnchor)anchor {
    // 🔴 先以**窗口实测**对齐状态，再看布尔：布尔脱钩时（见 `hide` 的注释）这里若照旧
    //    `if (gQPPanelOpen) return YES;`，就会把一个"其实看不见的面板"当成已展开 ——
    //    于是永远不再展开，用户按下拉完全没反应，而日志里还写着"已展开"。
    if (!_window || _window.hidden) gQPPanelOpen = NO;
    if (gQPPanelOpen) return YES;
    if (![self ensureWindow]) return NO;
    // 🔴 0.1.24：上一轮退场动画还在播（窗口仍可见，但 `gQPPanelOpen` 已在 hide 开头翻 NO）。
    //    以前这里直接把 `_hiding` 清 NO 就重新入场，而旧 dismiss 的 completion 0.22s 后照样
    //    把卡片 alpha/transform 归位并调 finishHiding ⇒ 两套动画抢同一张卡，最坏是面板
    //    新入场到一半被旧 completion 藏掉。⇒ 先作废旧 completion，再播新的入场。
    if (_hiding) {
        [_panel cancelDismissAnimation];
        _hideSeq++;             // 上一轮 hide 的超时兜底也一并作废
    }
    // 上一轮若还在"收集中"（兜底还没跑到），这一轮展开要把标记复位，否则下一次 hide 会被幂等挡住。
    _hiding = NO;
    // 0.1.37：收起到一半又被重新展开 ⇒ 上一轮挂着的「等隐藏」回调不能留到下一次收起才跑，当场放行。
    if (_afterHiddenBlock) {
        void (^pending)(void) = _afterHiddenBlock;
        _afterHiddenBlock = nil;
        QPLog(@"[panel] 收起途中重新展开 ⇒ 放行上一轮挂起的 afterHidden");
        pending();
    }
    // 上一轮「面板外触摸」若因为某个异常路径没走到复位（触摸序列被系统取消、
    // 面板在手指还按着时就已经收起），标记会残留 ⇒ 这一轮第一下会被吞掉且不收起。
    // 展开时清一次，比在钩子里猜「现在算不算还按着」可靠。
    gQPSwallowTouch = NO;

    // 🔴 每次展开都重读磁盘：改完 config.plist（列数 / 动画档位 / 按钮）下次一拉就生效，
    //    不用 respring。只读单例不 reload 的话，改了配置却看不到变化 —— 而且日志里
    //    还是旧值，会被误判成「配置没被读」。
    [[QPConfig shared] reload];
    QPAnchor resolved = QPResolveAnchor(anchor, [QPConfig shared]);

    UIWindowScene *scene = QPActiveWindowScene();
    // 收起时要还回去，否则桌面 App 收不到后续事件。
    // 🔴 0.1.24：打断上一轮退场时，此刻 keyWindow 还是**我们自己的面板窗口**；
    //    拿它当"上一个"存下来，下一次收起就会把 key 还给一个正在隐藏的窗口。
    //    自己的窗口不算前任，保留上一轮记下的那个真前任。
    UIWindow *keyNow = scene.keyWindow;
    if (!QPIsPanelWindow(keyNow)) _previousKeyWindow = keyNow;

    // 🔴 顺序不能换：铺满 → 可见 → 量安全区 → 布局 → 播动画 → 收成卡片大小。
    //    安全区只有「铺满且可见」的窗口才报真值；而动画期间窗口必须铺满，
    //    否则卡片往外滑的那一截会被窗口边界裁掉。稳态再收回卡片大小。
    [self expandWindowToScreen];
    _window.hidden = NO;
    [_window makeKeyAndVisible];
    // 🔴 万一窗口里还留着别的层级（设置页 dismiss 卡在半路、alert 的 view 没拆干净），
    //    它们会盖在面板上面把点击全吃掉 —— 用户看到的就是「点哪个按钮都没反应，只弹键盘」。
    //    展开时把面板视图提到最前，是我们唯一能保证「看得见的面板就是能点的那个」的动作。
    [_window bringSubviewToFront:_panel.view];
    // 🔴 兜底：面板可能在上一次「弹设置页 → 异常路径没关回来」时被淡成 alpha 0。
    //    展开即认定为可见态，否则用户会遇到「面板展开了但什么都没有」。
    _panel.view.alpha = 1.0;
    [_panel syncScreenMetrics];
    // 再铺一次：`screenBounds` 刚被刷新过，建窗之后转过屏的话上一次铺的是旧矩形。
    [self expandWindowToScreen];
    // 🔴 上一次是在**设置页里**被收起的（比如点面板外、或者别的原因 hide），
    //    这次一展开就会直接停在设置页、还带着键盘 ⇒「一叫面板就只弹键盘」。
    //    展开前先把它收掉，永远从按钮列表开始 —— 和 `_menuPath` 每次清空同一个道理。
    //    键盘要单独收一次：它跟第一响应者走，不跟 modal 走。
    QPDismissKeyboard();
    if (_panel.presentedViewController) {
        [_panel dismissViewControllerAnimated:NO completion:nil];
    }
    [_panel refreshWithConfig:[QPConfig shared] anchor:resolved];
    // 0.1.42：VPN 描边要反映「系统当前有没有任意一条连着」，不是上次点按钮那条配置。
    // 展开时异步全量读一次，回来只刷可见格子 —— 不 reload，免得磨砂重建闪一下（0.1.34）。
    BOOL hasVPNButton = NO;
    for (QPButton *b in [QPConfig shared].effectiveButtons) {
        if ([[b.action lowercaseString] isEqualToString:@"vpn"]) { hasVPNButton = YES; break; }
    }
    if (hasVPNButton) [_panel refreshVPNStateVisually];
    // 🔴 由 `showVolume` 预置：refresh 复位了音量模式，这里在**播动画之前**重新设上，
    //    这样卡片是按音量面板的尺寸算出来的，弹出过程不会先矮后长。
    if (gQPStartInVolume) [_panel enterVolumeModeAnimated:NO];

    __weak typeof(self) weakSelf = self;
    [_panel presentAnimatedWithCompletion:^{
        QPQuickPanel *s = weakSelf;
        if (s) [s tightenWindowToCard];
    }];

    gQPPanelOpen = YES;
    // 只有 top 锚点才需要压控制中心：底部那条本来就由 Home 条接管，不碰控制中心。
    if (resolved == QPAnchorTop) {
        gQPTopSuppressUntil = CFAbsoluteTimeGetCurrent() + QPTopSuppressWindow;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ QPDismissControlCenterIfPresented(); });
    }
    QPLog(@"[panel] 已展开 anchor=%@（请求=%@）cols=%ld buttons=%lu pop=%@/%.2fs card=%@ prevKey=%@",
          QPAnchorName(resolved), QPAnchorName(anchor),
          (long)[_panel effectiveColumns],
          (unsigned long)[QPConfig shared].effectiveButtons.count,
          [QPConfig shared].popStyle, [QPConfig shared].popDuration,
          NSStringFromCGRect([_panel cardScreenRect]),
          _previousKeyWindow ? NSStringFromClass([_previousKeyWindow class]) : @"(nil)");
    return YES;
}

- (void)afterHidden:(void (^)(void))block {
    if (!block) return;
    // 🔴 判据用**窗口事实**（`hidden`），不用「刚点过按钮 / `_hiding`」这类标记：
    //    窗口已隐藏 ⇒ 屏幕上已经没有面板，立刻执行；否则挂起，由 `finishHiding` 放行。
    if (!_window || _window.hidden) {
        QPLog(@"[panel] afterHidden 立即执行（窗口本就不可见）");
        block();
        return;
    }
    _afterHiddenBlock = [block copy];
    QPLog(@"[panel] afterHidden 挂起：窗口仍可见，等收起落定再放行");
}

- (void)hide {
    // 🔴 不看 `gQPPanelOpen`，看**窗口到底可不可见**。
    //    布尔一旦和「屏幕上到底有没有面板」脱钩（任何一条提前返回、任何一次动画完成回调没跑
    //    都能造成），后面所有 hide 都会被第一句挡掉 —— 面板永远收不起来，
    //    而**所有清理（收键盘、关设置页、复位吞触摸）都排在那句之后，一起失效**。
    //    真机上的样子就是「点按钮面板不动 + 键盘还盖在上面」。
    if (!_window || _window.hidden) {
        // 已经收着了：只把状态对齐，别重放动画（重放会让 key window 被反复切换）。
        gQPPanelOpen = NO;
        gQPSwallowTouch = NO;
        return;
    }
    if (_hiding) return;                 // 已在收：幂等
    _hiding = YES;
    NSUInteger seq = ++_hideSeq;         // 本轮收起的代次：完成回调/兜底都要认这个代次
    gQPPanelOpen = NO;

    // ① 收键盘。两条一起走，缺一条治不全（见 `QPDismissKeyboard` 的注释）：
    //    第一响应者链治「输入框已被 reload 移出视图树」的孤儿；窗口视图树走正规顺序。
    QPDismissKeyboard();
    [_window endEditing:YES];

    // ② 设置页 / 确认 alert 也是「一处状态」：面板被藏起来它们不会跟着走，
    //    下次展开就会**停在设置页 + 键盘**上。
    UIViewController *modal = _panel.presentedViewController;
    if (modal) {
        // 顺手把 onFinish 摘掉：它里面的 `modalGone` 会把窗口收回**卡片**大小，
        // 而这一刻退场动画正需要窗口**铺满**（收早了卡片会被裁一刀）。
        // 面板内容下次展开时本来就会重新刷（`showFrom:` 里就有），省掉这个回调不影响任何东西。
        if ([modal isKindOfClass:[UINavigationController class]]) {
            UIViewController *root = ((UINavigationController *)modal).viewControllers.firstObject;
            if ([root isKindOfClass:[QPSettingsViewController class]]) {
                // onWillDismiss 也要摘掉：hide 是收面板，不能顺手把面板淡回来
                ((QPSettingsViewController *)root).onWillDismiss = nil;
                ((QPSettingsViewController *)root).onFinish = nil;
            }
        }
        [_panel dismissViewControllerAnimated:NO completion:nil];
    }

    // ③ 退场位移是往屏幕外走的，窗口只有卡片大小时会被裁掉 ⇒ 先铺满。
    [self expandWindowToScreen];
    __weak typeof(self) weakSelf = self;
    [_panel dismissAnimatedWithCompletion:^{
        QPQuickPanel *s = weakSelf;
        if (s && seq == s->_hideSeq) [s finishHiding];
    }];
    // 🔴 ④ 兜底：`UIView` 的动画完成回调在「视图已移出 window / 动画被接管 / 系统关了动画」
    //    这几种情况下**不一定跑**。一次不跑就等于面板永久收不起来 ——
    //    一个偶发失败会被升级成永久故障，所以这里必须自带超时。两路都调 `finishHiding`，
    //    它自己幂等，谁先到都一样。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        QPQuickPanel *s = weakSelf;
        if (s && seq == s->_hideSeq) [s finishHiding];
    });
}

/// 收起的最后一步。**幂等**：动画回调和超时兜底都会进来，只认第一次。
- (void)finishHiding {
    if (!_hiding) return;
    _hiding = NO;
    _window.hidden = YES;
    [self tightenWindowToCard];      // 下次展开会再铺满，稳态一律是「只盖卡片」
    if (_previousKeyWindow) [_previousKeyWindow makeKeyWindow];
    // 吞触摸的标记必须在收起完成时复位：残留一次，下一轮的第一下触摸会被白吞掉。
    gQPSwallowTouch = NO;
    QPLog(@"[panel] 已收起");
    // 0.1.37：等「窗口已隐藏」的回调在这一刻放行（此时收起动画早已跑完、窗口已经不在屏幕上）。
    void (^after)(void) = _afterHiddenBlock;
    _afterHiddenBlock = nil;
    if (after) {
        QPLog(@"[panel] 窗口已隐藏 ⇒ 放行挂起的 afterHidden");
        after();
    }
}

- (BOOL)toggle {
    return [self toggleFrom:QPAnchorAuto];
}

- (BOOL)toggleFrom:(QPAnchor)anchor {
    if (gQPPanelOpen) { [self hide]; return YES; }
    return [self showFrom:anchor];
}

@end

#pragma mark - 面板外触摸（`-[UIWindow sendEvent:]` 的落脚点）

BOOL QPIsPanelOpen(void) { return gQPPanelOpen; }

/// 见 QPPanel.h：窗口**真的**还在屏幕上吗。
/// 🔴 只读一个 `hidden`，不碰 `_hiding`、不碰 `gQPPanelOpen` —— 那两个都是「开始收」
///    的标记，而这条判据问的是「收完了没」，只能由窗口自己回答。
BOOL QPIsPanelWindowVisible(void) {
    if (!gQPPanelWindow) return NO;
    return !gQPPanelWindow.hidden;
}

BOOL QPIsPanelWindow(id window) {
    if (!window || !gQPPanelWindow) return NO;
    return window == gQPPanelWindow;
}

/// 还有手指按着吗（用这一批事件的 `allTouches`，不自己记账）。
static BOOL QPAnyTouchStillDown(UIEvent *event) {
    for (UITouch *t in event.allTouches) {
        UITouchPhase p = t.phase;
        if (p != UITouchPhaseEnded && p != UITouchPhaseCancelled) return YES;
    }
    return NO;
}

/// 这一批事件里有**刚按下**的手指吗。
///
/// 🔴🔴 必须只认 `Began`，这是「弹出来立刻又收了」的唯一原因：
///    把面板拉出来的那根手指还没抬起。面板一展开，它剩下的 Moved/Ended 照样打在**桌面窗口**上
///    （触摸的路由在按下那一刻就定给了哪个窗口）。只拿「不是面板窗口」当条件，
///    这些后续事件就成了「点面板外面」⇒ 同一帧里自己把刚弹出来的面板关掉。
///    手指是在面板出现**之前**按下的，它不属于「点面板外面」；新按下的手指才会重新发 Began。
static BOOL QPAnyTouchBegan(UIEvent *event) {
    for (UITouch *t in event.allTouches) {
        if (t.phase == UITouchPhaseBegan) return YES;
    }
    return NO;
}

/// 这个窗口是不是**文本输入**用的窗口（键盘 / 文本效果层）。
///
/// 🔴🔴 键盘是**独立窗口**（类名 `UIRemoteKeyboardWindow`，内容由单独的键盘进程渲染），
///    它既不是我们的面板窗口，又比面板窗口层级高 ⇒ 只按「不是面板窗口就是面板外」判断，
///    一点键盘就等于「点面板外面」，面板当场收起。
///    v0.0.36 真机症状：长按改名称 → 键盘一弹 → 点一下键盘面板就没了，
///    而键盘那个窗口不跟着走 ⇒「再叫面板一叫就只剩键盘」。
/// 🔴 这类窗口的共同点：**不属于我们这个窗口，但属于这次交互**。
///    以后面板里再出现系统弹出的独立窗口（选择器、系统弹窗），都归到这一条里。
static BOOL QPIsTextInputWindow(id window) {
    static Class kbdCls, fxCls;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        kbdCls = NSClassFromString(@"UIRemoteKeyboardWindow");   // 键盘本体
        fxCls  = NSClassFromString(@"UITextEffectsWindow");      // 放大镜 / 编辑菜单 / 自动填充
    });
    if (kbdCls && [window isKindOfClass:kbdCls]) return YES;
    if (fxCls && [window isKindOfClass:fxCls]) return YES;
    // 类名兜底：系统换过名字、或将来冒出别的键盘窗口类时，别又变成「点键盘就收起」。
    NSString *name = NSStringFromClass([window class]);
    if (!name.length) return NO;
    return [name containsString:@"Keyboard"] || [name containsString:@"TextEffects"];
}

BOOL QPHandleOutsideTouch(UIEvent *event, id window) {
    // 最常见的形态就是这一句：面板关着 ⇒ 一个布尔判断就返回，别去碰 UIEvent。
    if (!gQPSwallowTouch && !gQPPanelOpen) return NO;
    if (!event || event.type != UIEventTypeTouches) return NO;

    // ① 上一串还在吞（面板已经收起，但手指没抬完）⇒ 继续吞到全抬起为止。
    //    🔴 不能「吞了 Began 就把后面放行」：底下的图标收到 TouchesEnded 却没收到
    //       TouchesBegan，最容易的表现是「点桌面偶尔莫名打开一个 App」。
    if (gQPSwallowTouch) {
        if (!QPAnyTouchStillDown(event)) gQPSwallowTouch = NO;
        return YES;
    }

    // ② 面板展开之前就按下的那根手指，它的后续事件一律不管（见 QPAnyTouchBegan 的注释）。
    if (!QPAnyTouchBegan(event)) return NO;

    // ③ 键盘 / 文本效果层：不属于我们这个窗口，但属于这次交互 ⇒ **不算**面板外。
    //    放行（返回 NO），键盘照常收到这次点击。
    if (QPIsTextInputWindow(window)) return NO;

    // ④ 新按下的手指、又不在面板窗口上 ⇒ 这才是「点面板外面」：收起面板。
    //    吞掉是刻意的 —— 面板外那一下只负责「关掉面板」，不顺带点到下面的东西。
    //
    // 🔴 0.1.08：这个行为做成设置项了（`dismissOnOutsideTap`，默认 YES）。
    //    关掉时必须在**置 swallow 标记和 hide 之前**就放行 —— "关掉"的语义是
    //    「我们的手完全不在这条路上」，若只跳过 hide 却仍然吞，用户会发现
    //    「点了外面没关、但也没点到图标」，那等于开关半残。
    if (![QPConfig shared].dismissOnOutsideTap) return NO;

    gQPSwallowTouch = YES;
    QPLog(@"[panel] 面板外触摸 ⇒ 收起（这一串触摸一并吞掉，不点到底下的图标）");
    [[QPQuickPanel shared] hide];
    if (!QPAnyTouchStillDown(event)) gQPSwallowTouch = NO;
    return YES;
}
