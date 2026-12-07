#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 把 QuickPanel 注册成 Actra 的「插件功能」。
///
/// 方向说明（SDK 只支持这一个方向）：Actra 提供注册动作的接口，**没有**「让外部执行 Actra 动作」的 API。
/// 所以接入后是 **Actra 的手势/按键/事件 ⇒ 触发 QuickPanel 的动作**，
/// 而不是反过来。Actra 未安装时本插件照常独立工作。
@interface QPActraProvider : NSObject

+ (instancetype)shared;

/// 挂 Darwin ready 通知 + 立刻尝试注册一次。只在 SpringBoard 里做事。
+ (void)start;

/// 立即注册（幂等：同一对象重复注册等于更新定义）。返回是否成功。
+ (BOOL)registerNow;

@end

NS_ASSUME_NONNULL_END
