#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 定时锁屏期间「按住系统的自动锁定」。
///
/// 用户要的语义：**有倒计时就按倒计时锁，没有就按系统设置的自动锁定锁**。
/// 也就是说倒计时期间自动锁定必须被压住 —— 否则自动锁定先到（它常常短得多），
/// 倒计时那一下就成了"对着已锁屏再按一次电源键"，只会**把屏幕点亮**。
///
/// 🔴 返回 YES 只代表「按住这件事发出去了 / 已有一条断言」，
///    不代表系统一定不锁 —— 真实的判定只能看计时器到点那一刻有没有被提前锁掉。
BOOL QPIdleGuardHold(NSString *why);

/// 解除按住（到点、取消、respring 接回时都要调用）。
void QPIdleGuardRelease(NSString *why);

/// 现在是不是按着（本条进程内）。
BOOL QPIdleGuardIsHeld(void);

NS_ASSUME_NONNULL_END
