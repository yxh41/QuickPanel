#import <UIKit/UIKit.h>
#import "QPConfig.h"

NS_ASSUME_NONNULL_BEGIN

/// 按 bundleId 取 App **自己**的图标（原图，带它自己的圆角）。
/// 取不到就返回 nil —— **不兜底**：调用方要么退回 SF Symbol，要么显示首字母，
/// 界面上不能出现「一个看起来取到了的空白」。
///
/// 只在能问到 LaunchServices 的进程里有结果。QuickPanel 的面板与设置页都跑在
/// SpringBoard 里，这条路是通的；哪天把某块 UI 挪进普通 App 进程，
/// 这里会自然退化成 nil（签名守卫会挡住），不会崩。
@interface QPAppIcon : NSObject
+ (nullable UIImage *)iconForBundleIdentifier:(nullable NSString *)bundleId;
@end

/// 一个按钮最终该显示什么图（SF Symbol 或 App 图标）；两样都拿不到返回 nil。
///
/// 🔴 面板格子和设置页列表**都走这一条**：两处各写一遍的下场是
///    「列表里是相机、面板上是个通用方块」，而且这种不一致没人会去核对。
UIImage * _Nullable QPResolvedButtonIcon(QPButton * _Nullable b, CGFloat pt);

NS_ASSUME_NONNULL_END
