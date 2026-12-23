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
#import <CoreFoundation/CoreFoundation.h>   // CFPreferences：锁定声系统开关读写别的域（v0.1.47）
#import <mach/mach_time.h>   // mach_absolute_time()：重开当前应用的 Home 键 IOHID 事件时间戳（v0.1.55）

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

#pragma mark - 状态型开关的私有 API helper（从 ReachDeck 源码移植，全部 fail-safe）

// 🔴 这一套helper的规矩来自你自己 ReachDeck 的 RBQuickControlsCard.m（vcamx 真机验证过多轮）：
//    · 类不在先 dlopen 宿主 framework 再问一次；
//    · 发送任何私有选择器前先 respondsToSelector / class_respondsToSelector；
//    · 类方法和实例方法分开问（元类上问类方法）；
//    · 绝不扫描全类、绝不猜 types、绝不把消息发给 nil。
static BOOL QPStreq(const char *a, const char *b) {
    if (!a || !b) return NO;
    while (*a && *b) { if (*a != *b) return NO; a++; b++; }
    return *a == *b;
}

// dlopen 小缓存。只在 SpringBoard 主线程调用 => 不需要锁。
// 🔴 v0.1.60：实际用到的私有 framework 路径有 15+ 条（LowPowerMode / CoreDuet /
//    PreferencesUI / ReplayKit / IOKit / BKS / BluetoothManager / NetworkExtension /
//    AVFoundation …），8 槽不够；满槽后每来一条新路径都要重新 dlopen。
//    🔴 而且失败(NULL)绝不入槽：否则一次瞬时 dlopen 失败会把这条路径永久钉死，
//       后续再也拿不到它（QPPrivateClass 的兜底全废）。
static void *QPPrivateDl(const char *path) {
    static const char *s_path[24];
    static void *s_handle[24];
    static int s_count = 0;
    if (!path) return NULL;
    for (int i = 0; i < s_count; i++) if (QPStreq(s_path[i], path)) return s_handle[i];
    void *h = dlopen(path, RTLD_NOW);
    if (h && s_count < 24) { s_path[s_count] = path; s_handle[s_count] = h; s_count++; }
    return h;
}

static Class QPPrivateClass(const char *name, const char *frameworkPath) {
    Class c = objc_getClass(name);
    if (!c && frameworkPath) { QPPrivateDl(frameworkPath); c = objc_getClass(name); }
    return c;
}

static BOOL QPCan(id o, SEL s) { return o != nil && [o respondsToSelector:s]; }

/// 类方法要问元类；直接 [Class respondsToSelector:] 问不到 +xxx。
static BOOL QPCanClass(Class c, SEL s) {
    if (!c) return NO;
    Class meta = object_getClass(c);
    return meta && class_respondsToSelector(meta, s);
}

static id QPSharedInstance(Class c) {
    SEL s = NSSelectorFromString(@"sharedInstance");
    if (!QPCanClass(c, s)) return nil;
    return ((id (*)(id, SEL))objc_msgSend)((id)c, s);
}

// 前向声明：定义在下面（VPN 段之后），前面的动作就要用（C99 不许隐式声明）。
static BOOL QPVPMethodSigIs(Class c, SEL sel, const char *wantA, const char *wantB);
static void QPTypeChars(const char *enc, char *out, size_t cap);   // v0.1.53 低电量诊断打签名用

#pragma mark - 系统开关型动作的持久化开关（v0.1.43；hook 与按钮共用同一真值）

// 🔴 不依赖 sst 是否安装：QuickPanel 自己存开关、自己在 SpringBoard 侧 hook。
//    路径选 SpringBoard 一定能写的 Preferences 目录（和 VPN 记忆同域，跨进程可读）。
static NSString *const kQPTogglesPath = @"/var/mobile/Library/Preferences/com.yxh41.quickpanel.toggles.plist";

BOOL QPToggleIsOn(NSString *key) {
    if (!key.length) return NO;
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:kQPTogglesPath];
    return [[d objectForKey:key] boolValue];
}

void QPToggleSet(NSString *key, BOOL on) {
    if (!key.length) return;
    NSMutableDictionary *d = [[NSDictionary dictionaryWithContentsOfFile:kQPTogglesPath] mutableCopy];
    if (!d) d = [NSMutableDictionary dictionary];
    [d setObject:@(on) forKey:key];
    BOOL wrote = [d writeToFile:kQPTogglesPath atomically:YES];
    QPLog(@"[action] 系统开关 %@ ⇒ %@（写盘=%@）", key, on ? @"开" : @"关", wrote ? @"成功" : @"失败");
}

#pragma mark - 系统锁定声开关（v0.1.45 初版 / v0.1.47 改真值域与键）

// 🔴 真值 = 系统自己的「锁定声」设置，但这把钥匙 0.1.45 拿错了：
//    0.1.45 写的是 `com.apple.springboard` 的 `PlayLockSound`，真机写进去、读得回（1/0 都有），
//    可是系统设置里的开关和锁屏提示音都不动。
//    0.1.46 只读诊断扫系统 Sounds.plist 拿到直接证据 —— 「锁定声」那个开关（specifier id
//    `LOCK_SOUND_SWITCH`, PSSwitchCell）写的是：
//        defaults = com.apple.preferences.sounds , key = lock-audio
//    所以 0.1.47 改读写这个域/键；老的 PlayLockSound 不再碰（没人在读它）。
//    键不存在 = 系统默认（开）。
static NSString *const kQPLockSoundDomain = @"com.apple.preferences.sounds";
static NSString *const kQPLockSoundKey    = @"lock-audio";

BOOL QPLockSoundEnabled(void) {
    CFStringRef dom = (__bridge CFStringRef)kQPLockSoundDomain;
    // 先同步再取：进程缓存可能停在别的进程（设置 App）改之前的值。
    CFPreferencesAppSynchronize(dom);
    CFPropertyListRef v = CFPreferencesCopyAppValue((__bridge CFStringRef)kQPLockSoundKey, dom);
    if (!v) return YES;
    id obj = (__bridge_transfer id)v;
    return [obj respondsToSelector:@selector(boolValue)] ? [obj boolValue] : YES;
}

static BOOL QPLockSoundSet(BOOL on) {
    CFStringRef dom = (__bridge CFStringRef)kQPLockSoundDomain;
    CFStringRef key = (__bridge CFStringRef)kQPLockSoundKey;
    CFPreferencesSetValue(key, (__bridge CFPropertyListRef)@(on), dom,
                          kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    BOOL synced = CFPreferencesSynchronize(dom, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    // 跟 Settings 的 PSSwitchCell 一样发一次通知，让同进程里的监听者重新取值。
    [[NSNotificationCenter defaultCenter] postNotificationName:NSUserDefaultsDidChangeNotification object:nil];
    BOOL after = QPLockSoundEnabled();
    QPLog(@"[action] 锁定声 系统开关 ⇒ 域=%@ 键=%@ 想写%@（写后读回=%@，同步=%d）",
          kQPLockSoundDomain, kQPLockSoundKey, on ? @"开" : @"关", after ? @"开" : @"关", synced ? 1 : 0);
    // 落盘确认：同步返回 1 不等于文件已写出（0.1.45 真机就出现过「读回=开、磁盘=0」），
    // 所以 0.6s 后在后台直接读文件再打一行，下一次排查不用再猜。
    NSString *path = [@"/var/mobile/Library/Preferences"
                      stringByAppendingPathComponent:[kQPLockSoundDomain stringByAppendingString:@".plist"]];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0), ^{
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:path];
        QPLog(@"[action] 锁定声 落盘 0.6s ⇒ 可读=%d %@=%@",
              d != nil ? 1 : 0, kQPLockSoundKey, d[kQPLockSoundKey] ?: @"(无)");
    });
    return after == on;
}

#pragma mark - 方向锁（v0.1.51；路径来自用户自己的 ReachDeck 721 真机验证）

// 真值：SBOrientationLockManager 的 `isUserLocked`（用户自己锁的），
// 没有就退 `isEffectivelyLocked`。写：`lock` / `unlock`。
// 🔴 不猜签名：BOOL 方法压数字后须 `B@:`/`c@:`，写方法须 `v@:`；不满足就不动，
//    也不假装成功。单例名按 ReachDeck 的验证顺序试，不扫全类。
static id QPOrientManager(void) {
    Class c = QPPrivateClass("SBOrientationLockManager",
                "/System/Library/PrivateFrameworks/SpringBoard.framework/SpringBoard");
    if (!c) return nil;
    NSArray *names = @[ @"sharedInstance", @"sharedManager", @"sharedController" ];
    for (NSString *n in names) {
        SEL s = NSSelectorFromString(n);
        if (QPCanClass(c, s)) return ((id (*)(id, SEL))objc_msgSend)((id)c, s);
    }
    return nil;
}

static BOOL QPOrientRead(void) {
    id mgr = QPOrientManager();
    Class c = [mgr class];
    SEL sUser = NSSelectorFromString(@"isUserLocked");
    if (QPVPMethodSigIs(c, sUser, "B@:", "c@:")) {
        return ((BOOL (*)(id, SEL))objc_msgSend)(mgr, sUser);
    }
    SEL sEff = NSSelectorFromString(@"isEffectivelyLocked");
    if (QPVPMethodSigIs(c, sEff, "B@:", "c@:")) {
        return ((BOOL (*)(id, SEL))objc_msgSend)(mgr, sEff);
    }
    return NO;
}

static BOOL QPOrientSet(BOOL lock) {
    id mgr = QPOrientManager();
    SEL s = NSSelectorFromString(lock ? @"lock" : @"unlock");
    if (!QPVPMethodSigIs([mgr class], s, "v@:", NULL)) {
        QPLog(@"[action] 方向锁 写不进去（manager=%d 方法=%@）", mgr ? 1 : 0, NSStringFromSelector(s));
        return NO;
    }
    ((void (*)(id, SEL))objc_msgSend)(mgr, s);
    // 回读在时间窗之后做（写入当帧常还没生效），日志说事实不说"调用返回"。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        QPLog(@"[action] 方向锁 回读 ⇒ %@（想写%@）",
              QPOrientRead() ? @"开" : @"关", lock ? @"开" : @"关");
    });
    return YES;
}

#pragma mark - 低电量模式（v0.1.53；判定改回用户 ReachDeck/vcamx 真机验证的 respondsToSelector 路径）

