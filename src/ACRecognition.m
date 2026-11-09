//
//  ACRecognition.m
//
#import "ACRecognition.h"
#import <Vision/Vision.h>
#import <math.h>

@implementation ACHit
@end

@implementation ACRecognition

+ (instancetype)shared {
    static ACRecognition *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[ACRecognition alloc] init]; });
    return s;
}

#pragma mark - OCR 输入规范化 / 串行化

#pragma mark - OCR 输入规范化 / 串行化

// 真机 iOS 16.3 的 v15 逐档诊断给出了硬证据：
//   精确档(Accurate) 无论哪种语言组合都报 "Error computing NN outputs."，
//   只有快速档(Fast) 能跑；而快速档不指定语言时，中文被认成
//   "BAIZHI WEIXUN" / "177J(Bi" 这类 ASCII 乱码 → 命中 0 处。
// 所以：①统一把输入重绘成不带 alpha 的 32 位 RGB，最长边 <=1600；
//       ②用户框了识别区域时先裁剪再放大，小字识别率明显更高；
//       ③档位优先「快速 + 中文」，见 ac_captureAndOCR:。
static CGImageRef ACPreparedCGImage(CGImageRef src, BOOL upscaleSmall) CF_RETURNS_RETAINED {
    if (!src) return NULL;
    CGFloat w = (CGFloat)CGImageGetWidth(src), h = (CGFloat)CGImageGetHeight(src);
    if (w < 1 || h < 1) return NULL;
    CGFloat longest = MAX(w, h);
    CGFloat k = MIN(1.0, 1600.0 / longest);
    if (upscaleSmall) {
        CGFloat up = MIN(4.0, 1200.0 / longest);
        if (up > k) k = up;                 // 小区域放大，但仍不越过 1600 上限
    }
    size_t nw = (size_t)MAX(8.0, floor(w * k)), nh = (size_t)MAX(8.0, floor(h * k));
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, nw, nh, 8, 0, cs,
        kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst);
    CGColorSpaceRelease(cs);
    if (!ctx) return (CGImageRef)CFRetain(src);
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)nw, (CGFloat)nh), src);
    CGImageRef out = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return out ?: (CGImageRef)CFRetain(src);
}

// regions 是屏幕点坐标(pt)，截图 CGImage 是物理像素(3x)。取所有区域的并集裁出来，
// outPt 回传裁剪区在屏幕 pt 里的矩形，供后面把 Vision 的归一化 boundingBox
// 换算回全屏坐标 —— 不换算的话「认到就点」会点到裁剪图的相对位置。
static CGImageRef ACCropCGImage(CGImageRef src, CGSize shotSize,
                                NSArray<NSValue *> *regions,
                                CGRect *outPt) CF_RETURNS_RETAINED {
    if (!src || !regions.count || shotSize.width < 1 || shotSize.height < 1) return NULL;
    CGRect u = CGRectZero;
    BOOL first = YES;
    for (NSValue *v in regions) {
        CGRect r = v.CGRectValue;
        if (r.size.width < 8 || r.size.height < 8) continue;
        u = first ? r : CGRectUnion(u, r);
        first = NO;
    }
    if (first) return NULL;
    CGFloat W = (CGFloat)CGImageGetWidth(src), H = (CGFloat)CGImageGetHeight(src);
    CGFloat kx = W / shotSize.width, ky = H / shotSize.height;
    CGFloat x0 = MIN(MAX(0, u.origin.x), shotSize.width - 1);
    CGFloat y0 = MIN(MAX(0, u.origin.y), shotSize.height - 1);
    CGFloat x1 = MIN(shotSize.width, CGRectGetMaxX(u));
    CGFloat y1 = MIN(shotSize.height, CGRectGetMaxY(u));
    if (x1 - x0 < 8 || y1 - y0 < 8) return NULL;
    if (outPt) *outPt = CGRectMake(x0, y0, x1 - x0, y1 - y0);
    CGRect px = CGRectMake(floor(x0 * kx), floor(y0 * ky),
                           ceil((x1 - x0) * kx), ceil((y1 - y0) * ky));
    px.origin.x = MIN(MAX(0, px.origin.x), W - 1);
    px.origin.y = MIN(MAX(0, px.origin.y), H - 1);
    px.size.width  = MIN(px.size.width,  W - px.origin.x);
    px.size.height = MIN(px.size.height, H - px.origin.y);
    if (px.size.width < 8 || px.size.height < 8) return NULL;
    return CGImageCreateWithImageInRect(src, px);   // +1
}

// 上一次成功的档位：自动停止监视器每 1.2s 跑一次 OCR，别每次都从头试满所有档
static NSString *gACPreferredOCRMode = nil;

