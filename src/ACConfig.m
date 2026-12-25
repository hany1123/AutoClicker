//
//  ACConfig.m
//
#import "ACConfig.h"

@interface ACConfig ()
- (void)writeBuiltinDemoScript;
@end

static NSString * const kACCurrentConfigFile = @"当前配置.json";
static NSString * const kACScriptFolder      = @"连点器5.0配置/脚本";

@implementation ACConfig

+ (instancetype)shared {
    static ACConfig *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[ACConfig alloc] init]; });
    return s;
}

- (instancetype)init {
    if (self = [super init]) {
        _actions = [NSMutableArray array];
        [self reloadAllSettings];
    }
    return self;
}

- (NSUserDefaults *)ud { return [NSUserDefaults standardUserDefaults]; }

- (BOOL)boolFor:(NSString *)key def:(BOOL)def {
    id v = [[self ud] objectForKey:key];
    return v ? [v boolValue] : def;
}
- (void)setBool:(BOOL)v for:(NSString *)key {
    [[self ud] setBool:v forKey:key];
    [[NSNotificationCenter defaultCenter] postNotificationName:kACNotifySettingsChanged object:key];
}
- (NSInteger)intFor:(NSString *)key def:(NSInteger)def {
    id v = [[self ud] objectForKey:key];
    return v ? [v integerValue] : def;
}
- (void)setInt:(NSInteger)v for:(NSString *)key {
    [[self ud] setInteger:v forKey:key];
    [[NSNotificationCenter defaultCenter] postNotificationName:kACNotifySettingsChanged object:key];
}
- (double)doubleFor:(NSString *)key def:(double)def {
    id v = [[self ud] objectForKey:key];
    return v ? [v doubleValue] : def;
}
- (void)setDouble:(double)v for:(NSString *)key {
    [[self ud] setDouble:v forKey:key];
    [[NSNotificationCenter defaultCenter] postNotificationName:kACNotifySettingsChanged object:key];
}
- (NSString *)stringFor:(NSString *)key def:(NSString *)def {
    NSString *v = [[self ud] stringForKey:key];
    return v ?: def;
}
- (void)setString:(NSString *)v for:(NSString *)key {
    [[self ud] setObject:(v ?: @"") forKey:key];
    [[NSNotificationCenter defaultCenter] postNotificationName:kACNotifySettingsChanged object:key];
}

#pragma mark - 设置项与内存同步

