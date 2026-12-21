# <img src="docs/media/icon.svg" alt="" width="40"> veilist

simple, private list sharing over the [Veilid](https://veilid.com) peer-to-peer network.

![veilist dark OLED collaborative checklist](docs/media/hero.png)

status: active | tags: p2p, web, android

shared checklists usually require everyone to sign up for the same cloud service and hand list contents to a central server. veilist stores each list in a Veilid DHT record and opens from a link or QR code on Android, Linux, or any browser -- edits save locally first and sync peer-to-peer once connected.

## features

- **server-free sync**: list data travels peer-to-peer over the Veilid DHT; the browser build runs a full Veilid node in WASM.
- **share by link or QR code**: share any list as a deep link or QR code; phones with the app open it natively, and other devices open the browser UI.
- **offline-first editing**: create, edit, reorder, and delete items offline; your changes stay on-device and merge automatically when connectivity returns.
- **item states**: tap a checkbox to toggle open (`[ ]`) and complete (`[x]`), or press and hold any row to mark an item active (`[@]`) or blocked (`[!]`).
- **live roster tracking**: unseen changes from collaborators are marked on the listing and clear when you open the list; hide completed items per session.
- **cross-platform**: one Flutter codebase for Android, Linux desktop, iOS, and web, defaulting to an OLED dark theme with Material You dynamic accent on Android 12+.

## quick start

- **web**: open [khimaros.github.io/veilist](https://khimaros.github.io/veilist/) directly in any desktop or mobile browser.
- **Android**: add `https://github.com/khimaros/veilist` in [Obtainium](https://obtainium.imranr.dev/) for signed updates, or download `app-arm64-v8a-release.apk` from [GitHub Releases](https://github.com/khimaros/veilist/releases/latest).
- **Linux desktop**: install the prebuilt bundle with `reap` (or download the tarball and verify `SHA256SUMS` from [GitHub Releases](https://github.com/khimaros/veilist/releases/latest)):

```sh
reap install github.com/khimaros/veilist
veilist
```

for manual downloads, verify checksums against `SHA256SUMS` before installing:

```sh
sha256sum -c SHA256SUMS --ignore-missing
```

## usage

- tap `+ new list` to create a list; lists stay private on-device until shared.
- inside a list, tap the share icon to copy a share link or display a QR code; collaborators join by opening the link or tapping the scan/link icons in the top bar.
- tap a checkbox to toggle `[ ]` / `[x]`, press and hold a row for `[@]` (active) or `[!]` (blocked), drag handles to reorder, and tap the eye icon to hide completed items.

| glyph | state | how to set |
|---|---|---|
| `[ ]` | new | default, or tap a completed checkbox |
| `[x]` | complete | tap checkbox |
| `[@]` | active | press and hold row |
| `[!]` | blocked | press and hold row |
- edits made offline save locally and publish automatically once the Veilid connection indicator reports online.
- when extracting the Linux release tarball manually instead of using `reap`, run `./install.sh` once inside the bundle to register the desktop entry and icon theme (`PREFIX=/usr/local` installs system-wide).

## architecture

```text
[Android / Linux / Browser UI]
              |
    per-member CRDT doc (local store)
              |
    Veilid node (native FFI or browser WASM)
              |
    Veilid DHT record (one subkey per collaborator)
```

each collaborator writes only to their own subkey inside a shared Veilid DHT record, and every device folds all member subkeys deterministically with a CRDT. your own contributions are persisted locally so an unreachable or expired DHT record never wipes your items.

caveats:

- **initial DHT sync takes seconds**: joining a shared list on a cold node or weak mobile link can take several seconds while Veilid locates peers and fetches member subkeys.
- **foreground sync only**: veilist runs no background service; offline edits sync the next time the app is open with network access.
- **DHT retention**: records left untouched by every collaborator for a long stretch can expire from the DHT; opening the app republishes cached local copies.
- **Linux glibc engine**: the Linux desktop tarball links against Flutter's prebuilt glibc engine and requires a compatible glibc host.

## development

toolchains are pinned in [mise.toml](mise.toml):

```sh
mise install
make                # build default target (web; also build-linux, build-apk, build-web)
make wasm           # compile the Veilid WASM blob into web/wasm/
make lint           # dart format check and flutter analyze
make test           # dart unit and widget tests
make test-e2e       # android two-emulator DHT compliance suite
make media          # regenerate docs/media/hero.png
make precommit      # full pre-commit gate (lint, test, workflow, brand/media checks)
make release        # package local Linux release bundle + SHA256SUMS into dist/
```

see [REQUIREMENTS.md](REQUIREMENTS.md), [DESIGN.md](DESIGN.md), [ROADMAP.md](ROADMAP.md), [CONTRIBUTING.md](CONTRIBUTING.md), and [DISTRIBUTION.md](DISTRIBUTION.md).
