#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 一个已安装的快捷指令。只读用于设置页选择器。
@interface QPShortcutItem : NSObject
@property (nonatomic, copy) NSString *name;        // 当前显示名（可改）
@property (nonatomic, copy) NSString *identifier;  // workflow identifier（相对稳定）
@end

/// 运行期只读枚举快捷指令。
///
/// 设计边界：
/// - 不链 WorkflowKit：SDK 没有可用 stub，静态 import/链接会重演 AVFoundation/CoreAudioTypes 那个坑。
/// - 不写日志：读不到就是读不到，界面直接显示“读不到”，不靠翻 qp.log。
/// - 只做枚举和「ID → 当前名字」解析；执行仍走公开 URL scheme，避免猜私有执行 API 的签名。
@interface QPShortcutCatalog : NSObject
+ (NSArray<QPShortcutItem *> *)installedShortcuts;
+ (NSString *)resolvedNameForIdentifier:(NSString *)identifier fallback:(NSString *)fallback;
@end

NS_ASSUME_NONNULL_END
