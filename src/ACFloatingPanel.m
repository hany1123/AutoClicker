//
//  ACFloatingPanel.m
//
#import "ACFloatingPanel.h"
#import "ACConfig.h"
#import "ACTaskRunner.h"
#import "ACAutoStart.h"
#import "ACRecognition.h"
#import "ACRecorder.h"
#import "HIDTouch.h"
#import "ACSettingsPanel.h"
#import "ACActionEditor.h"
#import "ACScriptManager.h"

#pragma mark - 事件透传窗口（v3：直接覆写 hitTest）
// 【为什么重写】只覆写 pointInside 在真机上无效：UIWindow 自身重写过 hitTest，
// 未必经过可覆写的 pointInside；而且 UIView 默认 hitTest 在无子视图命中时返回 self，
// 窗口本身就会把触摸吞掉。这里自己完整实现 hitTest：
//   · 命中我们的可交互子视图（悬浮球/菜单/遮罩）→ 返回那个视图
//   · 其它位置 → 返回 nil（绝不返回 self），UIApplication 会继续找下层窗口
// 另外 canBecomeKeyWindow 默认 NO（原版面板把触摸路由给 keyWindow，我们不能抢），
// 编辑窗口把 acAllowKey 打开以支撑输入框键盘。
NSMutableString *gACHitDiag = nil;   // 窗口命中诊断（设置页可查看/复制）

@interface ACHitTestWindow : UIWindow
@property (nonatomic, assign) BOOL acAllowKey;   // 是否允许成为 keyWindow
@end
@implementation ACHitTestWindow
- (BOOL)canBecomeKeyWindow { return self.acAllowKey; }
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.hidden || !self.userInteractionEnabled || self.alpha < 0.01f) return NO;
    for (UIView *sub in [self.subviews reverseObjectEnumerator]) {
        if (sub.hidden || sub.alpha < 0.01f || !sub.userInteractionEnabled) continue;
        if ([sub pointInside:[self convertPoint:point toView:sub] withEvent:event]) return YES;
    }
    return NO;
}
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.hidden || !self.userInteractionEnabled || self.alpha < 0.01f) return nil;
    UIView *result = nil;
    for (UIView *sub in [self.subviews reverseObjectEnumerator]) {
        if (sub.hidden || sub.alpha < 0.01f || !sub.userInteractionEnabled) continue;
        UIView *hit = [sub hitTest:[self convertPoint:point toView:sub] withEvent:event];
        if (hit) { result = hit; break; }
    }
    // 诊断：记录最近若干次命中判定，供用户截图/复制回报
    if (gACHitDiag) {
        if (gACHitDiag.length > 4000) [gACHitDiag setString:@""];
        [gACHitDiag appendFormat:@"%@ (%.0f,%.0f) → %@\n",
         self.acAllowKey ? @"编辑窗" : @"悬浮窗", point.x, point.y,
         result ? NSStringFromClass([result class]) : @"nil→下层窗口"];
    }
    return result;   // 关键：绝不返回 self
}
@end

@interface ACFloatingPanel () <UIGestureRecognizerDelegate> {
    ACHitTestWindow *_window;
    ACHitTestWindow *_editingWindow;   // 设置/编辑专用（acAllowKey=YES，输入框可弹键盘）
    UIButton   *_ball;
    UIView     *_menu;
    UILabel    *_status;
    UIView     *_trailLayer;
    UIView     *_fxLayer;      // 点击准星光标层（独立于触摸轨迹，不受其开关影响）
    NSMutableArray<UIView *> *_highlights;
    CGPoint    _ballCenterBeforeDrag;
    BOOL       _menuShown;
    BOOL       _tempHidden;
    NSInteger  _volCount;          // 无UI模式下连按音量键唤出设置
    NSTimeInterval _lastVolTime;
    BOOL       _edgeCollapsed;     // 悬浮球已收成贴边白色长条
    NSInteger  _edgeSide;          // -1 左边缘 / +1 右边缘
    CGFloat    _edgeY;             // 长条吸附时的纵坐标
    NSInteger  _edgeCollapseToken; // 延迟收起的令牌：期间再碰球就作废本次收起
    NSInteger  _startupSnapToken;  // 启动吸附复核令牌：用户操作后作废后续复核
    NSInteger  _toastToken;        // toast 令牌：上一条的延时收起不得误伤新提示
}
@property (nonatomic, strong) NSTimer *trailCleanupTimer;

