//
//  ACUpdater.m —— 通过 GitHub Releases/latest 检查正式版更新
//
#import "ACUpdater.h"
#import <UIKit/UIKit.h>

static NSString * const kACRepoURL       = @"https://github.com/hany1123/LBB5AutoClicker";
static NSString * const kACReleaseTag    = @"V1正式版";
static NSString * const kACReleasesAPI   = @"https://api.github.com/repos/hany1123/LBB5AutoClicker/releases/latest";

@implementation ACUpdater

+ (NSString *)currentVersion { return kACReleaseTag; }
+ (NSString *)repoURL        { return kACRepoURL; }
+ (NSString *)releasesURL    { return [kACRepoURL stringByAppendingString:@"/releases/latest"]; }

// 提取 tag 中的数字版本（如 V1正式版 → [1]，v1.2.3 → [1,2,3]）
+ (NSArray<NSNumber *> *)numericVersionOf:(NSString *)tag {
    if (!tag) return @[];
    NSMutableArray *parts = [NSMutableArray array];
    // 正则逐段取数字，兼容 V1正式版 / v1.2.3 / 1.0
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"\\d+"
                                                                         options:0 error:nil];
    [re enumerateMatchesInString:tag options:0 range:NSMakeRange(0, tag.length)
                      usingBlock:^(NSTextCheckingResult *r, NSMatchingFlags f, BOOL *stop) {
        NSString *s = [tag substringWithRange:r.range];
        [parts addObject:@([s integerValue])];
    }];
    return parts;
}

+ (BOOL)version:(NSString *)a greaterThan:(NSString *)b {
    NSArray<NSNumber *> *x = [self numericVersionOf:a];
    NSArray<NSNumber *> *y = [self numericVersionOf:b];
    if (!x.count || !y.count) return ![a isEqualToString:b];
    NSInteger n = MAX(x.count, y.count);
    for (NSInteger i = 0; i < n; i++) {
        NSInteger xi = i < (NSInteger)x.count ? x[i].integerValue : 0;
        NSInteger yi = i < (NSInteger)y.count ? y[i].integerValue : 0;
        if (xi != yi) return xi > yi;
    }
    return NO;
}

+ (void)checkUpdateWithCompletion:(void (^)(NSString *, NSString *, BOOL, NSString *))completion {
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:kACReleasesAPI]
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                   timeoutInterval:8.0];
    [req setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
    [req setValue:@"AutoClicker-Updater" forHTTPHeaderField:@"User-Agent"];
    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *error) {
        NSString *tag = nil, *url = nil, *errText = nil;
        NSInteger code = 0;
        if ([resp isKindOfClass:[NSHTTPURLResponse class]]) code = ((NSHTTPURLResponse *)resp).statusCode;
        if (error) {
            errText = [NSString stringWithFormat:@"网络请求失败：%@", error.localizedDescription];
        } else if (code != 200) {
            errText = [NSString stringWithFormat:@"GitHub 返回 HTTP %ld", (long)code];
        } else {
            id obj = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            if ([obj isKindOfClass:[NSDictionary class]]) {
                id t = obj[@"tag_name"], u = obj[@"html_url"];
                if ([t isKindOfClass:[NSString class]]) tag = t;
                if ([u isKindOfClass:[NSString class]]) url = u;
            }
            if (!tag.length) errText = @"未解析到发行版版本号";
        }
        BOOL has = (tag.length > 0) && [self version:tag greaterThan:kACReleaseTag];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(tag, url.length ? url : [self releasesURL], has, errText);
        });
    }];
    [task resume];
}

+ (void)openURL:(NSString *)url {
    NSURL *u = [NSURL URLWithString:url];
    if (!u) return;
    if (@available(iOS 10.0, *)) {
        [[UIApplication sharedApplication] openURL:u options:@{} completionHandler:nil];
    } else {
        [[UIApplication sharedApplication] openURL:u];
    }
}

@end
