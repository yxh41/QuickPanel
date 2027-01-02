# QuickPanel

iOS 16 / roothide 快捷面板：从**底部 Home 条下拉**或**状态栏下拉**唤出可自定义的功能网格。

自研实现，不是任何现成插件的复刻包。设计参考了 Hello QuickPanel（`cn.zqbb.hello.quick.panel`）
暴露在二进制里的**产品结构**（触发器 / 面板窗口 / 功能网格 / 动作分发 / 图标目录），
行为与代码全部重写。

## 跟 Slip（轻窗）联动：`Slip 设置` / `Slip 浮窗` / `Slip 右上悬挂` / `Slip 换上分屏`（v0.1.65 ~ v0.1.67）

四个按钮都走**同一条 Darwin 通知通道**（`action = notify`，`value` 就是通知名），
不在 QuickPanel 里跨进程调 Slip 的任何类 —— 两个插件都在 SpringBoard 里，但靠通知解耦，
谁更新都不影响另一个：

| 按钮 | 通知名 | Slip 侧做什么 |
|---|---|---|
| `Slip 设置` | `com.yxh41.slip.settings` | `[[SLAppSettings shared] show]` 打开设置页 |
| `Slip 浮窗` | `com.yxh41.slip.floatFrontmost` | 自己取 `SLFrontmostAppBundleId()`，把它 `openOrFocusBundleId:` 成浮窗 |
| `Slip 右上悬挂` | `com.yxh41.slip.dockTopRightFrontmost` | 取 `SLFrontmostAppBundleId()`，`openFullscreenAppAsSmallWindow:dockedTopRight:YES` 直接挂右上角 |
| `Slip 换上分屏` | `com.yxh41.slip.replaceTopSplit` | 分屏会话中弹 App 选择弹窗，选中后原地替换上分屏 App（下分屏、比例、换位状态都不变） |

`Slip 浮窗` / `Slip 右上悬挂` 为什么值里不带 bundleID：**当前全屏的 App 只有 SpringBoard 才知道**。
通知名是死的、目标是活的 —— 由 Slip 用 `SBMainWorkspace.frontmostApplication` 现取，
所以同一格按钮在任何 App 上都对。Slip 侧还会打一行 `[notify] floatFrontmost 前台=<bundleID>` /
`[notify] dockTopRightFrontmost 前台=<bundleID>`，排错时看这行就知道通知有没有送到、取到的是谁。

四个按钮都是**模板**，在「添加按钮」里直接选，不用手填通知名。

## 「打开 App」的图标就是那个 App 自己的图标（v0.0.31）

以前配一个「打开 App」的按钮还得自己去图标页挑一个 SF Symbol —— 挑近了叫「像相机」，
挑不准就是个通用方块。系统本来就有那张图，没有必要让用户猜。

现在：**`action = app` 且 `symbol` 为空 ⇒ 用那个 bundleId 的 App 图标**。

### 优先顺序只有一条

| 情况 | 显示 |
|---|---|
| `symbol` 非空 | 用它（用户在图标页手选过，就是他的选择，不许替他改） |
| `symbol` 为空 + 能取到 App 图标 | **App 自己的彩色图标** |
| `symbol` 为空 + 取不到 | 退回符号兜底 / 首字母（见下），并照实说取不到 |

图标页第一行是「自动 · 用 App 自己的图标」—— 它把符号字段清空。
没有这一行，用户手选过一次之后就**永远回不到自动**了。
「打开 App」类的模板（相机 / 计算器 / 自定义 App）的 symbol 也一并清空，
所以新添加的按钮一落地就是真实图标。

### 取图标：五条候选 + 两条 proxy 来源 + 签名校验，不赌单条

私有入口在哪个系统版本上消失、参数被改成什么样，没法断言。所以写五条，逐条试：

1. `UIImage +_applicationIconImageForBundleIdentifier:format:scale:` —— 一条就给出「已带圆角、尺寸正确」的图；
2. `LSApplicationProxy -iconForInterfaceStyle:` —— 直接给 UIImage（iOS 13+）；
3. `LSApplicationProxy -iconDataForVariant:` —— 给的是图片数据，自己 `imageWithData:`；
4. `LSApplicationProxy -iconDataForVariant:withOptions:` —— 同上，另一个形状；
5. **直接读 `.app` 里的 `AppIcon*.png`**（按 60x60 / @3x 打分挑一张）。

第 5 条一个私有图标 API 都不用，只要 `-[LSApplicationProxy bundleURL]` —— 那是个普通属性，
而「打开 App」本来就靠 LaunchServices，所以这条路的前提一定成立。系统把图标服务整套换掉时，
它是最后一个还站得住的候选（代价：可能只有 60x60 的平铺图，纯 `Assets.car` 的新 App 里没有 png）。

**proxy 也有两条来源**，顺序有依据（不是随手排的）：

1. `+[LSApplicationProxy applicationProxyForIdentifier:]` —— Apple Wiki 记录的**现代**形状；
   那份文档里 LSApplicationProxy 只剩 `localizedName` / `bundleURL` / `containerURL` 这些属性，
   一个 icon 方法都没有 —— 这本身就是「图标不在 proxy 上」的一条旁证；
2. `[LSApplicationWorkspace defaultWorkspace] -applicationForBundleIdentifier:` —— **旧**形状，
   新系统上被删掉完全可能。

`format` 和 `variant` 这种**整数枚举**会试几个取值（`10/2/0/1`、`2/1/0/3`）：
参数形状已经过签名门，换取值是有界枚举，不是"再猜一遍形状"。
`format:10` 是社区片段里实际取到微信图标用的值（老的写法是 2）。

**发消息之前先看签名**（`method_getTypeEncoding` 压成「只留类型字符」再比对）：

```objc
// 例：@24@0:8i16 ⇒ "@@:i"；@40@0:8@"NSString"16i24d32 ⇒ "@@:@id"
if (sig.length != 4 || ![sig hasPrefix:@"@@:"] || !QPIsIntegerCode([sig characterAtIndex:3])) return NO;
```

🔴 为什么要这么麻烦：**猜错参数形状的代价不是异常，是 SIGSEGV** —— `@try` 兜不住，
SpringBoard 当场没了。所以判得死板一点：形状不认识就当这条路不存在，宁可不取图标。
`@try/@catch` 只兜「LaunchServices 抛异常」这一类，兜不了崩溃，两者不能互相替代。

### 全都不通时，先让日志说清是哪一环断的（v0.0.32）

v0.0.31 装到真机上，`com.apple.camera` / `com.apple.calculator` 这种**确定存在**的系统 App
也报「取不到」，那就不是 bundleId 的问题，而是这四条私有入口本身。

所以现在失败路径上多打两行**结构化现场**（每个 bundleId 每个进程一次）：

```
[icon] 取不到 App 图标 com.apple.camera（五条路都不通 ⇒ 退回符号/首字母）
[icon] 诊断 com.apple.camera | UIImage.icon=无 | WS=有 dw=@@: | app=@@:@ | proxy=LSApplicationProxy | ISIcon=有
[icon] 诊断 com.apple.camera 类里带 icon 的方法：LSApplicationProxy.iconForInterfaceStyle:(@@:q) …
```

- 每一环都打「在不在 + 方法形状」，缺哪一环一眼可见；
- 最后一行是**该类里所有名字带 icon 的方法**（含最多两层父类）。这是唯一能一锤定音的东西：
  与其继续猜下一个方法名，不如让设备把真实名字念出来。
- 🔴 诊断件自己也要过签名门。主路径**因为形状不对才跳过**它，诊断再硬调一次，
  等于把跳过的那次崩溃补上 —— 诊断件不许自己成为崩溃源。
- 🔴 全类遍历必须「只点名一个类 + 关键字过滤 + 条数上限」：notifybox 0.2.3 在 constructor 里
  遍历所有类，当场崩过。

### 取不到时说什么

- 面板格子：退回符号；符号也没有 ⇒ 显示标题首字母（和以前一致）。
- 设置页列表：退回 `app.fill`。**不许留一个空徽章** —— 空徽章看起来像页面坏了。
- 编辑页「图标」行：三种状态各一句话，不能混成一句 ——
  `手动：xxx` / `自动 · 用 App 自己的图标` / `自动取不到：这个 App 的值对吗？`。
  最后那句是给「bundleId 抄错了」这种情况的，用户看到它才知道该去查哪。
- 每个 bundleId 每个进程只写一行日志：分清是「没走进这条路」还是「走到了但取不到」。

### 两个实现细节

- **缓存连"取不到"一起存**（`NSNull` 占位）：不然列表每刷新一次就再试四条私有路径一遍。
- **彩色原图不能被染色**。App 图标套上模板色就是一块单色剪影，所以取到时一律
  `imageWithRenderingMode:AlwaysOriginal`，徽章底色同时清空、图标铺满 30pt（圆角跟着徽章走）。
  符号图反过来：它是模板渲染，必须走淡底 + 同色字形那一套。**两种渲染不能混进同一个字段。**

## 点面板外面就收起（v0.0.35）

> **v0.1.08 起这是设置项**：设置 → 音量 → 「点面板外收起」，默认开。
> 关掉时 `QPHandleOutsideTouch` 在**置吞标记和 hide 之前**就 `return NO`，
> 那一下照常落到下面的界面 —— 也就是「面板不会因为点外面被关，点到什么就正常点什么」。
> 早退必须在吞之前：只跳过 hide 却仍然吞，会变成「没关面板、也没点到图标」的半残开关。

### 为什么不能给自己的窗口加手势

v0.0.25 之后面板窗口**只占卡片矩形**（窗口盖住的地方就是死区，真机已证，`pointInside:`
救不回来）。也就是说**面板外的触摸根本不进我们的窗口** —— 在自己窗口上加
`tap` 手势、加透明遮罩、加 `hitTest:` 一律收不到。

想在「面板外」知道有人点了，只能看**别人的窗口**。

### 挂在哪

`-[UIWindow sendEvent:]`：SpringBoard 进程里每一个窗口的每一批触摸都过这里。

判定不做坐标换算，只问一句「**这个窗口是不是面板自己的窗口**」：

- 事件走的是我们的窗口 ⇒ 按在卡片里 ⇒ 原样放行；
- 走的是任何别的窗口（桌面 / 状态栏 / 锁屏 / 应用切换器）⇒ 按在面板外 ⇒ 收起。

🔴 坐标换算在这里是**不可靠**的：`sendEvent:` 阶段触摸还没被 hit-test 分配到窗口，
`touch.window` 可能还是 nil，「相对哪个窗口算坐标」这个问题没有答案。
而「窗口是谁」这个事实在事件到达时就已经确定了，恰好够用。

### 🔴 键盘不是「面板外」——它是独立窗口（v0.0.37 修）

真机症状：长按面板 → 进设置页 → 改名称 → 键盘一弹 → **点一下键盘，面板就没了**，
键盘还留在屏幕上；之后**再叫面板，一叫就只弹键盘**，点键盘又退。

三处都得补，缺一个都还是坏的：

1. **键盘窗口不算「面板外」。** iOS 的键盘是**独立窗口**（`UIRemoteKeyboardWindow`，
   内容由单独的键盘进程渲染），它既不是我们的面板窗口、又比面板窗口层级高 ⇒
   在「不是面板窗口就是面板外」的规则下，点键盘 = 点面板外。
   同类还有 `UITextEffectsWindow`（放大镜 / 编辑菜单 / 自动填充）。
2. **收起时结束编辑**（`[_window endEditing:YES]`）。键盘窗口不会跟着面板窗口隐藏而消失，
   不结束编辑就会留下「面板没了、键盘杵在那儿」的孤儿键盘，下次一叫面板就只剩它。
3. **展开前收掉上次残留的设置页**（`dismissViewControllerAnimated:NO`）。
   `_menuPath` 每次展开都清空（回根层），设置页这条 modal 也得一起清 ——
   否则展开后直接停在设置页，想改的那行还在、键盘又弹出来。

🔴 **一般化**：「不是我的窗口」**不等于**「面板外面」。面板开着的时候，会冒出
**不属于我们这个窗口、但属于这次交互**的窗口（键盘最典型）。判断「外面」必须带一份
不受我们控制的窗口名单，不能只用「不是我的窗口」反推。
真机上一旦出现「点某个东西就收起」，第一反应就该是「那个东西是不是另一个窗口」。

### 🔴 第一版写错的地方：只认窗口、不看相位 ⇒ 弹出来立刻收（v0.0.36 修）

v0.0.35 的第一版判定只有一句「这个窗口不是面板窗口 ⇒ 面板外」。真机症状是
**面板弹出来就立刻收回**，拉都拉不住。

原因：**把面板拉出来的那根手指还没抬起**。触摸的路由在按下那一刻就定给了桌面窗口，
所以面板一展开，那根手指剩下的 `Moved` / `Ended` 继续打在**桌面窗口**上 ——
在「只认窗口」的判定下，这些后续事件长着「点面板外」的样子，于是同一帧里
自己把刚弹出来的面板关掉了。下拉、状态栏下拉、任何「手指还按着就展开」的入口都必现。

修法是加一条**相位**条件：只有这一批事件里出现 `UITouchPhaseBegan` 才算点面板外面。
手指是在面板出现**之前**按下的，它的后续事件永远不再发 `Began`；
真正点面板外的手指一定会发一个新的 `Began`。

🔴 这一类错的形状值得记住：**「事件来自哪个窗口」只能回答「在哪」，不能回答「什么时候开始的」。**
判断「这是不是一个新的动作」必须看事件自己的相位/身份，不能靠接收方的身份反推。

### 吞掉这一串触摸

面板外那一下只负责**关掉面板**，不顺带点到底下的东西 ⇒ 从按下到所有手指抬起，
这一串事件整个吞掉（不调 `%orig`）。

🔴 **不能「吞了 Began 就把后面放行」**：底下的图标收到 `TouchesEnded` 却没收到
`TouchesBegan`，最容易的表现是「点桌面偶尔莫名打开一个 App」。复位条件只有一个：
**这批事件里所有触摸都是 Ended/Cancelled**。另外 `show` 里会无脑清一次标记 ——
万一某条异常路径（系统取消触摸、面板在手指还按着时就收起）让它残留，
不清的话下一轮第一下会被白吞、还不收起。

### 状态只有一份

`gQPPanelOpen` 是唯一真相，`-[QPQuickPanel isOpen]` 也读它。
分两份（实例变量一份、热路径静态一份）就会在动画中途出现两种说法：钩子以为还开着、
面板以为已经关了 ⇒ 于是「点外面没反应」或者「点卡片里反而关了」。
代价是**全进程只能有一个面板**；以后要开第二个面板，这里必须改回实例变量。

### 🔴 已知边界（这一版没解决）

**前台是别的 App 时，点面板外面仍然不收起。** 那种情况下触摸由那个 App 进程接收，
SpringBoard 的 `sendEvent:` 根本不会被调用。主页 / 锁屏 / 应用切换器这些跑在
SpringBoard 自己的界面里都正常。

要连 App 前台也管，只能退到 HID 层做全局事件过滤（Activator 那一路），
那是另一个量级的改动 —— 没确认「真的会盖在 App 上用」之前不做。

### 热路径开销

`sendEvent:` 上先做一次指针比较（`self != 面板窗口`），再进 C 函数做两个布尔判断，
**全程不发消息给单例**。面板关着的时候连 `UIEvent` 都不碰。

## App 图标的圆角：同一个图标在设置页是圆的、在面板上是方的（v0.0.34）

v0.0.33 之后图标能取到了，但面板上全是**直角方块**，设置页里同一个图标却是圆角。

### 原因在图片本身

bundle 里的 `AppIcon*.png` 是**直角方图** —— iOS 的圆角不是画在图里的，是 SpringBoard 渲染时
用遮罩加上去的。所以「直接读 `.app` 里的 png」这条兜底拿回来的原图天生就是方的。

设置页看起来是圆的，不是因为它的图圆，而是因为那个 30pt 徽章本来就有
`cornerRadius` + `clipsToBounds`，顺手把铺满的图标裁圆了。面板上的 `iconView` 是个裸
`UIImageView`，没有任何遮罩 ⇒ 原样显示成方块。

**两个地方显示的是同一张图，只是一个被裁过、一个没裁。**

### 修法：圆角只认一处来源

- `QPAppIconCornerRadius(side)`：比例 **30pt ↔ 8pt**，和设置页徽章同一个数。
  设置页徽章半径改成调这个函数，不再写 `8.0` 字面量 —— 两处写两个魔数，改比例那天必然一个圆一个方。
