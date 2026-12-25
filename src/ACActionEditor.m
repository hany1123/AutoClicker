//
//  ACActionEditor.m —— 动作编辑器
//  支持：添加（点击/双击/长按/滑动/等待/识字/录制回放）、编辑参数、
//        屏幕选点、上移/下移、删除、保存为脚本、加载脚本
//  所有控件颜色写死深色（宿主可能是暗色模式）
//
#import "ACActionEditor.h"
#import "ACConfig.h"
#import "ACAction.h"
#import "ACRecorder.h"
#import "ACFloatingPanel.h"
#import "ACRecognition.h"
#import <QuartzCore/QuartzCore.h>
#import <math.h>
#import <stdlib.h>

#define EDText  [UIColor colorWithWhite:0.15 alpha:1]
#define EDMuted [UIColor colorWithWhite:0.45 alpha:1]

// 识图/识色相似度：只接受 0.05~0.99，超范围就回落到默认值，别让 0.85 把匹配卡死
static double ACSim(double v, double def) {
    return (v > 0.05 && v <= 0.99) ? v : def;
}

// 输入框左侧固定标签：有值时 placeholder 会消失，必须给每个框一个看得懂的名字
static NSString *ACShortLabel(NSString *label) {
    if ([label hasPrefix:@"要识别的文字"])        return @"要找的文字";
    if ([label hasPrefix:@"识图成功后"])          return @"识图成功后";
    if ([label hasPrefix:@"精确模式"])            return @"中文精确";
    if ([label hasPrefix:@"相似度"])              return @"相似度";
    if ([label hasPrefix:@"执行次数"])            return @"执行次数";
    if ([label hasPrefix:@"每次动作等待"])        return @"间隔ms";
    if ([label hasPrefix:@"坐标X"])               return @"X";
    if ([label hasPrefix:@"坐标Y"])               return @"Y";
    if ([label hasPrefix:@"按下时长"])            return @"点击按下时长";
    if ([label hasPrefix:@"双击间隔"])            return @"双击间隔";
    if ([label hasPrefix:@"滑动起点X"])           return @"起X";
    if ([label hasPrefix:@"滑动起点Y"])           return @"起Y";
    if ([label hasPrefix:@"滑动终点X"])           return @"终X";
    if ([label hasPrefix:@"滑动终点Y"])           return @"终Y";
    if ([label hasPrefix:@"滑动步数"])            return @"步数";
    if ([label hasPrefix:@"滑动时间"])            return @"滑动时长";
    if ([label hasPrefix:@"等待时长"])            return @"等待ms";
    if ([label hasPrefix:@"识色坐标"])            return @"坐标点";
    if ([label hasPrefix:@"目标颜色"])            return @"颜色值";
    if ([label hasPrefix:@"识别区域"])            return @"识图区域";
    if ([label hasPrefix:@"回放倍数"])            return @"倍数";
    if ([label hasPrefix:@"停止范围"])            return @"停止范围";
    if ([label hasPrefix:@"动作描述"])            return @"描述";
    if ([label hasPrefix:@"等待超时"])            return @"超时ms";
    return [label substringToIndex:MIN(6, label.length)];
}

#pragma mark - 紧凑编辑弹窗（v15：13pt 字 / 30pt 行高，替代系统 UIAlertController 的超长按钮列表）
// 系统 UIAlertController 按钮行高固定 44pt、字号 17pt，识别类动作 10+ 按钮会把弹窗撑满屏，
// 且长列表偶发下方按钮文字延迟绘制（需滚动才出现）。这里用自绘紧凑面板彻底消除。

#define kACEditorBoxTag     77101
#define kACSuccessToggleTag 77102
#define kACSuccessSegNoTag  77103
#define kACSuccessSegYesTag 77104

// 自定义按钮：UIButtonTypeSystem 在 iOS15+ 点击时会画一个悬浮的小圆角高亮块，
// 与整行按钮风格不统一（「取消」尤其明显）；Custom 类型 + 整行背景高亮才干净。
@interface ACBlockButton : UIButton
@property (nonatomic, copy) void (^tapBlock)(void);
@property (nonatomic, strong) UIColor *normalBackgroundColor;
@property (nonatomic, strong) UIColor *highlightBackgroundColor;
@end
@implementation ACBlockButton
- (UIButtonType)buttonType { return UIButtonTypeCustom; }
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        [self addTarget:self action:@selector(acBlockTapped) forControlEvents:UIControlEventTouchUpInside];
        [self addTarget:self action:@selector(acBlockDown) forControlEvents:UIControlEventTouchDown];
        [self addTarget:self action:@selector(acBlockUp)
                forControlEvents:UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    }
    return self;
}
- (void)acBlockTapped {
    [self acBlockUp];
    if (self.tapBlock) self.tapBlock();
}
- (void)acBlockDown {
    if (self.highlightBackgroundColor) self.backgroundColor = self.highlightBackgroundColor;
}
- (void)acBlockUp {
    if (self.normalBackgroundColor) self.backgroundColor = self.normalBackgroundColor;
}
@end

// 「不点击 / 点击」分段开关：必须放在 UITextField 之外（禁用态 UIControl 会吞掉子视图触摸）。
// 自身持有 textField 弱引用并同步其 text，隐藏 tf 文本避免重复显示。
@interface ACSuccessSegmentView : UIView
@property (nonatomic, weak) UITextField *textField;
@property (nonatomic, copy) NSString *value;
- (instancetype)initWithValue:(NSString *)value;
- (void)setValue:(NSString *)value;
@end
@implementation ACSuccessSegmentView
- (instancetype)initWithValue:(NSString *)value {
    if ((self = [super initWithFrame:CGRectMake(0, 0, 140, 26)])) {
        self.tag = kACSuccessToggleTag;
        self.backgroundColor = [UIColor colorWithWhite:0.18 alpha:1];
        self.layer.cornerRadius = 5;
        self.layer.borderColor = [UIColor colorWithWhite:0.34 alpha:1].CGColor;
        self.layer.borderWidth = 0.5;
        self.clipsToBounds = YES;
        self.userInteractionEnabled = YES;
        ACBlockButton *no = [[ACBlockButton alloc] initWithFrame:CGRectZero];
        no.tag = kACSuccessSegNoTag;
        [no setTitle:@"不点击" forState:UIControlStateNormal];
        no.titleLabel.font = [UIFont systemFontOfSize:13];
        no.accessibilityIdentifier = @"LBB5_AC_SUCCESS_NO";
        __weak typeof(self) weak = self;
        no.tapBlock = ^{ [weak setValue:@"不点击"]; };
        [self addSubview:no];
        ACBlockButton *yes = [[ACBlockButton alloc] initWithFrame:CGRectZero];
        yes.tag = kACSuccessSegYesTag;
        [yes setTitle:@"点击" forState:UIControlStateNormal];
        yes.titleLabel.font = [UIFont systemFontOfSize:13];
        yes.accessibilityIdentifier = @"LBB5_AC_SUCCESS_YES";
        yes.tapBlock = ^{ [weak setValue:@"点击"]; };
        [self addSubview:yes];
        [self setValue:value];
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = CGRectGetWidth(self.bounds), h = CGRectGetHeight(self.bounds);
    UIButton *no  = [self viewWithTag:kACSuccessSegNoTag];
    UIButton *yes = [self viewWithTag:kACSuccessSegYesTag];
    CGFloat half = (w - 2.0) / 2.0;
    no.frame  = CGRectMake(1.0, 1.0, half, h - 2.0);
    yes.frame = CGRectMake(1.0 + half, 1.0, half, h - 2.0);
}
- (void)setValue:(NSString *)value {
    _value = [value isEqualToString:@"点击"] ? @"点击" : @"不点击";
    UIButton *no  = [self viewWithTag:kACSuccessSegNoTag];
    UIButton *yes = [self viewWithTag:kACSuccessSegYesTag];
    BOOL on = [_value isEqualToString:@"点击"];
    no.backgroundColor  = on ? [UIColor clearColor] : [UIColor colorWithWhite:0.86 alpha:1];
    yes.backgroundColor = on ? [UIColor colorWithWhite:0.86 alpha:1] : [UIColor clearColor];
    [no setTitleColor:on ? [UIColor whiteColor] : ACInk forState:UIControlStateNormal];
    [yes setTitleColor:on ? ACInk : [UIColor whiteColor] forState:UIControlStateNormal];
    no.titleLabel.font  = on ? [UIFont systemFontOfSize:13] : [UIFont boldSystemFontOfSize:13];
    yes.titleLabel.font = on ? [UIFont boldSystemFontOfSize:13] : [UIFont systemFontOfSize:13];
    self.textField.text = _value;   // 同步唯一数据源，保存链路零改动
}
@end

@interface ACCompactAction : NSObject
@property (nonatomic, copy) NSString *title;
@property (nonatomic, assign) UIAlertActionStyle style;
@property (nonatomic, copy) void (^handler)(ACCompactAction *a);
+ (instancetype)actionWithTitle:(NSString *)title style:(UIAlertActionStyle)style
                        handler:(void (^)(ACCompactAction *a))handler;
@end
@implementation ACCompactAction
+ (instancetype)actionWithTitle:(NSString *)title style:(UIAlertActionStyle)style
                        handler:(void (^)(ACCompactAction *a))handler {
    ACCompactAction *o = [[self alloc] init];
    o.title = title; o.style = style; o.handler = handler;
    return o;
}
@end

@interface ACCompactAlert : NSObject
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *message;
@property (nonatomic, assign) CGFloat tagWidth;          // v19：按实际字段标签宽度动态计算
@property (nonatomic, strong) NSMutableArray<UITextField *> *textFields;
@property (nonatomic, strong) NSMutableArray<ACCompactAction *> *actions;
@property (nonatomic, strong) ACSuccessSegmentView *successSegment;   // 叠在输入框之外，独立接收触摸
@property (nonatomic, assign) NSInteger successSegmentIndex;
+ (instancetype)alertControllerWithTitle:(NSString *)title message:(NSString *)message
                          preferredStyle:(UIAlertControllerStyle)style;
- (void)addTextFieldWithConfigurationHandler:(void (^)(UITextField *tf))handler;
- (void)addAction:(ACCompactAction *)action;
- (void)presentFromWindow:(UIWindow *)host completion:(void (^)(void))completion;
- (void)dismissViewControllerAnimated:(BOOL)animated completion:(void (^)(void))completion;
@end

@interface ACCompactKeyWindow : UIWindow
@end
@implementation ACCompactKeyWindow
- (BOOL)canBecomeKeyWindow { return YES; }
@end

static ACCompactAlert *gACPresentedCompactAlert = nil;   // 展示期间强引用，防止局部对象释放后窗口消失
@implementation ACCompactAlert {
    UIWindow *_win;
}
+ (instancetype)alertControllerWithTitle:(NSString *)title message:(NSString *)message
                          preferredStyle:(UIAlertControllerStyle)style {
    ACCompactAlert *o = [[self alloc] init];
    o.title = title; o.message = message;
    o.tagWidth = 64.0;
    o.textFields = [NSMutableArray array];
    o.actions = [NSMutableArray array];
    return o;
}
- (void)addTextFieldWithConfigurationHandler:(void (^)(UITextField *tf))handler {
    UITextField *tf = [[UITextField alloc] initWithFrame:CGRectMake(0, 0, 260, 28)];
    tf.borderStyle = UITextBorderStyleNone;
    tf.backgroundColor = [UIColor clearColor];
    tf.textColor = [UIColor colorWithWhite:0.13 alpha:1];
    tf.font = [UIFont systemFontOfSize:12];
    if (handler) handler(tf);
    [self.textFields addObject:tf];
}
- (void)addAction:(ACCompactAction *)action {
    if (action) [self.actions addObject:action];
}
- (void)presentFromWindow:(UIWindow *)host completion:(void (^)(void))completion {
    CGRect b = [UIScreen mainScreen].bounds;
    // v19：字段标签变长时弹窗同步加宽，保证右侧值输入框始终有 ≥150pt，不再挤压
    CGFloat tagW = self.tagWidth > 0 ? self.tagWidth : 64.0;
    CGFloat titleNeed = 0;
    UIFont *btnFont = [UIFont systemFontOfSize:13];
    for (ACCompactAction *act in self.actions) {
        NSString *t = act.title ?: @"";
        CGFloat tw = [t boundingRectWithSize:CGSizeMake(1000, 30)
                                     options:NSStringDrawingUsesLineFragmentOrigin
                                  attributes:@{NSFontAttributeName: btnFont} context:nil].size.width;
        titleNeed = MAX(titleNeed, ceil(tw) + 28.0);
    }
    CGFloat cw = MIN(b.size.width - 24.0, MAX(256.0, MAX(titleNeed, tagW + 150.0 + 20.0)));
    CGFloat fieldRow = 32.0, btnRow = 32.0;
    CGFloat needH = 38.0 + self.textFields.count * fieldRow + self.actions.count * btnRow + 12.0;
    CGFloat ch = MIN(b.size.height - 70.0, needH);
    ACCompactKeyWindow *w = [[ACCompactKeyWindow alloc] initWithFrame:b];
    w.windowLevel = UIWindowLevelAlert + 70;
    w.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.35];
    w.rootViewController = [[UIViewController alloc] init];
    w.rootViewController.view.backgroundColor = [UIColor clearColor];
    w.hidden = NO;
    w.accessibilityIdentifier = @"LBB5_AC_WINDOW";
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) { w.windowScene = (UIWindowScene *)scene; break; }
        }
    }
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake((b.size.width - cw) / 2,
                                                            (b.size.height - ch) / 2, cw, ch)];
    card.backgroundColor = [UIColor colorWithWhite:0.22 alpha:0.97];
    card.layer.cornerRadius = 12;
    card.clipsToBounds = YES;
    [w addSubview:card];
    _win = w;

    UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:CGRectMake(0, 0, cw, ch)];
    [card addSubview:scroll];
    gACPresentedCompactAlert = self;
    CGFloat y = 6;
    UILabel *head = [[UILabel alloc] initWithFrame:CGRectMake(12, y, cw - 24, 26)];
    head.text = self.title ?: @"";
    head.textColor = [UIColor whiteColor];
    head.font = [UIFont boldSystemFontOfSize:14];
    head.textAlignment = NSTextAlignmentCenter;
    [scroll addSubview:head];
    y += 32;
    if (self.message.length) {
        UILabel *msg = [[UILabel alloc] initWithFrame:CGRectMake(12, y, cw - 24, 20)];
        msg.text = self.message;
        msg.textColor = [UIColor colorWithWhite:0.78 alpha:1];
        msg.font = [UIFont systemFontOfSize:11];
        msg.textAlignment = NSTextAlignmentCenter;
        [scroll addSubview:msg];
        y += 24;
    }
    for (UITextField *tf in self.textFields) {
        tf.frame = CGRectMake(10, y, cw - 20, 28);
        [scroll addSubview:tf];
        y += fieldRow;
    }
    for (ACCompactAction *act in self.actions) {
        ACBlockButton *btn = [[ACBlockButton alloc] initWithFrame:CGRectZero];
        btn.frame = CGRectMake(0, y, cw, btnRow - 2);
        [btn setTitle:act.title ?: @"" forState:UIControlStateNormal];
        btn.titleLabel.font = [UIFont systemFontOfSize:13];
        btn.contentHorizontalAlignment = UIControlContentHorizontalAlignmentCenter;
        UIColor *tc = [UIColor whiteColor];
        if (act.style == UIAlertActionStyleDestructive)
            tc = [UIColor colorWithRed:1.0 green:0.34 blue:0.32 alpha:1];
        else if (act.style == UIAlertActionStyleCancel)
            tc = [UIColor colorWithWhite:0.78 alpha:1];
        [btn setTitleColor:tc forState:UIControlStateNormal];
        btn.normalBackgroundColor = [UIColor clearColor];
        btn.highlightBackgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
        btn.backgroundColor = btn.normalBackgroundColor;
        btn.tag = (NSInteger)[self.actions indexOfObject:act];
        __weak typeof(self) weakSelf = self;
        __weak typeof(btn) weakBtn = btn;
        btn.tapBlock = ^{ [weakSelf compactActionTapped:weakBtn]; };
        [scroll addSubview:btn];
        y += btnRow;
        UIView *sep = [[UIView alloc] initWithFrame:CGRectMake(10, y - 2, cw - 20, 0.5)];
        sep.backgroundColor = [UIColor colorWithWhite:0.38 alpha:0.7];
        [scroll addSubview:sep];
    }
    scroll.contentSize = CGSizeMake(cw, y + 6);
    [w makeKeyAndVisible];
    if (completion) completion();
}
- (void)compactActionTapped:(UIButton *)sender {
    ACCompactAction *act = sender.tag >= 0 && sender.tag < (NSInteger)self.actions.count
        ? self.actions[sender.tag] : nil;
    [self dismissViewControllerAnimated:NO completion:^{
        if (act && act.handler) act.handler(act);
    }];
}
- (void)dismissViewControllerAnimated:(BOOL)animated completion:(void (^)(void))completion {
    if (gACPresentedCompactAlert == self) gACPresentedCompactAlert = nil;
    _win.hidden = YES;
    _win = nil;
    if (completion) completion();
}
@end

@interface ACActionEditor () <UITableViewDataSource, UITableViewDelegate> {
    UIWindow  *_host;
    UIView    *_mask;
    UIView    *_panel;
    UITableView *_table;
    UILabel   *_titleLabel;
    UIWindow  *_pickWindow;
    void (^_pickCallback)(CGPoint p);
    void (^_pickRectCallback)(CGRect r);   // 手机端框选识图模板
    CGPoint   _rectStart;
    UIView   *_rectBox;
    // 框选区域预览窗（对齐原版：先看图、可拖动调整、再取消/确定）
    UIView      *_rectTip;
    UIView      *_rectPreview;
    UIImageView *_rectPreviewImage;
    UILabel     *_rectSizeLabel;
    CGRect       _rectFinal;
    CGRect       _rectBoxDragFrame;
    NSInteger    _rectResizeCorner;      // 0=整体移动 1~4=四角改大小
    NSMutableArray<UIView *> *_rectHandles;
    UIPanGestureRecognizer   *_rectPan;
    UIPinchGestureRecognizer *_rectPinch;
    NSTimer     *_nudgeTimer;              // 框选区域四向长按连续微调
    UIWindow  *_recordWindow;
    ACAction  *_recordingAction;
    // 长按拖动排序
    UIView      *_dragSnap;
    NSIndexPath *_dragTo;
    CGPoint      _dragTouchOffset;
    BOOL         _dragging;
    double       _dragEndTime;
    // 删除后可在右滑菜单里撤销
    ACAction    *_lastDeletedAction;
    NSInteger    _lastDeletedIndex;
    // 成功后动作（子动作列表）：栈式多层嵌套，对应原版「动作列表栈 / 标题栈」
    NSMutableArray<ACAction *> *_listActions;   // nil = 主列表；否则 = 某个识别动作的 successActions
    NSMutableArray<NSMutableArray<ACAction *> *> *_listStack;
    NSMutableArray<NSString *> *_titleStack;
    NSString    *_listTitle;
    UIButton    *_backBtn;
    void (^_previewOnClose)(void);
    // 屏幕取色「坐标菜单」（对齐原版：坐标 + #HEX + 像素放大镜网格 + 取消/确定）
    UIWindow    *_colorPickWindow;
    UIView      *_colorMenuCard;
    UIView      *_colorCrosshair;
    UILabel     *_colorMenuXY;
    UILabel     *_colorMenuHex;
    UIView      *_colorMenuSwatch;
    UIImageView *_colorMenuGrid;
    UIView      *_colorMenuCursor;
    CGPoint      _colorMenuPoint;
    UIImage     *_colorMenuShot;
    ACAction    *_colorMenuAction;
    NSInteger    _colorMenuIndex;
    BOOL         _colorMenuFromEditor;
    NSTimer     *_colorNudgeTimer;
    NSInteger    _colorNudgeDir;
    CFAbsoluteTime _colorLastCaptureTime;
    // 识色动作编辑面板（颜色列表：色块 + #HEX + 归一化坐标 + 删除 + 继续添加）
    UIWindow    *_colorEditorWindow;
    UIView      *_colorEditorCard;
    ACAction    *_colorEditorAction;
    NSInteger    _colorEditorIndex;
}
- (void)applyEditorBoxes:(ACCompactAlert *)ac;
- (NSMutableArray<ACAction *> *)currentActions;
- (void)openSuccessActionsFor:(ACAction *)parent;
- (void)popList;
- (void)previewTemplatesFor:(ACAction *)a index:(NSInteger)idx;
- (void)previewCaptureImage:(UIImage *)image title:(NSString *)title onClose:(void (^)(void))onClose;
- (void)showImagePreview:(NSArray<UIImage *> *)images
                  titles:(NSArray<NSString *> *)titles
                 heading:(NSString *)heading
                 onClose:(void (^)(void))onClose;
- (void)closeImagePreview;
- (void)editActionFull:(ACAction *)a index:(NSInteger)idx;
- (void)applyEditFields:(NSArray<NSString *> *)v toAction:(ACAction *)a specCount:(NSInteger)n;
- (void)testOCRForAction:(ACAction *)a index:(NSInteger)idx
                   alert:(id)ac specCount:(NSInteger)spec;
