#import "QPAction.h"
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <unistd.h>

// 私有类的形状**照原包抄**（从它的 __objc_methname 里读到的明文 selector：
// openApplicationWithBundleID: / lockDeviceAnimated: / sharedInstanceIfExists）。
// 只声明、不链接对应 framework：这些类在 SpringBoard 里本来就在，靠 objc runtime 找。
@interface QPLSApplicationWorkspace : NSObject
+ (instancetype)defaultWorkspace;
- (BOOL)openApplicationWithBundleID:(NSString *)bundleID;
@end

@interface QPSBLockScreenManager : NSObject
+ (instancetype)sharedInstanceIfExists;
- (BOOL)lockDeviceAnimated:(BOOL)animated;
@end

@implementation QPAction

+ (BOOL)needsConfirmForButton:(QPButton *)b {
    return [[b.action lowercaseString] isEqualToString:@"respring"];
}

+ (BOOL)performButton:(QPButton *)b {
    NSString *action = [b.action lowercaseString] ?: @"";
    NSString *value = b.value ?: @"";

    if ([action isEqualToString:@"app"]) {
        Class cls = NSClassFromString(@"LSApplicationWorkspace");
        if (!cls) { QPLog(@"[action] app 失败：LSApplicationWorkspace 不存在"); return NO; }
        QPLSApplicationWorkspace *ws = [cls defaultWorkspace];
        if (![ws respondsToSelector:@selector(openApplicationWithBundleID:)]) {
            QPLog(@"[action] app 失败：defaultWorkspace 不认识 openApplicationWithBundleID:");
            return NO;
        }
        BOOL ok = [ws openApplicationWithBundleID:value];
        QPLog(@"[action] app %@ ⇒ %@", value, ok ? @"已发出" : @"被拒");
        return ok;
    }

    if ([action isEqualToString:@"url"]) {
        NSURL *u = [NSURL URLWithString:value];
        if (!u) { QPLog(@"[action] url 失败：%@ 不是合法 URL", value); return NO; }
        [[UIApplication sharedApplication] openURL:u options:@{} completionHandler:^(BOOL success) {
            QPLog(@"[action] url %@ ⇒ %@", value, success ? @"已打开" : @"失败");
        }];
        return YES;
    }

    if ([action isEqualToString:@"lock"]) {
        Class cls = NSClassFromString(@"SBLockScreenManager");
        if (!cls) { QPLog(@"[action] lock 失败：SBLockScreenManager 不存在"); return NO; }
        QPSBLockScreenManager *m = [cls sharedInstanceIfExists];
        if (![m respondsToSelector:@selector(lockDeviceAnimated:)]) {
            QPLog(@"[action] lock 失败：不认识 lockDeviceAnimated:");
            return NO;
        }
        BOOL ok = [m lockDeviceAnimated:YES];
        QPLog(@"[action] lock ⇒ %@", ok ? @"已锁" : @"被拒");
        return ok;
    }

    if ([action isEqualToString:@"respring"]) {
        // SpringBoard 进程内退出 = 注销重启（launchd 会把它拉回来）。
        // 🔴 这是不可逆动作，调用前必须已经过 UI 确认；这里不再兜底问一次。
        QPLog(@"[action] respring —— SpringBoard 主动退出");
        exit(0);
    }

    if ([action isEqualToString:@"flashlight"]) {
        AVCaptureDevice *dev = [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeVideo];
        if (!dev || ![dev hasTorch] || ![dev isTorchAvailable]) {
            QPLog(@"[action] flashlight 失败：设备没有可用闪光灯");
            return NO;
        }
        NSError *err = nil;
        if (![dev lockForConfiguration:&err]) {
            QPLog(@"[action] flashlight 失败：lockForConfiguration %@", err.localizedDescription);
            return NO;
        }
        BOOL on = (dev.torchMode != AVCaptureTorchModeOn);
        dev.torchMode = on ? AVCaptureTorchModeOn : AVCaptureTorchModeOff;
        [dev unlockForConfiguration];
        QPLog(@"[action] flashlight ⇒ %@", on ? @"开" : @"关");
        return YES;
    }

    QPLog(@"[action] 未知动作 %@（这一版还没实现）", action);
    return NO;
}

@end
