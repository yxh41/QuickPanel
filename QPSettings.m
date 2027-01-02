#import "QPSettings.h"
#import "QPStore.h"
#import "QPConfig.h"
#import "QPTriggerZoneViewController.h"
#import "QPShortcutCatalog.h"
#import "QPShortcutRunner.h"
#import "QPVolumeKeyTrigger.h"
#import "QPAppIcon.h"
#import "QPAction.h"
#import <math.h>

#pragma mark - 取值：全部过一遍类型

// 🔴 文档来自用户手写的 plist，任何键的类型都可能不是你想的那个。
//    直接 `[doc[@"popStyle"] isEqualToString:]` 在它是 NSNumber 时会
//    `unrecognized selector` 直接把 SpringBoard 带走 —— 一个错字的配置不该值一次崩溃。
static NSString *QPStr(NSDictionary *d, NSString *key, NSString *fallback) {
    id v = d[key];
    return [v isKindOfClass:[NSString class]] ? (NSString *)v : fallback;
}
static double QPDbl(NSDictionary *d, NSString *key, double fallback) {
    id v = d[key];
    return [v isKindOfClass:[NSNumber class]] ? [(NSNumber *)v doubleValue] : fallback;
}
static BOOL QPBool(NSDictionary *d, NSString *key, BOOL fallback) {
    id v = d[key];
    return [v isKindOfClass:[NSNumber class]] ? [(NSNumber *)v boolValue] : fallback;
}

#pragma mark - 静态表

/// 档位 id 的**唯一真源在 QPConfig**（落盘校验也用同一份）。这里只做一层薄包装，
/// 让本文件所有 `QPPopStyleIDs()` 调用点不必改。
static NSArray<NSString *> *QPPopStyleIDs(void) { return [QPConfig popStyleIDs]; }

/// 档位数 = 行数 - 1（最后一行是时长滑块）。
/// 🔴 这个数以前在 4 个地方各写一个 `4`（行数 / 行高 / 建档 / 点选），加第五档时
///    只要有一处漏改，症状不是崩溃而是「第 5 行点了没反应」或「行高错」。
static NSInteger QPPopStyleCount(void) { return (NSInteger)QPPopStyleIDs().count; }

static NSString *QPPopStyleTitle(NSString *sid) {
    NSString *n = @"回弹（默认）";
    if ([sid isEqualToString:@"soft"])         n = @"稳（几乎不回弹）";
    else if ([sid isEqualToString:@"elastic"]) n = @"弹性（回弹两下）";
    else if ([sid isEqualToString:@"none"])    n = @"无动画";
    else if ([sid isEqualToString:@"jelly"])   n = @"果冻·软（颤三下）";
    else if ([sid isEqualToString:@"jellyhard"]) n = @"果冻·硬（颤两下）";
    else if ([sid isEqualToString:@"jellywob"]) n = @"果冻·晃（左右）";
    return [NSString stringWithFormat:@"%@ · %@", sid, n];
}

/// 每档一个图标。🔴 必须**按 id 查**，不能像以前那样按下标取数组：
///    以前是 `shapes[(NSUInteger)ip.row]`，只有 4 个元素 ⇒ 加档位到第 5 行就越界崩。
///    按 id 查还有个好处：以后删档 / 调序，图标跟着 id 走，不会错位。
static NSArray<NSString *> *QPPopStyleIcon(NSString *sid) {
    if ([sid isEqualToString:@"soft"])      return @[ @"circle" ];
    if ([sid isEqualToString:@"bouncy"])    return @[ @"arrow.up.arrow.down" ];
    if ([sid isEqualToString:@"elastic"])   return @[ @"waveform" ];
    if ([sid isEqualToString:@"none"])      return @[ @"minus" ];
    if ([sid isEqualToString:@"jelly"])     return @[ @"drop" ];
    if ([sid isEqualToString:@"jellyhard"]) return @[ @"bolt" ];
    return @[ @"arrow.left.and.right" ];    // jellywob
}

static NSArray<NSString *> *QPAnchorIDs(void) {
    return @[ @"auto", @"bottom", @"top", @"left", @"right" ];
}

static NSString *QPAnchorTitle(NSString *aid) {
    if ([aid isEqualToString:@"bottom"]) return @"底部（横排）";
    if ([aid isEqualToString:@"top"])    return @"顶部（横排）";
    if ([aid isEqualToString:@"left"])   return @"左侧（竖排）";
    if ([aid isEqualToString:@"right"])  return @"右侧（竖排）";
    return @"自动 · 跟着触发来源";
}

/// 与 `QPAnchorIDs()` **一一对应**的符号名（顺序必须跟着改，否则图标会指错行）。
static NSArray<NSString *> *QPAnchorSymbols(void) {
    return @[ @"arrow.triangle.2.circlepath", @"arrow.down.to.line", @"arrow.up.to.line",
              @"arrow.left.to.line", @"arrow.right.to.line" ];
}

static NSArray<NSString *> *QPActionIDs(void) {
    // 0.1.31：定位开关进动作选择列表。放在手电筒后面 —— 两个都是「按一下切换 + 格子显示开/关」。
    // 0.1.36：发 Darwin 通知（value = 通知名）—— 只认通知名、没有 URL scheme 的插件靠它唤起。
    return @[ @"app", @"url", @"shortcut", @"menu", @"volume", @"lock", @"flashlight", @"location", @"vpn", @"dark", @"wifi", @"nowake", @"locksound", @"zerowake", @"orientlock", @"lowpower", @"record", @"recordmic", @"restartapp", @"bluetooth", @"notify", @"respring" ];
}

static NSString *QPActionTitle(NSString *aid) {
    if ([aid isEqualToString:@"app"])        return @"打开 App（值 = bundleId）";
    if ([aid isEqualToString:@"url"])        return @"打开 URL（值 = 链接）";
    if ([aid isEqualToString:@"shortcut"])   return @"运行快捷指令（值 = 指令名）";
    if ([aid isEqualToString:@"menu"])       return @"子菜单（子项在 config.plist 的 items 里写）";
    if ([aid isEqualToString:@"volume"])     return @"音量面板（媒体/铃声/亮度，卡片内展开）";
    if ([aid isEqualToString:@"lock"])       return @"锁屏";
    if ([aid isEqualToString:@"flashlight"]) return @"手电筒（切换，格子显示开/关）";
    if ([aid isEqualToString:@"location"])   return @"定位服务（切换，格子显示开/关）";
    if ([aid isEqualToString:@"vpn"])        return @"VPN 开关（切换；自动选已启用/上次用的配置）";
    if ([aid isEqualToString:@"dark"])       return @"深浅模式（切换；格子显示深/浅）";
    if ([aid isEqualToString:@"wifi"])       return @"Wi-Fi（切换，格子显示开/关；读不到状态就不动）";
    if ([aid isEqualToString:@"nowake"])     return @"通知不亮屏（切换；开时格子描边）";
    if ([aid isEqualToString:@"locksound"])  return @"锁屏声音（系统开关；格子显示系统当前开/关）";
    if ([aid isEqualToString:@"zerowake"])   return @"零唤醒动画（切换；开时格子描边）";
    if ([aid isEqualToString:@"orientlock"]) return @"方向锁（切换；格子显示系统当前锁定状态）";
    if ([aid isEqualToString:@"lowpower"])   return @"低电量模式（切换；格子显示系统当前开/关）";
    if ([aid isEqualToString:@"record"])     return @"录屏（点一下开始/停止，不带麦；格子显示系统录制状态）";
    if ([aid isEqualToString:@"recordmic"])  return @"录屏·带麦（点一下开始/停止；首次可能要麦克风授权）";
    if ([aid isEqualToString:@"bluetooth"])  return @"蓝牙（切换，格子显示开/关；读不到状态就不动）";
    if ([aid isEqualToString:@"restartapp"]) return @"重开当前应用（杀掉前台 App 再重新打开）";
    if ([aid isEqualToString:@"notify"])     return @"发 Darwin 通知（值 = 通知名）";
    if ([aid isEqualToString:@"respring"])   return @"重启桌面（会二次确认）";
    return aid.length ? aid : @"(未设置)";
}

static BOOL QPActionNeedsValue(NSString *aid) {
    return [aid isEqualToString:@"app"] || [aid isEqualToString:@"url"] || [aid isEqualToString:@"shortcut"]
        || [aid isEqualToString:@"notify"];
}

static NSArray<NSDictionary *> *QPButtonTemplates(void) {
    // 🔴 「打开 App」类模板的 symbol 一律留空 = 自动用 App 自己的图标。
    //    以前这里写 `camera.fill` / `square.grid.2x2`，看着挺像回事，但用户添加完
    //    看到的还是通用符号 —— 手挑图标那一步根本不该存在。
    return @[
        @{ @"title": @"锁屏",     @"symbol": @"lock.fill",         @"action": @"lock",       @"value": @"" },
        @{ @"title": @"手电筒",   @"symbol": @"flashlight.on.fill", @"action": @"flashlight", @"value": @"" },
        @{ @"title": @"定位",     @"symbol": @"location.fill",      @"action": @"location",   @"value": @"" },
        @{ @"title": @"相机",     @"symbol": @"",                  @"action": @"app",        @"value": @"com.apple.camera" },
        @{ @"title": @"计算器",   @"symbol": @"",                  @"action": @"app",        @"value": @"com.apple.calculator" },
        @{ @"title": @"设置",     @"symbol": @"gear",              @"action": @"url",        @"value": @"App-Prefs:root" },
        // 0.1.65：Slip（轻窗）设置入口 —— 发 Darwin 通知给 SpringBoard 里的 Slip
        @{ @"title": @"Slip 设置", @"symbol": @"gear", @"action": @"notify", @"value": @"com.yxh41.slip.settings" },
        // 0.1.66：Slip（轻窗）把当前全屏的 App 一键收成浮窗 —— 同一个 Darwin 通道，Slip 侧自己取前台 bundleID
        @{ @"title": @"Slip 浮窗", @"symbol": @"rectangle.on.rectangle", @"action": @"notify", @"value": @"com.yxh41.slip.floatFrontmost" },
        // 0.1.67：把当前全屏的 App 直接收成右上角悬挂小窗（Slip 侧现取前台 bundleID）
        @{ @"title": @"Slip 右上悬挂", @"symbol": @"arrow.up.right.square", @"action": @"notify", @"value": @"com.yxh41.slip.dockTopRightFrontmost" },
        // 0.1.67：分屏时弹 App 选择器，重新选一个 App 替换上分屏
        @{ @"title": @"Slip 换上分屏", @"symbol": @"arrow.triangle.swap", @"action": @"notify", @"value": @"com.yxh41.slip.replaceTopSplit" },
        // 0.1.38：VPN 一格一键，值留空 —— 选哪条配置由系统状态和上次记忆决定。
        @{ @"title": @"VPN",     @"symbol": @"network",        @"action": @"vpn",      @"value": @"" },
        // 0.1.39：深浅模式一格一键，值留空 —— 当前深/浅由系统 trait 读出来。
        @{ @"title": @"深浅模式", @"symbol": @"circle.lefthalf.filled", @"action": @"dark",   @"value": @"" },
        @{ @"title": @"Wi-Fi",   @"symbol": @"wifi",               @"action": @"wifi",      @"value": @"" },
        @{ @"title": @"通知不亮屏", @"symbol": @"bell.slash",       @"action": @"nowake",    @"value": @"" },
        @{ @"title": @"锁屏声音", @"symbol": @"speaker.slash.fill", @"action": @"locksound", @"value": @"" },
        @{ @"title": @"零唤醒动画", @"symbol": @"hare.fill", @"action": @"zerowake", @"value": @"" },
        @{ @"title": @"方向锁",   @"symbol": @"lock.rotation", @"action": @"orientlock", @"value": @"" },
        @{ @"title": @"低电量",   @"symbol": @"battery.25",    @"action": @"lowpower",   @"value": @"" },
        // 0.1.54：录屏两个变体，值留空 —— 点一下 start/stop，格子读 isRecording 真值。
        @{ @"title": @"录屏",     @"symbol": @"record.circle",  @"action": @"record",     @"value": @"" },
        @{ @"title": @"带麦录屏", @"symbol": @"mic.fill",       @"action": @"recordmic",  @"value": @"" },
        @{ @"title": @"蓝牙",     @"symbol": @"@bluetooth",     @"action": @"bluetooth",  @"value": @"" },
        // 0.1.55：重开当前应用 —— 值留空，前台 App 由 SpringBoard 当前前台决定。
        @{ @"title": @"重开应用", @"symbol": @"arrow.clockwise.circle", @"action": @"restartapp", @"value": @"" },
        // 0.1.36：值留空，跟「自定义 URL」一样 —— 通知名是用户自己的，模板猜不出来。
        @{ @"title": @"通知名",   @"symbol": @"bell.fill",         @"action": @"notify",     @"value": @"" },
        @{ @"title": @"重启桌面", @"symbol": @"arrow.clockwise",   @"action": @"respring",   @"value": @"" },
        @{ @"title": @"快捷指令",   @"symbol": @"bolt.fill",        @"action": @"shortcut",   @"value": @"" },
        @{ @"title": @"子菜单",     @"symbol": @"list.bullet",      @"action": @"menu",       @"value": @"" },
        @{ @"title": @"音量面板",   @"symbol": @"slider.horizontal.3", @"action": @"volume",   @"value": @"" },
        @{ @"title": @"自定义 App", @"symbol": @"",                @"action": @"app",        @"value": @"" },
        @{ @"title": @"自定义 URL", @"symbol": @"link",            @"action": @"url",        @"value": @"" },
    ];
}

/// 图标候选清单。
///
/// 每一项是三种东西之一，**不能只看名字像符号就当它是符号**：
///   ① 普通系统符号（`wifi` / `gear` …）——iOS 13 起就有；
///   ② 版本限定的系统符号（`cellularbars` 之类）——旧系统上没有，靠运行期筛；
///   ③ `@` 开头的**内置自绘图标**（`@bluetooth`）——系统永远不给的那些图形。
///      🔴 蓝牙符文是 Bluetooth SIG 的注册商标，SF Symbols 任何版本里都没有 `bluetooth`；
///         写一个不存在的名字，界面上那一行只剩文字，而"名字不存在"和"符号在但画不出来"
///         在界面上一模一样 —— 所以这类图形自己画（`QPImageForBuiltinIcon`）。
///
/// 这份清单只是**候选**：真正能用的那份由 `QPIconNamesUsable()` 在运行期筛出来。
static NSArray<NSString *> *QPIconNames(void) {
    return @[ @"flashlight.on.fill", @"lock.fill", @"lock.open.fill", @"gear", @"camera.fill",
              @"square.grid.2x2", @"arrow.clockwise",
              // 网络类：蜂窝数据在 SF Symbols 里是「信号格」或「信号塔 + 电波」，没有叫 cellular 的
              @"wifi", @"cellularbars", @"antenna.radiowaves.left.and.right", @"airplane",
              @"@bluetooth",
              @"moon.fill", @"sun.max.fill", @"clock", @"alarm", @"timer", @"calculator",
              @"calendar", @"envelope.fill", @"phone.fill", @"message.fill", @"music.note",
              @"play.fill", @"house.fill", @"magnifyingglass", @"plus.circle.fill", @"bolt.fill",
              @"power", @"qrcode", @"app.fill", @"cart.fill", @"map.fill", @"book.fill",
              @"gamecontroller.fill", @"photo.fill", @"video.fill", @"mic.fill",
              @"speaker.wave.2.fill", @"location.fill", @"shield.fill", @"icloud.fill",
              @"doc.fill", @"trash.fill", @"link", @"bell.fill", @"person.fill" ];
}

/// 本机缺少的候选，逗号拼接（为空 = 一个都不缺）。图标页顶部直接印出来。
/// 🔴 为什么要有这个：上一版只在日志里说「已从候选里剔除」，用户在界面上只能看到
///    「某几行没了」——分不清是"名字不存在"、"系统版本没有"，还是"筛错了"。
///    不靠翻日志，界面自己说。
static NSString *gQPIconMissing = nil;
/// 缺几个（与 `gQPIconMissing` **在同一处赋值** ⇒ 数不会和名字对不上）。
static NSUInteger gQPIconMissingCount = 0;

/// 这个名字在当前系统上**画得出来吗**。
///
/// 🔴 判据必须与取图**同源**，所以这一条就是唯一出口：`QPIconNamesUsable()` 的筛选、
///    「自定义符号」输入框的实时校验、以及 `QPSymbolFirst` 的兜底，问的都是这里。
///    以前筛选条件散在内联 if 里，加一个入口就多一份口径 —— 迟早出现「筛的时候说能用、
///    存进去画不出来」，而这种不一致在界面上跟「功能坏了」长得一模一样。
///    - 内置自绘（`@` 前缀且表里有这个键）：图是我们自己画的，永远可用；
///    - 系统符号：存在性用**不带配置**的 `systemImageNamed:` 判。带 pointSize/weight 的
///      配置是给**渲染**用的，拿它当「有没有这个符号」的判据会多一层与本事无关的变量。
static BOOL QPSymbolUsable(NSString *name) {
    if (![name isKindOfClass:[NSString class]] || !name.length) return NO;
    if (QPIsBuiltinIcon(name)) return YES;
    return [UIImage systemImageNamed:name] != nil;
}