// 真值：NSProcessInfo.isLowPowerModeEnabled（公开 API，和系统设置同一个值）。
//
// 🔴🔴 v0.1.52 为什么写不进去：三级全部用 QPVPMethodSigIs 比签名（v@:q@ / v@:i@ 等），
//    签名字符串是我按头文件猜的，真机上一级都不匹配 ⇒ 一个私有消息都没发 ⇒ 日志
//    「写不进去」。而用户自己的 ReachDeck / vcamx 在同一台真机上只用 respondsToSelector
//    就直接调、功能一直可用 —— 那才是被真机验证过的路径。v0.1.53 照搬它：
//      · 判定用 QPCan（respondsToSelector），不再拿猜的签名字符串当硬闸门；
//      · 签名只打进日志留真值，不再决定「调不调」；
//      · 每级打「类/单例/方法」三态，万一还失败，用户贴一次日志就能看出断在哪一环。
//    fail-safe 仍在：类不在、单例取不到、selector 不响应，都不发私有消息，逐级退。
static BOOL QPLowPowerRead(void) {
    return [NSProcessInfo processInfo].isLowPowerModeEnabled;
}

// 打印一档的可用性三态 + 真机实际签名（签名只记录，不参与判定）。
static void QPLowPowerTierLog(NSString *tier, Class cls, id obj, SEL sel) {
    char sig[48];
    Method m = obj ? class_getInstanceMethod([obj class], sel) : NULL;
    QPTypeChars(m ? method_getTypeEncoding(m) : NULL, sig, sizeof(sig));
    QPLog(@"[action] 低电量 %@ 类=%d 单例=%d 方法=%d 签名=%s",
          tier, cls != nil ? 1 : 0, obj != nil ? 1 : 0,
          (obj && [obj respondsToSelector:sel]) ? 1 : 0, sig[0] ? sig : "(nil)");
}

static BOOL QPLowPowerSet(BOOL on) {
    NSInteger want = on ? 1 : 0;

    // ① _PMLowPowerMode setPowerMode:fromSource:（真机主路径，ReachDeck/vcamx 都验证过）
    Class pmc = QPPrivateClass("_PMLowPowerMode",
                   "/System/Library/PrivateFrameworks/LowPowerMode.framework/LowPowerMode");
    id pm = QPSharedInstance(pmc);
    SEL s1 = NSSelectorFromString(@"setPowerMode:fromSource:");
    QPLowPowerTierLog(@"档①", pmc, pm, s1);
    if (QPCan(pm, s1)) {
        ((void (*)(id, SEL, NSInteger, id))objc_msgSend)(pm, s1, want, @"QuickPanel");
    } else {
        // ② _CDBatterySaver setMode:
        Class bsc = QPPrivateClass("_CDBatterySaver",
                       "/System/Library/PrivateFrameworks/CoreDuet.framework/CoreDuet");
        if (!bsc) bsc = QPPrivateClass("_CDBatterySaver",
                      "/System/Library/PrivateFrameworks/PreferencesUI.framework/PreferencesUI");
        id bs = QPSharedInstance(bsc);
        SEL s2 = NSSelectorFromString(@"setMode:");
        QPLowPowerTierLog(@"档②", bsc, bs, s2);
        if (QPCan(bs, s2)) {
            ((void (*)(id, SEL, NSInteger))objc_msgSend)(bs, s2, want);
        } else {
            // ③ PSLowPowerModeSettingsDetail setEnabled:
            Class dtc = QPPrivateClass("PSLowPowerModeSettingsDetail",
                          "/System/Library/PrivateFrameworks/PreferencesUI.framework/PreferencesUI");
            if (!dtc) dtc = QPPrivateClass("PSLowPowerModeSettingsDetail",
                          "/System/Library/PrivateFrameworks/Preferences.framework/Preferences");
            id dt = QPSharedInstance(dtc);
            SEL s3 = NSSelectorFromString(@"setEnabled:");
            QPLowPowerTierLog(@"档③", dtc, dt, s3);
            if (!QPCan(dt, s3)) {
                QPLog(@"[action] 低电量 写不进去（三级都不响应；见上面三档的三态）");
                return NO;
            }
            ((void (*)(id, SEL, BOOL))objc_msgSend)(dt, s3, on);
        }
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        QPLog(@"[action] 低电量 回读 ⇒ %@（想写%@）",
              QPLowPowerRead() ? @"开" : @"关", on ? @"开" : @"关");
    });
    return YES;
}

#pragma mark - 录屏（v0.1.54；RPScreenRecorder，ReachDeck/vcamx 真机验证路径）

// 录屏是 momentary 动作（点一下 start、再点一下 stop），但真值是系统 isRecording，
// 所以格子能显示「正在录」+ 开时描边（用户 0.1.54 要的）。两个按钮 record / recordmic
// 共享同一个 RPScreenRecorder 单例 ⇒ 录屏中两格都亮，这是物理事实不是 bug。
// 🔴 单例是 +sharedRecorder（不是 QPSharedInstance 找的 sharedInstance），单独取。
// 🔴 判定全用 QPCan（respondsToSelector），签名只进日志、不当硬闸门 —— v0.1.53 低电量
//    用猜的签名当闸门的教训，不再重犯。block 签名逐字照搬验证过的 (id)^(NSError *e)。
static id QPRecordInstance(void) {
    Class c = QPPrivateClass("RPScreenRecorder",
                             "/System/Library/Frameworks/ReplayKit.framework/ReplayKit");
    SEL s = NSSelectorFromString(@"sharedRecorder");
    if (!QPCanClass(c, s)) return nil;
    return ((id (*)(id, SEL))objc_msgSend)((id)c, s);
}

static BOOL QPRecordRead(void) {
    id rec = QPRecordInstance();
    SEL s = NSSelectorFromString(@"isRecording");
    if (!QPCan(rec, s)) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(rec, s);
}

// mic=NO → record（不带麦）；mic=YES → recordmic（带麦，可能有授权弹窗）。
static BOOL QPRecordToggle(BOOL mic) {
    id rec = QPRecordInstance();
    if (!rec) {
        QPLog(@"[action] 录屏 写不进去（RPScreenRecorder/sharedRecorder 取不到）");
        return NO;
    }
    SEL sIs = NSSelectorFromString(@"isRecording");
    BOOL recording = QPCan(rec, sIs) ? ((BOOL (*)(id, SEL))objc_msgSend)(rec, sIs) : NO;

    if (recording) {
        SEL sStop  = NSSelectorFromString(@"stopSystemRecording:");
        SEL sStop2 = NSSelectorFromString(@"stopRecordingWithHandler:");
        if (QPCan(rec, sStop)) {
            ((void (*)(id, SEL, id))objc_msgSend)(rec, sStop, (id)^(NSError *e) { (void)e; });
            QPLog(@"[action] 录屏 → stopSystemRecording:");
            return YES;
        }
        if (QPCan(rec, sStop2)) {
            ((void (*)(id, SEL, id))objc_msgSend)(rec, sStop2, (id)^(NSError *e) { (void)e; });
            QPLog(@"[action] 录屏 → stopRecordingWithHandler:");
            return YES;
        }
        QPLog(@"[action] 录屏 写不进去（正在录但两个 stop 选择器都不响应）");
        return NO;
    }

    // 开始：先设麦克风（vcamx 验证路径，带读回），再 start。
    SEL sSetMic = NSSelectorFromString(@"setMicrophoneEnabled:");
    SEL sGetMic = NSSelectorFromString(@"isMicrophoneEnabled");
    if (QPCan(rec, sSetMic)) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(rec, sSetMic, mic);
        BOOL back = QPCan(rec, sGetMic) ? ((BOOL (*)(id, SEL))objc_msgSend)(rec, sGetMic) : NO;
        QPLog(@"[action] 录屏 设 microphoneEnabled=%d（读回 %d）", (int)mic, (int)back);
    } else {
        QPLog(@"[action] 录屏 ⚠️ 无 setMicrophoneEnabled:（只靠 start 的 mic 参数）");
    }
    SEL sFull  = NSSelectorFromString(@"startRecordingWithMicrophoneEnabled:windowToRecord:systemRecording:handler:");
    SEL sStart = NSSelectorFromString(@"startSystemRecordingWithMicrophoneEnabled:handler:");
    if (QPCan(rec, sFull)) {
        ((void (*)(id, SEL, BOOL, id, BOOL, id))objc_msgSend)(rec, sFull, mic, nil, YES,
                                                            (id)^(NSError *e) { (void)e; });
        QPLog(@"[action] 录屏 → 档① startRecordingWithMicrophoneEnabled:%d window:nil system:YES", (int)mic);
    } else if (QPCan(rec, sStart)) {
        ((void (*)(id, SEL, BOOL, id))objc_msgSend)(rec, sStart, mic, (id)^(NSError *e) { (void)e; });
        QPLog(@"[action] 录屏 → 档② startSystemRecordingWithMicrophoneEnabled:%d", (int)mic);
    } else {
        QPLog(@"[action] 录屏 写不进去（两个 start 选择器都不响应）");
        return NO;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        QPLog(@"[action] 录屏 0.6s 回读 ⇒ %@", QPRecordRead() ? @"录制中" : @"未录");
    });
    return YES;
}

#pragma mark - 重开当前应用（v0.1.55；路径来自用户自己的 vcamx `sys:restartapp` 735/735b/735c 真机迭代）