- 面板 `configureWithButton:` 里给 `iconView` 设 `cornerRadius` + `clipsToBounds`，
  并且 `cornerCurve = kCACornerCurveContinuous`（iOS 图标是连续曲率的 squircle，不是正圆角）。
- 格子尺寸用 `QPCellIconSide` 一个常量（布局和圆角都用它），不再到处写 `30`。
- 想更贴近系统图标（半径约边长 22.4%，比现在的 26.7% 紧一点）⇒ 只改 `QPAppIcon.m` 里
  `QPAppIconCornerRatio` 一处，两个显示端一起跟上。

### 两个不能省的判断

- 🔴 **只给 App 图标切圆角，符号图不切**。SF Symbol 是带透明底的字形，套遮罩只会白加一层图层。
- 🔴 **「这张图是不是 App 图标」由解析器回答**，不在调用点另写
  `symbol.length == 0 && action == "app"`。那是第二份优先级判定，一旦和解析器不同源就会出现
  「按 App 图标去切圆角、实际画的是符号」—— 真实情形是符号名手滑写错，这一格其实回落到 App 图标了。
  所以解析入口拆成 `QPResolvedButtonIconEx(b, pt, &isAppIcon)`，旧函数是它的无 out 参数包装。
- 🔴 **格子是复用的**：符号格 → App 格很常见，所以 `clipsToBounds` / `cornerRadius` 每次都要重设，
  不能只在「是 App 图标」时设一次（那样切过一次的格子在显示符号时还留着旧遮罩）。

## 设置页统一了长相（v0.0.30）

设置页原来每一行都是裸文字：标题 + 一行灰色副标题，靠 `UITableViewCellStyleSubtitle`
撑起来。信息是全的，但整页看起来像一张表格 —— 分不出「外观」和「触发」有什么区别，
按钮列表里也看不出某个格子配的是哪个图标。

现在所有行只有**一种长相**：左边一个 30pt 圆角徽章（淡色底 + 同色字形），右边标题 + 副标题。

| 分组 | 徽章颜色 | 徽章内容 |
|---|---|---|
| 外观 | 蓝 | 列数 / 高度 / 手势 / 位置，各一个形状 |
| 弹出动画 | 紫 | 稳=○ 弹=↕ 回弹两下=波形 不动=— |
| 触发 | 橙 | 下拉 / 闪电 / 喇叭 |
| 横屏 | 青 | 与竖屏同一套形状，颜色区分场景 |
| 按钮 | **跟着动作走** | **按钮自己的图标**（列表和面板长得一样） |

几条不能省的：

1. **行样式只有一个出口**。`QPMakeCell(...)` 是所有行的唯一构造点，`QPSettingCell` 是唯一长相。
   两个旧的构造器（`subtitleCellWithTitle:detail:` / `disclosureCellWithTitle:detail:`）**整个删掉了** ——
   留着就一定会有人在新代码里顺手用，然后页面里出现两种行高。
2. **行高只给两个常量**，64（标题+副标题）/ 52（只有一行字），`heightForRowAtIndexPath:` 里挑一个。
   不做按字数的行高计算：中英混排（`app · com.apple.camera`）按字数估宽差得很远，
   估不准的结果是「文字被切掉一半」，而这种事在模拟器上换台机型才看得见。
3. **图标名一律走候选列表**。`systemImageNamed:` 对不认识的名字只返回 `nil`（不崩），
   界面上的表现是「一个空徽章」，看起来像页面坏了；所以每个位置给 2~3 个候选逐个试，
   最后再兜一个 `circle.fill` —— 宁可图标不精准，也不要空白。
4. **写标题要走 `cellTitle`，不能写 `textLabel`**。这一条是这类改造最容易埋的雷：
   自带的 `textLabel` 被隐藏了但还能写，拖动时长滑块时数字会**悄悄不再更新**，
   而且不报错、不崩、日志里什么也看不见。
5. **大标题只在根页面**。`prefersLargeTitles` 挂在设置页的导航栏上，子页面自动是 inline 标题，
   和系统「设置」的层级感一致。

### 候选符号要在运行期筛一遍（v0.0.40）

现象：**「选图标」里有两行只有文字、没有图标**。

原因：那份候选清单是**写死的**，而「这个符号在当前系统上存不存在」由设备决定。
`systemImageNamed:` 对没有的名字返回 `nil` ⇒ 徽章留空 ⇒ 那一行只剩符号名字。

原来代码顶上那句注释是「只在 iOS 16 上确认存在的名字」——**这是假的自证**：我们从来没在设备上
逐个验过。注释写着一件没做过的事，比没写注释更误导（谁看到这句都不会再去筛）。

三条改动：

1. **`QPIconNamesUsable()` 在运行期筛**：用**不带配置**的 `systemImageNamed:` 判断存在性
   （带 pointSize/weight 的配置是给渲染用的，拿它当「有没有」的判据会多一层跟本事无关的变量）。
   取不到的直接从列表里剔除 —— 它既画不出来也用不了，留着只会让人以为「这行坏了」。
   筛掉的名字打一行日志（每进程一次），下次有人说「少了几个图标」就能对上号。
2. 🔴 **行号 → 名字必须用同一份清单**。`numberOfRows` / `cellForRow` / `didSelectRow` 三处
   只要有一处还用未筛的那份，少一个符号就会让**整列错位一格** —— 点「wifi」结果配上「bluetooth」，
   而且界面上完全看不出来（打勾的行和名字行差了一格，用户只会觉得「选错了」）。
3. **`QPSymbolFirst` 加一个看得见的兜底**（`circle.dashed`）：传了候选却一个都取不到时
   （手改 plist 写错名字、系统升级后符号没了），给个虚线圆，而不是空徽章。
   ⛔ 但传**空数组仍然返回 `nil`** —— 那才是「这一行本来就是纯文字」的正规表达（`QPMakeCell(nil, …)`），
   两者不能混成一个。

## 子菜单是在卡片里换一级（v0.0.27）

以前点「子菜单」会弹一个 `UIAlertController`，把子项列成一行行文字。两个毛病：
子项**只有文字没有图标**，跟面板的格子完全不是一套东西；而且 alert 会把窗口顶成全屏
（见上一章的 modal 规则），关掉还得再把窗口收回来。

现在改成**同一张卡片里换一级**：同样的图标格子，顶部多一条 `‹ 返回` + 当前这一级的名字，
卡片高度按新的格子数平滑变过去。

### 三条必须有

1. **返回入口不做成格子**。格子是用户自己配的、位置还要参与 Actra 的 `button.N` 序号，
   往里塞一个「返回」会打乱他的布局。所以返回条是卡片里唯一的非格子控件，只在子层级占高度。
2. **换级前必须先让窗口铺满**。稳态窗口贴着卡片（上一章），卡片改高度=窗口尺寸对不上 ⇒
   新卡片会被裁掉一截。所以换级 = 铺满 → 换数据 → 动画变形 → `layoutPanel` 归一 → 收回卡片大小。
3. **数据和布局只认一个出口**。`displayedButtons`（根层 or 当前子菜单）是数据源、点击、
   高度三处**共同**的读取点；`cardRectInWindow` 是布局唯一的坐标来源，动画块里也调
   `layoutCardSubviews`，这样动画收尾调 `layoutPanel` 时不会跳一下。

每次面板展开（以及从设置页返回）都会**回到根层** —— 上次在子菜单里关掉、这次一拉还停在第 2 层，
看起来就像「按钮少了一半」。

### 返回条长什么样（v0.0.38）

原来是一条 `‹ 返回` 文字按钮贴着左边的标题，底下一条通栏细线 —— 三者连成一行，
看着像「一行标签」，不像一个可以点的返回键。

现在：

- **返回键 = 30pt 圆**（`chevron.left` 13pt semibold，底色 0.5 白 / 0.14 透明度，
  和格子同一套底 —— 颜色写死就会在浅色壁纸上没边），按下缩到 0.9、底色加深，抬起回弹。
- **标题居中**：15pt semibold，长名字先缩到 0.8 再截断（截断比缩成一团字清楚）。
- **分隔线内缩 + 真发丝线**（`1/scale`）：通栏 1pt 线在大圆角卡片里像被切断，内缩之后才像分隔。
- 返回条高度 38 → **44**：圆键上下各留 7pt 呼吸位，挤在 38 里会贴到卡片边。
- 只有图标没有文字 ⇒ 补 `accessibilityLabel`/`accessibilityHint`（**只改念什么，不碰外观**）。

两个布局上的判断值得记住：

- 🔴 **居中 = 左右让出同样的宽度**。只给左边让出返回键的位置，标题会整体偏右，看着就是「没对齐」。
  窄卡片（侧边竖排）上让出的宽度还要按 `(宽度 - 120) / 2` 缩水，否则标题只剩一条缝。
- 🔴 **尺寸常量只有一个**（`QPMenuBackSize`）：布局和圆角都用它。半径写死 15 的那天，
  改大小的下一次就是「圆键变成药丸」。

⛔ 没做面包屑（`父 › 当前`）：卡片只有 300 出头宽，嵌深一点当前这一层的名字就会被截掉，
而当前层才是用户想看的 —— 信息量换不来可读性，不值。

### 子项怎么配（v0.0.28 起设置页里就能配）

长按卡片进设置页 → 按钮 → 点进那一行 → 动作选 **子菜单**，这个按钮的编辑页会多出一个「子项」分组：

| 分组 | 能做什么 |
|---|---|
| 子项 | 列出所有子项（图标 + 标题 + 动作摘要），点一行进去编辑（标题 / 图标 / 动作 / 值 / 快捷指令），末行「添加子项」 |
| 操作 | 上移 / 下移 / 删除（在子项编辑器里就是「删除这个子项」） |

几个刻意的取舍：

- **子项编辑页和主按钮编辑页是同一套字段**（只差「不能再往下套」和标题）。写两份的下场是
  主按钮以后加字段、子项那边忘了加，而这种偏差在界面上看不出来。
- 子项里**不提供「子菜单」这个动作选项**：配置解析封顶一层，给了选项却永远展开不了 = 界面说谎。
- 添加子项的默认值是一个**完整可用**的动作（锁屏）。给「有动作没值」的默认值，用户添加完直接点
  就是个死格子 —— 这种默认值等于埋雷。
- 主列表里子菜单按钮的副标题直接报 **「子菜单 · N 项」**，没配子项时写「还没有子项（点开没反应）」。
  空 `items` 的 menu 按钮在面板上确实只响一下失败反馈就没了，界面必须提前说清。
- 子项数组的取法有三个坑：没有 `items` 键要**建出来**（否则第一次「添加」无处可放）、
  有内容时**只换容器不丢内容**（直接新建空数组会静默清掉手写的子项）、
  元素要逐项换成可变字典（不然第一次写标题就「向不可变字典发可变消息」崩掉）。

## 滑动关闭时手指底下的按钮会被一起执行（v0.0.26）

滑面板的时候手指本来就是**按在某个格子上**的。手势里有三个开关，作用完全不同：

| 开关 | 作用 | 设错的后果 |
|---|---|---|
| `cancelsTouchesInView` | 手势成立时取消这次 touch（格子收到 `touchesCancelled`） | **设 NO ⇒ 格子照样收到松手 ⇒ 拖动关闭顺手执行了那个按钮** |
| `delaysTouchesBegan` | 要不要压住 touch 的「按下」 | 设 YES ⇒ 按下去半天没高亮 |
| `delaysTouchesEnded` | 要不要压住 touch 的「松手」 | 设 YES ⇒ 点击发涩、点快了没反应 |

v0.0.24 把 `cancelsTouchesInView` 一起设成了 NO（当时想的是「别妨碍别的手势」），
结果就是真机上量到的：滑动关闭时手指碰到的按钮生效了。v0.0.26 改回 YES，
`delaysTouches*` 保持 NO —— 纯点击不受影响，因为 pan 没有位移就不会成立，也就不会取消任何 touch。

第二道闸兜底：`didSelectItemAtIndexPath:` 里先看卡片是不是处在「被拖出去」的状态，
是就直接忽略这次点击。判据用物理事实（卡片 transform 是纯平移且非单位矩阵）而不是标记位 ——
标记位要自己维护复位，漏一次就永久锁死点击。

## 面板外点不动 —— 窗口只盖卡片（v0.0.25）

v0.0.24 去掉遮罩之后，卡片外面那一片变成了**死区**：桌面图标点不动、上滑下滑没反应，
只有面板自己的格子还能用。原因不是遮罩没删干净，而是那块**铺满全屏的窗口还在**。

### 为什么「触摸透传」这条路是错的

直觉做法是让根视图只认卡片区域（`pointInside:` / `hitTest:` 返回 NO，把事件让给下层）。
真机证明走不通：返回 NO 只表示「我这个视图不认领这个点」，**窗口本身仍然排在 hit-test 队列最上面**，
SpringBoard 那一层根本轮不到 —— 那片区域不是「透传」，是「黑洞」。

⇒ 唯一正解：窗口在稳态下**只占卡片矩形**，压根不覆盖桌面。窗口盖住的地方就是死区，
`pointInside:` 一个字节都救不回来。

### 连带要改的三处

1. **布局坐标**：窗口不再是屏幕，「卡片坐标 = 屏幕矩形 − 窗口原点」。
   卡片矩形收成一个函数 `cardScreenRect`（屏幕坐标），布局和窗口定尺寸**都读它** ——
   两处各算一遍，迟早出现「窗口比卡片大一圈」，那一圈又是新的死区。
2. **动画位移**：卡片滑入 / 滑出会越出卡片矩形，被窗口边界裁掉（拖动时表现为「卡片被啃掉一块」）。
   所以动画、跟手拖动、全屏 modal 这三段时间里窗口**临时铺满**，结束再收回卡片大小。
   回弹动画被判 `finished == NO`（说明被下一次拖动接手了）就不收 —— 那时窗口必须保持铺满。
3. **全屏 modal**：设置页 / 确认框的容器就是这块窗口。窗口只有卡片大小时，
   设置页会被裁成卡片高度、四周 padding 也点不到，所以弹出前铺满、关掉后收回。
   🔴 alert 是**它自己**收的，我们没有 dismiss 回调可挂 ⇒ 每个 action（含「取消」）都要挂收回。
   漏一个 action 就漏一条「窗口永远铺满」的路，死区原样回来。
   （子菜单从 v0.0.27 起不再弹窗，改在卡片里换级，不再需要这一段。）

### 屏级安全区必须缓存

窗口收成卡片大小之后，`window.safeAreaInsets` 就**不再是屏级安全区**了（贴不到边就报 0）。
拿它算「离刘海 / Home 条多远」会得到 0，卡片直接贴在屏幕物理边缘。
所以只在窗口铺满时量一次（还量不到就问同场景里那块也铺满的窗口），之后一直用这份缓存；
旋转时先铺满、量完、再收回。

## 去掉背景遮罩，改成滑动关闭（v0.0.24）

面板原来在卡片后面铺了一层 `colorWithWhite:0.0 alpha:0.38` 的黑色遮罩，点它可以关闭。
现在这层去掉了，关闭方式是**滑动**：

| 面板位置 | 收起手势 |
|---|---|
| 底部（Home 条） | 向下拖 |
| 顶部（状态栏） | 向上拖 |
| 左侧（音量下键） | 向左拖 |
| 右侧（音量上键） | 向右拖 |

跟手移动，松手时按「拖够卡片尺寸的 1/4」或「甩出速度 > 700」判定收起，不够就弹回原位。
内容多到需要滚动时，**滚动优先**：没滚到边界之前那一拖是翻页，不会把面板拖走。

**代价说清楚**：卡片外面要透传给桌面 ⇒ 想在「面板里」知道外面被点了是不可能的（事件不进这个窗口）。
v0.0.25 当时的结论是「点空白处关闭」做不到，只能滑一下或者再按一次触发键。

> ✅ **这条在 v0.0.35 被做到了**，但不在面板这一层：挂 `-[UIWindow sendEvent:]` 观察**桌面窗口**收到的触摸
> （见「点面板外面就收起」那一章）。所以「透传」和「点外面关闭」并不矛盾 —— 前提是别指望自己的窗口。

> v0.0.24 当时还以为「让根视图只认卡片」就够了（`QPPanelHostView` + `pointInside:`），
> 真机上被推翻，见上一章。那套代码在 v0.0.25 已全部删除。

## 内建音量键触发（v0.0.23）

设置页「触发」组多了两行开关。打开**音量键唤出面板**后：