/// 本机**真的能画出来**的候选符号。
///
/// 🔴 为什么必须运行期筛：取不到的符号有两个后果 —— 列表里那一行只剩文字（用户报的就是这个），
///    以及选中之后面板上那格变成首字母。两种都长得像「功能坏了」。
///    筛掉之后少一行，但每一行都有图、都能用。
/// 取不到的名字会打一行日志（每进程一次）：下次有人说「少了几个图标」，这行就能对上号。
static NSArray<NSString *> *QPIconNamesUsable(void) {
    static NSArray<NSString *> *usable;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableArray<NSString *> *ok = [NSMutableArray array];
        NSMutableArray<NSString *> *missing = [NSMutableArray array];
        for (NSString *name in QPIconNames()) {
            if (QPSymbolUsable(name)) [ok addObject:name];
            else [missing addObject:QPIconDisplayName(name)];
        }
        if (missing.count) {
            gQPIconMissingCount = missing.count;
            gQPIconMissing = [missing componentsJoinedByString:@", "];
            QPLog(@"[icon] 本机缺少这些候选，已从列表里隐藏：%@", gQPIconMissing);
        }
        // 一个都不剩 ⇒ 「取符号」这条路整体坏了，此时别把列表清空（空列表比不全更糟）。
        usable = ok.count ? ok : QPIconNames();
    });
    return usable;
}

#pragma mark - 统一的行样式（v0.0.30）

/// 行高只给两个常量，**不做按字数的行高计算**。
/// 徽章 30 + 标题 17pt（最多两行）+ 副标题 13pt（最多两行）= 最高 54pt，64 放得下。
/// 🔴 一旦开始按字数估行高，就会掉进「宽度估不准 ⇒ 文字被切掉一半」的坑里：
///    中英混排（"App · com.apple.camera"）按字数估宽差得很远。
static const CGFloat QPCellRowTall  = 64.0;   // 标题 + 副标题
static const CGFloat QPCellRowShort = 52.0;   // 只有一行字
static const CGFloat QPCellPad      = 16.0;
static const CGFloat QPCellBadge    = 30.0;
static const CGFloat QPCellGap      = 12.0;

/// 取这台系统真有的第一个符号名。
/// 🔴 名字写错时 `systemImageNamed:` 只返回 nil（不会崩），界面上的结果是「一个空徽章」——
///    看起来像页面出了 bug，用户没法判断是缺图还是没设置。所以每个位置都给 2~3 个候选，
///    由下一个补上；`QPMakeCell` 还会把 `circle.fill` 当最后一个保底。
///
/// 取图次序（和面板那条路**同一套**，别在两处各排一遍）：
///   ① `@` 前缀 ⇒ 内置自绘图标；
///   ② 系统符号（带 pt/weight 配置）；
///   ③ 裸名再问一次内置表 —— 兼容 v0.0.40 之前存下的 `bluetooth` 这类旧值。
/// ②③ 的次序不能反：反了就是"系统哪天真给了同名符号，我们还画自己那份"。
static UIImage *QPSymbolFirst(NSArray<NSString *> *names, CGFloat pt) {
    UIImageSymbolConfiguration *cfg =
        [UIImageSymbolConfiguration configurationWithPointSize:pt
                                                        weight:UIImageSymbolWeightSemibold];
    for (NSString *n in names) {
        if (![n isKindOfClass:[NSString class]] || !n.length) continue;

        UIImage *builtin = QPImageForBuiltinIcon(n, pt);
        if (builtin) return builtin;

        UIImage *img = [UIImage systemImageNamed:n withConfiguration:cfg];
        if (img) return img;

        builtin = QPImageForBuiltinIcon([@"@" stringByAppendingString:n], pt);
        if (builtin) return builtin;
    }
    // 🔴 传了候选却一个都取不到（手改 plist 写错名字 / 系统没有这个符号）⇒
    //    返一个**看得见的兜底形状**，而不是 nil。徽章留空在界面上读不出来
    //    「这行本该有个图标」，只会让人以为行坏了。
    //    ⛔ 传空数组仍然返回 nil —— 那才是「这一行就是纯文字」的正规表达（`QPMakeCell(nil, …)`）。
    if (names.count) return [UIImage systemImageNamed:@"circle.dashed" withConfiguration:cfg];
    return nil;
}

static UIColor *QPTintLook(void)      { return [UIColor systemBlueColor]; }
static UIColor *QPTintPop(void)       { return [UIColor systemPurpleColor]; }
static UIColor *QPTintTrigger(void)   { return [UIColor systemOrangeColor]; }
static UIColor *QPTintLandscape(void) { return [UIColor systemTealColor]; }
static UIColor *QPTintButtons(void)   { return [UIColor systemIndigoColor]; }
static UIColor *QPTintAdd(void)       { return [UIColor systemGreenColor]; }
static UIColor *QPTintDanger(void)    { return [UIColor systemRedColor]; }
static UIColor *QPTintNeutral(void)   { return [UIColor systemGrayColor]; }

#pragma mark - 磨砂设置页（主页 + 所有子页共用同一套）

/// 整页磨砂底：透出底下的桌面，但 thinMaterial 只留模糊色块、不留图标轮廓。
/// 🔴 vc.view 与 tableView 背景必须**一起**透明，磨砂底下才有东西可透；
///    只改一个，另一个的不透明色就把桌面挡死，磨砂会变成一块死灰。
/// 🔴🔴 磨砂必须放 `tableView.backgroundView`，**不能**用 `[vc.view insertSubview:atIndex:0]`。
///    `UITableViewController` 的 `view` **就是** `tableView`（loadView 里 tabletView 被赋给 view），
///    所以「给 vc.view 加子视图」= 给 tableView 加**内容层**子视图 —— 它会跟着 contentOffset 滚动。
///    v0.0.72 正是栽在这：滚一下磨砂跟着走，tableView.backgroundColor 又是 clear
///    ⇒ 底下直接露桌面（用户报「背景漏了，部份变透明了」）。
///    backgroundView 这个位置由 UITableView 自己管、固定在内容之下，不随滚动。
/// 🔴 backgroundView 不随 contentOffset 滚动，正好当整页固定的磨砂底。
static void QPApplyFrostedSettings(UITableViewController *vc) {
    vc.view.backgroundColor = [UIColor clearColor];
    vc.tableView.backgroundColor = [UIColor clearColor];
    UIVisualEffectView *frost = [[UIVisualEffectView alloc] initWithEffect:
        [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterial]];
    frost.frame = vc.view.bounds;
    frost.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    frost.userInteractionEnabled = NO;
    vc.tableView.backgroundView = frost;
}

/// 卡片半透明 + 大圆角。
/// 🔴 InsetGrouped 的分组圆角**形态**由系统按 cell 位置算（单行 / 首 / 中 / 末四种：
///    哪些角圆、哪些角方），这部分绝不自己重算 —— 自己算必错。
///    v0.0.70 只把 cornerRadius 这个**半径**从系统默认约 10pt 提到 20pt：
///    backgroundConfiguration.cornerRadius 只改半径大小，系统仍按位置决定哪些角生效。
/// 🔴 alpha 用 0.62：太透桌面图标会透进来干扰阅读，太实又看不出磨砂。
static void QPFrostCell(UITableViewCell *cell) {
    if (@available(iOS 15.0, *)) {
        UIBackgroundConfiguration *bg = cell.backgroundConfiguration;
        bg.backgroundColor = [[UIColor secondarySystemGroupedBackgroundColor] colorWithAlphaComponent:0.62];
        bg.cornerRadius = 20.0;
        cell.backgroundConfiguration = bg;
    }
}

#pragma mark - 行的字：唯一出口

/// 🔴 这组函数是**唯一出口**：`cellForRowAtIndexPath:` 和就地刷新（stepper / 开关回调）
///    都从这里取字。0.0.76 之前是两套 —— cellForRow 里写 format 串、回调里靠
///    `reloadSection:` 重跑一遍 cellForRow。同一个量写来源 N 个，改一处另一处必漂。
static NSString *QPTitleColumns(NSInteger n) {
    return [NSString stringWithFormat:@"列数：%ld", (long)n];
}
static NSString *QPTitleMaxHeight(double pct) {
    return [NSString stringWithFormat:@"最大高度：%.0f%%", pct];
}
static NSString *QPTitleSideColumns(NSInteger n) {
    return [NSString stringWithFormat:@"侧边列数：%ld", (long)n];
}
static NSString *QPTitleLandscapeColumns(NSInteger n) {
    return [NSString stringWithFormat:@"横屏列数：%ld", (long)n];
}
static NSString *QPTitlePopDuration(double v) {
    return [NSString stringWithFormat:@"时长：%.2f s", v];
}
/// 就地执行那行的副标题：**三态互不重叠**，且必须看开关。
///
/// 🔴 v0.0.78 修一处「界面说谎」：`QPAction` 里 `runShortcutInPlace == NO` 时**直接走
///    URL scheme**，一定会把快捷指令 App 拉到前台；而这里原来接的是无参版本，
///    完全不看开关 ⇒ 关掉之后副标题仍然写「交给系统后台执行，界面不出现」。
///    更讽刺的是 `inPlaceChanged:` 的旧注释早就主张「关掉之后那句不该再挂在屏幕上」，
///    也就是主张过、从来没实现 —— 注释主张已死的规则比没注释更误导。
static NSString *QPInPlaceDetail(BOOL on) {
    if (![QPShortcutRunner isAvailable]) return @"这台系统没有可用入口，会先跳快捷指令 App";
    return on ? @"交给系统后台执行，界面不出现" : @"关 = 每次都跳进快捷指令 App";
}
/// 音量键唤出那行：没入口 / 开着 / 关着，三种形态互不重叠。
static NSString *QPVolumeKeysDetail(BOOL on) {
    if (![QPVolumeKeyTrigger isInstalled]) return @"这台系统没有可用入口（关掉吧，按了也不会生效）";
    return on ? @"音量上 ⇒ 右侧，音量下 ⇒ 左侧；再按一次收起"
              : @"默认关：音量键仍然是系统的音量键";
}
/// 「音量键同时调音量」那行：靠上上行的开关才有效，关掉时副标题要指回去。
static NSString *QPKeepsVolumeDetail(BOOL keysOn) {
    return keysOn ? @"关 = 音量键只当触发器，不出音量 HUD" : @"先打开上面那一行";
}
/// 「显示音量百分比」那行。**唯一真源**：cellForRow 与开关回调都从这里取，
/// 各写一份的话，拨完开关副标题必然跟新状态对不上（用户看到「关着」却写着「显示数字」）。
static NSString *QPVolPercentDetail(BOOL on) {
    return on ? @"滑块底部按整数百分比显示"
              : @"只留液面高度，不显示数字";
}

/// 「点面板外收起」那行。同上：cellForRow 与开关回调共用一个出口。
static NSString *QPDismissOutsideDetail(BOOL on) {
    return on ? @"点面板外面 ⇒ 收起（这一下不顺带点到图标）"
              : @"点面板外面不收起，点击照常落到下面的界面";
}

/// 「子菜单返回停在当前页」那行。**唯一真源**：cellForRow 与开关回调都从这里取，
/// 各写一份必然出现「开关开着、副标题还写着一律回第一页」。
static NSString *QPPageBackDetail(BOOL on) {
    return on ? @"从第 2 页进的子菜单，返回还在第 2 页"
              : @"返回一律回到第 1 页";
}

/// 按钮表的指纹：任何字段变化都会体现在 JSON 字节里。
///
/// 🔴 为什么用 `NSJSONWritingSortedKeys`：字典键序不保证稳定，不排序的话
///    同一张表能算出两种字节，指纹就会「假变」⇒ 每次返回都白刷一遍。
/// 🔴 序列化失败返回 nil：调用方拿 nil 比较必然不相等 ⇒ 退化成「照旧刷」。
///    一个坏值不该让界面停在旧数据上（`isValidJSONObject` 是全或无，别指望局部成功）。
static NSString *QPButtonsSignature(void) {
    NSArray *btns = [QPStore shared].buttons;
    if (!btns) return nil;
    NSData *d = [NSJSONSerialization dataWithJSONObject:btns
                                                options:NSJSONWritingSortedKeys
                                                  error:NULL];
    return d ? [d base64EncodedStringWithOptions:0] : nil;
}

/// v0.0.72 残影根治：**离场页的卡片淡出**。
/// 🔴 残影的物理根因不是磨砂画错，是「卡片半透明 + 转场期间两页重叠」：
///    上层页的磨砂会糊出下层页的卡片，糊成色块 ≠ 没有。真机证词：慢慢滑返回时
///    能明显看出磨砂后面是**主页**——即主页正被子页那层磨砂采样。
/// 🔴 治法对称为「谁离场谁淡出」：push 时主页淡出，pop 时子页淡出。离场页的卡片不在了，
///    对方的磨砂就采样不到它 ⇒ 残影没有源。
/// 🔴 v0.0.74 改回**整页**淡出（含磨砂），不再只淡卡片内容：
///    用户要的是「渐隐」——只淡卡片时磨砂还留在原地，看起来是「卡片没了」而不是「页面淡去」。
///    整页淡出后底下露的是桌面，这才是渐隐该有的样子。
/// 🔴 淡 `vc.view.alpha` 就行：`UITableViewController` 的 view **就是** tableView，
///    一次把卡片与 backgroundView 磨砂全带上，不会漏（漏的教训见 §1.4 的挂载点）。
/// 🔴 必须「进场复原」成对出现：`viewWillDisappear` 淡到 0 后，同一个实例还会在
///    pop 返回时复用，不复原就是一片空白。
/// 🔴 还必须处理「手势滑到一半松手取消」：completion 里看 isCancelled 复原，
///    否则页面永久消失（比残影严重得多）。用户就是靠慢慢滑看出来的，这条路必然走到。
static void QPFadeOutOnLeave(UIViewController *vc) {
    id<UIViewControllerTransitionCoordinator> tc = vc.transitionCoordinator;
    if (!tc) return;
    [tc animateAlongsideTransition:^(id<UIViewControllerTransitionCoordinatorContext> ctx) {
        vc.view.alpha = 0.0;
    } completion:^(id<UIViewControllerTransitionCoordinatorContext> ctx) {
        if (ctx.isCancelled) vc.view.alpha = 1.0;   // 手势取消 ⇒ 页面还在，必须复原
    }];
}

/// 进场复原：页面重新出现时必须复原，不复原就是一片空白。
static void QPEnsureVisible(UIViewController *vc) {
    vc.view.alpha = 1.0;
}

/// 🔴 QPTintForAction 已迁到 QPConfig.h/.m（面板与设置页的唯一真源）。
///    下面三处只保留调用，不再有自己的定义 —— 否则同一个动作会长出两种颜色。

/// 动作 ⇒ 候选符号。顺序 = 优先命中，最后一个允许不存在（`QPMakeCell` 会再兜一层）。
static NSArray<NSString *> *QPSymbolsForAction(NSString *action) {
    if ([action isEqualToString:@"app"])        return @[ @"app.fill", @"square.grid.2x2" ];
    if ([action isEqualToString:@"url"])        return @[ @"link", @"globe" ];
    if ([action isEqualToString:@"shortcut"])   return @[ @"bolt.fill", @"list.bullet" ];
    if ([action isEqualToString:@"menu"])       return @[ @"list.bullet", @"square.grid.2x2" ];
    if ([action isEqualToString:@"volume"])     return @[ @"slider.horizontal.3", @"speaker.wave.2.fill" ];
    if ([action isEqualToString:@"lock"])       return @[ @"lock.fill" ];
    if ([action isEqualToString:@"flashlight"]) return @[ @"flashlight.on.fill", @"sun.max.fill" ];
    if ([action isEqualToString:@"location"])   return @[ @"location.fill", @"location" ];
    if ([action isEqualToString:@"vpn"])        return @[ @"network", @"airplane" ];
    if ([action isEqualToString:@"dark"])       return @[ @"circle.lefthalf.filled", @"moon.fill" ];
    if ([action isEqualToString:@"wifi"])       return @[ @"wifi", @"antenna.radiowaves.left.and.right" ];
    if ([action isEqualToString:@"bluetooth"])  return @[ @"@bluetooth", @"antenna.radiowaves.left.and.right" ];
    if ([action isEqualToString:@"nowake"])     return @[ @"bell.slash", @"moon.zzz" ];
    if ([action isEqualToString:@"locksound"])  return @[ @"speaker.slash.fill", @"speaker.slash" ];
    if ([action isEqualToString:@"zerowake"])   return @[ @"hare.fill", @"bolt.fill" ];
    if ([action isEqualToString:@"orientlock"]) return @[ @"lock.rotation", @"lock.fill" ];
    if ([action isEqualToString:@"lowpower"])   return @[ @"battery.25", @"battery.100" ];
    if ([action isEqualToString:@"record"])     return @[ @"record.circle", @"circle.fill" ];
    if ([action isEqualToString:@"recordmic"])  return @[ @"mic.fill", @"record.circle" ];
    if ([action isEqualToString:@"restartapp"]) return @[ @"arrow.clockwise.circle", @"arrow.clockwise" ];
    if ([action isEqualToString:@"notify"])     return @[ @"bell.fill", @"antenna.radiowaves.left.and.right" ];
    if ([action isEqualToString:@"respring"])   return @[ @"arrow.clockwise", @"power" ];
    return @[ @"questionmark.circle" ];
}

/// 设置页里「标题 + 副标题」这一类行的唯一长相：
/// 左边一个圆角图标徽章（淡色底 + 同色字形），右边两行字。
///
/// 🔴 为什么不用 `UITableViewCellStyleSubtitle` 自带的 `imageView`：
///    它给的是一张裸图（没有底色、颜色跟着继承），既不能按分组染色，
///    也没法把「按钮自己的图标」和「这一行是什么设置」区分开。
@interface QPSettingCell : UITableViewCell
@property (nonatomic, copy) NSString *cellTitle;
@property (nonatomic, copy) NSString *cellDetail;
- (void)applySymbols:(NSArray<NSString *> *)symbols tint:(UIColor *)tint;
/// App 图标这类**彩色原图**：不做淡色底、不染色、铺满整个徽章（图标自带圆角）。
- (void)applyImage:(UIImage *)image;
@end

