//
//  ACOriginalBridge.m —— v2 Hook 版：在原版之上挂自动启动功能
//
//  不再自己创建原版执行器（v1 失败教训），改为：
//    1. swizzle 原版「整体任务执行器」的 开始执行动作列表:整体次数:
//       → 用户手动执行一次时捕获原版真实实例 + dump 动作属性（诊断）
//    2. swizzle 原版「悬浮面板」的 启动 → 捕获面板实例
//    3. 自动执行 = 在原版真实实例上调用原版自己的执行方法
//
#import "ACOriginalBridge.h"
#import "ACAction.h"
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <unistd.h>

static NSString * const kACExecClassName   = @"整体任务执行器";
static NSString * const kACActionClassName = @"动作模型";
static NSString * const kACPanelClassName  = @"悬浮面板";

// 原版真实实例（hook 捕获）
static id sACRunningExec  = nil;
static id sACOriginalPanel = nil;

// 原版引擎诊断 dump（设置页可查看/复制）
NSMutableString *gACOriginalDiag = nil;

// 被替换的原版原始实现
static void (*sOrigExecStart)(id, SEL, id, NSInteger) = NULL;
static void (*sOrigPanelStart)(id, SEL) = NULL;

#pragma mark - 诊断 dump

// 把对象的所有属性 KVC 读出来拼进诊断串（识别类大数组截断）
static void ACDumpObjectInto(id obj, NSMutableString *out, int depth) {
    if (!obj || depth > 2) return;
    [out appendFormat:@"—— [%@] %p ——\n", NSStringFromClass([obj class]), obj];
    Class cls = [obj class];
    unsigned int n = 0;
    objc_property_t *props = class_copyPropertyList(cls, &n);
    for (unsigned int i = 0; i < n; i++) {
        NSString *name = @(property_getName(props[i]));
        @try {
            id v = [obj valueForKey:name];
            NSString *desc;
            if ([v isKindOfClass:[NSData class]]) {
                desc = [NSString stringWithFormat:@"<NSData %lu字节>", (unsigned long)[(NSData *)v length]];
            } else if ([v isKindOfClass:[NSArray class]] && [(NSArray *)v count] > 8) {
                desc = [NSString stringWithFormat:@"<数组 %lu项> 首项: %@",
                        (unsigned long)[(NSArray *)v count], [(NSArray *)v firstObject]];
            } else {
                desc = [NSString stringWithFormat:@"%@", v];
            }
            if ([desc length] > 300) desc = [[desc substringToIndex:300] stringByAppendingString:@"…"];
            [out appendFormat:@"  %@ = %@\n", name, desc];
        } @catch (NSException *e) { (void)e; }
    }
    free(props);
}

#pragma mark - Hook 实现

// 挂钩：原版执行器 开始执行动作列表:整体次数:
static void ACExecStartImp(id self, SEL _cmd, id actions, NSInteger times) {
    sACRunningExec = self;   // ★ 捕获原版真正在用的执行器实例

    // 诊断 dump（限制总长度，避免无限增长）
    if (gACOriginalDiag.length < 12000) {
        [gACOriginalDiag appendFormat:@"\n===== 原版开始执行 %@ =====\n", [NSDate date]];
        [gACOriginalDiag appendFormat:@"整体次数 = %ld\n", (long)times];
        ACDumpObjectInto(self, gACOriginalDiag, 0);
        if ([actions isKindOfClass:[NSArray class]]) {
            [gACOriginalDiag appendFormat:@"动作个数 = %lu\n", (unsigned long)[(NSArray *)actions count]];
            NSInteger idx = 0;
            for (id a in actions) {
                [gACOriginalDiag appendFormat:@"\n[动作 %ld]\n", (long)(idx++)];
                ACDumpObjectInto(a, gACOriginalDiag, 1);
                if (idx >= 6) { [gACOriginalDiag appendFormat:@"（后续动作省略…）\n"]; break; }
            }
        } else {
            [gACOriginalDiag appendFormat:@"动作参数类型异常: %@\n", NSStringFromClass([actions class])];
        }
    }
    ACLog(@"已捕获原版执行器实例 %p（动作 %lu 个，整体 %ld 次）",
          self, (unsigned long)([actions isKindOfClass:[NSArray class]] ? [(NSArray *)actions count] : 0), (long)times);

    if (sOrigExecStart) sOrigExecStart(self, _cmd, actions, times);
}