| 按键 | 结果 |
|---|---|
| 音量上 | 面板从**右侧**长出来（竖排） |
| 音量下 | 面板从**左侧**长出来（竖排） |
| 面板已开时再按 | 收起 |

默认**关**。理由和状态栏下拉那条一样：音量键是系统**唯一**的音量调节入口，抢它必须由用户
自己决定。所以不打开时按键连判断都不会多做一步，原样交回系统。

第二行「音量键同时调音量」默认关 —— 关着的时候音量键只当触发器，不会同时冒出音量 HUD；
想边弹面板边调音量再打开。

### 为什么不写死方法名

刀落在 `SBVolumeControl`（iOS 13+，`theos/headers` 有它的头文件）：

```text
SBVolumeControl
  + sharedInstance
  - increaseVolume
  - decreaseVolume
```

但这类接口在版本之间改过名（有带 `ForReason:` 后缀的变体）。写死整名的话，名字一变
**整条功能静默死掉**，而且现象跟「开关没开」一模一样，根本分不清。所以这里按**形状**找：
在类自身的方法表里挑名字以 `increaseVolume` / `decreaseVolume` 开头、且**没有参数**的那把。

只认无参版本也有代价：如果某个系统上只剩带参版本，这条功能就不装。带参版本的参数类型
（整数 / 对象 / 枚举）在头文件之外无据可查，转发时猜错类型就是崩溃 —— 宁可不装，
把真实方法名交给诊断页显示，下一版照着真名适配，比崩一次便宜。

### 三个容易写错的点

1. **装刀永远装，开关在 IMP 里判**。开关是用户在设置页里改的，而设置页就在 SpringBoard
   进程里 —— 改完不 respring 就再也没有「启动时装刀」的机会了。启动时装好、每次按键
   第一句判开关，代价只是一次布尔判断，换来的是「开关一开立刻生效」。
2. **原实现从哪里取，取决于 `class_addMethod` 的返回值**。add 成功说明这个类自身原本
   没有这把方法（继承来的），原实现在**父类**，要用 `class_getMethodImplementation` 沿链拿；
   add 失败才用 `class_replaceMethod` 的返回值。混了就会把自己的 IMP 当原实现存起来 ——
   一旦回落就是无限递归、当场爆栈。
3. **面板没动就必须放行原实现**。`toggleFrom:` 的返回值就是「面板到底动没动」，窗口没
   建起来时返回 NO，这时要是也把音量吃掉，音量键就变成一个死键 —— 用户会觉得音量和
   插件一起坏了。

「读取诊断」页新增 **音量键触发** 段：找到哪个类、含 volume 的方法各是几个参数、
哪把装上了、原实现有没有留住。如果无参版本不存在，真实方法名就在这里。

## 补充功能（v0.0.21）

原计划里剩下的四项都做了：

| 功能 | 怎么用 |
|---|---|
| **快捷指令** | 按钮动作选「运行快捷指令」，可以手填指令名，也可以用「从已安装快捷指令中选择」直接挑（v0.0.21） |
| **子菜单** | 按钮动作选「子菜单」，子项在**设置页的按钮编辑页**里配（也可以直接写 `config.plist` 该按钮的 `items` 数组，每项结构和主按钮相同）；点开**在同一张卡片里换一级**（同样的图标格子 + 顶部返回条），不占根层格子。嵌套封顶 1 层（`items` 里再写 `items` 不解析） |
| **横屏独立配置** | `config.plist` 顶层加 `landscape` 字典，可覆盖 `columns` / `sideColumns` / `anchorMode` / `maxHeightPercent` / `buttons`；只覆盖写了的键，其余沿用竖屏值。设置页「横屏（单独配置）」组只提供**列数**和**面板位置**两行；`sideColumns` / `maxHeightPercent` / `buttons` 需手写 plist，其中 `buttons` 格式同主按钮表（`action` 必填，`title` / `symbol` / `value` / `shortcutID` / `items` 可选），横屏且该数组非空时整表替换竖屏按钮 |
| **触发范围可视化** | 设置页外观组点「触发范围」→ 屏幕示意图高亮顶部/底部触发区，拖滑块实时调 `triggerDistance` |

旋转屏幕时面板自动重排（监听方向变化通知，只 reload 数据、不改开关状态）。

### 删掉的快捷指令还留在列表里（v0.0.39）

现象：快捷指令 App 里删掉的条目，面板的选择器里还在。

原因很朴素：我们读的是 Shortcuts 的 SQLite（`/var/mobile/Library/Shortcuts/Shortcuts.sqlite`），
而「删除」在 Core Data 里**不是删行**，是给行打个标记（不然没法「最近删除」恢复）。
过滤条件原来只认两个列名：`ZDELETED` / `ZTOMBSTONE`。**列名对不上就等于完全没过滤** ——
而「没过滤」和「过滤了但一条没命中」在界面上长得一模一样，都是「删掉的还在」。

三条改动：

1. **按语义认列**：任何列名含 `DELET` / `TOMBSTON` / `TRASH` / `ARCHIV` / `REMOVED` 的都算删除标记
   （`ZDELETIONDATE` 这类日期列也照样用 `IS NULL OR = 0` 判）。
2. **过滤闸门**：如果这些列会把**全部行**都排掉，说明它们根本不是删除标记 ⇒ **放弃过滤**，
   把多出来的几条显示出来。空列表长得像「这功能坏了」，比多几条更糟；放弃过滤这件事写进诊断。
3. **同名去重**：同一个名字只留一条。执行层本来就是「有 UUID 按 UUID 跑、没有按名字跑」，
   同名两条对用户没有任何意义。

诊断页里新加了一段：

```
【删除标记】（「删掉了还在列表里」这一条看这里）
结论：15 行 − 标记 ZDELETED 排掉 3 行 = 12 条
表 ZSHORTCUT：15 行，过滤后 12 条
  列：Z_PK, Z_ENT, Z_OPT, ZNAME, ...
  ZDELETED：非零 3 行（参与过滤）
  ZORDERINGINDEX：非零 15 行（只看，不参与过滤）
```

🔴 **`diagnosticsText` 里只显示设置 App 侧文件的固定前 6 行**（现在是 刷新时间/读到条数/写缓存/
删除标记/缓存路径/原因）。加头部行必须同步改那个 `MIN(6, …)`，否则新加的那行永远看不见。
整份文件由诊断页末尾的「设置 App 侧完整记录」原样带出来，那边**不设行数上限** ——
因为它只是显示，不会被再写回磁盘（写回就会「文件里嵌文件」，每次刷新都变长）。

如果结论是「表里没有任何删除标记列」，说明删除状态不在这张表上（可能在某个「最近删除」的集合/夹表），
那时候要么按现场加 JOIN，要么改用 Shortcuts 自己的 WorkflowKit 接口取「可见列表」。

### 快捷指令选择器（v0.0.21）

长按面板 → 设置 → 按钮 → 编辑 → 动作选「运行快捷指令」→ 点新增的
**「从已安装快捷指令中选择」**，会列出设备里已有的快捷指令（名字 + identifier）。
第一行永远是「手动输入名称…」，列表读不到或目标不在列表里时当场录。

选中后写回两个键：

```xml
<key>value</key>       <string>出门</string>
<key>shortcutID</key>  <string>XXXXXXXX-XXXX-XXXX-XXXX-XXXXXXXXXXXX</string>
```

执行时先用 `shortcutID` 反查**当前名字**，再走原来的
`shortcuts://run-shortcut?name=<当前名字>`。所以：

- 快捷指令**改名**后还能跑，不用回设置页改；
- 快捷指令**被删**或库读不到时回退到保存时的名字，失败照旧只震一下；
- 设置页读不到库会直接写「读不到快捷指令库」，**并附一句病因**（库文件一个都没找到 /
  打开失败多半没读权限 / 库结构不认 / 表里没条目），不会给你一个空表让你以为没装。

**v0.0.17 为什么要改实现**：v0.0.16 的选择器在 SpringBoard 里 `dlopen` WorkflowKit
再调 `WFDatabase`，点一下就崩（`EXC_BAD_ACCESS`）。原版那套 API 之所以能跑，是因为
它的设置页在**设置 App 的 PreferenceBundle 进程**里，`WFInitializeProcess` 跑过、
数据库单例是活的；我们自建 window 的设置页在 SpringBoard 进程里，同一套 API 拿到的
是没初始化/已释放的对象。

现在改成**直接只读 Shortcuts 的 SQLite 库**：

- `sqlite3_*` 全走 `dlsym`（先 `RTLD_DEFAULT`，找不到再按含 `/var/jb` 的候选路径 `dlopen`），
  不链 `libsqlite3`，SDK 不参与链接期解析；
- 表名/列名**不写死**：读 `sqlite_master` + `PRAGMA table_info` 现探，按「表名像
  shortcut/workflow、有名字列 + 标识列」挑；
- 名字列是 BLOB 也能解（Core Data 有些版本用 value transformer 存字符串）；
- 打开先 `SQLITE_OPEN_READONLY`，WAL 未 checkpoint 打不开时退 `READWRITE`，
  但全程只 `SELECT`，不写用户库；
- 整段读包在 `@try/@catch/@finally` 里，异常只影响本次选择器，不带崩 SpringBoard。

边界：这里只做**只读枚举 + 名字解析**，不链 WorkflowKit、不猜私有执行 API 的签名；
真正执行仍用公开 URL scheme。手动改「值」会清掉 `shortcutID`，避免用旧 ID 查到别的名字。

### 为什么原版不麻烦：它跑在别的进程里（v0.0.20）

原包 Hello QuickPanel 的注入范围是**两个进程**：

```text
Filter/Bundles = com.apple.springboard, com.apple.Preferences
```

它的设置界面是 `/Library/PreferenceBundles/HQPPrefs.bundle`，也就是**「设置」App 里的
一个 PreferenceBundle**——选择器是在 **Preferences 进程**里跑的。iOS 沙箱是按**进程**
判权限的：同样的代码，在设置 App 里有读快捷指令库的资格，在 SpringBoard 里就是 EPERM。
我们把设置页搬进了 SpringBoard 的自建 window（图省事、不用跳出去），才撞上这堵墙。

所以 v0.0.20 照抄它的思路，但**不做 PreferenceBundle**（设置仍留在面板里）：

- `QuickPanel.plist` 的注入范围加上 `com.apple.Preferences`；
- 在设置 App 进程里 **只做一件事**：借权限读库，把结果写进
  `/var/mobile/Library/Preferences/com.yxh41.quickpanel.shortcuts.plist`
  （这个目录真机已证实两边都能碰），然后立刻返回——不建窗口、不注册 Actra、不跑自检；
- 面板的选择器读这份缓存（含 identifier），**打开一次「设置」App 就会刷新**，
  不用点任何东西。快捷指令有增减时再开一次设置 App 即可。

缓存写盘有一条硬规则：**读到 0 条时不覆盖旧缓存**——一次不可信的读数不许毁掉上次好的结果。
设置 App 那侧的读数与原因另存 `.diag.txt`，面板的「读取诊断」会把它一并显示出来，
所以「设置 App 到底能不能读」这件事在面板里就能看到答案。

### 选表按行数，不按表名猜（v0.0.21）

真机上设置 App **能读库**了，但第一版挑错了表：按「表名含 SHORTCUT + 有名字列」挑，
第一个命中是 `ZAUTOSHORTCUTSPREFERENCES`（自动化/受信任偏好表，名字列 `ZAPPNAME`），
那里面当然 0 条。所以改成：

- **按实际行数选表**：先给候选表打分排序，再逐张 `SELECT COUNT`，**只有真有行的表**才可能被选中；
- 表名打分把 `AUTO`/`PREFERENCE`/`TRUSTED`/`RESOURCE`/`COLLECTION`/`FOLDER` 往下压，
  `ZSHORTCUT`/`ZWFWORKFLOW`/`ZWFWORKFLOWREFERENCE` 这类默认名往上抬；
- 名字列先认精确名（`ZNAME`/`ZWFNAME`/`ZDISPLAYNAME`/`ZTITLE`）再退「含 NAME」——
  `ZAPPNAME` 也含 NAME，先认精确名才不会被它骗；
- 诊断页新增 **「候选表与行数」**：每张候选表的表名 / 名字列 / 标识列 / 行数全列出来，
  下次表再挑错，看一眼就知道该选哪张。

兜底仍然保留：「从剪贴板导入名字」（为零权限场景准备）与「手动输入名称」。

### 为什么点快捷指令会先跳一下 App（v0.0.22）

v0.0.21 之前执行走的是公开 URL scheme：

```text
shortcuts://run-shortcut?name=<名字>
```

这条 URL 是**由「快捷指令」App 自己解析**的。也就是说，App 必须先被拉到前台、拿到这段
URL、读出 `name` 参数，才谈得上执行——前摇发生在 App 内部，调用方这边没有任何办法挡掉。
这不是「我们的代码写得急」，而是这条路本身的代价。

原版插件之所以没这个现象，不是因为它做了什么高级优化，而是它**压根没走 URL scheme**：
把 `HelloQS.dylib` 整个扫一遍，`shortcuts://` 出现 **0 次**、`run-shortcut` 出现 **0 次**，
而 `initWithWorkflowIdentifier:` 出现 2 次。它用的是 Apple 自己的 runner 客户端 ——
请求通过 XPC 交给后台 daemon，界面完全不需要出现。

v0.0.22 照同一条路做。真实入口在 **VoiceShortcutClient.framework**（不是 WorkflowKit，
这一点查错方向会浪费很久）：

```text
WFWorkflowDatabaseRunDescriptor  -initWithName:              ← 按名字，不依赖 UUID 列
WFWorkflowRunRequest             -initWithInput:presentationMode:   ← 0 = 不要界面
WFWorkflowRunnerClient           -initWithDescriptor:runRequest:
                                 -start                      ← XPC 交给后台
```

三条硬规则：

1. **一个类都不硬链接**。全部 `NSClassFromString` 运行时按名字找；SpringBoard 本来就
   会为小组件/Siri 加载这个 framework，多数情况下连 `dlopen` 都不需要。
2. **每一步先探测再发消息**。这条链的形态在 iOS 14 → 16 之间变过（iOS 14 是
   `initWithDescriptor:input:presentationMode:`，iOS 16 拆成
   `initWithDescriptor:runRequest:` + `initWithInput:presentationMode:`）。
   猜错一次就是 EXC_BAD_ACCESS —— v0.0.16 在 `WFDatabase` 上已经演过一次。
   代码里三条形态按顺序试，都不成立才回落 URL scheme。
3. **注册 delegate 收结果**。方法名不是猜的，是从
   `WFSpringBoardWorkflowRunnerClient`（Apple 自己给 SpringBoard 用的子类）的实现里抄的：
   `workflowRunnerClient:didFinishRunningWorkflowWithOutput:error:cancelled:`。
   后台出错时给一次错误触觉——用户要求不写探针日志，那就得让人当场感觉到。

顺带修掉一个真 bug：v0.0.21 挑「标识列」是按**列名**挑的，命中了
`ZASSOCIATEDAPPDBUNDLEIDENTIFIER` —— 那列装的是**宿主 App 的 bundle id**
（比如 `com.tencent.xin`），不是 workflow UUID。后果不是列表出错，而是「按 ID 反查名字」
和「按 ID 执行」一直在拿一个假 ID 去查。v0.0.22 改成**按值挑**：抽样几行，
真像 8-4-4-4-12 十六进制 UUID 才算。执行层也拿这个判断当闸门——不像 UUID 就一律按名字跑。

设置页「触发」分组多了一个开关 **快捷指令就地执行**（默认开）。关掉就退回 URL scheme
（会跳 App，但一定能解析）。留这个开关是因为就地执行走的是私有入口：万一某个系统版本上
它跑不通，用户还能一键退回那条难看但一定跑得通的路。副标题会直接写清这台系统上到底找没
找到入口——「开着却没入口」和「关着但入口在」是两种完全不同的状态，只显示开关状态会让人
在跳 App 时找不到原因。

### 读不到时的后备：剪贴板桥（v0.0.19）

剪贴板是系统允许跨 App 传数据的地方。建一次「导出快捷指令」的快捷指令
（`获取我的所有快捷指令` → `重复` → `文本`(重复项目的名称) → `合并文本`(新行)
→ `拷贝到剪贴板`），跑一次，回来点「从剪贴板导入名字…」就能一次拿到全部名字。
名字进得来、identifier 进不来，所以这批只能按名字跑。

