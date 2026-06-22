BUNDLE   = VoiceBar.app
BINARY   = $(BUNDLE)/Contents/MacOS/VoiceBar
SOURCE   = VoiceBar.swift
FRAMEWORKS = -framework Cocoa -framework Carbon

.PHONY: build sign clean reload install

build: $(BINARY) sign

$(BINARY): $(SOURCE) $(BUNDLE)/Contents/Info.plist
	swiftc $(SOURCE) -o $(BINARY) $(FRAMEWORKS)

sign:
	codesign --deep --force --sign "VoiceBar Signing" $(BUNDLE)

clean:
	rm -f $(BINARY)

reload:
	launchctl unload ~/Library/LaunchAgents/com.voicebar.app.plist 2>/dev/null || true
	launchctl load  ~/Library/LaunchAgents/com.voicebar.app.plist
	@echo "Reloaded. PID: $$(launchctl list | grep voicebar | awk '{print $$1}')"

install:
	@ABSPATH="$$(cd "$(BUNDLE)/Contents/MacOS" && pwd)/VoiceBar"; \
	 sed "s|VOICEBAR_PATH|$$ABSPATH|g" com.voicebar.app.plist \
	   > ~/Library/LaunchAgents/com.voicebar.app.plist; \
	 echo "Installed plist pointing to $$ABSPATH"
	launchctl unload ~/Library/LaunchAgents/com.voicebar.app.plist 2>/dev/null || true
	launchctl load  ~/Library/LaunchAgents/com.voicebar.app.plist
	@echo "Launch agent loaded."
