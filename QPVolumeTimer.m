#import "QPVolumeTimer.h"
#import "QPVolumeControl.h"
#import "QPConfig.h"
#import "QPAction.h"
#import "QPIdleGuard.h"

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
    /// 这一轮静音是**怎么做的**：0 没做 / 1 静音模式 / 2 把铃声音量压到最低。
    /// 🔴 恢复必须知道当初用的哪条路：静音模式要去关开关，压音量要去抬音量，
    ///    搞错了就是「到点没恢复」，而盘上记录看着完全正常。
    int muteEngine;
    /// 静音模式原状态（-1 = 没记过 / 0 关 / 1 开）。
    int savedSilent;
} QPTimerSlot;

/// 静音引擎。盘上要按数字存，所以写成枚举而不是 BOOL。
typedef NS_ENUM(NSInteger, QPMuteEngine) {
    QPMuteEngineNone = 0,
    QPMuteEngineSilentMode,   // 真静音（侧边拨片那个状态）
    QPMuteEngineVolumeFloor,  // 兜底：把铃声音量压到 1/16（不是静音，只是很轻）
};

static QPTimerSlot gSlots[QPVolumeTimerKindCount];
static NSTimer *gTick;
static BOOL gRestored;
/// 静音恢复失败的重试次数。**上限存在**：无限重试会把"写不进去"变成永不停的心跳。
static int gMuteRestoreTries;
/// 恢复失败后多久再试（秒）。
static const double QPRetryDelay = 10.0;
static const int    QPRetryMax = 6;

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
        if (i == QPVolumeTimerKindMuteRingtone) {
            m[@"saved"] = @(gSlots[i].savedRingtone);
            m[@"engine"] = @(gSlots[i].muteEngine);
            m[@"silent"] = @(gSlots[i].savedSilent);
        }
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
    out->savedSilent = (k == QPVolumeTimerKindMuteRingtone) ? [m[@"silent"] intValue] : -1;
    // 🔴 老版本（0.0.92 及以前）只压铃声音量，盘上没有 engine 这个键 ⇒ 缺键一律按
    //    「压音量」接回，而不是 None。当成 None 会让那次静音**永远不会被恢复** ——
    //    用户升级后铃声就永久停在 6%，而且盘上记录看起来是好的。
    out->muteEngine = (k == QPVolumeTimerKindMuteRingtone) ? [m[@"engine"] intValue] : 0;
    if (k == QPVolumeTimerKindMuteRingtone && out->muteEngine == QPMuteEngineNone && out->savedRingtone >= 0.0f) {
        out->muteEngine = QPMuteEngineVolumeFloor;
    }
    out->active = NO;
    return (out->deadline > 0 && out->setMinutes > 0);
}

#pragma mark - 到点

/// 铃声现在是不是"还是我们压下去的那个静音"。
/// 🔴 用户中途自己把铃声调回来了，就不许再"恢复" —— 那不叫恢复，叫覆盖用户的调整。
static BOOL QPRingtoneStillMuted(void) {
    float cur = QPVolumeGet(QPVolumeChannelRingtone);
    if (cur < 0.0f) {
        // 🔴 这一句以前是静默 return NO：读不到就等于"用户调回来了"，于是永远不恢复。
        //    「读不到」和「读到了但不是静音」是两件事，必须分开说。
        QPLog(@"[timer] 铃声读不到（音量层这会儿问不出数）⇒ 这次先不恢复，等重试");
        return NO;
    }
    if (cur > QPMuteCeiling()) {
        QPLog(@"[timer] 铃声现在是 %.3f（> 我们压的下限 %.3f）⇒ 判为用户中途调过，不覆盖", cur, QPMuteCeiling());
        return NO;
    }
    return YES;
}

