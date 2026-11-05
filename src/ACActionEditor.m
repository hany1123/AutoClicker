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

#define EDText  [UIColor colorWithWhite:0.15 alpha:1]
#define EDMuted [UIColor colorWithWhite:0.45 alpha:1]

@interface ACActionEditor () <UITableViewDataSource, UITableViewDelegate> {
    UIWindow  *_host;
    UIView    *_mask;
    UIView    *_panel;
    UITableView *_table;
    UILabel   *_titleLabel;
    UIWindow  *_pickWindow;
    void (^_pickCallback)(CGPoint p);
    UIWindow  *_recordWindow;
    ACAction  *_recordingAction;
}
- (void)editActionFull:(ACAction *)a index:(NSInteger)idx;
- (void)applyEditFields:(NSArray<NSString *> *)v toAction:(ACAction *)a specCount:(NSInteger)n;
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
    _panel.backgroundColor = [UIColor colorWithWhite:0.97 alpha:1.0];
    _panel.layer.cornerRadius = 16;
    _panel.clipsToBounds = YES;
    [_mask addSubview:_panel];

    _titleLabel = [[UILabel alloc] initWithFrame:CGRectMake(14, 8, w - 120, 34)];
    _titleLabel.font = [UIFont boldSystemFontOfSize:15];
    _titleLabel.textColor = EDText;
    [_panel addSubview:_titleLabel];

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    close.frame = CGRectMake(w - 62, 6, 50, 34);
    [close setTitle:@"完成" forState:UIControlStateNormal];
    [close setTitleColor:[UIColor colorWithRed:0.10 green:0.35 blue:0.75 alpha:1] forState:UIControlStateNormal];
    [close addTarget:self action:@selector(close) forControlEvents:UIControlEventTouchUpInside];
    [_panel addSubview:close];

    _table = [[UITableView alloc] initWithFrame:CGRectMake(0, 46, w, h - 46 - 48)
                                          style:UITableViewStylePlain];
    _table.dataSource = self;
    _table.delegate = self;
    _table.backgroundColor = [UIColor whiteColor];
    _table.layer.cornerRadius = 10;
    [_panel addSubview:_table];

    UIButton *add = [UIButton buttonWithType:UIButtonTypeSystem];
    add.frame = CGRectMake(12, h - 44, w - 24, 36);
    [add setTitle:@"＋  添加动作" forState:UIControlStateNormal];
    [add setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    add.backgroundColor = [UIColor colorWithRed:0.10 green:0.42 blue:0.85 alpha:1];
    add.layer.cornerRadius = 9;
    [add addTarget:self action:@selector(addAction) forControlEvents:UIControlEventTouchUpInside];
    [_panel addSubview:add];

    [self reload];
}

- (void)close {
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

- (void)reload {
    if (!_mask) return;
    _titleLabel.text = [NSString stringWithFormat:@"动作列表（%lu 个，点条目编辑）",
                       (unsigned long)[ACConfig shared].actions.count];
    [_table reloadData];
}

#pragma mark - 表格

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    return [ACConfig shared].actions.count;
}
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    static NSString *idt = @"ACEdCell";
    UITableViewCell *c = [tv dequeueReusableCellWithIdentifier:idt];
    if (!c) c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:idt];
    ACAction *a = [ACConfig shared].actions[ip.row];
    c.textLabel.text = [NSString stringWithFormat:@"%ld. %@", (long)ip.row + 1, a.summary];
    c.textLabel.textColor = EDText;
    c.textLabel.font = [UIFont systemFontOfSize:13];
    c.detailTextLabel.text = [NSString stringWithFormat:@"%@  ·  等待 %ldms  ·  执行 %ld 次",
                              ACActionTypeName(a.type), (long)a.perActionWaitMs, (long)a.repeatCount];
    c.detailTextLabel.textColor = EDMuted;
    c.detailTextLabel.font = [UIFont systemFontOfSize:11];
    c.backgroundColor = [UIColor whiteColor];
    c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return c;
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    [self editActionFull:[ACConfig shared].actions[ip.row] index:ip.row];
}

#pragma mark - 通用编辑弹窗

