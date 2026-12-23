#import "QPConfig.h"
#import <UIKit/UIKit.h>
#import <pthread.h>
#import <stdio.h>
#import <sys/stat.h>
#import <unistd.h>

#pragma mark - 动作语义色（面板 / 设置页共用）

/// 8 个自定义动作色是固定 RGB（不随深浅 trait 变），静态缓存一次。
/// 格子复用 configureWithButton: 每次都会调 QPTintForAction，缓存后取色零分配（v0.1.62）。
static NSDictionary<NSString *, UIColor *> *QPCustomTints(void) {
    static NSDictionary<NSString *, UIColor *> *s_tints;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s_tints = @{
            @"locksound":  [UIColor colorWithRed:0.55 green:0.49 blue:0.76 alpha:1.0],
            @"zerowake":   [UIColor colorWithRed:0.85 green:0.45 blue:0.55 alpha:1.0],
            @"orientlock": [UIColor colorWithRed:0.45 green:0.55 blue:0.75 alpha:1.0],
            @"lowpower":   [UIColor colorWithRed:0.90 green:0.70 blue:0.20 alpha:1.0],
            @"record":     [UIColor colorWithRed:0.85 green:0.20 blue:0.22 alpha:1.0],
            @"recordmic":  [UIColor colorWithRed:0.72 green:0.15 blue:0.32 alpha:1.0],
            @"restartapp": [UIColor colorWithRed:0.42 green:0.72 blue:0.35 alpha:1.0],
            @"bluetooth":  [UIColor colorWithRed:0.30 green:0.55 blue:0.90 alpha:1.0],
        };
    });
    return s_tints;
}

/// 按钮按**动作**染色：同一个动作在面板上是什么感觉，列表里就是什么颜色。
/// 🔴 这是唯一真源。以前它 static 在 QPSettings.m 里，面板想跟只能再抄一遍 ⇒ 迟早漂移。
UIColor *QPTintForAction(NSString *action) {
    if ([action isEqualToString:@"app"])        return [UIColor systemBlueColor];
    if ([action isEqualToString:@"url"])        return [UIColor systemTealColor];
    if ([action isEqualToString:@"shortcut"])   return [UIColor systemOrangeColor];
    if ([action isEqualToString:@"menu"])       return [UIColor systemPurpleColor];
    if ([action isEqualToString:@"flashlight"]) return [UIColor systemPinkColor];
    if ([action isEqualToString:@"location"])   return [UIColor systemGreenColor];
    // 0.1.43：通知不亮屏 —— 橙色，与通知名（黄）/ 快捷指令（橙偏亮）区分开。
    if ([action isEqualToString:@"nowake"])  return [UIColor systemOrangeColor];
    // 0.1.44：锁屏/解锁提示音静音 —— 薰衣草紫；系统 12 个语义色都被前面的动作用完了。
    if ([action isEqualToString:@"locksound"]) return QPCustomTints()[@"locksound"];
    // 0.1.50：零唤醒动画 —— 玫瑰色，与手电筒粉 / 重启红 / 通知名黄都不撞。
    if ([action isEqualToString:@"zerowake"]) return QPCustomTints()[@"zerowake"];
    // 0.1.51：方向锁 —— 钢蓝色，与打开 App 的系统蓝 / VPN 薄荷 / Wi-Fi 青都分开。
    if ([action isEqualToString:@"orientlock"]) return QPCustomTints()[@"orientlock"];
    // 0.1.52：低电量模式 —— 琥珀色，与通知名黄 / 快捷指令橙都分开。
    if ([action isEqualToString:@"lowpower"]) return QPCustomTints()[@"lowpower"];
    // 0.1.54：录屏 —— 经典录制红；带麦用深玫红区分（都不撞重启红/零唤醒玫瑰）。
    if ([action isEqualToString:@"record"])    return QPCustomTints()[@"record"];
    if ([action isEqualToString:@"recordmic"]) return QPCustomTints()[@"recordmic"];
    // 0.1.55：重开当前应用 —— 青柠绿，与定位绿 / 薄荷 VPN / Wi-Fi 青 / 方向锁钢蓝都分开。
    if ([action isEqualToString:@"restartapp"]) return QPCustomTints()[@"restartapp"];
    // 0.1.58：蓝牙 —— 天蓝，与 Wi-Fi 青 / 薄荷 VPN / 青柠绿重启 / 定位绿都分开。
    if ([action isEqualToString:@"bluetooth"]) return QPCustomTints()[@"bluetooth"];
    // 0.1.40：Wi-Fi —— 青色，与定位绿 / VPN 薄荷 / 通知黄都不撞。
    if ([action isEqualToString:@"wifi"])     return [UIColor systemCyanColor];
    // 0.1.39：深浅模式 —— 棕色，不跟定位绿 / 薄荷绿 / 通知黄 / 快捷橙撞色。
    if ([action isEqualToString:@"dark"])    return [UIColor systemBrownColor];
    // 0.1.38：VPN 切换 —— 薄荷绿，与定位的绿、通知的黄、快捷指令的橙都不撞。
    if ([action isEqualToString:@"vpn"])     return [UIColor systemMintColor];
    // 0.1.36：通知名（发 Darwin 通知）—— 黄色铃铛，与橙（快捷指令）/粉（手电筒）都不撞。
    if ([action isEqualToString:@"notify"])     return [UIColor systemYellowColor];
    // 🔴 v0.0.83 漏了这一条：音量面板的格子当时退回灰色，跟「还没设置动作」的 lock 一个长相，
    //    用户在网格里分不出「这是音量面板」还是「这个格子没配好」。设置页那行也读这里。
    if ([action isEqualToString:@"volume"])     return [UIColor systemIndigoColor];
    if ([action isEqualToString:@"respring"])   return [UIColor systemRedColor];
    return [UIColor systemGrayColor];           // lock / 还没设置动作
}

