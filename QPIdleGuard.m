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
    SEL acquireSel; IMP acquireImp; // -acquireIdleTimerDisableAssertionForReason: ⇒ id（断言对象）
    SEL resetSel;   IMP resetImp;   // -resetIdleTimer / -resetIdleTimerForReason:
    BOOL resetWithReason;
    __strong id assertion;          // acquire 返回的断言对象：持有 = 按住，释放 = 松开
    NSTimer *keepAlive;             // reset 退路用的 2Hz timer
    BOOL viaUIApp;                  // 最后退路（SpringBoard 里很可能无效，如实标注）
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
static void QPIdlePick(Class cls, NSArray<NSString *> *names,
                       NSString *wantSig, SEL *outSel, IMP *outImp) {
    for (NSString *nm in names) {
        SEL s = NSSelectorFromString(nm);
        Method m = class_getInstanceMethod(cls, s);
        if (!m) continue;
        NSString *sig = QPIdleSkeleton(method_getTypeEncoding(m));
        if (![sig isEqualToString:wantSig]) continue;   // 骨架不符就不认，绝不硬调
        *outSel = s;
        *outImp = method_getImplementation(m);
        return;
    }
}

/// 找单例：不同 iOS 版本挂的方法名不一样，几个都试。
static id QPIdleSingleton(Class cls) {
    if (!cls) return nil;
    for (NSString *nm in @[ @"sharedInstance", @"sharedInstanceIfExists", @"sharedCoordinator" ]) {
        SEL s = NSSelectorFromString(nm);
        if ([cls respondsToSelector:s]) {
            return ((id (*)(id, SEL))objc_msgSend)((id)cls, s);
        }
    }
    return nil;
}

static void QPIdleProbe(void) {
    if (gQPIdle.probed) return;
    gQPIdle.probed = YES;

    NSArray<NSString *> *classes = @[ @"SBIdleTimerGlobalCoordinator",
                                      @"SBIdleTimerGlobalStateProvider",
                                      @"SBLockScreenManager" ];
    NSMutableArray<NSString *> *sceneList = [NSMutableArray array];

    for (NSString *name in classes) {
        Class cls = NSClassFromString(name);
        if (!cls) {
            [sceneList addObject:[name stringByAppendingString:@"=没这个类"]];
            continue;
        }
        // 只枚举**这几个点名类**（不是全类扫描，那个在构造函数里必崩）。
        // 🔴 这版连**类型骨架**一起打：上一版只打了方法名，结果挑了真机上不存在的
        //    addIdleTimerDisabledAssertionReason:，退到 UIApplication.idleTimerDisabled
        //    （在 SpringBoard 里压不住自动锁定）。挑不到刀时这份带骨架的清单是唯一线索。
        NSMutableArray<NSString *> *hits = [NSMutableArray array];
        for (Class c = cls; c && c != [NSObject class]; c = class_getSuperclass(c)) {
            unsigned int n = 0;
            Method *list = class_copyMethodList(c, &n);
            for (unsigned int i = 0; list && i < n; i++) {
                NSString *s = NSStringFromSelector(method_getName(list[i]));
                NSRange r = [s rangeOfString:@"idle" options:NSCaseInsensitiveSearch];
                if (r.location == NSNotFound) continue;
                [hits addObject:[NSString stringWithFormat:@"%@[%@]", s,
                                 QPIdleSkeleton(method_getTypeEncoding(list[i]))]];
            }
            if (list) free(list);
        }
        [sceneList addObject:[NSString stringWithFormat:@"%@(%lu)%@", name, (unsigned long)hits.count,
                         hits.count ? [@"：" stringByAppendingString:[hits componentsJoinedByString:@" "]] : @""]];

        if (gQPIdle.acquireSel || gQPIdle.resetSel) continue;   // 已挑到，后面几个类只看清单

        id obj = QPIdleSingleton(cls);
        if (!obj) continue;
        Class icls = object_getClass(obj);

        // 首选 acquire：真机上（0.0.94 日志）真实存在的是
        //   acquireIdleTimerDisableAssertionForReason:
        // 而不是我上一版猜的 addIdleTimerDisabledAssertionReason:。
        // 🔴 只收返回 id 的形状（@@:@）：返回值是断言对象，持有=按住，松开=释放。
        //    如果某版本返回 void（v@:@），那多半没有配对的解除 ⇒ 弃用，
        //    否则一按住就再也不自动锁定，比不按住更糟。
        QPIdlePick(icls, @[ @"acquireIdleTimerDisableAssertionForReason:",
                            @"acquireIdleTimerDisableAssertionReason:" ],
                   @"@@:@", &gQPIdle.acquireSel, &gQPIdle.acquireImp);
        if (gQPIdle.acquireSel) {
            gQPIdle.coord = obj;
            continue;
        }

        // 退路：周期性 reset 空闲计时器。这条**天然松手即恢复**——
        // 一旦停掉 reset，系统的自动锁定照常按用户设置走，
        // 不会像断言那样"按住了松不开"。调错了最多没效果，不会把屏幕卡成永不锁。
        QPIdlePick(icls, @[ @"resetIdleTimerForReason:" ], @"v@:@",
                   &gQPIdle.resetSel, &gQPIdle.resetImp);
        if (gQPIdle.resetSel) {
            gQPIdle.resetWithReason = YES;
            gQPIdle.coord = obj;
        } else {
            QPIdlePick(icls, @[ @"resetIdleTimer" ], @"v@:",
                       &gQPIdle.resetSel, &gQPIdle.resetImp);
            if (gQPIdle.resetSel) gQPIdle.coord = obj;
        }
    }

    if (!gQPIdle.acquireSel && !gQPIdle.resetSel) {
        // 🔴 不再假装 UIApplication.idleTimerDisabled 有效：真机日志已经证过它在
        //    SpringBoard 里压不住。如实留痕，让"自动锁定先到"这件事在日志里说得清。
        gQPIdle.viaUIApp = YES;
    }
    QPLog(@"[idle] 选刀 acquire=%@ reset=%@%@ ⇒ %@",
          gQPIdle.acquireSel ? NSStringFromSelector(gQPIdle.acquireSel) : @"(没挑到)",
          gQPIdle.resetSel ? NSStringFromSelector(gQPIdle.resetSel) : @"(没挑到)",
          gQPIdle.resetWithReason ? @"(带 reason)" : @"",
          gQPIdle.acquireSel ? @"断言（持有/释放）" :
          (gQPIdle.resetSel ? @"周期 reset（松手即恢复）" : @"只有 UIApplication 弱退路（SpringBoard 里多半无效）"));
    QPLog(@"[idle] sceneList %@", [sceneList componentsJoinedByString:@" | "]);
}

