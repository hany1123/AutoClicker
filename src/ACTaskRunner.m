//
//  ACTaskRunner.m
//
#import "ACTaskRunner.h"
#import "HIDTouch.h"
#import "ACRecognition.h"
#import "ACRecorder.h"
#import "ACConfig.h"
#import "ACFloatingPanel.h"
#import "ACAutoStart.h"
#import "ACOriginalBridge.h"
#import <unistd.h>

@interface ACTaskRunner () {
    dispatch_queue_t _queue;
    BOOL _stopRequested;
    NSInteger _round;
    BOOL _monitorActive;      // 自动停止监视器是否在运行
    NSInteger _monitorGen;    // 停止时 +1，让旧监视循环立即退出
    NSInteger _lastToastRound; // 同一轮只弹一次失败提示，避免刷屏
    BOOL _roundBreakRequested; // 「停止」动作设为只结束本轮时，跳过本轮剩余动作
    NSTimeInterval _actionDeadlineUptime; // 当前动作的绝对截止时间（systemUptime），OCR 也受它约束
    NSInteger _screenMatchState; // 0=未校验 1=识别命中界面匹配 -1=识别未命中界面不匹配（禁盲点）
}
@property (nonatomic, assign, readwrite) BOOL running;
@property (nonatomic, assign, readwrite) NSInteger currentRound;
@property (nonatomic, assign, readwrite) NSInteger failedActionCount;
@property (nonatomic, strong) NSArray<ACAction *> *currentActions;

// runAction 返回该动作是否执行成功；未命中/越界/异常都算失败，交给上层容错循环
- (BOOL)runAction:(ACAction *)a depth:(NSInteger)depth;
// 在「等待超时」窗口内执行单个动作，失败/超时一律跳过并返回 NO，绝不停脚本
- (BOOL)runOneAction:(ACAction *)a depth:(NSInteger)depth
             ordinal:(NSUInteger)ord total:(NSUInteger)total;
- (void)setHintOnMain:(NSString *)s;
- (void)noteActionFailure:(ACAction *)a reason:(NSString *)reason;
@end

@implementation ACTaskRunner

+ (instancetype)shared {
    static ACTaskRunner *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[ACTaskRunner alloc] init]; });
    return s;
}

- (instancetype)init {
    if (self = [super init]) {
        _queue = dispatch_queue_create("cn.lbb5.taskrunner", DISPATCH_QUEUE_SERIAL);
        _overallRepeat = 0;
        _currentActions = @[];
    }
    return self;
}

- (void)toggleWithActions:(NSArray<ACAction *> *)actions overallRepeat:(NSInteger)repeat {
    if (self.running) [self stop];
    else [self startWithActions:actions overallRepeat:repeat];
}

- (void)startWithActions:(NSArray<ACAction *> *)actions overallRepeat:(NSInteger)repeat {
    if (self.running) { ACLog(@"已有任务在执行，忽略重复启动"); return; }

    // ---------- 原版引擎（可选）----------
    // 默认使用自带引擎，完全不依赖原版；只有用户显式打开「使用原版引擎」
    // 且已捕获原版执行器实例时才转发。actions 为空 = 重跑原版面板里配置的动作。
    BOOL bridgeMode = [ACConfig shared].useOriginalEngine
                   && [ACOriginalBridge originalAvailable]
                   && [ACOriginalBridge hasCapturedExecutor];
    NSArray *executable = [actions filteredArrayUsingPredicate:
        [NSPredicate predicateWithBlock:^BOOL(ACAction *a, NSDictionary *b) { return [a isValid]; }]];
    if (!executable.count && !bridgeMode) {
        self.hintText = @"没有可执行的动作";
        ACLog(@"动作列表为空或坐标未设置，拒绝启动");
        return;
    }

    if (bridgeMode) {
        _stopRequested = NO;
        _round = 0;
        self.currentActions = executable;
        self.overallRepeat = repeat;
        self.running = YES;
        [self postState];

        NSString *bridgeErr = nil;
        NSInteger rc = [ACOriginalBridge startWithActions:executable
                                             overallTimes:repeat
                                                    error:&bridgeErr];
        if (rc == 0) {
            self.hintText = @"已交由兼容引擎执行（点悬浮球或按音量键停止）";
            ACLog(@"原版执行器已启动（本插件动作 %lu 个，整体 %ld 次）",
                  (unsigned long)executable.count, (long)repeat);
            [self monitorBridgeEngine];
            return;
        }
        ACLog(@"调用原版引擎失败(%@)，回退自带复刻引擎", bridgeErr);
        self.running = NO;
        [self postState];
    }
    // ------------------------------------------------------------------

    _stopRequested = NO;
    _round = 0;
    _screenMatchState = 0;
    self.failedActionCount = 0;
    _lastToastRound = 0;
    self.running = YES;
    self.currentActions = executable;
    self.overallRepeat = repeat;
    [self postState];

    __weak typeof(self) weakSelf = self;
    dispatch_async(_queue, ^{
        [weakSelf taskLoop];
    });
}

