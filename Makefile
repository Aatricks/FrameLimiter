FPS ?= 80

.PHONY: build test run-minimal run-uncapped clean install-app release

build:
	./scripts/build.sh

test:
	./tests/test_universal_dylib.sh
	./tests/test_installer_architecture.sh
	./tests/test_hardened_runtime.sh

# Install the self-contained menu-bar app to /Applications and register it so the game
# wrapper can launch it by bundle id (com.framelimiter.menu).
install-app: build
	rm -rf /Applications/FrameLimiter.app
	cp -R build/FrameLimiter.app /Applications/FrameLimiter.app
	/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Versions/A/Support/lsregister -f /Applications/FrameLimiter.app
	@echo "installed: /Applications/FrameLimiter.app"

# Zip the self-contained app for a GitHub release (ditto keeps signatures and symlinks).
release: build
	rm -f build/FrameLimiter.zip
	ditto -c -k --keepParent build/FrameLimiter.app build/FrameLimiter.zip
	@echo "built: build/FrameLimiter.zip"

run-minimal: build
	FRAME_LIMIT_LOG=1 ./scripts/run-minimal.sh $(FPS)

run-uncapped: build
	./scripts/run-minimal.sh

clean:
	rm -rf build
