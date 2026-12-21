# iPhone Photos Backup

Copy photos and videos from an iPhone, iPad, camera, SD card or folder to a drive on your Mac. The app prefers Apple File Conduit (AFC) on supported USB devices and uses Image Capture (PTP) or direct filesystem access for other sources. All transfers stay local and the app leaves the source files in place.

## Install with Homebrew

Requires macOS 14 or later on Apple Silicon. Paste this command into Terminal with [Homebrew](https://brew.sh/) installed.

```sh
brew install guerrerocarlos/tap/iphone-photo-backup && iphone-photo-backup
```

If Homebrew asks for trust, review the [formula](https://github.com/guerrerocarlos/homebrew-tap/blob/main/Formula/iphone-photo-backup.rb). On first launch, the app adds a shortcut to Applications, falling back to `~/Applications` when needed. Existing apps are preserved. The shortcut follows upgrades. Use **iPhone Photos Backup → Add to Applications** to restore it.

Quit the app before running `brew upgrade guerrerocarlos/tap/iphone-photo-backup`. To uninstall, run `brew uninstall guerrerocarlos/tap/iphone-photo-backup` and remove the shortcut.

You can also [download the disk image](https://github.com/guerrerocarlos/iphone-photo-backup/releases/latest/download/iPhone-Photos-Backup-arm64.dmg) and drag the app into Applications. Both builds are ad hoc signed and have no Apple notarization. macOS may block first launch.

[Releases and SHA-256 checksums](https://github.com/guerrerocarlos/iphone-photo-backup/releases) · [Setup guide](https://carlosguerrero.com/app/iphone-photo-backup)

![Sample backup showing one active movie transfer and live speeds](Assets/Preview.webp)

## Version and updates

The installed version appears at the bottom of **Sources**. The app checks the latest stable GitHub release at launch and hourly while open. A blue badge shows a newer version when one is available. Click the version to see release details, open GitHub, or check again. You can also choose **iPhone Photos Backup → Check for Updates…**.

The check sends no backup or device information. It never installs an update or interrupts a transfer. Offline backups work normally. Homebrew installations show the upgrade command when an update is available.

## Back up a device

1. Connect your iPhone by cable, unlock it and tap **Trust** if prompted. Keep it unlocked during the backup.
2. Select the device in **Sources**. Large libraries can take a while to appear. You can also select a mounted drive or choose a folder to scan its subfolders.
3. Choose a destination folder on a separate drive. Once both sides are ready, **Drive Speed** at the bottom of the window automatically tests any unmeasured connection.
4. Review the speeds, use **Test Both** if needed, then click **Start Backup** to copy your media. The app processes one file at a time for all sources. It finishes the entire source before retrying skipped or failed files.
5. Check the counts for copied, already saved and failed files. The percentage counts successfully saved or matched items. Review any issues and verify your backup before deleting originals yourself.

The bottom of **Sources** explains the current step and what to do next. It shows when a device needs unlocking, when the library is still loading, and when to choose a backup folder. During backup it explains copying, verification and retries. Afterward it points you to the backup in Finder or to **Issues** if a file needs attention.

The app copies the photos and videos that the device makes available to macOS. An iCloud-only original may be missing. Live Photo images and movies are separate files when the phone exposes both. Albums, edit sidecars and library databases are outside the backup. Folder scans skip hidden files, symlinks and package contents.

## iPhone and iPad connections

Select an unlocked, trusted USB device. The app matches the selected device by USB identity, checks its local media and tries a read-only sample. The selected row shows **AFC** or **PTP**. If identification is ambiguous, access fails, no usable files are listed or discovery makes no progress for ten seconds, the app uses Image Capture. Refresh retries automatic detection.

AFC reads local DCIM files and available full-size edits. Image Capture can expose a different set of items, particularly edits, bursts and companion videos. Neither method downloads cloud-only originals. An interrupted AFC connection keeps its own queue. Reconnect, unlock and refresh to continue. The app never changes protocols during a running backup.

**Continuing an older backup.** To resume an existing PTP queue exactly, Control-click the phone under Sources and choose **Use Image Capture (PTP)**, then choose the same destination. The first AFC backup into that folder can reread media to compare contents, even with different filenames. Matching SHA-256 hashes allow the app to reuse existing copies. The dedicated AFC trial and the standard app share AFC checkpoints. Run only one backup to a folder at a time.

## How files are organized

New photos and videos go under `YYYY/YYMMDD_EXT/` in the selected backup folder. The folder uses the uppercase extension. The original filename keeps its spelling.

```text
2026/
  261219_HEIC/IMG_0123.HEIC
  261219_MOV/IMG_0123.MOV
  261220_JPG/IMG_0124.jpg
```

The app prefers the capture day in EXIF or video metadata, preserving the recorded local day when available. Otherwise it uses the device date or the earlier available file creation or modification date in the Mac’s time zone. Undated files go under `0000/000000_EXT/`. Existing files from older flat backups stay where they are. The app checks matching names and contents there to avoid duplicates.

## Drive Speed

Use **Test Read** once the source scan finds a photo or video, even before choosing a destination. **Test Write** works as soon as you choose a backup folder, even without a source. It uses an 8 MiB temporary file when no source sample is available. Each button updates just its own result.

**Test Both** measures source read and destination write in MB/s. It reads up to 8 MiB from the largest listed photo or video and writes the same amount of random data to a temporary file on the backup drive. The write includes a flush and excludes data preparation. The test leaves your media untouched. Speeds are estimates and can vary with caching, device latency and other activity.

If either speed is below 10 MB/s, check the cables, try a direct USB port and click **Test Both**. If you disconnect a device, reselect it after reconnecting and choose the same backup folder to look for saved progress. You can still click **Start Backup** to proceed at the available speed. A slow result alone cannot identify a faulty cable.

During backup, **Drive Speed** shows a rolling five-second average for reads and writes, refreshed twice per second. For folders and AFC, these are the bytes read from the source and accepted by the destination. For PTP, the app estimates rates using Image Capture progress and the growing temporary file. Some devices report both together or in bursts, so rates can match or briefly drop to zero.

Verification and skipped files add no transfer bytes. Time spent checking files or waiting on a device still affects the average. Retries count the data transferred again. When the backup finishes or stops, the last speed test results return. You can run another test whenever copying is idle. Canceling a repeat test keeps the previous results. Changing one side clears its measurement and keeps the other result. A speed test never starts a backup or resets the transfer history.

Each measurement has a five-second deadline. The panel reports timeouts and unavailable measurements. Some cameras do not support partial reads. If no file size is available, only the 8 MiB write test runs. Samples smaller than 1 MiB are labeled and exempt from the slow-speed warning.

## Stop and resume

Click **Stop** beside the progress bar to cancel the current transfer. The app discards the partial copy and keeps completed files, progress counts and queued retries. Wait for **Backup stopped** before unplugging a device.

Click **Resume Backup** with the same source and destination still selected to continue from the interrupted file. That file starts over. Completed files stay counted and the live speed average starts fresh.

If **Paused for disk space** appears, free space on the backup drive and click **Resume Backup**. The current file keeps its place and retry count. Choosing another destination starts a separate backup.

After a refresh, disconnect or app restart, select the same source and backup folder on this Mac. When **Saved progress found** appears, check the count and **Up next** filename, then click **Resume Backup**. The app restores the original queue order, copied and matched counts, and pending retries. It includes new files it finds on the source.

The app stores progress for unfinished backups in `~/Library/Application Support/iPhone Photos Backup/Resume/`. Restoring requires a fresh source listing and a quick metadata check of saved copies. It skips unchanged files without reading their contents. Missing or changed copies and items without a reliable unique identity go through normal verification. For an interrupted backup started before 1.0.7 or without saved progress, start again with the same destination to check existing files.

After completion, **Back Up Again** does a full comparison. Use it if you want to recheck file contents, including changes that file size, timestamps and file identity cannot detect.

To resume from Terminal, quit the app, connect just the original camera or iPhone, unlock it and specify the existing backup folder with an absolute path.

```sh
iphone-photo-backup --args --resume-camera-backup "/Volumes/Backup/Photos"
```

The app scans the camera and checks the destination. It starts copying only if it finds matching unfinished progress and completes the usual checks. Normal launches still wait for you to click **Resume Backup**.

## Verification and retries

- If **no data arrives in the first 3 seconds** of a transfer, the app sets the file aside and moves on. Once data starts arriving, there is no limit on total transfer time. The inactivity limit after a transfer starts is 3 seconds for AFC and 60 seconds for other sources. An unavailable AFC connection interrupts the queue so it can be resumed after reconnecting. AFC leaves at least 5 GiB free beyond the next staged file.
- On a camera timeout the app asks both the camera and Image Capture to cancel. Some USB reads continue until macOS releases the device. During **Waiting for camera**, the next file keeps its full three seconds to start once Image Capture opens its temporary file or reports progress. If there is no response within 65 seconds, the backup pauses with an error. Reconnect the camera and resume with the same folder. The waiting file keeps its place and retry count.
- After the first pass, the app retries missed files once each, then gives any remaining files one final attempt. Each retry starts from the beginning with the same three-second check for the first data. The app discards partial copies.
- If files still fail, the app saves a timestamped `Failed Files … .txt` report in the backup folder with each source file and its last error. Open **Issues → Show Failed Files Report in Finder** to locate it. Successful backups leave previous reports in place and create no new report.
- Each transfer uses a private staging folder on the destination. The app checks file size when available and computes SHA-256. For disk and AFC sources it also compares the hash of the source stream with the staged copy.
- Within each dated folder, matching content under the same name is reused. Different content gets a suffix such as `IMG_0123__2.HEIC`. Existing files are never overwritten.
- For devices with stable identifiers, local receipts associate the device and file details with a saved name, size and hash. During a full comparison the app rechecks that hash before skipping a download. Without a matching receipt it may need to transfer the file again to compare contents. Receipts live in `~/Library/Application Support/iPhone Photos Backup/Receipts/` on this Mac.

## Build and test

Use a recent Swift toolchain and macOS SDK on an Apple Silicon Mac. The build bundles [libimobiledevice](https://libimobiledevice.org/) and its dynamic dependencies with their license files. End users do not need Homebrew for AFC. The [standalone trial](Scripts/AFC/README.md) remains available for testing.

```sh
brew install libimobiledevice
./test.sh
./build.sh --dmg
open "dist/iPhone Photos Backup.app"
```

The test suite uses temporary folders, a simulated two-phone AFC service and simulated Image Capture callbacks. For a hardware check, use a trusted phone with a known photo and video, interrupt a transfer, rerun into the same folder and verify the saved files. Run `Scripts/preview.sh` to render the interface with example data.

For a release, update `VERSION`, run the tests and build with `--dmg`. Attach the versioned ARM64 tarball, DMG, DMG checksum and `SHA256SUMS.txt` from `dist/` to the matching GitHub release tagged `v<VERSION>`. As soon as the release and its assets are public, start the shared tap update. It verifies the archive and checksum manifest and tests installation on macOS before updating the formula.

```sh
gh workflow run releases.yml --repo guerrerocarlos/homebrew-tap -f project=iphone-photo-backup
```

Wait for the [tap workflow](https://github.com/guerrerocarlos/homebrew-tap/actions/workflows/releases.yml) to succeed. Before marking any release complete, confirm the version in [Formula/iphone-photo-backup.rb](https://github.com/guerrerocarlos/homebrew-tap/blob/main/Formula/iphone-photo-backup.rb) matches the latest stable GitHub release. If the update fails, fix the cause and rerun it.
