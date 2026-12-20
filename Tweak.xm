// QuickPanel · SpringBoard 侧
//
// 设计原则（从原包 HelloQS 的手势链里学到的）：
//   ① 只挂「系统本来就会走」的入口，命中后**自己判方向**，方向对了才换成我们面板；
//      不对就 %orig 原样放行 —— 不整条替换系统手势。
//   ② 装上 / 调用分两行日志：hook 装上不等于有人走这条路。
//   ③ 面板窗口只有一个（QPQuickPanel），触发器只调它。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <string.h>    // strcmp：零唤醒动画装刀前比方法签名（v0.1.50）
#import <unistd.h>

#import "QPConfig.h"
#import "QPAction.h"      // QPEnsureFCTraceMarker()
#import "QPPanel.h"
#import "QPActraProvider.h"
#import "QPShortcutCatalog.h"
#import "QPVolumeKeyTrigger.h"
#import "QPVolumeTimer.h"   // QPVolumeTimerRestoreAll()：respring 后接回未到点的定时器

#pragma mark - 进程闸门

// 🔴 本 dylib 注入两个进程（见 QuickPanel.plist）：
//    com.apple.springboard = 面板本体；
//    com.apple.Preferences  = **只借它的权限**读快捷指令库（SpringBoard 被沙箱拒 EPERM）。
//    原版 HelloQuickPanel 也是这两个进程 —— 它的选择器跑在 PreferenceBundle 里，所以不撞沙箱。
//    在设置 App 里必须**什么都不做**：不建窗口、不注册 Actra、不跑首次自检、不写会话日志。
static BOOL QPRunningInPreferences(void) {
    static BOOL inPrefs = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        inPrefs = [[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.apple.Preferences"];
    });
    return inPrefs;
}

#pragma mark - 观测小工具

static void QPLogClassPresence(void) {
    NSArray<NSString *> *names = @[
        @"SBGrabberTongue",
        @"SBControlCenterController",
        @"SBFluidSwitcherGestureManager",
    ];
    for (NSString *n in names) {
        Class c = NSClassFromString(n);
        QPLog(@"[class] %-42s %@", n.UTF8String, c ? @"存在" : @"缺失");
    }
}

// 手势会按 Began/Changed/Ended 多次回调。用一次性动作时必须只认 Ended，
// 否则表现为「划一下就反复开关」。日志也要节流：只打 Ended + 头几次。
static BOOL QPPullIsDownwardsAtEnd(UIGestureRecognizer *g, CGFloat minDist, NSString *tag) {
    if (![g isKindOfClass:[UIPanGestureRecognizer class]]) {
        static int nonPan = 0;
        if (nonPan++ < 3) QPLog(@"[%@] 实参不是 pan（%s）", tag, class_getName([g class]));
        return NO;
    }
    UIPanGestureRecognizer *p = (UIPanGestureRecognizer *)g;
    UIGestureRecognizerState st = p.state;
    if (st != UIGestureRecognizerStateEnded) return NO;

    CGPoint t = [p translationInView:p.view];
    QPLog(@"[%@] Ended translation=(%.0f, %.0f) 阈值=%.0f", tag, t.x, t.y, minDist);

    if (t.y < minDist) return NO;                 // 必须向下，且走够距离
    if (fabs(t.x) > fabs(t.y)) return NO;         // 太斜：那是横滑，不是下拉
    return YES;
}

#pragma mark - 触发器：底部 Home 条下拉

%hook SBGrabberTongue

- (void)_handlePullGesture:(id)gesture {
    if (![QPConfig shared].triggerHomeBar) {
        // 内建触发器关掉时：触发权在 Actra 手上，我们既不开面板也不拦，原样放行。
        %orig;
        return;
    }
    if ([gesture isKindOfClass:[UIGestureRecognizer class]]) {
        if (QPPullIsDownwardsAtEnd((UIGestureRecognizer *)gesture, [QPConfig shared].triggerDistance, @"grabber")) {
            QPLog(@"[grabber] 命中 ⇒ 从底部展开面板（不调原实现，避免控制中心同时弹）");
            // 来源决定位置：Home 条在底部 ⇒ 面板从底部横着长出来。
            if ([[QPQuickPanel shared] showFrom:QPAnchorBottom]) return;
            QPLog(@"[grabber] 面板没能展开，原样放行给系统");
        }
    }
    %orig;
}

