//
//  ACScriptManager.m —— 脚本文件管理面板
//  功能：脚本列表 / 加载为当前配置 / 另存当前 / 设为随启动脚本 / 重命名 /
//        删除 / 复制 JSON / 从剪贴板粘贴导入 / 查看摘要
//  与原版一样是 JSON 文件（Documents/连点器5.0配置/脚本/*.json），可互导。
//
#import "ACScriptManager.h"
#import "ACConfig.h"
#import "ACAction.h"
#import "ACFloatingPanel.h"

#define SMText  [UIColor colorWithWhite:0.15 alpha:1]
#define SMMuted [UIColor colorWithWhite:0.45 alpha:1]

@interface ACScriptManager () <UITableViewDataSource, UITableViewDelegate, UIDocumentPickerDelegate> {
    UIWindow    *_host;
    UIView      *_mask;
    UIView      *_panel;
    UITableView *_table;
    UILabel     *_title;
    NSArray<NSString *> *_names;
    UIDocumentPickerViewController *_picker;   // 文件导入，强引用到回调结束
}
@end

@implementation ACScriptManager

+ (instancetype)shared {
    static ACScriptManager *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[ACScriptManager alloc] init]; });
    return s;
}

#pragma mark - 界面

- (void)showInWindow:(UIWindow *)window {
    _host = window;
    CGRect b = [UIScreen mainScreen].bounds;
    CGFloat w = MIN(b.size.width - 20, 430);
    CGFloat h = MIN(b.size.height - 90, 700);

    if (!_mask) {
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

        UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, 42)];
        header.backgroundColor = ACBlue;
        ACApplyBlueGradient(header);
        [_panel addSubview:header];
        _title = [[UILabel alloc] initWithFrame:CGRectMake(14, 4, w - 90, 34)];
        _title.font = [UIFont boldSystemFontOfSize:14];
        _title.textColor = ACOnTheme;
        [header addSubview:_title];

        UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
        close.frame = CGRectMake(w - 66, 4, 54, 34);
        [close setTitle:@"完成" forState:UIControlStateNormal];
        [close setTitleColor:ACOnTheme forState:UIControlStateNormal];
        close.titleLabel.font = [UIFont systemFontOfSize:14];
        [close addTarget:self action:@selector(close) forControlEvents:UIControlEventTouchUpInside];
        [header addSubview:close];

        // 顶部工具栏：另存 / 粘贴导入 / 文件导入 / 复制当前
        NSArray *titles = @[@"＋ 另存", @"粘贴导入", @"文件导入", @"复制当前"];
        CGFloat bw = (w - 32 - 3 * 4) / 4;
        for (NSInteger i = 0; i < 4; i++) {
            UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
            btn.frame = CGRectMake(12 + i * (bw + 4), 46, bw, 34);
            [btn setTitle:titles[i] forState:UIControlStateNormal];
            btn.titleLabel.font = [UIFont systemFontOfSize:11];
            [btn setTitleColor:ACOnTheme forState:UIControlStateNormal];
            btn.backgroundColor = ACBlue;
            btn.layer.cornerRadius = 9;
            ACApplyBlueGradient(btn);
            btn.layer.shadowColor = [UIColor blackColor].CGColor;
            btn.layer.shadowOpacity = 0.14;
            btn.layer.shadowRadius = 4;
            btn.layer.shadowOffset = CGSizeMake(0, 2);
            btn.tag = 300 + i;
            [btn addTarget:self action:@selector(toolbar:) forControlEvents:UIControlEventTouchUpInside];
            [_panel addSubview:btn];
        }

        _table = [[UITableView alloc] initWithFrame:CGRectMake(0, 88, w, h - 88 - 8)
                                              style:UITableViewStylePlain];
        _table.dataSource = self;
        _table.delegate = self;
        _table.backgroundColor = [UIColor whiteColor];
        _table.layer.cornerRadius = 10;
        UILabel *swipeTip = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, w, 26)];
        swipeTip.text = @"左滑：加载/默认/自启/改名/删除 · 右滑：快速加载 · 点条目：全部操作";
        swipeTip.font = [UIFont systemFontOfSize:10];
        swipeTip.textColor = ACThemeText;
        swipeTip.backgroundColor = ACBlueSoft;
        _table.tableHeaderView = swipeTip;
        [_panel addSubview:_table];
    }
    [self reload];
}