@implementation QPSettingCell {
    UIView *_badge;
    UIImageView *_glyph;
    UILabel *_title;
    UILabel *_detail;
    BOOL _bleed;             // YES = 整图铺满（App 图标），NO = 淡色底上的字形
}

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)rid {
    // 🔴 固定用 Default：下面两行 label 自己画，Subtitle 自带的两个不用（不是隐藏那么简单，
    //    Subtitle 的 label 还会参与它自己的布局，留着就是两套坐标打架）。
    if ((self = [super initWithStyle:UITableViewCellStyleDefault reuseIdentifier:rid])) {
        self.textLabel.hidden = YES;
        self.detailTextLabel.hidden = YES;

        _badge = [[UIView alloc] initWithFrame:CGRectZero];
        // 圆角半径只认 `QPAppIconCornerRadius` 一处来源（30pt ↔ 8pt）：
        // 顺手写个 8.0 在这里，改比例那天面板和设置页就会一个圆一个方。
        _badge.layer.cornerRadius = QPAppIconCornerRadius(QPCellBadge);
        // 圆角曲线：SDK 里叫 `kCACornerCurveContinuous`（不是 kCALayer…，写错直接编译不过）。
        _badge.layer.cornerCurve = kCACornerCurveContinuous;
        _badge.clipsToBounds = YES;        // App 图标铺满时也要跟着圆角走
        _badge.userInteractionEnabled = NO;
        [self.contentView addSubview:_badge];

        _glyph = [[UIImageView alloc] initWithFrame:CGRectZero];
        _glyph.contentMode = UIViewContentModeScaleAspectFit;
        [_badge addSubview:_glyph];

        _title = [[UILabel alloc] initWithFrame:CGRectZero];
        _title.font = [UIFont systemFontOfSize:17.0];
        _title.textColor = [UIColor labelColor];
        _title.numberOfLines = 2;
        [self.contentView addSubview:_title];

        _detail = [[UILabel alloc] initWithFrame:CGRectZero];
        _detail.font = [UIFont systemFontOfSize:13.0];
        _detail.textColor = [UIColor secondaryLabelColor];
        _detail.numberOfLines = 2;
        [self.contentView addSubview:_detail];
    }
    return self;
}

- (void)applySymbols:(NSArray<NSString *> *)symbols tint:(UIColor *)tint {
    UIColor *t = tint ?: QPTintLook();
    UIImage *img = nil;
    if (symbols) {
        NSMutableArray<NSString *> *cand = [NSMutableArray array];
        for (NSString *n in symbols) {
            if ([n isKindOfClass:[NSString class]] && n.length) [cand addObject:n];
        }
        // 保底：宁可图标不精准，也不要一个空徽章（空徽章看起来像页面坏了）。
        [cand addObject:@"circle.fill"];
        img = QPSymbolFirst(cand, 15.0);
    }
    _glyph.image = img;
    _glyph.tintColor = t;
    _badge.backgroundColor = [t colorWithAlphaComponent:0.15];
    _badge.hidden = (img == nil);          // symbols 传 nil = 这一行是纯文字
    _bleed = NO;
    [self setNeedsLayout];
}

- (void)applyImage:(UIImage *)image {
    if (!image) return;                    // 取不到就保持原有的符号徽章，不留空
    _glyph.image = [image imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
    _glyph.tintColor = nil;                // 彩色原图不能染色，染了就是一块单色剪影
    _badge.backgroundColor = [UIColor clearColor];
    _badge.hidden = NO;
    _bleed = YES;
    [self setNeedsLayout];
}

- (void)setCellTitle:(NSString *)t {
    _cellTitle = [t copy];
    _title.text = _cellTitle;
    [self setNeedsLayout];
}

- (void)setCellDetail:(NSString *)d {
    _cellDetail = [d copy];
    _detail.text = _cellDetail;
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.contentView.bounds;
    CGFloat h = b.size.height;
    if (h < 1 || b.size.width < 1) return;

    CGFloat x = QPCellPad;
    if (!_badge.hidden) {
        _badge.frame = CGRectMake(x, round((h - QPCellBadge) / 2.0), QPCellBadge, QPCellBadge);
        // 整图模式铺满（App 图标自带圆角），符号模式留 7pt 内边距（15pt 字形）。
        CGFloat inset = _bleed ? 0.0 : 7.0;
        _glyph.frame = CGRectMake(inset, inset,
                                  QPCellBadge - inset * 2.0, QPCellBadge - inset * 2.0);
        x += QPCellBadge + QPCellGap;
    }
    // 🔴 留给 accessory（开关/滑块/勾/箭头）的宽度到底有没有从 contentView 里扣掉，
    //    不同 iOS 版本、不同 accessory 并不一致：`inset` 是 UIKit **已经**扣掉的量，
    //    不够的部分（`still`）才自己补。宁可右边多留一点白，也不能让字钻到开关底下
    //    —— 那看起来像布局崩了，而且只在带开关的那些行上出现，很容易被当成别的 bug。
    CGFloat reserve = 0;
    UIView *acc = self.accessoryView;
    if (acc && !acc.hidden) reserve = acc.bounds.size.width + 8.0;
    else if (self.accessoryType != UITableViewCellAccessoryNone) reserve = 24.0;
    CGFloat inset = MAX(0.0, self.bounds.size.width - b.size.width);
    CGFloat still = MAX(0.0, reserve - inset);
    CGFloat tw = MAX(20.0, b.size.width - x - QPCellPad - still);

    // 用 sizeThatFits 拿真实行数（numberOfLines 已经把上限压在 2 行），再竖排居中。
    CGFloat th = ceil([_title sizeThatFits:CGSizeMake(tw, CGFLOAT_MAX)].height);
    CGFloat dh = 0;
    if (_detail.text.length) {
        dh = ceil([_detail sizeThatFits:CGSizeMake(tw, CGFLOAT_MAX)].height);
    }
    CGFloat total = th + (dh > 0 ? 3.0 + dh : 0);
    CGFloat y = round((h - total) / 2.0);
    if (y < 2.0) y = 2.0;                  // 内容比格子高时也不往上溢出（宁可下边切一点）
    _title.frame = CGRectMake(x, y, tw, th);
    _detail.frame = CGRectMake(x, y + th + 3.0, tw, dh);
}

@end

/// 设置页所有「标题 + 副标题」行的唯一构造点。
/// - `symbols` 传 nil = 这一行不带图标（纯文字列表用）；
/// - `detail` 传 nil = 只有一行字（行高该用 `QPCellRowShort`）。
/// 🔴 传进来的符号名允许「这台系统没有」：逐个候选试，最后兜 `circle.fill`。
static QPSettingCell *QPMakeCell(NSArray<NSString *> *symbols,
                                 UIColor *tint,
                                 NSString *title,
                                 NSString *detail,
                                 BOOL disclose,
                                 BOOL selectable) {
    QPSettingCell *c = [[QPSettingCell alloc] initWithStyle:UITableViewCellStyleDefault
                                           reuseIdentifier:nil];
    c.cellTitle = title;
    c.cellDetail = detail;
    [c applySymbols:symbols tint:tint];
    c.selectionStyle = selectable ? UITableViewCellSelectionStyleDefault
                                  : UITableViewCellSelectionStyleNone;
    if (disclose) c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    // 箭头 / 勾 / 滑块的颜色都从 tintColor 来，一处染色全套跟着变。
    c.tintColor = tint ?: QPTintLook();
    return c;
}

/// 「操作」分组那种单行小格（上移 / 下移 / 删除）：图标 + 一行字，标题可以单独染色。
static UITableViewCell *QPPlainCell(NSArray<NSString *> *symbols,
                                    UIColor *tint,
                                    NSString *title,
                                    UIColor *titleColor) {
    UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                               reuseIdentifier:nil];
    c.textLabel.text = title;
    if (titleColor) c.textLabel.textColor = titleColor;
    c.imageView.image = QPSymbolFirst(symbols, 18.0);
    c.imageView.tintColor = tint;
    c.tintColor = tint ?: QPTintLook();
    return c;
}

#pragma mark - 通用单选列表

@class QPButtonEditorViewController;

@interface QPChoiceViewController : UITableViewController
@property (nonatomic, copy) void (^onPick)(NSInteger index);
@property (nonatomic) NSInteger selectedIndex;
@property (nonatomic, copy) NSArray<NSString *> *items;
/// 可选的副标题 / 图标，与 `items` **一一对应**。
/// 🔴 数量对不上就整组忽略（按行取的时候还要再判一次越界）：
///    错位的图标会指到别的行上，比没有图标糟得多。
@property (nonatomic, copy) NSArray<NSString *> *details;
@property (nonatomic, copy) NSArray<NSString *> *symbols;
/// 可选：已经是**图**的图标（App 图标没法用符号名表达）。与 items 一一对应，
/// 元素是 UIImage 或 NSNull（占位 = 这行没有图，回去看 symbols）。
@property (nonatomic, copy) NSArray *images;
/// 徽章 / 勾的颜色。默认蓝。
@property (nonatomic, strong) UIColor *tint;
- (instancetype)initWithTitle:(NSString *)title items:(NSArray<NSString *> *)items selected:(NSInteger)selected;
@end

@implementation QPChoiceViewController

- (instancetype)initWithTitle:(NSString *)title items:(NSArray<NSString *> *)items selected:(NSInteger)selected {
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        self.title = title;
        _items = [items copy];
        _selectedIndex = selected;
        _tint = QPTintLook();
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    QPApplyFrostedSettings(self);
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    QPEnsureVisible(self);
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    QPFadeOutOnLeave(self);
}

- (void)tableView:(UITableView *)tv willDisplayCell:(UITableViewCell *)cell forRowAtIndexPath:(NSIndexPath *)ip {
    QPFrostCell(cell);
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.items.count;
}

- (CGFloat)tableView:(UITableView *)tv heightForRowAtIndexPath:(NSIndexPath *)ip {
    // 选项里有长句（"运行快捷指令（值 = 指令名）"），统一给两行的高度。
    return QPCellRowTall;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    NSUInteger row = (NSUInteger)ip.row;
    if (row >= self.items.count) {
        return [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    }
    NSString *title = self.items[row];
    NSString *detail = (row < self.details.count) ? self.details[row] : nil;
    id img = (row < self.images.count) ? self.images[row] : nil;
    NSArray<NSString *> *syms = nil;
    if ([img isKindOfClass:[UIImage class]]) {
        syms = nil;                     // 有真图就不给符号名，否则徽章会先画一个圆圈再被盖掉
    } else if (row < self.symbols.count) {
        syms = @[ self.symbols[row] ];
    }
    QPSettingCell *c = QPMakeCell(syms, self.tint, title, detail, NO, YES);
    if ([img isKindOfClass:[UIImage class]]) [c applyImage:(UIImage *)img];
    c.accessoryType = (ip.row == self.selectedIndex) ? UITableViewCellAccessoryCheckmark
                                                     : UITableViewCellAccessoryNone;
    return c;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    self.selectedIndex = ip.row;
    [tv reloadData];
    if (self.onPick) self.onPick(ip.row);
    [self.navigationController popViewControllerAnimated:YES];
}

@end

#pragma mark - 图标选择

/// 两个图标名是不是同一个图标。
/// 🔴 `@` 前缀只是「走内置自绘」的标记，不是另一个图标 ⇒ 比较前两边都去掉。
///    不这么判，升级后「已选」的勾会整排消失（旧值 `bluetooth` 对不上新清单的 `@bluetooth`），
///    而界面上看到的是「我配的图标没生效」。
static BOOL QPIconSameName(NSString *a, NSString *b) {
    NSString *x = QPIconDisplayName(a);
    NSString *y = QPIconDisplayName(b);
    return x.length && y.length && [x isEqualToString:y];
}

@interface QPCustomSymbolViewController : UITableViewController <UITextFieldDelegate>
@property (nonatomic, copy) void (^onSave)(NSString *symbol);
@property (nonatomic, copy) NSString *current;
- (instancetype)initWithSelected:(NSString *)symbol;
- (void)attachFieldToCell:(UITableViewCell *)c;
- (NSString *)typed;
- (BOOL)applyState;
- (void)saveTapped;
- (void)raiseKeyboardAfterPush;
@end

@implementation QPCustomSymbolViewController {
    UITextField *_field;
    QPSettingCell *_previewCell;   // 预览行只建一次，之后就地改字（重建会把键盘焦点丢掉）
    UIBarButtonItem *_saveItem;
    BOOL _keyboardRaised;          // v0.1.49：这一页只升一次键盘，返回再来不复升
}

- (instancetype)initWithSelected:(NSString *)symbol {
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        self.title = @"自定义符号";
        _current = symbol ?: @"";
    }
    return self;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    QPEnsureVisible(self);
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    QPFadeOutOnLeave(self);
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self raiseKeyboardAfterPush];
}

/// 🔴 v0.1.49：键盘不能在 cell 创建时抢跑。旧代码在 `attachFieldToCell:` 里
///    `dispatch_async` 就 `becomeFirstResponder`，那时 push 动画还没结束 ⇒
///    导航转场 + 键盘升起 + 表格 inset 变化叠在一起，用户看到「进输入页跳两下」。
///    改到转场 completion 里升：这一下只动一次；手势返回取消时不升。
- (void)raiseKeyboardAfterPush {
    if (_keyboardRaised || !_field || !self.view.window) return;
    _keyboardRaised = YES;
    __weak typeof(self) ws = self;
    id<UIViewControllerTransitionCoordinator> tc = self.transitionCoordinator;
    if (tc) {
        [tc animateAlongsideTransition:nil completion:^(id<UIViewControllerTransitionCoordinatorContext> ctx) {
            QPCustomSymbolViewController *s = ws;
            if (!ctx.isCancelled && s.view.window) [s->_field becomeFirstResponder];
        }];
    } else {
        [_field becomeFirstResponder];
    }
}

- (void)viewDidLoad {
    [super viewDidLoad];
    QPApplyFrostedSettings(self);
    self.tableView.rowHeight = QPCellRowTall;

    _saveItem = [[UIBarButtonItem alloc] initWithTitle:@"保存"
                                                 style:UIBarButtonItemStyleDone
                                                target:self
                                                action:@selector(saveTapped)];
    self.navigationItem.rightBarButtonItem = _saveItem;
    [self applyState];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return 2; }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)section { return 1; }

- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)section {
    return (section == 0) ? @"符号名" : @"预览";
}

- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)section {
    if (section != 0) return nil;
    return @"写的是 SF Symbols 里的名字（全小写、带点）。画不出来的名字这里不让你存 —— "
            "存进去之后面板上那一格会变成首字母，看起来跟功能坏了没区别。\n"
            "系统永远不提供的图形（比如蓝牙符文）要带 @ 前缀，例如 @bluetooth。"
            "想用 App 自己的图标，回上一页点「自动」。";
}

- (void)tableView:(UITableView *)tv willDisplayCell:(UITableViewCell *)cell forRowAtIndexPath:(NSIndexPath *)ip {
    QPFrostCell(cell);
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    if (ip.section == 0) {
        UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                                    reuseIdentifier:nil];
        c.selectionStyle = UITableViewCellSelectionStyleNone;
        [self attachFieldToCell:c];
        // 输入框刚建出来时才拿到 `self.current` ⇒ 在这里补一次判定，
        // 别指望「第 1 节的 cell 会晚于第 0 节创建」这种顺序巧合。
        [self applyState];
        return c;
    }

    if (!_previewCell) {
        _previewCell = QPMakeCell(nil, QPTintLook(), @"", @"", NO, NO);
    }
    [self applyState];
    return _previewCell;
}

/// 输入框只建一次，但要能挂到**任意一个新建的 cell** 上。
/// 🔴 别写成 `if (!_field) { 建好并挂到当前这个 c }`：那个 if 只在第一帧成立，
///    之后每次重建 cell 都会返回一个**没有输入框的空行**，而且一声不响。
///    这一页目前不会 reload（改字只走就地改字），但这种写法一旦被人加个 reload
///    就会变成「输入框凭空消失」——不留这个坑。
- (void)attachFieldToCell:(UITableViewCell *)c {
    if (!_field) {
        _field = [[UITextField alloc] initWithFrame:CGRectZero];
        _field.placeholder = @"car.fill";
        _field.text = self.current;
        // 符号名全小写、且带点号：自动大写和自动纠错都会把它改成另一个名字。
        _field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        _field.autocorrectionType = UITextAutocorrectionTypeNo;
        _field.spellCheckingType = UITextSpellCheckingTypeNo;
        _field.clearButtonMode = UITextFieldViewModeWhileEditing;
        _field.returnKeyType = UIReturnKeyDone;
        _field.delegate = self;
        _field.translatesAutoresizingMaskIntoConstraints = NO;
        [_field addTarget:self action:@selector(typedChanged)
         forControlEvents:UIControlEventEditingChanged];
        // 🔴 v0.1.49：不在这里升键盘（那时 push 动画还在跑，会跳两下）；
        //    统一由 `raiseKeyboardAfterPush` 在 viewDidAppear + 转场结束后做。
    }
    if (_field.superview == c.contentView) return;
    [_field removeFromSuperview];      // 旧约束会随旧父视图一起失效，重挂时再建
    [c.contentView addSubview:_field];
    // 不估宽度：贴着 contentView 排，换机型 / 换字号都不会把字切掉。
    [NSLayoutConstraint activateConstraints:@[
        [_field.leadingAnchor constraintEqualToAnchor:c.contentView.leadingAnchor
                                              constant:QPCellPad],
        [_field.trailingAnchor constraintEqualToAnchor:c.contentView.trailingAnchor
                                               constant:-QPCellPad],
        [_field.centerYAnchor constraintEqualToAnchor:c.contentView.centerYAnchor],
    ]];
    // 兜底：万一场景是「先 viewDidAppear、cell 才建出来」，这里补一次；
    // 初始加载时 view.window 还是 nil，里面会自己 early return，不会抢跑。
    [self raiseKeyboardAfterPush];
}

