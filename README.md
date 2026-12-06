# MTP Finder

Browse a USB MTP device as a volume in macOS Finder. Copy files in either direction, create folders, rename items, and delete files where the device allows writes.

## Install

1. Download the ZIP for your Mac from [GitHub Releases](https://github.com/yokki-vans/macos-finder-mtp/releases/latest). Choose `arm64` for Apple silicon or `x86_64` for Intel. You can find the chip or processor name in **Apple menu → About This Mac**.
2. Extract the ZIP and move **MTP Finder.app** into **Applications**. The app requires macOS 14 or later and includes its own runtime and USB libraries.
3. Connect the device with a USB data cable, unlock it, and enable **File transfer (MTP)**. On a Nintendo Switch running DBI, choose **Run MTP responder**.
4. Open MTP Finder and choose **Connect**. Finder opens the volume. Under **Locations**, Finder may group the volume under `127.0.0.1`.
5. Wait for transfers to finish and choose **Eject** before disconnecting the cable.

Use **Demo Volume** to try the Finder workflow without a device. The demo starts fresh on every mount. You can select the app language in **System Settings → General → Language & Region → Applications**.

## Devices and file operations

- The underlying device controls which storage areas are readable, writable, or support moving items. On DBI, the SD card is writable. NAND, saves, and the album are read-only, and virtual game installation targets are hidden.
- Use Finder to copy between storage areas. The app rejects a direct move across storage areas so the source stays intact if the destination cannot accept the file.
- Transfers use temporary space on the Mac. A replacement also needs space for the new copy on the device until the original has been backed up. After an interrupted replacement, a file prefixed `MTP-recovery-` may contain the old data.
- If the device is missing, check the USB mode, unlock the device, and try a data-capable cable. If the device is busy, quit other MTP apps and retry. For DBI, the app can retry the USB connection when the macOS camera service has claimed the interface.

## How it works

The app opens the chosen device with libmtp and libusb. Finder connects to a WebDAV service on `127.0.0.1` with a fresh random credential per mount. The service does not listen on external interfaces and does not require a system extension or administrator access. The bundle includes all 44 macOS interface localizations.

## Build from source

Install Xcode Command Line Tools, then run the following on a Mac with internet access. The build fetches pinned dependencies and verifies their checksums. Sources and licenses for the bundled USB libraries are available alongside release downloads.

```sh
git clone https://github.com/yokki-vans/macos-finder-mtp.git
cd macos-finder-mtp
./build.sh
open "build/$(uname -m)/MTP Finder.app"
```

`MTP_FINDER_OUTPUT_DIR` overrides the output folder. `MTP_FINDER_ARCH` selects `arm64` or `x86_64`. Cross-building the Intel bundle on Apple silicon requires Rosetta to run the bundled Python during the build. Build locally with an ad-hoc signature or set `MTP_FINDER_SIGN_IDENTITY` to a Developer ID Application identity for distribution.

```sh
Tests/check-localizations.sh
Tests/smoke.sh "build/$(uname -m)/MTP Finder.app"
```

For a release, build with a Developer ID identity and use `Scripts/package.sh` to create the ZIP. Set `MTP_FINDER_NOTARY_PROFILE` to a configured `notarytool` Keychain profile to submit and staple the app before packaging.

## Third-party components

- [libmtp](https://github.com/libmtp/libmtp) and [libusb](https://github.com/libusb/libusb) are distributed under the LGPL. The app bundle includes their license texts, and the release includes their corresponding source archives.
- [Python Build Standalone](https://github.com/astral-sh/python-build-standalone), [WsgiDAV](https://github.com/mar10/wsgidav), [Cheroot](https://github.com/cherrypy/cheroot), and their dependencies ship with their license notices in the application bundle.
