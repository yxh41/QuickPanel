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
/// 🔴 内部会把值夹到该通道的 `QPVolumeFloor`（见下）：铃声拖不到 0，写 0 也拿不到 0。
BOOL QPVolumeSet(QPVolumeChannel c, float v);

/// 这条通道**系统实际能给到的最低值**（0.0 = 能给到真正的 0）。
///
/// 🔴 铃声是 **1/16 = 6.25%**：iOS 的音量按 16 档量化，铃声/提醒那一档最低就是"一格"，
///    写 0 会被系统夹到这一档。真机实测：拉到最左松手，回读就是 0.06。
///    这跟「设置 → 声音与触感 → 铃声和提醒」那个滑块拖不到 0 是同一件事，不是我们的 bug。
///    ⇒ 界面必须**如实**停在这一档，而不是显示 0 然后松手弹回来（那才像 bug）。
///
/// ⚠️ 闹钟通道未实测：它和铃声共用设置里同一个滑块，很可能也是 1/16。
///    先只对铃声生效；如果闹钟也被夹，`barSettled:` 的回读校验会在 qp.log 里留下
///    「写入 x 但系统只有 y」那一行，届时按证据再补，别提前猜。
float QPVolumeFloor(QPVolumeChannel c);

/// 把任意值吸附到**系统音量的档位网格**（并按通道夹下限）。
///
/// 🔴 系统音量是 **16 档量化**的：写 0.53，系统存的是 8/16=0.5 或 9/16=0.5625。
///    界面若显示手指的连续位置，就会「拖到 53、松手变 50」跳一档，
///    用户拿它跟设置里的滑块一比，结论是"百分比对不上"。
///    拖动过程中就吸附到同一网格，显示的值从一开始就是系统真会给的值。
///
///    16 档对应 0 / 6 / 13 / 19 / 25 / 31 / 38 / 44 / 50 / 56 / 63 / 69 / 75 / 81 / 88 / 94 / 100。
float QPVolumeSnap(QPVolumeChannel c, float v);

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

// MARK: - 静音模式（SilentMode）

/// 静音模式（= 侧边静音拨片那个状态）能不能读写。
///
/// 🔴 这才是「真静音」。铃声音量最低只到 `1/16`（6%），那不是静音 ——
///    那是"很轻"，开会时照样听得见。用户要的静音铃声 = 这个开关。
BOOL QPSilentModeAvailable(void);

/// 读静音模式：**1 开 / 0 关 / -1 读不到**。三态，别拿 0 当失败。
int QPSilentModeGet(void);

/// 写静音模式。返回 **1 已生效（回读确认） / 0 发出去了但没验到 / -1 没刀或失败**。
///
/// 🔴 三态而不是 BOOL：`0`（没验到）和 `-1`（没刀）的后续动作完全不同 ——
///    前者要按"可能已经生效"处理（不能再去压铃声音量，否则双重静音）；
///    后者必须走兜底，否则功能等于没做。
int QPSilentModeApply(BOOL on);

NS_ASSUME_NONNULL_END
