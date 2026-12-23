#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 版本号唯一来源：代码里的日志与 `control` 里的 Version 必须一致。
/// 改了这里就顺手改 `control`，否则「装上的到底是哪版」永远说不清。
#define QP_VERSION "0.1.63"

// 数据目录：**不在 jbroot 下**。roothide 只重定向越狱根，/var/mobile 仍是原来那个，
// 所以 tweak（SpringBoard 进程）与以后可能加的设置页读的是同一份文件。
#define QP_DIR   "/var/mobile/Library/QuickPanel"
#define QP_CONF  QP_DIR "/config.plist"
#define QP_LOG_F QP_DIR "/qp.log"
#define QP_SHOWN QP_DIR "/.shown_once"

@class UIColor;

#ifdef __cplusplus
extern "C" {
#endif
/// 只追加、不截断：一次性现场永远不许被自己的日志毁掉（每次启动只多一行会话头）。
/// 第一句就把 pid/时间打出来，否则「两份日志」和「一次运行」分不清。
void QPLog(NSString * _Nullable fmt, ...) NS_FORMAT_FUNCTION(1, 2);

/// 写一行「本次进程开始」标记。%ctor 里调一次。
void QPLogSessionBegin(void);

/// 动作 ⇒ 语义色。**唯一真源**：面板格子的 SF Symbol 与设置页的按钮行共用这一份，
/// 任何一边自己写一套，都会出现「同一个动作两种颜色」。
UIColor *QPTintForAction(NSString *action);
#ifdef __cplusplus
}
#endif

#pragma mark - 一个按钮

@interface QPButton : NSObject
@property (nonatomic, copy) NSString *title;    // 面板上显示的名字
@property (nonatomic, copy) NSString *symbol;   // SF Symbol 名；空则用首字母兜底
@property (nonatomic, copy) NSString *action;   // app / url / shortcut / menu / volume / lock / flashlight / location / vpn / dark / wifi / nowake / locksound / notify / respring
@property (nonatomic, copy) NSString *value;    // bundleId、URL、指令名等
// 快捷指令选择器选出来的 workflow identifier。执行时先用它解析当前名字，
// 读不到库再回落到 value —— 这样用户改了指令名也不至于立刻失效。
@property (nonatomic, copy, nullable) NSString *shortcutID;
// 子菜单：action = menu 时，点开显示这些子按钮（每项结构与主按钮相同，可再嵌套一层）。
@property (nonatomic, copy) NSArray<QPButton *> *items;
+ (instancetype)buttonWithTitle:(NSString *)title
                         symbol:(NSString *)symbol
                         action:(NSString *)action
                          value:(NSString *)value;
@end

#pragma mark - 配置

