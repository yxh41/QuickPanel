#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 面板内设置页。用法：包一层 `UINavigationController` 后 present。
/// 关闭时调 `onFinish` —— 面板拿它来「刷新 + 用新档位重放一次弹出手感」。
@interface QPSettingsViewController : UITableViewController

@property (nonatomic, copy, nullable) void (^onFinish)(void);

@end

NS_ASSUME_NONNULL_END
