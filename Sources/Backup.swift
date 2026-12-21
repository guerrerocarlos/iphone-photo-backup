import Foundation
import CryptoKit
import Darwin

struct Receipt: Codable {
    let file: String
    let day: String? // Missing in flat backups made before 1.0.4.
    let size: Int64
    let hash: String
    let key: String
}

struct FolderID: Equatable {
    let volume: UInt64
    let inode: UInt64
    init(_ folder: URL) throws {
        let a = try FileManager.default.attributesOfItem(atPath:folder.path)
        guard a[.type] as? FileAttributeType == .typeDirectory, let device = a[.systemNumber] as? NSNumber,
              let number = a[.systemFileNumber] as? NSNumber else { throw Problem("Folder unavailable.") }
        volume = device.uint64Value
        inode = number.uint64Value
    }
}

/// Shared validation lets speed tests run without loading the backup receipts.
struct BackupFolder {
    let root: URL
    private let identity: FolderID

    init(_ url: URL, source: URL?) throws {
        let folder = url.resolvingSymlinksInPath().standardizedFileURL
        if let source {
            let path = source.resolvingSymlinksInPath().standardizedFileURL.path
            if path == folder.path || folder.path.hasPrefix(path+"/") {
                throw Problem("Choose a destination outside the source folder or drive.")
            }
        }
        root = folder
        identity = try FolderID(folder)
        guard FileManager.default.isWritableFile(atPath:folder.path) else { throw Problem("This destination is read-only.") }
    }

    func check() throws {
        guard try FolderID(root) == identity else { throw Problem("Destination changed. Choose it again.") }
    }
}

// A lost connection or low disk space affects the whole queue. Preserve
// the current item instead of charging every file a failed attempt.
struct BackupInterruption: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// Staging failures may surface as a Cocoa write error, a POSIX error or
/// a generic camera error. In the last case recheck the destination itself.
struct DestinationFull: LocalizedError {
    var errorDescription: String? { "Free space on the backup drive, then resume the backup." }

    static func matches(_ error: Error) -> Bool {
        if error is DestinationFull { return true }
        var cause = error as NSError
        for _ in 0..<8 {
            if cause.domain == NSPOSIXErrorDomain && cause.code == Int(ENOSPC) { return true }
            if cause.domain == NSCocoaErrorDomain && cause.code == NSFileWriteOutOfSpaceError { return true }
            guard let next = cause.userInfo[NSUnderlyingErrorKey] as? NSError else { break }
            cause = next
        }
        return false
    }
}

