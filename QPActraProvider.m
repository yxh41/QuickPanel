#import "QPActraProvider.h"
#import "QPConfig.h"
#import "QPAction.h"
#import "QPPanel.h"

// 🔴🔴 只 import 头，**绝不引用 ActraPluginManager 的类符号 / 协议符号**。
//    - 引用类符号 ⇒ 链接期 `_OBJC_CLASS_$_ActraPluginManager` 未定义；
//    - 在 @interface 上写 `<ActraActionProvider>` ⇒ 会发出 `_OBJC_PROTOCOL_$_ActraActionProvider`
//      这个数据引用，同样要链接期解析。
//    SDK 文档也是这么要求的：用 NSClassFromString 拿管理器，「不要直接引用管理器的类符号」。
//    协议一致性改成**运行期补**（class_addProtocol + NSProtocolFromString，见 start）。
#import "ActraPlugin.h"

#import <objc/runtime.h>
#import <CoreFoundation/CoreFoundation.h>

static NSString *const kQPActraPluginID = @"com.yxh41.quickpanel";
static const NSUInteger kQPActraMaxActions = 64;    // SDK 上限

@implementation QPActraProvider {
    // actionId ⇒ 面板按钮。performAction 只认这张表，不去猜 id 结构。
    NSMutableDictionary<NSString *, QPButton *> *_actionButtons;
}

+ (instancetype)shared {
    static QPActraProvider *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[QPActraProvider alloc] init]; });
    return s;
}

/// 取管理器。转成 `id` 再发消息，避免编译器为 `[ActraPluginManager sharedManager]`
/// 生成类符号引用。
static id QPActraManager(void) {
    Class cls = NSClassFromString(@"ActraPluginManager");
    if (!cls) return nil;
    if (![cls respondsToSelector:@selector(sharedManager)]) {
        QPLog(@"[actra] ActraPluginManager 缺 sharedManager ⇒ Actra 版本不匹配");
        return nil;
    }
    return [(id)cls sharedManager];
}

#pragma mark - 注册

static void QPActraReadyCallback(CFNotificationCenterRef center, void *observer,
                                 CFStringRef name, const void *object,
                                 CFDictionaryRef userInfo) {
    // 通知会重复发送（配置切换后还会再来一次），所以注册必须是幂等的：
    // 始终用**同一个提供者对象**去注册＝更新定义。
    dispatch_async(dispatch_get_main_queue(), ^{
        QPLog(@"[actra] 收到 ready 通知 ⇒ 重试注册");
        [QPActraProvider registerNow];
    });
}

+ (void)start {
    NSString *bid = [NSBundle mainBundle].bundleIdentifier;
    if (![bid isEqualToString:@"com.apple.springboard"]) {
        QPLog(@"[actra] 当前进程 %@ 不是 SpringBoard ⇒ 不注册", bid);
        return;
    }
    if (!NSClassFromString(@"ActraPluginManager")) {
        // 没装 Actra 是**正常情况**，不是错误：本插件本来就能独立工作。
        QPLog(@"[actra] 未检测到 Actra ⇒ 跳过注册（插件独立可用）");
        return;
    }

    // 运行期补协议一致性：这样即使 Actra 用 conformsToProtocol: 校验也能过，
    // 而我们的二进制里不带任何 Actra 符号。
    Protocol *proto = NSProtocolFromString(@"ActraActionProvider");
    if (proto) {
        BOOL added = class_addProtocol([QPActraProvider class], proto);
        QPLog(@"[actra] class_addProtocol(ActraActionProvider) ⇒ %@", added ? @"成功" : @"已存在/失败");
    } else {
        QPLog(@"[actra] NSProtocolFromString(ActraActionProvider) 为 nil ⇒ 只靠方法实现，不做协议声明");
    }

    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL,
                                    QPActraReadyCallback,
                                    (__bridge CFStringRef)ActraPluginsReadyNotification, NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);

    // 构造函数里先挂通知再提交一次注册，不依赖 dylib 加载顺序。
    dispatch_async(dispatch_get_main_queue(), ^{
        [QPActraProvider registerNow];
    });
}

