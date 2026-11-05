//
//  HIDTouch.m
//
#import "HIDTouch.h"
#import "ACConfig.h"
#import <dlfcn.h>
#import <mach/mach_time.h>
#import <unistd.h>

// 原子计数：正在飞行的"注入"触摸（Began +1 / Ended -1），用于区分真实用户触摸
static volatile int32_t gACSyntheticPending = 0;

#pragma mark - 私有声明

// —— 进程内 UITouch 伪造（PTFakeTouch 风格）——
@interface UITouch (LBB5Private)
- (id)initWithPoint:(CGPoint)point andWindow:(UIWindow *)window;
- (void)setPhase:(UITouchPhase)phase;
- (void)setTapCount:(NSUInteger)tapCount;
- (void)setTimestamp:(NSTimeInterval)timestamp;
- (void)setWindow:(UIWindow *)window;
- (void)setView:(UIView *)view;
- (void)setLocationInWindow:(CGPoint)location;
- (void)setPreviousLocationInWindow:(CGPoint)location;
- (void)setIsTap:(BOOL)isTap;
@end

@interface UIEvent (LBB5Private)
- (id)_initWithEventType:(NSInteger)type;
- (void)_addTouch:(UITouch *)touch forDelayedDelivery:(BOOL)delayed;
- (void)_clearTouches;
@end

// —— HID 入队（原版「老贝贝连点器」同款）——
@interface UIApplication (LBB5Private)
- (UIEvent *)_touchesEvent;
- (void)_enqueueHIDEvent:(CFTypeRef)event;
@end

@interface UIWindow (LBB5Private)
- (uint32_t)_contextId;
@end

#pragma mark - IOKit / BackBoardServices 动态符号

typedef CFTypeRef ACHIDEventRef;
typedef CFTypeRef ACHIDClientRef;

// 真实 ABI（直接逆向原版「老贝贝连点器」v5.0 的反汇编确认，arm64）：
// IOHIDEventRef IOHIDEventCreateDigitizerEvent(CFAllocatorRef, uint64_t timeStamp,
//     uint32_t transducerType, uint32_t index, uint32_t identity,
//     uint32_t eventMask, uint32_t buttonMask,
//     double x, y, z, tipPressure, barrelPressure, twist,
//     Boolean range, Boolean touch);         —— 共 15 参，浮点全是 double(IOHIDFloat=CGFloat)
// 原版汇编：w2=0x23(Hand) w3=0 w4=0 w5=2(Touch) w6=0 d0-d5=0 w7=0(range) [sp]=1(touch)
typedef ACHIDEventRef (*ACCreateDigitizerFn)(CFAllocatorRef, uint64_t,
    uint32_t, uint32_t, uint32_t, uint32_t, uint32_t,
    double, double, double, double, double, double,
    uint8_t, uint8_t);
// IOHIDEventRef IOHIDEventCreateDigitizerFingerEvent(CFAllocatorRef, uint64_t timeStamp,
//     uint32_t index, uint32_t identity, uint32_t eventMask,
//     double x, y, z, tipPressure, twist,
//     Boolean range, Boolean touch, uint32_t options);   —— 共 13 参
// 原版汇编：w2=w3=slot+1 w4=7(固定全掩码) d0=x d1=y d2=0 d3=0(tip) d4=0(twist) w5=w6=isTouch w7=0
typedef ACHIDEventRef (*ACCreateFingerFn)(CFAllocatorRef, uint64_t,
    uint32_t, uint32_t, uint32_t,
    double, double, double, double, double,
    uint8_t, uint8_t, uint32_t);
typedef void  (*ACAppendEventFn)(ACHIDEventRef, ACHIDEventRef);
typedef void  (*ACSetFloatFn)(ACHIDEventRef, uint32_t, float);
typedef void  (*ACSetIntFn)(ACHIDEventRef, uint32_t, uint32_t);
typedef void  (*ACSetSenderFn)(ACHIDEventRef, uint64_t);
typedef ACHIDClientRef (*ACClientCreateFn)(CFAllocatorRef);
typedef void  (*ACDispatchFn)(ACHIDClientRef, ACHIDEventRef);
// void BKSHIDEventSetDigitizerInfo(IOHIDEventRef event, uint32_t contextID,
//     uint8_t systemGestureisTouching, uint8_t isSystemGestureStateChangeEvent,
//     CFStringRef displayUUID, CFTimeInterval initialTouchTimestamp, float maxForce);
// —— 共 7 参（原版汇编：d0=0 double, s1=0 float）
typedef void  (*ACBKSDigitizerInfoFn)(ACHIDEventRef, uint32_t, uint8_t, uint8_t, void *, double, float);