- (void)showOCRResult:(NSArray<ACHit *> *)hits lines:(NSArray<NSString *> *)lines
                error:(NSString *)err action:(ACAction *)a index:(NSInteger)idx
         patternMode:(BOOL)patternMode patternBest:(double)patternBest;
- (void)pickRect:(void (^)(CGRect r))cb;
- (void)showRectPreview:(CGRect)r;
- (void)refreshRectPreview;
- (void)cleanupRectPicker;
- (void)rectPreviewConfirm;
- (void)rectPreviewCancel;
- (void)rectPreviewPanned:(UIPanGestureRecognizer *)g;
- (void)rectBoxPanned:(UIPanGestureRecognizer *)g;
- (void)rectBoxPinched:(UIPinchGestureRecognizer *)g;
- (void)captureColorAt:(CGPoint)p forAction:(ACAction *)a index:(NSInteger)idx;
- (void)startColorPickForAction:(ACAction *)a index:(NSInteger)idx;
- (void)showColorMenuAtPoint:(CGPoint)p action:(ACAction *)a
                       index:(NSInteger)idx fromEditor:(BOOL)fromEditor;
- (void)showColorEditorForAction:(ACAction *)a index:(NSInteger)idx;
- (void)refreshColorEditorCard;
- (void)refreshColorMenu;
- (void)recaptureColorMenuShot;
- (void)captureTemplateInRect:(CGRect)r forAction:(ACAction *)a index:(NSInteger)idx;
- (void)reopenEditorForAction:(ACAction *)a index:(NSInteger)idx host:(UIWindow *)host;
- (void)testRecognitionForAction:(ACAction *)a index:(NSInteger)idx
                           alert:(id)ac specCount:(NSInteger)spec;
- (void)showRecognitionResult:(NSString *)text action:(ACAction *)a index:(NSInteger)idx;
- (void)longPressReorder:(UILongPressGestureRecognizer *)g;
- (void)askDeleteActionAtIndex:(NSInteger)idx;
- (void)deleteActionNow:(NSInteger)idx;
- (void)undoDeleteAction;
- (void)duplicateActionAtIndex:(NSInteger)idx;
- (void)moveToTop:(NSInteger)idx;
- (void)moveToBottom:(NSInteger)idx;
@end

@implementation ACActionEditor

+ (instancetype)shared {
    static ACActionEditor *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[ACActionEditor alloc] init]; });
    return s;
}

- (instancetype)init {
    if (self = [super init]) {
        _lastDeletedIndex = -1;
        [[NSNotificationCenter defaultCenter] addObserver:self
            selector:@selector(recordFinished)
            name:kACNotifyEditorRecordDone object:nil];
    }
    return self;
}

#pragma mark - 界面

- (void)showInWindow:(UIWindow *)window {
    _host = window;
    if (_mask) { [self reload]; return; }
    CGRect b = [UIScreen mainScreen].bounds;
    CGFloat w = MIN(b.size.width - 20, 430);
    CGFloat h = MIN(b.size.height - 90, 700);

    _mask = [[UIView alloc] initWithFrame:b];
    _mask.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.4];
    [window addSubview:_mask];

    _panel = [[UIView alloc] initWithFrame:CGRectMake((b.size.width - w)/2, (b.size.height - h)/2, w, h)];
    _panel.backgroundColor = ACBG;
    _panel.layer.cornerRadius = 18;
    _panel.clipsToBounds = YES;
    [_mask addSubview:_panel];

    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, 46)];
    header.backgroundColor = ACBlue;
    ACApplyBlueGradient(header);
    [_panel addSubview:header];
    _titleLabel = [[UILabel alloc] initWithFrame:CGRectMake(16, 0, w - 86, 46)];
    _titleLabel.font = [UIFont boldSystemFontOfSize:15];
    _titleLabel.textColor = ACOnTheme;
    [header addSubview:_titleLabel];

    _backBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    _backBtn.frame = CGRectMake(8, 6, 52, 34);
    [_backBtn setTitle:@"返回" forState:UIControlStateNormal];
    [_backBtn setTitleColor:ACOnTheme forState:UIControlStateNormal];
    _backBtn.titleLabel.font = [UIFont systemFontOfSize:14];
    [_backBtn addTarget:self action:@selector(popList) forControlEvents:UIControlEventTouchUpInside];
    _backBtn.hidden = YES;
    [header addSubview:_backBtn];

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    close.frame = CGRectMake(w - 62, 6, 50, 34);
    [close setTitle:@"完成" forState:UIControlStateNormal];
    [close setTitleColor:ACOnTheme forState:UIControlStateNormal];
    close.titleLabel.font = [UIFont systemFontOfSize:14];
    [close addTarget:self action:@selector(close) forControlEvents:UIControlEventTouchUpInside];
    [header addSubview:close];

    _table = [[UITableView alloc] initWithFrame:CGRectMake(0, 46, w, h - 46 - 48)
                                          style:UITableViewStylePlain];
    _table.dataSource = self;
    _table.delegate = self;
    _table.backgroundColor = [UIColor whiteColor];
    _table.layer.cornerRadius = 10;
    [_panel addSubview:_table];

    // 手势说明常驻表头，免得记不住哪边滑是什么
    UILabel *tip = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, w, 36)];
    tip.numberOfLines = 2;
    tip.text = @"  右滑：删除 / 复制 / 上下移 / 撤销    左滑：置顶 / 置底\n"
               @"  长按条目拖动排序    ·    点一下编辑参数    ·    完成后点右上「完成」返回上一级";
    tip.font = [UIFont systemFontOfSize:10];
    tip.textColor = ACThemeText;
    tip.backgroundColor = ACBlueSoft;
    _table.tableHeaderView = tip;

    UILongPressGestureRecognizer *lg = [[UILongPressGestureRecognizer alloc]
        initWithTarget:self action:@selector(longPressReorder:)];
    lg.minimumPressDuration = 0.4;
    lg.cancelsTouchesInView = NO;     // 长按识别后不吞掉单点编辑
    [_table addGestureRecognizer:lg];

    UIButton *add = [UIButton buttonWithType:UIButtonTypeSystem];
    add.frame = CGRectMake(12, h - 44, w - 24, 36);
    [add setTitle:@"＋  添加动作" forState:UIControlStateNormal];
    [add setTitleColor:ACOnTheme forState:UIControlStateNormal];
    add.backgroundColor = ACBlue;
    add.layer.cornerRadius = 10;
    ACApplyBlueGradient(add);
    add.layer.shadowColor = [UIColor blackColor].CGColor;
    add.layer.shadowOpacity = 0.18;
    add.layer.shadowRadius = 6;
    add.layer.shadowOffset = CGSizeMake(0, 2);
    [add addTarget:self action:@selector(addAction) forControlEvents:UIControlEventTouchUpInside];
    [_panel addSubview:add];

    [self reload];
}

- (void)close {
    if (_listStack.count) { [self popList]; return; }
    [_mask removeFromSuperview];
    _mask = nil;
    // 若窗口里还有别的面板（从设置页打开时设置面板还在后面），不要隐藏整个编辑窗口
    BOOL otherPanels = NO;
    for (UIView *v in _host.subviews) {
        if (!v.hidden && v.userInteractionEnabled) { otherPanels = YES; break; }
    }
    if (!otherPanels) [[ACFloatingPanel shared] hideEditingWindow];
    [[ACConfig shared] saveCurrentIfNeeded];
}

// 当前正在编辑的动作数组：主列表 = 全局配置，子列表 = 父动作的 successActions
// 子列表直接持有父动作那个 NSMutableArray，增删排序即时回写，不需要另外同步。
- (NSMutableArray<ACAction *> *)currentActions {
    return _listActions ?: [ACConfig shared].actions;
}

- (void)openSuccessActionsFor:(ACAction *)parent {
    if (!_listStack) _listStack = [NSMutableArray array];
    if (!_titleStack) _titleStack = [NSMutableArray array];
    if (_listStack.count >= 20) {
        [[ACFloatingPanel shared] flashToast:@"最多嵌套 20 层"];
        return;
    }
    [_listStack addObject:[self currentActions]];
    [_titleStack addObject:_listTitle ?: @"动作列表"];
    if (!parent.successActions) parent.successActions = [NSMutableArray array];
    _listActions = parent.successActions;
    _listTitle = [NSString stringWithFormat:@"%@成功后动作 · 第 %lu 层",
                  ACActionTypeName(parent.type), (unsigned long)_listStack.count];
    [[ACConfig shared] saveCurrentIfNeeded];
    [self reload];
}

- (void)popList {
    if (!_listStack.count) return;
    _listActions = [_listStack lastObject];
    [_listStack removeLastObject];
    _listTitle = [_titleStack lastObject] ?: @"动作列表";
    [_titleStack removeLastObject];
    [self reload];
}

- (void)reload {
    if (!_mask) return;
    BOOL sub = _listStack.count > 0;
    CGFloat w = _panel.bounds.size.width;
    _backBtn.hidden = !sub;
    _titleLabel.frame = CGRectMake(sub ? 62 : 16, 0, w - (sub ? 62 : 16) - 70, 46);
    _titleLabel.text = [NSString stringWithFormat:@"%@（%lu 个）",
                        sub ? _listTitle : @"动作列表",
                        (unsigned long)[self currentActions].count];
    [_table reloadData];
}

#pragma mark - 表格

// 左侧色条按动作类型区分，一眼看出这条是点击还是识别
static UIColor *ACTypeColor(ACActionType t) {
    switch (t) {
        case ACActionTypeTap:        return ACThemeText;
        case ACActionTypeDoubleTap:  return [UIColor colorWithRed:0.30 green:0.55 blue:0.92 alpha:1];
        case ACActionTypeLongPress:  return [UIColor colorWithRed:0.45 green:0.35 blue:0.85 alpha:1];
        case ACActionTypeSwipe:      return [UIColor colorWithRed:0.65 green:0.35 blue:0.85 alpha:1];
        case ACActionTypeWait:       return [UIColor colorWithWhite:0.60 alpha:1];
        case ACActionTypeFindImage:  return [UIColor colorWithRed:0.95 green:0.62 blue:0.08 alpha:1];
        case ACActionTypeFindColor:  return [UIColor colorWithRed:0.16 green:0.66 blue:0.38 alpha:1];
        case ACActionTypeFindText:   return [UIColor colorWithRed:0.05 green:0.68 blue:0.68 alpha:1];
        case ACActionTypeRecord:     return [UIColor colorWithRed:0.88 green:0.30 blue:0.35 alpha:1];
        case ACActionTypeStop:       return [UIColor colorWithRed:0.92 green:0.22 blue:0.24 alpha:1];
    }
    return ACBlue;
}

// 右侧同时提示「可长按拖动」和「点一下编辑」
static UIView *ACAccessoryView(void) {
    UIView *v = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 44, 30)];
    UILabel *grip = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 20, 30)];
    grip.text = @"=";
    grip.font = [UIFont systemFontOfSize:17];
    grip.textColor = [UIColor colorWithWhite:0.75 alpha:1];
    grip.textAlignment = NSTextAlignmentCenter;
    [v addSubview:grip];
    UILabel *arrow = [[UILabel alloc] initWithFrame:CGRectMake(20, 0, 18, 30)];
    arrow.text = @">";
    arrow.font = [UIFont systemFontOfSize:22];
    arrow.textColor = [UIColor colorWithWhite:0.78 alpha:1];
    arrow.textAlignment = NSTextAlignmentCenter;
    [v addSubview:arrow];
    return v;
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    return [self currentActions].count;
}
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    static NSString *idt = @"ACEdCell";
    UITableViewCell *c = [tv dequeueReusableCellWithIdentifier:idt];
    if (!c) c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:idt];
    ACAction *a = [self currentActions][ip.row];
    c.textLabel.text = [NSString stringWithFormat:@"%ld. %@", (long)ip.row + 1, a.summary];
    c.textLabel.textColor = EDText;
    c.textLabel.font = [UIFont systemFontOfSize:13];
    NSString *chain = a.successActions.count
        ? [NSString stringWithFormat:@"  ·  成功后 %lu 步", (unsigned long)a.successActions.count] : @"";
    c.detailTextLabel.text = [NSString stringWithFormat:@"%@  ·  等待 %ldms  ·  执行 %ld 次%@",
                              ACActionTypeName(a.type), (long)a.perActionWaitMs,
                              (long)a.repeatCount, chain];
    c.detailTextLabel.textColor = EDMuted;
    c.detailTextLabel.font = [UIFont systemFontOfSize:11];
    c.backgroundColor = [UIColor whiteColor];
    c.accessoryType = UITableViewCellAccessoryNone;
    c.accessoryView = ACAccessoryView();
    // 识图动作直接把第一张模板图显示成缩略图：一眼看出这条动作找的是哪张图
    if (a.type == ACActionTypeFindImage && a.imageBase64.count) {
        NSData *d = [[NSData alloc] initWithBase64EncodedString:a.imageBase64[0]
                        options:NSDataBase64DecodingIgnoreUnknownCharacters];
        UIImage *thumb = d ? [UIImage imageWithData:d scale:1.0] : nil;
        c.imageView.image = thumb;
        c.imageView.contentMode = UIViewContentModeScaleAspectFit;
        c.imageView.layer.cornerRadius = 4;
        c.imageView.clipsToBounds = YES;
        c.imageView.layer.borderColor = [UIColor colorWithWhite:0.85 alpha:1].CGColor;
        c.imageView.layer.borderWidth = 0.5;
    } else {
        c.imageView.image = nil;      // 复用时一定要清掉，否则图会串到别的行
    }
    c.hidden = NO;                 // 拖动排序时隐藏过，复用时必须复位
    UIView *bar = [c.contentView viewWithTag:771];
    if (!bar) {
        bar = [[UIView alloc] initWithFrame:CGRectMake(0, 7, 3, 30)];
        bar.tag = 771;
        bar.layer.cornerRadius = 1.5;
        [c.contentView addSubview:bar];
    }
    bar.backgroundColor = ACTypeColor(a.type);
    return c;
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    // 刚拖完的那一下松手不算「点条目编辑」
    if (_dragging || [NSProcessInfo processInfo].systemUptime - _dragEndTime < 0.4) return;
    if (ip.row >= (NSInteger)[self currentActions].count) return;
    [self editActionFull:[self currentActions][ip.row] index:ip.row];
}

#pragma mark - 右滑：删除 / 复制 / 上下移 / 撤销（用户指定的主操作菜单）

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tv
    leadingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)ip {
    NSInteger idx = ip.row;
    if (idx >= (NSInteger)[self currentActions].count) return nil;
    __weak typeof(self) weak = self;
    NSMutableArray<UIContextualAction *> *items = [NSMutableArray array];

    UIContextualAction *del = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
        title:@"删除" handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
            done(YES);   // 带二次确认，防误删
            dispatch_async(dispatch_get_main_queue(), ^{ [weak askDeleteActionAtIndex:idx]; });
        }];
    [items addObject:del];

    UIContextualAction *copy = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
        title:@"复制" handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
            [weak duplicateActionAtIndex:idx]; done(YES);
        }];
    copy.backgroundColor = ACThemeText;
    [items addObject:copy];

    UIContextualAction *up = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
        title:@"上移" handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
            [weak moveUp:idx]; done(YES);
        }];
    up.backgroundColor = [UIColor colorWithRed:0.42 green:0.37 blue:0.28 alpha:1];
    [items addObject:up];

    UIContextualAction *down = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
        title:@"下移" handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
            [weak moveDown:idx]; done(YES);
        }];
    down.backgroundColor = [UIColor colorWithRed:0.42 green:0.37 blue:0.28 alpha:1];
    [items addObject:down];

    if (_lastDeletedAction && _lastDeletedIndex >= 0) {
        UIContextualAction *undo = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
            title:@"撤销" handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
                [weak undoDeleteAction]; done(YES);
            }];
        undo.backgroundColor = ACGreen;
        [items addObject:undo];
    }

    UISwipeActionsConfiguration *cfg = [UISwipeActionsConfiguration configurationWithActions:items];
    cfg.performsFirstActionWithFullSwipe = NO;   // 禁止一滑到底直接删
    return cfg;
}

#pragma mark - 左滑：置顶 / 置底 / 快速编辑

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tv
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)ip {
    NSInteger idx = ip.row;
    if (idx >= (NSInteger)[self currentActions].count) return nil;
    __weak typeof(self) weak = self;

    UIContextualAction *top = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
        title:@"置顶" handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
            [weak moveToTop:idx]; done(YES);
        }];
    top.backgroundColor = ACGold;

    UIContextualAction *bottom = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
        title:@"置底" handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
            [weak moveToBottom:idx]; done(YES);
        }];
    bottom.backgroundColor = [UIColor colorWithRed:0.35 green:0.30 blue:0.22 alpha:1];

    UIContextualAction *edit = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
        title:@"编辑" handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
            done(YES);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (idx < (NSInteger)[self currentActions].count)
                    [weak editActionFull:[self currentActions][idx] index:idx];
            });
        }];
    edit.backgroundColor = ACThemeText;

    UISwipeActionsConfiguration *cfg =
        [UISwipeActionsConfiguration configurationWithActions:@[edit, top, bottom]];
    cfg.performsFirstActionWithFullSwipe = NO;
    return cfg;
}

#pragma mark - 列表操作实现

- (void)askDeleteActionAtIndex:(NSInteger)idx {
    NSMutableArray *arr = [self currentActions];
    if (idx < 0 || idx >= (NSInteger)arr.count) return;
    ACAction *a = arr[idx];
    __weak typeof(self) weak = self;
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"删除动作"
        message:[NSString stringWithFormat:@"确定删除第 %ld 个？\n%@\n\n删错了可在右滑菜单点「 撤销」找回。",
                 (long)idx + 1, a.summary ?: ACActionTypeName(a.type)]
        preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"删除" style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *x) { [weak deleteActionNow:idx]; }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [_host.rootViewController presentViewController:ac animated:YES completion:^{ ACApplyAlertTint(ac); }];
}

- (void)deleteActionNow:(NSInteger)idx {
    NSMutableArray *arr = [self currentActions];
    if (idx < 0 || idx >= (NSInteger)arr.count) return;
    _lastDeletedAction = arr[idx];
    _lastDeletedIndex = idx;
    [arr removeObjectAtIndex:idx];
    [[ACConfig shared] saveCurrentIfNeeded];
    [self reload];
    [[ACFloatingPanel shared] flashToast:@"已删除 · 右滑任意条目可「 撤销」"];
}

- (void)undoDeleteAction {
    if (!_lastDeletedAction || _lastDeletedIndex < 0) return;
    NSMutableArray *arr = [self currentActions];
    NSInteger at = MIN(_lastDeletedIndex, (NSInteger)arr.count);
    [arr insertObject:_lastDeletedAction atIndex:at];
    _lastDeletedAction = nil;
    _lastDeletedIndex = -1;
    [[ACConfig shared] saveCurrentIfNeeded];
    [self reload];
    [[ACFloatingPanel shared] flashToast:@"已撤销删除，动作回到原位"];
}

- (void)duplicateActionAtIndex:(NSInteger)idx {
    NSMutableArray *arr = [self currentActions];
    if (idx < 0 || idx >= (NSInteger)arr.count) return;
    ACAction *copy = [ACAction actionWithDictionary:[arr[idx] toDictionary]];
    if (!copy) return;
    [arr insertObject:copy atIndex:idx + 1];
    [[ACConfig shared] saveCurrentIfNeeded];
    [self reload];
    [[ACFloatingPanel shared] flashToast:@"已复制一份，插在后面"];
}

- (void)moveToTop:(NSInteger)idx {
    NSMutableArray *arr = [self currentActions];
    if (idx <= 0 || idx >= (NSInteger)arr.count) return;
    ACAction *a = arr[idx];
    [arr removeObjectAtIndex:idx];
    [arr insertObject:a atIndex:0];
    [[ACConfig shared] saveCurrentIfNeeded];
    [self reload];
    [[ACFloatingPanel shared] flashToast:@"已置顶"];
}

- (void)moveToBottom:(NSInteger)idx {
    NSMutableArray *arr = [self currentActions];
    if (idx < 0 || idx >= (NSInteger)arr.count - 1) return;
    ACAction *a = arr[idx];
    [arr removeObjectAtIndex:idx];
    [arr addObject:a];
    [[ACConfig shared] saveCurrentIfNeeded];
    [self reload];
    [[ACFloatingPanel shared] flashToast:@"已置底"];
}

#pragma mark - 长按拖动排序（快照跟随手指，实时换位，松手即保存）