@interface QPConfig : NSObject
@property (nonatomic, readonly) NSInteger columns;          // 网格列数
@property (nonatomic, readonly) double maxHeightPercent;    // 面板最大高度（屏高比例）
@property (nonatomic, readonly) double triggerDistance;     // 下拉触发距离（pt）
// 🔴 默认 NO。两条下拉都被接管 ⇒ 控制中心没有入口了。
//    Home 条那一路接管掉就够（那是原插件的主动作），状态栏那一路必须留给系统。
@property (nonatomic, readonly) BOOL triggerStatusBar;
// 🔴 默认 YES。想「完全由 Actra 的手势触发」就把这个关掉：
//    内建 Home 条下拉不再接管（只留观测日志），触发权交给 Actra。
@property (nonatomic, readonly) BOOL triggerHomeBar;
@property (nonatomic, readonly) BOOL selfTestOnce;          // 装完第一次启动自动展示一次
// 🔴 默认 YES。快捷指令点下去**就地执行**（走系统后台 runner，界面完全不出现）。
//    关掉就退回公开的 `shortcuts://run-shortcut?` —— 那条路一定会先露出快捷指令 App，
//    因为参数得由 App 自己解析。留这个开关是因为就地执行走的是私有入口：
//    万一某个系统版本上它跑不通，用户还能一键退回那条难看但一定跑得通的路。
@property (nonatomic, readonly) BOOL runShortcutInPlace;
// 🔴 默认 NO。打开后按音量键会唤出面板（音量上 ⇒ 右侧、音量下 ⇒ 左侧）。
//    默认关的理由和 triggerStatusBar 一样：这是**抢系统唯一的音量调节入口**，
//    开着的时候按音量键就不能调音量了 —— 这种事必须用户自己点开。
@property (nonatomic, readonly) BOOL triggerVolumeKeys;
// 音量键唤出面板时，要不要**同时**照常调音量。默认 NO。
// 打开会看到系统音量 HUD 和面板一起冒出来，所以默认按「音量键只当触发器」走。
@property (nonatomic, readonly) BOOL volumeKeyKeepsVolume;
// 🔴 默认 YES。音量面板那三条滑块上要不要显示百分比数字。
//    液面高度本身就是读数，百分比只是**辅助**；关掉就只剩液面（也能看得懂，只是不够精确）。
@property (nonatomic, readonly) BOOL showVolumePercent;
// 🔴 默认 YES。点面板外面就收起面板，并吞掉那一下（不顺带点到桌面图标）。
//    关掉后：面板外的触摸**完全不经过我们**，照常落到下面的界面 ——
//    也就是"面板不会因为点外面被关"，代价是点到的图标会正常响应。
//    「关掉」必须是"我们的手离开这条路"，否则等于开关没生效（见 QPHandleOutsideTouch）。
@property (nonatomic, readonly) BOOL dismissOnOutsideTap;
// 🔴 默认 NO（= 从子菜单返回一律回第 1 页，这是 0.1.26 起的行为）。
//    打开后：返回根层时回到「进子菜单之前那一页」—— 从第 2 页点开的子菜单，返回还在第 2 页。
//    只管「回到根层」这一次；子菜单内部自己不分页（0.1.26 定的），不存在子页页号。
@property (nonatomic, readonly) BOOL restorePageOnMenuBack;
// 弹出动画档位：soft（稳）/ bouncy（回弹，默认）/ elastic（明显 q 弹）/ none（无动画）
//   + jelly（果冻·软）/ jellyhard（果冻·硬）/ jellywob（果冻·横向晃）。
// 🔴 这类「表现层」参数只能放这里 —— Actra 只派发动作，不承载面板动效（见 README 分工边界）。
@property (nonatomic, readonly, copy) NSString *popStyle;
@property (nonatomic, readonly) double popDuration;          // 秒；弹性/果冻档会强制不低于 0.30/0.36
/// 全部档位 id，**顺序即设置页行序**。
/// 🔴 唯一真源：设置页的行数 / 行图标 / 落盘校验都从这里取。
///    以前落盘校验里硬写了一份白名单、设置页里另有一份 id 数组，加一档就得改两处 ——
///    漏改的那一处不会报错，只会让用户「选了、respring 后变回默认」。
/// @note 放在类方法而不是 C 函数：Tweak.xm 是 ObjC++，C 函数跨 TU 要 extern "C"，
///       ObjC 类方法没这个坑；而且 selector 会进 `__objc_methname`，判据能直接扫到。
+ (NSArray<NSString *> *)popStyleIDs;
// 面板位置：auto（跟着触发来源，默认）/ bottom / top / left / right。
// auto 时：内建 Home 条 ⇒ bottom，状态栏 ⇒ top，Actra 的 panel.show ⇒ bottom。
@property (nonatomic, readonly, copy) NSString *anchorMode;
// 竖排（left/right）时的列数 2~4。横排用 columns。
@property (nonatomic, readonly) NSInteger sideColumns;
@property (nonatomic, readonly) NSArray<QPButton *> *buttons;

#pragma mark 横屏独立配置
/// 当前方向是否横屏（按窗口尺寸判断，不依赖 statusBarOrientation 私有 API）。
+ (BOOL)isLandscape;
/// 按当前方向取生效值。横屏且 plist 里写了 `landscape` 对应键时用它，否则回落到竖屏值。
- (NSInteger)effectiveColumns;
- (NSInteger)effectiveSideColumns;
- (double)effectiveMaxHeightPercent;
- (NSString *)effectiveAnchorMode;
- (NSArray<QPButton *> *)effectiveButtons;

+ (instancetype)shared;
- (void)reload;
@end

NS_ASSUME_NONNULL_END
