TARGET := iphone:clang:16.5:15.0
THEOS_PACKAGE_SCHEME := roothide
FINALPACKAGE = 1
ARCHS = arm64e

TWEAK_NAME = LockSeconds
LockSeconds_FILES = Tweak.m
LockSeconds_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-function -Wno-unused-variable -Wno-objc-method-access -Wno-incompatible-pointer-types
LockSeconds_FRAMEWORKS = UIKit Foundation
LockSeconds_LDFLAGS = -Wl,-undefined,dynamic_lookup

include $(THEOS)/makefiles/common.mk
include $(THEOS_MAKE_PATH)/tweak.mk
