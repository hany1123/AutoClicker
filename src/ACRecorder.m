//
//  ACRecorder.m
//
#import "ACRecorder.h"
#import "HIDTouch.h"

@interface ACRecorder () {
    NSTimeInterval _startTime;
    BOOL _stopRequested;
}
@property (nonatomic, assign, readwrite) BOOL recording;
@property (nonatomic, assign, readwrite) BOOL playing;
@end

@implementation ACRecorder

+ (instancetype)shared {
    static ACRecorder *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[ACRecorder alloc] init]; });
    return s;
}

- (instancetype)init {
    if (self = [super init]) {
        _events = [NSMutableArray array];
        _recording = NO; _playing = NO; _stopRequested = NO;
    }
    return self;
}

- (void)startRecording {
    [self clear];
    _recording = YES;
    _startTime = [[NSProcessInfo processInfo] systemUptime];
    ACLog(@"开始录制");
}

- (void)stopRecording {
    _recording = NO;
    ACLog(@"停止录制，共 %lu 个事件", (unsigned long)_events.count);
}

- (void)clear { [_events removeAllObjects]; }

- (void)handleEvent:(UIEvent *)event {
    if (!_recording) return;
    NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
    for (UITouch *t in event.allTouches ?: [NSSet set]) {
        if (self.excludeWindow && t.window == self.excludeWindow) continue;
        UITouchPhase ph = t.phase;
        if (ph != UITouchPhaseBegan && ph != UITouchPhaseMoved && ph != UITouchPhaseEnded &&
            ph != UITouchPhaseCancelled && ph != UITouchPhaseStationary) continue;
        CGPoint p = [t locationInView:nil];
        NSUInteger tid = (NSUInteger)(__bridge void *)t;
        [_events addObject:@{@"t": @(now - _startTime),
                             @"phase": @(ph),
                             @"x": @(p.x), @"y": @(p.y),
                             @"id": @(tid)}];
    }
}

- (void)playEvents:(NSArray<NSDictionary *> *)events speed:(double)speed
        completion:(void (^)(void))completion {
    if (!events.count) { if (completion) completion(); return; }
    _stopRequested = NO;
    _playing = YES;
    double sp = speed > 0 ? speed : 1.0;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableDictionary<NSNumber *, NSNumber *> *idMap = [NSMutableDictionary dictionary];
        NSUInteger nextID = 100;
        NSTimeInterval t0 = [[NSProcessInfo processInfo] systemUptime];
        double base = [events.firstObject[@"t"] doubleValue];

        for (NSDictionary *e in events) {
            if (self->_stopRequested) break;
            double target = ([e[@"t"] doubleValue] - base) / sp;
            double elapsed = [[NSProcessInfo processInfo] systemUptime] - t0;
            if (target > elapsed) usleep((useconds_t)((target - elapsed) * 1000000));

            NSNumber *src = e[@"id"] ?: @0;
            NSNumber *mapped = idMap[src];
            if (!mapped) { mapped = @(nextID++); idMap[src] = mapped; }
            CGPoint p = CGPointMake([e[@"x"] doubleValue], [e[@"y"] doubleValue]);
            int ph = [e[@"phase"] intValue];
            ACTouchPhase phase = (ph == UITouchPhaseBegan || ph == UITouchPhaseStationary) ? ACTouchPhaseBegan
                               : (ph == UITouchPhaseMoved) ? ACTouchPhaseMoved : ACTouchPhaseEnded;
            [[HIDTouch shared] sendPhase:phase point:p touchID:[mapped unsignedIntegerValue]];
            if (phase == ACTouchPhaseEnded) [idMap removeObjectForKey:src];
        }
        self->_playing = NO;
        [[NSNotificationCenter defaultCenter] postNotificationName:kACNotifyRecordFinish object:nil];
        if (completion) completion();
    });
}

- (void)stopPlayback { _stopRequested = YES; }

@end
