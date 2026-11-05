//
//  ACScriptManager.h —— 脚本文件管理面板（对齐原版「脚本配置管理器」）
//
#import <UIKit/UIKit.h>

@interface ACScriptManager : NSObject
+ (instancetype)shared;
- (void)showInWindow:(UIWindow *)window;
@end
