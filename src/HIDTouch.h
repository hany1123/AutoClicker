//
//  HIDTouch.h —— 全局触摸模拟层
//
//  通道 0（进程内触摸）：构造 UITouch/UIEvent 走 sendEvent:。老方案，新系统上可能无效。
//  通道 1（全局 HID）  ：IOHIDEventSystemClientDispatchEvent，需要系统权限，巨魔沙盒大概率无效。
//  通道 2（HID 入队★推荐）：IOHIDEvent 构造 + BKSHIDEventSetDigitizerInfo(绑定窗口 contextId)
//                          + [UIApplication _enqueueHIDEvent:] —— 原版「老贝贝连点器」同款。
//
#import "ACCommon.h"

typedef NS_ENUM(NSInteger, ACTouchPhase) {
    ACTouchPhaseBegan  = 0,
    ACTouchPhaseMoved  = 1,
    ACTouchPhaseEnded  = 3,
};

typedef NS_ENUM(NSInteger, ACInjectChannel) {
    ACInjectChannelInProcess  = 0,   // UITouch 伪造
    ACInjectChannelGlobalHID  = 1,   // 系统级派发（需权限）
    ACInjectChannelHIDEnqueue = 2,   // 原版同款：HID 事件入队（推荐）
};

@interface HIDTouch : NSObject

+ (instancetype)shared;

@property (nonatomic, assign) CGFloat coordinateScale;    // 全局通道坐标缩放，默认 1.0（点坐标直传）
@property (nonatomic, assign) BOOL useGlobalIfAvailable; // 全局通道解析失败时自动回落

// 触摸轨迹可视化回调（悬浮球画圆圈/文本用）
@property (nonatomic, copy) void (^onTouch)(ACTouchPhase phase, CGPoint point, NSUInteger touchID);

- (BOOL)globalChannelAvailable;
- (BOOL)hidEnqueueAvailable;
- (ACInjectChannel)effectiveChannel;   // 依据配置与运行时能力决定实际通道
- (NSString *)diagnosticInfo;          // 一行诊断：实际通道/入队API/contextId
- (UIWindow *)hostWindowForInjection;  // 宿主 App 自己的窗口（排除悬浮窗）

// 底层：单指事件
- (void)sendPhase:(ACTouchPhase)phase point:(CGPoint)point touchID:(NSUInteger)touchID;
- (void)cancelAllTouches;   // 急停：抬起所有按下中的手指（防止点按住不放/卡触摸）
// 是否有"注入中"的触摸在飞（用于把注入点击和用户真实三连击急停区分开）
+ (BOOL)syntheticTouchInFlight;

// 高层动作
- (void)tapAt:(CGPoint)p holdMs:(NSInteger)ms touchID:(NSUInteger)tid;
- (void)doubleTapAt:(CGPoint)p holdMs:(NSInteger)ms gapMs:(NSInteger)gap touchID:(NSUInteger)tid;
- (void)longPressAt:(CGPoint)p holdMs:(NSInteger)ms touchID:(NSUInteger)tid;
- (void)swipeFrom:(CGPoint)from to:(CGPoint)to steps:(NSInteger)steps
         durationMs:(NSInteger)duration touchID:(NSUInteger)tid;

@end