#pragma mark - 日志

// 🔴 只追加 + 每进程一行会话头。
//    一次性现场最怕的就是「诊断件自己把证据截掉」：装完重启，第一写就把上次的日志清空，
//    现象与「没复现」完全同形。所以这里永远用 "a"，超限也不删，只由用户手动清。
void QPLog(NSString *fmt, ...) {
    if (!fmt) return;
    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);

    pthread_mutex_lock(&lock);
    FILE *fp = fopen(QP_LOG_F, "a");
    if (fp) {
        fputs(msg.UTF8String ?: "", fp);
        fputc('\n', fp);
        fclose(fp);
    }
    pthread_mutex_unlock(&lock);
}

void QPLogSessionBegin(void) {
    mkdir(QP_DIR, 0755);
    time_t now = time(NULL);
    struct tm tmv;
    localtime_r(&now, &tmv);
    QPLog(@"===== QuickPanel session begin pid=%d %04d-%02d-%02d %02d:%02d:%02d =====",
          getpid(), tmv.tm_year + 1900, tmv.tm_mon + 1, tmv.tm_mday,
          tmv.tm_hour, tmv.tm_min, tmv.tm_sec);
}

#pragma mark - QPButton

@implementation QPButton
+ (instancetype)buttonWithTitle:(NSString *)title
                         symbol:(NSString *)symbol
                         action:(NSString *)action
                          value:(NSString *)value {
    QPButton *b = [[QPButton alloc] init];
    b.title = title ?: @"";
    b.symbol = symbol ?: @"";
    b.action = action ?: @"";
    b.value = value ?: @"";
    return b;
}
- (NSString *)description {
    return [NSString stringWithFormat:@"<QPButton %@ %@:%@>", _title, _action, _value];
}
@end

#pragma mark - QPConfig

