#import <UIKit/UIKit.h>
#import "QPConfig.h"

NS_ASSUME_NONNULL_BEGIN

/// 面板从哪一侧长出来。同时决定**排布方向**：
///   - top / bottom ⇒ 横排（宽卡片，用 `columns`）
///   - left / right ⇒ 竖排（窄卡片，用 `sideColumns`）
typedef NS_ENUM(NSInteger, QPAnchor) {
    QPAnchorAuto = -1,     // 不指定：交给配置（anchorMode），配置也是 auto 就落到 bottom
    QPAnchorBottom = 0,    // Home 条那一侧
    QPAnchorTop,           // 状态栏那一侧
    QPAnchorLeft,          // 左侧（音量键在这一侧）
    QPAnchorRight,
};

/// 面板的唯一入口。触发器只调它，不自己造窗口 ——
/// 两处各造一个窗口 = 两套状态，迟早出现「关了还在 / 开了没显示」。
@interface QPQuickPanel : NSObject
+ (instancetype)shared;
@property (nonatomic, readonly, getter=isOpen) BOOL open;

/// 返回 YES 表示面板确实展示出来了（窗口拿到了）。
/// 返回 NO 说明窗口都没建起来 —— 这种情况必须留日志，否则表现出来就是「点了没反应」。
- (BOOL)show;

/// 刚从顶部锚点弹出后的短时抑制窗口：状态栏下拉有两条 recognizer
/// （statusBarPull / indirectStatusBarPull），只拦其中一条，控制中心照样从另一条弹出来。
/// 🔴 闸门用「刚从 top 弹出」这个事实，不用 triggerStatusBar 配置开关：
///    Actra 单干时那个开关是关的，拿配置当闸门会把 Actra 触发的那条路漏掉。
+ (BOOL)isSuppressingControlCenter;

/// 从指定侧弹出。传 `QPAnchorAuto` 等于走配置里的默认位置。
- (void)hide;

/// 等面板窗口**真的从屏幕上消失**（`finishHiding` 落定）之后再做一件事；本来就已经不可见 ⇒ 立即做。
/// 0.1.37：给「发通知前必须让画面干净」的动作（触发冻结截图的通知名）用 —— 旧路在点下后 +0.05s
/// 就发通知，而收起动画要 0.22s，冻结到的是卡片还半透明、正在退场的中间帧。
/// 收起到一半又被重新展开时，挂着的回调就地放行（不会留到下一次收起才跑）。
- (void)afterHidden:(void (^)(void))block;
- (BOOL)toggle;

/// 从指定侧弹出（`QPAnchorAuto` = 按配置）。
- (BOOL)showFrom:(QPAnchor)anchor;

/// 弹出并**直接进音量面板**（Actra 的 `panel.volume`、以及按钮动作 `volume` 走这条）。
///
/// 🔴 不让调用方写成「先 showFrom 再进音量层」：那会播两次动画
///    （先按网格尺寸弹出来，再长高成音量面板的尺寸），中间那一帧看得出来。
///    面板还没开时，音量模式在**弹出动画之前**就设好，卡片一出来就是最终尺寸。
- (BOOL)showVolume;

/// 开/关切换，并指定**从哪一侧**开（音量键走这条：上下键落在左右两侧）。
/// 🔴 必须有这个单一出口：调用方自己去读 isOpen 再决定 show/hide，等于把
///    「展开中/收起中」这两个中间态各实现一遍 —— 动画期间连按两下就会两套状态打架。
- (BOOL)toggleFrom:(QPAnchor)anchor;
@end

#pragma mark - 面板外触摸（给 `-[UIWindow sendEvent:]` 钩子用）

// 🔴🔴 `.xm` 是按 **Objective-C++** 编的，`.m` 是按 C 编的：同一个 C 函数在两边
//    符号名不同（C++ 会 mangling），链接期表现是
//      "QPHandleOutsideTouch(UIEvent*)", referenced from: _logos_method$…$sendEvent$(…)
//      NOTE: found '_QPHandleOutsideTouch' in QPPanel.m.o, declaration possibly missing 'extern "C"'
//    ⇒ **任何要在 Tweak.xm 里调的头文件 C 函数，一律套 extern "C"**（QPConfig.h 的 QPLog 就是先例）。
#ifdef __cplusplus
extern "C" {
#endif

/// 面板现在开着吗。**热路径专用**：一个 C 函数 + 一个布尔，不走消息。
BOOL QPIsPanelOpen(void);

/// 面板窗口现在**真的还在屏幕上**吗（`_window.hidden == NO`）。
///
/// 🔴 与 `QPIsPanelOpen()` **不是一回事**，别拿它替代：
///    `QPIsPanelOpen()` 读的 `gQPPanelOpen` 在 `hide` **一开始**就翻 NO，
///    而窗口要等退场动画跑完、`finishHiding` 里才真正 `hidden = YES`。
///    「发 URL 必须等面板消失」这条判据只能看窗口，看布尔会早发几百毫秒。
BOOL QPIsPanelWindowVisible(void);

/// 这个窗口是面板自己的窗口吗。
BOOL QPIsPanelWindow(id window);

/// 面板外来了触摸：收起面板，并**吞掉这一串触摸**。
/// 返回 YES = 这串触摸已被处理，调用方**不要**再把事件交下去（否则会顺带点到桌面图标）。
///
/// `window` = 收到这批事件的窗口（就是 `sendEvent:` 的 `self`）。它用来排除
/// **键盘 / 文本效果层**这类「不属于我们这个窗口、但属于这次交互」的窗口 ——
/// 键盘是独立窗口，只按「不是面板窗口」判断的话，一点键盘就会被当成点面板外。
///
/// 🔴 为什么只能在「窗口事件层」知道面板外有人点：
///    v0.0.25 之后面板窗口**只占卡片矩形**（窗口盖住的地方就是死区，`pointInside:` 救不回来），
///    所以面板外的触摸**根本不进我们的窗口**。想看别人窗口上的触摸，只能挂 `sendEvent:`。
/// 🔴 代价（必须承认）：前台是**别的 App** 时，面板外的触摸由那个 App 进程接收，
///    SpringBoard 收不到 ⇒ 那种场景下点外面仍然不收起。主页 / 锁屏 / 应用切换器
///    这些跑到 SpringBoard 自己的界面都正常。
BOOL QPHandleOutsideTouch(UIEvent *event, id window);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
