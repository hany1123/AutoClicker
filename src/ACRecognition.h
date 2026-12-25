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

// 最近一次截图与诊断信息：识字/识图失败时要能分清「截图是黑的」还是「OCR 没认出字」
@property (nonatomic, strong) UIImage *lastCaptureImage;
@property (nonatomic, copy)   NSString *lastCaptureInfo;
// 最近一次 OCR 用的是哪档配置、各档成败：识字失败时靠它区分「请求报错」和「没认出字」
@property (nonatomic, copy)   NSString *lastOCRInfo;
// 真正送给 Vision 的那张图（框选区域裁剪 + 放大后），识字测试里可直接对照
@property (nonatomic, strong) UIImage *lastOCRImage;
// 暗画面自动生成的两张预处理图，识字测试预览里可与原图对照
@property (nonatomic, strong) UIImage *lastEnhancedImage;
@property (nonatomic, strong) UIImage *lastBinaryImage;

- (UIImage *)screenshot;
// 取色专用：强制视图层级先刷新（afterScreenUpdates:YES），避免 afterScreenUpdates:NO 拿到旧帧
- (UIImage *)freshScreenshot;
- (UIColor *)colorAtPoint:(CGPoint)point image:(UIImage *)image;
- (uint32_t)rgbAtPoint:(CGPoint)point image:(UIImage *)image;

// 手机端框选后，把屏幕截图里的这块区域裁成 PNG 并转 base64，直接当识图模板用
- (NSString *)templateBase64ForRect:(CGRect)rect image:(UIImage *)image;

// 识色：所有颜色点与目标值在容差内命中才算成功
- (NSArray<ACHit *> *)matchColors:(NSArray<NSValue *> *)points
                           values:(NSArray<NSNumber *> *)values
                        tolerance:(NSInteger)tolerance
                            image:(UIImage *)image;

// 识字：Vision OCR（不限制置信度，供自动停止监视器用）
- (void)recognizeTexts:(NSArray<NSString *> *)texts
               precise:(BOOL)precise
                regions:(NSArray<NSValue *> *)regions
             completion:(void (^)(NSArray<ACHit *> *hits))completion;

// 识字：带最低置信度阈值（动作编辑里的「相似度/置信度」框）
- (void)recognizeTexts:(NSArray<NSString *> *)texts
               precise:(BOOL)precise
         minConfidence:(double)minConfidence
                regions:(NSArray<NSValue *> *)regions
             completion:(void (^)(NSArray<ACHit *> *hits))completion;

// 执行器识别动作专用：带独立 ID，动作超时时只取消最近一次动作 OCR，
// 不误伤自动停止监视器 / 识字测试发起的请求
- (void)recognizeTextsForAction:(NSArray<NSString *> *)texts
                        precise:(BOOL)precise
                  minConfidence:(double)minConfidence
                         regions:(NSArray<NSValue *> *)regions
                      completion:(void (^)(NSArray<ACHit *> *hits))completion;
- (void)cancelLatestActionOCR;

// 识字测试/诊断：除命中结果外，还把屏幕上 OCR 到的每一行文字原样返回，
// 方便直接看出「到底识别成了什么」，据此调整关键词。
- (void)diagnoseTexts:(NSArray<NSString *> *)texts
              precise:(BOOL)precise
        minConfidence:(double)minConfidence
              regions:(NSArray<NSValue *> *)regions
           completion:(void (^)(NSArray<ACHit *> *hits,
                                NSArray<NSString *> *lines,
                                NSString *errorText))completion;

// 识图：模板匹配（灰度归一化互相关，金字塔降采样加速）
- (NSArray<ACHit *> *)matchImages:(NSArray<NSString *> *)imageBase64
                          regions:(NSArray<NSValue *> *)regions
                       similarity:(double)similarity
                            image:(UIImage *)image;

// 识图测试：同上，但额外回传「全屏最佳相似度」，手机上据此判断阈值该填多少
- (NSArray<ACHit *> *)matchImages:(NSArray<NSString *> *)imageBase64
                          regions:(NSArray<NSValue *> *)regions
                       similarity:(double)similarity
                            image:(UIImage *)image
                     bestScoreOut:(double *)bestScoreOut;

@end
