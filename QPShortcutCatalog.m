#import "QPShortcutCatalog.h"
#import <dlfcn.h>
#import <string.h>
#import <errno.h>
#import <fcntl.h>
#import <unistd.h>
#import <CoreFoundation/CoreFoundation.h>
#import <UIKit/UIPasteboard.h>

// 🔴 这版**不碰 WorkflowKit**。
//    原因：v0.0.16 在 SpringBoard 里 dlopen WorkflowKit 后调 WFDatabase，
//    点「从已安装快捷指令中选择」直接 EXC_BAD_ACCESS（对象已释放）。
//    原版的快捷指令选择器在 **设置 App 的 PreferenceBundle** 里，进程环境是对的；
//    我们的设置页在 SpringBoard 自建 window 里，拿同一个私有 API 就是在错进程里用它。
//    现在改成只读 Shortcuts 的 SQLite 库：不创建/持有任何私有对象，读不到就返回空。

#pragma mark - SQLite 函数表（只 dlsym，不链接）

typedef struct sqlite3 QPSQLite3;
typedef struct sqlite3_stmt QPSQLiteStmt;
typedef int (*QPSQLiteOpenV2Fn)(const char *, QPSQLite3 **, int, const char *);
typedef int (*QPSQLitePrepareV2Fn)(QPSQLite3 *, const char *, int, QPSQLiteStmt **, const char **);
typedef int (*QPSQLiteStepFn)(QPSQLiteStmt *);
typedef int (*QPSQLiteFinalizeFn)(QPSQLiteStmt *);
typedef int (*QPSQLiteCloseFn)(QPSQLite3 *);
typedef const unsigned char *(*QPSQLiteColumnTextFn)(QPSQLiteStmt *, int);
typedef int (*QPSQLiteColumnTypeFn)(QPSQLiteStmt *, int);
typedef const void *(*QPSQLiteColumnBlobFn)(QPSQLiteStmt *, int);
typedef int (*QPSQLiteColumnBytesFn)(QPSQLiteStmt *, int);

static QPSQLiteOpenV2Fn     QPOpenV2;
static QPSQLitePrepareV2Fn  QPPrepareV2;
static QPSQLiteStepFn       QPStep;
static QPSQLiteFinalizeFn   QPFinalize;
static QPSQLiteCloseFn      QPClose;
static QPSQLiteColumnTextFn QPColumnText;
static QPSQLiteColumnTypeFn QPColumnType;
static QPSQLiteColumnBlobFn QPColumnBlob;
static QPSQLiteColumnBytesFn QPColumnBytes;

static const int QPSQLiteOpenReadOnly  = 0x00000001;
static const int QPSQLiteOpenReadWrite = 0x00000002;
static const int QPSQLiteRow = 100;
static const int QPSQLiteText = 3;
static const int QPSQLiteBlob = 4;