- (void)stop {
    // 不再早退：即使 running 状态机不同步，也要把停止标志置上并释放手指
    _stopRequested = YES;
    _monitorGen++;               // 让自动停止监视循环退出
    [ACOriginalBridge stopExecution];      // 桥接模式下停掉原版执行器
    [[ACRecorder shared] stopPlayback];
    [[HIDTouch shared] cancelAllTouches];  // 抬起所有按下中的手指，避免"按住不放"
    [[ACRecognition shared] cancelLatestActionOCR];  // 正在进行的动作 OCR 尽早退出
    if (self.running) self.hintText = @"请求停止…";
    ACLog(@"请求停止执行");
}

// 全局强制急停：绕过一切前置判断，保证任何入口都能立刻停
+ (void)emergencyStop {
    ACTaskRunner *r = [ACTaskRunner shared];
    r->_stopRequested = YES;
    r->_monitorGen++;
    [ACOriginalBridge stopExecution];
    [[ACRecorder shared] stopPlayback];
    [[HIDTouch shared] cancelAllTouches];
    [[ACAutoStart shared] cancelPending];
    [[ACRecognition shared] cancelLatestActionOCR];
    dispatch_async(dispatch_get_main_queue(), ^{
        r.running = NO;
        r.currentRound = 0;
        [r postState];
        [[ACFloatingPanel shared] flashToast:@"已急停（点击全部停止）"];
    });
    ACLog(@"全局急停已触发");
}

// 桥接模式监视：轮询原版执行器的「正在执行」状态，直到它跑完或被我们叫停
- (void)monitorBridgeEngine {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        while (!self->_stopRequested && [ACOriginalBridge isRunning]) {
            usleep(200 * 1000);   // 200ms 轮询
        }
        if (self->_stopRequested) [ACOriginalBridge stopExecution];
        self->_stopRequested = NO;
        self.running = NO;
        self.currentRound = 0;
        [self postState];
        ACLog(@"原版引擎执行结束（或已停止）");
    });
}

- (void)postState {
    if (self.running) [self startAutoStopMonitorIfNeeded];
    else _monitorGen++;
    self.hintText = self.running ? @"正在执行  按音量键停止" : @"";
    [[NSNotificationCenter defaultCenter] postNotificationName:kACNotifyRunnerState
                                                        object:@(self.running)];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.onStateChanged) self.onStateChanged(self.running);
    });
}

#pragma mark - 自动停止（OCR 检测关键词）

