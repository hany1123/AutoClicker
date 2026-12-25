//
//  ACUpdater.h —— GitHub Releases 版本检查与开源地址
//
#import <Foundation/Foundation.h>

@interface ACUpdater : NSObject

+ (NSString *)currentVersion;      // 展示用正式版本号
+ (NSString *)repoURL;             // 开源仓库地址
+ (NSString *)releasesURL;         // 最新发行版页面

// 异步检查 GitHub Releases/latest，结果回调到主线程
+ (void)checkUpdateWithCompletion:(void (^)(NSString *latestTag,
                                            NSString *releaseURL,
                                            BOOL hasUpdate,
                                            NSString *errorText))completion;

+ (void)openURL:(NSString *)url;

@end