/// libsqlite3 在 SpringBoard 里通常**已经被别的框架链进来了**（CoreData/CFNetwork 都会用到），
/// 所以先用 RTLD_DEFAULT 直接找符号 —— 这一步不需要 dlopen，也不会因路径不对而失败。
/// 找不到再按候选路径 dlopen：roothide 的 /usr/lib 在 /var/jb/usr/lib 下，纯路径写死会漏。
static BOOL QPShortcutLoadSQLite(void) {
    static dispatch_once_t once;
    static BOOL ok = NO;
    dispatch_once(&once, ^{
        void *h = RTLD_DEFAULT;
        BOOL needDlopen = (dlsym(RTLD_DEFAULT, "sqlite3_open_v2") == NULL);

        if (needDlopen) {
            NSArray<NSString *> *cands = @[
                @"/usr/lib/libsqlite3.dylib",
                @"/var/jb/usr/lib/libsqlite3.dylib",
                @"/usr/lib/libsqlite3.0.dylib",
                @"/var/jb/usr/lib/libsqlite3.0.dylib",
                @"libsqlite3.dylib",          // dyld 会去共享缓存按叶子名找
                @"/System/Library/Frameworks/CoreData.framework/CoreData",
            ];
            for (NSString *p in cands) {
                h = dlopen(p.UTF8String, RTLD_LAZY);
                if (h) break;
            }
            if (!h) return;
        }

        QPOpenV2      = (QPSQLiteOpenV2Fn)dlsym(h, "sqlite3_open_v2");
        QPPrepareV2   = (QPSQLitePrepareV2Fn)dlsym(h, "sqlite3_prepare_v2");
        QPStep        = (QPSQLiteStepFn)dlsym(h, "sqlite3_step");
        QPFinalize    = (QPSQLiteFinalizeFn)dlsym(h, "sqlite3_finalize");
        QPClose       = (QPSQLiteCloseFn)dlsym(h, "sqlite3_close");
        QPColumnText  = (QPSQLiteColumnTextFn)dlsym(h, "sqlite3_column_text");
        QPColumnType  = (QPSQLiteColumnTypeFn)dlsym(h, "sqlite3_column_type");
        QPColumnBlob  = (QPSQLiteColumnBlobFn)dlsym(h, "sqlite3_column_blob");
        QPColumnBytes = (QPSQLiteColumnBytesFn)dlsym(h, "sqlite3_column_bytes");
        ok = (QPOpenV2 && QPPrepareV2 && QPStep && QPFinalize && QPClose &&
              QPColumnText && QPColumnType);
    });
    return ok;
}

#pragma mark - 小工具

/// 快捷指令名在某些版本里不是 TEXT 而是 BLOB（Core Data 的 transformable/value transformer）。
/// 这里两种都试：TEXT 直接取；BLOB 先按 plist 解，再按 UTF-8 解。
static NSString *QPShortcutStmtText(QPSQLiteStmt *st, int col) {
    if (!st || !QPColumnType) return nil;
    int t = QPColumnType(st, col);

    if (t == QPSQLiteText && QPColumnText) {
        const unsigned char *p = QPColumnText(st, col);
        if (!p) return nil;
        NSString *s = [NSString stringWithUTF8String:(const char *)p];
        return s.length ? s : nil;
    }

    if (t == QPSQLiteBlob && QPColumnBlob && QPColumnBytes) {
        const void *bp = QPColumnBlob(st, col);
        int n = QPColumnBytes(st, col);
        if (!bp || n <= 0) return nil;
        NSData *d = [NSData dataWithBytes:bp length:(NSUInteger)n];
        id obj = [NSPropertyListSerialization propertyListWithData:d
                                                          options:NSPropertyListImmutable
                                                           format:NULL
                                                            error:NULL];
        if ([obj isKindOfClass:[NSString class]] && [(NSString *)obj length]) return obj;
        NSString *s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
        return s.length ? s : nil;
    }

    return nil;
}

static NSString *QPShortcutQuoteIdent(NSString *s) {
    NSString *escaped = [s stringByReplacingOccurrencesOfString:@"\"" withString:@"\"\""];
    return [NSString stringWithFormat:@"\"%@\"", escaped];
}

static NSArray<NSString *> *QPShortcutQueryStrings(QPSQLite3 *db, NSString *sql, int col) {
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    QPSQLiteStmt *st = NULL;
    if (!db || !QPPrepareV2 || QPPrepareV2(db, sql.UTF8String, -1, &st, NULL) != 0 || !st) {
        if (st && QPFinalize) QPFinalize(st);
        return out;
    }
    while (QPStep(st) == QPSQLiteRow) {
        NSString *s = QPShortcutStmtText(st, col);
        if (s.length) [out addObject:s];
    }
    if (QPFinalize) QPFinalize(st);
    return out;
}

#pragma mark - 库路径

