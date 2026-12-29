# Architecture

This document explains how BokOPDS is put together. For build commands, see
[DEVELOPING.md](../DEVELOPING.md).

## The three parts

### BokOPDS application

The Lua application lives in
`reader-shell/overlay/frontend/apps/bokopds`.

- `shell.lua` draws the interface, handles navigation, and saves user settings.
- `catalog_service.lua` reads OPDS feeds, covers, and download links.
- `book_validation.lua` checks downloaded documents and provides the ZIP
  and markup checks shared with the EPUB converter.
- `kepub_converter.lua` converts downloaded EPUB files into KEPUB on device
  with progress reporting.
- `secure_http.lua` handles HTTPS, authentication, redirects, and response
  limits.
- `subprocess_guard.lua` stops network workers if the main app crashes.

### Reader runtime

BokOPDS uses a trimmed, pinned KOReader runtime for text rendering, fonts,
keyboard input, touch events, networking, sleep, and USB handling. The version
and download checksums are recorded in `reader-shell/runtime.lock`.

`device-runtime/launch.sh` starts one copy of BokOPDS, keeps its logs and state
in the application directory, and sets `/mnt/onboard/BokOPDS` as the default
books folder.

### Home-screen integration

`device-hook` is a small C++/Qt extension loaded by NickelHook. It adds the
BokOPDS item to the standard home navigation, starts the app, and asks the
built-in library to scan newly downloaded books after BokOPDS closes.

The extension is enabled only for model and firmware combinations listed in
the compatibility data. The technical profile includes the symbols and class
layout required by that firmware. If the profile does not match, the extension
does nothing.

## What happens when BokOPDS opens

1. The home-screen extension checks the reader and firmware.
2. The launcher prevents a second BokOPDS process from starting.
3. The Lua application loads catalogs, bookmarks, preferences, and cache data.
4. Network work runs in child processes that can be cancelled safely.
5. Completed downloads are recorded for a later library scan.
6. After BokOPDS closes, the home-screen extension asks the built-in library to
   scan those files.

## Network safety

- Remote catalog and download addresses must use HTTPS. Plain HTTP is allowed
  only for local emulator tests.
- Basic-auth credentials are sent only to the catalog origin they belong to.
  They are checked again after every redirect.
- The included Mozilla certificate bundle validates server certificates, and
  BokOPDS also checks the requested host name.
- Cover requests pause before contacting another origin, including after a
  redirect. Approval resumes at that URL and preserves the redirect count.
- Feed and cover responses have size limits. Book downloads count bytes as
  they arrive and reserve 64 MiB on the destination filesystem. Conversion
  checks free space again while the original EPUB is still on disk.
- Downloads cannot escape the configured books directory.
- The UI and downloader use the same list of accepted formats. A catalog
  title cannot select a format. Missing or generic media types require a
  recognized filename suffix.
- Direct EPUB and KEPUB downloads use the converter's archive, package,
  reading order and chapter checks without writing a new archive. Scripted
  EPUBs and detected active markup in HTML, SVG and FB2 are rejected.
- PDF checks cover the header, trailer and cross-reference offset. MOBI
  checks cover the file header and first record. These checks catch format
  mismatches and some corruption. They do not inspect all embedded content
  or establish that Kobo's native parsers can safely process a file.

## Saved data

BokOPDS stores catalogs, Basic-auth credentials, bookmarks, language choices,
and cache records in its application directory. These files are not encrypted.
Anyone who can read the device storage over USB can also read them.

Deleting a catalog removes its bookmarks and feed cache. **Clear cache** removes
saved feed and cover data.

Downloads are first written to a `.part` file. BokOPDS checks that the file
closed successfully and is nonempty before renaming it into place. Cancelled
and abandoned partial downloads are cleaned up.

## App-only updates

Device assembly removes KOReader's archive updater from the launcher.
The launcher loads `frontend/bokopds_update.lua` from the manual installation.
Update checks read public release metadata from GitHub. Only an explicit
installation request downloads a bundle, from a versioned URL in the
official repository. Requests use HTTPS with a separate host allowlist on
every redirect and no catalog credentials.

The first 64 bytes of the bundle are an Ed25519 signature over the remaining
JSON bytes. The launcher uses the pinned runtime's LibreSSL verifier before
parsing the signed content, both when staging and on every launch. It checks
the version, runtime fingerprint and active Kobo compatibility target. The
bundle contains exactly six application modules. The loader compiles them
as Lua source in memory and registers them through `package.preload`.
It never extracts files into the runtime or writes to the system update folder.
Signed modules run with the app's privileges, so the signing key is sensitive.

In `state/app-updates/`, a verified download moves from `download.part` to
`pending`. The next launch renames it to `trial` before loading it. Only a
running UI can promote that trial to `current`. If startup is interrupted,
the next launch discards the failed trial. The manually installed app remains
the fallback when no compatible verified bundle is available.

## Release package

`scripts/assemble-reader-shell-device.sh` combines the pinned runtime with the
BokOPDS files. `scripts/build-release.sh` builds the home-screen extension,
checks the package, and writes release checksums.

The resulting archive contains the BokOPDS application directory and the
NickelHook library needed to start it from the standard interface.
