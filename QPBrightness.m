#import "QPBrightness.h"
#import "QPConfig.h"

#import <objc/runtime.h>
#import <objc/message.h>   // objc_msgSend 显式声明（新 .m 必带，踩过一次）
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <math.h>

#pragma mark - 类型编码 → 骨架

static NSString *QPBrightSkeleton(const char *enc) {
    if (!enc) return @"";
    NSMutableString *out = [NSMutableString string];
    for (const char *p = enc; *p; p++) {
        if (*p >= '0' && *p <= '9') continue;
        if (*p == '+' || *p == '-' || *p == '?') continue;
        [out appendFormat:@"%c", *p];
    }
    return out;
}

#pragma mark - BackBoardServices 符号（dlsym，不链接 framework）

typedef float (*QPBKSGetFn)(void);
typedef void  (*QPBKSSetFn)(float, int);
typedef void *(*QPBKSTxnCreateFn)(CFAllocatorRef);

static QPBKSGetFn       gBKSGet = NULL;
static QPBKSSetFn       gBKSSet = NULL;
static QPBKSTxnCreateFn gBKSTxn = NULL;
static BOOL             gBKSProbed = NO;

static void QPBKSDlsym(void *h) {
    if (!h) return;
    if (!gBKSGet) gBKSGet = (QPBKSGetFn)dlsym(h, "BKSDisplayBrightnessGetCurrent");
    if (!gBKSSet) gBKSSet = (QPBKSSetFn)dlsym(h, "BKSDisplayBrightnessSet");
    if (!gBKSTxn) gBKSTxn = (QPBKSTxnCreateFn)dlsym(h, "BKSDisplayBrightnessTransactionCreate");
}

static void QPBKSProbe(void) {
    if (gBKSProbed) return;
    gBKSProbed = YES;
    // 先试全局（roothide 下库可能已加载），没有的符号再 dlopen 补一次。
    QPBKSDlsym(RTLD_DEFAULT);
    if (!gBKSGet || !gBKSSet || !gBKSTxn) {
        QPBKSDlsym(dlopen("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices",
                          RTLD_LAZY));
    }
}

#pragma mark - SBBrightnessController 选刀

typedef struct {
    __unsafe_unretained id ctl;
    SEL setSel; IMP setImp;
    BOOL viaShowHUD;      // _setBrightnessLevel:showHUD: 两参版
    SEL getSel; IMP getImp;
    BOOL probed;
    BOOL available;
} QPBrightAPI;
static QPBrightAPI gBright;

static void QPBrightProbe(void) {
    if (gBright.probed) return;
    gBright.probed = YES;
    QPBKSProbe();

    Class cls = objc_getClass("SBBrightnessController");
    if (!cls || ![cls respondsToSelector:NSSelectorFromString(@"sharedBrightnessController")]) {
        QPLog(@"[bright] 没有 SBBrightnessController/sharedBrightnessController ⇒ 只用 BKS 符号");
    } else {
        id ctl = ((id (*)(id, SEL))objc_msgSend)((id)cls, NSSelectorFromString(@"sharedBrightnessController"));
        gBright.ctl = ctl;
        if (ctl) {
            // 写刀：setBrightnessLevel:(float) 骨架 v@:f
            Method m = class_getInstanceMethod(object_getClass(ctl), NSSelectorFromString(@"setBrightnessLevel:"));
            if (m && [QPBrightSkeleton(method_getTypeEncoding(m)) isEqualToString:@"v@:f"]) {
                gBright.setSel = method_getName(m);
                gBright.setImp = method_getImplementation(m);
            } else {
                // 退路：_setBrightnessLevel:showHUD:(float, BOOL) 骨架 v@:fB / v@:fc
                Method m2 = class_getInstanceMethod(object_getClass(ctl),
                                                    NSSelectorFromString(@"_setBrightnessLevel:showHUD:"));
                if (m2) {
                    NSString *sig = QPBrightSkeleton(method_getTypeEncoding(m2));
                    if ([sig isEqualToString:@"v@:fB"] || [sig isEqualToString:@"v@:fc"]) {
                        gBright.setSel = method_getName(m2);
                        gBright.setImp = method_getImplementation(m2);
                        gBright.viaShowHUD = YES;
                    }
                }
            }
        }
    }
    gBright.available = (gBright.setSel != NULL) || (gBKSSet != NULL);
    QPLog(@"[bright] 选刀 set=%@%@ | BKS get=%@ set=%@ txn=%@ ⇒ %@",
          gBright.setSel ? NSStringFromSelector(gBright.setSel) : @"(没挑到)",
          gBright.viaShowHUD ? @"(showHUD:NO)" : @"",
          gBKSGet ? @"有" : @"无", gBKSSet ? @"有" : @"无", gBKSTxn ? @"有" : @"无",
          gBright.available ? @"可用" : @"不可用");
}

void QPBrightnessLogOnce(void) { QPBrightProbe(); }

float QPBrightnessGet(void) {
    QPBrightProbe();
    // BKS 是真值源（SpringBoard 自己的读数），UIScreen 只作最后退路。
    if (gBKSGet) {
        float v = gBKSGet();
        if (isfinite(v) && v >= 0.0f && v <= 1.0f) return v;
    }
    float u = [UIScreen mainScreen].brightness;
    if (isfinite(u) && u >= 0.0f && u <= 1.0f) return u;
    return -1.0f;
}

BOOL QPBrightnessSet(float v) {
    QPBrightProbe();
    if (!isfinite(v)) return NO;
    v = MAX(0.0f, MIN(1.0f, v));

    // 🔴 0.1.15：照 ReachDeck 源码（用户自己的插件，yxh41/ReachDeck RBQuickControlsCard.m
    //    `rbq_brightnessSet`）**逐字对齐**：SBBrightnessController 挑到就用它，
    //    然后 **BKS 照样写一遍**（`BKSDisplayBrightnessSet(v,1)` 包在 transaction 里），
    //    最后 UIScreen 兜底。0.1.13 改成「controller 挑到就不写 BKS」是错的：
    //    0.1.14 的 `BKSDisplayBrightnessTransactionSet` 更是我自己猜的，ReachDeck 根本没有。
    //    真正手感差别在**写频**：ReachDeck 每次 ValueChanged 都写（见 QPVolumePanel.m），
    //    我们的 80ms 节流才是「一顿一顿」的根因（见下面的 0.1.15 注释）。
    BOOL sent = NO;
    if (gBright.setSel && gBright.setImp && gBright.ctl) {
        if (gBright.viaShowHUD) {
            ((void (*)(id, SEL, float, BOOL))objc_msgSend)(gBright.ctl, gBright.setSel, v, NO);
        } else {
            ((void (*)(id, SEL, float))objc_msgSend)(gBright.ctl, gBright.setSel, v);
        }
        sent = YES;
    }
    if (gBKSSet) {
        void *txn = gBKSTxn ? gBKSTxn(kCFAllocatorDefault) : NULL;
        gBKSSet(v, 1);
        if (txn) CFRelease((CFTypeRef)txn);
        sent = YES;
    }
    if (!sent) {
        [UIScreen mainScreen].brightness = v;
        sent = YES;   // 这条在 SpringBoard 里多半无效，但至少不是"什么都没做"
    }
    return sent;
}