- (void)applyBallLook;
- (void)collapseBallToLeft:(BOOL)left atY:(CGFloat)y animated:(BOOL)animated;
- (void)expandBallAnimated:(BOOL)animated;
- (void)positionMenuAtX:(CGFloat)x y:(CGFloat)y;
- (void)scheduleEdgeCollapse:(BOOL)left atY:(CGFloat)y;
- (void)cancelEdgeCollapse;
@end

@implementation ACFloatingPanel

+ (void)initialize {
    if (self == [ACFloatingPanel class] && !gACHitDiag) gACHitDiag = [NSMutableString string];
}

+ (instancetype)shared {
    static ACFloatingPanel *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[ACFloatingPanel alloc] init]; });
    return s;
}

- (instancetype)init {
    if (self = [super init]) {
        _highlights = [NSMutableArray array];
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserver:self selector:@selector(updateState) name:kACNotifyRunnerState object:nil];
        [nc addObserver:self selector:@selector(updateState) name:kACNotifyAutoStartState object:nil];
        [nc addObserver:self selector:@selector(settingsChanged:) name:kACNotifySettingsChanged object:nil];
        // 双保险：音量键急停（ACAutoStart 里已注册一份，这里再注册确保一定能收到）
        [nc addObserver:self selector:@selector(volumeKeyPressed:)
                   name:@"AVSystemController_SystemVolumeDidChangeNotification" object:nil];
    }
    return self;
}

- (void)volumeKeyPressed:(NSNotification *)n {
    // 【无UI模式逃生口】连续 3 次音量键（3 秒内）唤出设置面板，否则没窗口就再也改不了配置
    if (!_window && [ACConfig shared].headlessMode) {
        NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
        if (now - _lastVolTime > 3.0) _volCount = 0;
        if (now - _lastVolTime > 0.35) _volCount++;   // 去抖：一次按键常发两条通知
        _lastVolTime = now;
        if (_volCount >= 3) {
            _volCount = 0;
            dispatch_async(dispatch_get_main_queue(), ^{
                [[ACSettingsPanel shared] showInWindow:[self editingWindow]];
                [self flashToast:@"音量三连击：已唤出设置"];
            });
        }
    }
    if (![ACConfig shared].volumeKeyStop) return;
    if (![ACTaskRunner shared].running) return;   // 没在执行就不打扰
    // 双保险：ACAutoStart 里也注册了一份音量监听，这里再全局急停一次（幂等）
    [ACTaskRunner emergencyStop];
    [[ACAutoStart shared] cancelPending];
}