/// 把 plist 里的按钮数组解析成 QPButton 列表。
/// 🔴 逐项校验、剔坏留好：一个坏条目不许毁掉整份配置。
/// 🔴 递归深度封顶 2 层：子菜单里再开子菜单不会真的无限套下去。
static NSArray<QPButton *> *QPParseButtons(NSArray *raw, NSInteger depth) {
    NSMutableArray<QPButton *> *list = [NSMutableArray array];
    for (id item in raw) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *bd = (NSDictionary *)item;
        NSString *action = bd[@"action"];
        if (![action isKindOfClass:[NSString class]] || action.length == 0) continue;
        NSString *title  = [bd[@"title"] isKindOfClass:[NSString class]] ? bd[@"title"] : @"";
        NSString *symbol = [bd[@"symbol"] isKindOfClass:[NSString class]] ? bd[@"symbol"] : @"";
        NSString *value  = [bd[@"value"] isKindOfClass:[NSString class]] ? bd[@"value"] : @"";
        QPButton *b = [QPButton buttonWithTitle:title symbol:symbol action:action value:value];
        if ([bd[@"shortcutID"] isKindOfClass:[NSString class]]) {
            NSString *sid = (NSString *)bd[@"shortcutID"];
            if (sid.length) b.shortcutID = sid;
        }
        id sub = bd[@"items"];
        if (depth < 1 && [sub isKindOfClass:[NSArray class]]) {
            NSArray<QPButton *> *items = QPParseButtons(sub, depth + 1);
            if (items.count) b.items = items;   // 空子表 = 没有子菜单
        }
        [list addObject:b];
    }
    return list;
}

@implementation QPConfig {
    NSInteger _columns;
    double _maxHeightPercent;
    double _triggerDistance;
    BOOL _triggerStatusBar;
    BOOL _triggerHomeBar;
    BOOL _selfTestOnce;
    BOOL _runShortcutInPlace;
    BOOL _triggerVolumeKeys;
    BOOL _volumeKeyKeepsVolume;
    BOOL _showVolumePercent;
    BOOL _dismissOnOutsideTap;
    BOOL _restorePageOnMenuBack;
    NSString *_popStyle;
    double _popDuration;
    NSString *_anchorMode;
    NSInteger _sideColumns;
    NSArray<QPButton *> *_buttons;
    NSDictionary *_landscape;      // plist 的 landscape 字典（只覆盖出现的键）
    NSArray<QPButton *> *_landscapeButtons;
}

+ (instancetype)shared {
    static QPConfig *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [[QPConfig alloc] init];
        [s reload];
    });
    return s;
}

- (NSArray<QPButton *> *)defaultButtons {
    return @[
        [QPButton buttonWithTitle:@"手电筒" symbol:@"flashlight.on.fill" action:@"flashlight" value:@""],
        [QPButton buttonWithTitle:@"锁屏"   symbol:@"lock.fill"           action:@"lock"       value:@""],
        [QPButton buttonWithTitle:@"设置"   symbol:@"gear"                action:@"url"        value:@"App-Prefs:root"],
        [QPButton buttonWithTitle:@"相机"   symbol:@"camera.fill"        action:@"app"        value:@"com.apple.camera"],
        [QPButton buttonWithTitle:@"计算器" symbol:@"square.grid.2x2"    action:@"app"        value:@"com.apple.calculator"],
        [QPButton buttonWithTitle:@"重启桌面" symbol:@"arrow.clockwise"  action:@"respring"   value:@""],
    ];
}

