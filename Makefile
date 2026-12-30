TARGET = iphone:clang:16.5:16.5
ARCHS = arm64e
FINALPACKAGE = 1

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = VitreuxPopupGlass
VitreuxPopupGlass_FILES = VitreuxPopupGlass.m
VitreuxPopupGlass_CFLAGS = -fno-objc-arc -fno-stack-protector -Wno-deprecated-declarations -Os
VitreuxPopupGlass_LDFLAGS = -install_name @loader_path/.jbroot/Library/MobileSubstrate/DynamicLibraries/VitreuxPopupGlass.dylib -dead_strip -Wl,-no_data_const

include $(THEOS)/makefiles/tweak.mk