- (void)show {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!gACHitDiag) gACHitDiag = [NSMutableString string];
        // 【无UI模式】干脆不创建任何窗口：触摸 100% 归宿主 App / 原版面板。
        // 配置先在有 UI 时设好，打开本开关后重启 App 生效；连按 3 次音量键可唤出设置。
        if ([ACConfig shared].headlessMode) {
            ACLog(@"无UI模式：未创建悬浮窗口（用音量键三连击唤出设置）");
            return;
        }
        if (self->_window) { [self applyStyle]; [self updateState]; return; }
        CGRect bounds = [UIScreen mainScreen].bounds;
        self->_window = [[ACHitTestWindow alloc] initWithFrame:bounds];
        self->_window.acAllowKey = NO;
        // 级别压到 alert 之下：让原版面板窗口（alert 级）叠在我们之上，
        // 我们只压宿主 App 的普通窗口。这样点原版面板时它的窗口先收到触摸。
        self->_window.windowLevel = UIWindowLevelAlert - 1;
        self->_window.backgroundColor = [UIColor clearColor];
        self->_window.accessibilityIdentifier = @"LBB5_AC_WINDOW";  // 截图/OCR 时排除本窗口
        self->_window.hidden = NO;
        self->_window.userInteractionEnabled = YES;
        if (@available(iOS 13.0, *)) {
            for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
                if ([scene isKindOfClass:[UIWindowScene class]]) {
                    self->_window.windowScene = (UIWindowScene *)scene;
                    break;
                }
            }
        }
        self->_window.rootViewController = [[UIViewController alloc] init];
        // rootVC 的 view 是全屏的，必须关掉交互，否则它会替悬浮球把触摸全吞掉
        self->_window.rootViewController.view.userInteractionEnabled = NO;
        self->_window.rootViewController.view.backgroundColor = [UIColor clearColor];

        self->_trailLayer = [[UIView alloc] initWithFrame:bounds];
        self->_trailLayer.backgroundColor = [UIColor clearColor];
        self->_trailLayer.userInteractionEnabled = NO;
        [self->_window addSubview:self->_trailLayer];

        self->_fxLayer = [[UIView alloc] initWithFrame:bounds];
        self->_fxLayer.backgroundColor = [UIColor clearColor];
        self->_fxLayer.userInteractionEnabled = NO;
        [self->_window addSubview:self->_fxLayer];

        self->_ball = [UIButton buttonWithType:UIButtonTypeCustom];
        self->_ball.frame = CGRectMake(bounds.size.width - 62, bounds.size.height * 0.35, 48, 48);
        [self->_ball setTitle:@"" forState:UIControlStateNormal];
        [self->_ball.titleLabel setFont:[UIFont boldSystemFontOfSize:17]];
        [self->_ball addTarget:self action:@selector(ballTapped:) forControlEvents:UIControlEventTouchUpInside];
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(ballPanned:)];
        [self->_ball addGestureRecognizer:pan];
        // 长按悬浮球 = 强制急停（点按失效时的备用通道）
        UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc]
            initWithTarget:self action:@selector(ballLongPressed:)];
        lp.minimumPressDuration = 0.6;
        [self->_ball addGestureRecognizer:lp];
        [self->_window addSubview:self->_ball];

        self->_status = [[UILabel alloc] initWithFrame:CGRectMake(0, 90, bounds.size.width, 30)];
        self->_status.textAlignment = NSTextAlignmentCenter;
        self->_status.font = [UIFont systemFontOfSize:13];
        self->_status.textColor = [UIColor whiteColor];
        self->_status.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.55];
        self->_status.layer.cornerRadius = 8;
        self->_status.clipsToBounds = YES;
        self->_status.hidden = YES;
        [self->_window addSubview:self->_status];

        [self buildMenu];
        [self applyStyle];

        // 截图前后临时隐藏，避免悬浮球被识别进去
        __weak typeof(self) weak = self;
        [ACRecognition shared].beforeCapture = ^{ [weak setTemporaryHidden:YES]; };
        [ACRecognition shared].afterCapture  = ^{ [weak setTemporaryHidden:NO]; };
        [ACRecorder shared].excludeWindow = self->_window;

        [HIDTouch shared].onTouch = ^(ACTouchPhase phase, CGPoint point, NSUInteger tid) {
            [weak drawTrailAt:point phase:phase];
        };
        [ACTaskRunner shared].onStateChanged = ^(BOOL running) { [weak updateState]; };
        [ACTaskRunner shared].onHighlight = ^(NSArray<NSValue *> *rects) { [weak drawHighlights:rects]; };

        // 【v13】启动即吸附（强制）：只要悬浮球显示，加载后直接收成右缘白色长条，
        // 不再受「贴边收纳」开关或 3 秒延迟影响；点长条仍可展开菜单。
        if ([ACConfig shared].floatMode) {
            [self collapseBallToLeft:NO atY:bounds.size.height * 0.5 animated:NO];
            ACLog(@"启动即吸附：悬浮球已收为右边缘白色长条");
            // 启动布局竞态复核：部分 App 在 dylib 载入时窗口尚未就绪，
            // 0.6s/1.2s 两次幂等确认，期间用户操作过则作废，不会强行抢回。
            NSInteger snapToken = ++self->_startupSnapToken;
            for (int i = 1; i <= 2; i++) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * i * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    if (self->_startupSnapToken != snapToken) return;
                    if (self->_edgeCollapsed || self->_menuShown || !self->_window) return;
                    if (![ACConfig shared].floatMode || [ACTaskRunner shared].running) return;
                    [self collapseBallToLeft:NO atY:self->_ball.center.y animated:NO];
                    ACLog(@"启动即吸附复核：长条已就位");
                });
            }
        }

        ACLog(@"悬浮面板已挂载");
        [self updateState];
    });
}

- (void)hide {
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_window.hidden = YES;
        self->_window = nil;
    });
}

- (void)setTemporaryHidden:(BOOL)hidden {
    _tempHidden = hidden;
    void (^apply)(void) = ^{ self->_window.alpha = hidden ? 0 : 1; };
    if ([NSThread isMainThread]) apply();
    else dispatch_sync(dispatch_get_main_queue(), apply);
}

#pragma mark - 悬浮球外观：普通蓝球 / 贴边白色长条

// 白色箭头图标：代码绘制，不依赖 emoji / 字符 / 外部图片资源，注入任何 App 都能显示。
// AlwaysOriginal 保证不被 UIButton 的 tintColor 染成别的颜色。
static UIImage *ACWhiteArrowImage(void) {
    static UIImage *img = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        CGSize s = CGSizeMake(30, 30);
        UIGraphicsBeginImageContextWithOptions(s, NO, 0);
        UIBezierPath *p = [UIBezierPath bezierPath];
        [p moveToPoint:CGPointMake(3, 10)];
        [p addLineToPoint:CGPointMake(15, 10)];
        [p addLineToPoint:CGPointMake(15, 4)];
        [p addLineToPoint:CGPointMake(28, 15)];
        [p addLineToPoint:CGPointMake(15, 26)];
        [p addLineToPoint:CGPointMake(15, 20)];
        [p addLineToPoint:CGPointMake(3, 20)];
        [p closePath];
        [[UIColor whiteColor] setFill];
        [p fill];
        UIImage *raw = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
        img = [raw imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
    });
    return img;
}

