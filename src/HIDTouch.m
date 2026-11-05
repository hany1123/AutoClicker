//
//  HIDTouch.m
//
#import "HIDTouch.h"
#import <dlfcn.h>
#import <mach/mach_time.h>
#import <objc/runtime.h>

#pragma mark - 进程内注入所需的 UIKit 私有声明（PTFakeTouch 风格，iOS 7~16 稳定）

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

@interface UIApplication (LBB5Private)
- (UIEvent *)_touchesEvent;
@end

#pragma mark - 全局注入：IOKit / BackBoardServices 动态符号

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
typedef void  (*ACBKSDigitizerInfoFn)(ACHIDEventRef, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t);

// IOHIDEventFieldDigitizer*（IOHIDEventTypes.h）
#define kACFieldDigitizerX       0x30000
#define kACFieldDigitizerY       0x30001
#define kACFieldDigitizerTouch   0x30010
#define kACFieldDigitizerRange   0x30011
#define kACFieldDigitizerPressure 0x30003

// digitizer eventMask
#define kACDigitizerEventRange   (1u << 0)
#define kACDigitizerEventTouch   (1u << 1)
#define kACDigitizerEventPosition (1u << 2)

@interface HIDTouch () {
    ACCreateDigitizerFn _createDigitizer;
    ACCreateFingerFn    _createFinger;
    ACAppendEventFn     _appendEvent;
    ACSetFloatFn        _setFloat;
    ACSetIntFn          _setInt;
    ACSetSenderFn       _setSender;
    ACClientCreateFn    _clientCreate;
    ACDispatchFn        _dispatch;
    ACBKSDigitizerInfoFn _bksDigitizerInfo;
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
        _channel = ACInjectChannelInProcess;
        _coordinateScale = 1.0;
        _useGlobalIfAvailable = NO;
        _activeTouches = [NSMutableDictionary dictionary];
        [self resolveSymbols];
    }
    return self;
}

- (void)resolveSymbols {
    _createDigitizer   = (ACCreateDigitizerFn)dlsym(RTLD_DEFAULT, "IOHIDEventCreateDigitizerEvent");
    _createFinger      = (ACCreateFingerFn)dlsym(RTLD_DEFAULT, "IOHIDEventCreateDigitizerFingerEvent");
    _appendEvent       = (ACAppendEventFn)dlsym(RTLD_DEFAULT, "IOHIDEventAppendEvent");
    _setFloat          = (ACSetFloatFn)dlsym(RTLD_DEFAULT, "IOHIDEventSetFloatValue");
    _setInt            = (ACSetIntFn)dlsym(RTLD_DEFAULT, "IOHIDEventSetIntegerValue");
    _setSender         = (ACSetSenderFn)dlsym(RTLD_DEFAULT, "IOHIDEventSetSenderID");
    _clientCreate      = (ACClientCreateFn)dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientCreate");
    _dispatch          = (ACDispatchFn)dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientDispatchEvent");

    // 可选：BackBoardServices 用于把事件绑定到当前屏幕 contextId
    void *bks = dlopen("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices", RTLD_LAZY);
    if (bks) _bksDigitizerInfo = (ACBKSDigitizerInfoFn)dlsym(bks, "BKSHIDEventSetDigitizerInfo");

    _resolved = (_createDigitizer && _createFinger && _appendEvent &&
                 _setFloat && _setInt && _clientCreate && _dispatch);
    if (_resolved && _clientCreate) _client = _clientCreate(kCFAllocatorDefault);
    ACLog(@"全局 HID 通道 %@（进程内通道始终可用）", _resolved ? @"可用" : @"不可用");
}

- (BOOL)globalChannelAvailable { return _resolved && _client != NULL; }

- (ACInjectChannel)effectiveChannel {
    if (_channel == ACInjectChannelGlobalHID) {
        return [self globalChannelAvailable] ? ACInjectChannelGlobalHID : ACInjectChannelInProcess;
    }
    return ACInjectChannelInProcess;
}

#pragma mark - 通道 A：进程内 sendEvent

- (UIWindow *)keyWindow {
    UIWindow *w = nil;
    if ([[UIApplication sharedApplication] respondsToSelector:@selector(keyWindow)]) {
        w = [UIApplication sharedApplication].keyWindow;
    }
    if (!w) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) {
                for (UIWindow *win in ((UIWindowScene *)scene).windows) if (win.isKeyWindow) { w = win; break; }
            }
            if (w) break;
        }
    }
    return w;
}

