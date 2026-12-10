#import <UIKit/UIKit.h>
#import "QPConfig.h"

NS_ASSUME_NONNULL_BEGIN

/// 面板从哪一侧长出来。同时决定**排布方向**：
///   - top / bottom ⇒ 横排（宽卡片，用 `columns`）
///   - left / right ⇒ 竖排（窄卡片，用 `sideColumns`）
typedef NS_ENUM(NSInteger, QPAnchor) {
    QPAnchorAuto = -1,     // 不指定：交给配置（anchorMode），配置也是 auto 就落到 bottom
    QPAnchorBottom = 0,    // Home 条那一侧
    QPAnchorTop,           // 状态栏那一侧
    QPAnchorLeft,          // 左侧（音量键在这一侧）
    QPAnchorRight,
};

/// 面板的唯一入口。触发器只调它，不自己造窗口 ——
/// 两处各造一个窗口 = 两套状态，迟早出现「关了还在 / 开了没显示」。
@interface QPQuickPanel : NSObject
+ (instancetype)shared;
@property (nonatomic, readonly, getter=isOpen) BOOL open;

/// 返回 YES 表示面板确实展示出来了（窗口拿到了）。
/// 返回 NO 说明窗口都没建起来 —— 这种情况必须留日志，否则表现出来就是「点了没反应」。
- (BOOL)show;

/// 刚从顶部锚点弹出后的短时抑制窗口：状态栏下拉有两条 recognizer
/// （statusBarPull / indirectStatusBarPull），只拦其中一条，控制中心照样从另一条弹出来。
/// 🔴 闸门用「刚从 top 弹出」这个事实，不用 triggerStatusBar 配置开关：
///    Actra 单干时那个开关是关的，拿配置当闸门会把 Actra 触发的那条路漏掉。
+ (BOOL)isSuppressingControlCenter;

/// 从指定侧弹出。传 `QPAnchorAuto` 等于走配置里的默认位置。
- (void)hide;
- (BOOL)toggle;

/// 从指定侧弹出（`QPAnchorAuto` = 按配置）。
- (BOOL)showFrom:(QPAnchor)anchor;

/// 开/关切换，并指定**从哪一侧**开（音量键走这条：上下键落在左右两侧）。
/// 🔴 必须有这个单一出口：调用方自己去读 isOpen 再决定 show/hide，等于把
///    「展开中/收起中」这两个中间态各实现一遍 —— 动画期间连按两下就会两套状态打架。
- (BOOL)toggleFrom:(QPAnchor)anchor;
@end

NS_ASSUME_NONNULL_END