// 所有会改 _ball 标题/颜色的地方都走这里，避免长条状态被 applyStyle/updateState 覆盖
- (void)applyBallLook {
    if (!_ball) return;
    ACConfig *c = [ACConfig shared];
    BOOL running = [ACTaskRunner shared].running;
    _ball.hidden = !c.floatMode;
    if (_edgeCollapsed) {
        [_ball setTitle:@"" forState:UIControlStateNormal];
        [_ball setImage:nil forState:UIControlStateNormal];
        _ball.layer.cornerRadius = 5;
        _ball.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.95];
        _ball.layer.shadowColor = [UIColor blackColor].CGColor;
        _ball.layer.shadowOpacity = 0.28;
        _ball.layer.shadowRadius = 3;
        _ball.layer.shadowOffset = CGSizeZero;
        return;
    }
    _ball.layer.shadowOpacity = 0;
    _ball.layer.cornerRadius = (c.floatShape == 1) ? 24 : 8;
    _ball.backgroundColor = ACBlue;
    [_ball setTitleColor:ACOnTheme forState:UIControlStateNormal];
    UIImage *icon = nil;
    if (c.customIcon) {
        NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        NSString *custom = [[NSUserDefaults standardUserDefaults] stringForKey:kACKeyCustomIconPath];
        NSString *path = custom.length ? custom
                : [docs stringByAppendingPathComponent:@"LBB5_CustomFloatingIcon.png"];
        icon = [UIImage imageWithContentsOfFile:path];
    }
    if (icon) {
        [_ball setTitle:@"" forState:UIControlStateNormal];
        [_ball setImage:icon forState:UIControlStateNormal];
        _ball.imageView.contentMode = UIViewContentModeScaleAspectFill;
        _ball.imageEdgeInsets = UIEdgeInsetsZero;
    } else if (running) {
        [_ball setImage:nil forState:UIControlStateNormal];
        [_ball setTitle:@"停" forState:UIControlStateNormal];
    } else {
        // 清理 emoji 之后普通态悬浮球一直是空白，真机上找不着入口：恢复白色箭头
        [_ball setTitle:@"" forState:UIControlStateNormal];
        [_ball setImage:ACWhiteArrowImage() forState:UIControlStateNormal];
        _ball.imageView.contentMode = UIViewContentModeScaleAspectFit;
        _ball.imageEdgeInsets = UIEdgeInsetsMake(11, 11, 11, 11);
    }
}

// 贴边吸附隐藏：变成 10×76 的白色圆角长条，大部分藏在屏幕外，只露约 8pt
- (void)collapseBallToLeft:(BOOL)left atY:(CGFloat)y animated:(BOOL)animated {
    _edgeCollapsed = YES;
    _edgeSide = left ? -1 : 1;
    CGRect b = [UIScreen mainScreen].bounds;
    _edgeY = MIN(MAX(y, 76), b.size.height - 76);
    CGFloat cx = left ? 3.0 : b.size.width - 3.0;
    void (^apply)(void) = ^{
        self->_ball.bounds = CGRectMake(0, 0, 10, 76);
        self->_ball.center = CGPointMake(cx, self->_edgeY);
    };
    if (animated) [UIView animateWithDuration:0.45 animations:apply]; else apply();
    [self applyBallLook];
}

// 松手后先保持圆球可见 N 秒（默认 3 秒，可自定义），再自动收成白色长条。
// 期间点球/再拖动/展开都会作废这次收起，避免"还没点就消失"。
- (void)scheduleEdgeCollapse:(BOOL)left atY:(CGFloat)y {
    [self cancelEdgeCollapse];
    double delay = [ACConfig shared].floatEdgeDelaySec;
    if (delay <= 0.05) { [self collapseBallToLeft:left atY:y animated:YES]; return; }
    NSInteger token = _edgeCollapseToken;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (self->_edgeCollapseToken != token) return;      // 期间又操作过球
        if (self->_edgeCollapsed || self->_menuShown) return;
        if (![ACConfig shared].floatEdge) return;
        if ([ACTaskRunner shared].running) return;          // 执行中保持圆球，方便一键急停
        [self collapseBallToLeft:left atY:y animated:YES];
    });
}