- (void)reloadAllSettings {
    _antiCapture     = [self boolFor:kACKeyAntiCapture def:NO];
    _adSpeed         = [self boolFor:kACKeyAdSpeed def:NO];
    _blockJump       = [self boolFor:kACKeyBlockJump def:NO];
    _autoClosePopup  = [self boolFor:kACKeyAutoClosePopup def:NO];
    _floatMode       = [self boolFor:kACKeyFloatMode def:YES];
    _floatShape      = [self intFor:kACKeyFloatShape def:1];
    _floatEdge       = [self boolFor:kACKeyFloatEdge def:YES];
    _touchTrail      = [self boolFor:kACKeyTouchTrail def:NO];
    _touchRing       = [self boolFor:kACKeyTouchRing def:YES];
    _touchText       = [self stringFor:kACKeyTouchText def:@"点"] ?: @"点";
    _customIcon      = [self boolFor:kACKeyCustomIcon def:NO];
    _autoSave        = [self boolFor:kACKeyAutoSave def:YES];
    _guardBlindTap   = [self boolFor:kACKeyGuardBlindTap def:YES];
    _overallRepeat   = [self intFor:kACKeyOverallRepeat def:0];
    _timedStartSec   = [self intFor:kACKeyTimedStart def:-1];
    _timedStopSec    = [self intFor:kACKeyTimedStop def:-1];

    // 新增：随启动自动执行（默认关闭，避免装完就乱点）
    _autoStartEnabled         = [self boolFor:kACKeyAutoStartEnabled def:NO];
    _autoStartScriptName      = [self stringFor:kACKeyAutoStartScript def:@""];
    _autoStartDelay           = [self doubleFor:kACKeyAutoStartDelay def:3.0];
    _autoStartOverallRepeat   = [self intFor:kACKeyAutoStartRepeat def:-1];
    _autoStartOnEveryForeground = [self boolFor:kACKeyAutoStartReentry def:NO];
    _autoStartOnlyOnce        = [self boolFor:kACKeyAutoStartOnlyOnce def:YES];
    _autoStartBundleFilter    = [self stringFor:kACKeyAutoStartBundle def:@""];
    _autoStartMinGap          = [self doubleFor:kACKeyAutoStartMinGap def:10.0];
    _autoStartCountdown       = [self boolFor:kACKeyAutoStartCountdown def:YES];
    _volumeKeyStop            = [self boolFor:kACKeyVolumeStop def:YES];
    _showTapMarker            = [self boolFor:kACKeyShowTapMarker def:YES];
    _injectChannel            = [self intFor:kACKeyInjectChannel def:2];
    if (_injectChannel < 0 || _injectChannel > 2) _injectChannel = 2;
    _roundIntervalMs          = [self intFor:kACKeyRoundInterval def:500];
    _headlessMode             = [self boolFor:kACKeyHeadless def:NO];
    _useOriginalEngine        = [self boolFor:kACKeyUseOriginalEngine def:NO];
    _autoStopKeywords         = [self stringFor:kACKeyAutoStopKeywords def:@"提醒我每天来"];
    _autoStopCheckMs          = [self intFor:kACKeyAutoStopCheckMs def:1200];
    if (_autoStopCheckMs < 300) _autoStopCheckMs = 300;
    _defaultScriptName        = [self stringFor:kACKeyDefaultScript def:@""];
    _defaultOnLaunch          = [self boolFor:kACKeyDefaultOnLaunch def:YES];
    _actionTimeoutMs          = [self intFor:kACKeyActionTimeout def:6000];
    if (_actionTimeoutMs < 500) _actionTimeoutMs = 6000;
    if (_actionTimeoutMs > 120000) _actionTimeoutMs = 120000;
    _actionRetryCount         = [self intFor:kACKeyActionRetryCount def:2];
    if (_actionRetryCount < 0 || _actionRetryCount > 10) _actionRetryCount = 2;
    _actionRetryIntervalMs    = [self intFor:kACKeyActionRetryMs def:500];
    if (_actionRetryIntervalMs < 50) _actionRetryIntervalMs = 500;
    _skipFailedAction         = [self boolFor:kACKeyActionSkipOnFail def:YES];
    _floatEdgeDelaySec        = [self doubleFor:kACKeyFloatEdgeDelay def:3.0];
    if (_floatEdgeDelaySec < 0 || _floatEdgeDelaySec > 60) _floatEdgeDelaySec = 3.0;

    [self restoreCurrentIfNeeded];
    [self installBuiltinDemoScriptIfNeeded];
}

// ------- 属性 setter 统一落盘 -------
#define AC_BOOL_PROP(ivar, setter, key) \
- (void)set##setter:(BOOL)v { ivar = v; [self setBool:v for:key]; }
#define AC_INT_PROP(ivar, setter, key) \
- (void)set##setter:(NSInteger)v { ivar = v; [self setInt:v for:key]; }
#define AC_DBL_PROP(ivar, setter, key) \
- (void)set##setter:(double)v { ivar = v; [self setDouble:v for:key]; }
#define AC_STR_PROP(ivar, setter, key) \
- (void)set##setter:(NSString *)v { ivar = [v copy]; [self setString:v for:key]; }