/// 输入框里的值（去过空白）。**所有判定的唯一来源**：预览、保存按钮、写盘都问它。
- (NSString *)typed {
    return [(_field.text ?: @"") stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

/// 判定 + 把结果应用到预览行和保存按钮，**一处算一处用**。
/// 🔴 `_saveItem.enabled` 不是装饰：它就是这个判断本身的可视化，不可用时点不动，
///    所以「保存」永远不会把一个画不出来的名字写进配置。
- (BOOL)applyState {
    NSString *n = [self typed];
    BOOL ok = QPSymbolUsable(n);
    _saveItem.enabled = ok;

    if (_previewCell) {
        if (!n.length) {
            [_previewCell applySymbols:@[ @"questionmark" ] tint:[UIColor systemGrayColor]];
            _previewCell.cellTitle = @"（还没输入）";
            _previewCell.cellDetail = @"输入任意 SF Symbol 名，例如 car.fill / figure.walk";
        } else if (ok) {
            // 真图预览：这一行显示的就是面板上会出现的那张图。
            [_previewCell applySymbols:@[ n ] tint:QPTintLook()];
            _previewCell.cellTitle = n;
            _previewCell.cellDetail = @"✓ 这台系统上有，可以保存";
        } else {
            // 画不出来就给一个明确的叉，别让 `QPSymbolFirst` 兜成虚线圆圈 ——
            // 那个兜底形状看起来像"一个正常的图标"，反而看不出是名字写错了。
            [_previewCell applySymbols:@[ @"xmark.circle" ] tint:[UIColor systemRedColor]];
            _previewCell.cellTitle = n;
            _previewCell.cellDetail = @"✗ 这台系统里没有，存进去只会变成首字母";
        }
    }
    return ok;
}

- (void)typedChanged { [self applyState]; }

- (void)saveTapped {
    // 按钮灰的时候点不到，但键盘上的 Done 走的是同一条路 ⇒ 这里仍要判一次。
    if (![self applyState]) return;
    if (self.onSave) self.onSave([self typed]);
    // 只退回图标列表，不一路退到按钮编辑页：这样用户能立刻看到新值已经出现在
    // 「（自定义）」那一行、并且被勾上了 —— 省掉一次「到底存进去了没有」的怀疑。
    [self.navigationController popViewControllerAnimated:YES];
}

- (BOOL)textFieldShouldReturn:(UITextField *)tf {
    [self saveTapped];
    return YES;
}

@end

@interface QPIconViewController : UITableViewController
@property (nonatomic, copy) void (^onPick)(NSString *symbol);
@property (nonatomic, copy) NSString *current;
/// v0.1.56：下次出现时要不要重建行表并刷一次。
///    自定义符号保存时这一页正被输入页盖着，当场 reloadData 用户看不到（旧写法白刷一遍），
///    所以只置位，等 pop 回来 `viewWillAppear` 里做；本页出现前清回 NO。
@property (nonatomic) BOOL pendingReload;
- (instancetype)initWithSelected:(NSString *)symbol;
// 三个新入口在这里声明：同文件里 `[self xxx]` 调用虽然也编得过（同 @implementation 会做第二遍查找），
// 但显式声明能挡住一类很贵的错——把方法名拼错时静默变成「发给一个不存在的 selector」。
- (void)rebuildRows;
- (void)askCustomSymbol:(NSString *)initial;
- (NSString *)initialSeed:(NSString *)initial;
@end

/// 这一页的行布局。行数 / 取图 / 点选三处都从这里算，别再各自 +1 +2。
///   0 = 「自动 · 用 App 自己的图标」
///   1 = 「自定义符号…」（输入一个候选表里没有的名字）
///   2… = `_rows` 里的名字（候选 + 可能追加的候选表外自定义值）
static const NSInteger QPIconRowAuto   = 0;
static const NSInteger QPIconRowCustom = 1;
static const NSInteger QPIconRowFirst  = 2;

@implementation QPIconViewController {
    UILabel *_missingLabel;     // 顶部那行「本机缺少哪些候选」
    NSArray<NSString *> *_rows; // 行号 → 符号名（**原值**，带 `@` 前缀）
    NSUInteger _usableCount;    // `_rows` 里前多少个来自候选表（其余是候选表外的自定义值）
}

- (instancetype)initWithSelected:(NSString *)symbol {
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        self.title = @"选图标";
        _current = symbol ?: @"";
        [self rebuildRows];
    }
    return self;
}

/// 行号 → 名字的**唯一出口**：行数 / 取图 / 点选都问它，绝不各算一遍。
///
/// 🔴 末尾那个「候选表外的自定义值」不是装饰。用户手改 plist 写了 `car.fill`，
///    或者用下面的输入框存了一个候选表里没有的名字，进这一页**必须能看见它被勾上**。
///    少了这一行，页面显示「一个都没勾」⇒ 用户以为图标丢了，随手点一个候选就把自己的
///    值静默覆盖掉。这就是「已选但不在候选里的条目必须补进列表」。
- (void)rebuildRows {
    NSMutableArray<NSString *> *rows = [NSMutableArray arrayWithObject:@""];   // row 0 = 自动
    [rows addObjectsFromArray:QPIconNamesUsable()];
    _usableCount = rows.count;
    if (self.current.length && ![rows containsObject:self.current]) {
        [rows addObject:self.current];
    }
    _rows = rows;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    QPEnsureVisible(self);
    // v0.1.56：从自定义符号页返回时才重建行表并刷一次（新值若在候选表外，会以「（自定义）」
    //    追加在末尾并打勾 —— 用户返回第一眼就看见），不在被盖着的时候白刷。
    if (self.pendingReload) {
        self.pendingReload = NO;
        [self rebuildRows];
        [self.tableView reloadData];
    }
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    QPFadeOutOnLeave(self);
}

- (void)viewDidLoad {
    [super viewDidLoad];
    QPApplyFrostedSettings(self);
    self.tableView.rowHeight = 46.0;    // 一屏多看几个，图标是主角

    // 🔴 必须先筛一次再读 `gQPIconMissing`：那串名字是在 `QPIconNamesUsable()` 的
    //    dispatch_once 里填的，**观测早于写入等于没观测**（这里读到 nil，页面就永远不提示）。
    (void)QPIconNamesUsable();
    if (gQPIconMissing.length) {
        UIView *head = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320.0, 36.0)];
        _missingLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _missingLabel.numberOfLines = 0;
        _missingLabel.font = [UIFont systemFontOfSize:12.0];
        _missingLabel.textColor = [UIColor secondaryLabelColor];
        // 只说「缺少」，不替它下结论（可能是名字不存在，也可能是这台系统没有这个符号）。
        _missingLabel.text = [NSString stringWithFormat:@"本机缺少 %lu 个候选（已隐藏）：%@",
                              (unsigned long)gQPIconMissingCount, gQPIconMissing];
        [head addSubview:_missingLabel];
        self.tableView.tableHeaderView = head;
    }
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    if (!_missingLabel) return;
    // 宽度不估：按当前 tableView 宽度减左右边距，高度交给 sizeThatFits。
    CGFloat w = self.tableView.bounds.size.width;
    CGFloat inner = MAX(60.0, w - 40.0);
    CGSize fit = [_missingLabel sizeThatFits:CGSizeMake(inner, CGFLOAT_MAX)];
    _missingLabel.frame = CGRectMake(20.0, 8.0, inner, ceil(fit.height));

    UIView *head = self.tableView.tableHeaderView;
    CGFloat h = ceil(fit.height) + 16.0;
    if (head && fabs(head.frame.size.height - h) > 0.5) {
        head.frame = CGRectMake(0, 0, w, h);
        // 🔴 改完 header 高度必须**重新赋一次**，否则 UITableView 不会重排（老坑）。
        self.tableView.tableHeaderView = head;
    }
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)section {
    // 「自动」+ 「自定义…」+ 名字表。三个数都来自 `QPIconRow*` 与 `_rows`，别在这里写 1/2。
    return QPIconRowFirst + (NSInteger)_rows.count;
}

- (void)tableView:(UITableView *)tv willDisplayCell:(UITableViewCell *)cell forRowAtIndexPath:(NSIndexPath *)ip {
    QPFrostCell(cell);
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    c.tintColor = QPTintLook();

    if (ip.row == QPIconRowAuto) {
        // 🔴 这一行不是"再一个图标"，而是**取消手选**：值为空串，和「没配」是同一件事。
        //    没有它，用户配了符号之后就没有任何回到「自动」的入口了。
        c.textLabel.text = @"自动 · 用 App 自己的图标";
        c.imageView.image = QPSymbolFirst(@[ @"wand.and.stars", @"sparkles" ], 20.0);
        c.imageView.tintColor = [UIColor labelColor];
        c.accessoryType = (self.current.length == 0) ? UITableViewCellAccessoryCheckmark
                                                     : UITableViewCellAccessoryNone;
        return c;
    }

    // 这一行不是图标，是入口：去输入一个候选表里没有的名字。
    // 🔴 它必须落在 `_rows` 之外，否则会被当成一个「刚好叫这个名字」的图标。
    if (ip.row == QPIconRowCustom) {
        c.textLabel.text = @"自定义符号…";
        c.imageView.image = QPSymbolFirst(@[ @"square.and.pencil", @"pencil" ], 20.0);
        c.imageView.tintColor = QPTintLook();
        c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return c;
    }

    NSString *name = _rows[(NSUInteger)(ip.row - QPIconRowFirst)];
    // 显示去掉 `@` 的裸名（`@bluetooth` ⇒ `bluetooth`）：前缀是实现细节，不该出现在用户眼前。
    NSString *title = QPIconDisplayName(name);
    // 候选表之外那一行要标出来，否则它跟普通候选长得一模一样，用户不知道这是自己填的。
    if ((NSUInteger)(ip.row - QPIconRowFirst) >= _usableCount) {
        title = [title stringByAppendingString:@"（自定义）"];
    }
    c.textLabel.text = title;
    // 20pt：既看得出是什么图形，又不至于挤成一团（名字本身也要看得清）。
    c.imageView.image = QPSymbolFirst(@[ name ], 20.0);
    c.imageView.tintColor = [UIColor labelColor];
    c.accessoryType = QPIconSameName(name, self.current) ? UITableViewCellAccessoryCheckmark
                                                         : UITableViewCellAccessoryNone;
    return c;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];

    if (ip.row == QPIconRowCustom) {
        [self askCustomSymbol:nil];
        return;
    }

    // 🔴 行号 → 名字必须用**同一份**清单（`_rows`）。用未筛的那份，
    //    少一个符号之后每一行都会**错位一格** —— 点「wifi」结果配上「bluetooth」，
    //    而且界面上看不出来（打勾也对不上）。
    //    存的是**原值**（带 `@` 前缀）：前缀决定面板走哪条取图路，去掉就不是同一个图标了。
    self.current = (ip.row == QPIconRowAuto) ? @""
                                             : _rows[(NSUInteger)(ip.row - QPIconRowFirst)];
    [self rebuildRows];
    [tv reloadData];
    if (self.onPick) self.onPick(self.current);
    [self.navigationController popViewControllerAnimated:YES];
}

#pragma mark 自定义符号名（v0.0.82）

/// 输入框的初始值：当前值在候选表里就**不**预填（它不是自定义的），
/// 否则预填它 —— 用户多半只是想在那串名字上改一个字符。
- (NSString *)initialSeed:(NSString *)initial {
    if (initial.length) return initial;
    if (!self.current.length) return @"";
    return [QPIconNamesUsable() containsObject:self.current] ? @"" : self.current;
}

/// 去输入一个候选表里没有的名字。
- (void)askCustomSymbol:(NSString *)initial {
    QPCustomSymbolViewController *vc =
        [[QPCustomSymbolViewController alloc] initWithSelected:[self initialSeed:initial]];
    __weak typeof(self) ws = self;
    vc.onSave = ^(NSString *symbol) {
        QPIconViewController *s = ws;
        if (!s) return;
        s.current = symbol;
        // 存完就地重建行表：新值若在候选表外，会以「（自定义）」追加在末尾并打上勾，
        // 用户返回这一页时第一眼就能确认它进去了（界面不撒谎）。
        // 🔴 v0.1.56：但**不在这里**重建+reloadData —— 这回调发生时本页还被输入页盖着，
        //    刷了用户也看不见（与父编辑页的 reloadData 凑成「保存返回那一下刷两遍」）。
        //    只置位，等 pop 回来 `viewWillAppear` 做一次（pendingReload）。
        s.pendingReload = YES;
        if (s.onPick) s.onPick(s.current);
    };
    [self.navigationController pushViewController:vc animated:YES];
}

@end

#pragma mark - 快捷指令选择

/// 通用说明页：只读文本、**可选中复制**。诊断页和「怎么准备剪贴板」页都用它。
/// 不写日志文件 —— 用户截一段或复制一段就够定位。
@interface QPTextPageViewController : UIViewController
- (instancetype)initWithPageTitle:(NSString *)title text:(NSString *)text;
@end

@implementation QPTextPageViewController {
    NSString *_pageTitle;
    NSString *_pageText;
}

- (instancetype)initWithPageTitle:(NSString *)title text:(NSString *)text {
    if ((self = [super initWithNibName:nil bundle:nil])) {
        _pageTitle = [title copy];
        _pageText = [text copy];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = _pageTitle;
    self.view.backgroundColor = [UIColor systemBackgroundColor];

    UITextView *tv = [[UITextView alloc] initWithFrame:self.view.bounds];
    tv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    tv.editable = NO;
    tv.selectable = YES;           // 让用户能全选复制
    tv.alwaysBounceVertical = YES;
    tv.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
    tv.textContainerInset = UIEdgeInsetsMake(16, 16, 24, 16);
    tv.text = _pageText;
    [self.view addSubview:tv];
}

@end

/// 「剪贴板里没有东西」时给的步骤。写清楚是 6 个动作，一次做完不用再管。
static NSString *QPShortcutPasteHelpText(void) {
    return @"剪贴板里现在没有快捷指令名。\n"
           @"\n"
           @"做一个「导出快捷指令」的快捷指令（只需一次）：\n"
           @"1. 打开「快捷指令」App，新建一个快捷指令，名字随意。\n"
           @"2. 加动作「获取我的所有快捷指令」（不加参数）。\n"
           @"3. 加动作「重复」，重复的对象选上一步的结果。\n"
           @"4. 在「重复」里面加「文本」，内容插入变量「重复项目」的「名称」。\n"
           @"5. 在「重复」后面加「合并文本」，输入选重复的结果，分隔符选「新行」。\n"
           @"6. 最后加「拷贝到剪贴板」，内容选上一步合并出来的文本。\n"
           @"7. 跑一次这个快捷指令，然后回到这里点「从剪贴板导入名字…」。\n"
           @"\n"
           @"以后快捷指令有增减，再跑一次它就行。\n"
           @"\n"
           @"为什么面板不能直接列出来：面板跑在 SpringBoard 进程里，iOS 沙箱不允许它读\n"
           @"/var/mobile/Library/Shortcuts（诊断页会显示 EPERM=1）。剪贴板是系统允许跨 App\n"
           @"传数据的地方，所以走这条路。";
}

/// 剪贴板里已经有名字时给的说明（顶部提示用）。
static NSString *QPShortcutPreviewText(NSArray<QPShortcutItem *> *items) {
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (QPShortcutItem *it in items) {
        [names addObject:it.name];
        if (names.count >= 3) break;
    }
    NSString *head = [names componentsJoinedByString:@"、"];
    if (items.count > names.count) {
        head = [head stringByAppendingFormat:@" …等 %lu 条", (unsigned long)items.count];
    }
    return head;
}

@interface QPShortcutPickerViewController : UITableViewController
@property (nonatomic, copy) NSArray<QPShortcutItem *> *items;
@property (nonatomic, copy) void (^onPick)(QPShortcutItem *item);
/// 数据来自共享缓存（设置 App 写的），而不是本进程直读库。**不用 items.count 反推**：
/// 缓存命中时 items 也不空，但「本进程读不到库」这个事实没变，界面该说的字不一样。
@property (nonatomic) BOOL fromCache;
@property (nonatomic) BOOL fromPasteboard;
/// 剪贴板内容的缓存。**不要在 cellForRow 里现读 UIPasteboard**：iOS 16 每次读都可能弹
/// 「已粘贴」提示，列表滚动一遍就会弹好几次。只在 viewWillAppear 和点导入时各读一次。
@property (nonatomic, copy) NSArray<QPShortcutItem *> *clipItems;
@end

@implementation QPShortcutPickerViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    QPApplyFrostedSettings(self);
    self.title = @"选快捷指令";
    [self reloadFromSources];
    [self refreshFooter];
}

- (void)tableView:(UITableView *)tv willDisplayCell:(UITableViewCell *)cell forRowAtIndexPath:(NSIndexPath *)ip {
    QPFrostCell(cell);
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    QPEnsureVisible(self);
    // 从「设置」App 刷新完、或从「快捷指令」跑完导出再回来，这里的行数要跟着更新。
    self.clipItems = [QPShortcutCatalog shortcutsFromPasteboard] ?: @[];
    // 已经从剪贴板导入了就保留用户这次的选择，别被「重新读源」冲掉。
    if (!self.fromPasteboard) [self reloadFromSources];
    [self refreshFooter];
    [self.tableView reloadData];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    QPFadeOutOnLeave(self);
}

/// 两个数据源：先直读库（设置 App 进程里才有权限），再读共享缓存（设置 App 写的那份）。
/// 🔴 用**独立标志**记来自哪个源，不要用 items.count 反推：缓存命中时 items 也不空，
///    但「本进程读不到库」这个事实没变，界面该说的字不一样。
- (void)reloadFromSources {
    NSArray<QPShortcutItem *> *direct = [QPShortcutCatalog shortcutsFromDatabase] ?: @[];
    if (direct.count) {
        self.items = direct;
        self.fromCache = NO;
        return;
    }
    NSArray<QPShortcutItem *> *cached = [QPShortcutCatalog cachedShortcuts] ?: @[];
    self.items = cached;
    self.fromCache = (cached.count > 0);
}

