//
//  ACActionEditor.h —— 动作编辑器：手机上直接添加/编辑/排序/删除动作，无需手写 JSON
//
#import "ACCommon.h"

@interface ACActionEditor : NSObject
+ (instancetype)shared;
- (void)showInWindow:(UIWindow *)window;
- (void)exportCurrentConfigInWindow:(UIWindow *)window;
@end
