#import "QPVolumeControl.h"
#import "QPConfig.h"
#import "QPBrightness.h"

#import <objc/runtime.h>
#import <objc/message.h>   // objc_msgSend 显式声明（私有类方法不能在编译期认名字）
#import <dlfcn.h>
#import <math.h>
#import <string.h>         // strcmp：ivar 类型编码必须是 `f` 才读（0.1.04）

#pragma mark - 系统音量广播（读写都要用）

static NSString *const kQPSysVolumeChanged = @"AVSystemController_SystemVolumeDidChangeNotification";
static NSString *const kQPSysVolumeValueKey = @"AVSystemController_AudioVolumeNotificationParameter";
static NSString *const kQPSysVolumeCategoryKey = @"AVSystemController_AudioCategoryNotificationParameter";
// 我们自己补发的广播带这个标记，观察者见到就跳过 —— 避免自写自收的回声。
static NSString *const kQPSysOurOwnPost = @"QP.SelfPostedVolumeChange";

#pragma mark - 通道 → 系统 category

/// 面板上三条滑块对应系统的三个 volume category。
/// 🔴 这三个字符串是 `AVSystemController` 的入参，**不是**显示名，不能翻译、不能拼装：
///    `Audio/Video` 带斜杠，`Ringtone`/`Alarm` 是驼峰单词。
static NSString *QPCategoryFor(QPVolumeChannel c) {
    switch (c) {
        case QPVolumeChannelRingtone: return @"Ringtone";
        default:                      return @"Audio/Video";
    }
}

/// 反向：通知里的 category 字符串 → 我们的通道。认不出来返回 -1（**不默认成媒体**，
/// 否则别的通道变化会把媒体那条滑块推走）。
static NSInteger QPChannelForCategory(NSString *cat) {
    if (![cat isKindOfClass:[NSString class]]) return -1;
    if ([cat isEqualToString:@"Audio/Video"]) return QPVolumeChannelMedia;
    if ([cat isEqualToString:@"Ringtone"])    return QPVolumeChannelRingtone;
    return -1;
}