### 读取诊断（v0.0.18）

列表为空时会多一行 **「读取诊断…」**，点进去是一页**可复制**的纯文本现场：

```text
【环境】进程 / libsqlite3 是否加载
【库目录】/var/mobile/Library/Shortcuts 能否列举 + 实际文件名 + 直接 open 的 errno
【候选库文件】每个候选的 errno（ENOENT=2 不存在 / EACCES=13 没权限 / EPERM=1 被沙箱拒）
              、sqlite 只读与读写的 rc、认到的表名与名字列/标识列、读出几条
【结论】列出 N 条；原因
【偏好域】com.apple.shortcuts 等三个域的键名（留作备选数据源）
```

判「文件在不在」用 `open()` 的 **errno**，不用 `fileExistsAtPath`——后者把
「不存在」和「没权限」都返回 NO，正好把要区分的两种病糊成一种。

### 子菜单配置示例

```xml
<dict>
  <key>title</key>   <string>更多</string>
  <key>symbol</key>  <string>list.bullet</string>
  <key>action</key>  <string>menu</string>
  <key>items</key>
  <array>
    <dict>
      <key>title</key>  <string>锁屏</string>
      <key>action</key>  <string>lock</string>
    </dict>
    <dict>
      <key>title</key>  <string>相机</string>
      <key>action</key>  <string>app</string>
      <key>value</key>  <string>com.apple.camera</string>
    </dict>
  </array>
</dict>
```

## 面板内设置页

**长按面板卡片 0.6 秒**进入（带一次中等触觉反馈），右上角「完成」退出。

为什么不往网格里塞一个"设置按钮"：格子是用户自己配的，塞一个进去会打乱布局，
而且那个位置还要参与 Actra 的 `button.<n>` 序号 —— 长按是零侵入的入口。

| 分组 | 能改什么 |
|---|---|
| 外观 | 列数（2~8）、最大高度（20%~90%）、下拉触发距离（20~400pt） |
| 弹出动画 | 档位（soft / bouncy / elastic / none）、时长（0.10~1.00s，滑块） |
| 触发 | Home 条下拉开关、状态栏下拉开关 |
| 按钮 | 点一行编辑（标题 / 图标 / 动作类型 / 值）；每行的徽章就是这个按钮在面板上的图标；编辑页里上移、下移、删除；末尾「添加按钮」给一组模板（带图标和动作/值）。动作选「子菜单」时编辑页多一个「子项」分组，子项编辑页字段与主按钮相同（v0.0.28 / v0.0.30） |

几个实现上的取舍：

- **按钮就地拖拽排序**（v0.1.33，仿清稿「面板模式」）：设置页左上「排序」进入排序态，
  按住按钮行右侧三横上下拖，松手立即写盘。三个防错点：`canMoveRowAtIndexPath:` 把末尾
  「添加按钮」排除（它不是配置里的按钮）；`moveRowAtIndexPath:` 用 remove+insert 而不是
  `exchangeObjectAtIndex:`（跨多行拖时 exchange 只换两端、中间全乱）；`to.row` 在 remove
  之后夹到新的 count（末行往前拖不越界）。其它节编辑样式一律 None，不冒红色删除图标；
  右上仍是原来的 Done（关设置页），排序入口没抢它。编辑页里的上移/下移保留，可继续微调；
  子项（menu 的 items）这一版仍用上移/下移。
- **改动立刻写盘**（不是退出时才存）。写的是**字段级合并**：先读现有 plist 成可写文档，
  只改设置页管的键，其余键原样保留 —— 整份覆盖会把用户手写的键静默吃掉，而且没有任何报错。
- 原子写（临时文件 + rename）会换掉 inode，**mode 由 umask 决定**，所以写完显式 `chmod 0644`。
- 关掉设置页时，面板**只刷新内容、不重放弹出动画** —— 面板一直在，重播一次既打断视线也多余。
- 拖动时长滑块时**不重载表格**：`reloadData` 会把正被按住的 `UISlider` 销毁，
  表现是"拖到一半弹回去"。只更新那一行的文字 —— v0.0.30 起那一行是 `QPSettingCell`，
  要写 `cellTitle` 而不是 `textLabel`（自带 label 已隐藏，写进去数字就不动了，且没有任何报错）。
- 配置里某个键的类型写错（比如 `popStyle` 写成数字）不会崩：设置页所有取值都过一遍类型判定，
  不合法就用默认值 —— 一个错字的配置不该值一次 SpringBoard 崩溃。



## 位置与排布（v0.0.9）

面板从哪一侧长出来，**同时决定排布方向**：

| 锚点 | 从哪出来 | 排布 | 列数来源 |
|---|---|---|---|
| `top` | 状态栏那一侧（贴顶部） | 横排 | `columns` |
| `bottom` | Home 条那一侧（贴底部） | 横排 | `columns` |
| `left` | 左侧（音量键在这一侧） | **竖排**（窄卡片） | `sideColumns`（2~4） |
| `right` | 右侧 | **竖排**（窄卡片） | `sideColumns` |

弹入/收起方向跟着锚点走（顶部从上落下、左右从侧边滑入），不是永远从下往上。

**位置是怎么定的（优先级从高到低）**：

1. 调用方显式指定：内建 Home 条下拉 ⇒ `bottom`，状态栏下拉 ⇒ `top`；
   Actra 里可以选 `panel.show.top/bottom/left/right`。
2. 配置 `anchorMode`（`auto` / `bottom` / `top` / `left` / `right`）—— `auto` 时不干预。
3. `auto` 的最终归属：`bottom`。

> 🔴 **不去猜 `triggerIdentifier`。** "这个手势是从哪来的"只有你在 Actra 里知道，
> 编一套关键词启发式（含 "volume" 就当左侧之类）迟早猜错，而猜错的表现是面板从错误的方向飞出来。
> 让你在 Actra 里选一次动作，比在代码里猜一百次准。

## Actra 集成（由手势平台触发本插件）

接入的是 **Actra 插件动作 SDK**（`ActraPlugin.h`）：本插件向 Actra 注册一组「插件功能」，
用户在 **Actra → 动作 → 选择功能 → 插件功能 → 快捷面板** 里挑动作、绑手势/按键/事件，
之后就是 **Actra 的手势 ⇒ 触发 QuickPanel 的动作**。

> SDK 只提供「注册动作」这一个方向，没有「让外部执行 Actra 动作」的 API，
> 所以不存在反向接线。Actra 未安装时本插件照常独立工作（只留一行日志）。

### 分工边界：哪些设置能进 Actra、哪些不能

`ActraPlugin.h` 里能表达的东西**只有一份动作清单**（`actions[]` 每项 = `id` / `title` /
`symbolName` / `description`），执行时虽然会带一个 `parameters` 字典，但**头文件里没有
「声明参数 schema」的接口** —— 也就是说我无法在定义里声明「这里有个下拉框，列出 6 个按钮名」。

| 想调什么 | 放哪 | 能不能进 Actra |
|---|---|---|
| 用哪个手势/按键触发 | Actra | ✅ 本来就是它的事 |
| 触发的是「开/关」还是「第 N 个按钮」 | Actra（选动作） | ✅ 一个动作一条绑定 |
| 「一条动作 + 选出第 N 个按钮」 | — | ❌ 要参数 schema，SDK 没这个面 |
| 弹出手感（阻尼/时长/缩放） | QuickPanel `popStyle` | ❌ Actra 不渲染 UI，只派发动作 |
| 圆角/材质/列数/最大高度 | QuickPanel `config.plist` | ❌ 同上 |

一句话：**Actra 管「什么时候触发」，QuickPanel 管「弹出来长什么样、弹成什么手感」**。
这不是能力妥协 —— 动效参数本来就没有「挂在手势上」的道理，换任何手势平台都一样。

注册的插件：`id = com.yxh41.quickpanel`，`title = 快捷面板`

| 动作 id | 名称 | 说明 |
|---|---|---|
| `panel.toggle` | 快捷面板 · 开/关 | 展开或收起 |
| `panel.show` | 快捷面板 · 展开 | 只展开 |
| `panel.hide` | 快捷面板 · 收起 | 只收起 |
| `panel.show.top` | 快捷面板 · 从顶部展开 | 横排，适合绑状态栏下拉 |
| `panel.show.bottom` | 快捷面板 · 从底部展开 | 横排，适合绑 Home 条/底部手势 |
| `panel.show.left` | 快捷面板 · 从左侧展开 | **竖排**，适合绑音量键/左侧边缘 |
| `panel.show.right` | 快捷面板 · 从右侧展开 | **竖排**，适合绑右侧边缘 |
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

## 动作执行的顺序与失败反馈（v0.0.8）

**先收起面板，再执行动作。** 不是审美问题，是三个症状的共同根因：

| 症状 | 原因 |
|---|---|
| 打开相机/计算器很慢 | `openApplicationWithBundleID:` 是**同步跨进程调用**（几百毫秒），原来在主线程、且在收起面板**之前**执行 ⇒ 面板卡住 + App 启动动画被"还原 key window"打断，两件事叠在一起 |
| 点了没反应（锁屏） | 用了 `sharedInstanceIfExists`：管理器**还没创建过**时返回 nil ⇒ 静默 return NO |

具体改动：

- 不需要确认的动作走 `performButtonDeferred:afterDismiss:`：先启动收起动画（0.2s），50ms 后执行。
- 打开 App 分两条路：**先 `dlsym` 拿 `SBSLaunchApplicationWithIdentifier`**（直接走 SpringBoard 自己的启动流程，少一次跨进程往返），失败再回落 `LSApplicationWorkspace`。函数指针用 `dlsym` 而不是链接 `SpringBoardServices`——跟不链 `AVFoundation` 是同一个理由（SDK 未必有 stub）。
- 打开 App 丢**后台队列**：主线程一秒都不该为它卡住。
- 锁屏取单例：`sharedInstanceIfExists` → 为 nil 再试 `sharedInstance`（后者会按需创建管理器）。
- **动作失败一律震一下**（`UINotificationFeedbackTypeError`，两短一长）。用户明确不要探针日志，那"没成功"这件事就得让他直接感觉到，而不是去翻日志。

## 右侧下拉不再「控制中心下来又缩回」（v0.0.14）

v0.0.13 只接管了状态栏中间/左侧（CoverSheet 那条链）；**右侧下拉走 ControlCenter 自己的
`_handleStatusBarPullDownGesture:`**，那条仍是 Began/Changed 原样放行 ⇒ 控制中心跟手下探，
等 Ended 出面板置抑制窗口后才被兜底 `dismissAnimated:YES` 收回去 —— 看到「下来又缩回」。

两层修：

1. 右侧那条改成 **Began 就标记接管**（`QPStatusPullActive`），`presentAnimated:` 两把闸门
   同时读这个标记 ⇒ 控制中心从一开始就不展示，不是先弹再收。
2. 兜底 dismiss 从 `YES` 改 `NO`：万一还是走到兜底，瞬间收掉，不露收回过程。

## 状态栏下拉真入口（v0.0.13 修正）

v0.0.11 修了「面板和控制中心同时出」，但**挂错了类**：状态栏下拉根本不走
`SBControlCenterController -_handleStatusBarPullDownGesture:`，那条永远不命中 ⇒ 每次 `%orig` ⇒
面板没出来、通知中心/控制中心照常弹。

真入口（LineageQS 真机实现 + iOS17 运行时头文件双重确认）：

```
SBCoverSheetSlidingViewController -_handlePresentGesture:
SBCoverSheetSlidingViewController -_handleIndirectPresentGesture:
```

时序也跟着改：**Began 就决定接管**（起点在顶边 80pt 内），Changed/Ended 全程不调 `%orig`
——否则通知中心会跟着手指先展开，Ended 再判方向已经晚了。Ended 判方向对了才出面板，
不对就本次也不给通知中心（用户已显式接管这条入口，可在设置页关掉恢复）。

方向判定用 translation + velocity 双判，不复用 Home 条那套（坐标系不同会漏判）。

## 状态栏下拉和控制中心撞车（v0.0.11）

现象：开启状态栏下拉触发后，面板弹出的同时控制中心也被拉出来。

根因：状态栏下拉有**两条 recognizer**（iOS 17 头文件里 `SBControlCenterController` 同时有
`statusBarPullGestureRecognizer` 和 `indirectStatusBarPullGestureRecognizer`）。
原来只拦 `_handleStatusBarPullDownGesture:` 一条，另一条照样把控制中心弹出来。

修法（三层，不依赖手势名）：

1. 面板从 **top 锚点**展开时置一个 1 秒抑制窗口（`QPQuickPanel +isSuppressingControlCenter`）。
   闸门用「刚从 top 弹出」这个事实，**不用 `triggerStatusBar` 配置开关**——
   Actra 单干时那个开关是关的，拿配置当闸门会把 Actra 触发的路漏掉。
2. hook `SBControlCenterController` 的 `presentAnimated:` 和 `presentAnimated:completion:`
   （控制中心展示的必经之路，ControlX 同款做法），抑制窗口内第一句直接 return。
3. 兜底：若控制中心的 present 早于面板展开（两条 recognizer 并行），已经弹出来时主动
   `dismissAnimated:YES`——只在它确实 `isPresented` 时动。

抑制窗口带超时，不会因早退路径永久卡住。

## 锁屏是怎么修好的（v0.0.10）

原来用的 `-[SBLockScreenManager lockDeviceAnimated:]` **挂错了类**：

| 方法 | 真正的归属 | 结果 |
|---|---|---|
| `lockDeviceAnimated:` | `SBSLockScreenService`（SpringBoardServices 的 XPC 服务协议） | 在 `SBLockScreenManager` 上 `respondsToSelector` 恒 NO |
| `lockUIFromSource:withOptions:` | `SBLockScreenManager`（theos 官方头文件） | 可用，但直接调容易和显示电源状态机脱节 |
| **`_simulateLockButtonPress`** | **`SpringBoard`**（theos 官方头文件第 22 行） | **模拟电源键，走系统完整锁屏路径** |

现成实现核对过：`Perseus`、`PassBy`、`Clauditis`、`FaceDown` 都用 `[[SpringBoard sharedApplication] _simulateLockButtonPress]`；`ipadOSKiosk`、`ioscpy` 用 `lockUIFromSource:1 withOptions:nil`。

现在的实现：**主路模拟电源键 → 备路 `lockUIFromSource:1` → 两条都没有才震动**。0.6 秒后读系统自己的 `isUILocked`，没锁上才震——读的是状态位，不是探针日志。

> 本 tweak 只注入 `com.apple.springboard`，所以主路的前提成立。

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
    <key>popStyle</key>           <string>bouncy</string>    <!-- soft / bouncy / elastic / none -->
    <key>popDuration</key>        <real>0.40</real>          <!-- 0.10..1.00；弹性档自动抬到 ≥0.30 -->
    <key>anchorMode</key>         <string>auto</string>      <!-- auto/bottom/top/left/right -->
    <key>sideColumns</key>        <integer>2</integer>       <!-- 2..4；左右竖排时用 -->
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

`action` 取值：`app`（value=bundleId）、`url`（value=URL）、`shortcut`（value=指令名）、`menu`、`volume`、`lock`、`flashlight`、`location`、`vpn`、`dark`、`wifi`、`nowake`、`locksound`、`notify`（value=Darwin 通知名，如 `wiki.qaq.faircopy.present`）、`respring`。

> **`notify` 动作（v0.1.36）**：点一下 = `notify_post(value)` 发一条 Darwin 通知（本地 libnotify，
> 不经沙箱、不发网络），rc=0 记「已投递」，非 0 振动失败反馈并留 `[action] notify … ⇒ 失败 rc=`。
> 给**只认通知名、没有 URL scheme**的插件用 —— 以前那种只能在外部工具里 `notify_post` 唤起，
> QuickPanel 里配不出来。值是用户填的任意通知名；**通知名必填**（空名字 `canRunButton:` 直接判不能跑）。
> 注意它跟 `url` 动作里 faircopy 补发那句写死的广播无关：那条是内部重试，这条是用户可配的。
>
> **发通知要等面板真的消失（v0.1.37）**：其它动作在点下 +0.05s 就执行（收起动画还在播也无所谓），
> 但 `notify` 改挂 `afterHidden:` —— 等 `finishHiding` 把窗口 `hidden = YES` 之后再多等 0.08s
> 才发。原因：用「触发冻结截图」的通知名当动作时，收到的会是卡片半透明、正在退场的中间帧
> （收起动画 0.22s，兜底 0.6s，固定延迟猜不准）。收起到一半又被重新展开时挂起的回调当场放行，
> 不会留到下一次收起才跑。