// pairs: @[@[label, value], ...]；onSave 收到输入值数组
- (void)runEditor:(NSString *)title
           fields:(NSArray *)pairs
           onSave:(void (^)(NSArray<NSString *> *vals))onSave
            extra:(void (^)(UIAlertController *ac))extraBlock {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:title
        message:[NSString stringWithFormat:@"坐标单位是点(pt)不是像素（像素÷3）。本机范围 0~%.0f, 0~%.0f",
                 [UIScreen mainScreen].bounds.size.width, [UIScreen mainScreen].bounds.size.height]
        preferredStyle:UIAlertControllerStyleAlert];
    for (NSArray *p in pairs) {
        [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
            tf.placeholder = p[0];
            tf.text = p[1];
            tf.textColor = [UIColor colorWithWhite:0.13 alpha:1];   // 写死深色，暗色模式宿主里也可见
            tf.backgroundColor = [UIColor whiteColor];               // 写死白底，防暗色模式白底白字
        }];
    }
    [ac addAction:[UIAlertAction actionWithTitle:@"💾 保存" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *a) {
            NSMutableArray<NSString *> *vals = [NSMutableArray array];
            for (UITextField *tf in ac.textFields) [vals addObject:tf.text ?: @""];
            onSave(vals);
            [[ACConfig shared] saveCurrentIfNeeded];
            [self reload];
        }]];
    if (extraBlock) extraBlock(ac);
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [_host.rootViewController presentViewController:ac animated:YES completion:nil];
}

- (void)moveUp:(NSInteger)idx {
    if (idx <= 0) return;
    NSMutableArray *arr = [ACConfig shared].actions;
    id tmp = arr[idx];
    arr[idx] = arr[idx - 1];
    arr[idx - 1] = tmp;
    [[ACConfig shared] saveCurrentIfNeeded];
    [self reload];
}
- (void)moveDown:(NSInteger)idx {
    NSMutableArray *arr = [ACConfig shared].actions;
    if (idx >= (NSInteger)arr.count - 1) return;
    id tmp = arr[idx];
    arr[idx] = arr[idx + 1];
    arr[idx + 1] = tmp;
    [[ACConfig shared] saveCurrentIfNeeded];
    [self reload];
}
- (void)deleteAt:(NSInteger)idx {
    [[ACConfig shared].actions removeObjectAtIndex:idx];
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
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) { w.windowScene = (UIWindowScene *)scene; break; }
        }
    }
    UILabel *tip = [[UILabel alloc] initWithFrame:CGRectMake(40, 70, b.size.width - 80, 40)];
    tip.text = @"👆 点击目标位置，坐标自动填入";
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

#pragma mark - 各类型编辑