- (void)reload {
    _names = [[ACConfig shared] scriptNames];
    NSString *def = [ACConfig shared].defaultScriptName;
    NSString *autoName = [ACConfig shared].autoStartScriptName;
    _title.text = [NSString stringWithFormat:@"脚本管理（%lu 个）· 默认:%@",
                   (unsigned long)_names.count, def.length ? def : @"未设置"];
    if (autoName.length) _title.text = [_title.text stringByAppendingFormat:@" · 自启:%@", autoName];
    [_table reloadData];
}

- (void)close {
    [_mask removeFromSuperview];
    _mask = nil;
    // 若窗口里还有别的面板（例如从设置页打开，设置面板还在后面），就不能隐藏窗口
    BOOL otherPanels = NO;
    for (UIView *v in _host.subviews) {
        if (!v.hidden && v.userInteractionEnabled) { otherPanels = YES; break; }
    }
    if (!otherPanels) [[ACFloatingPanel shared] hideEditingWindow];
}

#pragma mark - 表格

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    return MAX(1, (NSInteger)_names.count);   // 空列表显示引导行
}
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    static NSString *idt = @"ACSMCell";
    UITableViewCell *c = [tv dequeueReusableCellWithIdentifier:idt];
    if (!c) c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:idt];
    if (_names.count == 0) {
        c.textLabel.text = @"（还没有脚本）";
        c.detailTextLabel.text = @"点右上角「＋ 另存当前」把当前动作列表存成脚本";
        c.accessoryType = UITableViewCellAccessoryNone;
    } else {
        NSString *name = _names[ip.row];
        NSDictionary *raw = [[ACConfig shared] loadScriptRaw:name error:nil] ?: @{};
        NSArray *acts = ACArr(raw, @"动作列表", @"actions");
        BOOL isAuto = [name isEqualToString:[ACConfig shared].autoStartScriptName];
        BOOL isDef  = [name isEqualToString:[ACConfig shared].defaultScriptName];
        NSString *mark = isDef ? (isAuto ? @"[默认·自启]" : @"[默认]") :
                                (isAuto ? @"[自启]" : @"");
        c.textLabel.text = [NSString stringWithFormat:@"%@ %@", mark, name];
        c.detailTextLabel.text = [NSString stringWithFormat:@"%lu 个动作 · 整体 %ld 次 · 每轮 %ldms · 停止词 %lu 个%@",
            (unsigned long)acts.count,
            (long)ACNum(raw, @"整体执行次数", @"overallRepeat", 0),
            (long)ACNum(raw, @"每轮间隔毫秒", @"roundIntervalMs", 500),
            (unsigned long)([raw[@"自动停止关键词"] isKindOfClass:[NSArray class]]
                            ? [(NSArray *)raw[@"自动停止关键词"] count] : 0),
            isDef ? @"  【默认】" : @""];
        c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }
    // 左侧色条：默认=金 / 自启=绿 / 普通=浅蓝
    [[c viewWithTag:77] removeFromSuperview];
    if (_names.count) {
        NSString *n = _names[ip.row];
        BOOL isDef  = [n isEqualToString:[ACConfig shared].defaultScriptName];
        BOOL isAuto = [n isEqualToString:[ACConfig shared].autoStartScriptName];
        UIView *stripe = [[UIView alloc] initWithFrame:CGRectMake(0, 8, 3, 28)];
        stripe.tag = 77;
        stripe.backgroundColor = isDef ? ACGold : (isAuto ? ACGreen : ACBlue);
        stripe.layer.cornerRadius = 1.5;
        [c addSubview:stripe];
    }
    c.textLabel.textColor = ACInk;
    c.textLabel.font = [UIFont systemFontOfSize:14];
    c.detailTextLabel.textColor = ACMuted;
    c.detailTextLabel.font = [UIFont systemFontOfSize:11];
    c.backgroundColor = [UIColor whiteColor];
    return c;
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    if (_names.count == 0) { [self saveCurrent]; return; }
    [self actionsForScript:_names[ip.row] cell:[tv cellForRowAtIndexPath:ip]];
}

