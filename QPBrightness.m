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
/// 🔴 0.1.14：CC/ReachDeck 那种「持续滑动不闪」靠的是带 duration 的 transaction，
///    不是 `BKSDisplayBrightnessSet(v, 1)` 那种瞬间写（每 80ms 打断一次过渡 ⇒ 轻微闪）。
typedef void (*QPBKSTxnSetFn)(void *, float, double);

static QPBKSGetFn       gBKSGet = NULL;
static QPBKSSetFn       gBKSSet = NULL;
static QPBKSTxnCreateFn gBKSTxn = NULL;
static QPBKSTxnSetFn    gBKSTxnSet = NULL;
static BOOL             gBKSProbed = NO;

static void QPBKSDlsym(void *h) {
    if (!h) return;
    if (!gBKSGet)    gBKSGet    = (QPBKSGetFn)dlsym(h, "BKSDisplayBrightnessGetCurrent");
    if (!gBKSSet)    gBKSSet    = (QPBKSSetFn)dlsym(h, "BKSDisplayBrightnessSet");
    if (!gBKSTxn)    gBKSTxn    = (QPBKSTxnCreateFn)dlsym(h, "BKSDisplayBrightnessTransactionCreate");
    if (!gBKSTxnSet) gBKSTxnSet = (QPBKSTxnSetFn)dlsym(h, "BKSDisplayBrightnessTransactionSet");
}

static void QPBKSProbe(void) {
    if (gBKSProbed) return;
    gBKSProbed = YES;
    // 先试全局（roothide 下库可能已加载），没有的符号再 dlopen 补一次。
    QPBKSDlsym(RTLD_DEFAULT);
    if (!gBKSGet || !gBKSSet || !gBKSTxn || !gBKSTxnSet) {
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
    QPLog(@"[bright] 选刀 set=%@%@ | BKS get=%@ set=%@ txn=%@/%@ ⇒ %@",
          gBright.setSel ? NSStringFromSelector(gBright.setSel) : @"(没挑到)",
          gBright.viaShowHUD ? @"(showHUD:NO)" : @"",
          gBKSGet ? @"有" : @"无", gBKSSet ? @"有" : @"无",
          gBKSTxn ? @"有" : @"无", gBKSTxnSet ? @"有" : @"无",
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

    // 🔴 0.1.13：亮度**只走一条写口**。0.1.12 及以前是「SBBrightnessController 写完再让 BKS
    //    写一遍」——用户「调亮度老是有轻微闪烁，控制中心就很好」。控制中心不会同时喂两条
    //    display transaction；我们双写等于每次 80ms 节流都把亮度过渡打断一次 ⇒ 轻微闪。
    //    ⇒ 挑到 SBBrightnessController 就不再写 BKS；只有没挑到时才退到 BKS / UIScreen。
    BOOL sent = NO;
    if (gBright.setSel && gBright.setImp && gBright.ctl) {
        if (gBright.viaShowHUD) {
            ((void (*)(id, SEL, float, BOOL))objc_msgSend)(gBright.ctl, gBright.setSel, v, NO);
        } else {
            ((void (*)(id, SEL, float))objc_msgSend)(gBright.ctl, gBright.setSel, v);
        }
        sent = YES;
    } else if (gBKSSet) {
        // 🔴 0.1.14：qp(4).log 实证这台机器**没有** SBBrightnessController，0.1.13 的
        //    "挑到 controller 就不写 BKS"在这台机器上等于没改（仍走 BKS）。
        //    真正手感差别在写法：`BKSDisplayBrightnessSet(v,1)` 是瞬间写，CC 每一帧都把
        //    之前的过渡打断 ⇒ 缓慢滑动一顿一顿。改用 CC 同类的 transaction + duration，
        //    让亮度在 0.15s 内平滑跟上手指；符号不在时退回瞬间写，绝不崩。
        if (gBKSTxn && gBKSTxnSet) {
            void *txn = gBKSTxn(kCFAllocatorDefault);
            if (txn) {
                gBKSTxnSet(txn, v, 0.15);
                CFRelease((CFTypeRef)txn);
            } else {
                gBKSSet(v, 1);
            }
        } else {
            gBKSSet(v, 1);
        }
        sent = YES;
    } else {
        [UIScreen mainScreen].brightness = v;
        sent = YES;   // 这条在 SpringBoard 里多半无效，但至少不是"什么都没做"
    }
    return sent;
}
