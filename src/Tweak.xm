//
//  Tweak.xm —— 注入入口（Logos）
//
//  %ctor 在 dylib 被 dyld 载入目标 App 进程时执行，早于 application:didFinishLaunching:
//  因此"随软件启动自动执行"在这里注册生命周期监听，由 ACAutoStart 等待界面就绪后再开跑。
//
#import "ACCommon.h"
#import "ACConfig.h"
#import "ACAutoStart.h"
#import "ACFloatingPanel.h"
#import "ACRecorder.h"
#import "ACTaskRunner.h"
#import "ACOriginalBridge.h"
#import "HIDTouch.h"
#import <AVFoundation/AVFoundation.h>

static UIView *g_shieldView = nil;

// —— 分层诊断：注入的 HID 事件有没有走到 UIKit 的 sendEvent: ——
BOOL gACDiagTouchReached = NO;
double gACDiagDeadline = 0.0;

// —— 真实用户"三连击屏幕"急停（1.3 秒内 3 次触摸开始）——
// 只在任务运行中检测；注入中的合成触摸不计入，避免自动点击把自己停掉
static NSInteger gACStopTapCount = 0;
static double    gACStopTapLast  = 0.0;

#pragma mark - 辅助功能：防录屏 / 自动关闭弹窗

static void ACUpdateCaptureShield(void) {
    if (![NSThread isMainThread]) { dispatch_async(dispatch_get_main_queue(), ^{ ACUpdateCaptureShield(); }); return; }
    UIWindow *w = nil;
    if ([[UIApplication sharedApplication] respondsToSelector:@selector(keyWindow)]) {
        w = [UIApplication sharedApplication].keyWindow;
    }
    if (!w) return;
    BOOL need = [ACConfig shared].antiCapture && [UIScreen mainScreen].isCaptured;
    if (need && !g_shieldView) {
        g_shieldView = [[UIView alloc] initWithFrame:w.bounds];
        g_shieldView.backgroundColor = [UIColor blackColor];
        g_shieldView.userInteractionEnabled = NO;
        UILabel *l = [[UILabel alloc] initWithFrame:g_shieldView.bounds];
        l.text = @"已启用防录屏"; l.textAlignment = NSTextAlignmentCenter;
        l.textColor = [UIColor whiteColor]; l.font = [UIFont systemFontOfSize:16];
        [g_shieldView addSubview:l];
        [w addSubview:g_shieldView];
    } else if (!need && g_shieldView) {
        [g_shieldView removeFromSuperview];
        g_shieldView = nil;
    }
}

static void ACCloseSystemPopup(void) {
    if (![ACConfig shared].autoClosePopup) return;
    if (![NSThread isMainThread]) { dispatch_async(dispatch_get_main_queue(), ^{ ACCloseSystemPopup(); }); return; }
    UIWindow *w = nil;
    if ([[UIApplication sharedApplication] respondsToSelector:@selector(keyWindow)]) {
        w = [UIApplication sharedApplication].keyWindow;
    }
    UIViewController *root = w.rootViewController;
    if (!root) return;
    UIViewController *p = root.presentedViewController;
    // 只关闭系统样式弹窗，应用自身的设置面板不误伤
    while (p) {
        BOOL isOurs = [p isKindOfClass:[UIAlertController class]] &&
                      [((UIAlertController *)p).title containsString:@"连点器"];
        if (!isOurs) {
            [p dismissViewControllerAnimated:YES completion:nil];
            ACLog(@"已自动关闭弹出界面：%@", NSStringFromClass([p class]));
            return;
        }
        p = p.presentedViewController;
    }
}

#pragma mark - Hooks

%hook UIApplication

// 触摸录制：把宿主 App 的所有触摸事件转发给录制管理器
- (void)sendEvent:(UIEvent *)event {
    if ([ACRecorder shared].recording) [[ACRecorder shared] handleEvent:event];
    // 诊断窗口内收到任何触摸事件 = 注入事件成功到达 UIKit
    if (gACDiagDeadline > 0 && [[NSProcessInfo processInfo] systemUptime] < gACDiagDeadline
        && event.allTouches.count > 0) {
        gACDiagTouchReached = YES;
    }
    // 用户真实三连击 = 急停（音量键收不到时的可靠兜底）
    if ([ACTaskRunner shared].running && ![HIDTouch syntheticTouchInFlight]) {
        for (UITouch *t in event.allTouches) {
            if (t.phase != UITouchPhaseBegan) continue;
            double now = [[NSProcessInfo processInfo] systemUptime];
            if (now - gACStopTapLast > 1.3) gACStopTapCount = 0;
            gACStopTapLast = now;
            if (++gACStopTapCount >= 3) {
                gACStopTapCount = 0;
                [ACTaskRunner emergencyStop];
                break;
            }
        }
    }
    %orig;
}

// 拦截浏览器跳转（复刻原版「拦截浏览器跳转」）
- (void)openURL:(NSURL *)url options:(NSDictionary<NSString *, id> *)options
completionHandler:(void (^)(BOOL success))completion {
    if ([ACConfig shared].blockJump) {
        NSString *scheme = url.scheme.lowercaseString;
        if ([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"] ||
            [scheme isEqualToString:@"itms-apps"]) {
            ACLog(@"拦截跳转：%@", url.absoluteString);
            if (completion) completion(NO);
            return;
        }
    }
    %orig;
}

%end

// 广告加速（复刻原版「广告加速」）
%hook AVPlayer
- (void)setRate:(float)rate {
    if ([ACConfig shared].adSpeed && rate > 0) {
        %orig(16.0);
    } else {
        %orig;
    }
}
%end

%ctor {
    @autoreleasepool {
        ACLog(@"dylib 载入，Bundle = %@", [[NSBundle mainBundle] bundleIdentifier]);

        ACConfig *cfg = [ACConfig shared];
        (void)cfg;

        // 挂钩原版连点器（若同时注入）：捕获原版执行器/面板实例，供自动执行调用
        [ACOriginalBridge installHooks];

        // 触摸注入层预热（解析 IOHIDEvent 符号）
        (void)[HIDTouch shared];

        // 【新增功能】注册随软件启动自动执行
        [[ACAutoStart shared] begin];

        // 悬浮面板（内部异步等待主窗口）
        [[ACFloatingPanel shared] show];

        // 防录屏（公开 API，被录屏/投屏时遮挡内容）
        [[NSNotificationCenter defaultCenter] addObserverForName:UIScreenCapturedDidChangeNotification
            object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
                ACUpdateCaptureShield();
            }];

        // 自动关闭系统弹出（每 2 秒扫一次）
        [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *t) {
            ACCloseSystemPopup();
        }];

        // 配置变更后刷新样式
        [[NSNotificationCenter defaultCenter] addObserverForName:kACNotifySettingsChanged
            object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
                ACUpdateCaptureShield();
            }];
    }
}