#pragma mark - 滑动快捷操作（左滑/右滑）

- (BOOL)tableView:(UITableView *)tv canEditRowAtIndexPath:(NSIndexPath *)ip {
    return _names.count > 0;
}

// 从右往左滑：加载 / 设为默认 / 设为自启 / 改名 / 删除
- (UISwipeActionsConfiguration *)tableView:(UITableView *)tv
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)ip {
    if (!_names.count) return nil;
    NSString *name = _names[ip.row];
    ACConfig *c = [ACConfig shared];
    BOOL isDef = [name isEqualToString:c.defaultScriptName];
    __weak typeof(self) weak = self;
    NSMutableArray<UIContextualAction *> *items = [NSMutableArray array];

    UIContextualAction *load = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
        title:@"加载" handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
            [weak loadScriptNamed:name]; done(YES);
        }];
    load.backgroundColor = ACThemeText;
    [items addObject:load];

    UIContextualAction *def = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
        title:isDef ? @"取消默认" : @"默认"
        handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
            ACConfig *cfg = [ACConfig shared];
            if (isDef) cfg.defaultScriptName = @"";
            else { cfg.defaultScriptName = name; [cfg loadScriptIntoCurrent:name]; }
            [weak toast:isDef ? @"已取消默认配置" : [NSString stringWithFormat:@"默认配置 → %@", name]];
            [weak reload];
            done(YES);
        }];
    def.backgroundColor = [UIColor colorWithRed:0.95 green:0.62 blue:0.08 alpha:1];
    [items addObject:def];

    UIContextualAction *autoA = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
        title:@"自启" handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
            [ACConfig shared].autoStartScriptName = name;
            [weak toast:[NSString stringWithFormat:@"自启脚本 → %@", name]];
            [weak reload];
            done(YES);
        }];
    autoA.backgroundColor = [UIColor colorWithRed:0.20 green:0.65 blue:0.35 alpha:1];
    [items addObject:autoA];

    UIContextualAction *rename = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
        title:@"改名" handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
            done(YES);
            dispatch_async(dispatch_get_main_queue(), ^{ [weak askRenameScript:name]; });
        }];
    rename.backgroundColor = [UIColor colorWithWhite:0.45 alpha:1];
    [items addObject:rename];

    UIContextualAction *del = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
        title:@"删除" handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
            done(YES);   // 带二次确认，防误删
            dispatch_async(dispatch_get_main_queue(), ^{ [weak askDeleteScript:name]; });
        }];
    [items addObject:del];

    UISwipeActionsConfiguration *cfg = [UISwipeActionsConfiguration configurationWithActions:items];
    cfg.performsFirstActionWithFullSwipe = NO;   // 禁止一滑到底直接触发第一个动作
    return cfg;
}

// 从左往右滑：一键「加载为当前配置」
- (UISwipeActionsConfiguration *)tableView:(UITableView *)tv
    leadingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)ip {
    if (!_names.count) return nil;
    NSString *name = _names[ip.row];
    __weak typeof(self) weak = self;
    UIContextualAction *load = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
        title:@"快速加载" handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
            [weak loadScriptNamed:name]; done(YES);
        }];
    load.backgroundColor = ACThemeText;
    UISwipeActionsConfiguration *cfg =
        [UISwipeActionsConfiguration configurationWithActions:@[load]];
    cfg.performsFirstActionWithFullSwipe = YES;   // 右滑到底=直接加载，安全操作
    return cfg;
}

#pragma mark - 滑动动作复用

- (void)loadScriptNamed:(NSString *)name {
    ACConfig *c = [ACConfig shared];
    NSArray *list = [c loadScript:name error:nil];
    NSDictionary *raw = [c loadScriptRaw:name error:nil] ?: @{};
    if (list.count) {
        c.actions = [list mutableCopy];
        [c applyScriptMeta:raw];       // 整体次数/间隔/停止词/容错参数随脚本生效
        [c saveCurrentIfNeeded];
        [self toast:[NSString stringWithFormat:@"已加载「%@」%lu 个动作", name, (unsigned long)list.count]];
    } else [self toast:@"读取失败"];
    [self reload];
}

