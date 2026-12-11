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

// 上一次读库的结论（给设置页一句话说清病因）。不写任何日志文件，只在内存里留一句。
static NSString *gQPShortcutStatus = nil;

// 上一次「候选表与行数」清单。诊断页显示它 —— 表挑错时必须能看见真实表名和行数，
// 否则永远只能看到一句「没认到表」然后继续猜。
static NSString *gQPShortcutTableReport = nil;

/// 「删掉了还留在列表里」这一条的现场：哪些列像删除标记、按它们排掉了几行。
/// 只在库里读到东西时才写，诊断页把它念出来 —— 下次要改过滤条件，靠这句话，不靠猜列名。
static NSString *gQPShortcutFilterReport = nil;
/// 每个可疑列的逐列计数（一行一列）。上面那句是结论，这一段是证据。
static NSString *gQPShortcutFilterDetail = nil;

/// 表名打分：越大越可能是「用户的快捷指令」表。
/// 🔴 真机踩过：`ZAUTOSHORTCUTSPREFERENCES` 也含 SHORTCUT，但装的是自动化/受信任偏好，
///    里面没有用户快捷指令。只按「表名含 SHORTCUT」挑就会挑到它、然后报 0 条。
static NSInteger QPShortcutTableScore(NSString *table) {
    NSString *u = table.uppercaseString;
    if ([u hasPrefix:@"Z_PRIMARYKEY"] || [u hasPrefix:@"Z_METADATA"] ||
        [u hasPrefix:@"Z_MODELCACHE"]) return -1000;

    NSInteger score = 0;
    if ([u isEqualToString:@"ZSHORTCUT"] || [u isEqualToString:@"ZSHORTCUTREFERENCE"] ||
        [u isEqualToString:@"ZWFWORKFLOW"] || [u isEqualToString:@"ZWFWORKFLOWREFERENCE"]) {
        score += 100;                       // 默认值命名的表：最可能就是它
    }
    if ([u containsString:@"SHORTCUT"]) score += 50;
    if ([u containsString:@"WORKFLOW"]) score += 40;
    if (score == 0) return -1000;           // 跟捷径无关的表不参与

    if ([u containsString:@"AUTO"])       score -= 80;
    if ([u containsString:@"PREFERENCE"]) score -= 80;
    if ([u containsString:@"TRUSTED"])    score -= 80;
    if ([u containsString:@"RESOURCE"])   score -= 60;
    if ([u containsString:@"ACCESS"])     score -= 60;
    if ([u containsString:@"TOMBSTONE"])  score -= 60;
    // 文件夹表也有名字列，但列出文件夹只会让用户困惑 —— 排到参考表后面。
    if ([u containsString:@"COLLECTION"] || [u containsString:@"FOLDER"]) score -= 110;
    return score;
}

/// 名字列：先认精确名，再退到「含 NAME」。
/// 🔴 `ZAPPNAME` 也含 NAME，但语义是宿主 App 名 ⇒ 精确名必须排在包含匹配之前。
/// 这一列像不像「删除 / 移出库」的标记。
///
/// 🔴 用户报过：**删掉的快捷指令还留在列表里**。原来只认 `ZDELETED` / `ZTOMBSTONE` 两个名字，
///    列名对不上就等于**完全没过滤** —— 而「没过滤」和「过滤了但没命中」在界面上长得一样。
/// ⇒ 改成按语义认一批（DELET / TOMBSTON / TRASH / ARCHIV / REMOVED），
///    并且下面有闸门：如果这些列会把**所有行**都排掉，说明它们根本不是删除标记，放弃过滤。
static BOOL QPShortcutColumnLooksLikeDeletionFlag(NSString *col) {
    NSString *u = col.uppercaseString;
    // CoreData 的三件套跟业务无关，别误伤
    if ([u isEqualToString:@"Z_PK"] || [u isEqualToString:@"Z_ENT"] || [u isEqualToString:@"Z_OPT"]) {
        return NO;
    }
    for (NSString *k in @[@"DELET", @"TOMBSTON", @"TRASH", @"ARCHIV", @"REMOVED"]) {
        if ([u containsString:k]) return YES;
    }
    return NO;
}

