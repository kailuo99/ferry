<p align="center">
  <img src="Sources/App/Assets.xcassets/AppIcon.appiconset/Drive-128-2x.png" width="88" height="88" alt="Ferry app icon">
</p>

<h1 align="center">Ferry - Disk Manager</h1>

<p align="center"><a href="README.md" lang="zh-Hans">简体中文</a> · <strong>English</strong></p>

<p align="center">Read and write NTFS drives in Finder. Drop files into Ferry to verify each copy after writing.</p>

<p align="center">
  <strong><a href="https://github.com/kailuo99/ferry/releases/latest">Download latest release</a>　｜　<a href="https://github.com/kailuo99/ferry/releases">Previous releases</a>　｜　<a href="https://ferry.yergoo.com/">Official website</a></strong>
</p>

<p align="center">
  <a href="https://ferry.yergoo.com/?lang=en#guide">Guide</a> ·
  <a href="https://ferry.yergoo.com/?lang=en#performance">Benchmarks</a> ·
  <a href="https://ferry.yergoo.com/?lang=en#faq">FAQ</a> ·
  <a href="#build-and-sign">Build from source</a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Documentation/transfer-en-dark.png">
    <img src="Documentation/transfer-en-light.png" width="460" alt="Ferry verifying files on the Travel Photos drive, with a file counter, transfer speed and Pause button. Sample data.">
  </picture>
</p>

Ferry lives in the Mac menu bar. Check free space, access permissions and drive health across external disks, USB drives and memory cards. You can still open or eject drives after closing the main window. Copies and verification run locally without an account.

**Requirements** · A Mac with Apple silicon running macOS 26.0 or later. The interface is available in Simplified Chinese and English.

