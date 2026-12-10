PROJECT = RemoteDesktop.xcodeproj
DERIVED = build/DerivedData
DEVICE ?= $(shell xcrun devicectl list devices 2>/dev/null | grep -i iphone | grep -oE '[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}' | head -1)

.PHONY: gen test host host-run ios ios-sim cli clean

gen:
	xcodegen generate --quiet

test:
	cd Packages/RDKit && swift test

cli:
	cd Packages/RDKit && swift build -c release --product rdcli && cp .build/release/rdcli ../../build/rdcli

host: gen
	xcodebuild -project $(PROJECT) -scheme RemoteDesktopHost -configuration Release -derivedDataPath $(DERIVED) -allowProvisioningUpdates build -quiet
	pkill -x RemoteDesktopHost || true
	rm -rf /Applications/RemoteDesktopHost.app
	cp -R $(DERIVED)/Build/Products/Release/RemoteDesktopHost.app /Applications/
	open /Applications/RemoteDesktopHost.app

ios-sim: gen
	xcodebuild -project $(PROJECT) -scheme RemoteDesktop -destination 'generic/platform=iOS Simulator' -derivedDataPath $(DERIVED) CODE_SIGNING_ALLOWED=NO build -quiet

ios: gen
	xcodebuild -project $(PROJECT) -scheme RemoteDesktop -configuration Release -destination 'generic/platform=iOS' -derivedDataPath $(DERIVED) -allowProvisioningUpdates build -quiet
	xcrun devicectl device install app --device $(DEVICE) $(DERIVED)/Build/Products/Release-iphoneos/RemoteDesktop.app
	xcrun devicectl device process launch --device $(DEVICE) com.thinkoff.remotedesktop || true

clean:
	rm -rf build
