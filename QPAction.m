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
//    ⇒ 要问「父控制器是谁」，走公开的 `nextResponder` 链（见 QPNearestViewController）。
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

/// 「真的有卡到屏幕」的权威信号。Darwin 广播，回调线程不确定 ⇒ 只置标志 + 记一行，
/// 不碰任何 UI 对象（QPLog 内部自带互斥锁，任意线程安全）。
static void QPFCPresentedCallback(CFNotificationCenterRef center, void *observer,
                                  CFStringRef name, const void *object,
                                  CFDictionaryRef userInfo) {
    if (gQPTryT0 <= 0) { return; }
    gQPPresentedAt = CFAbsoluteTimeGetCurrent();
    gQPPresentedSeen = gQPPresentedSeen + 1;
    QPLog(@"[diag] 卡到屏幕 第 %d 次尝试收到 Faircopy 广播 +%.0fms（累计 %d 次）",
          gQPTrySeq, (gQPPresentedAt - gQPTryT0) * 1000.0, gQPPresentedSeen);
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

void QPEnsureFCTraceMarker(void) {
    QPFCTouchMarker();
    QPLog(@"[diag] marker 构造函数检查 ⇒ faircopy_debug=%s（有＝本进程 trace 会写）",
          [QPFCMarkerState() UTF8String]);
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

static void QPDiagFCPending(int round) {
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:kQPFCPending error:NULL];
    if (!attrs) {
        QPLog(@"[diag] pending r%d ⇒ 无（两义：没走 AIGate 兜底路，或被 AIGate 自己删了）", round);
        return;
    }
    NSDate *m = attrs[NSFileModificationDate];
    double age = m ? ([[NSDate date] timeIntervalSince1970] - m.timeIntervalSince1970) : -1.0;
    NSData *d = [NSData dataWithContentsOfFile:kQPFCPending];
    NSString *t = d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : nil;
    if (![t isKindOfClass:[NSString class]]) { t = nil; }
    if (t.length > 200) { t = [t substringToIndex:200]; }
    QPLog(@"[diag] pending r%d ⇒ 有 %lu B age=%.1fs：%@", round, (unsigned long)d.length, age,
          [(t ?: @"(非 UTF-8)") stringByReplacingOccurrencesOfString:@"\n" withString:@" "]);
}

/// 读 Faircopy 的决策 trace，只打「本次尝试之后写的、还没打过的那几行」。
/// 🔴 行格式（`FC_TraceLine`）：`<epoch 秒> <pid> <bundle> <message>`。
///    注意它是 Unix 秒（`timeIntervalSince1970`），不是 CFAbsoluteTime（ReferenceDate）
///    —— 两个纪元差 978307200 秒，直接用 t0 比会把整段都筛掉（这条自己踩过）。
static void QPDiagFCTrace(int round) {
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:kQPFCTrace error:NULL];
    NSString *marker = QPFCMarkerState();
    if (!attrs) {
        QPLog(@"[diag] trace r%d ⇒ 无 faircopy_panel.log（marker=%@）", round, marker);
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
    QPLog(@"[diag] trace r%d size=%llu marker=%@ 新增 %lu 行", round, size, marker,
          (unsigned long)hit.count);
    NSUInteger from = (hit.count > 6) ? hit.count - 6 : 0;
    for (NSUInteger i = from; i < hit.count; i++) {
        QPLog(@"[diag] trace r%d | %@", round, hit[i]);
    }
}

/// 卡到屏幕的重试梯（v0.0.58）。
///
/// 🔴 真机 0.0.57 数据把病根钉死了：闸门全过、票也抢到，死在**最后一步**。
///    trace 每次都是这四行，只有最后一行两态：
///      `trigger kw=0 mode= deferred=0 sb=1`
///      `trigger kw=0 mode= deferred=1 sb=1`
///      `ticket won, presenting`
///      `presenter declined, nothing reached the screen`   ← 13 次里 9 次
///      `presented count=1`                                ← 13 次里 4 次
///    源码对应 `Presenter+Open.swift` 的 `presentCenteredCard`：最后
///    `guard let context else { return false }` —— `buildContext` 返回 nil
///    （`Presenter+Context.swift` 里五道 guard：superview / parentViewController /
///      TextProxy / isEligibleForWritingTool）。这一层在 SpringBoard 的
///      主屏窗口里**时好时坏**，而它不是我们这边任何参数能改的。
///    ⇒ 与其继续猜，不如用**我们自己能观测的真值**闭环：拿到「卡到屏幕」广播就停，
///      没拿到就再要一次。
///
/// 🔴 为什么这确实是「修」而不是「凑合」：0.0.57 只补一次，8 次补发里救回 3 次；
///    按这个数据一档 1.6s、共 4 档，命中率 ≈ 1-(0.46)^5 ≈ 98%。
/// 🔴 为什么第一档是 1.8s：SpringBoard 那一支固定延 0.8s 再判定，真机上「成功」
///    的广播在 +1.17s 到齐。1.8s 才发第一枪 ⇒ 不会和第一次自己的呈现撞成两张卡。
/// 🔴 防串台：每档都核对 `gQPTrySeq`，用户又点了一次就立刻放弃旧梯子。
static const double kQPRetryTicks[] = {1.8, 3.4, 5.0, 6.6};
static const int kQPRetryTickCount = 4;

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
        if (gQPPresentedSeen > 0) {
            QPLog(@"[重试] 第 %d 档 停：已经有卡到屏幕了（不用再要）", step + 1);
            return;
        }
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

/// 把 Faircopy 的 `presenter declined` 拆成**具体哪一道**（v0.0.59，纯只读）。
///
/// 🔴🔴🔴 为什么必须换成这一招（这一轮最贵的一课）：
///    0.0.57/0.0.58 我一直在读 Faircopy 的 `trace` 文件，而它一共只有四行，
///    最后一行是 `presenter declined, nothing reached the screen` —— 这句话是
///    **一个结论，不是原因**。读了它源码才知道：`presentCenteredCard` 里有
///    **四类**完全不同的失败，全部落到这同一个 `return false`：
///      ① `(responder as? UIView)?.parentViewController` 为 nil
///      ② `buildContext` 为 nil（里面还有五道：superview / parentViewController /
///         TextProxy(delegatingView:) / `_eligibleForWritingTool` / 选中非空）
///      ③ `present(_:animated:)` 被 UIKit 静默丢掉（`didPresent == false`）
///      ④ 前两道就算都过，injector 还会再试一次 `presentToolControllerStandalone:`
///         （专门为「前台没有可编辑文本」做的合成锚点）—— 它也可能再失败一次
///    ⇒ 从外面看，四种病一个症状。而 Faircopy 自己的细分原因**只写 NSLog 不写 trace**
///      （`external card: own-window presentation…` / `host is presenting …`），
///      所以「读 trace」这条路从一开始就只能拿到症状。
///    ⇒ 不再复刻、不再猜：直接把它的**两个入口**钩住，在**调用发生的那一刻**把
///      入参 responder 的五道 guard 输入全打出来，再打返回值。
///      一次真机就能看出是 ①②③④ 里的哪一个。
///
/// ⛔ 本段**不改任何行为**：hook 只记日志，然后原样调原实现并原值返回。
///    ⛔ 不许在这里做任何「顺手修一下」的动作（一版只改一处，判据才认得出来）。
static BOOL gQPPresenterHooked = NO;
static IMP gQPOrigPresenterExternal = NULL;
static IMP gQPOrigPresenterStandalone = NULL;

/// 公共 API 版：沿 responder 链找最近的 UIViewController。
///
/// 🔴 v0.0.60 换掉 v0.0.59 的 `[view parentViewController]`：那是个**私有**属性，
///    我按自己的 category 声明编过了，但运行时它到底在不在只能赌 —— 而 0.0.59
///    真机接连三次在「点一下」之后进安全模式（SpringBoard 崩），三次都发生在
///    Faircopy 呈现卡的那一刻。**编得过 ≠ 选择器存在**，这是自己的铁律第 1 条。
///    `nextResponder` 是公开 API，走的就是 UIKit 自己找父控制器的同一条链。
static UIViewController *QPNearestViewController(UIResponder *r) {
    UIResponder *cur = r;
    for (int i = 0; cur && i < 64; i++) {
        if ([cur isKindOfClass:[UIViewController class]]) { return (UIViewController *)cur; }
        cur = [cur nextResponder];
    }
    return nil;
}

/// 只打**确定安全**的量：类名、superview、最近 VC、window、hidden、alpha，
/// 加 UITextView/UITextField 的文本三件套。⛔ 不再向任意「声称自己是 UITextInput」
/// 的对象发 `selectedTextRange`（协议称职不代表实现存在，同一类事故）。
static NSString *QPDescribePresenterResponderSafe(UIResponder *r) {
    if (!r) { return @"nil"; }
    NSMutableString *s = [NSMutableString string];
    [s appendFormat:@"类=%@ ", NSStringFromClass(object_getClass(r))];
    if (![r isKindOfClass:[UIView class]]) {
        [s appendString:@"（不是 UIView ⇒ buildContext 第一道 guard 就 nil）"];
        return s;
    }
    UIView *v = (UIView *)r;
    [s appendFormat:@"superview=%@ ",
        v.superview ? NSStringFromClass(object_getClass(v.superview)) : @"无"];
    UIViewController *vc = QPNearestViewController(r);
    [s appendFormat:@"最近VC=%@ ", vc ? NSStringFromClass(object_getClass(vc)) : @"无"];
    UIWindow *w = v.window;
    [s appendFormat:@"window=%@", w ? NSStringFromClass(object_getClass(w)) : @"无"];
    if (w) { [s appendFormat:@"(winHidden=%d)", w.isHidden ? 1 : 0]; }
    [s appendFormat:@" hidden=%d alpha=%.2f ", v.isHidden ? 1 : 0, v.alpha];
    if ([v isKindOfClass:[UITextView class]]) {
        UITextView *tv = (UITextView *)v;
        UITextRange *sr = tv.selectedTextRange;
        [s appendFormat:@"UITextView editable=%d 可交互=%d 选中=%@ 字数=%lu tag=%ld",
         tv.isEditable ? 1 : 0, tv.isUserInteractionEnabled ? 1 : 0, sr ? @"有" : @"无",
         (unsigned long)tv.text.length, (long)tv.tag];
    } else if ([v isKindOfClass:[UITextField class]]) {
        UITextField *tf = (UITextField *)v;
        UITextRange *sr = tf.selectedTextRange;
        [s appendFormat:@"UITextField enabled=%d 可交互=%d 选中=%@ 字数=%lu",
         tf.isEnabled ? 1 : 0, tf.isUserInteractionEnabled ? 1 : 0, sr ? @"有" : @"无",
         (unsigned long)tf.text.length];
    } else {
        [s appendFormat:@"既非 UITextView 也非 UITextField ⇒ TextProxy 建不出来"];
    }
    return s;
}

static NSUInteger QPPresenterWindowCount(void) {
    NSUInteger n = 0;
    @try {                       // 自身兜底：这个数只是辅助信号，不值得为它崩进程
        for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
            if (![sc isKindOfClass:[UIWindowScene class]]) { continue; }
            n += ((UIWindowScene *)sc).windows.count;
        }
    } @catch (NSException *e) { return 0; }
    return n;
}

