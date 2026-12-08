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

/// 从指定侧弹出。传 `QPAnchorAuto` 等于走配置里的默认位置。
- (void)hide;
- (BOOL)toggle;

/// 从指定侧弹出（`QPAnchorAuto` = 按配置）。
- (BOOL)showFrom:(QPAnchor)anchor;
@end

NS_ASSUME_NONNULL_END