// —— IOHIDEventFieldDigitizer 枚举值（digitizer 页 = 0xb，从原版反汇编的 movk #0xb 直接确认）——
#define kACFieldDigitizerType3      0xb000d   // 原版设 0x23（Hand transducer 标识）
#define kACFieldDigitizerType4      0xb000e   // 原版设 1
#define kACFieldDigitizerType5      0xb000f   // 原版设 1
#define kACFieldMajorRadius         0xb0014   // 原版设 0.04
#define kACFieldMinorRadius         0xb0015   // 原版设 0.04
#define kACFieldIsDisplayIntegrated 0xb0019   // 原版设 1（创建 parent 后立刻设）

// kIOHIDDigitizerTransducerTypeHand = 0x23（原版 mov w2, #0x23 直接确认）
#define kACTransducerTypeHand       0x23

// digitizer eventMask（原版 finger 固定用 7 = Range|Touch|Position）
#define kACDigitizerEventRange    (1u << 0)
#define kACDigitizerEventTouch    (1u << 1)
#define kACDigitizerEventPosition (1u << 2)
#define kACDigitizerEventMaskAll  (kACDigitizerEventRange | kACDigitizerEventTouch | kACDigitizerEventPosition)

// 原版硬编码 senderID（汇编 movk 组合 0xdefa:0xcedb:0xeeff:0xece5）
static const uint64_t kACSenderID = 0xdefacedbeeffece5ULL;

@interface HIDTouch () {
    ACCreateDigitizerFn _createDigitizer;
    ACCreateFingerFn    _createFinger;
    ACAppendEventFn     _appendEvent;
    ACSetFloatFn        _setFloat;
    ACSetIntFn          _setInt;
    ACSetSenderFn       _setSender;
    ACClientCreateFn    _clientCreate;
    ACDispatchFn        _dispatch;
    ACBKSDigitizerInfoFn _bksInfo;
    ACHIDClientRef      _client;
    BOOL                _resolved;
    NSUInteger          _lastSlot;      // 最近按下但未抬起的手指 slot（急停补发 up 用）
    CGPoint             _lastPoint;
}
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, UITouch *> *activeTouches;
@end

@implementation HIDTouch

+ (instancetype)shared {
    static HIDTouch *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[HIDTouch alloc] init]; });
    return s;
}

- (instancetype)init {
    if (self = [super init]) {
        _coordinateScale = 1.0;
        _useGlobalIfAvailable = NO;
        _activeTouches = [NSMutableDictionary dictionary];
        [self resolveSymbols];
    }
    return self;
}

- (void)resolveSymbols {
    // 顺序修复：原版通过 LC_LOAD_DYLIB 直接链接 IOKit（dyld 加载时就有符号）；
    // 我们必须先 dlopen IOKit 再 dlsym——否则宿主进程没加载过 IOKit 时全部 NULL，
    // 注入会静默失败（这正是之前"诊断正常却没反应"的一大嫌疑）。
    dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
    void *bks = dlopen("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices", RTLD_LAZY);

    _createDigitizer = (ACCreateDigitizerFn)dlsym(RTLD_DEFAULT, "IOHIDEventCreateDigitizerEvent");
    _createFinger    = (ACCreateFingerFn)dlsym(RTLD_DEFAULT, "IOHIDEventCreateDigitizerFingerEvent");
    _appendEvent     = (ACAppendEventFn)dlsym(RTLD_DEFAULT, "IOHIDEventAppendEvent");
    _setFloat        = (ACSetFloatFn)dlsym(RTLD_DEFAULT, "IOHIDEventSetFloatValue");
    _setInt          = (ACSetIntFn)dlsym(RTLD_DEFAULT, "IOHIDEventSetIntegerValue");
    _setSender       = (ACSetSenderFn)dlsym(RTLD_DEFAULT, "IOHIDEventSetSenderID");
    _clientCreate    = (ACClientCreateFn)dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientCreate");
    _dispatch        = (ACDispatchFn)dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientDispatchEvent");
    if (!_dispatch && bks) _dispatch = (ACDispatchFn)dlsym(bks, "IOHIDEventSystemClientDispatchEvent");
    if (!_clientCreate && bks) _clientCreate = (ACClientCreateFn)dlsym(bks, "IOHIDEventSystemClientCreate");

    if (bks) _bksInfo = (ACBKSDigitizerInfoFn)dlsym(bks, "BKSHIDEventSetDigitizerInfo");

    _resolved = (_createDigitizer && _createFinger && _appendEvent &&
                 _setFloat && _setInt && _clientCreate && _dispatch);
    if (_resolved && _clientCreate) _client = _clientCreate(kCFAllocatorDefault);

    BOOL canEnqueue = [[UIApplication sharedApplication] respondsToSelector:@selector(_enqueueHIDEvent:)];
    ACLog(@"注入能力：HID入队=%@ 全局派发=%@ UITouch=可用",
          canEnqueue ? @"✓" : @"✗", _resolved ? @"✓" : @"✗");
}

