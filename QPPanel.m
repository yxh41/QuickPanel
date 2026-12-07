#import "QPPanel.h"
#import "QPAction.h"

static const CGFloat QPTileHeight = 78.0;
static const CGFloat QPGap        = 10.0;
static const CGFloat QPInset      = 14.0;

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
- (void)refreshWithConfig:(QPConfig *)config;
- (void)presentAnimated;
- (void)dismissAnimatedWithCompletion:(void (^ _Nullable)(void))completion;
@end

@implementation QPPanelController {
    UIView *_dim;
    UIView *_card;
    UIVisualEffectView *_blur;
    UICollectionView *_collection;
    BOOL _presenting;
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

    _config = [QPConfig shared];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self layoutPanel];
}

- (void)refreshWithConfig:(QPConfig *)config {
    _config = config ?: [QPConfig shared];
    [_collection reloadData];
    [self layoutPanel];
}

- (void)layoutPanel {
    CGSize size = self.view.bounds.size;
    if (size.width < 1 || size.height < 1) return;

    NSInteger cols = MAX(2, _config.columns);
    NSInteger count = (NSInteger)_config.buttons.count;
    NSInteger rows = (count + cols - 1) / cols;
    if (rows < 1) rows = 1;   // 配置里一个按钮都没有时也要给一块空盘，而不是高度 0 的幽灵

    CGFloat safeBottom = self.view.safeAreaInsets.bottom;
    CGFloat cardW = size.width - 32.0;
    CGFloat wanted = QPInset * 2 + rows * QPTileHeight + MAX(0, rows - 1) * QPGap;
    CGFloat maxH = size.height * _config.maxHeightPercent;
    CGFloat cardH = MIN(wanted, MAX(160, maxH));
    CGFloat cardY = size.height - cardH - safeBottom - 14.0;

    _dim.frame = self.view.bounds;
    _card.frame = CGRectMake(16, cardY, cardW, cardH);
    _blur.frame = _card.bounds;
    _collection.frame = _card.bounds;
    _collection.scrollEnabled = (wanted > cardH + 0.5);
    [_collection.collectionViewLayout invalidateLayout];
}

- (void)handleDimTap:(UITapGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateEnded) return;   // 手势会多状态回调，只认 Ended
    if (self.onDismiss) self.onDismiss();
}

- (BOOL)isPresenting { return _presenting; }

- (void)presentAnimated {
    _presenting = YES;
    _dim.alpha = 0;
    _card.alpha = 1;
    _card.transform = CGAffineTransformMakeTranslation(0, 80);
    [UIView animateWithDuration:0.34
                          delay:0
         usingSpringWithDamping:0.86
          initialSpringVelocity:0.5
                        options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        self->_dim.alpha = 1;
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
        self->_card.transform = CGAffineTransformMakeTranslation(0, 80);
    } completion:^(BOOL finished) {
        self->_card.alpha = 1;
        self->_card.transform = CGAffineTransformIdentity;
        if (completion) completion();
    }];
}

#pragma mark - 数据源

- (NSInteger)collectionView:(UICollectionView *)cv numberOfItemsInSection:(NSInteger)section {
    return (NSInteger)self.config.buttons.count;
}

- (UICollectionViewCell *)collectionView:(UICollectionView *)cv cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    QPCell *cell = [cv dequeueReusableCellWithReuseIdentifier:@"QPCell" forIndexPath:indexPath];
    if (indexPath.item < (NSInteger)self.config.buttons.count) {
        [cell configureWithButton:self.config.buttons[(NSUInteger)indexPath.item]];
    }
    return cell;
}

- (CGSize)collectionView:(UICollectionView *)cv
                  layout:(UICollectionViewLayout *)layout
  sizeForItemAtIndexPath:(NSIndexPath *)indexPath {
    CGFloat w = cv.bounds.size.width;
    NSInteger cols = MAX(2, self.config.columns);
    CGFloat usable = w - QPInset * 2 - QPGap * (cols - 1);
    CGFloat itemW = floor(usable / cols);
    return CGSizeMake(MAX(44, itemW), QPTileHeight);
}

#pragma mark - 点击

- (void)collectionView:(UICollectionView *)cv didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    [cv deselectItemAtIndexPath:indexPath animated:NO];
    if (indexPath.item >= (NSInteger)self.config.buttons.count) return;
    QPButton *b = self.config.buttons[(NSUInteger)indexPath.item];

    if (![QPAction needsConfirmForButton:b]) {
        [QPAction performButton:b];
        if (self.onDismiss) self.onDismiss();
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

- (BOOL)show {
    if (_open) return YES;
    if (![self ensureWindow]) return NO;

    [_panel refreshWithConfig:[QPConfig shared]];

    UIWindowScene *scene = QPActiveWindowScene();
    _previousKeyWindow = scene.keyWindow;   // 收起时要还回去，否则桌面 App 收不到后续事件

    _window.hidden = NO;
    [_window makeKeyAndVisible];
    [_panel presentAnimated];
    _open = YES;
    QPLog(@"[panel] 已展开 buttons=%lu prevKey=%@",
          (unsigned long)[QPConfig shared].buttons.count,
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
    if (_open) { [self hide]; return YES; }
    return [self show];
}

@end
