//
//  ACAction.m
//
#import "ACAction.h"

@interface ACAction ()
- (NSDictionary *)toDictionaryVisited:(NSMutableSet *)visited;
+ (NSArray<NSDictionary *> *)dictionariesFromActions:(NSArray<ACAction *> *)actions
                                            visited:(NSMutableSet *)visited;
@end

@implementation ACAction

- (instancetype)init {
    if (self = [super init]) {
        _type = ACActionTypeTap;
        _note = @"";
        _repeatCount = 1;
        _hasCoordinate = NO;
        _perActionWaitMs = 100;
        _timeoutMs = 0;            // 0 = 跟随设置里的全局超时
        _tapHoldMs = 60;
        _longPressMs = 1000;
        _doubleTapHoldMs = 60;
        _doubleTapGapMs = 120;
        _swipeSteps = 20;
        _swipeDurationMs = 300;
        _waitMs = 500;
        _similarity = 0.75;
        _playbackSpeed = 1.0;
        _stopScope = 1;
        _points = [NSMutableArray array];
        _tracks = [NSMutableArray array];
        _regions = [NSMutableArray array];
        _imageBase64 = [NSMutableArray array];
        _colorPoints = [NSMutableArray array];
        _colorValues = [NSMutableArray array];
        _texts = [NSMutableArray array];
        _successActions = [NSMutableArray array];
        _recordEvents = [NSMutableArray array];
    }
    return self;
}

+ (instancetype)actionWithDictionary:(NSDictionary *)dict {
    if (![dict isKindOfClass:[NSDictionary class]]) return nil;
    ACAction *a = [[ACAction alloc] init];

    a.type = ACActionTypeFromName(ACStr(dict, @"类型", @"type", @"点击"));
    a.note = ACStr(dict, @"备注", @"note", @"");
    a.repeatCount       = (NSInteger)ACNum(dict, @"执行次数", @"repeatCount", 1);
    a.perActionWaitMs   = (NSInteger)ACNum(dict, @"每次动作等待时间", @"perActionWaitMs", 100);
    a.timeoutMs         = (NSInteger)ACNum(dict, @"等待超时", @"timeoutMs", 0);
    if (a.timeoutMs < 0) a.timeoutMs = 0;
    a.x = (CGFloat)ACNum(dict, @"坐标X", @"x", 0);
    a.y = (CGFloat)ACNum(dict, @"坐标Y", @"y", 0);
    a.hasCoordinate = (dict[@"坐标X"] != nil || dict[@"x"] != nil ||
                       dict[@"坐标点列表"] != nil || dict[@"points"] != nil);
    a.tapHoldMs       = (NSInteger)ACNum(dict, @"点击按下时长", @"tapHoldMs", 60);
    a.longPressMs     = (NSInteger)ACNum(dict, @"长按按下时长", @"longPressMs", 1000);
    a.doubleTapHoldMs = (NSInteger)ACNum(dict, @"双击按下时长", @"doubleTapHoldMs", 60);
    a.doubleTapGapMs  = (NSInteger)ACNum(dict, @"双击间隔时长", @"doubleTapGapMs", 120);

    CGFloat sx = (CGFloat)ACNum(dict, @"滑动起点X", @"sx", 0);
    CGFloat sy = (CGFloat)ACNum(dict, @"滑动起点Y", @"sy", 0);
    CGFloat ex = (CGFloat)ACNum(dict, @"滑动终点X", @"ex", 0);
    CGFloat ey = (CGFloat)ACNum(dict, @"滑动终点Y", @"ey", 0);
    a.swipeStart = CGPointMake(sx, sy);
    a.swipeEnd   = CGPointMake(ex, ey);
    a.swipeSteps      = (NSInteger)ACNum(dict, @"滑动步数", @"swipeSteps", 20);
    a.swipeDurationMs = (NSInteger)ACNum(dict, @"滑动时间", @"swipeDurationMs", 300);

    for (id p in ACArr(dict, @"坐标点列表", @"points")) [a.points addObject:[NSValue valueWithCGPoint:ACPointFrom(p)]];
    for (id t in ACArr(dict, @"滑动轨迹列表", @"tracks")) {
        if (![t isKindOfClass:[NSArray class]]) continue;
        NSMutableArray *line = [NSMutableArray array];
        for (id p in (NSArray *)t) [line addObject:[NSValue valueWithCGPoint:ACPointFrom(p)]];
        [a.tracks addObject:line];
    }
    for (id r in ACArr(dict, @"识别区域列表", @"regions")) [a.regions addObject:[NSValue valueWithCGRect:ACRectFrom(r)]];
    for (id s in ACArr(dict, @"识别图像数据列表", @"images")) [a.imageBase64 addObject:[s description]];
    for (id p in ACArr(dict, @"识色坐标列表", @"colorPoints")) [a.colorPoints addObject:[NSValue valueWithCGPoint:ACPointFrom(p)]];
    for (id c in ACArr(dict, @"识色颜色值列表", @"colors")) [a.colorValues addObject:@([c unsignedIntValue])];
    for (id t in ACArr(dict, @"识别文本列表", @"texts")) [a.texts addObject:[t description]];
    a.successActions = [[ACAction actionsFromArray:ACArr(dict, @"识别成功动作列表", @"successActions")] mutableCopy];

    a.preciseText          = ACBool(dict, @"识字精确模式", @"preciseText", NO);
    a.clickTargetOnSuccess = ACBool(dict, @"识别成功后点击目标", @"clickTargetOnSuccess", YES);
    a.waitMs        = (NSInteger)ACNum(dict, @"等待时间", @"waitMs", 500);
    a.similarity    = ACNum(dict, @"匹配相似度", @"similarity", 0.75);
    // 识字动作里相似度 = 最低识别置信度。与编辑器/执行层口径统一：0.05~0.50，
    // 旧脚本里的 0.80 会封顶到 0.50（默认仍是 0.30）。
    if (a.type == ACActionTypeFindText) a.similarity = MIN(MAX(a.similarity, 0.05), 0.50);
    a.playbackSpeed = ACNum(dict, @"录制回放倍数", @"playbackSpeed", 1.0);
    a.stopScope = (NSInteger)ACNum(dict, @"停止范围", @"stopScope", 1);
    for (id e in ACArr(dict, @"录制事件列表", @"recordEvents")) {
        if ([e isKindOfClass:[NSDictionary class]]) [a.recordEvents addObject:e];
    }
    return a;
}

