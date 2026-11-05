//
//  ACSettingsPanel.h —— 设置弹窗（复刻原版「设置弹窗」+ 新增自动启动区）
//
#import "ACCommon.h"

@interface ACSettingsPanel : NSObject
+ (instancetype)shared;
- (void)showInWindow:(UIWindow *)window;
- (void)close;
@end
