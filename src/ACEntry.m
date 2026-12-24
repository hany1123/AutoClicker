//
//  ACEntry.m —— 注入入口（纯 Objective-C / 无 Logos / 无 CydiaSubstrate）
//
//  与旧 Tweak.xm 的等价替换：
//    %ctor          → __attribute__((constructor))
//    %hook / %orig  → method_getImplementation + method_setImplementation
//  产物因此不再链接 CydiaSubstrate.framework，宿主做 dyld 镜像枚举时
//  少掉最硬的一条越狱/注入指纹（libluna、AdBlock 这类正常 dylib 都没有它）。
//
//  编译期开关 AC_NO_SYSTEM_HOOKS：
//    完全不碰 UIApplication / AVPlayer 的方法，用于 A/B 定位宿主反作弊
//    究竟是抓「系统方法 hook」还是抓「镜像 / 依赖 / 内容」。
//
//  constructor 在 dylib 被 dyld 载入目标 App 进程时执行，早于
//  application:didFinishLaunching:，所以「随软件启动自动执行」在这里
//  注册生命周期监听，由 ACAutoStart 等界面就绪后再开跑。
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
#import <objc/runtime.h>

static UIView *g_shieldView = nil;

// —— 分层诊断：注入的 HID 事件有没有走到 UIKit 的 sendEvent: ——
BOOL   gACDiagTouchReached = NO;
double gACDiagDeadline     = 0.0;

#pragma mark - 辅助功能：防录屏 / 自动关闭弹窗

static void ACUpdateCaptureShield(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ ACUpdateCaptureShield(); });
        return;
    }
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
        l.text = @"已启用防录屏";
        l.textAlignment = NSTextAlignmentCenter;
        l.textColor = [UIColor whiteColor];
        l.font = [UIFont systemFontOfSize:16];
        [g_shieldView addSubview:l];
        [w addSubview:g_shieldView];
    } else if (!need && g_shieldView) {
        [g_shieldView removeFromSuperview];
        g_shieldView = nil;
    }
}

static void ACCloseSystemPopup(void) {
    if (![ACConfig shared].autoClosePopup) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ ACCloseSystemPopup(); });
        return;
    }
    UIWindow *w = nil;
    if ([[UIApplication sharedApplication] respondsToSelector:@selector(keyWindow)]) {
        w = [UIApplication sharedApplication].keyWindow;
    }
    // 插件窗口上 present 的界面（动作编辑弹窗 / 识字测试结果 / 识图测试结果 / 图片预览）
    // 一律不动。旧逻辑靠「标题含连点器」认自己人，而这些弹窗标题都不含，
    // 每 2 秒会被自动关掉 —— 表现就是「识字测试点了没反应 / 文字识别不出来」。
    if ([[w accessibilityIdentifier] isEqualToString:@"LBB5_AC_WINDOW"]) return;
    UIViewController *root = w.rootViewController;
    if (!root) return;
    UIViewController *p = root.presentedViewController;
    // 只关闭系统 alert/actionSheet 样式的弹窗；宿主自定义页面（登录/支付/权限）
    // 一律不动，避免「自动关闭系统弹出界面」误伤宿主业务。
    while (p) {
        BOOL isSystemAlert = [p isKindOfClass:[UIAlertController class]];
        BOOL isOurs = isSystemAlert &&
                      ([((UIAlertController *)p).title containsString:@"连点器"] ||
                       [p.view.accessibilityIdentifier hasPrefix:@"LBB5_AC"]);
        if (isSystemAlert && !isOurs) {
            [p dismissViewControllerAnimated:YES completion:nil];
            ACLog(@"已自动关闭系统弹窗：%@", NSStringFromClass([p class]));
            return;
        }
        p = p.presentedViewController;
    }
}

#ifndef AC_NO_SYSTEM_HOOKS
#pragma mark - 系统方法挂钩（纯 Objective-C runtime，不经过 Substrate）

// 原始 IMP，等价于 Logos 的 %orig
static void (*sOrigSendEvent)(id, SEL, UIEvent *) = NULL;
static void (*sOrigOpenURL)(id, SEL, NSURL *, NSDictionary *, void (^)(BOOL)) = NULL;
static void (*sOrigSetRate)(id, SEL, float) = NULL;

// 真实用户「三连击屏幕」急停（1.3 秒内 3 次触摸开始）
// 只在任务运行中检测；注入中的合成触摸不计入，避免自动点击把自己停掉
static NSInteger gACStopTapCount = 0;
static double    gACStopTapLast  = 0.0;

static void ACSendEventImp(id self, SEL _cmd, UIEvent *event) {
    if ([ACRecorder shared].recording) [[ACRecorder shared] handleEvent:event];

    // 诊断窗口内收到任何触摸事件 = 注入事件成功到达 UIKit
    if (gACDiagDeadline > 0 &&
        [[NSProcessInfo processInfo] systemUptime] < gACDiagDeadline &&
        event.allTouches.count > 0) {
        gACDiagTouchReached = YES;
    }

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
    if (sOrigSendEvent) sOrigSendEvent(self, _cmd, event);
}

static void ACOpenURLImp(id self, SEL _cmd, NSURL *url,
                         NSDictionary<NSString *, id> *options,
                         void (^completion)(BOOL success)) {
    if ([ACConfig shared].blockJump) {
        NSString *scheme = url.scheme.lowercaseString;
        if ([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"] ||
            [scheme isEqualToString:@"itms-apps"]) {
            ACLog(@"拦截跳转：%@", url.absoluteString);
            if (completion) completion(NO);
            return;
        }
    }
    if (sOrigOpenURL) sOrigOpenURL(self, _cmd, url, options, completion);
}

static void ACSetRateImp(id self, SEL _cmd, float rate) {
    float realRate = ([ACConfig shared].adSpeed && rate > 0) ? 16.0f : rate;
    if (sOrigSetRate) sOrigSetRate(self, _cmd, realRate);
}

static void ACInstallSystemHooks(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Method m = class_getInstanceMethod([UIApplication class], @selector(sendEvent:));
        if (m) {
            sOrigSendEvent = (void (*)(id, SEL, UIEvent *))method_setImplementation(m, (IMP)ACSendEventImp);
        }
        m = class_getInstanceMethod([UIApplication class],
                                    @selector(openURL:options:completionHandler:));
        if (m) {
            sOrigOpenURL = (void (*)(id, SEL, NSURL *, NSDictionary *, void (^)(BOOL)))
                           method_setImplementation(m, (IMP)ACOpenURLImp);
        }
        Class av = NSClassFromString(@"AVPlayer");
        if (av) {
            Method mr = class_getInstanceMethod(av, @selector(setRate:));
            if (mr) {
                sOrigSetRate = (void (*)(id, SEL, float))method_setImplementation(mr, (IMP)ACSetRateImp);
            }
        }
        ACLog(@"系统方法挂钩已安装（纯 runtime）");
    });
}
#endif // AC_NO_SYSTEM_HOOKS

#pragma mark - 入口

__attribute__((constructor))
static void ACEntryInit(void) {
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

#ifndef AC_NO_SYSTEM_HOOKS
        // 错开 dyld / +load 阶段的镜像扫描，等 runloop 起来后再挂钩系统方法
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            ACInstallSystemHooks();
        });
#endif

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
