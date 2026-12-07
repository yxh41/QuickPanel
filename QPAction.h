#import <Foundation/Foundation.h>
#import "QPConfig.h"

NS_ASSUME_NONNULL_BEGIN

@interface QPAction : NSObject

/// 只有不可逆的动作才要二次确认（重启桌面）。锁屏/手电筒都是可逆的，不弹。
+ (BOOL)needsConfirmForButton:(QPButton *)b;

/// 执行。返回值只表示「有没有把调用发出去」，不代表 App 真的开了 —— 后者不做兜底承诺。
+ (BOOL)performButton:(QPButton *)b;

@end

NS_ASSUME_NONNULL_END
