#import "QPAction.h"
#import "QPShortcutCatalog.h"
#import "QPShortcutRunner.h"
#import "QPPanel.h"          // QPIsPanelWindowVisible()
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>   // objc_msgSend 显式声明（C99 不再允许隐式函数声明）
#import <unistd.h>
#import <dlfcn.h>
#import <mach-o/dyld.h>   // _dyld_image_count：查 Faircopy 的注入器到底有没有进 SpringBoard
#import <notify.h>        // notify_post：Faircopy 官方给外部调用方留的触发广播（不经沙箱/文件）

// 🔴🔴 手电筒**不 import <AVFoundation/AVFoundation.h>**，也不链 AVFoundation。
//    原因（CI 实测）：一旦 import 头文件，clang 的 auto-link 就会把 AVFoundation 整条
//    依赖链拉进来，其中 `CoreAudioTypes.framework` 在 theos 的 iPhoneOS16.5.sdk 里
//    没有可用 stub ⇒ 编译全过、**链接期**报
//      `ld: Could not find or use auto-linked framework 'CoreAudioTypes'`
//      `clang++: error: linker command failed`
//    这种错看着像代码问题，其实是构建配置。
//    SpringBoard 进程本来就把 AVFoundation 加载好了，所以运行时按名字找类就够。
typedef NS_ENUM(NSInteger, QPTorchMode) {
    QPTorchModeOff = 0,
    QPTorchModeOn = 1,
    QPTorchModeAuto = 2,
};

@interface QPAVCaptureDevice : NSObject
+ (instancetype)defaultDeviceWithMediaType:(NSString *)mediaType;
@property (nonatomic, readonly) BOOL hasTorch;
@property (nonatomic, readonly, getter=isTorchAvailable) BOOL torchAvailable;
@property (nonatomic, assign) QPTorchMode torchMode;
- (BOOL)lockForConfiguration:(NSError **)error;
- (void)unlockForConfiguration;
@end

// 私有类的形状按 theos 官方头文件 + 真机验证过的社区实现声明。
// 只声明、不链接对应 framework：这些类在 SpringBoard 里本来就在，靠 objc runtime 找。
@interface QPLSApplicationWorkspace : NSObject
+ (instancetype)defaultWorkspace;
- (BOOL)openApplicationWithBundleID:(NSString *)bundleID;
/// 🔴 `prefs:` / `App-Prefs:` 这类**敏感 URL** 只能从这个入口打开。
///    `UIApplication -openURL:options:completionHandler:` 对它们一律回 success=NO，
///    界面上就是「点了没反应」（completionHandler 里没有任何 UI）。
- (BOOL)openSensitiveURL:(NSURL *)url withOptions:(NSDictionary *)options;
@end

// 🔴 锁屏方法的归属（核对过 theos 官方头文件 + Perseus / PassBy / Clauditis / FaceDown 的实现）：
//   - `SpringBoard -_simulateLockButtonPress` —— theos/headers/SpringBoard/SpringBoard.h:22。
//     模拟电源键，走系统完整的锁屏状态机，和真按电源键是同一条路。
//   - `SBLockScreenManager -lockUIFromSource:withOptions:` —— theos/headers/SpringBoard/SBLockScreenManager.h:9。
//     备路。ipadOSKiosk / ioscpy 里 source 都传 1。
//   - 🔴 `lockDeviceAnimated:` 属于 **SBSLockScreenService**（SpringBoardServices 的 XPC 服务协议），
//     不属于 SBLockScreenManager。旧版挂错类 ⇒ respondsToSelector 恒 NO ⇒ 只震动不锁屏。
// 🔴🔴🔴 这里曾经有一条 `@interface UIView (QPPrivateParent) @property parentViewController`
//    ——为了编过 0.0.59 的探针。**那是错的**：category 声明只是让编译器闭嘴，
//    运行时 `-[UIView parentViewController]` 在不在完全没有保证，而 0.0.59 真机
//    连着三次「点一下 → 安全模式」正是死在这类「编得过但选择器可能不存在」的读法上。
//    ⇒ 要问「父控制器是谁」，走公开的 `nextResponder` 链，别声明私有属性。
@interface QPSpringBoardApp : NSObject
- (void)_simulateLockButtonPress;
@end

@interface QPSBLockScreenManager : NSObject
+ (instancetype)sharedInstance;          // 会按需创建管理器
@property (nonatomic, readonly) BOOL isUILocked;
- (void)lockUIFromSource:(NSUInteger)source withOptions:(NSDictionary *)options;
@end

#pragma mark - 失败反馈

// 用户明确要求「不要加探针日志」，所以「动作没成功」这件事要让他**直接感觉到**，
// 而不是去翻 qp.log：失败震一下（error 那种两短一长）。
static void QPFailFeedback(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UINotificationFeedbackGenerator *fb = [[UINotificationFeedbackGenerator alloc] init];
        [fb notificationOccurred:UINotificationFeedbackTypeError];
    });
}

#pragma mark - 收键盘（不依赖视图树）

void QPDismissKeyboard(void) {
    // `to:nil` = 沿第一响应者链广播，不经过视图树。
    // 🔴 这一句是「孤儿输入框」唯一的解药：那个输入框已经不在任何 window 里，
    //    但仍然占着 firstResponder，键盘就会跟着它反复出现。
    [[UIApplication sharedApplication] sendAction:@selector(resignFirstResponder)
                                               to:nil
                                             from:nil
                                         forEvent:nil];
}

#pragma mark - 打开 App

// SBSLaunchApplicationWithIdentifier(CFStringRef bundleID, Boolean suspended) -> int（0 = 成功）
typedef int (*QPSBLaunchFn)(NSString *, BOOL);

/// 打开 App。两条路，先快后稳。
///
/// 🔴 用 `dlsym` 拿函数指针而不是链接 SpringBoardServices：链接会多一条 framework 依赖，
///    SDK 里未必有 stub（跟 AVFoundation/CoreAudioTypes 那个坑同一个类型）。dyld 缓存里本来就有。
static BOOL QPOpenApp(NSString *bundleID) {
    if (!bundleID.length) return NO;

    static QPSBLaunchFn launchFn = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices",
                         RTLD_LAZY);
        if (h) launchFn = (QPSBLaunchFn)dlsym(h, "SBSLaunchApplicationWithIdentifier");
    });

    if (launchFn) {
        // 这条路直接走 SpringBoard 自己的启动流程，比 LS 那条少一次跨进程往返。
        int err = launchFn(bundleID, NO);
        QPLog(@"[action] app %@ ⇒ SBSLaunch err=%d", bundleID, err);
        if (err == 0) return YES;
        QPLog(@"[action] app %@ ⇒ SBSLaunch 失败，回落 LSApplicationWorkspace", bundleID);
    }

    Class cls = NSClassFromString(@"LSApplicationWorkspace");
    if (!cls) return NO;
    QPLSApplicationWorkspace *ws = [cls defaultWorkspace];
    if (![ws respondsToSelector:@selector(openApplicationWithBundleID:)]) return NO;
    BOOL ok = [ws openApplicationWithBundleID:bundleID];
    QPLog(@"[action] app %@ ⇒ LS %@", bundleID, ok ? @"已发出" : @"被拒");
    return ok;
}

/// 只读诊断 v0.0.53：量「系统认不认这个 URL scheme」，**带对照校准**。
///
/// 🔴 为什么换掉 v0.0.52 的 `applicationsForOpeningURL:`：真机 0.0.52 日志里它直接走了
///    「不可用」分支 —— iOS 16 的 `LSApplicationWorkspace` 上没有这个方法。
///    那版量到的是「我以为的 API 不存在」，不是「有没有人认领」，问题一个字都没回答。
/// 🔴 为什么必须带对照：`canOpenURL:` 在 SpringBoard 里也可能被限制成恒 NO。只量目标
///    一条，读出来 NO 时无法区分「真没人注册这个 scheme」和「这个查询在这儿根本不设防」
///    —— 那又是一条**没有分辨力的读数**，正是本轮反复踩的坑（`prevKey=` 就是这样骗了我一轮）。
///    所以同时量三条，自带分母：
///      · `weixin://`            —— 必然有 App 注册（校准用的「已知阳性」）
///      · `qp-no-such-scheme-zz:` —— 必然没人注册（校准用的「已知阴性」）
///      · 目标                    —— 要问的那条
///    判读：假 scheme=NO 且 weixin=YES ⇒ 校准通过，目标那条可信；
///          假 scheme 也回 YES ⇒ 这个查询在这儿不设防，目标读数无意义。
/// ⚠️ 纯只读：只问不 openURL、不改状态。会用到 UIApplication ⇒ 只在主线程调。
static NSString *QPCanOpen(NSURL *u) {
    if (!u) return @"URL解析失败";
    UIApplication *app = [UIApplication sharedApplication];
    if (!app) return @"无UIApplication";
    return [app canOpenURL:u] ? @"YES" : @"NO";
}

