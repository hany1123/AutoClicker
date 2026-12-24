//
//  ACCommon.h
//  LBB5AutoClicker —— 复刻「老贝贝连点器 5.0」+ 随软件启动自动执行
//
//  原版 dylib 逆向要点（arm64 Mach-O, iOS 13.0+, SDK 16.0）：
//    LC_ID_DYLIB      : /usr/local/lib/常青.dylib
//    静态链接         : OpenCV（图像模板匹配）
//    动态依赖         : Vision / AVFoundation / IOKit / UIKit / QuartzCore
//    触摸注入         : IOHIDEventCreateDigitizerEvent
//                       IOHIDEventCreateDigitizerFingerEvent
//                       IOHIDEventAppendEvent / SetFloatValue / SetIntegerValue
//                       IOHIDEventSetSenderID
//                       IOHIDEventSystemClientCreate / DispatchEvent
//                       BackBoardServices!BKSHIDEventSetDigitizerInfo
//    配置前缀         : LBB5_
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>

#ifndef ACCommon_h
#define ACCommon_h

#define ACLog(fmt, ...) NSLog((@"[LBB5] " fmt), ##__VA_ARGS__)

// ---------- 原版已有的配置键（保持兼容，可直接读原版偏好） ----------
static NSString * const kACKeyAntiCapture        = @"LBB5_防录屏防截屏开关";
static NSString * const kACKeyAdSpeed            = @"LBB5_广告加速";
static NSString * const kACKeyBlockJump          = @"LBB5_拦截浏览器跳转";
static NSString * const kACKeyAutoClosePopup     = @"LBB5_自动关闭系统弹出";
static NSString * const kACKeyFloatMode          = @"LBB5_悬浮球模式";
static NSString * const kACKeyFloatShape         = @"LBB5_悬浮球形状";      // 0=方形 1=圆形
static NSString * const kACKeyFloatEdge          = @"LBB5_悬浮球边缘收纳";
static NSString * const kACKeyTouchTrail         = @"LBB5_触摸轨迹显示开关";
static NSString * const kACKeyTouchRing          = @"LBB5_触摸轨迹圆环显示开关";
static NSString * const kACKeyTouchText          = @"LBB5_触摸轨迹文本";
static NSString * const kACKeyCustomIcon         = @"LBB5_悬浮球自定义图标启用";
static NSString * const kACKeyAutoSave           = @"LBB5_自动保存";
static NSString * const kACKeyOverallRepeat     = @"LBB5_整体执行次数";      // 0 = 无限循环
static NSString * const kACKeyTimedStart        = @"LBB5_定时启动时间";      // 当天的秒数，-1 = 关闭
static NSString * const kACKeyTimedStop         = @"LBB5_定时停止时间";
static NSString * const kACKeyCustomIconPath    = @"LBB5_自定义悬浮图标路径";

