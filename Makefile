ifeq ($(SIDELOADED),1)
MODULES = jailed
endif

PACKAGE_VERSION = 0.1.42
ifdef APP_VERSION
  PACKAGE_VERSION := $(APP_VERSION)-$(PACKAGE_VERSION)
endif

TARGET := iphone:clang:latest:13.0
INSTALL_TARGET_PROCESSES = Twitch

ARCHS = arm64

ADDITIONAL_CFLAGS = -Wno-module-import-in-extern-c

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = TwitchAdBlock

# Sorted by file name, whatever folder they're in: hooks on the same method are
# installed in this order, so moving a file must not change it.
SRC_DIRS = src/ads src/chat src/video src/settings src/core
by_name = $(foreach f,$(sort $(notdir $(wildcard $(SRC_DIRS:%=%/$(1))))),$(wildcard $(SRC_DIRS:%=%/$(f))))
$(TWEAK_NAME)_FILES = $(filter-out %/Sideloaded.x, $(call by_name,*.x)) $(call by_name,*.*m) fishhook/fishhook.c
$(TWEAK_NAME)_CFLAGS = -fobjc-arc -Iinclude -iquote. $(SRC_DIRS:%=-iquote%) -DPACKAGE_VERSION=@\"$(PACKAGE_VERSION)\"
$(TWEAK_NAME)_LDFLAGS = -Wl,-undefined,dynamic_lookup
$(TWEAK_NAME)_LOGOS_DEFAULT_GENERATOR = internal
ifeq ($(SIDELOADED),1)
  $(TWEAK_NAME)_FILES += src/core/Sideloaded.x
  CODESIGN_IPA = 0
endif

include $(THEOS_MAKE_PATH)/tweak.mk

# TWABHookList.h: every %hook class/method and the GQL operations the code
# relies on, checked against the running Twitch (TWABCompat.m).
before-all::
	@python3 tools/gen_strings.py
	@python3 tools/gen_hooklist.py $($(TWEAK_NAME)_FILES)