/// 把铃声压到我们认的最低档，并**回读确认**。
///
/// 两处共用：①设定定时的那一刻 ②respring 接回「还没到点」的静音。
/// 🔴 不验就等于「界面说已设定、铃声其实没降」；而且到点那一刻
///    `QPRingtoneStillMuted()` 会看到 cur > 下限，于是打一句
///    「判为用户中途调过」—— **把我们自己的失败归因给用户**。
/// 返回 YES = 现在确实处于「我们压下去的静音」（本来就在最低档也算）。
static BOOL QPTimerForceMute(NSString *why) {
    float before = QPVolumeGet(QPVolumeChannelRingtone);
    if (before >= 0.0f && before <= QPMuteCeiling()) {
        // 留痕：不然"设定成功但没看到压静音那行"又会被当成「这刀没走到」。
        QPLog(@"[timer] %@：铃声已在最低档（%.3f ≤ %.3f）⇒ 不用压", why, before, QPMuteCeiling());
        return YES;
    }
    BOOL sent = QPVolumeSet(QPVolumeChannelRingtone, 0.0f);
    float after = QPVolumeGet(QPVolumeChannelRingtone);
    BOOL ok = sent && after >= 0.0f && after <= QPMuteCeiling();
    QPLog(@"[timer] %@：压到最低 请求 0.000 | 发出%@ | 回读 %.3f ⇒ %@",
          why, sent ? @"了" : @"失败", after, ok ? @"已静音" : @"**没静音**");
    return ok;
}

/// 恢复的结果。**三态**：不能只用 BOOL —— 「本来就没事」和「写不进去」的后续动作完全不同。
typedef NS_ENUM(NSInteger, QPRestoreResult) {
    /// 恢复了 / 本来就没什么可恢复 / 被判为用户中途调过 ⇒ 记录可以清掉。
    QPRestoreSettled = 0,
    /// 写不进系统、或写完回读不符 ⇒ **记录必须留着**，过一会儿再试。
    QPRestoreRetry,
};

/// 把铃声恢复到 `savedRingtone`。
///
/// 🔴 上一版这里全是静默早退 + 不看 `QPVolumeSet` 的返回值，还有一句
///    「`QPVolumeSet(...)` 之后直接打『铃声恢复 %.2f』」—— 那是**日志在替系统许诺**：
///    写没写进去根本没验过，用户看到"没恢复"时日志却写着"已恢复"。
/// 🔴 `why` 必须是 `NSString *` 而不是 `const char *`：`%@` 走对象，编码不会错；
///    用 `%s` 时 `stringWithFormat:` 按**默认 C 字符串编码**（iOS 实际落到 MacRoman）
///    解释那段 UTF-8 字节，真机日志里就是 `铃音到期` 打成 `ÈùôÈü≥Âà∞Êúü`
///    （0.0.90 真机日志实证）—— 证据当场变成乱码，等于没留。
static QPRestoreResult QPTimerRestoreRingtone(QPVolumeTimerKind k, NSString *why) {
    // ① 这一轮是「静音模式」做的 ⇒ 去关那个开关。
    //    ⛔ 绝不能顺手去抬铃声音量：音量压根没被我们改过，抬它等于**覆盖用户原来的设置**。
    if (gSlots[k].muteEngine == QPMuteEngineSilentMode) {
        int savedSilent = gSlots[k].savedSilent;
        if (savedSilent < 0) {
            QPLog(@"[timer] %@：没记下静音模式原来的状态 ⇒ 不动它（你现在可能仍是静音）", why);
            return QPRestoreSettled;
        }
        if (savedSilent == 1) {
            // 🔴 0.1.00：旧记录（0.0.99 及以前设的，"设定前静音就不解除"）也按新语义处理 ——
            //    那些定时本来就是用户要"到点响回来"的，不能因为记了旧状态就永远静音。
            QPLog(@"[timer] %@：旧记录（设定前静音）⇒ 本版起也照常恢复响铃", why);
        }
        int now = QPSilentModeGet();
        if (now == 0) {
            QPLog(@"[timer] %@：静音模式现在是关的（中途自己关过）⇒ 不用动", why);
            return QPRestoreSettled;
        }
        if (now < 0) {
            QPLog(@"[timer] %@：静音模式读不回来 ⇒ 这次先不关，等重试", why);
            return QPRestoreRetry;
        }
        int r = QPSilentModeApply(NO);
        if (r == 1) return QPRestoreSettled;
        // 🔴 r == 0（发出去了但读不回来）也**不能**当成功：卡在静音模式里 =
        //    通知永远不响，比"多试几次"糟得多。留记录重试（写的是同一个值，幂等）。
        return QPRestoreRetry;
    }

    float saved = gSlots[k].savedRingtone;
    if (saved < 0.0f) {
        QPLog(@"[timer] %@：没有铃声原值 ⇒ 无从恢复（记录清掉）", why);
        return QPRestoreSettled;
    }
    if (!QPRingtoneStillMuted()) return QPRestoreSettled;
    if (saved <= QPMuteCeiling()) {
        QPLog(@"[timer] %@：原值 %.3f 本来就在最低档 ⇒ 不用动", why, saved);
        return QPRestoreSettled;
    }

    // 🔴 返回值必须看：没挑到刀 / 取不到 AVSystemController 时它是 NO，
    //    这时候"恢复"这件事**压根没发生**，不能让上层把原值丢掉。
    BOOL sent = QPVolumeSet(QPVolumeChannelRingtone, saved);
    // 写出去 ≠ 系统照做：立刻回读。回读不符就是真没恢复，跟上面那个静默 return 一样要重试。
    float after = QPVolumeGet(QPVolumeChannelRingtone);
    BOOL ok = sent && after >= 0.0f && fabsf(after - saved) <= 0.02f;
    QPLog(@"[timer] %@ ⇒ 请求 %.3f | 发出%@ | 回读 %.3f ⇒ %@",
          why, saved, sent ? @"了" : @"失败", after, ok ? @"已恢复" : @"**没恢复**");
    if (ok) { gMuteRestoreTries = 0; return QPRestoreSettled; }
    return QPRestoreRetry;
}

