//
//  ACAutoStart.m —— 随软件启动自动执行点击
//
#import "ACAutoStart.h"
#import "ACConfig.h"
#import "ACTaskRunner.h"
#import "ACOriginalBridge.h"
#import "HIDTouch.h"
#import <AVFoundation/AVFoundation.h>
#import <unistd.h>
#import <stdlib.h>
#import <math.h>

static NSString * const kACVolumeChangedNotification = @"AVSystemController_SystemVolumeDidChangeNotification";

@interface ACAutoStart () {
    NSUInteger _generation;             // 每次重新调度 +1，用于让旧的异步回调失效
    BOOL       _didRunInThisProcess;    // 进程内只跑一次
    BOOL       _bootstrapped;           // 已完成启动补检
    NSTimeInterval _lastTriggerTime;
    NSTimer   *_clockTimer;             // 定时启动 / 定时停止（原版功能）
    CGFloat    _lastVolume;
}
@property (nonatomic, assign, readwrite) ACAutoStartPhase phase;
@property (nonatomic, copy,   readwrite) NSString *statusText;
@property (nonatomic, assign, readwrite) NSInteger countdownLeft;
@end

@implementation ACAutoStart

+ (instancetype)shared {
    static ACAutoStart *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[ACAutoStart alloc] init]; });
    return s;
}

- (instancetype)init {
    if (self = [super init]) {
        _phase = ACAutoStartPhaseIdle;
        _statusText = @"";
        _generation = 0;
        _lastTriggerTime = 0;
        _didRunInThisProcess = NO;
    }
    return self;
}

#pragma mark - 入口

- (void)begin {
    // 多脚本场景：App 启动时把「默认配置」载入当前配置，自动执行/手动运行都用它
    [[ACConfig shared] loadDefaultScriptIfNeeded];

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(appDidFinishLaunching:)
               name:UIApplicationDidFinishLaunchingNotification object:nil];
    [nc addObserver:self selector:@selector(appDidBecomeActive:)
               name:UIApplicationDidBecomeActiveNotification object:nil];
    [nc addObserver:self selector:@selector(appWillResignActive:)
               name:UIApplicationWillResignActiveNotification object:nil];
    [nc addObserver:self selector:@selector(volumeChanged:)
               name:kACVolumeChangedNotification object:nil];

    // 有些注入时机晚于 didFinishLaunching，做一次补检
    __weak typeof(self) weak = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weak) self = weak;
        if (!self || self->_bootstrapped) return;
        self->_bootstrapped = YES;
        if ([UIApplication sharedApplication].applicationState == UIApplicationStateActive) {
            [self scheduleWithReason:@"启动补检" foregroundEvent:NO];
        }
    });

    // 原版的「定时启动 / 定时停止」：每 20 秒检查一次当天时间点
    _clockTimer = [NSTimer scheduledTimerWithTimeInterval:20 target:self
                                                 selector:@selector(checkTimedSchedule) userInfo:nil repeats:YES];
    [self checkTimedSchedule];

    // 音量键急停：激活音频会话 + KVO outputVolume（比私有通知可靠得多）
    AVAudioSession *session = [AVAudioSession sharedInstance];
    [session setCategory:AVAudioSessionCategoryAmbient error:nil];
    [session setActive:YES error:nil];
    _lastVolume = session.outputVolume;
    [session addObserver:self forKeyPath:@"outputVolume"
                 options:(NSKeyValueObservingOptionNew | NSKeyValueObservingOptionOld)
                 context:NULL];
    ACLog(@"AutoStart 已就绪：%@=%@ 延迟=%.1fs 脚本=%@ 音量KVO=%@",
          kACKeyAutoStartEnabled,
          [ACConfig shared].autoStartEnabled ? @"开" : @"关",
          [ACConfig shared].autoStartDelay,
          [ACConfig shared].autoStartScriptName.length ? [ACConfig shared].autoStartScriptName : @"当前配置",
          @([ACConfig shared].volumeKeyStop));
}

