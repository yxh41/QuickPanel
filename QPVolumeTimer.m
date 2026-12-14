#import "QPVolumeTimer.h"
#import "QPVolumeControl.h"
#import "QPConfig.h"
#import "QPAction.h"

#import <math.h>
#import <sys/stat.h>

/// 最长 1 小时。条上 1 分钟一档，60 分钟铺在 ~150pt 上 ≈2.5pt/分钟，还拖得准。
/// 🔴 盘上可能存着旧版（上限 120）设下的更长时间 —— 读回来**不夹**：
///    提前恢复铃声/锁屏是用户没要求的行为，比"条显示满格"更糟。夹只在设定那一刻做。
const double QPVolumeTimerMaxMinutes = 60.0;

/// 定时器状态盘。**不放 config.plist**：那份是用户的设置文档（由 QPStore 整份重写），
/// 而定时器是运行期状态 —— 两拨人各自写同一个文件，谁最后写谁赢，用户的设置会莫名回滚。
#define QP_TIMERS_F QP_DIR "/timers.plist"

typedef struct {
    BOOL active;
    double deadline;      // CFAbsoluteTime（UTC 秒）。存绝对时间才能跨进程/跨 respring 用。
    double setMinutes;    // 设定的总时长（UI 摆滑块用）
    float savedRingtone;  // 静音前的铃声值（-1 = 没记过）
} QPTimerSlot;

static QPTimerSlot gSlots[QPVolumeTimerKindCount];
static NSTimer *gTick;
static BOOL gRestored;

/// 铃声"算静音"的容差。轮询与恢复都读它，别在两处各写一个 0.02。
static const float QPMuteEpsilon = 0.02f;

/// 铃声"算我们已经压到静音"的上限。
///
/// 🔴 这里必须问 `QPVolumeFloor`，**不能**写一个 0.02 之类的"接近 0"：
///    iOS 的铃声音量按 16 档量化，最低一档是 1/16 = 0.0625，我们写 0 系统会夹到这一档。
///    v0.0.85 就是拿 0.02 去判 ⇒ 真机上永远判 false ⇒
///    「到点该恢复铃声」这一步被挡在门外，**铃声永久停在 6%**，而界面上什么都不显示。
///    这就是"阈值必须和写入目标同源"的那条铁律：写下去的值和判定用的值各写一遍，必然对不上。
static float QPMuteCeiling(void) {
    return QPVolumeFloor(QPVolumeChannelRingtone) + QPMuteEpsilon;
}

#pragma mark - 小工具

NSString *QPVolumeTimerTitle(QPVolumeTimerKind k) {
    return (k == QPVolumeTimerKindMuteRingtone) ? @"静音铃声" : @"定时锁屏";
}

NSString *QPVolumeTimerSymbol(QPVolumeTimerKind k) {
    return (k == QPVolumeTimerKindMuteRingtone) ? @"bell.slash.fill" : @"moon.fill";
}

static NSString *QPTimerKey(QPVolumeTimerKind k) {
    // 🔴 盘上的键名是**契约**：改名字等于所有老用户的定时器静默失效（读不到 ⇒ 当作没设过）。
    return (k == QPVolumeTimerKindMuteRingtone) ? @"muteRingtone" : @"lockScreen";
}

static double QPTimerNow(void) {
    return CFAbsoluteTimeGetCurrent();
}

#pragma mark - 写盘 / 读盘

