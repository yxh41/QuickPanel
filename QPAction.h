#import <Foundation/Foundation.h>
#import "QPConfig.h"

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

/// 让**当前第一响应者**退位，键盘跟着收 —— 而且**不依赖视图树**。
///
/// 🔴 为什么不能只靠 `endEditing:`：`endEditing:` 找的是「接收者的视图树里谁在编辑」。
///    设置页里的输入框是 cell 的 `accessoryView`，而那个 cell **没有复用标识**、
///    每次 `reloadData` 都是新建的 ⇒ 旧输入框一旦被移出视图树，
///    `[_window endEditing:YES]` 就**再也找不到它**。
///    第一响应者留在孤儿视图上，键盘随时会被下一次任意触摸重新顶起来 ——
///    用户看到的就是「点面板任何地方都弹键盘，长按也不出设置」。
///    `sendAction:to:nil` 发给的是**第一响应者链**，不经过视图树，能兜住这种孤儿。
void QPDismissKeyboard(void);

/// 保证 Faircopy 的 `faircopy_debug` 标记在**本进程读它之前**就存在。
///
/// 🔴 为什么必须在构造函数里调（v0.0.57）：
///    Faircopy 的 `FC_TraceLine` 是**每个进程第一次调用时才读一次标记**
///    （`__fc_traceDecided`）。0.0.56 把这件事交给 deb 的 postinst，结果真机日志里出现
///    `marker 已补建` —— 说明 SpringBoard 启动时标记**根本不存在**，于是整个进程的 trace
///    全程关闭，`新增 0 行` 零信息量，白跑一轮。
///    dylib 构造函数在本进程一装载就执行，远早于任何一次呈现决策 ⇒ 这里补才稳。
void QPEnsureFCTraceMarker(void);
/// 预探 Faircopy 导出的两个「最后编辑 responder」符号（v0.0.62）。
/// 同样要在**构造函数**里调：首次 dlsym + 逐镜像 dlopen(RTLD_NOLOAD) 约 200ms，
/// 落在用户点击那一下上能明显感觉到（0.0.61 真机首次 +384ms / 之后 +190ms）。
void QPFCProbeSymbols(void);

/// 锁屏。**唯一出口**：网格里的「锁屏」按钮和音量面板的「定时锁屏」都走这一条。
///
/// 返回 YES 只代表调用**发出去了**（主路模拟电源键，失败退 `SBLockScreenManager`）。
/// 真正的结果由函数内部延迟 0.6 秒读系统自己的 `isUILocked` 闭环确认 ——
/// 立刻读会误判：电源键路径要先切状态机再播动画。
///
/// 🔴 为什么抽成函数而不是让定时器自己再写一遍：锁屏有两条路 + 一次延迟校验，
///    两处各写一份，将来只会有一处被修好，而坏的那处平时看不出来。
BOOL QPLockScreen(void);

/// 设备现在是否已经锁着（读系统自己的 `isUILocked`；问不出来返回 NO）。
/// 定时锁屏到点前要问：自动锁定先到的话屏已经黑了，再按一次电源键是**点亮**。
BOOL QPScreenIsLocked(void);

/// 状态型开关动作（手电筒 / 定位）的**唯一读回出口**：面板格子用它显示「开/关」，
/// 也用它决定「这一下该写成开还是关」。全部 fail-safe：类/选择器不在就返回 NO。
/// 🔴 手电筒不能读 AVCaptureDevice.torchActive —— SpringBoard 里恒 0（ReachDeck 0.6.0 踩过），
///    必须读 `SBUIFlashlightController level`；定位走 `CLLocationManager locationServicesEnabled`。
BOOL QPActionHasState(NSString *action);
BOOL QPActionStateOn(NSString *action);

/// v0.1.42：异步刷新「系统当前有没有**任意一条** VPN 连着」，写进记忆 on 字段。
/// 🔴 面板展开时调 —— 描边要反映系统当前真值，不能只反映「上次点按钮那条配置」。
///    回调在主线程；一条都读不到时保留上次值。
void QPVPNRefreshState(void (^ _Nullable completion)(BOOL on));

/// 系统开关型动作的持久化开关（v0.1.43 起；QuickPanel 自己维护，不依赖 sst 是否安装）。
/// 开关由面板按钮写；SpringBoard 侧的 hook 每次回调读它，关着就 %orig 原样放行。
BOOL QPToggleIsOn(NSString *key);
void QPToggleSet(NSString *key, BOOL on);

/// 系统「锁定声」设置（`com.apple.preferences.sounds` 的 `lock-audio`；v0.1.47 换到真值域/键）。
/// 读 = 系统真值（格子描边用）；写 = 改系统设置，跟「设置 → 声音与触感 → 锁定声」同一个值。
BOOL QPLockSoundEnabled(void);

#ifdef __cplusplus
}
#endif

@interface QPAction : NSObject

/// 只有不可逆的动作才要二次确认（重启桌面）。锁屏/手电筒都是可逆的，不弹。
+ (BOOL)needsConfirmForButton:(QPButton *)b;

/// 这一下**发不发得出去**（纯本地判断，一次 IPC 都不做）。
///
/// 🔴 为什么要在「收起面板之前」问这一句：正常动作都会让面板消失，所以
///    「面板还在、卡片抖一下」本身就是最直接的答案。反过来（先收起、再发现发不出去）
///    用户看到的是登录界面一样安静的屏幕 —— 他会说「点了没反应」，而我们没有任何东西能给他看。
///    典型例子：动作选的是 `url` 但值还没填 ⇒ `URLWithString:@""` 返回 nil，什么都打不开。
+ (BOOL)canRunButton:(QPButton *)b;

/// 执行。返回值只表示「有没有把调用发出去」，不代表 App 真的开了 —— 后者不做兜底承诺。
/// ⚠️ app / url 这两条是**异步**的（内部丢后台队列），所以返回值只代表「已受理」。
+ (BOOL)performButton:(QPButton *)b;

/// 不需要二次确认的动作走这条：**先让面板收起，再执行**。
///
/// 🔴 顺序反了的代价（实测症状）：主线程先做几百毫秒的同步 IPC（`openApplicationWithBundleID:`
///    是一次同步跨进程调用），面板还盖在屏幕上；等 IPC 回来了才收起面板、把 key window 还原 ——
///    这时 App 的启动动画已经跑了一半，两边互相打断，表现就是「点了半天才出来」。
+ (void)performButtonDeferred:(QPButton *)b afterDismiss:(void (^ _Nullable)(void))dismiss;

@end

NS_ASSUME_NONNULL_END