- (void)longPressReorder:(UILongPressGestureRecognizer *)g {
    CGPoint p = [g locationInView:_table];
    NSIndexPath *ip = [_table indexPathForRowAtPoint:p];

    if (g.state == UIGestureRecognizerStateBegan) {
        if (!ip || _dragSnap) return;
        UITableViewCell *cell = [_table cellForRowAtIndexPath:ip];
        if (!cell) return;
        _dragging = YES;
        _dragTo = ip;
        _dragTouchOffset = CGPointMake(0, p.y - cell.center.y);

        UIGraphicsBeginImageContextWithOptions(cell.bounds.size, NO, 0);
        [cell.layer renderInContext:UIGraphicsGetCurrentContext()];
        UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
        UIImageView *snap = [[UIImageView alloc] initWithImage:img];
        snap.frame = cell.frame;
        snap.layer.shadowColor = [UIColor blackColor].CGColor;
        snap.layer.shadowOpacity = 0.30;
        snap.layer.shadowRadius = 8;
        snap.layer.shadowOffset = CGSizeMake(0, 3);
        [_table addSubview:snap];
        _dragSnap = snap;
        cell.hidden = YES;
        [UIView animateWithDuration:0.15 animations:^{
            snap.transform = CGAffineTransformMakeScale(1.03, 1.03);
        }];
        return;
    }

    if (g.state == UIGestureRecognizerStateChanged) {
        if (!_dragSnap) return;
        _dragSnap.center = CGPointMake(_table.bounds.size.width / 2, p.y - _dragTouchOffset.y);

        if (ip && _dragTo && ip.row != _dragTo.row) {
            NSMutableArray *arr = [self currentActions];
            NSInteger from = _dragTo.row, to = ip.row;
            if (from >= 0 && from < (NSInteger)arr.count &&
                to >= 0 && to < (NSInteger)arr.count) {
                ACAction *moving = arr[from];
                [arr removeObjectAtIndex:from];
                [arr insertObject:moving atIndex:to];
                NSIndexPath *old = _dragTo;
                [_table beginUpdates];
                [_table moveRowAtIndexPath:old toIndexPath:ip];
                [_table endUpdates];
                _dragTo = ip;
                // cell 会被复用，统一复位后只隐藏当前占位格
                for (UITableViewCell *v in _table.visibleCells) v.hidden = NO;
                [_table cellForRowAtIndexPath:ip].hidden = YES;
            }
        }
        // 拖到上下边缘时轻微自动滚动，长脚本也能一路拖到底
        CGFloat offY = _table.contentOffset.y;
        CGFloat maxY = MAX(0, _table.contentSize.height - _table.bounds.size.height);
        if (p.y < offY + 55)
            _table.contentOffset = CGPointMake(0, MAX(0, offY - 6));
        else if (p.y > offY + _table.bounds.size.height - 55)
            _table.contentOffset = CGPointMake(0, MIN(maxY, offY + 6));
        return;
    }

    if (!_dragSnap) return;   // Ended / Cancelled / Failed
    UIView *snap = _dragSnap;
    NSIndexPath *final = _dragTo;
    _dragSnap = nil;
    for (UITableViewCell *v in _table.visibleCells) v.hidden = NO;
    CGRect target = final ? [_table cellForRowAtIndexPath:final].frame : snap.frame;
    if (CGRectIsEmpty(target)) target = snap.frame;
    [UIView animateWithDuration:0.18 animations:^{
        snap.frame = target;
        snap.transform = CGAffineTransformIdentity;
    } completion:^(BOOL ok) { [snap removeFromSuperview]; }];

    [[ACConfig shared] saveCurrentIfNeeded];
    [self reload];
    _dragTo = nil;
    _dragging = NO;
    _dragEndTime = [NSProcessInfo processInfo].systemUptime;
    [[ACFloatingPanel shared] flashToast:@"顺序已保存"];
}

#pragma mark - 通用编辑弹窗

// pairs: @[@[label, value], ...]；onSave 收到输入值数组
// 视觉约定（对齐原版）：说明文字不进弹窗；字段名放在白框外的左侧标签，
// 白框里只放真正要填写 / 已填写的值。
#define kACTagW 80.0

// 白框必须等 UIAlertController 完成布局后再画。
// v14 真机翻车原因：配置阶段 tf.bounds 还是 0，代码硬编码宽度 238，
// 结果白框冲出弹窗右边界、leftView 又把值挤到只剩一个字符（截图里置信度只剩「5」）。
// 现在改成 present 完成回调里读真实 tf.bounds，白框只覆盖右侧值区，
// 之后靠 autoresizingMask 跟随 tf 尺寸变化，键盘弹出 / 转屏都不会再错位。
- (void)applyEditorBoxes:(ACCompactAlert *)ac {
    CGFloat desiredTagW = ac.tagWidth > 0 ? ac.tagWidth : kACTagW;
    for (UITextField *tf in ac.textFields) {
        CGFloat w = CGRectGetWidth(tf.bounds), h = CGRectGetHeight(tf.bounds);
        if (w < 40.0 || h < 10.0) continue;
        if ([tf viewWithTag:kACEditorBoxTag]) continue;      // 只画一次
        CGFloat tagW = MIN(desiredTagW, floor(w * 0.50));
        UIView *holder = tf.leftView;
        if (holder) {
            holder.frame = CGRectMake(0, 0, tagW, h);
            tf.leftView = holder;              // 重新赋值触发 UITextField 重排文字区
        }
        // 白框左缘比文字起点(tagW)再退 6pt，值不再紧贴框边；右缘仍留 4pt 余量
        CGFloat boxX = MAX(0.0, tagW - 6.0);
        CGRect boxRect = CGRectMake(boxX, 1, MAX(20.0, w - boxX - 4), MAX(10.0, h - 2));
        NSInteger idx = (NSInteger)[ac.textFields indexOfObject:tf];
        if (ac.successSegment && idx == ac.successSegmentIndex) {
            // v26：分段开关挂到 tf 的父视图（普通 UIView），绕开禁用态 UIControl 吞触摸；
            // tf.text 用透明色隐藏，避免与开关文字重复显示。
            UIView *sup = tf.superview;
            if (!sup) continue;
            if (ac.successSegment.superview != sup) [sup addSubview:ac.successSegment];
            ac.successSegment.frame = [sup convertRect:boxRect fromView:tf];
            ac.successSegment.autoresizingMask = UIViewAutoresizingFlexibleWidth;
            continue;
        }
        UIView *box = [[UIView alloc] initWithFrame:boxRect];
        box.tag = kACEditorBoxTag;
        box.backgroundColor = [UIColor whiteColor];
        box.layer.cornerRadius = 5;
        box.layer.borderColor = [UIColor colorWithWhite:0.82 alpha:1].CGColor;
        box.layer.borderWidth = 0.5;
        box.clipsToBounds = YES;
        box.userInteractionEnabled = NO;
        box.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [tf insertSubview:box atIndex:0];
    }
}

- (void)runEditor:(NSString *)title
           fields:(NSArray *)pairs
           onSave:(void (^)(NSArray<NSString *> *vals))onSave
            extra:(void (^)(ACCompactAlert *ac))extraBlock {
    ACCompactAlert *ac = [ACCompactAlert alertControllerWithTitle:title
        message:nil preferredStyle:UIAlertControllerStyleAlert];
    NSArray<NSString *> *marks = @[@"①", @"②", @"③", @"④", @"⑤", @"⑥",
                                   @"⑦", @"⑧", @"⑨", @"⑩"];
    // v19：按本次字段最长短标签实测宽度定标签列宽，弹窗宽度随之联动
    UIFont *tagFont = [UIFont boldSystemFontOfSize:11];
    CGFloat tagW = 0;
    for (NSInteger i = 0; i < (NSInteger)pairs.count; i++) {
        NSString *s = [NSString stringWithFormat:@"%@ %@",
                       marks[MIN(i, 9)], ACShortLabel(pairs[i][0])];
        CGFloat tw = [s boundingRectWithSize:CGSizeMake(1000, 30)
                                     options:NSStringDrawingUsesLineFragmentOrigin
                                  attributes:@{NSFontAttributeName: tagFont} context:nil].size.width;
        tagW = MAX(tagW, ceil(tw));
    }
    tagW = MIN(112.0, MAX(52.0, tagW + 8.0));
    ac.tagWidth = tagW;
    __block NSInteger no = 0;
    __weak typeof(ac) weakAc = ac;
    for (NSArray *p in pairs) {
        NSInteger n = no++;
        [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
            tf.borderStyle = UITextBorderStyleNone;
            tf.backgroundColor = [UIColor clearColor];
            tf.placeholder = ([p[0] hasPrefix:@"动作描述"]) ? @"输入动作描述" : nil;
            tf.text = p[1];
            tf.textColor = ACInk;                 // 白框内写死深色字
            tf.font = [UIFont systemFontOfSize:13];
            tf.clearButtonMode = UITextFieldViewModeWhileEditing;
            tf.contentVerticalAlignment = UIControlContentVerticalAlignmentCenter;
            tf.clipsToBounds = YES;

            // 框外字段名放进可伸缩容器，真实宽度由 applyEditorBoxes: 决定
            UIView *holder = [[UIView alloc] initWithFrame:CGRectMake(0, 0, tagW, 30)];
            holder.backgroundColor = [UIColor clearColor];
            UILabel *tag = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, tagW, 30)];
            tag.text = [NSString stringWithFormat:@"%@ %@",
                        marks[MIN(n, 9)], ACShortLabel(p[0])];
            tag.font = tagFont;
            if (@available(iOS 13.0, *)) tag.textColor = [UIColor labelColor];
            else tag.textColor = [UIColor whiteColor];
            tag.textAlignment = NSTextAlignmentLeft;
            tag.adjustsFontSizeToFitWidth = YES;
            tag.minimumScaleFactor = 0.85;
            tag.backgroundColor = [UIColor clearColor];
            tag.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            [holder addSubview:tag];
            tf.leftView = holder;
            tf.leftViewMode = UITextFieldViewModeAlways;
            // 「识图成功后」做成「不点击 / 点击」两个开关，值同步回 tf.text
            if ([p[0] hasPrefix:@"识图成功后"]) {
                tf.enabled = NO;                  // 不弹键盘，值由分段开关同步回 tf.text
                tf.textColor = [UIColor clearColor];  // 关键：隐藏 tf 自身文字，杜绝与开关文字重复
                tf.tintColor = [UIColor clearColor];
                ACSuccessSegmentView *seg = [[ACSuccessSegmentView alloc] initWithValue:p[1]];
                seg.textField = tf;
                weakAc.successSegment = seg;
                weakAc.successSegmentIndex = n;   // 挂到 tf.superview，applyEditorBoxes: 里定位
            }
        }];
    }
    [ac addAction:[ACCompactAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault
        handler:^(ACCompactAction *a) {
            NSMutableArray<NSString *> *vals = [NSMutableArray array];
            for (UITextField *tf in ac.textFields) [vals addObject:tf.text ?: @""];
            onSave(vals);
            [[ACConfig shared] saveCurrentIfNeeded];
            [self reload];
        }]];
    if (extraBlock) extraBlock(ac);
    [ac addAction:[ACCompactAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weak = self;
    (void)weak;
    [ac presentFromWindow:_host completion:^{ [self applyEditorBoxes:ac]; }];
}

- (void)moveUp:(NSInteger)idx {
    if (idx <= 0) return;
    NSMutableArray *arr = [self currentActions];
    id tmp = arr[idx];
    arr[idx] = arr[idx - 1];
    arr[idx - 1] = tmp;
    [[ACConfig shared] saveCurrentIfNeeded];
    [self reload];
}
- (void)moveDown:(NSInteger)idx {
    NSMutableArray *arr = [self currentActions];
    if (idx >= (NSInteger)arr.count - 1) return;
    id tmp = arr[idx];
    arr[idx] = arr[idx + 1];
    arr[idx + 1] = tmp;
    [[ACConfig shared] saveCurrentIfNeeded];
    [self reload];
}
- (void)deleteAt:(NSInteger)idx {
    [[self currentActions] removeObjectAtIndex:idx];
    [[ACConfig shared] saveCurrentIfNeeded];
    [self reload];
}

#pragma mark - 屏幕选点

- (void)pickPoint:(void (^)(CGPoint p))cb {
    if (_pickWindow) return;
    _host.hidden = YES;   // 藏起悬浮窗（悬浮球/设置面板/编辑器全部让开），露出目标 App
    CGRect b = [UIScreen mainScreen].bounds;
    UIWindow *w = [[UIWindow alloc] initWithFrame:b];
    w.windowLevel = (_host ? _host.windowLevel : UIWindowLevelAlert) + 10;
    w.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.25];
    w.rootViewController = [[UIViewController alloc] init];
    w.hidden = NO;
    w.accessibilityIdentifier = @"LBB5_AC_WINDOW";  // 取点/框选/录制条都不能被截进模板图或 OCR 图
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) { w.windowScene = (UIWindowScene *)scene; break; }
        }
    }
    UILabel *tip = [[UILabel alloc] initWithFrame:CGRectMake(40, 70, b.size.width - 80, 40)];
    tip.text = @"点击目标位置，坐标自动填入";
    tip.textAlignment = NSTextAlignmentCenter;
    tip.textColor = [UIColor whiteColor];
    tip.font = [UIFont boldSystemFontOfSize:14];
    tip.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.55];
    tip.layer.cornerRadius = 8;
    tip.clipsToBounds = YES;
    [w addSubview:tip];
    [w.rootViewController.view addGestureRecognizer:
        [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(pickerTapped:)]];
    _pickWindow = w;
    _pickCallback = cb;
}

- (void)pickerTapped:(UITapGestureRecognizer *)g {
    CGPoint p = [g locationInView:_pickWindow.rootViewController.view];
    UIWindow *w = _pickWindow;
    _pickWindow = nil;
    void (^cb)(CGPoint) = _pickCallback;
    _pickCallback = nil;
    w.hidden = YES;
    _host.hidden = NO;    // 恢复悬浮窗
    if (cb) cb(p);
}

// 手机端框选一块屏幕区域（用于直接截模板图，不用再从电脑传 base64）
// 松手后不直接保存，先弹「框选区域」预览窗：看图、拖矩形调整位置/大小，再取消或确定。
- (void)pickRect:(void (^)(CGRect r))cb {
    if (_pickWindow) return;
    _host.hidden = YES;
    CGRect b = [UIScreen mainScreen].bounds;
    UIWindow *w = [[UIWindow alloc] initWithFrame:b];
    w.windowLevel = (_host ? _host.windowLevel : UIWindowLevelAlert) + 10;
    w.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.18];
    w.rootViewController = [[UIViewController alloc] init];
    w.hidden = NO;
    w.accessibilityIdentifier = @"LBB5_AC_WINDOW";  // 该窗口被截图逻辑排除，不会混进模板图
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) { w.windowScene = (UIWindowScene *)scene; break; }
        }
    }
    UILabel *tip = [[UILabel alloc] initWithFrame:CGRectMake(24, 70, b.size.width - 48, 44)];
    tip.text = @"拖动框选要识别的图案\n松手后查看框选预览";
    tip.numberOfLines = 2;
    tip.textAlignment = NSTextAlignmentCenter;
    tip.textColor = [UIColor whiteColor];
    tip.font = [UIFont boldSystemFontOfSize:13];
    tip.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.6];
    tip.layer.cornerRadius = 10;
    tip.clipsToBounds = YES;
    tip.userInteractionEnabled = NO;
    [w addSubview:tip];
    _rectTip = tip;

    _rectBox = [[UIView alloc] initWithFrame:CGRectZero];
    _rectBox.backgroundColor = [ACBlue colorWithAlphaComponent:0.28];
    _rectBox.layer.borderColor = ACBlue.CGColor;
    _rectBox.layer.borderWidth = 2;
    _rectBox.layer.cornerRadius = 6;
    _rectBox.userInteractionEnabled = NO;   // 预览阶段才允许拖它
    [w addSubview:_rectBox];

    UIPanGestureRecognizer *pan =
        [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(pickerPanned:)];
    [w.rootViewController.view addGestureRecognizer:pan];
    _rectPan = pan;
    UIPanGestureRecognizer *drag =
        [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(rectBoxPanned:)];
    [_rectBox addGestureRecognizer:drag];
    UIPinchGestureRecognizer *pinch =
        [[UIPinchGestureRecognizer alloc] initWithTarget:self action:@selector(rectBoxPinched:)];
    [_rectBox addGestureRecognizer:pinch];
    _rectPinch = pinch;
    _pickWindow = w;
    _pickRectCallback = cb;
    _rectStart = CGPointZero;
}

- (void)pickerPanned:(UIPanGestureRecognizer *)g {
    CGPoint p = [g locationInView:_pickWindow.rootViewController.view];
    if (g.state == UIGestureRecognizerStateBegan) { _rectStart = p; return; }
    CGRect r = CGRectMake(MIN(_rectStart.x, p.x), MIN(_rectStart.y, p.y),
                          fabs(p.x - _rectStart.x), fabs(p.y - _rectStart.y));
    if (g.state == UIGestureRecognizerStateChanged) { _rectBox.frame = r; return; }
    if (g.state != UIGestureRecognizerStateEnded && g.state != UIGestureRecognizerStateCancelled) return;
    if (g.state == UIGestureRecognizerStateEnded && r.size.width >= 12 && r.size.height >= 12) {
        [self showRectPreview:r];
    } else {
        [[ACFloatingPanel shared] flashToast:@"框选区域太小，请重新拖一次"];
    }
}

#pragma mark - 框选区域预览窗（对齐原版）