- (void)reload {
    _columns = 4;
    _maxHeightPercent = 0.45;
    _triggerDistance = 70.0;
    _triggerStatusBar = NO;     // 默认不接管状态栏下拉 —— 那是控制中心唯一的入口
    _triggerHomeBar = YES;      // 内建 Home 条下拉默认接管；想全交给 Actra 就设 NO
    _selfTestOnce = YES;
    _runShortcutInPlace = YES;  // 快捷指令默认就地执行（不跳 App），见 QPShortcutRunner
    _triggerVolumeKeys = NO;    // 音量键默认不接管：那是系统唯一的音量调节入口
    _volumeKeyKeepsVolume = NO; // 接管后默认连音量一起吃掉（不出音量 HUD，更干净）
    _showVolumePercent = YES;   // 音量面板默认显示百分比（用户主动要的读数；关掉只剩液面高度）
    _dismissOnOutsideTap = YES; // 默认「点面板外就收起」：这是面板的主要退出方式，别默认改掉
    _restorePageOnMenuBack = NO; // 0.1.27：默认「从子菜单返回一律回第 1 页」（用户要的默认值）
    _popStyle = @"bouncy";      // 默认带一点回弹：v0.0.4 的 0.86 阻尼几乎看不出弹
    _popDuration = 0.40;
    _anchorMode = @"auto";      // 跟着触发来源走
    _sideColumns = 2;           // 竖排默认 2 列（窄卡片）
    _buttons = [self defaultButtons];

    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:@(QP_CONF)];
    if (![d isKindOfClass:[NSDictionary class]]) {
        // 没有配置文件是**正常状态**（首次安装），不是错误：用内置默认值。
        QPLog(@"[config] 无配置文件，使用内置默认 %lu 个按钮", (unsigned long)_buttons.count);
        return;
    }

    if ([d[@"columns"] isKindOfClass:[NSNumber class]]) {
        NSInteger v = [d[@"columns"] integerValue];
        if (v >= 2 && v <= 8) _columns = v;
    }
    if ([d[@"maxHeightPercent"] isKindOfClass:[NSNumber class]]) {
        double v = [d[@"maxHeightPercent"] doubleValue];
        if (v >= 0.2 && v <= 0.9) _maxHeightPercent = v;
    }
    if ([d[@"triggerDistance"] isKindOfClass:[NSNumber class]]) {
        double v = [d[@"triggerDistance"] doubleValue];
        if (v >= 20 && v <= 400) _triggerDistance = v;
    }
    if ([d[@"selfTestOnce"] isKindOfClass:[NSNumber class]]) {
        _selfTestOnce = [d[@"selfTestOnce"] boolValue];
    }
    if ([d[@"triggerStatusBar"] isKindOfClass:[NSNumber class]]) {
        // 🔴 键缺失默认 NO 才算兑现「控制中心还能用」这句话：
        //    `boolForKey` 那种默认 NO 的写法在这里恰好是对的，
        //    但反过来写（默认 YES）就会静默吃掉控制中心，所以这里显式判键存在。
        _triggerStatusBar = [d[@"triggerStatusBar"] boolValue];
    }
    if ([d[@"triggerHomeBar"] isKindOfClass:[NSNumber class]]) {
        _triggerHomeBar = [d[@"triggerHomeBar"] boolValue];
    }
    if ([d[@"runShortcutInPlace"] isKindOfClass:[NSNumber class]]) {
        // 🔴 键缺失时默认 YES 才兑现「点了不会跳 App」这句话 ——
        //    默认值写在 reload 里，这里只在键真的存在时才覆盖。
        _runShortcutInPlace = [d[@"runShortcutInPlace"] boolValue];
    }
    if ([d[@"triggerVolumeKeys"] isKindOfClass:[NSNumber class]]) {
        _triggerVolumeKeys = [d[@"triggerVolumeKeys"] boolValue];
    }
    if ([d[@"volumeKeyKeepsVolume"] isKindOfClass:[NSNumber class]]) {
        _volumeKeyKeepsVolume = [d[@"volumeKeyKeepsVolume"] boolValue];
    }
    if ([d[@"dismissOnOutsideTap"] isKindOfClass:[NSNumber class]]) {
        // 🔴 键缺失默认 YES（默认值写在上面的 init 段），只在键真的存在时覆盖 ——
        //    写成无条件 boolValue 会让"没写过这个键"变成"用户明确关掉了"，升级上来的老用户突然点外面不收了。
        _dismissOnOutsideTap = [d[@"dismissOnOutsideTap"] boolValue];
    }
    if ([d[@"showVolumePercent"] isKindOfClass:[NSNumber class]]) {
        // 🔴 键缺失默认 YES（默认值写在上面那行），这里只在键真的存在时才覆盖 ——
        //    别写成 `[d[@"showVolumePercent"] boolValue]` 无条件覆盖，那会让"没写过这个键"
        //    变成"用户明确关掉了百分比"，升级上来的老用户突然看不到数字。
        _showVolumePercent = [d[@"showVolumePercent"] boolValue];
    }
    if ([d[@"restorePageOnMenuBack"] isKindOfClass:[NSNumber class]]) {
        _restorePageOnMenuBack = [d[@"restorePageOnMenuBack"] boolValue];
    }
    if ([d[@"popStyle"] isKindOfClass:[NSString class]]) {
        // 只认 `popStyleIDs` 里的那些：写错就退回默认并记一行 —— 一个错字不许让面板弹不出来。
        // 🔴 提示语里的候选名单必须**从同一个源拼出来**：原来这里硬写着
        //    「soft/bouncy/elastic/none」，加档位时必然跟 QPSettings 那边漂开，
        //    而漂开的表现是「选了新档 → 重启后回到默认」，日志还看不出为什么。
        NSString *v = [(NSString *)d[@"popStyle"] lowercaseString];
        if ([[QPConfig popStyleIDs] containsObject:v]) {
            _popStyle = v;
        } else {
            QPLog(@"[config] popStyle=%@ 不认识（%@）⇒ 用默认 %@",
                  v, [[QPConfig popStyleIDs] componentsJoinedByString:@"/"], _popStyle);
        }
    }
    if ([d[@"anchorMode"] isKindOfClass:[NSString class]]) {
        NSString *v = [(NSString *)d[@"anchorMode"] lowercaseString];
        if ([v isEqualToString:@"auto"] || [v isEqualToString:@"bottom"] || [v isEqualToString:@"top"] ||
            [v isEqualToString:@"left"] || [v isEqualToString:@"right"]) {
            _anchorMode = v;
        } else {
            QPLog(@"[config] anchorMode=%@ 不认识（auto/bottom/top/left/right）⇒ 用默认 %@", v, _anchorMode);
        }
    }
    if ([d[@"sideColumns"] isKindOfClass:[NSNumber class]]) {
        NSInteger v = [d[@"sideColumns"] integerValue];
        if (v >= 2 && v <= 4) _sideColumns = v;
    }
    if ([d[@"popDuration"] isKindOfClass:[NSNumber class]]) {
        double v = [d[@"popDuration"] doubleValue];
        if (v >= 0.10 && v <= 1.00) _popDuration = v;
        else QPLog(@"[config] popDuration=%.2f 超出 0.10~1.00 ⇒ 用默认 %.2f", v, _popDuration);
    }

    NSArray *raw = d[@"buttons"];
    if ([raw isKindOfClass:[NSArray class]] && raw.count > 0) {
        NSArray<QPButton *> *list = QPParseButtons(raw, 0);
        if (list.count) _buttons = list;
    }

    // 横屏覆盖：只认出现的键，没写的键继续用竖屏值（字段级覆盖，不做整份替换）。
    NSDictionary *ls = d[@"landscape"];
    _landscape = [ls isKindOfClass:[NSDictionary class]] ? ls : nil;
    _landscapeButtons = nil;
    NSArray *lsButtons = _landscape[@"buttons"];
    if ([lsButtons isKindOfClass:[NSArray class]] && lsButtons.count) {
        _landscapeButtons = QPParseButtons(lsButtons, 0);
    }
    QPLog(@"[config] 已载入 columns=%ld maxH=%.2f trigger=%.0f homeBar=%d statusBar=%d pop=%@/%.2fs anchor=%@ side=%ld buttons=%lu selfTest=%d inPlace=%d volKeys=%d/%d volPct=%d outside=%d backPage=%d",
          (long)_columns, _maxHeightPercent, _triggerDistance, (int)_triggerHomeBar,
          (int)_triggerStatusBar, _popStyle, _popDuration, _anchorMode, (long)_sideColumns,
          (unsigned long)_buttons.count, (int)_selfTestOnce, (int)_runShortcutInPlace,
          (int)_triggerVolumeKeys, (int)_volumeKeyKeepsVolume, (int)_showVolumePercent,
          (int)_dismissOnOutsideTap, (int)_restorePageOnMenuBack);
}