static void QPDiagSchemeClaim(NSString *value) {
    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
    NSString *known = QPCanOpen([NSURL URLWithString:@"weixin://"]);
    NSString *bogus = QPCanOpen([NSURL URLWithString:@"qp-no-such-scheme-zz://x"]);
    NSString *target = QPCanOpen([NSURL URLWithString:value]);
    QPLog(@"[diag] 认领 %@ ⇒ 目标=%@ 校准阳性(weixin)=%@ 校准阴性(假scheme)=%@ +%.0fms",
          value, target, known, bogus, (CFAbsoluteTimeGetCurrent() - t0) * 1000.0);
    // 把校准结论一并写进日志：下次不必再对着一串 YES/NO 猜它到底能不能当证据。
    if (![bogus isEqualToString:@"NO"]) {
        QPLog(@"[diag] 校准失败：假 scheme 也回 %@ ⇒ canOpenURL 在此不设防，目标读数无意义",
              bogus);
    } else if (![known isEqualToString:@"YES"]) {
        QPLog(@"[diag] 校准失败：必然注册的 weixin 也回 %@ ⇒ 查询本身被挡，目标读数无意义",
              known);
    } else {
        QPLog(@"[diag] 校准通过 ⇒ 目标读数可信（YES=有 App 注册该 scheme，NO=没有）");
    }
}

/// 只读诊断 v0.0.53：把 `LSApplicationWorkspace` 方法表里跟 app/url/scheme 有关的名字抄下来。
///
/// 🔴 目的：**一次性问清这个类到底有哪些 API**，而不是再去猜第七个选择器名。
///    猜名字的代价这一轮已经付过两次：`applicationsForOpeningURL:`（不存在）、以及
///    四种发法组合（全无效）。
/// ⚠️ 安全边界：只点一个类、只收名字、命中超过 40 条截断；全部打完才写「结束」这一行
///    —— 没有「结束」就说明中途崩了（尾部 checkpoint）。
static void QPDiagWorkspaceMethods(void) {
    Class cls = NSClassFromString(@"LSApplicationWorkspace");
    if (!cls) { QPLog(@"[diag] 方法表 ⇒ LSApplicationWorkspace 不存在"); return; }
    unsigned int total = 0;
    Method *ms = class_copyMethodList(cls, &total);
    if (!ms) { QPLog(@"[diag] 方法表 ⇒ 拿不到方法表"); return; }
    NSMutableArray *hit = [NSMutableArray array];
    for (unsigned int i = 0; i < total && hit.count < 40; i++) {
        NSString *n = NSStringFromSelector(method_getName(ms[i]));
        if (!n) continue;
        NSString *low = n.lowercaseString;
        if ([low containsString:@"url"] || [low containsString:@"application"] ||
            [low containsString:@"scheme"] || [low containsString:@"install"]) {
            [hit addObject:n];
        }
    }
    free(ms);
    QPLog(@"[diag] 方法表 共 %u 个，命中 %lu：%@", total, (unsigned long)hit.count,
          [hit componentsJoinedByString:@" | "]);
    QPLog(@"[diag] 方法表 结束");
}

/// 等面板窗口**真的**从屏幕上消失，再发公开 `openURL:`。轮询上界约 640ms。
///
/// 🔴🔴🔴 为什么必须等（这是 v0.0.54 唯一的行为改动）：
///    真机 0.0.53 日志里五次尝试，先后顺序与结果 **100% 相关，一个例外都没有**：
///      · faircopy 四次：「公开入口发起」都在「已收起」**之前** ⇒ 全部打不开
///      · 微信 一次：  「已收起」在「公开入口发起」**之前** ⇒ 正常打开
///    机制（读 `yxh41/Faircopy` 源码，`WritingToolsInjector.m`）：Faircopy 的 injector
///    hook 了 `UIApplication` 的两个 `openURL:`，只要 scheme=faircopy、host=panel、
///    当前进程**有前台 key window**，就地弹面板并立刻回 `completion(YES)`，
///    根本不启动 AIGate（所以 `已打开` 只比发送晚 13~53ms）。
///    ⇒ 我发得太早时，那个 key window 就是**我们自己的面板窗口**，
///      面板被弹进这个即将隐藏的窗口里，窗口一 `hidden = YES` 就跟着消失。
///    别的动作看不出这个病：微信只是走 LaunchServices 起 App，不往当前 key window 里弹 UI。
/// 🔴 也解释了 0.0.47 为什么「能打开」、0.0.49（同一份逐字节代码）为什么不能：
///    0.0.47 的敏感探测跑在主线程，白等 37~704ms —— 那段阻塞**恰好**把收起让了过去，
///    发 URL 时窗口已经隐藏。探测快的那些次（37ms）就抢在收起前面发 ⇒ 失败。
///    也就是说：旧版靠「偶然的阻塞时长」蒙对，从没真正保证过顺序。这里把它变成确定性的。
///
/// 🔴 超时兜底：窗口一直不消失也必须发，否则动作永久失效。两路都只发一次。
static const int kQPWaitPanelGoneMaxAttempts = 40;   // 16ms × 40 ≈ 640ms

/// Faircopy 现场探针（v0.0.56，**只读**，不改任何发送行为）。
///
/// 🔴 为什么把 v0.0.55 那套「读票据」整个换掉 —— 它两条读数**一条分辨力都没有**：
///    · `faircopy_panel_claim.json`：读源码（`FC_TryClaimPanelTicket`，3.0.192）才知道，
///      roothide 上它**先问 AIGate 网关** `http://127.0.0.1:5540/metrics?query=claim`，
///      网关答了就把票放在内存里（`gFCPanelClaimViaGateway = YES`）**根本不建文件**。
///      ⇒ 「claim 无」既可能是「没走到抢票」也可能是「走网关抢到了」。零分辨力。
///    · `faircopy_panel_pending.json`：只有 AIGate 那条兜底路才写，且会被 AIGate 自己删。
///      ⇒ 「无」同样两义。两个文件都只能当「有 = 确定」的单向证据。
///    真机 0.0.55 日志恰好印证：六次尝试全是 `pending 无 + claim 无`，可用户说
///    「偶尔面板有出来」—— 同一串读数既对应成功也对应失败，这就是判据本身坏了。
///
/// 这一版改成两样**真能分开**的量：
///   ① **真值**：Faircopy 自己在「真的有一张卡到了屏幕上」时发一条 Darwin 广播
///      `wiki.qaq.faircopy.presented`（源码 `FC_AnnouncePanelPresented`，只在呈现计数
///      0→1 那一下发一次，任何路径都发）。⇒ 每次尝试的成败变成日志里的一个计数，
///      不用再问用户「这次出来没」。
///   ② **原因**：它自己的决策 trace `faircopy_panel.log`，每个闸门都留一行
///      （`SpringBoard stands down, a card is already up elsewhere` /
///        `stand down, this process already has a card up` /
///        `stand down, the ticket belongs to another process` /
///        `ticket won, presenting` / `presenter declined, nothing reached the screen`）。
///      trace 由 `faircopy_debug` 标记控制，而该标记**每个进程只在启动时读一次**
///      ⇒ 必须由 deb 的 `postinst` 在 SpringBoard 起来之前放好（见 layout/DEBIAN/postinst）。
static NSString *const kQPFCDir     = @"/var/mobile/Library/Preferences/wiki.qaq.ai.gate";
static NSString *const kQPFCTrace   = @"/var/mobile/Library/Preferences/wiki.qaq.ai.gate/faircopy_panel.log";
static NSString *const kQPFCMarker  = @"/var/mobile/Library/Preferences/wiki.qaq.ai.gate/faircopy_debug";
static NSString *const kQPFCPending = @"/var/mobile/Library/Preferences/wiki.qaq.ai.gate/faircopy_panel_pending.json";

static CFAbsoluteTime gQPTryT0 = 0;          // 本次尝试起点（算耗时用）
static double gQPTryUnix = 0;                // 本次尝试起点（Unix 秒，用来筛 trace 行）
static int gQPTrySeq = 0;                     // 第几次尝试
static volatile int gQPPresentedSeen = 0;     // 本次尝试收到几次「卡到屏幕」广播
static volatile CFAbsoluteTime gQPPresentedAt = 0;
static double gQPTraceLastEpoch = 0;          // 已经打过的 trace 行时间戳，避免重复打印

/// 🔴 v0.0.64：按「第几次尝试」记账，槽里存的是 **seq 本身**（不是 0/1）。
///
/// 为什么必须多这一层：探针链是**异步且不随新点击中止**的（每次点击各起一条、旧的继续跑完）。
/// 而 `gQPPresentedSeen` 在每次新点击时被清 0 ⇒ 旧链在第 S 次的 +3.2s 醒来时，
/// 读到的已经是第 S+1 次（或更后）的计数 ⇒ 它拿别人的卡当自己的卡，
/// 或拿自己的卡当别人的。「第几次」这个量一旦只存在一个全局计数器里就会串台，
/// 所以按槽记 seq：`槽[seq & 63] == seq` 才等于「**这一次**有卡」。
/// 64 次点击一轮，超过才会覆盖（真到那时日志也不会一天看 64 次）。
#define QP_SEQ_SLOTS 64
static volatile int gQPPresentedSeqOf[QP_SEQ_SLOTS];

/// 「第 seq 次尝试有没有收到过卡到屏幕」。只读，任意线程可调。
static BOOL QPPresentedForSeq(int seq) {
    if (seq <= 0) { return NO; }
    return gQPPresentedSeqOf[seq & (QP_SEQ_SLOTS - 1)] == seq;
}