- (void)showRectPreview:(CGRect)r {
    _rectFinal = r;
    _rectBox.frame = r;
    _rectBox.userInteractionEnabled = YES;
    _rectResizeCorner = 0;
    _rectTip.hidden = YES;

    // 四角把手：用户真机反馈「只能拖动位置，不能直接重新调整识别区域大小」。
    // 双指 pinch 在浮层上不稳定，改成四角可见圆点 + 单指拖动；
    // pan 手势仍挂在 _rectBox 上，按落点判定是改大小还是移动，避免手势互相抢。
    for (UIView *v in _rectHandles) [v removeFromSuperview];
    _rectHandles = [NSMutableArray array];
    NSArray *masks = @[
        @(UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleBottomMargin),
        @(UIViewAutoresizingFlexibleLeftMargin  | UIViewAutoresizingFlexibleBottomMargin),
        @(UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleTopMargin),
        @(UIViewAutoresizingFlexibleLeftMargin  | UIViewAutoresizingFlexibleTopMargin)];
    CGFloat hs = 16.0, bw = r.size.width, bh = r.size.height;
    for (NSInteger i = 0; i < 4; i++) {
        CGFloat hx = (i == 0 || i == 2) ? -hs / 2 : bw - hs / 2;
        CGFloat hy = (i < 2) ? -hs / 2 : bh - hs / 2;
        UIView *h = [[UIView alloc] initWithFrame:CGRectMake(hx, hy, hs, hs)];
        h.backgroundColor = [UIColor whiteColor];
        h.layer.borderColor = ACBlue.CGColor;
        h.layer.borderWidth = 2;
        h.layer.cornerRadius = hs / 2;
        h.autoresizingMask = (UIViewAutoresizing)[masks[i] unsignedIntegerValue];
        h.userInteractionEnabled = NO;
        h.accessibilityIdentifier = @"LBB5_AC_RECT_HANDLE";
        [_rectBox addSubview:h];
        [_rectHandles addObject:h];
    }
    _rectPan.enabled = NO;                       // 预览阶段用矩形自己的手势调整
    _pickWindow.backgroundColor = [UIColor clearColor];   // 不压暗宿主画面，方便对照

    CGRect b = [UIScreen mainScreen].bounds;
    CGFloat pw = 216.0, ph = 268.0;
    UIView *card = [[UIView alloc] initWithFrame:
        CGRectMake(b.size.width - pw - 12, 60, pw, ph)];
    card.backgroundColor = [UIColor colorWithWhite:0.16 alpha:0.97];
    card.layer.cornerRadius = 12;
    card.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.18].CGColor;
    card.layer.borderWidth = 0.5;
    card.clipsToBounds = YES;
    card.tag = 88992;
    card.accessibilityIdentifier = @"LBB5_AC_RECT_PREVIEW";

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(12, 8, pw - 24, 22)];
    title.text = @"框选区域";
    title.textColor = [UIColor whiteColor];
    title.font = [UIFont boldSystemFontOfSize:15];
    [card addSubview:title];

    UILabel *sub = [[UILabel alloc] initWithFrame:CGRectMake(12, 32, pw - 24, 20)];
    sub.text = @"拖四角改大小 · 拖中间改位置";
    sub.textColor = [UIColor colorWithWhite:0.82 alpha:1];
    sub.font = [UIFont systemFontOfSize:10];
    sub.textAlignment = NSTextAlignmentCenter;
    sub.backgroundColor = [UIColor colorWithWhite:0.32 alpha:1];
    sub.layer.cornerRadius = 8;
    sub.clipsToBounds = YES;
    [card addSubview:sub];

    UIImageView *iv = [[UIImageView alloc] initWithFrame:CGRectMake(12, 58, pw - 24, 118)];
    iv.contentMode = UIViewContentModeScaleAspectFit;
    iv.backgroundColor = [UIColor colorWithRed:0.86 green:0.92 blue:0.97 alpha:1];
    iv.layer.cornerRadius = 6;
    iv.clipsToBounds = YES;
    [card addSubview:iv];
    _rectPreviewImage = iv;

    UILabel *sz = [[UILabel alloc] initWithFrame:CGRectMake(12, 180, pw - 24, 14)];
    sz.textColor = [UIColor colorWithWhite:0.72 alpha:1];
    sz.font = [UIFont systemFontOfSize:10];
    sz.textAlignment = NSTextAlignmentCenter;
    [card addSubview:sz];
    _rectSizeLabel = sz;

    // 上下左右四向微调：单击移动 1pt，长按连续微调（手指拖动容易偏几像素）
    NSArray<NSString *> *arrows = @[@"↑", @"↓", @"←", @"→"];
    NSArray<NSString *> *arrowNames = @[@"上移选区", @"下移选区", @"左移选区", @"右移选区"];
    for (NSInteger i = 0; i < 4; i++) {
        UIButton *nudge = [UIButton buttonWithType:UIButtonTypeSystem];
        nudge.frame = CGRectMake(16 + i * 48, 198, 40, 26);
        [nudge setTitle:arrows[i] forState:UIControlStateNormal];
        [nudge.titleLabel setFont:[UIFont boldSystemFontOfSize:15]];
        [nudge setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        nudge.backgroundColor = [UIColor colorWithWhite:0.34 alpha:1];
        nudge.layer.cornerRadius = 8;
        nudge.tag = 101 + i;
        nudge.accessibilityLabel = arrowNames[i];
        UILongPressGestureRecognizer *hold = [[UILongPressGestureRecognizer alloc]
            initWithTarget:self action:@selector(rectNudgePressed:)];
        hold.minimumPressDuration = 0.0;
        [nudge addGestureRecognizer:hold];
        [card addSubview:nudge];
    }

    UIButton *cancel = [UIButton buttonWithType:UIButtonTypeSystem];
    cancel.frame = CGRectMake(12, 230, (pw - 36) / 2, 30);
    [cancel setTitle:@"取消" forState:UIControlStateNormal];
    [cancel setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    cancel.backgroundColor = [UIColor colorWithWhite:0.38 alpha:1];
    cancel.layer.cornerRadius = 8;
    [cancel addTarget:self action:@selector(rectPreviewCancel)
        forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:cancel];

    UIButton *ok = [UIButton buttonWithType:UIButtonTypeSystem];
    ok.frame = CGRectMake(24 + (pw - 36) / 2, 230, (pw - 36) / 2, 30);
    [ok setTitle:@"确定" forState:UIControlStateNormal];
    [ok setTitleColor:ACOnTheme forState:UIControlStateNormal];
    ok.backgroundColor = ACBlue;
    ok.layer.cornerRadius = 8;
    [ok addTarget:self action:@selector(rectPreviewConfirm)
        forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:ok];

    UIPanGestureRecognizer *cardPan =
        [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(rectPreviewPanned:)];
    cardPan.cancelsTouchesInView = NO;          // 不吞掉取消/确定的点击
    [card addGestureRecognizer:cardPan];

    [_pickWindow addSubview:card];
    _rectPreview = card;
    [self refreshRectPreview];
}

// 预览图 = 与最终保存完全同一份裁图（同一个 templateBase64ForRect 再解码），所见即所得。
- (void)refreshRectPreview {
    if (!_rectPreview) return;
    ACRecognition *rec = [ACRecognition shared];
    UIImage *keepImg = rec.lastCaptureImage;
    NSString *keepInfo = rec.lastCaptureInfo;
    UIImage *shot = [rec screenshot];           // LBB5_AC_WINDOW 已被排除，图里不会带上浮层
    NSString *b64 = [rec templateBase64ForRect:_rectFinal image:shot];
    UIImage *crop = nil;
    if (b64.length) {
        NSData *d = [[NSData alloc] initWithBase64EncodedString:b64
                                                       options:NSDataBase64DecodingIgnoreUnknownCharacters];
        if (d) crop = [UIImage imageWithData:d];
    }
    rec.lastCaptureImage = keepImg;            // 别把识字诊断覆盖成框选截图
    rec.lastCaptureInfo = keepInfo;
    _rectPreviewImage.image = crop;
    _rectSizeLabel.text = [NSString stringWithFormat:
        @"%.0f × %.0f pt · %@", _rectFinal.size.width, _rectFinal.size.height,
        crop ? @"确定后存为模板" : @"区域无效，请重新调整"];
}

- (void)rectBoxPanned:(UIPanGestureRecognizer *)g {
    if (!_rectBox || !_pickWindow) return;
    CGPoint t = [g translationInView:_pickWindow];
    if (g.state == UIGestureRecognizerStateBegan) {
        _rectBoxDragFrame = _rectBox.frame;
        CGPoint p = [g locationInView:_rectBox];
        CGFloat w = _rectBox.bounds.size.width, h = _rectBox.bounds.size.height;
        CGFloat hit = 30.0;
        BOOL L = p.x <= hit, R = p.x >= w - hit;
        BOOL T = p.y <= hit, B = p.y >= h - hit;
        // 1=左上 2=右上 3=左下 4=右下；0=整体移动
        _rectResizeCorner = (T && L) ? 1 : (T && R) ? 2 : (B && L) ? 3 : (B && R) ? 4 : 0;
        return;
    }
    CGRect b = [UIScreen mainScreen].bounds;
    if (g.state == UIGestureRecognizerStateChanged) {
        CGRect f = _rectBoxDragFrame;
        if (!_rectResizeCorner) {
            f.origin.x = MIN(MAX(0, f.origin.x + t.x), b.size.width - f.size.width);
            f.origin.y = MIN(MAX(0, f.origin.y + t.y), b.size.height - f.size.height);
        } else {
            // 只动被拖那个角的两条边，对角保持固定；最小 20pt，且不越出屏幕
            CGFloat minSide = 20.0;
            CGFloat l = CGRectGetMinX(f), tp = CGRectGetMinY(f);
            CGFloat rr = CGRectGetMaxX(f), bb = CGRectGetMaxY(f);
            if (_rectResizeCorner == 1 || _rectResizeCorner == 3)
                l = MIN(rr - minSide, MAX(0, l + t.x));
            if (_rectResizeCorner == 2 || _rectResizeCorner == 4)
                rr = MAX(l + minSide, MIN(b.size.width, rr + t.x));
            if (_rectResizeCorner == 1 || _rectResizeCorner == 2)
                tp = MIN(bb - minSide, MAX(0, tp + t.y));
            if (_rectResizeCorner == 3 || _rectResizeCorner == 4)
                bb = MAX(tp + minSide, MIN(b.size.height, bb + t.y));
            f = CGRectMake(l, tp, rr - l, bb - tp);
        }
        _rectBox.frame = f;
        _rectSizeLabel.text = [NSString stringWithFormat:
            @"%.0f × %.0f pt · 松手后刷新预览", f.size.width, f.size.height];
        return;
    }
    if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) {
        _rectFinal = _rectBox.frame;
        _rectResizeCorner = 0;
        [self refreshRectPreview];
    }
}

- (void)rectBoxPinched:(UIPinchGestureRecognizer *)g {
    if (!_rectBox) return;
    if (g.state == UIGestureRecognizerStateBegan) return;
    CGRect b = [UIScreen mainScreen].bounds;
    if (g.state == UIGestureRecognizerStateChanged) {
        CGRect f = _rectFinal;
        CGFloat nw = MIN(MAX(12, f.size.width * g.scale), b.size.width);
        CGFloat nh = MIN(MAX(12, f.size.height * g.scale), b.size.height);
        CGRect n = CGRectMake(f.origin.x + (f.size.width - nw) / 2,
                              f.origin.y + (f.size.height - nh) / 2, nw, nh);
        n.origin.x = MIN(MAX(0, n.origin.x), b.size.width - nw);
        n.origin.y = MIN(MAX(0, n.origin.y), b.size.height - nh);
        _rectBox.frame = n;
        return;
    }
    if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) {
        _rectFinal = _rectBox.frame;
        [self refreshRectPreview];
    }
}

- (void)rectPreviewPanned:(UIPanGestureRecognizer *)g {
    UIView *v = _rectPreview;
    if (!v) return;
    CGPoint t = [g translationInView:_pickWindow];
    [g setTranslation:CGPointZero inView:_pickWindow];
    CGRect b = [UIScreen mainScreen].bounds;
    CGRect f = v.frame;
    f.origin.x = MIN(MAX(4, f.origin.x + t.x), b.size.width - f.size.width - 4);
    f.origin.y = MIN(MAX(24, f.origin.y + t.y), b.size.height - f.size.height - 4);
    v.frame = f;
}

// 四向微调：每次 1pt（3px 物理像素），长按 0.12s 连续微调，不越出屏幕
- (void)rectPreviewNudgeBy:(NSInteger)tag {
    if (!_rectBox || !_pickWindow) return;
    CGRect b = [UIScreen mainScreen].bounds;
    CGRect f = _rectFinal;
    switch (tag) {
        case 101: f.origin.y -= 1; break;   // ↑
        case 102: f.origin.y += 1; break;   // ↓
        case 103: f.origin.x -= 1; break;   // ←
        case 104: f.origin.x += 1; break;   // →
        default: return;
    }
    f.origin.x = MIN(MAX(0, f.origin.x), b.size.width - f.size.width);
    f.origin.y = MIN(MAX(0, f.origin.y), b.size.height - f.size.height);
    _rectFinal = f;
    _rectBox.frame = f;
    [self refreshRectPreview];
}

- (void)rectNudgePressed:(UILongPressGestureRecognizer *)g {
    UIButton *btn = (UIButton *)g.view;
    if (g.state == UIGestureRecognizerStateBegan) {
        [self rectPreviewNudgeBy:btn.tag];
        [_nudgeTimer invalidate];
        __weak typeof(self) weak = self;
        _nudgeTimer = [NSTimer scheduledTimerWithTimeInterval:0.12 repeats:YES block:^(NSTimer *t) {
            [weak rectPreviewNudgeBy:btn.tag];
        }];
    } else if (g.state == UIGestureRecognizerStateEnded ||
               g.state == UIGestureRecognizerStateCancelled ||
               g.state == UIGestureRecognizerStateFailed) {
        [_nudgeTimer invalidate];
        _nudgeTimer = nil;
    }
}

- (void)cleanupRectPicker {
    [_nudgeTimer invalidate];
    _nudgeTimer = nil;
    [_rectPreview removeFromSuperview];
    _rectPreview = nil; _rectPreviewImage = nil; _rectSizeLabel = nil;
    UIWindow *w = _pickWindow;
    _pickWindow = nil;
    _pickRectCallback = nil;
    _rectBox = nil; _rectTip = nil; _rectPan = nil; _rectPinch = nil;
    _rectHandles = nil; _rectResizeCorner = 0;
    w.hidden = YES;
    _host.hidden = NO;
}

- (void)rectPreviewConfirm {
    CGRect r = _rectFinal;
    void (^cb)(CGRect) = _pickRectCallback;
    [self cleanupRectPicker];
    if (cb) cb(r);
}

- (void)rectPreviewCancel {
    [self cleanupRectPicker];
    [[ACFloatingPanel shared] flashToast:@"已取消框选，模板未改动"];
}

// 取色 / 截模板前把插件面板全部让开：遮罩、编辑窗、悬浮球都不能混进截图
- (void)reopenEditorForAction:(ACAction *)a index:(NSInteger)idx host:(UIWindow *)host {
    __weak typeof(self) weak = self;
    host.hidden = NO;
    [host makeKeyAndVisible];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [weak editActionFull:a index:idx];
    });
}

// 屏幕取色（v15 对齐原版）：直接进入「拖动十字准星 + 坐标菜单」，
// 准星拖到目标区域，菜单实时显示 X/Y、#HEX 与像素放大镜网格，再取消/确定。
- (void)captureColorAt:(CGPoint)p forAction:(ACAction *)a index:(NSInteger)idx {
    [self showColorMenuAtPoint:p action:a index:idx fromEditor:NO];
}

- (void)startColorPickForAction:(ACAction *)a index:(NSInteger)idx {
    CGRect b = [UIScreen mainScreen].bounds;
    CGPoint initial = CGPointMake(b.size.width * 0.30, b.size.height * 0.42);
    [self showColorMenuAtPoint:initial action:a index:idx fromEditor:YES];
}

- (void)showColorMenuAtPoint:(CGPoint)p action:(ACAction *)a
                       index:(NSInteger)idx fromEditor:(BOOL)fromEditor {
    [self cleanupColorMenu];
    _colorMenuAction = a;
    _colorMenuIndex = idx;
    _colorMenuPoint = p;
    _colorMenuFromEditor = fromEditor;
    UIWindow *host = _host;
    host.hidden = YES;
    __weak typeof(self) weak = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        ACRecognition *r = [ACRecognition shared];
        _colorMenuShot = [r freshScreenshot];
        [weak buildColorMenu];
    });
}

// 蓝色圆圈十字准星（v21：去红框、外圆加大、线条收细，代码绘制不依赖图片资源）
static UIImage *ACCrosshairImage(void) {
    static UIImage *img = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        CGSize s = CGSizeMake(44, 44);
        UIGraphicsBeginImageContextWithOptions(s, NO, 0);
        CGContextRef c = UIGraphicsGetCurrentContext();
        [[UIColor colorWithRed:0.18 green:0.72 blue:0.95 alpha:1] setStroke];
        CGContextSetLineWidth(c, 1.4);
        CGContextStrokeEllipseInRect(c, CGRectMake(2, 2, 40, 40));
        CGContextMoveToPoint(c, 22, 9);  CGContextAddLineToPoint(c, 22, 35);
        CGContextMoveToPoint(c, 9, 22);  CGContextAddLineToPoint(c, 35, 22);
        CGContextStrokePath(c);
        img = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
    });
    return img;
}

static const CGFloat kACColorCell = 14.0;   // 放大镜每物理像素 14pt（13×13=182pt，贴近原版比例且不与按钮重叠）
static const NSInteger kACColorHalf = 6;    // 13×13 格，中心为第 6 格

- (UIColor *)acColorFromRGB:(uint32_t)rgb {
    return [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0
                           green:((rgb >> 8) & 0xFF) / 255.0
                            blue:(rgb & 0xFF) / 255.0 alpha:1.0];
}

- (void)buildColorMenu {
    CGRect b = [UIScreen mainScreen].bounds;
    CGFloat cw = 250, ch = 386;
    UIWindow *w = [[UIWindow alloc] initWithFrame:b];
    w.windowLevel = UIWindowLevelAlert + 60;
    // 不整体压暗：否则准星下肉眼看到的颜色比取到的颜色暗 35%，与预览色块/#HEX 对不上（对齐原版明亮背景）
    w.backgroundColor = [UIColor clearColor];
    w.rootViewController = [[UIViewController alloc] init];
    w.hidden = NO;
    w.accessibilityIdentifier = @"LBB5_AC_WINDOW";
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) { w.windowScene = (UIWindowScene *)scene; break; }
        }
    }
    // 坐标菜单靠右上，给左侧屏幕留出拖动准星的空间（对齐原版布局）
    CGFloat cardX = MAX(8, b.size.width - cw - 10);
    CGFloat cardY = 60;
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake(cardX, cardY, cw, ch)];
    card.backgroundColor = [UIColor colorWithWhite:0.22 alpha:0.97];
    card.layer.cornerRadius = 14;
    card.clipsToBounds = YES;
    [w addSubview:card];

    // 可拖动十字准星：v21 去掉外围红色标记窗，仅保留放大的细线蓝圈十字；60×60 透明触摸区中心对齐
    UIView *cross = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 60, 60)];
    cross.backgroundColor = [UIColor clearColor];   // 准星内部保持透明，不污染目标像素颜色
    UIImageView *crossIcon = [[UIImageView alloc] initWithImage:ACCrosshairImage()];
    crossIcon.frame = CGRectMake(8, 8, 44, 44);
    [cross addSubview:crossIcon];
    UIPanGestureRecognizer *crossPan = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(colorCrosshairPanned:)];
    [cross addGestureRecognizer:crossPan];
    [w addSubview:cross];
    _colorCrosshair = cross;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(14, 10, cw - 28, 24)];
    title.text = @"坐标菜单";
    title.textColor = [UIColor whiteColor];
    title.font = [UIFont boldSystemFontOfSize:15];
    [card addSubview:title];

    _colorMenuXY = [[UILabel alloc] initWithFrame:CGRectMake(14, 40, cw - 28, 28)];
    _colorMenuXY.font = [UIFont systemFontOfSize:13];
    _colorMenuXY.textColor = [UIColor whiteColor];
    _colorMenuXY.backgroundColor = [UIColor colorWithWhite:0.30 alpha:1];
    _colorMenuXY.layer.cornerRadius = 7;
    _colorMenuXY.textAlignment = NSTextAlignmentCenter;
    [card addSubview:_colorMenuXY];

    _colorMenuSwatch = [[UIView alloc] initWithFrame:CGRectMake(14, 76, 34, 26)];
    _colorMenuSwatch.layer.cornerRadius = 6;
    _colorMenuSwatch.layer.borderWidth = 0.6;
    _colorMenuSwatch.layer.borderColor = [UIColor colorWithWhite:0.75 alpha:1].CGColor;
    [card addSubview:_colorMenuSwatch];

    _colorMenuHex = [[UILabel alloc] initWithFrame:CGRectMake(56, 76, cw - 70, 26)];
    _colorMenuHex.font = [UIFont systemFontOfSize:13];
    _colorMenuHex.textColor = [UIColor whiteColor];
    _colorMenuHex.backgroundColor = [UIColor colorWithWhite:0.30 alpha:1];
    _colorMenuHex.layer.cornerRadius = 7;
    _colorMenuHex.textAlignment = NSTextAlignmentCenter;
    [card addSubview:_colorMenuHex];

    CGFloat gs = kACColorCell * (kACColorHalf * 2 + 1);
    CGFloat gx = (cw - gs) / 2;
    _colorMenuGrid = [[UIImageView alloc] initWithFrame:CGRectMake(gx, 112, gs, gs)];
    _colorMenuGrid.backgroundColor = [UIColor colorWithWhite:0.85 alpha:1];
    _colorMenuGrid.layer.borderWidth = 1;
    _colorMenuGrid.layer.borderColor = [UIColor colorWithWhite:0.6 alpha:1].CGColor;
    _colorMenuGrid.clipsToBounds = YES;
    _colorMenuGrid.userInteractionEnabled = YES;
    [card addSubview:_colorMenuGrid];

    // 中心标记：小方框（白框 + 黑色外阴影），深浅底色上都看得清，贴近原版
    CGFloat mark = 8.0;
    CGFloat markOrigin = kACColorCell * kACColorHalf + (kACColorCell - mark) / 2;
    _colorMenuCursor = [[UIView alloc] initWithFrame:
        CGRectMake(markOrigin, markOrigin, mark, mark)];
    _colorMenuCursor.layer.borderWidth = 1.5;
    _colorMenuCursor.layer.borderColor = [UIColor whiteColor].CGColor;
    _colorMenuCursor.layer.shadowColor = [UIColor blackColor].CGColor;
    _colorMenuCursor.layer.shadowOpacity = 0.9;
    _colorMenuCursor.layer.shadowRadius = 1;
    _colorMenuCursor.layer.shadowOffset = CGSizeZero;
    _colorMenuCursor.userInteractionEnabled = NO;
    [_colorMenuGrid addSubview:_colorMenuCursor];

    UIPanGestureRecognizer *gp = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(colorMenuGridPanned:)];
    [_colorMenuGrid addGestureRecognizer:gp];

    // 逐像素四向微调：单击 1 物理像素，长按 0.12s 连续微调
    NSArray<NSString *> *arrows = @[@"↑", @"↓", @"←", @"→"];
    for (NSInteger i = 0; i < 4; i++) {
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
        btn.frame = CGRectMake(20 + i * 54, 112 + gs + 6, 44, 26);
        [btn setTitle:arrows[i] forState:UIControlStateNormal];
        [btn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        btn.backgroundColor = [UIColor colorWithWhite:0.32 alpha:1];
        btn.layer.cornerRadius = 6;
        btn.tag = 301 + i;
        UILongPressGestureRecognizer *hold = [[UILongPressGestureRecognizer alloc]
            initWithTarget:self action:@selector(colorNudgePressed:)];
        hold.minimumPressDuration = 0.0;
        [btn addGestureRecognizer:hold];
        [card addSubview:btn];
    }

    UIButton *cancel = [UIButton buttonWithType:UIButtonTypeSystem];
    cancel.frame = CGRectMake(14, ch - 52, (cw - 36) / 2, 38);
    [cancel setTitle:@"取消" forState:UIControlStateNormal];
    [cancel setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    cancel.backgroundColor = [UIColor colorWithWhite:0.32 alpha:1];
    cancel.layer.cornerRadius = 8;
    [cancel addTarget:self action:@selector(colorMenuCancel) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:cancel];

    UIButton *ok = [UIButton buttonWithType:UIButtonTypeSystem];
    ok.frame = CGRectMake(22 + (cw - 36) / 2, ch - 52, (cw - 36) / 2, 38);
    [ok setTitle:@"确定" forState:UIControlStateNormal];
    [ok setTitleColor:[UIColor colorWithRed:0.20 green:0.14 blue:0.02 alpha:1] forState:UIControlStateNormal];
    ok.backgroundColor = ACBlue;
    ok.layer.cornerRadius = 8;
    [ok addTarget:self action:@selector(colorMenuConfirm) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:ok];

    _colorPickWindow = w;
    _colorMenuCard = card;
    [self refreshColorMenu];
}

- (void)refreshColorMenu {
    if (!_colorMenuCard || !_colorMenuShot) return;
    if (_colorCrosshair) _colorCrosshair.center = _colorMenuPoint;
    ACRecognition *r = [ACRecognition shared];
    uint32_t rgb = [r rgbAtPoint:_colorMenuPoint image:_colorMenuShot];
    _colorMenuXY.text = [NSString stringWithFormat:@"X: %.0f  Y: %.0f",
                         _colorMenuPoint.x, _colorMenuPoint.y];
    _colorMenuHex.text = [NSString stringWithFormat:@"#%06lX", (long)rgb];
    _colorMenuSwatch.backgroundColor = [self acColorFromRGB:rgb];

    // v20 决定性修复：旧实现把整张 1290×2796 截图放大 14 倍后，用 (6-cx)*14 / (6-cy)*14
    // 的巨大负偏移 CGContextDrawImage 进 182×182 小上下文，设备像素偏移达 -76356，
    // 超出 Quartz 16.16 定点坐标范围（±32767）→ 画面上下翻转并错位到屏内任意区域，
    // 所以放大网格显示的完全不是准星下的像素；而 HEX/色块走 rgbAtPoint 反而是对的。
    // 改为先裁出准星周围 13×13 原始像素，再逐格用与 HEX 完全相同的 rgbAtPoint 取色绘制，
    // 彻底去掉大偏移与 CGContextDrawImage 的方向歧义，保证网格中心格 == HEX 值。
    CGImageRef cg = _colorMenuShot.CGImage;
    if (!cg) return;
    CGFloat scale = _colorMenuShot.scale > 0 ? _colorMenuShot.scale : 1.0;
    NSInteger sidePx = kACColorHalf * 2 + 1;
    NSInteger W = (NSInteger)CGImageGetWidth(cg), H = (NSInteger)CGImageGetHeight(cg);
    if (W < sidePx || H < sidePx) return;
    NSInteger cx = (NSInteger)round(_colorMenuPoint.x * scale);
    NSInteger cy = (NSInteger)round(_colorMenuPoint.y * scale);
    NSInteger x0 = MAX(0, MIN(cx - kACColorHalf, W - sidePx));
    NSInteger y0 = MAX(0, MIN(cy - kACColorHalf, H - sidePx));
    CGImageRef sub = CGImageCreateWithImageInRect(cg, CGRectMake(x0, y0, sidePx, sidePx));
    if (!sub) return;
    UIImage *crop = [UIImage imageWithCGImage:sub scale:1.0 orientation:UIImageOrientationUp];
    CGImageRelease(sub);

    CGFloat side = kACColorCell * sidePx;
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(side, side), YES, [UIScreen mainScreen].scale);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    for (NSInteger j = 0; j < sidePx; j++) {
        for (NSInteger i = 0; i < sidePx; i++) {
            uint32_t c = [r rgbAtPoint:CGPointMake(i, j) image:crop];
            UIColor *col = [UIColor colorWithRed:((c >> 16) & 0xFF) / 255.0
                                           green:((c >> 8) & 0xFF) / 255.0
                                            blue:(c & 0xFF) / 255.0 alpha:1];
            CGContextSetFillColorWithColor(ctx, col.CGColor);
            CGContextFillRect(ctx, CGRectMake(i * kACColorCell, j * kACColorCell,
                                              kACColorCell + 0.5, kACColorCell + 0.5));
        }
    }
    UIImage *zoom = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    _colorMenuGrid.image = zoom;
}