AC_BOOL_PROP(_antiCapture,     AntiCapture,     kACKeyAntiCapture)
AC_BOOL_PROP(_adSpeed,         AdSpeed,         kACKeyAdSpeed)
AC_BOOL_PROP(_blockJump,       BlockJump,       kACKeyBlockJump)
AC_BOOL_PROP(_autoClosePopup,  AutoClosePopup,  kACKeyAutoClosePopup)
AC_BOOL_PROP(_floatMode,       FloatMode,       kACKeyFloatMode)
AC_BOOL_PROP(_floatEdge,       FloatEdge,       kACKeyFloatEdge)
AC_BOOL_PROP(_touchTrail,      TouchTrail,      kACKeyTouchTrail)
AC_BOOL_PROP(_touchRing,       TouchRing,       kACKeyTouchRing)
AC_BOOL_PROP(_customIcon,      CustomIcon,      kACKeyCustomIcon)
AC_BOOL_PROP(_autoSave,        AutoSave,        kACKeyAutoSave)
AC_BOOL_PROP(_guardBlindTap,   GuardBlindTap,   kACKeyGuardBlindTap)
AC_BOOL_PROP(_autoStartEnabled,           AutoStartEnabled,           kACKeyAutoStartEnabled)
AC_BOOL_PROP(_autoStartOnEveryForeground, AutoStartOnEveryForeground, kACKeyAutoStartReentry)
AC_BOOL_PROP(_autoStartOnlyOnce,          AutoStartOnlyOnce,          kACKeyAutoStartOnlyOnce)
AC_BOOL_PROP(_autoStartCountdown,         AutoStartCountdown,         kACKeyAutoStartCountdown)
AC_BOOL_PROP(_volumeKeyStop,              VolumeKeyStop,              kACKeyVolumeStop)
AC_BOOL_PROP(_showTapMarker,              ShowTapMarker,              kACKeyShowTapMarker)
AC_BOOL_PROP(_headlessMode,               HeadlessMode,               kACKeyHeadless)
AC_BOOL_PROP(_useOriginalEngine,          UseOriginalEngine,          kACKeyUseOriginalEngine)
AC_BOOL_PROP(_defaultOnLaunch,            DefaultOnLaunch,            kACKeyDefaultOnLaunch)
AC_INT_PROP(_autoStopCheckMs,   AutoStopCheckMs,   kACKeyAutoStopCheckMs)
AC_INT_PROP(_floatShape,    FloatShape,    kACKeyFloatShape)
AC_INT_PROP(_overallRepeat, OverallRepeat, kACKeyOverallRepeat)
AC_INT_PROP(_timedStartSec, TimedStartSec, kACKeyTimedStart)
AC_INT_PROP(_timedStopSec,  TimedStopSec,  kACKeyTimedStop)
AC_INT_PROP(_autoStartOverallRepeat, AutoStartOverallRepeat, kACKeyAutoStartRepeat)
AC_INT_PROP(_injectChannel,   InjectChannel,   kACKeyInjectChannel)
AC_INT_PROP(_roundIntervalMs, RoundIntervalMs, kACKeyRoundInterval)
AC_INT_PROP(_actionRetryCount,      ActionRetryCount,      kACKeyActionRetryCount)
AC_INT_PROP(_actionTimeoutMs,       ActionTimeoutMs,       kACKeyActionTimeout)
AC_INT_PROP(_actionRetryIntervalMs, ActionRetryIntervalMs, kACKeyActionRetryMs)
AC_BOOL_PROP(_skipFailedAction,     SkipFailedAction,      kACKeyActionSkipOnFail)
AC_DBL_PROP(_floatEdgeDelaySec,     FloatEdgeDelaySec,     kACKeyFloatEdgeDelay)
AC_DBL_PROP(_autoStartDelay,  AutoStartDelay,  kACKeyAutoStartDelay)
AC_DBL_PROP(_autoStartMinGap, AutoStartMinGap, kACKeyAutoStartMinGap)
AC_STR_PROP(_touchText,             TouchText,             kACKeyTouchText)
AC_STR_PROP(_autoStartScriptName,   AutoStartScriptName,   kACKeyAutoStartScript)
AC_STR_PROP(_autoStartBundleFilter, AutoStartBundleFilter, kACKeyAutoStartBundle)
AC_STR_PROP(_autoStopKeywords,      AutoStopKeywords,      kACKeyAutoStopKeywords)
AC_STR_PROP(_defaultScriptName,     DefaultScriptName,     kACKeyDefaultScript)

