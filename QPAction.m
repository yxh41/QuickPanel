#import "QPAction.h"
#import "QPShortcutCatalog.h"
#import "QPShortcutRunner.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>   // objc_msgSend 显式声明（C99 不再允许隐式函数声明）
#import <unistd.h>
#import <dlfcn.h>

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
/// 只读诊断用：问 LaunchServices「谁认领这个 URL」。返回 App proxy 数组。
/// 🔴 只声明、只在 respondsToSelector 通过后调，签名按 community 通用形状 `@@:@`。
- (NSArray *)applicationsForOpeningURL:(NSURL *)url;
@end

// 🔴 锁屏方法的归属（核对过 theos 官方头文件 + Perseus / PassBy / Clauditis / FaceDown 的实现）：
//   - `SpringBoard -_simulateLockButtonPress` —— theos/headers/SpringBoard/SpringBoard.h:22。
//     模拟电源键，走系统完整的锁屏状态机，和真按电源键是同一条路。
//   - `SBLockScreenManager -lockUIFromSource:withOptions:` —— theos/headers/SpringBoard/SBLockScreenManager.h:9。
//     备路。ipadOSKiosk / ioscpy 里 source 都传 1。
//   - 🔴 `lockDeviceAnimated:` 属于 **SBSLockScreenService**（SpringBoardServices 的 XPC 服务协议），
//     不属于 SBLockScreenManager。旧版挂错类 ⇒ respondsToSelector 恒 NO ⇒ 只震动不锁屏。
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

