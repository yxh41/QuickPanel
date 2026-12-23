#import "QPStore.h"
#import "QPConfig.h"
#import <sys/stat.h>

NSNotificationName const QPConfigDidChangeNotification = @"com.yxh41.quickpanel.configDidChange";

#pragma mark - 深可变化

/// plist 读出来的嵌套对象全是不可变的。设置页要改 items/dict，
/// 所以整棵转成可变。没这一步，`doc[@"buttons"][0][@"title"] = @"x"` 会直接抛
/// `-[__NSCFDictionary setObject:forKey:]: mutating method sent to immutable object`。
static id QPMutableDeepCopy(id o) {
    if (!o) return nil;
    if ([o isKindOfClass:[NSDictionary class]]) {
        NSDictionary *src = (NSDictionary *)o;
        NSMutableDictionary *dst = [NSMutableDictionary dictionaryWithCapacity:src.count];
        for (id k in src) dst[k] = QPMutableDeepCopy(src[k]);
        return dst;
    }
    if ([o isKindOfClass:[NSArray class]]) {
        NSArray *src = (NSArray *)o;
        NSMutableArray *dst = [NSMutableArray arrayWithCapacity:src.count];
        for (id v in src) [dst addObject:QPMutableDeepCopy(v)];
        return dst;
    }
    return o;   // 标量：NSString / NSNumber / NSDate / NSData（不可变，直接共享）
}

@implementation QPStore {
    NSMutableDictionary *_doc;
}

+ (instancetype)shared {
    static QPStore *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[QPStore alloc] init]; });
    return s;
}

- (void)reload {
    id raw = [NSDictionary dictionaryWithContentsOfFile:@(QP_CONF)];
    NSMutableDictionary *doc = [raw isKindOfClass:[NSDictionary class]] ? QPMutableDeepCopy(raw) : nil;
    if (!doc) doc = [NSMutableDictionary dictionary];

    // 🔴 补齐缺省键。设置页显示的必须是**当前真正生效的值** ——
    //    如果这里留空，界面会显示 0 / 空档位，而运行期用的还是内置默认，
    //    两个值一分叉，用户改别的项时就把它写死了。
    QPConfig *c = [QPConfig shared];
    if (!doc[@"columns"])          doc[@"columns"] = @(c.columns);
    if (!doc[@"maxHeightPercent"]) doc[@"maxHeightPercent"] = @(c.maxHeightPercent);
    if (!doc[@"triggerDistance"])  doc[@"triggerDistance"] = @(c.triggerDistance);
    if (!doc[@"popStyle"])         doc[@"popStyle"] = c.popStyle;
    if (!doc[@"popDuration"])      doc[@"popDuration"] = @(c.popDuration);
    if (!doc[@"anchorMode"])       doc[@"anchorMode"] = c.anchorMode;
    if (!doc[@"sideColumns"])      doc[@"sideColumns"] = @(c.sideColumns);
    if (!doc[@"triggerHomeBar"])   doc[@"triggerHomeBar"] = @(c.triggerHomeBar);
    if (!doc[@"triggerStatusBar"]) doc[@"triggerStatusBar"] = @(c.triggerStatusBar);

    if (![doc[@"buttons"] isKindOfClass:[NSArray class]] || [doc[@"buttons"] count] == 0) {
        NSMutableArray *arr = [NSMutableArray array];
        for (QPButton *b in c.buttons) {
            [arr addObject:[@{ @"title":  b.title  ?: @"",
                               @"symbol": b.symbol ?: @"",
                               @"action": b.action ?: @"",
                               @"value":  b.value  ?: @"" } mutableCopy]];
        }
        doc[@"buttons"] = arr;
    } else {
        doc[@"buttons"] = QPMutableDeepCopy(doc[@"buttons"]);   // 幂等：已经是可变也再包一层无害
    }

    _doc = doc;
    QPLog(@"[settings] 文档已载入 keys=%lu buttons=%lu（来源=%@）",
          (unsigned long)doc.count, (unsigned long)[self buttons].count,
          (raw ? @"磁盘" : @"内置默认"));
}

- (NSMutableDictionary *)doc {
    if (!_doc) [self reload];
    return _doc;
}

- (NSMutableArray<NSMutableDictionary *> *)buttons {
    id b = self.doc[@"buttons"];
    if (![b isKindOfClass:[NSMutableArray class]]) {
        b = [NSMutableArray array];
        self.doc[@"buttons"] = b;
    }
    return (NSMutableArray<NSMutableDictionary *> *)b;
}

- (BOOL)commit {
    mkdir(QP_DIR, 0755);
    // 🔴 必须是 property-list 合法类型，否则 writeToFile 直接返回 NO（不抛异常）。
    BOOL ok = [[NSDictionary dictionaryWithDictionary:self.doc] writeToFile:@(QP_CONF) atomically:YES];
    if (!ok) {
        QPLog(@"[settings] 写盘失败 path=%s（文档里可能有非法类型）", QP_CONF);
        return NO;
    }
    // 🔴 原子写 = 临时文件 + rename，mode 由 umask 决定 ⇒ 写完必须显式设一次。
    chmod(QP_CONF, 0644);

    // 🔴 v0.1.61：原来为打一行 bytes 日志把整个 plist 又读回内存（设置页 20+ 处 commit，
    //    每次多一次整文件读 + 自动释放对象分配）。stat(2) 直接取元数据，字节数一样准、零读盘。
    struct stat st;
    off_t bytes = (stat(QP_CONF, &st) == 0) ? st.st_size : -1;
    QPLog(@"[settings] 写盘成功 bytes=%lld chmod=0644 keys=%lu buttons=%lu",
          (long long)bytes, (unsigned long)self.doc.count,
          (unsigned long)self.buttons.count);

    // 写盘 → 让运行期那份只读配置重载 → 通知界面刷新。
    // 顺序不能反：先发通知的话，监听方读到的还是旧值。
    [[QPConfig shared] reload];
    [[NSNotificationCenter defaultCenter] postNotificationName:QPConfigDidChangeNotification object:nil];
    return YES;
}

@end