- (void)cancelEdgeCollapse { _edgeCollapseToken++; }

// 点长条 / 开始拖动 → 展开回 48×48 的圆球
- (void)expandBallAnimated:(BOOL)animated {
    [self cancelEdgeCollapse];
    if (!_edgeCollapsed) return;
    _edgeCollapsed = NO;
    CGRect b = [UIScreen mainScreen].bounds;
    CGFloat x = (_edgeSide < 0) ? 30 : b.size.width - 30;
    void (^apply)(void) = ^{
        self->_ball.bounds = CGRectMake(0, 0, 48, 48);
        self->_ball.center = CGPointMake(x, self->_edgeY);
    };
    if (animated) [UIView animateWithDuration:0.30 animations:apply]; else apply();
    [self applyBallLook];
    [self positionMenuAtX:x y:_edgeY];
}

- (void)positionMenuAtX:(CGFloat)x y:(CGFloat)y {
    if (!_menu) return;
    CGRect b = [UIScreen mainScreen].bounds;
    CGFloat mw = _menu.frame.size.width;
    CGFloat mx = MIN(MAX(8, x - 100), b.size.width - mw - 8);
    _menu.frame = CGRectMake(mx, MIN(b.size.height - 290, y + 32), mw, _menu.frame.size.height);
}

#pragma mark - 样式

- (void)applyStyle {
    ACConfig *c = [ACConfig shared];
    dispatch_async(dispatch_get_main_queue(), ^{
        // 【v13】关掉「贴边收纳」只取消待收起，不把已收起的长条突然弹出；
        // 长条由用户点开/拖动展开，避免设置变更或启动竞态把吸附态冲掉。
        if (!c.floatEdge) [self cancelEdgeCollapse];
        self->_trailLayer.hidden = !c.touchTrail;
        [self applyBallLook];
    });
}

- (void)settingsChanged:(NSNotification *)n { [self applyStyle]; [self updateState]; }

#pragma mark - 菜单

- (void)buildMenu {
    CGFloat w = 196, h = 352;
    CGRect bounds = [UIScreen mainScreen].bounds;
    _menu = [[UIView alloc] initWithFrame:CGRectMake(bounds.size.width - w - 12,
                                                     bounds.size.height * 0.35 + 56, w, h)];
    _menu.backgroundColor = [[UIColor colorWithWhite:0.98 alpha:0.96] colorWithAlphaComponent:0.96];
    _menu.layer.cornerRadius = 14;
    _menu.layer.shadowColor = [UIColor blackColor].CGColor;
    _menu.layer.shadowOpacity = 0.18;
    _menu.layer.shadowRadius = 12;
    _menu.hidden = YES;
    [_window addSubview:_menu];

    NSArray *titles = @[@"开始 / 停止执行", @"编辑动作（加脚本）", @"立即自动执行",
                        @"取消自动执行", @"设置", @"脚本管理", @"隐藏悬浮球"];
    for (NSInteger i = 0; i < (NSInteger)titles.count; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        b.frame = CGRectMake(12, 12 + i * 44, w - 24, 38);
        [b setTitle:titles[i] forState:UIControlStateNormal];
        [b setTitleColor:[UIColor colorWithWhite:0.15 alpha:1] forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:14];
        b.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        b.titleEdgeInsets = UIEdgeInsetsMake(0, 8, 0, 0);
        b.layer.cornerRadius = 9;
        if (i == 0) {   // 主操作（开始/停止）用蓝色渐变突出
            [b setTitleColor:ACOnTheme forState:UIControlStateNormal];
            b.backgroundColor = ACBlue;
            ACApplyBlueGradient(b);
        } else {
            [b setTitleColor:ACInk forState:UIControlStateNormal];
            b.backgroundColor = ACCard;
            b.layer.borderWidth = 0.5;
            b.layer.borderColor = ACHair.CGColor;
        }
        b.tag = 100 + i;
        [b addTarget:self action:@selector(menuAction:) forControlEvents:UIControlEventTouchUpInside];
        [_menu addSubview:b];
    }
    UILabel *tip = [[UILabel alloc] initWithFrame:CGRectMake(12, 12 + 7*44 + 2, w - 24, 20)];
    tip.text = @"音量键 = 随时急停";
    tip.font = [UIFont systemFontOfSize:11];
    tip.textColor = [UIColor colorWithWhite:0.4 alpha:1];
    [_menu addSubview:tip];
}

