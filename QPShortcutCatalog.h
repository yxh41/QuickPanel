#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 一个已安装的快捷指令。只读用于设置页选择器。
@interface QPShortcutItem : NSObject
@property (nonatomic, copy) NSString *name;        // 当前显示名（可改）
@property (nonatomic, copy) NSString *identifier;  // workflow identifier（相对稳定）
@end

/// 运行期只读枚举快捷指令。
///
/// 设计边界：
/// - 只读 Shortcuts 的 SQLite 库，不创建/持有 WorkflowKit 私有对象：
///   v0.0.16 在 SpringBoard 里调 WFDatabase 会 EXC_BAD_ACCESS（对象已释放）。
/// - 不链 sqlite3 / WorkflowKit：函数用 dlsym 取，SDK 不参与链接期解析。
/// - 不写日志：读不到就是读不到，界面直接显示“读不到”，不靠翻 qp.log。
/// - 只做枚举和「ID → 当前名字」解析；执行仍走公开 URL scheme。
@interface QPShortcutCatalog : NSObject
+ (NSArray<QPShortcutItem *> *)installedShortcuts;
/// 只读数据库（不走缓存）。SpringBoard 里必失败；设置 App 进程里才有权限。
+ (NSArray<QPShortcutItem *> *)shortcutsFromDatabase;
/// 读共享缓存（由设置 App 进程写入）。SpringBoard 读这个不受沙箱限制。
+ (NSArray<QPShortcutItem *> *)cachedShortcuts;
/// 缓存的一句话说明（"设置 App 于 3 分钟前刷新，12 条" / nil 表示还没有缓存）。
+ (nullable NSString *)cacheNote;
/// 在有权限的进程（设置 App）里调用：读库 + 落共享缓存 + 落一份诊断旁注。
/// 🔴 条数为 0 时**不覆盖**旧缓存 —— 一次不可信的读数不许毁掉上次好的结果。
+ (void)refreshSharedCache;
/// 上一次 `installedShortcuts` 没读到东西时的**一句话病因**（成功则为 nil）。
/// 界面直接显示它：读不到库有四种原因（库没装 / 没读权限 / 表结构不认 / 表里没行），
/// 分清是哪一种，比「读不到」三个字有用。
+ (nullable NSString *)lastStatus;
/// 现场快照（只显示在设置页，不写日志文件）：进程 / libsqlite3 / 目录能否列 /
/// 每个候选的 errno 与 sqlite rc / 认到的表与列 / 偏好域键名。
+ (NSString *)diagnosticsText;
/// 设置页诊断页用：本进程现场 + 设置 App 侧的完整记录（能不能出列表全看那半边）。
+ (NSString *)uiDiagnosticsText;
/// 从剪贴板读一批快捷指令名（每行一个）。
/// 🔴 为什么要有这条：SpringBoard 沙箱不允许读 `/var/mobile/Library/Shortcuts`（EPERM），
///    库这条路在该进程里走不通；剪贴板是系统允许跨 App 传数据的地方，所以用它当桥。
///    identifier 在剪贴板里拿不到 ⇒ 只能按名字跑。
+ (NSArray<QPShortcutItem *> *)shortcutsFromPasteboard;
+ (NSString *)resolvedNameForIdentifier:(NSString *)identifier fallback:(NSString *)fallback;

/// 这个字符串是不是 8-4-4-4-12 的十六进制 UUID。
///
/// 🔴 为什么这是对外接口而不是内部细节：**执行层要靠它当闸门**。
///    库里挑出来的「标识列」不可信（真机实测那张表的 `ZASSOCIATEDAPPDBUNDLEIDENTIFIER`
///    装的是宿主 App 的 bundle id），把 bundle id 塞给按 workflow ID 执行的私有入口，
///    结果是「找不到」——而错误现场看上去跟「指令被删了」一模一样。
///    ⇒ 只有值真像 UUID 才走按 ID 的路，否则一律按名字跑。
+ (BOOL)looksLikeWorkflowIdentifier:(nullable NSString *)identifier;
@end

NS_ASSUME_NONNULL_END
