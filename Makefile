ARCHS = armv7 arm64
TARGET = iphone:clang:10.3:9.0
INSTALL_TARGET_PROCESSES = Shutter SpringBoard
include $(THEOS)/makefiles/common.mk
TWEAK_NAME = GramifyNotifications GramifyBridge
GramifyNotifications_ARCHS = armv7
GramifyNotifications_FILES = Tweak.m
GramifyNotifications_CFLAGS = -fobjc-arc
GramifyNotifications_FRAMEWORKS = Foundation UIKit CoreFoundation CFNetwork
GramifyBridge_ARCHS = arm64
GramifyBridge_FILES = Bridge.m
GramifyBridge_CFLAGS = -fobjc-arc
GramifyBridge_FRAMEWORKS = Foundation
TOOL_NAME = gramifyd
gramifyd_ARCHS = armv7
gramifyd_FILES = Daemon.c
gramifyd_INSTALL_PATH = /usr/bin
include $(THEOS_MAKE_PATH)/tweak.mk
include $(THEOS_MAKE_PATH)/tool.mk
