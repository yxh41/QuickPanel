#import "QPShortcutCatalog.h"
#import <dlfcn.h>
#import <string.h>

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

// 上一次读库的结论（给设置页一句话说清病因）。不带任何日志，只在内存里留一句。
// ⚠️ 放在 @implementation **外面**：写在里面 clang 也认，但容易被后来的人当成实例状态。
static NSString *gQPShortcutStatus = nil;

@implementation QPShortcutCatalog

+ (NSArray<QPShortcutItem *> *)installedShortcuts {
    gQPShortcutStatus = nil;
    if (!QPShortcutLoadSQLite()) {
        gQPShortcutStatus = @"libsqlite3 加载失败";
        return @[];
    }

    NSArray<NSString *> *paths = QPShortcutDBPaths();
    NSMutableArray<NSString *> *reasons = [NSMutableArray array];
    BOOL existed = NO;

    for (NSString *path in paths) {
        if (![[NSFileManager defaultManager] fileExistsAtPath:path]) continue;
        existed = YES;
        NSString *reason = nil;
        NSArray<QPShortcutItem *> *list = QPShortcutReadDB(path, &reason);
        if (list.count) return list;
        if (reason.length) [reasons addObject:reason];
    }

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

+ (NSString *)resolvedNameForIdentifier:(NSString *)identifier fallback:(NSString *)fallback {
    if (!identifier.length) return fallback;
    for (QPShortcutItem *it in [self installedShortcuts]) {
        if ([it.identifier isEqualToString:identifier] && it.name.length) return it.name;
    }
    return fallback;
}

@end
