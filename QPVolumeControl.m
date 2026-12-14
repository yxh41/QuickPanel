#import "QPVolumeControl.h"
#import "QPConfig.h"

#import <objc/runtime.h>
#import <objc/message.h>   // objc_msgSend 显式声明（私有类方法不能在编译期认名字）
#import <dlfcn.h>
#import <math.h>

#pragma mark - 通道 → 系统 category

/// 面板上三条滑块对应系统的三个 volume category。
/// 🔴 这三个字符串是 `AVSystemController` 的入参，**不是**显示名，不能翻译、不能拼装：
///    `Audio/Video` 带斜杠，`Ringtone`/`Alarm` 是驼峰单词。
static NSString *QPCategoryFor(QPVolumeChannel c) {
    switch (c) {
        case QPVolumeChannelRingtone: return @"Ringtone";
        case QPVolumeChannelAlarm:    return @"Alarm";
        default:                      return @"Audio/Video";
    }
}

/// 反向：通知里的 category 字符串 → 我们的通道。认不出来返回 -1（**不默认成媒体**，
/// 否则别的通道变化会把媒体那条滑块推走）。
static NSInteger QPChannelForCategory(NSString *cat) {
    if (![cat isKindOfClass:[NSString class]]) return -1;
    if ([cat isEqualToString:@"Audio/Video"]) return QPVolumeChannelMedia;
    if ([cat isEqualToString:@"Ringtone"])    return QPVolumeChannelRingtone;
    if ([cat isEqualToString:@"Alarm"])       return QPVolumeChannelAlarm;
    return -1;
}

NSString *QPVolumeChannelTitle(QPVolumeChannel c) {
    switch (c) {
        case QPVolumeChannelRingtone: return @"铃声";
        case QPVolumeChannelAlarm:    return @"闹钟";
        default:                      return @"音量";
    }
}

#pragma mark - 类型编码：压成骨架再比

/// 把 `method_getTypeEncoding` 压成**无数字骨架**：`B24@0:8f16@20` ⇒ `B@:f@`。
///
/// 🔴 为什么必须压：不同系统 / 不同 ABI 下同一把方法的编码带不带参数偏移量是不一样的。
///    直接字符串相等会在新系统上全不匹配 ⇒ 一把刀都挑不到，而症状是「滑块拖不动」，
///    看起来像我们自己写错了。
static NSString *QPSigSkeleton(const char *enc) {
    if (!enc) return nil;
    NSMutableString *out = [NSMutableString string];
    for (const char *p = enc; *p; p++) {
        if (*p >= '0' && *p <= '9') continue;      // 偏移量
        if (*p == '+' || *p == '-' || *p == '?') continue;
        [out appendFormat:@"%c", *p];
    }
    // `^f` 里的 `^` 后面跟的是被指类型，保留原样即可。
    return out;
}

#pragma mark - 选刀（每进程一次）

typedef void  (*QPSetFn)(id, SEL, float, id);
typedef BOOL  (*QPGetOutFn)(id, SEL, float *, id);   // -getVolume:forCategory: 这类
typedef float (*QPGetFloatFn)(id, SEL, id);          // -volumeForCategory: 这类

typedef NS_ENUM(NSInteger, QPGetKind) {
    QPGetKindNone = 0,
    QPGetKindOutParam,      // 返回值是否是 float*
    QPGetKindFloatReturn,   // 直接返回 float
};

typedef struct {
    SEL          setter;
    IMP          setImp;
    SEL          getter;
    IMP          getImp;
    QPGetKind    getKind;
    BOOL         available;
    BOOL         probed;
} QPVolumeAPI;

static QPVolumeAPI gQPVol;

/// 已知名字按优先级排在前面：名字对得上就**先用它**，只有当它不存在（版本改名）才靠编码兜。
/// 顺序 = 见过的真实签名，从最常用的开始。
static NSArray<NSString *> *QPSetNameCandidates(void) {
    return @[ @"setVolumeTo:forCategory:", @"setVolume:forCategory:",
              @"setVolumeTo:forCategory:error:", @"setVolume:forCategory:error:" ];
}
static NSArray<NSString *> *QPGetOutNameCandidates(void) {
    return @[ @"getVolume:forCategory:", @"getVolume:forCategory:error:" ];
}
static NSArray<NSString *> *QPGetFloatNameCandidates(void) {
    return @[ @"volumeForCategory:", @"volumeForCategory:error:" ];
}