// Vision 请求全局串行：自动停止监视器和识字测试可能同时发起 OCR，
// 并发抢 Neural Engine 也会报 NN outputs 错误。
static dispatch_queue_t ACOCRQueue(void) {
    static dispatch_queue_t q = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("cn.lbb5.ocr.serial", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}

#pragma mark - 截图

// UIKit 截图必须在主线程；执行器是后台串行队列，所以这里同步切回主线程
- (UIImage *)screenshot {
    if ([NSThread isMainThread]) return [self screenshotOnMain];
    __block UIImage *result = nil;
    dispatch_sync(dispatch_get_main_queue(), ^{ result = [self screenshotOnMain]; });
    return result;
}

// 插件窗口统一打了这个标记（见 ACFloatingPanel.m），截图时必须排除，
// 否则编辑窗口抢了 keyWindow，OCR 截到的全是插件自己的界面 → 一个字都认不到。
static BOOL ACIsPluginWindow(UIWindow *w) {
    if ([[w accessibilityIdentifier] isEqualToString:@"LBB5_AC_WINDOW"]) return YES;
    NSString *cn = NSStringFromClass([w class]);
    return [cn containsString:@"ACHitTestWindow"];
}

static BOOL ACIsSystemOverlayWindow(UIWindow *w) {
    NSString *cn = NSStringFromClass([w class]);
    return [cn containsString:@"Keyboard"] || [cn containsString:@"TextEffects"] ||
           [cn containsString:@"StatusBar"] || [cn containsString:@"Alert"] ||
           [cn containsString:@"UIAlert"];
}

// 把截图缩成 32×32 灰度采样，判断是不是黑屏/纯色（Metal/视频层截图失败的典型表现）
static void ACCaptureSample(UIImage *img, double *meanOut, double *varOut) {
    *meanOut = 0; *varOut = 0;
    if (!img || !img.CGImage) return;
    enum { N = 32 };   // 必须是编译期常量，const size_t 会变成 VLA（-Werror 下编译失败）
    uint8_t px[N * N] = {0};
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceGray();
    CGContextRef c = CGBitmapContextCreate(px, N, N, 8, N, cs, (CGBitmapInfo)kCGImageAlphaNone);
    CGColorSpaceRelease(cs);
    if (!c) return;
    CGContextDrawImage(c, CGRectMake(0, 0, N, N), img.CGImage);
    CGContextRelease(c);
    double sum = 0, sum2 = 0;
    for (size_t i = 0; i < N * N; i++) { sum += px[i]; sum2 += (double)px[i] * px[i]; }
    double m = sum / (N * N);
    *meanOut = m;
    *varOut = MAX(0, sum2 / (N * N) - m * m);
}
static BOOL ACCaptureLooksFlat(UIImage *img) {
    double m = 0, v = 0; ACCaptureSample(img, &m, &v);
    return (v < 4.0);   // 方差极小 = 全黑/全白/纯色
}

- (UIImage *)screenshotOnMain {
    if (self.beforeCapture) self.beforeCapture();
    CGRect bounds = [UIScreen mainScreen].bounds;

    // 收集所有窗口，按 windowLevel 从低到高叠加绘制；跳过插件窗口和系统遮罩层。
    // 这样即使设置面板/输入弹窗正开着，截到的仍是宿主 App 的真实画面。
    NSMutableArray<UIWindow *> *wins = [NSMutableArray array];
    if ([[UIApplication sharedApplication] respondsToSelector:@selector(windows)]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        [wins addObjectsFromArray:[UIApplication sharedApplication].windows];
#pragma clang diagnostic pop
    }
    if (!wins.count) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]])
                [wins addObjectsFromArray:((UIWindowScene *)scene).windows];
        }
    }
    [wins sortUsingComparator:^NSComparisonResult(UIWindow *a, UIWindow *b) {
        return a.windowLevel < b.windowLevel ? NSOrderedAscending
             : a.windowLevel > b.windowLevel ? NSOrderedDescending : NSOrderedSame;
    }];

    __block NSInteger drawnWindows = 0;
    void (^drawAll)(BOOL) = ^(BOOL viaLayer) {
        CGContextRef c = UIGraphicsGetCurrentContext();
        for (UIWindow *w in wins) {
            if (w.hidden || w.alpha < 0.01f) continue;
            if (ACIsPluginWindow(w) || ACIsSystemOverlayWindow(w)) continue;
            if (w.frame.size.width < bounds.size.width * 0.5) continue;
            CGContextSaveGState(c);
            CGContextTranslateCTM(c, w.frame.origin.x, w.frame.origin.y);
            if (viaLayer) [w.layer renderInContext:c];
            else [w drawViewHierarchyInRect:w.bounds afterScreenUpdates:NO];
            CGContextRestoreGState(c);
            drawnWindows++;
        }
    };

    UIGraphicsBeginImageContextWithOptions(bounds.size, NO, 0);
    drawAll(NO);
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();

    // 第一路拿到的若是纯色/黑屏（Metal、AVPlayer、SpriteKit 等图层 drawViewHierarchy 截不到），
    // 换 CALayer renderInContext 再截一次 —— 这也是「文字识别一个字都认不到」的常见真因。
    BOOL fallback = NO;
    if (ACCaptureLooksFlat(img)) {
        drawnWindows = 0;
        UIGraphicsBeginImageContextWithOptions(bounds.size, NO, 0);
        drawAll(YES);
        UIImage *img2 = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
        if (img2) { img = img2; fallback = YES; }
    }
    double mean = 0, var = 0; ACCaptureSample(img, &mean, &var);
    self.lastCaptureImage = img;
    self.lastCaptureInfo = [NSString stringWithFormat:
        @"截图 %.0f×%.0f px · 有效窗口 %ld · %@ · 亮度均值 %.0f / 方差 %.0f%@",
        img ? img.size.width : 0, img ? img.size.height : 0, (long)drawnWindows,
        fallback ? @"图层渲染兜底" : @"视图层级渲染", mean, var,
        (var < 4.0) ? @"（疑似纯色/黑屏）" : @""];
    if (self.afterCapture) self.afterCapture();
    return img;
}

