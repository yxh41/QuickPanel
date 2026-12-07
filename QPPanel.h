#import <UIKit/UIKit.h>
#import "QPConfig.h"

NS_ASSUME_NONNULL_BEGIN

/// 面板的唯一入口。触发器只调它，不自己造窗口 ——
/// 两处各造一个窗口 = 两套状态，迟早出现「关了还在 / 开了没显示」。
@interface QPQuickPanel : NSObject
+ (instancetype)shared;
@property (nonatomic, readonly, getter=isOpen) BOOL open;

/// 返回 YES 表示面板确实展示出来了（窗口拿到了）。
/// 返回 NO 说明窗口都没建起来 —— 这种情况必须留日志，否则表现出来就是「点了没反应」。
- (BOOL)show;
- (void)hide;
- (BOOL)toggle;
@end

NS_ASSUME_NONNULL_END