/// 🔴🔴 v0.0.66：广播必须落在「这次尝试还活着」的时间窗内，超窗的一律不算。
///
/// 0.0.65 那份日志的**第 1 行**就是这条规则的证据：
///     `[diag] 卡到屏幕 第 6 次尝试收到 Faircopy 广播 +2339818ms（累计 2 次）`
/// —— 一次**迟到 39 分钟**的广播（上一个 SpringBoard 进程里留下的 `gQPTryT0`），
/// 被算成「第 6 次尝试的卡，累计 2 次」。两个数都是假的：`+2339818ms` 没有意义，
/// 「累计 2 次」看着就像**两张卡** —— 正是那种会让人往错方向查一整轮的假信号
/// （跟 `[diag] decline` 那次同一个病：**标签条件不等于它量的事**）。
///
/// 窗口取 30s：兜底档 6s、探针最晚 8s，一次尝试 30s 后必然结束了；
/// 而真机最慢的呈现也只到 4.5s，30s 足够宽，不会漏掉任何属于本次的广播。
/// ⛔ 超窗时**不记账**（不写 `gQPPresentedSeqOf`、不动 `gQPPresentedSeen`）：
///    留一个假「有卡」只会让闸门①在下次点击时读到别人的卡。但必须留一行痕迹，
///    否则「广播来过」这件事就静默消失了（静音≠删探针）。
static const double kQPBroadcastWindow = 30.0;

/// 「真的有卡到屏幕」的权威信号。Darwin 广播，回调线程不确定 ⇒ 只置标志 + 记一行，
/// 不碰任何 UI 对象（QPLog 内部自带互斥锁，任意线程安全）。
static void QPFCPresentedCallback(CFNotificationCenterRef center, void *observer,
                                  CFStringRef name, const void *object,
                                  CFDictionaryRef userInfo) {
    if (gQPTryT0 <= 0) { return; }
    double elapsed = CFAbsoluteTimeGetCurrent() - gQPTryT0;
    if (elapsed > kQPBroadcastWindow) {
        QPLog(@"[diag] 广播 迟到/外来：距上次尝试 %.0fs（>%.0fs 窗口）⇒ **不算**到第 %d 次头上"
               "（这条不是我们的卡，别把它读成「两张卡」）",
              elapsed, kQPBroadcastWindow, gQPTrySeq);
        return;
    }
    gQPPresentedAt = CFAbsoluteTimeGetCurrent();
    gQPPresentedSeen = gQPPresentedSeen + 1;
    gQPPresentedSeqOf[gQPTrySeq & (QP_SEQ_SLOTS - 1)] = gQPTrySeq;
    QPLog(@"[diag] 卡到屏幕 第 %d 次尝试收到 Faircopy 广播 +%.0fms（计数器 %d）",
          gQPTrySeq, elapsed * 1000.0, gQPPresentedSeen);
}

static void QPInstallFCPresentedObserver(void) {
    static BOOL done = NO;
    if (done) { return; }
    done = YES;
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                   NULL, QPFCPresentedCallback,
                                   CFSTR("wiki.qaq.faircopy.presented"),
                                   NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    QPLog(@"[diag] 广播 已观察 wiki.qaq.faircopy.presented（这一行出现＝探针装上了）");
}

static NSString *QPFCMarkerState(void) {
    return [[NSFileManager defaultManager] fileExistsAtPath:kQPFCMarker] ? @"有" : @"无";
}

/// 读 trace 的尾部 `back` 字节，切成非空行。文件和基线共用这一处读写，避免两套口径。
static NSArray<NSString *> *QPFCTraceTail(unsigned long long back) {
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:kQPFCTrace error:NULL];
    unsigned long long size = attrs ? [attrs[NSFileSize] unsignedLongLongValue] : 0;
    if (size == 0) { return @[]; }
    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:kQPFCTrace];
    if (!fh) { return @[]; }
    if (back > size) { back = size; }
    NSData *d = nil;
    @try {
        [fh seekToFileOffset:size - back];
        d = [fh readDataToEndOfFile];
    } @catch (NSException *e) {
        d = nil;
    }
    [fh closeFile];
    NSString *txt = d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : nil;
    if (![txt isKindOfClass:[NSString class]]) { return @[]; }
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *raw in [txt componentsSeparatedByString:@"\n"]) {
        NSString *line = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (line.length > 0) { [out addObject:line]; }
    }
    return out;
}

/// 标记文件缺失时补一个（幂等；构造函数里也会调一次，见 QPEnsureFCTraceMarker）。
static void QPFCTouchMarker(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:kQPFCDir]) { return; }      // Faircopy 没装，什么都不动
    if ([fm fileExistsAtPath:kQPFCMarker]) { return; }
    if ([fm createFileAtPath:kQPFCMarker contents:[NSData data] attributes:nil]) {
        QPLog(@"[diag] marker 已补建 faircopy_debug（本进程的 trace 若已关，下一次 respring 才生效）");
    }
}

/// 🔴 v0.0.64：这句改为**每进程只打一次**。
///
/// 0.0.63 的日志里它出现了 5 次（构造函数 1 次 + 每次点击 1 次），每次都印同一句
/// 「faircopy_debug=有」—— marker 是**文件存在性**，同一进程内不会变（要变也得 respring，
/// 那就是新进程、新的一次）。所以重复那 4 行等于用同一句话挤掉别的诊断行
/// （铁律 2：高频行挤掉一次性诊断 ⇒ 一次性的事只准打一次）。
/// ⛔ 不是删探针：构造函数那一枪照打，`QPFCTouchMarker` 每次点击仍然跑（幂等、必要，
///    万一别的进程把 marker 删了它得补回来），只是不再复述读数。
void QPEnsureFCTraceMarker(void) {
    QPFCTouchMarker();
    static BOOL told = NO;
    if (told) { return; }
    told = YES;
    QPLog(@"[diag] marker 本进程检查一次 ⇒ faircopy_debug=%@（有＝本进程 trace 会写；"
           "同一进程内不变，所以这行只出现一次）",
          QPFCMarkerState());
}

/// 一次性环境读数（v0.0.57，只读）：这三个量能直接分开「根本没拦到」和「拦到了但被丢掉」。
///
/// 🔴 为什么要在本地重问一遍：Faircopy 的两个入参我们看不到 ——
///    `FC_ShouldPresentFaircopyPanelInPlace()` 看的是
///      `FC_ForegroundKeyWindow()`（ForegroundActive 场景 + isKeyWindow 的窗口）；
///    `FC_PresentPanelWhenUsable()` 第一句看的是 `applicationState`，**这一处丢弃只写
///    WTILog（NSLog），不写 trace** ⇒ trace 空白既可能是「没拦到」也可能是「被这里丢了」。
///    与其再赌一轮，不如把同样的问题在本地问一遍。
/// 🔴 还要确认注入器在不在：0.0.56 那轮 `trace 新增 0 行` 有一个更朴素的可能 ——
///    Faircopy 的 dylib 压根没进 SpringBoard。枚举已加载镜像一次问清。
static void QPDiagEnvironment(void) {
    static BOOL done = NO;
    if (done) { return; }
    done = YES;

    UIApplication *app = [UIApplication sharedApplication];
    NSInteger st = (NSInteger)app.applicationState;         // 0 Active / 1 Inactive / 2 Background
    static const char *names[] = {"Active", "Inactive", "Background"};
    const char *nm = (st >= 0 && st <= 2) ? names[st] : "?";
    UIWindow *key = nil;
    NSInteger totalScenes = 0, fgScenes = 0;
    for (UIScene *scene in app.connectedScenes) {
        totalScenes++;
        if (![scene isKindOfClass:[UIWindowScene class]]) { continue; }
        UIWindowScene *ws = (UIWindowScene *)scene;
        if (ws.activationState != UISceneActivationStateForegroundActive) { continue; }
        fgScenes++;
        for (UIWindow *w in ws.windows) {
            if (w.isKeyWindow) { key = w; break; }
        }
    }
    QPLog(@"[diag] 环境 state=%ld(%s) 场景=%ld(ForegroundActive=%ld) keyWindow=%@",
          (long)st, nm, (long)totalScenes, (long)fgScenes,
          key ? NSStringFromClass([key class]) : @"无");
    QPLog(@"[diag] 环境 判读 state≠Active ⇒ 被 FC_PresentPanelWhenUsable 丢掉（该处不写 trace）；"
          @"state=Active 且 keyWindow=无 ⇒ 拦截条件不成立，走了 LaunchServices");

    NSMutableArray<NSString *> *hits = [NSMutableArray array];
    uint32_t n = _dyld_image_count();
    for (uint32_t i = 0; i < n; i++) {
        const char *p = _dyld_get_image_name(i);
        if (!p) { continue; }
        NSString *s = [NSString stringWithUTF8String:p];
        if (![s isKindOfClass:[NSString class]]) { continue; }
        if ([s containsString:@"Faircopy"] || [s containsString:@"WritingToolsInjector"]) {
            [hits addObject:[s lastPathComponent]];
        }
    }
    QPLog(@"[diag] 环境 镜像共 %u 个，命中 %lu 个：%@", n, (unsigned long)hits.count,
          hits.count ? [hits componentsJoinedByString:@" | "] : @"（没有 ⇒ 注入器没进 SpringBoard，trace 永远空白）");
}