// 🔴 不用 fileExistsAtPath 判「文件在不在」：它把「不存在」和「没权限」**都变成 NO**，
//    正好把我们要区分的两种病糊成一种。直接 open() 拿 errno 才有分辨力。
static int QPShortcutOpenErrno(NSString *path) {
    const char *p = path.fileSystemRepresentation;
    if (!p) return EINVAL;
    int fd = open(p, O_RDONLY);
    if (fd >= 0) { close(fd); return 0; }
    return errno;
}

static NSString *QPShortcutErrnoText(int e) {
    switch (e) {
        case 0:      return @"可读";
        case ENOENT: return @"文件不存在(ENOENT=2)";
        case EACCES: return @"没读权限(EACCES=13)";
        case EPERM:  return @"被沙箱拒绝(EPERM=1)";
        default:     return [NSString stringWithFormat:@"errno=%d", e];
    }
}

static NSArray<NSString *> *QPShortcutDBPaths(void) {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    [paths addObject:@"/var/mobile/Library/Shortcuts/Shortcuts.sqlite"];
    [paths addObject:@"/var/mobile/Library/Shortcuts/Shortcuts.sqlite3"];
    [paths addObject:@"/var/mobile/Library/Shortcuts/Shortcuts.db"];

    // 路径名在不同版本变过；目录能读就把它里面的 .sqlite/.db 补进候选。
    // 目录读不到（沙箱拒绝）不是错误 —— 候选里的固定三条照样会试。
    NSArray<NSString *> *names =
        [[NSFileManager defaultManager] contentsOfDirectoryAtPath:@"/var/mobile/Library/Shortcuts"
                                                            error:NULL];
    for (NSString *n in names) {
        if ([n.pathExtension isEqualToString:@"sqlite"] ||
            [n.pathExtension isEqualToString:@"sqlite3"] ||
            [n.pathExtension isEqualToString:@"db"]) {
            NSString *p = [@"/var/mobile/Library/Shortcuts" stringByAppendingPathComponent:n];
            if (![paths containsObject:p]) [paths addObject:p];
        }
    }
    return paths;
}

#pragma mark - 表结构

/// Core Data 的表名/列名在不同 iOS 版本会变，所以先读 sqlite_master + PRAGMA，
/// 再按「表名像 shortcut/workflow，且有名字列 + 标识列」来选。不写死 ZSHORTCUT。
static NSDictionary *QPShortcutFindTable(QPSQLite3 *db) {
    NSArray<NSString *> *tables =
        QPShortcutQueryStrings(db, @"SELECT name FROM sqlite_master WHERE type='table'", 0);
    if (!tables.count) return nil;

    // 名字里带 SHORTCUT 的排最前，其次 WORKFLOW；其余按字典序稳定排序（不依赖 sqlite 返回顺序）。
    NSArray<NSString *> *ordered = [tables sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        NSString *ua = a.uppercaseString;
        NSString *ub = b.uppercaseString;
        NSInteger ra = [ua containsString:@"SHORTCUT"] ? 0 : ([ua containsString:@"WORKFLOW"] ? 1 : 2);
        NSInteger rb = [ub containsString:@"SHORTCUT"] ? 0 : ([ub containsString:@"WORKFLOW"] ? 1 : 2);
        if (ra != rb) return ra < rb ? NSOrderedAscending : NSOrderedDescending;
        return [a compare:b];
    }];

    for (NSString *table in ordered) {
        NSString *upper = table.uppercaseString;
        if (![upper containsString:@"SHORTCUT"] && ![upper containsString:@"WORKFLOW"]) continue;
        if ([upper hasPrefix:@"Z_PRIMARYKEY"] || [upper hasPrefix:@"Z_METADATA"] ||
            [upper hasPrefix:@"Z_MODELCACHE"]) continue;

        NSString *pragma = [NSString stringWithFormat:@"PRAGMA table_info(%@)",
                            QPShortcutQuoteIdent(table)];
        NSArray<NSString *> *cols = QPShortcutQueryStrings(db, pragma, 1);
        if (!cols.count) continue;

        NSString *nameCol = nil;
        NSString *idCol = nil;
        for (NSString *c in cols) {
            NSString *u = c.uppercaseString;
            if (!nameCol && [u isEqualToString:@"ZNAME"]) nameCol = c;
            if (!nameCol && ([u containsString:@"NAME"] || [u isEqualToString:@"ZTITLE"])) nameCol = c;
            if (!idCol && [u isEqualToString:@"ZIDENTIFIER"]) idCol = c;
            if (!idCol && ([u containsString:@"IDENTIFIER"] || [u containsString:@"UUID"] ||
                           [u containsString:@"WORKFLOWID"])) idCol = c;
        }
        if (!nameCol) continue;
        if (!idCol) {
            // 没有稳定 ID 时用 Z_PK：至少重命名后还能按主键找回当前名字。
            for (NSString *c in cols) {
                if ([c.uppercaseString isEqualToString:@"Z_PK"]) { idCol = c; break; }
            }
        }
        if (!idCol) continue;

        return @{ @"table": table, @"name": nameCol, @"id": idCol, @"cols": cols };
    }
    return nil;
}