NSString *QPVolumeChannelTitle(QPVolumeChannel c) {
    switch (c) {
        case QPVolumeChannelRingtone: return @"铃声";
        case QPVolumeChannelBrightness:    return @"亮度";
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
    // 🔴 第三条是屏幕亮度，走独立路径，不碰音量层 —— 亮度读不到跟音量层可不可用无关。
    if (c == QPVolumeChannelBrightness) return QPBrightnessGet();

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
    // 🔴 0.1.02：撤回"铃声最低 1/16"。
    //   用户真机对比：快捷面板最低 6%，控制中心最低 0%。
    //   旧版先在这里夹到 1/16，再拿回读当"系统下限"——循环论证，不能当证据。
    //   现在所有通道都允许真正的 0；系统若不认，写后回读会如实打出来。
    (void)c;
    return 0.0f;
}

/// 🔴 0.0.97：取消 16 档吸附。真机日志（qp(3).log 第 22 行）实锤系统音量是**连续值**：
///   `媒体=0.344 铃声=0.700`，×16 都不是整数 —— 系统不是按 16 档存。
/// 🔴 0.1.02：连"铃声最低 1/16"也撤了。控制中心能把铃声拉到 0，
///   面板没有理由停在 6%。这里只夹范围，不替系统预设立最低档。
float QPVolumeSnap(QPVolumeChannel c, float v) {
    return MAX(QPVolumeFloor(c), MIN(1.0f, v));
}

/// 🔴 0.1.03：铃声的"系统原始值"与"显示值"是两套口径。
///   系统硬下限 1/16 = 0.0625（0.1.02 真机写 0 回读 0.062 实锤）。
///   0.1.07 起这个常量**只**用于面板判断"底带"（见 `QPVolumeRingtoneFloorValue`），
///   不再参与显示/写入换算 —— 换算已确定为恒等。
static const float kQPRingtoneNativeFloor = 0.0625f;

float QPVolumeRingtoneFloorValue(void) {
    return kQPRingtoneNativeFloor;
}

/// 🔴 0.1.07：显示口径就是**原始值本身**，不做任何换算。
///
///   历程：0.1.03 把 `[1/16, 1]` 拉伸到 `[0, 1]`（中间全程偏低，用户实测"除了 100% 和 0%
///   其他都不一致"）；0.1.06 改成"只把下限那一档折成 0"；仍然不对 ——
///   因为对照对象 Ring（`com.yan.ring`）反汇编里**没有任何比例常量**，
///   它的条就是 `位置 = 原始值`，而且**拖完不重读**：
///   用户拖到 3% 时系统其实存的是 0.0625，Ring 的条仍停在 3%。
///   所以"折叠"这件事本身就不该在**显示**这一层做，做了就必然跟它差一段。
///
///   底带（0~1/16）的真实差异改成由两件事兜住：
///   ① 拖到底 = 真静音（0.1.05 的 `QPRingtoneSliderMuteSync`）；
///   ② 松手回读不把条从底带里拽回来（`QPVolumePanel.m` 的底带例外）。
float QPVolumeDisplayValue(QPVolumeChannel c, float raw) {
    (void)c;
    return raw;
}

/// 写系统前也**不换算**：显示多少就写多少（拖到底就写 0，系统自己夹到 1/16）。
///
/// 🔴 为什么不"显示 0 就写 1/16"：那等于我们替系统预判下限，写 0.031 时会跳成 0.0625
///   再回写成 0.0625，条的位置就跟手指对不上了。让系统夹、我们只记它夹完的值。
float QPVolumeTargetValue(QPVolumeChannel c, float display) {
    (void)c;
    return MAX(0.0f, MIN(1.0f, display));
}

/// 我们正在调 `setVolumeTo:forCategory:` 的那一刻为 YES（只包住那一次同步 IPC）。
///
/// 🔴 0.1.11 真机实证（0.1.10 的 `[hud]` 诊断，10:12 日志）：
///    `铃声写入 目标=0.385 实写=0.385 回读=0.385 静音@写后=0`
///    `[hud] ★ HUD-ForVolumeChange(0.385) 栈=1 QuickPanel.dylib … ← 2 SpringBoard …`
///    ⇒ 每次写铃声音量，SpringBoard 都会同步调 `SBRingerControl
///      -activateRingerHUDForVolumeChangeWithInitialVolume:` 弹 ringer HUD；
///      它**不是** `setRingerMuted:` 的副作用（写后静音态没变）。
///    Ring 的条在控制中心里，同一写不会有这个 HUD ⇒ 它那边只有 0 / 从 0 的开关提示。
///    ⇒ 我们只在自己写的那一下（`sQPVolWriteInFlight`）把这个 HUD 拦掉，对齐 Ring；
///      `activateRingerHUDFromMuteSwitch:`（真静音开关那下）**不拦**。
static BOOL sQPVolWriteInFlight = NO;

/// 🔴 0.1.12：**HUD 不是同步弹的**。0.1.11 只在 `sQPVolWriteInFlight` 那一下拦 ⇒ 没拦住
///   （用户「还是有提示啊」）。证据就在 0.1.10 日志的**先后顺序**（QPLog 每行 fopen/fclose，
///   顺序真实）：`铃声写入 目标=0.385 …` 那行之后**才**出现 `[hud] ★ HUD-ForVolumeChange(0.385)`，
///   而栈顶只有我们钩子的 block、下面全是 SpringBoard ⇒ 系统是在我们写完之后（稍后的
///   runloop 回合）才调 HUD 的，那时 in-flight 早清成 NO 了。
///   ⇒ 改成**时间窗口**：写铃声时记下时刻，0.5s 内来的 `ForVolumeChange` 一律不弹。
///   `FromMuteSwitch`（真静音开关那条）照旧不拦。
static CFTimeInterval sQPRingtoneWriteAt = 0.0;

/// 🔴 0.1.13：0.1.12 的「0.5s 窗口一律不弹」把**合法**提示也吃了 —— 用户「调到 0 开启静音
///   也没提示了」。差别在于：1~100 之间只写音量；到 0 / 从 0 往上还**真的写了**
///   `setRingerMuted:`（真静音开关），那一次的「静音模式 开/关」必须留着。
///   ⇒ 在 `QPSilentModeApply` **真正发出那一刀之前**记时刻 + 置一次性待用标记；
///     `ForVolumeChange` 钩子里见「刚刚写过静音开关」就放行这一次提示，其余仍按窗口拦。
static CFTimeInterval sQPSilentWriteAt = 0.0;
static BOOL sQPSilentPromptPending = NO;

/// 🔴 0.1.25：HUD 写后窗口**只有一个真源**。音量写入与静音开关租约共用它 ——
///    两边各写一个 0.5 时，改了一边另一边就悄悄不同步了。
static const CFTimeInterval QPHudLeaseWindow = 0.5;

/// 作废这张静音提示放行票。一次性：被消费、过期、或被**之后的铃声音量写入**推翻，都走这里。
static void QPSilentPromptDrop(void) {
    sQPSilentPromptPending = NO;
    sQPSilentWriteAt = 0.0;
}

/// 票还在窗口内吗。过期**就地清掉** —— 以前只靠各入口自己算时间，布尔值会一直挂成僵尸；
/// 现在任何一次检查都把过期票收干净，迟到的事件只会看到「没票」。
static BOOL QPSilentPromptIsFresh(CFTimeInterval now) {
    if (!sQPSilentPromptPending || sQPSilentWriteAt <= 0.0) return NO;
    if (now < sQPSilentWriteAt || now - sQPSilentWriteAt >= QPHudLeaseWindow) {
        QPSilentPromptDrop();
        return NO;
    }
    return YES;
}

BOOL QPVolumeSet(QPVolumeChannel c, float v) {
    // 🔴 第三条是屏幕亮度，走独立路径（下限 0、无音量档位）。
    if (c == QPVolumeChannelBrightness) return QPBrightnessSet(v);

    QPVolumeProbe();
    if (!gQPVol.setter || !gQPVol.setImp) return NO;

    id sc = QPVolSystemController();
    if (!sc) return NO;

    // 🔴 夹到该通道的下限 + 吸附到档位网格，都在这一个出口里做：
    //    发出去的值必须**就是系统会存的那个值**，否则"写 0 读回 0.06"这类落差
    //    最后全变成界面上的跳变。
    float vv = QPVolumeSnap(c, v);
    NSString *cat = QPCategoryFor(c);
    QPSetFn fn = (QPSetFn)gQPVol.setImp;
    // 只对铃声通道置位：`ForVolumeChange` 那个 ringer HUD 只跟铃声走，
    // 媒体写入别一起被卷进来（面板自己会显示媒体条）。
    sQPVolWriteInFlight = (c == QPVolumeChannelRingtone);
    if (c == QPVolumeChannelRingtone) {
        // 🔴 0.1.25：新的**音量**写入会引出自己的 HUD ⇒ 上一刀静音开关的放行票到此作废。
        //    不退票的话，1~100 拖动紧接着引出那一次 HUD 会被当成「静音开关提示」放出去
        //    （拖到 0 再拖回 1~100 的 0.5s 内必现）。拖到 0 的次序是先写音量、再 `SilentModeApply`，
        //    所以那张新票是在这里之后才置的，不受影响。
        QPSilentPromptDrop();
        sQPRingtoneWriteAt = [[NSProcessInfo processInfo] systemUptime];
    }
    fn(sc, gQPVol.setter, vv, cat);
    sQPVolWriteInFlight = NO;

    // 🔴 0.1.01：程序写音量时系统**不发** SystemVolumeDidChange 广播（0.0.91 就发现，
    //    当时靠 0.5s 轮询兜住面板）。控制中心监听这条广播 ⇒ 我们在面板改铃声后，
    //    控制中心收不到通知、条不刷新。写后补发一条，带标记键让自己观察者跳过（防回声）。
    //    广播里的值用**回读真值**而不是写入值：系统若不认目标值，控制中心该显示真值。
    float real = QPVolumeGet(c);

    // 🔴 0.1.02：把"我们写了什么 / 系统存了什么"打出来。
    //    以前有个循环论证：先夹到 1/16，再回读 0.0625，就说"系统下限是 6%"。
    //    现在写入目标允许 0，这条日志直接回答：写 0 到底回读 0 还是 0.0625。
    //    限流：每进程前 12 次，别被拖动时的 80ms 节流刷屏。
    static int setLogCount = 0;
    if (c == QPVolumeChannelRingtone && setLogCount < 12) {
        setLogCount++;
        // 🔴 0.1.10：顺带记「写完之后静音状态有没有被系统带翻」——用户说任何一档都会弹
        //    「静音模式 关」，这一位是"写音量本身有没有动静音态"的直接读数（-1=读不到）。
        QPLog(@"[volume] 铃声写入 目标=%.3f 实写=%.3f 回读=%.3f 静音@写后=%d",
              v, vv, real, QPSilentModeGet());
    }

    float shown = (real >= 0.0f) ? real : vv;
    [[NSNotificationCenter defaultCenter] postNotificationName:kQPSysVolumeChanged
        object:nil
        userInfo:@{ kQPSysVolumeValueKey: @(shown),
                    kQPSysVolumeCategoryKey: cat,
                    kQPSysOurOwnPost: @YES }];
    return YES;
}

#pragma mark - 控制中心口径对照（0.1.04 只读诊断）

/// 🔴 症状：面板铃声跟控制中心"还是不一致"（0.1.03 已经把系统 1/16 映射成显示 0%）。
///   用户直接问到点子上：「是不是快捷面板用的方法跟控制中心的方法不是同一种」。
///   反汇编给的答案：**是不同的一条路**。
///
///   - 我们：`[AVSystemController setVolumeTo:forCategory:]` 写、
///           `[AVSystemController getVolume:forCategory:]` 读（按 category 同步问系统）；
///   - 控制中心 / 音量 HUD：`-[SBVolumeControl setActiveCategoryVolume:]`
///           与 `-[SBVolumeControl _effectiveVolume]`（后者是**缓存**，值来自
///           `AVSystemController_EffectiveVolumeDidChangeNotification`，
///           `_effectiveVolumeChanged:` 里的原话就是 "Caching newEffectiveVolume: %f"）。
///
///   ⇒ 两侧的基准值和刷新时机都不同，靠调映射曲线永远抹不平。
///
/// 🔴 但**不能直接把面板的读改走 `_effectiveVolume`**：它只反映**当前活动通道**
///   （`elasticValueViewControllerCurrentValue:` 原样返回它）。面板上铃声条常驻，
///   而活动通道在放音乐时是媒体 ⇒ 拿它当铃声读数会读到媒体音量，比现在更错。
///   所以这一段只读、只打印：先让真机把两边的数摆在一行里，再决定改哪一头。
static BOOL QPVolCachedEffectiveVolume(float *out) {
    if (out) *out = -1.0f;
    Class sbCls = objc_getClass("SpringBoard");
    if (!sbCls || ![sbCls respondsToSelector:NSSelectorFromString(@"sharedApplication")]) return NO;
    id sb = ((id (*)(id, SEL))objc_msgSend)((id)sbCls, NSSelectorFromString(@"sharedApplication"));
    SEL vcSel = NSSelectorFromString(@"volumeControl");
    if (!sb || ![sb respondsToSelector:vcSel]) return NO;
    id vc = ((id (*)(id, SEL))objc_msgSend)(sb, vcSel);
    if (!vc) return NO;

    SEL effSel = NSSelectorFromString(@"_effectiveVolume");
    Method m = class_getInstanceMethod(object_getClass(vc), effSel);
    if (m) {
        NSString *sig = QPSigSkeleton(method_getTypeEncoding(m));
        IMP imp = method_getImplementation(m);
        if ([sig isEqualToString:@"f@:"]) {
            if (out) *out = ((float (*)(id, SEL))imp)(vc, effSel);
            return YES;
        }
        if ([sig isEqualToString:@"d@:"]) {
            if (out) *out = (float)((double (*)(id, SEL))imp)(vc, effSel);
            return YES;
        }
    }
    // 退路：直接读同名 ivar。🔴 只在类型编码真的是 `f` 时读 ——
    //    宽度对不上就是越界读到别的字段，打出来的数看着像音量其实不是。
    Ivar iv = class_getInstanceVariable(object_getClass(vc), "_effectiveVolume");
    const char *enc = iv ? ivar_getTypeEncoding(iv) : NULL;
    if (enc && strcmp(enc, "f") == 0) {
        if (out) *out = *(float *)((char *)(__bridge void *)vc + ivar_getOffset(iv));
        return YES;
    }
    return NO;
}

/// `-[AVSystemController getActiveCategoryVolume:andName:]`：顺手把"现在活动的是哪条通道"
/// 也读出来 —— 不然日志里出现 media/ringtone 两个值，看不出控制中心此刻显示的是哪条。
static BOOL QPVolActiveCategory(float *outVal, NSString * __unsafe_unretained *outName) {
    if (outVal) *outVal = -1.0f;
    if (outName) *outName = nil;
    id sc = QPVolSystemController();
    if (!sc) return NO;
    SEL sel = NSSelectorFromString(@"getActiveCategoryVolume:andName:");
    Method m = class_getInstanceMethod(object_getClass(sc), sel);
    if (!m) return NO;
    NSString *sig = QPSigSkeleton(method_getTypeEncoding(m));
    // 出参是 `float *` + `id *`（名字）。形状不对就不调 —— 猜错参数就是 SIGSEGV。
    if (![sig isEqualToString:@"B@:^f^@"] && ![sig isEqualToString:@"v@:^f^@"]) return NO;

    float tmp = -1.0f;
    void *namePtr = NULL;
    ((BOOL (*)(id, SEL, float *, void **))method_getImplementation(m))(sc, sel, &tmp, &namePtr);
    if (outVal) *outVal = tmp;
    if (outName) *outName = namePtr ? (__bridge NSString *)namePtr : nil;
    return YES;
}

void QPVolumeLogSnapshot(NSString *why) {
    static int snapCount = 0;
    if (snapCount >= 30) return;      // 限流：日志窗口只留得下几十行，别把它刷掉
    snapCount++;

    if (!QPVolumeAvailable()) {
        QPLog(@"[volume] 口径对照 (%@) ⇒ 音量层不可用，无可比", why);
        return;
    }

    float ring  = QPVolumeGet(QPVolumeChannelRingtone);
    float media = QPVolumeGet(QPVolumeChannelMedia);

    float actVal = -1.0f;
    __unsafe_unretained NSString *actName = nil;
    BOOL haveAct = QPVolActiveCategory(&actVal, &actName);

    float eff = -1.0f;
    BOOL haveEff = QPVolCachedEffectiveVolume(&eff);

    // 三条都在一行里：左边是我们（按 category 问系统），右边是控制中心（缓存 + 活动通道）。
    // 用户看到的百分比就是 `→显示N%%` 那一段 —— 它跟控制中心条上的数字必须逐位相同。
    NSString *ringTxt = (ring < 0.0f) ? @"(没读到)"
        : [NSString stringWithFormat:@"%.3f→显示%d%%", ring,
           (int)lroundf(QPVolumeDisplayValue(QPVolumeChannelRingtone, ring) * 100.0f)];
    NSString *mediaTxt = (media < 0.0f) ? @"(没读到)"
        : [NSString stringWithFormat:@"%.3f→显示%d%%", media,
           (int)lroundf(QPVolumeDisplayValue(QPVolumeChannelMedia, media) * 100.0f)];

    QPLog(@"[volume] 口径对照 (%@) 铃声 %@ | 媒体 %@ | 活动通道=%@ | CC缓存 _effectiveVolume=%@",
          why,
          ringTxt, mediaTxt,
          haveAct ? [NSString stringWithFormat:@"%@(%.3f)", actName ?: @"(nil)", actVal] : @"(无这把刀)",
          haveEff ? [NSString stringWithFormat:@"%.3f", eff] : @"(无这把刀)");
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
    float a = QPVolumeGet(QPVolumeChannelBrightness);
    // 打到三位小数 + 百分比（跟控制中心同一个口径）：`0.344` 这类读数一眼能看出
    // 不是 16 档整数倍，也方便直接对"面板 34% vs 控制中心 34%"。
    QPLog(@"[volume] 读数 媒体=%.3f(%d%%) 铃声=%.3f(%d%%) 亮度=%.3f(%d%%)（-1 = 没读到）",
          m, (int)lroundf(m * 100.0f),
          r, (int)lroundf(r * 100.0f),
          a, (int)lroundf(a * 100.0f));
}

#pragma mark - 静音模式（SBRingerControl —— 真静音）

/// 🔴 0.0.95：上一版走 `AVSystemController` 的 `SilentMode` 属性，真机日志实锤是死路：
///    `[silent] AVSystemController 带 Silent 的方法 0 个` —— 这个类上根本没有静音方法。
///    当时挑到的 `setAttribute:forKey:error:` / `attributeForKey:` 是**通用 KVC 方法**，
///    对任何 key 都存在，但 `SilentMode` 这个 key 系统不认 ⇒ 写进去回读 -1 ⇒ 退到压音量。
///    「名字对上了 ≠ 这把刀管这件事」，这里就是活的教训。
///
/// 真刀是 SpringBoard 的 `ringerControl`（用户自己的 ReachDeck 插件在 iOS 16 上验证过）：
///   -[SBRingerControl setRingerMuted:] / -isRingerMuted
/// 这个状态就是侧边静音拨片那个「真静音」，跟铃声音量高低是两回事。
///
/// 🔴 私有 API 签名逐版本变过 ⇒ 先按名字找，读类型编码压骨架比对；
///    形状不对就换候选，绝不按猜的形状硬调（SIGSEGV）。
static NSString *const kQPRingerMuteSet = @"setRingerMuted:";
static NSString *const kQPRingerMuteGet = @"isRingerMuted";
static NSString *const kQPRingerMuteGetAcc = @"_accessibilityIsRingerMuted";   // SpringBoard 上的读法
static NSString *const kQPRingerMuteToggle = @"toggleRingerMute";             // 最后退路：只能翻状态

typedef struct {
    __unsafe_unretained id ringer;   // SBRingerControl 实例（SpringBoard 持有）
    __unsafe_unretained id sb;       // SpringBoard 自己（读 _accessibilityIsRingerMuted）
    SEL setSel; IMP setImp;          // -setRingerMuted:(BOOL)
    SEL getSel; IMP getImp;          // -isRingerMuted / -_accessibilityIsRingerMuted ⇒ BOOL
    BOOL viaToggle;                  // 只有 toggle，没有 set：写入只能翻，不能指定
    BOOL probed;
    BOOL available;
} QPRingerAPI;
static QPRingerAPI gQPRinger;

/// BOOL 单参数写刀骨架：`v@:B` / `v@:c`（void + BOOL/char）
static BOOL QPRingerSetSigOK(NSString *s) {
    return [s isEqualToString:@"v@:B"] || [s isEqualToString:@"v@:c"] ||
           [s isEqualToString:@"B@:B"] || [s isEqualToString:@"c@:c"];
}
/// 无参读刀骨架：`B@:` / `c@:`（BOOL/char 返回）
static BOOL QPRingerGetSigOK(NSString *s) {
    return [s isEqualToString:@"B@:"] || [s isEqualToString:@"c@:"];
}

/// 拿 SpringBoard 的 ringerControl：先问 SpringBoard 自己，再问 SBMediaController。
/// 两个都试是因为这个单例挂在哪个类上 iOS 各版本改过；拿不到就如实说，不猜。
static id QPRingerControl(void) {
    Class sbCls = objc_getClass("SpringBoard");
    id sb = nil;
    if (sbCls && [sbCls respondsToSelector:NSSelectorFromString(@"sharedApplication")]) {
        sb = ((id (*)(id, SEL))objc_msgSend)((id)sbCls, NSSelectorFromString(@"sharedApplication"));
    }
    if (!sb) return nil;

    SEL rc = NSSelectorFromString(@"ringerControl");
    id r = [sb respondsToSelector:rc] ? ((id (*)(id, SEL))objc_msgSend)(sb, rc) : nil;
    if (!r) {
        Class mc = objc_getClass("SBMediaController");
        id shared = nil;
        if (mc && [mc respondsToSelector:NSSelectorFromString(@"sharedInstance")]) {
            shared = ((id (*)(id, SEL))objc_msgSend)((id)mc, NSSelectorFromString(@"sharedInstance"));
        }
        if ([shared respondsToSelector:rc]) r = ((id (*)(id, SEL))objc_msgSend)(shared, rc);
    }
    if (r) gQPRinger.sb = sb;
    return r;
}

#pragma mark - 0.1.10 只读诊断：谁的「静音模式」提示

/// 现场（用户原话 09:50）：「ring 铃声调节除了刚那两种情况开启会有正常静音模式提示外，
///   其他情况的调节铃声都不会触发到静音模式的开关提示啊，这提示就是你触发的，
///   1-100 之间调节铃声音量你都会触发「静音模式关」这个提示」。
/// 但 09:34 的真机日志里，拖完整个 1-100 区间我们只写了**两次**静音
///   （`开静音模式` 到底 / `关静音模式` 离底），中间 15 次 `铃声写入` 一次都没有 `[silent]` 行。
/// ⇒ 这句提示不是我们的 `setRingerMuted:` 写出来的（我们的写每次都会打 `[silent]`）。
/// Ring 的 selector 池里有 `activateRingerHUDFromMuteSwitch:` + `setRingerMuted:` —— 它是**显式**
/// 调 HUD 方法控制提示时机；从没见描述过 `setRingerMuted:` 自己会弹。
/// ⇒ 只能把「谁调了 HUD 方法」这一步抓出来：把 `SBRingerControl` 上那几个 HUD/静音写口
///   全包一层只读日志（只打不拦，仍原样调用原实现）。
/// 与 `QPRingerProbe` 的先后很要紧：诊断**装完之后** imp 已被换掉，所以 Probe 仍缓存原 imp，
/// 我们自己写 `setRingerMuted:` 时打的是 `[silent]`（不经过这里的 `[hud]`），
/// 而**别人**调 `setRingerMuted:` 会走 `[hud] ★` —— 这正好分开两边。

static NSString *QPDiagStackBrief(void) {
    NSArray<NSString *> *st = [NSThread callStackSymbols];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSUInteger i = 1; i < st.count && out.count < 4; i++) {
        NSArray<NSString *> *tok = [st[i] componentsSeparatedByCharactersInSet:
                                             [NSCharacterSet whitespaceCharacterSet]];
        NSMutableArray<NSString *> *keep = [NSMutableArray array];
        for (NSString *t in tok) {
            if (t.length && ![t hasPrefix:@"0x"]) [keep addObject:t];
        }
        if (keep.count) [out addObject:[keep componentsJoinedByString:@" "]];
    }
    NSString *s = [out componentsJoinedByString:@" ← "];
    if (s.length > 260) s = [[s substringToIndex:260] stringByAppendingString:@"…"];
    return s;
}

