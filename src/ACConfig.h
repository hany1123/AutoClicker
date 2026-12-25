//
//  ACConfig.h —— 配置中心：偏好 / 脚本文件 / 自动保存 / 自动启动参数
//
#import "ACCommon.h"
#import "ACAction.h"

@interface ACConfig : NSObject

+ (instancetype)shared;

@property (nonatomic, strong) NSMutableArray<ACAction *> *actions;   // 当前动作列表
@property (nonatomic, assign) NSInteger overallRepeat;                // 0 = 无限循环

// ---------- 新增：随软件启动自动执行 ----------
@property (nonatomic, assign) BOOL   autoStartEnabled;
@property (nonatomic, copy)   NSString *autoStartScriptName;          // 为空 = 用当前动作列表
@property (nonatomic, assign) double autoStartDelay;
@property (nonatomic, assign) NSInteger autoStartOverallRepeat;       // -1 = 用全局次数；0 = 无限
@property (nonatomic, assign) BOOL   autoStartOnEveryForeground;
@property (nonatomic, assign) BOOL   autoStartOnlyOnce;
@property (nonatomic, copy)   NSString *autoStartBundleFilter;
@property (nonatomic, assign) double autoStartMinGap;
@property (nonatomic, assign) BOOL   autoStartCountdown;
@property (nonatomic, assign) BOOL   volumeKeyStop;
@property (nonatomic, assign) BOOL   showTapMarker;   // 执行时在点击位置显示准星光标
@property (nonatomic, assign) NSInteger injectChannel;  // 0=UITouch 1=全局派发 2=HID入队(推荐)
@property (nonatomic, assign) NSInteger roundIntervalMs; // 每轮动作之间的间隔（毫秒）
@property (nonatomic, assign) BOOL   headlessMode;   // 无UI模式：不创建悬浮窗口，触摸100%归宿主/原版
@property (nonatomic, assign) BOOL   useOriginalEngine; // 默认NO=自带引擎；YES且原版已注入才走原版
@property (nonatomic, copy)   NSString *autoStopKeywords;  // 逗号分隔；OCR 命中任一关键词即自动停止
@property (nonatomic, assign) NSInteger autoStopCheckMs;   // 停止检测间隔（毫秒），默认 1200
@property (nonatomic, copy)   NSString *defaultScriptName; // 默认配置脚本（空=不指定）
@property (nonatomic, assign) BOOL   defaultOnLaunch;      // 仅在没有当前配置时载入默认脚本
@property (nonatomic, assign) BOOL   guardBlindTap;        // 识别未命中时跳过后续坐标点击（防盲点跑偏界面）

// 动作容错循环：某动作没命中/出异常时在超时窗口内重试，超时/失败一律跳过继续下一个动作，
// 绝不终止整个脚本；整轮跑完再由外层循环从头再来，直到结束条件满足。
@property (nonatomic, assign) NSInteger actionTimeoutMs;            // 单动作等待超时（毫秒，默认 6000）
@property (nonatomic, assign) NSInteger actionRetryCount;       // 失败自动重试次数（0=不重试，最多10）
@property (nonatomic, assign) NSInteger actionRetryIntervalMs;  // 重试间隔毫秒
@property (nonatomic, assign) BOOL   skipFailedAction;          // 已废弃，保留仅为兼容旧脚本（失败不再停脚本）
@property (nonatomic, assign) double floatEdgeDelaySec;        // 拖到边缘后延迟几秒再收成白色长条（默认 3 秒）

// 内置示范脚本（首次启动写入脚本目录，用户可自由改名/编辑）
- (NSString *)builtinDemoScriptName;
- (void)installBuiltinDemoScriptIfNeeded;
- (void)rebuildBuiltinDemoScript;         // 强制覆盖恢复示范脚本默认参数并载入为当前配置
- (NSArray<NSString *> *)stopKeywordArray;   // 逗号分隔字符串 → 关键词数组
- (void)applyScriptMeta:(NSDictionary *)raw; // 加载脚本时应用整体次数/间隔/停止关键词
- (BOOL)loadScriptIntoCurrent:(NSString *)name; // 把某个脚本加载成当前配置（动作+全部参数）
- (void)loadDefaultScriptIfNeeded;            // 仅在无当前配置时载入默认脚本，绝不覆盖已编辑配置

// ---------- 原版设置项 ----------
@property (nonatomic, assign) BOOL   antiCapture;
@property (nonatomic, assign) BOOL   adSpeed;
@property (nonatomic, assign) BOOL   blockJump;
@property (nonatomic, assign) BOOL   autoClosePopup;
@property (nonatomic, assign) BOOL   floatMode;
@property (nonatomic, assign) NSInteger floatShape;
@property (nonatomic, assign) BOOL   floatEdge;
@property (nonatomic, assign) BOOL   touchTrail;
@property (nonatomic, assign) BOOL   touchRing;
@property (nonatomic, copy)   NSString *touchText;
@property (nonatomic, assign) BOOL   customIcon;
@property (nonatomic, assign) BOOL   autoSave;           // 启动时是否恢复上次配置（编辑始终落盘）
@property (nonatomic, assign) NSInteger timedStartSec;   // -1 关闭
@property (nonatomic, assign) NSInteger timedStopSec;

// 底层读写
- (BOOL)boolFor:(NSString *)key def:(BOOL)def;
- (void)setBool:(BOOL)v for:(NSString *)key;
- (NSInteger)intFor:(NSString *)key def:(NSInteger)def;
- (void)setInt:(NSInteger)v for:(NSString *)key;
- (double)doubleFor:(NSString *)key def:(double)def;
- (void)setDouble:(double)v for:(NSString *)key;
- (NSString *)stringFor:(NSString *)key def:(NSString *)def;
- (void)setString:(NSString *)v for:(NSString *)key;

// 脚本文件（对外可分享的 JSON）
- (NSString *)scriptsDirectory;
- (NSArray<NSString *> *)scriptNames;
- (BOOL)saveScript:(NSString *)name actions:(NSArray<ACAction *> *)actions error:(NSError **)error;
- (BOOL)saveScriptRaw:(NSDictionary *)root name:(NSString *)name error:(NSError **)error; // 导入/另存完整 JSON
- (NSArray<ACAction *> *)loadScript:(NSString *)name error:(NSError **)error;
- (NSDictionary *)loadScriptRaw:(NSString *)name error:(NSError **)error;
- (BOOL)deleteScript:(NSString *)name;
- (BOOL)renameScript:(NSString *)from to:(NSString *)to;
- (NSString *)pathForScript:(NSString *)name;

// 自动保存 / 恢复当前配置（下次打开恢复）
- (NSDictionary *)currentConfigDictionary;
- (NSString *)currentConfigJSONString;   // 导出当前配置用（格式化 JSON）
- (void)saveCurrentIfNeeded;
- (void)restoreCurrentIfNeeded;
- (void)reloadAllSettings;

@end
