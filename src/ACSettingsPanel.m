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
#import "ACScriptManager.h"
#import "ACUpdater.h"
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
- (void)refreshContent;
- (void)chooseScriptWithTitle:(NSString *)title current:(NSString *)current
                    allowNone:(BOOL)allowNone completion:(void (^)(NSString *name))completion;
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
    _panel.backgroundColor = ACBG;
    _panel.layer.cornerRadius = 18;
    _panel.clipsToBounds = YES;
    [_mask addSubview:_panel];

    // 顶部蓝色渐变标题条
    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, 46)];
    header.backgroundColor = ACBlue;
    ACApplyBlueGradient(header);
    [_panel addSubview:header];
    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(16, 0, w - 78, 46)];
    title.text = @"自动点击器 · V1正式版";
    title.font = [UIFont boldSystemFontOfSize:16];
    title.textColor = ACOnTheme;
    [header addSubview:title];
    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    close.frame = CGRectMake(w - 58, 6, 50, 34);
    [close setTitle:@"关闭" forState:UIControlStateNormal];
    [close setTitleColor:ACOnTheme forState:UIControlStateNormal];
    close.titleLabel.font = [UIFont systemFontOfSize:14];
    [close addTarget:self action:@selector(close) forControlEvents:UIControlEventTouchUpInside];
    [header addSubview:close];

    _scroll = [[UIScrollView alloc] initWithFrame:CGRectMake(0, 46, w, h - 46)];
    _scroll.backgroundColor = ACBG;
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
    // 白色胶囊卡片 + 左侧蓝色竖条，分区层次更清楚
    UIView *pill = [[UIView alloc] initWithFrame:CGRectMake(12, _y, [self rowWidth], 28)];
    pill.backgroundColor = ACCard;
    pill.layer.cornerRadius = 9;
    pill.layer.shadowColor = [UIColor blackColor].CGColor;
    pill.layer.shadowOpacity = 0.05;
    pill.layer.shadowRadius = 4;
    pill.layer.shadowOffset = CGSizeMake(0, 1);
    UIView *bar = [[UIView alloc] initWithFrame:CGRectMake(0, 5, 3, 18)];
    bar.backgroundColor = ACBlue;
    bar.layer.cornerRadius = 1.5;
    [pill addSubview:bar];
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(12, 0, [self rowWidth] - 20, 28)];
    l.text = text;
    l.font = [UIFont boldSystemFontOfSize:13];
    l.textColor = ACThemeText;
    [pill addSubview:l];
    [_scroll addSubview:pill];
    _y += 34;
    return l;
}