- (void)refreshConfig {
    ACConfig *c = [ACConfig shared];
    [c reloadAllSettings];
    if (!c.autoStartEnabled) [self cancelPending];
    ACLog(@"AutoStart 配置已刷新：开关=%@ 延迟=%.1fs 次数=%ld",
          c.autoStartEnabled ? @"开" : @"关", c.autoStartDelay, (long)c.autoStartOverallRepeat);
}

#pragma mark - 事件

- (void)appDidFinishLaunching:(NSNotification *)n {
    _bootstrapped = YES;
    ACLog(@"收到 App 启动完成通知，开始评估自动执行");
    [self scheduleWithReason:@"App 启动" foregroundEvent:NO];
}

- (void)appDidBecomeActive:(NSNotification *)n {
    ACConfig *c = [ACConfig shared];
    if (!c.autoStartOnEveryForeground) return;              // 默认只在启动时跑一次
    [self scheduleWithReason:@"回到前台" foregroundEvent:YES];
}

- (void)appWillResignActive:(NSNotification *)n {
    // 退到后台：取消还没开始的倒计时，避免回到前台时误点
    if (self.phase == ACAutoStartPhaseWaitingUI || self.phase == ACAutoStartPhaseCountdown) {
        [self cancelPending];
    }
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object
                        change:(NSDictionary *)change context:(void *)context {
    if (![keyPath isEqualToString:@"outputVolume"]) return;
    CGFloat v = [AVAudioSession sharedInstance].outputVolume;
    if (fabs((double)(v - _lastVolume)) < 0.0001) return;   // 同一个通知去重
    _lastVolume = v;
    [self volumeStopNow];
}

- (void)volumeChanged:(NSNotification *)n {
    [self volumeStopNow];
}

// 所有音量键触发路径统一走这里：无条件全局急停
- (void)volumeStopNow {
    if (![ACConfig shared].volumeKeyStop) return;
    if (![ACTaskRunner shared].running && self.phase != ACAutoStartPhaseCountdown &&
        self.phase != ACAutoStartPhaseWaitingUI) return;
    ACLog(@"检测到音量键，全局急停");
    [ACTaskRunner emergencyStop];
    [self cancelPending];
    [[NSNotificationCenter defaultCenter] postNotificationName:kACNotifyAutoStartState
        object:@(ACAutoStartPhaseCancelled) userInfo:@{@"text": @"音量键已急停"}];
}

#pragma mark - 调度

- (void)setPhase:(ACAutoStartPhase)phase text:(NSString *)text {
    self.phase = phase;
    self.statusText = text ?: @"";
    [[NSNotificationCenter defaultCenter] postNotificationName:kACNotifyAutoStartState
        object:@(phase) userInfo:@{@"text": self.statusText,
                                   @"countdown": @(self.countdownLeft)}];
    ACLog(@"AutoStart[%ld] %@", (long)phase, self.statusText);
}

- (void)cancelPending {
    if (self.phase != ACAutoStartPhaseWaitingUI && self.phase != ACAutoStartPhaseCountdown) return;
    _generation++;                 // 让所有排队中的回调失效
    self.countdownLeft = 0;
    [self setPhase:ACAutoStartPhaseCancelled text:@"自动执行已取消"];
}

- (void)triggerNow {
    [self scheduleWithReason:@"手动立即执行" foregroundEvent:YES force:YES];
}

- (BOOL)passesGates:(NSString *)reason force:(BOOL)force {
    ACConfig *c = [ACConfig shared];
    if (!force && !c.autoStartEnabled) return NO;

    // 目标 App 过滤：为空表示当前被注入的 App 都生效
    if (c.autoStartBundleFilter.length) {
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
        NSArray *allow = [c.autoStartBundleFilter componentsSeparatedByString:@","];
        BOOL ok = NO;
        for (NSString *item in allow) {
            NSString *t = [item stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            if ([t isEqualToString:bid]) { ok = YES; break; }
        }
        if (!ok) { ACLog(@"Bundle %@ 不在自动启动白名单，跳过", bid); return NO; }
    }
    if (!force && c.autoStartOnlyOnce && _didRunInThisProcess) {
        ACLog(@"本进程已自动执行过，跳过（可在设置里关闭「仅一次」）");
        return NO;
    }
    NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
    if (!force && c.autoStartMinGap > 0 && _lastTriggerTime > 0 &&
        (now - _lastTriggerTime) < c.autoStartMinGap) {
        ACLog(@"距上次触发仅 %.1fs，小于最小间隔 %.1fs，跳过", now - _lastTriggerTime, c.autoStartMinGap);
        return NO;
    }
    if ([ACTaskRunner shared].running) {
        ACLog(@"已有任务在执行，跳过自动启动");
        return NO;
    }
    return YES;
}

- (void)scheduleWithReason:(NSString *)reason foregroundEvent:(BOOL)isForeground {
    [self scheduleWithReason:reason foregroundEvent:isForeground force:NO];
}

- (void)scheduleWithReason:(NSString *)reason foregroundEvent:(BOOL)isForeground force:(BOOL)force {
    ACConfig *c = [ACConfig shared];
    if (![self passesGates:reason force:force]) return;

    _generation++;
    NSUInteger gen = _generation;
    _lastTriggerTime = [[NSProcessInfo processInfo] systemUptime];

    [self setPhase:ACAutoStartPhaseWaitingUI text:@"等待界面就绪…"];
    __weak typeof(self) weak = self;
    [self waitForWindowReadyWithGeneration:gen maxSeconds:10 completion:^(BOOL ready) {
        __strong typeof(weak) self = weak;
        if (!self || self->_generation != gen || !ready) {
            if (self && self->_generation == gen) [self setPhase:ACAutoStartPhaseFailed text:@"界面超时未就绪，未自动执行"];
            return;
        }
        // 载入脚本
        NSArray<ACAction *> *actions = nil;
        NSInteger repeat = c.autoStartOverallRepeat;
        if (c.autoStartScriptName.length) {
            NSError *err = nil;
            NSDictionary *raw = [c loadScriptRaw:c.autoStartScriptName error:&err];
            actions = [ACAction actionsFromArray:ACArr(raw ?: @{}, @"动作列表", @"actions")];
            if (repeat < 0) repeat = (NSInteger)ACNum(raw ?: @{}, @"整体执行次数", @"overallRepeat", c.overallRepeat);
            [c applyScriptMeta:raw ?: @{}];   // 自动停止关键词等参数随自启脚本生效
            if (!actions.count) {
                [self setPhase:ACAutoStartPhaseFailed
                          text:[NSString stringWithFormat:@"脚本「%@」读取失败或为空", c.autoStartScriptName]];
                return;
            }
        } else {
            actions = c.actions;
            if (repeat < 0) repeat = c.overallRepeat;
        }
        NSArray *valid = [actions filteredArrayUsingPredicate:
            [NSPredicate predicateWithBlock:^BOOL(ACAction *a, NSDictionary *b) { return [a isValid]; }]];
        // 原版引擎为可选模式：只有显式开关打开且已捕获原版执行器时，
        // 本插件动作列表才允许为空（= 自动重跑原版面板里配置的动作）
        BOOL bridgeMode = [ACConfig shared].useOriginalEngine
                       && [ACOriginalBridge originalAvailable]
                       && [ACOriginalBridge hasCapturedExecutor];
        if (!valid.count && !bridgeMode) {
            [self setPhase:ACAutoStartPhaseFailed text:@"动作列表为空或坐标未设置，未自动执行"];
            return;
        }

        double delay = force ? 0 : MAX(0, c.autoStartDelay);
        if (delay <= 0) {
            [self fireWithActions:valid repeat:repeat generation:gen];
            return;
        }
        [self countdown:delay actions:valid repeat:repeat generation:gen showTip:c.autoStartCountdown];
    }];
}

- (void)waitForWindowReadyWithGeneration:(NSUInteger)gen maxSeconds:(NSInteger)max
                              completion:(void (^)(BOOL ready))completion {
    __weak typeof(self) weak = self;
    __block NSInteger tried = 0;
    // 用主线程 NSTimer 轮询，block 内通过参数 t 引用自身，避免递归 block 的保留环
    NSTimer *timer = [NSTimer timerWithTimeInterval:0.1 repeats:YES block:^(NSTimer *t) {
        __strong typeof(weak) strongSelf = weak;
        if (!strongSelf || strongSelf->_generation != gen) { [t invalidate]; return; }
        BOOL ready = NO;
        UIApplication *app = [UIApplication sharedApplication];
        if ([app respondsToSelector:@selector(keyWindow)] && app.keyWindow) ready = YES;
        if (!ready) {
            for (UIScene *scene in app.connectedScenes) {
                if ([scene isKindOfClass:[UIWindowScene class]] && ((UIWindowScene *)scene).windows.count) {
                    ready = YES; break;
                }
            }
        }
        tried++;
        if (ready || tried >= max * 10) {
            [t invalidate];
            completion(ready);
        }
    }];
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
}

- (void)countdown:(double)seconds actions:(NSArray<ACAction *> *)actions repeat:(NSInteger)repeat
        generation:(NSUInteger)gen showTip:(BOOL)showTip {
    __weak typeof(self) weak = self;
    __block NSInteger left = (NSInteger)ceil(seconds);
    self.countdownLeft = left;
    [self setPhase:ACAutoStartPhaseCountdown
              text:showTip ? [NSString stringWithFormat:@"%ld 秒后自动执行（点悬浮球可取消）", (long)left] : @"准备自动执行…"];

    NSTimer *timer = [NSTimer timerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) {
        __strong typeof(weak) strongSelf = weak;
        if (!strongSelf || strongSelf->_generation != gen) { [t invalidate]; return; }
        left--;
        strongSelf.countdownLeft = MAX(0, left);
        if (left <= 0) {
            [t invalidate];
            [strongSelf fireWithActions:actions repeat:repeat generation:gen];
            return;
        }
        if (showTip) [strongSelf setPhase:ACAutoStartPhaseCountdown
                                     text:[NSString stringWithFormat:@"%ld 秒后自动执行（点悬浮球可取消）", (long)left]];
    }];
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
}

- (void)fireWithActions:(NSArray<ACAction *> *)actions repeat:(NSInteger)repeat generation:(NSUInteger)gen {
    if (_generation != gen) return;
    _didRunInThisProcess = YES;
    self.countdownLeft = 0;
    [self setPhase:ACAutoStartPhaseStarted
              text:[NSString stringWithFormat:@"已自动开始：%lu 个动作", (unsigned long)actions.count]];
    [[ACTaskRunner shared] startWithActions:actions overallRepeat:MAX(0, repeat)];
    // 3 秒后回到空闲态，避免悬浮球一直显示"已启动"
    __weak typeof(self) weak = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weak) strongSelf = weak;
        if (strongSelf && strongSelf->_generation == gen) [strongSelf setPhase:ACAutoStartPhaseIdle text:@""];
    });
}

#pragma mark - 原版「定时启动 / 定时停止」

- (NSInteger)secondsOfToday {
    NSCalendar *cal = [NSCalendar currentCalendar];
    NSDateComponents *c = [cal components:(NSCalendarUnitHour | NSCalendarUnitMinute | NSCalendarUnitSecond)
                                 fromDate:[NSDate date]];
    return c.hour * 3600 + c.minute * 60 + c.second;
}

- (void)checkTimedSchedule {
    ACConfig *cfg = [ACConfig shared];
    NSInteger now = [self secondsOfToday];
    if (cfg.timedStartSec >= 0 && labs(now - cfg.timedStartSec) < 20 &&
        ![ACTaskRunner shared].running) {
        ACLog(@"到定时启动时间，开始执行");
        [self scheduleWithReason:@"定时启动" foregroundEvent:NO force:YES];
    }
    if (cfg.timedStopSec >= 0 && labs(now - cfg.timedStopSec) < 20 &&
        [ACTaskRunner shared].running) {
        ACLog(@"到定时停止时间，停止执行");
        [[ACTaskRunner shared] stop];
    }
}

@end
