//
//  ACFloatingPanel.h —— 悬浮球 / 菜单 / 状态提示 / 触摸轨迹（对应原版「顶层窗口」「悬浮面板」）
//
#import "ACCommon.h"

@interface ACFloatingPanel : NSObject
+ (instancetype)shared;

- (void)show;                 // dylib 加载后调用（内部会等主窗口）
- (void)hide;
- (void)toggleMenu;
- (void)setTemporaryHidden:(BOOL)hidden;   // 截图/识别前临时隐藏
- (void)updateState;
- (void)openSettings;
- (void)showTapMarkerAt:(CGPoint)p;   // 执行时在点击位置画红色准星（默认开）
- (void)flashToast:(NSString *)text;  // 状态条短提示（3.5秒，截图诊断用）

@end