static void QPTimerSave(void) {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    for (NSInteger i = 0; i < QPVolumeTimerKindCount; i++) {
        if (!gSlots[i].active) continue;          // 只存**还在跑**的：过期的写回去等于把垃圾留在盘上
        NSMutableDictionary *m = [NSMutableDictionary dictionary];
        m[@"deadline"] = @(gSlots[i].deadline);
        m[@"minutes"] = @(gSlots[i].setMinutes);
        if (i == QPVolumeTimerKindMuteRingtone) m[@"saved"] = @(gSlots[i].savedRingtone);
        d[QPTimerKey((QPVolumeTimerKind)i)] = m;
    }
    mkdir(QP_DIR, 0755);
    BOOL ok = [d writeToFile:@(QP_TIMERS_F) atomically:YES];
    if (!ok) {
        QPLog(@"[timer] 写盘失败 path=%s ⇒ respring 后定时器会丢", QP_TIMERS_F);
        return;
    }
    // 原子写 = 临时文件 + rename，mode 由 umask 决定 ⇒ 写完必须显式设一次。
    chmod(QP_TIMERS_F, 0644);
}

/// 从盘里读一项。返回 NO 表示盘上没有这一项。
static BOOL QPTimerLoadSlot(QPVolumeTimerKind k, QPTimerSlot *out) {
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:@(QP_TIMERS_F)];
    if (![d isKindOfClass:[NSDictionary class]]) return NO;
    NSDictionary *m = d[QPTimerKey(k)];
    if (![m isKindOfClass:[NSDictionary class]]) return NO;
    out->deadline = [m[@"deadline"] doubleValue];
    out->setMinutes = [m[@"minutes"] doubleValue];
    out->savedRingtone = (k == QPVolumeTimerKindMuteRingtone) ? [m[@"saved"] floatValue] : -1.0f;
    out->active = NO;
    return (out->deadline > 0 && out->setMinutes > 0);
}

#pragma mark - 到点

/// 铃声现在是不是"还是我们压下去的那个静音"。
/// 🔴 用户中途自己把铃声调回来了，就不许再"恢复" —— 那不叫恢复，叫覆盖用户的调整。
static BOOL QPRingtoneStillMuted(void) {
    float cur = QPVolumeGet(QPVolumeChannelRingtone);
    if (cur < 0.0f) return NO;                 // 读不到就不动，宁可什么都不做
    return (cur <= QPMuteCeiling());
}

static void QPTimerRestoreRingtone(QPVolumeTimerKind k, const char *why) {
    float saved = gSlots[k].savedRingtone;
    if (saved < 0.0f) return;
    if (!QPRingtoneStillMuted()) {
        QPLog(@"[timer] %s：铃声已经不是静音了 ⇒ 不动（用户中途调过）", why);
        return;
    }
    if (saved <= QPMuteCeiling()) return;      // 设定前本来就是最低档，没什么可恢复
    QPVolumeSet(QPVolumeChannelRingtone, saved);
    QPLog(@"[timer] %s ⇒ 铃声恢复 %.2f", why, saved);
}

static void QPTimerFire(QPVolumeTimerKind k) {
    gSlots[k].active = NO;
    gSlots[k].setMinutes = 0;
    if (k == QPVolumeTimerKindMuteRingtone) {
        QPTimerRestoreRingtone(k, "静音到期");
        gSlots[k].savedRingtone = -1.0f;
    } else {
        QPLog(@"[timer] 定时锁屏到点 ⇒ 锁屏");
        if (!QPLockScreen()) QPLog(@"[timer] 锁屏没发出去（上面 [action] 那行说明了原因）");
    }
    QPTimerSave();          // 立刻落盘：崩在这之后也不会让已完成的定时器复活
}

#pragma mark - 心跳

static void QPTimerStopTickIfIdle(void) {
    for (NSInteger i = 0; i < QPVolumeTimerKindCount; i++) {
        if (gSlots[i].active) return;
    }
    if (!gTick) return;
    [gTick invalidate];
    gTick = nil;
}

static void QPTimerTick(void) {
    double now = QPTimerNow();
    for (NSInteger i = 0; i < QPVolumeTimerKindCount; i++) {
        if (!gSlots[i].active) continue;
        if (now < gSlots[i].deadline) continue;
        QPTimerFire((QPVolumeTimerKind)i);
    }
    QPTimerStopTickIfIdle();
}

