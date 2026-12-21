# veilist build entrypoints. toolchains come from mise (see mise.toml), so we
# invoke flutter/dart through `mise exec` for deterministic builds.

FLUTTER := mise exec -- flutter
DART := mise exec -- dart
PYTHON := mise exec -- python3

# default build target. web is the most portable and is also the browser
# fallback; other targets have platform-native rust build prerequisites.
BUILD_TARGET ?= web

.DEFAULT_GOAL := build

.PHONY: build build-apk build-linux build-web web-tarball run analyze fmt \
	fmt-check lint test test-e2e test-release-workflow test-brand-media bump \
	release media precommit wasm deps clean clean-intermediates \
	android-e2e-setup test-ui-e2e test-ui-e2e-two test-release-smoke \
	test-compliance install-linux test-linux-desktop

ifeq ($(BUILD_TARGET),web)
build: build-web
else
build: deps
	$(FLUTTER) build $(BUILD_TARGET)
endif

build-apk: deps
	$(FLUTTER) build apk

build-linux: deps
	$(FLUTTER) build linux

# register the built bundle with the desktop (entry + icon theme) under
# ~/.local/share, so the shell shows the app's name and icon instead of its
# application id; PREFIX overrides where. the app keeps running from the bundle.
install-linux: build-linux
	scripts/install_linux.sh

# production web build for deployment at https://veilid.tech/list/. builds the
# wasm blob if missing, pins --base-href so assets resolve under /list/ (a plain
# `flutter build web` defaults to / and breaks sub-path deploys), and writes a
# deterministic tarball at dist/veilist-web.tar.gz for cinch deployment.
WEB_BASE_HREF ?= /list/
build-web: deps
	test -f web/wasm/veilid_flutter.js || $(MAKE) wasm
	$(FLUTTER) build web --base-href $(WEB_BASE_HREF)
	$(MAKE) web-tarball

# package build/web into a deterministic tarball at dist/veilist-web.tar.gz
# (files at archive root, omitting .last_build_id) so cinch is a no-op when
# unchanged.
web-tarball:
	mkdir -p dist
	tar -C build/web --exclude=.last_build_id \
		--sort=name --mtime='UTC 1970-01-01' --owner=0 --group=0 --numeric-owner \
		-cf - . | gzip -n > dist/veilist-web.tar.gz.tmp
	mv dist/veilist-web.tar.gz.tmp dist/veilist-web.tar.gz

run: deps
	$(FLUTTER) run

deps:
	$(FLUTTER) pub get
	# let sparse inspect_dht_record calls reach DoneEarly on unwritten subkeys.
	bash scripts/patch_veilid_inspect.sh

analyze: deps
	$(FLUTTER) analyze

fmt:
	$(DART) format lib test

fmt-check: deps
	$(DART) format --output=none --set-exit-if-changed lib test

lint: fmt-check analyze

test: deps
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
	$(PYTHON) scripts/bump.py --level "$(LEVEL)" \
		$(if $(VERSION),--version "$(VERSION)") \
		$(if $(BUILD),--build "$(BUILD)")

# forge-portable local release packaging into dist/ with sorted SHA256SUMS.
# packages the linux desktop bundle; pass RELEASE_ANDROID=1 to also package the
# arm64 release apk (requires android/key.properties or VEILIST_KEY* env vars).
release: deps
	$(FLUTTER) config --enable-linux-desktop
	$(FLUTTER) build linux --release
	rm -rf dist && mkdir -p dist
	ver="$$(sed -n 's/^version: \([0-9.]*\)+.*/\1/p' pubspec.yaml)"; \
	tar -C build/linux/x64/release/bundle -czf "dist/veilist-$${ver}-linux-x64.tar.gz" .
	if [ "$(RELEASE_ANDROID)" = "1" ]; then \
		$(FLUTTER) build apk --release --split-per-abi --target-platform android-arm64; \
		cp build/app/outputs/flutter-apk/app-arm64-v8a-release.apk dist/; \
	fi
	cd dist && export LC_ALL=C && sha256sum * > SHA256SUMS.tmp && mv SHA256SUMS.tmp SHA256SUMS

# regenerate docs/media/hero.png (1280x800 dark-mode fixture capture).
media: deps
	$(FLUTTER) test --update-goldens test/media/capture_hero.dart
	optipng -o2 -quiet docs/media/hero.png

test-release-workflow:
	$(PYTHON) test/release_workflow_test.py

test-brand-media:
	$(PYTHON) test/brand_media_test.py

precommit: lint test test-release-workflow test-brand-media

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
	rm -rf .dart_tool android/build android/.kotlin coverage \
		build/native_assets build/wasm-target build/test_cache \
		build/unit_test_assets
	find test scripts -type d \( -name __pycache__ -o -name .pytest_cache \) -exec rm -rf {} +

clean: clean-intermediates
	$(FLUTTER) clean
	rm -rf dist
