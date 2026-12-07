# 原包解剖（Hello QuickPanel 1.5.0-3 arm64e）

只读观察记录。目的是**取产品结构当规格书**，不复刻它的代码。

包来源：`https://rootless.002599.xyz/rootless/cn.zqbb.hello.quick.panel_1.5.0-3_iphoneos-arm64e.deb`
sha256 `ce10e5da8c9e95e5ee526f74c3892f7a585350712412c73af0b22a030552fa9c`（与源索引一致）。
`Depends: mobilesubstrate, preferenceloader`；注入 `com.apple.springboard` + `com.apple.Preferences`。

## 载荷

| 路径 | 说明 |
|---|---|
| `Library/MobileSubstrate/DynamicLibraries/HelloQS.dylib` | 15,349,248 B，主体 |
| `Library/PreferenceBundles/HQPPrefs.bundle/HQPPrefs` | 8,424,624 B，设置页（`NSPrincipalClass=HQPRootListController`） |
| `Library/PreferenceBundles/HQPPrefs.bundle/ShortcutSymbolCategories.plist` | 5 个分类的 SF Symbol 清单（glyph 编号 + 中文名） |
| `usr/libexec/HelloQPCellular` | 69,344 B 辅助可执行文件 |

## 混淆真相（据实测，不据报告）

| 层 | 事实 | 影响 |
|---|---|---|
| Mach-O 加密 | `LC_ENCRYPTION_INFO` 不存在，`cryptid=0` | 不挡静态分析 |
| 符号表 | `LC_SYMTAB` 存在，744 条，但字符串表被破坏 ⇒ 名字是乱码 | 等于没有符号 |
| `__DATA.__data`（2.98 MB） | 整体密文，可打印串只有 53 段且是噪声 | 系统类名、偏好键在里面 |
| `__objc_classname`（715 B） | **明文** | 42 个自有类名直接读出来 |
| `__objc_methname`（25,957 B） | 1234 条，其中约 173 条被改成随机大写串 | 系统 selector 保持明文，自有方法名被混淆 |
| `__cstring` | 明文 | 偏好键、通知名、Swift 类型名 |
| `__TEXT.__hqpseal`（0x120 B） | 4 组「偏移 + 长度 + SHA256」记录 | 代码段封印（日志另述，不涉及） |

## 自有类（42 个，`__objc_classname` 明文）

面板：`HQPPanelController` `HQPPanelManager` `HQPFunctionGridView` `HQPFunctionCell`
`HQPFunctionGridLayout` `HQPFunctionConfirmationView`（Swift，`_TtC7HelloQS…`）

窗口：`HQPFunctionWindow`（ivar `bottomWindow` / `statusBarWindow`）、`HQPSingleActionHintWindow`、
`HQPUpwardRangeHintWindow`

触摸：`HQPNativeGestureRouter` `HQPNativeTouchAdmission` `HQPNativeTouchDeliveryPolicy`
`HQPNativeTerminalTouch` `HQPNativeInteraction`（ivar 里有 `touchRadius` `touchHistory`
`touchLifecycleTimer` `delaysTouchesBegan/Ended` `cancelsTouchesInView`）

动作：`HQPActionDispatcher` `HQPActionContext` `HQPActionButtonPressState` `HQPFunctionExecutor`
`HQPOperationFailurePresenter` `HQPCustomPhrasePresenter`

目录：`HQPAppShortcutCatalog` `HQPIconCatalog` `HQPShortcutCatalog` `HQPShortcutLibrary`
`HQPTimerSoundCatalog` `HQPSystemTimer` `HQPHapticFeedback`

触发器/系统：`HQPReachabilityTracking` `HQPHomeBarTapObserver` `HQPLockScreenAccess`

配置/授权：`HQPButtonConfiguration` `HQPConfigurationManager` `HQPECCValidator`（ECDSA 验签）

## 系统 hook 面（明文 selector 里读到的）

- 底部守门员：`SBGrabberTongue -_handlePullGesture:`
- 状态栏下拉：`SBControlCenterController -_handleStatusBarPullDownGesture:`
- Home 手势：`SBHomeGestureInteraction -_handleGestureRecognizer:`、`-_handleClickAndDragHomeGesture:`
  （**后一个报告表里没有**）、`SBFluidSwitcherGestureManager -_handleDeckSwitcherPanGesture:`
- 便携访问：`SBReachabilityManager -_activateReachability:`、`SBReachabilitySettings.systemWideSwipeDownHeight`
- 锁屏：`SBCoverSheetSlidingViewController -_handleDismissGesture:`
- 手势注册：`SBSystemGestureManager -addGestureRecognizer:withType:`
- 四条 pan/edge-pan 类的 `touchesBegan/Moved/Ended/Cancelled` 全替换（自己接管触摸序列）

它们还自己实现了 `_reachabilityStartHeight:forGesture:`、`_reachabilityParameters:forGesture:` ——
说明「便携访问高度」是重算的，不是读系统值。

## 设置页（58 个类名 = 功能清单）

| 控制器 | 对着的功能 |
|---|---|
| `HQPTriggersListController` / `TriggerSettings` / `TriggerOrientation` | 触发器列表、参数、横竖屏独立 |
| `HQPBottomUpSettingsController` + `HQPUpwardRangeView` | 上滑范围可视化调节 |
| `HQPButtonsListController` / `ActionButtonList` / `ItemEditor` | 按钮列表、编辑 |
| `HQPPickerFunctionController` / `PickerShortcutController` | 选「功能」/ 选「快捷指令」 |
| `HQPIconPickerController` / `AppIconPicker` / `ShortcutIconPicker` / `ShortcutSymbolPickerView` | 图标来源：SF Symbol（分类表）/ App 图标 / 快捷指令图标 |
| `HQPTimerTonePickerController` | 计时结束提示音 |
| `HQPCustomJumpsController` | 自定义跳转（URL） |
| `HQPCustomNotificationsController` | 自定义通知文案 |
| `HQPWindowLayoutController` | 列数 / 最大高度百分比 |
| `HQPHapticSettingsController` | 触觉反馈 |
| `HQPSubmenuListController` / `HQPBatchPicker` | 子菜单、批量选择 |
| `HQPLockScreenAccess` | 锁屏是否可用 |
| `HQPListDragCoordinator` | 列表拖拽排序 |
| `HQPApplicationCatalog` / `HQPApplicationIconProvider` | 已装 App 枚举与图标 |

明文 selector 里还看到相册选图（`PHPickerViewControllerDelegate` + `CGImage` +
`base64EncodedStringWithOptions:`）与 `paletteGradient` —— 支持用照片当图标、支持渐变色板。

## 结论

产品 = **触发器驱动的功能网格面板**，面板是独立 UIWindow（两条：底部 / 状态栏），
按钮绑定「打开 App / 快捷指令 / 系统动作 / 自定义跳转 / 自定义通知」，
带方向、上滑范围、列数、最大高度、图标来源、触觉、锁屏开关的配置，外加授权验签。

我们自己的实现（本仓库）吃这套结构，不碰它的代码、不碰它的验签。