- (NSDictionary *)toDictionary {
    return [self toDictionaryVisited:[NSMutableSet set]];
}

// 带 visited 的序列化：子动作可以嵌套 20 层，若脚本里出现循环引用必须截断，
// 否则保存配置时无限递归直接栈溢出（原版对应「转为字典已访问:」）。
- (NSDictionary *)toDictionaryVisited:(NSMutableSet *)visited {
    NSValue *me = [NSValue valueWithPointer:(__bridge const void *)self];
    if ([visited containsObject:me]) {
        return @{@"type": @"tap", @"note": @"（循环引用已截断）"};
    }
    [visited addObject:me];
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    d[@"类型"] = ACActionTypeName(self.type);
    d[@"备注"] = self.note ?: @"";
    d[@"执行次数"] = @(self.repeatCount);
    d[@"每次动作等待时间"] = @(self.perActionWaitMs);
    d[@"等待超时"] = @(self.timeoutMs);
    d[@"timeoutMs"] = @(self.timeoutMs);
    d[@"坐标X"] = @(self.x);                 d[@"坐标Y"] = @(self.y);
    d[@"点击按下时长"] = @(self.tapHoldMs);
    d[@"长按按下时长"] = @(self.longPressMs);
    d[@"双击按下时长"] = @(self.doubleTapHoldMs);
    d[@"双击间隔时长"] = @(self.doubleTapGapMs);
    d[@"滑动起点X"] = @(self.swipeStart.x);  d[@"滑动起点Y"] = @(self.swipeStart.y);
    d[@"滑动终点X"] = @(self.swipeEnd.x);    d[@"滑动终点Y"] = @(self.swipeEnd.y);
    d[@"滑动步数"] = @(self.swipeSteps);      d[@"滑动时间"] = @(self.swipeDurationMs);

    NSMutableArray *pts = [NSMutableArray array];
    for (NSValue *v in self.points) [pts addObject:ACDictFromPoint(v.CGPointValue)];
    d[@"坐标点列表"] = pts;
    NSMutableArray *trs = [NSMutableArray array];
    for (NSArray *line in self.tracks) {
        NSMutableArray *l = [NSMutableArray array];
        for (NSValue *v in line) [l addObject:ACDictFromPoint(v.CGPointValue)];
        [trs addObject:l];
    }
    d[@"滑动轨迹列表"] = trs;

    NSMutableArray *regs = [NSMutableArray array];
    for (NSValue *v in self.regions) {
        CGRect r = v.CGRectValue;
        [regs addObject:@{@"x":@(r.origin.x), @"y":@(r.origin.y), @"w":@(r.size.width), @"h":@(r.size.height)}];
    }
    d[@"识别区域列表"] = regs;
    d[@"识别图像数据列表"] = self.imageBase64 ?: @[];
    NSMutableArray *cps = [NSMutableArray array];
    for (NSValue *v in self.colorPoints) [cps addObject:ACDictFromPoint(v.CGPointValue)];
    d[@"识色坐标列表"] = cps;
    d[@"识色颜色值列表"] = self.colorValues ?: @[];
    d[@"识别文本列表"] = self.texts ?: @[];
    NSArray *subDicts = [ACAction dictionariesFromActions:self.successActions visited:visited];
    d[@"识别成功动作列表"] = subDicts;
    d[@"successActions"] = subDicts;   // 原版导出的就是英文 key，两个都写保证双向兼容
    d[@"识别成功后点击目标"] = @(self.clickTargetOnSuccess);
    d[@"识字精确模式"] = @(self.preciseText);
    d[@"等待时间"] = @(self.waitMs);
    d[@"匹配相似度"] = @(self.similarity);
    d[@"录制回放倍数"] = @(self.playbackSpeed);
    d[@"录制事件列表"] = self.recordEvents ?: @[];
    d[@"停止范围"] = @(self.stopScope);
    d[@"stopScope"] = @(self.stopScope);
    [visited removeObject:me];
    return d;
}

