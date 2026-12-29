# Changelog

## 0.6.2 - 2026-12-29

Look for the new **bo** icon in your Kobo’s home navigation. The selected
icon switches to white on black for contrast on E Ink.

**Install over USB**, even if you already use BokOPDS. The in-app updater
cannot replace the menu icons. Check [device compatibility](https://github.com/realcnbs/BokOPDS/blob/v0.6.2/COMPATIBILITY.md)
and follow the [USB guide](https://github.com/realcnbs/BokOPDS/blob/v0.6.2/docs/DEVICE_INSTALLATION.md)
to copy `KoboRoot.tgz` into `.kobo`. Never overwrite a pending update.

## 0.6.1 - 2026-12-29

On **BokOPDS 0.6.0**, open **Settings → App updates → Check for updates**
and choose **Download and install**. For a first install or an older version,
check [device compatibility](https://github.com/realcnbs/BokOPDS/blob/v0.6.1/COMPATIBILITY.md)
and follow the [USB guide](https://github.com/realcnbs/BokOPDS/blob/v0.6.1/docs/DEVICE_INSTALLATION.md).

- Exiting right after a successful update now keeps the new version.
  Recovery still works if the app fails to start.
- TXT downloads now reject login pages served as HTML or XHTML.
- The [USB rollback guide](https://github.com/realcnbs/BokOPDS/blob/v0.6.1/docs/DEVICE_INSTALLATION.md#usb-rollback)
  explains how to restore an older version while keeping your settings.

## 0.6.0 - 2026-12-29

**Install this release over USB.** Check [device compatibility](https://github.com/realcnbs/BokOPDS/blob/v0.6.0/COMPATIBILITY.md)
before copying `KoboRoot.tgz` to `.kobo`. Never overwrite a pending update.
See the [installation guide](https://github.com/realcnbs/BokOPDS/blob/v0.6.0/docs/DEVICE_INSTALLATION.md).

- Convert EPUBs to KEPUB on your Kobo. Choose **Download as KEPUB** for one
  book, convert a batch, or set it as your default. Follow progress by
  chapter and cancel at any time. Thanks to @KallDrexx for #3.
- Check for future signed app updates in **Settings → App updates**.
  Daily checks are optional and installation requires your approval.
  Runtime and system updates still require USB.
- Check downloaded books before adding them to the library. BokOPDS now
  rejects malformed archives and detected scripts in ebook markup.
  Some interactive books may no longer download.
- Browse local HTTPS catalogs over Wi-Fi without public internet access.
  Relative links now work after redirects.
- Choose whether to keep waiting for a slow catalog or search. Cancelling
  a batch stops the queue even if the current book just finished saving.

## 0.5.11 - 2026-11-26

- Enabled the BokOPDS home menu on Kobo Elipsa 2E firmware `4.38.23852`.
  This firmware still needs a full device test.

## 0.5.10 - 2026-10-14

- Fixed release archives changing the reader's root directory permissions to
  `0700`, which could prevent system services such as Wi-Fi from working.
- Added package verification that rejects an unsafe root-directory mode.

## 0.5.9 - 2026-08-07

- Added a public device and firmware compatibility table.
- Made the home-screen integration start only on explicitly supported model and
  firmware combinations.
- Added a first-launch warning for supported combinations that still need a
  complete device test.
- Simplified release downloads to `KoboRoot.tgz`, checksums, and compatibility
  information.

## 0.5.8 - 2026-08-07

- Rebuilt the interface on the KOReader runtime.
- Added BokOPDS to the standard home navigation on the tested firmware.
- Added OPDS 1/2 browsing, search, bookmarks, pagination, language filters,
  single and multi-book downloads, safe filenames and library refresh.
- Added HTTPS certificate and host-name checks and kept catalog passwords bound
  to their catalog address.
- Added response and cache limits, partial-download cleanup, request
  cancellation, and safer installation checks.
- Added worker cleanup after crashes, a component inventory, and third-party
  license documentation.
- Removed the obsolete standalone C++ app, custom keyboard data and duplicate
  runtime binary from the local package path.