- (void)ballTapped:(UIButton *)b {
    [self cancelEdgeCollapse];   // 用户点了球，取消待收起
    self->_startupSnapToken++;   // 用户已接手，作废启动吸附复核
    // 录制中：点悬浮球 = 停止录制，事件写回动作编辑器
    if ([ACRecorder shared].recording) {
        [[ACRecorder shared] stopRecording];
        [[NSNotificationCenter defaultCenter] postNotificationName:kACNotifyEditorRecordDone object:nil];
        return;
    }
    // 执行中：点悬浮球 = 立即急停（不再弹菜单，最可靠的一键停止方式）
    if ([ACTaskRunner shared].running) {
        [ACTaskRunner emergencyStop];
        [[ACAutoStart shared] cancelPending];
        return;
    }
    // 贴边白色长条：点一下展开成圆球并顺手打开菜单
    if (_edgeCollapsed) {
        [self expandBallAnimated:YES];
        if (!_menuShown) [self toggleMenu];
        return;
    }
    [self toggleMenu];
}

- (void)ballLongPressed:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    [ACTaskRunner emergencyStop];
    [[ACAutoStart shared] cancelPending];
}

- (void)flashToast:(NSString *)text {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSInteger token = ++self->_toastToken;
        self->_status.text = text;
        self->_status.hidden = NO;
        // toast 是"临时提示"，执行中也必须到点收起。旧版只在 !running 时收起，
        // 脚本一跑就是常驻，识别未命中每轮刷同一条长备注 → 看起来像"卡在某一步"。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (token != self->_toastToken) return;      // 已被更新的一条取代，不动
            self->_status.hidden = YES;
            // 执行中收起后立刻恢复"正在执行 第 N 轮"常驻状态，避免状态条空着
            if ([ACTaskRunner shared].running) [self updateState];
        });
    });
}

- (void)toggleMenu {
    _menuShown = !_menuShown;
    _menu.hidden = !_menuShown;
    if (_menuShown) [self updateState];
}

- (void)menuAction:(UIButton *)b {
    _menuShown = NO;
    _menu.hidden = YES;
    NSInteger tag = b.tag;
    switch (tag) {
        case 100: {
            ACConfig *c = [ACConfig shared];
            [[ACTaskRunner shared] toggleWithActions:c.actions overallRepeat:c.overallRepeat];
            break;
        }
        case 101: [[ACActionEditor shared] showInWindow:[self editingWindow]]; break;
        case 102: [[ACAutoStart shared] triggerNow]; break;
        case 103: [[ACAutoStart shared] cancelPending]; break;
        case 104: [self openSettings]; break;
        case 105: [self openScriptManager]; break;
        case 106: [ACConfig shared].floatMode = NO; [self applyStyle]; break;
    }
    // 【v13】菜单操作后重新吸附：点长条展开菜单→操作完→立刻收回边缘长条。
    // 执行中/打开二级面板时暂保持圆球（便于急停/操作），二级面板关闭时再回收。
    BOOL openedSubPanel = (tag == 101 || tag == 104 || tag == 105);   // 编辑器/设置/脚本管理
    BOOL nowRunning = [ACTaskRunner shared].running;
    if (!openedSubPanel && !nowRunning && [ACConfig shared].floatMode) {
        [self collapseBallToLeft:(_edgeSide < 0) atY:(_edgeY > 0 ? _edgeY : [UIScreen mainScreen].bounds.size.height * 0.5)
                        animated:YES];
    }
}

- (void)openSettings {
    [[ACSettingsPanel shared] showInWindow:[self editingWindow]];
}

#pragma mark - 编辑专用窗口

// 普通 UIWindow（可成为 keyWindow，UITextField 才能弹键盘）。
// 悬浮窗口本身永不成为 keyWindow，否则会抢走原版面板的触摸路由。
- (UIWindow *)editingWindow {
    if (!gACHitDiag) gACHitDiag = [NSMutableString string];
    if (!_editingWindow) {
        CGRect bounds = [UIScreen mainScreen].bounds;
        _editingWindow = [[ACHitTestWindow alloc] initWithFrame:bounds];
        _editingWindow.acAllowKey = YES;   // 输入框需要键盘
        _editingWindow.windowLevel = UIWindowLevelAlert + 50;
        _editingWindow.accessibilityIdentifier = @"LBB5_AC_WINDOW";  // 编辑窗抢了 keyWindow，OCR 必须排除
        _editingWindow.tintColor = ACThemeText;   // 系统弹窗/按钮也跟随琥珀金主题
        _editingWindow.backgroundColor = [UIColor clearColor];
        _editingWindow.rootViewController = [[UIViewController alloc] init];
        // rootVC 的全屏 view 绝不能拦截触摸，否则设置面板关掉后窗口仍吞事件
        _editingWindow.rootViewController.view.userInteractionEnabled = NO;
        if (@available(iOS 13.0, *)) {
            for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
                if ([scene isKindOfClass:[UIWindowScene class]]) {
                    _editingWindow.windowScene = (UIWindowScene *)scene;
                    break;
                }
            }
        }
    }
    _editingWindow.hidden = NO;
    [_editingWindow makeKeyAndVisible];
    return _editingWindow;
}

