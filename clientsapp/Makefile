TARGET := iphone:clang:latest:5.0
ARCHS := armv7 arm64

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = TubeReplacerClients

TubeReplacerClients_FILES = trc_util.m trc_it.m trc_gdata.m trc_v3.m trc_video.m trc_proto.m trc_auth.m trc_newtube.m trc_ptauth.m trc_mytube.m \
	../googleapp/Translators/TRRequestBuilder.m \
	../googleapp/Translators/TRJSONUtils.m \
	../common/YoutubeClientType.m \
	../common/Protobuf.m \
	../common/SABR/TRMuxer.m \
	../common/tls/TRTLS.m \
	$(wildcard ../lib/mbedtls/library/*.c) \
	$(shell find ../lib/cocoahttpserver -type f -name '*.m') \
	../base64/NSData+Base64.m \
	../base64/NSString+Base64.m

# -I.. makes `common/...` and `lib/...` includes resolve like in the main tweak.
TubeReplacerClients_CFLAGS = -fno-objc-arc -DTR_HAVE_TLS=1 -I../lib/mbedtls/include -DMBEDTLS_USER_CONFIG_FILE=\"common/tls/TRTLSConfig.h\" -I.. -I../googleapp/Translators -I../common -I../lib/cocoahttpserver
TubeReplacerClients_FRAMEWORKS = UIKit Foundation

include $(THEOS_MAKE_PATH)/tweak.mk