// 宿主界面随时可能弹窗/刷新：只靠打开取色菜单时截的一张图，准星移到新弹窗上会读到旧壁纸颜色。
// 拖动/微调时重截实时屏幕（取色窗带 LBB5_AC_WINDOW 标记，screenshot 会自动跳过），保证预览色与准星下颜色一致。
- (void)recaptureColorMenuShot {
    UIImage *shot = [[ACRecognition shared] freshScreenshot];
    if (shot) _colorMenuShot = shot;
    _colorLastCaptureTime = CFAbsoluteTimeGetCurrent();
    [self refreshColorMenu];
}

- (void)colorCrosshairPanned:(UIPanGestureRecognizer *)g {
    CGPoint t = [g translationInView:_colorPickWindow];
    CGPoint p = _colorMenuPoint;
    p.x += t.x; p.y += t.y;
    CGRect b = [UIScreen mainScreen].bounds;
    _colorMenuPoint = CGPointMake(MIN(MAX(p.x, 0), b.size.width),
                                  MIN(MAX(p.y, 0), b.size.height));
    [g setTranslation:CGPointZero inView:_colorPickWindow];
    BOOL ended = (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled);
    if (ended || CFAbsoluteTimeGetCurrent() - _colorLastCaptureTime >= 0.06) [self recaptureColorMenuShot];
    else [self refreshColorMenu];
    // 松手后宿主动画可能再 settling 一帧，80ms 后补一次实时重截（菜单已关或换动作则作废）
    if (ended) {
        ACAction *act = _colorMenuAction;
        __weak typeof(self) weak = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            __strong typeof(weak) strong = weak;
            if (!strong || !strong->_colorMenuCard || strong->_colorMenuAction != act) return;
            [strong recaptureColorMenuShot];
        });
    }
}

- (void)colorMenuGridPanned:(UIPanGestureRecognizer *)g {
    CGPoint loc = [g locationInView:_colorMenuGrid];
    NSInteger col = MAX(0, MIN(kACColorHalf * 2, (NSInteger)floor(loc.x / kACColorCell)));
    NSInteger row = MAX(0, MIN(kACColorHalf * 2, (NSInteger)floor(loc.y / kACColorCell)));
    CGFloat scale = _colorMenuShot.scale > 0 ? _colorMenuShot.scale : 1.0;
    CGFloat cx = round(_colorMenuPoint.x * scale) + (col - kACColorHalf);
    CGFloat cy = round(_colorMenuPoint.y * scale) + (row - kACColorHalf);
    CGRect b = [UIScreen mainScreen].bounds;
    _colorMenuPoint = CGPointMake(MIN(MAX(cx / scale, 0), b.size.width),
                                  MIN(MAX(cy / scale, 0), b.size.height));
    BOOL ended = (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled);
    if (ended || CFAbsoluteTimeGetCurrent() - _colorLastCaptureTime >= 0.06) [self recaptureColorMenuShot];
    else [self refreshColorMenu];
}

- (void)colorNudgePressed:(UILongPressGestureRecognizer *)g {
    NSInteger dir = g.view.tag - 301;   // 0上 1下 2左 3右
    if (g.state == UIGestureRecognizerStateBegan) {
        _colorNudgeDir = dir;
        [self colorMenuNudgeOnce:dir];
        [_colorNudgeTimer invalidate];
        __weak typeof(self) weak = self;
        _colorNudgeTimer = [NSTimer scheduledTimerWithTimeInterval:0.12 repeats:YES block:^(NSTimer *t) {
            __strong typeof(weak) strongSelf = weak;
            if (!strongSelf) { [t invalidate]; return; }
            [strongSelf colorMenuNudgeOnce:strongSelf->_colorNudgeDir];
        }];
    } else if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) {
        [_colorNudgeTimer invalidate];
        _colorNudgeTimer = nil;
    }
}

- (void)colorMenuNudgeOnce:(NSInteger)dir {
    CGFloat scale = _colorMenuShot.scale > 0 ? _colorMenuShot.scale : 1.0;
    CGPoint p = _colorMenuPoint;
    switch (dir) {
        case 0: p.y -= 1.0 / scale; break;
        case 1: p.y += 1.0 / scale; break;
        case 2: p.x -= 1.0 / scale; break;
        case 3: p.x += 1.0 / scale; break;
    }
    CGRect b = [UIScreen mainScreen].bounds;
    _colorMenuPoint = CGPointMake(MIN(MAX(p.x, 0), b.size.width),
                                  MIN(MAX(p.y, 0), b.size.height));
    [self recaptureColorMenuShot];
}

- (void)cleanupColorMenu {
    [_colorNudgeTimer invalidate];
    _colorNudgeTimer = nil;
    _colorPickWindow.hidden = YES;
    _colorPickWindow = nil;
    _colorMenuCard = nil;
    _colorMenuGrid = nil;
    _colorCrosshair = nil;
    _colorMenuShot = nil;
    _colorMenuAction = nil;
}

- (void)colorMenuCancel {
    BOOL fromEditor = _colorMenuFromEditor;
    ACAction *a = _colorMenuAction;
    NSInteger idx = _colorMenuIndex;
    [self cleanupColorMenu];
    _host.hidden = NO;
    if (fromEditor) [self showColorEditorForAction:a index:idx];
    else [self editActionFull:a index:idx];
}

- (void)colorMenuConfirm {
    ACAction *a = _colorMenuAction;
    NSInteger idx = _colorMenuIndex;
    BOOL fromEditor = _colorMenuFromEditor;
    [self recaptureColorMenuShot];   // 确认瞬间再截一次，写入的颜色与当前屏幕一致
    uint32_t rgb = _colorMenuShot ? [[ACRecognition shared] rgbAtPoint:_colorMenuPoint image:_colorMenuShot] : 0;
    CGPoint p = _colorMenuPoint;
    [a.colorPoints addObject:[NSValue valueWithCGPoint:p]];
    [a.colorValues addObject:@(rgb)];
    [[ACConfig shared] saveCurrentIfNeeded];
    [self cleanupColorMenu];
    _host.hidden = NO;
    [[ACFloatingPanel shared] flashToast:
        [NSString stringWithFormat:@"已取色 #%06lX @(%.0f, %.0f)", (long)rgb, p.x, p.y]];
    if (fromEditor) [self showColorEditorForAction:a index:idx];
    else [self editActionFull:a index:idx];
}

#pragma mark - 识色动作编辑面板（对齐原版颜色列表 UI）

- (void)closeColorEditorWindow {
    _colorEditorWindow.hidden = YES;
    _colorEditorWindow = nil;
    _colorEditorCard = nil;
}

- (void)showColorEditorForAction:(ACAction *)a index:(NSInteger)idx {
    [self closeColorEditorWindow];
    _colorEditorAction = a;
    _colorEditorIndex = idx;
    CGRect b = [UIScreen mainScreen].bounds;
    CGFloat cw = MIN(300.0, b.size.width - 32);
    CGFloat ch = MIN(520.0, b.size.height - 60);
    UIWindow *w = [[UIWindow alloc] initWithFrame:b];
    w.windowLevel = UIWindowLevelAlert + 55;
    w.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.35];
    w.rootViewController = [[UIViewController alloc] init];
    w.hidden = NO;
    w.accessibilityIdentifier = @"LBB5_AC_WINDOW";
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) { w.windowScene = (UIWindowScene *)scene; break; }
        }
    }
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake((b.size.width - cw) / 2,
                                                            (b.size.height - ch) / 2, cw, ch)];
    card.backgroundColor = [UIColor colorWithWhite:0.22 alpha:0.97];
    card.layer.cornerRadius = 14;
    card.clipsToBounds = YES;
    [w addSubview:card];
    _colorEditorWindow = w;
    _colorEditorCard = card;

    UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:CGRectMake(0, 0, cw, ch - 54)];
    [card addSubview:scroll];
    scroll.tag = 700;

    UIButton *cancel = [UIButton buttonWithType:UIButtonTypeSystem];
    cancel.frame = CGRectMake(14, ch - 48, (cw - 36) / 2, 36);
    [cancel setTitle:@"取消" forState:UIControlStateNormal];
    [cancel setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    cancel.backgroundColor = [UIColor colorWithWhite:0.32 alpha:1];
    cancel.layer.cornerRadius = 8;
    [cancel addTarget:self action:@selector(colorEditorCancel) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:cancel];

    UIButton *ok = [UIButton buttonWithType:UIButtonTypeSystem];
    ok.frame = CGRectMake(22 + (cw - 36) / 2, ch - 48, (cw - 36) / 2, 36);
    [ok setTitle:@"确定" forState:UIControlStateNormal];
    [ok setTitleColor:[UIColor colorWithRed:0.20 green:0.14 blue:0.02 alpha:1] forState:UIControlStateNormal];
    ok.backgroundColor = ACBlue;
    ok.layer.cornerRadius = 8;
    [ok addTarget:self action:@selector(colorEditorConfirm) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:ok];

    [self refreshColorEditorCard];
}

- (void)refreshColorEditorCard {
    if (!_colorEditorCard || !_colorEditorAction) return;
    ACAction *a = _colorEditorAction;
    UIScrollView *scroll = (UIScrollView *)[_colorEditorCard viewWithTag:700];
    if (!scroll) return;
    [scroll.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
    CGFloat cw = _colorEditorCard.frame.size.width;
    CGFloat y = 10;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(14, y, cw - 56, 24)];
    title.text = @"识色动作编辑";
    title.textColor = [UIColor whiteColor];
    title.font = [UIFont boldSystemFontOfSize:15];
    [scroll addSubview:title];
    UIButton *x = [UIButton buttonWithType:UIButtonTypeSystem];
    x.frame = CGRectMake(cw - 40, y, 28, 28);
    [x setTitle:@"✕" forState:UIControlStateNormal];
    [x setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    x.backgroundColor = [UIColor colorWithWhite:0.34 alpha:1];
    x.layer.cornerRadius = 14;
    [x addTarget:self action:@selector(colorEditorCancel) forControlEvents:UIControlEventTouchUpInside];
    [scroll addSubview:x];
    y += 34;

    // 「不点击 / 点击」切换（对应 clickTargetOnSuccess）
    NSArray<NSString *> *titles = @[@"不点击", @"点击"];
    for (NSInteger i = 0; i < 2; i++) {
        BOOL active = (i == 1) == a.clickTargetOnSuccess;
        UIButton *seg = [UIButton buttonWithType:UIButtonTypeSystem];
        seg.frame = CGRectMake(14 + i * (cw - 28) / 2, y, (cw - 28) / 2, 30);
        [seg setTitle:titles[i] forState:UIControlStateNormal];
        [seg setTitleColor:active ? [UIColor colorWithRed:0.20 green:0.14 blue:0.02 alpha:1]
                                : [UIColor whiteColor] forState:UIControlStateNormal];
        seg.backgroundColor = active ? [UIColor whiteColor] : [UIColor colorWithWhite:0.30 alpha:1];
        seg.layer.cornerRadius = 7;
        seg.tag = 401 + i;
        [seg addTarget:self action:@selector(colorEditorClickToggle:) forControlEvents:UIControlEventTouchUpInside];
        [scroll addSubview:seg];
    }
    y += 40;

    UILabel *subLb = [[UILabel alloc] initWithFrame:CGRectMake(14, y, cw - 28, 18)];
    subLb.text = @"识别成功后动作";
    subLb.textColor = [UIColor colorWithWhite:0.78 alpha:1];
    subLb.font = [UIFont systemFontOfSize:12];
    [scroll addSubview:subLb];
    y += 20;
    UIButton *subBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    subBtn.frame = CGRectMake(14, y, cw - 28, 30);
    [subBtn setTitle:[NSString stringWithFormat:@"已设置 %lu 个，点击编辑  >",
                      (unsigned long)a.successActions.count] forState:UIControlStateNormal];
    [subBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    subBtn.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    subBtn.titleEdgeInsets = UIEdgeInsetsMake(0, 10, 0, 0);
    subBtn.backgroundColor = [UIColor colorWithWhite:0.30 alpha:1];
    subBtn.layer.cornerRadius = 7;
    [subBtn addTarget:self action:@selector(colorEditorOpenSuccess) forControlEvents:UIControlEventTouchUpInside];
    [scroll addSubview:subBtn];
    y += 40;

    // 颜色列表：色块 + 序号/#HEX + 归一化坐标 + 红色删除
    NSInteger n = MIN(a.colorPoints.count, a.colorValues.count);
    CGRect b = [UIScreen mainScreen].bounds;
    for (NSInteger i = 0; i < n; i++) {
        CGPoint p = [a.colorPoints[i] CGPointValue];
        uint32_t rgb = [a.colorValues[i] unsignedIntValue];
        UIView *row = [[UIView alloc] initWithFrame:CGRectMake(14, y, cw - 28, 44)];
        row.backgroundColor = [UIColor colorWithWhite:0.30 alpha:1];
        row.layer.cornerRadius = 7;
        [scroll addSubview:row];
        UIView *sw = [[UIView alloc] initWithFrame:CGRectMake(8, 8, 28, 28)];
        sw.backgroundColor = [self acColorFromRGB:rgb];
        sw.layer.cornerRadius = 5;
        sw.layer.borderWidth = 0.6;
        sw.layer.borderColor = [UIColor colorWithWhite:0.8 alpha:1].CGColor;
        [row addSubview:sw];
        UILabel *info = [[UILabel alloc] initWithFrame:CGRectMake(44, 2, cw - 106, 40)];
        info.numberOfLines = 2;
        info.textColor = [UIColor whiteColor];
        info.font = [UIFont systemFontOfSize:11];
        info.text = [NSString stringWithFormat:@"%ld: #%06lX\n坐标: %.2f %.2f",
                     (long)i + 1, (long)rgb,
                     b.size.width > 0 ? p.x / b.size.width : 0,
                     b.size.height > 0 ? p.y / b.size.height : 0];
        [row addSubview:info];
        UIButton *del = [UIButton buttonWithType:UIButtonTypeSystem];
        del.frame = CGRectMake(cw - 72, 8, 26, 28);
        [del setTitle:@"✕" forState:UIControlStateNormal];
        [del setTitleColor:[UIColor colorWithRed:1.0 green:0.32 blue:0.30 alpha:1]
                  forState:UIControlStateNormal];
        del.tag = 500 + i;
        [del addTarget:self action:@selector(colorEditorRemoveColor:) forControlEvents:UIControlEventTouchUpInside];
        [row addSubview:del];
        y += 50;
    }
    UIButton *add = [UIButton buttonWithType:UIButtonTypeSystem];
    add.frame = CGRectMake(14, y, cw - 28, 34);
    [add setTitle:[NSString stringWithFormat:@"已选 %ld 色，点击继续添加", (long)n]
         forState:UIControlStateNormal];
    [add setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    add.backgroundColor = [UIColor colorWithWhite:0.30 alpha:1];
    add.layer.cornerRadius = 7;
    [add addTarget:self action:@selector(colorEditorAddColor) forControlEvents:UIControlEventTouchUpInside];
    [scroll addSubview:add];
    y += 44;

    // 基础参数（对齐原版：备注 / 执行次数 / 每次动作等待时间 / 相似度容差 / 超时）
    NSArray<NSString *> *labels = @[@"备注", @"执行次数", @"每次动作等待时间(毫秒)",
                                    @"相似度容差(0~1)", @"等待超时(毫秒，0=全局)"];
    NSArray<NSString *> *values = @[a.note ?: @"",
                                    [NSString stringWithFormat:@"%ld", (long)a.repeatCount],
                                    [NSString stringWithFormat:@"%ld", (long)a.perActionWaitMs],
                                    [NSString stringWithFormat:@"%.2f", a.similarity],
                                    [NSString stringWithFormat:@"%ld", (long)a.timeoutMs]];
    for (NSInteger i = 0; i < labels.count; i++) {
        UILabel *lb = [[UILabel alloc] initWithFrame:CGRectMake(14, y, cw - 28, 16)];
        lb.text = labels[i];
        lb.textColor = [UIColor colorWithWhite:0.78 alpha:1];
        lb.font = [UIFont systemFontOfSize:11];
        [scroll addSubview:lb];
        y += 18;
        UITextField *tf = [[UITextField alloc] initWithFrame:CGRectMake(14, y, cw - 28, 30)];
        tf.text = values[i];
        tf.tag = 600 + i;
        tf.textColor = [UIColor whiteColor];
        tf.font = [UIFont systemFontOfSize:13];
        tf.backgroundColor = [UIColor colorWithWhite:0.30 alpha:1];
        tf.layer.cornerRadius = 7;
        tf.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 8, 1)];
        tf.leftViewMode = UITextFieldViewModeAlways;
        [scroll addSubview:tf];
        y += 38;
    }
    scroll.contentSize = CGSizeMake(cw, y + 8);
}

- (void)colorEditorClickToggle:(UIButton *)sender {
    ACAction *a = _colorEditorAction;
    a.clickTargetOnSuccess = (sender.tag == 402);
    [[ACConfig shared] saveCurrentIfNeeded];
    [self refreshColorEditorCard];
}

- (void)colorEditorOpenSuccess {
    ACAction *a = _colorEditorAction;
    [self closeColorEditorWindow];
    _host.hidden = NO;
    [self openSuccessActionsFor:a];
}

- (void)colorEditorAddColor {
    ACAction *a = _colorEditorAction;
    NSInteger idx = _colorEditorIndex;
    [self closeColorEditorWindow];
    // 直接拖十字准星取色（不再先点一下屏幕）
    [self startColorPickForAction:a index:idx];
}

- (void)colorEditorRemoveColor:(UIButton *)sender {
    ACAction *a = _colorEditorAction;
    NSInteger i = sender.tag - 500;
    if (i >= 0 && i < (NSInteger)a.colorPoints.count) [a.colorPoints removeObjectAtIndex:i];
    if (i >= 0 && i < (NSInteger)a.colorValues.count) [a.colorValues removeObjectAtIndex:i];
    [[ACConfig shared] saveCurrentIfNeeded];
    [self refreshColorEditorCard];
}

- (NSString *)colorEditorField:(NSInteger)tag {
    UITextField *tf = (UITextField *)[_colorEditorCard viewWithTag:tag];
    return tf ? (tf.text ?: @"") : @"";
}

- (void)colorEditorConfirm {
    ACAction *a = _colorEditorAction;
    NSString *note = [self colorEditorField:600];
    if (note.length) a.note = note;
    NSString *rep = [self colorEditorField:601];
    if (rep.length) a.repeatCount = MAX(1, [rep integerValue]);
    NSString *wait = [self colorEditorField:602];
    if (wait.length) a.perActionWaitMs = MAX(0, [wait integerValue]);
    NSString *sim = [self colorEditorField:603];
    if (sim.length) a.similarity = MIN(1.0, MAX(0.05, [sim doubleValue]));
    NSString *to = [self colorEditorField:604];
    if (to.length) a.timeoutMs = MAX(0, [to integerValue]);
    [[ACConfig shared] saveCurrentIfNeeded];
    [self closeColorEditorWindow];
    _host.hidden = NO;
    [self reload];
}

- (void)colorEditorCancel {
    [self closeColorEditorWindow];
    _host.hidden = NO;
    [self reload];
}

// 屏幕框选 → 裁图 → base64 模板（不限制搜索区域，图案位置变了也能全屏找到）
- (void)captureTemplateInRect:(CGRect)r forAction:(ACAction *)a index:(NSInteger)idx {
    UIWindow *host = _host;
    host.hidden = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        ACRecognition *rec = [ACRecognition shared];
        UIImage *shot = [rec screenshot];
        NSString *b64 = [rec templateBase64ForRect:r image:shot];
        if (b64.length) {
            // 新模板自动覆盖原模板，不再累积多张，也无需「清空所有模板」
            [a.imageBase64 removeAllObjects];
            [a.imageBase64 addObject:b64];
            [[ACConfig shared] saveCurrentIfNeeded];
            [[ACFloatingPanel shared] flashToast:[NSString stringWithFormat:
                @"模板已替换（%.0f×%.0f pt），新模板自动覆盖原模板\n请用「识图测试」验证，别只框纯色",
                r.size.width, r.size.height]];
        } else {
            [[ACFloatingPanel shared] flashToast:@"截屏失败，请重新框选一次（区域别太小）"];
        }
        [self reopenEditorForAction:a index:idx host:host];
    });
}

