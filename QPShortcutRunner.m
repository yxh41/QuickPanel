#import "QPShortcutRunner.h"
#import "QPShortcutCatalog.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <UIKit/UIKit.h>

#pragma mark - 消息发送强转

// 🔴 每个转发的签名必须与真机头文件逐参数对齐。抄自 iOS 16 的
//    VoiceShortcutClient.framework 运行时头文件（qingralf/iOS16-Runtime-Headers）：
//      WFWorkflowRunRequest          -initWithInput:presentationMode:        (id, unsigned long long)
//      WFWorkflowRunnerClient        -initWithDescriptor:runRequest:         (id, id)
//      WFWorkflowDatabaseRunDescriptor -initWithName: / -initWithIdentifier:name:
//    iOS 14 那版是 -initWithDescriptor:input:presentationMode:，第三参同样是整数。
//    参数类型写错不会报编译错，只会 SIGSEGV —— 所以这里全部按探测结果分派。
typedef id   (*QPIdMsg1)(id, SEL, id);
typedef id   (*QPIdMsg2)(id, SEL, id, id);
typedef id   (*QPIdMsg2U64)(id, SEL, id, unsigned long long);
// 🔴 三参 + 整数：iOS 14 的 -initWithDescriptor:input:presentationMode: 是这个形状。
//    少声明一个参数不会报「签名不对」，只会报 "too many arguments to function call" ——
//    v0.0.22 第一次 CI 就栽在这里（编译期才发现，好在是编译期）。
typedef id   (*QPIdMsg3U64)(id, SEL, id, id, unsigned long long);
typedef void (*QPVoidMsg)(id, SEL);
typedef void (*QPVoidMsg1)(id, SEL, id);

#pragma mark - 状态

static void      *gQPVoiceShortcutHandle = NULL;
static BOOL       gQPVoiceShortcutTried  = NO;

// 🔴 必须持有 client：runner 一被释放，XPC 请求就等于被取消（类里自带 retainedSelf 也是这个道理）。
static id         gQPLiveClient   = nil;
static id         gQPLiveObserver = nil;

static NSString  *gQPLastRoute   = nil;
static NSString  *gQPLastOutcome = nil;

#pragma mark - 失败反馈

/// 用户明确要求「不要加探针日志」。所以「没跑起来」这件事要**当场让人感觉到**，
/// 而不是留一条日志等人来翻。与 QPAction.m 里的 QPFailFeedback 同一套触觉。
static void QPRunnerFailFeedback(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UINotificationFeedbackGenerator *fb = [[UINotificationFeedbackGenerator alloc] init];
        [fb notificationOccurred:UINotificationFeedbackTypeError];
    });
}

#pragma mark - runner 的 delegate

/// 只为回答一个问题：这条指令到底跑成了没有。
/// 方法名不是猜的 —— iOS 16 的 WFSpringBoardWorkflowRunnerClient 自己就实现了这个协议方法：
///   -workflowRunnerClient:didFinishRunningWorkflowWithOutput:error:cancelled:
@interface QPWorkflowRunnerObserver : NSObject
@end

@implementation QPWorkflowRunnerObserver

- (void)workflowRunnerClient:(id)client
  didFinishRunningWorkflowWithOutput:(id)output
                               error:(id)error
                           cancelled:(BOOL)cancelled {
    NSString *outcome = cancelled ? @"被取消（指令自己停的）"
                      : (error ? @"后台执行报错" : @"已完成");
    gQPLastOutcome = outcome;
    if (error && !cancelled) QPRunnerFailFeedback();
}

@end

#pragma mark -

@implementation QPShortcutRunner

#pragma mark 按名字找类

/// 先按名字直接找（SpringBoard 多数情况下已经加载了 VoiceShortcutClient），
/// 找不到才 dlopen。dlopen 只做一次，失败也记住 —— 不能每按一次按钮都去试一遍。
static Class QPSRFindClass(NSString *name) {
    Class cls = NSClassFromString(name);
    if (cls) return cls;

    if (!gQPVoiceShortcutTried) {
        gQPVoiceShortcutTried = YES;
        gQPVoiceShortcutHandle = dlopen(
            "/System/Library/PrivateFrameworks/VoiceShortcutClient.framework/VoiceShortcutClient",
            RTLD_LAZY);
    }
    return NSClassFromString(name);
}

