ARCHS = arm64
TARGET := iphone:clang:latest:15.0
THEOS_PACKAGE_SCHEME = rootless

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = SCUMPlus

SCUMPlus_FILES = Tweak.x SCMSettings.m SCPlayback.m SCMStream.m SCMEqualizerPage.m SCPlayer.m SCPlayerView.m SCMWaveform.m SCMNativeTimeline.m SCMCoverPager.m SCMRoute.m
SCUMPlus_CFLAGS = -fobjc-arc
SCUMPlus_FRAMEWORKS = UIKit Foundation AVFoundation AudioToolbox CoreMedia MediaPlayer QuartzCore CoreGraphics
SCUMPlus_LIBRARIES = substrate

include $(THEOS_MAKE_PATH)/tweak.mk