- (void)hideEditingWindow {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_editingWindow) {
            self->_editingWindow.hidden = YES;
            // 把 key 还给宿主 App
            UIWindow *app = nil;
            if ([[UIApplication sharedApplication] respondsToSelector:@selector(keyWindow)]) {
                app = [UIApplication sharedApplication].keyWindow;
            }
            if (!app || app == self->_editingWindow) {
                for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
                    if ([scene isKindOfClass:[UIWindowScene class]]) {
                        UIWindow *w = nil;
                        if (@available(iOS 15.0, *)) w = ((UIWindowScene *)scene).keyWindow;
                        if (w && w != self->_editingWindow) { app = w; break; }
                    }
                }
            }
            if (app) {
                // canBecomeKeyWindow/keyWindow(场景) 在新 SDK 标记为 iOS15+，做版本保护
                BOOL canKey = YES;
                if (@available(iOS 15.0, *)) canKey = [app canBecomeKeyWindow];
                if (canKey) [app makeKeyWindow];
            }
        }
        // 二级面板（编辑器/设置/脚本管理）关闭后重新吸附，保持全程边缘长条态
        if ([ACConfig shared].floatMode && ![ACTaskRunner shared].running && !self->_menuShown) {
            [self collapseBallToLeft:(self->_edgeSide < 0)
                                atY:(self->_edgeY > 0 ? self->_edgeY : [UIScreen mainScreen].bounds.size.height * 0.5)
                            animated:YES];
        }
    });
}

- (void)openScriptManager {
    // 完整脚本管理面板：列表 / 加载 / 另存 / 重命名 / 删除 / 复制 / 粘贴导入 / 设为自启脚本
    [[ACScriptManager shared] showInWindow:[self editingWindow]];
}

#pragma mark - 拖动 / 边缘吸附

- (void)ballPanned:(UIPanGestureRecognizer *)g {
    static CGPoint start;
    if (g.state == UIGestureRecognizerStateBegan) {
        self->_startupSnapToken++;   // 用户开始拖动，作废启动吸附复核
        [self cancelEdgeCollapse];
        // 长条也能直接拖动：先展开成圆球再拖，避免细条抓不住
        if (_edgeCollapsed) [self expandBallAnimated:NO];
        start = _ball.center;
        return;
    }
    CGPoint t = [g translationInView:_window];
    _ball.center = CGPointMake(start.x + t.x, start.y + t.y);
    if (g.state == UIGestureRecognizerStateEnded) {
        CGRect b = [UIScreen mainScreen].bounds;
        // 【v13】按「球边缘到屏幕边的距离」判近边，不用中心点：
        // 球宽 48pt，中心距边 30pt 时一侧边缘已贴到 6pt 内，靠边判定必须看边缘间距。
        CGRect f = _ball.frame;
        CGFloat leftGap  = CGRectGetMinX(f);
        CGFloat rightGap = CGRectGetMaxX(b) - CGRectGetMaxX(f);
        BOOL nearEdge = (leftGap <= 60 || rightGap <= 60);
        BOOL left = nearEdge ? (leftGap <= rightGap) : (_ball.center.x < b.size.width / 2);
        CGFloat x = left ? 30 : b.size.width - 30;
        CGFloat y = MIN(MAX(_ball.center.y, 60), b.size.height - 60);
        if (nearEdge) {
            // 靠边松手即吸附：0 延迟、不看开关与执行态（急停仍可用音量键/点长条展开）
            [self cancelEdgeCollapse];
            [self collapseBallToLeft:left atY:y animated:YES];
            [self positionMenuAtX:x y:y];
            return;
        }
        [UIView animateWithDuration:0.25 animations:^{
            self->_ball.center = CGPointMake(x, y);
        } completion:^(BOOL finished) {
            // 非靠边松手：先保持圆球可见 N 秒（默认 3 秒，设置页可改），再自动收成白色长条
            if ([ACConfig shared].floatEdge) [self scheduleEdgeCollapse:left atY:y];
        }];
        [self positionMenuAtX:x y:y];
    }
}

#pragma mark - 状态 / 轨迹 / 命中框

