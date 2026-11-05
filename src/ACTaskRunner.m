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
}
@property (nonatomic, assign, readwrite) BOOL running;
@property (nonatomic, assign, readwrite) NSInteger currentRound;
@property (nonatomic, strong) NSArray<ACAction *> *currentActions;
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
            self.hintText = @"已交由原版引擎执行（点悬浮球或按音量键停止）";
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
    dispatch_async(dispatch_get_main_queue(), ^{
        r.running = NO;
        r.currentRound = 0;
        [r postState];
        [[ACFloatingPanel shared] flashToast:@"⏹ 已急停（点击全部停止）"];
    });
    ACLog(@"⏹ 全局急停已触发");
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

            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            __block BOOL found = NO;
            __block NSString *hitText = nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                [[ACRecognition shared] recognizeTexts:keywords precise:NO regions:nil
                    completion:^(NSArray<ACHit *> *hits) {
                        if (hits.count) { found = YES; hitText = hits.firstObject.text; }
                        dispatch_semaphore_signal(sem);
                    }];
            });
            dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
            if (!self.running || self->_stopRequested || self->_monitorGen != gen) break;
            if (found) {
                ACLog(@"自动停止：屏幕出现「%@」，停止全部点击", hitText ?: @"停止关键词");
                dispatch_async(dispatch_get_main_queue(), ^{
                    [ACTaskRunner emergencyStop];
                    [[ACFloatingPanel shared] flashToast:
                        [NSString stringWithFormat:@"⏹ 检测到「%@」自动停止", hitText ?: @"关键词"]];
                });
                break;
            }
        }
        self->_monitorActive = NO;
    });
}

- (void)taskLoop {
    while (!_stopRequested) {
        _round++;
        self.currentRound = _round;
        [self runActions:self.currentActions depth:0];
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
    ACLog(@"任务执行结束");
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

- (void)runActions:(NSArray<ACAction *> *)actions depth:(NSInteger)depth {
    if (depth > 4) { ACLog(@"嵌套层级过深，已截断"); return; }
    for (ACAction *a in actions) {
        if (_stopRequested) return;
        [self runAction:a depth:depth];
    }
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

- (void)runAction:(ACAction *)a depth:(NSInteger)depth {
    @autoreleasepool {
        dispatch_async(dispatch_get_main_queue(), ^{
            self.hintText = [NSString stringWithFormat:@"执行：%@", a.summary];
        });
        NSInteger times = MAX(1, a.repeatCount);

        switch (a.type) {
            case ACActionTypeTap: {
                NSArray<NSValue *> *pts = a.points.count ? a.points : @[[NSValue valueWithCGPoint:CGPointMake(a.x, a.y)]];
                for (NSInteger i = 0; i < times && !_stopRequested; i++) {
                    NSUInteger tid = 200 + (NSUInteger)i;
                    for (NSValue *v in pts) {
                        CGPoint p = v.CGPointValue;
                        if (![self checkPoint:p action:a]) continue;
                        [[ACFloatingPanel shared] showTapMarkerAt:p];
                        [[HIDTouch shared] tapAt:p holdMs:a.tapHoldMs touchID:tid];
                    }
                    if (![self cancellableWaitMs:a.perActionWaitMs]) return;
                }
                break;
            }
            case ACActionTypeDoubleTap: {
                if (![self checkPoint:CGPointMake(a.x, a.y) action:a]) break;
                [[ACFloatingPanel shared] showTapMarkerAt:CGPointMake(a.x, a.y)];
                for (NSInteger i = 0; i < times && !_stopRequested; i++) {
                    [[HIDTouch shared] doubleTapAt:CGPointMake(a.x, a.y) holdMs:a.doubleTapHoldMs
                                              gapMs:a.doubleTapGapMs touchID:210 + (NSUInteger)i];
                    if (![self cancellableWaitMs:a.perActionWaitMs]) return;
                }
                break;
            }
            case ACActionTypeLongPress: {
                if (![self checkPoint:CGPointMake(a.x, a.y) action:a]) break;
                [[ACFloatingPanel shared] showTapMarkerAt:CGPointMake(a.x, a.y)];
                for (NSInteger i = 0; i < times && !_stopRequested; i++) {
                    [[HIDTouch shared] longPressAt:CGPointMake(a.x, a.y) holdMs:a.longPressMs touchID:220 + (NSUInteger)i];
                    if (![self cancellableWaitMs:a.perActionWaitMs]) return;
                }
                break;
            }
            case ACActionTypeSwipe: {
                BOOL fromOk = [self checkPoint:a.swipeStart action:a];
                BOOL toOk   = [self checkPoint:a.swipeEnd action:a];
                if (!fromOk && !toOk) break;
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
                    if (![self cancellableWaitMs:a.perActionWaitMs]) return;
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
                if (!hits.count) { ACLog(@"%@ 未命中，跳过成功动作", ACActionTypeName(a.type)); break; }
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
        }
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
    // 识字是异步的 Vision 请求，用信号量同步到执行队列
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [r recognizeTexts:a.texts precise:a.preciseText minConfidence:a.similarity
              regions:a.regions completion:^(NSArray<ACHit *> *hits) {
        result = hits;
        dispatch_semaphore_signal(sem);
    }];
    // 轮询式等待：急停时能立刻跳出，不再干等满 10 秒
    while (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC)) != 0) {
        if (_stopRequested) break;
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
    if (self.running || ![action isValid]) { if (completion) completion(); return; }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        // 预览只跑一次，不进入整体任务队列
        BOOL saved = self->_stopRequested;
        self->_stopRequested = NO;
        [self runAction:action depth:0];
        self->_stopRequested = saved;
        if (completion) completion();
    });
}

@end
