//
//  ACConfig.m
//
#import "ACConfig.h"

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
    _touchText       = [self stringFor:kACKeyTouchText def:@"👆"] ?: @"👆";
    _customIcon      = [self boolFor:kACKeyCustomIcon def:NO];
    _autoSave        = [self boolFor:kACKeyAutoSave def:YES];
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

    [self restoreCurrentIfNeeded];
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
AC_BOOL_PROP(_autoStartEnabled,           AutoStartEnabled,           kACKeyAutoStartEnabled)
AC_BOOL_PROP(_autoStartOnEveryForeground, AutoStartOnEveryForeground, kACKeyAutoStartReentry)
AC_BOOL_PROP(_autoStartOnlyOnce,          AutoStartOnlyOnce,          kACKeyAutoStartOnlyOnce)
AC_BOOL_PROP(_autoStartCountdown,         AutoStartCountdown,         kACKeyAutoStartCountdown)
AC_BOOL_PROP(_volumeKeyStop,              VolumeKeyStop,              kACKeyVolumeStop)
AC_BOOL_PROP(_showTapMarker,              ShowTapMarker,              kACKeyShowTapMarker)
AC_BOOL_PROP(_headlessMode,               HeadlessMode,               kACKeyHeadless)
AC_INT_PROP(_floatShape,    FloatShape,    kACKeyFloatShape)
AC_INT_PROP(_overallRepeat, OverallRepeat, kACKeyOverallRepeat)
AC_INT_PROP(_timedStartSec, TimedStartSec, kACKeyTimedStart)
AC_INT_PROP(_timedStopSec,  TimedStopSec,  kACKeyTimedStop)
AC_INT_PROP(_autoStartOverallRepeat, AutoStartOverallRepeat, kACKeyAutoStartRepeat)
AC_INT_PROP(_injectChannel,   InjectChannel,   kACKeyInjectChannel)
AC_INT_PROP(_roundIntervalMs, RoundIntervalMs, kACKeyRoundInterval)
AC_DBL_PROP(_autoStartDelay,  AutoStartDelay,  kACKeyAutoStartDelay)
AC_DBL_PROP(_autoStartMinGap, AutoStartMinGap, kACKeyAutoStartMinGap)
AC_STR_PROP(_touchText,             TouchText,             kACKeyTouchText)
AC_STR_PROP(_autoStartScriptName,   AutoStartScriptName,   kACKeyAutoStartScript)
AC_STR_PROP(_autoStartBundleFilter, AutoStartBundleFilter, kACKeyAutoStartBundle)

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
    NSDictionary *root = @{@"格式版本": @(1),
                           @"名称": name,
                           @"整体执行次数": @(_overallRepeat),
                           @"动作列表": [ACAction dictionariesFromActions:actions]};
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

- (void)saveCurrentIfNeeded {
    if (!self.autoSave) return;
    NSString *path = [[self scriptsDirectory] stringByAppendingPathComponent:kACCurrentConfigFile];
    NSDictionary *root = @{@"格式版本": @(1),
                           @"名称": @"当前配置",
                           @"整体执行次数": @(_overallRepeat),
                           @"动作列表": [ACAction dictionariesFromActions:_actions]};
    NSData *data = [NSJSONSerialization dataWithJSONObject:root options:0 error:nil];
    [data writeToFile:path options:NSDataWritingAtomic error:nil];
}

- (void)restoreCurrentIfNeeded {
    NSString *path = [[self scriptsDirectory] stringByAppendingPathComponent:kACCurrentConfigFile];
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return;
    NSDictionary *d = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![d isKindOfClass:[NSDictionary class]]) return;
    _actions = [[ACAction actionsFromArray:ACArr(d, @"动作列表", @"actions")] mutableCopy] ?: [NSMutableArray array];
    _overallRepeat = (NSInteger)ACNum(d, @"整体执行次数", @"overallRepeat", 0);
}

@end
