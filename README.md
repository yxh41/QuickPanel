# QuickPanel

iOS 16 / roothide 快捷面板：从**底部 Home 条下拉**或**状态栏下拉**唤出可自定义的功能网格。

自研实现，不是任何现成插件的复刻包。设计参考了 Hello QuickPanel（`cn.zqbb.hello.quick.panel`）
暴露在二进制里的**产品结构**（触发器 / 面板窗口 / 功能网格 / 动作分发 / 图标目录），
行为与代码全部重写。

## 现状 · v0.0.1（第一个可装版本）

| 能力 | 状态 |
|---|---|
| 面板 UI（薄材质玻璃 + 圆角网格 + 升起动画） | ✅ |
| 触发：底部 Home 条下拉 | ✅（`SBGrabberTongue -_handlePullGesture:`，方向/距离不对则原样放行） |
| 触发：状态栏下拉 | ⚙️ 默认**不接管**（保持控制中心可用），配置里 `triggerStatusBar=true` 才抢 |
| 动作：打开 App / URL / 锁屏 / 手电筒 / 重启桌面（带确认） | ✅ |
| 配置：列数、最大高度比例、触发距离、按钮表 | ✅ 读 `/var/mobile/Library/QuickPanel/config.plist`，无文件走内置默认 |
| 首次安装自检 | ✅ 装完 respring 自动展开 3 秒（只跑一次，落 `.shown_once` 标记） |
| **Actra 集成**（把手势平台的动作指向本插件） | ✅ 插件 id `com.yxh41.quickpanel`，见下 |
| 设置页（PSListController / 图标选择 / 拖拽排序） | ⬜ 下一步 |
| 快捷指令（WorkflowKit）动作 | ⬜ 下一步 |
| 子菜单、横屏独立配置、上滑范围可视化调节 | ⬜ 下一步 |

## Actra 集成（由手势平台触发本插件）

接入的是 **Actra 插件动作 SDK**（`ActraPlugin.h`）：本插件向 Actra 注册一组「插件功能」，
用户在 **Actra → 动作 → 选择功能 → 插件功能 → 快捷面板** 里挑动作、绑手势/按键/事件，
之后就是 **Actra 的手势 ⇒ 触发 QuickPanel 的动作**。

> SDK 只提供「注册动作」这一个方向，没有「让外部执行 Actra 动作」的 API，
> 所以不存在反向接线。Actra 未安装时本插件照常独立工作（只留一行日志）。

注册的插件：`id = com.yxh41.quickpanel`，`title = 快捷面板`

| 动作 id | 名称 | 说明 |
|---|---|---|
| `panel.toggle` | 快捷面板 · 开/关 | 展开或收起 |
| `panel.show` | 快捷面板 · 展开 | 只展开 |
| `panel.hide` | 快捷面板 · 收起 | 只收起 |
| `button.<n>` | 面板第 n 个按钮的名字 | 执行该按钮绑定的动作（<n> 为 1 起的序号） |

要点：

- **可以只让 Actra 触发**：把 `config.plist` 里的 `triggerHomeBar` 设成 `false`，
  内建 Home 条下拉就不再接管（只留观测日志），触发完全交给 Actra 里绑的手势。
- **`respring` 类按钮不注册**。Actra 触发没有二次确认界面，把重启桌面挂到手势上＝一个误触就黑屏。
- 按钮动作 id 用**序号**而不是标题（标题可以随时改），按钮顺序变了 id 就跟着变 ——
  这时 Actra 里旧绑定会返回「不可用」，不会静默指到别的按钮。
- 一个 Actra 插件最多 64 个动作，超出的按钮不注册并在 `qp.log` 里写明。总数上限按 3 个通用动作 + 61 个按钮算。
- **零 Actra 符号依赖**：管理器用 `NSClassFromString(@"ActraPluginManager")`，
  协议一致性用 `class_addProtocol` + `NSProtocolFromString` 在运行期补
  （静态写 `<ActraActionProvider>` 会发出 `_OBJC_PROTOCOL_$_…` 数据引用，链接期就要解析）。
  `Makefile` 里也因此**不写** Actra 依赖，`control` 的 `Depends` 不含 `com.mlgm.actra`。

排查顺序（`qp.log`）：

1. `[actra] 未检测到 Actra ⇒ 跳过注册` ⇒ Actra 没装或没进 SpringBoard；
2. `[actra] sharedManager 返回 nil` ⇒ Actra 未就绪，等 ready 通知；反复出现就是版本不匹配；
3. `[actra] 注册失败 code=… 字段=…` ⇒ 定义哪一项不合法（字段路径直接指到 `actions[2].parameters[0]` 这种粒度）；
4. `[actra] 定义已生成：N 个动作` ⇒ 定义合法且已提交；N 与预期不符就查配置里的按钮数；
5. 触发后应有 `[actra] 执行 button.N（invocation=…）`，紧接着是 `[action] …` 那行。

## 配置文件

路径：`/var/mobile/Library/QuickPanel/config.plist`（不存在时用内置默认）

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>columns</key>            <integer>4</integer>      <!-- 2..8 -->
    <key>maxHeightPercent</key>   <real>0.45</real>         <!-- 0.2..0.9 -->
    <key>triggerDistance</key>    <real>70</real>           <!-- 下拉多少 pt 才触发 -->
    <key>triggerStatusBar</key>   <false/>                   <!-- 默认 false：留着控制中心的入口 -->
    <key>triggerHomeBar</key>     <true/>                    <!-- false = 内建下拉不再触发，全交给 Actra -->
    <key>selfTestOnce</key>       <true/>
    <key>buttons</key>
    <array>
        <dict>
            <key>title</key>   <string>手电筒</string>
            <key>symbol</key>  <string>flashlight.on.fill</string>
            <key>action</key>  <string>flashlight</string>
            <key>value</key>   <string></string>
        </dict>
    </array>
</dict>
</plist>
```

`action` 取值：`app`（value=bundleId）、`url`（value=URL）、`lock`、`flashlight`、`respring`。

## 诊断日志

`/var/mobile/Library/QuickPanel/qp.log`，**只追加不截断**：

- 每次进程启动一行 `===== QuickPanel session begin pid=… =====` 会话头
  （区分「两次运行」和「一次运行两份日志」）；
- `[class]` 行：每个目标类存在/缺失 —— **hook 装上 ≠ 有人走这条路**，这两件事分两行记；
- `[grabber]` / `[statusbar]` 行：命中时的位移、阈值、是否展开；
- `[observe]` 行：Home 条 reveal / 便携访问被系统调用的次数（只观测、不拦）。
  如果两个触发器一次没命中而这里有命中，说明「下拉」走的是另一条门 —— 那才是有判别力的证据。

## 构建

GitHub Actions（roothide Theos + iPhoneOS16.5 SDK，`macos-15`）：

```
make package FINALPACKAGE=1
```

产物发布到 `ci-deb` 分支。