#pragma mark - 脚本文件管理

- (NSString *)scriptsDirectory {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *dir = [docs stringByAppendingPathComponent:kACScriptFolder];
    if (![[NSFileManager defaultManager] fileExistsAtPath:dir]) {
        [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                  withIntermediateDirectories:YES attributes:nil error:nil];
    }
    return dir;
}

- (NSString *)pathForScript:(NSString *)name {
    NSString *file = [name hasSuffix:@".json"] ? name : [name stringByAppendingPathExtension:@"json"];
    return [[self scriptsDirectory] stringByAppendingPathComponent:file];
}

- (NSArray<NSString *> *)scriptNames {
    NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:[self scriptsDirectory] error:nil] ?: @[];
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *f in files) {
        if ([f.pathExtension.lowercaseString isEqualToString:@"json"]) [out addObject:f.stringByDeletingPathExtension];
    }
    [out sortUsingSelector:@selector(localizedStandardCompare:)];
    return out;
}

- (BOOL)saveScript:(NSString *)name actions:(NSArray<ACAction *> *)actions error:(NSError **)error {
    if (!name.length) { if (error) *error = [NSError errorWithDomain:@"LBB5" code:1 userInfo:@{NSLocalizedDescriptionKey:@"名称不能为空"}]; return NO; }
    if ([name isEqualToString:kACCurrentConfigFile.stringByDeletingPathExtension] || [name isEqualToString:@"当前配置"]) {
        if (error) *error = [NSError errorWithDomain:@"LBB5" code:2 userInfo:@{NSLocalizedDescriptionKey:@"名称已保留"}]; return NO;
    }
    NSDictionary *root = @{@"格式版本": @(3),
                           @"名称": name,
                           @"整体执行次数": @(_overallRepeat),
                           @"每轮间隔毫秒": @(_roundIntervalMs),
                           @"自动停止关键词": [self stopKeywordArray],
                           @"停止检测间隔毫秒": @(_autoStopCheckMs),
                           @"动作失败重试次数": @(_actionRetryCount),
                           @"动作重试间隔毫秒": @(_actionRetryIntervalMs),
                           @"单动作超时毫秒": @(_actionTimeoutMs),
                           @"动作失败后继续": @(_skipFailedAction),
                           @"创建时间": @([[NSDate date] timeIntervalSince1970]),
                           @"动作列表": [ACAction dictionariesFromActions:actions]};
    return [self saveScriptRaw:root name:name error:error];
}

- (BOOL)saveScriptRaw:(NSDictionary *)root name:(NSString *)name error:(NSError **)error {
    if (!name.length) { if (error) *error = [NSError errorWithDomain:@"LBB5" code:1 userInfo:@{NSLocalizedDescriptionKey:@"名称不能为空"}]; return NO; }
    if ([name isEqualToString:kACCurrentConfigFile.stringByDeletingPathExtension] || [name isEqualToString:@"当前配置"]) {
        if (error) *error = [NSError errorWithDomain:@"LBB5" code:2 userInfo:@{NSLocalizedDescriptionKey:@"名称已保留"}]; return NO;
    }
    NSData *data = [NSJSONSerialization dataWithJSONObject:root options:NSJSONWritingPrettyPrinted error:error];
    if (!data) return NO;
    return [data writeToFile:[self pathForScript:name] options:NSDataWritingAtomic error:error];
}

