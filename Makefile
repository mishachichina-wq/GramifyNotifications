ARCHS = armv7
TARGET := iphone:clang:10.3:9.0
INSTALL_TARGET_PROCESSES = Shutter
include $(THEOS)/makefiles/common.mk
TWEAK_NAME = GramifyNotifications
GramifyNotifications_FILES = Tweak.m
GramifyNotifications_CFLAGS = -fobjc-arc
GramifyNotifications_FRAMEWORKS = Foundation UIKit
include $(THEOS_MAKE_PATH)/tweak.mk
