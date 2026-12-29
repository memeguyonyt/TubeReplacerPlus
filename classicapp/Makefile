TRC_DIR := $(dir $(abspath $(lastword $(MAKEFILE_LIST))))
TARGET := iphone:clang:9.3:3.1
ARCHS := armv6 armv7

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = TubeReplacerClassic

TubeReplacerClassic_FILES = legacy.m trlog.m subscripts.m ../googleapp/ios4polyfill.m classicdeviceauth.x \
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
	../common/tls/TRTLS.m \
	$(wildcard ../lib/mbedtls/library/*.c) \
	$(wildcard ../lib/cocoahttpserver/*.m)

# -I.. makes `common/...` and `base64/...` includes resolve like in the main tweak.
TubeReplacerClassic_CFLAGS = -fno-objc-arc -DTR_HAVE_TLS=1 -I../lib/mbedtls/include -DMBEDTLS_USER_CONFIG_FILE=\"common/tls/TRTLSConfig.h\" -I.. -I../googleapp/Translators -I../common -I../common/SABR -include $(TRC_DIR)../googleapp/ios4compat.h -include $(TRC_DIR)legacy.h -DTR_LEGACY_IOS3=1

TubeReplacerClassic_LOGOS_DEFAULT_GENERATOR = internal
TubeReplacerClassic_FRAMEWORKS = UIKit Foundation QuartzCore

include $(THEOS_MAKE_PATH)/tweak.mk