// 挂钩：原版悬浮面板 启动
static void ACPanelStartImp(id self, SEL _cmd) {
    sACOriginalPanel = self;
    ACLog(@"已捕获原版悬浮面板实例 %p", self);
    if (gACOriginalDiag.length < 3000) {
        [gACOriginalDiag appendFormat:@"\n===== 原版悬浮面板启动 %@ =====\n", [NSDate date]];
        ACDumpObjectInto(self, gACOriginalDiag, 0);
    }
    // 尝试从面板拿执行器实例（属性名未知，试一批候选 key）
    if (!sACRunningExec) {
        for (NSString *key in @[@"执行器", @"任务执行器", @"整体执行器", @"整体任务执行器", @"执行管理器"]) {
            @try {
                id v = [self valueForKey:key];
                if (v && [v isKindOfClass:NSClassFromString(kACExecClassName)]) {
                    sACRunningExec = v;
                    ACLog(@"从面板属性「%@」捕获到执行器实例", key);
                    break;
                }
            } @catch (NSException *e) { (void)e; }
        }
    }
    if (sOrigPanelStart) sOrigPanelStart(self, _cmd);
}

#pragma mark - 类方法

@implementation ACOriginalBridge

+ (void)installHooks {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (!gACOriginalDiag) gACOriginalDiag = [NSMutableString string];

        Class execCls = NSClassFromString(kACExecClassName);
        if (execCls) {
            SEL startSel = NSSelectorFromString(@"开始执行动作列表:整体次数:");
            Method m = class_getInstanceMethod(execCls, startSel);
            if (m) {
                sOrigExecStart = (void (*)(id, SEL, id, NSInteger))method_getImplementation(m);
                method_setImplementation(m, (IMP)ACExecStartImp);
                ACLog(@"✅ 已挂钩原版执行器「开始执行动作列表:整体次数:」");
            } else {
                ACLog(@"⚠️ 原版执行器缺少「开始执行动作列表:整体次数:」");
            }
        } else {
            ACLog(@"⚠️ 未检测到原版连点器（整体任务执行器 类不存在）");
        }

        Class panelCls = NSClassFromString(kACPanelClassName);
        if (panelCls) {
            SEL startSel = NSSelectorFromString(@"启动");
            Method m = class_getInstanceMethod(panelCls, startSel);
            if (m) {
                sOrigPanelStart = (void (*)(id, SEL))method_getImplementation(m);
                method_setImplementation(m, (IMP)ACPanelStartImp);
                ACLog(@"✅ 已挂钩原版悬浮面板「启动」");
            }
        }
    });
}

+ (BOOL)originalAvailable {
    return NSClassFromString(kACExecClassName) != nil;
}

+ (BOOL)hasCapturedExecutor {
    return sACRunningExec != nil;
}

// 逐 key 尝试 KVC 设置（key 不存在/类型不符静默跳过）
static void ACSetIfPossible(id obj, NSString *key, id value) {
    if (!value) return;
    @try { [obj setValue:value forKey:key]; } @catch (NSException *e) { (void)e; }
}

// 我们的 ACAction → 原版「动作模型」（v1 转换逻辑保留，作备用路径）
+ (id)buildOriginalActionFrom:(ACAction *)a {
    Class actionCls = NSClassFromString(kACActionClassName);
    if (!actionCls) return nil;
    id act = [[actionCls alloc] init];
    if (!act) return nil;

    ACSetIfPossible(act, @"类型", @(a.type));
    ACSetIfPossible(act, @"备注", a.note ?: @"");
    ACSetIfPossible(act, @"执行次数", @(MAX(1, a.repeatCount)));
    ACSetIfPossible(act, @"每次动作等待时间", @(MAX(0, a.perActionWaitMs)));

    switch (a.type) {
        case ACActionTypeTap: {
            ACSetIfPossible(act, @"坐标X", @(a.x));
            ACSetIfPossible(act, @"坐标Y", @(a.y));
            ACSetIfPossible(act, @"已设置坐标", @(YES));
            ACSetIfPossible(act, @"点击按下时长", @(MAX(0, a.tapHoldMs)));
            break;
        }
        case ACActionTypeDoubleTap: {
            ACSetIfPossible(act, @"坐标X", @(a.x));
            ACSetIfPossible(act, @"坐标Y", @(a.y));
            ACSetIfPossible(act, @"已设置坐标", @(YES));
            ACSetIfPossible(act, @"双击按下时长", @(MAX(0, a.doubleTapHoldMs)));
            ACSetIfPossible(act, @"双击间隔时长", @(MAX(0, a.doubleTapGapMs)));
            break;
        }
        case ACActionTypeLongPress: {
            ACSetIfPossible(act, @"坐标X", @(a.x));
            ACSetIfPossible(act, @"坐标Y", @(a.y));
            ACSetIfPossible(act, @"已设置坐标", @(YES));
            ACSetIfPossible(act, @"长按按下时长", @(MAX(0, a.longPressMs)));
            break;
        }
        case ACActionTypeSwipe: {
            ACSetIfPossible(act, @"滑动起点X", @(a.swipeStart.x));
            ACSetIfPossible(act, @"滑动起点Y", @(a.swipeStart.y));
            ACSetIfPossible(act, @"滑动终点X", @(a.swipeEnd.x));
            ACSetIfPossible(act, @"滑动终点Y", @(a.swipeEnd.y));
            ACSetIfPossible(act, @"已设置滑动坐标", @(YES));
            ACSetIfPossible(act, @"滑动步数", @(MAX(1, a.swipeSteps)));
            ACSetIfPossible(act, @"滑动时间", @(MAX(0, a.swipeDurationMs)));
            break;
        }
        case ACActionTypeWait: {
            ACSetIfPossible(act, @"等待时间", @(MAX(0, a.waitMs)));
            break;
        }
        default: break;
    }
    return act;
}

