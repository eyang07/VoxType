APP_NAME      := VoxType
BUNDLE_ID     := com.voxtype.app
IDENTITY      := VoxType Dev Signing
VERSION       := 2.0
BUILD_STAMP   := $(shell date +%Y%m%d.%H%M%S)
TARGET_ARCH   := $(shell uname -m)
DEPLOY_TARGET := 13.0

BUILD_DIR   := build
APP_OUT     := $(BUILD_DIR)/$(APP_NAME).app
EXECUTABLE  := $(APP_OUT)/Contents/MacOS/$(APP_NAME)
INSTALL_APP := /Applications/$(APP_NAME).app
SOURCES     := $(shell find VoxType -name '*.swift' -print | sort)
SDK         := $(shell xcrun --sdk macosx --show-sdk-path)

.PHONY: build install launch cert clean

# There is exactly ONE build path and ONE install location. Every build is
# signed with the same self-signed identity so macOS permission grants
# (Accessibility, Microphone) and the Keychain API key survive rebuilds.
build:
	rm -rf "$(APP_OUT)"
	mkdir -p "$(APP_OUT)/Contents/MacOS" "$(APP_OUT)/Contents/Resources"
	xcrun swiftc \
	    -sdk "$(SDK)" \
	    -target $(TARGET_ARCH)-apple-macos$(DEPLOY_TARGET) \
	    -O \
	    $(SOURCES) \
	    -o "$(EXECUTABLE)"
	cp VoxType/Resources/RecordStart.aiff "$(APP_OUT)/Contents/Resources/"
	cp VoxType/Resources/RecordStop.aiff "$(APP_OUT)/Contents/Resources/"
	sed -e 's/__VERSION__/$(VERSION)/g; s/__BUILD__/$(BUILD_STAMP)/g' \
	    VoxType/App/Info.plist > "$(APP_OUT)/Contents/Info.plist"
	printf 'APPL????' > "$(APP_OUT)/Contents/PkgInfo"
	codesign --force --options runtime --sign "$(IDENTITY)" \
	    --entitlements ./VoxType/App/VoxType.entitlements \
	    "$(APP_OUT)"
	codesign --verify --strict "$(APP_OUT)"
	@echo "Built $(APP_OUT) ($(VERSION) build $(BUILD_STAMP))"

# Kill any running copy, install atomically to /Applications, relaunch.
install: build
	-pkill -x "$(APP_NAME)" 2>/dev/null || true
	sleep 0.5
	rm -rf "$(INSTALL_APP)"
	ditto "$(APP_OUT)" "$(INSTALL_APP)"
	open "$(INSTALL_APP)"
	@echo "Installed and launched $(INSTALL_APP)"

launch: install

# One-time: create the self-signed signing certificate.
cert:
	./scripts/setup-signing.sh

clean:
	rm -rf "$(BUILD_DIR)"