static BOOL QPSRHasMethod(Class cls, NSString *selName) {
    if (!cls) return NO;
    return class_getInstanceMethod(cls, NSSelectorFromString(selName)) != NULL;
}

#pragma mark 探测

+ (BOOL)isAvailable {
    Class cli = QPSRFindClass(@"WFWorkflowRunnerClient");
    if (!QPSRHasMethod(cli, @"start")) return NO;
    // 主路（iOS 16）：descriptor + runRequest 两个对象喂进去
    if (QPSRHasMethod(cli, @"initWithDescriptor:runRequest:")) return YES;
    // 次路（iOS 14）：runRequest 自带 descriptor
    Class req = QPSRFindClass(@"WFWorkflowRunRequest");
    if (QPSRHasMethod(req, @"initWithDescriptor:input:presentationMode:")) return YES;
    // 末路：SpringBoard 专用子类按 workflow identifier 直接跑
    Class sb = QPSRFindClass(@"WFSpringBoardWorkflowRunnerClient");
    if (QPSRHasMethod(sb, @"initWithWorkflowIdentifier:")) return YES;
    return NO;
}

/// 本进程是不是设置 App。
///
/// 🔴 这一条决定了诊断页**能说什么、不能说什么**：执行发生在 SpringBoard 进程，
///    而下面的 route/outcome 都是 static 变量 —— 它们**不跨进程**。
///    在设置 App 里把「上次路径」打成「还没执行过」，就是拿一个恒为假的读数当结论
///    （探针死了还在报事实）。所以那一行在 Preferences 进程里干脆不出现。
static BOOL QPSRInPreferencesProcess(void) {
    static BOOL inPrefs = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        inPrefs = [[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.apple.Preferences"];
    });
    return inPrefs;
}

+ (NSString *)probeText {
    NSMutableArray<NSString *> *lines = [NSMutableArray array];

    // VoiceShortcutClient 是否已在本进程里
    BOOL loaded = NSClassFromString(@"WFWorkflowRunnerClient") != nil;
    if (loaded) {
        [lines addObject:@"VoiceShortcutClient：已在本进程里（不需要 dlopen）"];
    } else {
        Class probe = QPSRFindClass(@"WFWorkflowRunnerClient");
        if (probe) {
            [lines addObject:@"VoiceShortcutClient：不预先加载，dlopen 之后找到了类"];
        } else {
            [lines addObject:[NSString stringWithFormat:@"VoiceShortcutClient：dlopen %@",
                              gQPVoiceShortcutHandle ? @"成功但没找到类" : @"失败"]];
        }
    }

    void (^dump)(NSString *, NSArray<NSString *> *) =
        ^(NSString *clsName, NSArray<NSString *> *sels) {
        Class c = QPSRFindClass(clsName);
        if (!c) { [lines addObject:[NSString stringWithFormat:@"%@：类不存在", clsName]]; return; }
        NSMutableArray<NSString *> *have = [NSMutableArray array];
        for (NSString *s in sels) {
            if (QPSRHasMethod(c, s)) [have addObject:s];
        }
        if (have.count == sels.count) {
            [lines addObject:[NSString stringWithFormat:@"%@：齐全", clsName]];
        } else if (have.count) {
            [lines addObject:[NSString stringWithFormat:@"%@：只有 %@", clsName,
                              [have componentsJoinedByString:@", "]]];
        } else {
            [lines addObject:[NSString stringWithFormat:@"%@：一个都没有", clsName]];
        }
    };

    dump(@"WFWorkflowRunnerClient", @[@"start", @"initWithDescriptor:runRequest:"]);
    dump(@"WFWorkflowRunRequest", @[@"initWithInput:presentationMode:",
                                    @"initWithDescriptor:input:presentationMode:"]);
    dump(@"WFWorkflowDatabaseRunDescriptor", @[@"initWithName:",
                                               @"initWithIdentifier:name:"]);
    dump(@"WFSpringBoardWorkflowRunnerClient", @[@"initWithWorkflowIdentifier:", @"start"]);

    [lines addObject:@""];
    [lines addObject:[NSString stringWithFormat:@"结论：%@", [self isAvailable] ? @"可以就地执行" : @"没有可用入口"]];
    if (QPSRInPreferencesProcess()) {
        // 说清楚这个结论的边界：它只证明**本进程**找得到入口。
        // 真正执行的是 SpringBoard；只要 dlopen 没失败，两边看到的是同一份 framework。
        [lines addObject:(gQPVoiceShortcutHandle
            ? @"说明：（设置 App 进程探测）已 dlopen 成功，SpringBoard 侧应为同一结果"
            : @"说明：（设置 App 进程探测）SpringBoard 可能已自带该 framework，故执行仍有可能可用")];
        [lines addObject:@"执行记录只存在于 SpringBoard 进程，设置页看不到（想知道就点一次快捷指令按钮）"];
    } else {
        [lines addObject:[NSString stringWithFormat:@"上次路径：%@", gQPLastRoute ?: @"还没执行过"]];
        if (gQPLastOutcome) {
            [lines addObject:[NSString stringWithFormat:@"上次结果：%@", gQPLastOutcome]];
        }
    }
    return [lines componentsJoinedByString:@"\n"];
}