> **`vpn` 动作（v0.1.38）**：一格一键，值不用填。点一下连上、再点一下断开。
> 走的是你自己的 vcamx（ovc）真机验证过的那条路：`NEVPNManager +loadAllFromPreferencesWithCompletionHandler:`
> 列出全部配置，只挑带 `protocolConfiguration` 的；写只在 `NEVPNManager` 上
> `setEnabled:` + `saveToPreferencesWithCompletionHandler:`，连/断在 `NEVPNConnection` 上
> `startVPNTunnelAndReturnError:` / `stopVPNTunnel`。
> 🔴 **不走 `NEConfigurationManager` 写路径**（vcamx 724 真机证伪）；发私有消息前先按
> `method_getTypeEncoding` 比签名，签名不匹配一个消息都不发（猜参 = 安全模式）。
> 选配置的顺序：系统已启用的那条 → 上次成功的记忆 → 唯一连着的那条 → 第一条兜底。
> 只有「操作成功且不是兜底」才写记忆，免得第一次的兜底把「第一条」永久固化。
> 异步 API ⇒ 点下后返回「已受理」，真结果在回调里，0.6s 后回读 `status` 留痕，失败给振动反馈。
> **开启描边（v0.1.41）**：点完之后 0.6s 回读 `connection.status`（3/4 = 连着），
> 把真值写进记忆文件的 `on` 字段；格子描边读这个字段，开时整格描边 + VoiceOver 念「开/关」。
> 🔴 只认系统回读的真值，读不到就不动、不假装知道。
> **v0.1.42 修正真值源**：0.1.41 的 `on` 只来自「上次点按钮那条配置」的回读 ⇒ 你在
> 「设置 → VPN」手动切到别的配置后，按钮描边会消失（明明还有一条连着）。现在每次展开面板都
> 异步读一次**全部** VPN 配置，任意一条 status=3/4 就写 `on=YES`，回来只刷可见格子的描边
> （不 reload，磨砂不闪）。异步读有零点几秒延迟：展开后描边可能稍晚才出现，这是取系统真值的代价。

> **`dark` 动作（v0.1.39）**：点一下切换系统深/浅外观，值不用填；格子显示「深/浅」角标
> （状态取自 `[UIScreen mainScreen].traitCollection.userInterfaceStyle`，同步可读）。
> 走的是你自己的 vcamx（ovc）718 真机验证过的那条路：
> `UIUserInterfaceStyleArbiter.sharedInstance` → `toggleCurrentStyle`。
> 🔴 **不调用** `toggleCurrentStyleWithOverrideTiming:`（参数类型未知，只记录不调用），
> **也不照搬**早期 `setUserInterfaceStyle:` 的 responders 白名单兜底 —— 那次数组越界把
> SpringBoard 打进安全模式，而且真机 dump 证明 arbiter 上根本没有那个 setter。
> 签名先比 `v@:`，不匹配一个消息都不发；0.6s 后回读 trait 写后验日志，失败给振动反馈。

> **`wifi` 动作（v0.1.40）**：切换系统 Wi‑Fi，`SBWiFiManager.sharedInstance` 的 `isPowered` 读、
> `setWiFiEnabled:` 写。🔴 先读 `method_getTypeEncoding` 压成类型字符比对（读 `B@:`/`c@:`，
> 写 `v@:B`/`v@:c`），签名不对一个消息都不发 —— 私有 API 猜参数会安全模式，名字对不等于签名对。
> 读不到当前状态就**不盲写**（写反了等于把用户正在用的 Wi‑Fi 关掉）；写完 0.6s 回读日志。
> 格子显示开/关（开时整格描边 + VoiceOver 念「Wi‑Fi，开/关」）。第一版只做 Wi‑Fi，
> 蜂窝/蓝牙/热点按真机结果再排。

> **`nowake` 动作（v0.1.43）**：通知不亮屏。开关存在 QuickPanel 自己的
> `com.yxh41.quickpanel.toggles.plist` 的 `nowake` 键（**不依赖 sst 是否安装**），
> 在 `Tweak.xm` 里按 `mszhangopopop/sst` 真机验证过的两处拦：
> `SBNCScreenController` 的 `canTurnOnScreenForNotificationRequest:` 返回 NO、
> `_turnOnScreen` 直接 return。🔴 开关关着时 `%orig` 原样放行，系统行为一点不变；
> 设置 App 进程里什么都不做。格子显示开/关（开时整格描边 + VoiceOver 念「通知不亮屏，开/关」），
> 点一下切换并记 `[action] 系统开关 nowake ⇒ 开/关（写盘=成功/失败）`。

> **`locksound` 动作（v0.1.44 初版 / v0.1.45 改为系统开关 / v0.1.46 只读诊断 / v0.1.47 真值域与键）**：切换**系统自己的锁定声设置**
> （`设置 → 声音与触感 → 锁定声`；按钮显示名 v0.1.48 起叫「锁屏声音」，设置里动作标题与模板同名）。真值 = 系统 Settings 那个开关自己写的东西：
> **`com.apple.preferences.sounds` 的 `lock-audio`**（布尔）——
> 格子描边用 `CFPreferences` 读它（读前先 `CFPreferencesAppSynchronize`，不吃进程缓存），
> 点一下写它并同步、发 `NSUserDefaultsDidChangeNotification`；键不存在按系统默认（开）。
> 写后立刻回读，写不进去会振动，并记
> `[action] 锁定声 系统开关 ⇒ 域=… 键=… 想写…（写后读回…，同步=…）`；
> 0.6s 后再直接读 `/var/mobile/Library/Preferences/com.apple.preferences.sounds.plist`
> 留一行 `[action] 锁定声 落盘 0.6s ⇒ 可读=… lock-audio=…`（同步返回 1 ≠ 已写进文件）。
>
> 真值定位过程（两版才拿对，别改回旧键）：🔴 0.1.44 做成「自己存开关 + 硬拦 hook」，没动系统设置
> ⇒ 系统锁定声关着时点按钮完全看不出变化；0.1.45 猜 `com.apple.springboard` 的 `PlayLockSound`，
> 真机**写得进、读得回（1/0 都出现）但系统设置开关和提示音都不动**；
> **v0.1.46 只查不改**：真机只读诊断拿到两条硬事实 ——
> ① `SBLockScreenManager shouldPlayLockSound` 存在且被调用（`hook 命中 #1：开关=开 orig=1`，hook 有对象）；
> ② 扫系统 `Sounds.plist` 拿到那个开关的 specifier：
> `Sounds.plist{defaults=com.apple.preferences.sounds,key=lock-audio,cell=PSSwitchCell,get=(nil)}`。
> 0.1.47 按这两条换域/键，并删掉 0.1.46 的一次性诊断（扫描/specifier 探针），`Tweak.xm` 的
> `shouldPlayLockSound` 兜底保留：系统值为关就返回 NO（保证立刻静音），开着走 `%orig`，
> 设置 App 进程里什么都不做。

**`zerowake` 动作（v0.1.50）**：切换「零唤醒动画」——点亮屏幕时系统背光渐亮的时长归零。
路径来自 `mszhangopopop/sst` 的 `ZeroWakeAnimation.xm`，但开关改用 QuickPanel 自己的
`com.yxh41.quickpanel.toggles.plist` 的 `zerowake` 键（不依赖 sst 是否安装）：
格子描边读它，点一下写它；开时 hook `SBScreenWakeAnimationController` 的
`+backlightFadeDurationForSource:isWake:` 返回 0，关着走 `%orig`，设置 App 进程里什么都不做。
🔴 装刀前先比运行时方法签名（压掉偏移数字后须为 `d@:qB`/`d@:qc`/`d@:iB`/`d@:ic`），
系统没有这个方法或签名变了就**不装**，qp.log 留 `[zerowake] 签名不符/方法不存在 ⇒ 不装`；
装上另有一行 `[zerowake] 装刀 … ⇒ 已装`（装上/调用分两行）。

**`orientlock` 动作（v0.1.51）**：切换**系统方向锁**，格子显示当前锁定状态。
路径来自用户自己的 ReachDeck 721 真机验证：单例 `SBOrientationLockManager`（按
`sharedInstance`/`sharedManager`/`sharedController` 顺序找），真值读 `isUserLocked`、
没有则退 `isEffectivelyLocked`，写 `lock`/`unlock`。
🔴 每个方法都先压掉 encoding 里的偏移数字再比签名（BOOL 读须 `B@:`/`c@:`、写须 `v@:`），
拿不到 manager 或签名不符就**不动手、振动反馈**，qp.log 留
`[action] 方向锁 写不进去（manager=… 方法=…）`；写后 0.6s 回读，日志说事实，
不说「调用返回」。不存自己的开关，真值就是系统的那把锁。

**`lowpower` 动作（v0.1.53）**：切换**低电量模式**，真值读公开 API
`NSProcessInfo.isLowPowerModeEnabled`（和系统设置同一值），格子显示它、开时描边。
写入按用户自己的 ReachDeck / vcamx 真机验证过的三级兜底：
`_PMLowPowerMode setPowerMode:fromSource:` → `_CDBatterySaver setMode:` →
`PSLowPowerModeSettingsDetail setEnabled:`，逐级用 `respondsToSelector` 判定（**不再拿猜的
签名字符串当硬闸门**）；
🔴 v0.1.52 正是因为三级签名全不匹配、一个私有消息都没发，日志才报「写不进去」。
v0.1.53 改回真机验证过的路径，签名只打进日志留真值、不参与判定；每档打
`[action] 低电量 档①/②/③ 类=… 单例=… 方法=… 签名=…` 四要素，万一还失败，贴一次日志就知道
断在哪一环。三级都不响应就不动手、振动反馈并留 `[action] 低电量 写不进去（三级都不响应…）`；
写后 0.6s 回读，`[action] 低电量 回读 ⇒ …（想写…）` 说事实。

**`record` / `recordmic` 动作（v0.1.54）**：**系统录屏**，点一下开始、再点一下停止
（momentary 动作，不是持久开关）。路径照搬用户自己的 ReachDeck / vcamx 真机验证实现：
`RPScreenRecorder.sharedRecorder`（单例是 `sharedRecorder` 不是 `sharedInstance`），
真值读 `isRecording` —— 格子显示「正在录」、录屏中整格描边（用户要的）。
两个变体：`record` 不带麦，`recordmic` 带麦（首次可能弹麦克风授权，拒绝则录无声屏）。
开始先 `setMicrophoneEnabled:` 带读回，再 `startRecordingWithMicrophoneEnabled:windowToRecord:systemRecording:handler:`
（退 `startSystemRecordingWithMicrophoneEnabled:handler:`）；停止 `stopSystemRecording:`
（退 `stopRecordingWithHandler:`）。判定全用 `respondsToSelector`，签名只进日志不当闸门
（沿用 v0.1.53 教训）；block 签名逐字照搬验证过的 `(id)^(NSError *e)`。
两格共享同一个单例真值 ⇒ 录屏中两格都亮，这是物理事实不是 bug。
失败（类/单例/选择器缺）不动手 + 振动，日志 `[action] 录屏 写不进去（…）`；
写后 0.6s 回读 `[action] 录屏 0.6s 回读 ⇒ 录制中/未录`。

**`restartapp` 动作（v0.1.55）**：**重开当前应用** —— 杀掉当前前台的 App 再把它重新打开
（momentary 动作，值留空，没有开/关状态）。路径照搬用户自己的 vcamx `sys:restartapp`
735/735b/735c 三轮真机迭代：
- 取前台：SpringBoard `-_accessibilityFrontMostApplication`（**同进程**），退
  `SBSceneManagerCoordinator.mainDisplaySceneManager` 的 `_foregroundApplication`/`foregroundApplication`；
  🔴🔴 绝不用 `SBSCopyFrontmostApplicationDisplayIdentifier`（跨进程 API，SB 主线程调 = 自锁死）。
- 退出动画：`[SpringBoard homeHardwareButton]` + `emulateHomeButtonEventsIfNeeded:`（Home 键
  IOHID 事件，Consumer/Home，与 AssistiveTouch 同一批方法）→ 退 `_simulateHomeButtonPress`
  → 都没有就**直接杀（无动画，功能不丢）**。有动画时等 0.45s 落定再杀。
- 杀进程：BackBoardServices `BKSTerminateApplicationForReasonAndReportWithDescription`（dlsym）。
- 重开：`LSApplicationWorkspace -openApplicationWithBundleID:`（先等 0.35s 让进程回收），
  失败退 `SBSLaunchApplicationWithIdentifier`。
  🔴🔴 重开**必须在后台队列**：主线程同步调 `openApplicationWithBundleID:` 会把 SB 主线程堵死，
  启动事务永远跑不完 ⇒ 两次调用各等满 10s（vcamx 735 实测 21.5s 才开出来）。
- 无前台 App（桌面 / 取不到 bid）⇒ 不执行 + 振动，日志 `[action] 重开 ⚠️ 当前没有前台 App…`。
- 日志前缀统一 `[action] 重开`（`①` Home、`②` 杀、`③` 重开），贴一次就知道断在哪一环。

**`bluetooth` 动作（v0.1.58）**：**蓝牙开关**（状态型，格子显示开/关、开时描边）。
路径取越狱界多来源一致的 `BluetoothManager.sharedInstance`（framework
`/System/Library/PrivateFrameworks/BluetoothManager.framework/BluetoothManager`）：
- 真值 `powered && enabled` 两个都真才算开（三态：读不到=−1，UI 不当成关）；
- 写 `setEnabled:` + `setPowered:` **两个都发**（控制中心的「断连」不算关）；
- 单例三档：`sharedInstance` → `sharedManager` → `alloc/init` 兜底，dispatch_once 缓存，读写同一实例。
- 🔴 照 v0.1.53 低电量范式：`QPCan`（respondsToSelector）做硬闸门，**签名只进日志不参与判定**
  （0.1.52 拿猜的签名当闸门、一个消息都没发出去的坑不再踩）；读不到当前状态就不盲写。
- 日志前缀 `[action] 蓝牙`（每档打「单例/方法/签名」三态 + 0.6s 回读），贴一次就知道断在哪一环。
- ⚠️ sst 的 `DisconnectWiFiBT` 只调 `setPowered:NO`，那是断连用的，不是这里的开关。

**v0.1.59**：`@bluetooth` 自绘图标补全。v0.1.58 只画了右半边（竖线＋右侧两个三角 = ᛒ），
照用户给的官方蓝牙图补上**从中心交叉点向左上/左下各一条斜线**（ᚼ 的左半）——
完整蓝牙标志是 ᚼ＋ᛒ 叠加，缺左半看着像半个蓝牙。只改 `QPAppIcon.m` 的 `QPDrawBluetoothRune`，
颜色仍走现有语义色（template 单色渲染，不做蓝底白符文）。

**v0.1.60**：`QPPrivateDl` dlopen 缓存从 8 槽扩到 24 槽，且只缓存成功句柄。
源码实际用到的私有 framework 路径有 15+ 条，8 槽满后每条新路径都要重新 `dlopen`；
更重要的是原来 `dlopen` 失败返回 NULL 也会入槽，一次瞬时失败就把该路径永久钉死、
后续 `QPPrivateClass` 的兜底全废。现改为失败不入槽、下次仍可重试（仍只在 SpringBoard 主线程调用，无锁约定不变）。

**v0.1.61**：`QPStore -commit` 写盘成功后不再把整个 `config.plist` 读回内存只为了打
`bytes=%lu` 日志，改用 `stat(2)` 取 `st.st_size`。设置页 20+ 处调用 commit，每次省一次整文件读与分配，
日志里的字节数不变。

**v0.1.62**：`QPConfig.m` 去重重复 `#import <UIKit/UIKit.h>`，并把 8 个固定 RGB 的自定义
动作色（锁屏声音 / 零唤醒 / 方向锁 / 低电量 / 录屏 / 带麦录屏 / 重开应用 / 蓝牙）收进
`QPCustomTints()` 静态字典一次建好。格子复用 `configureWithButton:` 每次都会调 `QPTintForAction`，
缓存后取色零分配；颜色值、深浅模式表现完全不变。

**v0.1.63**：收掉 `QPStore` 里全项目无 observer 的死通知（连 `QPStore.h` 的 `extern` 声明、
`QPStore.m` 的定义与 `-commit` 里的 `postNotificationName:` 一起删）。`QPStore -commit` 已经
直接 `[[QPConfig shared] reload]`，面板下次读配置即是新值；保存与刷新行为完全不变。

