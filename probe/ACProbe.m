//
//  ACProbe.m —— A/B 空探针
//
//  目的：判断宿主反作弊是「只抓 Substrate / 系统方法 hook」
//        还是「抓任何被 dyld 加载的外部 dylib」。
//
//  这个探针故意做到最干净：
//    · 只有一个 constructor，进来只打一条 NSLog
//    · 不创建 UI / UIWindow，不 hook 任何方法
//    · 不读写 NSUserDefaults，不 dlsym 私有符号，不碰 IOHIDEvent
//    · 依赖只有 Foundation / libobjc / libSystem
//  也就是和 libluna.dylib 同级别的「普通外部 dylib」。
//
//  巨魔注入工具里显示「已注入」即代表它已被 dyld 加载；
//  它本身不会在屏幕上产生任何可见界面。
//
#import <Foundation/Foundation.h>

__attribute__((constructor))
static void ACProbeInit(void) {
    @autoreleasepool {
        NSLog(@"[ACProbe] dyld loaded, bundle=%@",
              [[NSBundle mainBundle] bundleIdentifier]);
    }
}
