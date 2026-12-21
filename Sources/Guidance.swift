import Foundation

/// The progress card names the current step. The sidebar explains what comes next.
struct BackupGuidance {
    let title: String
    let icon: String
    let heading: String
    let detail: String

    init(_ title: String, _ icon: String, _ heading: String, _ detail: String) {
        self.title = title
        self.icon = icon
        self.heading = heading
        self.detail = detail
    }
}

extension Model {
    var status: String { guidance.title }

    var guidance: BackupGuidance {
        let phone = source?.icon == "iphone" || source?.icon == "ipad"
        if stopping {
            return .init("Stopping…", "stop.circle", "Finishing up",
                         "Keep both devices connected while the partial copy is removed. Completed files stay saved.")
        }
        if sourceState == .disconnected && !testing {
            return .init("Source disconnected", "cable.connector", "Reconnect the source",
                         "Select the source again and use the same backup folder. Saved progress will load automatically.")
        }
        if sourceState == .locked && phase != .complete {
            return .init("Waiting for access", "lock", "Unlock your device",
                         "Tap Trust if prompted. Keep the device unlocked so the app can read your photos and videos.")
        }
        if destinationLost && !testing {
            return .init("Destination disconnected", "externaldrive.badge.exclamationmark", "Reconnect the drive",
                         "Choose the same backup folder again. The app will look for saved progress.")
        }
        if running && active?.status == "Waiting" {
            return .init("Waiting for camera", "clock", "Finishing a cancelled read",
                         "The previous transfer is still closing. The next file keeps its full three seconds to start.")
        }
        switch phase {
        case .preparing:
            return .init("Preparing backup…", "folder", "Checking the destination",
                         "The app is opening the backup folder and reading records of previous copies.")
        case .resuming:
            return .init("Resuming backup…", "play.circle", "Continuing your backup",
                         "The interrupted file starts over. Completed files stay counted.")
        case .copying:
            return .init("Backing up", "arrow.down.doc", "Copying and checking",
                         (phone ? "Keep your device unlocked and connected. " : "Keep the source and backup drive connected. ") +
                         "If no data arrives in \(Backup.startTimeoutSeconds) seconds, the app skips the file and retries it at the end.")
        case .retrying:
            return .init("Retrying missed files", "arrow.clockwise", "Retry \(retryPass) of \(Backup.retryCount)",
                         "Once data starts arriving, large files can keep copying. The app saves a report of any files that still fail.")
        default: break
        }
        switch speedPhase {
        case .reading:
            return .init("Testing read speed…", "speedometer", "Testing the source",
                         "The app reads a small sample. You can review the speed below before starting a backup.")
        case .restoring:
            return .init("Looking for saved progress…", "clock.arrow.circlepath", "Restoring the queue",
                         "The app matches this source and folder to your last unfinished backup.")
        case .validating:
            return .init("Checking backup folder…", "folder", "Checking the destination",
                         "The app checks that it can write to this folder and that it’s outside the source.")
        case .writing:
            return .init("Testing write speed…", "speedometer", "Testing the destination",
                         "The app writes a temporary sample and removes it after the test. Backup won’t start automatically.")
        case .idle: break
        }
        if speedError != nil {
            return .init("Check the destination", "exclamationmark.triangle", "Check the backup folder",
                         "See Drive Speed for details. Choose a writable folder outside the source, then test again.")
        }
        if paused && needsSpace {
            return .init("Paused for disk space", "externaldrive.badge.exclamationmark", "Free space on the backup drive",
                         "Your progress is saved. Free space on this drive, then click Resume Backup. You can also choose another destination.")
        }
        if recovered {
            return .init("Saved progress found", "play.circle", "Continue your backup",
                         "Click Resume Backup to continue with the remaining files. An interrupted file starts over.")
        }
        if paused {
            return .init("Backup stopped", "pause.circle", "Resume when ready",
                         "Completed files are safe. Click Resume Backup to continue from the interrupted file.")
        }
        if case .failed(let message) = sourceState {
            return .init(message, "exclamationmark.triangle", "Can’t read the source",
                         "Check the connection and access permissions, then select the source again.")
        }
        if scanning {
            if transport == .afc {
                return .init("Reading device library…", "cable.connector", "Checking AFC access",
                             "Keep your device unlocked. If direct access is unavailable, the app will try Image Capture.")
            }
            if source?.url != nil {
                return .init("Finding photos and videos…", "folder", "Scanning folders",
                             "The app is looking through subfolders. The photo and video counts will appear when it finishes.")
            }
            return .init("Reading device library…", "photo.stack", "Finding photos and videos",
                         phone ? "Keep your device unlocked. Large libraries can take a few minutes to appear." :
                         "Keep the camera connected while the list loads. Large libraries can take a few minutes to appear.")
        }
        if sourceState == .newMedia && !attempted {
            return .init("New media available", "arrow.clockwise", "Refresh the library",
                         "Click Refresh beside Sources to include the latest photos and videos in your next backup.")
        }
        if phase == .interrupted {
            return .init("Backup interrupted", "exclamationmark.triangle", "Check the connection",
                         "Review Issues and check both drives. Click Back Up Again to check saved files and copy what’s missing.")
        }
        if phase == .complete {
            if failureReport != nil {
                return .init("Finished with issues", "exclamationmark.triangle", "Review the failed files",
                             "Open Issues to find the report in your backup folder. Back Up Again will retry missing files.")
            }
            if !issues.isEmpty {
                return .init("Finished with issues", "exclamationmark.triangle", "Review the issues",
                             "Open Issues to see what needs attention. Back Up Again checks saved files and retries missing ones.")
            }
            return .init("Backup complete", "checkmark.circle", "Review your backup",
                         "Click the folder icon to open your backup in Finder. The originals are still on the source.")
        }
        guard let source else {
            if devices.cameras.isEmpty && devices.volumes.isEmpty {
                return .init("Select a source to start", "cable.connector", "Connect a device",
                             "For an iPhone, connect the cable, unlock it and tap Trust if asked. You can also choose a folder.")
            }
            return .init("Select a source to start", "sidebar.left", "Choose a source",
                         "Select a device or drive above to find its photos and videos. You can also choose a folder.")
        }
        if total == 0 {
            return .init("No photos or videos found", source.icon, "Check the source",
                         issues.isEmpty ? "Choose another source or click Refresh after adding photos or videos." :
                         "Some locations couldn’t be read. Open Issues for details, then click Refresh.")
        }
        if output == nil {
            return .init("Choose a backup folder", "folder.badge.plus", "Choose where to save",
                         "Click Choose under Back Up To. Select a folder outside the source, preferably on another drive.")
        }
        if !canStart {
            return .init("Speed test canceled", "speedometer", "Finish the speed test",
                         "Click Test Both in Drive Speed. You can review the results before copying begins.")
        }
        if speeds.warning != nil {
            return .init("Ready to back up", "speedometer", "Review Drive Speed",
                         "Check the warning below. You can test again or click Start Backup to continue.")
        }
        return .init("Ready to back up", "play.circle", "Start when ready",
                     "Review Drive Speed, then click Start Backup. Copies are grouped by year, capture day and file type.")
    }
}
