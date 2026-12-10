#import "QPVolumeKeyTrigger.h"
#import "QPConfig.h"
#import "QPPanel.h"
#import <objc/runtime.h>
#import <UIKit/UIKit.h>

// 音量键的原实现。两个键分开存：只装上一把时，另一把必须原样调自己的原实现。
typedef void (*QPVolumeOrigIMP)(id, SEL);

static QPVolumeOrigIMP gQPVolumeOrigUp   = NULL;
static QPVolumeOrigIMP gQPVolumeOrigDown = NULL;

static NSString *gQPVolumeClassName = nil;
static NSString *gQPVolumeUpSelector = nil;
static NSString *gQPVolumeDownSelector = nil;
static BOOL      gQPVolumeInstalled = NO;

#pragma mark - 进程判定

/// 当前是不是设置 App 进程。
/// 用来避免「在装不到刀的进程里念装刀结果」——那种读数恒为否，是死探针。
static BOOL QPVolumeInPreferencesProcess(void) {
    static BOOL inPrefs = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        inPrefs = [[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.apple.Preferences"];
    });
    return inPrefs;
}

#pragma mark - 找类

/// iOS 13+ 是 `SBVolumeControl`；更早叫 `VolumeControl`。
/// 两个都试，是因为真机版本号不能假设 —— 而这个类如果不存在，
/// 整条功能就没入口，必须能在诊断里说清是哪一种。
/// 🔴 写回参数必须显式标 `__strong`：ARC 下 `NSString **` 默认是 `__autoreleasing`，
///    把 `&静态NSString指针` 传进去会报 "passing address of non-local object to
///    __autoreleasing parameter for write-back"（CI 实测）。
static Class QPVolumeFindControlClass(NSString * __strong *nameOut) {
    for (NSString *n in @[@"SBVolumeControl", @"VolumeControl"]) {
        Class c = NSClassFromString(n);
        if (c) {
            if (nameOut) *nameOut = n;
            return c;
        }
    }
    if (nameOut) *nameOut = nil;
    return nil;
}

#pragma mark - 按形状找方法

/// 在**类自身**的方法表里找名字以 prefix 开头、且没有参数的方法。
///
/// 🔴 只扫类自身（`class_copyMethodList` 本来就不含继承），不去沿父类链找：
///    沿链找到的方法属于父类，换它的 IMP 会影响所有子类 —— 那就不是「拦音量键」，
///    是「改了某个基类的一个方法」（铁律 §AQ-3）。
/// 🔴 只收无参版本：带参版本的参数类型无据可查，转发时猜错类型就是崩溃。
static NSString *QPVolumeFindKeySelector(Class cls, NSString *prefix) {
    unsigned int count = 0;
    Method *list = class_copyMethodList(cls, &count);
    NSString *found = nil;
    if (list) {
        for (unsigned int i = 0; i < count; i++) {
            NSString *sel = NSStringFromSelector(method_getName(list[i]));
            if (![sel hasPrefix:prefix]) continue;
            // 参数个数 = 总参数 - self - _cmd
            NSInteger argc = (NSInteger)method_getNumberOfArguments(list[i]) - 2;
            if (argc != 0) continue;
            found = sel;
            break;
        }
        free(list);
    }
    return found;
}

#pragma mark - 新的 IMP

/// 真正的处理。
///
/// 顺序（每一步的位置都有理由）：
///   ① 开关闸门**第一句** —— 关着就把这次按键原样交回系统，连判断都别往下走；
///   ② 面板 toggle 在前、判成败在后 —— toggle 的返回值就是「面板到底动没动」；
///   ③ 只有「面板确实动过」且「没勾选保留音量」时，才吃掉这次音量变化。
///      面板没动（窗口没建起来）时必须放行原实现，否则音量键会变成一个死键。
static void QPVolumeHandle(BOOL isUp, id target, SEL _cmd) {
    QPVolumeOrigIMP orig = isUp ? gQPVolumeOrigUp : gQPVolumeOrigDown;

    if (![QPConfig shared].triggerVolumeKeys) {     // ①
        if (orig) orig(target, _cmd);
        return;
    }

    // 音量上键 ⇒ 面板从右侧长出来，音量下键 ⇒ 从左侧。物理上音量键就在左边，
    // 这样两个键各管一侧，按哪个都能开，不至于「只能按某一个键」。
    QPAnchor anchor = isUp ? QPAnchorRight : QPAnchorLeft;

    // 音量键回调正常落在主线程（SpringBoard 的 HID 事件处理）。
    // 万一不在主线程，就异步回主线程 —— 绝不在后台线程操作窗口和视图。
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [[QPQuickPanel shared] toggleFrom:anchor];
        });
        // 面板动没动拿不到结论，此时保守按配置走：勾了保留音量就放行。
        if ([QPConfig shared].volumeKeyKeepsVolume && orig) orig(target, _cmd);
        return;
    }

    BOOL moved = [[QPQuickPanel shared] toggleFrom:anchor];   // ②
    if (moved && ![QPConfig shared].volumeKeyKeepsVolume) return;   // ③
    if (orig) orig(target, _cmd);
}

static void QPVolumeUpIMP(id target, SEL _cmd) {
    QPVolumeHandle(YES, target, _cmd);
}

static void QPVolumeDownIMP(id target, SEL _cmd) {
    QPVolumeHandle(NO, target, _cmd);
}

#pragma mark - 装刀