%end

#pragma mark - 触发器：状态栏下拉的真入口（iOS 16 实测链）
//
// 🔴🔴 挂错类的教训：状态栏下拉**不走** SBControlCenterController 的那把方法，
//    真入口是 SBCoverSheetSlidingViewController -_handlePresentGesture:
//    （LineageQS 真机实现 + iOS17 头文件双重确认）。原来挂 SBControlCenterController
//    那把永远不命中 ⇒ 每次都 %orig ⇒ 面板没出来、控制中心照常弹。
//    这里 Began 只标记，Ended 才判方向并决定接管还是放行。

// 本次下拉是否归我们。Began 决定接管后，Changed/Ended 都不调 %orig ——
// 否则通知中心会跟着手指先展开，等 Ended 再判方向已经晚了（LineageQS 同款时序）。
static BOOL QPTopPullOwned = NO;

/// 返回 YES = 本次手势归我们，调用方所有状态都必须 return（不 %orig）。
static BOOL QPHandleTopPresentGesture(UIGestureRecognizer *g) {
    if (![QPConfig shared].triggerStatusBar) return NO;
    if (![g isKindOfClass:[UIPanGestureRecognizer class]]) return NO;

    if (g.state == UIGestureRecognizerStateBegan) {
        // 起点必须在屏幕顶边（用 locationInView 的 y； recognizer 的 view 通常是全屏 cover sheet）
        CGPoint p = [(UIPanGestureRecognizer *)g locationInView:g.view];
        CGFloat edge = 80.0;   // 状态栏 + 刘海高度，够宽不会误伤主屏下滑
        QPTopPullOwned = (p.y <= edge);
        return QPTopPullOwned;
    }

    if (!QPTopPullOwned) return NO;   // 不归我们 ⇒ 原样放行

    if (g.state == UIGestureRecognizerStateEnded) {
        QPTopPullOwned = NO;
        // 不复用 Home 条那套：这条链的 recognizer 坐标系可能镜像/间接，
        // 用 translation 与 velocity 双判，任一满足向下即可，避免漏判导致面板又出不来。
        UIPanGestureRecognizer *pan = (UIPanGestureRecognizer *)g;
        CGPoint t = [pan translationInView:pan.view];
        CGPoint v = [pan velocityInView:pan.view];
        CGFloat need = [QPConfig shared].triggerDistance;
        BOOL down = (t.y >= need || v.y >= 300.0) && fabs(t.x) < fabs(t.y) + 40.0;
        if (down) {
            [[QPQuickPanel shared] showFrom:QPAnchorTop];   // 会置抑制窗口 ⇒ 控制中心被拦
        }
    } else if (g.state == UIGestureRecognizerStateCancelled ||
               g.state == UIGestureRecognizerStateFailed) {
        QPTopPullOwned = NO;
    }
    return YES;   // 无论方向对不对，本次下拉都不给通知中心（用户已显式接管）
}

%hook SBCoverSheetSlidingViewController

- (void)_handlePresentGesture:(UIPanGestureRecognizer *)g {
    if (QPHandleTopPresentGesture(g)) return;
    %orig;
}

- (void)_handleIndirectPresentGesture:(UIPanGestureRecognizer *)g {
    if (QPHandleTopPresentGesture(g)) return;
    %orig;
}

%end

#pragma mark - 触发器：状态栏下拉（默认**不接管**）
//
// 🔴 默认放行。Home 条那一路接管掉之后，状态栏下拉就是控制中心**唯一的入口**，
//    再抢就没得用了。要接管得在 config.plist 里显式写 triggerStatusBar = true。

// 状态栏右侧下拉是否正在进行（Began 置位）。控制中心展示的闸门会读它，
// 让控制中心从一开始就不下来 —— 否则等 Ended 再拦，用户会看到「下来又缩回」。
static BOOL QPStatusPullActive = NO;

%hook SBControlCenterController