+ (BOOL)registerNow {
    id mgr = QPActraManager();
    if (!mgr) {
        // sharedManager 在非主线程 / Actra 未就绪时返回 nil，这是文档写明的行为，
        // 等 ready 通知再试，不打成错误。
        QPLog(@"[actra] sharedManager 返回 nil ⇒ 等 ready 通知重试");
        return NO;
    }
    NSError *err = nil;
    // 🔴 显式转成 id<ActraActionProvider>：我们故意**不**在 @interface 上写协议声明
    //    （那会发出 _OBJC_PROTOCOL_$_ActraActionProvider 数据引用，链接期要解析）。
    //    协议一致性是运行期用 class_addProtocol 补的，这里只是让类型检查过得去。
    BOOL ok = [(ActraPluginManager *)mgr registerProvider:(id<ActraActionProvider>)[QPActraProvider shared]
                                                    error:&err];
    if (ok) {
        QPLog(@"[actra] 注册 %@ 成功", kQPActraPluginID);
    } else {
        // 定义校验失败时要给出**字段路径**，否则「注册失败」四个字无法定位是哪一项不合法。
        NSString *path = err.userInfo[ActraPluginErrorFieldPathKey];
        QPLog(@"[actra] 注册失败 code=%ld %@ 字段=%@",
              (long)err.code, err.localizedDescription, path ?: @"(无)");
    }
    return ok;
}

#pragma mark - 定义

- (NSDictionary<NSString *, id> *)providerDefinition {
    NSMutableArray<NSDictionary *> *actions = [NSMutableArray array];
    _actionButtons = [NSMutableDictionary dictionary];

    // 面板本身的通用动作：不依赖按钮配置，永远可用。
    [actions addObject:@{@"id": @"panel.toggle",
                         @"title": @"快捷面板 · 开/关",
                         @"description": @"展开或收起快捷面板",
                         @"symbolName": @"square.grid.2x2.fill"}];
    [actions addObject:@{@"id": @"panel.show",
                         @"title": @"快捷面板 · 展开",
                         @"symbolName": @"chevron.up.square.fill"}];
    // 位置由**动作**决定，不由我们去猜 triggerIdentifier：
    // 「这个手势是从哪来的」只有用户在 Actra 里知道，编一套关键词启发式迟早猜错，
    // 而猜错的表现是面板从错误的方向飞出来。让他选一次，比我们猜一百次准。
    [actions addObject:@{@"id": @"panel.show.top",
                         @"title": @"快捷面板 · 从顶部展开",
                         @"description": @"横排，适合绑状态栏下拉",
                         @"symbolName": @"arrow.down.to.line"}];
    [actions addObject:@{@"id": @"panel.show.bottom",
                         @"title": @"快捷面板 · 从底部展开",
                         @"description": @"横排，适合绑 Home 条/底部手势",
                         @"symbolName": @"arrow.up.to.line"}];
    [actions addObject:@{@"id": @"panel.show.left",
                         @"title": @"快捷面板 · 从左侧展开",
                         @"description": @"竖排，适合绑音量键/左侧边缘",
                         @"symbolName": @"arrow.right.to.line"}];
    [actions addObject:@{@"id": @"panel.show.right",
                         @"title": @"快捷面板 · 从右侧展开",
                         @"description": @"竖排，适合绑右侧边缘",
                         @"symbolName": @"arrow.left.to.line"}];
    [actions addObject:@{@"id": @"panel.hide",
                         @"title": @"快捷面板 · 收起",
                         @"symbolName": @"chevron.down.square.fill"}];
    // 音量面板：绑手势一步到位的入口。
    // 🔴 单独给一个 `panel.volume` 而不是让用户在 Actra 里去找「按钮.N」：
    //    按钮序号会随他在面板里增删按钮而变（button.3 可能明天就是别的功能），
    //    挂到手势上的东西不能有这种漂移。
    [actions addObject:@{@"id": @"panel.volume",
                         @"title": @"音量面板 · 展开",
                         @"description": @"媒体 / 铃声 / 亮度三条，卡片内展开",
                         @"symbolName": @"slider.horizontal.3"}];

    NSArray<QPButton *> *buttons = [QPConfig shared].buttons;
    NSUInteger idx = 0;
    for (QPButton *b in buttons) {
        if (actions.count >= kQPActraMaxActions) {
            QPLog(@"[actra] 动作已达上限 %lu ⇒ 其余按钮不注册", (unsigned long)kQPActraMaxActions);
            break;
        }
        idx++;
        // 🔴 不可逆动作**不对外注册**：Actra 触发没有二次确认的界面，
        //    把 respring 挂到手势上＝一个误触就黑屏。宁可少一个动作。
        if ([[b.action lowercaseString] isEqualToString:@"respring"]) {
            QPLog(@"[actra] 跳过不可逆动作第 %lu 个（%@）", (unsigned long)idx, b.title);
            continue;
        }
        // id 规则（SDK 文档）：只允许字母数字点下划线连字符、点分段非空、≤128 字符。
        NSString *aid = [NSString stringWithFormat:@"button.%lu", (unsigned long)idx];
        NSString *title = b.title.length ? b.title : [NSString stringWithFormat:@"按钮 %lu", (unsigned long)idx];
        NSString *symbol = b.symbol.length ? b.symbol : @"app.fill";
        if (symbol.length > 128) symbol = @"app.fill";
        [actions addObject:@{@"id": aid, @"title": title, @"symbolName": symbol}];
        _actionButtons[aid] = b;
    }

    QPLog(@"[actra] 定义已生成：%lu 个动作（8 通用 + %lu 按钮）",
          (unsigned long)actions.count, (unsigned long)_actionButtons.count);

    return @{
        @"sdkVersion": @1,
        @"id": kQPActraPluginID,
        @"title": @"快捷面板",
        @"actions": actions,
    };
}