static void QPTimerEnsureTick(void) {
    if (gTick) return;
    // 1 秒一跳：定时精度按秒就够（滑块步进是 5 分钟），而且这一跳也顺带驱动面板上的倒计时。
    // 🔴 加进 common modes：否则用户一滚动列表，default mode 被顶掉，定时器就停摆。
    gTick = [NSTimer timerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) { QPTimerTick(); }];
    [[NSRunLoop mainRunLoop] addTimer:gTick forMode:NSRunLoopCommonModes];
}

#pragma mark - 对外

double QPVolumeTimerRemainingMinutes(QPVolumeTimerKind k) {
    if (k < 0 || k >= QPVolumeTimerKindCount) return 0.0;
    if (!gSlots[k].active) return 0.0;
    double left = gSlots[k].deadline - QPTimerNow();
    if (left <= 0) return 0.0;
    return left / 60.0;
}

double QPVolumeTimerSetMinutes(QPVolumeTimerKind k) {
    if (k < 0 || k >= QPVolumeTimerKindCount) return 0.0;
    return gSlots[k].active ? gSlots[k].setMinutes : 0.0;
}

BOOL QPVolumeTimerSet(QPVolumeTimerKind k, double minutes) {
    if (k < 0 || k >= QPVolumeTimerKindCount) return NO;
    if (minutes <= 0) { QPVolumeTimerCancel(k); return YES; }
    minutes = MIN(minutes, QPVolumeTimerMaxMinutes);

    if (k == QPVolumeTimerKindMuteRingtone) {
        if (!QPVolumeAvailable()) {
            QPLog(@"[timer] 静音铃声：本进程没有音量层 ⇒ 拒绝设定");
            return NO;
        }
        float cur = QPVolumeGet(QPVolumeChannelRingtone);
        if (cur < 0.0f) {
            // 🔴 没有原值就不许设：到点无法恢复 ⇒ 用户的铃声会永久静音，
            //    而界面上只会看到"定时结束"，没有任何东西提示"你的铃声回不来了"。
            QPLog(@"[timer] 静音铃声：读不到当前铃声 ⇒ 拒绝设定（没有原值就没法恢复）");
            return NO;
        }
        gSlots[k].savedRingtone = cur;
        if (cur > QPMuteCeiling()) QPVolumeSet(QPVolumeChannelRingtone, 0.0f);
    }

    gSlots[k].active = YES;
    gSlots[k].deadline = QPTimerNow() + minutes * 60.0;
    gSlots[k].setMinutes = minutes;
    if (k == QPVolumeTimerKindMuteRingtone) {
        // 只有静音这条有"原值"可言；锁屏那条打「铃声原值」会把人带偏。
        QPLog(@"[timer] %@ 设定 %.0f 分钟（铃声原值 %.2f）",
              QPVolumeTimerTitle(k), minutes, gSlots[k].savedRingtone);
    } else {
        QPLog(@"[timer] %@ 设定 %.0f 分钟", QPVolumeTimerTitle(k), minutes);
    }
    QPTimerSave();
    QPTimerEnsureTick();
    return YES;
}

void QPVolumeTimerCancel(QPVolumeTimerKind k) {
    if (k < 0 || k >= QPVolumeTimerKindCount) return;
    if (!gSlots[k].active && gSlots[k].setMinutes <= 0) return;

    if (k == QPVolumeTimerKindMuteRingtone) {
        // 取消**不等于**放弃恢复：铃声是被我们压到 0 的，用户按取消是想"不要这个定时"，
        // 不是想"让铃声永远静音" ⇒ 该恢复的还是要恢复（但只在它确实还是静音时才动）。
        QPTimerRestoreRingtone(k, "取消静音定时");
        gSlots[k].savedRingtone = -1.0f;
    }
    gSlots[k].active = NO;
    gSlots[k].setMinutes = 0;
    QPTimerSave();
    QPLog(@"[timer] %@ 取消", QPVolumeTimerTitle(k));
    QPTimerStopTickIfIdle();
}