- (void)switchRow:(NSString *)text on:(BOOL)on changed:(ACRowAction)action {
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(12, _y, [self rowWidth] - 64, 34)];
    l.text = text; l.font = [UIFont systemFontOfSize:13];
    l.textColor = ACPanelText;
    [_scroll addSubview:l];
    UISwitch *s = [[UISwitch alloc] initWithFrame:CGRectMake(_scroll.frame.size.width - 64, _y + 2, 51, 31)];
    s.on = on; s.onTintColor = ACBlue; s.tag = (NSInteger)_fields.count + 9000;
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
    tf.borderStyle = UITextBorderStyleNone;
    tf.backgroundColor = ACBlueSoft;
    tf.layer.cornerRadius = 8;
    tf.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 8, 30)];
    tf.leftViewMode = UITextFieldViewModeAlways;
    tf.font = [UIFont systemFontOfSize:12];
    tf.text = value;
    tf.textColor = ACPanelText;
    tf.attributedPlaceholder = [[NSAttributedString alloc] initWithString:(ph ?: @"")
        attributes:@{NSForegroundColorAttributeName: ACPanelMuted, NSFontAttributeName: [UIFont systemFontOfSize:11]}];
    tf.keyboardType = ([key isEqualToString:@"bundle"] || [key isEqualToString:@"script"])
                      ? UIKeyboardTypeDefault : UIKeyboardTypeNumbersAndPunctuation;
    tf.backgroundColor = ACBlueSoft;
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
    b.titleLabel.font = [UIFont systemFontOfSize:13];
    b.layer.cornerRadius = 9;
    BOOL primary = [text containsString:@"动作列表"] || [text containsString:@"脚本管理"]
                || [text containsString:@"加载内置示范"];
    if (primary) {
        [b setTitleColor:ACOnTheme forState:UIControlStateNormal];
        b.backgroundColor = ACBlue;
        ACApplyBlueGradient(b);
    } else {
        [b setTitleColor:ACInk forState:UIControlStateNormal];
        b.backgroundColor = ACCard;
        b.layer.borderWidth = 0.5;
        b.layer.borderColor = ACHair.CGColor;
    }
    b.layer.shadowColor = [UIColor blackColor].CGColor;
    b.layer.shadowOpacity = primary ? 0.16 : 0.05;
    b.layer.shadowRadius = 5;
    b.layer.shadowOffset = CGSizeMake(0, 2);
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
    else if ([key isEqualToString:@"stopKeywords"]) c.autoStopKeywords = tf.text ?: @"";
    else if ([key isEqualToString:@"stopCheckMs"])  c.autoStopCheckMs = MAX(300, (NSInteger)v);
    else if ([key isEqualToString:@"timedStart"]) c.timedStartSec = (NSInteger)v;
    else if ([key isEqualToString:@"timedStop"])  c.timedStopSec = (NSInteger)v;
    else if ([key isEqualToString:@"timedStartHM"]) c.timedStartSec = [self parseClock:tf.text def:c.timedStartSec];
    else if ([key isEqualToString:@"timedStopHM"])  c.timedStopSec  = [self parseClock:tf.text def:c.timedStopSec];
    else if ([key isEqualToString:@"roundMs"])    c.roundIntervalMs = MAX(20, (NSInteger)v);
    else if ([key isEqualToString:@"actionTimeout"])  c.actionTimeoutMs = MIN(120000, MAX(500, (NSInteger)v));
    else if ([key isEqualToString:@"actionRetryCount"]) c.actionRetryCount = MIN(10, MAX(0, (NSInteger)v));
    else if ([key isEqualToString:@"actionRetryMs"])   c.actionRetryIntervalMs = MAX(50, (NSInteger)v);
    else if ([key isEqualToString:@"edgeDelaySec"])    c.floatEdgeDelaySec = MIN(60, MAX(0, v));
    else if ([key isEqualToString:@"channel"]) {
        NSInteger ch = (NSInteger)v;
        if (ch < 0 || ch > 2) ch = 2;
        c.injectChannel = ch;
    }
}

// 定时输入既支持 HH:MM，也兼容原来的"当天秒数/-1"
- (NSInteger)parseClock:(NSString *)s def:(NSInteger)def {
    NSString *t = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if ([t isEqualToString:@"-1"] || t.length == 0) return -1;
    NSArray *p = [t componentsSeparatedByCharactersInSet:
                  [NSCharacterSet characterSetWithCharactersInString:@":："]];
    if (p.count == 2) {
        NSInteger h = [p[0] integerValue], m = [p[1] integerValue];
        if (h >= 0 && h < 24 && m >= 0 && m < 60) return h * 3600 + m * 60;
    }
    return (NSInteger)[t doubleValue];
}
- (NSString *)clockString:(NSInteger)sec {
    if (sec < 0) return @"-1";
    return [NSString stringWithFormat:@"%02ld:%02ld", (long)(sec / 3600), (long)((sec / 60) % 60)];
}

#pragma mark - 内容

// 选中脚本后重建面板，让按钮标题立刻显示新选择
- (void)refreshContent {
    for (UIView *v in [_scroll.subviews copy]) [v removeFromSuperview];
    [_fields removeAllObjects];
    _y = 8;
    [self buildContent];
    _scroll.contentSize = CGSizeMake(_scroll.frame.size.width, _y + 20);
}