/// trace 基线：整个文件最后 12 行 + 文件年龄。**每个进程只打一次**，不限时间。
///
/// 🔴 为什么要打一次基线和「年龄」：0.0.56 只打「本次尝试之后新增的行」，于是当 marker
///    在本进程启动时不存在（trace 全程关闭）时，输出就是一句 `新增 0 行` —— 分不出
///    「没写」和「没到那一步」。基线的最后几行 + 年龄能判：这文件最近有没有人写过、
///    上一轮是谁写的（行里有 pid 和 bundle）。
static void QPDiagFCTraceBaseline(void) {
    static BOOL done = NO;
    if (done) { return; }
    done = YES;

    NSFileManager *fm = [NSFileManager defaultManager];
    NSDictionary *attrs = [fm attributesOfItemAtPath:kQPFCTrace error:NULL];
    if (!attrs) {
        QPLog(@"[diag] trace 基线 ⇒ 无 faircopy_panel.log（marker=%@）", QPFCMarkerState());
        return;
    }
    unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
    NSDate *m = attrs[NSFileModificationDate];
    double age = m ? ([[NSDate date] timeIntervalSince1970] - m.timeIntervalSince1970) : -1.0;
    NSArray<NSString *> *lines = QPFCTraceTail(65536);
    NSUInteger from = (lines.count > 12) ? lines.count - 12 : 0;
    QPLog(@"[diag] trace 基线 size=%llu age=%.1fs marker=%@ 共 %lu 行（打最后 %lu 行，不限时间）",
          size, age, QPFCMarkerState(), (unsigned long)lines.count,
          (unsigned long)(lines.count - from));
    for (NSUInteger i = from; i < lines.count; i++) {
        QPLog(@"[diag] trace 基线 | %@", lines[i]);
    }
}

/// 🔴 v0.0.64：pending / trace 两条读数也带 `seq`（第几次点击）。
///    0.0.63 的日志里 `pending r0` 与 `trace r0` 各出现 4 次、内容不同，光看行分不出
///    是哪次点击的（四条探针链交错）。现在归一次点击就能顺着读。
static void QPDiagFCPending(int seq, int round) {
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:kQPFCPending error:NULL];
    if (!attrs) {
        QPLog(@"[diag] pending 第 %d 次 r%d ⇒ 无（两义：没走 AIGate 兜底路，或被 AIGate 自己删了）",
              seq, round);
        return;
    }
    NSDate *m = attrs[NSFileModificationDate];
    double age = m ? ([[NSDate date] timeIntervalSince1970] - m.timeIntervalSince1970) : -1.0;
    NSData *d = [NSData dataWithContentsOfFile:kQPFCPending];
    NSString *t = d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : nil;
    if (![t isKindOfClass:[NSString class]]) { t = nil; }
    if (t.length > 200) { t = [t substringToIndex:200]; }
    QPLog(@"[diag] pending 第 %d 次 r%d ⇒ 有 %lu B age=%.1fs：%@", seq, round,
          (unsigned long)d.length, age,
          [(t ?: @"(非 UTF-8)") stringByReplacingOccurrencesOfString:@"\n" withString:@" "]);
}

/// 读 Faircopy 的决策 trace，只打「本次尝试之后写的、还没打过的那几行」。
/// 🔴 行格式（`FC_TraceLine`）：`<epoch 秒> <pid> <bundle> <message>`。
///    注意它是 Unix 秒（`timeIntervalSince1970`），不是 CFAbsoluteTime（ReferenceDate）
///    —— 两个纪元差 978307200 秒，直接用 t0 比会把整段都筛掉（这条自己踩过）。
static void QPDiagFCTrace(int seq, int round) {
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:kQPFCTrace error:NULL];
    NSString *marker = QPFCMarkerState();
    if (!attrs) {
        QPLog(@"[diag] trace 第 %d 次 r%d ⇒ 无 faircopy_panel.log（marker=%@）", seq, round, marker);
        return;
    }
    unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];

    NSMutableArray<NSString *> *hit = [NSMutableArray array];
    for (NSString *line in QPFCTraceTail(65536)) {
        NSRange sp = [line rangeOfString:@" "];
        if (sp.location == NSNotFound) { continue; }
        double epoch = [[line substringToIndex:sp.location] doubleValue];
        if (gQPTryUnix > 0 && epoch < gQPTryUnix - 2.0) { continue; }           // 只要本次尝试之后的
        if (gQPTraceLastEpoch > 0 && epoch <= gQPTraceLastEpoch) { continue; }  // 上一轮已打过
        [hit addObject:line];
        if (hit.count > 40) { [hit removeObjectAtIndex:0]; }
    }
    if (hit.count > 0) {
        NSString *last = hit.lastObject;
        NSRange sp = [last rangeOfString:@" "];
        if (sp.location != NSNotFound) {
            gQPTraceLastEpoch = [[last substringToIndex:sp.location] doubleValue];
        }
    }
    QPLog(@"[diag] trace 第 %d 次 r%d size=%llu marker=%@ 新增 %lu 行", seq, round, size, marker,
          (unsigned long)hit.count);
    NSUInteger from = (hit.count > 6) ? hit.count - 6 : 0;
    for (NSUInteger i = from; i < hit.count; i++) {
        QPLog(@"[diag] trace 第 %d 次 r%d | %@", seq, round, hit[i]);
    }
}

/// 卡到屏幕的兜底重试（v0.0.58 引入，v0.0.63 砍成一档）。
///
/// 沿革必须留着，否则下次又会有人把它加回去：
///  - 0.0.57 真机 13 次尝试，trace 每次都是「闸门全过 → `ticket won, presenting` →
///    `presenter declined`（9 次）/ `presented count=1`（4 次）」。
///  - 0.0.58 于是按「每档独立命中」估了一个四档 ≈98% —— **估错了**。0.0.58 真机
///    5 次尝试实测：第 1 档（1.8s）0/5 全败、第 2 档（~5.4s）3/5，整体 3/5=60%。
///    1.8s 档全败不是概率问题，是**时间依赖**：见下面 QPFCResetStaleEditingResponder
///    那段注释（Faircopy 记着的宿主 responder 还没被 UIKit 换成别人）。
///  - 0.0.61 把真病根修掉后，第一枪 +1.0~1.2s 就出卡（慢时 3.55s），梯子再没用到。
///  - 0.0.62 反而抓到梯子自己制造「两张卡」：主线程被呈现占住 ⇒ 1.8s 档实际 +3.3s 才跑，
///    那时第一张卡还没广播 ⇒ 闸门读到 0 ⇒ 又补一枪 ⇒ 第二张卡。**兜底动作不许落在
///    读数不可信的那个轮次上**（本文件第 10 条铁律）。
///  ⇒ 现在只留一档 6s：真失败才兜一次。
/// 🔴 v0.0.63：四档改**一档 6s**。0.0.62 真机抓到梯子反过来制造「两张卡」的完整链条：
///    ① 主线程被 Faircopy 的呈现占住（`systemLayoutSizeFitting` + SwiftUI 建视图）
///       ⇒ 我们 1.8s 那一档实际到 **+3344ms** 才跑；
///    ② 那一刻第一次呈现**已经在进行**，但「卡到屏幕」广播 200ms 后才到（+3550ms）；
///    ③ 闸门看的是广播计数 ⇒ 读到的还是 0 ⇒ 又补一枪 ⇒ 第二张卡（累计 2 次）。
///    ⇒ 只留一档、且晚到撞不上。
///
/// 🔴🔴🔴 **v0.0.65：这里原来那句「6s > 实测最慢 3.55s，留 2.4s 余量」是错的，别再用它当依据。**
///    v0.0.64 真机（6 次点击）实测广播落点：+1081 / +1068 / +1071 / +1501 / +1775 / **+4539** ms。
///    最慢已经不是 3.55s 而是 **4.54s**，6s 只剩 ~1.5s 余量 —— 而广播的延迟**跟呈现无关**
///    （下一段的实测证明：卡早在 +1.2s 就在屏幕上，广播照拖到 4.5s）。
///    ⇒ 结论不是「把秒数加大」（加大只是把赌注往后挪），而是**换判据**：
///      广播只是「通知」，卡在不在屏幕上是可以直接读出来的（见 QPCardOnScreenNow）。
///      现在两档闸门：① `gQPTrySeq` 防串台；② **广播已到 或 呈现链已在呈现** ⇒ 不补。
///      这样即使广播拖到 10s 也不会补出第二张卡。
static const double kQPRetryTicks[] = {6.0};
static const int kQPRetryTickCount = 1;

/// 卡的**第二个**证据：直接看呈现链（v0.0.65，只读）。
///
/// 🔴🔴🔴 v0.0.64 真机第 3 次点击给出的证据（这条是这一版唯一的理由）：
///      `[diag] 到 +1.2s 还没见到卡（第 3 次/第 1 轮）keyWindow=1(UIWindow)`
///      `rootVC=WritingTools.FaircopyOverlayHostController`
///      `rootPresenting=WritingTools.WritingToolController`
///    ⇒ **+1.2s 那一刻卡已经在屏幕上**（Faircopy 的 overlay 宿主正在呈现它的
///      WritingToolController），而「卡到屏幕」那条 Darwin 广播拖到 **+4539ms** 才到。
///      第 4 次同理：+1.2s 已在呈现，广播 +1501ms。
///    ⇒ 广播的延迟是 notify 的事，跟「卡有没有出来」不是同一件事。只认广播的闸门，
///      在广播拖长时就会**对着已经出现的卡再补一枪**（＝0.0.62 那两张卡的同一个病灶）。
///
/// 判定（只认能直接读到的形状，宁可漏判也不误判）：
///   前台 Active 场景里 `isKeyWindow` 的窗口，其 `rootViewController` **类名含 Faircopy**
///   且 `presentedViewController != nil` ⇒ 卡在屏幕上。
/// ⛔ 为什么必须带类名条件：主屏窗口的 rootVC 也可能有 presented（文件夹、切换器等），
///    漏掉类名条件就会把「主屏正常状态」读成「卡已出来」⇒ 该补的时候不补（更坏的错）。
/// ⛔ 为什么用类名而不是某个具体 controller 类对象：Faircopy 的类是 Swift 名字
///    （`WritingTools.*`），我们不 import 它；类名不匹配时本函数恒 NO ⇒ 自动退化成
///    「只认广播」＝今天的行为，属于安全降级，不是静默失效（`observed` 会把看到的类名带出来）。
/// `why` 回填「凭什么判的」，让日志里那句「停」有依据，不用再猜。
static BOOL QPCardOnScreenNow(NSString **why, NSString **observed) {
    if (why) { *why = nil; }
    if (observed) { *observed = nil; }
    NSMutableArray<NSString *> *seen = [NSMutableArray array];
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) { continue; }
        UIWindowScene *ws = (UIWindowScene *)scene;
        if (ws.activationState != UISceneActivationStateForegroundActive) { continue; }
        for (UIWindow *w in ws.windows) {
            if (!w.isKeyWindow) { continue; }
            UIViewController *root = w.rootViewController;
            if (!root) { continue; }
            NSString *rootName = NSStringFromClass([root class]);
            UIViewController *presented = root.presentedViewController;
            [seen addObject:[NSString stringWithFormat:@"%@%@", rootName,
                             presented ? [NSString stringWithFormat:@"→%@",
                                          NSStringFromClass([presented class])] : @"（无 presented）"]];
            if ([rootName containsString:@"Faircopy"] && presented) {
                if (why) {
                    *why = [NSString stringWithFormat:@"keyWindow=%@ rootVC=%@ 正在呈现 %@",
                            NSStringFromClass([w class]), rootName,
                            NSStringFromClass([presented class])];
                }
                if (observed) { *observed = [seen componentsJoinedByString:@"｜"]; }
                return YES;
            }
        }
    }
    if (observed) { *observed = seen.count ? [seen componentsJoinedByString:@"｜"] : @"无前台 keyWindow"; }
    return NO;
}