static void QPDiagHookRingerHUD(void) {
    static BOOL done = NO;
    if (done) return;
    done = YES;

    Class cls = objc_getClass("SBRingerControl");
    if (!cls) return;

    // ① 静音写口：抓"不是我们"的写（我们的走缓存 imp，不经这里）。
    {
        SEL sel = NSSelectorFromString(@"setRingerMuted:");
        Method m = class_getInstanceMethod(cls, sel);
        if (m) {
            IMP orig = method_getImplementation(m);
            void (^blk)(id, BOOL) = ^(id obj, BOOL muted) {
                static int n = 0;
                if (n < 30) {
                    n++;
                    QPLog(@"[hud] ★ 别人调 setRingerMuted:%d 栈=%@", (int)muted, QPDiagStackBrief());
                }
                ((void (*)(id, SEL, BOOL))orig)(obj, sel, muted);
            };
            method_setImplementation(m, imp_implementationWithBlock(blk));
        }
    }

    // ② 两个 HUD 入口：提示到底是"开关切换"那条（FromMuteSwitch）还是"改音量"那条（ForVolumeChange）。
    {
        SEL sel = NSSelectorFromString(@"activateRingerHUDFromMuteSwitch:");
        Method m = class_getInstanceMethod(cls, sel);
        if (m) {
            IMP orig = method_getImplementation(m);
            void (^blk)(id, int) = ^(id obj, int x) {
                static int n = 0;
                // 🔴 0.1.13：真静音开关的提示如果走这条入口，就把那张"待放行"票用掉，
                //    免得紧接着的音量 HUD 也跟着被当成开关提示放出去。此路从不拦。
                // 🔴 0.1.25：只认**窗口内**的票。以前无条件清，一次迟到的（外部开关/别的插件）
                //    FromMuteSwitch HUD 会把我们刚写的票吃掉，我们自己的 HUD 又被音量窗口拦住。
                CFTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
                if (QPSilentPromptIsFresh(now)) {
                    QPSilentPromptDrop();
                    if (n < 30) { n++; QPLog(@"[hud] 真静音开关提示 ⇒ 消费放行票（FromMuteSwitch）"); }
                }
                if (n < 30) { n++; QPLog(@"[hud] ★ HUD-FromMuteSwitch(%d) 栈=%@", x, QPDiagStackBrief()); }
                ((void (*)(id, SEL, int))orig)(obj, sel, x);
            };
            method_setImplementation(m, imp_implementationWithBlock(blk));
        }
    }
    {
        SEL sel = NSSelectorFromString(@"activateRingerHUDForVolumeChangeWithInitialVolume:");
        Method m = class_getInstanceMethod(cls, sel);
        if (m) {
            IMP orig = method_getImplementation(m);
            void (^blk)(id, float) = ^(id obj, float v) {
                static int n = 0;
                // 🔴 0.1.12：这个 HUD 是"我们写铃声音量"触发的（0.1.10 日志栈实证），
                //    但它是**写完之后**系统在稍后回合调的（日志顺序 + 栈只有钩子 block）。
                //    ⇒ 判定「写的那一刻」或「写完后 0.5s 内」都算我们引起的，不弹；
                //    别的来源（音量键等，窗口外）照旧弹，`FromMuteSwitch` 那条不动。
                CFTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
                CFTimeInterval age = now - sQPRingtoneWriteAt;
                // 🔴 0.1.13：真写了静音开关（0 / 离 0）的那一次提示是**合法**的，放行。
                //    一次性：只放一条，否则接着来的音量 HUD 会混过去。
                BOOL mutePrompt = QPSilentPromptIsFresh(now);
                if (mutePrompt) {
                    QPSilentPromptDrop();
                    if (n < 30) { n++; QPLog(@"[hud] 静音开关提示 ⇒ 放行（0 / 离 0）"); }
                    ((void (*)(id, SEL, float))orig)(obj, sel, v);
                    return;
                }
                if (sQPVolWriteInFlight || (sQPRingtoneWriteAt > 0.0 && age >= 0.0 && age < QPHudLeaseWindow)) {
                    if (n < 30) { n++; QPLog(@"[hud] 我们写铃声音量触发（窗口 %.2fs）⇒ 不弹 ringer HUD（对齐 Ring）", age); }
                    return;
                }
                if (n < 30) { n++; QPLog(@"[hud] ★ HUD-ForVolumeChange(%.3f) 栈=%@", v, QPDiagStackBrief()); }
                ((void (*)(id, SEL, float))orig)(obj, sel, v);
            };
            method_setImplementation(m, imp_implementationWithBlock(blk));
        }
    }

    // ③ 统一的 HUD 入口（带 source 的那个）也看一眼，能看到 source 是"音量键/开关/CC"里的哪一类。
    {
        SEL sel = NSSelectorFromString(@"activateRingerHUD:withInitialVolume:fromSource:");
        Method m = class_getInstanceMethod(cls, sel);
        if (m) {
            IMP orig = method_getImplementation(m);
            // 🔴 签名按类型骨架 `v@:ifQ`：第一个参数是 **int**，不是对象。
            //    0.1.10 写成 id 又用 %@ 打 ⇒ 把 int 当对象发 description，SpringBoard 当场
            //    崩进安全模式（用户 10:12「一调铃声音量就安全模式」）。
            void (^blk)(id, int, float, unsigned long long) =
                ^(id obj, int a, float v, unsigned long long src) {
                static int n = 0;
                if (n < 30) {
                    n++;
                    QPLog(@"[hud] ★ HUD-activate(%d, %.3f, source=%llu) 栈=%@",
                          a, v, src, QPDiagStackBrief());
                }
                ((void (*)(id, SEL, int, float, unsigned long long))orig)(obj, sel, a, v, src);
            };
            method_setImplementation(m, imp_implementationWithBlock(blk));
        }
    }

    QPLog(@"[hud] 诊断已装好（SBRingerControl 的 4 个入口，只读不改行为）");
}