/// 🔴 每个 hook 的第一句都是**纯常量日志**：只要函数被调用，这句一定落盘
///    （`QPLog` 是 fopen+fputs+fclose，不缓冲）。v0.0.59 把入参描述当参数写在
///    `QPLog(...)` 里 ⇒ 一旦描述那段崩了，连「进」都没有，看起来像「hook 没被调」。
///    这类「诊断件把自己的证据吃掉」的写法，本文件第 5 条铁律已经点过名。
static void QPHookEnter(NSString *tag, UIResponder *responder) {
    QPLog(@"[hook] %@ 进", tag);          // 第一句：不碰任何对象，一定落盘
    @try {
        QPLog(@"[hook] %@ 入参 %@", tag, QPDescribePresenterResponderSafe(responder));
    } @catch (NSException *e) {
        QPLog(@"[hook] %@ 读入参抛异常：%@", tag, e.reason);
    }
}

static BOOL QPPresenterRepExternal(id self, SEL _cmd, UIResponder *responder) {
    QPHookEnter(@"外部入口", responder);
    NSUInteger before = 0;
    @try { before = QPPresenterWindowCount(); } @catch (NSException *e) {}
    BOOL ok = NO;
    @try {
        if (gQPOrigPresenterExternal) {
            ok = ((BOOL (*)(id, SEL, id))gQPOrigPresenterExternal)(self, _cmd, responder);
        }
    } @catch (NSException *e) {
        QPLog(@"[hook] 外部入口 原实现抛异常：%@", e.reason);
    }
    QPLog(@"[hook] 外部入口 出 ⇒ %@（窗口 %lu→%lu；没变多＝连 overlay 窗口都没建）",
          ok ? @"YES 已交出去" : @"NO 被拒",
          (unsigned long)before, (unsigned long)QPPresenterWindowCount());
    return ok;
}