static NSArray<QPShortcutItem *> *QPShortcutReadDB(NSString *path, NSString **reason) {
    NSMutableArray<QPShortcutItem *> *out = [NSMutableArray array];
    if (!path.length || !QPShortcutLoadSQLite()) {
        if (reason) *reason = @"libsqlite3 加载失败";
        return out;
    }

    QPSQLite3 *db = NULL;
    int rc = QPOpenV2(path.UTF8String, &db, QPSQLiteOpenReadOnly, NULL);
    if (rc != 0 || !db) {
        // Core Data 的库常开 WAL：只读打开在 WAL 没 checkpoint 时可能直接 CANTOPEN。
        // 退一步用读写打开 —— 我们全程只 SELECT，不写任何东西。
        if (db && QPClose) { QPClose(db); db = NULL; }
        rc = QPOpenV2(path.UTF8String, &db, QPSQLiteOpenReadWrite, NULL);
    }
    if (rc != 0 || !db) {
        // 🔴 这一个 0 要说清是哪种：路径对了但打不开，几乎一定是沙箱没读权限。
        if (reason) *reason = [NSString stringWithFormat:@"打开失败(rc=%d)，多半是没读权限", rc];
        if (db && QPClose) QPClose(db);
        return out;
    }

    @try {
        NSDictionary *info = QPShortcutFindTable(db);
        if (!info) {
            if (reason) {
                NSArray<NSString *> *tables =
                    QPShortcutQueryStrings(db, @"SELECT name FROM sqlite_master WHERE type='table'", 0);
                *reason = [NSString stringWithFormat:@"库结构不认（%lu 张表里没有可用的快捷指令表）",
                           (unsigned long)tables.count];
            }
            return out;
        }

        NSString *table = info[@"table"];
        NSString *nameCol = info[@"name"];
        NSString *idCol = info[@"id"];
        NSArray<NSString *> *cols = info[@"cols"];

        NSMutableArray<NSString *> *wheres = [NSMutableArray array];
        for (NSString *c in cols) {
            NSString *u = c.uppercaseString;
            if ([u isEqualToString:@"ZDELETED"] || [u isEqualToString:@"ZTOMBSTONE"]) {
                NSString *q = QPShortcutQuoteIdent(c);
                [wheres addObject:[NSString stringWithFormat:@"(%@ IS NULL OR %@ = 0)", q, q]];
            }
        }

        NSString *sql = [NSString stringWithFormat:@"SELECT %@, %@ FROM %@%@ ORDER BY %@",
                         QPShortcutQuoteIdent(nameCol), QPShortcutQuoteIdent(idCol),
                         QPShortcutQuoteIdent(table),
                         wheres.count ? [@" WHERE " stringByAppendingString:
                                        [wheres componentsJoinedByString:@" AND "]] : @"",
                         QPShortcutQuoteIdent(nameCol)];

        QPSQLiteStmt *st = NULL;
        if (QPPrepareV2 && QPPrepareV2(db, sql.UTF8String, -1, &st, NULL) == 0 && st) {
            while (QPStep(st) == QPSQLiteRow) {
                NSString *name = QPShortcutStmtText(st, 0);
                NSString *ident = QPShortcutStmtText(st, 1);
                if (!name.length) continue;
                QPShortcutItem *it = [[QPShortcutItem alloc] init];
                it.name = name;
                it.identifier = ident ?: @"";
                [out addObject:it];
            }
        }
        if (st && QPFinalize) QPFinalize(st);

        if (reason && !out.count) {
            *reason = [NSString stringWithFormat:@"表 %@ 里没读到条目（名字列 %@ / 标识列 %@）",
                       table, nameCol, idCol];
        }
    } @catch (id e) {
        // 读的是用户数据，任何异常都只让本次选择器为空，不许带崩 SpringBoard。
        if (reason) *reason = @"读库时抛异常（已拦住）";
    } @finally {
        if (db && QPClose) QPClose(db);
    }
    return out;
}