**GitHub edition** · Download the app ending in `-arm64.zip` from [Releases](https://github.com/kailuo99/ferry/releases/latest). Unzip it and drag `Ferry.app` into Applications. If a DMG is available, you can also drag Ferry from the disk image. You can also [build from source](#build-and-sign).

**Updates** · Choose **Check for Updates…** from the gear menu or the menu bar. Ferry contacts GitHub for the latest stable release only when you ask. It sends no drive details or file paths. Select **Download Update** to download the installer in your browser. Finish transfers, safely eject drives mounted by Ferry and quit the app before replacing it.

**Mac App Store edition** · Once available in your region, search for “Ferry - Disk Manager” in the Mac App Store. The App Store handles updates for this edition.

## Getting started

1. **Connect a drive.** Click the drive name at the top of the window to switch drives. Check the format, free space and destination. Connecting another drive leaves your current copy destination in place.
2. **Enable NTFS if needed.** Open the gear menu, choose **File System Extensions…** and enable **Ferry NTFS** in System Settings. The extension uses FSKit and requires neither a kernel extension nor macFUSE. macOS handles the other supported formats directly.
3. **Open or copy files.** Choose **Open in Finder** to edit files. If Finder times out, click **Choose & Open** and select the root of the drive. For verified copies, drag files or folders into Ferry.
4. **Eject safely.** Wait for transfers to finish, close any open files and click **Eject**. Disconnect the drive once it disappears from the list. With just one volume mounted on the device, you can also select **Eject After Verification**.

## Supported formats

| Format | What to expect |
| --- | --- |
| NTFS | Once the drive passes its checks, edit files in Finder without reformatting. Choose access permissions per drive. |
| exFAT | Ferry checks Windows filename compatibility and estimates space using the drive’s allocation unit size. |
| FAT32 | The same space estimate applies. Ferry flags files of 4 GiB or larger before writing. |
| APFS, HFS+ | Keep valid Mac filenames. Case-sensitive volumes can hold both `Photo.JPG` and `photo.jpg`. |

### Choose an NTFS access mode

| Mode | When to use it | What it allows |
| --- | --- | --- |
| Read & Write | Everyday editing | Create, change and delete files. |
| Add Only | Adding photos to an archive | Protect existing files from replacement and deletion. New files lock once you finish writing and close them. |
| Read Only | Viewing or retrieving originals | Open files or copy them elsewhere. Writes are blocked. |

Ferry remembers your choice for each drive. New external NTFS data drives request write access once they pass the checks. Internal partitions and disk images default to read-only. These rules apply only to volumes mounted by the Ferry NTFS extension.

## Copy and verify files

To share photos with a Windows user, select an exFAT drive and drop your photo folder into Ferry. Copies go to the drive root by default. To change it, choose **Drive Root → Choose Destination Folder…**.

1. **Review filenames.** Ferry flags characters that Windows rejects, reserved names and naming conflicts. **Fix All & Copy** changes only the copies. You can also skip items. Skipping a folder skips everything inside it.
2. **Verify the copies.** Ferry computes a SHA-256 checksum for each regular file as it writes, then reopens the copy and reads it back to compare checksums. The window shows progress for copying, verification, final checks and delivery. Copies made directly in Finder skip these checks.
3. **Pause and resume.** Leave the originals and partial files in place. Reconnect the same drive and click **Resume**. Ferry checks the originals, destination and bytes already written. After restarting the App Store build, you may need to reselect the originals and destination folder.
4. **Export a report.** Click **Export Report** to save a JSON file with relative paths, sizes and SHA-256 checksums. The report counts skipped items and covers only files actually copied.

To check names without a drive connected, choose **Check Windows Filenames…** from the gear menu. This leaves your files untouched. Before copying, Ferry also checks for conflicts and long paths at the actual destination.

### Health and speed

Open **Health & Speed** to see the S.M.A.R.T. status reported by macOS. If the device or adapter supplies no data, drive health is unknown. Retrieve important files first if you see a hardware failure or NTFS warning.

- **Read and write tests** require at least 160 MiB of free space. Ferry writes and syncs a 128 MiB temporary file, reads it back, compares the contents and removes it.
- **Read-only tests** use a regular file of at least 8 MiB on the drive. Ferry reads up to the first 128 MiB without changing it. Speeds are in decimal MB/s and reflect the connection and caching.

## Troubleshooting and recovery

**An NTFS drive is read-only.** Ferry blocks writes if it detects Windows hibernation, a journal problem or a device error. Back up important files, follow the prompts to check the drive in Windows and shut Windows down fully before reconnecting it.

**Check an NTFS image.** Choose **Check & Recover → Check NTFS Image…** and select an unmounted raw image of a single partition (`.img`, `.raw` or `.ntfs`). Use a private folder on the internal drive with room for the entire partition. Images may contain deleted data.

Ferry works on a separate copy and checks the file system structure, file list and data stream digests before keeping a repaired image. Damaged files may be unrecoverable. The App Store build checks images you select. The default source build can also use **Check Copy…** on eligible read-only partitions and open repaired images read-only.

**A copy from your last transfer is damaged.** If you still have the originals and the recovery record, choose **Check & Recover → Restore Last Copy from Originals…**. Ferry creates a new folder on the internal drive, copies the files again and verifies them. By default it saves paths and checksums for the last successful transfer locally. You can turn this off and clear the record in the same menu. Keep a separate backup of important files.

## Build and sign

Install the full version of Xcode with the macOS 26 SDK or later on a Mac with Apple silicon. Run the following command from the repository root to compile the host app, FerryFS extension and FerryCheck utility without signing.

```sh
xcodebuild -project Ferry.xcodeproj -scheme Ferry \
  -configuration Debug -destination 'generic/platform=macOS' \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO DEVELOPMENT_TEAM= \
  REGISTER_WITH_LAUNCH_SERVICES=NO build
```

Run `swift build` to compile just the transfer, recovery and drive management modules. The unsigned build checks compilation only. To mount drives, open `Ferry.xcodeproj` in Xcode and configure signing.

1. The public project uses `org.example.ferry` as a placeholder. Select the same team for `Ferry`, `FerryFS` and `FerryCheck` and assign each target its own bundle ID.
2. Enable FSKit Module for `FerryFS`. The app and extension share an App Group. Its name in both entitlements files under [Config](Config) must match `QDSuite` in both property lists.
3. Update the extension bundle ID in [Hub.swift](Sources/App/Hub.swift). Safely eject volumes mounted by Ferry and quit any running copy. Select the `Ferry` scheme, then build and run.

## Source map

| Path | Contents |
| --- | --- |
| [Sources/App](Sources/App) | Main window, menu bar, drive selection, file access and speed tests |
| [Sources/Copy](Sources/Copy) | Filename checks, space estimates, transfers, resuming and verification |
| [Sources/Recovery](Sources/Recovery) | Partition images, repairs on working copies and validation |
| [Sources/Shared](Sources/Shared) | Access policy and drive state shared by the app and extension |
| [Driver](Driver) · [Vendor/NTFSCore](Vendor/NTFSCore) | FSKit file system extension and NTFS implementation |
| [Vendor/NTFSCheck](Vendor/NTFSCheck) | FerryCheck image checker |

## Roadmap

- Reduce the wait between connecting a drive and opening it in Finder.
- Speed up copying and verifying large batches of small files.
- Test more external drives used alternately on macOS and Windows.

## Support and license

[Support](https://ferry.yergoo.com/support.html#en) · [Privacy policy](https://ferry.yergoo.com/privacy.html#en) · [Report an issue](https://github.com/kailuo99/ferry/issues)

Include your macOS and Ferry versions, drive format and steps to reproduce the problem. Remove filenames, paths and drive serial numbers. Keep full reports and disk images private.

Ferry is licensed under [GNU GPL v2](LICENSE). The file system extension is based on [TT NTFS Native](Vendor/NTFSCore/UPSTREAM.md), and FerryCheck on [ntfsprogs-plus](Vendor/NTFSCheck/README.md). See [third-party notices](THIRD_PARTY.md) for upstream versions, credits and local changes.