// 这是一个 **momentary 动作**（点一下执行一次，没有开/关状态）⇒ 不进 QPActionHasState/StateOn，
// 也不需要值（值留空即可）。
//
// 全链路照 vcamx 735/735b/735c 三轮真机迭代出来的最终形态：
//   ⭐ 取前台 App：SpringBoard `-_accessibilityFrontMostApplication`（**同进程**，内部走
//      SBSceneManagerCoordinator）→ 退 `SBSceneManagerCoordinator.sharedInstance`
//      → `mainDisplaySceneManager` 的 `_foregroundApplication` / `foregroundApplication`。
//      🔴🔴 绝不用 `SBSCopyFrontmostApplicationDisplayIdentifier`：那是 SpringBoardServices 的
//      **跨进程** API，在 SB 主线程里调 = 同步问自己 ⇒ 自锁死（vcamx 690 的卡死就是这么来的）。
//   ⭐ 退出动画：`[SpringBoard homeHardwareButton]` → `emulateHomeButtonEventsIfNeeded:`，
//      事件用 `IOHIDEventCreateKeyboardEvent(alloc, mach_absolute_time(), 0x0C, 0x40, YES, 0)`
//      （Consumer/Home，与 AssistiveTouch 按 Home 同一批方法）；退 `_simulateHomeButtonPress`；
//      都没有就**直接杀（无动画）**，功能不丢。
//      🔴 vcamx 735b 真机已证伪「本机有 `_simulateHomeButtonPress`」⇒ 首选是 homeHardwareButton。
//   ⭐ 杀进程：BackBoardServices `BKSTerminateApplicationForReasonAndReportWithDescription`
//      （dlsym：RTLD_DEFAULT 优先，找不到再 dlopen 该框架）。
//   ⭐ 重开：`LSApplicationWorkspace -openApplicationWithBundleID:`，失败退
//      `SBSLaunchApplicationWithIdentifier`（SpringBoardServices）。
//   🔴🔴 重开这一段**必须在后台队列**跑：启动 App 要靠 SB 主线程跑 scene 事务，在主线程同步调
//      `openApplicationWithBundleID:` = 把主线程堵死 ⇒ 事务永远跑不完 ⇒ 两次调用各等满 10s
//      超时（vcamx 735 真机日志 10.008s + 10.002s = 21.491s 才开出来）。
//      挪到后台队列把主线程让出来，启动才真正完成。
//   🔴 所有 dlsym/dlopen 都在**主线程**先解析完（QPPrivateDl 无锁、约定主线程用），
//      后台块只捕获结果、只发消息和写 QPLog（QPLog 自带 pthread_mutex，跨线程安全）。
//
// 返回 YES 的语义 = 「已开始执行」（里面有 0.45s+0.35s 的定时等待），不是「已经开出来了」。
// 无前台 App（桌面 / 取不到 bid / bid 是 springboard）⇒ 不执行、振动反馈。
static BOOL QPRestartApp(void) {
    NSString *bid = nil;
    NSString *src = @"(none)";

    // ── 档①：SpringBoard -_accessibilityFrontMostApplication ──
    Class cSB = objc_getClass("SpringBoard");
    SEL sShared = NSSelectorFromString(@"sharedApplication");
    id sbApp = QPCanClass(cSB, sShared)
             ? ((id (*)(id, SEL))objc_msgSend)((id)cSB, sShared) : nil;
    SEL sFront = NSSelectorFromString(@"_accessibilityFrontMostApplication");
    id front = QPCan(sbApp, sFront)
             ? ((id (*)(id, SEL))objc_msgSend)(sbApp, sFront) : nil;
    if (front) src = @"SB._accessibilityFrontMostApplication";

    // ── 档②：SBSceneManagerCoordinator → mainDisplaySceneManager → 前台 App ──
    if (!front) {
        Class cSMC = objc_getClass("SBSceneManagerCoordinator");
        SEL sInst = NSSelectorFromString(@"sharedInstance");
        id coord = QPCanClass(cSMC, sInst)
                 ? ((id (*)(id, SEL))objc_msgSend)((id)cSMC, sInst) : nil;
        SEL sMain = NSSelectorFromString(@"mainDisplaySceneManager");
        id sm = QPCan(coord, sMain)
              ? ((id (*)(id, SEL))objc_msgSend)(coord, sMain) : nil;
        for (NSString *nm in @[ @"_foregroundApplication", @"foregroundApplication" ]) {
            SEL s = NSSelectorFromString(nm);
            if (!QPCan(sm, s)) continue;
            id v = ((id (*)(id, SEL))objc_msgSend)(sm, s);
            if (v) { front = v; src = [@"SBSceneManager." stringByAppendingString:nm]; break; }
        }
    }

    // ── 取 bundle id（bundleIdentifier 优先，displayIdentifier 兜底）──
    if (front) {
        for (NSString *nm in @[ @"bundleIdentifier", @"displayIdentifier" ]) {
            SEL s = NSSelectorFromString(nm);
            if (!QPCan(front, s)) continue;
            id v = ((id (*)(id, SEL))objc_msgSend)(front, s);
            if ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) { bid = v; break; }
        }
    }
    QPLog(@"[action] 重开 前台 bid=%@（来源=%@）", bid.length ? bid : @"(nil)", src);
    if (!bid.length || [bid isEqualToString:@"com.apple.springboard"]) {
        QPLog(@"[action] 重开 ⚠️ 当前没有前台 App（桌面/取不到）⇒ 不执行");
        return NO;
    }

    // ── 退出动画：模拟 Home 键（优先 homeHardwareButton + IOHID 事件）──
    BOOL homed = NO;
    SEL sHHB = NSSelectorFromString(@"homeHardwareButton");
    SEL sEmu = NSSelectorFromString(@"emulateHomeButtonEventsIfNeeded:");
    if (QPCan(sbApp, sHHB)) {
        id hb = ((id (*)(id, SEL))objc_msgSend)(sbApp, sHHB);
        if (QPCan(hb, sEmu)) {
            typedef void *(*QPIOHIDKbd)(CFAllocatorRef, uint64_t, uint16_t,
                                         uint16_t, Boolean, uint32_t);
            QPIOHIDKbd mkEv = (QPIOHIDKbd)dlsym(RTLD_DEFAULT, "IOHIDEventCreateKeyboardEvent");
            if (!mkEv) {
                void *hIOK = QPPrivateDl("/System/Library/Frameworks/IOKit.framework/IOKit");
                if (hIOK) mkEv = (QPIOHIDKbd)dlsym(hIOK, "IOHIDEventCreateKeyboardEvent");
            }
            if (mkEv) {
                void *ev = mkEv(kCFAllocatorDefault, mach_absolute_time(),
                                (uint16_t)0x0C, (uint16_t)0x40, (Boolean)1, (uint32_t)0);
                if (ev) {
                    ((void (*)(id, SEL, void *))objc_msgSend)(hb, sEmu, ev);
                    CFRelease((CFTypeRef)ev);
                    homed = YES;
                    QPLog(@"[action] 重开 ① ✅ 已模拟 Home 键（SBHomeHardwareButton.emulateHomeButtonEventsIfNeeded:）");
                } else {
                    QPLog(@"[action] 重开 ① ⚠️ IOHIDEventCreateKeyboardEvent 返回 NULL");
                }
            } else {
                QPLog(@"[action] 重开 ① ⚠️ 取不到 IOHIDEventCreateKeyboardEvent（IOKit 未加载？）");
            }
        } else {
            QPLog(@"[action] 重开 ① ⚠️ SpringBoard.homeHardwareButton 存在，但不响应 emulateHomeButtonEventsIfNeeded:");
        }
    }
    if (!homed) {
        SEL sHome = NSSelectorFromString(@"_simulateHomeButtonPress");
        if (QPCan(sbApp, sHome)) {
            ((void (*)(id, SEL))objc_msgSend)(sbApp, sHome);
            homed = YES;
            QPLog(@"[action] 重开 ① ✅ 已模拟 Home 键（SpringBoard._simulateHomeButtonPress）");
        }
    }
    if (!homed) {
        QPLog(@"[action] 重开 ① ⚠️ 无可用 Home 模拟通路 ⇒ 直接杀（无退出动画）");
    }

    // ── 杀进程符号 & 重开的兜底符号（都在主线程先解析好）──
    typedef void (*QPBKSKill)(CFStringRef, int, int, CFStringRef);
    QPBKSKill killFn = (QPBKSKill)dlsym(RTLD_DEFAULT,
                                        "BKSTerminateApplicationForReasonAndReportWithDescription");
    if (!killFn) {
        void *hBKS = QPPrivateDl("/System/Library/PrivateFrameworks/"
                                 "BackBoardServices.framework/BackBoardServices");
        if (hBKS) killFn = (QPBKSKill)dlsym(hBKS,
                            "BKSTerminateApplicationForReasonAndReportWithDescription");
    }
    typedef int (*QPSBSLaunch)(CFStringRef, Boolean);
    QPSBSLaunch sbsLaunchFn = (QPSBSLaunch)dlsym(RTLD_DEFAULT, "SBSLaunchApplicationWithIdentifier");
    if (!sbsLaunchFn) {
        void *hSBS = QPPrivateDl("/System/Library/PrivateFrameworks/"
                                 "SpringBoardServices.framework/SpringBoardServices");
        if (hSBS) sbsLaunchFn = (QPSBSLaunch)dlsym(hSBS, "SBSLaunchApplicationWithIdentifier");
    }

    double t0 = CFAbsoluteTimeGetCurrent();
    double waitHome = homed ? 0.45 : 0.0;   // 有 Home 键就等退出动画落定（无动画不停留）

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(waitHome * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        // ── 杀进程 ──
        if (killFn) {
            double k0 = CFAbsoluteTimeGetCurrent();
            killFn((__bridge CFStringRef)bid, 5, 0, (__bridge CFStringRef)@"QuickPanel 重开当前应用");
            QPLog(@"[action] 重开 ② ✅ 已杀 %@（%@；耗时 %.3fs，+%.3fs）", bid,
                  homed ? @"先退后台" : @"前台直杀",
                  CFAbsoluteTimeGetCurrent() - k0, CFAbsoluteTimeGetCurrent() - t0);
        } else {
            QPLog(@"[action] 重开 ② ❌ 取不到 BKSTerminateApplicationForReasonAndReportWithDescription"
                  @"（BKS 未加载？）⇒ 只重开、不杀");
        }

        // ── 再等 0.35s（进程回收干净）→ **后台队列**重开（见函数头 🔴🔴）──
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                double r0 = CFAbsoluteTimeGetCurrent();
                Class cWS = NSClassFromString(@"LSApplicationWorkspace");
                SEL sDef = NSSelectorFromString(@"defaultWorkspace");
                id ws = QPCanClass(cWS, sDef)
                      ? ((id (*)(id, SEL))objc_msgSend)((id)cWS, sDef) : nil;
                SEL sOpen = NSSelectorFromString(@"openApplicationWithBundleID:");
                BOOL ok = QPCan(ws, sOpen)
                        ? ((BOOL (*)(id, SEL, id))objc_msgSend)(ws, sOpen, bid) : NO;
                double rCost = CFAbsoluteTimeGetCurrent() - r0;
                if (ok) {
                    QPLog(@"[action] 重开 ③ ✅ 已重开 %@（后台队列 openApplicationWithBundleID 耗时 %.3fs，总计 %.3fs）",
                          bid, rCost, CFAbsoluteTimeGetCurrent() - t0);
                    return;
                }
                QPLog(@"[action] 重开 ③ openApplicationWithBundleID 返回 NO（耗时 %.3fs，总计 %.3fs）⇒ 退 SBSLaunch",
                      rCost, CFAbsoluteTimeGetCurrent() - t0);
                if (sbsLaunchFn) {
                    double s0 = CFAbsoluteTimeGetCurrent();
                    int rc = sbsLaunchFn((__bridge CFStringRef)bid, false);
                    QPLog(@"[action] 重开 ③ %@ 重开 %@（SBSLaunchApplicationWithIdentifier rc=%d 耗时 %.3fs，总计 %.3fs）",
                          rc == 0 ? @"✅" : @"⚠️", bid, rc,
                          CFAbsoluteTimeGetCurrent() - s0, CFAbsoluteTimeGetCurrent() - t0);
                } else {
                    QPLog(@"[action] 重开 ③ ❌ 两条重开通路都不可用");
                }
            });
        });
    });
    return YES;
}