// 多个脚本配置时用的下拉选择器（不用手打名字）
- (void)chooseScriptWithTitle:(NSString *)title current:(NSString *)current
                    allowNone:(BOOL)allowNone completion:(void (^)(NSString *name))completion {
    ACConfig *c = [ACConfig shared];
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:title
        message:[NSString stringWithFormat:@"共 %lu 个脚本，选择后自动应用",
                 (unsigned long)[c scriptNames].count]
        preferredStyle:UIAlertControllerStyleActionSheet];
    if (allowNone) {
        [ac addAction:[UIAlertAction actionWithTitle:@"不指定（用当前配置）" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a) { if (completion) completion(@""); }]];
    }
    for (NSString *n in [c scriptNames]) {
        NSString *prefix = [n isEqualToString:current] ? @"[当前] " : @"   ";
        [ac addAction:[UIAlertAction actionWithTitle:[prefix stringByAppendingString:n]
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { if (completion) completion(n); }]];
    }
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    ac.popoverPresentationController.sourceView = _mask ?: _panel;
    ac.popoverPresentationController.sourceRect = (_mask ?: _panel).bounds;
    [_host.rootViewController presentViewController:ac animated:YES completion:^{ ACApplyAlertTint(ac); }];
}

- (void)buildContent {
    ACConfig *c = [ACConfig shared];
    __weak typeof(self) weak = self;

    [self switchRow:@"总开关：随 App 启动自动执行" on:c.autoStartEnabled changed:^(UIView *v) {
        [ACConfig shared].autoStartEnabled = [(UISwitch *)v isOn];
    }];
    [self inputRow:@"启动后延迟（秒）" value:[NSString stringWithFormat:@"%.1f", c.autoStartDelay]
       placeholder:@"3" key:@"delay"];
    [self inputRow:@"自动执行脚本名（空=当前配置）" value:c.autoStartScriptName
       placeholder:@"留空使用当前动作" key:@"script"];
    [self buttonRow:[NSString stringWithFormat:@"选择自动执行脚本：%@",
                     c.autoStartScriptName.length ? c.autoStartScriptName : @"不指定（用默认/当前配置）"]
        action:^(UIView *v) {
            [weak chooseScriptWithTitle:@"选择自动执行脚本" current:[ACConfig shared].autoStartScriptName
                allowNone:YES completion:^(NSString *name) {
                    [ACConfig shared].autoStartScriptName = name;
                    [[ACFloatingPanel shared] flashToast:name.length
                        ? [NSString stringWithFormat:@"自动执行脚本 → %@", name]
                        : @"自动执行脚本 → 跟随默认/当前配置"];
                    [weak refreshContent];
                }];
        }];
    [self inputRow:@"自动停止关键词（逗号分隔，空=关）" value:c.autoStopKeywords
       placeholder:@"提醒我每天来" key:@"stopKeywords"];
    [self inputRow:@"停止检测间隔（毫秒）"
             value:[NSString stringWithFormat:@"%ld", (long)c.autoStopCheckMs]
       placeholder:@"1200" key:@"stopCheckMs"];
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
    [self buttonRow:@"立即自动执行一次（忽略开关）" action:^(UIView *v) {
        [[ACAutoStart shared] triggerNow];
    }];
    [self buttonRow:@"取消待执行的自动启动" action:^(UIView *v) {
        [[ACAutoStart shared] cancelPending];
    }];

    [self section:@"②  整体执行设置"];
    [self inputRow:@"循环执行多少轮后结束（0=无限）"
             value:[NSString stringWithFormat:@"%ld", (long)c.overallRepeat]
       placeholder:@"0" key:@"overall"];
    [self inputRow:@"每轮间隔（毫秒，点击频率）"
             value:[NSString stringWithFormat:@"%ld", (long)c.roundIntervalMs]
       placeholder:@"500" key:@"roundMs"];
    [self inputRow:@"定时启动（HH:MM，-1关闭）"
             value:[self clockString:c.timedStartSec]
       placeholder:@"08:30" key:@"timedStartHM"];
    [self inputRow:@"定时停止（HH:MM，-1关闭）"
             value:[self clockString:c.timedStopSec]
       placeholder:@"22:00" key:@"timedStopHM"];
    [self switchRow:@"备用兼容引擎（高级选项，默认关）" on:c.useOriginalEngine changed:^(UIView *v) {
        [ACConfig shared].useOriginalEngine = [(UISwitch *)v isOn];
    }];

    [self section:@"②-2  动作容错（单个动作失效不影响后面的）"];
    [self inputRow:@"单动作等待超时（毫秒，超时跳下一个）"
             value:[NSString stringWithFormat:@"%ld", (long)c.actionTimeoutMs]
       placeholder:@"6000" key:@"actionTimeout"];
    [self inputRow:@"失败最多重试次数（0~10，也受超时约束）"
             value:[NSString stringWithFormat:@"%ld", (long)c.actionRetryCount]
       placeholder:@"2" key:@"actionRetryCount"];
    [self inputRow:@"重试间隔（毫秒）"
             value:[NSString stringWithFormat:@"%ld", (long)c.actionRetryIntervalMs]
       placeholder:@"500" key:@"actionRetryMs"];
    [self buttonRow:[NSString stringWithFormat:@"本次已跳过失败动作：%ld 次",
                     (long)[ACTaskRunner shared].failedActionCount] action:^(UIView *v) { }];

    [self section:@"③  动作列表与脚本"];
    [self buttonRow:[NSString stringWithFormat:@"动作列表：%lu 个（点此添加/编辑动作）",
                     (unsigned long)c.actions.count] action:^(UIView *v) {
        [[ACActionEditor shared] showInWindow:_host];
    }];
    [self buttonRow:[NSString stringWithFormat:@"默认配置：%@",
                     c.defaultScriptName.length ? c.defaultScriptName : @"未设置（点此选择）"]
        action:^(UIView *v) {
            [weak chooseScriptWithTitle:@"选择默认配置（多脚本时用它）" current:[ACConfig shared].defaultScriptName
                allowNone:YES completion:^(NSString *name) {
                    ACConfig *cfg = [ACConfig shared];
                    cfg.defaultScriptName = name;
                    if (name.length) [cfg loadScriptIntoCurrent:name];
                    [[ACFloatingPanel shared] flashToast:name.length
                        ? [NSString stringWithFormat:@"默认配置 → %@（已载入为当前配置）", name]
                        : @"已取消默认配置"];
                    [weak refreshContent];
                }];
        }];
    [self switchRow:@"无当前配置时载入默认配置" on:c.defaultOnLaunch changed:^(UIView *v) {
        [ACConfig shared].defaultOnLaunch = [(UISwitch *)v isOn];
    }];
    [self switchRow:@"识别未命中时跳过盲点（防界面跑偏）" on:c.guardBlindTap changed:^(UIView *v) {
        [ACConfig shared].guardBlindTap = [(UISwitch *)v isOn];
    }];
    [self buttonRow:@"脚本管理（加载/另存/重命名/删除/导入导出）" action:^(UIView *v) {
        [[ACScriptManager shared] showInWindow:_host];
    }];
    [self buttonRow:@"加载内置示范脚本（免费听→解锁→循环→自动停）" action:^(UIView *v) {
        ACConfig *cfg = [ACConfig shared];
        [cfg installBuiltinDemoScriptIfNeeded];
        NSString *n = [cfg builtinDemoScriptName];
        NSArray *list = [cfg loadScript:n error:nil];
        NSDictionary *raw = [cfg loadScriptRaw:n error:nil] ?: @{};
        if (list.count) {
            cfg.actions = [list mutableCopy];
            [cfg applyScriptMeta:raw];
            [cfg saveCurrentIfNeeded];
            [[ACFloatingPanel shared] flashToast:
                [NSString stringWithFormat:@"已加载示范 %lu 个动作，可到动作列表改文字", (unsigned long)list.count]];
        } else {
            [[ACFloatingPanel shared] flashToast:@"示范脚本读取失败"];
        }
    }];
    [self buttonRow:@"重置示范脚本（恢复中文识别参数）" action:^(UIView *v) {
        [[ACConfig shared] rebuildBuiltinDemoScript];
        [[ACFloatingPanel shared] flashToast:@"示范脚本已重置：精确模式=1、置信度=0.30，并已载入为当前配置"];
    }];
    [self buttonRow:@"保存当前配置（编辑已自动落盘）" action:^(UIView *v) {
        [[ACConfig shared] saveCurrentIfNeeded];
    }];
    [self buttonRow:@"导出当前配置（复制 JSON / 存到文件）" action:^(UIView *v) {
        [[ACActionEditor shared] exportCurrentConfigInWindow:_host];
    }];
    [self switchRow:@"启动时恢复上次配置" on:c.autoSave changed:^(UIView *v) {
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
                    gACDiagTouchReached ? @"是" : @"否"];
            [[ACFloatingPanel shared] flashToast:diag];
        });
    }];

    [self buttonRow:@"运行诊断（触摸 / 窗口 / 执行记录）" action:^(UIView *v) {
        NSString *text = [ACOriginalBridge diagnosticText];
        NSString *hit = gACHitDiag.length
            ? [NSString stringWithFormat:@"\n\n===== 窗口命中记录 =====\n%@", gACHitDiag]
            : @"\n\n===== 窗口命中记录 =====\n（空）";
        text = [[text stringByAppendingString:hit]
                stringByReplacingOccurrencesOfString:@"原版" withString:@"兼容引擎"];
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"运行诊断"
            message:text.length > 1500
                ? [[text substringToIndex:1500] stringByAppendingString:@"\n…（点「复制」看全部）"]
                : text
            preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"复制完整内容" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a) {
                [UIPasteboard generalPasteboard].string = text;
                [[ACFloatingPanel shared] flashToast:@"诊断已复制，可粘贴发送"];
            }]];
        [ac addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
        UIWindow *w = _host ?: [UIApplication sharedApplication].keyWindow;
        [w.rootViewController presentViewController:ac animated:YES completion:^{ ACApplyAlertTint(ac); }];
    }];

    [self section:@"⑤  辅助功能"];
    [self switchRow:@"无 UI 模式（重启 App 后生效）" on:c.headlessMode changed:^(UIView *v) {
        [ACConfig shared].headlessMode = [(UISwitch *)v isOn];
        [[ACFloatingPanel shared] flashToast:@"重启 App 后生效；无 UI 时连按 3 次音量键可唤出设置"];
    }];
    [self switchRow:@"执行时显示点击位置（红色准星）" on:c.showTapMarker changed:^(UIView *v) { [ACConfig shared].showTapMarker = [(UISwitch *)v isOn]; }];
