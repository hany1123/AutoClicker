//
//  ACScriptManager.h —— 脚本文件管理面板（对齐原版「脚本配置管理器」）
//
#import <UIKit/UIKit.h>

@interface ACScriptManager : NSObject <UIDocumentPickerDelegate>
+ (instancetype)shared;
- (void)showInWindow:(UIWindow *)window;
// 从系统"文件"App 选 JSON 导入（v10）。传入承载 present 的窗口。
- (void)importScriptFromFileInWindow:(UIWindow *)window;
@end
