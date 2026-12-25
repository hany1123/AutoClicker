//
//  ACRecognition.m
//
#import "ACRecognition.h"
#import <Vision/Vision.h>
#import <math.h>

@implementation ACHit
@end

@interface ACRecognition () {
    int64_t _lastActionOCRID;   // 最近一次执行器动作发起的 OCR ID（原子读写）
}
@end

@implementation ACRecognition

+ (instancetype)shared {
    static ACRecognition *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[ACRecognition alloc] init]; });
    return s;
}

#pragma mark - OCR 输入规范化 / 串行化

// v15 曾观察到「精确档 NN 报错、快速档只出 ASCII 乱码」，v17 据此推断
// 设备中文 Vision 模型缺失 —— v18 真机 A/B 已证伪：同一台设备、同一个 dylib，
// 米家 App 全屏输入下「精确+纯中文」认出 16 行 / 中文 12 行、置信度 1.00。
// 差异在输入图与画面，不在系统模型：
//   成功：全屏输入 / 有效窗口 1 / 亮度均值 171 / 系统字体白底
//   失败：149×46pt 裁剪放大 / 有效窗口 3 / 亮度均值 45 / 深色艺术字
// 所以：①统一重绘成不带 alpha 的 RGB；②裁剪只是第一尝试，必须保留全屏兜底；
//       ③档位排序由动作的精确/快速优先决定，成功档按输入模式分别记忆。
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

// 缩到 64×64 快速估平均亮度。真机 A/B：米家（识别成功）亮度均值 171，
// 另一个 App（中文 0 行）只有 45 —— 暗底 / 低对比度 / 艺术字是重点嫌疑。
static CGFloat ACMeanLuma(CGImageRef src) {
    if (!src) return 255;
    const size_t W = 64, H = 64;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, W, H, 8, 0, cs,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!ctx) return 255;
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)W, (CGFloat)H), src);
    uint8_t *px = (uint8_t *)CGBitmapContextGetData(ctx);
    CGFloat mean = 255;
    if (px) {
        size_t st = CGBitmapContextGetBytesPerRow(ctx);
        double sum = 0;
        for (size_t y = 0; y < H; y++) {
            uint8_t *row = px + y * st;
            for (size_t x = 0; x < W; x++) {
                uint8_t *p = row + x * 4;
                sum += ((NSUInteger)p[0] * 77 + (NSUInteger)p[1] * 150 + (NSUInteger)p[2] * 29) >> 8;
            }
        }
        mean = (CGFloat)(sum / (double)(W * H));
    }
    CGContextRelease(ctx);
    return mean;
}

// 暗画面预处理，额外生成两份 OCR 输入：
//   mode 1 = 灰度 + 2%/98% 分位对比度拉伸 + 暗图 gamma 提亮
//   mode 2 = Otsu 自适应二值，暗底亮字自动反色成「白底黑字」
// 纯 CoreGraphics 逐像素实现，不引入 CoreImage / OpenCV，避免新依赖与 CI 签名问题。
static CGImageRef ACEnhancedCGImage(CGImageRef src, NSInteger mode) CF_RETURNS_RETAINED {
    if (!src) return NULL;
    size_t W = CGImageGetWidth(src), H = CGImageGetHeight(src);
    if (!W || !H) return NULL;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, W, H, 8, 0, cs,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!ctx) return (CGImageRef)CFRetain(src);
    CGContextSetRGBFillColor(ctx, 1, 1, 1, 1);
    CGContextFillRect(ctx, CGRectMake(0, 0, (CGFloat)W, (CGFloat)H));
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)W, (CGFloat)H), src);
    uint8_t *px = (uint8_t *)CGBitmapContextGetData(ctx);
    size_t stride = CGBitmapContextGetBytesPerRow(ctx);
    if (!px) { CGContextRelease(ctx); return (CGImageRef)CFRetain(src); }
    uint32_t hist[256] = {0};
    double sum = 0;
    size_t n = W * H;
    for (size_t y = 0; y < H; y++) {
        uint8_t *row = px + y * stride;
        for (size_t x = 0; x < W; x++) {
            uint8_t *p = row + x * 4;
            uint8_t v = (uint8_t)(((NSUInteger)p[0] * 77 + (NSUInteger)p[1] * 150
                                  + (NSUInteger)p[2] * 29) >> 8);
            p[0] = p[1] = p[2] = v;      // 原地灰度化，第二遍直接读 p[0]
            hist[v]++; sum += v;
        }
    }
    CGFloat mean = (CGFloat)(sum / (double)n);
    uint8_t lut[256];
    int thr = 128;
    BOOL darkBg = NO;
    if (mode == 1) {
        size_t acc = 0, cutLo = (size_t)(n * 0.02), cutHi = (size_t)(n * 0.98);
        int lo = 0, hi = 255; BOOL gotLo = NO;
        for (int v = 0; v < 256; v++) {
            acc += hist[v];
            if (!gotLo && acc >= cutLo) { lo = v; gotLo = YES; }
            if (acc >= cutHi) { hi = v; break; }
        }
        if (hi <= lo) { lo = 0; hi = 255; }
        double scale = 255.0 / (double)(hi - lo);
        for (int v = 0; v < 256; v++) {
            double t = (v - lo) * scale;
            if (t < 0) t = 0;
            if (t > 255) t = 255;
            if (mean < 100) t = 255.0 * pow(t / 255.0, 0.72);
            lut[v] = (uint8_t)t;
        }
    } else {
        double sumAll = 0;
        for (int v = 0; v < 256; v++) sumAll += (double)v * hist[v];
        double wB = 0, sumB = 0, best = -1;
        for (int v = 0; v < 256; v++) {
            wB += hist[v];
            if (!wB) continue;
            double wF = (double)n - wB;
            if (wF <= 0) break;
            sumB += (double)v * hist[v];
            double mB = sumB / wB, mF = (sumAll - sumB) / wF;
            double between = wB * wF * (mB - mF) * (mB - mF);
            if (between > best) { best = between; thr = v; }
        }
        size_t dark = 0;
        for (int v = 0; v < thr; v++) dark += hist[v];
        darkBg = (dark > n / 2);      // 暗底亮字 → 反色成白底黑字
    }
    for (size_t y = 0; y < H; y++) {
        uint8_t *row = px + y * stride;
        for (size_t x = 0; x < W; x++) {
            uint8_t *p = row + x * 4;
            uint8_t v = p[0], o;
            if (mode == 1) {
                o = lut[v];
            } else {
                uint8_t bw = (v < thr) ? 0 : 255;
                o = darkBg ? (uint8_t)(255 - bw) : bw;
            }
            p[0] = p[1] = p[2] = o;
        }
    }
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