// 前置声明：定义在本函数**下面**，而补发档要用它（v0.0.55 踩过这个坑：
// 只把声明写在定义之后＝等于没声明，clang 报 implicit declaration）。
void QPFCProbeSymbols(void);
static void QPFCResetStaleEditingResponder(NSString *when);

static void QPCardRetryTick(int seq, int step) {
    if (step >= kQPRetryTickCount) { return; }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(kQPRetryTicks[step] * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (seq != gQPTrySeq) {
            QPLog(@"[重试] 第 %d 档 放弃：已经是第 %d 次尝试了", step + 1, gQPTrySeq);
            return;
        }
        // 闸门①：这一枪自己的广播到了。用按次记账，不看全局计数器
        // （全局那个每次新点击会被清 0，别的点击的卡也算不到这次头上）。
        if (QPPresentedForSeq(seq)) {
            QPLog(@"[重试] 第 %d 档 停：第 %d 次已经收到「卡到屏幕」广播（不用再要）",
                  step + 1, seq);
            return;
        }
        // 闸门②（v0.0.65 新增）：广播没到，但**卡已经在屏幕上**。
        // 🔴 这条不能省：0.0.64 实测广播最慢 +4539ms，而那一刻卡早在 +1.2s 就在呈现了。
        //    只认广播 ⇒ 广播一拖长就对着已有的卡再补一枪 ⇒ 又是两张卡。
        NSString *why = nil, *observed = nil;
        if (QPCardOnScreenNow(&why, &observed)) {
            QPLog(@"[重试] 第 %d 档 停：广播没到，但卡已经在屏幕上（%@）⇒ 再补就是两张卡",
                  step + 1, why ?: @"呈现链命中");
            return;
        }
        QPLog(@"[重试] 第 %d 档 确认：没有广播、呈现链也没命中（看到的 %@）⇒ 才补这一枪",
              step + 1, observed ?: @"无");
        // 每档补发前也清一次：这 1~30 秒里 UIKit 完全可能又问了一遍
        // `_responderForEditing`，把我们的窗口记回去。
        QPFCResetStaleEditingResponder(@"补发广播前");
        int rc = notify_post("wiki.qaq.faircopy.present");
        QPLog(@"[重试] 第 %d 档 要一次卡 ⇒ %@ +%.0fms（第 %d 次尝试）", step + 1,
              rc == 0 ? @"已投递" : [NSString stringWithFormat:@"失败 rc=%d", rc],
              (CFAbsoluteTimeGetCurrent() - gQPTryT0) * 1000.0, gQPTrySeq);
        QPCardRetryTick(seq, step + 1);
    });
}

/// ⛔ 这里曾经挂过 Faircopy 两个 presenter 入口的 hook（v0.0.59~0.0.62，纯只读）。
///    它一次就把病根量出来了（成败两次的入参同时落盘 ⇒ 见下面 QPFCResetStaleEditingResponder
///    那段注释），任务完成即拆：**诊断脚手架不该长留在别人进程里**。
///    哪天再要查，「hook 两个入口 + 第一句纯常量日志 + 逐项 @try」这个形状照抄即可。

/// 清掉 Faircopy 记着的「最后编辑 responder」（v0.0.61，本版唯一的行为改动）。
///
/// 🔴🔴🔴 病根（0.0.60 真机 hook 一次量清，`Faircopy.xm` 源码对上）：
///    Faircopy hook 了私有的 `-[UIResponder _responderForEditing]`：
///        - (UIResponder *)_responderForEditing { UIResponder *r = %orig;
///                                                FC_SetLastEditingResponder(r); return r; }
///    UIKit 在**换 key window / 结算第一响应者**时都会问这个方法 ⇒ 被记下来的是
///    「随时会变」的任意 view。我们面板 `[_window makeKeyAndVisible]`、收起时
///    UIKit 也问了它一遍 ⇒ 记下来的正是 `QPPanelController.view`。真机日志：
///        [hook] 外部入口 入参 类=UIView superview=UIWindow 最近VC=QPPanelController
///                              window=UIWindow(winHidden=1) …
///    而 `FC_FindEditingResponder()` 的第一分支是
///        if ([last isKindOfClass:[UIView class]] && [(UIView *)last window]) return last;
///    —— **hidden 窗口的 view 照样有 window**，于是它把我们那个已经藏起来的面板
///    当成文本宿主：外部入口必然被拒（不是文本输入），独立锚点被加到了我们窗口的
///    `UIWindow` 上（日志里 `最近VC=无`）⇒ `buildContext` 第一道 guard 就 nil
///    ⇒ `presenter declined`。
///    等几秒后 UIKit 又问到别人（真机成功那次记的是 `SBFolderContainerView`），
///    锚点落回 `SBIconContentView` / `SBIconController` ⇒ **立刻成功**（窗口 36→37）。
///    ⇒ 这就是「1.8s 档全败、5.4s 档常成」的真原因：**不是随机丢，是在等 UIKit
///      把那个记录换成别人**。也解释了 vcamx / Actra 为什么稳——它们的窗口不在
///      这个位置上，从没把自己写进那条记录。
///
/// 修法：发 URL / 每次补发广播**之前**，如果记着的 responder 不是「可见窗口里活着的
/// 文本输入」，就用 Faircopy 自己导出的 `FC_SetLastEditingResponder(nil)` 清掉，
/// 让它回落到 `FC_ForegroundKeyWindow()` —— 也就是真机量到的成功那条路。
/// ⛔ 符号一律 `dlsym` 判存在，找不到只留一行痕迹就跳过：不猜、不直调
///    （0.0.59 的教训：编得过 ≠ 选择器存在）。
typedef id (*QPFCGetLastEditingFn)(void);
typedef void (*QPFCSetLastEditingFn)(id);

static QPFCGetLastEditingFn gQPFCGetLastEditing = NULL;
static QPFCSetLastEditingFn gQPFCSetLastEditing = NULL;
static BOOL gQPFCLEProbed = NO;

/// 记着的这个 responder 还能不能当宿主用：必须是可见窗口里的文本输入。
static BOOL QPResponderIsLiveTextHost(id r) {
    if (![r isKindOfClass:[UIView class]]) { return NO; }
    UIView *v = (UIView *)r;
    UIWindow *w = v.window;
    if (!w || w.isHidden) { return NO; }
    if ([v isKindOfClass:[UITextView class]] || [v isKindOfClass:[UITextField class]]) { return YES; }
    Class wk = NSClassFromString(@"WKContentView");
    if (wk && [v isKindOfClass:wk]) { return YES; }
    return NO;
}

/// 在 Faircopy 这个镜像里找导出符号。先试全局，再按镜像名 `dlopen(RTLD_NOLOAD)`：
/// 注入型 dylib 不一定是按 RTLD_GLOBAL 进来的，只试 `RTLD_DEFAULT` 会漏。
static void *QPFCSymbol(const char *name) {
    void *sym = dlsym(RTLD_DEFAULT, name);
    if (sym) { return sym; }
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const char *img = _dyld_get_image_name(i);
        if (!img) { continue; }
        NSString *n = [NSString stringWithUTF8String:img];
        if (![n.lastPathComponent hasPrefix:@"Faircopy"]) { continue; }
        void *h = dlopen(img, RTLD_NOW | RTLD_NOLOAD);
        if (!h) { continue; }
        sym = dlsym(h, name);
        dlclose(h);
        if (sym) { return sym; }
    }
    return NULL;
}

/// 预探符号。**在构造函数里调一次**（v0.0.62）：首次 `dlsym` + 逐镜像
/// `dlopen(RTLD_NOLOAD)` 要 ~200ms（真机 0.0.61 首次点击 +384ms，之后 +190ms），
/// 这点开销不该落在用户点击的那一下上。
/// 幂等：构造函数时 Faircopy 若还没加载，首次发 URL 前会再探一次。
void QPFCProbeSymbols(void) {
    if (gQPFCLEProbed) { return; }
    gQPFCLEProbed = YES;
    gQPFCGetLastEditing = (QPFCGetLastEditingFn)QPFCSymbol("FC_LastEditingResponder");
    gQPFCSetLastEditing = (QPFCSetLastEditingFn)QPFCSymbol("FC_SetLastEditingResponder");
    QPLog(@"[url] Faircopy 记录符号 读=%d 写=%d（0＝没找到，本版直接跳过）",
          gQPFCGetLastEditing ? 1 : 0, gQPFCSetLastEditing ? 1 : 0);
}

