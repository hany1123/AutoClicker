//
//  ACRecognition.h —— 屏幕截图 / 识色 / 识字 / 识图
//  原版用 OpenCV 做模板匹配；这里用 CoreGraphics + Vision 实现同等功能，不引入 4MB 静态库。
//
#import "ACCommon.h"

@interface ACHit : NSObject
@property (nonatomic, assign) CGRect rect;      // 命中区域（屏幕点坐标）
@property (nonatomic, assign) CGPoint center;
@property (nonatomic, assign) double score;     // 置信度 / 相似度
@property (nonatomic, copy)   NSString *text;   // 识字命中时填充
@end

@interface ACRecognition : NSObject

+ (instancetype)shared;

// 截图前会发 kACNotifySettingsChanged? 不，发专用通知让悬浮面板临时隐藏
@property (nonatomic, copy) void (^beforeCapture)(void);
@property (nonatomic, copy) void (^afterCapture)(void);

- (UIImage *)screenshot;
- (UIColor *)colorAtPoint:(CGPoint)point image:(UIImage *)image;
- (uint32_t)rgbAtPoint:(CGPoint)point image:(UIImage *)image;

// 识色：所有颜色点与目标值在容差内命中才算成功
- (NSArray<ACHit *> *)matchColors:(NSArray<NSValue *> *)points
                           values:(NSArray<NSNumber *> *)values
                        tolerance:(NSInteger)tolerance
                            image:(UIImage *)image;

// 识字：Vision OCR
- (void)recognizeTexts:(NSArray<NSString *> *)texts
               precise:(BOOL)precise
                regions:(NSArray<NSValue *> *)regions
             completion:(void (^)(NSArray<ACHit *> *hits))completion;

// 识图：模板匹配（灰度归一化互相关，降采样加速）
- (NSArray<ACHit *> *)matchImages:(NSArray<NSString *> *)imageBase64
                          regions:(NSArray<NSValue *> *)regions
                       similarity:(double)similarity
                            image:(UIImage *)image;

@end
