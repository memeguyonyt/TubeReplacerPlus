TRC_DIR := $(dir $(abspath $(lastword $(MAKEFILE_LIST))))
TARGET := iphone:clang:latest:4.3
ARCHS := armv7 arm64

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = TubeReplacerClassic

TubeReplacerClassic_FILES = trlog.m subscripts.m ../googleapp/ios4polyfill.m classicdeviceauth.x \
	classic.x \
	classicsignin.x \
	classicauth.m \
	../common/challengesolver/TRChallengeSolverPolyfillProtocol.m \
	../googleapp/Translators/TRRequestBuilder.m \
	../googleapp/Translators/TRJSONUtils.m \
	../common/YoutubeClientType.m \
	../common/Protobuf.m \
	../base64/NSData+Base64.m \
	../base64/NSString+Base64.m \
	../common/SABR/TRMuxer.m \
	$(wildcard ../lib/cocoahttpserver/*.m)

# -I.. makes `common/...` and `base64/...` includes resolve like in the main tweak.
TubeReplacerClassic_CFLAGS = -fno-objc-arc -I.. -I../googleapp/Translators -I../common -I../common/SABR -include $(TRC_DIR)../googleapp/ios4compat.h

TubeReplacerClassic_FRAMEWORKS = UIKit Foundation QuartzCore

include $(THEOS_MAKE_PATH)/tweak.mk