// 框选区域是 UIKit「点」坐标；截图是带 scale 的位图，这里换算成像素再裁剪
- (NSString *)templateBase64ForRect:(CGRect)rect image:(UIImage *)image {
    if (!image || !image.CGImage || rect.size.width < 8 || rect.size.height < 8) return nil;
    CGFloat s = image.scale > 0 ? image.scale : 1.0;
    CGRect px = CGRectMake(MAX(0, rect.origin.x * s), MAX(0, rect.origin.y * s),
                           rect.size.width * s, rect.size.height * s);
    CGImageRef sub = CGImageCreateWithImageInRect(image.CGImage, px);
    if (!sub) return nil;
    UIImage *crop = [UIImage imageWithCGImage:sub scale:s orientation:UIImageOrientationUp];
    CGImageRelease(sub);
    NSData *png = UIImagePNGRepresentation(crop);
    return png.length ? [png base64EncodedStringWithOptions:0] : nil;
}

#pragma mark - 像素与识色

- (uint32_t)rgbAtPoint:(CGPoint)point image:(UIImage *)image {
    if (!image) return 0;
    CGImageRef cg = image.CGImage;
    CGFloat scale = image.scale > 0 ? image.scale : 1.0;
    int px = (int)round(point.x * scale), py = (int)round(point.y * scale);
    if (px < 0 || py < 0 || px >= (int)CGImageGetWidth(cg) || py >= (int)CGImageGetHeight(cg)) return 0;

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    uint8_t pixel[4] = {0};
    CGContextRef ctx = CGBitmapContextCreate(pixel, 1, 1, 8, 4, cs,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!ctx) return 0;
    CGContextTranslateCTM(ctx, -px, -py);
    CGContextDrawImage(ctx, CGRectMake(0, 0, CGImageGetWidth(cg), CGImageGetHeight(cg)), cg);
    CGContextRelease(ctx);
    // 反预乘
    CGFloat a = pixel[3] / 255.0;
    if (a > 0 && a < 1) {
        pixel[0] = MIN(255, (int)(pixel[0] / a));
        pixel[1] = MIN(255, (int)(pixel[1] / a));
        pixel[2] = MIN(255, (int)(pixel[2] / a));
    }
    return ((uint32_t)pixel[0] << 16) | ((uint32_t)pixel[1] << 8) | pixel[2];
}

- (UIColor *)colorAtPoint:(CGPoint)point image:(UIImage *)image {
    uint32_t rgb = [self rgbAtPoint:point image:image];
    return [UIColor colorWithRed:((rgb >> 16) & 0xFF)/255.0
                           green:((rgb >> 8) & 0xFF)/255.0
                            blue:(rgb & 0xFF)/255.0 alpha:1];
}

- (NSArray<ACHit *> *)matchColors:(NSArray<NSValue *> *)points
                           values:(NSArray<NSNumber *> *)values
                        tolerance:(NSInteger)tolerance
                            image:(UIImage *)image {
    NSMutableArray *hits = [NSMutableArray array];
    NSInteger n = MIN(points.count, values.count);
    NSInteger tol = tolerance > 0 ? tolerance : 24;
    for (NSInteger i = 0; i < n; i++) {
        CGPoint p = points[i].CGPointValue;
        uint32_t want = [values[i] unsignedIntValue];
        uint32_t got = [self rgbAtPoint:p image:image];
        int dr = abs((int)((want >> 16) & 0xFF) - (int)((got >> 16) & 0xFF));
        int dg = abs((int)((want >> 8) & 0xFF) - (int)((got >> 8) & 0xFF));
        int db = abs((int)(want & 0xFF) - (int)(got & 0xFF));
        double score = 1.0 - MIN(1.0, (dr + dg + db) / (3.0 * 255.0));
        if (dr <= tol && dg <= tol && db <= tol) {
            ACHit *h = [[ACHit alloc] init];
            h.rect = CGRectMake(p.x - 10, p.y - 10, 20, 20);
            h.center = p;
            h.score = score;
            [hits addObject:h];
        }
    }
    return hits;
}

#pragma mark - 识字（Vision）

