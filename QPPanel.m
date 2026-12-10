#import "QPPanel.h"
#import <objc/message.h>   // objc_msgSend 显式声明（C99 不允许隐式函数声明）
#import "QPAction.h"
#import "QPStore.h"
#import "QPSettings.h"

static const CGFloat QPTileHeight = 78.0;
static const CGFloat QPGap        = 10.0;
static const CGFloat QPInset      = 14.0;

#pragma mark - 弹出动画档位

// 「q 弹」不是靠加大时长做出来的，是靠 **阻尼比 < 1 的过冲**：
// UIView 的 spring 动画 damping 越小过冲越大 —— 0.90 几乎不弹，0.66 弹一下，0.44 明显回弹两下。
// 再叠加一个「起点缩小 + 从下方上移」，放大视觉上的张力。
typedef struct {
    CGFloat damping;     // 阻尼比：1.0 = 不过冲
    CGFloat velocity;    // 初始速度（1.0 ≈ 一拍到位）
    CGFloat scaleFrom;   // 起点缩放
    CGFloat shiftFrom;   // 起点下移 pt
    double  duration;    // 秒；<=0 表示不做动画
} QPPopSpec;

static QPPopSpec QPPopSpecMake(NSString *style, double duration) {
    QPPopSpec s = { 0.66, 1.0, 0.92, 66.0, duration };            // bouncy（默认）
    if ([style isEqualToString:@"none"]) {
        s.damping = 1.0; s.velocity = 0; s.scaleFrom = 1.0; s.shiftFrom = 0; s.duration = 0;
    } else if ([style isEqualToString:@"soft"]) {
        s.damping = 0.90; s.velocity = 0.4;                        // 稳，几乎不回弹
    } else if ([style isEqualToString:@"elastic"]) {
        s.damping = 0.44; s.velocity = 1.8; s.scaleFrom = 0.84; s.shiftFrom = 56.0;
    }
    // 🔴 时长太短会把回弹「压掉」：0.15s 的弹性动画看起来和 soft 没区别。
    //    弹性/回弹档强制给到 0.30s 以上，否则这个开关等于没效果。
    if (s.duration > 0 && s.duration < 0.30) s.duration = 0.30;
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

static CGAffineTransform QPExitTransform(QPAnchor a) {
    CGPoint o = QPAnchorOffset(a, 90.0);
    return CGAffineTransformMakeTranslation(o.x, o.y);
}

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

@interface QPCell : UICollectionViewCell
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *titleLabel;
- (void)configureWithButton:(QPButton *)b;
@end

@implementation QPCell
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.contentView.layer.cornerRadius = 18;
        self.contentView.layer.cornerCurve = kCACornerCurveContinuous;
        self.contentView.backgroundColor = [UIColor colorWithWhite:0.5 alpha:0.16];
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
    _iconView.frame = CGRectMake((w - 30) / 2.0, 13, 30, 30);
    _titleLabel.frame = CGRectMake(6, h - 27, w - 12, 16);
}

- (void)configureWithButton:(QPButton *)b {
    _titleLabel.text = b.title;
    UIImage *img = nil;
    if (b.symbol.length) {
        UIImageSymbolConfiguration *cfg =
            [UIImageSymbolConfiguration configurationWithPointSize:24 weight:UIImageSymbolWeightMedium];
        img = [UIImage systemImageNamed:b.symbol withConfiguration:cfg];
    }
    _iconView.image = img;
    _iconView.hidden = (img == nil);
    // 图标名写错时别让格子变成一块空白：退回首字母。
    if (!img) _titleLabel.text = b.title.length ? b.title : @"?";
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    [UIView animateWithDuration:0.12 animations:^{
        self.contentView.transform = highlighted ? CGAffineTransformMakeScale(0.94, 0.94) : CGAffineTransformIdentity;
        self.contentView.backgroundColor = [UIColor colorWithWhite:0.5 alpha:(highlighted ? 0.30 : 0.16)];
    }];
}
@end

#pragma mark - 面板本体

@interface QPPanelController : UIViewController <UICollectionViewDataSource, UICollectionViewDelegateFlowLayout>
@property (nonatomic, strong) QPConfig *config;
@property (nonatomic, copy) void (^ _Nullable onDismiss)(void);
@property (nonatomic, readonly) BOOL isPresenting;
- (void)refreshWithConfig:(QPConfig *)config anchor:(QPAnchor)anchor;
- (void)presentAnimated;
- (void)presentSettings;
- (NSInteger)effectiveColumns;      // 日志要打出来：竖排/横排用的是不同的列数来源
- (void)dismissAnimatedWithCompletion:(void (^ _Nullable)(void))completion;
@end

