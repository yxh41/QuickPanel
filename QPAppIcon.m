#import "QPAppIcon.h"
#import <objc/message.h>
#import <objc/runtime.h>
#import <math.h>          // round()：显式写，别指望 CoreGraphics 顺手带进来

#pragma mark - 缓存

/// bundleId ⇒ UIImage / NSNull。
/// 🔴 **取不到的也要记**（存 NSNull）：不然列表每刷新一次就再试四条私有路径一遍，
///    而"取不到"这件事在一台设备上基本是稳定的（bundleId 写错 / App 没装）。
static NSCache *QPAppIconCache(void) {
    static NSCache *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [[NSCache alloc] init];
        cache.countLimit = 96;      // 面板最多几十个按钮；原尺寸图不大，但也别无限留
    });
    return cache;
}

#pragma mark - 签名侦察（不猜参数形状）

/// 把 type encoding 压成「只留类型字符」：去掉偏移数字，把 `@"类名"` 归一成 `@`。
/// 例：`@24@0:8i16` ⇒ `@@:i`；`@40@0:8@"NSString"16i24d32` ⇒ `@@:@id`（带下划线名）。
/// 结构体 / 联合 / 数组 / block 一律返回 nil —— 那些形状我不打算调，别硬猜。
static NSString *QPShrinkTypes(const char *types) {
    if (!types) return nil;
    NSMutableString *out = [NSMutableString string];
    for (const char *p = types; *p; p++) {
        char ch = *p;
        if ((ch >= '0' && ch <= '9') || ch == '-' || ch == '+') continue;
        if (ch == '"') {                       // 跳过 @"ClassName" / @?<...> 里的名字
            p++;
            while (*p && *p != '"') p++;
            if (!*p) return nil;
            continue;
        }
        if (ch == '{' || ch == '(' || ch == '[' || ch == '?' || ch == 'b') return nil;
        [out appendFormat:@"%c", ch];
    }
    return out;
}

static BOOL QPIsIntegerCode(unichar c) {
    return (c == 'i' || c == 'I' || c == 'q' || c == 'Q' ||
            c == 's' || c == 'S' || c == 'c' || c == 'C' ||
            c == 'l' || c == 'L');
}

/// 签名 = 「返回对象 + 一个整数参数」。
/// 🔴 猜错参数形状的代价不是异常，是 **SIGSEGV** —— `@try` 兜不住，SpringBoard 当场没了。
///    所以这里判得死板一点：形状不认识就当这条路不存在，宁可不取图标。
static BOOL QPAcceptsOneInteger(Method m) {
    if (!m) return NO;
    NSString *sig = QPShrinkTypes(method_getTypeEncoding(m));
    if (sig.length != 4) return NO;                 // 返回 / self / _cmd / 一个参数
    if (![sig hasPrefix:@"@@:"]) return NO;
    return QPIsIntegerCode([sig characterAtIndex:3]);
}

/// 签名 = 「返回对象 + (对象, 整数, double)」。UIKit 那条类方法就是这形状。
static BOOL QPAcceptsIdIntDouble(Method m) {
    if (!m) return NO;
    NSString *sig = QPShrinkTypes(method_getTypeEncoding(m));
    if (sig.length != 5) return NO;
    if (![sig hasPrefix:@"@@:@"]) return NO;
    return QPIsIntegerCode([sig characterAtIndex:3]) && [sig characterAtIndex:4] == 'd';
}

/// 签名 = 「返回对象 + (整数, 对象)」。
static BOOL QPAcceptsIntId(Method m) {
    if (!m) return NO;
    NSString *sig = QPShrinkTypes(method_getTypeEncoding(m));
    if (sig.length != 5) return NO;
    if (![sig hasPrefix:@"@@:"]) return NO;
    return QPIsIntegerCode([sig characterAtIndex:3]) && [sig characterAtIndex:4] == '@';
}

/// 签名 = 「返回对象 + 一个对象参数」。
static BOOL QPAcceptsOneObject(Method m) {
    if (!m) return NO;
    NSString *sig = QPShrinkTypes(method_getTypeEncoding(m));
    return sig.length == 4 && [sig isEqualToString:@"@@:@"];
}

/// 签名 = 「返回对象 + 无参数」（类方法 defaultWorkspace 就是这形状）。
static BOOL QPAcceptsNoArg(Method m) {
    if (!m) return NO;
    NSString *sig = QPShrinkTypes(method_getTypeEncoding(m));
    return sig.length == 3 && [sig isEqualToString:@"@@:"];
}

