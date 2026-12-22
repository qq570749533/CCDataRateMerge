TARGET = iphone:clang:16.5:15.0
ARCHS = arm64e
INSTALL_TARGET_PROCESSES = SpringBoard Preferences

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = CCDataRateMerge
CCDataRateMerge_FILES = Tweak.x
CCDataRateMerge_FRAMEWORKS = UIKit Foundation
CCDataRateMerge_CFLAGS = -fobjc-arc -Wno-unused-variable -Wno-unused-value -Wno-deprecated-declarations -Wno-nullability-completeness -Wno-unused-function -Wno-incompatible-pointer-types
CCDataRateMerge_LDFLAGS = -install_name @loader_path/.jbroot/Library/MobileSubstrate/DynamicLibraries/CCDataRateMerge.dylib -dead_strip

include $(THEOS_MAKE_PATH)/tweak.mk

# rootless 口径：control 架构字段固定 iphoneos-arm64e
before-package::
	@if [ -f "$(THEOS_STAGING_DIR)/DEBIAN/control" ]; then \
		sed -i.bak 's/^Architecture:.*/Architecture: iphoneos-arm64e/' "$(THEOS_STAGING_DIR)/DEBIAN/control"; \
		rm -f "$(THEOS_STAGING_DIR)/DEBIAN/control.bak"; \
	fi

after-install::
	install.exec "killall -9 SpringBoard Preferences 2>/dev/null || true"
