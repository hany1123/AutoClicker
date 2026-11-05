//
//  ACAutoStart.h —— 【本次新增功能】随软件启动自动执行点击
//
//  触发链：dylib 被注入 → App 完成启动/进入前台 → 等待 UI 就绪 → 可配置延迟
//          → 加载脚本 → 校验 → 倒计时提示 → 自动开始执行动作列表
//
//  安全措施：总开关、目标 Bundle 过滤、进程内仅一次、最小触发间隔、
//            防重复（已有任务在跑则跳过）、脚本为空不启动、倒计时可取消、音量键急停。
//
#import "ACCommon.h"
#import "ACAction.h"

typedef NS_ENUM(NSInteger, ACAutoStartPhase) {
    ACAutoStartPhaseIdle        = 0,
    ACAutoStartPhaseWaitingUI   = 1,   // 等待主窗口就绪
    ACAutoStartPhaseCountdown   = 2,   // 延迟倒计时中
    ACAutoStartPhaseStarted     = 3,   // 已交给执行器
    ACAutoStartPhaseCancelled   = 4,   // 用户取消 / 条件不满足
    ACAutoStartPhaseFailed      = 5,   // 脚本无效等
};

@interface ACAutoStart : NSObject
+ (instancetype)shared;

@property (nonatomic, assign, readonly) ACAutoStartPhase phase;
@property (nonatomic, copy,   readonly) NSString *statusText;
@property (nonatomic, assign, readonly) NSInteger countdownLeft;   // 剩余秒数

// %ctor 里调用一次
- (void)begin;
// 手动立即触发一次（悬浮面板「立即执行」）
- (void)triggerNow;
// 取消尚未开始的自动启动（不停止已经在跑的任务）
- (void)cancelPending;
// 外部（设置面板）修改配置后刷新
- (void)refreshConfig;

@end