#pragma mark - 蓝牙开关（v0.1.58；BluetoothManager.sharedInstance，越狱界多来源一致路径）

// 🔴 走 v0.1.53 低电量同款 fail-safe：QPCan（respondsToSelector）做硬闸门，签名只进日志。
//    不拿猜的签名当「调不调」的闸门（0.1.52 就是这么一个消息都没发出去的）。
//    路径来源：iOS 越狱文章多来源一致 —— BluetoothManager.sharedInstance →
//    setEnabled:/setPowered: 写，powered && enabled 读（两个都真才算开）。
//    sst 的 DisconnectWiFiBT 只调 setPowered:NO 那是断连用的，不是我们要的开关。
static id QPBTInstance(void) {
    static id s_bt = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class c = QPPrivateClass("BluetoothManager",
                   "/System/Library/PrivateFrameworks/BluetoothManager.framework/BluetoothManager");
        if (!c) { QPLog(@"[action] 蓝牙 类 BluetoothManager 取不到，不动手"); return; }
        // 档① sharedInstance（主路径）→ 档② sharedManager（老版本）→ 档③ alloc/init 兜底。
        SEL s1 = NSSelectorFromString(@"sharedInstance");
        if (QPCanClass(c, s1)) {
            s_bt = ((id (*)(id, SEL))objc_msgSend)((id)c, s1);
            QPLog(@"[action] 蓝牙 单例档① sharedInstance ⇒ %@", s_bt ? @"有" : @"nil");
            return;
        }
        SEL s2 = NSSelectorFromString(@"sharedManager");
        if (QPCanClass(c, s2)) {
            s_bt = ((id (*)(id, SEL))objc_msgSend)((id)c, s2);
            QPLog(@"[action] 蓝牙 单例档② sharedManager ⇒ %@", s_bt ? @"有" : @"nil");
            return;
        }
        id o = ((id (*)(id, SEL))objc_msgSend)((id)c, NSSelectorFromString(@"alloc"));
        SEL sInit = NSSelectorFromString(@"init");
        if (QPCan(o, sInit)) {
            s_bt = ((id (*)(id, SEL))objc_msgSend)(o, sInit);
            QPLog(@"[action] 蓝牙 单例档③ alloc/init 兜底 ⇒ %@（非真单例，写入可能无效）",
                  s_bt ? @"有" : @"nil");
        }
    });
    return s_bt;
}

// 打一档的真机签名（只记录，不参与判定）。
static void QPBTTierLog(NSString *tier, id obj, SEL sel) {
    char sig[48];
    Method m = obj ? class_getInstanceMethod([obj class], sel) : NULL;
    QPTypeChars(m ? method_getTypeEncoding(m) : NULL, sig, sizeof(sig));
    QPLog(@"[action] 蓝牙 %@ 单例=%d 方法=%d 签名=%s",
          tier, obj != nil ? 1 : 0, (obj && [obj respondsToSelector:sel]) ? 1 : 0,
          sig[0] ? sig : "(nil)");
}

// 1 开 / 0 关 / -1 读不到（三态，别把「读不到」当成关）。真值=powered && enabled。
static int QPBTRead(void) {
    id bt = QPBTInstance();
    SEL sP = NSSelectorFromString(@"powered");
    SEL sE = NSSelectorFromString(@"enabled");
    QPBTTierLog(@"读 powered", bt, sP);
    QPBTTierLog(@"读 enabled", bt, sE);
    if (!QPCan(bt, sP) || !QPCan(bt, sE)) return -1;
    BOOL powered = ((BOOL (*)(id, SEL))objc_msgSend)(bt, sP);
    BOOL enabled = ((BOOL (*)(id, SEL))objc_msgSend)(bt, sE);
    return (powered && enabled) ? 1 : 0;
}

static BOOL QPBTSet(BOOL on) {
    id bt = QPBTInstance();
    SEL sE = NSSelectorFromString(@"setEnabled:");
    SEL sP = NSSelectorFromString(@"setPowered:");
    QPBTTierLog(@"写 setEnabled:", bt, sE);
    QPBTTierLog(@"写 setPowered:", bt, sP);
    if (!QPCan(bt, sE) && !QPCan(bt, sP)) {
        QPLog(@"[action] 蓝牙 写不进去（setEnabled:/setPowered: 都不响应；见上面两档三态）");
        return NO;
    }
    // 两个都写：越狱文章明确 setEnabled: + setPowered: 才是真正开关（控制中心那种断连不算关）。
    if (QPCan(bt, sE)) ((void (*)(id, SEL, BOOL))objc_msgSend)(bt, sE, on);
    if (QPCan(bt, sP)) ((void (*)(id, SEL, BOOL))objc_msgSend)(bt, sP, on);
    QPLog(@"[action] 蓝牙 ⇒ 写%@（setEnabled:%d + setPowered:%d）",
          on ? @"开" : @"关", QPCan(bt, sE) ? 1 : 0, QPCan(bt, sP) ? 1 : 0);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        int real = QPBTRead();
        QPLog(@"[action] 蓝牙 0.6s 回读 ⇒ %@（想写 %@）",
              real < 0 ? @"读不到" : (real ? @"开" : @"关"), on ? @"开" : @"关");
    });
    return YES;
}

#pragma mark - 失败反馈

// 用户明确要求「不要加探针日志」，所以「动作没成功」这件事要让他**直接感觉到**，
// 而不是去翻 qp.log：失败震一下（error 那种两短一长）。
static void QPFailFeedback(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UINotificationFeedbackGenerator *fb = [[UINotificationFeedbackGenerator alloc] init];
        [fb notificationOccurred:UINotificationFeedbackTypeError];
    });
}

#pragma mark - VPN 开关（v0.1.38；路径来自用户自己的 vcamx/ovc 真机验证）

// 🔴 只认 ovc 723/725/726 真机验证过的那一条：
//    NEVPNManager +loadAllFromPreferencesWithCompletionHandler: → 每条配置一个 manager
//    → manager 上 setEnabled:/saveToPreferencesWithCompletionHandler:
//    → connection 上 startVPNTunnelAndReturnError:/stopVPNTunnel。
//    **NEConfigurationManager 写路径已被 ovc 724 真机证伪，绝不捡回。**
// 🔴 start/stop  belong to NEVPNConnection，setEnabled/save belong to NEVPNManager。
//    签名检查必须按各自的归属类做，挂错类就会「方法明明存在却永远不匹配」。
static NSString *const kQPVPNMemory = @"/var/mobile/Library/Preferences/com.yxh41.quickpanel.vpn.plist";

/// 把「上次观测到的连接真值」写进记忆文件的 on 字段，供格子描边读（v0.1.41）。
/// 🔴 只由 0.6s 后读到的 connection.status 决定；读不到（-1）就不动，不假装知道。
///    name/provider 原样保留 —— 那是「选哪条配置」的记忆，跟「连没连上」是两件事。
static void QPVPNWriteOn(NSInteger status) {
    if (status < 0) {
        QPLog(@"[action] VPN 描边状态未改：0.6s 回读仍读不到 status");
        return;
    }
    NSMutableDictionary *d = [[NSDictionary dictionaryWithContentsOfFile:kQPVPNMemory] mutableCopy];
    if (!d) d = [NSMutableDictionary dictionary];
    BOOL on = (status == 3 || status == 4);   // Connected / Reasserting
    d[@"on"] = @(on);
    BOOL wrote = [d writeToFile:kQPVPNMemory atomically:YES];
    QPLog(@"[action] VPN 描边状态⇒%@（0.6s 回读 status=%ld，写盘=%@）",
          on ? @"开" : @"关", (long)status, wrote ? @"成功" : @"失败");
}

/// 描边真值出口：没有记录就按关（不假装知道）。
static BOOL QPVPNReadOn(void) {
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:kQPVPNMemory];
    return [[d objectForKey:@"on"] boolValue];
}

// 把 encoding 里的偏移量数字剥掉，只留类型字符（B@: / v@:B / v@:^@ …）。
static void QPTypeChars(const char *enc, char *out, size_t cap) {
    size_t j = 0;
    if (!enc || cap == 0) return;
    for (const char *p = enc; *p && j + 1 < cap; p++) {
        if (*p >= '0' && *p <= '9') continue;
        out[j++] = *p;
    }
    out[j] = '\0';
}

/// 实例方法签名压成类型字符后比对；wantB 是兼容备选（NULL=只有一个）。
static BOOL QPVPMethodSigIs(Class c, SEL sel, const char *wantA, const char *wantB) {
    if (!c || !sel) return NO;
    Method m = class_getInstanceMethod(c, sel);
    if (!m) return NO;
    char got[48];
    QPTypeChars(method_getTypeEncoding(m), got, sizeof(got));
    return QPStreq(got, wantA) || (wantB && QPStreq(got, wantB));
}