- (void)refreshFooter {
    if (self.items.count) {
        self.tableView.tableFooterView = nil;
        return;
    }

    // 🔴 读不到就说读不到，别静默给个空表让用户以为自己没有快捷指令。
    //    而且要说清**哪一种**读不到（库没装 / 没读权限 / 表结构不认 / 表里没行）。
    //    这里给的是一个「容器 + 自适应宽度的 label」，直接拿 label 当 footer
    //    会按 label 自己的 frame 定高度，换机型/换字号文字被截一半。
    NSString *why = [QPShortcutCatalog lastStatus];
    UIView *footer = [[UIView alloc] initWithFrame:CGRectMake(0, 0, self.view.bounds.size.width, 156)];
    UILabel *tip = [[UILabel alloc] initWithFrame:CGRectInset(footer.bounds, 20, 12)];
    NSString *tail = @"\n面板跑在 SpringBoard 里读不到库（沙箱），"
                      "打开一次「设置」App 就能刷出列表（不用点任何东西）。";
    tip.text = why.length ? [NSString stringWithFormat:@"读不到快捷指令库（%@）。%@", why, tail]
                          : [NSString stringWithFormat:@"还没有快捷指令列表。%@", tail];
    tip.numberOfLines = 0;
    tip.font = [UIFont systemFontOfSize:13];
    tip.textColor = [UIColor secondaryLabelColor];
    tip.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [footer addSubview:tip];
    self.tableView.tableFooterView = footer;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return 2; }

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)section {
    if (section != 0) return (NSInteger)self.items.count;
    // 第 0 组固定四行：刷新列表 / 剪贴板导入 / 手动输入 / 读取诊断。
    return 4;
}

- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return nil;
    if (!self.items.count) return nil;
    if (self.fromPasteboard) return @"从剪贴板导入";
    return self.fromCache ? @"来自缓存（设置 App 刷新）" : @"已安装";
}

- (CGFloat)tableView:(UITableView *)tv heightForRowAtIndexPath:(NSIndexPath *)ip {
    // 第 0 组和设置页一样是「图标 + 标题 + 副标题」；快捷指令名那一组不带图标，矮一点。
    return (ip.section == 0) ? QPCellRowTall : QPCellRowShort;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    if (ip.section == 0) {
        if (ip.row == 0) {
            return QPMakeCell(@[ @"arrow.clockwise" ], QPTintTrigger(), @"刷新列表（打开一次设置 App）",
                              [QPShortcutCatalog cacheNote] ?: @"还没刷新过", YES, YES);
        }
        if (ip.row == 1) {
            NSArray<QPShortcutItem *> *clip = self.clipItems;
            return QPMakeCell(@[ @"doc.on.clipboard", @"doc.on.doc" ], QPTintTrigger(),
                              @"从剪贴板导入名字…",
                              clip.count
                                  ? [NSString stringWithFormat:@"剪贴板里有 %lu 行：%@",
                                     (unsigned long)clip.count, QPShortcutPreviewText(clip)]
                                  : @"剪贴板里没有名字时会告诉你怎么准备", YES, YES);
        }
        if (ip.row == 2) {
            return QPMakeCell(@[ @"keyboard", @"textformat" ], QPTintTrigger(),
                              @"手动输入名称…", @"只加一条", YES, YES);
        }
        return QPMakeCell(@[ @"stethoscope", @"magnifyingglass" ], QPTintTrigger(),
                          @"读取诊断…", @"看是哪种原因读不到（可复制）", YES, YES);
    }

    // 快捷指令名没有图标可给（名字是用户自己起的），保持纯文字，别硬塞一个通用图标。
    QPShortcutItem *it = self.items[(NSUInteger)ip.row];
    return QPMakeCell(nil, QPTintTrigger(), it.name,
                      it.identifier.length
                          ? it.identifier
                          : (self.fromPasteboard ? @"(剪贴板里没有 ID，按名字跑)"
                                                 : @"(没有 identifier，只能按名字跑)"),
                      NO, YES);
}

- (void)openShortcutsApp {
    NSURL *u = [NSURL URLWithString:@"shortcuts://"];
    if (u) [[UIApplication sharedApplication] openURL:u options:@{} completionHandler:nil];
}

/// 打开「设置」App 走同一段代码路径：`App-Prefs:` 在 iOS 16 可用，失败退 `prefs:`。
- (void)openSettingsApp {
    NSURL *u = [NSURL URLWithString:@"App-Prefs:"];
    if (!u) return;
    [[UIApplication sharedApplication] openURL:u options:@{} completionHandler:^(BOOL ok) {
        if (ok) return;
        NSURL *fallback = [NSURL URLWithString:@"prefs:"];
        if (fallback) {
            [[UIApplication sharedApplication] openURL:fallback options:@{} completionHandler:nil];
        }
    }];
}

- (void)applyPasteboard {
    self.clipItems = [QPShortcutCatalog shortcutsFromPasteboard] ?: @[];   // 点的时候现读一次，拿最新的
    NSArray<QPShortcutItem *> *list = self.clipItems;
    if (!list.count) {
        QPTextPageViewController *vc =
            [[QPTextPageViewController alloc] initWithPageTitle:@"准备剪贴板"
                                                           text:QPShortcutPasteHelpText()];
        // 说明页给一个直达「快捷指令」的入口，省得用户自己在桌面找。
        vc.navigationItem.rightBarButtonItem =
            [[UIBarButtonItem alloc] initWithTitle:@"打开"
                                            style:UIBarButtonItemStylePlain
                                           target:self
                                           action:@selector(openShortcutsApp)];
        [self.navigationController pushViewController:vc animated:YES];
        return;
    }
    self.items = list;
    self.fromPasteboard = YES;
    [self refreshFooter];                 // items 非空 ⇒ footer 自动清掉
    [self.tableView reloadData];
    if (self.items.count) {
        [self.tableView scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:1]
                              atScrollPosition:UITableViewScrollPositionTop
                                      animated:YES];
    }
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];

    if (ip.section == 0) {
        if (ip.row == 0) {          // 刷新列表 → 打开一次设置 App
            [self openSettingsApp];
            return;
        }
        if (ip.row == 1) {          // 从剪贴板导入
            [self applyPasteboard];
            return;
        }
        if (ip.row == 3) {          // 读取诊断
            // 诊断必须同时覆盖两件事：列表怎么读出来的、以及执行走不走得通。
            // 后者是新加的（就地执行），它不成功就会退化成「先跳一下快捷指令 App」，
            // 这正好是用户会来问的现象，所以现场要给到「本进程到底找没找到入口」。
            NSString *body = [NSString stringWithFormat:
                              @"%@\n\n===== 快捷指令执行入口 =====\n%@\n\n===== 音量键触发 =====\n%@",
                              [QPShortcutCatalog uiDiagnosticsText],
                              [QPShortcutRunner probeText],
                              [QPVolumeKeyTrigger probeText]];
            QPTextPageViewController *vc =
                [[QPTextPageViewController alloc] initWithPageTitle:@"读取诊断"
                                                               text:body];
            [self.navigationController pushViewController:vc animated:YES];
            return;
        }
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"快捷指令名称"
                                                                  message:@"填「快捷指令」App 里显示的完整名字"
                                                           preferredStyle:UIAlertControllerStyleAlert];
        [a addTextFieldWithConfigurationHandler:nil];
        [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        __weak typeof(self) ws = self;
        __weak UIAlertController *wa = a;   // 别在 alert 自己的 action 里强引用 alert（自持有环）
        [a addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
            QPShortcutPickerViewController *s = ws;
            if (!s) return;
            UITextField *tf = wa.textFields.firstObject;
            NSString *raw = tf.text ?: @"";
            NSString *name = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            if (!name.length) return;
            QPShortcutItem *it = [[QPShortcutItem alloc] init];
            it.name = name;
            it.identifier = @"";
            if (s.onPick) s.onPick(it);
            [s.navigationController popViewControllerAnimated:YES];
        }]];
        [self presentViewController:a animated:YES completion:nil];
        return;
    }

    QPShortcutItem *it = self.items[(NSUInteger)ip.row];
    if (self.onPick) self.onPick(it);
    [self.navigationController popViewControllerAnimated:YES];
}

@end

#pragma mark - 按钮编辑

#pragma mark - 按钮编辑页 / 子项编辑页

/// 顶层按钮和子项**共用同一个编辑器**，只差三件事：编辑的是哪个数组、能不能再套子项、标题。
/// 🔴 不给子项单独写一个类：字段完全一样（标题/图标/动作/值/快捷指令 ID），
///    写两份的下场是「主按钮加了新字段，子项那边忘了加」—— 这种偏差在界面上看不出来。
@interface QPButtonEditorViewController : UITableViewController
@property (nonatomic) NSUInteger index;
/// 这一层所在的数组：顶层是 `[QPStore shared].buttons`，子项是父按钮的 `items`。
/// 🔴 增删改排序全都作用在它上面 —— 写死 `[QPStore shared].buttons` 的话，
///    在子项编辑器里点「删除」会删掉一个顶层按钮。
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *list;
/// 能不能再往下套一层。配置解析封顶一层（`items` 里再写 `items` 不解析），
/// 所以子项编辑器里**不显示**子项分组 —— 显示出来就是界面在说谎。
@property (nonatomic) BOOL allowsNesting;

- (instancetype)initWithIndex:(NSUInteger)index;
- (instancetype)initWithItemIndex:(NSUInteger)index
                          inArray:(NSMutableArray<NSMutableDictionary *> *)array
                            title:(NSString *)title;
@end

@implementation QPButtonEditorViewController

- (instancetype)initWithIndex:(NSUInteger)index {
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        _index = index;
        _list = [QPStore shared].buttons;
        _allowsNesting = YES;
        self.title = @"编辑按钮";
    }
    return self;
}

- (instancetype)initWithItemIndex:(NSUInteger)index
                          inArray:(NSMutableArray<NSMutableDictionary *> *)array
                            title:(NSString *)title {
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        _index = index;
        _list = array ?: [NSMutableArray array];
        _allowsNesting = NO;
        self.title = title.length ? [@"子项 · " stringByAppendingString:title] : @"编辑子项";
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    QPApplyFrostedSettings(self);
}

- (void)tableView:(UITableView *)tv willDisplayCell:(UITableViewCell *)cell forRowAtIndexPath:(NSIndexPath *)ip {
    QPFrostCell(cell);
}

- (NSMutableDictionary *)button {
    if (self.index >= self.list.count) return nil;
    return self.list[self.index];
}

/// 子项数组（可变、可直接增删）。
///
/// 🔴 三件必须做的事，每一条都对应一种「看起来能用、其实在毁数据」的写法：
///   ① 没有 `items` 键就**建出来**（新建的「子菜单」按钮盘里没有这个键，
///      取不到就直接返回，会让「＋ 添加子项」第一次点无声无息什么也不做）；
///   ② 有内容就**只换容器、不丢内容**（如果盘里那份不是可变容器，直接新建空数组
///      会把用户手写的子项静默清掉）；
///   ③ 元素要逐项过一遍：非字典的剔掉（`QPStr` 对非字典取键会崩），字典换成可变的
///      （不然下一句 `it[@"title"] = …` 就是「向不可变字典发可变消息」直接崩）。
- (NSMutableArray<NSMutableDictionary *> *)itemArray {
    NSMutableDictionary *b = [self button];
    if (!b) return nil;

    id items = b[@"items"];
    // ① 常态快路：已经是「可变数组 + 元素全是可变字典」就原样返回。
    //    🔴 必须返回**同一个对象**：子项编辑器拿着这个数组当自己的 `list` 用，
    //    每次调用都新建一份的话，子项里改的东西就写到了没人认领的副本上。
    if ([items isKindOfClass:[NSMutableArray class]]) {
        BOOL clean = YES;
        for (id it in (NSMutableArray *)items) {
            if (![it isKindOfClass:[NSMutableDictionary class]]) { clean = NO; break; }
        }
        if (clean) return (NSMutableArray<NSMutableDictionary *> *)items;
    }

    // ② 修一次：容器不是可变的就 mutableCopy（**不丢内容**），
    //    元素里非字典的剔掉（`QPStr` 对非字典取键会崩）、字典换成可变的
    //    （否则下一句 `it[@"title"] = …` 是「向不可变字典发可变消息」，直接崩）。
    NSMutableArray *src = [items isKindOfClass:[NSArray class]]
                        ? ([items isKindOfClass:[NSMutableArray class]] ? (NSMutableArray *)items
                                                                      : [items mutableCopy])
                        : [NSMutableArray array];
    NSMutableArray<NSMutableDictionary *> *out = [NSMutableArray arrayWithCapacity:src.count];
    for (id it in src) {
        if (![it isKindOfClass:[NSDictionary class]]) continue;
        [out addObject:[it isKindOfClass:[NSMutableDictionary class]] ? it : [it mutableCopy]];
    }
    b[@"items"] = out;      // 🔴 一定要回写：返回的是这一份，不回写就改了白改
    return out;
}

/// 什么时候显示「子项」分组：只有在**顶层**、且动作已经是 menu 时。
/// 动作不是 menu 却列出子项，等于让人编辑一堆不生效的数据。
- (BOOL)showsItemsSection {
    return self.allowsNesting && [QPStr([self button], @"action", @"") isEqualToString:@"menu"];
}

- (NSInteger)itemsSection { return 1; }

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    QPEnsureVisible(self);
    [self.tableView reloadData];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    QPFadeOutOnLeave(self);
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv {
    return [self showsItemsSection] ? 3 : 2;
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)section {
    if (section == [self itemsSection] && [self showsItemsSection]) {
        return (NSInteger)[self itemArray].count + 1;     // 末尾一行「＋ 添加子项」
    }
    if (section != 0) return 3;                           // 操作：上移 / 下移 / 删除
    NSString *action = QPStr([self button], @"action", @"");
    return [action isEqualToString:@"shortcut"] ? 5 : 4;
}

- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return @"按钮";
    if (section == [self itemsSection] && [self showsItemsSection]) return @"子项";
    return @"操作";
}

- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        // 这一句是「自动图标」唯一的说明位：图标页第一行「自动」把它讲清楚太远了，
        // 用户改动作时就得知道「不用挑图标」。
        return @"「打开 App」这一类不填图标就用 App 自己的图标；想换回符号图标，去图标页选一个"
               @"（第一行「自动」= 清空符号、改回跟随 App）。";
    }
    if (section == [self itemsSection] && [self showsItemsSection]) {
        return @"点一行编辑子项；子项只能一层（子项里不能再套子项）。改完不用 respring，下次拉出面板就生效。";
    }
    return nil;
}

- (void)commitAndRefresh {
    [self commitOnly];
    [self.tableView reloadData];
}