+ (NSInteger)startWithActions:(NSArray<ACAction *> *)actions
                 overallTimes:(NSInteger)times
                        error:(NSString **)err {
    if (![self originalAvailable]) { if (err) *err = @"原版连点器未同时注入"; return 1; }
    if (!sACRunningExec) {
        if (err) *err = @"尚未捕获原版执行器（请先打开原版悬浮面板，手动执行一次任意任务）";
        return 6;
    }

    __block NSInteger result = 0;
    __block NSString *errText = nil;
    void (^startBlock)(void) = ^{
        @try {
            // 决定交给原版的动作列表：
            //   1) 传入了我们的动作 → 转成原版「动作模型」
            //   2) 没传 → 直接用原版执行器里的「当前动作列表」（= 重跑原版当前配置）
            NSMutableArray *converted = [NSMutableArray array];
            for (ACAction *a in actions) {
                if (a.type == ACActionTypeTap || a.type == ACActionTypeDoubleTap ||
                    a.type == ACActionTypeLongPress || a.type == ACActionTypeSwipe ||
                    a.type == ACActionTypeWait) {
                    id oa = [self buildOriginalActionFrom:a];
                    if (oa) [converted addObject:oa];
                }
            }

            NSArray *finalActions = nil;
            NSString *source = @"";
            if (converted.count) {
                finalActions = converted;
                source = @"本插件动作";
            } else {
                @try {
                    NSArray *origList = [sACRunningExec valueForKey:@"当前动作列表"];
                    if ([origList isKindOfClass:[NSArray class]] && origList.count) {
                        finalActions = origList;
                        source = @"原版当前配置";
                    }
                } @catch (NSException *e) { (void)e; }
            }

            if (!finalActions.count) {
                errText = @"没有可执行的动作（先在原版面板配置动作，或在本插件添加动作）";
                result = 2;
                return;
            }

            ACLog(@"自动执行：把【%@】（%lu 个动作）交给原版执行器 %p，整体 %ld 次",
                  source, (unsigned long)finalActions.count, sACRunningExec, (long)times);

            // ★ 在原版真实实例上调用原版自己的执行方法 = 等价于手按播放
            void (*msgStart)(id, SEL, id, NSInteger) =
                (void (*)(id, SEL, id, NSInteger))objc_msgSend;
            msgStart(sACRunningExec,
                     NSSelectorFromString(@"开始执行动作列表:整体次数:"),
                     finalActions,
                     times);
            result = 0;
        } @catch (NSException *e) {
            errText = [NSString stringWithFormat:@"调用原版执行异常: %@（%@）", e.name, e.reason];
            result = 5;
        }
    };
    if ([NSThread isMainThread]) startBlock();
    else dispatch_sync(dispatch_get_main_queue(), startBlock);

    if (err) *err = errText;
    return result;
}

+ (void)stopExecution {
    id exec = sACRunningExec;
    if (!exec) return;
    void (^stopBlock)(void) = ^{
        @try {
            void (*msgStop)(id, SEL) = (void (*)(id, SEL))objc_msgSend;
            msgStop(exec, NSSelectorFromString(@"停止执行"));
        } @catch (NSException *e) { (void)e; }
    };
    if ([NSThread isMainThread]) stopBlock();
    else dispatch_sync(dispatch_get_main_queue(), stopBlock);
}

+ (BOOL)isRunning {
    id exec = sACRunningExec;
    if (!exec) return NO;
    @try {
        BOOL (*msgBool)(id, SEL) = (BOOL (*)(id, SEL))objc_msgSend;
        return msgBool(exec, NSSelectorFromString(@"正在执行"));
    } @catch (NSException *e) {
        return NO;
    }
}

+ (NSString *)diagnosticText {
    if (!gACOriginalDiag.length) {
        return @"（暂无诊断数据）\n\n步骤：1. 确认原版连点器也已注入；\n2. 打开原版的悬浮面板；\n3. 在原版里配置动作并手动执行一次；\n4. 回到这里查看。";
    }
    return [gACOriginalDiag copy];
}

@end