// 关键词匹配增强：
//   · `*` 通配任意内容（如「免费听*天」「解锁第*天」，* 代表 1~30 的数字）
//   · `{1-30}` 展开成 30 个具体天数（OCR 对纯数字更准时的备选写法）
//   · 比较时去掉空格，兼容 OCR 把「第 3 天」识别成带空格
static NSArray<NSString *> *ACExpandKeyword(NSString *p) {
    NSRange r = [p rangeOfString:@"{1-30}"];
    if (r.location == NSNotFound) return @[p];
    NSMutableArray *out = [NSMutableArray array];
    for (NSInteger i = 1; i <= 30; i++) {
        [out addObject:[p stringByReplacingCharactersInRange:r
                             withString:[NSString stringWithFormat:@"%ld", (long)i]]];
    }
    return out;
}
// OCR 归一化：全角转半角、去掉空格标点、修正常见误识别（O→0、l/I→1）。
// 「免费听 3O 天」「解锁第 l 天」这类 OCR 结果也能命中关键词。
static NSCharacterSet *ACIgnoreChars(void) {
    static NSCharacterSet *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [NSCharacterSet characterSetWithCharactersInString:
             @" \t\n\r　,.，。:：;；、!！?？()（）[]【】「」『』\"'—~～/\\·"];
    });
    return s;
}
static NSString *ACNormalizeLine(NSString *s) {
    if (!s.length) return @"";
    NSMutableString *out = [NSMutableString stringWithCapacity:s.length];
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (c >= 0xFF01 && c <= 0xFF5E) c -= 0xFEE0;          // 全角 → 半角
        if ([ACIgnoreChars() characterIsMember:c]) continue;
        if (c == 'O' || c == 'o' || c == 'Q' || c == 0x3007) c = '0';   // 〇
        if (c == 'l' || c == 'I' || c == 0x4E28 || c == '|') c = '1';    // 丨
        [out appendFormat:@"%C", c];
    }
    return out;
}
static BOOL ACKeywordMatchesLine(NSString *pattern, NSString *line) {
    NSString *p = ACNormalizeLine(pattern);
    NSString *l = ACNormalizeLine(line);
    if (!p.length) return NO;
    if (![p containsString:@"*"]) return [l containsString:p];
    NSArray *parts = [p componentsSeparatedByString:@"*"];
    NSUInteger cursor = 0;
    for (NSString *seg in parts) {
        if (!seg.length) continue;
        if (cursor > l.length) return NO;
        NSRange found = [l rangeOfString:seg options:0 range:NSMakeRange(cursor, l.length - cursor)];
        if (found.location == NSNotFound) return NO;
        cursor = NSMaxRange(found);
    }
    return YES;
}
static BOOL ACContainsChinese(NSString *s) {
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (c >= 0x3400 && c <= 0x9FFF) return YES;
    }
    return NO;
}

// 中文关键词自动强制 Accurate 档：Fast 档在 iOS 上基本只认英文，
// 会导致「免费听*天 / 解锁第*天 / 立即解锁」永远识别不到。
- (VNRecognizeTextRequest *)ac_textRequestForKeywords:(NSArray<NSString *> *)texts
                                              precise:(BOOL)precise {
    BOOL needAccurate = precise;
    if (!needAccurate) {
        for (NSString *raw in texts) {
            if (ACContainsChinese([raw description])) { needAccurate = YES; break; }
        }
    }
    VNRecognizeTextRequest *req = [[VNRecognizeTextRequest alloc] init];
    req.recognitionLevel = needAccurate ? VNRequestTextRecognitionLevelAccurate
                                        : VNRequestTextRecognitionLevelFast;
    req.usesLanguageCorrection = needAccurate;
    @try { req.recognitionLanguages = @[@"zh-Hans", @"en-US"]; }
    @catch (NSException *e) { ACLog(@"设置 OCR 语言失败: %@", e.reason); }
    return req;
}

// langMode: 0=系统默认语言 1=简体中文+英文 2=只给简体中文（不让英文模型抢）
// 个别系统版本不认这组语言时 setter 会抛异常，捕获后保持默认语言，由后续档兜底。
// 注：不调用 supportedRecognitionLanguages... 系列类方法 —— 不同 Xcode SDK 里
// 该方法签名带不带 revision: 不一样，直接引用会在 CI 上报 no known class method。
static VNRecognizeTextRequest *ACMakeOCRRequest(BOOL accurate, BOOL correction,
                                                NSInteger langMode, BOOL smallText) {
    VNRecognizeTextRequest *r = [[VNRecognizeTextRequest alloc] init];
    r.recognitionLevel = accurate ? VNRequestTextRecognitionLevelAccurate
                                  : VNRequestTextRecognitionLevelFast;
    r.usesLanguageCorrection = correction;
    if (langMode > 0) {
        @try {
            r.recognitionLanguages = (langMode == 2) ? @[@"zh-Hans"]
                                                     : @[@"zh-Hans", @"en-US"];
        } @catch (NSException *e) {
            ACLog(@"设置 OCR 语言失败，退回系统默认语言: %@", e.reason);
        }
    }
    if (smallText) {
        @try { r.minimumTextHeight = 0.01f; }   // 小字（如「免费听30天」）更容易被检出
        @catch (NSException *e) { ACLog(@"设置最小字高失败: %@", e.reason); }
    }
    return r;
}

static NSUInteger ACChineseLineCount(NSArray *obs) {
    NSUInteger n = 0;
    for (VNRecognizedTextObservation *o in obs) {
        NSArray<VNRecognizedText *> *c = [o topCandidates:1];
        if (c.count && ACContainsChinese(c[0].string)) n++;
    }
    return n;
}