#pragma mark - 对外

@implementation QPShortcutItem
@end

// 共享缓存：**设置 App 进程**（有权限）读完后写这里，SpringBoard（无权限）读这里。
// 选 /var/mobile/Library/Preferences 是因为真机已证实两个进程都能碰这个目录。
static NSString *const QPShortcutCachePath =
    @"/var/mobile/Library/Preferences/com.yxh41.quickpanel.shortcuts.plist";
static NSString *const QPShortcutDiagPath =
    @"/var/mobile/Library/Preferences/com.yxh41.quickpanel.shortcuts.diag.txt";

/// 本进程能不能读库：-1 未知 / 0 不能 / 1 能。
/// 🔴 一旦确认不能就记住：几乎每次跑快捷指令都要按 ID 反查名字，
///    不能每按一次按钮都去 open 一个必被拒的文件。
static int gQPShortcutDBUsable = -1;

// 探测某个偏好域里有哪些键。用来看「不读文件还有没有别的数据源」——
// 文件读不到时，这条比继续猜路径有用。
static NSString *QPShortcutPrefKeys(NSString *domain) {
    CFArrayRef keys = CFPreferencesCopyKeyList((__bridge CFStringRef)domain,
                                               kCFPreferencesCurrentUser,
                                               kCFPreferencesAnyHost);
    if (!keys) return @"读不到（域不存在或被拒）";
    NSArray<NSString *> *arr = (__bridge_transfer NSArray *)keys;
    NSArray<NSString *> *sorted = [arr sortedArrayUsingSelector:@selector(compare:)];
    if (sorted.count > 24) sorted = [sorted subarrayWithRange:NSMakeRange(0, 24)];
    return [NSString stringWithFormat:@"%lu 键：%@",
            (unsigned long)arr.count, [sorted componentsJoinedByString:@", "]];
}

// 上一次读库的结论（给设置页一句话说清病因）。不带任何日志，只在内存里留一句。
// ⚠️ 放在 @implementation **外面**：写在里面 clang 也认，但容易被后来的人当成实例状态。
static NSString *gQPShortcutStatus = nil;

@implementation QPShortcutCatalog