static BOOL QPVPNToggle(void) {
    Class cVM = QPPrivateClass("NEVPNManager",
                "/System/Library/Frameworks/NetworkExtension.framework/NetworkExtension");
    Class cConn = QPPrivateClass("NEVPNConnection",
                "/System/Library/Frameworks/NetworkExtension.framework/NetworkExtension");
    SEL sLoad = NSSelectorFromString(@"loadAllFromPreferencesWithCompletionHandler:");
    SEL sSetEn = NSSelectorFromString(@"setEnabled:");
    SEL sSave  = NSSelectorFromString(@"saveToPreferencesWithCompletionHandler:");
    SEL sStart = NSSelectorFromString(@"startVPNTunnelAndReturnError:");
    SEL sStop  = NSSelectorFromString(@"stopVPNTunnel");

    // 🔴 签名不对一个私有消息都不发。BOOL 在 arm64 是 B，老 SDK 也可能是 c；
    //    block 参数可能是 @ 或 @?；NSError** 是 ^@。四个形状都按真机来源写死。
    if (!QPCanClass(cVM, sLoad) ||
        !QPVPMethodSigIs(cVM,   sSetEn, "v@:B",   "v@:c") ||
        !QPVPMethodSigIs(cVM,   sSave,  "v@:@",   "v@:@?") ||
        !QPVPMethodSigIs(cConn, sStart, "B@:^@",  "c@:^@") ||
        !QPVPMethodSigIs(cConn, sStop,  "v@:",    NULL)) {
        QPLog(@"[action] VPN 失败：入口或写路径签名不匹配，一个私有消息都没发");
        QPFailFeedback();
        return NO;
    }

    SEL sProto   = NSSelectorFromString(@"protocolConfiguration");
    SEL sLocDesc = NSSelectorFromString(@"localizedDescription");
    SEL sProvBid = NSSelectorFromString(@"providerBundleIdentifier");
    SEL sConn    = NSSelectorFromString(@"connection");
    SEL sStatus  = NSSelectorFromString(@"status");
    SEL sEnabled = NSSelectorFromString(@"isEnabled");

    // 记忆只存「名字 + provider」，不存 manager 指针（跨次启动无效）。
    NSDictionary *mem = [NSDictionary dictionaryWithContentsOfFile:kQPVPNMemory];
    NSString *memName = [mem objectForKey:@"name"];
    NSString *memProv = [mem objectForKey:@"provider"];
    if (![memName isKindOfClass:[NSString class]]) memName = nil;
    if (![memProv isKindOfClass:[NSString class]]) memProv = nil;

    // 返回 YES = 已受理；真结果在异步回调里，UI 不在这里等。
    ((void (*)(id, SEL, id))objc_msgSend)((id)cVM, sLoad, ^(NSArray *list, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (error) {
                QPLog(@"[action] VPN 失败：loadAll 报错 %@", error);
                QPFailFeedback();
                return;
            }
            // 🔴 候选放进 NSMutableArray，不让 block 捕获 C 数组（156 行 vcamx 踩过）。
            NSMutableArray *cands = [NSMutableArray arrayWithCapacity:8];
            NSUInteger seen = 0;
            for (id mgr in (list ?: @[])) {
                if (seen++ >= 12) { QPLog(@"[action] VPN 管理器超过 12 个，多余忽略"); break; }
                id proto = QPCan(mgr, sProto) ? ((id (*)(id, SEL))objc_msgSend)(mgr, sProto) : nil;
                if (!proto) continue;   // ovc 真机证：proto=nil 时 start 必报 Missing protocol
                NSString *name = QPCan(mgr, sLocDesc) ? ((id (*)(id, SEL))objc_msgSend)(mgr, sLocDesc) : nil;
                NSString *prov = QPCan(proto, sProvBid) ? ((id (*)(id, SEL))objc_msgSend)(proto, sProvBid) : nil;
                id conn = QPCan(mgr, sConn) ? ((id (*)(id, SEL))objc_msgSend)(mgr, sConn) : nil;
                NSInteger st = (conn && QPCan(conn, sStatus))
                             ? ((NSInteger (*)(id, SEL))objc_msgSend)(conn, sStatus) : -1;
                BOOL en = QPCan(mgr, sEnabled) ? ((BOOL (*)(id, SEL))objc_msgSend)(mgr, sEnabled) : NO;
                [cands addObject:@{ @"mgr": mgr,
                                    @"name": name ?: @"",
                                    @"provider": prov ?: @"",
                                    @"enabled": @(en),
                                    @"status": @(st),
                                    @"conn": conn ?: [NSNull null] }];
                QPLog(@"[action] VPN 候选 %lu：%@ provider=%@ enabled=%d status=%ld",
                      (unsigned long)cands.count, name ?: @"(nil)", prov ?: @"(nil)",
                      (int)en, (long)st);
            }
            if (!cands.count) {
                QPLog(@"[action] VPN 失败：没有带 protocolConfiguration 的配置（一台都没动）");
                QPFailFeedback();
                return;
            }

            // 选择规则照 ovc 726：① enabled=1 → ②记忆 name → ③记忆 provider
            // → ④唯一连着的 → ⑤第一条兜底（兜底不写记忆，免得把「第一条」固化成用户的那条）。
            NSInteger pick = -1;
            NSString *rule = nil;
            NSInteger onCount = 0, onIdx = -1;
            for (NSUInteger i = 0; i < cands.count; i++) {
                if ([cands[i][@"enabled"] boolValue]) { onCount++; onIdx = (NSInteger)i; }
            }
            if (onCount == 1) { pick = onIdx; rule = @"① 系统已启用"; }
            if (pick < 0 && memName.length) {
                for (NSUInteger i = 0; i < cands.count; i++) {
                    if ([cands[i][@"name"] isEqualToString:memName]) {
                        pick = (NSInteger)i; rule = @"② 记忆 name"; break;
                    }
                }
            }
            if (pick < 0 && memProv.length) {
                for (NSUInteger i = 0; i < cands.count; i++) {
                    if ([cands[i][@"provider"] isEqualToString:memProv]) {
                        pick = (NSInteger)i; rule = @"③ 记忆 provider"; break;
                    }
                }
            }
            if (pick < 0) {
                NSInteger live = 0, liveIdx = -1;
                for (NSUInteger i = 0; i < cands.count; i++) {
                    NSInteger st = [cands[i][@"status"] integerValue];
                    if (st == 3 || st == 4) { live++; liveIdx = (NSInteger)i; }
                }
                if (live == 1) { pick = liveIdx; rule = @"④ 唯一连着的那条"; }
            }
            BOOL fallback = NO;
            if (pick < 0) { pick = 0; rule = @"⑤ 第一条（兜底）"; fallback = YES; }

            NSDictionary *tgt = cands[(NSUInteger)pick];
            id mgr = tgt[@"mgr"];
            NSInteger st = [tgt[@"status"] integerValue];
            id conn = [tgt[@"conn"] isKindOfClass:[NSNull class]] ? nil : tgt[@"conn"];
            QPLog(@"[action] VPN 选中 %@：%@（共 %lu 条）status=%ld",
                  rule, tgt[@"name"], (unsigned long)cands.count, (long)st);

            // 只有「操作成功 + 不是兜底」才写记忆；否则第一次的兜底会永久固化。
            BOOL (^remember)(void) = ^{
                if (fallback) return NO;
                NSMutableDictionary *d = [NSMutableDictionary dictionary];
                if ([tgt[@"name"] length])     d[@"name"] = tgt[@"name"];
                if ([tgt[@"provider"] length]) d[@"provider"] = tgt[@"provider"];
                BOOL wrote = d.count > 0 && [d writeToFile:kQPVPNMemory atomically:YES];
                QPLog(@"[action] VPN 记忆%@：%@", wrote ? @"已写" : @"未写", d);
                return wrote;
            };

            if ((st == 3 || st == 4) && conn && QPCan(conn, sStop)) {
                ((void (*)(id, SEL))objc_msgSend)(conn, sStop);
                QPLog(@"[action] VPN 已调用 stopVPNTunnel（断开）");
                remember();
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    NSInteger after = QPCan(conn, sStatus)
                        ? ((NSInteger (*)(id, SEL))objc_msgSend)(conn, sStatus) : -1;
                    QPLog(@"[action] VPN 0.6s 回读 ⇒ status=%ld（想断开）", (long)after);
                    QPVPNWriteOn(after);
                });
                return;
            }

            if (!QPCan(mgr, sSetEn) || !QPCan(mgr, sSave) || !conn || !QPCan(conn, sStart)) {
                QPLog(@"[action] VPN 失败：选中配置的实例缺写方法");
                QPFailFeedback();
                return;
            }
            ((void (*)(id, SEL, BOOL))objc_msgSend)(mgr, sSetEn, YES);
            ((void (*)(id, SEL, id))objc_msgSend)(mgr, sSave, ^(NSError *saveError) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (saveError) {
                        QPLog(@"[action] VPN 失败：保存配置报错 %@", saveError);
                        QPFailFeedback();
                        return;
                    }
                    NSError *__autoreleasing err = nil;
                    BOOL ok = ((BOOL (*)(id, SEL, NSError *__autoreleasing *))objc_msgSend)(conn, sStart, &err);
                    QPLog(@"[action] VPN startVPNTunnelAndReturnError: %@ err=%@",
                          ok ? @"已受理" : @"失败", err ?: @"(nil)");
                    if (!ok) { QPFailFeedback(); return; }
                    remember();
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                                   dispatch_get_main_queue(), ^{
                        NSInteger after = QPCan(conn, sStatus)
                            ? ((NSInteger (*)(id, SEL))objc_msgSend)(conn, sStatus) : -1;
                        QPLog(@"[action] VPN 0.6s 回读 ⇒ status=%ld（想连上）", (long)after);
                        QPVPNWriteOn(after);
                    });
                });
            });
        });
    });
    return YES;   // 语义 = 「已受理」，真结果在回调里
}

