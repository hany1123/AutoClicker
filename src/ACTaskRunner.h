//
//  ACTaskRunner.h —— 整体任务执行器（对应原版「整体任务执行器」）
//
#import "ACCommon.h"
#import "ACAction.h"

@interface ACTaskRunner : NSObject
+ (instancetype)shared;

@property (nonatomic, assign, readonly) BOOL running;
@property (nonatomic, assign) NSInteger overallRepeat;      // 0 = 无限循环
@property (nonatomic, assign, readonly) NSInteger currentRound;
@property (nonatomic, assign, readonly) NSInteger failedActionCount; // 本次运行累计「失败后跳过」的动作次数
@property (nonatomic, copy)   NSString *hintText;           // 顶部提示文本
@property (nonatomic, copy)   void (^onStateChanged)(BOOL running);
@property (nonatomic, copy)   void (^onHighlight)(NSArray<NSValue *> *rects); // 命中框提示

- (void)toggleWithActions:(NSArray<ACAction *> *)actions overallRepeat:(NSInteger)repeat;
- (void)startWithActions:(NSArray<ACAction *> *)actions overallRepeat:(NSInteger)repeat;
- (void)stop;
// 全局强制急停：任何入口（音量键/三连击/悬浮球/通知）都调它，
// 无条件置停止标志 + 释放所有按下中的手指 + 复位状态，避免"停不下来"
+ (void)emergencyStop;
- (void)previewAction:(ACAction *)action completion:(void (^)(void))completion; // 单步预览

@end