/// 这些列「看着可疑」但不进过滤条件，只写进诊断：确认过再说，别先动结果。
static BOOL QPShortcutColumnWorthReporting(NSString *col) {
    if (QPShortcutColumnLooksLikeDeletionFlag(col)) return YES;
    NSString *u = col.uppercaseString;
    for (NSString *k in @[@"HIDDEN", @"VISIBLE", @"ORDER", @"SORTINDEX", @"USAGECOUNT", @"LASTMODIFIED"]) {
        if ([u containsString:k]) return YES;
    }
    return NO;
}

static NSUInteger QPShortcutCountRows(QPSQLite3 *db, NSString *sql) {
    NSArray<NSString *> *r = QPShortcutQueryStrings(db, sql, 0);
    return r.count ? (NSUInteger)[r.firstObject integerValue] : 0;
}

static NSString *QPShortcutPickNameColumn(NSArray<NSString *> *cols) {
    for (NSString *want in @[@"ZNAME", @"ZWFNAME", @"ZDISPLAYNAME", @"ZTITLE"]) {
        for (NSString *c in cols) {
            if ([c.uppercaseString isEqualToString:want]) return c;
        }
    }
    for (NSString *c in cols) {
        if ([c.uppercaseString containsString:@"NAME"]) return c;
    }
    return nil;
}

/// 这个字符串是不是 workflow identifier 的形状：8-4-4-4-12 的十六进制 UUID。
/// 🔴 执行层也用它当闸门：只有像 UUID 的值才敢塞给 runner 的按 ID 入口，
///    否则一律按名字跑（见 QPShortcutRunner）。
BOOL QPShortcutStringLooksLikeUUID(NSString *s) {
    if (s.length != 36) return NO;
    for (NSInteger i = 0; i < 36; i++) {
        unichar c = [s characterAtIndex:i];
        if (i == 8 || i == 13 || i == 18 || i == 23) {
            if (c != '-') return NO;
        } else if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F'))) {
            return NO;
        }
    }
    return YES;
}

/// 挑标识列：**按值挑，不按列名挑**。
///
/// 🔴 真机踩过（v0.0.21）：ZSHORTCUT 表里没有任何名字叫 ZIDENTIFIER/ZUUID 的列，
///    于是退到「含 IDENTIFIER」的包含匹配，选中了 `ZASSOCIATEDAPPDBUNDLEIDENTIFIER` ——
///    那列装的是**宿主 App 的 bundle id**（com.tencent.xin），不是 workflow UUID。
///    后果不是列表出错，而是「按 ID 反查名字」和「按 ID 执行」全都在拿一个假 ID 去查，
///    查不到还看不出是谁的错。
/// ⇒ 唯一可靠的判据是**值本身的长相**：抽样几行，像 UUID 才算。
static NSString *QPShortcutPickIDColumn(QPSQLite3 *db, NSString *table,
                                        NSArray<NSString *> *cols) {
    // ① 先排出候选顺序：精确名优先，但带 BUNDLE 语义的一律不要。
    NSMutableArray<NSString *> *ordered = [NSMutableArray array];
    for (NSString *want in @[@"ZIDENTIFIER", @"ZWFIDENTIFIER", @"ZUUID", @"ZWFUUID"]) {
        for (NSString *c in cols) {
            if ([c.uppercaseString isEqualToString:want] && ![ordered containsObject:c]) {
                [ordered addObject:c];
            }
        }
    }
    for (NSString *c in cols) {
        NSString *u = c.uppercaseString;
        if ([u containsString:@"BUNDLE"]) continue;      // 宿主 App 的 id，跟 workflow 无关
        if ([u containsString:@"IDENTIFIER"] || [u containsString:@"UUID"] ||
            [u containsString:@"WORKFLOWID"]) {
            if (![ordered containsObject:c]) [ordered addObject:c];
        }
    }

    // ② 用样本值确认。列名只是假设，值才是证据。
    for (NSString *c in ordered) {
        NSString *sql = [NSString stringWithFormat:
                         @"SELECT %@ FROM %@ WHERE %@ IS NOT NULL LIMIT 4",
                         QPShortcutQuoteIdent(c), QPShortcutQuoteIdent(table),
                         QPShortcutQuoteIdent(c)];
        for (NSString *sample in QPShortcutQueryStrings(db, sql, 0)) {
            if (QPShortcutStringLooksLikeUUID(sample)) return c;
        }
    }

    // ③ 整张表都没有 UUID：退回主键。它至少是一一对应的，
    //    反查名字还能用；但下游绝不能把它当 workflow ID（见 QPShortcutRunner 的闸门）。
    for (NSString *c in cols) {
        if ([c.uppercaseString isEqualToString:@"Z_PK"]) return c;
    }
    return nil;
}

