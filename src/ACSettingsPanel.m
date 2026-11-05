//
//  ACSettingsPanel.m
//
#import "ACSettingsPanel.h"
#import "ACConfig.h"
#import "ACAutoStart.h"
#import "ACTaskRunner.h"
#import "ACAction.h"
#import "HIDTouch.h"
#import "ACFloatingPanel.h"
#import "ACActionEditor.h"
#import "ACOriginalBridge.h"
#import <objc/runtime.h>

typedef void (^ACRowAction)(UIView *control);
static char kACRowActionKey;
static char kACFieldKey;

// 面板固定白底，文字必须写死深色，否则在暗色模式的宿主 App 里会变成"白底白字"
#define ACPanelText   [UIColor colorWithWhite:0.15 alpha:1]
#define ACPanelMuted  [UIColor colorWithWhite:0.45 alpha:1]

@interface ACSettingsPanel () {
    UIView      *_mask;
    UIView      *_panel;
    UIScrollView *_scroll;
    CGFloat      _y;
    UIWindow    *_host;
    NSMutableArray<UITextField *> *_fields;
}
@end

@implementation ACSettingsPanel

+ (instancetype)shared {
    static ACSettingsPanel *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[ACSettingsPanel alloc] init]; });
    return s;
}

- (void)showInWindow:(UIWindow *)window {
    _host = window;
    _fields = [NSMutableArray array];
    CGRect b = [UIScreen mainScreen].bounds;
    CGFloat w = MIN(b.size.width - 24, 420);
    CGFloat h = MIN(b.size.height - 100, 680);

    _mask = [[UIView alloc] initWithFrame:b];
    _mask.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.4];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(close)];
    [_mask addGestureRecognizer:tap];
    [window addSubview:_mask];

    _panel = [[UIView alloc] initWithFrame:CGRectMake((b.size.width - w)/2, (b.size.height - h)/2, w, h)];
    _panel.backgroundColor = [UIColor colorWithWhite:0.97 alpha:1.0];
    _panel.layer.cornerRadius = 16;
    _panel.clipsToBounds = YES;
    [_mask addSubview:_panel];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, w - 56, 46)];
    title.text = @"  连点器 5.0 · 设置";
    title.font = [UIFont boldSystemFontOfSize:16];
    title.textColor = ACPanelText;
    [_panel addSubview:title];
    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    close.frame = CGRectMake(w - 52, 6, 44, 34);
    [close setTitle:@"关闭" forState:UIControlStateNormal];
    [close addTarget:self action:@selector(close) forControlEvents:UIControlEventTouchUpInside];
    [_panel addSubview:close];

    _scroll = [[UIScrollView alloc] initWithFrame:CGRectMake(0, 46, w, h - 46)];
    [_panel addSubview:_scroll];
    _y = 8;

    [self buildContent];

    _scroll.contentSize = CGSizeMake(w, _y + 20);
}

- (void)close {
    // 输入结束 + 保存
    for (UITextField *f in _fields) [f resignFirstResponder];
    [_mask removeFromSuperview];
    [[ACFloatingPanel shared] hideEditingWindow];   // 隐藏编辑窗口，把 keyWindow 还给宿主 App
    [[ACConfig shared] saveCurrentIfNeeded];
    [[ACAutoStart shared] refreshConfig];
    [[ACFloatingPanel shared] updateState];
}

#pragma mark - 行构建器

- (CGFloat)rowWidth { return _scroll.frame.size.width - 24; }

- (UILabel *)section:(NSString *)text {
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(12, _y, [self rowWidth], 26)];
    l.text = text;
    l.font = [UIFont boldSystemFontOfSize:13];
    l.textColor = [UIColor colorWithRed:0.10 green:0.35 blue:0.75 alpha:1];
    [_scroll addSubview:l];
    _y += 30;
    return l;
}