#pragma mark - 各类型编辑

// 旧版四框编辑器已废弃：所有动作统一走 editActionFull（手机端框选识图 / 屏幕取色都在这里）。
// 保留这个入口只是防止还有旧调用，绝不能再弹「暂不支持手机端制作」。
- (void)editAction:(ACAction *)a index:(NSInteger)idx {
    [self editActionFull:a index:idx];
}

#pragma mark - 添加动作

- (void)addAction {
    BOOL sub = _listStack.count > 0;
    // 菜单只留动作名，不放括号说明/顶部提示，避免小屏上文字贴边拥挤
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:
        (sub ? @"添加成功后动作" : @"添加动作")
        message:nil
        preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weak = self;
    NSDictionary *types = @{@"点击": @(ACActionTypeTap),
                            @"双击": @(ACActionTypeDoubleTap),
                            @"长按": @(ACActionTypeLongPress),
                            @"滑动": @(ACActionTypeSwipe),
                            @"等待": @(ACActionTypeWait),
                            @"识图": @(ACActionTypeFindImage),
                            @"识色": @(ACActionTypeFindColor),
                            @"识字": @(ACActionTypeFindText),
                            @"录制回放": @(ACActionTypeRecord),
                            @"停止": @(ACActionTypeStop)};
    // 字典遍历无序，菜单用固定顺序，把「停止」放在最后
    NSArray<NSString *> *order = @[@"点击", @"双击", @"长按", @"滑动", @"等待",
                                   @"识图", @"识色", @"识字", @"录制回放", @"停止"];
    for (NSString *name in order) {
        [ac addAction:[UIAlertAction actionWithTitle:name style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *t) {
                ACAction *a = [[ACAction alloc] init];
                a.type = (ACActionType)[types[name] integerValue];
                a.note = @"";   // 描述留空，列表/日志自动回退为动作类型名；在完整编辑器里可填自定义描述
                if (a.type == ACActionTypeTap) {
                    a.x = [UIScreen mainScreen].bounds.size.width / 2;
                    a.y = [UIScreen mainScreen].bounds.size.height / 2;
                    a.hasCoordinate = YES;
                }
                // 识别类动作给一套开箱即用的默认值：
                // 识图成功后点击、阈值别太高（0.85 的 NCC 在真实屏幕上几乎永远达不到）、中文走精确档
                if (a.type == ACActionTypeFindText || a.type == ACActionTypeFindImage ||
                    a.type == ACActionTypeFindColor) {
                    a.clickTargetOnSuccess = YES;
                    a.similarity = (a.type == ACActionTypeFindText) ? 0.30 : 0.75;
                }
                if (a.type == ACActionTypeFindText) a.preciseText = YES;
                [[self currentActions] addObject:a];
                [[ACConfig shared] saveCurrentIfNeeded];
                NSInteger idx = (NSInteger)[self currentActions].count - 1;
                [weak reload];
                if (a.type == ACActionTypeRecord) [weak startRecordingFor:a];
                else [weak editActionFull:a index:idx];   // 完整编辑器（含手机端框选识图/取色）
            }]];
    }
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    ac.popoverPresentationController.sourceView = _panel;
    [_host.rootViewController presentViewController:ac animated:YES completion:^{ ACApplyAlertTint(ac); }];
}

#pragma mark - 完整动作编辑器（v2：九种动作 / 频率 / 选点 / 识图识色 / 复制）

static NSString *ACPointsToString(NSArray<NSValue *> *pts) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSValue *v in pts) {
        CGPoint p = v.CGPointValue;
        [out addObject:[NSString stringWithFormat:@"%.0f,%.0f", p.x, p.y]];
    }
    return [out componentsJoinedByString:@";"];
}
static NSArray *ACPointsFromString(NSString *s) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *seg in [s componentsSeparatedByCharactersInSet:
         [NSCharacterSet characterSetWithCharactersInString:@";；"]]) {
        NSArray *xy = [seg componentsSeparatedByCharactersInSet:
                       [NSCharacterSet characterSetWithCharactersInString:@",，"]];
        if (xy.count >= 2) [out addObject:[NSValue valueWithCGPoint:
            CGPointMake([xy[0] doubleValue], [xy[1] doubleValue])]];
    }
    return out;
}
static NSString *ACRectsToString(NSArray<NSValue *> *rects) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSValue *v in rects) {
        CGRect r = v.CGRectValue;
        [out addObject:[NSString stringWithFormat:@"%.0f,%.0f,%.0f,%.0f",
                        r.origin.x, r.origin.y, r.size.width, r.size.height]];
    }
    return [out componentsJoinedByString:@";"];
}
static NSArray *ACRectsFromString(NSString *s) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *seg in [s componentsSeparatedByCharactersInSet:
         [NSCharacterSet characterSetWithCharactersInString:@";；"]]) {
        NSArray *p = [seg componentsSeparatedByCharactersInSet:
                      [NSCharacterSet characterSetWithCharactersInString:@",，"]];
        if (p.count >= 4) [out addObject:[NSValue valueWithCGRect:
            CGRectMake([p[0] doubleValue], [p[1] doubleValue], [p[2] doubleValue], [p[3] doubleValue])]];
    }
    return out;
}
static NSString *ACColorsToString(NSArray<NSNumber *> *colors) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSNumber *n in colors) [out addObject:[NSString stringWithFormat:@"%06lX", (long)n.integerValue]];
    return [out componentsJoinedByString:@","];
}
static NSArray *ACColorsFromString(NSString *s) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *t in [s componentsSeparatedByCharactersInSet:
         [NSCharacterSet characterSetWithCharactersInString:@",，"]]) {
        NSString *h = [t stringByTrimmingCharactersInSet:
            [NSCharacterSet characterSetWithCharactersInString:@"# "]];
        unsigned int v = 0;
        if (h.length == 6 && [[NSScanner scannerWithString:h] scanHexInt:&v])
            [out addObject:@(v)];
    }
    return out;
}

- (void)editActionFull:(ACAction *)a index:(NSInteger)idx {
    // 【v15】识色动作走原版同款可视化颜色列表面板（色块/#HEX/归一化坐标/删除/继续添加）
    if (a.type == ACActionTypeFindColor) {
        [self showColorEditorForAction:a index:idx];
        return;
    }
    NSString *head = [NSString stringWithFormat:@"第 %ld 个 · %@", (long)idx + 1, ACActionTypeName(a.type)];
    __weak typeof(self) weak = self;
    NSMutableArray *fields = [NSMutableArray array];
    void (^add)(NSString *, NSString *) = ^(NSString *label, NSString *val) {
        [fields addObject:@[label, val ?: @""]];
    };
    NSInteger hold = (a.type == ACActionTypeTap) ? a.tapHoldMs
                   : (a.type == ACActionTypeLongPress) ? a.longPressMs : a.doubleTapHoldMs;

    switch (a.type) {
        case ACActionTypeTap:
        case ACActionTypeDoubleTap:
        case ACActionTypeLongPress:
            add(@"坐标X", [NSString stringWithFormat:@"%.0f", a.x]);
            add(@"坐标Y", [NSString stringWithFormat:@"%.0f", a.y]);
            add(@"按下时长(毫秒)", [NSString stringWithFormat:@"%ld", (long)hold]);
            if (a.type == ACActionTypeDoubleTap)
                add(@"双击间隔(毫秒)", [NSString stringWithFormat:@"%ld", (long)a.doubleTapGapMs]);
            break;
        case ACActionTypeSwipe:
            add(@"滑动起点X", [NSString stringWithFormat:@"%.0f", a.swipeStart.x]);
            add(@"滑动起点Y", [NSString stringWithFormat:@"%.0f", a.swipeStart.y]);
            add(@"滑动终点X", [NSString stringWithFormat:@"%.0f", a.swipeEnd.x]);
            add(@"滑动终点Y", [NSString stringWithFormat:@"%.0f", a.swipeEnd.y]);
            add(@"滑动步数(越大越平滑)", [NSString stringWithFormat:@"%ld", (long)a.swipeSteps]);
            add(@"滑动时间(毫秒，越小越快)", [NSString stringWithFormat:@"%ld", (long)a.swipeDurationMs]);
            break;
        case ACActionTypeWait:
            add(@"等待时长(毫秒)", [NSString stringWithFormat:@"%ld", (long)a.waitMs]);
            break;
        case ACActionTypeFindText:
            add(@"要识别的文字(逗号分隔)", [a.texts componentsJoinedByString:@","]);
            add(@"识图成功后", a.clickTargetOnSuccess ? @"点击" : @"不点击");
            add(@"精确模式(1=精确 0=快速)", a.preciseText ? @"1" : @"0");
            add(@"相似度(0~1)", [NSString stringWithFormat:@"%.2f", a.similarity]);
            add(@"识别区域(x,y,w,h;...)", ACRectsToString(a.regions));
            break;
        case ACActionTypeFindColor:
            add(@"识色坐标(x,y;x,y)", ACPointsToString(a.colorPoints));
            add(@"目标颜色(十六进制,逗号分隔)", ACColorsToString(a.colorValues));
            add(@"相似度(0~1)", [NSString stringWithFormat:@"%.2f", a.similarity]);
            add(@"识图成功后", a.clickTargetOnSuccess ? @"点击" : @"不点击");
            break;
        case ACActionTypeFindImage:
            add(@"识别区域(x,y,w,h;...)", ACRectsToString(a.regions));
            add(@"相似度(0~1)", [NSString stringWithFormat:@"%.2f", a.similarity]);
            add(@"识图成功后", a.clickTargetOnSuccess ? @"点击" : @"不点击");
            break;
        case ACActionTypeRecord:
            add(@"回放倍数(1=原速)", [NSString stringWithFormat:@"%.2f", a.playbackSpeed]);
            break;
        case ACActionTypeStop:
            add(@"停止范围(1=结束整个脚本 0=只结束本轮)",
                [NSString stringWithFormat:@"%ld", (long)a.stopScope]);
            break;
    }
    NSInteger spec = (NSInteger)fields.count;
    // 每个动作都能设执行次数与点击频率（对应原版「执行次数/每次动作等待时间」）
    add(@"执行次数", [NSString stringWithFormat:@"%ld", (long)a.repeatCount]);
    add(@"每次动作等待(毫秒，点击频率)", [NSString stringWithFormat:@"%ld", (long)a.perActionWaitMs]);
    // 只有识别类动作需要「等多久没出现就跳下一个」，点击类给了也没用，不占弹窗位置
    BOOL hasTimeout = (a.type == ACActionTypeFindText ||
                       a.type == ACActionTypeFindImage ||
                       a.type == ACActionTypeFindColor);
    if (hasTimeout) {
        add(@"等待超时(毫秒，0=用全局)", [NSString stringWithFormat:@"%ld", (long)a.timeoutMs]);
    }
    NSInteger gen = hasTimeout ? 3 : 2;
    // 动作描述作为最后一个字段（不动前面字段下标）：显示在动作列表与执行日志，便于给每一步命名
    add(@"动作描述", a.note ?: @"");

    [self runEditor:head fields:fields
        onSave:^(NSArray<NSString *> *vals) {
            [weak applyEditFields:vals toAction:a specCount:spec];
        }
        extra:^(ACCompactAlert *ac) {
            // 离开弹窗去屏幕框选/取色/测试之前，先把框里改过的值写回动作，避免白填
            void (^commitFields)(void) = ^{
                NSMutableArray<NSString *> *vals = [NSMutableArray array];
                for (UITextField *tf in ac.textFields) [vals addObject:tf.text ?: @""];
                if ((NSInteger)vals.count >= spec + gen + 1) {
                    [weak applyEditFields:vals toAction:a specCount:spec];
                    [[ACConfig shared] saveCurrentIfNeeded];
                }
            };
            // —— 屏幕选点 ——
            void (^commitXY)(void) = ^{
                if (ac.textFields.count >= 2) {
                    NSString *sx = ac.textFields[0].text ?: @"";
                    NSString *sy = ac.textFields[1].text ?: @"";
                    if (sx.length) a.x = [sx doubleValue];   // 允许显式输入 0
                    if (sy.length) a.y = [sy doubleValue];
                    a.hasCoordinate = YES;
                }
            };
            if (a.type == ACActionTypeTap || a.type == ACActionTypeDoubleTap ||
                a.type == ACActionTypeLongPress) {
                [ac addAction:[ACCompactAction actionWithTitle:@"在屏幕上选点击坐标" style:UIAlertActionStyleDefault
                    handler:^(ACCompactAction *t) {
                        commitXY();
                        [ac dismissViewControllerAnimated:YES completion:^{
                            [weak pickPoint:^(CGPoint p) {
                                a.x = p.x; a.y = p.y;
                                [[ACConfig shared] saveCurrentIfNeeded];
                                [weak editActionFull:a index:idx];
                            }];
                        }];
                    }]];
                if (a.type == ACActionTypeTap) {
                    [ac addAction:[ACCompactAction actionWithTitle:@"追加多点坐标" style:UIAlertActionStyleDefault
                        handler:^(ACCompactAction *t) {
                            commitXY();
                            [ac dismissViewControllerAnimated:YES completion:^{
                                [weak pickPoint:^(CGPoint p) {
                                    [a.points addObject:[NSValue valueWithCGPoint:p]];
                                    [[ACConfig shared] saveCurrentIfNeeded];
                                    [weak editActionFull:a index:idx];
                                }];
                            }];
                        }]];
                    [ac addAction:[ACCompactAction actionWithTitle:@"清空多点坐标" style:UIAlertActionStyleDefault
                        handler:^(ACCompactAction *t) { [a.points removeAllObjects];
                            [[ACConfig shared] saveCurrentIfNeeded]; [weak editActionFull:a index:idx]; }]];
                }
            }
            if (a.type == ACActionTypeSwipe) {
                [ac addAction:[ACCompactAction actionWithTitle:@"选滑动起点" style:UIAlertActionStyleDefault
                    handler:^(ACCompactAction *t) {
                        [ac dismissViewControllerAnimated:YES completion:^{
                            [weak pickPoint:^(CGPoint p) { a.swipeStart = p;
                                [[ACConfig shared] saveCurrentIfNeeded]; [weak editActionFull:a index:idx]; }];
                        }];
                    }]];
                [ac addAction:[ACCompactAction actionWithTitle:@"选滑动终点" style:UIAlertActionStyleDefault
                    handler:^(ACCompactAction *t) {
                        [ac dismissViewControllerAnimated:YES completion:^{
                            [weak pickPoint:^(CGPoint p) { a.swipeEnd = p;
                                [[ACConfig shared] saveCurrentIfNeeded]; [weak editActionFull:a index:idx]; }];
                        }];
                    }]];
            }
            if (a.type == ACActionTypeFindColor) {
                [ac addAction:[ACCompactAction actionWithTitle:@"屏幕取色" style:UIAlertActionStyleDefault
                    handler:^(ACCompactAction *t) {
                        commitFields();
                        [ac dismissViewControllerAnimated:YES completion:^{
                            [weak startColorPickForAction:a index:idx];
                        }];
                    }]];
                [ac addAction:[ACCompactAction actionWithTitle:@"只加坐标" style:UIAlertActionStyleDefault
                    handler:^(ACCompactAction *t) {
                        commitFields();
                        [ac dismissViewControllerAnimated:YES completion:^{
                            [weak pickPoint:^(CGPoint p) {
                                [a.colorPoints addObject:[NSValue valueWithCGPoint:p]];
                                if (a.colorValues.count < a.colorPoints.count)
                                    [a.colorValues addObject:@(0x000000)];
                                [[ACConfig shared] saveCurrentIfNeeded];
                                [weak editActionFull:a index:idx];
                            }];
                        }];
                    }]];
                [ac addAction:[ACCompactAction actionWithTitle:@"识色测试"
                    style:UIAlertActionStyleDefault handler:^(ACCompactAction *t) {
                        commitFields();
                        [weak testRecognitionForAction:a index:idx alert:ac specCount:spec];
                    }]];
            }
            if (a.type == ACActionTypeFindImage) {
                [ac addAction:[ACCompactAction actionWithTitle:@"框选图案识别" style:UIAlertActionStyleDefault
                    handler:^(ACCompactAction *t) {
                        commitFields();
                        [ac dismissViewControllerAnimated:YES completion:^{
                            [weak pickRect:^(CGRect r) { [weak captureTemplateInRect:r forAction:a index:idx]; }];
                        }];
                    }]];
                [ac addAction:[ACCompactAction actionWithTitle:@"框选识图区域" style:UIAlertActionStyleDefault
                    handler:^(ACCompactAction *t) {
                        commitFields();
                        [ac dismissViewControllerAnimated:YES completion:^{
                            [weak pickRect:^(CGRect r) {
                                [a.regions removeAllObjects];
                                [a.regions addObject:[NSValue valueWithCGRect:r]];
                                [[ACConfig shared] saveCurrentIfNeeded];
                                [weak editActionFull:a index:idx];
                            }];
                        }];
                    }]];
                [ac addAction:[ACCompactAction actionWithTitle:@"识图测试"
                    style:UIAlertActionStyleDefault handler:^(ACCompactAction *t) {
                        commitFields();
                        [weak testRecognitionForAction:a index:idx alert:ac specCount:spec];
                    }]];
                [ac addAction:[ACCompactAction actionWithTitle:@"从剪贴板导入" style:UIAlertActionStyleDefault
                    handler:^(ACCompactAction *t) {
                        NSString *s = [UIPasteboard generalPasteboard].string ?: @"";
                        if (s.length > 20) {
                            [a.imageBase64 removeAllObjects];
                            [a.imageBase64 addObject:s];
                            [[ACConfig shared] saveCurrentIfNeeded];
                        }
                        [weak editActionFull:a index:idx];
                    }]];
            }
            if (a.type == ACActionTypeRecord) {
                [ac addAction:[ACCompactAction actionWithTitle:@"重新录制" style:UIAlertActionStyleDefault
                    handler:^(ACCompactAction *t) { [weak startRecordingFor:a]; }]];
            }
            if (a.type == ACActionTypeFindText) {
                [ac addAction:[ACCompactAction actionWithTitle:@"框选文字图案"
                    style:UIAlertActionStyleDefault handler:^(ACCompactAction *t) {
                        commitFields();
                        [ac dismissViewControllerAnimated:YES completion:^{
                            [weak pickRect:^(CGRect r) {
                                [weak captureTemplateInRect:r forAction:a index:idx];
                            }];
                        }];
                    }]];
                [ac addAction:[ACCompactAction actionWithTitle:@"图案测试"
                    style:UIAlertActionStyleDefault handler:^(ACCompactAction *t) {
                        commitFields();
                        if (!a.imageBase64.count) {
                            [[ACFloatingPanel shared] flashToast:@"先点「框选文字图案」框一张"];
                            return;
                        }
                        [weak testRecognitionForAction:a index:idx alert:ac specCount:spec];
                    }]];
                [ac addAction:[ACCompactAction actionWithTitle:@"查看文字图案"
                    style:UIAlertActionStyleDefault
                    handler:^(ACCompactAction *t) {
                        commitFields();
                        [ac dismissViewControllerAnimated:YES completion:^{
                            [weak previewTemplatesFor:a index:idx];
                        }];
                    }]];
                [ac addAction:[ACCompactAction actionWithTitle:@"清空文字图案"
                    style:UIAlertActionStyleDestructive handler:^(ACCompactAction *t) {
                        [a.imageBase64 removeAllObjects];
                        [[ACConfig shared] saveCurrentIfNeeded];
                        [weak editActionFull:a index:idx];
                    }]];
                [ac addAction:[ACCompactAction actionWithTitle:@"屏幕框选识别区域"
                    style:UIAlertActionStyleDefault handler:^(ACCompactAction *t) {
                        commitFields();
                        [ac dismissViewControllerAnimated:YES completion:^{
                            [weak pickRect:^(CGRect r) {
                                [a.regions addObject:[NSValue valueWithCGRect:r]];
                                [[ACConfig shared] saveCurrentIfNeeded];
                                [weak editActionFull:a index:idx];
                            }];
                        }];
                    }]];
                [ac addAction:[ACCompactAction actionWithTitle:@"清空识别区域"
                    style:UIAlertActionStyleDefault handler:^(ACCompactAction *t) {
                        commitFields();
                        [a.regions removeAllObjects];
                        [[ACConfig shared] saveCurrentIfNeeded];
                        [weak editActionFull:a index:idx];
                    }]];
                [ac addAction:[ACCompactAction actionWithTitle:@"识字测试"
                    style:UIAlertActionStyleDefault handler:^(ACCompactAction *t) {
                        // 先把弹窗里正在编辑的值应用回动作，测试用的就是刚填的关键词
                        NSMutableArray<NSString *> *vals = [NSMutableArray array];
                        for (UITextField *tf in ac.textFields) [vals addObject:tf.text ?: @""];
                        [weak applyEditFields:vals toAction:a specCount:spec];
                        [weak testOCRForAction:a index:idx alert:ac specCount:spec];
                    }]];
            }
            // —— 识别成功后动作（下一步动作链，对应原版 successActions） ——
            // 只有识图 / 识字 / 识色三类有；点进去是一层可继续嵌套的动作列表。
            BOOL isRecAction = (a.type == ACActionTypeFindText ||
                                a.type == ACActionTypeFindImage ||
                                a.type == ACActionTypeFindColor);
            if (isRecAction) {
                [ac addAction:[ACCompactAction actionWithTitle:@"识别成功后动作" style:UIAlertActionStyleDefault
                    handler:^(ACCompactAction *t2) {
                        commitFields();   // 先把框里改过的值写回，别白填
                        [ac dismissViewControllerAnimated:YES completion:^{
                            [weak openSuccessActionsFor:a];
                        }];
                    }]];
            }
            // —— 查看模板图：直观看到这张识别图到底是什么，便于和屏幕对照 ——
            if (a.type == ACActionTypeFindImage) {
                [ac addAction:[ACCompactAction actionWithTitle:@"查看识别图片"
                    style:UIAlertActionStyleDefault
                    handler:^(ACCompactAction *t) {
                        commitFields();
                        [ac dismissViewControllerAnimated:YES completion:^{
                            [weak previewTemplatesFor:a index:idx];
                        }];
                    }]];
            }
            // —— 复制 / 导出（上移/下移/删除已在动作列表右滑菜单，不再重复） ——
            [ac addAction:[ACCompactAction actionWithTitle:@"复制此动作" style:UIAlertActionStyleDefault
                handler:^(ACCompactAction *t) {
                    ACAction *copy = [ACAction actionWithDictionary:[a toDictionary]];
                    if (copy) {
                        [[self currentActions] insertObject:copy atIndex:idx + 1];
                        [[ACConfig shared] saveCurrentIfNeeded];
                        [weak reload];
                    }
                }]];
            [ac addAction:[ACCompactAction actionWithTitle:@"导出当前配置" style:UIAlertActionStyleDefault
                handler:^(ACCompactAction *t) { [weak exportCurrentConfig]; }]];
        }];
}