- (void)editAction:(ACAction *)a index:(NSInteger)idx {
    NSString *head = [NSString stringWithFormat:@"第 %ld 个 · %@", (long)idx + 1, ACActionTypeName(a.type)];
    __weak typeof(self) weak = self;

    void (^sortAndDelete)(UIAlertController *) = ^(UIAlertController *ac) {
        [ac addAction:[UIAlertAction actionWithTitle:@"⬆️ 上移" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *t) { [weak moveUp:idx]; }]];
        [ac addAction:[UIAlertAction actionWithTitle:@"⬇️ 下移" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *t) { [weak moveDown:idx]; }]];
        [ac addAction:[UIAlertAction actionWithTitle:@"🗑 删除此动作" style:UIAlertActionStyleDestructive
            handler:^(UIAlertAction *t) { [weak deleteAt:idx]; }]];
    };
    void (^pickXY)(UIAlertController *) = ^(UIAlertController *ac) {
        [ac addAction:[UIAlertAction actionWithTitle:@"📍 在屏幕上选点" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *t) {
                a.x = [ac.textFields[0].text doubleValue] ?: a.x;
                a.y = [ac.textFields[1].text doubleValue] ?: a.y;
                [ac dismissViewControllerAnimated:YES completion:^{
                    [weak pickPoint:^(CGPoint p) {
                        a.x = p.x; a.y = p.y;
                        [[ACConfig shared] saveCurrentIfNeeded];
                        [weak editAction:a index:idx];
                    }];
                }];
            }]];
    };

    switch (a.type) {
        case ACActionTypeTap:
        case ACActionTypeDoubleTap:
        case ACActionTypeLongPress: {
            NSInteger hold = (a.type == ACActionTypeTap) ? a.tapHoldMs
                           : (a.type == ACActionTypeLongPress) ? a.longPressMs : a.doubleTapHoldMs;
            [self runEditor:head
                fields:@[@[@"坐标X", [NSString stringWithFormat:@"%.0f", a.x]],
                         @[@"坐标Y", [NSString stringWithFormat:@"%.0f", a.y]],
                         @[@"按下时长(毫秒)", [NSString stringWithFormat:@"%ld", (long)hold]],
                         @[@"执行次数", [NSString stringWithFormat:@"%ld", (long)a.repeatCount]]]
                onSave:^(NSArray<NSString *> *vals) {
                    a.x = [vals[0] doubleValue]; a.y = [vals[1] doubleValue];
                    if (a.type == ACActionTypeTap) a.tapHoldMs = (NSInteger)[vals[2] integerValue];
                    else if (a.type == ACActionTypeLongPress) a.longPressMs = (NSInteger)[vals[2] integerValue];
                    else { a.doubleTapHoldMs = (NSInteger)[vals[2] integerValue]; a.doubleTapGapMs = 120; }
                    a.repeatCount = (NSInteger)[vals[3] integerValue] ?: 1;
                }
                 extra:^(UIAlertController *ac) { pickXY(ac); sortAndDelete(ac); }];
            break;
        }
        case ACActionTypeSwipe: {
            [self runEditor:head
                fields:@[@[@"滑动起点X", [NSString stringWithFormat:@"%.0f", a.swipeStart.x]],
                         @[@"滑动起点Y", [NSString stringWithFormat:@"%.0f", a.swipeStart.y]],
                         @[@"滑动终点X", [NSString stringWithFormat:@"%.0f", a.swipeEnd.x]],
                         @[@"滑动终点Y", [NSString stringWithFormat:@"%.0f", a.swipeEnd.y]],
                         @[@"滑动步数(越大越平滑)", [NSString stringWithFormat:@"%ld", (long)a.swipeSteps]],
                         @[@"滑动时间(毫秒，越小越快)", [NSString stringWithFormat:@"%ld", (long)a.swipeDurationMs]]]
                onSave:^(NSArray<NSString *> *vals) {
                    a.swipeStart = CGPointMake([vals[0] doubleValue], [vals[1] doubleValue]);
                    a.swipeEnd   = CGPointMake([vals[2] doubleValue], [vals[3] doubleValue]);
                    a.swipeSteps = (NSInteger)[vals[4] integerValue] ?: 20;
                    a.swipeDurationMs = (NSInteger)[vals[5] integerValue] ?: 300;
                }
                 extra:^(UIAlertController *ac) { sortAndDelete(ac); }];
            break;
        }
        case ACActionTypeWait: {
            [self runEditor:head
                fields:@[@[@"等待时长(毫秒)", [NSString stringWithFormat:@"%ld", (long)a.waitMs]]]
                onSave:^(NSArray<NSString *> *vals) { a.waitMs = (NSInteger)[vals[0] integerValue]; }
                 extra:^(UIAlertController *ac) { sortAndDelete(ac); }];
            break;
        }
        case ACActionTypeFindText: {
            [self runEditor:head
                fields:@[@[@"要识别的文字(多个用逗号隔开)", [a.texts componentsJoinedByString:@","]],
                         @[@"命中后点击(1=是 0=否)", [NSString stringWithFormat:@"%ld", (long)a.clickTargetOnSuccess]],
                         @[@"精确模式(1=精确 0=快速)", [NSString stringWithFormat:@"%ld", (long)a.preciseText]],
                         @[@"每次动作等待(毫秒)", [NSString stringWithFormat:@"%ld", (long)a.perActionWaitMs]]]
                onSave:^(NSArray<NSString *> *vals) {
                    NSMutableArray *ts = [NSMutableArray array];
                    for (NSString *t in [vals[0] componentsSeparatedByCharactersInSet:
                         [NSCharacterSet characterSetWithCharactersInString:@",，"]]) {
                        NSString *s = [t stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
                        if (s.length) [ts addObject:s];
                    }
                    if (ts.count) a.texts = ts;
                    a.clickTargetOnSuccess = [vals[1] integerValue] != 0;
                    a.preciseText = [vals[2] integerValue] != 0;
                    a.perActionWaitMs = (NSInteger)[vals[3] integerValue];
                }
                 extra:^(UIAlertController *ac) { sortAndDelete(ac); }];
            break;
        }
        case ACActionTypeRecord: {
            [self runEditor:[NSString stringWithFormat:@"%@（已录 %lu 个事件）", head,
                             (unsigned long)a.recordEvents.count]
                fields:@[@[@"回放倍数(1=原速)", [NSString stringWithFormat:@"%.2f", a.playbackSpeed]]]
                onSave:^(NSArray<NSString *> *vals) {
                    a.playbackSpeed = [vals[0] doubleValue] ?: 1.0;
                }
                 extra:^(UIAlertController *ac) {
                    [ac addAction:[UIAlertAction actionWithTitle:@"⏺ 重新录制（去屏幕上操作）"
                        style:UIAlertActionStyleDefault handler:^(UIAlertAction *t) {
                            [weak startRecordingFor:a];
                        }]];
                    sortAndDelete(ac);
                }];
            break;
        }
        case ACActionTypeFindImage:
        case ACActionTypeFindColor: {
            UIAlertController *ac = [UIAlertController alertControllerWithTitle:head
                message:@"识图/识色需要截图取模板，请在电脑上编辑脚本 JSON 后放到\nDocuments/连点器5.0配置/脚本/\n（此类型暂不支持手机端制作）"
                preferredStyle:UIAlertControllerStyleAlert];
            [ac addAction:[UIAlertAction actionWithTitle:@"⬆️ 上移" style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *t) { [weak moveUp:idx]; }]];
            [ac addAction:[UIAlertAction actionWithTitle:@"⬇️ 下移" style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *t) { [weak moveDown:idx]; }]];
            [ac addAction:[UIAlertAction actionWithTitle:@"🗑 删除此动作" style:UIAlertActionStyleDestructive
                handler:^(UIAlertAction *t) { [weak deleteAt:idx]; }]];
            [ac addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleCancel handler:nil]];
            [_host.rootViewController presentViewController:ac animated:YES completion:nil];
            break;
        }
    }
}