/// 骨架能不能当「设音量」用：返回 void/BOOL/char，参数 float 或 double + 一个 category 对象。
static BOOL QPSetSigOK(NSString *sig) {
    return [sig isEqualToString:@"v@:f@"] || [sig isEqualToString:@"B@:f@"] ||
           [sig isEqualToString:@"c@:f@"] || [sig isEqualToString:@"v@:d@"] ||
           [sig isEqualToString:@"B@:d@"] || [sig isEqualToString:@"c@:d@"];
}
/// 「读出音量」：float*/double* 出参，或者直接 float/double 返回。
static BOOL QPGetOutSigOK(NSString *sig) {
    // 🔴 只收 `^f`（float*）**不收 `^d`**：我们传的是一个 float 变量的地址，
    //    若真实签名是 double*，系统会往那 4 字节里写 8 字节 —— 越界写别人的栈，
    //    读出来的数还是错的。宁可判"不认识这把刀"，也不能按错误的宽度去写。
    return [sig isEqualToString:@"B@:^f@"] || [sig isEqualToString:@"v@:^f@"] ||
           [sig isEqualToString:@"c@:^f@"] || [sig isEqualToString:@"B@:^f@^@"] ||
           [sig isEqualToString:@"v@:^f@^@"];
}
static BOOL QPGetFloatSigOK(NSString *sig) {
    return [sig isEqualToString:@"f@:@"] || [sig isEqualToString:@"d@:@"] ||
           [sig isEqualToString:@"f@:@^@"] || [sig isEqualToString:@"d@:@^@"];
}

/// 名字里带 volume 吗（挑不到已知名字时用来广撒网）。
static BOOL QPNameLooksLikeVolume(NSString *name, BOOL setter) {
    NSRange r = [name rangeOfString:@"volume" options:NSCaseInsensitiveSearch];
    if (r.location == NSNotFound) return NO;
    BOOL hasSet = [name hasPrefix:@"set"];
    return setter ? hasSet : !hasSet;
}

static id QPVolSystemController(void) {
    Class cls = NSClassFromString(@"AVSystemController");
    if (!cls) {
        // SpringBoard 通常已经加载了 MediaExperience，但别指望：
        // 没加载就先 dlopen 一次（只在这里发生，不在构造函数里，否则启动多几百毫秒）。
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            dlopen("/System/Library/PrivateFrameworks/MediaExperience.framework/MediaExperience",
                   RTLD_LAZY | RTLD_NOLOAD);
            if (!NSClassFromString(@"AVSystemController")) {
                dlopen("/System/Library/PrivateFrameworks/MediaExperience.framework/MediaExperience",
                       RTLD_LAZY);
            }
        });
        cls = NSClassFromString(@"AVSystemController");
    }
    if (!cls) return nil;
    SEL sharedSel = NSSelectorFromString(@"sharedAVSystemController");
    if (![cls respondsToSelector:sharedSel]) {
        QPLog(@"[volume] AVSystemController 没有 +sharedAVSystemController ⇒ 音量层不可用");
        return nil;
    }
    // 私有类方法没有编译期声明：对 `id` 直接发消息会报
    // "no known instance method for selector"，所以走 objc_msgSend 显式形状。
    return ((id (*)(id, SEL))objc_msgSend)(cls, sharedSel);
}