static BOOL QPPresenterRepStandalone(id self, SEL _cmd, UIResponder *responder) {
    QPHookEnter(@"独立入口", responder);
    NSUInteger before = 0;
    @try { before = QPPresenterWindowCount(); } @catch (NSException *e) {}
    BOOL ok = NO;
    @try {
        if (gQPOrigPresenterStandalone) {
            ok = ((BOOL (*)(id, SEL, id))gQPOrigPresenterStandalone)(self, _cmd, responder);
        }
    } @catch (NSException *e) {
        QPLog(@"[hook] 独立入口 原实现抛异常：%@", e.reason);
    }
    QPLog(@"[hook] 独立入口 出 ⇒ %@（窗口 %lu→%lu）",
          ok ? @"YES 已交出去" : @"NO 被拒",
          (unsigned long)before, (unsigned long)QPPresenterWindowCount());
    return ok;
}

/// 装两个入口的 hook。**每次发 faircopy URL 前都调一次**（不是 dispatch_once）：
/// Faircopy 的 Swift 类可能比我们的 ctor 晚注册，一次性装不上就永远装不上了。
static void QPInstallPresenterEntryHooks(void) {
    if (gQPPresenterHooked) { return; }
    Class P = objc_getClass("WritingToolsPresenter");
    if (!P) {
        QPLog(@"[hook] presenter 入口 装不上：本进程没有 WritingToolsPresenter（Faircopy 没注入这里？）");
        return;
    }
    Method m1 = class_getInstanceMethod(P, sel_registerName("presentToolControllerFromExternalSource:"));
    Method m2 = class_getInstanceMethod(P, sel_registerName("presentToolControllerStandalone:"));
    if (m1) { gQPOrigPresenterExternal = method_setImplementation(m1, (IMP)QPPresenterRepExternal); }
    if (m2) { gQPOrigPresenterStandalone = method_setImplementation(m2, (IMP)QPPresenterRepStandalone); }
    gQPPresenterHooked = (m1 != NULL);
    QPLog(@"[hook] presenter 入口 装上 external=%d standalone=%d（只读，不改行为）",
          m1 ? 1 : 0, m2 ? 1 : 0);
}

