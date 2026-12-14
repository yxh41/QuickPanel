# ===== QuickPanel · roothide Theos 构建（iOS 16，arm64e） =====
# 🔴 TARGET 16.5：theos/sdks 仓库最高只有 iPhoneOS16.5.sdk，写 16.0 会在干净 Theos 里找不到 SDK。
#    16.5 SDK 编出来、最低部署 16.0，iOS 16.0-16.7 都能跑。
# 🔴 ARCHS 带 arm64：SpringBoard 本身是 arm64e，薄 arm64e 够用；
#    但留 arm64 切片是为了以后若要把面板 UI 的一部分挪进普通 App 进程时不用改构建。
ARCHS = arm64 arm64e
TARGET = iphone:clang:16.5:16.0
THEOS_PACKAGE_SCHEME = roothide
FINALPACKAGE = 1
DEBUG = 0

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = QuickPanel
# ⚠️ application.mk / tweak.mk **不会**自动收目录里的新文件：漏一行就是
#    「编译期过、链接期 undefined symbol _OBJC_CLASS_$_XXX」。看到这种报错先查这里，别查代码。
QuickPanel_FILES = Tweak.xm QPConfig.m QPAction.m QPPanel.m QPActraProvider.m QPStore.m QPSettings.m QPTriggerZoneViewController.m QPShortcutCatalog.m QPShortcutRunner.m QPVolumeKeyTrigger.m QPAppIcon.m QPVolumeControl.m QPVolumePanel.m QPVolumeTimer.m QPIdleGuard.m QPBrightness.m
# 🔴 不写 AVFoundation：它经 auto-link 会拉进 CoreAudioTypes，而 iPhoneOS16.5.sdk 里
#    没有可用 stub ⇒ 编译过、链接期 `Could not find or use auto-linked framework`。
#    手电筒改成运行时按类名找 AVCaptureDevice（见 QPAction.m 顶部）。
# 🔴 不写 Actra / Actra.dylib：按 SDK 文档用 NSClassFromString 拿管理器，
#    协议一致性用 class_addProtocol 运行期补 ⇒ 一个 Actra 符号都不引用，未装时也能跑。
#    CoreFoundation 要链：Darwin 通知中心（CFNotificationCenter*）是它的符号。
QuickPanel_FRAMEWORKS = UIKit Foundation CoreFoundation QuartzCore
QuickPanel_CFLAGS = -fobjc-arc -Wno-unused-parameter -Wno-unused-variable -Wno-deprecated-declarations

include $(THEOS_MAKE_PATH)/tweak.mk
