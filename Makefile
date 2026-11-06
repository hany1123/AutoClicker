# LBB5AutoClicker —— 老贝贝连点器 5.0 功能复刻 + 随软件启动自动执行
# 编译：make package          生成 .deb
#       make package install  直接装到已越狱设备（需先 export THEOS_DEVICE_IP）

ARCHS = arm64
# 最低支持 iOS 13.0（与原版一致）；SDK 用当前 Xcode/Theos 自带的最新版
# 若本机恰好有 16.0 SDK，也可写成 iphone:clang:16.0:13.0
TARGET := iphone:clang:latest:13.0

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = LBB5AutoClicker

# 全部是普通 Objective-C：ACEntry.m 为 constructor 入口，系统方法挂钩走
# Objective-C runtime（method_setImplementation），不使用 Logos / CydiaSubstrate
LBB5AutoClicker_FILES = $(wildcard src/*.m)

LBB5AutoClicker_FRAMEWORKS = UIKit Foundation CoreGraphics QuartzCore AVFoundation Vision
LBB5AutoClicker_CFLAGS = -fobjc-arc \
                         -Wno-deprecated-declarations -Wno-unused-variable \
                         -Wno-unused-function -Wno-unused-const-variable \
                         -Wno-arc-performSelector-leaks

# A/B 变体：AC_VARIANT=nohooks 时完全不挂钩 UIApplication / AVPlayer，
# 用于定位宿主反作弊抓的是「系统方法 hook」还是「镜像 / 依赖 / 内容」。
ifeq ($(AC_VARIANT),nohooks)
LBB5AutoClicker_CFLAGS += -DAC_NO_SYSTEM_HOOKS=1
endif

# IOHIDEvent / mach_absolute_time 走 dlsym 与 libSystem，无需额外链接私有 framework
LBB5AutoClicker_LDFLAGS = -Wl,-undefined,dynamic_lookup

include $(THEOS_MAKE_PATH)/tweak.mk

after-install::
	install.exec "killall -9 SpringBoard || true"