/// 只读诊断：问 LaunchServices「到底谁认领这个 URL scheme」。
///
/// 🔴🔴 为什么必须量这一条：faircopy://panel 已经用四种发法试过（跳过探测 / 主线程探测 /
///    后台探测信返回值 / 后台探测不信返回值），openURL 每次都回 success=YES，但
///    `prevKey=SBHomeScreenWindow` 证明 Faircopy 从没到前台。四个组合都无效 ⇒ 瓶颈很可能
///    **不在我们怎么发**，而在「系统里有没有 App 认领这个 scheme」。
///    这个量从头到尾没打过，是这条链上唯一的空白。
/// ⚠️ 纯只读：不 openURL、不改状态、不拿返回值做任何判断；拿不到就只说拿不到。
static void QPDiagURLHandler(NSString *value, NSURL *u, id ws) {
    if (!ws || !u) return;
    SEL sel = NSSelectorFromString(@"applicationsForOpeningURL:");
    if (![ws respondsToSelector:sel]) {
        QPLog(@"[diag] 认领 %@ ⇒ applicationsForOpeningURL 不可用（换一条诊断）", value);
        return;
    }
    id ret = ((id (*)(id, SEL, id))objc_msgSend)(ws, sel, u);
    if (![ret isKindOfClass:[NSArray class]]) {
        QPLog(@"[diag] 认领 %@ ⇒ 返回的不是数组（%@）", value,
              ret ? NSStringFromClass([ret class]) : @"nil");
        return;
    }
    NSArray *apps = (NSArray *)ret;
    if (apps.count == 0) {
        // 🔴 这句是关键判据：没有任何 App 认领 ⇒ 后面怎么 openURL 都不可能打开。
        QPLog(@"[diag] 认领 %@ ⇒ (空) 没有 App 认领这个 scheme", value);
        return;
    }
    NSMutableArray *names = [NSMutableArray array];
    for (id p in apps) {
        // 只读 bundleIdentifier：先问 respondsToSelector，再发消息。
        // 🔴 不用 valueForKey: —— KVC 对不认识的键会抛 NSUnknownKeyException，
        //    在后台队列上没人接就是整进程崩，而这里只是拿个名字。
        NSString *bid = nil;
        SEL bidSel = NSSelectorFromString(@"bundleIdentifier");
        if ([p respondsToSelector:bidSel]) {
            bid = ((id (*)(id, SEL))objc_msgSend)(p, bidSel);
        }
        // 不是字符串就当没拿到：`.length` 打在非字符串上同样会崩。
        BOOL isStr = [bid isKindOfClass:[NSString class]] && [bid length] > 0;
        [names addObject:isStr ? bid : (NSStringFromClass([p class]) ?: @"?")];
    }
    QPLog(@"[diag] 认领 %@ ⇒ %lu 个：%@", value, (unsigned long)apps.count,
          [names componentsJoinedByString:@","]);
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

        // 🔴🔴 v0.0.50：这趟敏感入口探测**必须保留**，只换线程。
        //    为什么必须保留：v0.0.48 曾用 scheme 白名单跳过它 ⇒ 真机 faircopy 打不开 +
        //    微信首开进安全模式（日志两个 session 隔 48s 重启）。它返回「被拒」只是没从那条
        //    发出，但它触发了 LaunchServices 的 handler 解析/预热，是后面公开 openURL 成功的
        //    前置条件。**返回 NO ≠ 没做事**。
        //    为什么必须换线程：这趟是**同步 XPC 跑在主线程**，每次都要白等到「被拒」⇒
        //    用户「url 动作每次都慢」，且收起动画被顶到它之后。对比 app 动作：它早就在
        //    `dispatch_async(global_queue)` 里调 LSApplicationWorkspace 的另一个方法
        //    （`openApplicationWithBundleID:`）并长期稳定 ⇒ 这类调用后台是安全的。
        //    ⇒ 探测挪后台（保留副作用、不占主线程），完成后回主线程发公开 openURL。
        //    🔴 顺序不变：探测在前、公开入口在后 —— 这个先后正是 handler 能被唤起的前提。
        // 🔴 `[timing]` 是这一版的验证手段（只读，不改行为）：「每次都慢」到底慢在探测、
        //    还是慢在公开入口发起/回调，只能靠这组数字说清，不再凭日志顺序猜（已猜错两版）。
        CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
        QPLog(@"[timing] 入口 t=%.3f", t0);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            Class wsCls = NSClassFromString(@"LSApplicationWorkspace");
            if (wsCls) {
                // 🔴 必须用**有类型**的指针：向裸 `id` 发未声明选择器时，编译器按返回 `id` 处理，
                //    `BOOL ok = [ws …]` 会变成指针转整数 —— 那是一行看着能过、行为靠运气的代码。
                QPLSApplicationWorkspace *ws = [wsCls defaultWorkspace];
                // 只读诊断：先问「谁认领这个 scheme」，再照原路走。不改变任何行为。
                QPDiagURLHandler(value, u, ws);
                if ([ws respondsToSelector:@selector(openSensitiveURL:withOptions:)]) {
                    BOOL ok = [ws openSensitiveURL:u withOptions:@{}];
                    CFAbsoluteTime t1 = CFAbsoluteTimeGetCurrent();
                    // 🔴🔴🔴 v0.0.51：这里的返回值**只记账，绝不当门**。
                    //    真机血证（0.0.50）：同一 API 换线程后返回值会反 —— 主线程回 NO（被拒）、
                    //    后台回 **YES（已发出）**，但 faircopy 依然打不开、微信首开还进安全模式。
                    //    ⇒ 后台这个 YES 是**假阳性**：它压根没把 App 拉起来。
                    //    0.0.50 就是 `if (ok) return;` 信了这个谎，跳过唯一真正有效的公开
                    //    openURL ⇒ 打不开 + 崩。**返回 YES ≠ 打开了**（比「返回 NO ≠ 没做事」更坑）。
                    //    ⇒ 探测唯一的作用是**预热**（先跑一趟让 LaunchServices 解析 handler），
                    //      跑完无论回什么，都必须回主线程发公开 openURL —— 那才是真正唤起 App 的一步。
                    QPLog(@"[timing] 后台敏感入口 %@ +%.0fms（仅预热，不作判据）",
                          ok ? @"已发出" : @"被拒", (t1 - t0) * 1000.0);
                    QPLog(@"[timing] 探测仅预热，公开入口必发");
                }
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                CFAbsoluteTime t2 = CFAbsoluteTimeGetCurrent();
                QPLog(@"[timing] 公开入口发起 +%.0fms", (t2 - t0) * 1000.0);
                [[UIApplication sharedApplication] openURL:u options:@{} completionHandler:^(BOOL success) {
                    QPLog(@"[action] url %@ ⇒ %@ +%.0fms", value,
                          success ? @"已打开" : @"失败",
                          (CFAbsoluteTimeGetCurrent() - t0) * 1000.0);
                    if (!success) QPFailFeedback();
                }];
            });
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