// 任务运行中每隔 autoStopCheckMs 做一次屏幕识字，命中任一「自动停止关键词」即全局急停。
// 关键词、检测间隔、动作文字全部来自配置/脚本，不写死。
- (void)startAutoStopMonitorIfNeeded {
    if (_monitorActive) return;
    ACConfig *cfg = [ACConfig shared];
    NSArray<NSString *> *keywords = [cfg stopKeywordArray];
    if (!keywords.count) return;
    NSInteger intervalMs = MAX(300, cfg.autoStopCheckMs);
    NSInteger gen = ++_monitorGen;
    _monitorActive = YES;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        __block volatile BOOL inFlight = NO;   // 上一次 OCR 未回时不重复入队，避免串行队列积压
        while (self.running && !self->_stopRequested &&
               self->_monitorGen == gen) {
            // 可中断的等待，停止时不用等满一个间隔
            NSInteger left = intervalMs;
            while (left > 0 && self.running && !self->_stopRequested && self->_monitorGen == gen) {
                NSInteger step = MIN(100, left);
                usleep((useconds_t)step * 1000);
                left -= step;
            }
            if (!self.running || self->_stopRequested || self->_monitorGen != gen) break;
            if (inFlight) continue;

            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            __block BOOL found = NO;
            __block NSString *hitText = nil;
            inFlight = YES;
            dispatch_async(dispatch_get_main_queue(), ^{
                [[ACRecognition shared] recognizeTexts:keywords precise:NO regions:nil
                    completion:^(NSArray<ACHit *> *hits) {
                        if (hits.count) { found = YES; hitText = hits.firstObject.text; }
                        inFlight = NO;
                        dispatch_semaphore_signal(sem);
                    }];
            });
            // 同一监视线程内顺序执行，inFlight 无数据竞争；OCR 请求本身串行排空
            dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
            if (!self.running || self->_stopRequested || self->_monitorGen != gen) break;
            if (found) {
                ACLog(@"自动停止：屏幕出现「%@」，停止全部点击", hitText ?: @"停止关键词");
                dispatch_async(dispatch_get_main_queue(), ^{
                    [ACTaskRunner emergencyStop];
                    [[ACFloatingPanel shared] flashToast:
                        [NSString stringWithFormat:@"检测到「%@」自动停止", hitText ?: @"关键词"]];
                });
                break;
            }
        }
        self->_monitorActive = NO;
    });
}

- (void)taskLoop {
    NSInteger consecutiveCrashRounds = 0;
    while (!_stopRequested) {
        _round++;
        _roundBreakRequested = NO;
        _screenMatchState = 0;   // 新轮次重新校验界面，不继承上一轮的失配门
        self.currentRound = _round;
        @try {
            [self runActions:self.currentActions depth:0];
            consecutiveCrashRounds = 0;
        } @catch (NSException *e) {
            // 【v13】整轮异常也隔离且绝不强制停脚本：停止只由用户/停止动作/次数/关键词/定时触发
            consecutiveCrashRounds++;
            ACLog(@"第 %ld 轮异常（%@）已隔离，继续下一轮（连续 %ld 轮）",
                  (long)_round, e.reason ?: e.name, (long)consecutiveCrashRounds);
            [self setHintOnMain:[NSString stringWithFormat:@"第 %ld 轮异常已跳过，循环继续", (long)_round]];
        }
        if (_stopRequested) break;
        if (self.overallRepeat > 0 && _round >= self.overallRepeat) break;
        // 每一轮之间给一个可取消的间隔（用户可设置，默认 500ms），避免 CPU 空转
        NSInteger ms = [[ACConfig shared] roundIntervalMs];
        if (ms < 20) ms = 20;
        if (![self cancellableWaitMs:(int)ms]) break;
    }
    _stopRequested = NO;
    self.running = NO;
    self.currentRound = 0;
    [self postState];
    ACLog(@"任务执行结束（共 %ld 轮，累计跳过失败动作 %ld 次）",
          (long)_round, (long)self.failedActionCount);
}

- (BOOL)cancellableWaitMs:(NSInteger)ms {
    NSInteger left = ms;
    while (left > 0 && !_stopRequested) {
        NSInteger step = MIN(20, left);
        usleep((useconds_t)step * 1000);
        left -= step;
    }
    return !_stopRequested;
}

// 防环：识别成功动作可以层层嵌套，外部导入的脚本可能把某个动作塞回自己的
// successActions（原版用「动作:包含动作:」防环）。执行栈里出现同一个对象就跳过。
static NSMutableArray<NSValue *> *gACActiveActions = nil;
static BOOL ACMarkActionActive(ACAction *a) {
    if (!gACActiveActions) gACActiveActions = [NSMutableArray array];
    NSValue *p = [NSValue valueWithPointer:(__bridge const void *)a];
    if ([gACActiveActions containsObject:p]) return NO;
    [gACActiveActions addObject:p];
    return YES;
}
static void ACUnmarkActionActive(ACAction *a) {
    [gACActiveActions removeObject:[NSValue valueWithPointer:(__bridge const void *)a]];
}