/// 只写盘（失败弹窗），不 reloadData —— v0.1.56：子页（图标页/自定义符号页）还没退回来时
/// 本页被盖着，刷了也看不见；返回本页时 `viewWillAppear` 本来就会统一 reloadData 一次，
/// 所以从子页回来的保存只写盘，别凑成「刷两遍」。
- (void)commitOnly {
    if ([[QPStore shared] commit]) return;
    // 写盘失败要当场说，不能静默 —— 否则用户以为存上了，重启后全没了。
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"保存失败"
                                                               message:@"config.plist 写不进去，详见 qp.log"
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

- (CGFloat)tableView:(UITableView *)tv heightForRowAtIndexPath:(NSIndexPath *)ip {
    // 字段区（section 0）和子项区都是「图标 + 标题 + 副标题」；只有末尾的「操作」是单行小格。
    if (ip.section == 0) return QPCellRowTall;
    if (ip.section == [self itemsSection] && [self showsItemsSection]) return QPCellRowTall;
    return QPCellRowShort;
}

- (UITableViewCell *)textFieldCellWithTitle:(NSString *)title
                                        key:(NSString *)key
                                placeholder:(NSString *)placeholder
                                    enabled:(BOOL)enabled
                                    symbols:(NSArray<NSString *> *)symbols
                                       tint:(UIColor *)tint {
    NSMutableDictionary *b = [self button];
    QPSettingCell *c = QPMakeCell(symbols, tint, title, enabled ? nil : @"该动作不需要值", NO, NO);

    UITextField *tf = [[UITextField alloc] initWithFrame:CGRectMake(0, 0, 170, 32)];
    tf.text = QPStr(b, key, @"");
    tf.placeholder = placeholder;
    tf.textAlignment = NSTextAlignmentRight;
    tf.font = [UIFont systemFontOfSize:15];
    tf.autocorrectionType = UITextAutocorrectionTypeNo;
    tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    tf.returnKeyType = UIReturnKeyDone;
    tf.enabled = enabled;
    tf.accessibilityIdentifier = key;      // 一个 key 一个字面量，回调里按它写回
    [tf addTarget:self action:@selector(textFieldDone:) forControlEvents:UIControlEventEditingDidEndOnExit];
    [tf addTarget:self action:@selector(textFieldDone:) forControlEvents:UIControlEventEditingDidEnd];
    c.accessoryView = tf;
    return c;
}

- (void)textFieldDone:(UITextField *)tf {
    // 🔴 先退位，再写回 + 刷新。
    //    `commitAndRefresh` 会 `reloadData`，而这个 cell **没有复用标识**（每次新建）⇒
    //    正在编辑的输入框会被当场移出视图树。移出之后 `endEditing:` 再也找不到它，
    //    第一响应者就留在一个孤儿视图上 —— 键盘会在下一次任意触摸时被重新顶起来，
    //    用户看到的是「点面板任何地方都弹键盘」。
    [tf resignFirstResponder];
    NSString *key = tf.accessibilityIdentifier;
    NSMutableDictionary *b = [self button];
    if (!key || !b) return;
    b[key] = tf.text ?: @"";
    // 手改名字就不再代表那个选中的快捷指令了，ID 必须跟着失效，
    // 否则执行时会用旧 ID 反查到另一个名字，用户完全看不出为什么跑错。
    if ([key isEqualToString:@"value"] &&
        [QPStr(b, @"action", @"") isEqualToString:@"shortcut"]) {
        [b removeObjectForKey:@"shortcutID"];
    }
    [self commitAndRefresh];
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    NSMutableDictionary *b = [self button];
    if (!b) return [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];

    if (ip.section == 0) {
        NSString *action = QPStr(b, @"action", @"");
        UIColor *actTint = QPTintForAction(action);
        switch (ip.row) {
            case 0:
                return [self textFieldCellWithTitle:@"标题" key:@"title"
                                        placeholder:@"显示的名字" enabled:YES
                                            symbols:@[ @"textformat", @"tag" ] tint:QPTintButtons()];
            case 1: {
                // 这一行的徽章就是按钮**当前**的图标：改完立刻看见，不用回面板确认。
                NSString *sym = QPStr(b, @"symbol", @"");
                NSString *bid = QPStr(b, @"value", @"");
                BOOL isApp = [action isEqualToString:@"app"] && bid.length;
                UIImage *appIcon = (!sym.length && isApp) ? [QPAppIcon iconForBundleIdentifier:bid] : nil;
                // 🔴 副标题必须说清「这个图标是哪来的」，三种状态不能混成一句话：
                //    手选的 / 自动取到的 / 自动但取不到（多半是 bundleId 写错，得让他去查）。
                NSString *detail = nil;
                if (sym.length) {
                    detail = [NSString stringWithFormat:@"手动：%@", sym];
                } else if (appIcon) {
                    detail = @"自动 · 用 App 自己的图标";
                } else if (isApp) {
                    detail = @"自动取不到：这个 App 的值对吗？";
                } else {
                    detail = @"(未设置，面板上显示首字母)";
                }
                QPSettingCell *cell = QPMakeCell(@[ sym, @"photo.fill" ], actTint, @"图标", detail, YES, YES);
                if (appIcon) [cell applyImage:appIcon];
                return cell;
            }
            case 2:
                return QPMakeCell(QPSymbolsForAction(action), actTint, @"动作",
                                  QPActionTitle(action), YES, YES);
            case 3: {
                // 0.1.36：占位符跟着动作说话 —— 通知名不是 bundleId/URL，写错提示会让人以为填错了东西。
                NSString *hint = @"";
                if ([action isEqualToString:@"notify"]) hint = @"通知名（如 com.yxh41.slip.settings）";
                else if (QPActionNeedsValue(action))     hint = @"bundleId 或 URL";
                return [self textFieldCellWithTitle:@"值" key:@"value"
                                        placeholder:hint
                                            enabled:QPActionNeedsValue(action)
                                            symbols:@[ @"pencil", @"square.and.pencil" ]
                                               tint:QPTintNeutral()];
            }
            default: {   // case 4: 只有 shortcut 才有这一行
                NSString *sid = QPStr(b, @"shortcutID", @"");
                NSString *detail = sid.length ? QPStr(b, @"value", @"(已选，未记下名字)") : @"未选择";
                return QPMakeCell(@[ @"list.bullet", @"bolt.fill" ], QPTintTrigger(),
                                  @"从已安装快捷指令中选择", detail, YES, YES);
            }
        }
    }

    if (ip.section == [self itemsSection] && [self showsItemsSection]) {
        NSArray<NSMutableDictionary *> *items = [self itemArray];
        if ((NSUInteger)ip.row >= items.count) {      // 末尾：添加
            return QPMakeCell(@[ @"plus.circle.fill" ], QPTintAdd(), @"添加子项",
                              @"默认给一个锁屏，加完就能用", NO, YES);
        }
        NSMutableDictionary *it = items[(NSUInteger)ip.row];
        NSString *action = QPStr(it, @"action", @"");
        NSString *value = QPStr(it, @"value", @"");
        NSString *detail = QPActionNeedsValue(action) && value.length
                         ? [NSString stringWithFormat:@"%@ · %@", QPActionTitle(action), value]
                         : QPActionTitle(action);
        return QPMakeCell(@[ QPStr(it, @"symbol", @""), @"app.fill" ], QPTintForAction(action),
                          QPStr(it, @"title", @"(无标题)"), detail, YES, YES);
    }

    if (ip.row == 0) {
        UITableViewCell *c = QPPlainCell(@[ @"arrow.up" ], QPTintButtons(), @"上移", nil);
        c.textLabel.enabled = (self.index > 0);
        return c;
    }
    if (ip.row == 1) {
        UITableViewCell *c = QPPlainCell(@[ @"arrow.down" ], QPTintButtons(), @"下移", nil);
        c.textLabel.enabled = (self.index + 1 < self.list.count);
        return c;
    }
    return QPPlainCell(@[ @"trash.fill" ], QPTintDanger(),
                       self.allowsNesting ? @"删除这个按钮" : @"删除这个子项",
                       [UIColor systemRedColor]);
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    NSMutableDictionary *b = [self button];

    if (ip.section == 0) {
        if (!b) return;
        if (ip.row == 1) {   // 图标
            QPIconViewController *vc = [[QPIconViewController alloc] initWithSelected:QPStr(b, @"symbol", @"")];
            __weak typeof(self) ws = self;
            vc.onPick = ^(NSString *symbol) {
                QPButtonEditorViewController *s = ws;
                if (!s) return;
                s.button[@"symbol"] = symbol;
                // 🔴 v0.1.56：不在这里 reloadData（本页此刻被图标页盖着，刷了看不见 ——
                //    旧写法 `commitAndRefresh` 与图标页自己的刷新凑成「保存返回刷两遍」）。
                //    只写盘；图标页 pop 回本页时 `viewWillAppear` 统一 reloadData 一次。
                [s commitOnly];
            };
            [self.navigationController pushViewController:vc animated:YES];
        } else if (ip.row == 2) {   // 动作类型
            // 🔴 子项里不提供「子菜单」这个选项：配置解析封顶一层（`items` 里的 `items`
            //    不解析），给了选项却永远展开不了 —— 那是界面在暗示一件代码没做的事。
            NSMutableArray<NSString *> *ids = [NSMutableArray array];
            NSMutableArray<NSString *> *titles = [NSMutableArray array];
            NSMutableArray<NSString *> *syms = [NSMutableArray array];
            for (NSString *aid in QPActionIDs()) {
                if (!self.allowsNesting && [aid isEqualToString:@"menu"]) continue;
                [ids addObject:aid];
                [titles addObject:QPActionTitle(aid)];
                [syms addObject:QPSymbolsForAction(aid).firstObject ?: @"circle.fill"];
            }
            NSInteger cur = (NSInteger)[ids indexOfObject:QPStr(b, @"action", @"")];
            if (cur == (NSInteger)NSNotFound) cur = -1;    // -1 = 一个都不打勾（不撒谎）
            QPChoiceViewController *vc = [[QPChoiceViewController alloc] initWithTitle:@"动作类型"
                                                                                items:titles
                                                                             selected:cur];
            vc.symbols = syms;      // 与 titles 同一次循环生成，天然一一对应
            vc.details = ids;       // 副标题给 plist 里的原值：要手改配置的人用得着
            vc.tint = QPTintButtons();
            __weak typeof(self) ws = self;
            vc.onPick = ^(NSInteger idx) {
                QPButtonEditorViewController *s = ws;
                if (!s) return;
                if (idx < 0 || idx >= (NSInteger)ids.count) return;
                NSString *aid = ids[(NSUInteger)idx];
                s.button[@"action"] = aid;
                if (!QPActionNeedsValue(aid)) s.button[@"value"] = @"";
                // 换了动作就别留着旧快捷指令 ID：它已经不属于这个按钮了。
                if (![aid isEqualToString:@"shortcut"]) [s.button removeObjectForKey:@"shortcutID"];
                // 🔴 v0.1.57：同图标那条路 —— 本页此刻被动作类型页盖着，reloadData 刷了看不见；
                //    只写盘，返回本页时 `viewWillAppear` 统一 reloadData 一次。
                [s commitOnly];
            };
            [self.navigationController pushViewController:vc animated:YES];
        } else if (ip.row == 4 && [QPStr(b, @"action", @"") isEqualToString:@"shortcut"]) {
            QPShortcutPickerViewController *vc =
                [[QPShortcutPickerViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];
            __weak typeof(self) ws = self;
            vc.onPick = ^(QPShortcutItem *item) {
                QPButtonEditorViewController *s = ws;
                if (!s) return;
                s.button[@"value"] = item.name ?: @"";
                // 没有 ID 就**删键**，不留空串：空串也是非 nil，后面判 `shortcutID.length`
                // 虽然挡得住，但盘里多一个 "" 让人以为「选了但没记下」。
                if (item.identifier.length) s.button[@"shortcutID"] = item.identifier;
                else [s.button removeObjectForKey:@"shortcutID"];
                // 🔴 v0.1.57：同上 —— 被快捷指令页盖着时不盲刷，返回本页 viewWillAppear 刷一次。
                [s commitOnly];
            };
            [self.navigationController pushViewController:vc animated:YES];
        }
        return;
    }

    // 子项区：点一行进去编辑，末行添加
    if (ip.section == [self itemsSection] && [self showsItemsSection]) {
        NSMutableArray<NSMutableDictionary *> *items = [self itemArray];
        if (!items) return;
        if ((NSUInteger)ip.row >= items.count) {
            // 🔴 默认给一个**完整可用**的动作（lock 不需要参数）：默认值要是「有动作没值」，
            //    用户添加完直接就点，会得到一个什么都不做的死格子。
            [items addObject:[@{ @"title": [NSString stringWithFormat:@"子项 %lu", (unsigned long)items.count + 1],
                                 @"symbol": @"lock.fill",
                                 @"action": @"lock",
                                 @"value": @"" } mutableCopy]];
            [self commitAndRefresh];
        }
        if (!items.count) return;      // 空数组减一会把 NSUInteger 翻成一个巨大的行号
        NSUInteger row = MIN((NSUInteger)ip.row, items.count - 1);
        QPButtonEditorViewController *vc =
            [[QPButtonEditorViewController alloc] initWithItemIndex:row
                                                           inArray:items
                                                             title:QPStr(items[row], @"title", @"")];
        [self.navigationController pushViewController:vc animated:YES];
        return;
    }

    // 操作区：增删改排序全部作用在 `self.list`（顶层是 buttons，子项是父按钮的 items）
    NSMutableArray<NSMutableDictionary *> *btns = self.list;
    if (ip.row == 0) {
        if (self.index == 0 || self.index >= btns.count) return;
        [btns exchangeObjectAtIndex:self.index withObjectAtIndex:self.index - 1];
        self.index -= 1;
        [self commitAndRefresh];
    } else if (ip.row == 1) {
        if (self.index + 1 >= btns.count) return;
        [btns exchangeObjectAtIndex:self.index withObjectAtIndex:self.index + 1];
        self.index += 1;
        [self commitAndRefresh];
    } else {
        __weak typeof(self) ws = self;
        UIAlertController *a = [UIAlertController alertControllerWithTitle:(self.allowsNesting ? @"删除按钮" : @"删除子项")
                                                                  message:QPStr(b, @"title", @"这个按钮")
                                                           preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [a addAction:[UIAlertAction actionWithTitle:@"删除" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) {
            QPButtonEditorViewController *s = ws;
            if (!s) return;
            NSMutableArray<NSMutableDictionary *> *list = s.list;
            if (s.index < list.count) [list removeObjectAtIndex:s.index];
            [[QPStore shared] commit];
            [s.navigationController popViewControllerAnimated:YES];
        }]];
        [self presentViewController:a animated:YES completion:nil];
    }
}

@end

#pragma mark - 设置主页

typedef NS_ENUM(NSInteger, QPSettingsSection) {
    QPSectionLook = 0,
    QPSectionVolume,        // 音量面板：现在只有「显示百分比」，后面的定时小滑块也归这里
    QPSectionPaging,        // 0.1.27：分页 —— 只有「子菜单返回停在当前页」这一行
    QPSectionPop,
    QPSectionTrigger,
    QPSectionLandscape,
    QPSectionButtons,
};

@interface QPSettingsViewController ()
/// 上次见到的按钮表指纹（v0.0.77）。从子页回来只有它变了才刷按钮那一节。
@property (nonatomic, copy) NSString *buttonsSignature;
/// 0.1.33：按钮节就地拖拽排序。仿清稿「面板模式」：进排序态表才 editing，
/// 其它节编辑样式一律 None —— 不让整页冒出红色减号，也不动右上角 Done。
@property (nonatomic) BOOL sortingButtons;
@end

@implementation QPSettingsViewController

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    QPApplyFrostedSettings(self);
    self.title = @"快捷面板";
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                      target:self
                                                      action:@selector(handleDone:)];
    // 0.1.33：排序入口放左上，不抢右上 Done（那是关整个设置页，用户习惯了）。
    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"排序"
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(toggleSorting:)];
    // 大标题：本页是根页面，往下滚会收成小标题；推进去的子页面自动是 inline 标题。
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeAlways;
    self.navigationController.navigationBar.prefersLargeTitles = YES;
    // 行高交给 heightForRowAtIndexPath:，这里不再写死一个全局值。
    // 🔴 首屏先把指纹记下来（必须是**同步**）：否则紧接着的第一次 viewWillAppear
    //    会以「nil ≠ 有值」白刷一次按钮节。
    self.buttonsSignature = QPButtonsSignature();
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    QPEnsureVisible(self);         // 本页离场时淡到 0，pop 回来必须复原
    // 🔴 v0.0.77：不能整表 reloadData。
    //    它会把外观/弹出动画/触发/横屏四节的 cell 全部重建 —— 62% 半透明的卡片会闪成实底
    //    （0.0.75 真机已证「不重建就不闪」），还会白扔一遍四个 stepper 的实例。
    //    从子页回来**真正可能变的只有按钮表**（编辑 / 新增 / 删除 / 排序），所以只比它的指纹，
    //    变了才刷按钮那一节；没变就一行都不碰。
    NSString *sig = QPButtonsSignature();
    if ([sig isEqualToString:self.buttonsSignature]) return;
    self.buttonsSignature = sig;
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:QPSectionButtons]
                  withRowAnimation:UITableViewRowAnimationNone];
}

/// 0.1.33：左上「排序 / 完成」。清稿是把右上角改成编辑/完成，
/// 我们右上角已有 Done（关整个设置页）⇒ 入口挪到左上，行为一致：
/// 只有排序态表才 editing；松手就已经写盘，「完成」只负责退出这个态。
/// 🔴 0.1.34：这里**不能** reloadSections —— 按钮节的 cell 是 62% 半透明磨砂，
///    重建 cell 会重绘一帧、整块闪成实底（v0.0.75 真机已证「不重建就不闪」）。
///    改成直接改屏上可见 cell 的 showsReorderControl / accessoryType，
///    再把 setEditing 放最后：三横由系统的编辑动画自己带出来，磨砂一帧都不重画。
- (void)toggleSorting:(id)sender {
    BOOL on = !self.sortingButtons;
    self.sortingButtons = on;
    for (NSIndexPath *ip in [self.tableView indexPathsForVisibleRows]) {
        if (ip.section != QPSectionButtons) continue;
        UITableViewCell *c = [self.tableView cellForRowAtIndexPath:ip];
        if (!c) continue;
        c.showsReorderControl = on;
        // 排序态箭头让位给三横；退出时恢复箭头（「添加」行始终保留箭头，不动它）。
        if (ip.row < (NSInteger)[QPStore shared].buttons.count) {
            c.accessoryType = on ? UITableViewCellAccessoryNone
                                 : UITableViewCellAccessoryDisclosureIndicator;
        }
    }
    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:(on ? @"完成" : @"排序")
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(toggleSorting:)];
    if (!on) self.buttonsSignature = QPButtonsSignature();
    [self.tableView setEditing:on animated:YES];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    // 🔴 v0.0.72 残影根治的关键一步：本页就是用户看到的那个「磨砂后面的残留」。
    //    push 进子页时把自己淡掉，子页磨砂就没有东西可糊。
    // 🔴 v0.1.64：整个设置页关闭时不再直接 return —— 关闭转场刚起步就通知面板
    //    同步淡入，让 modal 滑落与面板回显衔接成一次完整动画，中间不留空桌面。
    if (self.isBeingDismissed || self.navigationController.isBeingDismissed) {
        void (^will)(void) = self.onWillDismiss;
        self.onWillDismiss = nil;
        if (will) will();
        return;
    }
    QPFadeOutOnLeave(self);
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    // 等消失完成再回调：编辑页返回时 isBeingDismissed 为 NO，不会误触发面板刷新。
    BOOL dismissed = self.isBeingDismissed || self.navigationController.isBeingDismissed;
    if (!dismissed || !self.onFinish) return;
    void (^f)(void) = self.onFinish;
    self.onFinish = nil;         // 只跑一次，避免重复约定
    f();
}

- (void)handleDone:(id)sender {
    // 🔴 关设置页**不负责**结束编辑：`dismissViewControllerAnimated:` 只拆视图树，
    //    而键盘是独立窗口、跟第一响应者走 ⇒ 面板那边只看到「设置页没了、键盘还在」。
    //    两条都走一遍，孤儿输入框（已经被 reload 移除的那些）也能兜住。
    [self.view endEditing:YES];
    QPDismissKeyboard();
    // 🔴 v0.1.64：改为系统 coverVertical 向下滑落，与弹出时的上滑对称。
    //    窗口尺寸必须等 `onFinish`（viewDidDisappear = 转场结束后）才由 `modalGone` 收回卡片：
    //    过渡动画中途改窗口大小会让 modal 的 view 停在窗口上不消失（全屏残留吃点击）。
    //    面板淡入由 `onWillDismiss` 在转场起步时同步启动，不留空桌面。
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return 7; }

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case QPSectionLook:    return 6;   // 列数/最大高度/触发范围(可视化)/面板位置/侧边列数/横屏入口
        case QPSectionVolume:  return 2;   // 显示百分比 / 点面板外收起
        case QPSectionPaging:  return 1;   // 子菜单返回停在当前页
        case QPSectionPop:     return QPPopStyleCount() + 1;   // 各档 + 时长
        case QPSectionTrigger: return 5;   // Home 条 / 状态栏 / 快捷指令就地执行 / 音量键 / 音量键保留音量
        case QPSectionLandscape: return 2;   // 列数 / 面板位置（0.1.30：撤掉只读的「独立按钮表」说明行）
        default:               return (NSInteger)[QPStore shared].buttons.count + 1;   // +1 是「添加」
    }
}