static void QPFCResetStaleEditingResponder(NSString *when) {
    QPFCProbeSymbols();          // 构造函数没探到（Faircopy 晚加载）就这里补
    if (!gQPFCSetLastEditing) { return; }
    id cur = gQPFCGetLastEditing ? gQPFCGetLastEditing() : nil;
    if (QPResponderIsLiveTextHost(cur)) {
        QPLog(@"[url] %@：记着的是活着的文本输入 %@，不动它", when,
              NSStringFromClass(object_getClass(cur)));
        return;
    }
    if (!cur) {
        QPLog(@"[url] %@：记着的本来就是 nil，无需清", when);
        return;
    }
    NSString *desc = NSStringFromClass(object_getClass(cur));
    if ([cur isKindOfClass:[UIView class]]) {
        UIWindow *w = ((UIView *)cur).window;
        desc = [NSString stringWithFormat:@"%@（window=%@ winHidden=%d）", desc,
                w ? NSStringFromClass(object_getClass(w)) : @"无", w.isHidden ? 1 : 0];
    }
    gQPFCSetLastEditing(nil);
    QPLog(@"[url] %@：清掉 stale responder %@ ⇒ 让它回落到前台 key window", when, desc);
}

/// 把 Faircopy 的 `presenter declined` 拆成「界面上到底缺什么」——**只读**。
///
/// 🔴 那句 WTILog 是 `external trigger dropped 3.0.205: presenter declined`
///    `(kw=%lu keyWindow=%d rootPresenting=%@)` —— 它只进 NSLog，**不进 trace**，
///    所以从 trace 看不到。GO 的条件里 `keyWindow=0`（拿不到前台 key window）
///    是最可能的一种：`FC_MakeStandaloneAnchor` 第一句就要 `FC_ForegroundKeyWindow()`，
///    拿不到直接返回 nil ⇒ `presented` 一直是 NO ⇒ 就是 declined。
///    ⇒ 在**判定发生之后**（+1.2s）把同样几个量在本地说一遍，成败对照就出来了。
static NSString *QPDescribePresentedChain(UIViewController *root) {
    if (!root) { return @"无 rootVC"; }
    NSMutableArray<NSString *> *chain = [NSMutableArray array];
    UIViewController *cur = root.presentedViewController;
    for (int i = 0; cur && i < 3; i++) {
        [chain addObject:NSStringFromClass([cur class])];
        cur = cur.presentedViewController;
    }
    return chain.count ? [chain componentsJoinedByString:@"→"] : @"无";
}

/// 🔴🔴🔴 v0.0.64 改名（原名 `QPDiagPresenterDecline`，日志前缀 `[diag] decline`）。
/// 🔴 v0.0.65 再改一次措辞：`还没见到卡` → **`还没收到广播`**。
///
/// 0.0.63 真机给出了这条探针**说谎**的活证据：第 3 次点击在 +1.2s 打了
///     `[diag] decline r0 keyWindow=1(SBHomeScreenWindow) rootVC=SBHomeScreenViewController rootPresenting=无`
/// 而**同一次点击在 +4127ms 收到了 `presented` 广播**（成功了）。
/// 0.0.64 改名后仍不够准确——0.0.64 那份日志里同一行变成
///     `还没见到卡（第 3 次/第 1 轮）… rootVC=WritingTools.FaircopyOverlayHostController
///      rootPresenting=WritingTools.WritingToolController`
/// 也就是**卡明明已经在屏幕上呈现了**，只是广播 +4539ms 才到。
/// ⇒ 改名成 `还没见到卡` 依然是错的：它量的从来不是「卡在不在」，而是「广播到没到」。
/// ⇒ 现在这句只写「还没收到广播」，并且**顺手把呈现链读一遍**（`QPCardOnScreenNow`），
///   真失败和「广播迟到」当场就能分开，不用再拿两份日志对时间。
///
/// 病根是**提示语与判定不同源**（铁律 12）。这一行改过两次名字，是这条铁律最贵的例子。
///
/// v0.0.66：`卡在不在屏幕上` 由调用方读好传进来（探针每轮已经读了一次，不重复扫场景）。
static void QPDiagNoCardYet(int seq, int round, double at, BOOL onScreen, NSString *screenDesc) {
    UIWindow *key = nil;
    NSInteger scenes = 0, fg = 0;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        scenes++;
        if (![scene isKindOfClass:[UIWindowScene class]]) { continue; }
        UIWindowScene *ws = (UIWindowScene *)scene;
        if (ws.activationState != UISceneActivationStateForegroundActive) { continue; }
        fg++;
        for (UIWindow *w in ws.windows) { if (w.isKeyWindow) { key = w; break; } }
    }
    QPLog(@"[diag] 到 +%.1fs 还没收到广播（第 %d 次/第 %d 轮）｜卡在屏幕上=%d（%@）"
           "｜keyWindow=%d(%@) rootVC=%@ rootPresenting=%@ 场景=%ld/fg=%ld"
           "｜⛔ 广播没到≠卡没出来，也≠Faircopy 拒绝",
          at, seq, round + 1, onScreen ? 1 : 0, screenDesc ?: @"无",
          key ? 1 : 0, key ? NSStringFromClass([key class]) : @"无",
          key.rootViewController ? NSStringFromClass([key.rootViewController class]) : @"无",
          QPDescribePresentedChain(key.rootViewController), (long)scenes, (long)fg);
}

/// 🔴 v0.0.64：探针改成**带 seq**（＝第几次点击），并且「有没有卡」按**那次尝试**判定。
///
/// 0.0.63 的日志里探针是**四条链交错**打的（每次点击各自启动一条、旧链不中止），
/// 而每条只印 `probe r0/r1/r2`，不印属于哪次 ⇒ 0.0.63 那份日志里 `probe r2` 出现在
/// `probe r1` 前面，光看行根本分不出归属（铁律 2：标签条件必须等于它量的事）。
/// 更糟的是判断条件用的是全局 `gQPPresentedSeen` —— 旧链读的是**新一次点击**的计数。
/// 现在两个量都印：`seq` 归哪次点击、`r%d` 是这条链的第几轮；
/// 判断改用 `QPPresentedForSeq(seq)`（按次记账，见上面那组槽）。
/// ⛔ 仍然不因新点击而中止旧链 —— 探针只读，量完更有价值。
///
/// 🔴🔴🔴 v0.0.66：每轮都打 `卡在屏幕上=` —— 这是**在真机上验证闸门②的办法**。
///   0.0.65 真机 7 次点击：广播 +1083~1232ms，全在 6s 档之前 ⇒ 闸门②（`QPCardOnScreenNow`）
///   **一次都没执行过**，`卡在屏幕上=` 一次都没打。也就是说「防两张卡」实际只剩闸门①，
///   而闸门①的余量面对最慢 4.539s 只有 1.5s；类名条件要是写错，谁也不会知道。
///   ⇒ 每轮顺手读一次呈现链：+1.2s 那一刻卡**几乎总在屏幕上**（0.0.64 已证），
///     所以每一次点击都变成对闸门②的一次免费验证。
///   ⇒ 特别要看的是 **`广播=0 而 卡在屏幕上=1`** 这种组合：它正是闸门②存在的理由
///     （0.0.64 的第 3 次就是这样：+1.2s 卡已在屏上、广播 +4539ms 才到）。
static void QPDiagFaircopyProbe(int seq, int round) {
    static const double delays[] = {1.2, 3.2, 8.0};
    if (round < 0 || round > 2) { return; }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delays[round] * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        BOOL mine = QPPresentedForSeq(seq);
        NSString *cardWhy = nil, *cardSeen = nil;
        BOOL onScreen = QPCardOnScreenNow(&cardWhy, &cardSeen);
        NSString *screenDesc = onScreen ? (cardWhy ?: @"呈现链命中")
                                        : [NSString stringWithFormat:@"看到 %@", cardSeen ?: @"无"];
        // `广播` 与 `计数器` 分开写：0.0.64 日志里出现过 `广播=1 而计数器=0` 的行
        // （旧链晚醒、计数器已被后面的点击清 0），看着自相矛盾。
        QPLog(@"[diag] probe 第 %d 次 r%d +%.1fs 广播=%d｜卡在屏幕上=%d（%@）"
               "｜计数器=%d（每次点击清 0，可能归别的点击）",
              seq, round, delays[round], mine ? 1 : 0, onScreen ? 1 : 0, screenDesc,
              gQPPresentedSeen);
        if (!mine) { QPDiagNoCardYet(seq, round, delays[round], onScreen, screenDesc); }
        QPDiagFCPending(seq, round);
        QPDiagFCTrace(seq, round);
        QPDiagFaircopyProbe(seq, round + 1);
    });
}

// 前置声明：`QPPreheatThenRetry` 在本函数**下面**定义，block 里要调它。
// （v0.0.55 踩过：只把声明写在定义上方＝写在调用点以后，clang 报 implicit declaration。
//  v0.0.63 又踩了一次：拆 hook 时把这行连同中间那段一起删掉 ⇒ CI 三个 implicit declaration。）
static void QPPreheatThenRetry(NSURL *u, NSString *value, CFAbsoluteTime t0);