// 🔴 状态栏下拉有两条 recognizer（statusBarPull / indirectStatusBarPull），
//    只拦 _handleStatusBarPullDownGesture: 时另一条照样弹控制中心。
//    这两把是控制中心「展示」的必经之路（ControlX 同款做法），用面板刚从顶部弹出的
//    抑制窗口当闸门 —— 跟手势名无关，两条路都覆盖。
- (void)presentAnimated:(BOOL)animated {
    // 闸门必须是第一句：抑制窗口（面板已展开）或状态栏下拉进行中（还没展开）
    if (QPStatusPullActive || [QPQuickPanel isSuppressingControlCenter]) return;
    %orig;
}

- (void)presentAnimated:(BOOL)animated completion:(id)completion {
    if (QPStatusPullActive || [QPQuickPanel isSuppressingControlCenter]) return;
    %orig;
}

- (void)_handleStatusBarPullDownGesture:(id)gesture {
    if (![QPConfig shared].triggerStatusBar) {
        QPStatusPullActive = NO;
        %orig;
        return;
    }
    if (![gesture isKindOfClass:[UIGestureRecognizer class]]) {
        %orig;
        return;
    }
    UIGestureRecognizer *g = (UIGestureRecognizer *)gesture;
    if (g.state == UIGestureRecognizerStateBegan) {
        // 源头接管：控制中心连「下来」这一步都不做（旧版是 Ended 才拦，所以看到下来又缩回）
        QPStatusPullActive = YES;
        return;
    }
    if (g.state == UIGestureRecognizerStateCancelled ||
        g.state == UIGestureRecognizerStateFailed) {
        QPStatusPullActive = NO;
        %orig;
        return;
    }
    if (g.state == UIGestureRecognizerStateEnded) {
        BOOL owned = QPStatusPullActive;
        QPStatusPullActive = NO;
        if (owned && QPPullIsDownwardsAtEnd(g, [QPConfig shared].triggerDistance, @"statusbar")) {
            if ([[QPQuickPanel shared] showFrom:QPAnchorTop]) return;
        }
        %orig;
        return;
    }
    // Changed：既然 Began 已接管，这里就不给系统，控制中心不跟手下探
    if (QPStatusPullActive) return;
    %orig;
}

%end

#pragma mark - 面板外触摸：点面板外面就收起

// 🔴 为什么挂 `-[UIWindow sendEvent:]`，而不是给自己的窗口加手势：
//    v0.0.25 之后面板窗口**只占卡片矩形**（窗口盖住的地方就是死区，真机已证），
//    所以面板外的触摸根本不进我们的窗口 —— 自己身上加什么都收不到。
//    而「别的窗口收到触摸」这件事，只有 sendEvent: 这一层能看到。
//
// 🔴 判定用「这个窗口是不是面板自己的窗口」，不做坐标换算：
//    面板窗口只盖卡片 ⇒ 事件走的是我们的窗口就代表按在卡片里；
//    走的是任何别的窗口（桌面 / 状态栏 / 锁屏）就代表按在面板外。
//    坐标换算法在这里不可靠 —— sendEvent: 阶段触摸还没被 hit-test 分配到窗口。
//
// 🔴 代价必须在 README 里写明：前台是**别的 App** 时，面板外的触摸由那个 App 进程
//    接收，SpringBoard 的 sendEvent: 根本不会被调用 ⇒ 那种场景仍然不收起。
//    主页 / 锁屏 / 应用切换器这些跑在 SpringBoard 自己的界面里都正常。
//
// 🔴 这里是最热的路径之一（每一次触摸都过一遍）：先做一次指针比较，
//    再进 C 函数做一两个布尔判断，全程不发消息给单例。

%hook UIWindow

- (void)sendEvent:(UIEvent *)event {
    // 🔴 第二个条件交给 QPHandleOutsideTouch 内部判：键盘 / 文本效果层这些窗口
    //    「不属于我们、但属于这次交互」，必须放行（不然点键盘就等于点面板外）。
    if (!QPIsPanelWindow(self) && QPHandleOutsideTouch(event, self)) {
        return;        // 这一串触摸已被消费：面板关了，也不再传给下面的窗口
    }
    %orig;
}

%end

#pragma mark - 通知不亮屏（v0.1.43；路径来自 mszhangopopop/sst 真机验证）

