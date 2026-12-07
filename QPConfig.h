#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// 数据目录：**不在 jbroot 下**。roothide 只重定向越狱根，/var/mobile 仍是原来那个，
// 所以 tweak（SpringBoard 进程）与以后可能加的设置页读的是同一份文件。
#define QP_DIR   "/var/mobile/Library/QuickPanel"
#define QP_CONF  QP_DIR "/config.plist"
#define QP_LOG_F QP_DIR "/qp.log"
#define QP_SHOWN QP_DIR "/.shown_once"

#ifdef __cplusplus
extern "C" {
#endif
/// 只追加、不截断：一次性现场永远不许被自己的日志毁掉（每次启动只多一行会话头）。
/// 第一句就把 pid/时间打出来，否则「两份日志」和「一次运行」分不清。
void QPLog(NSString * _Nullable fmt, ...) NS_FORMAT_FUNCTION(1, 2);

/// 写一行「本次进程开始」标记。%ctor 里调一次。
void QPLogSessionBegin(void);
#ifdef __cplusplus
}
#endif

#pragma mark - 一个按钮

@interface QPButton : NSObject
@property (nonatomic, copy) NSString *title;    // 面板上显示的名字
@property (nonatomic, copy) NSString *symbol;   // SF Symbol 名；空则用首字母兜底
@property (nonatomic, copy) NSString *action;   // app / url / respring / lock / flashlight
@property (nonatomic, copy) NSString *value;    // bundleId、URL 等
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
@property (nonatomic, readonly) NSArray<QPButton *> *buttons;
+ (instancetype)shared;
- (void)reload;
@end

NS_ASSUME_NONNULL_END