/// Reserve names atomically without overwriting existing files.
/// All media writes take place inside a private scratch directory.
actor Destination {
    nonisolated let root: URL
    nonisolated let validated: BackupFolder
    private let journal: URL
    private var receipts = [String:Receipt]()
    private var journalError = false

    // During a transport change, the same file may have a different name
    // or capture day. Index candidates once, but require a fresh hash match.
    private let candidates: [Int64:[SavedCopy]]?
    private let reserveBytes: Int64

    init(_ url: URL, source: URL?, receiptRoot: URL = URL.applicationSupportDirectory,
         reuseByContent: Bool = false, reserveBytes: Int64 = 0) throws {
        validated = try BackupFolder(url, source:source)
        let folder = validated.root
        root = folder
        self.reserveBytes = reserveBytes
        candidates = reuseByContent ? try Self.index(folder) : nil
        let volume = try? folder.resourceValues(forKeys:[.volumeUUIDStringKey]).volumeUUIDString
        let id = SHA256.hash(data:Data((folder.path+"|"+(volume ?? "")).utf8)).hex
        journal = receiptRoot.appendingPathComponent("iPhone Photos Backup/Receipts/"+id+".jsonl")
        if let data = try? Data(contentsOf: journal, options: .mappedIfSafe) {
            for line in data.split(separator:10) {
                try Task.checkCancellation()
                if let r = try? JSONDecoder().decode(Receipt.self,from:line), Kind.detect(r.file) != nil { receipts[r.key] = r }
            }
        }
    }

    private static func index(_ root: URL) throws -> [Int64:[SavedCopy]] {
        var result = [Int64:[SavedCopy]]()
        let files = try Catalog.disk(root)
        guard files.issues.isEmpty else { throw Problem("Cannot read all existing backup files.") }
        for item in files.items {
            guard case .file(let entry) = item.input else { continue }
            let url = entry.standardizedFileURL
            let parent = url.deletingLastPathComponent()
            var day: CaptureDay?
            if parent.path != root.path {
                let year = parent.deletingLastPathComponent().lastPathComponent
                let digits = year.prefix(2) + parent.lastPathComponent.prefix(6)
                guard let value = CaptureDay(digits:String(digits)),
                      try value.folder(under:root,name:item.name,create:false)?.path == parent.path else { continue }
                day = value
            }
            result[item.bytes,default:[]].append(SavedCopy(target:url,day:day,created:false))
        }
        return result
    }

    nonisolated func check() throws { try validated.check() }

    nonisolated func checkSpace(for size: Int64) throws {
        var stats = statfs()
        guard statfs(root.path,&stats) == 0 else {
            throw BackupInterruption("Cannot check available space on the backup drive.")
        }
        // A zero reserve still requires room for the file. Cameras can
        // report an unknown size, so even those files need a writable block.
        let free = Int64(stats.f_bavail) * Int64(stats.f_bsize)
        guard free - reserveBytes >= max(1,size) else { throw DestinationFull() }
    }

    func writeFailureReport(_ failures: [String]) throws -> URL {
        try check()
        let stamp = Date().ISO8601Format().replacingOccurrences(of:":",with:"-")
        let name = "Failed Files \(stamp) \(UUID().uuidString.prefix(8)).txt"
        let file = root.appendingPathComponent(name)
        let text = "iPhone Photos Backup — Failed files (\(failures.count))\n\n" + failures.joined(separator:"\n") + "\n"
        try Data(text.utf8).write(to:file,options:.withoutOverwriting)
        return file
    }

    private func record(_ item: Media, target: URL, day: CaptureDay?, size: Int64, hash: String) {
        guard let key = item.receipt else { return }
        let receipt = Receipt(file:target.lastPathComponent,day:day?.digits,size:size,hash:hash,key:key)
        receipts[key] = receipt
        guard !journalError else { return }
        do {
            let fm = FileManager.default
            try fm.createDirectory(at:journal.deletingLastPathComponent(),withIntermediateDirectories:true)
            if !fm.fileExists(atPath:journal.path) { try Data().write(to:journal,options:.withoutOverwriting) }
            let handle = try FileHandle(forWritingTo:journal)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf:JSONEncoder().encode(receipt)+Data([10]))
        } catch { journalError = true } // Rechecks existing data by content on the next run.
    }

    private nonisolated static func size(_ url: URL) throws -> Int64 {
        let a = try FileManager.default.attributesOfItem(atPath:url.path)
        guard a[.type] as? FileAttributeType == .typeRegular, let n = a[.size] as? NSNumber, n.int64Value > 0
        else { throw Problem("Empty or invalid file.") }
        return n.int64Value
    }
    private nonisolated static func hash(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom:url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let bytes = try handle.read(upToCount:1024*1024), !bytes.isEmpty {
            try Task.checkCancellation()
            hash.update(data:bytes)
        }
        return hash.finalize().hex
    }

    private nonisolated static func candidate(_ folder: URL, name: String, suffix: Int) -> URL {
        let base = name as NSString
        let filename = suffix == 1 ? name : base.deletingPathExtension+"__"+String(suffix)+"."+base.pathExtension
        return folder.appendingPathComponent(filename,isDirectory:false)
    }

    // Check both the original name and any occupied collision slots before recopying.
    private nonisolated static func match(in folder: URL, name: String, size: Int64,
                                          digest: () throws -> String) throws -> URL? {
        var suffix = 1
        while true {
            try Task.checkCancellation()
            let file = candidate(folder,name:name,suffix:suffix)
            guard FileManager.default.fileExists(atPath:file.path) else { return nil }
            if (try? Self.size(file)) == size, try digest() == Self.hash(file) { return file }
            suffix += 1
        }
    }

    private func publish(_ item: Media, staged: URL, day: CaptureDay, size: Int64, hash: String) throws -> SavedCopy {
        try Task.checkCancellation()
        try check()
        if let matches = candidates?[size] {
            for match in matches {
                try Task.checkCancellation()
                let name = match.target.lastPathComponent
                if let day = match.day, try day.folder(under:root,name:name,create:false) == nil { continue }
                guard (try? Self.size(match.target)) == size, try Self.hash(match.target) == hash else { continue }
                record(item,target:match.target,day:match.day,size:size,hash:hash)
                return match
            }
        }
        // Devices without a usable receipt may still match an older flat backup.
        switch item.input {
        case .file: break // Checked before streaming.
        case .camera, .custom:
            if let old = try Self.match(in:root,name:item.name,size:size,digest:{ hash }) {
                record(item,target:old,day:nil,size:size,hash:hash)
                return SavedCopy(target:old,day:nil,created:false)
            }
        }
        guard let folder = try day.folder(under:root,name:item.name,create:true) else {
            throw Problem("Unable to create the dated backup folder.")
        }
        var suffix = 1
        while true {
            try Task.checkCancellation()
            try check()
            let target = Self.candidate(folder,name:item.name,suffix:suffix)
            var code = renamex_np(staged.path,target.path,UInt32(RENAME_EXCL)) == 0 ? 0 : errno
            if code == ENOTSUP || code == EINVAL {
                // Some removable file systems lack exclusive rename. Foundation
                // refuses existing destinations. Keep this inside the name lock.
                do { try FileManager.default.moveItem(at:staged,to:target); code = 0 }
                catch CocoaError.fileWriteFileExists { code = EEXIST }
            }
            if code == 0 {
                record(item,target:target,day:day,size:size,hash:hash)
                return SavedCopy(target:target,day:day,created:true)
            }
            guard code == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue:code) ?? .EIO) }
            if (try? Self.size(target)) == size, try Self.hash(target) == hash {
                record(item,target:target,day:day,size:size,hash:hash)
                return SavedCopy(target:target,day:day,created:false)
            }
            suffix += 1
        }
    }

    nonisolated func copy(_ item: Media, timeout: Duration, meter: TransferMeter = TransferMeter(), update: @escaping (Int64,Bool) -> Void) async throws -> Bool {
        try await copyResult(item,timeout:timeout,meter:meter,update:update).created
    }

    nonisolated func copyResult(_ item: Media, timeout: Duration, meter: TransferMeter,
                                waiting: @escaping () -> Void = {},
                                update: @escaping (Int64,Bool) -> Void) async throws -> SavedCopy {
        try check()
        guard Kind.detect(item.name) != nil else { throw Problem("Invalid media name.") }
        var sourceDay: CaptureDay?
        if case .file(let source) = item.input {
            let day = try await CaptureDay.resolve(item,file:source)
            sourceDay = day
            if (try? Self.size(source)) == item.bytes {
                var sourceHash: String?
                let dated = try day.folder(under:root,name:item.name,create:false)
                for folder in [dated,root].compactMap({ $0 }) {
                    let found = try Self.match(in:folder,name:item.name,size:item.bytes) {
                        if let sourceHash { return sourceHash }
                        update(0,true)
                        let value = try Self.hash(source)
                        sourceHash = value
                        return value
                    }
                    if let found { return SavedCopy(target:found,day:folder == root ? nil : day,created:false) }
                }
            }
        }
        if let key = item.receipt, let r = await receipts[key], r.size == item.bytes {
            let folder: URL?
            if let digits = r.day {
                folder = try CaptureDay(digits:digits)?.folder(under:root,name:r.file,create:false)
            } else { folder = root }
            if let existing = folder?.appendingPathComponent(r.file), (try? Self.size(existing)) == r.size {
                update(0,true)
                if try Self.hash(existing) == r.hash {
                    return SavedCopy(target:existing,day:r.day.flatMap(CaptureDay.init),created:false)
                }
            }
        }
        try Task.checkCancellation()
        let fm = FileManager.default
        try checkSpace(for:item.bytes)
        let stage = root.appendingPathComponent(".ipb-"+UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:stage,withIntermediateDirectories:false)
        defer { try? fm.removeItem(at:stage) }
        let file = stage.appendingPathComponent(item.name)
        update(0,false)
        let transfer = Transfer(meter:meter,waiting:waiting)
        let originalHash = try await transfer.run(item,in:stage,timeout:timeout) { update($0,false) }
        try Task.checkCancellation()
        let size = try Self.size(file)
        transfer.accountForCompletion(size:size)
        guard item.bytes == 0 || size == item.bytes else { throw Problem("Incomplete transfer.") }
        update(size,true)
        let hash = try Self.hash(file)
        if let originalHash, hash != originalHash { throw Problem("File verification failed.") }
        if let date = item.date { try? fm.setAttributes([.modificationDate:item.modificationDate ?? date,.creationDate:date],ofItemAtPath:file.path) }
        let day: CaptureDay
        if let sourceDay { day = sourceDay }
        else { day = try await CaptureDay.resolve(item,file:file) }
        return try await publish(item,staged:file,day:day,size:size,hash:hash)
    }
}

