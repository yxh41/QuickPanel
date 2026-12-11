#import "QPAppIcon.h"
#import <objc/message.h>
#import <objc/runtime.h>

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

static UIImage *QPImageFromData(id data) {
    if (![data isKindOfClass:[NSData class]]) return nil;
    NSData *d = (NSData *)data;
    if (d.length < 16) return nil;                  // 一眼就不像图的数据，别交给解码器
    return [UIImage imageWithData:d];
}

#pragma mark - 取图标

/// 四条候选路径，按「一次调用能拿到最完整图」的顺序排。
///
/// 🔴 为什么要四条：这些都是私有入口，哪个在 iOS 16 上消失、哪个改了参数，
///    没法在没有反汇编的情况下断言。**逐条签名校验 + 逐条失败继续**，
///    比赌一条稳；而且失败只是「图标变回首字母」，不会崩、不会假成功。
///    真的四条都不通，调用方会收到 nil，界面照实说「自动取不到」。
static UIImage *QPLoadAppIcon(NSString *bundleId) {
    // ① UIKit 的类方法：一条就给出「已带圆角、尺寸正确」的 App 图标。
    //    历史上（iOS 8~14）它在 SpringBoard 里一直可用；format 用 2、scale 用屏 scale。
    Class uiCls = [UIImage class];
    SEL s1 = NSSelectorFromString(@"_applicationIconImageForBundleIdentifier:format:scale:");
    Method m1 = class_getInstanceMethod(object_getClass(uiCls), s1);   // 类方法在元类上
    if (QPAcceptsIdIntDouble(m1)) {
        id img = ((id (*)(id, SEL, id, int, double))objc_msgSend)(uiCls, s1, bundleId, 2, 2.0);
        if ([img isKindOfClass:[UIImage class]]) return (UIImage *)img;
    }

    // ②③④ 走 LaunchServices：先拿到这个 bundle 的 proxy，再按三种形状问它要图标。
    Class wsCls = NSClassFromString(@"LSApplicationWorkspace");
    if (!wsCls) return nil;
    SEL wsSel = NSSelectorFromString(@"defaultWorkspace");
    if (!QPAcceptsNoArg(class_getClassMethod(wsCls, wsSel))) return nil;
    id ws = ((id (*)(id, SEL))objc_msgSend)(wsCls, wsSel);
    if (!ws) return nil;

    SEL appSel = NSSelectorFromString(@"applicationForBundleIdentifier:");
    if (!QPAcceptsOneObject(class_getInstanceMethod(object_getClass(ws), appSel))) return nil;
    id proxy = ((id (*)(id, SEL, id))objc_msgSend)(ws, appSel, bundleId);
    if (!proxy) return nil;
    Class proxyCls = object_getClass(proxy);

    // ② -iconForInterfaceStyle:（iOS 13+，直接返回 UIImage）
    SEL s2 = NSSelectorFromString(@"iconForInterfaceStyle:");
    Method m2 = class_getInstanceMethod(proxyCls, s2);
    if (QPAcceptsOneInteger(m2)) {
        id img = ((id (*)(id, SEL, long long))objc_msgSend)(proxy, s2, 0);
        if ([img isKindOfClass:[UIImage class]]) return (UIImage *)img;
    }

    // ③ -iconDataForVariant:（返回 PNG/JPEG 的 NSData）
    SEL s3 = NSSelectorFromString(@"iconDataForVariant:");
    Method m3 = class_getInstanceMethod(proxyCls, s3);
    if (QPAcceptsOneInteger(m3)) {
        UIImage *img = QPImageFromData(((id (*)(id, SEL, unsigned int))objc_msgSend)(proxy, s3, 2));
        if (img) return img;
    }

    // ④ -iconDataForVariant:withOptions:
    SEL s4 = NSSelectorFromString(@"iconDataForVariant:withOptions:");
    Method m4 = class_getInstanceMethod(proxyCls, s4);
    if (QPAcceptsIntId(m4)) {
        UIImage *img = QPImageFromData(((id (*)(id, SEL, unsigned int, id))objc_msgSend)(proxy, s4, 2, nil));
        if (img) return img;
    }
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
        QPLog(@"[icon] 取不到 App 图标 %@（四条路都不通 ⇒ 退回符号/首字母）", bundleId);
    }
    return img;
}

@end

UIImage *QPResolvedButtonIcon(QPButton *b, CGFloat pt) {
    if (!b) return nil;

    // ① 手配了符号 ⇒ 用手配的那个。图标选择页第一行「自动」就是把这个字段清空。
    if (b.symbol.length) {
        UIImageSymbolConfiguration *cfg =
            [UIImageSymbolConfiguration configurationWithPointSize:pt weight:UIImageSymbolWeightMedium];
        UIImage *img = [UIImage systemImageNamed:b.symbol withConfiguration:cfg];
        if (img) return img;
        // 符号名写错（手改 plist 手滑）⇒ 别直接放弃：App 类还能用真实图标救回来。
    }

    // ② 「打开 App」这一类：用 App 自己的图标。
    if ([b.action isEqualToString:@"app"] && b.value.length) {
        UIImage *icon = [QPAppIcon iconForBundleIdentifier:b.value];
        // 🔴 原图渲染：App 图标是彩色的，套上模板色会变成一个单色剪影。
        if (icon) return [icon imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
    }
    return nil;
}
