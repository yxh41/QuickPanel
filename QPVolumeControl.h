#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 三个互不相干的音量通道。**不是**同一个数字的三个显示：
///   - 媒体（Audio/Video）：音乐、视频、播客；
///   - 铃声（Ringtone）：来电、闹钟之外的通知声；
///   - 闹钟（Alarm）：`时钟` App 的闹铃，很多人以为它跟铃声是同一个 —— 不是。
/// 关掉铃声的人照样被闹钟吵醒，就是因为这两条是分开的。
typedef NS_ENUM(NSInteger, QPVolumeChannel) {
    QPVolumeChannelMedia = 0,
    QPVolumeChannelRingtone,
    QPVolumeChannelAlarm,
    QPVolumeChannelCount
};

NSString *QPVolumeChannelTitle(QPVolumeChannel c);

/// 读当前音量（0.0~1.0）。**读不到返回 -1**，不返回 0 ——
/// 0 是合法音量（静音），拿它当"失败"会让"真的静音了"和"没读到"混成一个值。
float QPVolumeGet(QPVolumeChannel c);

/// 写回。返回 YES 只代表「消息发出去了」，不代表系统一定照做 ——
/// 想确认就去 `QPVolumeGet` 读一次回来比（面板里就是这么做的）。
BOOL QPVolumeSet(QPVolumeChannel c, float v);

/// 本进程能不能读写系统音量。第一次调用会做一次探测并缓存结论。
BOOL QPVolumeAvailable(void);

/// 把「选中了哪把刀」+ 三个通道的读数各打一行日志（**每进程一次**）。
///
/// 🔴 这里必须打日志，而且只打一次：`AVSystemController` 是私有类，
///    方法名在 iOS 各版本之间改过（`setVolumeTo:forCategory:` 是常见形状，但不是唯一）。
///    我们靠类型编码在运行期挑刀，挑到哪一把**必须能从日志里看出来** ——
///    否则面板上滑块拖不动的时候，没有任何东西能区分"没挑到刀"和"挑到了但系统不认"。
void QPVolumeLogOnce(void);

/// 监听外部音量变化（音量键、控制中心、别的 App）。返回的 token 交给 `QPVolumeUnobserve`。
///
/// 面板开着的时候必须听：用户按音量键调完，滑块要跟着动，否则滑块显示的是"打开面板那一刻"的旧值。
id<NSObject> _Nullable QPVolumeObserve(void (^block)(QPVolumeChannel c, float v));
void QPVolumeUnobserve(id<NSObject> _Nullable token);

NS_ASSUME_NONNULL_END
