# Safari extension that opens twitch.tv links in the app (bundled into the IPA
# by inject_ipa.py --appex; not part of the jailbreak .deb).
TARGET := iphone:clang:latest:15.0
ARCHS = arm64

include $(THEOS)/makefiles/common.mk

APPEX_NAME = TwitchModsLinks
TwitchModsLinks_FILES = Handler.m
TwitchModsLinks_CFLAGS = -fobjc-arc
TwitchModsLinks_FRAMEWORKS = Foundation

include $(THEOS_MAKE_PATH)/appex.mk