**v0.1.64**：长按弹出设置时是「面板 0.40s 淡出 + 系统 coverVertical 上滑」，关闭却瞬间消失；
现补上对称退场：`handleDone:` 改 `dismissViewControllerAnimated:YES` 向下滑落，新增
`QPSettingsViewController.onWillDismiss` 在转场起步时让面板 0.36s 同步淡入（不留空桌面），
窗口收回卡片大小仍等 `onFinish`（转场结束后），避免中途改尺寸造成全屏 modal 残留。

### 弹出动画档位（`popStyle`）

「q 弹」不是靠加长时长，是靠**阻尼比 < 1 的过冲**。同理叠加了「起点缩小 + 下移」：

| `popStyle` | 阻尼 | 初速 | 起点 | 手感 |
|---|---|---|---|---|
| `soft` | 0.90 | 0.4 | 原大小，下方 66pt | 稳，几乎不回弹 |
| `bouncy`（默认） | 0.66 | 1.0 | 0.92 倍，下方 66pt | 弹一下 |
| `elastic` | 0.44 | 1.8 | 0.84 倍，下方 56pt | 明显回弹两下 |
| `none` | — | — | — | 直接出现 |

- `popDuration` 小于 0.30 会把回弹压掉（0.15s 的 elastic 看起来和 soft 一样），
  所以程序里对回弹/弹性档**强制抬到 0.30s 以上** —— 宁可时长不听你的，也不让这个开关变成假的。
- 遮罩单独走 0.22s easeOut，不跟弹簧一起过冲（一起弹会「背景先比卡片亮再回落」，像闪了一下）。
- 档位写错（如 `popStyle = bouncyy`）就退回默认并在 `qp.log` 留一行，**不会**让面板弹不出来。

## 图标候选：三类来源，缺哪些直接印在页面上

「选图标」里那些行不是同一类东西，**不能只看名字像符号就当它是符号**：

- **普通系统符号**（`wifi`、`gear`、`lock.fill`…）：iOS 13 起就有，基本不会缺；
- **版本限定的系统符号**（`cellularbars` 这类）：旧系统上没有这个名字，靠运行期筛掉；
- **`@` 开头的自绘图标**（`@bluetooth`）：系统**永远**不给，自己画。

### 进「自定义符号」输入页不再跳两下（v0.1.49）

旧做法在输入 cell 创建时就 `dispatch_async` 升键盘，那时 push 动画还没结束：
导航转场、键盘升起、表格 inset 变化三件动画叠在一起，看着像连续跳了两下。
现在键盘统一挪到 `viewDidAppear` + 转场 `completion` 里升（手势返回取消就不升），
进页只动一次；这一页仍是一进来就能打字，不需要先点一下输入框。

### 选/存图标后不再刷两遍（v0.1.56）

原来是「保存返回那一下刷两遍」：自定义符号保存时，输入页还没退回来，代码就在被盖着的
「选图标」页上 `reloadData` 一遍，紧接着又通过 `onPick` 让同样被盖着的按钮编辑页
`commitAndRefresh` 再 `reloadData` 一遍 —— 两次都发生在用户看不见的时候，纯属白干。
现在按「添加按钮」那套正确范式来：
- 「选图标」页的保存回调只置位 `pendingReload`，等 pop 回来 `viewWillAppear` 里重建行表 +
  `reloadData` 一次（新值照样以「（自定义）」追加在末尾并打勾）；
- 按钮编辑页的图标 `onPick` 改为只写盘（`commitOnly`，失败照样弹窗），不 `reloadData`；
  它自己的 `viewWillAppear` 本来就会 `reloadData` 一次，返回即最新。
普通点选符号那条路仍由「选图标」页自己刷一次（正在退场，看得见），父页同样交给 `viewWillAppear`。
**v0.1.57**：同型的两处也一并收掉 —— 动作类型选择、快捷指令选择页的 `onPick` 同样改成 `commitOnly`
只写盘（返回编辑页时它的 `viewWillAppear` 本来就会 `reloadData`）；编辑页里剩下还在用
`commitAndRefresh` 的只有**在本页屏上**操作的那几处（改文字、删、上移/下移、排序）。

### 蓝牙为什么只能自己画

蓝牙那个符文（卢恩字母 Bjarkan ᛒ）是 **Bluetooth SIG 的注册商标**。SF Symbols 任何版本里都没有
`bluetooth`——第三方图标库（Lucide / Material / Feather / Phosphor / Tabler）全都有，唯独 Apple 没有，
原因就是商标。

在此之前清单里写的是裸名 `@"bluetooth"`：`systemImageNamed:` 返回 nil ⇒ 那一行只剩文字，
选中之后面板上那格也变成首字母。而「名字不存在」和「符号在但画不出来」在界面上**一模一样**，
所以这个错会一直挂着，看起来像"页面坏了"。

现在：`@` 前缀 = 走 `QPImageForBuiltinIcon()`，用 CoreGraphics 直接画（竖中线 + 右侧上下两个三角，
两个三角都收在竖线中点）。几何按 `s` 归一化、线宽也跟着 `s` 走 ⇒ 15pt（设置页徽章）和 20pt
（图标页）用的是同一份形状，不会一大一小两套。

### 取图次序（两处必须同一套）

```
@ 前缀  ⇒  内置自绘
裸名    ⇒  系统符号（带 pt/weight 配置）
        ⇒  再问一次内置表（兼容 v0.0.40 之前存下的 bluetooth 旧值）
```

`QPResolvedButtonIconEx()`（面板）和 `QPSymbolFirst()`（设置页）走同一套次序。
后两步的次序不能反：反了就是"系统哪天真给了同名符号，我们还画自己那份"，而界面上看是
「系统的图标没生效」。

### 缺了哪些，页面上直接说

图标页顶部一行小字：

```
本机缺少 1 个候选（已隐藏）：cellularbars
```

在 v0.0.40 里这句话只写在日志里（`[icon] 本机缺少这些候选…`），用户在界面上只能看到"某几行没了"，
分不清是名字不存在、这台系统版本没有，还是筛错了。界面上说清楚，就不用翻日志。

- 判「有没有」和「画不画得出」走**同一个函数**（`QPBuiltinDraw`，`cg` 传 NULL = 只问登记了没有），
  所以不会出现「筛的时候说有、画的时候空」；
- 判存在性用**不带配置**的 `systemImageNamed:`——带 pointSize/weight 的配置是渲染用的，
  拿它当「有没有这个符号」的判据会多一层与本事无关的变量；
- 候选一个都取不到时仍然落一个看得见的兜底形状（`circle.dashed`），不留空徽章。

## URL 动作：抢 key 与 AppProtect 崩溃（v0.0.42 → v0.0.43）

具体例子：`faircopy://panel`。同一按钮点几次，有时正常打开，有时只弹出键盘。

### 根因：两个时点打架

面板点击的路径是「先收起、再执行」：

```
t=0.00  点格子 ⇒ hide() 开始 0.22s 退场动画
t=0.05  openURL: 发出 ⇒ 目标 App 开始启动，并把自己设成 key window
t=0.22  面板动画结束 ⇒ [_previousKeyWindow makeKeyWindow] 把 key 抢回来
```

目标 App 若在 **0.05~0.22s** 之间拿到 key，就会被最后那一下抢走 —— 前台只剩它启动时留下的
键盘窗口，看起来就是「没打开，只弹键盘」。它若启动得慢（超过 0.22s），反而能正常打开，
这正是「有时候能」的来源。**不是 URL 写错，也不是键盘是插件弹的。**

### v0.0.42（重开）为什么被撤

v0.0.42 把延迟从 0.05s 改成 0.35s，让「还 key」先于「请求打开」，faircopy 成功率变高。
但真机 A/B 暴露了另一条冲突：

- 回退前的**旧 v0.0.43**（URL 仍是 0.05s）能正常打开微信小程序，不崩；
- v0.0.42 的 0.35s 把微信 URL 发到了「还 key 之后」的 SpringBoard 激活上下文，
  `AppProtect.dylib` 在 `SpringBoardUIServices → AppProtect → FrontBoard → objc_retain`
  上 SIGSEGV（地址 `0x20`），人脸识别还没出现就崩了。

⇒ **0.35s 是触发点**，不是 AppProtect 天生不兼容。

### v0.0.43（新）改哪里

根因只有一个：**key 归属**。两处代码为同一件事服务：

1. `QPAction.m` 的 URL 延迟回到 **0.05s**（回到已知不崩的上下文）；
2. `QPPanel.m` 在 hide 收尾时，对 URL 动作**不调用 `_previousKeyWindow makeKeyWindow`**，
   让目标 App 自己拿住 key；带 1s 超时与每次收尾清零，非 URL 路径照旧归还。

代价：URL 彻底失败时，key 的归还交给系统窗口隐藏后的自然接管 + 1s 超时，不再由插件主动抢回。
⚠️ 这是**一版一件事**（key 归属），坏了直接 `git revert` 到 v0.0.42。

### v0.0.44：按 URL 分时序

真机日志（v0.0.43）给出两条硬事实：

```
[action] url faircopy://panel ⇒ 已打开
[panel] 已收起（URL 动作，不抢回 key）
[panel] 已展开 ... prevKey=SBHomeScreenWindow
```

`已打开` 只证明系统把 URL 接走了，**不等于 Faircopy 的面板亮了**（下一轮 `prevKey` 不是键盘窗口，
所以也不是键盘污染）。Faircopy 的 handler 在 SpringBoard 进程里执行，`openURL:` 那一刻读到的
keyWindow 还是我们正在收起的面板窗口，于是不亮界面。

微信和 Faircopy 对 key 的时序要求正好相反：

| URL | 要求 | 原因 |
|---|---|---|
| `weixin://…` | 先发 URL，后还 key（0.05s） | 先还 key 会让 AppProtect 在 SpringBoard SIGSEGV |
| `faircopy://…` | 先还 key，再发 URL | handler 在 SpringBoard 内，必须看到正常 keyWindow |

⇒ v0.0.44 只在 `QPAction.m` 按 scheme 分流：`faircopy://` 调
`QPRestorePanelPreviousKeyNow()` 提前还 key，其余 URL 保持 v0.0.43 路径。
这是**一版一件事**（URL 时序分流），坏了直接 `git revert` 到 v0.0.43。

### v0.0.45：Faircopy 两步都要做

v0.0.44 真机日志：

```
[action] URL 动作先还 key（SpringBoard 内处理）
[action] url faircopy://panel ⇒ 已打开
[panel] 已收起                         ← 不是「不抢回 key」
```

先还 key 让 Faircopy 有机会亮起来，但 0.22s 的 hide 收尾又 `makeKeyWindow`
把 key 抢回 —— 于是面板还是没留住。v0.0.43 是「先发后不抢」，v0.0.44 是
「先还但仍抢」，两次各做对一半。

⇒ v0.0.45 的 `faircopy://` 分支**同时**做两件事：

1. `QPRestorePanelPreviousKeyNow()` —— 发 URL 前先还 key；
2. `QPMarkURLActionPending()` —— 让 0.22s 的 hide 收尾跳过 `makeKeyWindow`。

微信分支不变（先发、后不抢）。一版一件事，坏了直接 `git revert` 到 v0.0.44。

### v0.0.46：不再猜 key 时序，改换 URL 打开方式

0.0.43/44/45 三版都在「谁拿着 key window」上打转：0.0.43 先发后不抢、0.0.44
先还仍抢（真机推翻）、0.0.45 先还且不抢（尚无结论）。继续沿这个方向猜第四版的
性价比已经很低 ⇒ 这一版换到**打开方式本身**，也正是「看 GitHub 现成例子」的结论：

- `MakrSas/LineageQS`、`HearseDev/3developer` 在 SpringBoard 里打开 `prefs:` / Filza
  都优先用私有的 `-[UIApplication applicationOpenURL:]`；
- 公开 `openURL:options:completionHandler:` 从 SpringBoard **内部**发出去要先经一层
  转发，调用方读到的激活上下文未必是「从桌面点开」那一套；私有入口就是 SpringBoard
  自己收 URL 的地方，更接近真实点击。

实现（**只改一处**：URL 打开方式）：

1. `QPAction.m` 新增 `QPOpenURLViaSpringBoardPrivate()`，调用前用
   `method_getTypeEncoding` 把签名压成 `v@:@` 校验 —— 猜错参数会 SIGSEGV，`@try` 兜不住；
   签名不匹配就打日志并回落公开 API（行为等价于 0.0.45，不会更糟）。
2. URL 分支里**只有 `faircopy://`** 先走这条私有路由；微信 `weixin://` 一个字没动，
   必须保持 0.0.43 那套已知不触发 AppProtect 崩溃的上下文。
3. 附一行**纯只读**现场：0.8s 后打印当时所有窗口的**类名**（只取 `NSStringFromClass`，
   绝不读 `description` —— 对未知对象发 description 会遍历视图树/摸锁，诊断件自己把
   SpringBoard 卡死）。这是三版以来唯一没量过的量：Faircopy 窗口到底亮没亮、键盘窗口在不在。

验收看两行：

```
[action] faircopy: SpringBoard 私有路由
[action] faircopy 现场窗口: …        ← 有没有 Faircopy 自己的窗口？UIRemoteKeyboardWindow 在不在？
```

若第一行没出现，说明 `applicationOpenURL:` 签名不是 `v@:@` ⇒ 已经安全回落，别在这版上继续调；
若第一行出现但现场没有 Faircopy 窗口，病因就不在 QuickPanel 的 key 时序上，下一版别再猜 key。

微信路径必须**同时回归**：0.35s 那次让 AppProtect 在 SpringBoard SIGSEGV，不能重演。
一版一件事，坏了直接 `git revert` 到 v0.0.45。

### v0.0.47：推翻前四版，全撤回到旧 0.0.43 那一套

真机反馈：「**回退前的 0.0.43 除了首次打开有问题，之后的还行；回退后重搞的这么多反而不行**」。

⇒ 归因确认：**方向从头就错了**。0.0.43/44/45/46 四版一直在「谁拿 key window」
上打转（先发后不抢 / 先还 key / 两步都做 / 私有路由），全是被误导的尝试。
真病灶在更早的 `54f80d0`「回退到 0.0.41」那一刀——它把旧 0.0.42/0.0.43
**整个**撤销，连同两个当时就为解决这些症状做的能力一起砍掉：

1. **`openSensitiveURL:withOptions:` 优先**（旧 `QPAction.m`）：SpringBoard 进程里，
   公开 `openURL:options:completionHandler:` 对某些 URL 只回 `success=NO`，界面上就是
   「点了没反应」。LaunchServices 敏感入口才发得出去。
2. **`QPDismissKeyboard()`**（`sendAction:resignFirstResponder to:nil`）：设置页输入框
   被 `reloadData` 移出视图树后成了**孤儿 firstResponder**，`endEditing:` 再也找不到它，
   键盘被下一次任意触摸反复顶起来 ⇒「点面板任何地方都弹键盘」。旧版在
   点格子 / hide 收尾 / 展开 / 设置页共 5 处调它。

此外旧 0.0.43 还有 `hide` 看窗口实测 + 超时兜底（`finishHiding`）、
`show` 前 `bringSubviewToFront:_panel.view` —— 治「状态布尔脱钩 ⇒ 面板收不起来 +
清理全失效」和「残留层级盖住 ⇒ 点哪都没反应只弹键盘」。这些也一并恢复。

实现：**5 个源文件整体回退到 commit `1dc3a48`**（QPAction.h/m、QPPanel.h/m、
QPSettings.m），版本号单独升 0.0.47。回退前已核实：这 5 个文件之外两版完全一致、
新增 key 符号无外部引用 ⇒ 不会破坏编译。判据把 key 四版的针翻成 **absent**、
把恢复的两个能力翻成 **present**（旧包跑必红，有分辨力）。

为什么"首次打开仍可能不行"：Faircopy 冷启动时 handler 未注册好，首次发 URL 没人接；
App 热起来之后就能接 —— 这与 key window 无关，不再试图用时序去修首开。

一版一件事，坏了直接 `git revert` 到 v0.0.46（那版留着 key 时序，可按需再取）。

### v0.0.48：打开慢 + 期间点不动 —— 敏感入口对第三方 URL 是白跑一趟同步 IPC

真机反馈：「可以打开，就是打开有些慢，在打开期间什么都操作不了」+ qp.log。
日志给出的硬证据（顺序本身就是病灶）：

