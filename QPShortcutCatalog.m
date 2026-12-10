#import "QPShortcutCatalog.h"
#import <objc/message.h>
#import <objc/runtime.h>
#import <dlfcn.h>

@implementation QPShortcutItem
@end

#pragma mark - 运行期取值

/// 只按 key 读字符串。private 对象的字段形状会随 iOS 版本变，
/// 所以这里不声明任何 WorkflowKit 类，全部走 valueForKey: + @try。
static NSString *QPShortcutReadKey(id obj, NSString *key) {
    if (!obj || !key.length || ![obj respondsToSelector:@selector(valueForKey:)]) return nil;
    id v = nil;
    @try {
        v = [obj valueForKey:key];
    } @catch (id e) {
        return nil;
    }
    if ([v isKindOfClass:[NSString class]]) return (NSString *)v;
    if ([v isKindOfClass:[NSUUID class]]) return [(NSUUID *)v UUIDString];
    return nil;
}

static NSString *QPShortcutFirstKey(id obj, NSArray<NSString *> *keys) {
    for (NSString *k in keys) {
        NSString *v = QPShortcutReadKey(obj, k);
        if (v.length) return v;
    }
    return nil;
}

static NSArray *QPShortcutAsArray(id raw) {
    if ([raw isKindOfClass:[NSArray class]]) return (NSArray *)raw;
    if ([raw isKindOfClass:[NSSet class]]) return [(NSSet *)raw allObjects];
    // 某些版本返回的是 wrapper（原包里看到 WFObservableArrayResult），取它装的对象。
    for (NSString *k in @[ @"objects", @"allObjects", @"result", @"array" ]) {
        id v = QPShortcutReadKey(raw, k);
        if ([v isKindOfClass:[NSArray class]]) return (NSArray *)v;
        if ([v isKindOfClass:[NSSet class]]) return [(NSSet *)v allObjects];
    }
    return nil;
}

#pragma mark - WorkflowKit（只 dlopen，不链）

static BOOL QPShortcutLoadFramework(void) {
    static dispatch_once_t once;
    static BOOL ok = NO;
    dispatch_once(&once, ^{
        void *h = dlopen("/System/Library/PrivateFrameworks/WorkflowKit.framework/WorkflowKit", RTLD_LAZY);
        if (!h) h = dlopen("/System/Library/PrivateFrameworks/WorkflowKit.framework", RTLD_LAZY);
        if (h) dlopen("/System/Library/Frameworks/CoreData.framework/CoreData", RTLD_LAZY);
        ok = (h != NULL);
    });
    return ok;
}

/// 拿数据库实例。SpringBoard 里 `defaultDatabase` 常是 nil（WFInitializeProcess 没跑过），
/// 所以按 Apple Wiki 记的形状自己 init 一次 —— 用的还是系统同一个 store description，
/// 不是另起一个库。
static id QPShortcutDatabase(void) {
    Class cls = NSClassFromString(@"WFDatabase");
    if (!cls) return nil;
    SEL sel = NSSelectorFromString(@"defaultDatabase");
    if ([cls respondsToSelector:sel]) {
        id db = ((id (*)(Class, SEL))objc_msgSend)(cls, sel);
        if (db) return db;
    }

    SEL initSel = NSSelectorFromString(@"initWithStoreDescription:runMigrationsIfNecessary:useLockFile:error:");
    if (![cls instancesRespondToSelector:initSel]) return nil;
    id desc = nil;
    Class descCls = NSClassFromString(@"NSPersistentStoreDescription");
    SEL cfg = NSSelectorFromString(@"wf_shortcutsConfiguration");
    if ([descCls respondsToSelector:cfg]) {
        desc = ((id (*)(Class, SEL))objc_msgSend)(descCls, cfg);
    }
    NSError *err = nil;
    id db = ((id (*)(id, SEL, id, BOOL, BOOL, NSError **))objc_msgSend)(
        [cls alloc], initSel, desc, YES, YES, &err);
    return db;
}

static NSArray *QPShortcutRawList(id db) {
    if (!db) return nil;

    // 原包用的就是这个 selector（静态字符串可见）。
    SEL visible = NSSelectorFromString(@"visibleShortcutsWithError:");
    if ([db respondsToSelector:visible]) {
        NSError *err = nil;
        id raw = ((id (*)(id, SEL, NSError **))objc_msgSend)(db, visible, &err);
        NSArray *list = QPShortcutAsArray(raw);
        if (list) return list;
    }

    // iOS 14 运行时头文件里的名字，留作版本回落。
    for (NSString *name in @[ @"sortedVisibleWorkflowsByName", @"allShortcuts" ]) {
        SEL s = NSSelectorFromString(name);
        if (![db respondsToSelector:s]) continue;
        id raw = ((id (*)(id, SEL))objc_msgSend)(db, s);
        NSArray *list = QPShortcutAsArray(raw);
        if (list) return list;
    }
    return nil;
}

@implementation QPShortcutCatalog

+ (NSArray<QPShortcutItem *> *)installedShortcuts {
    NSMutableArray<QPShortcutItem *> *out = [NSMutableArray array];
    if (!QPShortcutLoadFramework()) return out;

    @try {
        NSArray *raw = QPShortcutRawList(QPShortcutDatabase());
        for (id obj in raw ?: @[]) {
            NSString *name = QPShortcutFirstKey(obj, @[ @"name", @"wfName", @"displayName", @"shortcutName" ]);
            NSString *ident = QPShortcutFirstKey(obj, @[ @"identifier", @"workflowID", @"storageIdentifier" ]);
            if (!name.length) name = ident;      // 没名字也别丢：至少能选一个稳定 ID
            if (!name.length) continue;
            QPShortcutItem *it = [[QPShortcutItem alloc] init];
            it.name = name;
            it.identifier = ident ?: @"";
            [out addObject:it];
        }
    } @catch (id e) {
        // 私有 API 变了就返回已经拿到的部分，绝不让设置页崩。
    }
    return out;
}

+ (NSString *)resolvedNameForIdentifier:(NSString *)identifier fallback:(NSString *)fallback {
    if (!identifier.length) return fallback;
    for (QPShortcutItem *it in [self installedShortcuts]) {
        if ([it.identifier isEqualToString:identifier] && it.name.length) return it.name;
    }
    return fallback;
}

@end
