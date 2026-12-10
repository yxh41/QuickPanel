#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 就地执行快捷指令的结果。
///
/// 🔴 三态必须分清，因为调用方要靠它决定**要不要回落 URL scheme**：
///    - Unavailable ⇒ 这台系统上根本没有可用入口（不能怪名字，换名字也没用）
///    - Accepted    ⇒ 请求已交给后台 daemon（不等于跑成功了，但不跳 App）
///    - Failed      ⇒ 入口在，但这一次没构造起来
typedef NS_ENUM(NSInteger, QPShortcutRunResult) {
    QPShortcutRunResultUnavailable = 0,
    QPShortcutRunResultAccepted    = 1,
    QPShortcutRunResultFailed      = 2,
};

/// 在 SpringBoard 进程里**不跳 App** 地跑一条快捷指令。
///
/// 机制：VoiceShortcutClient.framework 的 runner 客户端（XPC → 后台 daemon），
/// 与「小组件/Spotlight/Siri 从系统层面跑快捷指令」是同一条路。
/// 公开的 `shortcuts://run-shortcut?name=` 之所以会先露出快捷指令 App，
/// 是因为那个 URL 必须由 App 自己去解析 —— 前摇发生在 App 内部，挡不住。
///
/// 约束：
/// - **一个类都不硬链接、一个头文件都不 import**：全部运行时按名字找。
///   SpringBoard 本来就会加载 VoiceShortcutClient（`WFSpringBoardWorkflowRunnerClient`
///   就是给它用的），所以多数情况下连 dlopen 都不需要。
/// - 每一步先 `respondsToSelector` 探测再发消息：不同 iOS 版本这条链的形态变过
///   （iOS 14 是 `initWithDescriptor:input:presentationMode:`，
///     iOS 16 是 `initWithDescriptor:runRequest:` + `initWithInput:presentationMode:`），
///   猜错一次就是 EXC_BAD_ACCESS —— v0.0.16 在 WFDatabase 上已经演过一次。
@interface QPShortcutRunner : NSObject

/// 这台系统上有没有可用的就地执行入口（探测结果，不发消息、无副作用）。
+ (BOOL)isAvailable;

/// 就地执行。name 优先，identifier 仅在看起来像 UUID 时才用（我们的库读出来的
/// 标识列不可信，见 QPShortcutCatalog 的注释）。
+ (QPShortcutRunResult)runShortcutNamed:(nullable NSString *)name
                             identifier:(nullable NSString *)identifier;

/// 给设置页诊断用：探测到哪些类/方法、上次走了哪条路。
/// 🔴 这是 UI 上的自检，不写日志文件 —— 失败要靠触觉和界面文字让人知道。
+ (NSString *)probeText;

/// 上次执行走的哪条路（nil 表示还没执行过）。
+ (nullable NSString *)lastRoute;

@end

NS_ASSUME_NONNULL_END
