#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 配置变更通知。设置页写盘后发一次，任何关心「配置变了」的地方都可以听。
extern NSNotificationName const QPConfigDidChangeNotification;

/// 配置的**可写**视图（设置页用）。
///
/// 与 `QPConfig` 的分工：
///   - `QPConfig` 只读、给运行期用（hook 里每帧都可能读，不能碰磁盘）；
///   - `QPStore` 只在设置页里活，负责「读出来 → 改 → 写回去 → 让 QPConfig 重载」。
///
/// 🔴 写盘是**字段级合并**而不是整份覆盖：先读现有 plist 成可写文档，
///    只改设置页管的那些键，其余键（用户手写的、以后新增的）原样保留。
///    整份覆盖会把用户手写的键静默吃掉，而这种丢失没有任何报错。
@interface QPStore : NSObject

+ (instancetype)shared;

/// 可写文档（顶层 dict，嵌套已深转为可变）。读它之前不用再判断类型。
/// 用方法而不是 `@property`：它是个「每次都可能重新载入」的活对象，
/// 声明成方法就不会有人误以为是个能赋值的属性。
- (NSMutableDictionary *)doc;

/// 按钮表（文档里的 `buttons`，保证是可变数组、每项是可变的 dict）。
@property (nonatomic, readonly) NSMutableArray<NSMutableDictionary *> *buttons;

/// 丢掉内存拷贝，重新从磁盘读（进设置页时调一次，防止磁盘被外部改过）。
- (void)reload;

/// 原子写盘 + `chmod 0644` + 让 `QPConfig` 重载 + 发通知。
/// 返回 NO 表示写失败（调用方要如实提示，不要假装保存成功）。
- (BOOL)commit;

@end

NS_ASSUME_NONNULL_END
