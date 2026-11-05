//
//  HIDTouch.h —— 全局触摸模拟层
//
//  通道 A（默认）：进程内注入。构造 UITouch/UIEvent 后走 [UIApplication sendEvent:]。
//                  不依赖私有 ABI，iOS 13~16 通用；对"注入到目标 App 的 tweak"完全够用。
//  通道 B（可选）：全局注入。与逆向原版一致，动态解析 IOKit 的 IOHIDEvent* 系列 +
//                  BackBoardServices，事件派发到系统 HID 层，可跨界面/跨窗口。
//
#import "ACCommon.h"

typedef NS_ENUM(NSInteger, ACTouchPhase) {
    ACTouchPhaseBegan  = 0,
    ACTouchPhaseMoved  = 1,
    ACTouchPhaseEnded  = 3,
};

typedef NS_ENUM(NSInteger, ACInjectChannel) {
    ACInjectChannelInProcess = 0,   // 默认
    ACInjectChannelGlobalHID = 1,
};

@interface HIDTouch : NSObject

+ (instancetype)shared;

@property (nonatomic, assign) ACInjectChannel channel;
@property (nonatomic, assign) CGFloat coordinateScale;    // 全局通道坐标缩放，默认 1.0（点坐标直传）
@property (nonatomic, assign) BOOL useGlobalIfAvailable; // 全局通道解析失败时自动回落到进程内

// 触摸轨迹可视化回调（悬浮球画圆圈/文本用）
@property (nonatomic, copy) void (^onTouch)(ACTouchPhase phase, CGPoint point, NSUInteger touchID);

- (BOOL)globalChannelAvailable;

// 底层：单指事件
- (void)sendPhase:(ACTouchPhase)phase point:(CGPoint)point touchID:(NSUInteger)touchID;

// 高层动作
- (void)tapAt:(CGPoint)p holdMs:(NSInteger)ms touchID:(NSUInteger)tid;
- (void)doubleTapAt:(CGPoint)p holdMs:(NSInteger)ms gapMs:(NSInteger)gap touchID:(NSUInteger)tid;
- (void)longPressAt:(CGPoint)p holdMs:(NSInteger)ms touchID:(NSUInteger)tid;
- (void)swipeFrom:(CGPoint)from to:(CGPoint)to steps:(NSInteger)steps
         durationMs:(NSInteger)duration touchID:(NSUInteger)tid;

@end