// ---------- 本次新增：随软件启动自动执行 ----------
static NSString * const kACKeyAutoStartEnabled   = @"LBB5_随启动自动执行";        // BOOL 总开关
static NSString * const kACKeyAutoStartScript    = @"LBB5_随启动脚本名";          // 空 = 用当前内存中的动作列表
static NSString * const kACKeyAutoStartDelay     = @"LBB5_随启动延迟秒";          // 启动后等待多少秒再开跑
static NSString * const kACKeyAutoStartRepeat    = @"LBB5_随启动整体次数";        // 0 = 无限
static NSString * const kACKeyAutoStartReentry   = @"LBB5_随启动每次回前台";      // 每次进入前台都跑一遍
static NSString * const kACKeyAutoStartBundle    = @"LBB5_随启动目标Bundle";      // 空 = 当前被注入的 App
static NSString * const kACKeyAutoStartMinGap    = @"LBB5_随启动最小间隔秒";      // 防重复触发
static NSString * const kACKeyAutoStartCountdown = @"LBB5_随启动倒计时提示";      // 悬浮球上显示 N 秒
static NSString * const kACKeyAutoStartOnlyOnce  = @"LBB5_随启动仅一次";          // 每个进程生命周期只跑一次
static NSString * const kACKeyShowTapMarker  = @"LBB5_执行时显示点击标记";
static NSString * const kACKeyVolumeStop         = @"LBB5_音量键急停";
static NSString * const kACKeyInjectChannel      = @"LBB5_注入通道";            // 0=UITouch 1=全局派发 2=HID入队(推荐)
static NSString * const kACKeyRoundInterval      = @"LBB5_每轮间隔毫秒";        // 每执行完一轮动作后的停顿
static NSString * const kACKeyHeadless           = @"LBB5_无界面模式";          // 不创建悬浮窗口，触摸100%归宿主/原版
static NSString * const kACKeyUseOriginalEngine  = @"LBB5_使用原版引擎";        // 默认关：用自带引擎，不依赖原版
static NSString * const kACKeyAutoStopKeywords   = @"LBB5_自动停止关键词";      // 逗号分隔，OCR 命中即停止
static NSString * const kACKeyAutoStopCheckMs    = @"LBB5_停止检测间隔毫秒";    // 每隔多久 OCR 检查一次
static NSString * const kACKeyDemoInstalled      = @"LBB5_示范脚本已安装";      // 内置脚本只装一次
static NSString * const kACKeyDefaultScript      = @"LBB5_默认配置脚本";        // 多个脚本时选一个作为默认
static NSString * const kACKeyDefaultOnLaunch    = @"LBB5_启动载入默认配置";    // 每次 App 启动把默认脚本载入当前配置

// ---------- 动作容错循环：单个动作失败不拖垮整个脚本 ----------
static NSString * const kACKeyActionRetryCount   = @"LBB5_动作失败重试次数";    // 识别类动作未命中时自动重试几次
static NSString * const kACKeyActionRetryMs      = @"LBB5_动作重试间隔毫秒";    // 每次重试之间等待
static NSString * const kACKeyActionSkipOnFail   = @"LBB5_动作失败后继续";      // 已废弃：失败一律跳过继续，不再停脚本
static NSString * const kACKeyActionTimeout      = @"LBB5_单动作超时毫秒";      // 单动作等待多久没完成就跳下一个
static NSString * const kACKeyFloatEdgeDelay     = @"LBB5_贴边隐藏延迟秒";      // 松手后保持圆球可见几秒再收成长条，默认 3 秒
static NSString * const kACKeyGuardBlindTap      = @"LBB5_识别未命中跳过盲点";  // 防界面跑偏，默认开

// ---------- 通知 ----------
static NSString * const kACNotifyRunnerState     = @"LBB5_整体任务执行状态变更通知";
static NSString * const kACNotifyRecordFinish    = @"LBB5_点击录制管理器回放结束通知";
static NSString * const kACNotifyAutoStartState  = @"LBB5_随启动自动执行状态变更通知";
static NSString * const kACNotifyEditorRecordDone = @"LBB5_动作编辑器录制完成通知";
static NSString * const kACNotifySettingsChanged = @"LBB5_设置变更通知";

// ---------- 分层诊断（定义在 ACEntry.m / HIDTouch.m）----------
// 测试按钮置一个 2.5 秒的观察窗口；sendEvent hook 在窗口内收到触摸 = 事件到达 UIKit
// 注：AC_NO_SYSTEM_HOOKS 变体不安装该 hook，诊断恒为否
extern BOOL   gACDiagTouchReached;   // 定义于 ACEntry.m
extern double gACDiagDeadline;

// 原版引擎诊断 dump（定义于 ACOriginalBridge.m）
extern NSMutableString *gACOriginalDiag;
// 窗口 hitTest 穿透诊断（定义于 ACFloatingPanel.m）
extern NSMutableString *gACHitDiag;

