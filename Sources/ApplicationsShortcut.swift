import Foundation
import Darwin

/// Only the app from the stable formula should offer a Homebrew shortcut.
struct ApplicationsShortcut {
    private struct Receipt: Decodable {
        struct Source: Decodable { let tap: String; let spec: String }
        let source: Source
    }

    private let bundle: URL
    private let target: URL

    init?(app: URL = Bundle.main.bundleURL) {
        bundle = app.resolvingSymlinksInPath()
        let keg = bundle.deletingLastPathComponent()
        let rack = keg.deletingLastPathComponent()
        let cellar = rack.deletingLastPathComponent()
        let prefix = cellar.deletingLastPathComponent()
        guard bundle.lastPathComponent == "iPhone Photos Backup.app",
              rack.lastPathComponent == "iphone-photo-backup", cellar.lastPathComponent == "Cellar",
              FileManager.default.isExecutableFile(atPath:prefix.appending(path:"bin/brew").path),
              let data = try? Data(contentsOf:keg.appending(path:"INSTALL_RECEIPT.json")),
              let receipt = try? JSONDecoder().decode(Receipt.self,from:data),
              receipt.source.tap == "guerrerocarlos/tap", receipt.source.spec == "stable" else { return nil }
        target = prefix.appending(path:"opt/iphone-photo-backup/iPhone Photos Backup.app")
    }

    func install(automatic: Bool, system: URL = URL(filePath:"/Applications"),
                 personal: URL = FileManager.default.homeDirectoryForCurrentUser.appending(path:"Applications"),
                 defaults: UserDefaults = .standard) throws {
        let key = "HomebrewApplicationsShortcutCreated"
        if automatic && defaults.bool(forKey:key) { return }
        let fm = FileManager.default
        guard target.resolvingSymlinksInPath().path == bundle.path, fm.fileExists(atPath:bundle.path)
        else { throw Problem("Open the current Homebrew version to restore the shortcut.") }

        let shared = system.appending(path:bundle.lastPathComponent)
        let local = personal.appending(path:bundle.lastPathComponent)
        for link in [shared, local] where (try? fm.destinationOfSymbolicLink(atPath:link.path)) == target.path {
            defaults.set(true, forKey:key)
            return
        }
        // symlink never overwrites an existing app, file or dangling link.
        func create(_ link: URL) throws {
            guard symlink(target.path,link.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO)
            }
            defaults.set(true, forKey:key)
        }
        do { try create(shared) }
        catch let error as POSIXError where [.EACCES, .EPERM, .EROFS, .ENOENT].contains(error.code) {
            try fm.createDirectory(at:personal,withIntermediateDirectories:true)
            try create(local)
        }
    }
}
