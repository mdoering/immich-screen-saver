PROJECT := ImmichScreenSaver.xcodeproj
BUILD_DIR := build

.PHONY: test project saver devhost install probe

test:
	swift test

project:
	xcodegen generate

saver:
	xcodebuild -project $(PROJECT) -scheme ImmichScreenSaver -configuration Release -derivedDataPath $(BUILD_DIR) build

devhost:
	xcodebuild -project $(PROJECT) -scheme DevHost -configuration Release -derivedDataPath $(BUILD_DIR) build

install:
	scripts/install-saver.sh

probe:
	xcodebuild -project $(PROJECT) -scheme Probe -configuration Release -derivedDataPath $(BUILD_DIR) build
