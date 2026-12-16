PROJECT = RemoteDesktop.xcodeproj
DERIVED = build/DerivedData
# First reachable physical iPhone. Override with: make ios DEVICE=<udid>
DEVICE ?= $(shell xcrun devicectl list devices 2>/dev/null | grep -E '[[:space:]](available|connected)[[:space:]].*iPhone.*physical' | grep -oE '[0-9A-F]{8}-([0-9A-F]{16}|[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12})' | head -1)
IOS_APP = $(DERIVED)/Build/Products/Release-iphoneos/RemoteDesktop.app

.PHONY: gen test host ios ios-sim cli clean

gen:
	xcodegen generate --quiet

test:
	cd Packages/RDKit && swift test

cli:
	cd Packages/RDKit && swift build -c release --product rdcli && mkdir -p ../../build && cp .build/release/rdcli ../../build/rdcli

host: gen
	xcodebuild -project $(PROJECT) -scheme RemoteDesktopHost -configuration Release -derivedDataPath $(DERIVED) -allowProvisioningUpdates build -quiet
	pkill -x RemoteDesktopHost || true
	rm -rf /Applications/RemoteDesktopHost.app
	cp -R $(DERIVED)/Build/Products/Release/RemoteDesktopHost.app /Applications/
	open /Applications/RemoteDesktopHost.app

ios-sim: gen
	xcodebuild -project $(PROJECT) -scheme RemoteDesktop -destination 'generic/platform=iOS Simulator' -derivedDataPath $(DERIVED) CODE_SIGNING_ALLOWED=NO build -quiet

ios: gen
	@test -n "$(DEVICE)" || { echo "No reachable iPhone found. Unlock it and connect it, or pass DEVICE=<udid>."; exit 1; }
	xcodebuild -project $(PROJECT) -scheme RemoteDesktop -configuration Release -destination 'generic/platform=iOS' -derivedDataPath $(DERIVED) -allowProvisioningUpdates build -quiet
	xcrun devicectl device install app --device $(DEVICE) $(IOS_APP)
	xcrun devicectl device process launch --device $(DEVICE) "$$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' $(IOS_APP)/Info.plist)" || true

clean:
	rm -rf build