/// 恢复没成功：把 deadline 推到 10 秒后、保持 active，让心跳再来一次。
/// 🔴 **不动 `setMinutes` / `savedRingtone`**，而且盘上记录照旧保留 ——
///    丢原值等于把用户铃声永久压在最低档，那是最不能接受的结果。
static void QPTimerScheduleRetry(NSString *why) {
    QPVolumeTimerKind k = QPVolumeTimerKindMuteRingtone;
    if (gMuteRestoreTries >= QPRetryMax) {
        // 放弃重试，但**不写盘**：盘上那条记录留着，下次启动 `QPVolumeTimerRestoreAll`
        // 还会走「迟到也要恢复」那条路。内存里先停掉，免得心跳空转。
        gSlots[k].active = NO;
        QPLog(@"[timer] %@：重试 %d 次都失败 ⇒ 停止重试。铃声仍在最低档，"
              @"请手动调高（盘上记录已保留，下次启动会再试）", why, gMuteRestoreTries);
        return;
    }
    gMuteRestoreTries++;
    gSlots[k].active = YES;
    gSlots[k].deadline = QPTimerNow() + QPRetryDelay;
    QPLog(@"[timer] %@：%.0f 秒后再试（第 %d/%d 次）", why, QPRetryDelay, gMuteRestoreTries, QPRetryMax);
}