/// 挑「最像用户快捷指令」的一张表：**按实际行数选**，不按表名猜。
/// 同时把每张候选表的行数写进 report —— 诊断页要能看见真实的表名与行数，
/// 而不是只看到一句「没认到表」。
static NSDictionary *QPShortcutPickTable(QPSQLite3 *db, NSString **report) {
    NSArray<NSString *> *tables =
        QPShortcutQueryStrings(db, @"SELECT name FROM sqlite_master WHERE type='table'", 0);
    NSMutableArray<NSString *> *cands = [NSMutableArray array];
    for (NSString *t in tables) {
        if (QPShortcutTableScore(t) > -1000) [cands addObject:t];
    }
    [cands sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        NSInteger sa = QPShortcutTableScore(a);
        NSInteger sb = QPShortcutTableScore(b);
        if (sa != sb) return sa > sb ? NSOrderedAscending : NSOrderedDescending;
        return [a compare:b];
    }];

    NSMutableString *rep = [NSMutableString string];
    NSDictionary *best = nil;

    for (NSString *table in cands) {
        NSString *pragma = [NSString stringWithFormat:@"PRAGMA table_info(%@)",
                            QPShortcutQuoteIdent(table)];
        NSArray<NSString *> *cols = QPShortcutQueryStrings(db, pragma, 1);
        NSString *nameCol = QPShortcutPickNameColumn(cols);
        NSString *idCol = QPShortcutPickIDColumn(db, table, cols);

        NSUInteger rows = 0;
        if (nameCol) {
            NSString *sql = [NSString stringWithFormat:@"SELECT %@ FROM %@",
                             QPShortcutQuoteIdent(nameCol), QPShortcutQuoteIdent(table)];
            rows = QPShortcutQueryStrings(db, sql, 0).count;
        }
        [rep appendFormat:@"  %@ [%@/%@] %lu 行\n",
         table, nameCol ?: @"-", idCol ?: @"-", (unsigned long)rows];

        // 有名字列、有标识列、而且**真有行**，才可能是用户的快捷指令表。
        if (rows > 0 && nameCol && idCol && !best) {
            best = @{ @"table": table, @"name": nameCol, @"id": idCol, @"cols": cols };
            // 选中这张表的**全部列名**必须出现在诊断页上：
            // 「workflow UUID 到底在不在这一列」只能靠真机的列清单确认，不能靠猜。
            [rep appendFormat:@"      ✓ 列：%@\n",
             [cols componentsJoinedByString:@", "]];
        }
    }
    if (report) *report = rep;
    return best;
}