/// 在类（含父类）的方法表里挑一把符合骨架的刀。
/// `nameCandidates` 非空时**先按名字找**，找不到再按骨架广撒网并按名字关键词过滤。
static BOOL QPPickMethod(Class cls, NSArray<NSString *> *nameCandidates,
                         BOOL (^sigOK)(NSString *), BOOL setter,
                         SEL *outSel, IMP *outImp, NSString **outWhy) {
    for (NSString *name in nameCandidates) {
        SEL s = NSSelectorFromString(name);
        Method m = class_getInstanceMethod(cls, s);
        if (!m) continue;
        NSString *sig = QPSigSkeleton(method_getTypeEncoding(m));
        if (!sigOK(sig)) {
            // 名字对上了但形状不对：必须留痕。这种时候硬调就是 SIGSEGV。
            if (outWhy) *outWhy = [NSString stringWithFormat:@"%@ 形状不符（%@）", name, sig];
            continue;
        }
        *outSel = s;
        *outImp = method_getImplementation(m);
        if (outWhy) *outWhy = [NSString stringWithFormat:@"按名字命中 %@（%@）", name, sig];
        return YES;
    }

    // 兜底：扫整张方法表，靠骨架 + 名字关键词挑。
    // 🔴 连**父类**一起扫：刀装在父类上时，只扫自己那张表就一把都挑不到，
    //    而症状跟"这个名字不存在"完全一样（都是滑块拖不动）。
    for (Class c = cls; c && c != [NSObject class]; c = class_getSuperclass(c)) {
        unsigned int n = 0;
        Method *list = class_copyMethodList(c, &n);
        BOOL found = NO;
        for (unsigned int i = 0; i < n && !found; i++) {
            NSString *name = NSStringFromSelector(method_getName(list[i]));
            if (!QPNameLooksLikeVolume(name, setter)) continue;
            if ([name containsString:@"Category"] == NO) continue;  // 必须带 category，否则不知道改哪条
            NSString *sig = QPSigSkeleton(method_getTypeEncoding(list[i]));
            if (!sigOK(sig)) continue;
            *outSel = method_getName(list[i]);
            *outImp = method_getImplementation(list[i]);
            if (outWhy) *outWhy = [NSString stringWithFormat:@"扫表命中 %@（%@，在 %@）",
                                   name, sig, NSStringFromClass(c)];
            found = YES;
        }
        if (list) free(list);
        if (found) return YES;
    }
    return NO;
}

static void QPVolumeProbe(void) {
    if (gQPVol.probed) return;
    gQPVol.probed = YES;
    gQPVol.available = NO;

    id sc = QPVolSystemController();
    if (!sc) {
        QPLog(@"[volume] 取不到 AVSystemController 实例 ⇒ 音量层不可用（滑块只会显示“--”，不可拖）");
        return;
    }
    Class cls = object_getClass(sc);

    NSString *setWhy = @"(无)", *getWhy = @"(无)";
    SEL setSel = NULL, getSel = NULL;
    IMP setImp = NULL, getImp = NULL;

    BOOL haveSet = QPPickMethod(cls, QPSetNameCandidates(), ^BOOL(NSString *sig){ return QPSetSigOK(sig); },
                                YES, &setSel, &setImp, &setWhy);

    QPGetKind kind = QPGetKindNone;
    BOOL haveGet = QPPickMethod(cls, QPGetOutNameCandidates(), ^BOOL(NSString *sig){ return QPGetOutSigOK(sig); },
                                NO, &getSel, &getImp, &getWhy);
    if (haveGet) {
        kind = QPGetKindOutParam;
    } else {
        NSString *why2 = @"(无)";
        haveGet = QPPickMethod(cls, QPGetFloatNameCandidates(),
                               ^BOOL(NSString *sig){ return QPGetFloatSigOK(sig); },
                               NO, &getSel, &getImp, &why2);
        if (haveGet) { kind = QPGetKindFloatReturn; getWhy = why2; }
    }

    gQPVol.setter = setSel;  gQPVol.setImp = setImp;
    gQPVol.getter = getSel;  gQPVol.getImp = getImp;
    gQPVol.getKind = kind;
    gQPVol.available = (haveSet || haveGet);

    // 🔴 这一行是整个功能定位的**唯一证据**：私有 API 挑到哪把刀、形状对不对。
    //    拖不动的时候，第一个要能回答的问题就是"挑到了没有"，不能靠猜。
    QPLog(@"[volume] 选刀 set=%@ [%@] | get=%@ [%@] | 种类=%ld ⇒ %@",
          haveSet ? NSStringFromSelector(setSel) : @"(没挑到)", setWhy,
          haveGet ? NSStringFromSelector(getSel) : @"(没挑到)", getWhy,
          (long)kind, gQPVol.available ? @"可用" : @"不可用");
}