static void QPTimerFire(QPVolumeTimerKind k) {
    // 🔴 到点必须有**无条件**的一行痕迹：没有它，就无法区分
    //    「心跳没跑到」和「跑到了但恢复被某个早退挡住」—— 这两种病的处置完全相反。
    QPLog(@"[timer] 到点触发「%@」（迟到 %.1f 秒）",
          QPVolumeTimerTitle(k), QPTimerNow() - gSlots[k].deadline);

    if (k == QPVolumeTimerKindMuteRingtone) {
        QPRestoreResult r = QPTimerRestoreRingtone(k, @"静音到期");
        if (r == QPRestoreRetry) {
            QPTimerScheduleRetry(@"静音到期");
            QPTimerSave();          // 重试状态也要落盘，进程被杀后还能接回来
            return;                 // active 仍为 YES ⇒ 心跳会再来
        }
        gSlots[k].active = NO;
        gSlots[k].setMinutes = 0;
        gSlots[k].savedRingtone = -1.0f;
        gSlots[k].muteEngine = QPMuteEngineNone;
        gSlots[k].savedSilent = -1;
    } else {
        // 🔴 到点前先问「是不是已经锁着」：自动锁定通常比定时器早得多，
        //    那时屏已经黑了 —— 再模拟一次电源键的结果是**把屏幕点亮**，
        //    用户会看到「设了锁屏，半夜手机自己亮了」。
        if (QPScreenIsLocked()) {
            QPLog(@"[timer] 定时锁屏到点：设备已经锁着（自动锁定先到了，或你自己锁的）⇒ 不再按电源键");
        } else {
            QPLog(@"[timer] 定时锁屏到点 ⇒ 锁屏");
            if (!QPLockScreen()) QPLog(@"[timer] 锁屏没发出去（上面 [action] 那行说明了原因）");
        }
        gSlots[k].active = NO;
        gSlots[k].setMinutes = 0;
        // 松开：从现在起回到系统的自动锁定，不再由我们压着。
        QPIdleGuardRelease(@"定时锁屏到点");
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
    // 1 秒一跳：定时精度按秒就够（滑块步进是 1 分钟），而且这一跳也顺带驱动面板上的倒计时。
    // 🔴 加进 common modes：否则用户一滚动列表，default mode 被顶掉，定时器就停摆。
    gTick = [NSTimer timerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) { QPTimerTick(); }];
    [[NSRunLoop mainRunLoop] addTimer:gTick forMode:NSRunLoopCommonModes];
    QPLog(@"[timer] 心跳已启动（1 秒一跳，common modes）");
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
        // 压铃声音量那条路要音量层；静音模式不要 ⇒ 两个都不能用才拒绝。
        if (!QPVolumeAvailable() && !QPSilentModeAvailable()) {
            QPLog(@"[timer] 静音铃声：既没有音量层、也没有静音模式 ⇒ 拒绝设定");
            return NO;
        }
        float cur = QPVolumeGet(QPVolumeChannelRingtone);
        if (cur < 0.0f) cur = -1.0f;          // 读不到就记 -1：走静音模式时不需要这个原值
        gSlots[k].savedRingtone = cur;
        gSlots[k].muteEngine = QPMuteEngineNone;
        gSlots[k].savedSilent = -1;

        // ① 首选：静音模式。这才是「静音」——铃声音量最低只到 1/16（6%），
        //    那不是静音，是"很轻"，开会照样听得见。
        int before = QPSilentModeGet();
        if (QPSilentModeAvailable() && before >= 0) {
            // 🔴 0.1.00：到点是否解除，**不看设定前是不是静音**，只看"你设了定时"。
            //    设「静音 N 分钟」这个动作本身就表达了「到点要响回来」——
            //    哪怕设定前已经静音（用户自己用别的插件开的，或上次残留），
            //    到点也一律解除。旧逻辑在 before==1 时记 savedSilent=1 且到点不动，
            //    结果用户用别的插件静音后再设定时，到点还是静音 = 定时白设。
            int r = QPSilentModeApply(YES);   // 已经是静音时这条幂等，无害
            if (r >= 0) {
                gSlots[k].muteEngine = QPMuteEngineSilentMode;
                gSlots[k].savedSilent = 0;        // 到点一律要关回去
                if (before == 1) {
                    QPLog(@"[timer] 静音铃声：设定前已是静音（别的插件/残留）⇒ 也记成到点恢复响铃");
                }
            } else {
                QPLog(@"[timer] 静音铃声：静音模式没能打开 ⇒ 退到「把铃声音量压到最低」");
            }
        } else {
            // 🔴 格式串里的百分号必须写成 `%%`：`6%，` 被当成格式说明符
            //    （`invalid conversion specifier '\uff0c'`），clang 直接 -Werror 掉，
            //    而本地没有 Mac —— 只有 CI 会告诉你。
            QPLog(@"[timer] 静音铃声：静音模式读不到或没刀 ⇒ 退到「把铃声音量压到最低」"
                  @"（那一档只有 6%%，不是真静音）");
        }

        // ② 兜底：压铃声音量。至少比什么都不做强，但它不是静音。
        if (gSlots[k].muteEngine == QPMuteEngineNone) {
            if (cur < 0.0f) {
                QPLog(@"[timer] 静音铃声：读不到当前铃声且静音模式不可用 ⇒ 拒绝设定（没有原值就没法恢复）");
                gSlots[k].savedRingtone = -1.0f;
                return NO;
            }
            gSlots[k].muteEngine = QPMuteEngineVolumeFloor;
            if (!QPTimerForceMute(@"静音铃声设定")) {
                gSlots[k].savedRingtone = -1.0f;   // 没压下去 ⇒ 这条记录不成立
                gSlots[k].muteEngine = QPMuteEngineNone;
                QPLog(@"[timer] 静音铃声：没能把铃声压下去 ⇒ 拒绝设定（否则到点无从恢复）");
                return NO;
            }
        }
    }

    gSlots[k].active = YES;
    gSlots[k].deadline = QPTimerNow() + minutes * 60.0;
    gSlots[k].setMinutes = minutes;
    if (k == QPVolumeTimerKindMuteRingtone) {
        // 只有静音这条有"原值"可言；锁屏那条打「铃声原值」会把人带偏。
        // 打了哪条路必须写在同一行：调「到点不恢复」时第一个要问的就是「当初动的哪个开关」。
        NSString *how = (gSlots[k].muteEngine == QPMuteEngineSilentMode)
            ? [NSString stringWithFormat:@"走静音模式（原状态 %@）", gSlots[k].savedSilent == 1 ? @"开" : @"关"]
            : [NSString stringWithFormat:@"走铃声音量下限（原值 %.2f）", gSlots[k].savedRingtone];
        QPLog(@"[timer] %@ 设定 %.0f 分钟（%@）", QPVolumeTimerTitle(k), minutes, how);
    } else {
        QPLog(@"[timer] %@ 设定 %.0f 分钟", QPVolumeTimerTitle(k), minutes);
    }
    if (k == QPVolumeTimerKindLockScreen) {
        // 用户要的语义：**有倒计时就按倒计时锁**。那倒计时期间自动锁定必须被压住，
        // 否则它先到（常常短得多），到点那一下就成了对着已锁屏再按一次电源键 = 点亮屏幕。
        QPIdleGuardHold(@"定时锁屏期间");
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
        QPRestoreResult r = QPTimerRestoreRingtone(k, @"取消静音定时");
        if (r == QPRestoreRetry) {
            // 取消时恢复也失败 ⇒ 绝不能就这样把原值丢掉（那就是永久静音）。
            // 安排一次重试；`setMinutes` 保持原值，所以面板上这条还会显示着 ——
            // 那是**诚实的**：铃声确实还没回来。
            QPTimerScheduleRetry(@"取消静音定时");
            QPTimerSave();
            return;
        }
        gSlots[k].savedRingtone = -1.0f;
        gSlots[k].muteEngine = QPMuteEngineNone;
        gSlots[k].savedSilent = -1;
    }
    if (k == QPVolumeTimerKindLockScreen) QPIdleGuardRelease(@"取消定时锁屏");
    gSlots[k].active = NO;
    gSlots[k].setMinutes = 0;
    QPTimerSave();
    QPLog(@"[timer] %@ 取消", QPVolumeTimerTitle(k));
    QPTimerStopTickIfIdle();
}