```
[action] url faircopy://panel ⇒ 敏感入口 被拒     ← 同步 XPC 在这里占住主线程
[panel] 已收起                                   ← hide 动画 completion 被顶到 IPC 之后
[action] url faircopy://panel ⇒ 已打开            ← 真正打开靠的是回落那步公开 openURL
```

`weixin://` 三次、faircopy 两次，**敏感入口每次都被拒**，没有一次成功发出。
⇒ 这趟 `openSensitiveURL:withOptions:` 是同步跨进程调用，对第三方 scheme 纯白跑，
还同步阻塞主线程（同文件的 `app` 动作早就因同样的同步 IPC 丢到后台队列了，URL 动作漏了）。
用户看到的"慢 + 期间点不动"= 主线程被这趟注定被拒的 XPC 占住，收起动画走不完。

⇒ v0.0.48 只改一处：给敏感入口加 scheme 白名单 —— 只有 `prefs:` / `App-Prefs:`
这类**系统敏感 URL** 才走它（那才是它唯一有意义的场景）；`faircopy://` / `weixin://`
等第三方 scheme 直接走公开 `openURL:`。
⚠️ **公开 `openURL:` 那行一字不动** ⇒ 能不能打开完全不受影响，只去掉白等 + 主线程阻塞。
失败仍走 `QPFailFeedback` 抖动反馈，不会静默。

一版一件事，坏了直接 `git revert` 到 v0.0.47。

### v0.0.49：v0.0.48 是退步，精确撤销回 0.0.47

真机反馈（0.0.48）：「faircopy://panel 打不开；首次微信进安全模式，之后才正常」。
日志两个硬证据：

1. **两个 session**：`pid=79558 12:46:11` → 首次微信 URL → `pid=79617 12:46:59`
   —— 48 秒后 SpringBoard 重启（安全模式）。0.0.47 那份日志只有一个 session，不崩。
2. faircopy 四次全部「已打开」却打不开 —— 再次印证 completion 的 `success=YES`
   **只代表系统受理了 URL，不代表 handler 展示了界面**（别拿这行当成功判据）。

**我错在**：0.0.48 看到「敏感入口 被拒」就认定那趟 `openSensitiveURL:withOptions:`
是白等、还阻塞主线程，于是用 scheme 白名单跳过它。真机证明它**是必要前摇**——
返回 NO 只说明没从那条发出，但它触发了 LaunchServices 的 handler 解析/预热，
是后面公开 `openURL:` 能成功的前提。砍掉它 ⇒ faircopy 打不开、微信首开崩。
（这正是「已返回 ≠ 它做了」的反面案例：返回失败 ≠ 没做事。）

⇒ v0.0.49 只做一件事：把 `QPAction.m` 精确回退到 0.0.47（逐字节一致），
撤销白名单；其余文件不动。判据把 0.0.48 的两条针翻 **absent**。
「慢」这一版**不处理**——0.0.47 已知能打开，先把可用性恢复；慢是另一个议题，
且必须先量到耗时才动手，不再凭日志顺序猜（连续两版猜测的教训）。

一版一件事，坏了直接 `git revert` 到 v0.0.48。

### v0.0.50：敏感入口探测换线程（保留调用，不占主线程）+ 耗时日志

真机反馈（0.0.49）：「url 动作打开还是慢，**每次都慢**；其他类型动作（app）**首次慢、
之后正常**」。这两个症状机制完全不同，日志也分得开：

| 动作 | 日志 | 频率 | 机制 |
|---|---|---|---|
| url | 每次都有「敏感入口 被拒」 | 每次都慢 | 同步 XPC 在主线程，每次都白等到被拒 |
| app | `SBSLaunch err=0` | 首次慢、之后正常 | App 冷启动本身；tweak 早把它丢后台了，不阻塞 |

0.0.49 同时确认修好了安全模式问题：`ctor: 0.0.49` 的 session 之后没有紧跟的重启。

⇒ 修法：**保留**那趟探测（0.0.48 证明砍掉就打不开），只把它挪到
`dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0)`。依据不是猜：
同文件的 app 分支早就在后台队列里调 `LSApplicationWorkspace` 的另一个方法
（`openApplicationWithBundleID:`），长期稳定 ⇒ 这个类的方法后台调用安全。
探测完成后 `dispatch_async(main)` 再发公开 `openURL:` —— **顺序不变**
（探测在前、公开入口在后），这个先后正是 handler 能被唤起的前提。

⚠️ `[timing]` 日志是这一版的**验证手段**（只读、不改行为）：「每次都慢」到底慢在探测、
还是慢在公开入口发起/回调，必须靠这组数字说清。已经凭日志顺序猜错两版（0.0.48 / 早期
key 时序），这次先拿数。

```
[timing] 入口 t=…
[timing] 后台敏感入口 被拒 +XXms      ← 探测耗时
[timing] 公开入口发起 +XXms           ← 回主线程的开销
[action] url … ⇒ 已打开 +XXms          ← 到 completion 的总耗时
```

一版一件事，坏了直接 `git revert` 到 v0.0.49。

### v0.0.51：探测返回值是假阳性，公开入口必须无条件发

真机 0.0.50：「微信首开进安全模式，之后正常；**faircopy 打不开**」+ `[timing]` 日志。
时长分布：`70 / 217 / 704 / 37 / 38 / 140 ms`（704ms 是新 session 的第一个 url 动作 ⇒
LaunchServices 冷启动，之后 37~38ms）。

日志揭穿的关键事实 —— **同一 API 换线程，返回值反了**：

| 版本 | 探测线程 | 探测返回 | 是否走公开 openURL | 结果 |
|---|---|---|---|---|
| 0.0.47 / 0.0.49 | 主线程 | **NO（被拒）** | 走了 | 能打开 |
| **0.0.50** | **后台队列** | **YES（已发出）** | ❌ `if (ok) return` 跳过 | **打不开 / 微信崩** |

⇒ 后台那个 `YES` 是**假阳性**，它根本没把 App 拉起来。0.0.50 信了这个谎，
`if (ok) return;` 跳过唯一真正有效的一步 ⇒ faircopy 打不开、微信绕开正常唤起路径又崩。
**返回 YES ≠ 打开了** —— 比「返回 NO ≠ 没做事」更坑。

顺带确认 0.0.50 确实解开了主线程阻塞（日志里 `[panel] 已收起` 能插在探测前后正常完成），
所以线程改动本身是对的，错的只是拿返回值当门。

⇒ v0.0.51 只改一处：**去掉 `if (ok) return;`**。探测继续留后台（保留预热、不卡主线程），
返回值只记账、不作判据；跑完无论回什么都回主线程发公开 `openURL:`。
延迟仍是探测本身的 37~704ms（0.0.48 已证明「不探测就打不开」，这段省不掉），
要再压只能做预热，下一版再看数据。

一版一件事，坏了直接 `git revert` 到 v0.0.50。

### v0.0.52：四种发法全无效 ⇒ 改问「系统认不认这个 scheme」（纯诊断）

真机 0.0.51：「faircopy://panel 还是不行」。日志里 faircopy 四次**全部** `已打开`
（`success=YES`），但下一次唤面板时 `prevKey=SBHomeScreenWindow` ⇒ **Faircopy 从没到前台**。
微信同样回 `已打开` 却真的起来了 ⇒ `openURL` 的 completion **也不能当「打开了」用**
（和敏感入口那个 YES 同性质，第三层假阳性）。

已排除的四种发法（全部失败）：

| 版本 | 探测 | 公开 openURL | 结果 |
|---|---|---|---|
| 0.0.48 | 跳过 | 发 | 打不开 |
| 0.0.49 | 主线程 | 发 | 打不开 |
| 0.0.50 | 后台 | 信返回值 ⇒ 跳过 | 打不开 |
| 0.0.51 | 后台 | 无条件发 | 打不开 |

四种组合都无效 ⇒ 瓶颈很可能**不在我们怎么发**，而在「系统里有没有 App 认领
`faircopy://`」。这个量从头到尾没打过，是这条链上唯一的空白。

⇒ v0.0.52 **不改任何行为**，只加只读查询：后台调
`LSApplicationWorkspace -applicationsForOpeningURL:`，打印认领该 URL 的 App bundleId。

```
[diag] 认领 faircopy://panel ⇒ (空) 没有 App 认领这个 scheme   ← 若是这行，问题不在 QuickPanel
[diag] 认领 faircopy://panel ⇒ 1 个：com.xxx.faircopy          ← 若认领正常，问题在激活/展示层
```

判读：**空** ⇒ 无论怎么 openURL 都不可能打开（去查 App 是否安装 / scheme 是否注册）；
**有认领** ⇒ 才轮到查为什么激活不生效。查询本身不 openURL、不拿返回值做判断。

一版一件事（这一版是诊断，不改行为），坏了直接 `git revert` 到 v0.0.51。

### v0.0.58：病根钉死在**最后一步** —— `ticket won, presenting` 之后 `presenter declined`

0.0.57 真机一次跑出 13 次尝试，trace 每次都是这四行，**只有最后一行两态**：

```
1797061460 88541 com.apple.springboard trigger kw=0 mode= deferred=0 sb=1
1797061461 88541 com.apple.springboard trigger kw=0 mode= deferred=1 sb=1
1797061461 88541 com.apple.springboard ticket won, presenting
1797061461 88541 com.apple.springboard presented count=1                        ← 4 次
```

```
1797061467 88541 com.apple.springboard ticket won, presenting
1797061468 88541 com.apple.springboard presenter declined, nothing reached the screen   ← 9 次
```

#### 这一串排除了之前所有猜测

| 猜想 | 结论 |
|---|---|
| 预热污染（v0.0.55） | **排除**。`FC_ForeignPanelWasJustPresented` 那道从来没被触发过 |
| 呈现计数泄漏 / 面板已在屏（`FC_PanelPresentationIsLocked`） | **排除**。从来没过，一路走到抢票 |
| 抢票失败 | **排除**。每次都是 `ticket won` |
| 注入器不在 SpringBoard | **排除**。`镜像命中 1 个：Faircopy.dylib`，`state=0(Active) keyWindow=SBHomeScreenWindow` |

真正的死点在 `Presenter+Open.swift` 的 `presentCenteredCard` 末尾：

```swift
guard let context else {
    // Could not build a context (no parent controller reachable, or the
    // selection is still ineligible after select-all).
    return false          // ← injector 这头看到的就是 "presenter declined"
}
```

`buildContext` 在 `Presenter+Context.swift` 里有五道 guard，第一道就是
`guard let parentView = fatherView.superview`、第二道 `fatherView.parentViewController`。
这套东西挂在 **SpringBoard 的主屏窗口**上，**时好时坏**，而不是我们这边任何参数能改的。

#### 所以改成「用真值闭环」

既然 0.0.57 已经能拿到「卡到屏幕」这个权威真值，就不要再猜了：

- **有卡 → 立刻停。**
- **没卡 → 再要一次**，`1.8 / 3.4 / 5.0 / 6.6s` 四档，每档用 Faircopy 官方外部触发
  `wiki.qaq.faircopy.present`（`notify_post`）。
- 第一档 1.8s：SpringBoard 那一支固定延 0.8s，真机上「成功」的广播在 **+1.17s** 到齐
  ⇒ 1.8s 才发第一枪，不会和自己撞成两张卡。
- 每档核 `gQPTrySeq`：用户又点了一次，旧梯子立刻退场（防串台）。
- 命中率按真机数据算：0.0.57 只补一次，8 次补发救回 3 次 ⇒ 单次成功 ≈ 46%；
  四档后 ≈ `1-(0.46)^5 ≈ 98%`。

另外加一条只读复刻：`presenter declined` 那条 WTILog 是
`(kw=%lu keyWindow=%d rootPresenting=%@)`，**它只进 NSLog，不进 trace**，
所以按 `keyWindow / rootVC / presented 链` 在本地（+1.2s，判定之后）重问一遍，
下一轮就能看出成败和哪个字段相关。

### v0.0.59：`presenter declined` 是**结论不是原因** —— 钩住它的两个入口，把五道 guard 的输入打出来

#### 先把 0.0.58 自己的实测数字摆出来（它没达到设计目标）

真机 5 次尝试，逐档结果：

| 尝试 | r0（URL 那一枪） | 第1档 1.8s | 第2档 ~5.4s | 第3档 ~10.4s | 结果 |
|---|---|---|---|---|---|
| 1 | declined | declined | declined | —（被打断） | **失败** |
| 2 | declined | declined | **presented** +6.47s | — | 成功 |
| 3 | declined | declined | declined | declined | **失败** |
| 4 | declined | declined | **presented** +6.54s | — | 成功 |
| 5 | declined | declined | **presented** +6.60s | — | 成功 |

三个结论，都得写下来：

1. **实际 3/5 = 60%**，不是上一版估的 98%。那个 98% 建立在「每档独立 46%」的假设上，假设错了。
2. **第 1 档 0/5 全败，第 2 档 3/5 全中** ⇒ 这不是「随机丢」，是**随时间就绪**的东西。
   所以「独立重试」这个模型从根上就不对，加档数不会线性逼近。
3. 四档实际落点是 **1.8 / 5.2 / 10.2 / 16.8s**，不是 1.8/3.4/5.0/6.6：写的是相对延时，档与档串联了。

#### 为什么四行 trace 永远只能拿到症状

`presentCenteredCard`（`Presenter+Open.swift`）里，**四类完全不同的失败**落到同一个 `return false`：

| # | 病因 | 位置 |
|---|---|---|
| ① | responder 不是 UIView / 没有 `parentViewController` | `guard let parentController = (responder as? UIView)?.parentViewController` |
| ② | `buildContext` 返回 nil | 五道 guard：superview / parentVC / `TextProxy(delegatingView:)` / `_eligibleForWritingTool` / 选中非空 |
| ③ | `present(_:animated:)` 被 UIKit **静默丢掉** | `guard didPresent else { release(); return false }` |
| ④ | injector 的兜底 `presentToolControllerStandalone:` 也失败 | `FC_MakeStandaloneAnchor` 造的全屏透明 `UITextView` 锚点 |

而这四种在 trace 里全写成 `presenter declined, nothing reached the screen` ——
**Faircopy 的细分原因只写 NSLog、不写 trace**。之前几版一直在读 trace，等于只读结论。

#### 本版做法：钩住两个入口，量调用那一刻的入参

```
[hook] presenter 入口 装上 external=1 standalone=1（只读，不改行为）
[hook] 独立入口 进：UITextView superview=SBHomeScreenView parentVC=SBHomeScreenViewController
                     window=<?> hidden=0 alpha=1.00 选中=有 editable=1 可交互=1 字数=1 tag=?
[hook] 独立入口 出 ⇒ NO 被拒（窗口 3→3；窗口没变多＝连呈现都没走到）
```

判读表：

| 日志形状 | 结论 |
|---|---|
| 独立入口的 `window=` 是**我们自己的面板窗口** | 合成锚点挂进了我们那个「只 hidden 没销毁」的窗口 ⇒ 病因 ③，改法=发 URL 前把窗口彻底摘掉 |
| `window=SBHomeScreenWindow`、`parentVC=SBHomeScreenViewController` 且仍被拒 | 病因 ③（present 被丢），改法=换掉 UIKit present 这条路 |
| 只有「外部入口」没有「独立入口」 | 锚点没造出来，病在 `FC_ForegroundKeyWindow()` 那一句 |
| `parentVC=无` / `选中=无` | 病因 ①②，病在 guard 的输入 |

⛔ 本版**不改任何行为**：hook 只记日志后原样调原实现并原值返回。

#### 一条编译坑

`parentViewController` 是 `UIView` 的**私有**属性（UIKit 内部头文件才有）。Faircopy 在 Swift
那边能用是因为它的 UIKit 接口把它暴露了；我们这边不自己声明就编不过：

```
QPAction.m:545:31: error: property 'parentViewController' not found on object of type 'UIView *'
```

运行时 `-[UIView parentViewController]` 这个选择器确实存在，自己补一份 category 声明即可，
不需要链任何私有 framework。

### v0.0.57：0.0.56 那一轮 **trace 零信息量** —— marker 没在 SpringBoard 起来时存在

0.0.56 真机日志（5 次尝试）最要紧的一行是：

```
[diag] marker 已补建 faircopy_debug（最迟下一次 respring 起 trace 才生效）
[diag] probe 起算 第 1 次 marker=有
…
[diag] trace r0 size=712 marker=有 新增 0 行      ← 5 次尝试全都 0 行
[diag] probe r0 +1.2s 卡到屏幕累计=0 次
```