BOOL QPVolumeAvailable(void) {
    QPVolumeProbe();
    return gQPVol.available && gQPVol.getter != NULL;
}

float QPVolumeGet(QPVolumeChannel c) {
    QPVolumeProbe();
    if (!gQPVol.getter || !gQPVol.getImp) return -1.0f;

    id sc = QPVolSystemController();
    if (!sc) return -1.0f;
    NSString *cat = QPCategoryFor(c);

    float v = -1.0f;
    if (gQPVol.getKind == QPGetKindOutParam) {
        QPGetOutFn fn = (QPGetOutFn)gQPVol.getImp;
        float tmp = -1.0f;
        fn(sc, gQPVol.getter, &tmp, cat);
        v = tmp;
    } else if (gQPVol.getKind == QPGetKindFloatReturn) {
        QPGetFloatFn fn = (QPGetFloatFn)gQPVol.getImp;
        v = fn(sc, gQPVol.getter, cat);
    }
    // 越界的读数当"没读到"：宁可显示"--"，也别把 1.7 画成溢出屏幕的滑块。
    if (v < -0.001f || v > 1.001f) return -1.0f;
    return MAX(0.0f, MIN(1.0f, v));
}

float QPVolumeFloor(QPVolumeChannel c) {
    // 铃声：iOS 音量按 16 档量化，铃声/提醒最低就是"一格"（1/16 = 6.25%）。
    // 写 0 会被系统夹回来 —— 所以界面从一开始就该停在这里，而不是显示 0 再弹回去。
    if (c == QPVolumeChannelRingtone) return 1.0f / 16.0f;
    return 0.0f;
}

/// 系统音量的档位数。iOS 的音量就是按 16 档量化的（音量键一格 = 1/16）。
static const float QPVolumeSteps = 16.0f;

float QPVolumeSnap(QPVolumeChannel c, float v) {
    float s = roundf(v * QPVolumeSteps) / QPVolumeSteps;
    // 吸附之后再夹下限：铃声的 1/16 下限本身就是一档，两个都走同一条路。
    return MAX(QPVolumeFloor(c), MIN(1.0f, s));
}

BOOL QPVolumeSet(QPVolumeChannel c, float v) {
    QPVolumeProbe();
    if (!gQPVol.setter || !gQPVol.setImp) return NO;

    id sc = QPVolSystemController();
    if (!sc) return NO;

    // 🔴 夹到该通道的下限 + 吸附到档位网格，都在这一个出口里做：
    //    发出去的值必须**就是系统会存的那个值**，否则"写 0 读回 0.06"这类落差
    //    最后全变成界面上的跳变。
    float vv = QPVolumeSnap(c, v);
    QPSetFn fn = (QPSetFn)gQPVol.setImp;
    fn(sc, gQPVol.setter, vv, QPCategoryFor(c));
    return YES;
}

void QPVolumeLogOnce(void) {
    // 「每进程一次」用文件级 static 会随 dylib 重载归零，这里用关联标记更省事；
    // 不过 SpringBoard 里 dylib 只加载一次，static 就够，也更好读。
    static BOOL logged = NO;
    if (logged) return;
    logged = YES;

    (void)QPVolumeAvailable();
    float m = QPVolumeGet(QPVolumeChannelMedia);
    float r = QPVolumeGet(QPVolumeChannelRingtone);
    float a = QPVolumeGet(QPVolumeChannelAlarm);
    // 打到三位小数并列档位：`0.063` 和 `0.0625` 差的那一位，正是"跟系统滑块差一档"的现场；
    // 只打两位的话 0.06 和 0.07 看起来都像"差不多"，对不了账。
    QPLog(@"[volume] 读数 媒体=%.3f(%d/16) 铃声=%.3f(%d/16) 闹钟=%.3f(%d/16)（-1 = 没读到）",
          m, (int)lroundf(m * QPVolumeSteps),
          r, (int)lroundf(r * QPVolumeSteps),
          a, (int)lroundf(a * QPVolumeSteps));
}

#pragma mark - 静音模式（SilentMode）

/// `AVSystemController` 的静音模式属性键。
/// 🔴 这是**契约**，不是随手写的字符串：写成别的值不报错，只是永远 set 不上，
///    表现跟"没这把刀"一模一样 ⇒ 必须靠回读分辨。
static NSString *const kQPSilentAttrKey = @"SilentMode";