#pragma mark - 恢复（跨 respring）

static NSInteger gRestoreTries;

void QPVolumeTimerRestoreAll(void) {
    // 🔴 0.1.23：这里原来是一句全局闸 `if (!QPVolumeAvailable()) return`，把**根本不依赖
    //    音量层**的两件事也一起挡住了：
    //      - `muteEngine == SilentMode` 的静音定时（只动 `setRingerMuted:`，压根不碰音量）；
    //      - 定时锁屏（只调 `QPLockScreen()`）。
    //    而 `QPVolumeTimerSet` 本来就允许「只有静音模式、没有音量层」设静音定时 ——
    //    设定时收、恢复时拒，respring 之后就是「该解除的静音不解除」。
    //    ⇒ 只有 `VolumeFloor` 那条才等音量层；其余按各自的路立刻接回。
    BOOL volumeReady = QPVolumeAvailable();
    double now = QPTimerNow();
    NSInteger resumed = 0;
    BOOL pendingVolumeMute = NO;

    QPTimerSlot slot = {0};
    slot.savedRingtone = -1.0f;
    slot.savedSilent = -1;
    if (QPTimerLoadSlot(QPVolumeTimerKindMuteRingtone, &slot)) {
        if (slot.muteEngine != QPMuteEngineSilentMode && !volumeReady) {
            pendingVolumeMute = YES;
            QPLog(@"[timer] 接回「静音铃声」：走音量下限但音量层没就绪 ⇒ 本次跳过（盘上记录保留）");
        } else if (slot.deadline > now) {
            // 还没到点 ⇒ 接回来。respring 不影响 mediaserverd 里的音量，
            // 也不影响静音模式；但保险起见按**当初那条路**再压一次
            // （写一个已经是静音的值是无害的，写一个不是的才是真需要）。
            gSlots[QPVolumeTimerKindMuteRingtone] = slot;
            gSlots[QPVolumeTimerKindMuteRingtone].active = YES;
            if (slot.muteEngine == QPMuteEngineSilentMode) {
                // 🔴 这里以前无脑 `QPTimerForceMute`：静音模式那轮会被"改成压音量"，
                //    于是到点恢复去抬铃声音量，而静音模式一直没关 —— 用户那边就是
                //    「到期了还是静音」，查日志却看到"已恢复"。
                int r = (QPSilentModeGet() == 1) ? 1 : QPSilentModeApply(YES);
                QPLog(@"[timer] 接回未到点的静音（静音模式）：%@", r >= 0 ? @"仍静音" : @"**没能重新静音**");
            } else {
                QPTimerForceMute(@"接回未到点的静音");
            }
            resumed++;
            QPLog(@"[timer] 接回「静音铃声」：还剩 %.0f 分钟", (slot.deadline - now) / 60.0);
        } else {
            // 🔴 已经过期：**迟到也要恢复**。静音是"少了功能"，不恢复就是永久静音；
            //    这跟锁屏相反（下面说明），所以两条路的过期处理必须分开写。
            gSlots[QPVolumeTimerKindMuteRingtone] = slot;
            QPRestoreResult r = QPTimerRestoreRingtone(QPVolumeTimerKindMuteRingtone,
                                                       @"重启前就到期的静音");
            if (r == QPRestoreRetry) {
                // 音量层就绪了但写不进去 ⇒ 也得留着重试，别把原值扔了。
                QPTimerScheduleRetry(@"重启前就到期的静音");
                resumed++;
            } else {
                gSlots[QPVolumeTimerKindMuteRingtone].savedRingtone = -1.0f;
                gSlots[QPVolumeTimerKindMuteRingtone].muteEngine = QPMuteEngineNone;
                gSlots[QPVolumeTimerKindMuteRingtone].savedSilent = -1;
            }
        }
    }

    QPTimerSlot lock = {0};
    lock.savedRingtone = -1.0f;
    if (QPTimerLoadSlot(QPVolumeTimerKindLockScreen, &lock)) {
        // 定时锁屏与音量层无关：哪怕音量层彻底不可用，也必须照常接回。
        if (lock.deadline > now) {
            gSlots[QPVolumeTimerKindLockScreen] = lock;
            gSlots[QPVolumeTimerKindLockScreen].active = YES;
            resumed++;
            // respring 换了进程 ⇒ 之前那条断言随旧进程没了，必须重新按住。
            QPIdleGuardHold(@"接回未到点的定时锁屏");
            QPLog(@"[timer] 接回「定时锁屏」：还剩 %.0f 分钟", (lock.deadline - now) / 60.0);
        } else {
            // 🔴 锁屏过期**绝不补**：用户可能正拿着手机，莫名其妙锁屏比"没锁"更糟。
            QPLog(@"[timer] 「定时锁屏」在重启前就到期了 ⇒ 不补锁屏");
        }
    }

    // 🔴 还有待接回的静音时**绝对不能写盘**：`QPTimerSave` 只写 gSlots 里 active 的项，
    //    这一写会把盘上那条还没接回的原值抹掉 ⇒ 用户铃声真的永久压在低档。
    //    宁可让过期的锁屏记录多留一轮（下一次成功恢复时会清），也不能丢静音原值。
    if (!pendingVolumeMute) QPTimerSave();
    if (resumed > 0) QPTimerEnsureTick();

    // 还有没接回的 ⇒ 不让 UI 认为"恢复跑完了"，下次进面板还会再催一次。
    gRestored = !pendingVolumeMute;
    if (pendingVolumeMute) {
        // 音量层可能比我们晚就绪（MediaExperience 要 dlopen）⇒ 有限次重试，别无限循环。
        if (gRestoreTries < 3) {
            gRestoreTries++;
            QPLog(@"[timer] 音量层还没就绪，第 %ld 次重试恢复（静音模式/锁屏已先接回）",
                  (long)gRestoreTries);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ QPVolumeTimerRestoreAll(); });
        } else {
            QPLog(@"[timer] 音量层始终不可用 ⇒ 静音这条保留盘上记录，下次启动/开面板再试");
        }
    } else {
        gRestoreTries = 0;
    }
    QPLog(@"[timer] 恢复完毕：接回 %ld 个（音量层%@，静音这条%@）",
          (long)resumed, volumeReady ? @"就绪" : @"没就绪",
          pendingVolumeMute ? @"待音量层" : @"已处理");
}

/// 仅供面板刷新判断用：恢复有没有跑过（没跑过时盘上的值还没接回来，UI 不该显示 0）。
BOOL QPVolumeTimerDidRestore(void) {
    return gRestored;
}

void QPVolumeTimerPollNow(void) {
    // 🔴 心跳是 NSTimer，理论上会被 runloop 顶掉（长时间阻塞、mode 不对）。
    //    一旦它停摆，面板上的倒计时照样能算到 00:00（那是纯算术），
    //    但「到点该恢复铃声」永远不会有人调 —— 症状正是「倒计时到了也没恢复」。
    //    所以面板每 0.5 秒刷新的那一跳顺手再推一次，把这条路的依赖从"心跳一定在跑"降级。
    QPTimerTick();
}
