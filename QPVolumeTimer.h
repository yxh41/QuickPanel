#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// 🔴 必须包 `extern "C"`：`Tweak.xm` 是 **ObjC++**（Logos 用 clang++ 编 .xm），
//    里面调本文件的 C 函数时名字会被 C++ mangle 成 `QPVolumeTimerRestoreAll()`,
//    而这个 .m 里编出来的是 C 名字 `_QPVolumeTimerRestoreAll` ⇒ 链接期
//    `Undefined symbols`，报错还会贴心地写「declaration possibly missing 'extern "C"'」。
//    本项目已经在这上面栽过一次（QPIsPanelWindow），别再栽第二次。
#ifdef __cplusplus
extern "C" {
#endif

/// 音量面板底部那两个「滑动定时」。
///
/// 🔴 这两个是**定时器**，不是开关：松手那一刻就把目标时间戳写到盘上，
///    SpringBoard 重启（respring / 重装 / 崩溃）之后仍然有效 —— 否则用户设了
///    「30 分钟后恢复铃声」，中途一 respring 就再也不会恢复，等于把铃声永久静音了。
typedef NS_ENUM(NSInteger, QPVolumeTimerKind) {
    /// 静音铃声：立刻把铃声压到 0，到点恢复到设定前的值。
    /// 只动 Ringtone 通道 —— 闹钟（Alarm）是另一条通道，专门留着不被静音。
    QPVolumeTimerKindMuteRingtone = 0,
    /// 定时锁屏：到点调 `QPLockScreen()`（与网格里的「锁屏」按钮同一个出口）。
    QPVolumeTimerKindLockScreen,
    QPVolumeTimerKindCount
};

/// 能拖到的最长时长（分钟）。**唯一真源**：横条的位置换算和文案格式化都读它。
/// 🔴 只在**设定那一刻**夹（`QPVolumeTimerSet`）；从盘上读回来不夹 ——
///    旧版（上限 120）设下的更长时间若被提前夹到 60，等于把铃声/锁屏提前恢复，
///    那是用户没要求的行为，比条显示满格糟得多。
extern const double QPVolumeTimerMaxMinutes;

NSString *QPVolumeTimerTitle(QPVolumeTimerKind k);
NSString *QPVolumeTimerSymbol(QPVolumeTimerKind k);

/// 还剩几分钟（0 = 没在计时）。UI 的倒计时读它。
double QPVolumeTimerRemainingMinutes(QPVolumeTimerKind k);

/// 这次设定的总时长（分钟；0 = 没在计时）。UI 用它摆滑块的位置 ——
/// 滑块表示「设了多久」，倒计时文字才表示「还剩多久」，两者不是同一个量。
double QPVolumeTimerSetMinutes(QPVolumeTimerKind k);

/// 设定。/ 取消（minutes <= 0）。
///
/// 返回 NO 只有一种情况：静音铃声这条路上读不到当前铃声值 ——
/// **没有原值就不能设**，否则到点无法恢复，用户的铃声会永久静音而界面上什么都看不出来。
BOOL QPVolumeTimerSet(QPVolumeTimerKind k, double minutes);

/// 取消，并把该恢复的恢复（见实现里的注释）。
void QPVolumeTimerCancel(QPVolumeTimerKind k);

/// 把盘上未到期的定时器接回来。**%ctor 里调一次**（延迟几秒等音量层加载好）。
/// 幂等：重复调用只是重新读一遍盘，不会叠出两个定时器。
/// 面板打开时也会兜底再调一次 —— 万一构造函数的恢复还没跑完（启动那一刻就开面板）。
void QPVolumeTimerRestoreAll(void);

/// 恢复跑完没有。没跑完时盘上的值还没接回内存，UI 读出来会是 0（"关闭"）——
/// 那会让面板在启动后头几秒说谎，所以 UI 先问这一句，没跑完就自己催一次。
/// 0.1.23：只剩「走音量下限、但音量层还没就绪」那一条时也算没跑完；
/// 静音模式与定时锁屏不依赖音量层，已接回不会让这一位变 NO。
BOOL QPVolumeTimerDidRestore(void);

/// 立刻做一次「到点了没有」的检查。
///
/// 正常由内部 1 秒一跳的心跳驱动；但心跳是 `NSTimer`，被 runloop 顶掉时**一点声音都没有**：
/// 面板上的倒计时照样能算到 00:00（纯算术），恢复动作却永远不会被触发。
/// 所以面板每次刷新（0.5 秒）顺手调它一次，把这件事从"依赖心跳"降级成"至少有两条路"。
void QPVolumeTimerPollNow(void);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