/// v0.1.42：面板展开时读**系统全部** VPN 配置，任意一条连着就写 on=YES。
/// 🔴 0.1.41 的 on 只来自「上次点按钮那条」的 0.6s 回读 ⇒ 用户在设置页切到别的配置时
///    描边会消失（真值源选错，不是描边画错）。这里不碰任何写方法，只 loadAll + 读 status；
///    一条都读不到时保留旧值，不假装知道。
void QPVPNRefreshState(void (^completion)(BOOL on)) {
    Class cVM = QPPrivateClass("NEVPNManager",
                "/System/Library/Frameworks/NetworkExtension.framework/NetworkExtension");
    SEL sLoad = NSSelectorFromString(@"loadAllFromPreferencesWithCompletionHandler:");
    if (!QPCanClass(cVM, sLoad)) {
        QPLog(@"[action] VPN 描边刷新 ⇒ 没有 loadAll 入口，保留上次值");
        if (completion) completion(QPVPNReadOn());
        return;
    }
    SEL sProto  = NSSelectorFromString(@"protocolConfiguration");
    SEL sConn   = NSSelectorFromString(@"connection");
    SEL sStatus = NSSelectorFromString(@"status");
    ((void (*)(id, SEL, id))objc_msgSend)((id)cVM, sLoad, ^(NSArray *list, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (error) {
                QPLog(@"[action] VPN 描边刷新 ⇒ loadAll 报错 %@，保留上次值", error);
                if (completion) completion(QPVPNReadOn());
                return;
            }
            BOOL any = NO;
            NSUInteger readable = 0;
            for (id mgr in (list ?: @[])) {
                id proto = QPCan(mgr, sProto) ? ((id (*)(id, SEL))objc_msgSend)(mgr, sProto) : nil;
                if (!proto) continue;   // 跟动作同一条规则：proto=nil 的配置不算候选
                id conn = QPCan(mgr, sConn) ? ((id (*)(id, SEL))objc_msgSend)(mgr, sConn) : nil;
                if (!conn || !QPCan(conn, sStatus)) continue;
                NSInteger st = ((NSInteger (*)(id, SEL))objc_msgSend)(conn, sStatus);
                readable++;
                if (st == 3 || st == 4) { any = YES; break; }   // Connected / Reasserting
            }
            if (!readable) {
                QPLog(@"[action] VPN 描边刷新 ⇒ 一条状态都读不到，保留上次值");
                if (completion) completion(QPVPNReadOn());
                return;
            }
            NSMutableDictionary *d = [[NSDictionary dictionaryWithContentsOfFile:kQPVPNMemory] mutableCopy];
            if (!d) d = [NSMutableDictionary dictionary];
            d[@"on"] = @(any);
            BOOL wrote = [d writeToFile:kQPVPNMemory atomically:YES];
            QPLog(@"[action] VPN 描边刷新 ⇒ 系统当前%@（%lu 条可读，写盘=%@）",
                  any ? @"有连接" : @"无连接", (unsigned long)readable, wrote ? @"成功" : @"失败");
            if (completion) completion(any);
        });
    });
}

#pragma mark - 深浅模式（v0.1.39；只走 ovc 718 真机验证的 arbiter.toggleCurrentStyle）

// 🔴 只认 ovc 718 之后真机验证过的这一条：UIUserInterfaceStyleArbiter.sharedInstance
//    → toggleCurrentStyle。
//    · 不调用 toggleCurrentStyleWithOverrideTiming: —— 参数类型未知，盲调 = 安全模式；
//    · 不照搬 717 的 responders 白名单兜底 —— 那次数组越界把 SpringBoard 打进安全模式，
//      而且真机 dump 证明 arbiter 上根本没有 setUserInterfaceStyle: / setMode:。
// 状态用 [UIScreen mainScreen].traitCollection.userInterfaceStyle 同步读，可以显示格子角标。
static BOOL QPDarkToggle(void) {
    Class cUA = QPPrivateClass("UIUserInterfaceStyleArbiter",
                "/System/Library/PrivateFrameworks/UIKitServices.framework/UIKitServices");
    id arb = QPSharedInstance(cUA);
    SEL sToggle = NSSelectorFromString(@"toggleCurrentStyle");
    SEL sTiming = NSSelectorFromString(@"toggleCurrentStyleWithOverrideTiming:");
    SEL sCurrent = NSSelectorFromString(@"currentStyle");
    if (!QPCan(arb, sToggle)) {
        QPLog(@"[action] 深浅失败：arbiter 没有 toggleCurrentStyle（一个消息都没发）");
        QPFailFeedback();
        return NO;
    }
    // 签名按真机形状比对：无参数 void。不是这个形状就不发。
    Method m = class_getInstanceMethod([arb class], sToggle);
    char sig[48];
    QPTypeChars(m ? method_getTypeEncoding(m) : NULL, sig, sizeof(sig));
    if (!QPStreq(sig, "v@:")) {
        QPLog(@"[action] 深浅失败：toggleCurrentStyle 签名是 %s（期望 v@:），不发", sig);
        QPFailFeedback();
        return NO;
    }
    UIUserInterfaceStyle before = [UIScreen mainScreen].traitCollection.userInterfaceStyle;
    NSInteger cur = QPCan(arb, sCurrent)
                  ? ((NSInteger (*)(id, SEL))objc_msgSend)(arb, sCurrent) : -1;
    QPLog(@"[action] 深浅 前：trait=%ld currentStyle=%ld 带时机的入口=%d（只记录不调用）",
          (long)before, (long)cur, (int)QPCan(arb, sTiming));
    ((void (*)(id, SEL))objc_msgSend)(arb, sToggle);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        UIUserInterfaceStyle after = [UIScreen mainScreen].traitCollection.userInterfaceStyle;
        QPLog(@"[action] 深浅 0.6s 后验 trait=%ld %@（点前 %ld）",
              (long)after, after == UIUserInterfaceStyleDark ? @"(Dark)" : @"(Light)",
              (long)before);
    });
    return YES;
}

/// 格子角标真值：读不到时按浅处理（fail-safe，不假装知道）。
static BOOL QPDarkIsOn(void) {
    return [UIScreen mainScreen].traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark;
}

#pragma mark - 锁屏（唯一出口）

BOOL QPLockScreen(void) {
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
        QPLog(@"[action] 锁屏失败：电源键与 SBLockScreenManager 两条路都没发出去");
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
            QPLog(@"[action] 锁屏调用发出去了，但 0.6s 后 isUILocked 仍为 NO");
            QPFailFeedback();
        }
    });
    return YES;
}

/// 现在是不是**已经锁着**（读系统自己的状态位，不自己记）。
///
/// 🔴 「定时锁屏」到点前必须问这一句：自动锁定可能比定时器早得多，那时屏已经黑了，
///    再模拟一次电源键的结果只会是**把屏幕点亮**（电源键是切换，不是单向锁屏）。
///    问不出来就按 NO 处理 —— 宁可多按一次，也不能漏锁。
BOOL QPScreenIsLocked(void) {
    Class cls = NSClassFromString(@"SBLockScreenManager");
    if (![cls respondsToSelector:NSSelectorFromString(@"sharedInstance")]) return NO;
    id mgr = [(id)cls sharedInstance];
    if (!mgr || ![mgr respondsToSelector:NSSelectorFromString(@"isUILocked")]) return NO;
    return ((QPSBLockScreenManager *)mgr).isUILocked;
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

/// Faircopy 侧只留两样东西（探针已在 v0.0.80 全拆）：
///   ① `faircopy_debug` 标记 —— 决定 Faircopy **自己**写不写决策 trace，本进程零开销；
///      trace 文件可以在设备上直接看，不需要我们再读一遍（读它才是真开销）。
///   ② 「卡到屏幕」Darwin 广播 `wiki.qaq.faircopy.presented` —— 闸门①的唯一信号源。
static NSString *const kQPFCDir     = @"/var/mobile/Library/Preferences/wiki.qaq.ai.gate";
static NSString *const kQPFCMarker  = @"/var/mobile/Library/Preferences/wiki.qaq.ai.gate/faircopy_debug";

static CFAbsoluteTime gQPTryT0 = 0;          // 本次尝试起点（算耗时用）
static double gQPTryUnix = 0;                // 本次尝试起点（Unix 秒，用来筛 trace 行）
static int gQPTrySeq = 0;                     // 第几次尝试

/// 🔴 v0.0.64：按「第几次尝试」记账，槽里存的是 **seq 本身**（不是 0/1）。
///
/// 为什么必须多这一层：广播是**异步**的，晚到的广播可能落在下一次点击之后。
/// 0.0.64 实测过这个串台：旧回调拿别人的卡当自己的卡 ⇒ 闸门①误判 ⇒ 补出第二张卡。
/// 「第几次」这个量一旦只存在一个全局计数器里就会串台，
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
/// ⛔ 超窗时**不记账**（不写 `gQPPresentedSeqOf`）：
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
        QPLog(@"[fc] 广播 迟到/外来：距上次尝试 %.0fs（>%.0fs 窗口）⇒ **不算**到第 %d 次头上"
               "（这条不是我们的卡，别把它读成「两张卡」）",
              elapsed, kQPBroadcastWindow, gQPTrySeq);
        return;
    }
    gQPPresentedSeqOf[gQPTrySeq & (QP_SEQ_SLOTS - 1)] = gQPTrySeq;
    QPLog(@"[fc] 卡到屏幕 第 %d 次 +%.0fms", gQPTrySeq, elapsed * 1000.0);
}

static void QPInstallFCPresentedObserver(void) {
    static BOOL done = NO;
    if (done) { return; }
    done = YES;
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                   NULL, QPFCPresentedCallback,
                                   CFSTR("wiki.qaq.faircopy.presented"),
                                   NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
}

/// 标记文件缺失时补一个（幂等；构造函数里也会调一次，见 QPEnsureFCTraceMarker）。
static void QPFCTouchMarker(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:kQPFCDir]) { return; }      // Faircopy 没装，什么都不动
    if ([fm fileExistsAtPath:kQPFCMarker]) { return; }
    if ([fm createFileAtPath:kQPFCMarker contents:[NSData data] attributes:nil]) {
        QPLog(@"[fc] marker 已补建 faircopy_debug（本进程的 trace 若已关，下一次 respring 才生效）");
    }
}