/// 复刻 Faircopy `presenter declined` 那条 WTILog 里的字段（v0.0.58，只读）。
///
/// 🔴 那句 WTILog 是 `external trigger dropped 3.0.205: presenter declined
///    (kw=%lu keyWindow=%d rootPresenting=%@)` —— 它只进 NSLog，**不进 trace**，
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

static void QPDiagPresenterDecline(int round) {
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
    QPLog(@"[diag] decline r%d keyWindow=%d(%@) rootVC=%@ rootPresenting=%@ 场景=%ld/fg=%ld",
          round, key ? 1 : 0, key ? NSStringFromClass([key class]) : @"无",
          key.rootViewController ? NSStringFromClass([key.rootViewController class]) : @"无",
          QPDescribePresentedChain(key.rootViewController), (long)scenes, (long)fg);
}

static void QPDiagFaircopyProbe(int round) {
    static const double delays[] = {1.2, 3.2, 8.0};
    if (round < 0 || round > 2) { return; }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delays[round] * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        QPLog(@"[diag] probe r%d +%.1fs 卡到屏幕累计=%d 次（0 次＝这次没出来）",
              round, delays[round], gQPPresentedSeen);
        if (gQPPresentedSeen == 0) { QPDiagPresenterDecline(round); }
        QPDiagFCPending(round);
        QPDiagFCTrace(round);
        QPDiagFaircopyProbe(round + 1);
    });
}


// 前置声明：`QPPreheatThenRetry` 在本函数**下面**定义，block 里要调它。
// （v0.0.55 踩过：只把声明写在定义上方＝写在调用点以后，clang 报 implicit declaration。）
static void QPPreheatThenRetry(NSURL *u, NSString *value, CFAbsoluteTime t0);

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
        QPInstallPresenterEntryHooks();   // 必须在发 URL 之前：拦截是同步发生的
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
        QPDiagFaircopyProbe(0);
        // 重试梯：拿到「卡到屏幕」就停，没拿到就接着要，最多 4 档。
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