// OCR 核心：命中结果 + 屏幕上识别到的每一行原文（识字测试用来看"到底认成了什么"）
- (void)ac_captureAndOCR:(NSArray<NSString *> *)texts
                 precise:(BOOL)precise
           minConfidence:(double)minConfidence
                 regions:(NSArray<NSValue *> *)regions
              completion:(void (^)(NSArray<ACHit *> *hits,
                                   NSArray<NSString *> *lines,
                                   NSString *errorText))completion {
    __block UIImage *shot = nil;
    if ([NSThread isMainThread]) shot = [self screenshot];
    else dispatch_sync(dispatch_get_main_queue(), ^{ shot = [self screenshot]; });
    if (!shot || !shot.CGImage) {
        self.lastOCRInfo = @"截图失败：拿不到屏幕画面";
        self.lastOCRImage = nil;
        if (completion) completion(@[], @[], @"截图失败：拿不到屏幕画面");
        return;
    }
    CGImageRef rawCG = shot.CGImage;
    CGRect ptRect = CGRectMake(0, 0, shot.size.width, shot.size.height);
    CGImageRef cropCG = ACCropCGImage(rawCG, shot.size, regions, &ptRect);
    BOOL cropped = (cropCG != NULL);
    if (!cropped) ptRect = CGRectMake(0, 0, shot.size.width, shot.size.height);
    CGImageRef ocrCG = ACPreparedCGImage(cropCG ?: rawCG, cropped);
    if (cropCG) CGImageRelease(cropCG);
    double conf = MIN(MAX(minConfidence, 0.0), 0.30);

    BOOL needChinese = NO;
    for (NSString *raw in texts) {
        if (ACContainsChinese([raw description])) { needChinese = YES; break; }
    }

    dispatch_async(ACOCRQueue(), ^{
        // 真机证据：精确档全挂，所以快速档排前面；「中文」档排「默认语言」档前面。
        NSArray *fast = @[
            @{@"name":@"快速+纯中文",     @"acc":@NO,  @"corr":@NO,  @"lang":@2, @"small":@YES},
            @{@"name":@"快速+中文",       @"acc":@NO,  @"corr":@NO,  @"lang":@1},
            @{@"name":@"快速+默认语言",   @"acc":@NO,  @"corr":@NO,  @"lang":@0}];
        NSArray *accM = @[
            @{@"name":@"精确+纯中文",     @"acc":@YES, @"corr":@NO,  @"lang":@2, @"small":@YES},
            @{@"name":@"精确+中文",       @"acc":@YES, @"corr":@NO,  @"lang":@1},
            @{@"name":@"精确+中文+校正",  @"acc":@YES, @"corr":@YES, @"lang":@1},
            @{@"name":@"精确+默认语言",   @"acc":@YES, @"corr":@NO,  @"lang":@0}];
        NSMutableArray *modes = [NSMutableArray arrayWithArray:
            precise ? [accM arrayByAddingObjectsFromArray:fast]
                    : [fast arrayByAddingObjectsFromArray:accM]];
        if (gACPreferredOCRMode.length) {
            NSInteger hit = NSNotFound;
            for (NSInteger i = 0; i < (NSInteger)modes.count; i++) {
                if ([modes[i][@"name"] isEqualToString:gACPreferredOCRMode]) { hit = i; break; }
            }
            if (hit != NSNotFound && hit > 0) {
                NSDictionary *m = modes[hit];
                [modes removeObjectAtIndex:hit];
                [modes insertObject:m atIndex:0];
            }
        }

        VNRecognizeTextRequest *best = nil;
        NSArray *bestResults = nil;
        NSString *bestName = nil;
        NSInteger bestScore = -1;
        NSUInteger bestZh = 0;
        NSMutableArray<NSString *> *trace = [NSMutableArray array];
        NSString *firstErr = nil;
        for (NSDictionary *m in modes) {
            VNRecognizeTextRequest *r = ACMakeOCRRequest([m[@"acc"] boolValue],
                                                        [m[@"corr"] boolValue],
                                                        [m[@"lang"] integerValue],
                                                        [m[@"small"] boolValue]);
            VNImageRequestHandler *h = [[VNImageRequestHandler alloc]
                initWithCGImage:ocrCG options:@{}];
            NSError *e = nil;
            BOOL ok = [h performRequests:@[r] error:&e];
            NSArray *res = ok ? (r.results ?: @[]) : @[];
            NSUInteger zh = res.count ? ACChineseLineCount(res) : 0;
            [trace addObject:[NSString stringWithFormat:@"%@:%@%lu行/中文%lu",
                m[@"name"], ok ? @"OK " : @"失败 ",
                (unsigned long)res.count, (unsigned long)zh]];
            if (!ok) {
                if (!firstErr) firstErr = e.localizedDescription ?: @"未知错误";
                continue;
            }
            NSInteger score = (NSInteger)(zh * 100 + res.count);
            if (score > bestScore) {
                bestScore = score; best = r; bestResults = res;
                bestName = m[@"name"]; bestZh = zh;
            }
            // 认到中文（或关键词本就不含中文）才停；中文全认成 ASCII 乱码时继续下一档
            if (res.count > 0 && (!needChinese || zh > 0)) {
                gACPreferredOCRMode = m[@"name"];
                break;
            }
        }

        NSString *inputDesc = cropped
            ? [NSString stringWithFormat:@"框选区(%.0f,%.0f %.0f×%.0f pt) 裁剪放大",
               ptRect.origin.x, ptRect.origin.y, ptRect.size.width, ptRect.size.height]
            : @"全屏";
        NSString *diag = [NSString stringWithFormat:
            @"OCR 档位：%@ · 输入：%@ · 逐档：%@",
            best ? (bestName ?: @"有结果") : @"全部失败",
            inputDesc, [trace componentsJoinedByString:@" / "]];
        if (needChinese && best && bestZh == 0) {
            diag = [diag stringByAppendingString:
                @" · 结论：本机中文 OCR 模型不可用，请在编辑里用「框选文字图案」改走图案匹配"];
        }

        NSMutableArray<ACHit *> *hits = [NSMutableArray array];
        NSMutableArray<NSString *> *lines = [NSMutableArray array];
        CGFloat sx = ptRect.size.width, sy = ptRect.size.height;
        for (VNRecognizedTextObservation *obs in (bestResults ?: @[])) {
            NSArray<VNRecognizedText *> *cands = [obs topCandidates:1];
            NSString *line = cands.count ? cands[0].string : @"";
            double score = cands.count ? cands[0].confidence : 1.0;
            if (!line.length) continue;
            if (lines.count < 60) [lines addObject:line];
            if (score < conf) continue;
            BOOL matched = texts.count == 0;
            for (NSString *raw in texts) {
                for (NSString *k in ACExpandKeyword([raw description])) {
                    if (ACKeywordMatchesLine(k, line)) { matched = YES; break; }
                }
                if (matched) break;
            }
            if (!matched) continue;
            CGRect bb = obs.boundingBox;
            CGRect r = CGRectMake(ptRect.origin.x + bb.origin.x * sx,
                                  ptRect.origin.y + (1.0 - bb.origin.y - bb.size.height) * sy,
                                  bb.size.width * sx, bb.size.height * sy);
            if (regions.count) {
                BOOL inRegion = NO;
                for (NSValue *v in regions) if (CGRectIntersectsRect(v.CGRectValue, r)) { inRegion = YES; break; }
                if (!inRegion) continue;
            }
            ACHit *hit = [[ACHit alloc] init];
            hit.rect = r;
            hit.center = CGPointMake(CGRectGetMidX(r), CGRectGetMidY(r));
            hit.score = score;
            hit.text = line;
            [hits addObject:hit];
        }
        NSString *errText = best ? nil :
            [NSString stringWithFormat:@"OCR 失败：%@（全部 %lu 档均不可用）",
             firstErr ?: @"未知错误", (unsigned long)modes.count];
        NSString *info = [NSString stringWithFormat:
            @"%@ · 屏幕 %lux%lu px · 共认到 %lu 行（中文 %lu 行）",
            diag, (unsigned long)CGImageGetWidth(rawCG), (unsigned long)CGImageGetHeight(rawCG),
            (unsigned long)lines.count, (unsigned long)bestZh];
        UIImage *ocrUIImage = [UIImage imageWithCGImage:ocrCG];
        CGImageRelease(ocrCG);
        dispatch_async(dispatch_get_main_queue(), ^{
            self.lastOCRInfo = info;
            self.lastOCRImage = ocrUIImage;
            if (completion) completion(hits, lines, errText);
        });
    });
}