+ (NSArray<QPShortcutItem *> *)shortcutsFromDatabase {
    gQPShortcutStatus = nil;
    if (gQPShortcutDBUsable == 0) {
        // 本进程已被证伪，别反复去 open 一个必被拒的文件。
        gQPShortcutStatus = @"本进程读不到库（已确认）";
        return @[];
    }
    if (!QPShortcutLoadSQLite()) {
        gQPShortcutStatus = @"libsqlite3 加载失败";
        gQPShortcutDBUsable = 0;
        return @[];
    }

    NSArray<NSString *> *paths = QPShortcutDBPaths();
    NSMutableArray<NSString *> *reasons = [NSMutableArray array];
    BOOL existed = NO;

    for (NSString *path in paths) {
        int e = QPShortcutOpenErrno(path);
        if (e == ENOENT) continue;
        existed = YES;
        if (e != 0) {
            // 文件在、但打不开 ⇒ 就是权限（沙箱）问题，别再拿它去开 sqlite 浪费一轮。
            [reasons addObject:[NSString stringWithFormat:@"%@ %@",
                                path.lastPathComponent, QPShortcutErrnoText(e)]];
            continue;
        }
        NSString *reason = nil;
        NSArray<QPShortcutItem *> *list = QPShortcutReadDB(path, &reason);
        if (list.count) {
            gQPShortcutDBUsable = 1;
            return list;
        }
        if (reason.length) [reasons addObject:reason];
    }

    // 走到这里 = 本进程读不到。记住它，下次直接跳缓存。
    gQPShortcutDBUsable = 0;

    if (!existed) {
        // 🔴 「没有库文件」和「有库读不了」是两种病，界面必须分开说。
        gQPShortcutStatus = [NSString stringWithFormat:@"%lu 个候选路径都没有库文件",
                             (unsigned long)paths.count];
    } else {
        gQPShortcutStatus = reasons.count ? [reasons componentsJoinedByString:@"；"] : @"库是空的";
    }
    return @[];
}

+ (nullable NSString *)lastStatus {
    return gQPShortcutStatus;
}

#pragma mark - 共享缓存（设置 App 进程写，SpringBoard 读）

+ (NSArray<QPShortcutItem *> *)installedShortcuts {
    NSArray<QPShortcutItem *> *direct = [self shortcutsFromDatabase];
    if (direct.count) return direct;
    return [self cachedShortcuts];
}

+ (NSArray<QPShortcutItem *> *)cachedShortcuts {
    NSArray *raw = [NSArray arrayWithContentsOfFile:QPShortcutCachePath];
    if (!raw.count) return @[];

    NSMutableArray<QPShortcutItem *> *out = [NSMutableArray array];
    for (id obj in raw) {
        // 🔴 逐项校验、剔坏留好：缓存是磁盘上的历史数据，一项坏了不许毁掉整张表。
        if (![obj isKindOfClass:[NSDictionary class]]) continue;
        id name = ((NSDictionary *)obj)[@"name"];
        if (![name isKindOfClass:[NSString class]] || ![(NSString *)name length]) continue;
        id ident = ((NSDictionary *)obj)[@"identifier"];

        QPShortcutItem *it = [[QPShortcutItem alloc] init];
        it.name = name;
        it.identifier = [ident isKindOfClass:[NSString class]] ? ident : @"";
        [out addObject:it];
    }
    return out;
}

+ (nullable NSString *)cacheNote {
    NSDictionary *attr = [[NSFileManager defaultManager] attributesOfItemAtPath:QPShortcutCachePath
                                                                          error:NULL];
    NSDate *mtime = attr[NSFileModificationDate];
    if (!mtime) return nil;

    NSUInteger n = [self cachedShortcuts].count;
    NSTimeInterval age = -[mtime timeIntervalSinceNow];
    NSString *ago = nil;
    if (age < 60) ago = @"刚刚";
    else if (age < 3600) ago = [NSString stringWithFormat:@"%ld 分钟前", (long)(age / 60)];
    else if (age < 86400) ago = [NSString stringWithFormat:@"%ld 小时前", (long)(age / 3600)];
    else ago = [NSString stringWithFormat:@"%ld 天前", (long)(age / 86400)];
    return [NSString stringWithFormat:@"设置 App 于%@刷新，%lu 条", ago, (unsigned long)n];
}