#ifdef AC_NO_SYSTEM_HOOKS
    NSString *adSpeedTitle = @"广告加速（AVPlayer 16 倍速·本档无效）";
    NSString *blockJumpTitle = @"拦截浏览器跳转（本档无效）";
#else
    NSString *adSpeedTitle = @"广告加速（AVPlayer 16 倍速）";
    NSString *blockJumpTitle = @"拦截浏览器跳转";
#endif
    [self switchRow:@"防录屏防截屏（被捕获时隐藏内容）" on:c.antiCapture changed:^(UIView *v) { [ACConfig shared].antiCapture = [(UISwitch *)v isOn]; }];
    [self switchRow:adSpeedTitle on:c.adSpeed changed:^(UIView *v) { [ACConfig shared].adSpeed = [(UISwitch *)v isOn]; }];
    [self switchRow:blockJumpTitle on:c.blockJump changed:^(UIView *v) { [ACConfig shared].blockJump = [(UISwitch *)v isOn]; }];
    [self switchRow:@"自动关闭系统弹出界面" on:c.autoClosePopup changed:^(UIView *v) { [ACConfig shared].autoClosePopup = [(UISwitch *)v isOn]; }];
    [self switchRow:@"悬浮球显示" on:c.floatMode changed:^(UIView *v) { [ACConfig shared].floatMode = [(UISwitch *)v isOn]; }];
    [self switchRow:@"松手延迟收起（启动/靠边始终吸附）" on:c.floatEdge changed:^(UIView *v) {
        [ACConfig shared].floatEdge = [(UISwitch *)v isOn];
        [[ACFloatingPanel shared] flashToast:@"启动与靠边松手立即吸附；此开关仅管非靠边松手的延迟收起"];
    }];
    [self inputRow:@"贴边隐藏延迟（秒，0=立即）"
             value:[NSString stringWithFormat:@"%.1f", c.floatEdgeDelaySec]
       placeholder:@"3" key:@"edgeDelaySec"];
    [self switchRow:@"悬浮球圆形（关=方形）" on:(c.floatShape == 1) changed:^(UIView *v) { [ACConfig shared].floatShape = [(UISwitch *)v isOn] ? 1 : 0; }];
    [self switchRow:@"触摸轨迹显示" on:c.touchTrail changed:^(UIView *v) { [ACConfig shared].touchTrail = [(UISwitch *)v isOn]; }];
    [self switchRow:@"触摸轨迹圆环" on:c.touchRing changed:^(UIView *v) { [ACConfig shared].touchRing = [(UISwitch *)v isOn]; }];

    [self section:@"⑥  关于与更新"];
    [self buttonRow:[NSString stringWithFormat:@"检查更新（当前 %@ · GitHub 发行版）", [ACUpdater currentVersion]]
        action:^(UIView *v) {
            [[ACFloatingPanel shared] flashToast:@"正在检查 GitHub 发行版…"];
            [ACUpdater checkUpdateWithCompletion:^(NSString *latestTag, NSString *releaseURL,
                                                   BOOL hasUpdate, NSString *errorText) {
                NSString *msg;
                if (errorText.length) {
                    msg = [NSString stringWithFormat:@"%@\n\n当前版本：%@\n开源地址：%@",
                           errorText, [ACUpdater currentVersion], [ACUpdater repoURL]];
                } else if (hasUpdate) {
                    msg = [NSString stringWithFormat:@"发现新版本：%@\n当前版本：%@\n点击下方「前往发行版」查看更新说明并获取新产物。",
                           latestTag, [ACUpdater currentVersion]];
                } else {
                    msg = [NSString stringWithFormat:@"已是最新正式版（%@）\nGitHub 发行版：%@",
                           [ACUpdater currentVersion], latestTag];
                }
                UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"自动更新"
                    message:msg preferredStyle:UIAlertControllerStyleAlert];
                [ac addAction:[UIAlertAction actionWithTitle:@"前往发行版" style:UIAlertActionStyleDefault
                    handler:^(UIAlertAction *a) { [ACUpdater openURL:releaseURL]; }]];
                [ac addAction:[UIAlertAction actionWithTitle:@"复制开源地址" style:UIAlertActionStyleDefault
                    handler:^(UIAlertAction *a) { [UIPasteboard generalPasteboard].string = [ACUpdater repoURL]; }]];
                [ac addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
                UIWindow *w = _host ?: [UIApplication sharedApplication].keyWindow;
                [w.rootViewController presentViewController:ac animated:YES completion:^{ ACApplyAlertTint(ac); }];
            }];
        }];
    [self buttonRow:[NSString stringWithFormat:@"开源地址：%@", [ACUpdater repoURL]]
        action:^(UIView *v) { [ACUpdater openURL:[ACUpdater repoURL]]; }];
    UILabel *disclaimer = [[UILabel alloc] initWithFrame:CGRectMake(12, _y, [self rowWidth], 96)];
    disclaimer.numberOfLines = 0;
    disclaimer.font = [UIFont systemFontOfSize:11];
    disclaimer.textColor = ACPanelMuted;
    disclaimer.text = @"免责声明：本插件为开源自动化辅助工具，仅供个人学习与合法合规场景使用。请勿用于违反应用服务条款、平台规则或法律法规的用途；使用产生的一切后果与账号风险由使用者自行承担。插件不收费、不收集或上传任何个人数据，更新仅从 GitHub 官方发行版检查。";
    [_scroll addSubview:disclaimer];
    _y += 104;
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
    [_host.rootViewController presentViewController:ac animated:YES completion:^{ ACApplyAlertTint(ac); }];
}

@end