@implementation QPPanelController {
    UIView *_dim;
    UIView *_card;
    UIVisualEffectView *_blur;
    UICollectionView *_collection;
    BOOL _presenting;
    QPAnchor _anchor;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor clearColor];

    _dim = [[UIView alloc] init];
    _dim.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.38];
    _dim.alpha = 0;
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleDimTap:)];
    [_dim addGestureRecognizer:tap];
    [self.view addSubview:_dim];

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

    UICollectionViewFlowLayout *layout = [[UICollectionViewFlowLayout alloc] init];
    layout.minimumInteritemSpacing = QPGap;
    layout.minimumLineSpacing = QPGap;
    layout.sectionInset = UIEdgeInsetsMake(QPInset, QPInset, QPInset, QPInset);
    _collection = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:layout];
    _collection.backgroundColor = [UIColor clearColor];
    _collection.dataSource = self;
    _collection.delegate = self;
    _collection.showsVerticalScrollIndicator = NO;
    [_collection registerClass:[QPCell class] forCellWithReuseIdentifier:@"QPCell"];
    [_card addSubview:_collection];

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
    [_collection reloadData];
    [self.view setNeedsLayout];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self layoutPanel];
}

- (void)refreshWithConfig:(QPConfig *)config anchor:(QPAnchor)anchor {
    _config = config ?: [QPConfig shared];
    _anchor = anchor;
    [_collection reloadData];
    [self layoutPanel];
}

/// 当前锚点下实际用几列：横排用 `columns`，竖排用 `sideColumns`（窄卡片塞不下 4 列）。
/// 🔴 布局和 `sizeForItemAtIndexPath:` 必须走**同一个**函数 —— 两处各算一次迟早不一致，
///    表现是格子比卡片宽 / 右边溢出 / 行数算错（高度就跟着错）。
- (NSInteger)effectiveColumns {
    if (QPAnchorIsSide(_anchor)) return MAX(2, MIN(4, _config.effectiveSideColumns));
    return MAX(2, _config.effectiveColumns);
}

- (void)layoutPanel {
    CGSize size = self.view.bounds.size;
    if (size.width < 1 || size.height < 1) return;

    NSInteger cols = [self effectiveColumns];
    NSInteger count = (NSInteger)_config.effectiveButtons.count;
    NSInteger rows = (count + cols - 1) / cols;
    if (rows < 1) rows = 1;   // 配置里一个按钮都没有时也要给一块空盘，而不是高度 0 的幽灵

    UIEdgeInsets safe = self.view.safeAreaInsets;
    CGFloat wanted = QPInset * 2 + rows * QPTileHeight + MAX(0, rows - 1) * QPGap;
    CGFloat maxH = size.height * _config.effectiveMaxHeightPercent;
    CGFloat cardH = MIN(wanted, MAX(160, maxH));

    CGFloat cardW, cardX, cardY;
    if (QPAnchorIsSide(_anchor)) {
        // 竖排：窄卡片。宽度按列数算出来，别用屏宽 —— 窄卡片贴在侧边才像「从那侧长出来」。
        CGFloat tileW = 72.0;
        cardW = QPInset * 2 + cols * tileW + (cols - 1) * QPGap;
        cardW = MIN(cardW, size.width - 32.0);
        cardX = (_anchor == QPAnchorLeft) ? 12.0 : (size.width - cardW - 12.0);
        cardY = safe.top + 12.0;      // 音量键在左上，贴顶部更贴近手感
    } else {
        cardW = size.width - 32.0;
        cardX = 16.0;
        if (_anchor == QPAnchorTop) {
            cardY = safe.top + 12.0;
        } else {
            cardY = size.height - cardH - safe.bottom - 14.0;
        }
    }

    _dim.frame = self.view.bounds;
    _card.frame = CGRectMake(cardX, cardY, cardW, cardH);
    _blur.frame = _card.bounds;
    _collection.frame = _card.bounds;
    _collection.scrollEnabled = (wanted > cardH + 0.5);
    [_collection.collectionViewLayout invalidateLayout];
}

- (void)handleDimTap:(UITapGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateEnded) return;   // 手势会多状态回调，只认 Ended
    if (self.onDismiss) self.onDismiss();
}

- (void)handleCardLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;   // 同上：每个状态都会回调
    UIImpactFeedbackGenerator *fb =
        [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [fb impactOccurred];
    [self presentSettings];
}