/// 写刀的形状。私有 API 的签名逐版本变过，硬按一个形状调就是 SIGSEGV，
/// 所以先读类型编码压成骨架，再按骨架决定怎么发这条消息。
typedef NS_ENUM(NSInteger, QPSilentSetShape) {
    QPSilentSetNone = 0,
    QPSilentSetBoolError,     // -setSilentMode:error:          (BOOL, NSError **)
    QPSilentSetBool,          // -setSilentMode:                (BOOL)
    QPSilentSetAttribute,     // -setAttribute:forKey:error:    (id, id, NSError **)
};

typedef NS_ENUM(NSInteger, QPSilentGetShape) {
    QPSilentGetNone = 0,
    QPSilentGetAttribute,     // -getAttribute:forKey:error:    ⇒ id
    QPSilentGetAttrSimple,    // -attributeForKey:              ⇒ id
    QPSilentGetOutChar,       // -getSilentMode:error:          ⇒ char 出参
    QPSilentGetChar,          // -silentMode / -silentModeAndReturnError:  ⇒ char
};

typedef struct {
    SEL               setSel;
    IMP               setImp;
    QPSilentSetShape  setShape;
    SEL               getSel;
    IMP               getImp;
    QPSilentGetShape  getShape;
    BOOL              probed;
    BOOL              available;
} QPSilentAPI;

static QPSilentAPI gQPSilent;

static BOOL QPSilentSigBoolError(NSString *s) {
    return [s hasSuffix:@"c^@"] || [s hasSuffix:@"B^@"];
}
static BOOL QPSilentSigBoolOnly(NSString *s) {
    return [s hasSuffix:@"c"] || [s hasSuffix:@"B"];
}
static BOOL QPSilentSigAttrSet(NSString *s) {
    return [s isEqualToString:@"B@:@@^@"] || [s isEqualToString:@"c@:@@^@"] || [s isEqualToString:@"v@:@@^@"];
}
static BOOL QPSilentSigAttrGet(NSString *s) {
    return [s isEqualToString:@"@@:@@^@"] || [s isEqualToString:@"v@:@@^@"] || [s isEqualToString:@"@@:@"];
}

static int QPSilentShapeForSetter(NSString *name, NSString *sig) {
    if ([name hasPrefix:@"setAttribute"]) return QPSilentSigAttrSet(sig) ? QPSilentSetAttribute : QPSilentSetNone;
    if (QPSilentSigBoolError(sig)) return QPSilentSetBoolError;
    if (QPSilentSigBoolOnly(sig))  return QPSilentSetBool;
    return QPSilentSetNone;
}
static int QPSilentShapeForGetter(NSString *name, NSString *sig) {
    if ([name hasPrefix:@"getAttribute"]) return QPSilentSigAttrGet(sig) ? QPSilentGetAttribute : QPSilentGetNone;
    if ([name isEqualToString:@"attributeForKey:"]) return QPSilentSigAttrGet(sig) ? QPSilentGetAttrSimple : QPSilentGetNone;
    if ([sig hasSuffix:@"^c^@"] || [sig hasSuffix:@"^B^@"]) return QPSilentGetOutChar;
    if ([sig isEqualToString:@"c@:"] || [sig isEqualToString:@"B@:"] ||
        [sig isEqualToString:@"c@:^@"] || [sig isEqualToString:@"B@:^@"]) return QPSilentGetChar;
    return QPSilentGetNone;
}