/// 保证 Faircopy 的 `faircopy_debug` 标记在位（幂等）。
///
/// 🔴 留着它的理由：marker 只决定**别人写不写 trace 文件**，本进程零运行时开销，
///    而它仍是以后查 Faircopy 的唯一入口（trace 文件在设备上直接看即可）。
/// ⛔ 构造函数那一枪必须留：Faircopy 每个进程只在启动时读一次 marker，晚放要等下一次
///    respring。`QPFCTouchMarker` 每次点击也跑一遍（幂等）—— 万一别的进程把 marker
///    删了，它得补回来。
void QPEnsureFCTraceMarker(void) {
    QPFCTouchMarker();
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
    // 🔴🔴🔴 v0.0.60 加的总闸门：**只有 faircopy:// 才装梯子/发弹卡广播**。
    //    0.0.59 的日志暴露了漏子：点一个 `weixin://…` / `App-Prefs:root` 动作，
    //    照样跑 `[diag] decline r0`、照样 `[重试] 第 1 档 要一次卡 ⇒ 已投递`
    //    —— 也就是**给一个跟 Faircopy 无关的 URL 打了 Faircopy 的弹卡广播**。
    //    那是别人的 UI，凭什么替他弹。三条都发生在同一段代码里，一起闸住。
    BOOL faircopy = [[u scheme] isEqualToString:@"faircopy"];
    if (!faircopy) {
        // 留痕：这一行出现＝这次的 URL 跟 Faircopy 无关，梯子和弹卡广播都不装。
        QPLog(@"[action] 非 faircopy ⇒ 不发弹卡广播");
    }
    if (faircopy) {
        // 探针起算要在**发之前**：广播可能在 completion 之前就到（in-place 拦截是先弹面板、
        // 再把 completion 丢到主队列），起算晚了会把这一枪自己的广播漏掉。
        gQPTryT0 = t0;
        gQPTryUnix = [[NSDate date] timeIntervalSince1970];
        gQPTrySeq++;
        QPInstallFCPresentedObserver();
        QPEnsureFCTraceMarker();
        // 本版唯一的行为改动：把「记着我们那个已 hidden 窗口」的陈旧 responder 清掉。
        QPFCResetStaleEditingResponder(@"发 URL 前");
    }
    [[UIApplication sharedApplication] openURL:u options:@{} completionHandler:^(BOOL success) {
        QPLog(@"[action] url %@ ⇒ %@ +%.0fms", value,
              success ? @"已打开" : @"失败",
              (CFAbsoluteTimeGetCurrent() - t0) * 1000.0);
        if (!success) QPPreheatThenRetry(u, value, t0);
    }];
    // 重试梯**只对 faircopy** 跑（见上面那段闸门的理由）。
    if (faircopy) {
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

#pragma mark - 状态型开关（0.1.31：手电筒 / 定位）

// 🔴 手电筒的开关归属：SpringBoard 的 SBUIFlashlightController，不是 AVCaptureDevice。
//    AVCaptureDevice.torchActive 在 SpringBoard 里恒读 0（ReachDeck 0.6.0 现场），
//    用它当读回源就是「永远显示关、再点一下反而关掉真开着的灯」。
//    主路读 `level`（0=关），写走 turnFlashlightOnForReason:/OffForReason:；
//    这两个选择器只在控制器上问，不扫全类、不猜签名。
static id QPFlashlightController(void) {
    Class c = objc_getClass("SBUIFlashlightController");
    if (!c) c = QPPrivateClass("SBUIFlashlightController",
                               "/System/Library/PrivateFrameworks/SpringBoardUI.framework/SpringBoardUI");
    return QPSharedInstance(c);
}

static BOOL QPFlashlightRead(void) {
    id ctl = QPFlashlightController();
    SEL sLevel = NSSelectorFromString(@"level");
    if (QPCan(ctl, sLevel)) {
        // level 是 unsigned long long（用 Q 读，别用 BOOL/i，读数会错位)
        unsigned long long lv = ((unsigned long long (*)(id, SEL))objc_msgSend)(ctl, sLevel);
        return lv != 0;
    }
    // 最后兜底：公开 AVCaptureDevice 在 SpringBoard 里读回不可靠，但总比不读强。
    Class c = QPPrivateClass("AVCaptureDevice",
                             "/System/Library/Frameworks/AVFoundation.framework/AVFoundation");
    SEL sDev = NSSelectorFromString(@"defaultDeviceWithMediaType:");
    if (!QPCanClass(c, sDev)) return NO;
    QPAVCaptureDevice *dev = ((id (*)(id, SEL, NSString *))objc_msgSend)((id)c, sDev, @"vide");
    SEL sActive = NSSelectorFromString(@"torchActive");
    if (!QPCan(dev, sActive)) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(dev, sActive);
}

static BOOL QPFlashlightSet(BOOL on) {
    id ctl = QPFlashlightController();
    SEL sOn  = NSSelectorFromString(@"turnFlashlightOnForReason:");
    SEL sOff = NSSelectorFromString(@"turnFlashlightOffForReason:");
    if (QPCan(ctl, sOn) && QPCan(ctl, sOff)) {
        SEL sAvail = NSSelectorFromString(@"isAvailable");
        if (QPCan(ctl, sAvail) &&
            !((BOOL (*)(id, SEL))objc_msgSend)(ctl, sAvail)) {
            QPLog(@"[action] 手电筒 ⇒ 控制器报 isAvailable=NO");
            return NO;
        }
        if (on) {
            // 跟系统行为一致：先把 level 落到上次用的档位（0 就用 4），再按 reason 开。
            SEL sLoad = NSSelectorFromString(@"_loadFlashlightLevel");
            SEL sSet  = NSSelectorFromString(@"setLevel:");
            unsigned long long lv = 4;
            if (QPCan(ctl, sLoad)) lv = ((unsigned long long (*)(id, SEL))objc_msgSend)(ctl, sLoad);
            if (lv == 0) lv = 4;
            if (QPCan(ctl, sSet)) {
                ((void (*)(id, SEL, unsigned long long))objc_msgSend)(ctl, sSet, lv);
            }
            ((void (*)(id, SEL, id))objc_msgSend)(ctl, sOn, @"QuickPanel");
        } else {
            ((void (*)(id, SEL, id))objc_msgSend)(ctl, sOff, @"QuickPanel");
        }
        QPLog(@"[action] 手电筒 ⇒ 写%@（SBUIFlashlightController）", on ? @"开" : @"关");
        return YES;
    }
    // 控制器不在：退回公开 AVCaptureDevice 路径（写得动，但读回不保证）。
    Class c = QPPrivateClass("AVCaptureDevice",
                             "/System/Library/Frameworks/AVFoundation.framework/AVFoundation");
    SEL sDev = NSSelectorFromString(@"defaultDeviceWithMediaType:");
    if (!QPCanClass(c, sDev)) return NO;
    QPAVCaptureDevice *dev = ((id (*)(id, SEL, NSString *))objc_msgSend)((id)c, sDev, @"vide");
    if (!dev) return NO;
    NSError *err = nil;
    SEL sLock = NSSelectorFromString(@"lockForConfiguration:");
    if (!QPCan(dev, sLock) ||
        !((BOOL (*)(id, SEL, id *))objc_msgSend)(dev, sLock, &err)) return NO;
    SEL sMode = NSSelectorFromString(@"setTorchMode:");
    if (QPCan(dev, sMode)) {
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(dev, sMode, on ? QPTorchModeOn : QPTorchModeOff);
    }
    [dev unlockForConfiguration];
    QPLog(@"[action] 手电筒 ⇒ 写%@（AVCaptureDevice 回落，读回可能不准）", on ? @"开" : @"关");
    return YES;
}

// 🔴 定位：从你 ReachDeck 源码里那条 `vcamx sys:location 720` 原样搬过来。
//    类方法优先、实例方法兜底；在不少 iOS 16 版本上**写可能是空操作**，
//    所以写完 0.6s 后必须回读一次留痕 —— 格子显示的就是回读的真值，不是「我以为写进去了」。
static Class QPLocationClass(void) {
    return QPPrivateClass("CLLocationManager",
                          "/System/Library/Frameworks/CoreLocation.framework/CoreLocation");
}

static BOOL QPLocationRead(void) {
    Class c = QPLocationClass();
    SEL sGet = NSSelectorFromString(@"locationServicesEnabled");
    if (QPCanClass(c, sGet)) {
        return ((BOOL (*)(id, SEL))objc_msgSend)((id)c, sGet);
    }
    return NO;
}

static BOOL QPLocationSet(BOOL on) {
    Class c = QPLocationClass();
    SEL sSet = NSSelectorFromString(@"setLocationServicesEnabled:");
    BOOL sent = NO;
    if (QPCanClass(c, sSet)) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)((id)c, sSet, on);
        sent = YES;
    } else {
        id inst = c ? [[c alloc] init] : nil;
        if (QPCan(inst, sSet)) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(inst, sSet, on);
            sent = YES;
        }
    }
    QPLog(@"[action] 定位 ⇒ 写%@（%@）", on ? @"开" : @"关", sent ? @"已发出" : @"没有可用 setter");
    // 0.6s 回读：写可能没生效，这才是判据。只打这一行，不刷屏。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        QPLog(@"[action] 定位 0.6s 回读 ⇒ %@（想写 %@）",
              QPLocationRead() ? @"开" : @"关", on ? @"开" : @"关");
    });
    return sent;
}

#pragma mark - Wi-Fi 开关（v0.1.40；从 stash 恢复）

// 形状来自社区真机验证过的 WiCellSwitcher：SBWiFiManager.sharedInstance
// 的 isPowered 读、setWiFiEnabled: 写。🔴 私有 API 先比 encoding 再发消息：
// 读必须 B@:/c@:，写必须 v@:B/v@:c，签名不对一个字节都不发（猜参 = SIGSEGV）。
// 复用 0.1.38 引入的 QPTypeChars，不重复定义。
static BOOL QPMethodSigIs(id obj, SEL sel, const char *wantA, const char *wantB) {
    return QPVPMethodSigIs(obj ? [obj class] : nil, sel, wantA, wantB);
}

static id QPWifiManager(void) {
    Class c = QPPrivateClass("SBWiFiManager",
                             "/System/Library/PrivateFrameworks/SpringBoard.framework/SpringBoard");
    return QPSharedInstance(c);
}

/// 1 开 / 0 关 / -1 读不到（三态，别把「读不到」当成关来显示）。
static int QPWifiRead(void) {
    id mgr = QPWifiManager();
    SEL s1 = NSSelectorFromString(@"isPowered");
    if (QPMethodSigIs(mgr, s1, "B@:", "c@:"))
        return ((BOOL (*)(id, SEL))objc_msgSend)(mgr, s1) ? 1 : 0;
    SEL s2 = NSSelectorFromString(@"isWiFiEnabled");
    if (QPMethodSigIs(mgr, s2, "B@:", "c@:"))
        return ((BOOL (*)(id, SEL))objc_msgSend)(mgr, s2) ? 1 : 0;
    return -1;
}