// 上一次成功的档位：自动停止监视器每 1.2s 跑一次 OCR，别每次都从头试满所有档。
// v18：按输入模式分开记 —— 全屏命中的档位不该被拿到裁剪输入上复用（真机证明两者表现相反）。
static NSMutableDictionary<NSString *, NSString *> *ACPreferredModes(void) {
    static NSMutableDictionary *d = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ d = [NSMutableDictionary dictionary]; });
    return d;
}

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

// 每次 OCR 分配独立 ID；动作超时只取消「最近一次动作 OCR」，
// 自动停止监视器 / 识字测试的请求 ID 不同，不受取消影响。
static int64_t gACOCRNextID = 0;
static int64_t gACOCRCancelledID = 0;
static int64_t ACOCRNextID(void) { return __sync_add_and_fetch(&gACOCRNextID, 1); }
static BOOL ACOCRIsCancelled(int64_t ocrID) {
    return ocrID == __atomic_load_n(&gACOCRCancelledID, __ATOMIC_RELAXED);
}

#pragma mark - 截图

// UIKit 截图必须在主线程；执行器是后台串行队列，所以这里同步切回主线程
- (UIImage *)screenshot {
    if ([NSThread isMainThread]) return [self screenshotOnMain:NO];
    __block UIImage *result = nil;
    dispatch_sync(dispatch_get_main_queue(), ^{ result = [self screenshotOnMain:NO]; });
    return result;
}