#pragma mark - 添加动作

- (void)addAction {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"添加动作"
        message:@"选类型，加完自动进入编辑（可屏幕选点）" preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weak = self;
    NSDictionary *types = @{@"点击": @(ACActionTypeTap),
                            @"双击": @(ACActionTypeDoubleTap),
                            @"长按": @(ACActionTypeLongPress),
                            @"滑动": @(ACActionTypeSwipe),
                            @"等待": @(ACActionTypeWait),
                            @"识图(找图片)": @(ACActionTypeFindImage),
                            @"识色(找颜色)": @(ACActionTypeFindColor),
                            @"识字(识别文字后点击)": @(ACActionTypeFindText),
                            @"录制回放(录我的操作)": @(ACActionTypeRecord)};
    for (NSString *name in types) {
        [ac addAction:[UIAlertAction actionWithTitle:name style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *t) {
                ACAction *a = [[ACAction alloc] init];
                a.type = (ACActionType)[types[name] integerValue];
                a.note = name;
                if (a.type == ACActionTypeTap) {
                    a.x = [UIScreen mainScreen].bounds.size.width / 2;
                    a.y = [UIScreen mainScreen].bounds.size.height / 2;
                }
                [[ACConfig shared].actions addObject:a];
                [[ACConfig shared] saveCurrentIfNeeded];
                NSInteger idx = (NSInteger)[ACConfig shared].actions.count - 1;
                [weak reload];
                if (a.type == ACActionTypeRecord) [weak startRecordingFor:a];
                else [weak editAction:a index:idx];
            }]];
    }
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    ac.popoverPresentationController.sourceView = _panel;
    [_host.rootViewController presentViewController:ac animated:YES completion:nil];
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
            add(@"命中后点击(1=是 0=否)", a.clickTargetOnSuccess ? @"1" : @"0");
            add(@"精确模式(1=精确 0=快速)", a.preciseText ? @"1" : @"0");
            add(@"相似度(0~1)", [NSString stringWithFormat:@"%.2f", a.similarity]);
            break;
        case ACActionTypeFindColor:
            add(@"识色坐标(x,y;x,y)", ACPointsToString(a.colorPoints));
            add(@"目标颜色(十六进制,逗号分隔)", ACColorsToString(a.colorValues));
            add(@"相似度(0~1)", [NSString stringWithFormat:@"%.2f", a.similarity]);
            add(@"命中后点击(1=是 0=否)", a.clickTargetOnSuccess ? @"1" : @"0");
            break;
        case ACActionTypeFindImage:
            add(@"识别区域(x,y,w,h;...)", ACRectsToString(a.regions));
            add(@"相似度(0~1)", [NSString stringWithFormat:@"%.2f", a.similarity]);
            add(@"命中后点击(1=是 0=否)", a.clickTargetOnSuccess ? @"1" : @"0");
            break;
        case ACActionTypeRecord:
            add(@"回放倍数(1=原速)", [NSString stringWithFormat:@"%.2f", a.playbackSpeed]);
            break;
    }
    NSInteger spec = (NSInteger)fields.count;
    // 每个动作都能设执行次数与点击频率（对应原版「执行次数/每次动作等待时间」）
    add(@"执行次数", [NSString stringWithFormat:@"%ld", (long)a.repeatCount]);
    add(@"每次动作等待(毫秒，点击频率)", [NSString stringWithFormat:@"%ld", (long)a.perActionWaitMs]);

    [self runEditor:head fields:fields
        onSave:^(NSArray<NSString *> *vals) {
            [weak applyEditFields:vals toAction:a specCount:spec];
        }
        extra:^(UIAlertController *ac) {
            // —— 屏幕选点 ——
            void (^commitXY)(void) = ^{
                if (ac.textFields.count >= 2) {
                    a.x = [ac.textFields[0].text doubleValue] ?: a.x;
                    a.y = [ac.textFields[1].text doubleValue] ?: a.y;
                }
            };
            if (a.type == ACActionTypeTap || a.type == ACActionTypeDoubleTap ||
                a.type == ACActionTypeLongPress) {
                [ac addAction:[UIAlertAction actionWithTitle:@"📍 在屏幕上选点击坐标" style:UIAlertActionStyleDefault
                    handler:^(UIAlertAction *t) {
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
                    [ac addAction:[UIAlertAction actionWithTitle:@"➕ 追加多点坐标(在屏幕上选)" style:UIAlertActionStyleDefault
                        handler:^(UIAlertAction *t) {
                            commitXY();
                            [ac dismissViewControllerAnimated:YES completion:^{
                                [weak pickPoint:^(CGPoint p) {
                                    [a.points addObject:[NSValue valueWithCGPoint:p]];
                                    [[ACConfig shared] saveCurrentIfNeeded];
                                    [weak editActionFull:a index:idx];
                                }];
                            }];
                        }]];
                    [ac addAction:[UIAlertAction actionWithTitle:@"🧹 清空多点坐标" style:UIAlertActionStyleDefault
                        handler:^(UIAlertAction *t) { [a.points removeAllObjects];
                            [[ACConfig shared] saveCurrentIfNeeded]; [weak editActionFull:a index:idx]; }]];
                }
            }
            if (a.type == ACActionTypeSwipe) {
                [ac addAction:[UIAlertAction actionWithTitle:@"📍 选滑动起点" style:UIAlertActionStyleDefault
                    handler:^(UIAlertAction *t) {
                        [ac dismissViewControllerAnimated:YES completion:^{
                            [weak pickPoint:^(CGPoint p) { a.swipeStart = p;
                                [[ACConfig shared] saveCurrentIfNeeded]; [weak editActionFull:a index:idx]; }];
                        }];
                    }]];
                [ac addAction:[UIAlertAction actionWithTitle:@"📍 选滑动终点" style:UIAlertActionStyleDefault
                    handler:^(UIAlertAction *t) {
                        [ac dismissViewControllerAnimated:YES completion:^{
                            [weak pickPoint:^(CGPoint p) { a.swipeEnd = p;
                                [[ACConfig shared] saveCurrentIfNeeded]; [weak editActionFull:a index:idx]; }];
                        }];
                    }]];
            }
            if (a.type == ACActionTypeFindColor) {
                [ac addAction:[UIAlertAction actionWithTitle:@"📍 屏幕选取识色坐标" style:UIAlertActionStyleDefault
                    handler:^(UIAlertAction *t) {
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
            }
            if (a.type == ACActionTypeFindImage) {
                [ac addAction:[UIAlertAction actionWithTitle:@"📍 屏幕选区域中心(默认100×100)" style:UIAlertActionStyleDefault
                    handler:^(UIAlertAction *t) {
                        [ac dismissViewControllerAnimated:YES completion:^{
                            [weak pickPoint:^(CGPoint p) {
                                [a.regions addObject:[NSValue valueWithCGRect:
                                    CGRectMake(p.x - 50, p.y - 50, 100, 100)]];
                                [[ACConfig shared] saveCurrentIfNeeded];
                                [weak editActionFull:a index:idx];
                            }];
                        }];
                    }]];
                [ac addAction:[UIAlertAction actionWithTitle:@"🖼 从剪贴板导入模板图(base64)" style:UIAlertActionStyleDefault
                    handler:^(UIAlertAction *t) {
                        NSString *s = [UIPasteboard generalPasteboard].string ?: @"";
                        if (s.length > 20) {
                            [a.imageBase64 addObject:s];
                            [[ACConfig shared] saveCurrentIfNeeded];
                        }
                        [weak editActionFull:a index:idx];
                    }]];
            }
            if (a.type == ACActionTypeRecord) {
                [ac addAction:[UIAlertAction actionWithTitle:@"⏺ 重新录制（去屏幕上操作）" style:UIAlertActionStyleDefault
                    handler:^(UIAlertAction *t) { [weak startRecordingFor:a]; }]];
            }
            // —— 排序 / 复制 / 删除 ——
            [ac addAction:[UIAlertAction actionWithTitle:@"📋 复制此动作" style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *t) {
                    ACAction *copy = [ACAction actionWithDictionary:[a toDictionary]];
                    if (copy) {
                        [[ACConfig shared].actions insertObject:copy atIndex:idx + 1];
                        [[ACConfig shared] saveCurrentIfNeeded];
                        [weak reload];
                    }
                }]];
            [ac addAction:[UIAlertAction actionWithTitle:@"⬆️ 上移" style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *t) { [weak moveUp:idx]; }]];
            [ac addAction:[UIAlertAction actionWithTitle:@"⬇️ 下移" style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *t) { [weak moveDown:idx]; }]];
            [ac addAction:[UIAlertAction actionWithTitle:@"🗑 删除此动作" style:UIAlertActionStyleDestructive
                handler:^(UIAlertAction *t) { [weak deleteAt:idx]; }]];
        }];
}

- (void)applyEditFields:(NSArray<NSString *> *)v toAction:(ACAction *)a specCount:(NSInteger)n {
    if ((NSInteger)v.count < n + 2) return;
    NSString *(^s)(NSInteger) = ^NSString *(NSInteger i) { return i < (NSInteger)v.count ? v[i] : @""; };
    switch (a.type) {
        case ACActionTypeTap:
        case ACActionTypeDoubleTap:
        case ACActionTypeLongPress: {
            a.x = [s(0) doubleValue]; a.y = [s(1) doubleValue];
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
            a.clickTargetOnSuccess = [s(1) integerValue] != 0;
            a.preciseText = [s(2) integerValue] != 0;
            a.similarity = [s(3) doubleValue] ?: 0.8;
            break;
        }
        case ACActionTypeFindColor:
            a.colorPoints = [ACPointsFromString(s(0)) mutableCopy];
            a.colorValues = [ACColorsFromString(s(1)) mutableCopy];
            a.similarity = [s(2) doubleValue] ?: 0.8;
            a.clickTargetOnSuccess = [s(3) integerValue] != 0;
            break;
        case ACActionTypeFindImage:
            a.regions = [ACRectsFromString(s(0)) mutableCopy];
            a.similarity = [s(1) doubleValue] ?: 0.8;
            a.clickTargetOnSuccess = [s(2) integerValue] != 0;
            break;
        case ACActionTypeRecord:
            a.playbackSpeed = [s(0) doubleValue] ?: 1.0;
            break;
    }
    // 通用：执行次数 + 每次动作等待（点击频率）
    a.repeatCount = MAX(1, (NSInteger)[s(n) integerValue]);
    a.perActionWaitMs = MAX(0, (NSInteger)[s(n + 1) integerValue]);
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
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) { w.windowScene = (UIWindowScene *)scene; break; }
        }
    }
    UILabel *lb = [[UILabel alloc] initWithFrame:CGRectMake(16, 0, 180, 64)];
    lb.text = @"⏺ 录制中…\n去屏幕上做你想录的操作";
    lb.textColor = [UIColor whiteColor];
    lb.font = [UIFont systemFontOfSize:12];
    lb.numberOfLines = 2;
    [w addSubview:lb];
    UIButton *stop = [UIButton buttonWithType:UIButtonTypeSystem];
    stop.frame = CGRectMake(b.size.width - 140, 12, 124, 40);
    [stop setTitle:@"⏹ 停止录制" forState:UIControlStateNormal];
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

@end
