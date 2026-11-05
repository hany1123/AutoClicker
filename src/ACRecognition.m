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

- (UIImage *)screenshotOnMain {
    if (self.beforeCapture) self.beforeCapture();
    UIImage *img = nil;
    UIWindow *window = nil;
    if ([[UIApplication sharedApplication] respondsToSelector:@selector(keyWindow)]) {
        window = [UIApplication sharedApplication].keyWindow;
    }
    if (!window) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) {
                for (UIWindow *w in ((UIWindowScene *)scene).windows) if (w.isKeyWindow) { window = w; break; }
            }
            if (window) break;
        }
    }
    CGRect bounds = window ? window.bounds : [UIScreen mainScreen].bounds;
    UIGraphicsBeginImageContextWithOptions(bounds.size, NO, 0);
    if (window) [window drawViewHierarchyInRect:bounds afterScreenUpdates:NO];
    img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    if (self.afterCapture) self.afterCapture();
    return img;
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
static BOOL ACKeywordMatchesLine(NSString *pattern, NSString *line) {
    NSString *p = [[pattern stringByReplacingOccurrencesOfString:@" " withString:@""]
                   stringByReplacingOccurrencesOfString:@"\n" withString:@""];
    NSString *l = [[line stringByReplacingOccurrencesOfString:@" " withString:@""]
                   stringByReplacingOccurrencesOfString:@"\n" withString:@""];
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

- (void)recognizeTexts:(NSArray<NSString *> *)texts
               precise:(BOOL)precise
                regions:(NSArray<NSValue *> *)regions
             completion:(void (^)(NSArray<ACHit *> *hits))completion {
    // 截图必须在主线程；从任务队列调用时也切回来，避免 UIKit 截图偶尔返回空图
    __block UIImage *shot = nil;
    if ([NSThread isMainThread]) shot = [self screenshot];
    else dispatch_sync(dispatch_get_main_queue(), ^{ shot = [self screenshot]; });
    if (!shot || !shot.CGImage) { if (completion) completion(@[]); return; }

    VNRecognizeTextRequest *req = [[VNRecognizeTextRequest alloc] init];
    req.recognitionLevel = precise ? VNRequestTextRecognitionLevelAccurate : VNRequestTextRecognitionLevelFast;
    req.usesLanguageCorrection = precise;
    if ([req respondsToSelector:@selector(setRecognitionLanguages:)]) {
        req.recognitionLanguages = @[@"zh-Hans", @"zh-Hant", @"en-US"];
    }
    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:shot.CGImage
                                                                          options:@{}];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *err = nil;
        BOOL ok = [handler performRequests:@[req] error:&err];
        NSMutableArray *hits = [NSMutableArray array];
        if (ok) {
            CGFloat sx = shot.size.width, sy = shot.size.height;
            for (VNRecognizedTextObservation *obs in (req.results ?: @[])) {
                NSArray<VNRecognizedText *> *cands = [obs topCandidates:1];
                NSString *line = cands.count ? cands[0].string : @"";
                if (!line.length) continue;
                BOOL matched = texts.count == 0;
                for (NSString *raw in texts) {
                    for (NSString *t in ACExpandKeyword([raw description])) {
                        if (ACKeywordMatchesLine(t, line)) { matched = YES; break; }
                    }
                    if (matched) break;
                }
                if (!matched) continue;
                // Vision 的 boundingBox 是归一化且 Y 轴朝上，转成 UIKit 点坐标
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
                h.score = cands.count ? cands[0].confidence : 1.0;
                h.text = line;
                [hits addObject:h];
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(hits); });
    });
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
