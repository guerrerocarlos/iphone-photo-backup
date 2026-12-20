# Apple File Conduit developer tools

The standard app now detects AFC automatically. These separate tools force AFC for diagnostics. The app and trial use the same AFC checkpoint for a given phone and backup folder.

This separate Apple Silicon build uses a trusted USB connection through libimobiledevice. It reads local photos and videos in DCIM and looks for full-size edits in `PhotoData/Mutations/DCIM/*/*/Adjustments/FullSizeRender.*`. It opens files read-only. The layout can vary by iOS version. The counts can differ from Image Capture, especially for burst photos, edits and companion videos. Cloud-only originals, library metadata, albums and sidecars are outside this experiment.

## Run a backup

Connect exactly one unlocked, trusted iPhone or iPad. Quit the standard app before using the same destination. On a Mac with Homebrew and a Swift toolchain, run these commands from the repository root.

```sh
brew install libimobiledevice
Scripts/AFC/build.sh --app
open ".build/iPhone Photos Backup AFC.app"
```

Select **iPhone or iPad · AFC**, choose the backup folder and allow access if prompted. Start the backup when the speed checks finish. Full-size edited JPEGs run first. Stop and Resume work within the AFC queue. After a disconnect, reconnect, refresh the source and select the same destination.

AFC has its own checkpoint. The first pass reads each source again to verify its contents. The app checks the stream against a staged copy using SHA-256. Among previous flat or dated copies of the same size, only matching content is reused, even if the filename or date differs. Several identical files may refer to one existing copy. Other files use the standard dated folders and collision suffixes. The app checks for 5 GiB of free space beyond the next staged file. The Image Capture checkpoint remains available separately.

AFC uses three seconds of inactivity before and between chunks. If the connection stays busy or disconnects, the queue can stop for reconnection. Check the final counts and any failure report before relying on the backup. An open window updates local aggregate progress in `~/Library/Application Support/iPhone Photos Backup/afc-status.json` every ten seconds. Check the timestamp because the last snapshot persists after exit.

## Test without keeping copies

```sh
Scripts/AFC/build.sh
.build/afc-trial /absolute/path/to/scratch-parent
```

The trial samples each original and edited format by size and includes the largest file. It tests interruption and checkpoint recovery in the first multi-file batch when possible. Add `--all` before the path to verify the full catalog. Each batch uses temporary storage for up to 500 files and 1 GB, or a single larger file. The trial deletes the temporary copies after verification. Only the app above keeps a backup.
