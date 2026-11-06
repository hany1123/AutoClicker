//
//  ACRecognition.m
//
#import "ACRecognition.h"
#import <Vision/Vision.h>

@implementation ACHit
@end

@implementation ACRecognition

+ (instancetype)shared {
    static ACRecognition *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[ACRecognition alloc] init]; });
    return s;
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

    UIGraphicsBeginImageContextWithOptions(bounds.size, NO, 0);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    for (UIWindow *w in wins) {
        if (w.hidden || w.alpha < 0.01f) continue;
        if (ACIsPluginWindow(w) || ACIsSystemOverlayWindow(w)) continue;
        if (w.frame.size.width < bounds.size.width * 0.5) continue;
        CGContextSaveGState(ctx);
        CGContextTranslateCTM(ctx, w.frame.origin.x, w.frame.origin.y);
        [w drawViewHierarchyInRect:w.bounds afterScreenUpdates:NO];
        CGContextRestoreGState(ctx);
    }
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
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
    @try {
        // 简体中文 + 英文；个别系统版本不认这组语言时，
        // ac_captureAndOCR 会自动退回系统默认语言再识别一次。
        req.recognitionLanguages = @[@"zh-Hans", @"en-US"];
    } @catch (NSException *e) {
        ACLog(@"设置 OCR 语言失败: %@", e.reason);
    }
    return req;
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
        if (completion) completion(@[], @[], @"截图失败：拿不到屏幕画面");
        return;
    }
    VNRecognizeTextRequest *req = [self ac_textRequestForKeywords:texts precise:precise];
    // 置信度上限保护：老配置里的 0.80 会把中文结果几乎全过滤掉，最高只按 0.5 算
    double conf = MIN(MAX(minConfidence, 0.0), 0.5);
    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc]
        initWithCGImage:shot.CGImage options:@{}];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        VNRecognizeTextRequest *used = req;
        NSError *err = nil;
        BOOL ok = [handler performRequests:@[used] error:&err];
        // 某些系统版本不支持显式语言设置，退回系统默认再试一次
        if (!ok && req.recognitionLanguages.count) {
            VNRecognizeTextRequest *fb = [[VNRecognizeTextRequest alloc] init];
            fb.recognitionLevel = req.recognitionLevel;
            fb.usesLanguageCorrection = req.usesLanguageCorrection;
            VNImageRequestHandler *h2 = [[VNImageRequestHandler alloc]
                initWithCGImage:shot.CGImage options:@{}];
            err = nil;
            if ([h2 performRequests:@[fb] error:&err]) { used = fb; ok = YES; }
        }
        NSMutableArray<ACHit *> *hits = [NSMutableArray array];
        NSMutableArray<NSString *> *lines = [NSMutableArray array];
        if (ok) {
            CGFloat sx = shot.size.width, sy = shot.size.height;
            for (VNRecognizedTextObservation *obs in (used.results ?: @[])) {
                NSArray<VNRecognizedText *> *cands = [obs topCandidates:1];
                NSString *line = cands.count ? cands[0].string : @"";
                double score = cands.count ? cands[0].confidence : 1.0;
                if (!line.length) continue;
                if (lines.count < 60) [lines addObject:line];
                if (score < conf) continue;
                BOOL matched = texts.count == 0;
                for (NSString *raw in texts) {
                    for (NSString *t in ACExpandKeyword([raw description])) {
                        if (ACKeywordMatchesLine(t, line)) { matched = YES; break; }
                    }
                    if (matched) break;
                }
                if (!matched) continue;
                CGRect bb = obs.boundingBox;
                CGRect r = CGRectMake(bb.origin.x * sx,
                                      (1.0 - bb.origin.y - bb.size.height) * sy,
                                      bb.size.width * sx, bb.size.height * sy);
                if (regions.count) {
                    BOOL inRegion = NO;
                    for (NSValue *v in regions) if (CGRectIntersectsRect(v.CGRectValue, r)) { inRegion = YES; break; }
                    if (!inRegion) continue;
                }
                ACHit *h = [[ACHit alloc] init];
                h.rect = r;
                h.center = CGPointMake(CGRectGetMidX(r), CGRectGetMidY(r));
                h.score = score;
                h.text = line;
                [hits addObject:h];
            }
        }
        NSString *errText = ok ? nil :
            [NSString stringWithFormat:@"OCR 失败：%@（%ld）",
             err.localizedDescription ?: @"未知错误", (long)err.code];
        dispatch_async(dispatch_get_main_queue(), ^{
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
           completion:(void (^)(NSArray<ACHit *> *hits,
                                NSArray<NSString *> *lines,
                                NSString *errorText))completion {
    [self ac_captureAndOCR:texts precise:precise minConfidence:minConfidence
                   regions:nil completion:completion];
}

#pragma mark - 识图（灰度 NCC 模板匹配）

static NSData * ACGrayData(UIImage *image, int *w, int *h) {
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

static double ACNCC(const uint8_t *big, int BW, const uint8_t *tpl, int TW, int TH,
                    int ox, int oy, double threshold) {
    double st = 0, stt = 0;
    long n = (long)TW * TH;
    for (int y = 0; y < TH; y++) for (int x = 0; x < TW; x++) {
        uint8_t v = tpl[y*TW + x]; st += v; stt += (double)v * v;
    }
    double meanT = st / n, varT = stt / n - meanT * meanT;
    if (varT < 1) return 0;

    double sb = 0, sbb = 0, sbt = 0;
    for (int y = 0; y < TH; y++) for (int x = 0; x < TW; x++) {
        uint8_t b = big[(oy+y)*BW + (ox+x)];
        uint8_t t = tpl[y*TW + x];
        sb += b; sbb += (double)b*b; sbt += (double)b*t;
    }
    double meanB = sb / n;
    double cov = sbt / n - meanB * meanT;
    double varB = sbb / n - meanB * meanB;
    if (varB < 1) return 0;
    return cov / sqrt(varB * varT);
}

- (NSArray<ACHit *> *)matchImages:(NSArray<NSString *> *)imageBase64
                          regions:(NSArray<NSValue *> *)regions
                       similarity:(double)similarity
                            image:(UIImage *)image {
    NSMutableArray *hits = [NSMutableArray array];
    if (!image || !imageBase64.count) return hits;

    int BW = 0, BH = 0;
    NSData *big = ACGrayData(image, &BW, &BH);
    if (!big) return hits;
    const uint8_t *B = big.bytes;

    for (NSString *b64 in imageBase64) {
        NSData *d = [[NSData alloc] initWithBase64EncodedString:b64 options:NSDataBase64DecodingIgnoreUnknownCharacters];
        UIImage *tplImg = d ? [UIImage imageWithData:d scale:1.0] : nil;
        int TW = 0, TH = 0;
        NSData *tpl = ACGrayData(tplImg, &TW, &TH);
        if (!tpl || TW < 4 || TH < 4 || TW > BW || TH > BH) continue;
        const uint8_t *T = tpl.bytes;

        CGRect search = CGRectMake(0, 0, BW, BH);
        if (regions.count) {
            CGRect u = CGRectZero;
            for (NSValue *v in regions) u = CGRectIsEmpty(u) ? v.CGRectValue : CGRectUnion(u, v.CGRectValue);
            CGFloat s = image.scale > 0 ? image.scale : 1.0;
            search = CGRectMake(MAX(0, u.origin.x*s), MAX(0, u.origin.y*s),
                                MIN(BW, u.size.width*s), MIN(BH, u.size.height*s));
        }
        int x0 = (int)search.origin.x, y0 = (int)search.origin.y;
        int x1 = MIN(BW - TW, (int)CGRectGetMaxX(search) - TW);
        int y1 = MIN(BH - TH, (int)CGRectGetMaxY(search) - TH);
        if (x1 < x0 || y1 < y0) continue;

        // 步长自适应：大图粗扫，命中附近再细扫
        int step = MAX(2, MIN(TW, TH) / 4);
        double best = 0; int bx = -1, by = -1;
        for (int y = y0; y <= y1; y += step) {
            for (int x = x0; x <= x1; x += step) {
                double s = ACNCC(B, BW, T, TW, TH, x, y, similarity);
                if (s > best) { best = s; bx = x; by = y; }
            }
        }
        if (step > 1 && bx >= 0) {
            for (int y = MAX(y0, by-step); y <= MIN(y1, by+step); y++) {
                for (int x = MAX(x0, bx-step); x <= MIN(x1, bx+step); x++) {
                    double s = ACNCC(B, BW, T, TW, TH, x, y, similarity);
                    if (s > best) { best = s; bx = x; by = y; }
                }
            }
        }
        if (best >= similarity && bx >= 0) {
            CGFloat scale = image.scale > 0 ? image.scale : 1.0;
            CGRect r = CGRectMake(bx/scale, by/scale, TW/scale, TH/scale);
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