- (void)askRenameScript:(NSString *)name {
    __weak typeof(self) weak = self;
    [self inputAlert:@"重命名脚本" message:name text:name placeholder:@"新名称"
          okTitle:@"保存" onOK:^(NSString *v) {
        NSString *nn = [v stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (!nn.length) return;
        ACConfig *c = [ACConfig shared];
        BOOL ok = [c renameScript:name to:nn];
        if (ok && [c.autoStartScriptName isEqualToString:name]) c.autoStartScriptName = nn;
        if (ok && [c.defaultScriptName isEqualToString:name]) c.defaultScriptName = nn;
        [weak toast:ok ? @"已重命名" : @"重命名失败（名称可能已存在）"];
        [weak reload];
    }];
}

- (void)askDeleteScript:(NSString *)name {
    __weak typeof(self) weak = self;
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"删除脚本"
        message:[NSString stringWithFormat:@"确定删除「%@」？删除后无法恢复。", name]
        preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"确认删除" style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *a) {
            ACConfig *c = [ACConfig shared];
            BOOL ok = [c deleteScript:name];
            if (ok && [c.autoStartScriptName isEqualToString:name]) c.autoStartScriptName = @"";
            if (ok && [c.defaultScriptName isEqualToString:name]) c.defaultScriptName = @"";
            [weak toast:ok ? @"已删除" : @"删除失败"];
            [weak reload];
        }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [_host.rootViewController presentViewController:ac animated:YES completion:^{ ACApplyAlertTint(ac); }];
}

#pragma mark - 输入弹窗

- (UIAlertController *)inputAlert:(NSString *)title message:(NSString *)msg
                             text:(NSString *)text placeholder:(NSString *)ph
                          okTitle:(NSString *)ok
                          onOK:(void (^)(NSString *v))onOK {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:title
        message:msg preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = text ?: @"";
        tf.placeholder = ph;
        tf.textColor = [UIColor colorWithWhite:0.13 alpha:1];
        tf.backgroundColor = [UIColor whiteColor];
    }];
    [ac addAction:[UIAlertAction actionWithTitle:ok style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *a) { if (onOK) onOK(ac.textFields.firstObject.text ?: @""); }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [_host.rootViewController presentViewController:ac animated:YES completion:^{ ACApplyAlertTint(ac); }];
    return ac;
}

- (void)toast:(NSString *)s { [[ACFloatingPanel shared] flashToast:s]; }

#pragma mark - 工具栏

- (void)toolbar:(UIButton *)b {
    if (b.tag == 300) [self saveCurrent];
    else if (b.tag == 301) [self importFromPasteboard];
    else if (b.tag == 302) [self importScriptFromFileInWindow:_host];
    else [self copyCurrentJSON];
}

- (void)saveCurrent {
    __weak typeof(self) weak = self;
    [self inputAlert:@"另存当前配置为脚本" message:@"保存动作列表 + 整体次数 + 每轮间隔"
                text:@"" placeholder:@"脚本名称，例如：每日签到"
             okTitle:@"保存" onOK:^(NSString *v) {
        NSString *name = [v stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (!name.length) return;
        NSError *err = nil;
        BOOL ok = [[ACConfig shared] saveScript:name actions:[ACConfig shared].actions error:&err];
        [weak toast:ok ? [NSString stringWithFormat:@"已保存脚本「%@」", name] : err.localizedDescription];
        [weak reload];
    }];
}

- (void)copyCurrentJSON {
    ACConfig *c = [ACConfig shared];
    NSDictionary *root = @{@"格式版本": @(3), @"名称": @"当前配置",
                           @"整体执行次数": @(c.overallRepeat),
                           @"每轮间隔毫秒": @(c.roundIntervalMs),
                           @"自动停止关键词": [c stopKeywordArray],
                           @"停止检测间隔毫秒": @(c.autoStopCheckMs),
                           @"动作失败重试次数": @(c.actionRetryCount),
                           @"动作重试间隔毫秒": @(c.actionRetryIntervalMs),
                           @"单动作超时毫秒": @(c.actionTimeoutMs),
                           @"动作失败后继续": @(c.skipFailedAction),
                           @"动作列表": [ACAction dictionariesFromActions:c.actions]};
    NSData *d = [NSJSONSerialization dataWithJSONObject:root options:NSJSONWritingPrettyPrinted error:nil];
    [UIPasteboard generalPasteboard].string = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] ?: @"";
    [self toast:@"当前配置 JSON 已复制到剪贴板"];
}