#### 为什么是 0 行：marker 是「每进程首次调用时才读一次」

`FC_TraceLine` 里 `__fc_traceDecided` 让**每个进程只判断一次**标记存不存在。
日志里那句 `marker 已补建` 说明 **SpringBoard 启动时标记根本不存在** —— postinst 那条没落地
（deb 里确实带了、755、纯 LF，我在判据里也验了，就是没跑到），于是整个 SpringBoard 进程的
trace 全程关闭。所以 `新增 0 行` 既可能是「没写」，也可能是「没到那一步」——
又一次**否定值两义**。

⇒ 标记改到 **dylib 构造函数**里补：它比任何一次呈现决策都早得多，不依赖 postinst 落在哪。

#### 另一半：trace 空白本来就两义

`FC_PresentPanelWhenUsable` 开头那段状态检查**只写 `WTILog`（NSLog），不写 trace**：

```objc
if (state == UIApplicationStateActive) {
    if (!claimedInvocation && gFCWakeAt > 0 && (now - gFCWakeAt) < 1.5) { WTILog(…); return; }
    FC_PresentPanelInPlace(keyword, NO, mode);     // ← 只有这里才会写 trace
    return;
}
if (state == UIApplicationStateBackground) { WTILog(…); return; }   // ← 不写 trace
```

所以「trace 空白」= 没拦到 **或** 被这里丢掉。与其再赌一轮，不如把同样的问题在本地问一遍：

| 本地读数 | 含义 |
|---|---|
| `applicationState` | ≠ Active ⇒ 被 `FC_PresentPanelWhenUsable` 丢掉（不写 trace） |
| 复刻 `FC_ForegroundKeyWindow()` | Active 但没有 key window ⇒ `FC_ShouldPresentFaircopyPanelInPlace` 返回 NO，走了 LaunchServices |
| `_dyld_image_count` 里有 `Faircopy` / `WritingToolsInjector` | 没有 ⇒ 注入器压根没进 SpringBoard，trace 永远空白 |

另外每进程打一次 **trace 基线**（最后 12 行 + 文件年龄），这样即使本进程 trace 关着，
也能看出这文件最近是谁在写。

#### 本版唯一的行为改动：2.5s 仍无卡，补发 Faircopy 官方外部触发

`WritingToolsInjector.h` 里写着：

> **External trigger**: other tweaks (or the `faircopy://panel` URL, forwarded by AIGate)
> post this Darwin notification to summon the panel in places the system edit menu
> injection does not reach.
> `#define kFCExternalPresentNotification "wiki.qaq.faircopy.present"`

这就是给外部调用方留的正门，用 C 的 `notify_post()`（源码注释特意强调它**不需要沙箱权限**，
「works even when the shared preferences directory does not」）。

- 等到 **2.5s** 才补：SpringBoard 那一支固定延 0.8s 再判定，早了会变成两张卡
  （3.0.119 记录过这个 bug：调用方一张 + SpringBoard 0.8s 后一张）。
- **只在这一轮没收到「卡到屏幕」广播时才补，收到就绝不补，总共一次。**

### v0.0.56：「偶尔有，不是次次有」—— 先拿到每次尝试的**成败真值**，再谈原因

0.0.55 真机日志（最后一段 session，连续 6 次）全是这一串：

```
[timing] 公开入口发起 +207ms（面板窗口已消失=1，等 11 轮）
[action] url faircopy://panel ⇒ 已打开 +207ms          ← 0ms
[diag] 票据 r0 faircopy_panel_pending.json ⇒ 无
[diag] 票据 r0 faircopy_panel_claim.json  ⇒ 无
[diag] 票据 r1 … 同样两个「无」
```

而用户的判断是「**偶尔面板有出来，不是次次都有**」。

#### 那两条读数一条分辨力都没有（又一次判据自欺）

读 `yxh41/Faircopy` 源码（`WritingToolsInjector.m`，3.0.192 起）才知道：

```objc
static BOOL FC_TryClaimPanelTicket(void) {
    NSDictionary *gateway = FC_GatewayPanelClaimSync(@"claim");   // ← 先问 AIGate 网关
    if (gateway) { … gFCPanelClaimViaGateway = YES; return YES; } // ← 赢了，票在内存里
    … open(path, O_CREAT|O_EXCL) …                                // ← 只有网关不通才建文件
}
```

roothide 上 `AIGate` 的网关（`http://127.0.0.1:5540/metrics?query=claim`）一直在线
⇒ **抢到票也不建 `faircopy_panel_claim.json`**。所以「claim 无」既可能是「没走到抢票」，
也可能是「走网关抢到了」。`pending` 同样两义（只有 AIGate 那条兜底路才写，且会被它自己删）。

⇒ 同一串读数既对应成功也对应失败。这就是判据本身坏了，不是数据不够。

#### 换成两样真能分开的量

| 用途 | 来源 | 为什么可信 |
|---|---|---|
| **成败真值** | Darwin 广播 `wiki.qaq.faircopy.presented` | 源码 `FC_AnnouncePanelPresented`，只在「呈现计数 0→1」那一刻发一次，**任何路径把卡送上屏幕都会发** |
| **原因** | `faircopy_panel.log`（它自己的决策 trace） | 每个闸门各一行：`SpringBoard stands down…` / `stand down, this process already has a card up` / `stand down, the ticket belongs to another process` / `ticket won, presenting` / `presenter declined` |

trace 由 `faircopy_debug` 标记控制，而该标记**每个进程只在启动时读一次**
（源码原话：*dropping or removing it while an app is already running changes nothing
until that app is relaunched*）⇒ 必须由 deb 的 `layout/DEBIAN/postinst` 在 SpringBoard
起来之前放好。装完 respring 正好赶上。

每次尝试现在都会打出：`第 N 次` + `marker` 状态 → 1.2s / 3.2s / 8.0s 三轮
（`卡到屏幕累计=N 次` + `pending` + `trace 本次新增几行，逐行内容`）。

🔴 这一版**不改任何发送行为**，只换量法。原因很简单：前六版都是「猜一个原因就去改」，
而手上从来没有「这次到底成没成」的逐次真值 —— 所以每次只能靠用户一句「还是没出来」判胜负。

### v0.0.55：0.0.54 修对了顺序，但**前面那一枪预热会让人退让**

0.0.54 真机日志证明「等窗口消失」确实生效了：

```
[panel] 已收起
[timing] 公开入口发起 +329ms（面板窗口已消失=1，等 1 轮）
[action] url faircopy://panel ⇒ 已打开 +330ms        ← 只差 1ms
```

同一段里微信是 `发起 +214ms → 已打开 +274ms`（差 **60ms**）。1ms 与 60ms 的差别就是
「就地拦截命中」与「真走 LaunchServices 起 App」的差别，说明 **in-place 确实拦到了**，
可面板就是不出来。⇒ 顺序不是（唯一的）原因，得再往上找一层。

#### 用户的对照组（一句话省掉我六版）

> 我用 actra 这个手势插件的打开链接这个动作填这个 `faircopy://panel` 都能调用打开

**Actra 能开**。它没有自己的窗口，也**从不做任何 LaunchServices 预热**，就是干干脆脆
发一发公开 `openURL:`。而 QuickPanel 从 v0.0.20 起，每次都在前面多打一枪
`openSensitiveURL:withOptions:`（后台同步 XPC，回 `YES` = 「已发出」）。

#### 机制：预热先把 AIGate 叫醒，SpringBoard 的就地呈现于是自己退让

SpringBoard 这一支不是立刻弹，而是 `dispatch_after` **0.8s**（`kFCSpringBoardPresentationDelay`）
再以 `deferred=YES` 二次进入，然后过四道 stand down：

```objc
if (FC_ForeignPanelWasJustPresented()) return;   // ← 刚有别的面板呈现过就让开
if (FC_PanelPresentationIsLocked())    return;
if (!FC_TryClaimPanelTicket())         return;   // ← 抢票，写 faircopy_panel_claim.json
FC_PresentPanel(...);
```

预热那一枪会把 **AIGate 拉起来**（AIGate 被唤醒后主动藏起自己全部窗口、写 pending、
0.3s 后弹回调用方）⇒ `FC_ForeignPanelWasJustPresented()` 成立 ⇒ 轮到 SpringBoard
真该弹的时候它退让了 ⇒ **两边都没弹**。Actra 不预热，这个标志不成立，所以它弹得出来。

这条链同时解释了 0.0.47（主线程阻塞 37~704ms 恰好让过窗口）与 0.0.49（逐字节相同代码
却失败）—— 旧版一直是靠**偶然的阻塞时长**蒙对的。

#### 这一版怎么改

1. **第一枪改成纯净的公开 `openURL:`**，和 Actra 完全一致，一行都不多打。
2. 预热**不删**，挪到「公开入口**真的失败**才发」（`QPPreheatThenRetry`）。
   v0.0.48 的血证是「完全不调预热 ⇒ 微信首开进安全模式」，所以它必须还在，
   只是不许再跑到第一枪前面去。
3. 加一个只读探针（1.2s / 3.2s 各读一次），直接读 **Faircopy 自己的**票据文件：

| pending | claim | 含义 |
|---|---|---|
| 有 | 有 | 走的是 AIGate 兜底路，in-place 没命中 |
| 无 | 有 | 拦到了、票也抢到 ⇒ 卡在最终呈现 |
| 无 | 无 | 拦到了但一步没往下走（被 stand down） |

🔴 每条票据都带 `age`（文件年龄）。这两个是**持久文件**，上一轮留下的会一直在 ——
只打「有/无」就是一个分辨力为零的判据，`prevKey=SBHomeScreenWindow` 刚用这招骗过一整轮。

一版一件事：唯一的行为改动是「预热的位置」。坏了 `git revert` 回 v0.0.54。

### v0.0.54：真正的病灶 —— **我发 URL 的时候，自己的面板窗口还挂在屏幕上**

一切都对上了。0.0.53 的真机日志里五次尝试，**先后顺序与结果 100% 相关，一个例外都没有**：

| 动作 | `公开入口发起` 与 `已收起` 的先后 | 结果 |
|---|---|---|
| faircopy ×4 | 发起 **在前**，收起在后 | 全部打不开 |
| `weixin://…` | 收起 **在前**，发起在后 | 正常打开 |

#### 机制（读 `yxh41/Faircopy` 源码）

`WritingToolsInjector.m` 的 injector **直接 hook 了 `UIApplication` 的两个 `openURL:`**：

```objc
static BOOL FC_ShouldPresentFaircopyPanelInPlace(NSURL *url) {
    if (![url.scheme isEqualToString:@"faircopy"]) { return NO; }
    if (![url.host isEqualToString:@"panel"]) { return NO; }
    if (bundleId == @"wiki.qaq.AIGate") { return NO; }
    if (!FC_ForegroundKeyWindow()) { return NO; }     // 当前进程有前台 key window
    return YES;
}
```

命中就**就地弹面板并立刻 `completion(YES)`，AIGate 根本不启动**（所以 `已打开` 只比发送
晚 13~53ms —— 真启动一个 App 不可能这么快）。

⇒ 我发得太早时，那个「前台 key window」就是**我们自己的面板窗口**，面板被弹进这个
即将隐藏的窗口里，窗口一 `hidden = YES` 就跟着消失。微信看不出这个病，因为它只是走
LaunchServices 起 App，不往当前 key window 里弹 UI。

#### 也解释了「同一份代码，相反结论」

0.0.47 的敏感探测跑在**主线程**，白等 37~704ms。那段阻塞**恰好**把收起让了过去，
发 URL 时窗口已经隐藏 ⇒ 能打开。探测快的那些次（37ms）抢在收起前面发 ⇒ 失败。
0.0.47 与 0.0.49 代码逐字节相同却结论相反，差别就在这里：**旧版是靠偶然的阻塞时长蒙对的，
从没真正保证过顺序。**

#### 这一版怎么改（唯一的行为改动）

新增只读 `QPIsPanelWindowVisible()`（查 `_window.hidden`，**不是** `QPIsPanelOpen()` ——
那个布尔在 `hide` 一开始就翻 NO，会早发几百毫秒），发送动作改成轮询等窗口真的消失
（16ms 一跳，上限 ≈640ms），再发公开 `openURL:`。

- 超时兜底：窗口一直不消失也**必须发**，否则动作永久失效；且必须留痕
  （`面板窗口 640ms 仍未消失 ⇒ 照发`）。
- 日志新增 `公开入口发起 …（面板窗口已消失=1，等 N 轮）`，一眼能看出这次顺序对不对。

⚠️ 这一版**没有**动 Faircopy 那 0.8s 的 SpringBoard 延后（`kFCSpringBoardPresentationDelay`），
也没动敏感入口预热。那些等这次顺序修正后拿到干净数据再说。

一版一件事，坏了直接 `git revert` 到 v0.0.53。

### v0.0.53：0.0.52 量到的是「API 不存在」；更要紧的是 `prevKey=` 这个判据本身是假的

真机 0.0.52 日志（496 行，session 头在 443 行）：

```
[diag] 认领 faircopy://panel ⇒ applicationsForOpeningURL 不可用（换一条诊断）
[timing] 后台敏感入口 已发出 +385ms（仅预热，不作判据）
[timing] 公开入口发起 +454ms
[action] url faircopy://panel ⇒ 已打开 +532ms
```

⇒ **iOS 16 的 `LSApplicationWorkspace` 上没有 `applicationsForOpeningURL:`。**
0.0.52 量到的是我这边的 API 名错，不是「有没有 App 认领」，那个问题一个字都没回答。

#### 更要紧的：我上一版的判据是无效的

0.0.52 的推理建立在「`prevKey=SBHomeScreenWindow` ⇒ App 从没到前台」。拿 0.0.47 的日志
（用户反馈「可以打开」的那版）一对，第 32 行：

```
[action] url faircopy://panel ⇒ 已打开     ← 刚打开过
[panel] 已展开 … prevKey=SBHomeScreenWindow  ← 下次唤面板，还是这个值
```

**能打开的那版，`prevKey` 也是 `SBHomeScreenWindow`。** Faircopy 是面板型 App，不抢
key window —— 这个值在成功和失败时完全一样，**分辨力为零**。摘掉它。

#### 同一份代码，相反的结论 ⇒ 变量不在代码里

0.0.47 与 0.0.49 的 `QPAction.m` 逐字节相同（0.0.49 就是精确撤销 0.0.48 得来的）。
两份日志的动作链形状也完全一致：

| 版本 | faircopy 尝试次数 | 每次日志 | 用户判断 |
|---|---|---|---|
| 0.0.47 | 2 | `敏感入口 被拒` → `已打开` | 能打开 |
| 0.0.49 | 5 | `敏感入口 被拒` → `已打开` | 打不开 |

代码没变、日志没变、结论相反 ⇒ 变量在 QuickPanel 之外（App 自身状态 / 是否已在后台 /
冷启动条件）。继续在「怎么发这个 URL」上改，是没有信息量的。

#### 这一版量什么（仍然不改行为）

1. **带对照校准地问「认不认」**：`canOpenURL:` 一次量三条 —— `weixin://`（已知阳性）、
   `qp-no-such-scheme-zz://`（已知阴性）、目标。自带分母，当场把校准结论写进日志。
   只量目标一条的坏处是：读出来 NO 时区分不了「真没人注册」和「这个查询在这儿不设防」。
2. **抄一次方法表**：把 `LSApplicationWorkspace` 里含 url/app/scheme/install 的方法名全打出来
   （上限 40 条 + 总数 + 尾部「方法表 结束」checkpoint）。猜选择器名这轮已付两次代价，
   不再猜第七个。

```
[diag] 认领 faircopy://panel ⇒ 目标=YES 校准阳性(weixin)=YES 校准阴性(假scheme)=NO +2ms
[diag] 校准通过 ⇒ 目标读数可信（YES=有 App 注册该 scheme，NO=没有）
```

判定：**校准失败**（假 scheme 也 YES / weixin 也 NO）⇒ 这一版的读数也不能用，别再拿它当证据；
**校准通过 + 目标=NO** ⇒ 系统里没有任何 App 注册 `faircopy://`，问题不在 QuickPanel；
**校准通过 + 目标=YES** ⇒ scheme 注册正常，失败发生在激活/冷启动那一层。

一版一件事（这一版仍是诊断，不改行为），坏了直接 `git revert` 到 v0.0.52。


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