enum Event {
    case began(Media,Int)
    case waitingForCamera(Int)
    case progress(Int,Int64,Bool)
    case finished(Media,Bool)
    case failed(Media,String,Bool)
    case failureReport(Result<URL,Error>)
    case checkpointError(String)
}

/// Keep the current pass and its position while the user stops a backup.
/// Only advance after the destination reports a result for this file.
actor Backup {
    static let startTimeoutSeconds = 3
    static let retryCount = 2
    private let destination: Destination
    private let timeout: Duration
    private let emit: @MainActor (Event) -> Void
    private var queues: [[Media]]
    private var failures: [String]
    private var next = 0
    private var pass = 0
    private var checkpoint: ResumePlan?

    init(catalog: Catalog, destination: Destination, timeout: Duration = .seconds(Backup.startTimeoutSeconds),
         plan: ResumePlan? = nil,
         emit: @escaping @MainActor (Event) -> Void) {
        checkpoint = plan
        queues = plan?.queues ?? [catalog.items] + Array(repeating:[],count:Self.retryCount)
        failures = plan?.issues ?? []
        self.destination = destination
        self.timeout = timeout
        self.emit = emit
    }

    private func persist(_ action: (inout ResumePlan) throws -> Void) async {
        guard var log = checkpoint else { return }
        do {
            try action(&log)
            checkpoint = log
        }
        catch {
            checkpoint = nil
            await emit(.checkpointError(error.localizedDescription))
        }
    }

    func run(meter: TransferMeter = TransferMeter()) async throws {
        try Task.checkCancellation()
        try checkpoint?.check()
        await persist { try $0.begin() }
        while pass < queues.count {
            try Task.checkCancellation()
            if next == queues[pass].count {
                queues[pass] = []
                next = 0
                pass += 1
                continue
            }
            let item = queues[pass][next]
            await emit(.began(item,pass))
            do {
                try Task.checkCancellation()
                let result = try await destination.copyResult(item,timeout:timeout,meter:meter,waiting:{ [emit] in
                    Task { @MainActor in emit(.waitingForCamera(item.id)) }
                }) { [emit] bytes, checking in
                    Task { @MainActor in emit(.progress(item.id,bytes,checking)) }
                }
                await persist { try $0.record(item,result:result) }
                await emit(.finished(item,result.created))
            } catch {
                // A blocked device has not attempted this file. Keep it at
                // the head of the queue, including across an app restart.
                if error is CameraDownloads.Unresponsive || error is BackupInterruption { throw error }
                // Stopping or losing the destination doesn't consume an attempt.
                try Task.checkCancellation()
                try destination.check()
                // Never exhaust the queue or remove its checkpoint on a full disk.
                if DestinationFull.matches(error) { throw DestinationFull() }
                try destination.checkSpace(for:item.bytes)
                let final = pass == Self.retryCount
                let reason = error.localizedDescription
                if final { failures.append(item.failureDescription(reason)) }
                else { queues[pass + 1].append(item) }
                await persist { try $0.missed(item,pass:pass,reason:reason) }
                await emit(.failed(item,reason,final))
            }
            next += 1
        }
        if !failures.isEmpty {
            do {
                let url = try await destination.writeFailureReport(failures)
                await emit(.failureReport(.success(url)))
            } catch {
                if DestinationFull.matches(error) { throw DestinationFull() }
                await emit(.failureReport(.failure(error)))
            }
        }
        await persist { try $0.finish() }
    }
}
