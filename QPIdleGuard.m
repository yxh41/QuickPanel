#import "QPIdleGuard.h"
#import "QPConfig.h"

#import <objc/runtime.h>
#import <objc/message.h>   // objc_msgSend 显式声明（私有类方法不能在编译期认名字）
#import <UIKit/UIKit.h>
#import <string.h>

/// 断言的 reason。**固定串**：同一 reason 加两次只算一条，松开也必须用同一个串，
/// 写成随机串就会出现「按住了松不开」——空转的断言让屏幕永不自动锁定。
static NSString *const kQPIdleReason = @"com.yxh41.quickpanel.timer.lockscreen";

typedef struct {
    __unsafe_unretained id coord;   // 系统自己的空闲计时协调器（单例，生命周期由 SpringBoard 管）
    SEL addSel; IMP addImp;         // -addIdleTimerDisabledAssertionReason:
    SEL rmSel;  IMP rmImp;          // -removeIdleTimerDisabledAssertionReason:
    BOOL viaUIApp;                  // 退路：UIApplication.idleTimerDisabled
    BOOL probed;
    BOOL held;
} QPIdleAPI;

static QPIdleAPI gQPIdle;

/// 把类型编码压成无数字骨架（和 QPVolumeControl 里同一套思路）：
/// `v24@0:8@16` ⇒ `v@:@`。不压的话各系统版本带的偏移量不同，一条都对不上。
static NSString *QPIdleSkeleton(const char *enc) {
    if (!enc) return @"";
    NSMutableString *out = [NSMutableString string];
    for (const char *p = enc; *p; p++) {
        if (*p >= '0' && *p <= '9') continue;
        if (*p == '+' || *p == '-' || *p == '?') continue;
        [out appendFormat:@"%c", *p];
    }
    return out;
}

/// 挑刀：名字对得上、形状是 `void(NSString *)` 才算 —— 猜错形状硬调就是 SIGSEGV。
static void QPIdlePick(Class cls, id obj, NSArray<NSString *> *names,
                       SEL *outSel, IMP *outImp) {
    for (NSString *nm in names) {
        SEL s = NSSelectorFromString(nm);
        Method m = class_getInstanceMethod(cls, s);
        if (!m) continue;
        NSString *sig = QPIdleSkeleton(method_getTypeEncoding(m));
        if (![sig isEqualToString:@"v@:@"]) continue;   // 只收 void + 一个对象入参
        *outSel = s;
        *outImp = method_getImplementation(m);
        return;
    }
}