/// 松手：把断言对象释放掉 / 停掉 reset 心跳。
static void QPIdleStop(void) {
    if (gQPIdle.assertion) {
        // 断言对象常见两类解除方式：显式 -invalidate，或 dealloc 自动解除。
        // 两个都做：有 invalidate 就调，然后置 nil 让 ARC 释放。
        SEL inv = NSSelectorFromString(@"invalidate");
        if ([gQPIdle.assertion respondsToSelector:inv]) {
            ((void (*)(id, SEL))objc_msgSend)(gQPIdle.assertion, inv);
        }
        gQPIdle.assertion = nil;
    }
    if (gQPIdle.keepAlive) {
        [gQPIdle.keepAlive invalidate];
        gQPIdle.keepAlive = nil;
    }
}

BOOL QPIdleGuardIsHeld(void) {
    return gQPIdle.held;
}

BOOL QPIdleGuardHold(NSString *why) {
    QPIdleProbe();
    if (gQPIdle.held) return YES;      // 幂等：设定两次不该攒两条断言

    if (gQPIdle.acquireSel && gQPIdle.acquireImp && gQPIdle.coord) {
        id a = ((id (*)(id, SEL, id))objc_msgSend)(gQPIdle.coord, gQPIdle.acquireSel, kQPIdleReason);
        if (a) {
            gQPIdle.assertion = a;
            gQPIdle.held = YES;
            QPLog(@"[idle] %@ ⇒ 已按住自动锁定（断言 %@）", why, NSStringFromSelector(gQPIdle.acquireSel));
            return YES;
        }
        QPLog(@"[idle] %@ ⇒ acquire 返回 nil，改走周期 reset", why);
    }

    if (gQPIdle.resetSel && gQPIdle.resetImp && gQPIdle.coord) {
        gQPIdle.held = YES;
        __weak id coord = gQPIdle.coord;
        SEL sel = gQPIdle.resetSel;
        IMP imp = gQPIdle.resetImp;
        BOOL withReason = gQPIdle.resetWithReason;
        NSString *reason = kQPIdleReason;
        gQPIdle.keepAlive = [NSTimer timerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *t) {
            id c = coord;
            if (!c) return;
            if (withReason) {
                ((void (*)(id, SEL, id))objc_msgSend)(c, sel, reason);
            } else {
                ((void (*)(id, SEL))objc_msgSend)(c, sel);
            }
        }];
        [[NSRunLoop mainRunLoop] addTimer:gQPIdle.keepAlive forMode:NSRunLoopCommonModes];
        QPLog(@"[idle] %@ ⇒ 已按住自动锁定（周期 %@，2 秒一次）", why, NSStringFromSelector(sel));
        return YES;
    }

    if (gQPIdle.viaUIApp) {
        [UIApplication sharedApplication].idleTimerDisabled = YES;
        gQPIdle.held = YES;
        QPLog(@"[idle] %@ ⇒ 只有 UIApplication.idleTimerDisabled 弱退路（SpringBoard 里多半无效，"
              @"自动锁定可能先到）", why);
        return YES;
    }
    QPLog(@"[idle] %@ ⇒ **没刀可按住自动锁定**（见上面 sceneList 带骨架那行）", why);
    return NO;
}

void QPIdleGuardRelease(NSString *why) {
    if (!gQPIdle.held) return;
    gQPIdle.held = NO;

    if (gQPIdle.assertion || gQPIdle.keepAlive) {
        QPIdleStop();
        QPLog(@"[idle] %@ ⇒ 已松开自动锁定", why);
        return;
    }
    if (gQPIdle.viaUIApp) {
        [UIApplication sharedApplication].idleTimerDisabled = NO;
        QPLog(@"[idle] %@ ⇒ 已松开（弱退路）", why);
    }
}