// 公共：把一段 JSON 文本存成新脚本（粘贴导入 / 文件导入两条路径共用）。
// nameHint 非空时优先用文件名做脚本名，否则用"导入_日期时间"。重名自动加序号，绝不覆盖已有脚本。
- (void)saveImportedJSON:(NSString *)json nameHint:(NSString *)nameHint {
    NSData *d = [json dataUsingEncoding:NSUTF8StringEncoding];
    NSDictionary *root = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    if (![root isKindOfClass:[NSDictionary class]]) { [self toast:@"JSON 格式不对，导入失败"]; return; }
    NSArray *acts = [ACAction actionsFromArray:ACArr(root, @"动作列表", @"actions")];
    if (!acts.count) { [self toast:@"脚本里没有动作"]; return; }

    NSString *base = nameHint.length ? nameHint : [@"导入_" stringByAppendingString:
        [NSDateFormatter localizedStringFromDate:[NSDate date]
                                       dateStyle:NSDateFormatterShortStyle
                                       timeStyle:NSDateFormatterShortStyle]];
    base = [[base stringByReplacingOccurrencesOfString:@"/" withString:@"-"]
                 stringByReplacingOccurrencesOfString:@":" withString:@"-"];
    if ([base isEqualToString:@"当前配置"]) base = @"导入_当前配置";

    // 重名加序号，避免覆盖用户已有脚本
    NSString *name = base;
    NSInteger seq = 2;
    NSArray *existing = [[ACConfig shared] scriptNames];
    while ([existing containsObject:name]) { name = [NSString stringWithFormat:@"%@ (%ld)", base, (long)seq++]; }

    NSMutableDictionary *m = [root mutableCopy];
    m[@"名称"] = name;
    NSError *err = nil;
    BOOL ok = [[ACConfig shared] saveScriptRaw:m name:name error:&err];
    [self toast:ok ? [NSString stringWithFormat:@"已导入 %lu 个动作（%@）", (unsigned long)acts.count, name]
                    : (err.localizedDescription ?: @"导入失败")];
    [self reload];
}

- (void)importFromPasteboard {
    __weak typeof(self) weak = self;
    NSString *pasted = [UIPasteboard generalPasteboard].string;
    [self inputAlert:@"从剪贴板导入脚本" message:@"把脚本 JSON 复制后粘贴到下面，保存为新脚本"
                text:pasted.length > 2000 ? @"" : (pasted ?: @"")
         placeholder:@"粘贴完整 JSON" okTitle:@"导入并命名" onOK:^(NSString *v) {
        NSString *json = [v stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (json.length < 10) json = [UIPasteboard generalPasteboard].string ?: @"";
        [weak saveImportedJSON:json nameHint:nil];
    }];
}

#pragma mark - 文件导入（v10）

// 从系统"文件"App 选 JSON 文件导入。用公开 UIDocumentPickerViewController +
// UIDocumentPickerDelegate，不 hook 任何系统方法。
- (void)importScriptFromFileInWindow:(UIWindow *)window {
    if (!window) window = _host;
    if (!window.rootViewController) { [self toast:@"无法打开文件选择器，请改用粘贴导入"]; return; }
    _host = window;

    // 统一用 initWithDocumentTypes:inMode: —— iOS 13~17 全程可用。
    // iOS 14+ 虽标记 deprecated，但 Makefile 已带 -Wno-deprecated-declarations，
    // 且它比 UTType 新 API 少一层 NSClassFromString 塞错类型的崩溃风险。
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc] initWithDocumentTypes:@[@"public.json", @"public.text"]
                                                               inMode:UIDocumentPickerModeImport];
#pragma clang diagnostic pop
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    _picker = picker;
    [window.rootViewController presentViewController:picker animated:YES completion:nil];
}

