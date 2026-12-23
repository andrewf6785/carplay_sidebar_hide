# iPhone 11 is an arm64e device: CarPlay.app is an arm64e process and only loads arm64e tweaks.
export THEOS_PACKAGE_SCHEME = rootless
TARGET := iphone:clang:16.5:15.0
ARCHS = arm64e
INSTALL_TARGET_PROCESSES = CarPlay

ifneq ($(filter MINGW% MSYS% CYGWIN%,$(shell uname -s)),)
# This Theos install is missing TheosWin's Windows patches, so the settings are made here.
export _THEOS_PLATFORM := Windows
export _THEOS_OS := Windows
export _THEOS_PLATFORM_CALCULATED := 1
export _THEOS_PLATFORM_DPKG_DEB := $(CURDIR)/tools/dpkg-deb
# TheosWin's LLVM 19 can't build arm64e that iOS 16 accepts: its linker has no arm64e support and its
# compiler doesn't sign Objective-C class pointers, which crashes at load. LLVM 24 does both.
LLVM_ARM64E ?= $(HOME)/.theos-lld-arm64e
export TARGET_CC := $(LLVM_ARM64E)/llvm24/bin/clang.exe
export TARGET_LD := $(TARGET_CC)
# TheosWin's rsync stand-in copies layout/ to the wrong place; after-stage below does it instead.
THEOS_LAYOUT_DIR_NAME := layout-handled-by-after-stage
WINDOWS_LDFLAGS = -fuse-ld=lld -B$(LLVM_ARM64E)/bin
# Plain arrays instead of a newer constant kind that has not been verified on iOS 16.3.1.
WINDOWS_CFLAGS = -fno-objc-constant-literals
endif

include $(THEOS)/makefiles/common.mk

# VERBOSE=1 adds the detailed log. A load-only build exists to be read, so it is always verbose.
TWEAK_VERSION := $(shell sed -n 's/^Version: *\([0-9.]*\).*/\1/p' control)
LOG_CFLAGS = -DTWEAK_VERSION=$(TWEAK_VERSION) -DVERBOSE=$(or $(VERBOSE),$(LOAD_ONLY),0)

# One part runs in CarPlay, the other in SpringBoard (for CarBridge apps).
TWEAK_NAME = carplaysidebarhide carplaysidebarhidesb

carplaysidebarhide_FILES = Tweak.x
carplaysidebarhide_CFLAGS = -fobjc-arc $(WINDOWS_CFLAGS) $(LOG_CFLAGS) -DLOAD_ONLY=$(or $(LOAD_ONLY),0)
carplaysidebarhide_LDFLAGS = $(WINDOWS_LDFLAGS)
carplaysidebarhide_FRAMEWORKS = UIKit QuartzCore
# No %hook is used, so nothing has to link against CydiaSubstrate.
carplaysidebarhide_LOGOS_DEFAULT_GENERATOR = internal

carplaysidebarhidesb_FILES = SpringBoard.x
carplaysidebarhidesb_CFLAGS = -fobjc-arc $(WINDOWS_CFLAGS) $(LOG_CFLAGS)
carplaysidebarhidesb_LDFLAGS = $(WINDOWS_LDFLAGS)
carplaysidebarhidesb_FRAMEWORKS = UIKit QuartzCore
carplaysidebarhidesb_LOGOS_DEFAULT_GENERATOR = internal

include $(THEOS_MAKE_PATH)/tweak.mk

ifneq ($(WINDOWS_LDFLAGS),)
after-stage::
	$(ECHO_NOTHING)cp -R layout/. "$(THEOS_STAGING_DIR)/"$(ECHO_END)
endif