- (NSInteger)columns { return _columns; }
- (double)maxHeightPercent { return _maxHeightPercent; }
- (double)triggerDistance { return _triggerDistance; }
- (BOOL)triggerStatusBar { return _triggerStatusBar; }
- (BOOL)triggerHomeBar { return _triggerHomeBar; }
- (BOOL)selfTestOnce { return _selfTestOnce; }
- (BOOL)runShortcutInPlace { return _runShortcutInPlace; }
- (BOOL)triggerVolumeKeys { return _triggerVolumeKeys; }
- (BOOL)volumeKeyKeepsVolume { return _volumeKeyKeepsVolume; }
- (BOOL)showVolumePercent { return _showVolumePercent; }
- (BOOL)dismissOnOutsideTap { return _dismissOnOutsideTap; }
- (BOOL)restorePageOnMenuBack { return _restorePageOnMenuBack; }
- (NSString *)popStyle { return _popStyle; }
- (double)popDuration { return _popDuration; }
- (NSString *)anchorMode { return _anchorMode; }
- (NSInteger)sideColumns { return _sideColumns; }

+ (NSArray<NSString *> *)popStyleIDs {
    static NSArray<NSString *> *ids = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // 顺序 = 设置页行序：先四档老档位（别动顺序，用户的位置记忆在里面），
        // 再挂三档果冻。果冻三者必须**肉眼可分**，否则就是三个假选项：
        //   jelly    竖向颤三下、幅度 7.5%、慢（布丁）
        //   jellyhard 竖向颤两下、幅度 12.5%、快（橡皮糖）
        //   jellywob  横向颤三下、幅度 6%、中速（左右晃）
        ids = @[ @"soft", @"bouncy", @"elastic", @"none",
                 @"jelly", @"jellyhard", @"jellywob" ];
    });
    return ids;
}

