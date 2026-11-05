//
//  ACOriginalBridge.m —— 运行时桥接原版「老贝贝连点器 5.0」执行引擎
//
//  原理：原版 dylib 同时注入同一进程时，其 ObjC 类（中文类名）已注册进运行时。
//  我们通过 NSClassFromString + KVC + objc_msgSend 直接驱动它的执行器，
//  点击注入 100% 走原版代码路径（在用户设备实证可用）。
//
//  原版属性类型（逆向 property attribute 确认）：
//    类型/执行次数/每次动作等待时间/点击按下时长/长按按下时长/双击按下时长/
//    双击间隔时长/滑动步数/滑动时间/等待时间 = 整数（毫秒，原版引擎内部
//    就有「可取消等待毫秒:」方法，单位为毫秒）
//    坐标X/坐标Y/滑动起点X/Y/滑动终点X/Y = double
//    已设置坐标/已设置滑动坐标 = BOOL
//
#import "ACOriginalBridge.h"
#import "ACAction.h"
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <unistd.h>

static NSString * const kACExecClassName  = @"整体任务执行器";
static NSString * const kACActionClassName = @"动作模型";

// 我们启动的原版执行器实例（桥接生命周期内持有）
static id sACRunningExec = nil;

@implementation ACOriginalBridge

#pragma mark - 可用性

+ (BOOL)originalAvailable {
    return NSClassFromString(kACExecClassName) != nil
        && NSClassFromString(kACActionClassName) != nil;
}

#pragma mark - 动作模型转换（KVC 写入原版中文属性）

// 逐个 key 尝试设置，key 不存在/类型不符时静默跳过（不同版本属性可能有差异）
static void ACSetIfPossible(id obj, NSString *key, id value) {
    if (!value) return;
    @try { [obj setValue:value forKey:key]; } @catch (NSException *e) { (void)e; }
}

+ (id)buildOriginalActionFrom:(ACAction *)a {
    Class actionCls = NSClassFromString(kACActionClassName);
    if (!actionCls) return nil;
    id act = [[actionCls alloc] init];
    if (!act) return nil;

    ACSetIfPossible(act, @"类型", @(a.type));
    ACSetIfPossible(act, @"备注", a.note ?: @"");
    ACSetIfPossible(act, @"执行次数", @(MAX(1, a.repeatCount)));
    ACSetIfPossible(act, @"每次动作等待时间", @(MAX(0, a.perActionWaitMs)));

    switch (a.type) {
        case ACActionTypeTap: {
            // 多点点击：原版用「坐标点列表」；单点用坐标X/Y
            if (a.points.count > 1) {
                NSMutableArray *pts = [NSMutableArray array];
                for (NSValue *v in a.points) {
                    CGPoint p = v.CGPointValue;
                    [pts addObject:[NSString stringWithFormat:@"%.2f,%.2f", p.x, p.y]];
                }
                ACSetIfPossible(act, @"坐标点列表", pts);
            }
            ACSetIfPossible(act, @"坐标X", @(a.x));
            ACSetIfPossible(act, @"坐标Y", @(a.y));
            ACSetIfPossible(act, @"已设置坐标", @(YES));
            ACSetIfPossible(act, @"点击按下时长", @(MAX(0, a.tapHoldMs)));
            break;
        }
        case ACActionTypeDoubleTap: {
            ACSetIfPossible(act, @"坐标X", @(a.x));
            ACSetIfPossible(act, @"坐标Y", @(a.y));
            ACSetIfPossible(act, @"已设置坐标", @(YES));
            ACSetIfPossible(act, @"双击按下时长", @(MAX(0, a.doubleTapHoldMs)));
            ACSetIfPossible(act, @"双击间隔时长", @(MAX(0, a.doubleTapGapMs)));
            break;
        }
        case ACActionTypeLongPress: {
            ACSetIfPossible(act, @"坐标X", @(a.x));
            ACSetIfPossible(act, @"坐标Y", @(a.y));
            ACSetIfPossible(act, @"已设置坐标", @(YES));
            ACSetIfPossible(act, @"长按按下时长", @(MAX(0, a.longPressMs)));
            break;
        }
        case ACActionTypeSwipe: {
            ACSetIfPossible(act, @"滑动起点X", @(a.swipeStart.x));
            ACSetIfPossible(act, @"滑动起点Y", @(a.swipeStart.y));
            ACSetIfPossible(act, @"滑动终点X", @(a.swipeEnd.x));
            ACSetIfPossible(act, @"滑动终点Y", @(a.swipeEnd.y));
            ACSetIfPossible(act, @"已设置滑动坐标", @(YES));
            ACSetIfPossible(act, @"滑动步数", @(MAX(1, a.swipeSteps)));
            ACSetIfPossible(act, @"滑动时间", @(MAX(0, a.swipeDurationMs)));
            break;
        }
        case ACActionTypeWait: {
            ACSetIfPossible(act, @"等待时间", @(MAX(0, a.waitMs)));
            break;
        }
        default:
            break;   // 识别类/录制类不在桥接范围（见 startWithActions 的过滤）
    }
    return act;
}