- (void)updateState {
    dispatch_async(dispatch_get_main_queue(), ^{
        ACTaskRunner *runner = [ACTaskRunner shared];
        ACAutoStart *as = [ACAutoStart shared];
        NSString *text = nil;
        if (runner.running) {
            text = [NSString stringWithFormat:@"正在执行  第 %ld 轮  按音量键停止", (long)runner.currentRound];
        } else if (as.phase == ACAutoStartPhaseCountdown || as.phase == ACAutoStartPhaseWaitingUI ||
                   as.phase == ACAutoStartPhaseFailed || as.phase == ACAutoStartPhaseStarted) {
            text = as.statusText;
        }
        self->_status.text = text;
        self->_status.hidden = (text.length == 0);
        [self applyBallLook];   // 长条状态下不要被覆盖成停止/开始标记
        if (self->_menuShown) {
            UIButton *b = [self->_menu viewWithTag:100];
            [b setTitle:runner.running ? @"停止执行" : @"开始执行" forState:UIControlStateNormal];
        }
    });
}

- (void)showTapMarkerAt:(CGPoint)p {
    if (![ACConfig shared].showTapMarker) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self->_fxLayer) return;
        CGFloat s = 46;
        UIColor *red = [UIColor colorWithRed:1.0 green:0.25 blue:0.2 alpha:1];
        UIView *m = [[UIView alloc] initWithFrame:CGRectMake(0, 0, s, s)];
        m.center = p;
        m.backgroundColor = [UIColor clearColor];
        m.userInteractionEnabled = NO;
        m.layer.borderColor = red.CGColor;
        m.layer.borderWidth = 2.5;
        m.layer.cornerRadius = s / 2;
        // 十字线
        UIView *hl = [[UIView alloc] initWithFrame:CGRectMake(4, s/2 - 0.75, s - 8, 1.5)];
        hl.backgroundColor = red;
        UIView *vl = [[UIView alloc] initWithFrame:CGRectMake(s/2 - 0.75, 4, 1.5, s - 8)];
        vl.backgroundColor = red;
        [m addSubview:hl]; [m addSubview:vl];
        // 中心点
        UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(s/2 - 3, s/2 - 3, 6, 6)];
        dot.backgroundColor = red;
        dot.layer.cornerRadius = 3;
        [m addSubview:dot];

        [self->_fxLayer addSubview:m];
        m.transform = CGAffineTransformMakeScale(1.8, 1.8);
        m.alpha = 0;
        [UIView animateWithDuration:0.12 animations:^{
            m.transform = CGAffineTransformIdentity;
            m.alpha = 1;
        } completion:^(BOOL f) {
            [UIView animateWithDuration:0.45 delay:0.18 options:UIViewAnimationOptionCurveEaseOut animations:^{
                m.alpha = 0;
                m.transform = CGAffineTransformMakeScale(0.8, 0.8);
            } completion:^(BOOL f2) { [m removeFromSuperview]; }];
        }];
    });
}

- (void)drawTrailAt:(CGPoint)point phase:(ACTouchPhase)phase {
    ACConfig *c = [ACConfig shared];
    if (!c.touchTrail || phase == ACTouchPhaseEnded) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 30, 30)];
        dot.center = point;
        dot.backgroundColor = [UIColor clearColor];
        if (c.touchRing) {
            dot.layer.borderColor = [UIColor systemRedColor].CGColor;
            dot.layer.borderWidth = 2;
            dot.layer.cornerRadius = 15;
        }
        if (c.touchText.length) {
            UILabel *lb = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 30, 30)];
            lb.text = c.touchText;
            lb.textAlignment = NSTextAlignmentCenter;
            lb.font = [UIFont systemFontOfSize:16];
            [dot addSubview:lb];
        }
        [self->_trailLayer addSubview:dot];
        [UIView animateWithDuration:0.6 animations:^{ dot.alpha = 0; dot.transform = CGAffineTransformMakeScale(1.6, 1.6); }
            completion:^(BOOL f) { [dot removeFromSuperview]; }];
    });
}

- (void)drawHighlights:(NSArray<NSValue *> *)rects {
    dispatch_async(dispatch_get_main_queue(), ^{
        for (UIView *v in self->_highlights) [v removeFromSuperview];
        [self->_highlights removeAllObjects];
        for (NSValue *v in rects) {
            CGRect r = v.CGRectValue;
            UIView *box = [[UIView alloc] initWithFrame:r];
            box.backgroundColor = [UIColor clearColor];
            box.layer.borderColor = [UIColor systemGreenColor].CGColor;
            box.layer.borderWidth = 2;
            [self->_trailLayer addSubview:box];
            [self->_highlights addObject:box];
        }
    });
}

@end
