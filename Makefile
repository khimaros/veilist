# veilist build entrypoints. toolchains come from mise (see mise.toml), so we
# invoke flutter/dart through `mise exec` for deterministic builds.

FLUTTER := mise exec -- flutter
DART := mise exec -- dart

# default build target. web is the most portable and is also the browser
# fallback; other targets have platform-native rust build prerequisites.
BUILD_TARGET ?= web

.DEFAULT_GOAL := build

.PHONY: build build-apk build-linux build-web run analyze fmt fmt-check lint \
	test test-e2e test-release-workflow bump precommit wasm deps clean \
	clean-intermediates android-e2e-setup test-ui-e2e test-ui-e2e-two \
	test-release-smoke test-compliance install-linux test-linux-desktop

build: deps
	$(FLUTTER) build $(BUILD_TARGET)

build-apk: deps
	$(FLUTTER) build apk

build-linux: deps
	$(FLUTTER) build linux

# register the built bundle with the desktop (entry + icon theme) under
# ~/.local/share, so the shell shows the app's name and icon instead of its
# application id; PREFIX overrides where. the app keeps running from the bundle.
install-linux: build-linux
	scripts/install_linux.sh

# production web build for deployment at veilid.tech/list. builds the wasm blob
# if missing and pins --base-href so assets resolve under /list/ (a plain
# `flutter build web` defaults to / and breaks the sub-path deploy). serve the
# output at build/web with the COOP/COEP headers (see CONTRIBUTING.md).
WEB_BASE_HREF ?= /list/
build-web: deps
	test -f web/wasm/veilid_flutter.js || $(MAKE) wasm
	$(FLUTTER) build web --base-href $(WEB_BASE_HREF)

run: deps
	$(FLUTTER) run

deps:
	$(FLUTTER) pub get
	# let sparse inspect_dht_record calls reach DoneEarly on unwritten subkeys.
	bash scripts/patch_veilid_inspect.sh

analyze:
	$(FLUTTER) analyze

fmt:
	$(DART) format lib test

fmt-check:
	$(DART) format --output=none --set-exit-if-changed lib test

lint: fmt-check analyze

test:
	$(FLUTTER) test

# end-to-end (default target is android, the most faithful true e2e): the shared
# compliance flows run against the real veilid dht through the real app on two
# emulators (alice + bob), driven as a user would, with OS-level network and
# backgrounding control via adb (airplane-mode, HOME) and no in-app test backdoor.
# needs the emulator toolchain once (`make android-e2e-setup`). the full
# cross-platform sweep is `make test-compliance`; a single lighter column is e.g.
# `make test-compliance PLATFORMS=linux` (fast desktop, no emulator) or `=web`.
test-e2e: deps
	test/scripts/matrix_run.sh android

# bump pubspec.yaml version (file-only, no git mutations). defaults to minor;
# pass LEVEL=patch|minor|major, VERSION=X.Y.Z, and/or BUILD=M to override.
LEVEL ?= minor
bump:
	python3 scripts/bump.py --level "$(LEVEL)" \
		$(if $(VERSION),--version "$(VERSION)") \
		$(if $(BUILD),--build "$(BUILD)")

test-release-workflow:
	python3 test/release_workflow_test.py

precommit: lint test test-release-workflow

# build the veilid wasm blob and stage it under web/wasm/ for the web build.
wasm: deps
	scripts/build_wasm.sh

# one-time: install the emulator + a system image into the mise android sdk and
# create the alice/bob avds.
android-e2e-setup:
	test/scripts/android_e2e_setup.sh

# true ui end-to-end suite via appium flutter-driver (python/pytest). single
# drives all local-first ui flows on one emulator; two adds live two-device
# collaboration over the dht. see test/e2e/appium/ and test/scripts/appium_e2e_run.sh.
test-ui-e2e:
	test/scripts/appium_e2e_run.sh single

test-ui-e2e-two:
	test/scripts/appium_e2e_run.sh two

# exercises the emulator identity guards in android_env.sh against a real
# emulator on 5570, so it cannot collide with a suite run. these guards are what
# stop us driving and then killing another project's emulator; run this when
# touching them. not in precommit -- it boots an emulator.
test-android-guards:
	test/scripts/android_env_test.sh

# release smoke test: catches release-only startup failures (e.g. the veilid
# protected store) that the debug-only appium suite cannot see. needs a booted
# emulator; pass its serial as SERIAL (default emulator-5554).
test-release-smoke:
	test/scripts/release_smoke.sh $(SERIAL)

# cross-platform compliance matrix: the same flows run against every frontend
# (linux/android/web) through one Frontend abstraction, so they cannot drift.
# PLATFORMS selects frontends (default all three); e.g. PLATFORMS=linux for a
# quick local run. see test/e2e/matrix/ and test/scripts/matrix_run.sh.
test-compliance: deps
	test/scripts/matrix_run.sh $(PLATFORMS)

# linux desktop integration: launches the real bundle on a private headless
# display and reads the window's icon and class back with xprop, the way a shell
# reads a window. needs xvfb. see test/e2e/desktop/.
test-linux-desktop:
	test/scripts/desktop_e2e_run.sh

# remove heavy build intermediates while keeping final build outputs (e.g. build/web).
clean-intermediates:
	rm -rf .dart_tool android/build coverage \
		build/native_assets build/wasm-target build/test_cache \
		build/unit_test_assets
	find test scripts -type d \( -name __pycache__ -o -name .pytest_cache \) -exec rm -rf {} +

clean: clean-intermediates
	$(FLUTTER) clean
	rm -rf dist
