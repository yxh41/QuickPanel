#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 屏幕亮度读写（0.0~1.0），走 SpringBoard 自己的亮度路径。
///
/// 🔴 在 SpringBoard 进程里 `[UIScreen mainScreen].brightness = x` 写了没用
///    （用户自己的 ReachDeck 插件 iOS 16 真机验证过：条动了，屏没变）。
///    真刀是 SBBrightnessController 的 setBrightnessLevel:，
///    退路是 BackBoardServices 的 BKSDisplayBrightnessSet + transaction。
/// 读不到返回 -1（不拿 0 假装"最暗"）。
float QPBrightnessGet(void);

/// 返回 YES 只代表写出去了；真结果靠 `QPBrightnessGet` 回读比对。
BOOL QPBrightnessSet(float v);

/// 每进程一次把挑到的刀打进日志（选刀失败时靠它定位）。
void QPBrightnessLogOnce(void);

NS_ASSUME_NONNULL_END