static void QPRingerProbe(void) {
    if (gQPRinger.probed) return;
    gQPRinger.probed = YES;

    Class sbCls = objc_getClass("SpringBoard");
    id sb = nil;
    if (sbCls && [sbCls respondsToSelector:NSSelectorFromString(@"sharedApplication")]) {
        sb = ((id (*)(id, SEL))objc_msgSend)((id)sbCls, NSSelectorFromString(@"sharedApplication"));
    }
    id rc = QPRingerControl();
    gQPRinger.ringer = rc;
    gQPRinger.sb = sb;

    if (rc) {
        // 🔴 把带 Ringer / Mute 的方法连骨架打一次（每进程一次）。
        //    挑不到刀时这份清单是唯一能回答「这系统上它叫什么」的东西。
        NSMutableArray<NSString *> *seen = [NSMutableArray array];
        unsigned int n = 0;
        Method *list = class_copyMethodList(object_getClass(rc), &n);
        for (unsigned int i = 0; list && i < n; i++) {
            NSString *nm = NSStringFromSelector(method_getName(list[i]));
            if ([nm rangeOfString:@"inger" options:NSCaseInsensitiveSearch].location == NSNotFound &&
                [nm rangeOfString:@"mute" options:NSCaseInsensitiveSearch].location == NSNotFound) continue;
            [seen addObject:[NSString stringWithFormat:@"%@[%@]", nm,
                             QPSigSkeleton(method_getTypeEncoding(list[i]))]];
        }
        if (list) free(list);
        QPLog(@"[silent] SBRingerControl 带 Ringer/Mute 的方法 %lu 个：%@",
              (unsigned long)seen.count, [seen componentsJoinedByString:@" "]);
    } else {
        QPLog(@"[silent] 取不到 SpringBoard 的 ringerControl ⇒ 真静音不可用（会退到压铃声音量）");
        return;
    }

    NSString *setWhy = @"(无)", *getWhy = @"(无)";
    // 写刀：先 setRingerMuted:，没有就退到 toggleRingerMute（只能翻状态）。
    Method m = class_getInstanceMethod(object_getClass(rc), NSSelectorFromString(kQPRingerMuteSet));
    if (m) {
        NSString *sig = QPSigSkeleton(method_getTypeEncoding(m));
        if (QPRingerSetSigOK(sig)) {
            gQPRinger.setSel = method_getName(m);
            gQPRinger.setImp = method_getImplementation(m);
            setWhy = [NSString stringWithFormat:@"按名字命中 %@（%@）", kQPRingerMuteSet, sig];
        } else {
            setWhy = [NSString stringWithFormat:@"%@ 形状不符（%@）", kQPRingerMuteSet, sig];
        }
    }
    if (!gQPRinger.setSel) {
        Method t = class_getInstanceMethod(object_getClass(rc), NSSelectorFromString(kQPRingerMuteToggle));
        if (t && QPRingerGetSigOK(QPSigSkeleton(method_getTypeEncoding(t)))) {
            gQPRinger.setSel = method_getName(t);
            gQPRinger.setImp = method_getImplementation(t);
            gQPRinger.viaToggle = YES;
            setWhy = @"退到 toggleRingerMute（只能翻，不能指定）";
        }
    }

    // 读刀：ringer 的 isRingerMuted 优先，SpringBoard 的 _accessibilityIsRingerMuted 次之。
    // 两个都收，是因为 iOS 各版本挂的位置不一样 —— 名字和骨架都要对上。
    NSArray *getNames = @[ kQPRingerMuteGet, kQPRingerMuteGetAcc ];
    for (NSString *nm in getNames) {
        id owner = [nm isEqualToString:kQPRingerMuteGetAcc] ? sb : rc;
        if (!owner) continue;
        Method gm = class_getInstanceMethod(object_getClass(owner), NSSelectorFromString(nm));
        if (!gm) continue;
        NSString *sig = QPSigSkeleton(method_getTypeEncoding(gm));
        if (!QPRingerGetSigOK(sig)) { getWhy = [NSString stringWithFormat:@"%@ 形状不符（%@）", nm, sig]; continue; }
        gQPRinger.getSel = method_getName(gm);
        gQPRinger.getImp = method_getImplementation(gm);
        getWhy = [NSString stringWithFormat:@"按名字命中 %@（%@，在 %@）", nm, sig,
                  [nm isEqualToString:kQPRingerMuteGetAcc] ? @"SpringBoard" : @"SBRingerControl"];
        break;
    }

    gQPRinger.available = (gQPRinger.setSel != NULL);
    // 🔴 选完刀（imp 已缓存原实现）再装诊断：我们的写走缓存 imp 打 `[silent]`，
    //    别人的写走被换掉的 imp 打 `[hud] ★` —— 两边分得开（0.1.10 只读）。
    QPDiagHookRingerHUD();
    QPLog(@"[silent] 选刀 set=%@ [%@] | get=%@ [%@] ⇒ %@",
          gQPRinger.setSel ? NSStringFromSelector(gQPRinger.setSel) : @"(没挑到)", setWhy,
          gQPRinger.getSel ? NSStringFromSelector(gQPRinger.getSel) : @"(没挑到)", getWhy,
          gQPRinger.available ? @"可用" : @"不可用");
}