#pragma mark - 启动 / 停止 / 状态

+ (NSInteger)startWithActions:(NSArray<ACAction *> *)actions
                 overallTimes:(NSInteger)times
                        error:(NSString **)err {
    if (![self originalAvailable]) {
        if (err) *err = @"原版连点器未同时注入";
        return 1;
    }

    // 识别类（识图/识色/识字）和录制类动作依赖原版自己的模板数据/事件流，
    // 桥接传不过去，先过滤；全被滤掉则明确报错而不是空跑
    NSMutableArray *supported = [NSMutableArray array];
    NSMutableArray *skipped   = [NSMutableArray array];
    for (ACAction *a in actions) {
        if (a.type == ACActionTypeTap || a.type == ACActionTypeDoubleTap ||
            a.type == ACActionTypeLongPress || a.type == ACActionTypeSwipe ||
            a.type == ACActionTypeWait) {
            [supported addObject:a];
        } else {
            [skipped addObject:a];
        }
    }
    if (skipped.count) {
        ACLog(@"桥接模式跳过 %lu 个识别/录制类动作（这些只能用自带引擎，而自带引擎当前不可点）",
              (unsigned long)skipped.count);
    }
    if (!supported.count) {
        if (err) *err = @"动作列表里没有可桥接的动作（只支持点击/双击/长按/滑动/等待）";
        return 2;
    }

    // 转换成原版动作模型
    NSMutableArray *origActions = [NSMutableArray array];
    for (ACAction *a in supported) {
        id oa = [self buildOriginalActionFrom:a];
        if (oa) [origActions addObject:oa];
    }
    if (!origActions.count) {
        if (err) *err = @"原版动作模型构造失败";
        return 3;
    }

    // 原版执行器可能涉及 UI 状态，统一切主线程再启动
    __block NSInteger result = 0;
    __block NSString *errText = nil;
    void (^startBlock)(void) = ^{
        if (sACRunningExec) {   // 已有一个桥接任务在跑，先停掉
            [self stopExecution];
        }
        @try {
            Class execCls = NSClassFromString(kACExecClassName);
            id exec = [[execCls alloc] init];
            if (!exec) { errText = @"原版执行器创建失败"; result = 4; return; }

            // 预设当前动作列表（原版执行器 UI 状态同步用）
            @try { [exec setValue:origActions forKey:@"当前动作列表"]; } @catch (NSException *e) { (void)e; }

            void (*msgStart)(id, SEL, id, NSInteger) =
                (void (*)(id, SEL, id, NSInteger))objc_msgSend;
            msgStart(exec,
                     NSSelectorFromString(@"开始执行动作列表:整体次数:"),
                     origActions,
                     times);   // 0 = 无限循环（与原版语义一致）

            sACRunningExec = exec;
            result = 0;
        } @catch (NSException *e) {
            errText = [NSString stringWithFormat:@"原版执行异常: %@", e.reason ?: e.name];
            sACRunningExec = nil;
            result = 5;
        }
    };
    if ([NSThread isMainThread]) startBlock();
    else dispatch_sync(dispatch_get_main_queue(), startBlock);

    if (err) *err = errText;
    return result;
}

+ (void)stopExecution {
    id exec = sACRunningExec;
    sACRunningExec = nil;
    if (!exec) return;
    void (^stopBlock)(void) = ^{
        @try {
            void (*msgStop)(id, SEL) = (void (*)(id, SEL))objc_msgSend;
            msgStop(exec, NSSelectorFromString(@"停止执行"));
        } @catch (NSException *e) { (void)e; }
    };
    if ([NSThread isMainThread]) stopBlock();
    else dispatch_sync(dispatch_get_main_queue(), stopBlock);
}

+ (BOOL)isRunning {
    id exec = sACRunningExec;
    if (!exec) return NO;
    @try {
        BOOL (*msgBool)(id, SEL) = (BOOL (*)(id, SEL))objc_msgSend;
        return msgBool(exec, NSSelectorFromString(@"正在执行"));
    } @catch (NSException *e) {
        return NO;
    }
}

@end
