PROJECT := ImmichScreenSaver.xcodeproj
BUILD_DIR := build

.PHONY: test integration project saver devhost install probe

test:
	swift test

# Starts throwaway Immich v3 and v4 stacks in Docker, seeds them, runs the IntegrationTests, tears down.
integration:
	scripts/integration.sh

project:
	xcodegen generate

saver: project
	xcodebuild -project $(PROJECT) -scheme ImmichScreenSaver -configuration Release -derivedDataPath $(BUILD_DIR) build

devhost: project
	xcodebuild -project $(PROJECT) -scheme DevHost -configuration Release -derivedDataPath $(BUILD_DIR) build

install: saver
	scripts/install-saver.sh

probe:
	xcodebuild -project $(PROJECT) -scheme Probe -configuration Release -derivedDataPath $(BUILD_DIR) build