- (NSDictionary *)loadScriptRaw:(NSString *)name error:(NSError **)error {
    NSData *data = [NSData dataWithContentsOfFile:[self pathForScript:name] options:0 error:error];
    if (!data) return nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:error];
    return [obj isKindOfClass:[NSDictionary class]] ? obj : nil;
}

- (NSArray<ACAction *> *)loadScript:(NSString *)name error:(NSError **)error {
    NSDictionary *d = [self loadScriptRaw:name error:error];
    if (!d) return nil;
    return [ACAction actionsFromArray:ACArr(d, @"动作列表", @"actions")];
}

- (BOOL)deleteScript:(NSString *)name {
    return [[NSFileManager defaultManager] removeItemAtPath:[self pathForScript:name] error:nil];
}

- (BOOL)renameScript:(NSString *)from to:(NSString *)to {
    if (!to.length || [[self scriptNames] containsObject:to]) return NO;
    return [[NSFileManager defaultManager] moveItemAtPath:[self pathForScript:from]
                                                   toPath:[self pathForScript:to] error:nil];
}

#pragma mark - 自动保存 / 恢复

// 当前配置的完整字典：落盘与导出共用同一份内容，避免两处字段漂移
- (NSDictionary *)currentConfigDictionary {
    return @{@"格式版本": @(3),
             @"名称": @"当前配置",
             @"整体执行次数": @(_overallRepeat),
             @"每轮间隔毫秒": @(_roundIntervalMs),
             @"自动停止关键词": [self stopKeywordArray],
             @"停止检测间隔毫秒": @(_autoStopCheckMs),
             @"动作失败重试次数": @(_actionRetryCount),
             @"动作重试间隔毫秒": @(_actionRetryIntervalMs),
             @"单动作超时毫秒": @(_actionTimeoutMs),
             @"动作失败后继续": @(_skipFailedAction),
             @"动作列表": [ACAction dictionariesFromActions:_actions]};
}

- (NSString *)currentConfigJSONString {
    NSData *data = [NSJSONSerialization dataWithJSONObject:[self currentConfigDictionary]
                                                   options:NSJSONWritingPrettyPrinted error:nil];
    return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"";
}

// 【v13】编辑即落盘：不再受「启动时恢复上次配置」开关门闩，
// 杜绝"改完动作退出再进配置就没了"。只有写盘失败才打日志。
- (void)saveCurrentIfNeeded {
    NSString *path = [[self scriptsDirectory] stringByAppendingPathComponent:kACCurrentConfigFile];
    NSData *data = [NSJSONSerialization dataWithJSONObject:[self currentConfigDictionary]
                                                   options:0 error:nil];
    NSError *err = nil;
    if (!data || ![data writeToFile:path options:NSDataWritingAtomic error:&err]) {
        ACLog(@"当前配置落盘失败：%@", err.localizedDescription);
    }
}

- (void)restoreCurrentIfNeeded {
    if (!self.autoSave) return;   // 开关语义：启动时是否恢复上次配置（不影响编辑落盘）
    NSString *path = [[self scriptsDirectory] stringByAppendingPathComponent:kACCurrentConfigFile];
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return;
    NSDictionary *d = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![d isKindOfClass:[NSDictionary class]]) return;
    _actions = [[ACAction actionsFromArray:ACArr(d, @"动作列表", @"actions")] mutableCopy] ?: [NSMutableArray array];
    [self applyScriptMeta:d];
}

#pragma mark - 自动停止关键词 / 脚本元数据

- (NSArray<NSString *> *)stopKeywordArray {
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *t in [_autoStopKeywords componentsSeparatedByCharactersInSet:
         [NSCharacterSet characterSetWithCharactersInString:@",，;；"]]) {
        NSString *s = [t stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (s.length) [out addObject:s];
    }
    return out;
}