// 选中文件：读数据 → 交公共导入逻辑。文件名（去扩展名）作为脚本名提示。
- (void)documentPicker:(UIDocumentPickerViewController *)controller
didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    _picker = nil;
    NSURL *url = urls.firstObject;
    if (!url) { [self toast:@"未选择文件"]; return; }
    BOOL secured = [url startAccessingSecurityScopedResource];
    NSString *json = [NSString stringWithContentsOfURL:url encoding:NSUTF8StringEncoding error:nil];
    if (secured) [url stopAccessingSecurityScopedResource];
    if (!json.length) { [self toast:@"读取文件失败，或文件不是 UTF-8 文本"]; return; }
    [self saveImportedJSON:json nameHint:url.lastPathComponent.stringByDeletingPathExtension];
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    _picker = nil;
}

#pragma mark - 单脚本操作

- (void)actionsForScript:(NSString *)name cell:(UITableViewCell *)cell {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:name
        message:@"选择要执行的操作" preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weak = self;
    ACConfig *c = [ACConfig shared];

    [ac addAction:[UIAlertAction actionWithTitle:@"加载为当前配置" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *a) {
            NSArray *list = [c loadScript:name error:nil];
            NSDictionary *raw = [c loadScriptRaw:name error:nil] ?: @{};
            if (list) {
                c.actions = [list mutableCopy];
                [c applyScriptMeta:raw];       // 整体次数/每轮间隔/自动停止关键词随脚本生效
                [c saveCurrentIfNeeded];
                [weak toast:[NSString stringWithFormat:@"已加载「%@」%lu 个动作", name, (unsigned long)list.count]];
            } else [weak toast:@"读取失败"];
            [weak reload];
        }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"设为默认配置（并载入为当前配置）" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *a) {
            c.defaultScriptName = name;
            [c loadScriptIntoCurrent:name];
            [weak toast:[NSString stringWithFormat:@"默认配置 → %@", name]];
            [weak reload];
        }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消默认配置" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *a) {
            if ([c.defaultScriptName isEqualToString:name]) c.defaultScriptName = @"";
            [weak toast:@"已取消默认配置"];
            [weak reload];
        }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"设为随启动自动执行脚本" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *a) {
            c.autoStartScriptName = name;
            [weak toast:[NSString stringWithFormat:@"自启脚本已设为「%@」", name]];
            [weak reload];
        }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"重命名" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *a) {
            [weak inputAlert:@"重命名脚本" message:name text:name placeholder:@"新名称"
                  okTitle:@"保存" onOK:^(NSString *v) {
                NSString *nn = [v stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
                if (!nn.length) return;
                BOOL ok = [c renameScript:name to:nn];
                if (ok && [c.autoStartScriptName isEqualToString:name]) c.autoStartScriptName = nn;
                if (ok && [c.defaultScriptName isEqualToString:name]) c.defaultScriptName = nn;
                [weak toast:ok ? @"已重命名" : @"重命名失败（名称可能已存在）"];
                [weak reload];
            }];
        }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"复制该脚本 JSON" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *a) {
            NSDictionary *raw = [c loadScriptRaw:name error:nil];
            NSData *d = [NSJSONSerialization dataWithJSONObject:raw ?: @{}
                             options:NSJSONWritingPrettyPrinted error:nil];
            [UIPasteboard generalPasteboard].string =
                [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] ?: @"";
            [weak toast:@"脚本 JSON 已复制"];
        }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"删除脚本" style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *a) {
            BOOL ok = [c deleteScript:name];
            if (ok && [c.autoStartScriptName isEqualToString:name]) c.autoStartScriptName = @"";
            if (ok && [c.defaultScriptName isEqualToString:name]) c.defaultScriptName = @"";
            [weak toast:ok ? @"已删除" : @"删除失败"];
            [weak reload];
        }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    ac.popoverPresentationController.sourceView = cell ?: _panel;
    ac.popoverPresentationController.sourceRect = cell ? cell.bounds : _panel.bounds;
    [_host.rootViewController presentViewController:ac animated:YES completion:^{ ACApplyAlertTint(ac); }];
}

@end