// 动作列表执行：逐个交给 runOneAction，任一动作没完成都不影响后面的动作，
// 整轮跑完由外层 taskLoop 从头再来，直到整体轮数 / 停止动作 / 关键词 / 定时停止满足。
// 【v13】界面匹配门：识别动作未命中时，跳过其后「坐标点击类」动作，避免盲点把界面带跑偏，
// 造成后续识别动作连锁失效；跳过只记失败计数，绝不终止脚本。
- (void)runActions:(NSArray<ACAction *> *)actions depth:(NSInteger)depth {
    // 对齐原版「执行动作列表:深度:」的反汇编上限 20 层（原来只有 4 层，深层子动作会被截断）
    if (depth > 20) { ACLog(@"子动作嵌套超过 20 层，已截断"); return; }
    ACConfig *cfg = [ACConfig shared];
    NSUInteger total = actions.count;
    for (NSUInteger i = 0; i < total; i++) {
        if (_stopRequested || _roundBreakRequested) return;
        ACAction *a = actions[i];
        BOOL isRec = (a.type == ACActionTypeFindText ||
                      a.type == ACActionTypeFindImage ||
                      a.type == ACActionTypeFindColor);
        BOOL isBlind = (a.type == ACActionTypeTap ||
                        a.type == ACActionTypeDoubleTap ||
                        a.type == ACActionTypeLongPress ||
                        a.type == ACActionTypeSwipe ||
                        a.type == ACActionTypeRecord);
        NSString *label = a.note.length ? a.note : ACActionTypeName(a.type);
        if (isBlind && cfg.guardBlindTap && _screenMatchState < 0) {
            self.failedActionCount++;
            ACLog(@"界面与脚本不匹配（上一步识别未命中），跳过盲点动作「%@」→ 继续下一个动作", label);
            [self setHintOnMain:[NSString stringWithFormat:@"界面不匹配，跳过盲点「%@」，继续后续动作", label]];
            continue;
        }
        BOOL ok = [self runOneAction:a depth:depth ordinal:i + 1 total:total];
        if (isRec) {
            // 识别命中且自身点了目标 → 界面已变，后续坐标点击仍需重新校验
            _screenMatchState = ok ? (a.clickTargetOnSuccess ? 0 : 1) : -1;
        } else if (isBlind && ok) {
            _screenMatchState = 0;
        }
    }
}