- (void)presentSettings {
    // 🔴 打开前先把内存拷贝对齐磁盘：config.plist 可能被 Filza / ssh 改过，
    //    拿着旧拷贝去写就会把外面的改动静默覆盖掉。
    [[QPStore shared] reload];

    QPSettingsViewController *vc = [[QPSettingsViewController alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    // 自定义 window 里 pageSheet 的高度算不准，用 fullScreen 最稳。
    nav.modalPresentationStyle = UIModalPresentationFullScreen;

    __weak typeof(self) weakSelf = self;
    vc.onFinish = ^{
        QPPanelController *s = weakSelf;
        if (!s) return;
        // 只刷新内容，不重放弹出动画：面板一直在，重播一次既打断视线也显得多余。
        QPLog(@"[settings] 设置页已关闭 ⇒ 刷新面板（不重放动画）");
        [s refreshWithConfig:[QPConfig shared] anchor:s->_anchor];
    };

    QPLog(@"[settings] 打开设置页 buttons=%lu", (unsigned long)[QPStore shared].buttons.count);
    [self presentViewController:nav animated:YES completion:nil];
}

- (BOOL)isPresenting { return _presenting; }

- (void)presentAnimated {
    _presenting = YES;

    QPPopSpec spec = QPPopSpecMake(_config.popStyle, _config.popDuration);

    _dim.alpha = 0;
    _card.alpha = 1;
    _card.transform = QPPopStartTransform(spec, _anchor);

    if (spec.duration <= 0) {          // none：直接到位，别留一帧「还在下面」的残影
        _dim.alpha = 1;
        _card.transform = CGAffineTransformIdentity;
        return;
    }

    // 遮罩单独走一条 easeOut：跟着弹簧一起过冲的话，背景会先比卡片更亮再回落，看着像闪了一下。
    [UIView animateWithDuration:0.22
                          delay:0
                        options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction |
                                UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        self->_dim.alpha = 1;
    } completion:nil];

    [UIView animateWithDuration:spec.duration
                          delay:0
         usingSpringWithDamping:spec.damping
          initialSpringVelocity:spec.velocity
                        options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        self->_card.transform = CGAffineTransformIdentity;
    } completion:nil];
}

- (void)dismissAnimatedWithCompletion:(void (^ _Nullable)(void))completion {
    _presenting = NO;
    [UIView animateWithDuration:0.22
                          delay:0
                        options:UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        self->_dim.alpha = 0;
        self->_card.alpha = 0;
        self->_card.transform = QPExitTransform(self->_anchor);
    } completion:^(BOOL finished) {
        self->_card.alpha = 1;
        self->_card.transform = CGAffineTransformIdentity;
        if (completion) completion();
    }];
}

#pragma mark - 数据源

- (NSInteger)collectionView:(UICollectionView *)cv numberOfItemsInSection:(NSInteger)section {
    return (NSInteger)self.config.effectiveButtons.count;
}

- (UICollectionViewCell *)collectionView:(UICollectionView *)cv cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    QPCell *cell = [cv dequeueReusableCellWithReuseIdentifier:@"QPCell" forIndexPath:indexPath];
    if (indexPath.item < (NSInteger)self.config.effectiveButtons.count) {
        [cell configureWithButton:self.config.effectiveButtons[(NSUInteger)indexPath.item]];
    }
    return cell;
}

- (CGSize)collectionView:(UICollectionView *)cv
                  layout:(UICollectionViewLayout *)layout
  sizeForItemAtIndexPath:(NSIndexPath *)indexPath {
    CGFloat w = cv.bounds.size.width;
    NSInteger cols = [self effectiveColumns];
    CGFloat usable = w - QPInset * 2 - QPGap * (cols - 1);
    CGFloat itemW = floor(usable / cols);
    return CGSizeMake(MAX(44, itemW), QPTileHeight);
}

#pragma mark - 点击