// sst 拦两处：通知请求问「能不能亮屏」时返回 NO，以及 _turnOnScreen 直接 return。
// 🔴 开关关闭时 %orig 原样放行，系统行为一点不变；设置 App 进程里什么都不做
//    （本 dylib 也注入 com.apple.Preferences，那里没有 SpringBoard 的这些类）。
%hook SBNCScreenController

- (BOOL)canTurnOnScreenForNotificationRequest:(id)request {
    if (!QPRunningInPreferences() && QPToggleIsOn(@"nowake")) return NO;
    return %orig;
}

- (void)_turnOnScreen {
    if (!QPRunningInPreferences() && QPToggleIsOn(@"nowake")) return;
    %orig;
}

%end

#pragma mark - 系统锁定声开关（v0.1.44 初版 / v0.1.45 改为系统真值 / v0.1.47 换真值域与键）

// sst 只拦 `SBLockScreenManager shouldPlayLockSound` 一处；系统「锁定声」这一个开关
// 同时管锁屏和解锁两种提示音（iOS 16/17 运行时头文件里没有单独的 unlock sound 方法）。
// 🔴 v0.1.47：开关真值改成系统真正消费的那把钥匙 —— `com.apple.preferences.sounds` 的
//    `lock-audio`（0.1.46 真机扫描系统 Sounds.plist 的 `LOCK_SOUND_SWITCH` specifier 得来）。
//    关着就返回 NO 兜底（保证关得掉）；开着走 %orig，由系统自己决定。
//    设置 App 进程里什么都不做。
%hook SBLockScreenManager

- (BOOL)shouldPlayLockSound {
    if (!QPRunningInPreferences() && !QPLockSoundEnabled()) return NO;
    return %orig;
}

%end

#pragma mark - 零唤醒动画（v0.1.50；路径来自 mszhangopopop/sst 的 ZeroWakeAnimation.xm）

// 🔴 不动类方法本体，只在签名匹配时挂一把刀：
//    `+backlightFadeDurationForSource:isWake:` 返回 double，参数 NSInteger + BOOL。
//    系统没有这个方法、或签名变了就不装（猜错参数=SIGSEGV，@try 兜不住）。
//    开关存自己的 toggles.plist：关着原样 %orig；开着返回 0（亮屏渐变时长归零）。
static NSString *QPWakeMethodSig(void) {
    Class c = NSClassFromString(@"SBScreenWakeAnimationController");
    if (!c) return nil;
    Method m = class_getClassMethod(c, @selector(backlightFadeDurationForSource:isWake:));
    if (!m) return nil;
    const char *enc = method_getTypeEncoding(m);
    if (!enc) return nil;
    char sig[16];
    NSUInteger n = 0;
    for (const char *p = enc; *p && n < sizeof(sig) - 1; p++) {
        if (*p >= '0' && *p <= '9') continue;      // 压掉偏移数字（QPTypeChars 同一手法）
        sig[n++] = *p;
    }
    sig[n] = 0;
    // arm64 上 BOOL 可能是 'B'（bool）或 'c'（signed char）；NSInteger 可能是 'q' 或 'i'。
    BOOL ok = !strcmp(sig, "d@:qB") || !strcmp(sig, "d@:qc")
           || !strcmp(sig, "d@:iB") || !strcmp(sig, "d@:ic");
    return ok ? [NSString stringWithUTF8String:sig] : nil;
}

%group QPZeroWake

%hook SBScreenWakeAnimationController

+ (NSTimeInterval)backlightFadeDurationForSource:(NSInteger)source isWake:(BOOL)isWake {
    if (!QPRunningInPreferences() && QPToggleIsOn(@"zerowake")) return 0.0;
    return %orig;
}

%end

%end

#pragma mark - 装载