+ (NSString *)lastRoute {
    return gQPLastRoute;
}

#pragma mark 执行

+ (QPShortcutRunResult)runShortcutNamed:(NSString *)name
                             identifier:(NSString *)identifier {
    if (!name.length && !identifier.length) {
        gQPLastRoute = @"名字和 ID 都没有";
        return QPShortcutRunResultFailed;
    }

    // 库读出来的「标识列」不可信（可能是宿主 App 的 bundle id），
    // 只有真像 UUID 才拿来用，否则一律按名字跑。
    BOOL idUsable = [QPShortcutCatalog looksLikeWorkflowIdentifier:identifier];

    Class cliCls  = QPSRFindClass(@"WFWorkflowRunnerClient");
    Class descCls = QPSRFindClass(@"WFWorkflowDatabaseRunDescriptor");
    Class reqCls  = QPSRFindClass(@"WFWorkflowRunRequest");

    if (!QPSRHasMethod(cliCls, @"start")) {
        gQPLastRoute = @"没有 WFWorkflowRunnerClient";
        return QPShortcutRunResultUnavailable;
    }

    @try {
        // ── 主路：iOS 16 形态 ──────────────────────────────────────────
        //   desc  = -initWithName:             （按名字查库，不依赖我们挑的 ID 列）
        //   req   = -initWithInput:nil presentationMode:0   ← 0 = 不要界面，这是「不跳 App」的关键
        //   cli   = -initWithDescriptor:req runRequest:req
        //   [cli start]  → XPC 给后台 daemon
        if (descCls && reqCls &&
            QPSRHasMethod(cliCls, @"initWithDescriptor:runRequest:") &&
            QPSRHasMethod(reqCls, @"initWithInput:presentationMode:")) {

            SEL descInit = nil;
            if (idUsable && QPSRHasMethod(descCls, @"initWithIdentifier:name:")) {
                descInit = NSSelectorFromString(@"initWithIdentifier:name:");
            } else if (QPSRHasMethod(descCls, @"initWithName:")) {
                descInit = NSSelectorFromString(@"initWithName:");
            }
            if (!descInit) {
                gQPLastRoute = @"descriptor 没有按名字/ID 的构造方法";
                return QPShortcutRunResultUnavailable;
            }

            // 🔴 单参/双参必须分开调：给单参方法多塞一个寄存器在 arm64 上"通常"没事，
            //    但那是 UB，不是保证 —— 这里宁可多写四行。
            id desc = nil;
            if (descInit == NSSelectorFromString(@"initWithIdentifier:name:")) {
                desc = ((QPIdMsg2)objc_msgSend)([descCls alloc], descInit, identifier, name);
            } else {
                desc = ((QPIdMsg1)objc_msgSend)([descCls alloc], descInit, name);
            }
            if (!desc) {
                gQPLastRoute = @"descriptor 造不出来";
                return QPShortcutRunResultFailed;
            }

            id req = ((QPIdMsg2U64)objc_msgSend)([reqCls alloc],
                        NSSelectorFromString(@"initWithInput:presentationMode:"), nil, 0ULL);
            if (!req) {
                gQPLastRoute = @"runRequest 造不出来";
                return QPShortcutRunResultFailed;
            }
            // 只是归因标签：出问题时能在系统侧看出这条请求是谁发的。
            if (QPSRHasMethod(reqCls, @"setRunSource:")) {
                ((QPVoidMsg1)objc_msgSend)(req, NSSelectorFromString(@"setRunSource:"), @"QuickPanel");
            }

            id cli = ((QPIdMsg2)objc_msgSend)([cliCls alloc],
                        NSSelectorFromString(@"initWithDescriptor:runRequest:"), desc, req);
            if (!cli) {
                gQPLastRoute = @"runner client 造不出来";
                return QPShortcutRunResultFailed;
            }

            QPWorkflowRunnerObserver *obs = [[QPWorkflowRunnerObserver alloc] init];
            gQPLiveObserver = obs;
            if (QPSRHasMethod(cliCls, @"setDelegate:")) {
                ((QPVoidMsg1)objc_msgSend)(cli, NSSelectorFromString(@"setDelegate:"), obs);
            }
            gQPLiveClient = cli;      // 保活到回调
            gQPLastOutcome = @"已交给后台，等结果";

            ((QPVoidMsg)objc_msgSend)(cli, NSSelectorFromString(@"start"));
            gQPLastRoute = @"就地执行（不跳 App）";
            return QPShortcutRunResultAccepted;
        }

        // ── 次路：iOS 14 形态（descriptor 挂在 runRequest 上）────────────
        if (descCls && reqCls &&
            QPSRHasMethod(cliCls, @"initWithRunRequest:") &&
            QPSRHasMethod(reqCls, @"initWithDescriptor:input:presentationMode:")) {

            SEL descInit = NSSelectorFromString(@"initWithName:");
            if (!QPSRHasMethod(descCls, @"initWithName:")) descInit = nil;
            if (!descInit) {
                gQPLastRoute = @"descriptor 没有 initWithName:";
                return QPShortcutRunResultUnavailable;
            }
            id desc = ((QPIdMsg1)objc_msgSend)([descCls alloc], descInit, name);
            id req  = ((QPIdMsg3U64)objc_msgSend)([reqCls alloc],
                        NSSelectorFromString(@"initWithDescriptor:input:presentationMode:"),
                        desc, nil, 0ULL);
            if (req) {
                id cli = ((QPIdMsg1)objc_msgSend)([cliCls alloc],
                            NSSelectorFromString(@"initWithRunRequest:"), req);
                if (cli) {
                    gQPLiveClient = cli;
                    gQPLastOutcome = @"已交给后台，等结果";
                    ((QPVoidMsg)objc_msgSend)(cli, NSSelectorFromString(@"start"));
                    gQPLastRoute = @"就地执行（不跳 App，旧形态）";
                    return QPShortcutRunResultAccepted;
                }
            }
            gQPLastRoute = @"旧形态构造失败";
            return QPShortcutRunResultFailed;
        }

        // ── 末路：SpringBoard 专用 runner，按 workflow identifier ────────
        //   这条只有拿到真 UUID 才敢用；拿到 bundle id 去打它只会报「找不到」。
        Class sbCls = QPSRFindClass(@"WFSpringBoardWorkflowRunnerClient");
        if (idUsable && QPSRHasMethod(sbCls, @"initWithWorkflowIdentifier:")) {
            id cli = ((QPIdMsg1)objc_msgSend)([sbCls alloc],
                        NSSelectorFromString(@"initWithWorkflowIdentifier:"), identifier);
            if (cli) {
                gQPLiveClient = cli;
                gQPLastOutcome = @"已交给后台，等结果";
                ((QPVoidMsg)objc_msgSend)(cli, NSSelectorFromString(@"start"));
                gQPLastRoute = @"就地执行（按 workflow ID）";
                return QPShortcutRunResultAccepted;
            }
        }

        gQPLastRoute = @"runner 类在，但没有可用的构造方法";
        return QPShortcutRunResultUnavailable;
    } @catch (id e) {
        // 拦得住 ObjC 异常（拦不住 SIGSEGV），但能拦住的就别让它带崩 SpringBoard。
        gQPLastRoute = @"构造时抛异常（已拦住）";
        return QPShortcutRunResultFailed;
    }
}

@end
