# LBB5AutoClicker —— 老贝贝连点器 5.0 功能复刻 + 随软件启动自动执行
# 编译：make package          生成 .deb
#       make package install  直接装到已越狱设备（需先 export THEOS_DEVICE_IP）

ARCHS = arm64
# 最低支持 iOS 13.0（与原版一致）；SDK 用当前 Xcode/Theos 自带的最新版
# 若本机恰好有 16.0 SDK，也可写成 iphone:clang:16.0:13.0
TARGET := iphone:clang:latest:13.0

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = LBB5AutoClicker

# Tweak.xm 是 Logos 入口，其余 .m 是普通 Objective-C 实现
LBB5AutoClicker_FILES = src/Tweak.xm $(wildcard src/*.m)

LBB5AutoClicker_FRAMEWORKS = UIKit Foundation CoreGraphics QuartzCore AVFoundation Vision
# 注意：.xm 会被预处理成 Objective-C++(.mm) 编译，CFLAGS 不能加 -std=gnu11 这类纯 C 标准
LBB5AutoClicker_CFLAGS = -fobjc-arc \
                         -Wno-deprecated-declarations -Wno-unused-variable \
                         -Wno-unused-function -Wno-unused-const-variable \
                         -Wno-arc-performSelector-leaks

# IOHIDEvent / mach_absolute_time 走 dlsym 与 libSystem，无需额外链接私有 framework
LBB5AutoClicker_LDFLAGS = -Wl,-undefined,dynamic_lookup

include $(THEOS_MAKE_PATH)/tweak.mk

after-install::
	install.exec "killall -9 SpringBoard || true"
