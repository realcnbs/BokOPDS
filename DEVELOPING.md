# Developing BokOPDS

This guide is for people who want to run the emulator, change the code, test a
device, or build a release. If you only want to install BokOPDS, start with the
[README](README.md).

## Project map

- `reader-shell/overlay/frontend/apps/bokopds` contains the Lua interface and
  OPDS client.
- `reader-shell` assembles the e-reader runtime used by the app.
- `device-hook` contains the small native integration that adds BokOPDS to the
  standard home navigation and asks the built-in library to scan downloads.
- `scripts` contains emulator, package, verification, and device helpers.
- `compatibility` contains the device and firmware data used by release builds.

For a deeper explanation, see [Architecture](docs/ARCHITECTURE.md).

## Requirements

Release builds need Docker or Podman, curl, unzip, GNU tar, gzip, `file`, and
`readelf`. The desktop emulator also needs these packages on Debian or Ubuntu:

```sh
sudo apt-get install curl unzip xz-utils python3 openssl xvfb imagemagick \
  libx11-6 libxext6 libxrender1 libxcb1 libgl1
```

Fetch the pinned source dependencies after cloning:

```sh
git submodule update --init --recursive
```

## Run the emulator

```sh
./scripts/run-emulator.sh
```

Run the automated emulator checks with:

```sh
./scripts/test-reader-shell-emulator.sh
```

The suite covers OPDS 1 and OPDS 2 parsing, navigation, search, authentication,
downloads, cancellation, TLS errors, different screen sizes, and screenshot
smoke tests.

Both TeamCity builds run the book validation and KEPUB tests as part of this
suite. They check rejection of malformed files and active markup, validate
three complete Project Gutenberg books before and after conversion, and
check ZIP structure, reading order, chapter text, Kobo span IDs and unchanged
assets.

| Book | EPUB | Original file in `tests/fixtures/books/` |
|---|---|---|
| Alice's Adventures in Wonderland | 3 | [pg11-images-3.epub](https://www.gutenberg.org/cache/epub/11/pg11-images-3.epub) |
| Pride and Prejudice | 2 | [pg1342-images.epub](https://www.gutenberg.org/cache/epub/1342/pg1342-images.epub) |
| Moby Dick | 3 | [pg2701-images-3.epub](https://www.gutenberg.org/cache/epub/2701/pg2701-images-3.epub) |

The original EPUBs include their Project Gutenberg notices. Keeping them in
Git lets CI run these checks offline against fixed editions. The reader
package excludes the test fixtures.

To rerun just the conversion tests after assembling the emulator, run
`(cd build/reader-shell-emulator && python3 ../../tests/kepub_conversion_test.py)`.

To check the public catalogs listed by the bundled runtime:

```sh
./scripts/test-live-catalogs.sh
```

This command depends on external services. An unavailable catalog is reported
separately from a response that BokOPDS cannot parse. Set
`BOKOPDS_LIVE_STRICT=1` when an unavailable service should fail the run.

## Build a release

Run the emulator suite before building:

```sh
./scripts/test-reader-shell-emulator.sh
./scripts/build-release.sh
```

The release files are written to `dist/`:

- `KoboRoot.tgz`
- `SHA256SUMS`
- `COMPATIBILITY.md`
- `compatibility.json`

Verify the result with:

```sh
./scripts/verify-package.sh dist/KoboRoot.tgz
(cd dist && sha256sum -c SHA256SUMS)
```

Runtime downloads and checksums are pinned in `reader-shell/runtime.lock`.

## Publish a signed app update

The first release containing the updater requires a manual installation.
For later app-only releases, attach a signed bundle to the corresponding
stable GitHub release. Use a clean checkout of the exact released tag on
the signing workstation with Python 3 and OpenSSL 3 or later.

```sh
set -eu
tag="v$(cat VERSION)"
test -z "$(git status --porcelain)"
test "$(git rev-parse HEAD)" = "$(git rev-parse "$tag^{commit}")"
bundle=$(./scripts/build-app-update.py --key "$HOME/.config/bokopds/app-release.pem")
gh release upload "$tag" "$bundle" --repo realcnbs/BokOPDS
```

Keep the Ed25519 private key outside the repository and CI. Back it up
securely. The signing tool checks that it matches the 32-byte public key
in `reader-shell/overlay/app-update.pub`. Replacing the public key requires
a manual update. Do not rename the bundle. Readers match its filename to
the installed runtime. If no compatible asset exists, readers direct the
user to USB installation.

The emulator suite uses a temporary key, without access to the release key.
To run just these checks after assembling the emulator, run
`(cd build/reader-shell-emulator && python3 ../../tests/app_update_test.py)`.

## Test a local package on a reader

Read [Device testing](docs/DEVICE_TESTING.md) before testing new code on real
hardware.

The installer helper performs safety checks and keeps a local recovery backup:

```sh
BOKOPDS_INSTALL_DRY_RUN=1 ./scripts/install-to-reader.sh \
  dist/KoboRoot.tgz /path/to/KOBOeReader

./scripts/install-to-reader.sh \
  dist/KoboRoot.tgz /path/to/KOBOeReader
```

Never bypass the pending-update check and never overwrite an existing
`.kobo/KoboRoot.tgz`.

## Uninstall a development build

```sh
./scripts/prepare-uninstall.sh /path/to/KOBOeReader
```

Safely eject and restart the reader. Downloaded books remain in the configured
books folder.

## Compatibility data

Device support is intentionally explicit. After changing files under
`compatibility/`, regenerate the public table and native profiles:

```sh
./scripts/generate-compatibility.py
```

Physical test results belong in `compatibility/reports.json`. Never store a
serial number, catalog address, credential, or other personal information in a
report.

## Security and dependencies

[Architecture](docs/ARCHITECTURE.md) describes the network, storage, process,
and package boundaries. [THIRD_PARTY.md](THIRD_PARTY.md) lists the upstream
projects used by BokOPDS; `sbom.cdx.json` contains the machine-readable
component list.