/// 前置声明：诊断函数（在上面）和主路径（在下面）都要用它。
/// 🔴 C99 不允许隐式函数声明，少这一行就是 `implicit declaration` + ARC 下的一串连带报错。
static id QPLoadProxy(NSString *bundleId);

static UIImage *QPImageFromData(id data) {
    if (![data isKindOfClass:[NSData class]]) return nil;
    NSData *d = (NSData *)data;
    if (d.length < 16) return nil;                  // 一眼就不像图的数据，别交给解码器
    return [UIImage imageWithData:d];
}

#pragma mark - 兜底：直接读 App bundle 里的图标文件

/// 从 proxy 的 bundleURL 目录里挑一张最像「主图标」的 png。
///
/// 🔴 这条路**一个私有图标 API 都不用**，只要 `-[LSApplicationProxy bundleURL]`（那是个普通
///    属性，v0.0.31 的日志已经证明 LS 这条路是通的：打开 App 一直靠它）。
///    所以哪怕系统把图标服务整套换掉，这条路还能给出一张能看的图。
///    代价：拿到的可能是 60x60 的平铺图（不像图标服务那样给大图），以及只用 Assets.car
///    的新 App 里根本没有 png —— 那两种情况下继续退回符号。
static UIImage *QPImageFromBundleFiles(id proxy) {
    if (!proxy) return nil;
    SEL urlSel = NSSelectorFromString(@"bundleURL");
    if (!QPAcceptsNoArg(class_getInstanceMethod(object_getClass(proxy), urlSel))) return nil;
    id url = ((id (*)(id, SEL))objc_msgSend)(proxy, urlSel);
    if (![url isKindOfClass:[NSURL class]]) return nil;
    NSString *dir = [(NSURL *)url path];
    if (dir.length == 0) return nil;

    NSArray<NSString *> *names = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:NULL];
    if (names.count == 0) return nil;

    // 打分挑图：60x60 是主图标，@3x 比 @2x 清楚；20x20/29x29 那些是设置页/通知用的小图。
    NSString *best = nil;
    NSInteger bestScore = 0;
    for (NSString *n in names) {
        if (![n hasPrefix:@"AppIcon"]) continue;
        if (![n.pathExtension.lowercaseString isEqualToString:@"png"]) continue;
        NSInteger score = 1;
        if ([n rangeOfString:@"60x60"].location != NSNotFound) score += 4;
        if ([n rangeOfString:@"@3x"].location != NSNotFound) score += 3;
        else if ([n rangeOfString:@"@2x"].location != NSNotFound) score += 2;
        if (score > bestScore) { bestScore = score; best = n; }
    }
    if (!best) return nil;

    UIImage *img = [UIImage imageWithContentsOfFile:[dir stringByAppendingPathComponent:best]];
    // 太小的（角标、20x20 之类）放大到 30pt 会糊，宁可不给。
    if (img.size.width < 30.0 || img.size.height < 30.0) return nil;
    return img;
}

#pragma mark - 诊断（只在全部候选失败时打一行）

static NSString *QPSig4(Method m) {
    if (!m) return @"无";
    return QPShrinkTypes(method_getTypeEncoding(m)) ?: @"?";
}

/// 把某个类（含最多两层父类）里名字带 icon 的方法列出来。
/// 🔴 只在**全部候选都失败**时调一次：类方法表是最能一锤定音的现场。
///    但也正因为它是全类遍历，必须只点名一个类 + 过滤关键字 + 条数上限
///    （notifybox 0.2.3 在 constructor 里遍历所有类，当场崩过）。
static NSString *QPDescIconMethods(Class cls) {
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    int depth = 0;
    for (Class c = cls; c && c != [NSObject class] && depth < 3; c = class_getSuperclass(c), depth++) {
        unsigned int n = 0;
        Method *list = class_copyMethodList(c, &n);
        if (!list) continue;
        for (unsigned int i = 0; i < n && out.count < 14; i++) {
            NSString *sel = NSStringFromSelector(method_getName(list[i]));
            if ([sel rangeOfString:@"icon" options:NSCaseInsensitiveSearch].location == NSNotFound) continue;
            [out addObject:[NSString stringWithFormat:@"%@.%@(%@)", NSStringFromClass(c), sel, QPSig4(list[i])]];
        }
        free(list);
    }
    return out.count ? [out componentsJoinedByString:@" "] : @"(这个类里没有带 icon 的方法)";
}

