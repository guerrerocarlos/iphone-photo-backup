import Foundation
import CryptoKit
import Darwin

/// Only a verified file at its original location can count towards restored progress.
/// No image or video data is read here. A changed file goes through normal verification.
private struct FileStamp: Codable, Equatable {
    let inode: UInt64
    let size: Int64
    let modified, changed: Int
    let modifiedNS, changedNS: Int

    init?(_ url: URL) {
        var info = stat()
        guard lstat(url.path,&info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else { return nil }
        inode = info.st_ino
        size = info.st_size
        modified = info.st_mtimespec.tv_sec
        modifiedNS = info.st_mtimespec.tv_nsec
        changed = info.st_ctimespec.tv_sec
        changedNS = info.st_ctimespec.tv_nsec
    }
}

struct SavedCopy {
    let target: URL
    let day: CaptureDay?
    let created: Bool
}

/// A local log per source and backup folder. Write the order once and append
/// only small results, so even an unexpected exit preserves completed work.
struct ResumePlan {
    private struct Saved: Codable {
        let name: String
        let day: String?
        let stamp: FileStamp
        let created: Bool
    }
    private enum Entry: Codable {
        case order([String])
        case saved(String,Saved)
        case retry(String,pass: Int?) // Older logs omit the pass for the first retry.
        case failed(String,String)
    }

    private let url: URL
    private let folder: BackupFolder
    private var order = [String]()
    private var saved = [String:Saved]()
    private var retries = [String:Int]()
    private var failures = [String:String]()
    private(set) var issues = [String]()
    private(set) var queues = Array(repeating:[Media](),count:Backup.retryCount + 1)
    var remaining: FlattenCollection<[[Media]]> { queues.joined() }
    private(set) var copied = 0, existing = 0
    private(set) var bytes: Int64 = 0
    private(set) var restored = false
    private var handle: FileHandle?
    private var canAppend = false

    private init(url: URL, folder: BackupFolder) {
        self.url = url
        self.folder = folder
    }

    static func load(_ catalog: Catalog, folder: BackupFolder, state: URL) throws -> ResumePlan? {
        guard let source = catalog.sourceID else { return nil }
        let volume = try? folder.root.resourceValues(forKeys:[.volumeUUIDStringKey]).volumeUUIDString
        let id = SHA256.hash(data:Data([source,volume ?? "",folder.root.path].joined(separator:"\0").utf8)).hex
        let url = state.appending(path:"iPhone Photos Backup/Resume/"+id+".jsonl")
        var plan = ResumePlan(url:url,folder:folder)
        var index = [String:Media]()
        var ambiguous = Set<String>()
        for item in catalog.items {
            try Task.checkCancellation()
            guard let key = item.resumeKey else { continue }
            if index.updateValue(item,forKey:key) != nil { ambiguous.insert(key) }
        }
        for key in ambiguous { index[key] = nil }
        guard !index.isEmpty else { return nil }
        if let data = try? Data(contentsOf:url,options:.mappedIfSafe) {
            let decoder = JSONDecoder()
            var previous = [String]()
            for line in data.split(separator:10) {
                try Task.checkCancellation()
                guard let entry = try? decoder.decode(Entry.self,from:line) else { continue }
                switch entry {
                case .order(let keys): previous = keys
                case .saved(let key,let file): plan.saved[key] = file
                case .retry(let key,let pass):
                    let next = pass ?? 1
                    if (1...Backup.retryCount).contains(next) { plan.retries[key] = next }
                case .failed(let key,let message): plan.failures[key] = message
                }
            }
            // Rebind to the new Image Capture objects. Numeric IDs and the order
            // returned by the device may be entirely different after reconnecting.
            var repair = [Media]()
            var folders = [String:URL]()
            for key in previous {
                try Task.checkCancellation()
                guard let item = index.removeValue(forKey:key) else { continue }
                plan.restored = true
                plan.order.append(key)
                if let file = plan.saved[key] {
                    plan.retries[key] = nil
                    if file.stamp.size == item.bytes && matches(file,root:folder.root,folders:&folders) {
                        if file.created { plan.copied += 1 } else { plan.existing += 1 }
                        plan.bytes += item.bytes
                    } else {
                        plan.saved[key] = nil
                        repair.append(item)
                    }
                } else if let reason = plan.failures[key] {
                    plan.issues.append(item.failureDescription(reason))
                } else {
                    plan.queues[plan.retries[key] ?? 0].append(item)
                }
            }
            // On a normal resume just reopen the log. Compact it only if the
            // library changed, a copy needs repair, or the last line was torn.
            plan.canAppend = repair.isEmpty && index.isEmpty && previous == plan.order && data.last == 10
            plan.queues[0] += repair
            try folder.check()
        }
        // New, changed or ambiguous files must never be silently skipped.
        for item in catalog.items {
            try Task.checkCancellation()
            if let key = item.resumeKey, !ambiguous.contains(key) {
                guard index.removeValue(forKey:key) != nil else { continue }
                plan.order.append(key)
                plan.saved[key] = nil
                plan.failures[key] = nil
                plan.retries[key] = nil
            }
            plan.queues[0].append(item)
        }
        return plan
    }

    private static func matches(_ file: Saved, root: URL, folders: inout [String:URL]) -> Bool {
        guard Kind.detect(file.name) != nil else { return false }
        var parent = root
        if let digits = file.day {
            let key = digits + "_" + (file.name as NSString).pathExtension.uppercased()
            if let cached = folders[key] { parent = cached }
            else {
                guard let day = CaptureDay(digits:digits),
                      let dir = try? day.folder(under:root,name:file.name,create:false) else { return false }
                folders[key] = dir
                parent = dir
            }
        }
        return FileStamp(parent.appendingPathComponent(file.name)) == file.stamp
    }

    func check() throws { try folder.check() }

    private static func line(_ entry: Entry) throws -> Data {
        try JSONEncoder().encode(entry) + Data([10])
    }

    mutating func begin() throws {
        guard handle == nil else { return }
        if !canAppend {
            try FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
            var data = try Self.line(.order(order))
            for key in order {
                if let file = saved[key] { data += try Self.line(.saved(key,file)) }
                else if let reason = failures[key] { data += try Self.line(.failed(key,reason)) }
                else if let pass = retries[key] { data += try Self.line(.retry(key,pass:pass)) }
            }
            try data.write(to:url,options:.atomic)
        }
        let writer = try FileHandle(forWritingTo:url)
        try writer.seekToEnd()
        handle = writer
        // The backup actor owns the queue from here on.
        order = []; saved = [:]; retries = [:]; failures = [:]; queues = []
    }

    func record(_ item: Media, result: SavedCopy) throws {
        guard let key = item.resumeKey, let handle else { return }
        guard let stamp = FileStamp(result.target), stamp.size == item.bytes else { return }
        let file = Saved(name:result.target.lastPathComponent,day:result.day?.digits,stamp:stamp,created:result.created)
        try handle.write(contentsOf:Self.line(.saved(key,file)))
    }

    func missed(_ item: Media, pass: Int, reason: String) throws {
        guard let key = item.resumeKey, let handle else { return }
        let entry: Entry = pass == Backup.retryCount ? .failed(key,reason) : .retry(key,pass:pass + 1)
        try handle.write(contentsOf:Self.line(entry))
    }

    func finish() throws {
        try handle?.close()
        try FileManager.default.removeItem(at:url)
    }
}