+ (NSArray<ACAction *> *)actionsFromArray:(NSArray *)array {
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *d in array) {
        ACAction *a = [ACAction actionWithDictionary:d];
        if (a) [out addObject:a];
    }
    return out;
}
+ (NSArray<NSDictionary *> *)dictionariesFromActions:(NSArray<ACAction *> *)actions {
    return [self dictionariesFromActions:actions visited:[NSMutableSet set]];
}
+ (NSArray<NSDictionary *> *)dictionariesFromActions:(NSArray<ACAction *> *)actions
                                             visited:(NSMutableSet *)visited {
    NSMutableArray *out = [NSMutableArray array];
    for (ACAction *a in actions) [out addObject:[a toDictionaryVisited:visited]];
    return out;
}

- (BOOL)isValid {
    switch (self.type) {
        case ACActionTypeTap:
        case ACActionTypeDoubleTap:
        case ACActionTypeLongPress:
            if (self.points.count > 0 || self.hasCoordinate) return YES;
            return (self.x > 0 || self.y > 0);
        case ACActionTypeSwipe:
            if (self.tracks.count > 0) return YES;
            return (self.swipeStart.x > 0 || self.swipeStart.y > 0) &&
                   (self.swipeEnd.x > 0 || self.swipeEnd.y > 0);
        case ACActionTypeWait:       return self.waitMs >= 0;
        case ACActionTypeFindImage:  return self.imageBase64.count > 0;
        case ACActionTypeFindColor:  return self.colorPoints.count > 0 && self.colorValues.count > 0;
        case ACActionTypeFindText:   return self.texts.count > 0;
        case ACActionTypeRecord:     return self.recordEvents.count > 0;
        case ACActionTypeStop:       return YES;   // 停止动作无条件有效
    }
    return NO;
}

- (NSString *)summary {
    NSString *head = self.note.length ? self.note : ACActionTypeName(self.type);
    if (self.successActions.count) {
        head = [NSString stringWithFormat:@"%@ [+%lu]", head,
                (unsigned long)self.successActions.count];
    }
    // 只在动作自己设了超时才显示，避免每行都拖一串字
    if (self.timeoutMs > 0) {
        head = [NSString stringWithFormat:@"%@·超时%.1fs", head, self.timeoutMs / 1000.0];
    }
    switch (self.type) {
        case ACActionTypeTap: case ACActionTypeDoubleTap: case ACActionTypeLongPress:
            return [NSString stringWithFormat:@"%@  (%.0f, %.0f) ×%ld", head, self.x, self.y, (long)self.repeatCount];
        case ACActionTypeSwipe:
            return [NSString stringWithFormat:@"%@  (%.0f,%.0f)→(%.0f,%.0f) %ld步", head,
                    self.swipeStart.x, self.swipeStart.y, self.swipeEnd.x, self.swipeEnd.y, (long)self.swipeSteps];
        case ACActionTypeWait:
            return [NSString stringWithFormat:@"%@  %ld 毫秒", head, (long)self.waitMs];
        case ACActionTypeFindImage:
            return [NSString stringWithFormat:@"%@  %lu 张图 / 相似度 %.2f", head, (unsigned long)self.imageBase64.count, self.similarity];
        case ACActionTypeFindColor:
            return [NSString stringWithFormat:@"%@  %lu 个色点", head, (unsigned long)self.colorPoints.count];
        case ACActionTypeFindText:
            return [NSString stringWithFormat:@"%@  %@%@", head,
                    [self.texts componentsJoinedByString:@"/"],
                    self.imageBase64.count
                        ? [NSString stringWithFormat:@" [图案%lu张·不走OCR]",
                           (unsigned long)self.imageBase64.count] : @""];
        case ACActionTypeRecord:
            return [NSString stringWithFormat:@"%@  %lu 事件 / %.2f 倍速", head, (unsigned long)self.recordEvents.count, self.playbackSpeed];
        case ACActionTypeStop:
            return [NSString stringWithFormat:@"%@  %@", head,
                    self.stopScope == 0 ? @"只结束本轮 / 下一轮继续" : @"结束整个脚本"];
    }
    return head;
}

@end
