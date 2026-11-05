//
//  ACRecorder.h —— 触摸录制与回放（对应原版「点击录制管理器」）
//
#import "ACCommon.h"

@interface ACRecorder : NSObject
+ (instancetype)shared;

@property (nonatomic, assign, readonly) BOOL recording;
@property (nonatomic, assign, readonly) BOOL playing;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *events;
@property (nonatomic, weak)   UIWindow *excludeWindow;   // 悬浮面板窗口不参与录制

// 由 Tweak.xm 的 %hook UIApplication -sendEvent: 转发
- (void)handleEvent:(UIEvent *)event;
- (void)startRecording;
- (void)stopRecording;
- (void)clear;
- (void)playEvents:(NSArray<NSDictionary *> *)events speed:(double)speed
        completion:(void (^)(void))completion;
- (void)stopPlayback;

@end