// ---------- 动作类型（与原版 __ustring 中的九个名称一一对应） ----------
typedef NS_ENUM(NSInteger, ACActionType) {
    ACActionTypeTap        = 0,   // 点击
    ACActionTypeDoubleTap  = 1,   // 双击
    ACActionTypeLongPress  = 2,   // 长按
    ACActionTypeSwipe      = 3,   // 滑动
    ACActionTypeFindImage  = 4,   // 识图
    ACActionTypeFindColor  = 5,   // 识色
    ACActionTypeFindText   = 6,   // 识字
    ACActionTypeWait       = 7,   // 等待
    ACActionTypeRecord     = 8,   // 录制回放
    ACActionTypeStop       = 9,   // 停止：把「结束」做成可编排的动作
};

static inline NSString * ACActionTypeName(ACActionType t) {
    switch (t) {
        case ACActionTypeTap:       return @"点击";
        case ACActionTypeDoubleTap: return @"双击";
        case ACActionTypeLongPress: return @"长按";
        case ACActionTypeSwipe:     return @"滑动";
        case ACActionTypeFindImage: return @"识图";
        case ACActionTypeFindColor: return @"识色";
        case ACActionTypeFindText:  return @"识字";
        case ACActionTypeWait:      return @"等待";
        case ACActionTypeRecord:    return @"录制";
        case ACActionTypeStop:      return @"停止";
    }
    return @"未知";
}

static inline ACActionType ACActionTypeFromName(NSString *n) {
    if ([n isEqualToString:@"点击"]) return ACActionTypeTap;
    if ([n isEqualToString:@"双击"]) return ACActionTypeDoubleTap;
    if ([n isEqualToString:@"长按"]) return ACActionTypeLongPress;
    if ([n isEqualToString:@"滑动"]) return ACActionTypeSwipe;
    if ([n isEqualToString:@"识图"]) return ACActionTypeFindImage;
    if ([n isEqualToString:@"识色"]) return ACActionTypeFindColor;
    if ([n isEqualToString:@"识字"]) return ACActionTypeFindText;
    if ([n isEqualToString:@"等待"]) return ACActionTypeWait;
    if ([n isEqualToString:@"录制"]) return ACActionTypeRecord;
    if ([n isEqualToString:@"停止"]) return ACActionTypeStop;
    // 兼容英文/数字写法
    if ([n isEqualToString:@"tap"])   return ACActionTypeTap;
    if ([n isEqualToString:@"swipe"]) return ACActionTypeSwipe;
    if ([n isEqualToString:@"wait"])  return ACActionTypeWait;
    if ([n isEqualToString:@"stop"])  return ACActionTypeStop;
    return ACActionTypeTap;
}

// 从字典里取数字，兼容中英文 key
static inline double ACNum(NSDictionary *d, NSString *cnKey, NSString *enKey, double def) {
    id v = d[cnKey] ?: d[enKey];
    if ([v isKindOfClass:[NSNumber class]]) return [v doubleValue];
    if ([v isKindOfClass:[NSString class]]) return [(NSString *)v doubleValue];
    return def;
}
static inline NSString * ACStr(NSDictionary *d, NSString *cnKey, NSString *enKey, NSString *def) {
    id v = d[cnKey] ?: d[enKey];
    return [v isKindOfClass:[NSString class]] ? v : def;
}
static inline NSArray * ACArr(NSDictionary *d, NSString *cnKey, NSString *enKey) {
    id v = d[cnKey] ?: d[enKey];
    return [v isKindOfClass:[NSArray class]] ? v : @[];
}
static inline BOOL ACBool(NSDictionary *d, NSString *cnKey, NSString *enKey, BOOL def) {
    id v = d[cnKey] ?: d[enKey];
    if ([v isKindOfClass:[NSNumber class]]) return [v boolValue];
    if ([v isKindOfClass:[NSString class]]) return [(NSString *)v boolValue];
    return def;
}