static NSArray<QPShortcutItem *> *QPShortcutReadDB(NSString *path, NSString **reason) {
    NSMutableArray<QPShortcutItem *> *out = [NSMutableArray array];
    NSMutableSet<NSString *> *seenNames = [NSMutableSet set];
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
        NSString *report = nil;
        NSDictionary *info = QPShortcutPickTable(db, &report);
        if (report.length) gQPShortcutTableReport = report;

        if (!info) {
            // 🔴 这个 0 必须说清是哪一种：一张候选表都没有？还是候选表全为空？
            if (reason) {
                *reason = report.length
                    ? @"候选表里没有一张有行（每张表的行数见诊断页）"
                    : @"库里没有名字像快捷指令的表";
            }
            return out;
        }

        NSString *table = info[@"table"];
        NSString *nameCol = info[@"name"];
        NSString *idCol = info[@"id"];
        NSArray<NSString *> *cols = info[@"cols"];

        // ── 删除标记：先认列，再看数，最后才决定要不要按它排掉 ──────────────────
        NSString *qt = QPShortcutQuoteIdent(table);
        NSMutableArray<NSString *> *flagCols = [NSMutableArray array];
        for (NSString *c in cols) {
            if (QPShortcutColumnLooksLikeDeletionFlag(c)) [flagCols addObject:c];
        }

        NSUInteger totalRows =
            QPShortcutCountRows(db, [NSString stringWithFormat:@"SELECT COUNT(*) FROM %@", qt]);

        NSMutableArray<NSString *> *wheres = [NSMutableArray array];
        for (NSString *c in flagCols) {
            NSString *q = QPShortcutQuoteIdent(c);
            [wheres addObject:[NSString stringWithFormat:@"(%@ IS NULL OR %@ = 0)", q, q]];
        }
        NSString *whereSQL = wheres.count
            ? [@" WHERE " stringByAppendingString:[wheres componentsJoinedByString:@" AND "]]
            : @"";

        NSUInteger liveRows = totalRows;
        if (wheres.count) {
            liveRows = QPShortcutCountRows(db, [NSString stringWithFormat:
                                                @"SELECT COUNT(*) FROM %@%@", qt, whereSQL]);
        }

        // 🔴 闸门：如果把**所有行**都排掉了，说明这些列不是删除标记（或者语义反了）。
        //    这时候宁可把「删掉的几条」也显示出来，也不能交一个空列表 ——
        //    空列表长得像「这个功能坏了」，比多几条更糟。放弃过滤这件事要留痕。
        if (wheres.count && totalRows > 0 && liveRows == 0) {
            gQPShortcutFilterReport = [NSString stringWithFormat:
                @"标记列 %@ 会把全部 %lu 行都排掉 ⇒ 已放弃过滤（它们不是删除标记）",
                [flagCols componentsJoinedByString:@"/"], (unsigned long)totalRows];
            whereSQL = @"";
            liveRows = totalRows;
        } else if (wheres.count) {
            gQPShortcutFilterReport = [NSString stringWithFormat:
                @"%lu 行 − 标记 %@ 排掉 %lu 行 = %lu 条",
                (unsigned long)totalRows, [flagCols componentsJoinedByString:@"/"],
                (unsigned long)(totalRows - liveRows), (unsigned long)liveRows];
        } else {
            gQPShortcutFilterReport = [NSString stringWithFormat:
                @"表 %@ 里没有任何 DELET/TOMBSTON/TRASH/ARCHIV/REMOVED 列 ⇒ 删除状态不在这张表上",
                table];
        }

        // 逐列证据：每个可疑列有几行非零。诊断页的「删除标记」段就是这一段，
        // 下一次要改过滤条件只看这里，不用再猜列名。
        NSMutableString *detail = [NSMutableString string];
        [detail appendFormat:@"表 %@：%lu 行，过滤后 %lu 条\n", table,
         (unsigned long)totalRows, (unsigned long)liveRows];
        [detail appendFormat:@"  列：%@\n", [cols componentsJoinedByString:@", "]];
        for (NSString *c in cols) {
            if (!QPShortcutColumnWorthReporting(c)) continue;
            NSString *q = QPShortcutQuoteIdent(c);
            NSUInteger nz = QPShortcutCountRows(db, [NSString stringWithFormat:
                @"SELECT COUNT(*) FROM %@ WHERE %@ IS NOT NULL AND %@ <> 0", qt, q, q]);
            [detail appendFormat:@"  %@：非零 %lu 行%@\n", c, (unsigned long)nz,
             QPShortcutColumnLooksLikeDeletionFlag(c) ? @"（参与过滤）" : @"（只看，不参与过滤）"];
        }
        if (!detail.length) detail = nil;
        gQPShortcutFilterDetail = detail;

        NSString *sql = [NSString stringWithFormat:@"SELECT %@, %@ FROM %@%@ ORDER BY %@",
                         QPShortcutQuoteIdent(nameCol), QPShortcutQuoteIdent(idCol),
                         qt, whereSQL,
                         QPShortcutQuoteIdent(nameCol)];

        QPSQLiteStmt *st = NULL;
        if (QPPrepareV2 && QPPrepareV2(db, sql.UTF8String, -1, &st, NULL) == 0 && st) {
            while (QPStep(st) == QPSQLiteRow) {
                NSString *name = QPShortcutStmtText(st, 0);
                NSString *ident = QPShortcutStmtText(st, 1);
                if (!name.length) continue;
                // 同名只留一条：改名/同步残留会让同一个名字出现两行，而执行层本来就是
                // 「有 UUID 按 UUID 跑、没有就按名字跑」⇒ 同名两条对用户毫无意义，
                // 只会让选择器里出现两个一模一样、点哪个都一样的结果。
                if ([seenNames containsObject:name]) continue;
                [seenNames addObject:name];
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

@implementation QPShortcutCatalog

+ (BOOL)looksLikeWorkflowIdentifier:(NSString *)identifier {
    return QPShortcutStringLooksLikeUUID(identifier);
}

+ (NSArray<QPShortcutItem *> *)shortcutsFromDatabase {
    gQPShortcutStatus = nil;
    gQPShortcutFilterReport = nil;
    gQPShortcutFilterDetail = nil;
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

    // 🔴 顺序要求：先把诊断文本生成出来，它内部会**再读一次库**、把「删除标记」那段刷成最新；
    //    然后才拼头部。反过来就会把上一轮的过滤结论写进这一轮的文件。
    NSString *diag = [self diagnosticsText];

    NSString *note = [NSString stringWithFormat:
        @"刷新时间: %@\n读到条数: %lu\n写缓存: %@\n删除标记: %@\n缓存路径: %@\n原因: %@\n\n%@",
        [NSDate date], (unsigned long)list.count,
        wrote ? @"成功" : (list.count ? @"失败" : @"跳过（读到 0 条，保留旧缓存）"),
        gQPShortcutFilterReport ?: @"(无)",
        QPShortcutCachePath,
        gQPShortcutStatus ?: @"(无，说明读到了)",
        diag];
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
                NSString *report = nil;
                NSDictionary *info = QPShortcutPickTable(db, &report);
                if (info) {
                    [ln appendFormat:@"；选中表 %@ / 名字列 %@ / 标识列 %@",
                     info[@"table"], info[@"name"], info[@"id"]];
                    NSUInteger n = QPShortcutReadDB(p, NULL).count;
                    [ln appendFormat:@"；读出 %lu 条", (unsigned long)n];
                } else {
                    [ln appendFormat:@"；没有一张非空的快捷指令表（见下方候选表清单）"];
                }
                if (db && QPClose) QPClose(db);
            }
        }
        [lines addObject:ln];
    }

    [lines addObject:@""];
    [lines addObject:@"【候选表与行数】（挑表逻辑按行数选，不按表名猜）"];
    [lines addObject:gQPShortcutTableReport.length ? gQPShortcutTableReport
                                                  : @"  （本进程读不到库；设置 App 侧写的记录见下）"];

    [lines addObject:@""];
    [lines addObject:@"【删除标记】（「删掉了还在列表里」这一条看这里）"];
    [lines addObject:[NSString stringWithFormat:@"结论：%@",
                      gQPShortcutFilterReport ?: @"（本进程没读到库，所以没有这一段的现场）"]];
    if (gQPShortcutFilterDetail.length) {
        for (NSString *ln in [gQPShortcutFilterDetail componentsSeparatedByString:@"\n"]) {
            if (ln.length) [lines addObject:ln];
        }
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
    // 🔴 只取**固定前 6 行**（刷新时间 / 读到条数 / 写缓存 / 删除标记 / 缓存路径 / 原因）。
    //    取整份会让「这份文件里嵌上一份文件」随每次刷新不断变长；只取固定的摘要行 ⇒
    //    每次生成的文件大小恒定。**加头部行时这个数字要跟着改**，否则新加的那行看不见。
    NSString *side = [NSString stringWithContentsOfFile:QPShortcutDiagPath
                                               encoding:NSUTF8StringEncoding
                                                  error:NULL];
    if (side.length) {
        NSArray<NSString *> *sideLines = [side componentsSeparatedByString:@"\n"];
        NSArray<NSString *> *head = [sideLines subarrayWithRange:
                                     NSMakeRange(0, MIN(6, sideLines.count))];
        [lines addObject:@"设置 App 侧摘要："];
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

/// 给设置页的诊断页用：本进程现场 + **设置 App 侧的完整记录**。
/// 后者是决定成败的那半边（SpringBoard 永远读不到库，能不能出列表全看设置 App 那侧）。
+ (NSString *)uiDiagnosticsText {
    NSMutableString *s = [[self diagnosticsText] mutableCopy];
    [s appendString:@"\n\n===== 设置 App 侧完整记录 =====\n"];
    NSString *side = [NSString stringWithContentsOfFile:QPShortcutDiagPath
                                               encoding:NSUTF8StringEncoding
                                                  error:NULL];
    [s appendString:side.length ? side : @"（没有：还没打开过设置 App，或它也没权限）"];
    return s;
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