- (void)sendInProcessPhase:(ACTouchPhase)phase point:(CGPoint)point touchID:(NSUInteger)tid {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *window = [self keyWindow];
        if (!window) return;
        UIApplication *app = [UIApplication sharedApplication];

        NSNumber *key = @(tid);
        UITouch *touch = self->_activeTouches[key];
        UITouchPhase uiPhase = (UITouchPhase)phase;
        NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];

        if (phase == ACTouchPhaseBegan || !touch) {
            // 优先用带坐标的私有初始化器（PTFakeTouch 同款），拿不到再退回空对象 + setter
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

#pragma mark - 通道 B：IOHIDEvent 全局派发

- (void)sendGlobalPhase:(ACTouchPhase)phase point:(CGPoint)point touchID:(NSUInteger)tid {
    if (![self globalChannelAvailable]) {
        [self sendInProcessPhase:phase point:point touchID:tid];
        return;
    }
    uint64_t ts = mach_absolute_time();
    CGFloat s = self.coordinateScale;
    float x = (float)(point.x * s), y = (float)(point.y * s);
    uint32_t mask = kACDigitizerEventPosition | kACDigitizerEventRange |
                    ((phase != ACTouchPhaseEnded) ? kACDigitizerEventTouch : 0);

    ACHIDEventRef parent = _createDigitizer(kCFAllocatorDefault, ts,
        0 /* transducerType: hand */, (uint32_t)tid, (uint32_t)tid + 1,
        mask, 0, 0,
        x, y, 0.f, 0.f, 0.f, 0.f, 0.f, 0.f,
        0.f, 0.f, 0.f, 0.f, 0.f, 0.f);
    if (!parent) return;

    ACHIDEventRef finger = _createFinger(kCFAllocatorDefault, ts,
        (uint32_t)tid, (uint32_t)tid + 1, mask,
        x, y, 0.f, (phase == ACTouchPhaseEnded ? 0.f : 0.3f), 0.f, 0);
    if (finger) {
        // 用 Set*Value 覆写坐标与触摸标志，绕开不同 iOS 版本的参数顺序差异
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
    if (_setSender) _setSender(parent, 0x8000000817319375ULL);
    if (_bksDigitizerInfo) _bksDigitizerInfo(parent, 0, 0, 0, 0, 0);
    _dispatch(_client, parent);
    CFRelease(parent);
}

#pragma mark - 统一入口

- (void)sendPhase:(ACTouchPhase)phase point:(CGPoint)point touchID:(NSUInteger)touchID {
    if (self.onTouch) self.onTouch(phase, point, touchID);
    if ([self effectiveChannel] == ACInjectChannelGlobalHID) {
        [self sendGlobalPhase:phase point:point touchID:touchID];
    } else {
        [self sendInProcessPhase:phase point:point touchID:touchID];
    }
}

static void ACSleepMs(NSInteger ms) {
    if (ms <= 0) return;
    usleep((useconds_t)(ms * 1000));
}

- (void)tapAt:(CGPoint)p holdMs:(NSInteger)ms touchID:(NSUInteger)tid {
    [self sendPhase:ACTouchPhaseBegan point:p touchID:tid];
    ACSleepMs(ms > 0 ? ms : 60);
    [self sendPhase:ACTouchPhaseEnded point:p touchID:tid];
}

- (void)doubleTapAt:(CGPoint)p holdMs:(NSInteger)ms gapMs:(NSInteger)gap touchID:(NSUInteger)tid {
    [self tapAt:p holdMs:ms touchID:tid];
    ACSleepMs(gap > 0 ? gap : 120);
    [self tapAt:p holdMs:ms touchID:tid + 1];
}

- (void)longPressAt:(CGPoint)p holdMs:(NSInteger)ms touchID:(NSUInteger)tid {
    [self sendPhase:ACTouchPhaseBegan point:p touchID:tid];
    ACSleepMs(ms > 0 ? ms : 1000);
    [self sendPhase:ACTouchPhaseEnded point:p touchID:tid];
}

// 「自定义速度」= 步数 + 总时长，两者独立可调（对应原版 滑动步数 / 滑动时间）
- (void)swipeFrom:(CGPoint)from to:(CGPoint)to steps:(NSInteger)steps
         durationMs:(NSInteger)duration touchID:(NSUInteger)tid {
    NSInteger n = MAX(2, steps);
    NSInteger total = MAX(1, duration);
    [self sendPhase:ACTouchPhaseBegan point:from touchID:tid];
    for (NSInteger i = 1; i < n; i++) {
        CGFloat t = (CGFloat)i / (CGFloat)(n - 1);
        CGPoint p = CGPointMake(from.x + (to.x - from.x) * t, from.y + (to.y - from.y) * t);
        [self sendPhase:ACTouchPhaseMoved point:p touchID:tid];
        ACSleepMs(total / n);
    }
    [self sendPhase:ACTouchPhaseEnded point:to touchID:tid];
}

@end