- (void)recognizeTexts:(NSArray<NSString *> *)texts
               precise:(BOOL)precise
                regions:(NSArray<NSValue *> *)regions
             completion:(void (^)(NSArray<ACHit *> *hits))completion {
    [self recognizeTexts:texts precise:precise minConfidence:0
                 regions:regions completion:completion];
}

- (void)recognizeTexts:(NSArray<NSString *> *)texts
               precise:(BOOL)precise
         minConfidence:(double)minConfidence
                regions:(NSArray<NSValue *> *)regions
             completion:(void (^)(NSArray<ACHit *> *hits))completion {
    [self ac_captureAndOCR:texts precise:precise minConfidence:minConfidence
                   regions:regions
                completion:^(NSArray<ACHit *> *hits, NSArray<NSString *> *lines, NSString *err) {
        if (err.length) ACLog(@"%@", err);
        if (completion) completion(hits);
    }];
}

- (void)diagnoseTexts:(NSArray<NSString *> *)texts
              precise:(BOOL)precise
        minConfidence:(double)minConfidence
              regions:(NSArray<NSValue *> *)regions
           completion:(void (^)(NSArray<ACHit *> *hits,
                                NSArray<NSString *> *lines,
                                NSString *errorText))completion {
    [self ac_captureAndOCR:texts precise:precise minConfidence:minConfidence
                   regions:regions completion:completion];
}

