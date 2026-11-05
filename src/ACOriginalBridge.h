//
//  ACOriginalBridge.h —— 桥接原版「老贝贝连点器 5.0」的执行引擎
//
//  策略：原版 dylib 的点击注入在巨魔环境实证可用，我们的复刻引擎暂不可用。
//  因此：当检测到原版已同时注入时，所有点击执行/停止都转发给原版引擎，
//  我们只负责 UI（悬浮球/编辑器/设置）和「随软件启动自动执行」。
//
//  原版运行时类（逆向自其 ObjC 元数据，中文类名/方法名）：
//    整体任务执行器 —— 开始执行动作列表:整体次数: / 停止执行 / 当前动作列表 / 正在执行
//    动作模型       —— 类型/备注/坐标X/坐标Y/点击按下时长/滑动起点X... (KVC 可设)
//
#import <Foundation/Foundation.h>

@class ACAction;

@interface ACOriginalBridge : NSObject

+ (BOOL)originalAvailable;   // 原版是否已注入（运行时类存在）

// 用原版引擎开始执行。返回 0 = 成功（内部持有执行器实例，停止用 stopExecution）
+ (NSInteger)startWithActions:(NSArray<ACAction *> *)actions
                 overallTimes:(NSInteger)times
                        error:(NSString **)err;

+ (void)stopExecution;       // 停止我们启动的原版执行
+ (BOOL)isRunning;           // 原版执行器是否正在执行

@end
