.PHONY: build cli dylib test fixture privacy e2e e2e-xcuitest compat install clean

PREFIX ?= /usr/local
BUILD  := build

# Build outputs are real file targets with source dependencies, so targets
# that need them (privacy, e2e, install) reuse an up-to-date build instead of
# recompiling it.
CLI_BIN     := $(BUILD)/bin/static-sim-cam
DYLIB       := $(BUILD)/lib/static-sim-cam/libStaticSimCam.dylib
FIXTURE     := $(BUILD)/fixture.stamp

CLI_SRCS     := Package.swift $(wildcard Package.resolved) $(shell find Sources -type f)
DYLIB_SRCS   := $(shell find Sources/SSCRender Injected -type f)
FIXTURE_SRCS := $(shell find Fixtures/FixtureApp/Sources Fixtures/FixtureApp/UITests -type f) \
                Fixtures/FixtureApp/project.yml

# Mirrors the installed layout: bin/static-sim-cam + lib/static-sim-cam/libStaticSimCam.dylib,
# which is where the CLI looks for the dylib relative to itself.
build: cli dylib
cli: $(CLI_BIN)
dylib: $(DYLIB)
fixture: $(FIXTURE)

$(CLI_BIN): $(CLI_SRCS)
	swift build -c release --product static-sim-cam
	mkdir -p $(@D)
	cp "$$(swift build -c release --show-bin-path)/static-sim-cam" $@

$(DYLIB): $(DYLIB_SRCS)
	Injected/build.sh $(@D)

# Builds the fixture app and its UI-test runner. The fixture only ever runs on
# this machine's simulator, so build just the host architecture (a generic
# destination would otherwise build every arch).
$(FIXTURE): $(FIXTURE_SRCS)
	xcodegen generate --spec Fixtures/FixtureApp/project.yml
	xcodebuild -project Fixtures/FixtureApp/Fixture.xcodeproj -scheme Fixture \
		-sdk iphonesimulator -destination 'generic/platform=iOS Simulator' \
		-derivedDataPath $(BUILD)/fixture-dd ARCHS=$(shell uname -m) ONLY_ACTIVE_ARCH=NO \
		COMPILER_INDEX_STORE_ENABLE=NO -quiet build-for-testing
	@touch $@

test:
	swift test

privacy: $(CLI_BIN)
	Scripts/check-no-capture.sh $(CLI_BIN)

# make e2e UDID=<booted simulator udid>
e2e: build fixture
	Scripts/e2e-smoke.sh $(UDID)

# make e2e-xcuitest UDID=<booted simulator udid>
e2e-xcuitest: build fixture
	Scripts/e2e-xcuitest.sh $(UDID)

# Third-party camera libraries (slow: React Native + CocoaPods builds).
# make compat UDID=<booted simulator udid> [COMPAT_APPS="expo-camera vision-camera"]
COMPAT_APPS ?= $(notdir $(wildcard Compat/apps/*))
compat: build
	@set -e; for app in $(COMPAT_APPS); do Compat/run.sh $$app $(UDID); done

install: build
	install -d $(PREFIX)/bin $(PREFIX)/lib/static-sim-cam
	install -m 0755 $(CLI_BIN) $(PREFIX)/bin/
	install -m 0644 $(DYLIB) $(PREFIX)/lib/static-sim-cam/

clean:
	rm -rf $(BUILD) .build Fixtures/FixtureApp/Fixture.xcodeproj
