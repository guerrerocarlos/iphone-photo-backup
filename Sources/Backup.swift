import Foundation
import CryptoKit
import Darwin

struct Receipt: Codable {
    let file: String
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

/// Reserve names atomically even when two workers have identically named files.
/// No file is ever opened for writing outside our private scratch directory.
actor Destination {
    nonisolated let root: URL
    private nonisolated let validated: BackupFolder
    private let journal: URL
    private var receipts = [String:Receipt]()
    private var journalError = false

    init(_ url: URL, source: URL?, receiptRoot: URL = URL.applicationSupportDirectory) throws {
        validated = try BackupFolder(url, source:source)
        let folder = validated.root
        root = folder
        let volume = try? folder.resourceValues(forKeys:[.volumeUUIDStringKey]).volumeUUIDString
        let id = SHA256.hash(data:Data((folder.path+"|"+(volume ?? "")).utf8)).hex
        journal = receiptRoot.appendingPathComponent("iPhone Photos Backup/Receipts/"+id+".jsonl")
        if let data = try? Data(contentsOf: journal, options: .mappedIfSafe) {
            for line in data.split(separator:10) {
                if let r = try? JSONDecoder().decode(Receipt.self,from:line), Kind.detect(r.file) != nil { receipts[r.key] = r }
            }
        }
    }

    nonisolated func check() throws { try validated.check() }

    private func record(_ item: Media, target: URL, size: Int64, hash: String) {
        guard let key = item.receipt else { return }
        let receipt = Receipt(file:target.lastPathComponent,size:size,hash:hash,key:key)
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

    private func publish(_ item: Media, staged: URL, size: Int64, hash: String) async throws -> Bool {
        let name = item.name as NSString
        var suffix = 1
        while true {
            try Task.checkCancellation()
            try check()
            let filename = suffix == 1 ? item.name : name.deletingPathExtension+"__"+String(suffix)+"."+name.pathExtension
            let target = root.appendingPathComponent(filename)
            var code = renamex_np(staged.path,target.path,UInt32(RENAME_EXCL)) == 0 ? 0 : errno
            if code == ENOTSUP || code == EINVAL {
                // Some removable file systems lack exclusive rename. Foundation
                // refuses existing destinations. Keep this inside the name lock.
                do { try FileManager.default.moveItem(at:staged,to:target); code = 0 }
                catch CocoaError.fileWriteFileExists { code = EEXIST }
            }
            if code == 0 {
                record(item,target:target,size:size,hash:hash)
                return true
            }
            guard code == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue:code) ?? .EIO) }
            if (try? Self.size(target)) == size, try Self.hash(target) == hash {
                record(item,target:target,size:size,hash:hash)
                return false
            }
            suffix += 1
        }
    }

    nonisolated func copy(_ item: Media, timeout: Duration, update: @escaping (Int64,Bool) -> Void) async throws -> Bool {
        try check()
        if case .file(let source) = item.input {
            let target = root.appendingPathComponent(item.name)
            if (try? Self.size(target)) == item.bytes, (try? Self.size(source)) == item.bytes {
                update(0,true)
                if try Self.hash(source) == Self.hash(target) { return false }
            }
        }
        if let key = item.receipt, let r = await receipts[key], r.size == item.bytes {
            let existing = root.appendingPathComponent(r.file)
            if (try? Self.size(existing)) == r.size {
                update(0,true)
                if try Self.hash(existing) == r.hash { return false }
            }
        }
        try Task.checkCancellation()
        let fm = FileManager.default
        let stage = root.appendingPathComponent(".ipb-"+UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:stage,withIntermediateDirectories:false)
        defer { try? fm.removeItem(at:stage) }
        let file = stage.appendingPathComponent(item.name)
        update(0,false)
        let originalHash = try await Transfer().run(item,in:stage,timeout:timeout) { update($0,false) }
        try Task.checkCancellation()
        let size = try Self.size(file)
        guard item.bytes == 0 || size == item.bytes else { throw Problem("Incomplete transfer.") }
        update(size,true)
        let hash = try Self.hash(file)
        if let originalHash, hash != originalHash { throw Problem("File verification failed.") }
        if let date = item.date { try? fm.setAttributes([.modificationDate:date,.creationDate:date],ofItemAtPath:file.path) }
        return try await publish(item,staged:file,size:size,hash:hash)
    }
}

enum Event {
    case began(Media,Int)
    case progress(Int,Int64,Bool)
    case finished(Media,Bool)
    case failed(Media,String,Bool)
    case retry
}

struct Backup {
    let catalog: Catalog
    let destination: Destination
    let workers: Int
    var timeout: Duration = .seconds(60)
    let emit: @MainActor (Event) -> Void

    private func process(_ item: Media, pass: Int) async -> Media? {
        await emit(.began(item,pass))
        do {
            let created = try await destination.copy(item,timeout:timeout) { bytes, checking in
                Task { @MainActor in emit(.progress(item.id,bytes,checking)) }
            }
            await emit(.finished(item,created))
            return nil
        } catch {
            if Task.isCancelled { return nil }
            await emit(.failed(item,error.localizedDescription,pass == 1))
            return item
        }
    }

    func run() async throws {
        var pending = catalog.items
        for pass in 0...1 where !pending.isEmpty {
            try Task.checkCancellation()
            if pass == 1 { await emit(.retry) }
            // Bound outstanding work as well as active downloads. A serial retry
            // gives older cameras a chance to recover from concurrent requests.
            pending = try await withThrowingTaskGroup(of: Media?.self) { group in
                var retry = [Media]()
                var iterator = pending.makeIterator()
                for _ in 0..<(pass == 0 ? max(1,min(8,workers)) : 1) {
                    if let item = iterator.next() { group.addTask { await process(item,pass:pass) } }
                }
                while let result = try await group.next() {
                    try Task.checkCancellation()
                    if let result {
                        try destination.check()
                        retry.append(result)
                    }
                    if let item = iterator.next() { group.addTask { await process(item,pass:pass) } }
                }
                return retry
            }
        }
    }
}