/// 全部候选失败时的现场：每一环「在不在、长什么形状」逐项打出来。
/// 🔴 这里**每一步也要过签名门**：诊断件不许自己成为崩溃源 —— 主路径因为形状不对才跳过它，
///    诊断再硬调一次就等于把跳过的那次崩溃补上了。
static void QPLogIconProbe(NSString *bundleId) {
    Method m1 = class_getInstanceMethod(object_getClass([UIImage class]),
                NSSelectorFromString(@"_applicationIconImageForBundleIdentifier:format:scale:"));

    Class proxyCls = NSClassFromString(@"LSApplicationProxy");
    Method clsAppM = proxyCls ? class_getClassMethod(proxyCls, NSSelectorFromString(@"applicationProxyForIdentifier:")) : NULL;

    Class wsCls = NSClassFromString(@"LSApplicationWorkspace");
    SEL dwSel = NSSelectorFromString(@"defaultWorkspace");
    Method dwM = wsCls ? class_getClassMethod(wsCls, dwSel) : NULL;
    id ws = QPAcceptsNoArg(dwM) ? ((id (*)(id, SEL))objc_msgSend)(wsCls, dwSel) : nil;
    SEL appSel = NSSelectorFromString(@"applicationForBundleIdentifier:");
    Method appM = ws ? class_getInstanceMethod(object_getClass(ws), appSel) : NULL;

    id proxy = QPLoadProxy(bundleId);

    QPLog(@"[icon] 诊断 %@ | UIImage.icon=%@ | LSProxy=%@ +appProxy=%@ | WS=%@ dw=%@ app=%@ | proxy=%@ | ISIcon=%@",
          bundleId,
          QPSig4(m1),
          proxyCls ? @"有" : @"没有",
          QPSig4(clsAppM),
          wsCls ? @"有" : @"没有",
          QPSig4(dwM),
          QPSig4(appM),
          proxy ? NSStringFromClass(object_getClass(proxy)) : @"nil",
          NSClassFromString(@"ISIcon") ? @"有" : @"没有");

    if (proxy) {
        QPLog(@"[icon] 诊断 %@ 类里带 icon 的方法：%@", bundleId, QPDescIconMethods(object_getClass(proxy)));
        QPLog(@"[icon] 诊断 %@ bundleURL=%@", bundleId,
              QPAcceptsNoArg(class_getInstanceMethod(object_getClass(proxy), NSSelectorFromString(@"bundleURL")))
                  ? @"有" : @"没有");
    } else if (wsCls) {
        QPLog(@"[icon] 诊断 WS 里带 icon 的方法：%@", QPDescIconMethods(wsCls));
    }
}

#pragma mark - 取图标

/// 四条候选路径，按「一次调用能拿到最完整图」的顺序排。
///
/// 🔴 为什么要四条：这些都是私有入口，哪个在 iOS 16 上消失、哪个改了参数，
///    没法在没有反汇编的情况下断言。**逐条签名校验 + 逐条失败继续**，
///    比赌一条稳；而且失败只是「图标变回首字母」，不会崩、不会假成功。
///    真的四条都不通，调用方会收到 nil，界面照实说「自动取不到」。
/// 拿这个 bundle 的 LSApplicationProxy。**两条来源都试**。
///
/// 🔴 顺序是有依据的，不是我随手排的：
///    `+[LSApplicationProxy applicationProxyForIdentifier:]` 是 Apple Wiki 记录的**现代**形状
///    （那份文档里 LSApplicationProxy 只剩下 localizedName / bundleURL / containerURL 这些属性，
///    一个 icon 方法都没有）；workspace 的 `-applicationForBundleIdentifier:` 是**旧**形状。
///    旧形状在新系统上被删掉完全可能 —— 那正是 v0.0.31 四条路全灭的头号嫌疑。
static id QPLoadProxy(NSString *bundleId) {
    Class proxyCls = NSClassFromString(@"LSApplicationProxy");
    SEL clsSel = NSSelectorFromString(@"applicationProxyForIdentifier:");
    if (proxyCls && QPAcceptsOneObject(class_getClassMethod(proxyCls, clsSel))) {
        id p = ((id (*)(id, SEL, id))objc_msgSend)(proxyCls, clsSel, bundleId);
        if (p) return p;
    }

    Class wsCls = NSClassFromString(@"LSApplicationWorkspace");
    SEL dwSel = NSSelectorFromString(@"defaultWorkspace");
    if (!QPAcceptsNoArg(class_getClassMethod(wsCls, dwSel))) return nil;
    id ws = ((id (*)(id, SEL))objc_msgSend)(wsCls, dwSel);
    if (!ws) return nil;
    SEL appSel = NSSelectorFromString(@"applicationForBundleIdentifier:");
    if (!QPAcceptsOneObject(class_getInstanceMethod(object_getClass(ws), appSel))) return nil;
    return ((id (*)(id, SEL, id))objc_msgSend)(ws, appSel, bundleId);
}

