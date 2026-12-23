#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 面板内设置页。用法：包一层 `UINavigationController` 后 present。
/// 关闭动画开始时调 `onWillDismiss`，视图彻底移除后调 `onFinish`。
@interface QPSettingsViewController : UITableViewController

/// 点「完成」、关闭转场刚起步时回调：面板可趁 modal 滑落的同时淡入。
@property (nonatomic, copy, nullable) void (^onWillDismiss)(void);

/// 关闭完成回调：面板拿它来「刷新 + 收回窗口卡片大小」。
@property (nonatomic, copy, nullable) void (^onFinish)(void);

@end

NS_ASSUME_NONNULL_END
