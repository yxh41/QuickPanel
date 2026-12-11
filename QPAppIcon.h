#import <UIKit/UIKit.h>
#import "QPConfig.h"

NS_ASSUME_NONNULL_BEGIN

/// 按 bundleId 取 App **自己**的图标。
///
/// 🔴 拿到的是**直角方图**：bundle 里的 `AppIcon*.png` 本身没有圆角 —— iOS 的圆角是
///    SpringBoard 渲染时加的遮罩，不在图片里。所以显示端**必须自己切圆角**
///    （用 `QPAppIconCornerRadius()`），否则同一个图标在设置页是圆的、在面板上是方的。
///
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
// 🔴 下面三支是 C 函数：`.xm` 按 ObjC++ 编、`.m` 按 C 编 ⇒ 不套 extern "C" 就是链接期
//    "declaration possibly missing 'extern \"C\"'"。目前没人在 Tweak.xm 里用，照样套上免得下次踩。
#ifdef __cplusplus
extern "C" {
#endif

UIImage * _Nullable QPResolvedButtonIcon(QPButton * _Nullable b, CGFloat pt);

/// 同上，但**由解析器自己告诉你**「这张图是 App 图标吗」。
///
/// 🔴 不要在外面另写一遍 `symbol.length == 0 && action == "app"` 来猜：
///    那是第二份优先级判定，和解析器一旦不同源就会「按 App 图标去切圆角，实际画的是符号」。
///    （真实情形：符号名手滑写错 ⇒ 这一格其实回落到 App 图标了，只有解析器知道。）
UIImage * _Nullable QPResolvedButtonIconEx(QPButton * _Nullable b, CGFloat pt, BOOL * _Nullable outIsAppIcon);

/// App 图标的圆角半径。`side` = 最终显示出来的边长（pt）。
///
/// 比例与设置页左徽章一致（30pt ↔ 8pt）⇒ 面板和设置页长得一样。
/// 要更接近系统图标（≈22.4% 的 squircle）就只改 `QPAppIcon.m` 里那个比例常量，
/// **别在调用点写自己的数值**。
CGFloat QPAppIconCornerRadius(CGFloat side);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