static inline CGPoint ACPointFrom(id obj) {
    if ([obj isKindOfClass:[NSDictionary class]]) {
        NSDictionary *d = obj;
        return CGPointMake(ACNum(d, @"x", @"X", 0), ACNum(d, @"y", @"Y", 0));
    }
    if ([obj isKindOfClass:[NSString class]]) return CGPointFromString((NSString *)obj);
    if ([obj isKindOfClass:[NSValue class]]) return [(NSValue *)obj CGPointValue];
    return CGPointZero;
}
static inline NSDictionary * ACDictFromPoint(CGPoint p) {
    return @{@"x": @(p.x), @"y": @(p.y)};
}
static inline CGRect  ACRectFrom(id obj) {
    if ([obj isKindOfClass:[NSString class]]) return CGRectFromString((NSString *)obj);
    if ([obj isKindOfClass:[NSDictionary class]]) {
        NSDictionary *d = obj;
        return CGRectMake(ACNum(d, @"x", @"X", 0), ACNum(d, @"y", @"Y", 0),
                          ACNum(d, @"w", @"width", 0), ACNum(d, @"h", @"height", 0));
    }
    return CGRectZero;
}

// ---------- 统一视觉样式：浅色底 + 圆角卡片 + 琥珀金主题 ----------
// 主题色 = rgb(255, 185, 23)。ACBlue* 是历史宏名，值已换成金色，保持全工程引用不变。
#define ACBlue      [UIColor colorWithRed:255.0/255.0 green:185.0/255.0 blue:23.0/255.0 alpha:1.0]
#define ACBlueDeep  [UIColor colorWithRed:236.0/255.0 green:152.0/255.0 blue:8.0/255.0 alpha:1.0]
#define ACBlueSoft  [UIColor colorWithRed:1.00 green:0.968 blue:0.895 alpha:1.0]
// 亮金底上必须用深色文字（白字在 #FFB917 上几乎看不见）
#define ACOnTheme   [UIColor colorWithRed:0.20 green:0.14 blue:0.02 alpha:1.0]
// 白/浅底上的主题文字用深琥珀，保证对比度
#define ACThemeText [UIColor colorWithRed:0.58 green:0.37 blue:0.00 alpha:1.0]
// 语义色避开主题金，改用橙红/绿做区分
#define ACGold      [UIColor colorWithRed:0.88 green:0.40 blue:0.08 alpha:1.0]
#define ACGreen     [UIColor colorWithRed:0.16 green:0.66 blue:0.38 alpha:1.0]
#define ACInk       [UIColor colorWithWhite:0.13 alpha:1.0]
#define ACMuted     [UIColor colorWithWhite:0.48 alpha:1.0]
#define ACCard      [UIColor whiteColor]
#define ACBG        [UIColor colorWithRed:0.978 green:0.968 blue:0.950 alpha:1.0]
#define ACHair      [UIColor colorWithWhite:0.88 alpha:1.0]
#define ACRadius    12.0

// 系统弹窗（UIAlertController）在宿主深色背景下会继承编辑窗的琥珀 tint，
// 深灰底配暗金字看不清。展示完成后调用：深色背景 → 白色文字；浅色背景 → 深琥珀。
// UIAlertActionStyleDestructive（删除/清空）由系统固定渲染为红色，不受 tintColor 影响。
static inline void ACApplyAlertTint(UIAlertController *ac) {
    if (!ac) return;
    ac.view.tintColor = (ac.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark)
        ? [UIColor whiteColor] : ACThemeText;
}

// 标题栏 / 主按钮：从左到右的主题金渐变
static inline void ACApplyBlueGradient(UIView *v) {
    UIColor *c1 = ACBlue, *c2 = ACBlueDeep;
    CAGradientLayer *g = [CAGradientLayer layer];
    g.frame = v.bounds;
    g.colors = @[(id)c1.CGColor, (id)c2.CGColor];
    g.startPoint = CGPointMake(0.0, 0.5);
    g.endPoint   = CGPointMake(1.0, 0.5);
    g.cornerRadius = v.layer.cornerRadius;
    [v.layer insertSublayer:g atIndex:0];
}

#endif /* ACCommon_h */