static void QPFireOpenURLWhenPanelGone(NSURL *u, NSString *value,
                                       CFAbsoluteTime t0, int attempt) {
    if (QPIsPanelWindowVisible()) {
        if (attempt < kQPWaitPanelGoneMaxAttempts) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.016 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                QPFireOpenURLWhenPanelGone(u, value, t0, attempt + 1);
            });
            return;
        }
        // 走到这里说明面板窗口 640ms 都没消失（正常退场约 0.2s）。必须留痕：
        // 这行一旦出现，说明下面这次发送又是在窗口还挂着的时候发的。
        QPLog(@"[timing] 面板窗口 640ms 仍未消失 ⇒ 照发（顺序没保证，这条必须留痕）");
    }
    QPLog(@"[timing] 公开入口发起 +%.0fms（面板窗口已消失=%d，等 %d 轮）",
          (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
          QPIsPanelWindowVisible() ? 0 : 1, attempt);
    // 🔴🔴🔴 v0.0.60 加的总闸门：**只有 faircopy:// 才装探针/梯子**。
    //    0.0.59 的日志暴露了漏子：点一个 `weixin://…` / `App-Prefs:root` 动作，
    //    照样跑 `[diag] decline r0`、照样 `[重试] 第 1 档 要一次卡 ⇒ 已投递`
    //    —— 也就是**给一个跟 Faircopy 无关的 URL 打了 Faircopy 的弹卡广播**。
    //    那是别人的 UI，凭什么替他弹。三条都发生在同一段代码里，一起闸住。
    BOOL faircopy = [[u scheme] isEqualToString:@"faircopy"];
    if (!faircopy) {
        // 留痕：这一行出现＝这次的 URL 跟 Faircopy 无关，探针/梯子/弹卡广播全部不装。
        QPLog(@"[action] 非 faircopy ⇒ 不装探针、不发弹卡广播");
    }
    if (faircopy) {
        // 探针起算要在**发之前**：广播可能在 completion 之前就到（in-place 拦截是先弹面板、
        // 再把 completion 丢到主队列），起算晚了会把这一枪自己的广播漏掉。
        gQPTryT0 = t0;
        gQPTryUnix = [[NSDate date] timeIntervalSince1970];
        gQPTrySeq++;
        gQPPresentedSeen = 0;
        gQPPresentedAt = 0;
        gQPTraceLastEpoch = 0;
        QPInstallFCPresentedObserver();
        QPEnsureFCTraceMarker();
        QPDiagEnvironment();          // 每进程一次：state + 复刻 keyWindow + 注入器在不在
        QPDiagFCTraceBaseline();      // 每进程一次：trace 最后 12 行 + 文件年龄
        QPLog(@"[diag] probe 起算 第 %d 次 marker=%@（marker=无 ⇒ 本次拿不到 trace，原因未知）",
              gQPTrySeq, QPFCMarkerState());
        // 本版唯一的行为改动：把「记着我们那个已 hidden 窗口」的陈旧 responder 清掉。
        QPFCResetStaleEditingResponder(@"发 URL 前");
    }
    [[UIApplication sharedApplication] openURL:u options:@{} completionHandler:^(BOOL success) {
        QPLog(@"[action] url %@ ⇒ %@ +%.0fms", value,
              success ? @"已打开" : @"失败",
              (CFAbsoluteTimeGetCurrent() - t0) * 1000.0);
        if (!success) QPPreheatThenRetry(u, value, t0);
    }];
    // 探针和重试梯**只对 faircopy** 跑（见上面那段闸门的理由）。
    if (faircopy) {
        // 探针独立于 completion：即使拦截方永远不回 completion，也照量。
        // v0.0.64：带上 seq，否则四条链交错后分不出哪行属于哪次点击。
        QPDiagFaircopyProbe(gQPTrySeq, 0);
        // 重试梯：拿到「卡到屏幕」就停，没拿到就接着要，本版只有一档 6s（见 kQPRetryTicks）。
        QPCardRetryTick(gQPTrySeq, 0);
    }
}

/// 公开入口**失败**时才走的回落：后台预热一次，再回主线程重发一发。
///
/// 🔴🔴🔴 v0.0.55 把它从「先发」改成「失败才发」，理由见 `url` 分支顶部那段注释：
///    用户在 Actra 的「打开链接」动作里填同一个 `faircopy://panel` **能打开**，
///    而 Actra 从不在前面多打这一枪。预热先把 AIGate 叫醒 ⇒ SpringBoard 的就地呈现
///    被 `FC_ForeignPanelWasJustPresented()` 退让掉 ⇒ 谁都没弹。
///    ⇒ 第一枪必须干净（和 Actra 完全一致），只有它**真的失败**才动用预热。
/// 🔴 但这一枪不能删（v0.0.48 血证：完全不调预热时微信首开进安全模式）——
///    失败时仍然预热 + 重发，老路保得住。
static void QPPreheatThenRetry(NSURL *u, NSString *value, CFAbsoluteTime t0) {
    QPLog(@"[timing] 公开入口失败 ⇒ 走预热后重发（只在失败时出现，出现即说明第一枪没成）");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        Class wsCls = NSClassFromString(@"LSApplicationWorkspace");
        if (wsCls) {
            // 🔴 必须用**有类型**的指针：向裸 `id` 发未声明选择器时，编译器按返回 `id` 处理，
            //    `BOOL ok = [ws …]` 会变成指针转整数 —— 那是一行看着能过、行为靠运气的代码。
            QPLSApplicationWorkspace *ws = [wsCls defaultWorkspace];
            if ([ws respondsToSelector:@selector(openSensitiveURL:withOptions:)]) {
                BOOL ok = [ws openSensitiveURL:u withOptions:@{}];
                CFAbsoluteTime t1 = CFAbsoluteTimeGetCurrent();
                // 🔴🔴 v0.0.51：这个返回值**只记账，绝不当门**（0.0.50 的 `if (ok) return;`
                //    信了后台的假阳性 YES ⇒ 跳过唯一有效的公开 openURL ⇒ 打不开 + 崩）。
                QPLog(@"[timing] 重发前预热 %@ +%.0fms（仅预热，不作判据）",
                      ok ? @"已发出" : @"被拒", (t1 - t0) * 1000.0);
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            QPLog(@"[timing] 重发公开入口 +%.0fms", (CFAbsoluteTimeGetCurrent() - t0) * 1000.0);
            [[UIApplication sharedApplication] openURL:u options:@{} completionHandler:^(BOOL success) {
                QPLog(@"[action] url %@ ⇒ %@（重发后）+%.0fms", value,
                      success ? @"已打开" : @"失败",
                      (CFAbsoluteTimeGetCurrent() - t0) * 1000.0);
                if (!success) QPFailFeedback();
            }];
        });
    });
}

@implementation QPAction

+ (BOOL)needsConfirmForButton:(QPButton *)b {
    return [[b.action lowercaseString] isEqualToString:@"respring"];
}

+ (BOOL)canRunButton:(QPButton *)b {
    NSString *action = [b.action lowercaseString] ?: @"";
    NSString *value = b.value ?: @"";

    if ([action isEqualToString:@"app"])      return value.length > 0;
    if ([action isEqualToString:@"url"])      return [NSURL URLWithString:value] != nil;
    // 快捷指令：有 ID 也算能跑（每次执行都拿 ID 反查当前名字，用户改名不用回来改配置）。
    if ([action isEqualToString:@"shortcut"]) return value.length > 0 || b.shortcutID.length > 0;
    // 其余（lock / flashlight / respring）不依赖值。
    return YES;
}

+ (void)performButtonDeferred:(QPButton *)b afterDismiss:(void (^)(void))dismiss {
    // 先收起面板（0.2s 的收动画立刻开始），把同步 IPC 挪到动画期间，用户看不到等待。
    if (dismiss) dismiss();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [QPAction performButton:b];
    });
}