/// 换一把。
///
/// 🔴 `class_addMethod` 的返回值决定了原实现从哪里取，这两条路不能混：
///    - add 成功（类自身原本没有这把方法，是从父类继承来的）⇒ 原实现在**父类**，
///      要用 `class_getMethodImplementation`（沿链）拿；
///    - add 失败（类自身有）⇒ 用 `class_replaceMethod` 的返回值，那才是原实现。
///    混了就会把自己的 IMP 当成原实现存起来 ⇒ 一旦回落就是无限递归、当场爆栈。
static BOOL QPVolumeSwizzle(Class cls, NSString *selName, BOOL isUp) {
    if (!selName.length) return NO;
    SEL sel = NSSelectorFromString(selName);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NO;

    IMP newIMP = isUp ? (IMP)QPVolumeUpIMP : (IMP)QPVolumeDownIMP;
    const char *types = method_getTypeEncoding(m);
    IMP inherited = class_getMethodImplementation(cls, sel);   // 沿继承链，可能来自父类

    IMP orig = NULL;
    if (class_addMethod(cls, sel, newIMP, types)) {
        orig = inherited;
    } else {
        orig = class_replaceMethod(cls, sel, newIMP, types);
    }
    if (!orig) return NO;

    if (isUp) gQPVolumeOrigUp = (QPVolumeOrigIMP)orig;
    else      gQPVolumeOrigDown = (QPVolumeOrigIMP)orig;
    return YES;
}

@implementation QPVolumeKeyTrigger

+ (BOOL)install {
    if (gQPVolumeInstalled) return YES;

    Class cls = QPVolumeFindControlClass(&gQPVolumeClassName);
    if (!cls) return NO;

    // 按形状找。前缀取 increase/decrease，限定无参。
    gQPVolumeUpSelector = QPVolumeFindKeySelector(cls, @"increaseVolume");
    gQPVolumeDownSelector = QPVolumeFindKeySelector(cls, @"decreaseVolume");

    BOOL up = QPVolumeSwizzle(cls, gQPVolumeUpSelector, YES);
    BOOL down = QPVolumeSwizzle(cls, gQPVolumeDownSelector, NO);
    gQPVolumeInstalled = (up || down);

    // 装上 / 调用分两行：这里只说「IMP 换上了」，不代表有人按过键。
    QPLog(@"[volume] 装刀 class=%@ up=%@(%d) down=%@(%d) ⇒ %@",
          gQPVolumeClassName,
          gQPVolumeUpSelector ?: @"-", (int)up,
          gQPVolumeDownSelector ?: @"-", (int)down,
          gQPVolumeInstalled ? @"已装上" : @"一把都没装上");
    return gQPVolumeInstalled;
}

+ (BOOL)isInstalled {
    return gQPVolumeInstalled;
}

+ (NSString *)probeText {
    NSMutableArray<NSString *> *lines = [NSMutableArray array];

    NSString *clsName = nil;
    Class cls = QPVolumeFindControlClass(&clsName);
    if (!cls) {
        [lines addObject:@"SBVolumeControl / VolumeControl：两个类都不存在 ⇒ 没有可用入口"];
        return [lines componentsJoinedByString:@"\n"];
    }
    [lines addObject:[NSString stringWithFormat:@"音量控制类：%@", clsName]];

    // 把名字里带 volume 的方法（含参数个数）全列出来。
    // 🔴 这一行是给下一版用的：如果无参版本不存在，真实名字就在这里，
    //    照它适配就行，不用再靠猜。
    unsigned int count = 0;
    Method *list = class_copyMethodList(cls, &count);
    NSMutableArray<NSString *> *volMethods = [NSMutableArray array];
    if (list) {
        for (unsigned int i = 0; i < count; i++) {
            NSString *sel = NSStringFromSelector(method_getName(list[i]));
            if ([sel rangeOfString:@"volume" options:NSCaseInsensitiveSearch].location == NSNotFound) continue;
            NSInteger argc = (NSInteger)method_getNumberOfArguments(list[i]) - 2;
            [volMethods addObject:[NSString stringWithFormat:@"%@ (%ld 参)", sel, (long)argc]];
        }
        free(list);
    }
    [lines addObject:volMethods.count
        ? [NSString stringWithFormat:@"含 volume 的方法 %lu 个：%@",
           (unsigned long)volMethods.count, [volMethods componentsJoinedByString:@"、"]]
        : @"含 volume 的方法：0 个（这个类可能不是音量入口）"];

    [lines addObject:@""];
    [lines addObject:@"装刀结果："];
    [lines addObject:[NSString stringWithFormat:@"  音量上：%@ %@",
                      gQPVolumeUpSelector ?: @"没找到无参方法",
                      gQPVolumeOrigUp ? @"（原实现已留住）" : @"（原实现没留住）"]];
    [lines addObject:[NSString stringWithFormat:@"  音量下：%@ %@",
                      gQPVolumeDownSelector ?: @"没找到无参方法",
                      gQPVolumeOrigDown ? @"（原实现已留住）" : @"（原实现没留住）"]];
    // 🔴 装刀只发生在 SpringBoard 进程（%ctor 在设置 App 里直接 return）。
    //    在设置 App 进程里看这个页面，gQPVolumeInstalled 恒为 NO ——
    //    照直念出来就是「一把都没装上」，那是假事实，不是结论。
    if (QPVolumeInPreferencesProcess()) {
        [lines addObject:@"结论：本页在设置 App 进程里探测，**这个进程不装刀**，故装刀结果不适用；"];
        [lines addObject:@"      上面的类名与方法清单是真的（同一份系统 framework）；"];
        [lines addObject:@"      到面板里打开设置页看这一页，才是 SpringBoard 的事实。"];
    } else {
        [lines addObject:[NSString stringWithFormat:@"结论：%@",
                          gQPVolumeInstalled ? @"已装上（按音量键应能唤出面板）"
                                             : @"一把都没装上 ⇒ 音量键触发在这台系统上不可用"]];
    }
    return [lines componentsJoinedByString:@"\n"];
}

@end