%ctor {
    @autoreleasepool {
        if (QPRunningInPreferences()) {
            // 在设置 App 里只做一件事：借它的权限把快捷指令列表读出来、写进共享缓存。
            // 面板下次打开选择器就能从缓存里列出来（含 identifier）。
            // 🔴 后台队列 + 立刻返回：不许拖慢设置 App 启动，也不许碰它的 UI。
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0), ^{
                [QPShortcutCatalog refreshSharedCache];
            });
            return;
        }

        QPLogSessionBegin();
        QPLog(@"QuickPanel %s ctor: %s", QP_VERSION, __DATE__);

        // 🔴 v0.1.50：一旦用了 `%group`，Logos 不再自动初始化 ungrouped 的 hook
        //    （CI 实测 `error: non-initialized hook group: _ungrouped`）。先补这一行。
        %init;

        // v0.1.50：零唤醒动画的刀只在签名匹配时挂。装上/调用分两行：这里只说「装没装」。
        NSString *wakeSig = QPWakeMethodSig();
        if (wakeSig) {
            %init(QPZeroWake);
            QPLog(@"[zerowake] 装刀 class=SBScreenWakeAnimationController 签名=%@ ⇒ 已装", wakeSig);
        } else {
            QPLog(@"[zerowake] 签名不符/方法不存在 ⇒ 不装");
        }

        // 🔴 v0.0.57：必须在**本进程读 Faircopy 的标记之前**把 `faircopy_debug` 放好。
        //    Faircopy 的 FC_TraceLine 是「每进程首次调用时才读一次标记」，而 0.0.56 把这件事
        //    交给 deb 的 postinst —— 真机日志里出现 `marker 已补建`，说明 SpringBoard 起来时
        //    标记根本不存在，整个进程的 trace 全程关闭，那一轮 `新增 0 行` 零信息量。
        //    构造函数比任何一次呈现决策都早得多，这里补才稳（配置在设置 App 里时不碰）。
        QPEnsureFCTraceMarker();
    QPFCProbeSymbols();          // 同上：符号探测别落在点击路径上

        QPConfig *cfg = [QPConfig shared];   // 载入配置并留下参数日志
        QPLogClassPresence();
        QPLog(@"[config] columns=%ld maxH=%.2f trigger=%.0f homeBar=%d statusBar=%d volKeys=%d/%d pop=%@/%.2fs buttons=%lu selfTest=%d",
              (long)cfg.columns, cfg.maxHeightPercent, cfg.triggerDistance,
              (int)cfg.triggerHomeBar, (int)cfg.triggerStatusBar,
              (int)cfg.triggerVolumeKeys, (int)cfg.volumeKeyKeepsVolume,
              cfg.popStyle, cfg.popDuration,
              (unsigned long)cfg.buttons.count, (int)cfg.selfTestOnce);

        // 注册到 Actra（未安装时只留一行日志，不影响本插件独立工作）。
        [QPActraProvider start];

        // 音量键触发：装刀**永远装**（不管开关开没开）。
        // 🔴 为什么不等开关打开再装：开关是在设置页里改的，而设置页在 SpringBoard 进程里，
        //    改完没有 respring 就再也没有「重启时装刀」的机会了。
        //    所以启动时装好、每次按键在 IMP 里第一句判开关 —— 开关关着就把按键原样交回系统，
        //    代价只是一次布尔判断，换来的是「开关一开立刻生效」。
        [QPVolumeKeyTrigger install];

        // 定时器恢复：respring / 重装 / 崩溃重启之后，盘上那些还没到点的定时器要接回来。
        // 🔴 不能等用户下次打开面板才恢复 —— 用户设了「30 分钟后恢复铃声」然后 respring，
        //    如果他不再打开面板，铃声就会永久静音，而界面上什么线索都没有。
        // 延迟 4 秒：MediaExperience 通常比我们晚就绪，早于它就把 `QPVolumeAvailable()` 探成 NO
        // （内部有重试，但第一次就成功能省掉一轮 5 秒）。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            QPVolumeTimerRestoreAll();
        });

        // 首次安装自检：装完 respring 就能看到面板长什么样、链路通不通。
        // 跑过一次就落标记，之后不再打扰。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (![QPConfig shared].selfTestOnce) return;
            if (access(QP_SHOWN, F_OK) == 0) return;
            [[NSFileManager defaultManager] createFileAtPath:@(QP_SHOWN) contents:[NSData data] attributes:nil];
            QPLog(@"[selftest] 首次启动自检：展开面板 3 秒（只跑这一次）");
            if ([[QPQuickPanel shared] show]) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    [[QPQuickPanel shared] hide];
                    QPLog(@"[selftest] 自检结束");
                });
            }
        });
    }
}