- (UIApplication *)_app { return [UIApplication sharedApplication]; }
- (BOOL)hidEnqueueAvailable {
    return [self _app] && [[self _app] respondsToSelector:@selector(_enqueueHIDEvent:)]
           && _createDigitizer && _createFinger && _appendEvent;
}
- (BOOL)globalChannelAvailable { return _resolved && _client != NULL; }

// 一行诊断信息：测试按钮点击后显示到悬浮球状态条，用户截图即可回报
- (NSString *)diagnosticInfo {
    BOOL enq = [[self _app] respondsToSelector:@selector(_enqueueHIDEvent:)];
    UIWindow *hw = [self hostWindowForInjection];
    uint32_t ctx = (hw && [hw respondsToSelector:@selector(_contextId)])
                   ? (uint32_t)[(id)hw _contextId] : 0;
    NSString *chName = @"?";
    switch ([self effectiveChannel]) {
        case ACInjectChannelInProcess:  chName = @"UITouch"; break;
        case ACInjectChannelGlobalHID:  chName = @"全局HID"; break;
        case ACInjectChannelHIDEnqueue: chName = @"HID入队"; break;
    }
    return [NSString stringWithFormat:@"通道=%@ 入队API=%@ ctx=%u BKS=%@",
            chName, enq ? @"有" : @"无", ctx, _bksInfo ? @"有" : @"无"];
}

- (ACInjectChannel)effectiveChannel {
    NSInteger cfg = [[ACConfig shared] injectChannel];
    if (cfg == ACInjectChannelHIDEnqueue) {
        return [self hidEnqueueAvailable] ? ACInjectChannelHIDEnqueue : ACInjectChannelInProcess;
    }
    if (cfg == ACInjectChannelGlobalHID) {
        return [self globalChannelAvailable] ? ACInjectChannelGlobalHID : ACInjectChannelInProcess;
    }
    return ACInjectChannelInProcess;
}

- (UIWindow *)keyWindow {
    UIWindow *w = nil;
    if ([[self _app] respondsToSelector:@selector(keyWindow)]) {
        w = [self _app].keyWindow;
    }
    if (!w) {
        for (UIScene *scene in [self _app].connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) {
                for (UIWindow *win in ((UIWindowScene *)scene).windows) if (win.isKeyWindow) { w = win; break; }
            }
            if (w) break;
        }
    }
    return w;
}

// 事件必须投递到「宿主 App 自己的窗口」——绝不能是我们自己的悬浮窗，
// 否则 contextId 绑错，事件被路由到悬浮窗、宿主界面毫无反应。
- (UIWindow *)hostWindowForInjection {
    for (UIWindow *w in [self _app].windows) {
        NSString *cls = NSStringFromClass([w class]);
        if ([cls containsString:@"ACPassthroughWindow"]) continue;   // 我们自己的悬浮窗
        if (w.hidden || w.frame.size.width <= 0 || w.frame.size.height <= 0) continue;
        return w;
    }
    return [self keyWindow];
}

#pragma mark - 通道 0：进程内 UITouch 伪造

