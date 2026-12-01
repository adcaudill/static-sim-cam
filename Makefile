.PHONY: build cli dylib test fixture privacy e2e install clean

PREFIX ?= /usr/local
BUILD  := build

# Mirrors the installed layout: bin/static-sim-cam + lib/static-sim-cam/libStaticSimCam.dylib,
# which is where the CLI looks for the dylib relative to itself.
build: cli dylib

cli:
	swift build -c release --product static-sim-cam
	mkdir -p $(BUILD)/bin
	cp "$$(swift build -c release --show-bin-path)/static-sim-cam" $(BUILD)/bin/

dylib:
	Injected/build.sh $(BUILD)/lib/static-sim-cam

test:
	swift test

privacy: cli
	Scripts/check-no-capture.sh $(BUILD)/bin/static-sim-cam

fixture:
	xcodegen generate --spec Fixtures/FixtureApp/project.yml
	xcodebuild -project Fixtures/FixtureApp/Fixture.xcodeproj -scheme Fixture \
		-sdk iphonesimulator -destination 'generic/platform=iOS Simulator' \
		-derivedDataPath $(BUILD)/fixture-dd -quiet build

# make e2e UDID=<booted simulator udid>
e2e: build fixture
	Scripts/e2e-smoke.sh $(UDID)

install: build
	install -d $(PREFIX)/bin $(PREFIX)/lib/static-sim-cam
	install -m 0755 $(BUILD)/bin/static-sim-cam $(PREFIX)/bin/
	install -m 0644 $(BUILD)/lib/static-sim-cam/libStaticSimCam.dylib $(PREFIX)/lib/static-sim-cam/

clean:
	rm -rf $(BUILD) .build Fixtures/FixtureApp/Fixture.xcodeproj
