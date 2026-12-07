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
| 设置页（PSListController / 图标选择 / 拖拽排序） | ⬜ 下一步 |
| 快捷指令（WorkflowKit）动作 | ⬜ 下一步 |
| 子菜单、横屏独立配置、上滑范围可视化调节 | ⬜ 下一步 |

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