+ (void)refreshSharedCache {
    NSArray<QPShortcutItem *> *list = [self shortcutsFromDatabase];

    // 🔴 读不到/读到 0 条时**不覆盖**旧缓存：一次不可信的读数不许毁掉上一次好的结果。
    BOOL wrote = NO;
    if (list.count) {
        NSMutableArray<NSDictionary *> *arr = [NSMutableArray array];
        for (QPShortcutItem *it in list) {
            [arr addObject:@{@"name": it.name ?: @"",
                             @"identifier": it.identifier ?: @""}];
        }
        wrote = [arr writeToFile:QPShortcutCachePath atomically:YES];
    }

    NSString *note = [NSString stringWithFormat:
        @"刷新时间: %@\n读到条数: %lu\n写缓存: %@\n缓存路径: %@\n原因: %@\n\n%@",
        [NSDate date], (unsigned long)list.count,
        wrote ? @"成功" : (list.count ? @"失败" : @"跳过（读到 0 条，保留旧缓存）"),
        QPShortcutCachePath,
        gQPShortcutStatus ?: @"(无，说明读到了)",
        [self diagnosticsText]];
    [note writeToFile:QPShortcutDiagPath atomically:YES encoding:NSUTF8StringEncoding error:NULL];
}

/// 现场快照（只给人看，不写任何日志文件）。用户截一张图 = 一次完整现场：
/// 进程是谁、libsqlite3 在不在、目录能不能列、每个候选的 errno/sqlite rc、
/// 认到哪张表哪两列、偏好域里有哪些键。
+ (NSString *)diagnosticsText {
    NSMutableArray<NSString *> *lines = [NSMutableArray array];

    [lines addObject:@"【环境】"];
    [lines addObject:[NSString stringWithFormat:@"进程：%@", NSProcessInfo.processInfo.processName]];
    [lines addObject:[NSString stringWithFormat:@"libsqlite3：%@",
                      QPShortcutLoadSQLite() ? @"已加载" : @"加载失败"]];

    [lines addObject:@""];
    [lines addObject:@"【库目录】"];
    NSString *dir = @"/var/mobile/Library/Shortcuts";
    NSError *err = nil;
    NSArray<NSString *> *names = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:&err];
    if (names) {
        NSArray<NSString *> *sorted = [names sortedArrayUsingSelector:@selector(compare:)];
        if (sorted.count > 20) sorted = [sorted subarrayWithRange:NSMakeRange(0, 20)];
        [lines addObject:[NSString stringWithFormat:@"%@：可列，%lu 项", dir, (unsigned long)names.count]];
        [lines addObject:[NSString stringWithFormat:@"  %@", [sorted componentsJoinedByString:@", "]]];
    } else {
        [lines addObject:[NSString stringWithFormat:@"%@：不可列（%@）",
                          dir, err.localizedDescription ?: @"未知"]];
    }
    [lines addObject:[NSString stringWithFormat:@"  直接 open 该目录判断：%@",
                      QPShortcutErrnoText(QPShortcutOpenErrno(dir))]];

    [lines addObject:@""];
    [lines addObject:@"【候选库文件】"];
    for (NSString *p in QPShortcutDBPaths()) {
        int e = QPShortcutOpenErrno(p);
        NSMutableString *ln = [NSMutableString stringWithFormat:@"· %@：%@",
                               p.lastPathComponent, QPShortcutErrnoText(e)];
        if (e == 0 && QPOpenV2) {
            QPSQLite3 *db = NULL;
            int rc1 = QPOpenV2(p.UTF8String, &db, QPSQLiteOpenReadOnly, NULL);
            int rc2 = 0;
            if (rc1 != 0 || !db) {
                if (db && QPClose) { QPClose(db); db = NULL; }
                rc2 = QPOpenV2(p.UTF8String, &db, QPSQLiteOpenReadWrite, NULL);
            }
            [ln appendFormat:@"；sqlite 只读 rc=%d 读写 rc=%d", rc1, rc2];
            if (db) {
                NSDictionary *info = QPShortcutFindTable(db);
                if (info) {
                    [ln appendFormat:@"；认到表 %@ / 名字列 %@ / 标识列 %@",
                     info[@"table"], info[@"name"], info[@"id"]];
                    NSUInteger n = QPShortcutReadDB(p, NULL).count;
                    [ln appendFormat:@"；读出 %lu 条", (unsigned long)n];
                } else {
                    NSArray<NSString *> *tables =
                        QPShortcutQueryStrings(db, @"SELECT name FROM sqlite_master WHERE type='table'", 0);
                    NSArray<NSString *> *shown = tables.count > 24
                        ? [tables subarrayWithRange:NSMakeRange(0, 24)] : tables;
                    [ln appendFormat:@"；没认到表（共 %lu 张：%@）",
                     (unsigned long)tables.count, [shown componentsJoinedByString:@","]];
                }
                if (db && QPClose) QPClose(db);
            }
        }
        [lines addObject:ln];
    }

    [lines addObject:@""];
    [lines addObject:@"【结论】"];
    NSUInteger direct = [self shortcutsFromDatabase].count;
    NSString *why = direct ? @"读到了" : (gQPShortcutStatus.length ? gQPShortcutStatus : @"没有原因（异常）");
    [lines addObject:[NSString stringWithFormat:@"本进程直读库 %lu 条；%@", (unsigned long)direct, why]];

    [lines addObject:@""];
    [lines addObject:@"【共享缓存（设置 App 进程写）】"];
    [lines addObject:[NSString stringWithFormat:@"缓存：%@",
                      [self cacheNote] ?: @"还没有（打开一次设置 App 就会写）"]];
    NSUInteger cached = [self cachedShortcuts].count;

    // 设置 App 那侧的读数：这才是真正决定成败的一行。
    NSString *side = [NSString stringWithContentsOfFile:QPShortcutDiagPath
                                               encoding:NSUTF8StringEncoding
                                                  error:NULL];
    if (side.length) {
        NSArray<NSString *> *head = [[side componentsSeparatedByString:@"\n"] subarrayWithRange:
                                     NSMakeRange(0, MIN(6, [side componentsSeparatedByString:@"\n"].count))];
        [lines addObject:@"设置 App 侧记录（前几行）："];
        [lines addObject:[head componentsJoinedByString:@"\n"]];
    } else {
        [lines addObject:@"设置 App 侧记录：没有（还没打开过设置 App，或它也没权限）"];
    }
    [lines addObject:[NSString stringWithFormat:@"可用条数：缓存 %lu 条", (unsigned long)cached]];

    [lines addObject:@""];
    [lines addObject:@"【偏好域（备选数据源）】"];
    for (NSString *domain in @[@"com.apple.shortcuts", @"group.com.apple.shortcuts", @"com.apple.siri"]) {
        [lines addObject:[NSString stringWithFormat:@"%@ → %@", domain, QPShortcutPrefKeys(domain)]];
    }

    return [lines componentsJoinedByString:@"\n"];
}

+ (NSString *)resolvedNameForIdentifier:(NSString *)identifier fallback:(NSString *)fallback {
    if (!identifier.length) return fallback;
    for (QPShortcutItem *it in [self installedShortcuts]) {
        if ([it.identifier isEqualToString:identifier] && it.name.length) return it.name;
    }
    return fallback;
}

+ (NSArray<QPShortcutItem *> *)shortcutsFromPasteboard {
    NSString *text = [UIPasteboard generalPasteboard].string;
    if (!text.length) return @[];

    NSMutableArray<QPShortcutItem *> *out = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSArray<NSString *> *lines =
        [text componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];

    for (NSString *raw in lines) {
        NSString *name = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (!name.length) continue;
        if ([seen containsObject:name]) continue;     // 重复行只留一条
        [seen addObject:name];

        QPShortcutItem *it = [[QPShortcutItem alloc] init];
        it.name = name;
        it.identifier = @"";                          // 剪贴板里只有名字，没有 ID
        [out addObject:it];

        // 防手滑粘进一整篇文章：300 条已经远超任何人的快捷指令数量。
        if (out.count >= 300) break;
    }
    return out;
}

@end
