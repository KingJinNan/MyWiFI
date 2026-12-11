export MACOSX_DEPLOYMENT_TARGET := 13.0
APP := build/网序.app
ICON := build/AppIcon.icns
CORE := target/release/libmywifi.a
NATIVE := macos/Network.swift macos/Detection.swift macos/Surge.swift macos/AutomaticAudio.swift macos/Window.swift
SWIFTC := xcrun swiftc -parse-as-library -target $(shell uname -m)-apple-macosx13.0 -import-objc-header macos/Bridge.h
FRAMEWORKS := -framework SystemConfiguration -framework Security -framework AppKit -framework IOKit -framework CoreAudio
LINK := $(CORE) $(FRAMEWORKS)
SPARKLE_VERSION := 2.10.1
SPARKLE := build/sparkle-$(SPARKLE_VERSION)
SPARKLE_SHA256 := 1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27
RELEASE_CARGO_FLAGS ?=

.PHONY: app test release

app: $(APP)/Contents/_CodeSignature/CodeResources

$(CORE): Cargo.toml Cargo.lock src/lib.rs
	cargo build --release --locked

$(ICON): macos/GenerateIcon.swift
	xcrun swift $< build/AppIcon.iconset
	iconutil --convert icns --output "$@" build/AppIcon.iconset

$(APP)/Contents/_CodeSignature/CodeResources: $(CORE) $(NATIVE) $(ICON) macos/Bridge.h macos/main.swift macos/Info.plist Makefile
	mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Resources"
	cp macos/Info.plist "$(APP)/Contents/Info.plist"
	cp "$(ICON)" "$(APP)/Contents/Resources/AppIcon.icns"
	$(SWIFTC) -O $(NATIVE) macos/main.swift $(LINK) -o "$(APP)/Contents/MacOS/MyWiFI"
	codesign --force --sign - "$(APP)"

build/NetworkTests: tests/NetworkTests.swift $(NATIVE) $(CORE) macos/Bridge.h Makefile
	mkdir -p build
	$(SWIFTC) $(NATIVE) tests/NetworkTests.swift $(LINK) -o $@

test: build/NetworkTests
	cargo test --locked
	./build/NetworkTests

$(SPARKLE)/.ready:
	mkdir -p "$(SPARKLE)"
	curl -fsSL --retry 3 -o "$(SPARKLE)/download.tar.xz" \
		"https://github.com/sparkle-project/Sparkle/releases/download/$(SPARKLE_VERSION)/Sparkle-$(SPARKLE_VERSION).tar.xz"
	printf '%s  %s\n' "$(SPARKLE_SHA256)" "$(SPARKLE)/download.tar.xz" | shasum -a 256 -c
	tar -xJf "$(SPARKLE)/download.tar.xz" -C "$(SPARKLE)"
	touch "$@"

release: $(ICON) $(SPARKLE)/.ready
	mkdir -p build/release-work
	cargo $(RELEASE_CARGO_FLAGS) build --release --locked --target aarch64-apple-darwin --target x86_64-apple-darwin
	xcrun swiftc -parse-as-library -O -target arm64-apple-macosx13.0 -import-objc-header macos/Bridge.h \
		-F "$(SPARKLE)" -framework Sparkle -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
		$(NATIVE) macos/main.swift target/aarch64-apple-darwin/release/libmywifi.a $(FRAMEWORKS) -o build/release-work/arm64
	xcrun swiftc -parse-as-library -O -target x86_64-apple-macosx13.0 -import-objc-header macos/Bridge.h \
		-F "$(SPARKLE)" -framework Sparkle -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
		$(NATIVE) macos/main.swift target/x86_64-apple-darwin/release/libmywifi.a $(FRAMEWORKS) -o build/release-work/x86_64
	./scripts/package-release.sh "$(SPARKLE)"