- (void)switchRow:(NSString *)text on:(BOOL)on changed:(ACRowAction)action {
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(12, _y, [self rowWidth] - 64, 34)];
    l.text = text; l.font = [UIFont systemFontOfSize:13];
    l.textColor = ACPanelText;
    [_scroll addSubview:l];
    UISwitch *s = [[UISwitch alloc] initWithFrame:CGRectMake(_scroll.frame.size.width - 64, _y + 2, 51, 31)];
    s.on = on; s.tag = (NSInteger)_fields.count + 9000;
    [s addTarget:self action:@selector(switchChanged:) forControlEvents:UIControlEventValueChanged];
    objc_setAssociatedObject(s, &kACRowActionKey, [action copy], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [_scroll addSubview:s];
    _y += 40;
}

- (void)inputRow:(NSString *)text value:(NSString *)value placeholder:(NSString *)ph key:(NSString *)key {
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(12, _y, [self rowWidth] - 130, 34)];
    l.text = text; l.font = [UIFont systemFontOfSize:13];
    l.textColor = ACPanelText;
    [_scroll addSubview:l];
    UITextField *tf = [[UITextField alloc] initWithFrame:CGRectMake(_scroll.frame.size.width - 132, _y + 2, 120, 30)];
    tf.borderStyle = UITextBorderStyleRoundedRect;
    tf.font = [UIFont systemFontOfSize:12];
    tf.text = value;
    tf.textColor = ACPanelText;
    tf.attributedPlaceholder = [[NSAttributedString alloc] initWithString:(ph ?: @"")
        attributes:@{NSForegroundColorAttributeName: ACPanelMuted, NSFontAttributeName: [UIFont systemFontOfSize:11]}];
    tf.keyboardType = ([key isEqualToString:@"bundle"] || [key isEqualToString:@"script"])
                      ? UIKeyboardTypeDefault : UIKeyboardTypeNumbersAndPunctuation;
    tf.backgroundColor = [UIColor whiteColor];
    objc_setAssociatedObject(tf, &kACFieldKey, key, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [tf addTarget:self action:@selector(fieldChanged:) forControlEvents:UIControlEventEditingDidEnd];
    [_fields addObject:tf];
    [_scroll addSubview:tf];
    _y += 40;
}

- (void)buttonRow:(NSString *)text action:(ACRowAction)action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.frame = CGRectMake(12, _y, [self rowWidth], 34);
    [b setTitle:text forState:UIControlStateNormal];
    [b setTitleColor:ACPanelText forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:13];
    b.backgroundColor = [UIColor whiteColor];
    b.layer.cornerRadius = 8;
    [b addTarget:self action:@selector(buttonTapped:) forControlEvents:UIControlEventTouchUpInside];
    objc_setAssociatedObject(b, &kACRowActionKey, [action copy], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [_scroll addSubview:b];
    _y += 40;
}

- (void)switchChanged:(UISwitch *)s {
    ACRowAction a = objc_getAssociatedObject(s, &kACRowActionKey);
    if (a) a(s);
}
- (void)buttonTapped:(UIButton *)b {
    ACRowAction a = objc_getAssociatedObject(b, &kACRowActionKey);
    if (a) a(b);
}
- (void)fieldChanged:(UITextField *)tf {
    NSString *key = objc_getAssociatedObject(tf, &kACFieldKey);
    if (!key) return;
    ACConfig *c = [ACConfig shared];
    double v = [tf.text doubleValue];
    if ([key isEqualToString:@"delay"])        c.autoStartDelay = MAX(0, v);
    else if ([key isEqualToString:@"repeat"])  c.autoStartOverallRepeat = (NSInteger)v;
    else if ([key isEqualToString:@"gap"])     c.autoStartMinGap = MAX(0, v);
    else if ([key isEqualToString:@"overall"]) c.overallRepeat = MAX(0, (NSInteger)v);
    else if ([key isEqualToString:@"bundle"])  c.autoStartBundleFilter = tf.text ?: @"";
    else if ([key isEqualToString:@"script"])  c.autoStartScriptName = tf.text ?: @"";
    else if ([key isEqualToString:@"timedStart"]) c.timedStartSec = (NSInteger)v;
    else if ([key isEqualToString:@"timedStop"])  c.timedStopSec = (NSInteger)v;
    else if ([key isEqualToString:@"roundMs"])    c.roundIntervalMs = MAX(20, (NSInteger)v);
    else if ([key isEqualToString:@"channel"]) {
        NSInteger ch = (NSInteger)v;
        if (ch < 0 || ch > 2) ch = 2;
        c.injectChannel = ch;
    }
}

