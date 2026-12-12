#import "QPAction.h"
#import "QPPanel.h"
#import "QPShortcutCatalog.h"
#import "QPShortcutRunner.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>   // objc_msgSend 显式声明（C99 不再允许隐式函数声明）
#import <unistd.h>
#import <dlfcn.h>
#import <ctype.h>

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

/// 把 Objective-C 类型编码里的数字/偏移去掉，只留类型字符：`v24@0:8@16` ⇒ `v@:@`。
/// 🔴 发私有消息前必须先验形状（猜错参数 = SIGSEGV，`@try` 兜不住）。
static NSString *QPCompressedTypeEncoding(Method m) {
    if (!m) return nil;
    const char *enc = method_getTypeEncoding(m);
    if (!enc) return nil;
    NSMutableString *out = [NSMutableString string];
    for (const char *p = enc; *p; ++p) {
        unsigned char c = (unsigned char)*p;
        if (isdigit(c) || c == '+' || c == '-') continue;
        [out appendFormat:@"%c", c];
    }
    return out;
}

/// SpringBoard 自己路由 URL 的私有入口。GitHub 上 `MakrSas/LineageQS` 用它开 `prefs:`，
/// `HearseDev/3developer` 用它开 Filza/prefs —— 都比公开 `openURL:options:completionHandler:`
/// 更接近「从桌面点开」的路径，适合 handler 住在 SpringBoard 内的 URL scheme。
static BOOL QPOpenURLViaSpringBoardPrivate(NSURL *u) {
    if (!u) return NO;
    UIApplication *app = [UIApplication sharedApplication];
    SEL sel = NSSelectorFromString(@"applicationOpenURL:");
    Method m = class_getInstanceMethod([app class], sel);
    NSString *shape = QPCompressedTypeEncoding(m);
    if (![shape isEqualToString:@"v@:@"]) {
        QPLog(@"[action] SpringBoard applicationOpenURL: 不可用（shape=%@）", shape ?: @"无方法");
        return NO;
    }
    QPLog(@"[action] faircopy: SpringBoard 私有路由");

    // 🔴 只读现场：只打印窗口**类名**，绝不读 description —— 对未知对象发 description
    //    会遍历整棵视图树/摸锁，诊断件自己把 SpringBoard 卡死（真机踩过）。
    //    这一行不改变任何行为：只回答「0.8s 后 Faircopy 窗口亮了没 / 键盘窗口在不在」，
    //    这是 key 归属猜了三版以来唯一没量过的量。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        NSMutableArray *names = [NSMutableArray array];
        for (UIWindow *w in [UIApplication sharedApplication].windows) {
            [names addObject:NSStringFromClass([w class]) ?: @"?"];
        }
        QPLog(@"[action] faircopy 现场窗口: %@", [names componentsJoinedByString:@","]);
    });

    ((void (*)(id, SEL, id))objc_msgSend)(app, sel, u);
    return YES;
}

@implementation QPAction

+ (BOOL)needsConfirmForButton:(QPButton *)b {
    return [[b.action lowercaseString] isEqualToString:@"respring"];
}

+ (void)performButtonDeferred:(QPButton *)b afterDismiss:(void (^)(void))dismiss {
    // 先收起面板（0.22s 的收动画立刻开始），把同步 IPC 挪到动画期间，用户看不到等待。
    if (dismiss) dismiss();

    // 🔴🔴 v0.0.43：不能再靠「把 URL 延到还 key 之后」避开抢焦点。
    //    真机 A/B：回退前的旧 v0.0.43（URL 仍是 0.05s）能正常打开微信小程序；
    //    v0.0.42 重开版延到 0.35s 后，微信那条 URL 会让 AppProtect.dylib 在 SpringBoard 里
    //    SIGSEGV（SpringBoardUIServices → AppProtect → FrontBoard → objc_retain，地址 0x20），
    //    人脸识别还没出现就崩了。⇒ 回到 0.05s 这条已知不崩的上下文。
    //    faircopy://panel 的抢 key 改在 hide 收尾处理：URL 动作不把 key 抢回来。
    if ([[b.action lowercaseString] isEqualToString:@"url"]) {
        NSString *urlLower = [b.value lowercaseString] ?: @"";
        if ([urlLower hasPrefix:@"faircopy://"]) {
            // 🔴🔴 真机日志（v0.0.43）：`faircopy://panel ⇒ 已打开`，新路径也走了，
            //    但 Faircopy 的面板没亮出来 —— 它的 handler 在 SpringBoard 进程里执行，
            //    openURL: 时读到的 keyWindow 还是我们正在收起的面板窗口。
            //    ⇒ 这类 URL 必须**先还 key、再发 URL**（微信那条反过来，先发再还）。
            QPLog(@"[action] URL 动作先还 key（SpringBoard 内处理）");
            // 🔴🔴 还要让 hide 收尾别再抢回：否则 Faircopy 的窗口刚在 0.05~0.22s
            //    之间亮起来，0.22s 又被我们的 makeKeyWindow 抢掉 ⇒ 看着就是没打开。
            //    真机日志证据：v0.0.44 只有「先还 key」，收起仍打印「已收起」而非「不抢回 key」。
            QPLog(@"[action] faircopy: 收起也不抢回 key");
            QPMarkURLActionPending();
            QPRestorePanelPreviousKeyNow();
        } else {
            QPMarkURLActionPending();
        }
    }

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

        // 🔴🔴 v0.0.46：只给 faircopy:// 换一条路 —— SpringBoard 自己的 URL 路由器。
        //    为什么不再调 key 时序：0.0.43/44/45 三版都在「谁拿着 key」上打转，
        //    0.0.44 被真机推翻，0.0.45 尚无结论。公开 `openURL:options:` 从 SpringBoard
        //    内部发出去要先经一层转发，读到的激活上下文未必是「从桌面点开」那一套；
        //    `applicationOpenURL:` 是 SpringBoard 自己收 URL 的入口（GitHub 上
        //    LineageQS / 3developer 打开 prefs: 都走它），更接近真实点击。
        //    🔴 微信 **不进这条分支**：0.35s 那次改动让 AppProtect 在 SpringBoard 崩过，
        //       URL 路由对微信必须保持 v0.0.43 那套已知不崩的上下文。
        //    🔴 签名不匹配就回落公开 API（等价于 v0.0.45），不会更糟；shape 校验在
        //       QPOpenURLViaSpringBoardPrivate 里，猜错参数会 SIGSEGV 且 @try 兜不住。
        if ([[value lowercaseString] hasPrefix:@"faircopy://"] &&
            QPOpenURLViaSpringBoardPrivate(u)) {
            return YES;
        }

        [[UIApplication sharedApplication] openURL:u options:@{} completionHandler:^(BOOL success) {
            QPLog(@"[action] url %@ ⇒ %@", value, success ? @"已打开" : @"失败");
            if (!success) QPFailFeedback();
        }];
        return YES;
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