BOOL QPSilentModeAvailable(void) {
    QPRingerProbe();
    return gQPRinger.available;
}

int QPSilentModeGet(void) {
    QPRingerProbe();
    if (!gQPRinger.getSel || !gQPRinger.getImp) return -1;
    id owner = [NSStringFromSelector(gQPRinger.getSel) isEqualToString:kQPRingerMuteGetAcc]
               ? gQPRinger.sb : gQPRinger.ringer;
    if (!owner) return -1;
    BOOL r = ((BOOL (*)(id, SEL))objc_msgSend)(owner, gQPRinger.getSel);
    return r ? 1 : 0;
}

static BOOL QPRingerGetSharesSetter(void);   // 定义在下面「滑块到底 = 真静音」那段

int QPSilentModeApply(BOOL on) {
    QPRingerProbe();
    if (!gQPRinger.setSel || !gQPRinger.setImp || !gQPRinger.ringer) return -1;

    int before = QPSilentModeGet();

    // 🔴 0.1.09：跟 Ring 的 `cmp` + `b.eq` 完全一样 —— 读回**状态已经等于目标**就不写。
    //    现场（用户原话）：「快捷面板的还是只要一调动铃声音量就会有提示，跟ring一样就好，
    //    就调到0，跟从0往上调，这两种情况有静音模式的开关提示就正常」。
    //    系统那把我们每写一次 `setRingerMuted:` 就弹一次提示，而"状态没变"的那次写
    //    唯一的效果就是弹一个提示 —— 所以总闸放这里：**所有 caller**（拖动、定时复原、
    //    定时重试、别的按钮）都不会再写出一次无变化的静音。
    // 🔴 只有「读刀和写刀同一个对象」才敢用这个读数：兜底读是 SpringBoard 的
    //    `_accessibilityIsRingerMuted`，跟写刀不同域，读成相同不代表真的相同。
    if (QPRingerGetSharesSetter() && before >= 0 && ((before ? 1 : 0) == (on ? 1 : 0))) {
        QPLog(@"[silent] 已经是%@ ⇒ 不写（状态没变，省一次「静音模式」提示）",
              on ? @"静音" : @"响铃");
        return 1;
    }

    BOOL sent = NO;
    if (gQPRinger.viaToggle) {
        // toggle 只能翻状态：先读现在是什么，跟目标不一样才翻一次。
        if (before < 0) return -1;      // 读不到就不许盲翻 —— 翻错了就是永久静音
        if ((before ? 1 : 0) != (on ? 1 : 0)) {
            // 🔴 0.1.13：标记只跟着**真发出去的那一刀**（"状态没变就不写"那条路不设）。
            sQPSilentWriteAt = [[NSProcessInfo processInfo] systemUptime];
            sQPSilentPromptPending = YES;
            ((void (*)(id, SEL))objc_msgSend)(gQPRinger.ringer, gQPRinger.setSel);
        }
        sent = YES;
    } else {
        sQPSilentWriteAt = [[NSProcessInfo processInfo] systemUptime];
        sQPSilentPromptPending = YES;
        ((void (*)(id, SEL, BOOL))objc_msgSend)(gQPRinger.ringer, gQPRinger.setSel, on);
        sent = YES;
    }

    // 🔴 写出去 ≠ 系统照做（0.0.89 那条教训）：立刻回读。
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

id<NSObject> QPVolumeObserve(void (^block)(QPVolumeChannel c, float v)) {
    if (!block) return nil;
    (void)QPVolumeProbe();
    return [[NSNotificationCenter defaultCenter] addObserverForName:kQPSysVolumeChanged
                                                             object:nil
                                                              queue:[NSOperationQueue mainQueue]
                                                         usingBlock:^(NSNotification *note) {
        NSDictionary *ui = note.userInfo;
        // 自己补发的广播：跳过回调，避免"写了又把自己条设一遍"的回声。
        if ([ui[kQPSysOurOwnPost] boolValue]) return;
        NSNumber *val = ui[kQPSysVolumeValueKey];
        NSString *cat = ui[kQPSysVolumeCategoryKey];
        if (![val isKindOfClass:[NSNumber class]]) return;

        // 🔴 只读诊断：系统在**控制中心/音量键**改音量时也会发这条广播。
        //    打一行 category+值（限流：每进程前 20 条），就能回答
        //    "控制中心那条铃声读的是哪个 category、什么口径" —— 单向同步的病因靠它定。
        static int sysLogCount = 0;
        if (sysLogCount < 20) {
            sysLogCount++;
            QPLog(@"[volume] 系统广播 category=%@ 值=%.3f(%d%%) ⇒ 通道%ld",
                  cat ?: @"(nil)", val.floatValue, (int)lroundf(val.floatValue * 100.0f),
                  (long)QPChannelForCategory(cat));
        }

        // 🔴 0.1.04：外部（控制中心 / 音量键 / 别的 App）动过音量之后，立刻把
        //    「我们按 category 问到的值」和「控制中心缓存的 effectiveVolume」摆在一起打一行。
        //    这是唯一能定量回答"面板跟控制中心差的到底是哪一号量"的东西 ——
        //    用户把控制中心拖到 0%，看这一行就知道系统里 Ringtone 原始值是 0 还是 0.062。
        //    只读，不改行为。
        QPVolumeLogSnapshot([NSString stringWithFormat:@"外部广播 %@=%.3f",
                             cat ?: @"(nil)", val.floatValue]);

        NSInteger ch = QPChannelForCategory(cat);
        if (ch < 0) return;      // 认不出的通道一律不管：**不**猜成媒体
        block((QPVolumeChannel)ch, MAX(0.0f, MIN(1.0f, val.floatValue)));
    }];
}

void QPVolumeUnobserve(id<NSObject> token) {
    if (!token) return;
    [[NSNotificationCenter defaultCenter] removeObserver:token];
}

#pragma mark - 铃声条到底 = 真静音（0.1.05，对齐 Ring 的 muteWithSlider）

/// 🔴 现场（0.1.04 侦察）：用户对比的「控制中心铃声」是 Ring（`com.yan.ring`）加的条。
///    Ring 跟我们用**同一对** API（`setVolumeTo:forCategory:` / `getVolume:forCategory:`），
///    但它的 `Root.plist` 里 `muteWithSlider` 默认 **True**：
///    滑块到 0% ⇒ `setRingerMuted:YES`（`SBRingerControl`），手机真的不响。
///    我们的条拖到底只是写到系统下限 0.0625 ⇒ **铃声还以 6% 响**。
///    ⇒ 「数字一样、后果不一样」，这才是"还是不一致"的实质。
///
/// 🔴 `sSliderMuted` 只记「这次静音是我们开的」：
///    开之前用户本来就静音（侧边拨片 / 别的插件）⇒ 不接管，离开底部也不替他关。
///    少了这条判断，拖一下滑块就会把用户自己的静音拨片状态改掉 —— 那是别人的开关。
static BOOL sQPRingtoneSliderMuted = NO;

/// 读刀和写刀是不是**同一个对象**上的（`SBRingerControl` 的 `isRingerMuted` / `setRingerMuted:`）。
///
/// 🔴 只有同一个对象，读回来的 0 才能当作「已经是响铃」，用来省掉一次注定重复的写
///    （系统每写一次 `setRingerMuted:` 就弹一次「静音模式」提示）。
///    兜底读是 SpringBoard 的 `_accessibilityIsRingerMuted` —— 跟写刀不是一个域，
///    读成 0 不代表真响铃；拿它去省那一刀，最坏是「以为复原了、其实还静音」，
///    比多弹一次提示严重得多（0.0.95 选刀时就是这么排的优先序）。
static BOOL QPRingerGetSharesSetter(void) {
    QPRingerProbe();
    if (!gQPRinger.getSel || !gQPRinger.setSel) return NO;
    return ![NSStringFromSelector(gQPRinger.getSel) isEqualToString:kQPRingerMuteGetAcc];
}

int QPRingtoneSliderMuteSync(BOOL atBottom) {
    if (!QPSilentModeAvailable()) return -1;      // 没有 setRingerMuted: 这把刀

    if (atBottom) {
        if (sQPRingtoneSliderMuted) return 1;     // 已经是我们开的：幂等，别反复一次 IPC
        int cur = QPSilentModeGet();
        if (cur == 1) {
            // 用户本来就静音：保持我们的"不接管"标记，离开底部时不能关它。
            QPLog(@"[volume] 铃声条到底：原本已静音 ⇒ 不接管（离开底部也不会替你关）");
            return 1;
        }
        int r = QPSilentModeApply(YES);
        // 🔴 0.1.08 修：**只要这把刀在（上面 `QPSilentModeAvailable` 已确认），就无条件记接管**。
        //    0.1.05~0.1.07 只在 r==1||r==0 时置位；一旦回读没验到（r==-1），
        //    下一帧 ValueChanged 又进来、又写一次 `setRingerMuted:` —— 系统**每写一次
        //    就弹一次「静音模式」提示**。这正是用户报的
        //    「快捷面板调铃声音量老是弹静音提示，Ring 只在 0 的两端才弹」（Ring 是 cmp+b.eq，状态没变不写）。
        //    回读没验到 ≠ 没生效；这里宁可接管（松手时还有一次纠错），
        //    也绝不能退化成"每帧重写一次"。
        sQPRingtoneSliderMuted = YES;
        QPLog(@"[volume] 铃声条到底 ⇒ 请求真静音 | %@ | 已由滑块接管（不再重复写）",
              r == 1 ? @"回读已生效"
                     : (r == 0 ? @"回读没验到，按已生效接管"
                               : @"回读相反，仍接管以免每帧重写"));
        return 1;
    }

    if (!sQPRingtoneSliderMuted) return 0;        // 不是我们开的，一律不碰
    // 🔴 0.1.08：离开底带前先看**事实**（不是看我们的标记）——
    //    用户可能已经用侧边拨片或别的插件复原了响铃。系统那把我们写着"关静音"，
    //    状态没变也照样弹一次「静音模式」提示（Ring 反汇编里 `cmp`+`b.eq` 正是为了躲这个）。
    // 🔴 但只有**读刀和写刀在同一个对象上**（`SBRingerControl` 的 isRingerMuted / setRingerMuted:）
    //    才敢用这个读数：兜底读是 SpringBoard 的 `_accessibilityIsRingerMuted`，
    //    它跟写刀不是一个域，读成 0 不代表真响铃 —— 拿它去省这一下，
    //    最坏结果是"用户以为复原了、其实还静音"（比多弹一次提示严重得多）。
    if (QPRingerGetSharesSetter() && QPSilentModeGet() == 0) {
        sQPRingtoneSliderMuted = NO;              // 已经不归我们管，标记跟着复位
        QPLog(@"[volume] 铃声条离开底部：系统已是响铃 ⇒ 不写（省一次静音提示）");
        return 0;
    }
    int r = QPSilentModeApply(NO);
    // 同一条纪律：无论回读结果，先把"归我们管"的标记清掉，别让复原也变成每帧重写。
    sQPRingtoneSliderMuted = NO;
    QPLog(@"[volume] 铃声条离开底部 ⇒ 复原响铃（那是我们开的）| %@",
          r == 1 ? @"回读已复原"
                 : (r == 0 ? @"回读没验到，按已复原处理"
                           : @"回读相反，仍复位以免每帧重写"));
    return 0;
}
