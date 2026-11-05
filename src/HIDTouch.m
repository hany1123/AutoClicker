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

// IOHIDEventCreateDigitizerEvent 的常用 ABI（iOS 13~16）：
// 8 个整型参数 + 14 个浮点参数，随后用 Set*Value 覆写关键字段，避免版本差异。
typedef ACHIDEventRef (*ACCreateDigitizerFn)(CFAllocatorRef, uint64_t,
    uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t,
    float, float, float, float, float, float, float, float,
    float, float, float, float, float, float);
typedef ACHIDEventRef (*ACCreateFingerFn)(CFAllocatorRef, uint64_t,
    uint32_t, uint32_t, uint32_t, float, float, float, float, float, uint32_t);
typedef void  (*ACAppendEventFn)(ACHIDEventRef, ACHIDEventRef);
typedef void  (*ACSetFloatFn)(ACHIDEventRef, uint32_t, float);
typedef void  (*ACSetIntFn)(ACHIDEventRef, uint32_t, uint32_t);
typedef void  (*ACSetSenderFn)(ACHIDEventRef, uint64_t);
typedef ACHIDClientRef (*ACClientCreateFn)(CFAllocatorRef);
typedef void  (*ACDispatchFn)(ACHIDClientRef, ACHIDEventRef);
// BKSHIDEventSetDigitizerInfo(event, contextId, systemGestureisTouching, isTouching, displayUUID, initialTimestamp, touchCount, initialLocation)
typedef void  (*ACBKSDigitizerInfoFn)(ACHIDEventRef, uint32_t, uint8_t, uint8_t, void *, uint64_t, uint32_t, CGPoint);

// IOHIDEventFieldDigitizer*（IOHIDEventTypes.h）
#define kACFieldDigitizerX       0x30000
#define kACFieldDigitizerY       0x30001
#define kACFieldDigitizerTouch   0x30010
#define kACFieldDigitizerRange   0x30011
#define kACFieldDigitizerPressure 0x30003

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
    uint32_t mask = kACDigitizerEventPosition | kACDigitizerEventRange |
                    ((phase != ACTouchPhaseEnded) ? kACDigitizerEventTouch : 0);

    ACHIDEventRef parent = _createDigitizer(kCFAllocatorDefault, ts,
        0, (uint32_t)tid, (uint32_t)tid + 1, mask, 0, 0,
        x, y, 0.f, 0.f, 0.f, 0.f, 0.f, 0.f,
        0.f, 0.f, 0.f, 0.f, 0.f, 0.f);
    if (!parent) return NULL;

    ACHIDEventRef finger = _createFinger(kCFAllocatorDefault, ts,
        (uint32_t)tid, (uint32_t)tid + 1, mask,
        x, y, 0.f, (phase == ACTouchPhaseEnded ? 0.f : 0.3f), 0.f, 0);
    if (finger) {
        if (_setFloat) {
            _setFloat(finger, kACFieldDigitizerX, x);
            _setFloat(finger, kACFieldDigitizerY, y);
            _setFloat(finger, kACFieldDigitizerPressure, (phase == ACTouchPhaseEnded ? 0.f : 0.3f));
        }
        if (_setInt) {
            _setInt(finger, kACFieldDigitizerTouch, (phase != ACTouchPhaseEnded) ? 1 : 0);
            _setInt(finger, kACFieldDigitizerRange, 1);
        }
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
    if (_bksInfo) _bksInfo(parent, 0, 0, 0, NULL, 0, 0, CGPointZero);
    _dispatch(_client, parent);
    CFRelease(parent);
}

#pragma mark - 通道 2：HID 事件入队（原版同款，推荐）

- (void)sendHIDEnqueuePhase:(ACTouchPhase)phase point:(CGPoint)point touchID:(NSUInteger)tid {
    if (![self hidEnqueueAvailable]) {
        [self sendInProcessPhase:phase point:point touchID:tid];
        return;
    }
    UIWindow *w = [self keyWindow];
    uint32_t contextId = 0;
    if (w && [w respondsToSelector:@selector(_contextId)]) {
        contextId = (uint32_t)[(id)w _contextId];
    }
    ACHIDEventRef parent = [self buildDigitizerEvent:phase point:point
                                               scale:self.coordinateScale touchID:tid
                                            senderID:YES];
    if (!parent) return;
    if (_bksInfo) {
        // 绑定到当前窗口的显示上下文，BackBoard/UIKit 才知道事件属于谁
        _bksInfo(parent, contextId, 0, 0, NULL, 0, 0, CGPointZero);
    }
    [(id)[self _app] _enqueueHIDEvent:parent];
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