/// 0.1.33：只有按钮节里**已经存在的按钮**能拖。末尾「添加按钮」不是配置里的按钮，
/// 让它参与移动会把模板行塞进真正写盘的数组。
- (BOOL)tableView:(UITableView *)tv canMoveRowAtIndexPath:(NSIndexPath *)ip {
    return self.sortingButtons && ip.section == QPSectionButtons
        && ip.row < (NSInteger)[QPStore shared].buttons.count;
}

/// 排序态不要红色减号：删除仍留在编辑页（那里有确认弹窗），这里只改顺序。
- (UITableViewCellEditingStyle)tableView:(UITableView *)tv
           editingStyleForRowAtIndexPath:(NSIndexPath *)ip {
    return UITableViewCellEditingStyleNone;
}

/// 编辑态默认整行右移，会把三横挤到屏幕外；这一页所有节都不缩进。
- (BOOL)tableView:(UITableView *)tv shouldIndentWhileEditingRowAtIndexPath:(NSIndexPath *)ip {
    return NO;
}

/// 松手即写盘，不等点「完成」。
/// 🔴 remove+insert 而不是 exchangeObjectAtIndex：拖到第 N 行的语义是「插到 N」，
///    跨多行拖动时 exchange 只换两端、中间全乱。to.row 是移动后的位置，
///    remove 之后要夹到新的 count，否则末行往前拖会越界。
- (void)tableView:(UITableView *)tv moveRowAtIndexPath:(NSIndexPath *)from
                                           toIndexPath:(NSIndexPath *)to {
    if (from.section != QPSectionButtons || to.section != QPSectionButtons) return;
    NSMutableArray<NSMutableDictionary *> *btns = [QPStore shared].buttons;
    NSUInteger src = (NSUInteger)from.row;
    if (src >= btns.count) return;
    id moved = btns[src];
    [btns removeObjectAtIndex:src];
    NSUInteger dst = (NSUInteger)to.row;
    if (dst > btns.count) dst = btns.count;
    [btns insertObject:moved atIndex:dst];
    [[QPStore shared] commit];
    self.buttonsSignature = QPButtonsSignature();
}

- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case QPSectionLook:    return @"外观";
        case QPSectionVolume:  return @"音量面板";
        case QPSectionPaging:  return @"分页";
        case QPSectionPop:     return @"弹出动画";
        case QPSectionTrigger: return @"触发";
        case QPSectionLandscape: return @"横屏（单独配置）";
        default:               return @"按钮";
    }
}

- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)section {
    switch (section) {
        case QPSectionLook:
            return @"面板位置 = 从哪一侧长出来，同时决定排布：上下是横排（用列数），左右是竖排（用侧边列数）。"
                   @"最大高度只限制按钮网格；音量面板按自己的高度显示，不受此项限制。"
                   @"屏宽放不下所设列数时会自动减少列数，不会出现只露半截的按钮。";
        case QPSectionVolume:
            return @"百分比显示在滑块底部。关掉就只剩液面高度 —— 液面本身就是读数，"
                   @"百分比只是让它更精确。改完下次打开面板生效。"
                   @"「点面板外收起」关掉后，面板要靠拖回原方向或返回键关。";
        case QPSectionPaging:
            return @"按钮多到一页放不下时会分页，左右滑翻页，底部显示页码点（只有一页时不显示）。"
                   @"这里是「从子菜单 / 音量面板返回网格」停在哪一页：关掉 = 一律回第 1 页；"
                   @"打开 = 回到点开它之前那一页。子菜单内部自己不分页。改完下次返回生效。";
        case QPSectionPop:
            return @"q 弹来自阻尼过冲：soft 不回弹／bouncy 弹一下／elastic 回弹两下。"
                   @"果冻档靠形变而不是位移：jelly 竖向颤三下／jellyhard 颤两下更狠／jellywob 横向晃。"
                   @"时长低于下限会被自动抬高（回弹档 0.30s、果冻档 0.36~0.42s），否则回弹和颤动会被压掉。";
        case QPSectionTrigger:
            return @"Home 条下拉关掉后，触发完全交给 Actra 里绑的手势。状态栏下拉默认不接管，"
                   @"否则控制中心就没有入口了。音量键默认也不接管 —— 那同样是系统唯一的入口，"
                   @"打开后按音量键不再调音量（可在下面那行改回来）。";
        case QPSectionLandscape:
            return @"这里只调横屏列数和面板位置；没写的键沿用竖屏值，改完旋转屏幕即生效。"
                   @"横屏按钮表需手写 config.plist 的 landscape.buttons（格式同主按钮表），此页不提供编辑。";
        case QPSectionButtons:
            return @"点一行编辑；点左上「排序」后，按住行尾三横上下拖即可改顺序，松手就保存。"
                   @"编辑页里的上移/下移仍保留，可用来微调。关掉本页面板内容即更新。";
        default:
            return nil;
    }
}

- (CGFloat)tableView:(UITableView *)tv heightForRowAtIndexPath:(NSIndexPath *)ip {
    // 弹出动画各档只有一行字（勾在右边），其余都是「图标 + 标题 + 副标题」。
    if (ip.section == QPSectionPop && ip.row < QPPopStyleCount()) return QPCellRowShort;
    return QPCellRowTall;
}

- (UIStepper *)stepperMin:(double)lo max:(double)hi step:(double)step value:(double)value action:(SEL)action {
    UIStepper *sp = [[UIStepper alloc] init];
    sp.minimumValue = lo;
    sp.maximumValue = hi;
    sp.stepValue = step;
    sp.value = value;
    [sp addTarget:self action:action forControlEvents:UIControlEventValueChanged];
    return sp;
}

- (UISwitch *)switchOn:(BOOL)on action:(SEL)action {
    UISwitch *sw = [[UISwitch alloc] init];
    sw.on = on;
    [sw addTarget:self action:action forControlEvents:UIControlEventValueChanged];
    return sw;
}

- (void)tableView:(UITableView *)tv willDisplayCell:(UITableViewCell *)cell forRowAtIndexPath:(NSIndexPath *)ip {
    QPFrostCell(cell);
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    NSMutableDictionary *doc = [QPStore shared].doc;

    switch (ip.section) {
        case QPSectionLook: {
            QPSettingCell *c = nil;
            if (ip.row == 0) {
                NSInteger cols = (NSInteger)QPDbl(doc, @"columns", 4);
                c = QPMakeCell(@[ @"square.grid.2x2" ], QPTintLook(),
                               QPTitleColumns(cols),
                               @"2 ~ 8（屏宽放不下时自动减少）", NO, NO);
                c.accessoryView = [self stepperMin:2 max:8 step:1 value:cols action:@selector(columnsChanged:)];
            } else if (ip.row == 1) {
                double pct = QPDbl(doc, @"maxHeightPercent", 0.45) * 100.0;
                c = QPMakeCell(@[ @"arrow.up.and.down" ], QPTintLook(),
                               QPTitleMaxHeight(pct),
                               @"占屏幕高度 20% ~ 90%", NO, NO);
                c.accessoryView = [self stepperMin:20 max:90 step:5 value:pct action:@selector(maxHeightChanged:)];
            } else if (ip.row == 2) {
                double dist = QPDbl(doc, @"triggerDistance", 70);
                c = QPMakeCell(@[ @"hand.draw", @"hand.point.up" ], QPTintLook(),
                               [NSString stringWithFormat:@"触发范围：%.0f pt", dist],
                               @"点开看屏幕示意图，拖滑块调", YES, YES);
            } else if (ip.row == 3) {
                c = QPMakeCell(@[ @"rectangle.split.2x1", @"rectangle.grid.1x2" ], QPTintLook(),
                               @"面板位置",
                               QPAnchorTitle(QPStr(doc, @"anchorMode", @"auto")), YES, YES);
            } else if (ip.row == 4) {
                NSInteger side = (NSInteger)QPDbl(doc, @"sideColumns", 2);
                c = QPMakeCell(@[ @"rectangle.split.3x1", @"rectangle.split.2x1" ], QPTintLook(),
                               QPTitleSideColumns(side),
                               @"左侧/右侧竖排时用；2 ~ 4", NO, NO);
                c.accessoryView = [self stepperMin:2 max:4 step:1 value:side action:@selector(sideColumnsChanged:)];
            } else {
                c = QPMakeCell(@[ @"rectangle.landscape.rotate", @"rectangle" ], QPTintLandscape(),
                               @"横屏单独配置",
                               @"列数/位置/按钮表可跟竖屏不同", YES, YES);
            }
            return c;
        }

        case QPSectionVolume: {
            if (ip.row == 1) {
                BOOL outside = QPBool(doc, @"dismissOnOutsideTap", YES);
                QPSettingCell *c1 = QPMakeCell(@[ @"hand.tap", @"cursorarrow" ],
                                              QPTintForAction(@"volume"),
                                              @"点面板外收起",
                                              QPDismissOutsideDetail(outside), NO, NO);
                c1.accessoryView = [self switchOn:outside action:@selector(dismissOutsideChanged:)];
                return c1;
            }
            BOOL on = QPBool(doc, @"showVolumePercent", YES);
            QPSettingCell *c = QPMakeCell(@[ @"percent", @"number" ], QPTintForAction(@"volume"),
                                         @"显示音量百分比",
                                         QPVolPercentDetail(on), NO, NO);
            c.accessoryView = [self switchOn:on action:@selector(showVolumePercentChanged:)];
            return c;
        }

        case QPSectionPaging: {
            BOOL on = QPBool(doc, @"restorePageOnMenuBack", NO);
            QPSettingCell *c = QPMakeCell(@[ @"arrow.uturn.backward", @"arrow.uturn.left" ],
                                         QPTintLook(),
                                         @"子菜单返回停在当前页",
                                         QPPageBackDetail(on), NO, NO);
            c.accessoryView = [self switchOn:on action:@selector(pageBackChanged:)];
            return c;
        }

        case QPSectionPop: {
            if (ip.row < QPPopStyleCount()) {
                NSString *sid = QPStr(doc, @"popStyle", @"bouncy");
                NSString *name = QPPopStyleIDs()[(NSUInteger)ip.row];
                // 每档一个形状：稳 / 弹 / 回弹两下 / 不动 / 三档果冻，一眼能对上名字。
                // 🔴 图标按 id 查（`QPPopStyleIcon`），不按下标取数组 —— 见那个函数的注释。
                BOOL on = [sid isEqualToString:name];
                QPSettingCell *c = QPMakeCell(QPPopStyleIcon(name), QPTintPop(),
                                             QPPopStyleTitle(name), nil, NO, YES);
                c.accessoryType = on ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
                return c;
            }
            double dur = QPDbl(doc, @"popDuration", 0.40);
            // 🔴 副标题必须短：这一行的滑块吃掉 165pt，留给字的宽度不到 90pt，
            //    「拖动调，松手即生效」会被折成两行，标题也折，加起来超过行高。
            QPSettingCell *c = QPMakeCell(@[ @"timer", @"clock" ], QPTintPop(),
                                         QPTitlePopDuration(dur),
                                         @"松手即生效", NO, NO);
            UISlider *sl = [[UISlider alloc] initWithFrame:CGRectMake(0, 0, 165, 34)];
            sl.minimumValue = 0.10;
            sl.maximumValue = 1.00;
            sl.value = (float)dur;
            [sl addTarget:self action:@selector(popDurationChanged:) forControlEvents:UIControlEventValueChanged];
            c.accessoryView = sl;
            return c;
        }

        case QPSectionTrigger: {
            if (ip.row == 2) {
                // 🔴 这一行的副标题必须同时说清两件事：这台系统上到底有没有入口、
                //    以及开关是开是关（关掉就走 URL scheme，一定会跳 App）。
                //    只显示「有没有入口」会让用户以为「开了就该不跳」——然后在跳 App 时找不到原因。
                BOOL inPlace = QPBool(doc, @"runShortcutInPlace", YES);
                QPSettingCell *c = QPMakeCell(@[ @"bolt.fill" ], QPTintTrigger(),
                                             @"快捷指令就地执行",
                                             QPInPlaceDetail(inPlace), NO, NO);
                c.accessoryView = [self switchOn:inPlace action:@selector(inPlaceChanged:)];
                return c;
            }
            if (ip.row == 3) {
                // 副标题要写「入口在不在」，不能只写「开着就有效」——
                // 音量控制类找不到时，开关打开也是白开，用户按音量键会觉得插件坏了。
                BOOL on = QPBool(doc, @"triggerVolumeKeys", NO);
                QPSettingCell *c = QPMakeCell(@[ @"speaker.wave.2.fill" ], QPTintTrigger(),
                                             @"音量键唤出面板", QPVolumeKeysDetail(on), NO, NO);
                c.accessoryView = [self switchOn:on action:@selector(volumeKeysChanged:)];
                return c;
            }
            if (ip.row == 4) {
                // 只在音量键触发开着时才有意义：关着的行留着但变灰，说明「不是没这个功能」。
                BOOL keysOn = QPBool(doc, @"triggerVolumeKeys", NO);
                QPSettingCell *c = QPMakeCell(@[ @"speaker.wave.3.fill", @"speaker.wave.2.fill" ],
                                             QPTintTrigger(),
                                             @"音量键同时调音量",
                                             QPKeepsVolumeDetail(keysOn), NO, NO);
                UISwitch *sw = [self switchOn:QPBool(doc, @"volumeKeyKeepsVolume", NO)
                                       action:@selector(volumeKeepsVolumeChanged:)];
                sw.enabled = keysOn;
                c.accessoryView = sw;
                return c;
            }
            QPSettingCell *c = QPMakeCell((ip.row == 0 ? @[ @"arrow.down.to.line" ]
                                                        : @[ @"chevron.down.circle", @"arrow.down.to.line" ]),
                                          QPTintTrigger(),
                                          (ip.row == 0 ? @"Home 条下拉" : @"状态栏下拉"),
                                          (ip.row == 0 ? @"关掉 = 触发权交给 Actra"
                                                       : @"默认关闭：留着控制中心的入口"), NO, NO);
            BOOL on = (ip.row == 0) ? QPBool(doc, @"triggerHomeBar", YES)
                                    : QPBool(doc, @"triggerStatusBar", NO);
            c.accessoryView = [self switchOn:on
                                       action:(ip.row == 0 ? @selector(homeBarChanged:) : @selector(statusBarChanged:))];
            return c;
        }

        case QPSectionLandscape: {
            NSMutableDictionary *ls = [NSMutableDictionary dictionary];
            NSDictionary *raw = doc[@"landscape"];
            if ([raw isKindOfClass:[NSDictionary class]]) ls = [raw mutableCopy];
            if (ip.row == 0) {
                NSInteger cols = (NSInteger)QPDbl(ls, @"columns", QPDbl(doc, @"columns", 4));
                QPSettingCell *c = QPMakeCell(@[ @"square.grid.2x2" ], QPTintLandscape(),
                                             QPTitleLandscapeColumns(cols),
                                             @"不写 = 沿用竖屏", NO, NO);
                c.accessoryView = [self stepperMin:2 max:10 step:1 value:cols action:@selector(lsColumnsChanged:)];
                return c;
            } else if (ip.row == 1) {
                NSString *cur = QPStr(ls, @"anchorMode", QPStr(doc, @"anchorMode", @"auto"));
                return QPMakeCell(@[ @"rectangle.split.2x1", @"rectangle.grid.1x2" ], QPTintLandscape(),
                                  @"横屏面板位置", QPAnchorTitle(cur), YES, YES);
            }
            // 0.1.30：原来这里有个「独立按钮表」说明行，只读、点不动，只能手写 plist ⇒ 撤掉。
            // 横屏按钮表的解析能力保留在 QPConfig（landscape.buttons），只是不再摆一个假入口。
            return nil;
        }

        default: {
            NSMutableArray<NSMutableDictionary *> *btns = [QPStore shared].buttons;
            if (ip.row < (NSInteger)btns.count) {
                NSMutableDictionary *b = btns[(NSUInteger)ip.row];
                NSString *action = QPStr(b, @"action", @"");
                NSString *value = QPStr(b, @"value", @"");
                NSString *detail = value.length
                    ? [NSString stringWithFormat:@"%@ ·  %@", action, value]
                    : (action.length ? action : @"(未设置动作)");
                // 子菜单要直接报「几项」：空子项的 menu 按钮在面板上是个死格子，
                // 只写 action 名的话，看不出问题在哪儿。
                if ([action isEqualToString:@"menu"]) {
                    NSArray *sub = [b[@"items"] isKindOfClass:[NSArray class]] ? b[@"items"] : nil;
                    detail = sub.count
                        ? [NSString stringWithFormat:@"子菜单 · %lu 项", (unsigned long)sub.count]
                        : @"子菜单 · 还没有子项（点开没反应）";
                }
                // 徽章：没手配符号的「打开 App」直接用 App 自己的图标，其余用符号/动作色。
                NSString *sym = QPStr(b, @"symbol", @"");
                QPSettingCell *cell = QPMakeCell(@[ sym, @"app.fill" ], QPTintForAction(action),
                                                QPStr(b, @"title", @"(无标题)"), detail, YES, YES);
                // 🔴 只在 symbol 为空时才接管：用户在图标页手选过符号就是他的选择，
                //    替他把符号换成 App 图标 = 「配了却不生效」。
                if (!sym.length && [action isEqualToString:@"app"] && value.length) {
                    UIImage *icon = [QPAppIcon iconForBundleIdentifier:value];
                    if (icon) [cell applyImage:icon];     // 取不到就保持 app.fill，不留空
                }
                // 0.1.33：行尾三横是系统 reorder control，默认关，必须显式打开。
                // 排序态把 disclosure 箭头让位给三横（退出时重建 cell 会恢复箭头）。
                cell.showsReorderControl = self.sortingButtons;
                if (self.sortingButtons) cell.accessoryType = UITableViewCellAccessoryNone;
                return cell;
            }
            return QPMakeCell(@[ @"plus.circle.fill" ], QPTintAdd(), @"添加按钮",
                              @"从模板里挑一个，再改它的值", NO, YES);
        }
    }
}

