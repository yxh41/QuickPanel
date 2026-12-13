#import <UIKit/UIKit.h>
#import "QPVolumeControl.h"

NS_ASSUME_NONNULL_BEGIN

/// 音量面板的**内容高度**（不含卡片顶部返回条）。
/// 🔴 卡片高度、是否可滚、面板自身高度三处都从这里取，各写一个数就会出现
///    「卡片按 300 算、内容只有 260」那种下方留一条空白的现象。
extern const CGFloat QPVolumePanelHeight;

/// 一张竖三格的音量盘。自己读系统、自己写系统 —— 不经过任何中间模型，
/// 因此不存在「模型和真实音量不一致」这一类 bug（面板一打开就开始"说谎"）。
@interface QPVolumePanelView : UIView

/// 从系统读一次三个通道的真实值并刷新。面板每次出现都调（用户可能在别处改过）。
- (void)reloadFromSystem;

/// 开始听外部音量变化（幂等）。进音量面板时调 —— 用户在面板外按音量键，
/// 再打开面板时滑块必须是新值，而**进来那一刻**的读数由 `reloadFromSystem` 负责。
- (void)startObserving;

/// 面板离场时调：不解除会一直收着音量键的通知，下次开面板前滑块会被推来推去。
- (void)stopObserving;

@end

NS_ASSUME_NONNULL_END