- (UIImage *)freshScreenshot {
    if ([NSThread isMainThread]) return [self screenshotOnMain:YES];
    __block UIImage *result = nil;
    dispatch_sync(dispatch_get_main_queue(), ^{ result = [self screenshotOnMain:YES]; });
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

- (UIImage *)screenshotOnMain:(BOOL)fresh {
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
            else [w drawViewHierarchyInRect:w.bounds afterScreenUpdates:fresh];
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
    // Quartz CGBitmapContext 是 y 向上：CGContextDrawImage 把图像底边放在 rect.origin.y。
    // 因此要读屏幕自上而下第 y*scale 行，必须传 py = H - 1 - y*scale（与原版「执行取色:」完全一致）。
    // 之前漏了这个翻转，取色/识色一直在读关于水平中线对称的另一处像素。
    int px = (int)round(point.x * scale);
    int py = (int)round((CGFloat)CGImageGetHeight(cg) - 1.0 - point.y * scale);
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

// 真正按「命中关键词」计数，而不是「认到任意中文行」：
// 旧逻辑认到无关中文就提前停，目标词恰好在后续档位/输入里时会被截断。
static NSUInteger ACMatchedLineCount(NSArray<VNRecognizedTextObservation *> *obs,
                                     NSArray<NSString *> *texts) {
    if (!obs.count) return 0;
    NSUInteger n = 0;
    for (VNRecognizedTextObservation *o in obs) {
        NSArray<VNRecognizedText *> *c = [o topCandidates:1];
        if (!c.count) continue;
        NSString *line = c[0].string;
        if (!line.length) continue;
        BOOL matched = texts.count == 0;
        for (NSString *raw in texts) {
            for (NSString *k in ACExpandKeyword([raw description])) {
                if (ACKeywordMatchesLine(k, line)) { matched = YES; break; }
            }
            if (matched) break;
        }
        if (matched) n++;
    }
    return n;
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

// ===== v4 关键修复：对标原版「老贝贝连点器5.0」的 Vision 配置 =====
// 逆向原版 dylib 反汇编发现它的 OCR 核心函数用了三个我们此前完全没用的 API：
//   1) setRevision:        按系统版本动态选（iOS16+→3 / iOS14+→2 / else→1）
//   2) setCustomWords:     把用户识别文本喂给 Vision 当提示词（中文识别的关键！）
//   3) setAutomaticallyDetectsLanguage:
// 其中 customWords 是杀手锏：深底灰字/艺术字盲认会变成 Dfr23% 乱码，
// 但把「免费听/解锁第/畅听」作为提示词喂进去，引擎会优先往这些词解码。
//
// 用 KVC(setValue:forKey:) + @try 设置这三个属性，而不是直接引用属性/类方法：
// skill 已记录 supportedRecognitionLanguages... 系列跨 SDK 签名不稳定会导致 CI
// 报 no known class method；KVC 编译期零符号依赖，运行时不支持也有 @try 兜底。

// 从识别关键词里提取「连续中文片段」作为 customWords。
// 通配符 * 和 {1-30} 不能直接喂，拆成纯中文片段；如「解锁第*天畅听」→「解锁第」「天畅听」。
static NSArray<NSString *> *ACCustomWordsFromKeywords(NSArray<NSString *> *texts) {
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    void (^addWord)(NSString *) = ^(NSString *w) {
        if (w.length >= 2 && ![seen containsObject:w]) { [seen addObject:w]; [out addObject:w]; }
    };
    for (NSString *raw in texts) {
        NSString *s = [raw description] ?: @"";
        // 展开 {1-30} 后把「汉字+数字」整词也喂给 Vision（如「免费听25天」），
        // 只拆纯汉字片段会丢掉天数信息，提示词增益受限。
        for (NSString *expanded in ACExpandKeyword(s)) {
            NSUInteger i = 0, len = expanded.length;
            while (i < len) {
                unichar c = [expanded characterAtIndex:i];
                BOOL isCJK = (c >= 0x3400 && c <= 0x9FFF);
                BOOL isDigit = (c >= '0' && c <= '9');
                if (isCJK || isDigit) {
                    NSUInteger j = i;
                    NSMutableString *seg = [NSMutableString string];
                    BOOL hasCJK = NO;
                    while (j < len) {
                        unichar d = [expanded characterAtIndex:j];
                        BOOL dCJK = (d >= 0x3400 && d <= 0x9FFF);
                        BOOL dDigit = (d >= '0' && d <= '9');
                        if (!dCJK && !dDigit) break;
                        if (dCJK) hasCJK = YES;
                        [seg appendFormat:@"%C", d];
                        j++;
                    }
                    if (hasCJK) addWord(seg);
                    i = j;
                } else {
                    i++;
                }
            }
        }
    }
    return out;
}

// 按系统版本选 Vision revision，对齐原版。用 @available 而非符号常量，跨 SDK 编译安全。
static NSInteger ACVisionRevision(void) {
    if (@available(iOS 16.0, *)) return 3;
    if (@available(iOS 14.0, *)) return 2;
    return 1;
}

// ===== v5 关键修复：查询「当前 revision + 档位」真正支持的语言，避免非法组合导致请求失败 =====
// 逆向原版 OCR 配置函数（0x34be4）发现：它在设 recognitionLanguages 之前，先调用
// VNRecognizeTextRequest.supportedRecognitionLanguagesAndReturnError:（iOS15+）或
// supportedRecognitionLanguagesForTextRecognitionLevel:revision:error:（iOS14-），
// 拿系统返回的支持语言列表，与我们候选(zh-Hans/zh-Hant/en-US/en)取交集后再设。
//
// v4 的教训：真机诊断显示 revision 3 + 硬设 zh-Hans + Accurate 档「失败 0 行」
// —— 不是认出乱码，而是 performRequests 直接失败。极可能是这台设备的 revision 3
// Accurate 不支持纯 zh-Hans 这一种语言（系统要求 zh-Hans 必须与其它语言搭配，
// 或该 revision 下 zh-Hans 不在支持列表）。原版用系统返回的语言就避开了这个坑。
//
// 用 NSInvocation 动态调用，而不是直接写 [VNRecognizeTextRequest supported...]：
// skill 记录过该方法签名跨 Xcode SDK 不一致（有的带 revision: 参数），直接引用会在 CI
// 上报 no known class method。动态调用编译期零符号依赖，运行时按实例/类方法分别选。
//
// 原版真实调用（反汇编 0x34cd0 / 0x34d2c）：
//   iOS15+ → 实例方法 -supportedRecognitionLanguagesAndReturnError:（在已配好 revision+
//            level 的 request 实例上调用，返回"该配置"下支持的语言，最精确）
//   iOS14- → 类方法 +supportedRecognitionLanguagesForTextRecognitionLevel:revision:error:
static NSArray<NSString *> *ACSupportedOCRLanguages(VNRecognizeTextRequest *request,
                                                    NSInteger revision, BOOL accurate) {
    NSArray *result = nil;
    @try {
        // 优先：实例方法（iOS15+，基于实例当前 revision+level）
        SEL instSel = NSSelectorFromString(@"supportedRecognitionLanguagesAndReturnError:");
        if ([request respondsToSelector:instSel]) {
            NSMethodSignature *sig = [request methodSignatureForSelector:instSel];
            if (sig && sig.numberOfArguments >= 3) {
                NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
                [inv setSelector:instSel];
                [inv setTarget:request];
                __autoreleasing NSError *err = nil;
                NSError *__autoreleasing *errPtr = &err;
                [inv setArgument:&errPtr atIndex:2];
                [inv invoke];
                __unsafe_unretained id tmp = nil;
                [inv getReturnValue:&tmp];
                if ([tmp isKindOfClass:[NSArray class]]) result = tmp;
            }
        }
        // 兜底：类方法（iOS14- 或实例方法不可用时）
        if (!result.count) {
            Class reqCls = [VNRecognizeTextRequest class];
            SEL clsSel = NSSelectorFromString(@"supportedRecognitionLanguagesForTextRecognitionLevel:revision:error:");
            if ([reqCls respondsToSelector:clsSel]) {
                NSMethodSignature *sig = [reqCls methodSignatureForSelector:clsSel];
                if (sig && sig.numberOfArguments >= 5) {
                    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
                    [inv setSelector:clsSel];
                    [inv setTarget:reqCls];
                    NSUInteger lvl = accurate ? VNRequestTextRecognitionLevelAccurate
                                              : VNRequestTextRecognitionLevelFast;
                    NSUInteger rev = (NSUInteger)revision;
                    [inv setArgument:&lvl atIndex:2];
                    [inv setArgument:&rev atIndex:3];
                    __autoreleasing NSError *err = nil;
                    NSError *__autoreleasing *errPtr = &err;
                    [inv setArgument:&errPtr atIndex:4];
                    [inv invoke];
                    __unsafe_unretained id tmp = nil;
                    [inv getReturnValue:&tmp];
                    if ([tmp isKindOfClass:[NSArray class]]) result = tmp;
                }
            }
        }
    } @catch (NSException *e) {
        ACLog(@"查询系统支持的 OCR 语言失败: %@", e.reason);
    }
    return result;
}

// 用候选语言(zh-Hans/zh-Hant/en-US/en)与系统支持列表取交集；
// 系统查询失败时返回 nil，调用方退回不硬设语言（用系统默认），而不是冒险硬设。
static NSArray<NSString *> *ACSupportedLanguagesIntersection(NSArray<NSString *> *supported,
                                                            NSInteger langMode) {
    if (!supported.count) return nil;
    NSArray *candidates;
    if (langMode == 2)      candidates = @[@"zh-Hans", @"zh-Hant"];
    else if (langMode == 1) candidates = @[@"zh-Hans", @"en-US"];
    else                    candidates = @[@"zh-Hans", @"en-US", @"zh-Hant", @"en"];
    NSMutableArray *inter = [NSMutableArray array];
    for (NSString *c in candidates) {
        if ([supported containsObject:c]) [inter addObject:c];
    }
    return inter.count ? inter : nil;
}

// langMode: 0=系统默认语言 1=简体中文+英文 2=只给简体中文（不让英文模型抢）
// 个别系统版本不认这组语言时 setter 会抛异常，捕获后保持默认语言，由后续档兜底。
// 注：不调用 supportedRecognitionLanguages... 系列类方法 —— 不同 Xcode SDK 里
// 该方法签名带不带 revision: 不一样，直接引用会在 CI 上报 no known class method。
static VNRecognizeTextRequest *ACMakeOCRRequest(BOOL accurate, BOOL correction,
                                                NSInteger langMode, BOOL smallText,
                                                NSArray<NSString *> *customWords) {
    VNRecognizeTextRequest *r = [[VNRecognizeTextRequest alloc] init];
    r.recognitionLevel = accurate ? VNRequestTextRecognitionLevelAccurate
                                  : VNRequestTextRecognitionLevelFast;
    r.usesLanguageCorrection = correction;
    // v5：revision 必须在查询支持语言之前设好（查询结果依赖 revision）
    NSInteger rev = ACVisionRevision();
    @try { [r setValue:@(rev) forKey:@"revision"]; }
    @catch (NSException *e) { ACLog(@"设置 OCR revision 失败: %@", e.reason); }
    // v5：先查当前 revision+档位支持的语言，取交集后再设，避免非法组合让请求直接失败。
    // 这是原版能认中文、我们 v4「精确档全失败」的关键差异。
    if (langMode > 0) {
        NSArray *supported = ACSupportedOCRLanguages(r, rev, accurate);
        NSArray *useLangs = ACSupportedLanguagesIntersection(supported, langMode);
        if (useLangs.count) {
            @try {
                r.recognitionLanguages = useLangs;
            } @catch (NSException *e) {
                ACLog(@"设置 OCR 语言(交集)失败，退回系统默认: %@", e.reason);
            }
        } else {
            // 查询失败或交集为空：绝不硬设 zh-Hans（v4 就是硬设导致精确档全失败），
            // 让系统用默认语言，交给别的档位兜底。
            ACLog(@"OCR 语言交集为空(supported=%@)，本档不硬设语言", supported);
        }
    }
    if (smallText) {
        @try { r.minimumTextHeight = 0.01f; }   // 小字（如「免费听30天」）更容易被检出
        @catch (NSException *e) { ACLog(@"设置最小字高失败: %@", e.reason); }
    }
    // v4：customWords 提示词（原版能认中文的关键，iOS 16+）
    // 注意：@available 必须单独作 if 条件，不能与 && 混用（CI -Werror 会报
    // unsupported-availability-guard）。
    if (@available(iOS 16.0, *)) {
        if (customWords.count) {
            @try { [r setValue:customWords forKey:@"customWords"]; }
            @catch (NSException *e) { ACLog(@"设置 customWords 失败: %@", e.reason); }
        }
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
               actionOCR:(BOOL)actionOCR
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
    // 宽高在主线程先取好：OCR 在串行队列异步执行，别在 block 里再碰 shot.CGImage
    size_t rawW = CGImageGetWidth(rawCG), rawH = CGImageGetHeight(rawCG);
    CGRect fullPt = CGRectMake(0, 0, shot.size.width, shot.size.height);
    CGRect cropPt = fullPt;
    CGImageRef cropRaw = ACCropCGImage(rawCG, shot.size, regions, &cropPt);
    BOOL cropped = (cropRaw != NULL);
    if (!cropped) cropPt = fullPt;

    BOOL needChinese = NO;
    for (NSString *raw in texts) {
        if (ACContainsChinese([raw description])) { needChinese = YES; break; }
    }
    // v18 真机 A/B：同一台设备、同一个 dylib，米家 App 走「全屏输入」时
    // 精确+纯中文认出 16 行 / 中文 12 行；另一个 App 一旦框了 149×46pt 小区域，
    // 精确档全部 NN 失败、快速档只认出 1 行 ASCII 乱码。
    // 所以框选区只作为第一尝试，必须同时准备全屏输入做兜底，不能只剩一份输入。
    // 中文场景直接用原始全分辨率（v7 已证 1600 上限会把小字缩糊 43%）；
    // 英文/自动停止监视器仍用 1600 上限降开销。注意下面统一 CGImageRelease(inFull)，
    // 因此原始 CGImage 必须 CFRetain 配对。
    CGImageRef inFull = needChinese ? (CGImageRef)CFRetain(rawCG)
                                    : ACPreparedCGImage(rawCG, NO);
    CGImageRef inCrop = cropped ? ACPreparedCGImage(cropRaw, YES) : NULL;
    if (cropRaw) CGImageRelease(cropRaw);
    if (!inFull) inFull = (CGImageRef)CFRetain(rawCG);

    // v19 修复：中文关键词场景无条件生成增强图 + 二值图。
    // 旧逻辑只在「平均亮度<100」时生成，但深底灰字（如汽水音乐播放页的
    // 「免费听23天」）会被亮的专辑封面把整体亮度拉到 >100，导致增强图根本
    // 没生成 —— 灰字与深底对比度不足，Vision 把中文认成 Dfr/t1f 拉丁乱码。
    // Otsu 二值图能把「深底灰字」变成「白底黑字」，正是这类场景的解法。
    // 增强图只是额外输入、不改变原有档位与选优逻辑；英文关键词仍保留旧的
    // 「仅暗画面生成」策略，避免自动停止监视器每 1.2s 白跑两次逐像素处理。
    CGFloat meanLuma = ACMeanLuma(inFull);
    CGImageRef inEnh = NULL, inBin = NULL;
    if (meanLuma < 100 || needChinese) {
        inEnh = ACEnhancedCGImage(inFull, 1);
        inBin = ACEnhancedCGImage(inFull, 2);
    }
    // 元信息只存整数索引，CGImageRef 由 block 内按索引取局部变量，避免 CF 指针装箱的 ARC 桥接问题
    NSMutableArray<NSDictionary *> *inputs = [NSMutableArray array];
    if (inCrop) [inputs addObject:@{@"idx":@0, @"tag":@"裁剪",     @"key":@"crop", @"crop":@YES}];
    [inputs addObject:             @{@"idx":@1, @"tag":@"全屏",     @"key":@"full", @"crop":@NO}];
    if (inEnh) [inputs addObject:@{@"idx":@2, @"tag":@"全屏增强", @"key":@"enh",  @"crop":@NO}];
    if (inBin) [inputs addObject:@{@"idx":@3, @"tag":@"全屏二值", @"key":@"bin",  @"crop":@NO}];
    // v6：置信度上限恢复旧版的 0.50（旧版诊断「上限 0.50」且成功命中置信 1.00）。
    double conf = MIN(MAX(minConfidence, 0.0), 0.50);
    // v4：从识别文本提取中文提示词，喂给 Vision customWords（原版核心机制）
    NSArray<NSString *> *customWords = ACCustomWordsFromKeywords(texts);
    int64_t ocrID = ACOCRNextID();
    if (actionOCR) __atomic_store_n(&_lastActionOCRID, ocrID, __ATOMIC_RELAXED);

    dispatch_async(ACOCRQueue(), ^{
        void (^releaseInputs)(void) = ^{
            if (inCrop) CGImageRelease(inCrop);
            if (inEnh) CGImageRelease(inEnh);
            if (inBin) CGImageRelease(inBin);
            CGImageRelease(inFull);
        };
        if (ACOCRIsCancelled(ocrID)) {
            releaseInputs();
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(@[], @[], @"OCR 已取消（动作超时或已停止）");
            });
            return;
        }
        // 精确档「全挂」只是某一次暗色/裁剪输入下的表现，不是设备能力结论（v18 已证伪）。
        // 保留精确优先 / 快速优先两种排序，由动作里的「档位」决定。
        NSArray *fast = @[
            @{@"name":@"快速+纯中文",     @"acc":@NO,  @"corr":@NO,  @"lang":@2, @"small":@YES},
            @{@"name":@"快速+中文",       @"acc":@NO,  @"corr":@NO,  @"lang":@1},
            @{@"name":@"快速+默认语言",   @"acc":@NO,  @"corr":@NO,  @"lang":@0}];
        NSArray *accM = @[
            @{@"name":@"精确+纯中文",     @"acc":@YES, @"corr":@NO,  @"lang":@2, @"small":@YES},
            @{@"name":@"精确+中文",       @"acc":@YES, @"corr":@NO,  @"lang":@1},
            @{@"name":@"精确+中文+校正",  @"acc":@YES, @"corr":@YES, @"lang":@1},
            @{@"name":@"精确+默认语言",   @"acc":@YES, @"corr":@NO,  @"lang":@0}];
        NSMutableDictionary<NSString *, NSString *> *prefs = ACPreferredModes();
        NSArray *(^orderedModes)(NSString *) = ^NSArray *(NSString *key) {
            NSMutableArray *arr = [NSMutableArray arrayWithArray:
                precise ? [accM arrayByAddingObjectsFromArray:fast]
                        : [fast arrayByAddingObjectsFromArray:accM]];
            NSString *pref = prefs[key];
            if (pref.length) {
                NSInteger hit = NSNotFound;
                for (NSInteger i = 0; i < (NSInteger)arr.count; i++) {
                    if ([arr[i][@"name"] isEqualToString:pref]) { hit = i; break; }
                }
                if (hit != NSNotFound && hit > 0) {
                    NSDictionary *m = arr[hit];
                    [arr removeObjectAtIndex:hit];
                    [arr insertObject:m atIndex:0];
                }
            }
            return arr;
        };

        VNRecognizeTextRequest *best = nil;
        NSArray *bestResults = nil;
        NSString *bestName = nil;
        NSInteger bestScore = -1;
        NSUInteger bestZh = 0;
        CGImageRef bestCG = inFull;
        CGRect bestPt = fullPt;
        BOOL bestIsCrop = NO;
        NSMutableArray<NSString *> *trace = [NSMutableArray array];
        NSString *firstErr = nil;
        BOOL ranFull = NO;
        NSMutableArray<NSString *> *perInput = [NSMutableArray array];

        // ===== v6：恢复旧版已真机验证成功的「经典中文配置」作为首选路径 =====
        // 关键事实（老大 2026-11-23 真机截图）：旧版 AC_NoHooks.dylib 用最朴素的
        // 单 request 配置就能把「免费听25天」认成中文、置信度 1.00，连整屏歌词
        // 「伤得我伤得你 没法相容」都认得出。配置是：中文→Accurate 档、
        // usesLanguageCorrection=YES、recognitionLanguages=@[zh-Hans,en-US]、
        // 直接对全屏原图识别、失败回退系统默认语言。
        // v15~v5 的「多档扫描 + revision + 查询支持语言 + 增强图」反而把这条
        // 能用的路径弄丢了（诊断显示快速档乱码、精确档全失败）。
        // 所以这里原样复现旧版配置先跑一次；认到中文就直接用，不再走后面的
        // 复杂档位。这是有真机成功证据的路径，优先级最高。
        BOOL classicOK = NO;
        BOOL cancelled = NO;
        if (needChinese) {
            if (ACOCRIsCancelled(ocrID)) { cancelled = YES; }
            if (!cancelled) {
                VNRecognizeTextRequest *cls = [self ac_textRequestForKeywords:texts
                                                                      precise:YES];
                if (@available(iOS 16.0, *)) {
                    if (customWords.count) {
                        @try { [cls setValue:customWords forKey:@"customWords"]; }
                        @catch (NSException *e) { ACLog(@"经典路径设置 customWords 失败: %@", e.reason); }
                    }
                }
                // v6.1 关键：经典路径必须用原始全分辨率 CGImage（rawCG，1290×2796），
                // 绝不能用 1600 上限的缩图，小字「免费听25天」会被降采样糊成 Dfr25% 乱码。
                CGImageRef classicCG = rawCG;
                VNImageRequestHandler *hcls = [[VNImageRequestHandler alloc]
                    initWithCGImage:classicCG options:@{}];
                NSError *ecls = nil;
                BOOL okCls = [hcls performRequests:@[cls] error:&ecls];
                NSArray *resCls = okCls ? (cls.results ?: @[]) : @[];
                NSUInteger zhCls = resCls.count ? ACChineseLineCount(resCls) : 0;
                NSUInteger hitCls = resCls.count ? ACMatchedLineCount(resCls, texts) : 0;
                // 显式语言配置失败时，复刻旧版 fallback：去掉语言、保留档位再试一次
                if (!okCls) {
                VNRecognizeTextRequest *fb = [[VNRecognizeTextRequest alloc] init];
                fb.recognitionLevel = cls.recognitionLevel;
                fb.usesLanguageCorrection = cls.usesLanguageCorrection;
                if (@available(iOS 16.0, *)) {
                    if (customWords.count) {
                        @try { [fb setValue:customWords forKey:@"customWords"]; }
                        @catch (NSException *e) { ACLog(@"经典兜底设置 customWords 失败: %@", e.reason); }
                    }
                }
                VNImageRequestHandler *h2 = [[VNImageRequestHandler alloc]
                        initWithCGImage:classicCG options:@{}];
                    ecls = nil;
                    if ([h2 performRequests:@[fb] error:&ecls]) {
                        cls = fb;
                        resCls = cls.results ?: @[];
                        zhCls = resCls.count ? ACChineseLineCount(resCls) : 0;
                        hitCls = resCls.count ? ACMatchedLineCount(resCls, texts) : 0;
                        okCls = YES;
                    }
                }
                [trace addObject:[NSString stringWithFormat:
                    @"经典中文(Accurate+校正+zh-Hans/en-US):%@%lu行/中文%lu/命中%lu%@",
                    okCls ? @"OK " : @"失败 ", (unsigned long)resCls.count,
                    (unsigned long)zhCls, (unsigned long)hitCls,
                    (!okCls && ecls.localizedDescription) ?
                        [NSString stringWithFormat:@"(错误:%@)", ecls.localizedDescription] : @""]];
                // 只有真正命中关键词才提前采用；认到无关中文行仍继续跑其它档位/输入
                NSInteger clsScore = (NSInteger)(hitCls * 10000 + zhCls * 100 + resCls.count);
                if (clsScore > bestScore) {
                    best = cls; bestResults = resCls; bestName = @"经典中文";
                    bestScore = clsScore;
                    bestZh = zhCls; bestCG = classicCG; bestPt = fullPt; bestIsCrop = NO;
                }
                if (hitCls > 0) {
                    prefs[@"full"] = @"经典中文";
                    classicOK = YES;
                    [perInput addObject:[NSString stringWithFormat:
                        @"全屏 中文%lu/共%lu行/命中%lu(经典)",
                        (unsigned long)zhCls, (unsigned long)resCls.count, (unsigned long)hitCls]];
                }
            }
        }

        // 输入顺序：框选裁剪 → 全屏 → 全屏增强 → 全屏二值。
        // 判据是「命中关键词」而不是「认到任意中文行」；命中即停，
        // 全部未命中则跑完所有输入，按「命中数×10000 + 中文行数×100 + 总行数」选最优供诊断。
        BOOL stopped = classicOK;
        for (NSDictionary *in in inputs) {
            if (stopped || cancelled) break;
            NSInteger ii = [in[@"idx"] integerValue];
            CGImageRef cur = (ii == 0) ? inCrop : (ii == 1) ? inFull : (ii == 2) ? inEnh : inBin;
            CGRect curPt = (ii == 0) ? cropPt : fullPt;
            NSString *tag = in[@"tag"], *key = in[@"key"];
            BOOL isCrop = [in[@"crop"] boolValue];
            if (!isCrop) ranFull = YES;
            NSUInteger inBestZh = 0, inBestLines = 0;
            for (NSDictionary *m in orderedModes(key)) {
                if (ACOCRIsCancelled(ocrID)) { cancelled = YES; break; }
                VNRecognizeTextRequest *r = ACMakeOCRRequest([m[@"acc"] boolValue],
                                                            [m[@"corr"] boolValue],
                                                            [m[@"lang"] integerValue],
                                                            [m[@"small"] boolValue],
                                                            customWords);
                VNImageRequestHandler *h = [[VNImageRequestHandler alloc]
                    initWithCGImage:cur options:@{}];
                NSError *e = nil;
                BOOL ok = [h performRequests:@[r] error:&e];
                NSArray *res = ok ? (r.results ?: @[]) : @[];
                NSUInteger zh = res.count ? ACChineseLineCount(res) : 0;
                NSUInteger hit = res.count ? ACMatchedLineCount(res, texts) : 0;
                [trace addObject:[NSString stringWithFormat:@"%@/%@:%@%lu行/中文%lu/命中%lu",
                    tag, m[@"name"], ok ? @"OK " : @"失败 ",
                    (unsigned long)res.count, (unsigned long)zh, (unsigned long)hit]];
                if (!ok) {
                    if (!firstErr) firstErr = e.localizedDescription ?: @"未知错误";
                    continue;
                }
                NSInteger score = (NSInteger)(hit * 10000 + zh * 100 + res.count);
                if (score > bestScore) {
                    bestScore = score; best = r; bestResults = res;
                    bestName = m[@"name"]; bestZh = zh;
                    bestCG = cur; bestPt = curPt; bestIsCrop = isCrop;
                }
                if (zh > inBestZh || (zh == inBestZh && res.count > inBestLines)) {
                    inBestZh = zh; inBestLines = res.count;
                }
                // 命中关键词才停；否则继续下一档、下一份输入
                if (hit > 0) {
                    prefs[key] = m[@"name"];
                    stopped = YES;
                    break;
                }
            }
            [perInput addObject:[NSString stringWithFormat:@"%@ 中文%lu/共%lu行",
                tag, (unsigned long)inBestZh, (unsigned long)inBestLines]];
        }
        if (cancelled) {
            releaseInputs();
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(@[], @[], @"OCR 已取消（动作超时或已停止）");
            });
            return;
        }

        NSString *inputDesc = bestIsCrop
            ? [NSString stringWithFormat:@"框选区(%.0f,%.0f %.0f×%.0f pt) 裁剪放大",
               bestPt.origin.x, bestPt.origin.y, bestPt.size.width, bestPt.size.height]
            : @"全屏";
        NSMutableString *diag = [NSMutableString stringWithFormat:
            @"OCR 档位：%@ · 输入：%@ · 逐档：%@",
            best ? (bestName ?: @"有结果") : @"全部失败",
            inputDesc, [trace componentsJoinedByString:@" / "]];
        if (cropped) {
            [diag appendString:ranFull
                ? (bestIsCrop ? @" · 已加跑全屏兜底，仍以框选裁剪结果最优"
                              : @" · 兜底生效（结果来自全屏类输入）")
                : @" · 框选裁剪首轮即命中，未跑全屏"];
        }
        [diag appendFormat:@" · 亮度均值 %.0f", meanLuma];
        [diag appendFormat:@" · v6 经典中文路径%@", classicOK ? @"命中(已采用)" : @"未命中(走多档兜底)"];
        if (inEnh) [diag appendString:@" · 已生成暗画面增强 / 二值图"];
        [diag appendFormat:@" · 各输入：%@", [perInput componentsJoinedByString:@" / "]];
        if (needChinese && best && bestZh == 0) {
            // v17 曾写成「本机中文 OCR 模型不可用」，v18 被另一 App 的全屏识别结果证伪，
            // 不再把单画面失败泛化成设备能力结论。
            [diag appendString:
                @" · 结论：本次画面没认出中文行，不等于系统模型不可用。建议清空识别区域改全屏、避开暗色/艺术字页面，或用编辑里「框选文字图案」改走图案匹配"];
        }

        NSMutableArray<ACHit *> *hitsAll = [NSMutableArray array];
        NSMutableArray<ACHit *> *hitsInRegion = [NSMutableArray array];
        NSMutableArray<NSString *> *lines = [NSMutableArray array];
        CGFloat sx = bestPt.size.width, sy = bestPt.size.height;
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
            CGRect r = CGRectMake(bestPt.origin.x + bb.origin.x * sx,
                                  bestPt.origin.y + (1.0 - bb.origin.y - bb.size.height) * sy,
                                  bb.size.width * sx, bb.size.height * sy);
            ACHit *hit = [[ACHit alloc] init];
            hit.rect = r;
            hit.center = CGPointMake(CGRectGetMidX(r), CGRectGetMidY(r));
            hit.score = score;
            hit.text = line;
            [hitsAll addObject:hit];
            if (regions.count) {
                for (NSValue *v in regions) {
                    if (CGRectIntersectsRect(v.CGRectValue, r)) { [hitsInRegion addObject:hit]; break; }
                }
            }
        }
        // 真机常见：用户框的 149×46pt 小区域其实没框住目标文字。
        // 走到全屏兜底且框选区内零命中时，允许全屏命中，否则「认到了也点不了」。
        BOOL regionFilterSkipped = NO;
        NSArray<ACHit *> *hits;
        if (regions.count && !bestIsCrop && hitsInRegion.count == 0 && hitsAll.count) {
            hits = hitsAll;
            regionFilterSkipped = YES;
        } else {
            hits = regions.count ? hitsInRegion : hitsAll;
        }
        if (regionFilterSkipped)
            [diag appendString:@" · 框选区内零命中，已允许全屏命中（区域可能框错，建议清空）"];
        NSString *errText = best ? nil :
            [NSString stringWithFormat:@"OCR 失败：%@（%lu 次尝试均不可用）",
             firstErr ?: @"未知错误", (unsigned long)trace.count];
        NSString *info = [NSString stringWithFormat:
            @"%@ · 屏幕 %lux%lu px · 共认到 %lu 行（中文 %lu 行）",
            diag, (unsigned long)rawW, (unsigned long)rawH,
            (unsigned long)lines.count, (unsigned long)bestZh];
        // 预览图必须是「最终选中」的那份输入，否则用户看的是没起作用的裁剪图
        UIImage *ocrUIImage = [UIImage imageWithCGImage:bestCG];
        UIImage *enhImg = inEnh ? [UIImage imageWithCGImage:inEnh] : nil;
        UIImage *binImg = inBin ? [UIImage imageWithCGImage:inBin] : nil;
        releaseInputs();
        dispatch_async(dispatch_get_main_queue(), ^{
            self.lastOCRInfo = info;
            self.lastOCRImage = ocrUIImage;
            self.lastEnhancedImage = enhImg;
            self.lastBinaryImage = binImg;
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
                   regions:regions actionOCR:NO
                completion:^(NSArray<ACHit *> *hits, NSArray<NSString *> *lines, NSString *err) {
        if (err.length) ACLog(@"%@", err);
        if (completion) completion(hits);
    }];
}

- (void)recognizeTextsForAction:(NSArray<NSString *> *)texts
                        precise:(BOOL)precise
                  minConfidence:(double)minConfidence
                         regions:(NSArray<NSValue *> *)regions
                      completion:(void (^)(NSArray<ACHit *> *hits))completion {
    [self ac_captureAndOCR:texts precise:precise minConfidence:minConfidence
                   regions:regions actionOCR:YES
                completion:^(NSArray<ACHit *> *hits, NSArray<NSString *> *lines, NSString *err) {
        if (err.length) ACLog(@"%@", err);
        if (completion) completion(hits);
    }];
}

- (void)cancelLatestActionOCR {
    int64_t target = __atomic_load_n(&_lastActionOCRID, __ATOMIC_RELAXED);
    if (target > 0) __atomic_store_n(&gACOCRCancelledID, target, __ATOMIC_RELAXED);
}

- (void)diagnoseTexts:(NSArray<NSString *> *)texts
              precise:(BOOL)precise
        minConfidence:(double)minConfidence
              regions:(NSArray<NSValue *> *)regions
           completion:(void (^)(NSArray<ACHit *> *hits,
                                NSArray<NSString *> *lines,
                                NSString *errorText))completion {
    [self ac_captureAndOCR:texts precise:precise minConfidence:minConfidence
                   regions:regions actionOCR:NO completion:completion];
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