- (void)sendInProcessPhase:(ACTouchPhase)phase point:(CGPoint)point touchID:(NSUInteger)tid {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *window = [self keyWindow];
        if (!window) return;
        UIApplication *app = [self _app];

        NSNumber *key = @(tid);
        UITouch *touch = self->_activeTouches[key];
        UITouchPhase uiPhase = (UITouchPhase)phase;
        NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];

        if (phase == ACTouchPhaseBegan || !touch) {
            if ([UITouch instancesRespondToSelector:@selector(initWithPoint:andWindow:)]) {
                touch = [[UITouch alloc] initWithPoint:point andWindow:window];
            }
            if (!touch) touch = [[UITouch alloc] init];
            if ([touch respondsToSelector:@selector(setWindow:)]) [touch setWindow:window];
            if ([touch respondsToSelector:@selector(setTapCount:)]) [touch setTapCount:1];
            if ([touch respondsToSelector:@selector(setIsTap:)]) [touch setIsTap:YES];
            [self->_activeTouches setObject:touch forKey:key];
        }
        if ([touch respondsToSelector:@selector(setPhase:)]) [touch setPhase:uiPhase];
        if ([touch respondsToSelector:@selector(setTimestamp:)]) [touch setTimestamp:now];
        if ([touch respondsToSelector:@selector(setLocationInWindow:)]) [touch setLocationInWindow:point];
        if ([touch respondsToSelector:@selector(setPreviousLocationInWindow:)]) [touch setPreviousLocationInWindow:point];
        if ([touch respondsToSelector:@selector(setView:)]) {
            UIView *hit = [window hitTest:point withEvent:nil];
            [touch setView:hit ?: window];
        }

        UIEvent *event = nil;
        if ([app respondsToSelector:@selector(_touchesEvent)]) event = [app _touchesEvent];
        if (!event && [UIEvent instancesRespondToSelector:@selector(_initWithEventType:)]) {
            event = [[UIEvent alloc] _initWithEventType:0];
        }
        if (!event) return;
        if ([event respondsToSelector:@selector(_clearTouches)]) [event _clearTouches];
        if ([event respondsToSelector:@selector(_addTouch:forDelayedDelivery:)]) {
            [event _addTouch:touch forDelayedDelivery:NO];
        }
        [app sendEvent:event];

        if (phase == ACTouchPhaseEnded) [self->_activeTouches removeObjectForKey:key];
    });
}

#pragma mark - 公共：构造 IOHIDEvent（逐字节复刻原版 v5.0 的反汇编实现）

// 原版相位映射：down=1, move=2, up=0（isTouch = 相位 != 0）
static inline int ACRawTypeForPhase(ACTouchPhase phase) {
    switch (phase) {
        case ACTouchPhaseBegan: return 1;
        case ACTouchPhaseMoved: return 2;
        default:                return 0;   // ended
    }
}

// 原版的 parent（手型容器）是进程级单例：创建一次永不重建，
// 每次 down/move/up 都往同一个 parent 上 append 新的 finger。
// 系统靠它把 down/up 关联到同一只"手"——我们之前每次新建 parent 是关键差异之一。
static ACHIDEventRef sACParentEvent = NULL;

- (ACHIDEventRef)ensureParentEvent {
    if (sACParentEvent) return sACParentEvent;
    uint64_t ts = mach_absolute_time();
    // 父事件（手型容器）：transducerType=0x23, index=0, identity=0,
    // eventMask=Touch(2), buttonMask=0, 坐标压力全 0, range=0, touch=1
    ACHIDEventRef parent = _createDigitizer(kCFAllocatorDefault, ts,
        kACTransducerTypeHand, 0, 0, kACDigitizerEventTouch, 0,
        0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
        (uint8_t)0, (uint8_t)1);
    if (!parent) return NULL;
    if (_setInt) {
        // 原版创建 parent 后立即设置的 4 个字段（digitizer 页 0xb）
        _setInt(parent, kACFieldIsDisplayIntegrated, 1);   // 屏幕集成触摸（缺了必被丢）
        _setInt(parent, kACFieldDigitizerType3, kACTransducerTypeHand);
        _setInt(parent, kACFieldDigitizerType4, 1);
        _setInt(parent, kACFieldDigitizerType5, 1);
    }
    sACParentEvent = parent;
    return sACParentEvent;
}