#pragma mark - 恢复（跨 respring）

static NSInteger gRestoreTries;

void QPVolumeTimerRestoreAll(void) {
    // 音量层可能比我们晚就绪（MediaExperience 要 dlopen）⇒ 有限次重试，别无限循环。
    if (!QPVolumeAvailable()) {
        if (gRestoreTries < 3) {
            gRestoreTries++;
            QPLog(@"[timer] 音量层还没就绪，第 %ld 次重试恢复", (long)gRestoreTries);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ QPVolumeTimerRestoreAll(); });
            return;
        }
        // 🔴 三次都没就绪：**不动盘上的任何东西**。
        //    清掉「未恢复的静音」记录 = 把用户铃声永久压死，而且下次启动再也没机会补救。
        //    宁可让这条记录一直挂着，等下一次启动或用户打开面板时再试。
        QPLog(@"[timer] 音量层始终不可用 ⇒ 本次不恢复，盘上记录原样保留");
        return;
    }
    gRestored = YES;

    double now = QPTimerNow();
    NSInteger resumed = 0;

    QPTimerSlot slot = {0};
    slot.savedRingtone = -1.0f;
    if (QPTimerLoadSlot(QPVolumeTimerKindMuteRingtone, &slot)) {
        if (slot.deadline > now) {
            // 还没到点 ⇒ 接回来。respring 不影响 mediaserverd 里的音量，
            // 但保险起见再压一次（写一个已经是 0 的值是无害的，写一个不是 0 的才是真需要）。
            gSlots[QPVolumeTimerKindMuteRingtone] = slot;
            gSlots[QPVolumeTimerKindMuteRingtone].active = YES;
            if (QPVolumeGet(QPVolumeChannelRingtone) > QPMuteCeiling()) {
                QPVolumeSet(QPVolumeChannelRingtone, 0.0f);
            }
            resumed++;
            QPLog(@"[timer] 接回「静音铃声」：还剩 %.0f 分钟", (slot.deadline - now) / 60.0);
        } else {
            // 🔴 已经过期：**迟到也要恢复**。静音是"少了功能"，不恢复就是永久静音；
            //    这跟锁屏相反（下面说明），所以两条路的过期处理必须分开写。
            gSlots[QPVolumeTimerKindMuteRingtone] = slot;
            QPTimerRestoreRingtone(QPVolumeTimerKindMuteRingtone, "重启前就到期的静音");
            gSlots[QPVolumeTimerKindMuteRingtone].savedRingtone = -1.0f;
        }
    }

    QPTimerSlot lock = {0};
    lock.savedRingtone = -1.0f;
    if (QPTimerLoadSlot(QPVolumeTimerKindLockScreen, &lock)) {
        if (lock.deadline > now) {
            gSlots[QPVolumeTimerKindLockScreen] = lock;
            gSlots[QPVolumeTimerKindLockScreen].active = YES;
            resumed++;
            QPLog(@"[timer] 接回「定时锁屏」：还剩 %.0f 分钟", (lock.deadline - now) / 60.0);
        } else {
            // 🔴 锁屏过期**绝不补**：用户可能正拿着手机，莫名其妙锁屏比"没锁"更糟。
            QPLog(@"[timer] 「定时锁屏」在重启前就到期了 ⇒ 不补锁屏");
        }
    }

    QPTimerSave();          // 顺手清掉盘上已过期的项
    if (resumed > 0) QPTimerEnsureTick();
    QPLog(@"[timer] 恢复完毕：接回 %ld 个", (long)resumed);
}

/// 仅供面板刷新判断用：恢复有没有跑过（没跑过时盘上的值还没接回来，UI 不该显示 0）。
BOOL QPVolumeTimerDidRestore(void) {
    return gRestored;
}