static void QPSilentProbe(void) {
    if (gQPSilent.probed) return;
    gQPSilent.probed = YES;

    id sc = QPVolSystemController();
    if (!sc) {
        QPLog(@"[silent] 取不到 AVSystemController ⇒ 静音模式不可用（会退到压铃声音量）");
        return;
    }
    Class cls = object_getClass(sc);

    // 🔴 先把带 Silent 的方法**全部**连同类型骨架打一次（每进程一次）。
    //    私有 API 的签名按版本变过，猜形状去硬调 = SIGSEGV；挑不到刀时，
    //    这份清单就是唯一能回答"这个系统上它长什么样"的东西。
    NSMutableArray<NSString *> *seen = [NSMutableArray array];
    for (Class c = cls; c && c != [NSObject class]; c = class_getSuperclass(c)) {
        unsigned int n = 0;
        Method *list = class_copyMethodList(c, &n);
        for (unsigned int i = 0; list && i < n; i++) {
            NSString *nm = NSStringFromSelector(method_getName(list[i]));
            if ([nm rangeOfString:@"silent" options:NSCaseInsensitiveSearch].location == NSNotFound) continue;
            [seen addObject:[NSString stringWithFormat:@"%@[%@]", nm,
                             QPSigSkeleton(method_getTypeEncoding(list[i]))]];
        }
        if (list) free(list);
    }
    QPLog(@"[silent] AVSystemController 带 Silent 的方法 %lu 个：%@",
          (unsigned long)seen.count, [seen componentsJoinedByString:@" "]);

    NSArray<NSString *> *setNames = @[ @"setSilentMode:error:", @"setSilentMode:",
                                       @"setAttribute:forKey:error:" ];
    NSArray<NSString *> *getNames = @[ @"getAttribute:forKey:error:", @"attributeForKey:",
                                       @"getSilentMode:error:", @"silentMode", @"silentModeAndReturnError:" ];

    NSString *setWhy = @"(无)", *getWhy = @"(无)";
    for (NSString *name in setNames) {
        Method m = class_getInstanceMethod(cls, NSSelectorFromString(name));
        if (!m) continue;
        NSString *sig = QPSigSkeleton(method_getTypeEncoding(m));
        int shape = QPSilentShapeForSetter(name, sig);
        if (shape == QPSilentSetNone) { setWhy = [NSString stringWithFormat:@"%@ 形状不符（%@）", name, sig]; continue; }
        gQPSilent.setSel = method_getName(m);
        gQPSilent.setImp = method_getImplementation(m);
        gQPSilent.setShape = (QPSilentSetShape)shape;
        setWhy = [NSString stringWithFormat:@"按名字命中 %@（%@）", name, sig];
        break;
    }
    for (NSString *name in getNames) {
        Method m = class_getInstanceMethod(cls, NSSelectorFromString(name));
        if (!m) continue;
        NSString *sig = QPSigSkeleton(method_getTypeEncoding(m));
        int shape = QPSilentShapeForGetter(name, sig);
        if (shape == QPSilentGetNone) { getWhy = [NSString stringWithFormat:@"%@ 形状不符（%@）", name, sig]; continue; }
        gQPSilent.getSel = method_getName(m);
        gQPSilent.getImp = method_getImplementation(m);
        gQPSilent.getShape = (QPSilentGetShape)shape;
        getWhy = [NSString stringWithFormat:@"按名字命中 %@（%@）", name, sig];
        break;
    }

    // 🔴 没读到就不算可用：静音是"要么真静音、要么别假装"。
    //    没有读回就不能确认关得掉 —— 卡在静音模式里 = 通知永远不响，比不做更糟。
    gQPSilent.available = (gQPSilent.setSel != NULL && gQPSilent.getSel != NULL);
    QPLog(@"[silent] 选刀 set=%@ [%@] | get=%@ [%@] ⇒ %@",
          gQPSilent.setSel ? NSStringFromSelector(gQPSilent.setSel) : @"(没挑到)", setWhy,
          gQPSilent.getSel ? NSStringFromSelector(gQPSilent.getSel) : @"(没挑到)", getWhy,
          gQPSilent.available ? @"可用" : @"不可用");
}

BOOL QPSilentModeAvailable(void) {
    QPSilentProbe();
    return gQPSilent.available;
}