#pragma mark - 识图（灰度 NCC 模板匹配 / 金字塔加速）

static NSData *ACGrayData(UIImage *image, int *w, int *h) {
    if (!image || !image.CGImage) return nil;
    CGImageRef cg = image.CGImage;
    int W = (int)CGImageGetWidth(cg), H = (int)CGImageGetHeight(cg);
    NSMutableData *buf = [NSMutableData dataWithLength:(size_t)W * H];
    uint8_t *p = buf.mutableBytes;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceGray();
    CGContextRef ctx = CGBitmapContextCreate(p, W, H, 8, W, cs, (CGBitmapInfo)kCGImageAlphaNone);
    CGColorSpaceRelease(cs);
    if (!ctx) return nil;
    CGContextDrawImage(ctx, CGRectMake(0, 0, W, H), cg);
    CGContextRelease(ctx);
    *w = W; *h = H;
    return buf;
}

// f 倍 box 降采样：粗扫在小图上逐像素跑，既不会跳过真实位置，也不会卡死主线程
static NSData *ACDownGray(const uint8_t *src, int W, int H, int f, int *oW, int *oH) {
    if (!src || f < 2) return nil;
    int nw = W / f, nh = H / f;
    if (nw < 8 || nh < 8) return nil;
    NSMutableData *buf = [NSMutableData dataWithLength:(size_t)nw * nh];
    uint8_t *d = (uint8_t *)buf.mutableBytes;
    long ff = (long)f * f;
    for (int y = 0; y < nh; y++) {
        for (int x = 0; x < nw; x++) {
            long s = 0;
            for (int j = 0; j < f; j++) {
                const uint8_t *row = src + (size_t)(y * f + j) * W + x * f;
                for (int i = 0; i < f; i++) s += row[i];
            }
            d[y * nw + x] = (uint8_t)(s / ff);
        }
    }
    *oW = nw; *oH = nh;
    return buf;
}

// 模板统计量预先算好；每个候选位置只算大图这一块的统计 + 互相关
static void ACTemplateStats(const uint8_t *T, int TW, int TH, double *mean, double *var) {
    double st = 0, stt = 0;
    long n = (long)TW * TH;
    for (long i = 0; i < n; i++) { double v = T[i]; st += v; stt += v * v; }
    *mean = st / n;
    *var = stt / n - (*mean) * (*mean);
}

static double ACNCCFast(const uint8_t *B, int BW, const uint8_t *T, int TW, int TH,
                        int ox, int oy, double meanT, double varT) {
    double sb = 0, sbb = 0, sbt = 0;
    long n = (long)TW * TH;
    for (int y = 0; y < TH; y++) {
        const uint8_t *br = B + (size_t)(oy + y) * BW + ox;
        const uint8_t *tr = T + (size_t)y * TW;
        for (int x = 0; x < TW; x++) {
            double b = br[x], t = tr[x];
            sb += b; sbb += b * b; sbt += b * t;
        }
    }
    double meanB = sb / n;
    double varB = sbb / n - meanB * meanB;
    if (varB < 1 || varT < 1) return 0;
    double r = (sbt / n - meanB * meanT) / sqrt(varB * varT);
    return r > 0 ? r : 0;
}

- (NSArray<ACHit *> *)matchImages:(NSArray<NSString *> *)imageBase64
                          regions:(NSArray<NSValue *> *)regions
                       similarity:(double)similarity
                            image:(UIImage *)image {
    return [self matchImages:imageBase64 regions:regions similarity:similarity
                       image:image bestScoreOut:NULL];
}