+ (BOOL)isLandscape {
    UIWindowScene *scene = nil;
    for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
        if ([sc isKindOfClass:[UIWindowScene class]] && sc.activationState == UISceneActivationStateForegroundActive) {
            scene = (UIWindowScene *)sc;
            break;
        }
    }
    CGSize size = scene ? scene.coordinateSpace.bounds.size : [UIScreen mainScreen].bounds.size;
    return size.width > size.height;
}

/// 横屏覆盖的通用取值：键必须是 NSNumber / NSString，类型不对就回落竖屏值。
static NSNumber *QPNumberOrNil(id v) { return [v isKindOfClass:[NSNumber class]] ? v : nil; }

- (NSInteger)effectiveColumns {
    if ([QPConfig isLandscape]) {
        NSNumber *v = QPNumberOrNil(_landscape[@"columns"]);
        if (v) { NSInteger n = v.integerValue; if (n >= 2 && n <= 10) return n; }
    }
    return _columns;
}

- (NSInteger)effectiveSideColumns {
    if ([QPConfig isLandscape]) {
        NSNumber *v = QPNumberOrNil(_landscape[@"sideColumns"]);
        if (v) { NSInteger n = v.integerValue; if (n >= 2 && n <= 4) return n; }
    }
    return _sideColumns;
}

- (double)effectiveMaxHeightPercent {
    if ([QPConfig isLandscape]) {
        NSNumber *v = QPNumberOrNil(_landscape[@"maxHeightPercent"]);
        if (v) { double d = v.doubleValue; if (d >= 0.20 && d <= 0.90) return d; }
    }
    return _maxHeightPercent;
}

- (NSString *)effectiveAnchorMode {
    if ([QPConfig isLandscape]) {
        id v = _landscape[@"anchorMode"];
        if ([v isKindOfClass:[NSString class]]) {
            NSString *m = [(NSString *)v lowercaseString];
            if ([m isEqualToString:@"auto"] || [m isEqualToString:@"bottom"] ||
                [m isEqualToString:@"top"] || [m isEqualToString:@"left"] ||
                [m isEqualToString:@"right"]) return m;
        }
    }
    return _anchorMode;
}

- (NSArray<QPButton *> *)effectiveButtons {
    if ([QPConfig isLandscape] && _landscapeButtons.count) return _landscapeButtons;
    return _buttons;
}
- (NSArray<QPButton *> *)buttons { return _buttons; }

@end