// 每次 down/move/up：确保 parent → 创建 finger（新时间戳）→ append 到同一个 parent
- (ACHIDEventRef)buildDigitizerEvent:(ACTouchPhase)phase point:(CGPoint)point
                               scale:(CGFloat)s touchID:(NSUInteger)tid
                          senderID:(BOOL)useSender {
    ACHIDEventRef parent = [self ensureParentEvent];
    if (!parent) return NULL;

    uint64_t ts = mach_absolute_time();
    double x = (double)(point.x * s), y = (double)(point.y * s);
    int rawType = ACRawTypeForPhase(phase);
    BOOL touching = (rawType != 0);
    // 原版 finger 槽位 1~10（index=identity=槽位）
    uint32_t slot = (uint32_t)(tid % 9) + 1;

    // 子 finger 事件：index=identity=slot, eventMask=7 固定全掩码,
    // x/y, z=0, tipPressure=0, twist=0, range=touch=isTouch, options=0
    ACHIDEventRef finger = _createFinger(kCFAllocatorDefault, ts,
        slot, slot, kACDigitizerEventMaskAll,
        x, y, 0.0, 0.0, 0.0,
        (uint8_t)touching, (uint8_t)touching, 0);
    if (finger) {
        if (_setFloat) {
            _setFloat(finger, kACFieldMajorRadius, 0.04f);   // 原版常量 0.04
            _setFloat(finger, kACFieldMinorRadius, 0.04f);
        }
        _appendEvent(parent, finger);
        CFRelease(finger);
    }
    return parent;   // 单例，不释放
}

// 原版 sendEvent(event, contextId) 的完整复刻：
//   down/move/up 全部：BKSHIDEventSetDigitizerInfo 绑窗口 → _enqueueHIDEvent: 入队
//                     → SetSenderID(0xdefacedbeeffece5) → IOHIDEventSystemClientDispatchEvent
//   （原版 up 事件同样绑 ctx 入队——ctx 取自槽位记录，同一窗口）
- (void)dispatchHIDEvent:(ACHIDEventRef)parent {
    uint32_t contextId = 0;
    UIWindow *w = [self hostWindowForInjection];
    if (w && [w respondsToSelector:@selector(_contextId)]) {
        contextId = (uint32_t)[(id)w _contextId];
    }
    if (contextId != 0) {
        if (_bksInfo) _bksInfo(parent, contextId, 0, 0, NULL, 0.0, 0.f);
        [(id)[self _app] _enqueueHIDEvent:parent];
    }
    if (_setSender) _setSender(parent, kACSenderID);
    if (_dispatch && _client) _dispatch(_client, parent);
}

#pragma mark - 通道 1：IOHIDEventSystemClient 系统派发

- (void)sendGlobalPhase:(ACTouchPhase)phase point:(CGPoint)point touchID:(NSUInteger)tid {
    if (![self globalChannelAvailable]) {
        [self sendInProcessPhase:phase point:point touchID:tid];
        return;
    }
    ACHIDEventRef parent = [self buildDigitizerEvent:phase point:point
                                               scale:self.coordinateScale touchID:tid
                                            senderID:YES];
    if (!parent) return;
    [self dispatchHIDEvent:parent];
}

#pragma mark - 通道 2：HID 入队 + 派发（原版同款，推荐）

- (void)sendHIDEnqueuePhase:(ACTouchPhase)phase point:(CGPoint)point touchID:(NSUInteger)tid {
    if (![self hidEnqueueAvailable]) {
        [self sendInProcessPhase:phase point:point touchID:tid];
        return;
    }
    ACHIDEventRef parent = [self buildDigitizerEvent:phase point:point
                                               scale:self.coordinateScale touchID:tid
                                            senderID:YES];
    if (!parent) return;
    [self dispatchHIDEvent:parent];
}

#pragma mark - 统一入口

// 原子计数：正在飞行的"注入"触摸（Began +1 / Ended -1）
+ (BOOL)syntheticTouchInFlight { return gACSyntheticPending > 0; }

- (void)sendPhase:(ACTouchPhase)phase point:(CGPoint)point touchID:(NSUInteger)touchID {
    // 记录"按下未抬起"的手指，急停时补发 up（单独 up 不会产生点击）
    if (phase == ACTouchPhaseBegan) {
        _lastSlot = touchID; _lastPoint = point;
        gACSleepCancelled = 0;   // 新一轮动作开始，恢复延时
        __sync_fetch_and_add(&gACSyntheticPending, 1);
    }
    if (phase == ACTouchPhaseEnded) {
        if (touchID == _lastSlot) _lastSlot = 0;
        if (gACSyntheticPending > 0) __sync_fetch_and_sub(&gACSyntheticPending, 1);
    }
    if (self.onTouch) self.onTouch(phase, point, touchID);
    switch ([self effectiveChannel]) {
        case ACInjectChannelGlobalHID:  [self sendGlobalPhase:phase point:point touchID:touchID]; break;
        case ACInjectChannelHIDEnqueue: [self sendHIDEnqueuePhase:phase point:point touchID:touchID]; break;
        default:                        [self sendInProcessPhase:phase point:point touchID:touchID]; break;
    }
}