int QPSilentModeGet(void) {
    QPSilentProbe();
    if (!gQPSilent.getSel || !gQPSilent.getImp) return -1;
    id sc = QPVolSystemController();
    if (!sc) return -1;

    switch (gQPSilent.getShape) {
        case QPSilentGetAttribute: {
            id v = ((id (*)(id, SEL, id, NSError **))objc_msgSend)(sc, gQPSilent.getSel, kQPSilentAttrKey, NULL);
            if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber *)v boolValue] ? 1 : 0;
            return -1;
        }
        case QPSilentGetAttrSimple: {
            id v = ((id (*)(id, SEL, id))objc_msgSend)(sc, gQPSilent.getSel, kQPSilentAttrKey);
            if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber *)v boolValue] ? 1 : 0;
            return -1;
        }
        case QPSilentGetOutChar: {
            char out = (char)-1;
            ((BOOL (*)(id, SEL, char *, NSError **))objc_msgSend)(sc, gQPSilent.getSel, &out, NULL);
            return (out == 0 || out == 1) ? (int)out : -1;
        }
        case QPSilentGetChar: {
            char r;
            if ([NSStringFromSelector(gQPSilent.getSel) hasSuffix:@"Error:"]) {
                r = ((char (*)(id, SEL, NSError **))objc_msgSend)(sc, gQPSilent.getSel, NULL);
            } else {
                r = ((char (*)(id, SEL))objc_msgSend)(sc, gQPSilent.getSel);
            }
            return (r == 0 || r == 1) ? (int)r : -1;
        }
        default:
            return -1;
    }
}

int QPSilentModeApply(BOOL on) {
    QPSilentProbe();
    if (!gQPSilent.setSel || !gQPSilent.setImp) return -1;
    id sc = QPVolSystemController();
    if (!sc) return -1;

    int before = QPSilentModeGet();
    BOOL sent = NO;
    switch (gQPSilent.setShape) {
        case QPSilentSetBoolError:
            sent = ((BOOL (*)(id, SEL, BOOL, NSError **))objc_msgSend)(sc, gQPSilent.setSel, on, NULL);
            break;
        case QPSilentSetBool:
            ((void (*)(id, SEL, BOOL))objc_msgSend)(sc, gQPSilent.setSel, on);
            sent = YES;   // 没有返回值可看：真结果只能靠下面回读
            break;
        default:
            sent = ((BOOL (*)(id, SEL, id, id, NSError **))objc_msgSend)(
                sc, gQPSilent.setSel, @(on), kQPSilentAttrKey, NULL);
            break;
    }

    // 写出去 ≠ 系统照做（0.0.89 那条教训）：立刻回读。
    int after = QPSilentModeGet();
    int want = on ? 1 : 0;
    BOOL verified = (after == want);
    QPLog(@"[silent] %@静音模式 | 之前 %@ | 发出%@ | 回读 %@ ⇒ %@",
          on ? @"开" : @"关",
          before < 0 ? @"读不到" : (before ? @"开" : @"关"),
          sent ? @"了" : @"失败",
          after < 0 ? @"读不到" : (after ? @"开" : @"关"),
          verified ? @"已生效" : (after < 0 ? @"没验到（按可能生效处理）" : @"**没生效**"));

    if (verified) return 1;
    if (sent && after < 0) return 0;
    return -1;
}

#pragma mark - 外部变化

static NSString *const kQPSysVolumeChanged = @"AVSystemController_SystemVolumeDidChangeNotification";
static NSString *const kQPSysVolumeValueKey = @"AVSystemController_AudioVolumeNotificationParameter";
static NSString *const kQPSysVolumeCategoryKey = @"AVSystemController_AudioCategoryNotificationParameter";

id<NSObject> QPVolumeObserve(void (^block)(QPVolumeChannel c, float v)) {
    if (!block) return nil;
    (void)QPVolumeProbe();
    return [[NSNotificationCenter defaultCenter] addObserverForName:kQPSysVolumeChanged
                                                             object:nil
                                                              queue:[NSOperationQueue mainQueue]
                                                         usingBlock:^(NSNotification *note) {
        NSDictionary *ui = note.userInfo;
        NSNumber *val = ui[kQPSysVolumeValueKey];
        NSString *cat = ui[kQPSysVolumeCategoryKey];
        if (![val isKindOfClass:[NSNumber class]]) return;
        NSInteger ch = QPChannelForCategory(cat);
        if (ch < 0) return;      // 认不出的通道一律不管：**不**猜成媒体
        block((QPVolumeChannel)ch, MAX(0.0f, MIN(1.0f, val.floatValue)));
    }];
}

void QPVolumeUnobserve(id<NSObject> token) {
    if (!token) return;
    [[NSNotificationCenter defaultCenter] removeObserver:token];
}
