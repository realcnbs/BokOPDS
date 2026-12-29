# <img src="assets/menu-book-active.svg" width="36" height="36" alt=""> BokOPDS

BokOPDS lets you browse OPDS catalogs and download books from the standard
home screen on supported Kobo e-readers. It does not install a separate reading
app or replace the built-in library.

[Website](https://bokopds.com/) ·
[Latest release](https://github.com/realcnbs/BokOPDS/releases/latest) ·
[Supported devices](COMPATIBILITY.md)

**Using a PocketBook?** Try [PokOPDS](https://github.com/realcnbs/PokOPDS), the PocketBook OS version of BokOPDS.

<p align="center">
  <img src="docs/assets/screenshots/feed.png" width="520"
       alt="BokOPDS showing sections in an OPDS catalog">
</p>

## Before you install

BokOPDS is currently tested on a Kobo Elipsa 2E running firmware
`4.38.23697`. Check [Supported devices](COMPATIBILITY.md) before downloading.
If your exact model and firmware are not marked **Device tested** or
**Community tested**, do not install the release yet.

Installing changes system files on the reader. Back up important books and
settings, charge the reader, and do not disconnect it while an update is being
installed.

## Install

1. Open the [latest release](https://github.com/realcnbs/BokOPDS/releases/latest)
   and download `KoboRoot.tgz`.
2. Connect the reader to your computer and open the `.kobo` folder.
3. **Never overwrite a pending stock update.** If `.kobo/KoboRoot.tgz` already
   exists, eject the reader and let that update finish before continuing.
4. Copy the downloaded `KoboRoot.tgz` into `.kobo`.
5. Safely eject the reader. It will install the update and restart.

On a supported device, **BokOPDS** will appear in the standard home navigation.
The complete guide also explains checksum verification and uninstalling:
[Installation guide](docs/DEVICE_INSTALLATION.md).

## Update BokOPDS

If you're upgrading from v0.5.11 or earlier, [install v0.6.0 or later over USB](#install)
to get the updater.

Open **Settings → App updates → Check for updates**. If a compatible
release is available, choose **Download and install** and confirm. Only
BokOPDS restarts. Books, catalogs and preferences stay in place.

**Check automatically** is off by default. When enabled, it checks GitHub
once a day on launch if Wi-Fi is already connected. Installation always
requires confirmation.

Changes to the Kobo integration or reader runtime still require a
[manual update](docs/DEVICE_INSTALLATION.md). To restore an older version,
follow the [USB rollback steps](docs/DEVICE_INSTALLATION.md#usb-rollback).

<p align="center">
  <img src="docs/assets/screenshots/preferences.png" width="40%"
       alt="Preferences with the App updates button at the bottom">
  <img src="docs/assets/screenshots/app-updates.png" width="40%"
       alt="App updates with a manual check button and optional daily checks">
</p>

## What you can do

- Add OPDS 1 and OPDS 2 catalogs.
- Browse, search, and move between catalog pages.
- Bookmark a catalog page and return to it later.
- Choose preferred book languages.
- Download one book or select several across pages.
- [Convert EPUB downloads to KEPUB](#convert-epub-to-kepub) (`.kepub.epub`) directly on the reader.
- Add completed downloads to the built-in library.
- Use English and Russian keyboard layouts.

### Convert EPUB to KEPUB

Choose **Download as KEPUB** on a book's details page, or select **Convert
EPUBs to KEPUB** when downloading several books. To make conversion the
default, turn on **Convert EPUB to KEPUB** in Settings. You can follow the
progress chapter by chapter or cancel before it finishes.

<p align="center">
  <img src="docs/assets/screenshots/detail.png" width="32%"
       alt="Pride and Prejudice with Download EPUB and Download as KEPUB options">
  <img src="docs/assets/screenshots/download-books.png" width="32%"
       alt="Two selected books with KEPUB conversion enabled">
  <img src="docs/assets/screenshots/kepub-progress.png" width="32%"
       alt="KEPUB conversion at chapter 8 of 18 with a cancel button">
</p>

### Download limits and safety

BokOPDS accepts EPUB, KEPUB, PDF, MOBI, FB2, HTML and TXT. A ZIP download
must contain a single FB2, HTML or TXT document. The app checks files before
adding them to the library. It rejects detected scripts in ebook markup,
so some interactive books won't download. Use catalogs you trust. These
checks cannot guarantee that a book is safe to open.

EPUB and KEPUB files can have up to 4,096 ZIP entries, 2 MiB per XML package
document, 8 MiB per resource and 256 MiB each for the download and expanded
book. **Download as KEPUB** converts EPUBs on the reader and limits source
chapters to 2 MiB. **Download EPUB** saves the original after validation.
Standalone FB2 and HTML documents and documents inside ZIP files are
limited to 8 MiB.

BokOPDS reserves 64 MiB of free space for the reader when saving books or app updates.
During conversion, the original EPUB and the new KEPUB must both fit.

### Catalog connections

Configure Wi-Fi in the standard Kobo interface before opening BokOPDS.
Local HTTPS catalogs work without public internet access if the reader can
reach the server and verify its certificate. Enter the username and password
in their separate fields. Anyone with access to the reader's storage can read
saved credentials.

When you open a book's details, covers from the catalog load automatically.
If the cover link or a redirect points to another server, BokOPDS asks before
contacting it. Choose **Skip** to keep browsing without sharing your IP address
and cover request with that server. **Load cover** applies only to this request.

If a catalog or search takes 15 seconds, BokOPDS asks whether to keep waiting.
Choose **Wait longer** within 15 seconds to keep the same request running.
The prompt returns after another 30 seconds. You can cancel at any time.
Each request stops after three minutes at most.

## Need help?

- Check whether your reader is listed in [Supported devices](COMPATIBILITY.md).
- Read the [installation and uninstall guide](docs/DEVICE_INSTALLATION.md).
- [Open an issue](https://github.com/realcnbs/BokOPDS/issues) if something does
  not work. Do not include serial numbers, catalog passwords, or private catalog
  addresses.

## Developers

Build instructions, emulator setup, tests, project structure, and release tools
are in [DEVELOPING.md](DEVELOPING.md).

## License and credits

BokOPDS is community software licensed under `AGPL-3.0-or-later`. It is not
affiliated with or endorsed by Rakuten Kobo, KOReader, or the OPDS
specification maintainers.

See [THIRD_PARTY.md](THIRD_PARTY.md) for the open-source projects included in
BokOPDS and their licenses.