#pragma mark - 内容

- (void)buildContent {
    ACConfig *c = [ACConfig shared];
    __weak typeof(self) weak = self;

    [self section:@"①  随软件启动自动执行（本次新增）"];
    [self switchRow:@"总开关：随 App 启动自动执行" on:c.autoStartEnabled changed:^(UIView *v) {
        [ACConfig shared].autoStartEnabled = [(UISwitch *)v isOn];
    }];
    [self inputRow:@"启动后延迟（秒）" value:[NSString stringWithFormat:@"%.1f", c.autoStartDelay]
       placeholder:@"3" key:@"delay"];
    [self inputRow:@"自动执行脚本名（空=当前配置）" value:c.autoStartScriptName
       placeholder:@"留空使用当前动作" key:@"script"];
    [self inputRow:@"自动执行整体次数（-1跟随/0无限）"
             value:[NSString stringWithFormat:@"%ld", (long)c.autoStartOverallRepeat]
       placeholder:@"-1" key:@"repeat"];
    [self inputRow:@"最小触发间隔（秒）" value:[NSString stringWithFormat:@"%.1f", c.autoStartMinGap]
       placeholder:@"10" key:@"gap"];
    [self inputRow:@"仅对指定 Bundle 生效（逗号分隔）" value:c.autoStartBundleFilter
       placeholder:@"留空=所有被注入App" key:@"bundle"];
    [self switchRow:@"每次回到前台都执行" on:c.autoStartOnEveryForeground changed:^(UIView *v) {
        [ACConfig shared].autoStartOnEveryForeground = [(UISwitch *)v isOn];
    }];
    [self switchRow:@"每个进程仅自动执行一次" on:c.autoStartOnlyOnce changed:^(UIView *v) {
        [ACConfig shared].autoStartOnlyOnce = [(UISwitch *)v isOn];
    }];
    [self switchRow:@"显示倒计时提示（可点击取消）" on:c.autoStartCountdown changed:^(UIView *v) {
        [ACConfig shared].autoStartCountdown = [(UISwitch *)v isOn];
    }];
    [self switchRow:@"音量键急停（执行/倒计时都有效）" on:c.volumeKeyStop changed:^(UIView *v) {
        [ACConfig shared].volumeKeyStop = [(UISwitch *)v isOn];
    }];
    [self buttonRow:@"⚡ 立即自动执行一次（忽略开关）" action:^(UIView *v) {
        [[ACAutoStart shared] triggerNow];
    }];
    [self buttonRow:@"✕ 取消待执行的自动启动" action:^(UIView *v) {
        [[ACAutoStart shared] cancelPending];
    }];

    [self section:@"②  整体执行设置"];
    [self inputRow:@"整体执行次数（0=无限循环）"
             value:[NSString stringWithFormat:@"%ld", (long)c.overallRepeat]
       placeholder:@"0" key:@"overall"];
    [self inputRow:@"每轮间隔（毫秒，点击频率）"
             value:[NSString stringWithFormat:@"%ld", (long)c.roundIntervalMs]
       placeholder:@"500" key:@"roundMs"];
    [self inputRow:@"定时启动（当天秒数，-1关闭）"
             value:[NSString stringWithFormat:@"%ld", (long)c.timedStartSec]
       placeholder:@"-1" key:@"timedStart"];
    [self inputRow:@"定时停止（当天秒数，-1关闭）"
             value:[NSString stringWithFormat:@"%ld", (long)c.timedStopSec]
       placeholder:@"-1" key:@"timedStop"];

    [self section:@"③  动作列表与脚本"];
    [self buttonRow:[NSString stringWithFormat:@"动作列表：%lu 个（点此添加/编辑动作）",
                     (unsigned long)c.actions.count] action:^(UIView *v) {
        [[ACActionEditor shared] showInWindow:_host];
    }];
    [self buttonRow:@"保存当前配置（自动保存）" action:^(UIView *v) {
        [[ACConfig shared] saveCurrentIfNeeded];
    }];
    [self switchRow:@"自动保存当前配置，下次打开恢复" on:c.autoSave changed:^(UIView *v) {
        [ACConfig shared].autoSave = [(UISwitch *)v isOn];
    }];

    [self section:@"④  触摸注入通道"];
    [self inputRow:@"注入通道（0触摸/1全局/2双路）"
             value:[NSString stringWithFormat:@"%ld", (long)c.injectChannel]
       placeholder:@"2" key:@"channel"];
    [self buttonRow:@"测试：注入一次点击（屏幕中心）" action:^(UIView *v) {
        CGPoint p = CGPointMake([UIScreen mainScreen].bounds.size.width / 2,
                                [UIScreen mainScreen].bounds.size.height / 2);
        [[ACFloatingPanel shared] flashToast:@"已发送，3秒内别碰屏幕，稍后显示诊断…"];
        gACDiagTouchReached = NO;
        gACDiagDeadline = [[NSProcessInfo processInfo] systemUptime] + 2.5;
        [[ACFloatingPanel shared] showTapMarkerAt:p];
        [[HIDTouch shared] tapAt:p holdMs:80 touchID:1];
        // 3 秒后给出完整分层诊断（用户截图回报）
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            NSString *diag = [[HIDTouch shared] diagnosticInfo];
            diag = [diag stringByAppendingFormat:@" 到达UIKit=%@",
                    gACDiagTouchReached ? @"✓" : @"✗"];
            [[ACFloatingPanel shared] flashToast:diag];
        });
    }];

    [self buttonRow:@"🔍 原版引擎诊断（在原版手动执行一次后查看）" action:^(UIView *v) {
        NSString *text = [ACOriginalBridge diagnosticText];
        NSString *hit = gACHitDiag.length
            ? [NSString stringWithFormat:@"\n\n===== 窗口命中记录 =====\n%@", gACHitDiag]
            : @"\n\n===== 窗口命中记录 =====\n（空）";
        text = [text stringByAppendingString:hit];
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"原版引擎诊断"
            message:text.length > 1500
                ? [[text substringToIndex:1500] stringByAppendingString:@"\n…（点「复制」看全部）"]
                : text
            preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"📋 复制完整内容" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a) {
                [UIPasteboard generalPasteboard].string = text;
                [[ACFloatingPanel shared] flashToast:@"诊断已复制，可粘贴发送"];
            }]];
        [ac addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
        UIWindow *w = _host ?: [UIApplication sharedApplication].keyWindow;
        [w.rootViewController presentViewController:ac animated:YES completion:nil];
    }];

    [self section:@"⑤  辅助功能（复刻原版）"];
    [self switchRow:@"🛡 无 UI 模式（重启 App 后生效）" on:c.headlessMode changed:^(UIView *v) {
        [ACConfig shared].headlessMode = [(UISwitch *)v isOn];
        [[ACFloatingPanel shared] flashToast:@"重启 App 后生效；无 UI 时连按 3 次音量键可唤出设置"];
    }];
    [self switchRow:@"执行时显示点击位置（红色准星）" on:c.showTapMarker changed:^(UIView *v) { [ACConfig shared].showTapMarker = [(UISwitch *)v isOn]; }];
    [self switchRow:@"防录屏防截屏（被捕获时隐藏内容）" on:c.antiCapture changed:^(UIView *v) { [ACConfig shared].antiCapture = [(UISwitch *)v isOn]; }];
    [self switchRow:@"广告加速（AVPlayer 16 倍速）" on:c.adSpeed changed:^(UIView *v) { [ACConfig shared].adSpeed = [(UISwitch *)v isOn]; }];
    [self switchRow:@"拦截浏览器跳转" on:c.blockJump changed:^(UIView *v) { [ACConfig shared].blockJump = [(UISwitch *)v isOn]; }];
    [self switchRow:@"自动关闭系统弹出界面" on:c.autoClosePopup changed:^(UIView *v) { [ACConfig shared].autoClosePopup = [(UISwitch *)v isOn]; }];
    [self switchRow:@"悬浮球显示" on:c.floatMode changed:^(UIView *v) { [ACConfig shared].floatMode = [(UISwitch *)v isOn]; }];
    [self switchRow:@"悬浮球圆形（关=方形）" on:(c.floatShape == 1) changed:^(UIView *v) { [ACConfig shared].floatShape = [(UISwitch *)v isOn] ? 1 : 0; }];
    [self switchRow:@"触摸轨迹显示" on:c.touchTrail changed:^(UIView *v) { [ACConfig shared].touchTrail = [(UISwitch *)v isOn]; }];
    [self switchRow:@"触摸轨迹圆环" on:c.touchRing changed:^(UIView *v) { [ACConfig shared].touchRing = [(UISwitch *)v isOn]; }];

    [self section:@"⑥  说明"];
    UILabel *note = [[UILabel alloc] initWithFrame:CGRectMake(12, _y, [self rowWidth], 90)];
    note.numberOfLines = 0;
    note.font = [UIFont systemFontOfSize:11];
    note.textColor = ACPanelMuted;
    note.text = @"【原版增强模式】需与原版连点器同时注入：\n"
                 "1. 动作在原版悬浮面板里配置（原版功能照常用）\n"
                 "2. 在原版里手动执行一次（捕获原版执行器）\n"
                 "3. 打开随启动自动执行 → 以后 App 启动自动开跑\n\n"
                 "若屏幕/原版面板仍点不动：打开「无 UI 模式」并重启 App，\n"
                 "插件不再创建任何窗口，触摸 100% 归宿主和原版；\n"
                 "无 UI 时连按 3 次音量键可唤出设置面板。\n"
                 "任何时刻按音量键或点悬浮球即可急停。";
    [_scroll addSubview:note];
    _y += 96;
}