// 容错执行单个动作 —— 这是「哪个动作没完成都不影响后面」的核心：
//   · 动作自带 timeoutMs（0 = 用设置里的全局值，默认 6 秒）作为硬性时间窗；
//   · 识别类动作在窗口内按「重试间隔」反复尝试，受「重试次数」上限约束；
//   · 窗口用尽 / 次数用尽 / 抛异常 → 一律记一次失败、跳过，继续下一个动作；
//   · 绝不设置 _stopRequested，脚本停止只由「停止动作 / 停止按钮 / 次数 / 关键词 / 定时」触发。
- (BOOL)runOneAction:(ACAction *)a depth:(NSInteger)depth
             ordinal:(NSUInteger)ord total:(NSUInteger)total {
    ACConfig *cfg = [ACConfig shared];
    NSString *label = a.note.length ? a.note : ACActionTypeName(a.type);
    BOOL isRecognition = (a.type == ACActionTypeFindText ||
                          a.type == ACActionTypeFindImage ||
                          a.type == ACActionTypeFindColor);
    NSInteger timeout = a.timeoutMs > 0 ? a.timeoutMs : cfg.actionTimeoutMs;
    if (timeout < 200) timeout = 200;
    if (timeout > 120000) timeout = 120000;
    NSTimeInterval deadline = [NSDate timeIntervalSinceReferenceDate] + timeout / 1000.0;
    // 截止时间约束重试循环；OCR 由 recognizeForAction 在超时后主动取消，不再残留串行队列
    _actionDeadlineUptime = [NSProcessInfo processInfo].systemUptime + timeout / 1000.0;
    // 重试次数只是上限，真正决定「等多久」的是超时窗口；点击类动作重试没有意义
    NSInteger maxTries = isRecognition
        ? 2 + MIN(MAX(0, cfg.actionRetryCount), 10) : 1;

    BOOL ok = NO;
    NSInteger tried = 0;
    while (!_stopRequested && !_roundBreakRequested) {
        tried++;
        @try {
            if (!ACMarkActionActive(a)) {
                ACLog(@"检测到动作循环引用，已跳过：%@", label);
                ok = YES;          // 当作跳过成功，别触发「失败重试」
                break;
            }
            @try { ok = [self runAction:a depth:depth]; }
            @finally { ACUnmarkActionActive(a); }
        }
        @catch (NSException *e) {
            ok = NO;
            ACLog(@"动作「%@」第 %ld 次异常 %@ → 已捕获，不外抛",
                  label, (long)tried, e.reason ?: e.name);
        }
        if (ok || _stopRequested || _roundBreakRequested) break;
        if (!isRecognition) break;              // 点击/滑动出错重试也是错，直接判失败
        if (tried >= maxTries) break;           // 重试次数用尽
        NSTimeInterval left = deadline - [NSDate timeIntervalSinceReferenceDate];
        if (left <= 0.3) break;                 // 超时窗口用尽（剩不到 0.3 秒重试也没用）
        NSInteger wait = MAX(50, cfg.actionRetryIntervalMs);
        if (wait > (NSInteger)(left * 1000)) wait = MAX(20, (NSInteger)(left * 1000));
        ACLog(@"动作「%@」第 %ld 次未完成，%ldms 后重试（窗口还剩 %.1f 秒）",
              label, (long)tried, (long)wait, left);
        [self setHintOnMain:[NSString stringWithFormat:@"「%@」未完成，%.0f 秒内重试",
                             label, left]];
        if (![self cancellableWaitMs:wait]) break;
    }

    // 动作收尾就把截止时间清掉：否则执行完立刻做「单步预览」，OCR 会被上一个
    // 动作遗留的旧截止时间截断，误报「没认到」
    _actionDeadlineUptime = 0;

    if (_stopRequested) return ok;
    if (ok) return YES;

    // —— 失败 / 超时：无条件跳过，继续下一个动作 ——
    self.failedActionCount++;
    [self noteActionFailure:a
                     reason:isRecognition
                          ? [NSString stringWithFormat:@"%.0f 秒内没识别到",
                             timeout / 1000.0]
                          : @"执行失败"];
    if (ord < total) {
        [self setHintOnMain:[NSString stringWithFormat:@"跳过「%@」，接着跑第 %lu/%lu 个动作",
                             label, (unsigned long)(ord + 1), (unsigned long)total]];
    }
    return NO;
}

- (void)setHintOnMain:(NSString *)s {
    dispatch_async(dispatch_get_main_queue(), ^{ self.hintText = s; });
}

- (void)noteActionFailure:(ACAction *)a reason:(NSString *)reason {
    NSString *label = a.note.length ? a.note : ACActionTypeName(a.type);
    ACLog(@"动作「%@」%@ → 跳过该动作，脚本继续（累计 %ld 次）",
          label, reason, (long)self.failedActionCount);
    [self setHintOnMain:[NSString stringWithFormat:@"「%@」%@，已跳过继续", label, reason]];

    // 识别类动作（识字/识图/识色）未命中是"探测"的正常结果，不是故障：
    // 例如循环里的「结束检测」，没到最后一天本就该检测不到，下一动作照常执行。
    // 旧版每轮都把超长备注当失败 toast 弹出来，配合 toast 运行中不消失，
    // 顶部就一直挂着同一句话，用户误以为卡死。这类"未命中"只记日志、不弹提示。
    BOOL recognitionMiss = (a.type == ACActionTypeFindText ||
                            a.type == ACActionTypeFindImage ||
                            a.type == ACActionTypeFindColor) &&
                           [reason rangeOfString:@"没识别到"].location != NSNotFound;
    if (recognitionMiss) return;

    if (_lastToastRound == _round) return;   // 每轮最多弹一次，避免刷屏
    _lastToastRound = _round;
    // 备注可能是一整段配置说明，状态条只放短句，避免超长文本糊满屏幕
    NSString *shortLabel = label.length > 16 ? [[label substringToIndex:16] stringByAppendingString:@"…"] : label;
    dispatch_async(dispatch_get_main_queue(), ^{
        [[ACFloatingPanel shared] flashToast:
            [NSString stringWithFormat:@"「%@」%@ → 已跳过，脚本继续循环", shortLabel, reason]];
    });
}

