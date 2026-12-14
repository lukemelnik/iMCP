SHELL := /bin/bash
DERIVED := .build/DerivedData
APP := $(DERIVED)/Build/Products/Release/iMCP.app
INSTALLED := /Applications/iMCP.app
LSREGISTER := /System/Library/Frameworks/CoreServices.framework/Versions/Current/Frameworks/LaunchServices.framework/Versions/Current/Support/lsregister

# Signs with the owner's team instead of the upstream team. WeatherKit needs a provisioning profile,
# so the Release build uses the Debug entitlements, which are the same without WeatherKit.
# The Home helper is not built (it needs a profile too).
SIGNING := DEVELOPMENT_TEAM=YZ342Q7QF3 CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="Apple Development" \
	CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO CODE_SIGN_ENTITLEMENTS=App/App.Debug.entitlements EMBED_HOME_HELPER=NO

.PHONY: build install run update test

build:
	set -o pipefail; xcodebuild -project iMCP.xcodeproj -scheme iMCP -configuration Release -destination 'platform=macOS' \
		-derivedDataPath $(DERIVED) $(SIGNING) build | xcbeautify

# One copy in /Applications, so MCP client configs keep pointing at the same imcp-server path.
install: build
	-pkill -x iMCP
	rm -rf $(INSTALLED)
	ditto $(APP) $(INSTALLED)
	-$(LSREGISTER) -u "$(CURDIR)/$(APP)"
	$(LSREGISTER) -f $(INSTALLED)

# LaunchServices can refuse a launch for a moment after the app is replaced (error -600).
run: install
	open $(INSTALLED) || { sleep 2; open $(INSTALLED); }

# Brings this Mac to the latest pushed version.
update:
	git pull --ff-only
	$(MAKE) run

# The test runner can't load a bundle from an external volume, so tests build on the internal disk.
test:
	set -o pipefail; xcodebuild -project iMCP.xcodeproj -scheme imcp-serverTests -destination 'platform=macOS' \
		-derivedDataPath $(HOME)/Library/Caches/iMCP-tests CODE_SIGNING_ALLOWED=NO EMBED_HOME_HELPER=NO test | xcbeautify