#pragma mark - 导出当前配置（复制 JSON / 存到文件）

- (void)exportCurrentConfig {
    [self exportCurrentConfigInWindow:_host];
}

static ACCompactKeyWindow *gACExportWindow = nil;   // 展示期间强引用

- (void)exportCurrentConfigInWindow:(UIWindow *)window {
    ACConfig *cfg = [ACConfig shared];
    [cfg saveCurrentIfNeeded];
    NSString *json = [cfg currentConfigJSONString];
    if (!json.length) {
        [[ACFloatingPanel shared] flashToast:@"当前配置序列化失败"];
        return;
    }
    if (gACExportWindow) { gACExportWindow.hidden = YES; gACExportWindow = nil; }

    CGRect b = [UIScreen mainScreen].bounds;
    ACCompactKeyWindow *w = [[ACCompactKeyWindow alloc] initWithFrame:b];
    w.windowLevel = UIWindowLevelAlert + 80;
    w.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.45];
    w.rootViewController = [[UIViewController alloc] init];
    w.rootViewController.view.backgroundColor = [UIColor clearColor];
    w.accessibilityIdentifier = @"LBB5_AC_WINDOW";
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) { w.windowScene = (UIWindowScene *)scene; break; }
        }
    }
    CGFloat cw = MIN(296.0, b.size.width - 44.0);
    CGFloat ch = 262.0;
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake((b.size.width - cw) / 2,
                                                            (b.size.height - ch) / 2, cw, ch)];
    card.backgroundColor = [UIColor colorWithRed:0.145 green:0.160 blue:0.190 alpha:1];
    card.layer.cornerRadius = 16;
    card.layer.borderWidth = 0.5;
    card.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.08].CGColor;
    card.clipsToBounds = YES;
    [w addSubview:card];
    gACExportWindow = w;

    void (^dismiss)(void (^)(void)) = ^(void (^done)(void)) {
        w.hidden = YES;
        if (gACExportWindow == w) gACExportWindow = nil;
        if (done) done();
    };

    UIView *accent = [[UIView alloc] initWithFrame:CGRectMake(cw / 2 - 17, 12, 34, 3)];
    accent.layer.cornerRadius = 1.5;
    accent.backgroundColor = [UIColor colorWithRed:0.28 green:0.64 blue:0.98 alpha:1];
    [card addSubview:accent];

    UILabel *head = [[UILabel alloc] initWithFrame:CGRectMake(14, 22, cw - 28, 22)];
    head.text = @"导出当前配置";
    head.textColor = [UIColor whiteColor];
    head.font = [UIFont boldSystemFontOfSize:16];
    head.textAlignment = NSTextAlignmentCenter;
    [card addSubview:head];

    UILabel *sub = [[UILabel alloc] initWithFrame:CGRectMake(14, 47, cw - 28, 16)];
    NSString *loopDesc = cfg.overallRepeat > 0 ?
        [NSString stringWithFormat:@"整体 %ld 轮", (long)cfg.overallRepeat] : @"无限循环";
    sub.text = [NSString stringWithFormat:@"%lu 个动作 · %@ · 每轮 %ld ms",
                (unsigned long)cfg.actions.count, loopDesc, (long)cfg.roundIntervalMs];
    sub.textColor = [UIColor colorWithWhite:0.62 alpha:1];
    sub.font = [UIFont systemFontOfSize:11];
    sub.textAlignment = NSTextAlignmentCenter;
    [card addSubview:sub];

    UIView *sep = [[UIView alloc] initWithFrame:CGRectMake(14, 72, cw - 28, 0.5)];
    sep.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    [card addSubview:sep];

    UIColor *rowBg = [UIColor colorWithRed:0.19 green:0.215 blue:0.260 alpha:1];
    UIColor *rowHi = [UIColor colorWithRed:0.25 green:0.285 blue:0.345 alpha:1];
    UIColor *blue  = [UIColor colorWithRed:0.30 green:0.66 blue:0.98 alpha:1];
    CGFloat rowX = 14, rowW = cw - 28;

    ACBlockButton * (^makeRow)(CGFloat y, NSString *glyph, NSString *text, void (^action)(void)) =
        ^ACBlockButton *(CGFloat y, NSString *glyph, NSString *text, void (^action)(void)) {
        ACBlockButton *btn = [[ACBlockButton alloc] initWithFrame:CGRectZero];
        btn.frame = CGRectMake(rowX, y, rowW, 46);
        btn.normalBackgroundColor = rowBg;
        btn.highlightBackgroundColor = rowHi;
        btn.backgroundColor = rowBg;
        btn.layer.cornerRadius = 10;
        btn.clipsToBounds = YES;
        btn.accessibilityIdentifier = text;

        UIView *badge = [[UIView alloc] initWithFrame:CGRectMake(12, 11, 24, 24)];
        badge.backgroundColor = [blue colorWithAlphaComponent:0.18];
        badge.layer.cornerRadius = 6;
        badge.userInteractionEnabled = NO;
        UILabel *ic = [[UILabel alloc] initWithFrame:badge.bounds];
        ic.text = glyph;
        ic.textColor = blue;
        ic.font = [UIFont boldSystemFontOfSize:13];
        ic.textAlignment = NSTextAlignmentCenter;
        [badge addSubview:ic];
        [btn addSubview:badge];

        UILabel *tt = [[UILabel alloc] initWithFrame:CGRectMake(44, 0, rowW - 68, 46)];
        tt.text = text;
        tt.textColor = [UIColor whiteColor];
        tt.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightMedium];
        tt.userInteractionEnabled = NO;
        [btn addSubview:tt];

        UILabel *chev = [[UILabel alloc] initWithFrame:CGRectMake(rowW - 22, 0, 16, 46)];
        chev.text = @"›";
        chev.textColor = [UIColor colorWithWhite:0.55 alpha:1];
        chev.font = [UIFont systemFontOfSize:18];
        chev.textAlignment = NSTextAlignmentCenter;
        chev.userInteractionEnabled = NO;
        [btn addSubview:chev];

        btn.tapBlock = ^{ dismiss(action); };
        [card addSubview:btn];
        return btn;
    };

    makeRow(84, @"⧉", @"复制配置 JSON 到剪贴板", ^{
        [UIPasteboard generalPasteboard].string = json;
        [[ACFloatingPanel shared] flashToast:
            [NSString stringWithFormat:@"当前配置 JSON 已复制（%lu 个动作）",
             (unsigned long)cfg.actions.count]];
    });
    makeRow(138, @"↗", @"分享 / 存到文件", ^{
        [self shareCurrentConfigJSON:json inWindow:window];
    });

    ACBlockButton *cancel = [[ACBlockButton alloc] initWithFrame:CGRectZero];
    cancel.frame = CGRectMake(rowX, 202, rowW, 40);
    cancel.normalBackgroundColor = [UIColor colorWithRed:0.22 green:0.245 blue:0.290 alpha:1];
    cancel.highlightBackgroundColor = [UIColor colorWithRed:0.28 green:0.310 blue:0.365 alpha:1];
    cancel.backgroundColor = cancel.normalBackgroundColor;
    cancel.layer.cornerRadius = 10;
    cancel.clipsToBounds = YES;
    [cancel setTitle:@"取消" forState:UIControlStateNormal];
    [cancel setTitleColor:[UIColor colorWithWhite:0.84 alpha:1] forState:UIControlStateNormal];
    cancel.titleLabel.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightMedium];
    cancel.accessibilityIdentifier = @"LBB5_AC_EXPORT_CANCEL";
    cancel.tapBlock = ^{ dismiss(nil); };
    [card addSubview:cancel];

    [w makeKeyAndVisible];
}

- (void)shareCurrentConfigJSON:(NSString *)json inWindow:(UIWindow *)window {
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"yyyyMMdd_HHmm";
    NSString *fn = [NSString stringWithFormat:@"自动点击器_当前配置_%@.json", [df stringFromDate:[NSDate date]]];
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"ACExport"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                    withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *path = [dir stringByAppendingPathComponent:fn];
    if (![[json dataUsingEncoding:NSUTF8StringEncoding] writeToFile:path options:NSDataWritingAtomic error:nil]) {
        [[ACFloatingPanel shared] flashToast:@"导出文件失败，请改用复制到剪贴板"];
        return;
    }
    UIViewController *root = window.rootViewController;
    if (!root) {
        [[ACFloatingPanel shared] flashToast:@"无法打开分享面板，请改用复制到剪贴板"];
        return;
    }
    UIActivityViewController *av = [[UIActivityViewController alloc]
        initWithActivityItems:@[[NSURL fileURLWithPath:path]] applicationActivities:nil];
    if (av.popoverPresentationController) {
        av.popoverPresentationController.sourceView = root.view;
        av.popoverPresentationController.sourceRect =
            CGRectMake(CGRectGetMidX(root.view.bounds), CGRectGetMidY(root.view.bounds), 1, 1);
        av.popoverPresentationController.permittedArrowDirections = 0;
    }
    [root presentViewController:av animated:YES completion:nil];
}

static BOOL ACOnSuccessFromString(NSString *s) {
    NSString *t = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    return ([t isEqualToString:@"点击"] || [t isEqualToString:@"1"] || [t isEqualToString:@"是"]);
}

- (void)applyEditFields:(NSArray<NSString *> *)v toAction:(ACAction *)a specCount:(NSInteger)n {
    BOOL hasTimeout = (a.type == ACActionTypeFindText ||
                       a.type == ACActionTypeFindImage ||
                       a.type == ACActionTypeFindColor);
    NSInteger gen = hasTimeout ? 3 : 2;
    if ((NSInteger)v.count < n + gen + 1) return;
    NSString *(^s)(NSInteger) = ^NSString *(NSInteger i) { return i < (NSInteger)v.count ? v[i] : @""; };
    switch (a.type) {
        case ACActionTypeTap:
        case ACActionTypeDoubleTap:
        case ACActionTypeLongPress: {
            a.x = [s(0) doubleValue]; a.y = [s(1) doubleValue];
            a.hasCoordinate = YES;
            NSInteger ms = (NSInteger)[s(2) integerValue];
            if (a.type == ACActionTypeTap) a.tapHoldMs = ms;
            else if (a.type == ACActionTypeLongPress) a.longPressMs = ms;
            else {
                a.doubleTapHoldMs = ms;
                a.doubleTapGapMs = (NSInteger)[s(3) integerValue] ?: 120;
            }
            break;
        }
        case ACActionTypeSwipe:
            a.swipeStart = CGPointMake([s(0) doubleValue], [s(1) doubleValue]);
            a.swipeEnd   = CGPointMake([s(2) doubleValue], [s(3) doubleValue]);
            a.swipeSteps = (NSInteger)[s(4) integerValue] ?: 20;
            a.swipeDurationMs = (NSInteger)[s(5) integerValue] ?: 300;
            break;
        case ACActionTypeWait:
            a.waitMs = (NSInteger)[s(0) integerValue];
            break;
        case ACActionTypeFindText: {
            NSMutableArray *ts = [NSMutableArray array];
            for (NSString *t in [s(0) componentsSeparatedByCharactersInSet:
                 [NSCharacterSet characterSetWithCharactersInString:@",，"]]) {
                NSString *x = [t stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
                if (x.length) [ts addObject:x];
            }
            if (ts.count) a.texts = ts;
            a.clickTargetOnSuccess = ACOnSuccessFromString(s(1));
            a.preciseText = [s(2) integerValue] != 0;
            // 识字这里是最低识别置信度；与加载/执行层统一封顶 0.50（默认 0.30）
            double cv = [s(3) doubleValue];
            a.similarity = MIN(MAX(cv > 0 ? cv : 0.30, 0.05), 0.50);
            // 框选区域：OCR 只认这块，小字会先裁剪放大，命中坐标自动换算回全屏
            a.regions = [ACRectsFromString(s(4)) mutableCopy];
            break;
        }
        case ACActionTypeFindColor:
            a.colorPoints = [ACPointsFromString(s(0)) mutableCopy];
            a.colorValues = [ACColorsFromString(s(1)) mutableCopy];
            a.similarity = ACSim([s(2) doubleValue], 0.75);
            a.clickTargetOnSuccess = ACOnSuccessFromString(s(3));
            break;
        case ACActionTypeFindImage:
            a.regions = [ACRectsFromString(s(0)) mutableCopy];
            a.similarity = ACSim([s(1) doubleValue], 0.75);
            a.clickTargetOnSuccess = ACOnSuccessFromString(s(2));
            break;
        case ACActionTypeRecord:
            a.playbackSpeed = [s(0) doubleValue] ?: 1.0;
            break;
        case ACActionTypeStop:
            a.stopScope = ([s(0) integerValue] == 0) ? 0 : 1;
            break;
    }
    // 通用：执行次数 + 每次动作等待（点击频率）[+ 等待超时，仅识别类]
    a.repeatCount = MAX(1, (NSInteger)[s(n) integerValue]);
    a.perActionWaitMs = MAX(0, (NSInteger)[s(n + 1) integerValue]);
    if (hasTimeout) {
        NSInteger tmo = (NSInteger)[s(n + 2) integerValue];
        a.timeoutMs = (tmo <= 0) ? 0 : MIN(120000, MAX(200, tmo));
    }
    // 动作描述（留空则列表/日志自动回退为动作类型名）
    a.note = [s(n + gen) stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

#pragma mark - 识图 / 识色测试（手机上直接看结果，不用电脑）

- (void)testRecognitionForAction:(ACAction *)a index:(NSInteger)idx
                           alert:(id)ac specCount:(NSInteger)spec {
    (void)spec;
    __weak typeof(self) weak = self;
    UIWindow *host = _host;
    [ac dismissViewControllerAnimated:YES completion:^{
        host.hidden = YES;      // 让开插件面板，截到宿主 App 的真实画面
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            UIImage *shot = [[ACRecognition shared] screenshot];
            // 模板匹配可能跑几百毫秒，放后台算，别卡住界面
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                ACRecognition *r = [ACRecognition shared];
                NSMutableString *m = [NSMutableString string];

                BOOL textByImage = (a.type == ACActionTypeFindText && a.imageBase64.count);
                if (a.type == ACActionTypeFindImage || textByImage) {
                    // 识字动作走图案通道时执行阈值固定 0.70，测试必须用同一个值
                    double sim = textByImage ? 0.70 : a.similarity;
                    // 文字图案走全屏搜索，别用 OCR 裁剪区把匹配锁死
                    NSArray<NSValue *> *searchRegions = textByImage ? nil : a.regions;
                    double best = 0;
                    NSArray<ACHit *> *hits = [r matchImages:a.imageBase64 regions:searchRegions
                                                 similarity:sim image:shot bestScoreOut:&best];
                    [m appendString:textByImage ? @"文字图案测试（不依赖 OCR）\n\n" : @"识图测试\n\n"];
                    [m appendFormat:@"模板：%lu 张\n", (unsigned long)a.imageBase64.count];
                    NSInteger i = 0;
                    for (NSString *b64 in a.imageBase64) {
                        NSData *d = [[NSData alloc] initWithBase64EncodedString:b64
                                        options:NSDataBase64DecodingIgnoreUnknownCharacters];
                        UIImage *t = d ? [UIImage imageWithData:d scale:1.0] : nil;
                        [m appendFormat:@"  #%ld  %.0f×%.0f px\n", (long)++i,
                         t ? t.size.width : 0, t ? t.size.height : 0];
                    }
                    [m appendFormat:@"搜索范围：%@\n",
                        textByImage ? @"全屏" : (a.regions.count ? @"限定区域" : @"全屏")];
                    [m appendFormat:@"当前阈值：%.2f%@\n", sim,
                        textByImage ? @"（执行时同值）" : @""];
                    [m appendFormat:@"全屏最佳相似度：%.3f\n", best];
                    [m appendFormat:@"命中：%lu 处\n", (unsigned long)hits.count];
                    for (ACHit *h in hits)
                        [m appendFormat:@"  · (%.0f, %.0f) 相似度 %.3f\n",
                         h.center.x, h.center.y, h.score];
                    [m appendString:@"\n"];
                    if (!a.imageBase64.count) {
                        [m appendString:@"还没有模板：点「框选图案识别」做一张。\n"
                                        @"框选时带上文字/边框，别只框一块纯色。"];
                    } else if (hits.count) {
                        [m appendString:@"已命中，这个阈值可以直接运行。"];
                    } else if (best < 0.35) {
                        [m appendString:@"当前屏幕上没有相似图案。\n"
                                        @"先让 App 停在能看到目标图案的页面再测；\n"
                                        @"或重新框选模板（图案别太小、别只框纯色）。"];
                    } else if (textByImage) {
                        [m appendString:@"差一点命中：重新框一次文字图案，框紧一点、带上完整文字；\n"
                                        @"或先清空图案只留 OCR 区域再测。"];
                    } else {
                        [m appendFormat:@"找得到但差一点：把②相似度降到 %.2f 再试。\n"
                                        @"建议阈值比最佳分数低 0.05 左右。",
                         MAX(0.30, best - 0.05)];
                    }
                } else {
                    NSInteger tol = (NSInteger)((1.0 - a.similarity) * 180);
                    NSArray<ACHit *> *hits = [r matchColors:a.colorPoints values:a.colorValues
                                                 tolerance:tol image:shot];
                    [m appendString:@"识色测试\n\n"];
                    [m appendFormat:@"当前阈值：%.2f（容差 %ld）\n", a.similarity, (long)tol];
                    NSInteger n = MIN(a.colorPoints.count, a.colorValues.count);
                    for (NSInteger i = 0; i < n; i++) {
                        CGPoint p = a.colorPoints[i].CGPointValue;
                        uint32_t want = [a.colorValues[i] unsignedIntValue];
                        uint32_t got = shot ? [r rgbAtPoint:p image:shot] : 0;
                        int dr = abs((int)((want >> 16) & 0xFF) - (int)((got >> 16) & 0xFF));
                        int dg = abs((int)((want >> 8) & 0xFF) - (int)((got >> 8) & 0xFF));
                        int db = abs((int)(want & 0xFF) - (int)(got & 0xFF));
                        [m appendFormat:@"  #%ld (%.0f,%.0f)\n    目标 #%06lX / 当前 #%06lX\n    差值 %d,%d,%d %@\n",
                         (long)i + 1, p.x, p.y, (long)want, (long)got, dr, dg, db,
                         (dr <= tol && dg <= tol && db <= tol) ? @"命中" : @"未中"];
                    }
                    [m appendFormat:@"\n命中：%lu / %ld 个点\n", (unsigned long)hits.count, (long)n];
                    if (!n) [m appendString:@"还没有取色点：点「屏幕取色」加一个。"];
                    else if (hits.count == (NSUInteger)n) [m appendString:@"全部命中，可以运行。"];
                    else [m appendString:@"颜色对不上：重新「屏幕取色」，或把相似度调低一点。"];
                }

                dispatch_async(dispatch_get_main_queue(), ^{
                    host.hidden = NO;
                    [host makeKeyAndVisible];
                    [weak showRecognitionResult:m action:a index:idx];
                });
            });
        });
    }];
}