static UIImage *QPLoadAppIcon(NSString *bundleId) {
    // ① UIKit 的类方法：一条就给出「已带圆角、尺寸正确」的 App 图标。
    //    format 只是个整数枚举，形状已经过签名门 ⇒ 换取值试是安全、有界的枚举，
    //    不是「再猜一遍参数形状」。10 是社区片段里实际取到微信图标用的值；2/0/1 是老写法。
    Class uiCls = [UIImage class];
    SEL s1 = NSSelectorFromString(@"_applicationIconImageForBundleIdentifier:format:scale:");
    Method m1 = class_getInstanceMethod(object_getClass(uiCls), s1);   // 类方法在元类上
    if (QPAcceptsIdIntDouble(m1)) {
        for (NSNumber *fmt in @[ @10, @2, @0, @1 ]) {
            id img = ((id (*)(id, SEL, id, int, double))objc_msgSend)(uiCls, s1, bundleId, fmt.intValue, 2.0);
            if ([img isKindOfClass:[UIImage class]]) return (UIImage *)img;
        }
    }

    // ②③④⑤ 先拿 proxy（两条来源），再按三种形状问它要图标，最后退到读 bundle 里的文件。
    id proxy = QPLoadProxy(bundleId);
    if (!proxy) return nil;             // bundleId 不存在（App 没装 / 写错）—— 后面几条也都没戏
    Class proxyCls = object_getClass(proxy);

    // ② -iconForInterfaceStyle:（iOS 13+，直接返回 UIImage）
    SEL s2 = NSSelectorFromString(@"iconForInterfaceStyle:");
    Method m2 = class_getInstanceMethod(proxyCls, s2);
    if (QPAcceptsOneInteger(m2)) {
        id img = ((id (*)(id, SEL, long long))objc_msgSend)(proxy, s2, 0);
        if ([img isKindOfClass:[UIImage class]]) return (UIImage *)img;
    }

    // ③ -iconDataForVariant:（返回 PNG/JPEG 的 NSData）
    //    variant 同样是个整数枚举：0~3 逐个试，拿到能用为止。
    SEL s3 = NSSelectorFromString(@"iconDataForVariant:");
    Method m3 = class_getInstanceMethod(proxyCls, s3);
    if (QPAcceptsOneInteger(m3)) {
        for (NSNumber *v in @[ @2, @1, @0, @3 ]) {
            UIImage *img = QPImageFromData(((id (*)(id, SEL, unsigned int))objc_msgSend)(proxy, s3, v.unsignedIntValue));
            if (img) return img;
        }
    }

    // ④ -iconDataForVariant:withOptions:
    SEL s4 = NSSelectorFromString(@"iconDataForVariant:withOptions:");
    Method m4 = class_getInstanceMethod(proxyCls, s4);
    if (QPAcceptsIntId(m4)) {
        for (NSNumber *v in @[ @2, @1, @0, @3 ]) {
            UIImage *img = QPImageFromData(
                ((id (*)(id, SEL, unsigned int, id))objc_msgSend)(proxy, s4, v.unsignedIntValue, nil));
            if (img) return img;
        }
    }

    // ⑤ 一个私有图标 API 都不用：直接读 .app 里的 AppIcon*.png。
    //    图标服务被系统换掉时，这一条是唯一还站得住的（只要 LS 还能拿到 bundleURL）。
    UIImage *fileIcon = QPImageFromBundleFiles(proxy);
    if (fileIcon) return fileIcon;

    return nil;
}

@implementation QPAppIcon

