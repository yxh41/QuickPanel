#import <Foundation/Foundation.h>
#import "QPConfig.h"

NS_ASSUME_NONNULL_BEGIN
@interface QPAction : NSObject

/// 只有不可逆的动作才要二次确认（重启桌面）。锁屏/手电筒都是可逆的，不弹。
+ (BOOL)needsConfirmForButton:(QPButton *)b;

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
