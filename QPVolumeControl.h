#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 面板上三条：两条音量 + 一条屏幕亮度。
///   - 媒体（Audio/Video）：音乐、视频、播客；
///   - 铃声（Ringtone）：来电、通知声；
///   - 亮度（Brightness）：屏幕亮度（0.0~1.0），走 SpringBoard 亮度路径，不是音量。
/// 🔴 第三条从 0.0.98 起由「闹钟音量」换成「屏幕亮度」（用户要求）。
typedef NS_ENUM(NSInteger, QPVolumeChannel) {
    QPVolumeChannelMedia = 0,
    QPVolumeChannelRingtone,
    QPVolumeChannelBrightness,
    QPVolumeChannelCount
};

NSString *QPVolumeChannelTitle(QPVolumeChannel c);

/// 读当前音量（0.0~1.0）。**读不到返回 -1**，不返回 0 ——
/// 0 是合法音量（静音），拿它当"失败"会让"真的静音了"和"没读到"混成一个值。
float QPVolumeGet(QPVolumeChannel c);

/// 写回。返回 YES 只代表「消息发出去了」，不代表系统一定照做 ——
/// 想确认就去 `QPVolumeGet` 读一次回来比（面板里就是这么做的）。
/// 🔴 内部只夹 0~1，不再替系统预设立任何"最低档"。
BOOL QPVolumeSet(QPVolumeChannel c, float v);

/// 这条通道允许写的最低值。0.1.02 起**所有通道都是 0**：
/// 用户真机对比「快捷面板最低 6% / 控制中心最低 0%」实锤，那个 6% 是我们自己夹出来的，
/// 不是系统下限。保留这个函数只是给"夹取"留唯一出口，便于回读验证。
///
/// 🔴 历史：0.0.88~0.1.01 曾把铃声下限写成 1/16，理由是"写 0 回读 0.0625"；
///    但写入前先夹了 1/16 再回读，是循环论证，必须撤掉。
float QPVolumeFloor(QPVolumeChannel c);

/// 把任意值夹到合法范围（0~1）。
///
/// 🔴 0.0.97 起就不做 16 档吸附（真机 0.344×16=5.504 不是整数）；
///    0.1.02 起连"铃声最低 1/16"也撤掉。这里只夹系统原始范围；
///    面板显示值另外按控制中心口径映射（见 `QPVolumeDisplayValue`）。
float QPVolumeSnap(QPVolumeChannel c, float v);

/// 把系统原始音量换成「面板显示口径」。
///
/// 🔴 0.1.07 起就是**恒等**：显示值 == 原始值，不做任何换算。
///    0.1.03 的全段拉伸、0.1.06 的折叠下限档都撤了 —— 对照对象 Ring
///    （com.yan.ring）的条就是 `位置 = 原始值`，且拖完**不重读**；
///    只要我们在显示层做换算，就必然跟它差一段（用户两次实测都指这个）。
///    底带（0~1/16）的差异改由"拖到底 = 真静音 + 松手不把条拽回来"兜住。
float QPVolumeDisplayValue(QPVolumeChannel c, float raw);

/// 写系统前的换算 —— 同样是**恒等**（只夹 0~1）。
/// 显示 0 就写 0，让系统自己夹到 1/16；我们不预判它的下限，
/// 否则条的位置会跟手指对不上（0.1.03/0.1.06 都在这里替系统做了主）。
float QPVolumeTargetValue(QPVolumeChannel c, float display);

/// 铃声这条路的系统硬下限（1/16 = 0.0625）。**只给面板判断"底带"用**，
/// 不参与显示/写入换算 —— 面板别自己再写一遍 0.0625。
float QPVolumeRingtoneFloorValue(void);

/// 本进程能不能读写系统音量。第一次调用会做一次探测并缓存结论。
BOOL QPVolumeAvailable(void);

/// 打一行「口径对照」：我们按 category 问出来的原始值 / 换成显示百分比 /
/// 控制中心自己缓存的 `_effectiveVolume` / 此刻的**活动通道**名。
///
/// 🔴 只读诊断，不写系统、不改任何行为（0.1.04）。
///    存在理由：控制中心那条滑块读的不是 `getVolume:forCategory:`，而是
///    `SBVolumeControl` 缓存的 `_effectiveVolume`（来自 EffectiveVolume 通知）；
///    两边到底差多少**必须靠一次真机读数定案**，不能继续调映射曲线。
///    限流：每进程前 30 次（外部广播会反复触发它）。
void QPVolumeLogSnapshot(NSString *why);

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
/// 🔴 这才是「真静音」。低铃声音量只是"很轻"，开会时照样听得见；
///    用户要的静音铃声 = 这个开关，跟音量条的最低位无关。
BOOL QPSilentModeAvailable(void);

/// 读静音模式：**1 开 / 0 关 / -1 读不到**。三态，别拿 0 当失败。
int QPSilentModeGet(void);

/// 写静音模式。返回 **1 已生效（回读确认） / 0 发出去了但没验到 / -1 没刀或失败**。
///
/// 🔴 三态而不是 BOOL：`0`（没验到）和 `-1`（没刀）的后续动作完全不同 ——
///    前者要按"可能已经生效"处理（不能再去压铃声音量，否则双重静音）；
///    后者必须走兜底，否则功能等于没做。
int QPSilentModeApply(BOOL on);

/// 铃声条跨越「底部 / 离开底部」那一刻同步真静音，对应 Ring 的 `muteWithSlider` 语义。
///
/// 🔴 为什么需要它：`AVSystemController setVolumeTo:forCategory:@"Ringtone"` 对铃声有
///    系统硬下限 1/16（0.1.02 真机：写 0 回读 0.062）。所以面板把条拖到底时，
///    铃声其实还以 **6%** 的音量在响 —— 而用户对比的 Ring（`com.yan.ring`）在
///    `muteWithSlider`（默认开）下拖到 0% 会直接 `setRingerMuted:YES`，手机真不响。
///    两边「到底」的**后果**不同，才是"看着一样、听着不一样"的根因。
///
/// `atBottom` = 条的显示值是否为 0（CC 口径下 = 系统下限那一档）。
/// 返回 **1 已静音 / 0 未静音（含"本来就不是我们开的"） / -1 没有这把刀**。
///
/// 🔴 只接管**我们自己开的**静音：开之前若用户已经是静音（拨片/别的插件），
///    记下"不归我们管"，离开底部时**绝不**替他关 —— 否则拖一下滑块就把人家的静音拨片拨回来了。
int QPRingtoneSliderMuteSync(BOOL atBottom);

NS_ASSUME_NONNULL_END