#pragma mark - 可用性

- (BOOL)isActionAvailable:(NSString *)actionIdentifier {
    if ([actionIdentifier hasPrefix:@"panel."]) return YES;
    return _actionButtons[actionIdentifier] != nil;
}

#pragma mark - 执行

- (void)performAction:(NSString *)actionIdentifier
           parameters:(NSDictionary<NSString *, id> *)parameters
              context:(NSDictionary<NSString *, id> *)context
           completion:(ActraPluginCompletion)completion {
    // SDK 保证在主线程回调；这里仍显式兜一次，因为 UIWindow 只能在主线程动。
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self performAction:actionIdentifier parameters:parameters context:context completion:completion];
        });
        return;
    }

    NSString *inv = context[@"invocationIdentifier"];
    NSString *trigger = context[@"triggerIdentifier"];
    QPLog(@"[actra] 执行 %@（invocation=%@ trigger=%@）",
          actionIdentifier, inv ?: @"(无)", trigger ?: @"(无)");

    void (^finish)(ActraPluginResult, NSString *) = ^(ActraPluginResult r, NSString *msg) {
        if (completion) completion(r, msg);
    };

    if ([actionIdentifier isEqualToString:@"panel.toggle"]) {
        BOOL ok = [[QPQuickPanel shared] toggle];
        finish(ok ? ActraPluginResultSuccess : ActraPluginResultUnavailable,
               ok ? nil : @"面板窗口没能创建，详见 qp.log");
        return;
    }
    if ([actionIdentifier hasPrefix:@"panel.show."]) {
        NSString *tail = [actionIdentifier substringFromIndex:([@"panel.show." length])];
        QPAnchor a = QPAnchorAuto;
        if ([tail isEqualToString:@"top"])         a = QPAnchorTop;
        else if ([tail isEqualToString:@"bottom"])  a = QPAnchorBottom;
        else if ([tail isEqualToString:@"left"])    a = QPAnchorLeft;
        else if ([tail isEqualToString:@"right"])   a = QPAnchorRight;
        if (a == QPAnchorAuto) {
            finish(ActraPluginResultFailed, [NSString stringWithFormat:@"未知位置 %@", tail]);
            return;
        }
        BOOL ok = [[QPQuickPanel shared] showFrom:a];
        finish(ok ? ActraPluginResultSuccess : ActraPluginResultUnavailable,
               ok ? nil : @"面板窗口没能创建，详见 qp.log");
        return;
    }
    if ([actionIdentifier isEqualToString:@"panel.show"]) {
        BOOL ok = [[QPQuickPanel shared] show];
        finish(ok ? ActraPluginResultSuccess : ActraPluginResultUnavailable,
               ok ? nil : @"面板窗口没能创建，详见 qp.log");
        return;
    }
    if ([actionIdentifier isEqualToString:@"panel.volume"]) {
        BOOL ok = [[QPQuickPanel shared] showVolume];
        finish(ok ? ActraPluginResultSuccess : ActraPluginResultUnavailable,
               ok ? nil : @"面板窗口没能创建，详见 qp.log");
        return;
    }
    if ([actionIdentifier isEqualToString:@"panel.hide"]) {
        [[QPQuickPanel shared] hide];
        finish(ActraPluginResultSuccess, nil);
        return;
    }

    QPButton *b = _actionButtons[actionIdentifier];
    if (!b) {
        // 配置换了、这个 id 已经不在了 ⇒ 如实说「不可用」，不要假装成功。
        finish(ActraPluginResultUnavailable, @"该按钮已不在当前配置里，重新在 Actra 里选一次动作");
        return;
    }
    BOOL ok = [QPAction performButton:b];
    finish(ok ? ActraPluginResultSuccess : ActraPluginResultFailed,
           ok ? nil : [NSString stringWithFormat:@"「%@」执行失败，详见 qp.log", b.title]);
}

@end