// 加载脚本时把脚本自带的执行参数一起应用（不写死在脚本动作里，方便用户改）
- (void)applyScriptMeta:(NSDictionary *)raw {
    if (![raw isKindOfClass:[NSDictionary class]]) return;
    _overallRepeat = (NSInteger)ACNum(raw, @"整体执行次数", @"overallRepeat", _overallRepeat);
    _roundIntervalMs = (NSInteger)ACNum(raw, @"每轮间隔毫秒", @"roundIntervalMs", _roundIntervalMs);
    NSInteger chk = (NSInteger)ACNum(raw, @"停止检测间隔毫秒", @"autoStopCheckMs", _autoStopCheckMs);
    if (chk >= 300) _autoStopCheckMs = chk;
    id kw = raw[@"自动停止关键词"] ?: raw[@"stopKeywords"];
    if ([kw isKindOfClass:[NSArray class]]) {
        _autoStopKeywords = [(NSArray *)kw componentsJoinedByString:@","];
    } else if ([kw isKindOfClass:[NSString class]]) {
        _autoStopKeywords = kw;
    }
    // 动作容错循环参数随脚本保存/加载（旧脚本没有这些字段时保留当前设置）
    id rc = raw[@"动作失败重试次数"] ?: raw[@"actionRetryCount"];
    if (rc) _actionRetryCount = MIN(10, MAX(0, [rc integerValue]));
    id rm = raw[@"动作重试间隔毫秒"] ?: raw[@"actionRetryIntervalMs"];
    if (rm) _actionRetryIntervalMs = MAX(50, [rm integerValue]);
    id to = raw[@"单动作超时毫秒"] ?: raw[@"actionTimeoutMs"];
    if (to) _actionTimeoutMs = MIN(120000, MAX(500, [to integerValue]));
    // 「动作失败后继续」已废弃：现在无论开关如何，单个动作失败都不会停掉脚本
    id sf = raw[@"动作失败后继续"] ?: raw[@"skipFailedAction"];
    if (sf) _skipFailedAction = [sf boolValue];
    // 同步落盘 NSUserDefaults：关闭自动保存时，重启 App 后停止词/超时等仍与所载脚本一致
    NSUserDefaults *ud = [self ud];
    [ud setObject:_autoStopKeywords forKey:kACKeyAutoStopKeywords];
    [ud setInteger:_autoStopCheckMs forKey:kACKeyAutoStopCheckMs];
    [ud setInteger:_actionRetryCount forKey:kACKeyActionRetryCount];
    [ud setInteger:_actionRetryIntervalMs forKey:kACKeyActionRetryMs];
    [ud setInteger:_actionTimeoutMs forKey:kACKeyActionTimeout];
    [ud setBool:_skipFailedAction forKey:kACKeyActionSkipOnFail];
    [ud setInteger:_overallRepeat forKey:kACKeyOverallRepeat];
    [ud setInteger:_roundIntervalMs forKey:kACKeyRoundInterval];
}

// 把某个脚本加载成「当前配置」：动作列表 + 整体次数 + 每轮间隔 + 停止关键词
- (BOOL)loadScriptIntoCurrent:(NSString *)name {
    if (!name.length) return NO;
    NSArray *list = [self loadScript:name error:nil];
    NSDictionary *raw = [self loadScriptRaw:name error:nil] ?: @{};
    if (!list.count) return NO;
    _actions = [list mutableCopy];
    [self applyScriptMeta:raw];
    [self saveCurrentIfNeeded];
    ACLog(@"已把脚本「%@」载入为当前配置（%lu 个动作）", name, (unsigned long)list.count);
    return YES;
}

- (void)loadDefaultScriptIfNeeded {
    if (!_defaultOnLaunch || !_defaultScriptName.length) return;
    // 【v13】绝不覆盖已保存的当前配置：退出重进丢配置的决定性根因，
    // 是 ACAutoStart.begin 每次启动都把「默认配置」载入并覆写 当前配置.json。
    // 默认脚本仅在还没有当前配置（首次启动）时生效；手动切换请到「脚本管理」。
    NSString *path = [[self scriptsDirectory] stringByAppendingPathComponent:kACCurrentConfigFile];
    if ([[NSFileManager defaultManager] fileExistsAtPath:path]) return;
    if (![self loadScriptIntoCurrent:_defaultScriptName]) {
        ACLog(@"默认配置「%@」读取失败，保留当前配置", _defaultScriptName);
    }
}

