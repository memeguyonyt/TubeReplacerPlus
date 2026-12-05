TARGET := iphone:clang:latest:5.0
ARCHS := armv7 arm64

include $(THEOS)/makefiles/common.mk

TOOL_NAME = trc-ats
trc-ats_FILES = main.m
trc-ats_CFLAGS = -fno-objc-arc
trc-ats_FRAMEWORKS = Foundation
trc-ats_INSTALL_PATH = /usr/bin

include $(THEOS_MAKE_PATH)/tool.mk