- (void)editActions {
    ACConfig *c = [ACConfig shared];
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"动作列表"
        message:[NSString stringWithFormat:@"当前 %lu 个动作。添加示例点击动作后，请在脚本 JSON 里改坐标。",
                 (unsigned long)c.actions.count]
        preferredStyle:UIAlertControllerStyleActionSheet];
    [ac addAction:[UIAlertAction actionWithTitle:@"＋ 添加示例点击动作" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *a) {
            ACAction *act = [[ACAction alloc] init];
            act.type = ACActionTypeTap;
            act.note = @"示例点击";
            act.x = [UIScreen mainScreen].bounds.size.width / 2;
            act.y = [UIScreen mainScreen].bounds.size.height / 2;
            act.tapHoldMs = 60;
            [c.actions addObject:act];
            [c saveCurrentIfNeeded];
            [[ACFloatingPanel shared] updateState];
        }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"＋ 添加等待 500ms" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *a) {
            ACAction *act = [[ACAction alloc] init];
            act.type = ACActionTypeWait; act.note = @"等待"; act.waitMs = 500;
            [c.actions addObject:act];
            [c saveCurrentIfNeeded];
        }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"清空所有动作" style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *a) { [c.actions removeAllObjects]; [c saveCurrentIfNeeded]; }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    ac.popoverPresentationController.sourceView = _panel;
    [_host.rootViewController presentViewController:ac animated:YES completion:nil];
}

@end