#pragma mark - 内置示范脚本

- (NSString *)builtinDemoScriptName { return @"示范_免费听书自动解锁"; }

// 首次启动写入一份可编辑的示范脚本；用户可在「脚本管理」里加载、在动作编辑器里改文字
- (void)installBuiltinDemoScriptIfNeeded {
    NSString *name = [self builtinDemoScriptName];
    if ([[self scriptNames] containsObject:name]) return;
    if ([self boolFor:kACKeyDemoInstalled def:NO]) return;   // 用户删掉后不反复重建
    [self writeBuiltinDemoScript];
}

// 设置页「重置示范脚本」：强制覆盖写入并载入为当前配置。
// 旧版示范脚本里「精确模式=0 / 相似度=0.80」会让中文识别失效，用这个一键刷新。
- (void)rebuildBuiltinDemoScript {
    [self writeBuiltinDemoScript];
    [self loadScriptIntoCurrent:[self builtinDemoScriptName]];
}

- (void)writeBuiltinDemoScript {
    NSString *name = [self builtinDemoScriptName];

    NSDictionary *tap1 =@{@"类型": @"识字", @"备注": @"① 点「免费听*天」入口",
        @"识别文本列表": @[@"免费听*天"], @"识字精确模式": @(YES),
        @"识别成功后点击目标": @(YES), @"执行次数": @(1),
        @"每次动作等待时间": @(800), @"匹配相似度": @(0.30)};
    NSDictionary *tap2 = @{@"类型": @"识字", @"备注": @"② 出现「解锁第*天」时点它（*=1~30）",
        @"识别文本列表": @[@"解锁第*天", @"解锁第{1-30}天"], @"识字精确模式": @(YES),
        @"识别成功后点击目标": @(YES), @"执行次数": @(1),
        @"每次动作等待时间": @(800), @"匹配相似度": @(0.30)};
    NSDictionary *tap3 = @{@"类型": @"识字", @"备注": @"③ 点「立即解锁」",
        @"识别文本列表": @[@"立即解锁"], @"识字精确模式": @(YES),
        @"识别成功后点击目标": @(YES), @"执行次数": @(1),
        @"每次动作等待时间": @(1200), @"匹配相似度": @(0.30)};
    NSDictionary *wait = @{@"类型": @"等待", @"备注": @"④ 等 1.5 秒再进入下一轮",
        @"等待时间": @(1500), @"执行次数": @(1), @"每次动作等待时间": @(0)};

    NSDictionary *root = @{
        @"格式版本": @(3),
        @"名称": name,
        @"说明": @"示范：免费听*天 → 解锁第*天 → 立即解锁 → 循环；屏幕上出现「提醒我每天来」自动停止。所有文字都在动作列表里，可自行修改；* 匹配 1~30 的数字，{1-30} 会展开成 30 个具体天数。",
        @"整体执行次数": @(0),
        @"每轮间隔毫秒": @(1500),
        @"自动停止关键词": @[@"提醒我每天来"],
        @"停止检测间隔毫秒": @(1200),
        @"动作失败重试次数": @(2),
        @"动作重试间隔毫秒": @(500),
        @"单动作超时毫秒": @(6000),
        @"动作失败后继续": @(YES),
        @"动作列表": @[tap1, tap2, tap3, wait]
    };
    [self saveScriptRaw:root name:name error:nil];
    [self setBool:YES for:kACKeyDemoInstalled];
    ACLog(@"已安装内置示范脚本「%@」", name);
}

@end
