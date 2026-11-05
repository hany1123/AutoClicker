//
//  HIDTouch.m
//
#import "HIDTouch.h"
#import "ACConfig.h"
#import <dlfcn.h>
#import <mach/mach_time.h>
#import <unistd.h>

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

// iOS 13~16 真实 ABI（对照社区验证过的 SimulateTouch 实现，GitHub discussion #127485）：
// IOHIDEventRef IOHIDEventCreateDigitizerEvent(CFAllocatorRef, uint64_t timeStamp,
//     uint32_t transducerType, uint32_t index, uint32_t identity,
//     uint32_t eventMask, uint32_t buttonMask,
//     float x, y, z, tipPressure, barrelPressure, twist,
//     Boolean range, Boolean touch);         —— 共 15 个参数
typedef ACHIDEventRef (*ACCreateDigitizerFn)(CFAllocatorRef, uint64_t,
    uint32_t, uint32_t, uint32_t, uint32_t, uint32_t,
    float, float, float, float, float, float,
    uint8_t, uint8_t);
// IOHIDEventRef IOHIDEventCreateDigitizerFingerEvent(CFAllocatorRef, uint64_t timeStamp,
//     uint32_t index, uint32_t identity, uint32_t eventMask,
//     float x, y, z, tipPressure, twist,
//     Boolean range, Boolean touch, uint32_t options);   —— 共 13 个参数
typedef ACHIDEventRef (*ACCreateFingerFn)(CFAllocatorRef, uint64_t,
    uint32_t, uint32_t, uint32_t,
    float, float, float, float, float,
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
// —— 共 7 个参数（CFTimeInterval=double 走浮点寄存器，maxForce=float）
typedef void  (*ACBKSDigitizerInfoFn)(ACHIDEventRef, uint32_t, uint8_t, uint8_t, void *, double, float);

// —— IOHIDEventFieldDigitizer 枚举值（IOHIDEventTypes.h 泄露头，X=0x30000 起步顺延）——
#define kACFieldTiltX               0x30007
#define kACFieldTiltY               0x30008
#define kACFieldAltitude            0x30009
#define kACFieldMajorRadius         0x3000b
#define kACFieldIsDisplayIntegrated 0x30016

// kIOHIDDigitizerTransducerTypeHand —— 父事件用手型容器（社区验证实现同款）
#define kACTransducerTypeHand       2

// digitizer eventMask
#define kACDigitizerEventRange    (1u << 0)
#define kACDigitizerEventTouch    (1u << 1)
#define kACDigitizerEventPosition (1u << 2)

static const uint64_t kACSenderID = 0x8000000817319375ULL;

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
    _createDigitizer = (ACCreateDigitizerFn)dlsym(RTLD_DEFAULT, "IOHIDEventCreateDigitizerEvent");
    _createFinger    = (ACCreateFingerFn)dlsym(RTLD_DEFAULT, "IOHIDEventCreateDigitizerFingerEvent");
    _appendEvent     = (ACAppendEventFn)dlsym(RTLD_DEFAULT, "IOHIDEventAppendEvent");
    _setFloat        = (ACSetFloatFn)dlsym(RTLD_DEFAULT, "IOHIDEventSetFloatValue");
    _setInt          = (ACSetIntFn)dlsym(RTLD_DEFAULT, "IOHIDEventSetIntegerValue");
    _setSender       = (ACSetSenderFn)dlsym(RTLD_DEFAULT, "IOHIDEventSetSenderID");
    _clientCreate    = (ACClientCreateFn)dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientCreate");
    _dispatch        = (ACDispatchFn)dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientDispatchEvent");

    void *bks = dlopen("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices", RTLD_LAZY);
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

#pragma mark - 公共：构造 IOHIDEvent（通道 1/2 共用）

- (ACHIDEventRef)buildDigitizerEvent:(ACTouchPhase)phase point:(CGPoint)point
                               scale:(CGFloat)s touchID:(NSUInteger)tid
                          senderID:(BOOL)useSender {
    uint64_t ts = mach_absolute_time();
    float x = (float)(point.x * s), y = (float)(point.y * s);
    BOOL touching = (phase != ACTouchPhaseEnded);

    // 事件掩码：按下/抬起 = Touch|Range，移动 = Position（社区验证实现同款）
    uint32_t mask = (phase == ACTouchPhaseMoved)
                    ? kACDigitizerEventPosition
                    : (kACDigitizerEventTouch | kACDigitizerEventRange);

    // 父事件：手型容器（transducerType=Hand, eventMask=Touch, range=1, touch=0）
    ACHIDEventRef parent = _createDigitizer(kCFAllocatorDefault, ts,
        kACTransducerTypeHand, 0, 0, kACDigitizerEventTouch, 0,
        0.f, 0.f, 0.f, 0.f, 0.f, 0.f,
        (uint8_t)1, (uint8_t)0);
    if (!parent) return NULL;

    if (_setInt) {
        // 关键：声明为屏幕集成触摸（不设这个系统会把事件当外接数字屏直接丢弃）
        _setInt(parent, kACFieldIsDisplayIntegrated, 1);
        _setInt(parent, kACFieldTiltX, kACTransducerTypeHand);
        _setInt(parent, kACFieldTiltY, 1);
        _setInt(parent, kACFieldAltitude, 1);
    }

    // 子 finger 事件：index=1, identity=3（社区验证实现同款，连续点击=同一根手指）
    ACHIDEventRef finger = _createFinger(kCFAllocatorDefault, ts,
        1, 3, mask,
        x, y, 0.f, 0.f, 0.f,
        (uint8_t)touching, (uint8_t)touching, 0);
    if (finger) {
        if (_setFloat) _setFloat(finger, kACFieldMajorRadius, 0.04f);
        _appendEvent(parent, finger);
        CFRelease(finger);
    }
    if (useSender && _setSender) _setSender(parent, kACSenderID);
    return parent;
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
    UIWindow *w = [self hostWindowForInjection];
    uint32_t contextId = (w && [w respondsToSelector:@selector(_contextId)])
                         ? (uint32_t)[(id)w _contextId] : 0;
    if (_bksInfo) _bksInfo(parent, contextId, 0, 0, NULL, 0.0, 0.f);
    _dispatch(_client, parent);
    CFRelease(parent);
}

#pragma mark - 通道 2：HID 事件入队（原版同款，推荐）

- (void)sendHIDEnqueuePhase:(ACTouchPhase)phase point:(CGPoint)point touchID:(NSUInteger)tid {
    if (![self hidEnqueueAvailable]) {
        [self sendInProcessPhase:phase point:point touchID:tid];
        return;
    }
    UIWindow *w = [self hostWindowForInjection];
    uint32_t contextId = 0;
    if (w && [w respondsToSelector:@selector(_contextId)]) {
        contextId = (uint32_t)[(id)w _contextId];
    }
    ACHIDEventRef parent = [self buildDigitizerEvent:phase point:point
                                               scale:self.coordinateScale touchID:tid
                                            senderID:YES];
    if (!parent) return;
    // 参考实现（SimulateTouch 社区验证版）两条投递路径都走：
    // ① BKSHIDEventSetDigitizerInfo 绑定宿主窗口 contextId
    // ② _enqueueHIDEvent: 入队（进程内，无权限要求）
    // ③ IOHIDEventSystemClientDispatchEvent 系统派发（有权限时全局生效，无权限时静默失败）
    if (_bksInfo) _bksInfo(parent, contextId, 0, 0, NULL, 0.0, 0.f);
    [(id)[self _app] _enqueueHIDEvent:parent];
    if (_dispatch && _client) _dispatch(_client, parent);
    CFRelease(parent);
}

#pragma mark - 统一入口

- (void)sendPhase:(ACTouchPhase)phase point:(CGPoint)point touchID:(NSUInteger)touchID {
    if (self.onTouch) self.onTouch(phase, point, touchID);
    switch ([self effectiveChannel]) {
        case ACInjectChannelGlobalHID:  [self sendGlobalPhase:phase point:point touchID:touchID]; break;
        case ACInjectChannelHIDEnqueue: [self sendHIDEnqueuePhase:phase point:point touchID:touchID]; break;
        default:                        [self sendInProcessPhase:phase point:point touchID:touchID]; break;
    }
}

static void ACSleepMs(NSInteger ms) {
    if (ms <= 0) return;
    usleep((useconds_t)(ms * 1000));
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
