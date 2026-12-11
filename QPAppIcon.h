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

/// 「内置图标」的取图出口：**代码画出来的图**，一个系统符号都不依赖。
///
/// 🔴 为什么需要这条路：有些图形系统**永远不给** —— 蓝牙符文是 Bluetooth SIG 的注册商标，
///    SF Symbols 无论哪个版本都没有 `bluetooth`（第三方图标库里 Lucide / Material / Feather
///    全都有，唯独 Apple 没有，就是商标原因）。写死一个不存在的名字 ⇒ 取不到 ⇒ 界面上
///    那一行只剩文字，而"名字不存在"和"符号在但画不出来"在界面上一模一样。
///    ⇒ 这类图形自己画，任何 iOS 都出得来。
///
/// `name` 必须带 `@` 前缀（`@bluetooth`）才会命中；不带前缀一律返回 nil ——
/// 让调用方保持「系统符号优先」的次序（系统哪天真的给了 `bluetooth`，就用系统的）。
/// 返回的图是 **template** 渲染模式，颜色由显示端的 tintColor 决定。
UIImage * _Nullable QPImageForBuiltinIcon(NSString * _Nullable name, CGFloat pt);

/// 这个名字是不是内置图标（带 `@` 前缀且内置表里有这一项）。
/// 判断与取图**同源**：不要在调用点写 `hasPrefix:@"@"` 当判据。
BOOL QPIsBuiltinIcon(NSString * _Nullable name);

/// 人读的名字：内置图标去掉 `@` 前缀（`@bluetooth` ⇒ `bluetooth`）。
/// ⛔ 存进配置时**必须用原值**（带 `@`），只有显示用这个。
NSString *QPIconDisplayName(NSString * _Nullable name);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