+ (BOOL)performButton:(QPButton *)b {
    NSString *action = [b.action lowercaseString] ?: @"";
    NSString *value = b.value ?: @"";

    if ([action isEqualToString:@"app"]) {
        if (!value.length) {
            QPLog(@"[action] app 失败：没有填 bundleId");
            QPFailFeedback();
            return NO;
        }
        // 🔴 打开 App 是同步跨进程调用，可能几百毫秒。绝不能放在主线程：
        //    主线程一卡，收起动画就顿住，用户会觉得「点了没反应」。
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            if (!QPOpenApp(value)) QPFailFeedback();
        });
        return YES;   // 语义 = 「已受理」，不是「已打开」
    }

    if ([action isEqualToString:@"url"]) {
        NSURL *u = [NSURL URLWithString:value];
        if (!u) { QPLog(@"[action] url 失败：%@ 不是合法 URL", value); QPFailFeedback(); return NO; }

        // 🔴🔴🔴 v0.0.55：第一枪改成**干净的公开 `openURL:`**，一个字节都不多打。
        //
        //    撤掉的是 v0.0.20~v0.0.54 一直在最前面打的那一枪
        //    `openSensitiveURL:withOptions:`（后台同步 XPC，回 YES=「已发出」）。
        //    撤它的理由不是它没用，而是**它可能就是 faircopy 打不开的原因**，而且有真机对照：
        //
        //      · 用户在 **Actra** 的「打开链接」动作里填同一个 `faircopy://panel` —— **能打开**。
        //        Actra 没有自己的窗口、也**从不做任何 LS 预热**，就是干干脆脆发一发公开 openURL。
        //      · QuickPanel 每次都先打预热那一枪（先把 AIGate 拉起来），再发公开那一枪。
        //        0.0.54 真机日志里 `已打开` 只比 `公开入口发起` 晚 **1~2ms**（微信那次是 60ms）
        //        ⇒ LaunchServices 秒回 YES，可面板就是不出来。
        //
        //    机制（读 `yxh41/Faircopy` 的 `WritingToolsInjector.m`）：AIGate 被唤醒后会
        //    **主动藏起自己全部窗口**、写 pending、0.3s 后弹回调用方，而 SpringBoard 这支
        //    就地呈现前有四道 stand down，头一道就是 `FC_ForeignPanelWasJustPresented()`
        //    ——「刚有别的面板呈现过就退让」。预热那一枪**恰好**先把 AIGate 叫醒，
        //    于是轮到 SpringBoard 真该弹的时候自己退让了 ⇒ 谁都没弹。
        //    Actra 不预热 ⇒ 这个「foreign」标志不成立 ⇒ 它弹得出来。这条链能同时解释
        //    0.0.47（阻塞 37~704ms 让过窗口）与 0.0.49（同字节代码却失败）。
        //
        //    🔴 微信那条路没被丢：`QPPreheatThenRetry` 把它挪到「公开入口**失败**才发」。
        //       这既是本版要验的假设，也保住了 v0.0.48 那次的血证（完全不调预热时
        //       微信首开进安全模式）—— 失败时仍然会预热并重发。
        // 🔴 `[timing]` 是这一版的验证手段（只读，不改行为）：「每次都慢」到底慢在探测、
        //    还是慢在公开入口发起/回调，只能靠这组数字说清，不再凭日志顺序猜（已猜错两版）。
        CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
        QPLog(@"[timing] 入口 t=%.3f（干净一枪：预热已挪到失败回落）", t0);
        // 只读诊断（v0.0.53，不改行为）：问一次「系统认不认这个 scheme」。
        // 🔴 放主线程：`canOpenURL:` 是 UIApplication 的方法，按规矩不在后台碰 UI 对象。
        //    每个进程只量一次 —— 第一次即可回答，之后不必再付这几毫秒。
        static BOOL claimDone = NO;
        if (!claimDone) {
            claimDone = YES;
            QPDiagSchemeClaim(value);
        }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            // 只读诊断（v0.0.53，不改行为）：抄一次 LSApplicationWorkspace 的方法名，
            // 一次性问清「这个类到底有哪些 API」。每进程一次。
            static BOOL dumpDone = NO;
            if (!dumpDone) { dumpDone = YES; QPDiagWorkspaceMethods(); }
        });
        dispatch_async(dispatch_get_main_queue(), ^{
            QPFireOpenURLWhenPanelGone(u, value, t0, 0);
        });
        return YES;   // 语义 = 「已受理」，不是「已打开」
    }

    // 快捷指令：**先试就地执行，跑不通才退回 URL scheme**。
    //
    // 🔴 为什么必须换掉「只有 URL scheme」这条唯一的路：
    //    `shortcuts://run-shortcut?name=` 是**由快捷指令 App 自己解析**的 URL，
    //    也就是说 App 必须先被拉到前台，才有可能读到参数 —— 前摇发生在 App 内部，
    //    调用方这边挡不住。这就是「点了先跳一下快捷指令再执行」的全部原因。
    //    原版插件之所以不跳，是因为它压根没用 URL scheme（二进制里 `shortcuts://`
    //    出现 0 次），走的是 VoiceShortcutClient 的 runner 客户端 —— 请求通过 XPC
    //    丢给后台 daemon，界面完全不出现。见 QPShortcutRunner。
    if ([action isEqualToString:@"shortcut"]) {
        // 选择器存了 ID 时，每次执行都用 ID 反查当前名字；用户改了快捷指令名也不用回来改配置。
        // 查不到（快捷指令被删 / 库读不到）才回落到保存时的名字。
        NSString *name = value;
        if (b.shortcutID.length) {
            NSString *resolved = [QPShortcutCatalog resolvedNameForIdentifier:b.shortcutID fallback:value];
            if (resolved.length) name = resolved;
        }
        if (!name.length) {
            QPFailFeedback();
            return NO;
        }

        if ([QPConfig shared].runShortcutInPlace) {
            QPShortcutRunResult r = [QPShortcutRunner runShortcutNamed:name identifier:b.shortcutID];
            if (r == QPShortcutRunResultAccepted) {
                QPLog(@"[action] shortcut %@ ⇒ 就地执行（不跳 App）", name);
                return YES;                   // 语义 = 「已交给后台」，跑没跑成由 runner 回头报
            }
            // 走到这说明入口不可用或构造失败 —— 不是名字的问题，所以别在这里报错触觉，
            // 直接回落那条一定能把指令跑起来的路。
            QPLog(@"[action] shortcut %@ ⇒ 就地执行走不通（%@），回落 URL scheme", name,
                  [QPShortcutRunner lastRoute] ?: @"未知");
        }

        // 回落：公开 URL scheme。会露出快捷指令 App，但一定能解析。
        // 🔴 name 必须 percent-encode：中文/空格/& 直接拼进去会被截成另一个动作名。
        NSString *enc = [name stringByAddingPercentEncodingWithAllowedCharacters:
                         [NSCharacterSet URLQueryAllowedCharacterSet]] ?: name;
        NSURL *u = [NSURL URLWithString:[NSString stringWithFormat:@"shortcuts://run-shortcut?name=%@", enc]];
        if (!u) { QPFailFeedback(); return NO; }
        [[UIApplication sharedApplication] openURL:u options:@{} completionHandler:^(BOOL success) {
            if (!success) QPFailFeedback();
        }];
        return YES;
    }

    if ([action isEqualToString:@"lock"]) {
        // 主路：模拟电源键。跟真按电源键走同一条系统路径，不存在「锁了一半」的中间态。
        // 本 tweak 的 plist 只注入 com.apple.springboard，所以 sharedApplication 就是 SpringBoard。
        BOOL sent = NO;
        UIApplication *app = [UIApplication sharedApplication];
        SEL press = NSSelectorFromString(@"_simulateLockButtonPress");
        if ([app respondsToSelector:press]) {
            ((void (*)(id, SEL))objc_msgSend)(app, press);
            sent = YES;
        }

        // 备路：系统自己的 UI 锁屏入口（source=1 是社区 tweak 里通用的取值）。
        if (!sent) {
            Class cls = NSClassFromString(@"SBLockScreenManager");
            id mgr = nil;
            if ([cls respondsToSelector:NSSelectorFromString(@"sharedInstance")]) {
                mgr = [(id)cls sharedInstance];
            }
            SEL lockUI = NSSelectorFromString(@"lockUIFromSource:withOptions:");
            if (mgr && [mgr respondsToSelector:lockUI]) {
                ((void (*)(id, SEL, NSUInteger, id))objc_msgSend)(mgr, lockUI, 1, nil);
                sent = YES;
            }
        }

        if (!sent) {
            QPFailFeedback();
            return NO;
        }

        // 闭环验证：读系统自己的 isUILocked —— 这是状态位，不是探针、不写日志。
        // 延迟要够长：电源键路径先切状态机再播动画，立刻读会误判成失败。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            Class cls = NSClassFromString(@"SBLockScreenManager");
            id mgr = [cls respondsToSelector:NSSelectorFromString(@"sharedInstance")] ? [(id)cls sharedInstance] : nil;
            SEL locked = NSSelectorFromString(@"isUILocked");
            if (mgr && [mgr respondsToSelector:locked] && !((QPSBLockScreenManager *)mgr).isUILocked) {
                QPFailFeedback();
            }
        });
        return YES;
    }

    if ([action isEqualToString:@"respring"]) {
        // SpringBoard 进程内退出 = 注销重启（launchd 会把它拉回来）。
        // 🔴 这是不可逆动作，调用前必须已经过 UI 确认；这里不再兜底问一次。
        QPLog(@"[action] respring —— SpringBoard 主动退出");
        exit(0);
    }

    if ([action isEqualToString:@"flashlight"]) {
        // 运行时找类：类不存在 / 没有闪光灯都要留一句日志，不能静默失败。
        Class devCls = NSClassFromString(@"AVCaptureDevice");
        if (!devCls) { QPLog(@"[action] flashlight 失败：AVCaptureDevice 不存在"); QPFailFeedback(); return NO; }
        QPAVCaptureDevice *dev = [devCls defaultDeviceWithMediaType:@"vide"];   // AVMediaTypeVideo
        if (!dev) { QPLog(@"[action] flashlight 失败：取不到摄像头设备"); QPFailFeedback(); return NO; }
        if (!dev.hasTorch || !dev.isTorchAvailable) {
            QPLog(@"[action] flashlight 失败：hasTorch=%d available=%d", (int)dev.hasTorch, (int)dev.isTorchAvailable);
            QPFailFeedback();
            return NO;
        }
        NSError *err = nil;
        if (![dev lockForConfiguration:&err]) {
            QPLog(@"[action] flashlight 失败：lockForConfiguration %@", err.localizedDescription);
            QPFailFeedback();
            return NO;
        }
        BOOL on = (dev.torchMode != QPTorchModeOn);
        dev.torchMode = on ? QPTorchModeOn : QPTorchModeOff;
        [dev unlockForConfiguration];
        QPLog(@"[action] flashlight ⇒ %@", on ? @"开" : @"关");
        return YES;
    }

    QPLog(@"[action] 未知动作 %@（这一版还没实现）", action);
    QPFailFeedback();
    return NO;
}

@end