+ (UIImage *)iconForBundleIdentifier:(NSString *)bundleId {
    if (![bundleId isKindOfClass:[NSString class]] || bundleId.length == 0) return nil;

    NSCache *cache = QPAppIconCache();
    id hit = [cache objectForKey:bundleId];
    if (hit) return (hit == [NSNull null]) ? nil : (UIImage *)hit;

    UIImage *img = nil;
    @try {          // 私有入口万一抛异常（LaunchServices 连接问题），不能把 SpringBoard 带走
        img = QPLoadAppIcon(bundleId);
    } @catch (NSException *e) {
        img = nil;
    }
    [cache setObject:(img ?: (id)[NSNull null]) forKey:bundleId];
    if (!img) {
        // 每个 bundleId 每个进程只说一次（缓存在上面挡着，不会刷屏）。
        // 这条日志有用：用户报「图标没变」时，能一眼分清是「没走进这条路」还是「走到了但取不到」。
        QPLog(@"[icon] 取不到 App 图标 %@（五条路都不通 ⇒ 退回符号/首字母）", bundleId);
        // 再补一行现场：每一环在不在、方法是什么形状。下一版要改哪一条，靠这一行说了算。
        QPLogIconProbe(bundleId);
    }
    return img;
}

@end

/// App 图标的圆角比例：30pt ↔ 8pt，与设置页左徽章同一个数。
/// 🔴 只在这里定义一次。两个显示端各写一个魔数 ⇒ 迟早一个圆一个方
///    （v0.0.33 就是这样：设置页徽章 8pt 圆角，面板裸 UIImageView 零圆角）。
static const CGFloat QPAppIconCornerRatio = 8.0 / 30.0;

CGFloat QPAppIconCornerRadius(CGFloat side) {
    if (side <= 0.0) return 0.0;
    return round(side * QPAppIconCornerRatio);
}

