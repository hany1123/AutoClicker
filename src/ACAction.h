//
//  ACAction.h —— 动作模型，字段名直接沿用原版「动作模型」的属性名
//  这样原版导出的脚本 JSON 可以直接被本工程读取（复刻 = 配置级兼容）
//
#import "ACCommon.h"

@interface ACAction : NSObject

@property (nonatomic, assign) ACActionType type;
@property (nonatomic, copy)   NSString *note;

// 通用
@property (nonatomic, assign) NSInteger repeatCount;        // 执行次数
@property (nonatomic, assign) NSInteger perActionWaitMs;   // 每次动作等待时间(毫秒)
// 单动作等待超时(毫秒)：在这个时间窗口内反复尝试，超时直接跳到下一个动作
// 0 = 用设置里的全局默认（默认 6000ms）
@property (nonatomic, assign) NSInteger timeoutMs;

// 点击 / 双击 / 长按
@property (nonatomic, assign) CGFloat  x, y;
@property (nonatomic, assign) BOOL   hasCoordinate;    // 显式配置过坐标（允许合法的 0,0）
@property (nonatomic, assign) NSInteger tapHoldMs;         // 点击按下时长
@property (nonatomic, assign) NSInteger longPressMs;       // 长按按下时长
@property (nonatomic, assign) NSInteger doubleTapHoldMs;   // 双击按下时长
@property (nonatomic, assign) NSInteger doubleTapGapMs;    // 双击间隔时长

// 滑动
@property (nonatomic, assign) CGPoint  swipeStart, swipeEnd;
@property (nonatomic, assign) NSInteger swipeSteps;        // 滑动步数 = 平滑度/速度
@property (nonatomic, assign) NSInteger swipeDurationMs;   // 滑动时间

// 多点 / 多轨迹
@property (nonatomic, strong) NSMutableArray<NSValue *> *points;   // 坐标点列表
@property (nonatomic, strong) NSMutableArray<NSArray *>  *tracks;  // 滑动轨迹列表

// 识别类
@property (nonatomic, strong) NSMutableArray<NSValue *> *regions;       // 识别区域列表
@property (nonatomic, strong) NSMutableArray<NSString *> *imageBase64;  // 识别图像数据列表
@property (nonatomic, strong) NSMutableArray<NSValue *> *colorPoints;   // 识色坐标列表
@property (nonatomic, strong) NSMutableArray<NSNumber *> *colorValues;  // 识色颜色值列表 (0xRRGGBB)
@property (nonatomic, strong) NSMutableArray<NSString *> *texts;        // 识别文本列表
@property (nonatomic, assign) BOOL   preciseText;        // 识字精确模式
@property (nonatomic, assign) double similarity;         // 匹配相似度 0~1
@property (nonatomic, assign) BOOL   clickTargetOnSuccess; // 识别成功后点击目标
@property (nonatomic, strong) NSMutableArray<ACAction *> *successActions; // 识别成功动作列表

// 等待 / 录制
@property (nonatomic, assign) NSInteger waitMs;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *recordEvents;
@property (nonatomic, assign) double playbackSpeed;      // 录制回放倍数

// 停止动作：1 = 结束整个脚本（默认）；0 = 只结束本轮，下一轮从头继续
@property (nonatomic, assign) NSInteger stopScope;

+ (instancetype)actionWithDictionary:(NSDictionary *)dict;
- (NSDictionary *)toDictionary;
+ (NSArray<ACAction *> *)actionsFromArray:(NSArray *)array;
+ (NSArray<NSDictionary *> *)dictionariesFromActions:(NSArray<ACAction *> *)actions;
- (BOOL)isValid;          // 是否具备执行条件
- (NSString *)summary;    // 菜单里显示的一行描述

@end