static void QPIdleProbe(void) {
    if (gQPIdle.probed) return;
    gQPIdle.probed = YES;

    NSArray<NSString *> *classes = @[ @"SBIdleTimerGlobalCoordinator",
                                      @"SBIdleTimerGlobalStateProvider",
                                      @"SBLockScreenManager" ];
    NSMutableArray<NSString *> *sceneList = [NSMutableArray array];

    NSArray<NSString *> *addNames = @[ @"addIdleTimerDisabledAssertionReason:",
                                       @"addIdleTimerDisableAssertion:" ];
    NSArray<NSString *> *rmNames  = @[ @"removeIdleTimerDisabledAssertionReason:",
                                       @"removeIdleTimerDisableAssertion:" ];

    for (NSString *name in classes) {
        Class cls = NSClassFromString(name);
        if (!cls) {
            [sceneList addObject:[name stringByAppendingString:@"=没这个类"]];
            continue;
        }
        // 只枚举**这几个点名类**（不是全类扫描，那个在构造函数里必崩）。
        // 挑不到刀时，这份清单是唯一能回答「这系统上它叫什么」的东西。
        NSMutableArray<NSString *> *hits = [NSMutableArray array];
        for (Class c = cls; c && c != [NSObject class]; c = class_getSuperclass(c)) {
            unsigned int n = 0;
            Method *list = class_copyMethodList(c, &n);
            for (unsigned int i = 0; list && i < n; i++) {
                NSString *s = NSStringFromSelector(method_getName(list[i]));
                NSRange r = [s rangeOfString:@"idle" options:NSCaseInsensitiveSearch];
                if (r.location == NSNotFound) continue;
                [hits addObject:s];
            }
            if (list) free(list);
        }
        [sceneList addObject:[NSString stringWithFormat:@"%@(%lu)%@", name, (unsigned long)hits.count,
                         hits.count ? [@"：" stringByAppendingString:[hits componentsJoinedByString:@" "]] : @""]];

        if (gQPIdle.addSel) continue;      // 已经挑到了，后面几个类只看清单

        SEL shared = NSSelectorFromString(@"sharedInstance");
        SEL sharedIf = NSSelectorFromString(@"sharedInstanceIfExists");
        id obj = nil;
        if ([cls respondsToSelector:shared]) {
            obj = ((id (*)(id, SEL))objc_msgSend)(cls, shared);
        } else if ([cls respondsToSelector:sharedIf]) {
            obj = ((id (*)(id, SEL))objc_msgSend)(cls, sharedIf);
        }
        if (!obj) continue;

        Class icls = object_getClass(obj);
        QPIdlePick(icls, obj, addNames, &gQPIdle.addSel, &gQPIdle.addImp);
        if (!gQPIdle.addSel) continue;
        QPIdlePick(icls, obj, rmNames, &gQPIdle.rmSel, &gQPIdle.rmImp);
        if (!gQPIdle.rmSel) {
            // 只能加不能撤 = 屏幕永不自动锁定，比不按住更糟 ⇒ 放弃这把刀。
            QPLog(@"[idle] %@ 有 add 没有 remove ⇒ 弃用（否则按住了松不开）", name);
            gQPIdle.addSel = NULL; gQPIdle.addImp = NULL;
            continue;
        }
        gQPIdle.coord = obj;
    }

    if (!gQPIdle.addSel) {
        gQPIdle.viaUIApp = YES;   // 退路。能不能真按住，真机日志会说话。
    }
    QPLog(@"[idle] 选刀 add=%@ remove=%@ ⇒ %@",
          gQPIdle.addSel ? NSStringFromSelector(gQPIdle.addSel) : @"(没挑到)",
          gQPIdle.rmSel ? NSStringFromSelector(gQPIdle.rmSel) : @"(没挑到)",
          gQPIdle.addSel ? @"可用" : @"退到 UIApplication.idleTimerDisabled");
    QPLog(@"[idle] sceneList %@", [sceneList componentsJoinedByString:@" | "]);
}

BOOL QPIdleGuardIsHeld(void) {
    return gQPIdle.held;
}

BOOL QPIdleGuardHold(NSString *why) {
    QPIdleProbe();
    if (gQPIdle.held) return YES;      // 幂等：设定两次不该攒两条断言

    if (gQPIdle.addSel && gQPIdle.addImp && gQPIdle.coord) {
        ((void (*)(id, SEL, id))objc_msgSend)(gQPIdle.coord, gQPIdle.addSel, kQPIdleReason);
        gQPIdle.held = YES;
        QPLog(@"[idle] %@ ⇒ 已按住自动锁定（%@）", why, NSStringFromSelector(gQPIdle.addSel));
        return YES;
    }
    if (gQPIdle.viaUIApp) {
        [UIApplication sharedApplication].idleTimerDisabled = YES;
        gQPIdle.held = YES;
        QPLog(@"[idle] %@ ⇒ 按住自动锁定（退路 UIApplication.idleTimerDisabled）", why);
        return YES;
    }
    QPLog(@"[idle] %@ ⇒ **没刀可按住自动锁定**，自动锁定可能先到（见上面sceneList那行）", why);
    return NO;
}

void QPIdleGuardRelease(NSString *why) {
    if (!gQPIdle.held) return;
    gQPIdle.held = NO;

    if (gQPIdle.rmSel && gQPIdle.rmImp && gQPIdle.coord) {
        ((void (*)(id, SEL, id))objc_msgSend)(gQPIdle.coord, gQPIdle.rmSel, kQPIdleReason);
        QPLog(@"[idle] %@ ⇒ 已松开自动锁定（%@）", why, NSStringFromSelector(gQPIdle.rmSel));
        return;
    }
    if (gQPIdle.viaUIApp) {
        [UIApplication sharedApplication].idleTimerDisabled = NO;
        QPLog(@"[idle] %@ ⇒ 已松开自动锁定（退路）", why);
    }
}