// 坐标越界保护：单位是点(pt)，用户常误填物理像素导致点击落空
- (BOOL)pointOnScreen:(CGPoint)p {
    CGRect b = [UIScreen mainScreen].bounds;
    return p.x >= -1 && p.x <= b.size.width + 1 && p.y >= -1 && p.y <= b.size.height + 1;
}
- (BOOL)checkPoint:(CGPoint)p action:(ACAction *)a {
    if ([self pointOnScreen:p]) return YES;
    CGRect b = [UIScreen mainScreen].bounds;
    ACLog(@"动作「%@」坐标 (%.0f, %.0f) 超出屏幕 0~%.0f × 0~%.0f，已跳过。注意坐标单位是点(pt)，像素需除以3",
          a.note ?: ACActionTypeName(a.type), p.x, p.y, b.size.width, b.size.height);
    dispatch_async(dispatch_get_main_queue(), ^{
        self.hintText = [NSString stringWithFormat:@"「%@」坐标越界(%.0f,%.0f)，已跳过",
                         a.note ?: ACActionTypeName(a.type), p.x, p.y];
    });
    return NO;
}

- (BOOL)runAction:(ACAction *)a depth:(NSInteger)depth {
    @autoreleasepool {
        [self setHintOnMain:[NSString stringWithFormat:@"执行：%@", a.summary]];
        NSInteger times = MAX(1, a.repeatCount);

        switch (a.type) {
            case ACActionTypeTap: {
                NSArray<NSValue *> *pts = a.points.count ? a.points : @[[NSValue valueWithCGPoint:CGPointMake(a.x, a.y)]];
                BOOL anyTapped = NO;
                for (NSInteger i = 0; i < times && !_stopRequested; i++) {
                    NSUInteger tid = 200 + (NSUInteger)i;
                    for (NSValue *v in pts) {
                        CGPoint p = v.CGPointValue;
                        if (![self checkPoint:p action:a]) continue;
                        anyTapped = YES;
                        [[ACFloatingPanel shared] showTapMarkerAt:p];
                        [[HIDTouch shared] tapAt:p holdMs:a.tapHoldMs touchID:tid];
                    }
                    if (![self cancellableWaitMs:a.perActionWaitMs]) return NO;
                }
                if (!anyTapped) return NO;   // 坐标全越界 = 动作未执行，判失败跳过，不算成功
                break;
            }
            case ACActionTypeDoubleTap: {
                if (![self checkPoint:CGPointMake(a.x, a.y) action:a]) return NO;
                [[ACFloatingPanel shared] showTapMarkerAt:CGPointMake(a.x, a.y)];
                for (NSInteger i = 0; i < times && !_stopRequested; i++) {
                    [[HIDTouch shared] doubleTapAt:CGPointMake(a.x, a.y) holdMs:a.doubleTapHoldMs
                                              gapMs:a.doubleTapGapMs touchID:210 + (NSUInteger)i];
                    if (![self cancellableWaitMs:a.perActionWaitMs]) return NO;
                }
                break;
            }
            case ACActionTypeLongPress: {
                if (![self checkPoint:CGPointMake(a.x, a.y) action:a]) return NO;
                [[ACFloatingPanel shared] showTapMarkerAt:CGPointMake(a.x, a.y)];
                for (NSInteger i = 0; i < times && !_stopRequested; i++) {
                    [[HIDTouch shared] longPressAt:CGPointMake(a.x, a.y) holdMs:a.longPressMs touchID:220 + (NSUInteger)i];
                    if (![self cancellableWaitMs:a.perActionWaitMs]) return NO;
                }
                break;
            }
            case ACActionTypeSwipe: {
                BOOL fromOk = [self checkPoint:a.swipeStart action:a];
                BOOL toOk   = [self checkPoint:a.swipeEnd action:a];
                if (!fromOk && !toOk) return NO;
                [[ACFloatingPanel shared] showTapMarkerAt:a.swipeStart];
                [[ACFloatingPanel shared] showTapMarkerAt:a.swipeEnd];
                for (NSInteger i = 0; i < times && !_stopRequested; i++) {
                    NSUInteger tid = 230 + (NSUInteger)i;
                    if (a.tracks.count) {
                        for (NSArray *line in a.tracks) {
                            if (line.count < 2) continue;
                            CGPoint p0 = [line[0] CGPointValue];
                            [[HIDTouch shared] sendPhase:ACTouchPhaseBegan point:p0 touchID:tid];
                            for (NSInteger k = 1; k < (NSInteger)line.count - 1; k++) {
                                [[HIDTouch shared] sendPhase:ACTouchPhaseMoved point:[line[k] CGPointValue] touchID:tid];
                                usleep((useconds_t)(a.swipeDurationMs * 1000 / MAX(1, (NSInteger)line.count)));
                            }
                            [[HIDTouch shared] sendPhase:ACTouchPhaseEnded point:[[line lastObject] CGPointValue] touchID:tid];
                        }
                    } else {
                        [[HIDTouch shared] swipeFrom:a.swipeStart to:a.swipeEnd
                                              steps:a.swipeSteps durationMs:a.swipeDurationMs touchID:tid];
                    }
                    if (![self cancellableWaitMs:a.perActionWaitMs]) return NO;
                }
                break;
            }
            case ACActionTypeWait:
                [self cancellableWaitMs:a.waitMs];
                break;

            case ACActionTypeFindImage:
            case ACActionTypeFindColor:
            case ACActionTypeFindText: {
                NSArray<ACHit *> *hits = [self recognizeForAction:a];
                // 未命中 = 动作失败，交给上层重试循环；重试用完就跳过，不拖垮整轮
                if (!hits.count) { ACLog(@"%@ 未命中", ACActionTypeName(a.type)); return NO; }
                [self showHighlights:hits];
                if (a.clickTargetOnSuccess) {
                    ACHit *first = hits.firstObject;
                    [[ACFloatingPanel shared] showTapMarkerAt:first.center];
                    [[HIDTouch shared] tapAt:first.center holdMs:a.tapHoldMs touchID:240];
                }
                if (a.successActions.count) [self runActions:a.successActions depth:depth + 1];
                [self clearHighlightsAfterMs:600];
                break;
            }
            case ACActionTypeRecord: {
                dispatch_semaphore_t sem = dispatch_semaphore_create(0);
                [[ACRecorder shared] playEvents:a.recordEvents speed:a.playbackSpeed completion:^{
                    dispatch_semaphore_signal(sem);
                }];
                // 可被用户停止打断的等待
                while (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC)) != 0) {
                    if (_stopRequested) { [[ACRecorder shared] stopPlayback]; break; }
                }
                break;
            }
            case ACActionTypeStop: {
                // 「停止」动作：结束条件写进动作列表，识别成功后的子动作链里也能触发
                if (a.stopScope == 0) {
                    _roundBreakRequested = YES;
                    ACLog(@"停止动作：结束本轮，下一轮从头继续（第 %ld 轮）", (long)_round);
                    [self setHintOnMain:@"停止动作：结束本轮，下一轮继续"];
                } else {
                    _stopRequested = YES;
                    ACLog(@"停止动作：结束整个脚本（第 %ld 轮）", (long)_round);
                    [self setHintOnMain:@"停止动作：已结束整个脚本"];
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [[ACFloatingPanel shared] flashToast:@"停止动作：脚本已结束"];
                    });
                }
                break;
            }
        }
        return YES;
    }
}