- (void)cancelAllTouches {
    gACSleepCancelled = 1;   // 立刻打断长按/滑动中的 usleep
    // 进程内通道：所有活跃 UITouch 补发 ended
    NSArray *keys = [_activeTouches allKeys];
    for (NSNumber *k in keys) {
        UITouch *t = _activeTouches[k];
        CGPoint p = t ? [t locationInView:nil] : CGPointZero;
        [self sendPhase:ACTouchPhaseEnded point:p touchID:k.unsignedIntegerValue];
    }
    [_activeTouches removeAllObjects];
    // HID 两条通道：给最近按下的 slot 补一个 up，避免手指"卡在按下状态"
    if (_lastSlot > 0) {
        [self sendPhase:ACTouchPhaseEnded point:_lastPoint touchID:_lastSlot];
        _lastSlot = 0;
    }
    ACLog(@"急停：已抬起所有按下中的手指");
}

static volatile int32_t gACSleepCancelled = 0;   // 急停时置 1，让长按/滑动的 sleep 立刻返回

static void ACSleepMs(NSInteger ms) {
    if (ms <= 0) return;
    NSInteger left = ms;
    while (left > 0 && !gACSleepCancelled) {
        NSInteger step = MIN(20, left);
        usleep((useconds_t)(step * 1000));
        left -= step;
    }
}

// UITouch 通道是异步派发，began/ended 之间用 dispatch_after 排队保证真实间隔；
// HID 两条通道是同步调用，直接 usleep。
- (void)sendEndedLater:(ACTouchPhase)channelCheck point:(CGPoint)p touchID:(NSUInteger)tid afterMs:(NSInteger)ms {
    if ([self effectiveChannel] == ACInjectChannelInProcess) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(ms * NSEC_PER_MSEC)),
                       dispatch_get_main_queue(), ^{
            [self sendPhase:ACTouchPhaseEnded point:p touchID:tid];
        });
    } else {
        ACSleepMs(ms);
        [self sendPhase:ACTouchPhaseEnded point:p touchID:tid];
    }
}

- (void)tapAt:(CGPoint)p holdMs:(NSInteger)ms touchID:(NSUInteger)tid {
    [self sendPhase:ACTouchPhaseBegan point:p touchID:tid];
    [self sendEndedLater:ACTouchPhaseBegan point:p touchID:tid afterMs:(ms > 0 ? ms : 60)];
}

- (void)doubleTapAt:(CGPoint)p holdMs:(NSInteger)ms gapMs:(NSInteger)gap touchID:(NSUInteger)tid {
    [self tapAt:p holdMs:ms touchID:tid];
    NSInteger gapMsReal = gap > 0 ? gap : 120;
    if ([self effectiveChannel] == ACInjectChannelInProcess) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(gapMsReal * NSEC_PER_MSEC)),
                       dispatch_get_main_queue(), ^{
            [self tapAt:p holdMs:ms touchID:tid + 1];
        });
    } else {
        ACSleepMs(gapMsReal);
        [self tapAt:p holdMs:ms touchID:tid + 1];
    }
}

- (void)longPressAt:(CGPoint)p holdMs:(NSInteger)ms touchID:(NSUInteger)tid {
    [self tapAt:p holdMs:(ms > 0 ? ms : 1000) touchID:tid];
}

// 「自定义速度」= 步数 + 总时长，两者独立可调（对应原版 滑动步数 / 滑动时间）
- (void)swipeFrom:(CGPoint)from to:(CGPoint)to steps:(NSInteger)steps
         durationMs:(NSInteger)duration touchID:(NSUInteger)tid {
    NSInteger n = MAX(2, steps);
    NSInteger total = MAX(1, duration);
    BOOL sync = ([self effectiveChannel] != ACInjectChannelInProcess);
    [self sendPhase:ACTouchPhaseBegan point:from touchID:tid];
    for (NSInteger i = 1; i < n; i++) {
        CGFloat t = (CGFloat)i / (CGFloat)(n - 1);
        CGPoint p = CGPointMake(from.x + (to.x - from.x) * t, from.y + (to.y - from.y) * t);
        if (sync) ACSleepMs(total / n);   // HID 通道：先等再发，节奏真实
        [self sendPhase:ACTouchPhaseMoved point:p touchID:tid];
        if (!sync) ACSleepMs(total / n);  // UITouch 通道：派发是异步的，直接等
    }
    [self sendPhase:ACTouchPhaseEnded point:to touchID:tid];
}

@end