- (NSArray<ACHit *> *)matchImages:(NSArray<NSString *> *)imageBase64
                          regions:(NSArray<NSValue *> *)regions
                       similarity:(double)similarity
                            image:(UIImage *)image
                     bestScoreOut:(double *)bestScoreOut {
    NSMutableArray *hits = [NSMutableArray array];
    if (bestScoreOut) *bestScoreOut = 0;
    if (!image || !imageBase64.count) return hits;

    int BW = 0, BH = 0;
    NSData *big = ACGrayData(image, &BW, &BH);
    if (!big) return hits;
    const uint8_t *B = (const uint8_t *)big.bytes;
    double threshold = similarity > 0.05 ? MIN(similarity, 0.99) : 0.75;

    // 识别区域：UIKit 点 → 位图像素。模板比区域还大就退回全屏（旧逻辑会直接放弃匹配）
    CGRect searchPx = CGRectMake(0, 0, BW, BH);
    if (regions.count) {
        CGRect u = CGRectZero;
        for (NSValue *v in regions)
            u = CGRectIsEmpty(u) ? v.CGRectValue : CGRectUnion(u, v.CGRectValue);
        CGFloat s = image.scale > 0 ? image.scale : 1.0;
        CGRect r = CGRectIntersection(CGRectMake(u.origin.x * s, u.origin.y * s,
                                                 u.size.width * s, u.size.height * s), searchPx);
        if (!CGRectIsEmpty(r) && r.size.width > 32 && r.size.height > 32) searchPx = r;
    }

    for (NSString *b64 in imageBase64) {
        NSData *d = [[NSData alloc] initWithBase64EncodedString:b64
                        options:NSDataBase64DecodingIgnoreUnknownCharacters];
        UIImage *tplImg = d ? [UIImage imageWithData:d scale:1.0] : nil;
        int TW = 0, TH = 0;
        NSData *tpl = ACGrayData(tplImg, &TW, &TH);
        if (!tpl || TW < 4 || TH < 4 || TW > BW || TH > BH) continue;
        const uint8_t *T = (const uint8_t *)tpl.bytes;

        double meanT = 0, varT = 0;
        ACTemplateStats(T, TW, TH, &meanT, &varT);
        if (varT < 1) continue;   // 纯色模板没有可匹配的特征，框选时请带上文字或边框

        int f = (int)(MIN(TW, TH) / 28);
        if (f < 2) f = 2;
        if (f > 12) f = 12;

        // ① 缩略图粗扫：逐像素，不跳格
        int SW = 0, SH = 0, STW = 0, STH = 0;
        NSData *smallB = ACDownGray(B, BW, BH, f, &SW, &SH);
        NSData *smallT = ACDownGray(T, TW, TH, f, &STW, &STH);
        int sbx = -1, sby = -1;
        if (smallB && smallT && STW >= 4 && STH >= 4 && STW <= SW && STH <= SH) {
            const uint8_t *SB = (const uint8_t *)smallB.bytes;
            const uint8_t *ST = (const uint8_t *)smallT.bytes;
            double smT = 0, svT = 0;
            ACTemplateStats(ST, STW, STH, &smT, &svT);
            int sx0 = (int)MAX(0, floor(searchPx.origin.x / f));
            int sy0 = (int)MAX(0, floor(searchPx.origin.y / f));
            int sx1 = (int)MIN(SW - STW, floor(CGRectGetMaxX(searchPx) / f) - STW);
            int sy1 = (int)MIN(SH - STH, floor(CGRectGetMaxY(searchPx) / f) - STH);
            if (svT >= 1 && sx1 >= sx0 && sy1 >= sy0) {
                double bestS = 0;
                for (int y = sy0; y <= sy1; y++) {
                    for (int x = sx0; x <= sx1; x++) {
                        double s = ACNCCFast(SB, SW, ST, STW, STH, x, y, smT, svT);
                        if (s > bestS) { bestS = s; sbx = x; sby = y; }
                    }
                }
            }
        }

        int x0p = (int)MAX(0, floor(searchPx.origin.x));
        int y0p = (int)MAX(0, floor(searchPx.origin.y));
        int x1p = (int)MIN(BW - TW, ceil(CGRectGetMaxX(searchPx)) - TW);
        int y1p = (int)MIN(BH - TH, ceil(CGRectGetMaxY(searchPx)) - TH);
        if (x1p < x0p || y1p < y0p) continue;

        double best = 0; int bx = -1, by = -1;
        if (sbx >= 0) {
            // ② 映射回原图，在 ±(f+1) 像素内用原始模板精算真实分数
            int cx = sbx * f, cy = sby * f, rad = f + 1;
            int lx = MAX(x0p, cx - rad), rx = MIN(x1p, cx + rad);
            int ly = MAX(y0p, cy - rad), ry = MIN(y1p, cy + rad);
            int step = ((long)TW * TH > 160000) ? 2 : 1;
            for (int y = ly; y <= ry; y += step) {
                for (int x = lx; x <= rx; x += step) {
                    double s = ACNCCFast(B, BW, T, TW, TH, x, y, meanT, varT);
                    if (s > best) { best = s; bx = x; by = y; }
                }
            }
        } else {
            // ③ 模板太小没生成缩略图时，原图有限步长兜底 + 最佳点附近精修
            int step = MAX(1, (int)(MIN(TW, TH) / 8));
            if (step > 6) step = 6;
            for (int y = y0p; y <= y1p; y += step) {
                for (int x = x0p; x <= x1p; x += step) {
                    double s = ACNCCFast(B, BW, T, TW, TH, x, y, meanT, varT);
                    if (s > best) { best = s; bx = x; by = y; }
                }
            }
            if (bx >= 0) {
                int lx = MAX(x0p, bx - step), rx = MIN(x1p, bx + step);
                int ly = MAX(y0p, by - step), ry = MIN(y1p, by + step);
                for (int y = ly; y <= ry; y++) {
                    for (int x = lx; x <= rx; x++) {
                        double s = ACNCCFast(B, BW, T, TW, TH, x, y, meanT, varT);
                        if (s > best) { best = s; bx = x; by = y; }
                    }
                }
            }
        }

        if (bestScoreOut && best > *bestScoreOut) *bestScoreOut = best;
        if (best >= threshold && bx >= 0) {
            CGFloat scale = image.scale > 0 ? image.scale : 1.0;
            CGRect r = CGRectMake(bx / scale, by / scale, TW / scale, TH / scale);
            ACHit *h = [[ACHit alloc] init];
            h.rect = r;
            h.center = CGPointMake(CGRectGetMidX(r), CGRectGetMidY(r));
            h.score = best;
            [hits addObject:h];
        }
    }
    return hits;
}

@end