- (void)collectionView:(UICollectionView *)cv didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    [cv deselectItemAtIndexPath:indexPath animated:NO];
    if (indexPath.item >= (NSInteger)self.config.effectiveButtons.count) return;
    QPButton *b = self.config.effectiveButtons[(NSUInteger)indexPath.item];

    // 子菜单：不占网格格子，点开列出子按钮。用 alert 而不是 actionSheet ——
    // 自定义 window 里 actionSheet 的 popover 锚点在 iPhone 上会算错位置。
    if ([[b.action lowercaseString] isEqualToString:@"menu"] && b.items.count) {
        UIAlertController *menu =
            [UIAlertController alertControllerWithTitle:b.title message:nil
                                         preferredStyle:UIAlertControllerStyleAlert];
        [menu addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        for (QPButton *sub in b.items) {
            QPButton *captured = sub;
            [menu addAction:[UIAlertAction actionWithTitle:sub.title ?: @"(未命名)"
                                                     style:UIAlertActionStyleDefault
                                                   handler:^(UIAlertAction *a) {
                __weak typeof(self) weakSelf = self;
                [QPAction performButtonDeferred:captured afterDismiss:^{
                    QPPanelController *s = weakSelf;
                    if (s && s.onDismiss) s.onDismiss();
                }];
            }]];
        }
        [self presentViewController:menu animated:YES completion:nil];
        return;
    }

    if (![QPAction needsConfirmForButton:b]) {
        // 🔴 先收起、再执行（见 QPAction 里的注释）：同步 IPC 放在收起动画之后，
        //    否则「开 App 慢」会变成「面板卡住 + 启动被打断」两件事叠在一起。
        __weak typeof(self) weakSelf = self;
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
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        [QPAction performButton:b];
        QPPanelController *s = weakSelf;
        if (s && s.onDismiss) s.onDismiss();
    }]];
    [self presentViewController:alert animated:YES completion:nil];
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

@implementation QPQuickPanel {
    UIWindow *_window;
    QPPanelController *_panel;
    __weak UIWindow *_previousKeyWindow;
    BOOL _open;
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
    _window.rootViewController = _panel;
    _window.hidden = YES;

    __weak typeof(self) weakSelf = self;
    _panel.onDismiss = ^{
        QPQuickPanel *s = weakSelf;
        if (s) [s hide];
    };
    QPLog(@"[panel] 窗口已建 level=%.0f", _window.windowLevel);
    return YES;
}

- (BOOL)isOpen { return _open; }

- (BOOL)show { return [self showFrom:QPAnchorAuto]; }

- (BOOL)showFrom:(QPAnchor)anchor {
    if (_open) return YES;
    if (![self ensureWindow]) return NO;

    // 🔴 每次展开都重读磁盘：改完 config.plist（列数 / 动画档位 / 按钮）下次一拉就生效，
    //    不用 respring。只读单例不 reload 的话，改了配置却看不到变化 —— 而且日志里
    //    还是旧值，会被误判成「配置没被读」。
    [[QPConfig shared] reload];
    QPAnchor resolved = QPResolveAnchor(anchor, [QPConfig shared]);
    [_panel refreshWithConfig:[QPConfig shared] anchor:resolved];

    UIWindowScene *scene = QPActiveWindowScene();
    _previousKeyWindow = scene.keyWindow;   // 收起时要还回去，否则桌面 App 收不到后续事件

    _window.hidden = NO;
    [_window makeKeyAndVisible];
    [_panel presentAnimated];
    _open = YES;
    // 只有 top 锚点才需要压控制中心：底部那条本来就由 Home 条接管，不碰控制中心。
    if (resolved == QPAnchorTop) {
        gQPTopSuppressUntil = CFAbsoluteTimeGetCurrent() + QPTopSuppressWindow;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ QPDismissControlCenterIfPresented(); });
    }
    QPLog(@"[panel] 已展开 anchor=%@（请求=%@）cols=%ld buttons=%lu pop=%@/%.2fs prevKey=%@",
          QPAnchorName(resolved), QPAnchorName(anchor),
          (long)[_panel effectiveColumns],
          (unsigned long)[QPConfig shared].effectiveButtons.count,
          [QPConfig shared].popStyle, [QPConfig shared].popDuration,
          _previousKeyWindow ? NSStringFromClass([_previousKeyWindow class]) : @"(nil)");
    return YES;
}

- (void)hide {
    if (!_open) return;
    _open = NO;
    __weak typeof(self) weakSelf = self;
    [_panel dismissAnimatedWithCompletion:^{
        QPQuickPanel *s = weakSelf;
        if (!s) return;
        s->_window.hidden = YES;
        if (s->_previousKeyWindow) [s->_previousKeyWindow makeKeyWindow];
        QPLog(@"[panel] 已收起");
    }];
}

- (BOOL)toggle {
    return [self toggleFrom:QPAnchorAuto];
}

- (BOOL)toggleFrom:(QPAnchor)anchor {
    if (_open) { [self hide]; return YES; }
    return [self showFrom:anchor];
}

@end