/// 取/建 landscape 子字典：横屏配置是字段级覆盖，只写设置了的键。
static NSMutableDictionary *QPLandscapeDoc(void) {
    NSMutableDictionary *doc = [QPStore shared].doc;
    NSMutableDictionary *ls = nil;
    if ([doc[@"landscape"] isKindOfClass:[NSDictionary class]]) {
        ls = [doc[@"landscape"] mutableCopy];
    } else {
        ls = [NSMutableDictionary dictionary];
    }
    doc[@"landscape"] = ls;
    return ls;
}

- (void)lsColumnsChanged:(UIStepper *)sp {
    QPLandscapeDoc()[@"columns"] = @((NSInteger)sp.value);
    [[QPStore shared] commit];
    QPSettingCell *c = [self visibleSettingCellAtRow:0 inSection:QPSectionLandscape];
    if (!c) { [self reloadSection:QPSectionLandscape]; return; }
    c.cellTitle = QPTitleLandscapeColumns((NSInteger)sp.value);
}

- (void)reloadSection:(NSInteger)section {
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:(NSUInteger)section]
                  withRowAnimation:UITableViewRowAnimationNone];
}

/// 拿「现在真的在屏上」的那一行；拿不到返回 nil（滚出屏外 / 行还不是 QPSettingCell）。
///
/// 🔴 v0.0.76 收口：**能用就绝不 reload**。`reloadSections:` 的代价不是慢，是
///    ① 重建 cell + 重绘磨砂一帧 ⇒ 62% 半透明的卡片闪成实底（0.0.75 真机已证不吃 reload 就不闪）；
///    ② 把这一节的 stepper / slider / switch 一起重建 —— 手指还按着的控件被销毁
///    （0.0.30 「拖到一半弹回去」就是这个，`popDurationChanged:` 里早写着不能 reload）。
///    所以：能在屏上改字就在屏上改，**只有拿不到 cell 时才退回 reloadSection 兜底**。
- (QPSettingCell *)visibleSettingCellAtRow:(NSInteger)row inSection:(NSInteger)section {
    UITableViewCell *c = [self.tableView cellForRowAtIndexPath:
                          [NSIndexPath indexPathForRow:row inSection:section]];
    return [c isKindOfClass:[QPSettingCell class]] ? (QPSettingCell *)c : nil;
}

#pragma mark 值的回调

- (void)columnsChanged:(UIStepper *)sp {
    [QPStore shared].doc[@"columns"] = @((NSInteger)sp.value);
    [[QPStore shared] commit];
    QPSettingCell *c = [self visibleSettingCellAtRow:0 inSection:QPSectionLook];
    if (!c) { [self reloadSection:QPSectionLook]; return; }
    c.cellTitle = QPTitleColumns((NSInteger)sp.value);
}

- (void)maxHeightChanged:(UIStepper *)sp {
    [QPStore shared].doc[@"maxHeightPercent"] = @(round(sp.value) / 100.0);
    [[QPStore shared] commit];
    QPSettingCell *c = [self visibleSettingCellAtRow:1 inSection:QPSectionLook];
    if (!c) { [self reloadSection:QPSectionLook]; return; }
    // doc 里存的是小数，显示用整数百分比；`round(sp.value)` 就是屏上要显示的那个数。
    c.cellTitle = QPTitleMaxHeight(round(sp.value));
}

- (void)sideColumnsChanged:(UIStepper *)sp {
    [QPStore shared].doc[@"sideColumns"] = @((NSInteger)sp.value);
    [[QPStore shared] commit];
    QPSettingCell *c = [self visibleSettingCellAtRow:4 inSection:QPSectionLook];
    if (!c) { [self reloadSection:QPSectionLook]; return; }
    c.cellTitle = QPTitleSideColumns((NSInteger)sp.value);
}

- (void)popDurationChanged:(UISlider *)sl {
    double v = round(sl.value * 100.0) / 100.0;
    [QPStore shared].doc[@"popDuration"] = @(v);
    // 🔴 这里**不能** reloadData / reloadSection：那会重建正在被拖的 UISlider，
    //    手指还按着，控件已经被销毁 —— 表现是「拖到一半弹回去」。
    // 🔴 也不能写 `c.textLabel.text`：v0.0.30 起那一行是 QPSettingCell，自带的 textLabel
    //    是隐藏的，写进去等于改一个没人看得见的 label —— 滑块拖着数字不动。
    QPSettingCell *c = [self visibleSettingCellAtRow:QPPopStyleCount() inSection:QPSectionPop];
    if (c) c.cellTitle = QPTitlePopDuration(v);   // 拿不到就不改：滑出屏本来也看不见
    [[QPStore shared] commit];
}

- (void)homeBarChanged:(UISwitch *)sw {
    [QPStore shared].doc[@"triggerHomeBar"] = @(sw.on);
    [[QPStore shared] commit];
}

- (void)statusBarChanged:(UISwitch *)sw {
    [QPStore shared].doc[@"triggerStatusBar"] = @(sw.on);
    [[QPStore shared] commit];
}

- (void)inPlaceChanged:(UISwitch *)sw {
    [QPStore shared].doc[@"runShortcutInPlace"] = @(sw.on);
    [[QPStore shared] commit];
    // 副标题有三种形态（没入口 / 开 / 关），关掉那句必须换 —— 以前这里重算的是无参版本，
    // 算出来跟写着的一样，所以「注释说要变」和「实际不变」差了一个版本。
    QPSettingCell *c = [self visibleSettingCellAtRow:2 inSection:QPSectionTrigger];
    if (!c) { [self reloadSection:QPSectionTrigger]; return; }
    c.cellDetail = QPInPlaceDetail(sw.on);
}

- (void)volumeKeysChanged:(UISwitch *)sw {
    [QPStore shared].doc[@"triggerVolumeKeys"] = @(sw.on);
    [[QPStore shared] commit];
    // 下面那行「音量键同时调音量」的**两样东西**都跟着变：副标题 + 开关可用性。
    // 整节 reload 能一次刷完，但那会重建正在被拨的这个开关并让卡片闪实底 ⇒ 就地改这两处。
    QPSettingCell *c = [self visibleSettingCellAtRow:4 inSection:QPSectionTrigger];
    if (!c) { [self reloadSection:QPSectionTrigger]; return; }
    c.cellDetail = QPKeepsVolumeDetail(sw.on);
    if ([c.accessoryView isKindOfClass:[UISwitch class]]) {
        ((UISwitch *)c.accessoryView).enabled = sw.on;   // 与 cellForRow 里 `sw.enabled = keysOn` 同义
    }
}

- (void)volumeKeepsVolumeChanged:(UISwitch *)sw {
    [QPStore shared].doc[@"volumeKeyKeepsVolume"] = @(sw.on);
    [[QPStore shared] commit];
}

- (void)dismissOutsideChanged:(UISwitch *)sw {
    [QPStore shared].doc[@"dismissOnOutsideTap"] = @(sw.on);
    [[QPStore shared] commit];   // commit 连带 QPConfig 重载，下次开面板即按新值
    QPSettingCell *c = [self visibleSettingCellAtRow:1 inSection:QPSectionVolume];
    if (!c) { [self reloadSection:QPSectionVolume]; return; }
    c.cellDetail = QPDismissOutsideDetail(sw.on);
}

- (void)showVolumePercentChanged:(UISwitch *)sw {
    [QPStore shared].doc[@"showVolumePercent"] = @(sw.on);
    [[QPStore shared] commit];      // commit 会顺带让 QPConfig 重载，面板下次打开即新值
    // 副标题两态，就地改。不 reloadSections：那会重建正在被拨的这个开关（也会闪实底）。
    QPSettingCell *c = [self visibleSettingCellAtRow:0 inSection:QPSectionVolume];
    if (!c) { [self reloadSection:QPSectionVolume]; return; }
    c.cellDetail = QPVolPercentDetail(sw.on);
}

- (void)pageBackChanged:(UISwitch *)sw {
    [QPStore shared].doc[@"restorePageOnMenuBack"] = @(sw.on);
    [[QPStore shared] commit];      // commit 顺带让 QPConfig 重载，下次翻页即按新值
    // 副标题两态，就地改；不 reloadSections（会重建正在被拨的开关、闪实底）。
    QPSettingCell *c = [self visibleSettingCellAtRow:0 inSection:QPSectionPaging];
    if (!c) { [self reloadSection:QPSectionPaging]; return; }
    c.cellDetail = QPPageBackDetail(sw.on);
}

#pragma mark 选择

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];

    if (ip.section == QPSectionLook) {
        if (ip.row == 2) {
            QPTriggerZoneViewController *vc = [[QPTriggerZoneViewController alloc] init];
            [self.navigationController pushViewController:vc animated:YES];
            return;
        }
        if (ip.row == 5) {
            [self.tableView scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:QPSectionLandscape]
                                  atScrollPosition:UITableViewScrollPositionTop animated:YES];
            return;
        }
        if (ip.row != 3) return;
        NSMutableArray<NSString *> *titles = [NSMutableArray array];
        for (NSString *aid in QPAnchorIDs()) [titles addObject:QPAnchorTitle(aid)];
        NSString *cur = QPStr([QPStore shared].doc, @"anchorMode", @"auto");
        NSInteger idx = (NSInteger)[QPAnchorIDs() indexOfObject:cur];
        if (idx == NSNotFound) idx = 0;
        QPChoiceViewController *vc = [[QPChoiceViewController alloc] initWithTitle:@"面板位置"
                                                                            items:titles
                                                                         selected:idx];
        vc.symbols = QPAnchorSymbols();     // 与 QPAnchorIDs() 同序
        vc.details = QPAnchorIDs();         // 副标题给 plist 原值
        vc.tint = QPTintLook();
        __weak typeof(self) ws = self;
        vc.onPick = ^(NSInteger pick) {
            QPSettingsViewController *st = ws;
            if (!st) return;
            [QPStore shared].doc[@"anchorMode"] = QPAnchorIDs()[(NSUInteger)pick];
            [[QPStore shared] commit];
            // 这时主页被选择页盖着（还淡成 alpha 0），cell 通常拿不到 ⇒ 退回 reload 兜底。
            // 真拿到（将来改成原地选）就地改副标题，别闪。
            QPSettingCell *c = [st visibleSettingCellAtRow:3 inSection:QPSectionLook];
            if (c) c.cellDetail = QPAnchorTitle(QPAnchorIDs()[(NSUInteger)pick]);
            else    [st reloadSection:QPSectionLook];
        };
        [self.navigationController pushViewController:vc animated:YES];
        return;
    }

    if (ip.section == QPSectionLandscape) {
        if (ip.row != 1) return;   // 只有「横屏面板位置」可点
        NSMutableArray<NSString *> *titles = [NSMutableArray array];
        for (NSString *aid in QPAnchorIDs()) [titles addObject:QPAnchorTitle(aid)];
        NSDictionary *raw = [QPStore shared].doc[@"landscape"];
        NSString *cur = QPStr(raw, @"anchorMode", QPStr([QPStore shared].doc, @"anchorMode", @"auto"));
        NSInteger idx = (NSInteger)[QPAnchorIDs() indexOfObject:cur];
        if (idx == NSNotFound) idx = 0;
        QPChoiceViewController *vc = [[QPChoiceViewController alloc] initWithTitle:@"横屏面板位置"
                                                                            items:titles
                                                                         selected:idx];
        vc.symbols = QPAnchorSymbols();
        vc.details = QPAnchorIDs();
        vc.tint = QPTintLandscape();
        __weak typeof(self) ws = self;
        vc.onPick = ^(NSInteger pick) {
            QPSettingsViewController *st = ws;
            if (!st) return;
            QPLandscapeDoc()[@"anchorMode"] = QPAnchorIDs()[(NSUInteger)pick];
            [[QPStore shared] commit];
            QPSettingCell *c = [st visibleSettingCellAtRow:1 inSection:QPSectionLandscape];
            if (c) c.cellDetail = QPAnchorTitle(QPAnchorIDs()[(NSUInteger)pick]);
            else    [st reloadSection:QPSectionLandscape];
        };
        [self.navigationController pushViewController:vc animated:YES];
        return;
    }

    if (ip.section == QPSectionPop) {
        // 最后一行是时长滑块，不是档位 —— 用真源判，别写死下标（加档位时必须跟着走）。
        if (ip.row >= QPPopStyleCount()) return;
        [QPStore shared].doc[@"popStyle"] = QPPopStyleIDs()[(NSUInteger)ip.row];
        [[QPStore shared] commit];
        // 🔴 v0.0.75：**不能** reloadSection。
        //    真机症状（用户原话）：「选择弹出动画的时候，动画的这组卡片会回到实一下，
        //    然后再回到透」—— 整组卡片闪一下不透明底再恢复半透。
        //    两个源，都在这一下点选里：
        //    ① 整节 reload 会让 UITableView 把这一节的 cell 重新走「移除旧行 / 插入新行」，
        //       重建期间 cell 先拿到**系统默认不透明背景**、磨砂 backgroundView 也要重绘一帧
        //       ⇒ 62% 半透明的视觉暂时被压成实底，渲染稳定后才回到半透。
        //    ② 点中的那行 `selectionStyle = Default`，选中高亮是系统灰**实底**，
        //       原本靠 reload 重建 cell 才被清掉 —— 所以才会「实一下、再回到透」。
        //    这一节各行只靠右边的勾表达状态，标题不随选中变（`QPPopStyleTitle` 只看 id）
        //    ⇒ 就地挪勾即可，零重建、零快照，也顺手避开「重建正在被拖的时长滑块」那个老坑。
        for (NSInteger r = 0; r < QPPopStyleCount(); r++) {
            UITableViewCell *c = [self.tableView cellForRowAtIndexPath:
                                  [NSIndexPath indexPathForRow:r inSection:QPSectionPop]];
            if (!c) continue;   // 不在屏上就跳过：它下次重建会直接读新的 popStyle，不会显示旧勾
            c.accessoryType = (r == ip.row) ? UITableViewCellAccessoryCheckmark
                                            : UITableViewCellAccessoryNone;
        }
        // 立刻清选中态：晚一帧都还会看到那块灰实底。
        [self.tableView deselectRowAtIndexPath:ip animated:NO];
        return;
    }

    if (ip.section != QPSectionButtons) return;
    // 0.1.33：排序态点按钮行不进编辑页 —— 拖三横时手指落在行上是常事，别误跳。
    if (self.sortingButtons) return;

    NSMutableArray<NSMutableDictionary *> *btns = [QPStore shared].buttons;
    if (ip.row < (NSInteger)btns.count) {
        QPButtonEditorViewController *vc = [[QPButtonEditorViewController alloc] initWithIndex:(NSUInteger)ip.row];
        [self.navigationController pushViewController:vc animated:YES];
        return;
    }

    // 「添加」：给一组模板，避免让用户从空白字典开始填
    // 模板行 = 图标 + 名字 + 「动作 · 值」：挑的时候就看得见它带着什么参数。
    // 🔴 图标走 `QPResolvedButtonIcon`：相机/计算器这两行会直接显示那两个 App 的真实图标，
    //    用户在挑模板这一步就能确认「点的是哪个 App」。
    NSArray<NSDictionary *> *tpls = QPButtonTemplates();
    NSMutableArray<NSString *> *titles = [NSMutableArray array];
    NSMutableArray<NSString *> *details = [NSMutableArray array];
    NSMutableArray<NSString *> *syms = [NSMutableArray array];
    NSMutableArray *imgs = [NSMutableArray array];
    for (NSDictionary *t in tpls) {
        [titles addObject:t[@"title"] ?: @"(无标题)"];
        NSString *v = t[@"value"];
        NSString *d = v.length ? [NSString stringWithFormat:@"%@ · %@", t[@"action"], v]
                               : (t[@"action"] ?: @"");
        [details addObject:d];
        [syms addObject:t[@"symbol"] ?: @""];
        // 🔴 这一列只放**真图**：符号是模板渲染（单色 + 淡底徽章），App 图标是彩色原图（铺满），
        //    两者不能混进同一个字段 —— 把符号图当原图铺上徽章，会变成一个没有底的黑色剪影。
        BOOL wantsAppIcon = ([t[@"symbol"] length] == 0 &&
                             [t[@"action"] isEqualToString:@"app"] &&
                             [t[@"value"] length] > 0);
        UIImage *appIcon = wantsAppIcon ? [QPAppIcon iconForBundleIdentifier:t[@"value"]] : nil;
        [imgs addObject:(appIcon ?: (id)[NSNull null])];
    }
    QPChoiceViewController *vc = [[QPChoiceViewController alloc] initWithTitle:@"添加按钮"
                                                                        items:titles
                                                                     selected:-1];
    vc.details = details;
    vc.symbols = syms;
    vc.images = imgs;
    vc.tint = QPTintAdd();
    __weak typeof(self) ws = self;
    vc.onPick = ^(NSInteger idx) {
        QPSettingsViewController *s = ws;
        if (!s) return;
        NSArray<NSDictionary *> *tpl = QPButtonTemplates();
        if (idx < 0 || idx >= (NSInteger)tpl.count) return;
        [[QPStore shared].buttons addObject:[NSMutableDictionary dictionaryWithDictionary:tpl[(NSUInteger)idx]]];
        [[QPStore shared] commit];
        // 🔴 不在这里 reloadData：主页这时还被选择页盖着，刷了也看不见；
        //    返回时 `viewWillAppear` 会按按钮表指纹刷那一节（v0.0.77）。
    };
    [self.navigationController pushViewController:vc animated:YES];
}

@end