UIImage *QPResolvedButtonIconEx(QPButton *b, CGFloat pt, BOOL *outIsAppIcon) {
    if (outIsAppIcon) *outIsAppIcon = NO;
    if (!b) return nil;

    // ① 手配了符号 ⇒ 用手配的那个。图标选择页第一行「自动」就是把这个字段清空。
    if (b.symbol.length) {
        // ①-a 带 `@` 前缀 = 内置自绘图标（系统符号里根本没有这些图形，比如蓝牙符文）。
        UIImage *builtin = QPImageForBuiltinIcon(b.symbol, pt);
        if (builtin) return builtin;            // outIsAppIcon 保持 NO：自绘图不是 App 图标，不该切圆角

        UIImageSymbolConfiguration *cfg =
            [UIImageSymbolConfiguration configurationWithPointSize:pt weight:UIImageSymbolWeightMedium];
        UIImage *img = [UIImage systemImageNamed:b.symbol withConfiguration:cfg];
        if (img) return img;

        // ①-c 旧值兼容：v0.0.40 之前存的是裸名 `bluetooth`，那时系统取不到、那一格是空白。
        //     🔴 只在系统符号失败之后才试 —— 次序不能反，否则系统哪天真提供了同名符号，
        //        我们也会一直画自己那份，看起来像"系统的图标没生效"。
        builtin = QPImageForBuiltinIcon([@"@" stringByAppendingString:b.symbol], pt);
        if (builtin) return builtin;
        // 符号名写错（手改 plist 手滑）⇒ 别直接放弃：App 类还能用真实图标救回来。
    }

    // ② 「打开 App」这一类：用 App 自己的图标。
    if ([b.action isEqualToString:@"app"] && b.value.length) {
        UIImage *icon = [QPAppIcon iconForBundleIdentifier:b.value];
        // 🔴 原图渲染：App 图标是彩色的，套上模板色会变成一个单色剪影。
        if (icon) {
            if (outIsAppIcon) *outIsAppIcon = YES;      // 由这里说了算，调用方别再自己猜
            return [icon imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
        }
    }
    return nil;
}

UIImage *QPResolvedButtonIcon(QPButton *b, CGFloat pt) {
    return QPResolvedButtonIconEx(b, pt, NULL);
}

#pragma mark - 内置图标（自己画，不依赖系统符号）

/// 取 `@` 后面的键名。不带 `@` 前缀一律返回 nil ——
/// 🔴 这条是「系统符号优先」的守卫：不带前缀的名字必须先让系统符号去试，
///    否则系统哪天真的提供了同名符号，我们也永远画自己那份（看起来像"系统图标没生效"）。
static NSString *QPBuiltinKeyName(NSString *name) {
    if (![name isKindOfClass:[NSString class]]) return nil;
    if (![name hasPrefix:@"@"]) return nil;
    NSString *key = [name substringFromIndex:1];
    return key.length ? key : nil;
}

/// 蓝牙标志 = 卢恩字母 ᚼ（Hagall，左半）叠加 ᛒ（Bjarkan，右半）。Bluetooth SIG 注册的图形就是它 ⇒ SF Symbols 不提供。
/// 画法：竖中线 + 右侧上下两个三角（ᛒ）+ 从中心交叉点向左上/左下各一条斜线（ᚼ 的左半）。
/// 🔴 v0.1.58 只画了右半边（像半个蓝牙）；0.1.59 照用户给的官方图补上左侧两条斜线，才是完整标志。
///
/// 🔴 几何只在这里写一次，全部按 `s` 归一化（0..1 乘 s），线宽也跟着 s 走 ——
///    这样 15pt（设置页徽章）和 20pt（图标页）用的是同一份形状，不会一大一小两套。
static void QPDrawBluetoothRune(CGContextRef cg, CGFloat s) {
    CGContextSetLineWidth(cg, s * 0.085);
    CGContextSetLineCap(cg, kCGLineCapRound);
    CGContextSetLineJoin(cg, kCGLineJoinRound);

    CGContextMoveToPoint(cg, s * 0.50, s * 0.06);      // 竖中线
    CGContextAddLineToPoint(cg, s * 0.50, s * 0.94);

    CGContextMoveToPoint(cg, s * 0.50, s * 0.06);      // 上半三角（ᛒ 右半）
    CGContextAddLineToPoint(cg, s * 0.80, s * 0.30);
    CGContextAddLineToPoint(cg, s * 0.50, s * 0.50);

    CGContextMoveToPoint(cg, s * 0.50, s * 0.94);      // 下半三角（ᛒ 右半）
    CGContextAddLineToPoint(cg, s * 0.80, s * 0.70);
    CGContextAddLineToPoint(cg, s * 0.50, s * 0.50);

    CGContextMoveToPoint(cg, s * 0.50, s * 0.50);      // 左上半斜线（ᚼ 左半，v0.1.59 补）
    CGContextAddLineToPoint(cg, s * 0.18, s * 0.33);
    CGContextMoveToPoint(cg, s * 0.50, s * 0.50);      // 左下半斜线（ᚼ 左半，v0.1.59 补）
    CGContextAddLineToPoint(cg, s * 0.18, s * 0.67);

    CGContextStrokePath(cg);
}

/// 🔴 新增一个内置图标**只改这一个函数**：键名 + 绘制函数，返回 YES。
///    键名清单不另外维护一份 —— 两份清单的下场是「判定说有、画不出来」。
///    `cg` 传 NULL = **只问"这个键登记了没有"**（`QPIsBuiltinIcon` 就是这么用的），不画。
static BOOL QPBuiltinDraw(NSString *key, CGContextRef cg, CGFloat s) {
    if ([key isEqualToString:@"bluetooth"]) {
        if (cg) QPDrawBluetoothRune(cg, s);
        return YES;
    }
    return NO;
}

BOOL QPIsBuiltinIcon(NSString *name) {
    NSString *key = QPBuiltinKeyName(name);
    if (!key.length) return NO;
    // 判「有没有」和「画不画得出」走同一个函数：不会出现"筛的时候说有、画的时候空"。
    return QPBuiltinDraw(key, NULL, 0.0);
}

NSString *QPIconDisplayName(NSString *name) {
    if (![name isKindOfClass:[NSString class]]) return @"";
    if ([name hasPrefix:@"@"]) return [name substringFromIndex:1];
    return name;
}

UIImage *QPImageForBuiltinIcon(NSString *name, CGFloat pt) {
    NSString *key = QPBuiltinKeyName(name);
    if (!key.length) return nil;
    if (pt <= 0.0) pt = 20.0;
    CGFloat side = ceil(pt);            // 取整：半个像素的边长会让线宽落在非整数上，描边发虚

    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.opaque = NO;                     // 底色透明：徽章底色由显示端给
    UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc]
        initWithSize:CGSizeMake(side, side) format:fmt];

    __block BOOL drew = NO;
    UIImage *img = [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [[UIColor blackColor] setStroke];   // template 图：真正的颜色由 tintColor 决定
        drew = QPBuiltinDraw(key, ctx.CGContext, side);
    }];
    // 🔴 未知键 ⇒ 返回 nil，**不留一张空白图**：调用方会继续去试系统符号，
    //    而"一张透明的图"在界面上就是一个空徽章，谁也看不出是名字写错了。
    if (!drew || !img) return nil;
    return [img imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}