- (NSArray<ACHit *> *)recognizeForAction:(ACAction *)a {
    __block NSArray<ACHit *> *result = @[];
    ACRecognition *r = [ACRecognition shared];
    // 切主线程截图（UIKit 截图要求主线程），识别本身在后台
    __block UIImage *shot = nil;
    if ([NSThread isMainThread]) shot = [r screenshot];
    else dispatch_sync(dispatch_get_main_queue(), ^{ shot = [r screenshot]; });
    if (a.type == ACActionTypeFindColor) {
        return [r matchColors:a.colorPoints values:a.colorValues tolerance:(NSInteger)((1.0 - a.similarity) * 180)
                        image:shot];
    }
    if (a.type == ACActionTypeFindImage) {
        return [r matchImages:a.imageBase64 regions:a.regions similarity:a.similarity image:shot];
    }
    // 设备上中文 Vision 模型不可用（精确档报 NN 错误、快速档只认出拉丁字母）时，
    // 识字动作只要框过「文字图案」，就完全绕开 OCR 改走模板匹配。
    // 阈值固定 0.70：识字动作的 similarity 是 OCR 置信度(<=0.30)，拿来当 NCC 阈值会乱命中。
    // 传 nil = 全屏搜索：识字动作的 regions 是「OCR 裁剪区」，拿来当模板搜索范围
    // 会把匹配锁死在那一小块（背景相似就容易误命中），两种语义不要混用。
    if (a.type == ACActionTypeFindText && a.imageBase64.count) {
        return [r matchImages:a.imageBase64 regions:nil similarity:0.70 image:shot];
    }
    // 识字是异步的 Vision 请求，用信号量同步到执行队列；动作专用入口支持超时取消
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [r recognizeTextsForAction:a.texts precise:a.preciseText minConfidence:a.similarity
                       regions:a.regions completion:^(NSArray<ACHit *> *hits) {
        result = hits;
        dispatch_semaphore_signal(sem);
    }];
    // 急停 / 超时立刻跳出，并取消串行队列里尚未跑完的该次 OCR，
    // 避免幽灵请求拖慢后续动作与自动停止监视器。
    NSTimeInterval now = [NSProcessInfo processInfo].systemUptime;
    NSTimeInterval deadline = (_actionDeadlineUptime > now) ? _actionDeadlineUptime : now + 8.0;
    while (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC)) != 0) {
        if (_stopRequested) { [r cancelLatestActionOCR]; break; }
        if ([NSProcessInfo processInfo].systemUptime > deadline) {
            ACLog(@"识字等待超时，取消本次 OCR 并按未命中处理（跳到下一个动作）");
            [r cancelLatestActionOCR];
            break;
        }
    }
    return result;
}

- (void)showHighlights:(NSArray<ACHit *> *)hits {
    NSMutableArray *rects = [NSMutableArray array];
    for (ACHit *h in hits) [rects addObject:[NSValue valueWithCGRect:h.rect]];
    dispatch_async(dispatch_get_main_queue(), ^{ if (self.onHighlight) self.onHighlight(rects); });
}
- (void)clearHighlightsAfterMs:(NSInteger)ms {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, ms * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (self.onHighlight) self.onHighlight(@[]);
    });
}

- (void)previewAction:(ACAction *)action completion:(void (^)(void))completion {
    // 停止动作没有可预览的副作用，单步预览直接跳过，别把运行状态改掉
    if (self.running || ![action isValid] || action.type == ACActionTypeStop) {
        if (completion) completion();
        return;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        // 预览只跑一次，不进入整体任务队列
        BOOL saved = self->_stopRequested;
        BOOL savedRound = self->_roundBreakRequested;
        self->_stopRequested = NO;
        [self runAction:action depth:0];
        self->_stopRequested = saved;
        self->_roundBreakRequested = savedRound;
        if (completion) completion();
    });
}

@end
