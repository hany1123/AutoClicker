//
//  ACOriginalBridge.h —— 在原版「老贝贝连点器 5.0」之上挂自动启动功能（v2 Hook 版）
//
//  v1 教训：自己 alloc/init 原版执行器会缺上下文，原版不点击。
//  v2 思路（贴合「直接在原版上加功能」）：
//    1. 运行时挂钩原版「整体任务执行器」的 开始执行动作列表:整体次数:
//       —— 用户在原版面板手动执行一次后，我们捕获到原版真正在用的执行器实例
//    2. 挂钩原版「悬浮面板」的 启动，捕获面板实例
//    3. 自动执行 = 在捕获的原版实例上调用原版自己的执行方法
//       （动作列表默认用原版当前的配置，= 自动按了一下播放键）
//    4. 全程 dump 原版动作属性 → gACOriginalDiag（设置页可查看/复制，用户截图回报）
//
#import <Foundation/Foundation.h>

@class ACAction;

@interface ACOriginalBridge : NSObject

+ (void)installHooks;        // %ctor 时调用：swizzle 原版类（原版未注入则静默跳过）
+ (BOOL)originalAvailable;   // 原版是否同时注入（运行时类存在）
+ (BOOL)hasCapturedExecutor; // 是否已捕获原版执行器实例（用户手动执行过一次）

// 开始执行。actions 为空 = 用原版面板里配置的当前动作列表（推荐）
// actions 非空 = 把我们的动作转成原版「动作模型」交给原版执行
+ (NSInteger)startWithActions:(NSArray<ACAction *> *)actions
                 overallTimes:(NSInteger)times
                        error:(NSString **)err;

+ (void)stopExecution;       // 调原版「停止执行」
+ (BOOL)isRunning;           // 原版「正在执行」

+ (NSString *)diagnosticText; // 原版引擎诊断 dump（给用户截图/复制回报）

@end