- (void)showRecognitionResult:(NSString *)text action:(ACAction *)a index:(NSInteger)idx {
    UIAlertController *r = [UIAlertController alertControllerWithTitle:@"识别测试结果"
        message:text preferredStyle:UIAlertControllerStyleAlert];
    [r addAction:[UIAlertAction actionWithTitle:@"复制结果" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *x) { [UIPasteboard generalPasteboard].string = text; }]];
    __weak typeof(self) weak = self;
    [r addAction:[UIAlertAction actionWithTitle:@"查看本次截图" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *x) {
            [weak previewCaptureImage:[ACRecognition shared].lastCaptureImage
                title:@"本次识别实际截图：和模板图对照看"
                onClose:^{ [weak showRecognitionResult:text action:a index:idx]; }];
        }]];
    [r addAction:[UIAlertAction actionWithTitle:@"返回编辑" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *x) { [weak editActionFull:a index:idx]; }]];
    [r addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
    [_host.rootViewController presentViewController:r animated:YES completion:^{ ACApplyAlertTint(r); }];
}

#pragma mark - 识字测试（把当前屏幕 OCR 到的原文列出来）

// 关掉弹窗、隐藏插件窗口再截图，保证识别的是宿主 App 的真实画面
- (void)testOCRForAction:(ACAction *)a index:(NSInteger)idx
                   alert:(id)ac specCount:(NSInteger)spec {
    (void)spec;
    __weak typeof(self) weak = self;
    UIWindow *host = _host;
    [ac dismissViewControllerAnimated:YES completion:^{
        host.hidden = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            ACRecognition *rec = [ACRecognition shared];
            // 与执行路径严格一致：带文字图案的识字动作走 NCC(全屏/0.70)，不走 OCR
            if (a.type == ACActionTypeFindText && a.imageBase64.count) {
                UIImage *shot = [rec screenshot];
                double best = 0;
                NSArray<ACHit *> *hits = [rec matchImages:a.imageBase64
                                                  regions:nil similarity:0.70
                                                    image:shot bestScoreOut:&best];
                host.hidden = NO;
                [host makeKeyAndVisible];
                [weak showOCRResult:hits lines:@[] error:nil action:a index:idx
                       patternMode:YES patternBest:best];
                return;
            }
            [[ACRecognition shared] diagnoseTexts:a.texts precise:a.preciseText
                minConfidence:a.similarity regions:a.regions
                completion:^(NSArray<ACHit *> *hits, NSArray<NSString *> *lines, NSString *errorText) {
                    host.hidden = NO;
                    [host makeKeyAndVisible];
                    [weak showOCRResult:hits lines:lines error:errorText action:a index:idx
                           patternMode:NO patternBest:0];
                }];
        });
    }];
}

- (void)showOCRResult:(NSArray<ACHit *> *)hits lines:(NSArray<NSString *> *)lines
                error:(NSString *)err action:(ACAction *)a index:(NSInteger)idx
         patternMode:(BOOL)patternMode patternBest:(double)patternBest {
    __weak typeof(self) weak = self;
    ACRecognition *rec = [ACRecognition shared];
    UIViewController *hostVC = _host.rootViewController;
    NSString *ocrInfo = rec.lastOCRInfo ?: @"（没有 OCR 档位记录）";
    NSString *capInfo = rec.lastCaptureInfo ?: @"（没有截图记录）";

    // 完整诊断：只进「详细诊断」和剪贴板，不占主弹窗版面
    NSMutableString *detail = [NSMutableString string];
    [detail appendFormat:@"关键词：%@\n", [a.texts componentsJoinedByString:@"  /  "] ?: @"（空）"];
    if (patternMode) {
        [detail appendFormat:@"测试通道：%lu 张文字图案 · NCC 全屏搜索 · 阈值 0.70（与执行完全一致，不调用 OCR）\n",
            (unsigned long)a.imageBase64.count];
        [detail appendFormat:@"最佳相似度：%.2f\n", patternBest];
    } else {
        [detail appendFormat:@"档位：%@\n", a.preciseText ? @"精确优先" : @"快速优先"];
        [detail appendFormat:@"相似度：%.2f\n", a.similarity];
    }
    [detail appendFormat:@"识别区域：%@\n",
        a.regions.count ? [NSString stringWithFormat:@"%lu 块", (unsigned long)a.regions.count] : @"全屏"];
    if (a.imageBase64.count)
        [detail appendFormat:@"文字图案：%lu 张\n", (unsigned long)a.imageBase64.count];
    [detail appendFormat:@"%@\n%@\n", capInfo, patternMode ? @"（本次未调用 OCR）" : ocrInfo];
    if (err.length) [detail appendFormat:@"错误：%@\n", err];
    [detail appendFormat:@"\n命中 %lu 处\n", (unsigned long)hits.count];
    for (ACHit *h in hits)
        [detail appendFormat:@"  · %@ @(%.0f, %.0f) 置信%.2f\n",
         h.text ?: @"", h.center.x, h.center.y, h.score];
    if (!patternMode) {
        [detail appendFormat:@"\n认到 %lu 行：\n", (unsigned long)lines.count];
        NSInteger di = 0;
        for (NSString *l in lines) { if (di++ >= 30) break; [detail appendFormat:@"  %@\n", l]; }
    }

    // 主弹窗只留结果和一句关键提示
    BOOL needZh = NO;
    for (NSString *t in a.texts) {
        for (NSUInteger k = 0; k < t.length; k++) {
            if ([t characterAtIndex:k] > 0x2e80) { needZh = YES; break; }
        }
        if (needZh) break;
    }
    BOOL zhZero = [ocrInfo containsString:@"（中文 0 行）"];
    NSMutableString *brief = [NSMutableString string];
    if (patternMode) {
        [brief appendFormat:@"文字图案 %lu 张（走图案匹配，不依赖 OCR）\n"
                            "命中 %lu 处 · 最佳相似度 %.2f（阈值 0.70）\n",
            (unsigned long)a.imageBase64.count, (unsigned long)hits.count, patternBest];
        if (!hits.count) [brief appendString:@"\n未命中：可重框文字更清晰的图案，或把阈值降到 0.55~0.65。"];
    } else {
        [brief appendFormat:@"命中 %lu 处 · 认到 %lu 行\n\n认到的文字：\n",
            (unsigned long)hits.count, (unsigned long)lines.count];
        if (!lines.count) [brief appendString:@"  （没认到）\n"];
        NSInteger i = 0;
        for (NSString *l in lines) { if (i++ >= 8) break; [brief appendFormat:@"  %@\n", l]; }
        if (lines.count > 8) [brief appendFormat:@"  …还有 %lu 行\n", (unsigned long)(lines.count - 8)];
        if (err.length) [brief appendFormat:@"\n错误：%@\n", err];
        if (needZh && zhZero)
            [brief appendString:@"\n中文没认出，请改走「框选文字图案」。"];
        else if (!hits.count)
            [brief appendString:@"\n照着「认到的文字」改关键词最准。"];
    }

    UIAlertController *r = [UIAlertController alertControllerWithTitle:
        (patternMode ? @"文字图案测试结果" : @"识字测试结果")
        message:brief preferredStyle:UIAlertControllerStyleAlert];
    __weak UIAlertController *weakAlert = r;

    // 中文 0 行且还没框过文字图案时，直接给一键入口，省得回菜单找
    if (needZh && zhZero && !a.imageBase64.count) {
        [r addAction:[UIAlertAction actionWithTitle:@"改走图案匹配"
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
                [weakAlert dismissViewControllerAnimated:YES completion:^{
                    [weak pickRect:^(CGRect rect) {
                        [weak captureTemplateInRect:rect forAction:a index:idx];
                    }];
                }];
            }]];
    }
    [r addAction:[UIAlertAction actionWithTitle:@"查看截图"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
            NSMutableArray<UIImage *> *imgs = [NSMutableArray array];
            NSMutableArray<NSString *> *titles = [NSMutableArray array];
            UIImage *full = rec.lastCaptureImage;
            UIImage *ocr = rec.lastOCRImage;
            if (full) { [imgs addObject:full]; [titles addObject:@"全屏截图"]; }
            if (ocr && !patternMode)  { [imgs addObject:ocr];  [titles addObject:@"OCR 实际输入"]; }
            UIImage *enh = rec.lastEnhancedImage;
            UIImage *bin = rec.lastBinaryImage;
            if (enh && !patternMode) { [imgs addObject:enh]; [titles addObject:@"增强图"]; }
            if (bin && !patternMode) { [imgs addObject:bin]; [titles addObject:@"二值图"]; }
            if (!imgs.count) {
                [[ACFloatingPanel shared] flashToast:@"没有可用的截图"];
                return;
            }
            [weak showImagePreview:imgs titles:titles heading:@"截图对照"
                onClose:^{ [weak showOCRResult:hits lines:lines error:err action:a index:idx patternMode:patternMode patternBest:patternBest]; }];
        }]];
    [r addAction:[UIAlertAction actionWithTitle:@"详细诊断"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
            [weakAlert dismissViewControllerAnimated:YES completion:^{
                UIAlertController *d = [UIAlertController alertControllerWithTitle:@"完整诊断"
                    message:detail preferredStyle:UIAlertControllerStyleAlert];
                __weak UIAlertController *weakD = d;
                [d addAction:[UIAlertAction actionWithTitle:@"复制全部" style:UIAlertActionStyleDefault
                    handler:^(UIAlertAction *y) {
                        [UIPasteboard generalPasteboard].string = detail;
                        [[ACFloatingPanel shared] flashToast:@"完整诊断已复制"];
                    }]];
                [d addAction:[UIAlertAction actionWithTitle:@"返回" style:UIAlertActionStyleDefault
                    handler:^(UIAlertAction *y) {
                        [weakD dismissViewControllerAnimated:YES completion:^{
                            [weak showOCRResult:hits lines:lines error:err action:a index:idx patternMode:patternMode patternBest:patternBest];
                        }];
                    }]];
                [d addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
                [hostVC presentViewController:d animated:YES completion:^{ ACApplyAlertTint(d); }];
            }];
        }]];
    [r addAction:[UIAlertAction actionWithTitle:@"返回编辑" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *x) { [weak editActionFull:a index:idx]; }]];
    [r addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
    [hostVC presentViewController:r animated:YES completion:^{ ACApplyAlertTint(r); }];
}

#pragma mark - 录制流程

- (void)startRecordingFor:(ACAction *)a {
    _recordingAction = a;
    [ACRecorder shared].events = [NSMutableArray array];
    [[ACRecorder shared] startRecording];
    _host.hidden = YES;          // 藏起悬浮窗全部内容，露出目标 App 让用户操作
    [self showRecordBar];
}

// 录制期间只留一个顶部小条（含停止按钮），不遮挡操作区域
- (void)showRecordBar {
    if (_recordWindow) return;
    CGRect b = [UIScreen mainScreen].bounds;
    UIWindow *w = [[UIWindow alloc] initWithFrame:CGRectMake(0, 60, b.size.width, 64)];
    w.windowLevel = UIWindowLevelAlert + 200;
    w.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.65];
    w.layer.cornerRadius = 14;
    w.clipsToBounds = YES;
    w.rootViewController = [[UIViewController alloc] init];
    w.hidden = NO;
    w.accessibilityIdentifier = @"LBB5_AC_WINDOW";  // 取点/框选/录制条都不能被截进模板图或 OCR 图
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) { w.windowScene = (UIWindowScene *)scene; break; }
        }
    }
    UILabel *lb = [[UILabel alloc] initWithFrame:CGRectMake(16, 0, 180, 64)];
    lb.text = @"录制中…\n去屏幕上做你想录的操作";
    lb.textColor = [UIColor whiteColor];
    lb.font = [UIFont systemFontOfSize:12];
    lb.numberOfLines = 2;
    [w addSubview:lb];
    UIButton *stop = [UIButton buttonWithType:UIButtonTypeSystem];
    stop.frame = CGRectMake(b.size.width - 140, 12, 124, 40);
    [stop setTitle:@"停止录制" forState:UIControlStateNormal];
    [stop setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [stop setTitleColor:[UIColor colorWithWhite:0.9 alpha:1] forState:UIControlStateHighlighted];
    stop.titleLabel.font = [UIFont boldSystemFontOfSize:14];
    stop.backgroundColor = [UIColor colorWithRed:0.85 green:0.29 blue:0.29 alpha:1];
    stop.layer.cornerRadius = 9;
    [stop addTarget:self action:@selector(stopRecordingTapped) forControlEvents:UIControlEventTouchUpInside];
    [w addSubview:stop];
    _recordWindow = w;
}

- (void)stopRecordingTapped {
    [[ACRecorder shared] stopRecording];
    [[NSNotificationCenter defaultCenter] postNotificationName:kACNotifyEditorRecordDone object:nil];
}

- (void)recordFinished {
    if (!_recordingAction) return;
    _recordWindow.hidden = YES;
    _recordWindow = nil;
    _host.hidden = NO;           // 恢复悬浮窗
    _recordingAction.recordEvents = [[ACRecorder shared].events mutableCopy] ?: [NSMutableArray array];
    ACLog(@"录制完成，共 %lu 个事件", (unsigned long)_recordingAction.recordEvents.count);
    [[ACConfig shared] saveCurrentIfNeeded];
    [self reload];
    _recordingAction = nil;
}

#pragma mark - 图片预览（模板图 / 本次截图）

// 全屏大图预览：把小模板放大到看得清，或把本次截图原样摊开，便于和屏幕画面对照。
// 覆盖层挂在插件窗口上（该窗口已被截图逻辑排除），不会污染识别画面。
- (void)showImagePreview:(NSArray<UIImage *> *)images
                  titles:(NSArray<NSString *> *)titles
                 heading:(NSString *)heading
                 onClose:(void (^)(void))onClose {
    if (!_host) return;
    [[_host viewWithTag:88991] removeFromSuperview];
    _previewOnClose = [onClose copy];
    CGRect b = [UIScreen mainScreen].bounds;

    UIView *ov = [[UIView alloc] initWithFrame:b];
    ov.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.96];
    ov.tag = 88991;
    ov.accessibilityIdentifier = @"LBB5_AC_PREVIEW";

    UILabel *h = [[UILabel alloc] initWithFrame:CGRectMake(16, 6, b.size.width - 32, 34)];
    h.text = heading;
    h.numberOfLines = 2;
    h.font = [UIFont systemFontOfSize:12];
    h.textColor = [UIColor whiteColor];
    [ov addSubview:h];

    UIScrollView *sv = [[UIScrollView alloc]
        initWithFrame:CGRectMake(0, 42, b.size.width, b.size.height - 42 - 54)];
    [ov addSubview:sv];

    CGFloat y = 8;
    CGFloat maxW = b.size.width - 32;
    for (NSUInteger i = 0; i < images.count; i++) {
        UIImage *img = images[i];
        if (![img isKindOfClass:[UIImage class]]) continue;
        UILabel *cap = [[UILabel alloc] initWithFrame:CGRectMake(16, y, maxW, 20)];
        cap.text = i < titles.count ? titles[i] : [NSString stringWithFormat:@"第 %lu 张", (unsigned long)(i + 1)];
        cap.font = [UIFont systemFontOfSize:12];
        cap.textColor = ACThemeText;
        [sv addSubview:cap];
        y += 22;

        CGFloat iw = img.size.width > 0 ? img.size.width : 1;
        CGFloat ih = img.size.height > 0 ? img.size.height : 1;
        CGFloat w = MIN(maxW, iw);
        if (w < maxW * 0.6) w = maxW * 0.6;         // 小模板放大，看得清文字
        CGFloat hh = ih * (w / iw);
        if (hh > b.size.height * 2) { hh = b.size.height * 2; w = iw * (hh / ih); }
        UIImageView *iv = [[UIImageView alloc] initWithFrame:CGRectMake(16, y, w, hh)];
        iv.image = img;
        iv.contentMode = UIViewContentModeScaleAspectFit;
        iv.backgroundColor = [UIColor whiteColor];
        iv.layer.cornerRadius = 4;
        iv.clipsToBounds = YES;
        [sv addSubview:iv];
        y += hh + 18;
    }
    sv.contentSize = CGSizeMake(b.size.width, MAX(y + 10, sv.bounds.size.height + 1));

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    close.frame = CGRectMake(16, b.size.height - 48, b.size.width - 32, 38);
    [close setTitle:@"关闭预览" forState:UIControlStateNormal];
    [close setTitleColor:ACOnTheme forState:UIControlStateNormal];
    close.backgroundColor = ACBlue;
    close.layer.cornerRadius = 10;
    [close addTarget:self action:@selector(closeImagePreview) forControlEvents:UIControlEventTouchUpInside];
    [ov addSubview:close];

    [_host addSubview:ov];
}

- (void)closeImagePreview {
    [[_host viewWithTag:88991] removeFromSuperview];
    void (^cb)(void) = _previewOnClose;
    _previewOnClose = nil;
    if (cb) cb();
}

- (void)previewTemplatesFor:(ACAction *)a index:(NSInteger)idx {
    NSMutableArray *imgs = [NSMutableArray array], *caps = [NSMutableArray array];
    NSInteger i = 0;
    for (NSString *b64 in a.imageBase64) {
        NSData *d = [[NSData alloc] initWithBase64EncodedString:b64
                        options:NSDataBase64DecodingIgnoreUnknownCharacters];
        UIImage *im = d ? [UIImage imageWithData:d scale:1.0] : nil;
        if (!im) continue;
        [imgs addObject:im];
        [caps addObject:[NSString stringWithFormat:@"第 %ld 张模板 · 原图 %.0f×%.0f px",
                         (long)++i, im.size.width, im.size.height]];
    }
    if (!imgs.count) {
        [[ACFloatingPanel shared] flashToast:@"还没有模板图，先点「框选图案识别」"];
        [self editActionFull:a index:idx];
        return;
    }
    __weak typeof(self) weak = self;
    [self showImagePreview:imgs titles:caps
        heading:[NSString stringWithFormat:@"识别图片预览（共 %lu 张）：这就是本动作要找的图，和屏幕画面直接对照",
                 (unsigned long)imgs.count]
        onClose:^{ [weak editActionFull:a index:idx]; }];
}

- (void)previewCaptureImage:(UIImage *)image title:(NSString *)title onClose:(void (^)(void))onClose {
    if (!image) {
        [[ACFloatingPanel shared] flashToast:@"没有可用的截图"];
        if (onClose) onClose();
        return;
    }
    [self showImagePreview:@[image]
        titles:@[[NSString stringWithFormat:@"%.0f×%.0f px · %@",
                  image.size.width, image.size.height,
                  [ACRecognition shared].lastCaptureInfo ?: @""]]
        heading:title onClose:onClose];
}

@end