static BOOL QPWifiSet(BOOL on) {
    id mgr = QPWifiManager();
    SEL s = NSSelectorFromString(@"setWiFiEnabled:");
    if (!QPMethodSigIs(mgr, s, "v@:B", "v@:c")) {
        QPLog(@"[action] WiFi ⇒ 没有签名匹配的 setWiFiEnabled:，什么都没发");
        return NO;
    }
    ((void (*)(id, SEL, BOOL))objc_msgSend)(mgr, s, on);
    QPLog(@"[action] WiFi ⇒ 写%@（SBWiFiManager setWiFiEnabled:）", on ? @"开" : @"关");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        int real = QPWifiRead();
        QPLog(@"[action] WiFi 0.6s 回读 ⇒ %@（想写 %@）",
              real < 0 ? @"读不到" : (real ? @"开" : @"关"), on ? @"开" : @"关");
    });
    return YES;
}

BOOL QPActionHasState(NSString *action) {
    if (!action) return NO;
    return [action isEqualToString:@"flashlight"] || [action isEqualToString:@"location"]
        || [action isEqualToString:@"dark"] || [action isEqualToString:@"wifi"]
        || [action isEqualToString:@"vpn"] || [action isEqualToString:@"nowake"]
        || [action isEqualToString:@"locksound"] || [action isEqualToString:@"zerowake"]
        || [action isEqualToString:@"orientlock"] || [action isEqualToString:@"lowpower"]
        || [action isEqualToString:@"record"] || [action isEqualToString:@"recordmic"]
        || [action isEqualToString:@"bluetooth"];
}

BOOL QPActionStateOn(NSString *action) {
    if (!action) return NO;
    if ([action isEqualToString:@"flashlight"]) return QPFlashlightRead();
    if ([action isEqualToString:@"location"])   return QPLocationRead();
    if ([action isEqualToString:@"dark"])       return QPDarkIsOn();
    if ([action isEqualToString:@"wifi"])       return QPWifiRead() > 0;
    if ([action isEqualToString:@"vpn"]) {
        // v0.1.42：读的是「面板展开时全量刷新的系统真值」，不是「上次点按钮那条」。
        // 没有记录就按关（不假装知道）。
        return QPVPNReadOn();
    }
    if ([action isEqualToString:@"nowake"]) return QPToggleIsOn(@"nowake");
    if ([action isEqualToString:@"locksound"]) return QPLockSoundEnabled();
    if ([action isEqualToString:@"zerowake"]) return QPToggleIsOn(@"zerowake");
    if ([action isEqualToString:@"orientlock"]) return QPOrientRead();
    if ([action isEqualToString:@"lowpower"])   return QPLowPowerRead();
    // 录屏两格共享同一个系统真值：只要系统在录，两格都亮。
    if ([action isEqualToString:@"record"] || [action isEqualToString:@"recordmic"]) return QPRecordRead();
    if ([action isEqualToString:@"bluetooth"]) return QPBTRead() > 0;
    return NO;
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
    // 0.1.36：通知名必填 —— 空名字 `notify_post("")` 只会静默丢，按钮看着能点却什么都不发生。
    if ([action isEqualToString:@"notify"])     return value.length > 0;
    // 其余（lock / flashlight / location / respring）不依赖值。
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

    // ── v0.1.36：按通知名发一条 Darwin 通知 ────────────────────────────────
    // 用户：「现在是不是只有 url 动作，通知名的打不开」⇒ 对，之前外部插件只有 URL scheme 这一条路。
    // 有些插件/面板只认 Darwin 通知（例如文档里让你 `notify_post("wiki.qaq.faircopy.present")`
    // 唤起的那种），没有 URL scheme ⇒ 在 QuickPanel 里根本配不出来。这里把「通知名」补成动作。
    // 📌 与上面 url 分支里那句 `notify_post("wiki.qaq.faircopy.present")` 无关：那是 faircopy
    //    补发重试写死的广播；这一条是用户可配的任意通知名，值就是通知名本身。
    // `notify_post` 是本地 libnotify 调用（不经沙箱/文件、不发网络），同步返回 0=已投递。
    if ([action isEqualToString:@"notify"]) {
        if (!value.length) {
            QPLog(@"[action] notify 失败：没有填通知名");
            QPFailFeedback();
            return NO;
        }
        int rc = notify_post(value.UTF8String);
        QPLog(@"[action] notify %@ ⇒ %@", value,
              rc == 0 ? @"已投递" : [NSString stringWithFormat:@"失败 rc=%d", rc]);
        if (rc != 0) { QPFailFeedback(); return NO; }
        return YES;
    }

    // ── v0.1.38：VPN 开关（一格一键，自动挑配置）───────────────────────────────
    // 值不用填：用户要的就是「点一下连上、再点一下断开」，配置选择照 ovc 已验证规则。
    // 异步 API ⇒ 返回 YES 的语义是「已受理」，失败由回调里的振动说话，不在这里等。
    if ([action isEqualToString:@"vpn"]) return QPVPNToggle();

    // ── v0.1.39：深浅模式（一格一键，值不用填）─────────────────────────────────
    // 状态同步可读 ⇒ 跟手电筒/定位一样显示开(深)/关(浅)角标。
    if ([action isEqualToString:@"dark"]) return QPDarkToggle();

    // ── v0.1.43：通知不亮屏（开关型，点一下切换；hook 在 Tweak.xm）───────────────
    if ([action isEqualToString:@"nowake"]) {
        QPToggleSet(@"nowake", !QPToggleIsOn(@"nowake"));
        return YES;
    }

    // ── v0.1.50：零唤醒动画（开关型，点一下切换；hook 在 Tweak.xm）───────────────
    if ([action isEqualToString:@"zerowake"]) {
        QPToggleSet(@"zerowake", !QPToggleIsOn(@"zerowake"));
        return YES;
    }

    // ── v0.1.51：方向锁（开关型；真值读系统 SBOrientationLockManager）────────────
    if ([action isEqualToString:@"orientlock"]) {
        BOOL want = !QPOrientRead();
        BOOL ok = QPOrientSet(want);
        if (!ok) QPFailFeedback();
        return ok;
    }

    // ── v0.1.52：低电量模式（开关型；真值读 NSProcessInfo）──────────────────────
    if ([action isEqualToString:@"lowpower"]) {
        BOOL want = !QPLowPowerRead();
        BOOL ok = QPLowPowerSet(want);
        if (!ok) QPFailFeedback();
        return ok;
    }

    // ── v0.1.54：录屏（momentary；RPScreenRecorder，点一下 start/stop）──────────
    // record = 不带麦，recordmic = 带麦。两格共享 isRecording 真值。
    if ([action isEqualToString:@"record"] || [action isEqualToString:@"recordmic"]) {
        BOOL ok = QPRecordToggle([action isEqualToString:@"recordmic"]);
        if (!ok) QPFailFeedback();
        return ok;
    }

    // ── v0.1.55：重开当前应用（momentary；杀前台 App 再重开，带退出动画）──────────────
    // 内部有 0.45s(等 Home 动画)+0.35s(等进程回收) 的定时 → 这里是「已开始执行」，
    // 不是「已经开出来了」；成败由 QPRestartApp 里的 QPLog 说话。
    if ([action isEqualToString:@"restartapp"]) {
        BOOL ok = QPRestartApp();
        if (!ok) QPFailFeedback();
        return ok;
    }

    // ── v0.1.45：锁定声系统开关（v0.1.47 起读/写 com.apple.preferences.sounds 的 lock-audio）──
    if ([action isEqualToString:@"locksound"]) {
        BOOL target = !QPLockSoundEnabled();
        BOOL ok = QPLockSoundSet(target);
        if (!ok) QPFailFeedback();
        return ok;
    }

    if ([action isEqualToString:@"lock"]) {
        // 实现收到 `QPLockScreen()` 一个出口里（v0.0.85）：音量面板的「定时锁屏」也走它，
        // 两处各写一份的话，锁屏路径将来只会有一处被修好，而坏的那处平时看不出来。
        return QPLockScreen();
    }

    if ([action isEqualToString:@"respring"]) {
        // SpringBoard 进程内退出 = 注销重启（launchd 会把它拉回来）。
        // 🔴 这是不可逆动作，调用前必须已经过 UI 确认；这里不再兜底问一次。
        QPLog(@"[action] respring —— SpringBoard 主动退出");
        exit(0);
    }

    if ([action isEqualToString:@"flashlight"]) {
        // 🔴 开关方向由**读回**决定，不由「我以为现在是什么状态」决定（0.1.31）。
        //    旧版直接读 AVCaptureDevice.torchMode —— SpringBoard 里恒 Off ⇒ 永远只会开、不会关。
        BOOL on = !QPFlashlightRead();
        BOOL ok = QPFlashlightSet(on);
        if (!ok) QPFailFeedback();
        return ok;
    }

    if ([action isEqualToString:@"location"]) {
        BOOL on = !QPLocationRead();
        BOOL ok = QPLocationSet(on);
        if (!ok) QPFailFeedback();
        return ok;
    }

    if ([action isEqualToString:@"wifi"]) {
        // 读不到就不猜方向：写反了等于把用户正在用的 Wi-Fi 关掉。
        int cur = QPWifiRead();
        if (cur < 0) {
            QPLog(@"[action] WiFi 失败：读不到当前状态，不盲写");
            QPFailFeedback();
            return NO;
        }
        BOOL ok = QPWifiSet(cur == 0);
        if (!ok) QPFailFeedback();
        return ok;
    }

    if ([action isEqualToString:@"bluetooth"]) {
        // 读不到就不猜方向：写反了等于把用户正在用的蓝牙关掉。
        int cur = QPBTRead();
        if (cur < 0) {
            QPLog(@"[action] 蓝牙 失败：读不到当前状态，不盲写");
            QPFailFeedback();
            return NO;
        }
        BOOL ok = QPBTSet(cur == 0);
        if (!ok) QPFailFeedback();
        return ok;
    }

    if ([action isEqualToString:@"volume"]) {
        // 面板开着时点这个按钮走的是 QPPanel 里那条路（卡片内换内容，不收起面板）。
        // 能走到这儿说明是**面板没开**的时候被调起来的（Actra 手势 / 快捷指令）⇒ 开面板并进音量层。
        BOOL ok = [[QPQuickPanel shared] showVolume];
        if (!ok) {
            QPLog(@"[action] volume 失败：面板窗口没能创建");
            QPFailFeedback();
        }
        return ok;
    }

    QPLog(@"[action] 未知动作 %@（这一版还没实现）", action);
    QPFailFeedback();
    return NO;
}

@end
