#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 内建音量键触发：按音量键唤出面板，**不改变音量**。
///
/// 🔴 为什么不硬编码方法名：iOS 13+ 的音量入口在 `SBVolumeControl`
///    （`+sharedInstance` / `-increaseVolume` / `-decreaseVolume`，见 theos/headers），
///    但这类接口在版本之间改过名（带 `ForReason:` 后缀那种）。写死整名的话，
///    名字一变整条功能**静默死掉** —— 而且表现出来跟「开关没开」一模一样。
///    所以这里按**形状**找：名字以 increase/decrease 开头、参数不超过一个。
///
/// 🔴 为什么只认无参版本：带参版本的参数类型（整数 / 对象 / 枚举）在头文件之外无据可查，
///    转发时猜错类型就是一次崩溃。找不到无参版本时**宁可不装**，把真实方法名
///    交给设置页诊断显示 —— 下一版照着真名适配，比崩一次便宜。
@interface QPVolumeKeyTrigger : NSObject

/// 装刀。返回 YES 表示两把（或其中一把）真的换上了。
/// 在 %ctor 里调一次；重复调用无副作用。
+ (BOOL)install;

/// 装上了没有。注意它只说明「IMP 换上了」，**不等于有人按过音量键**。
+ (BOOL)isInstalled;

/// 给设置页诊断用：找到哪个类、哪些方法、装的是哪把、原实现有没有留住。
+ (NSString *)probeText;

@end

NS_ASSUME_NONNULL_END
