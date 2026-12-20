import Foundation

@main struct Trial {
    static func group(_ item: Media) -> String {
        let prefix = item.name.hasPrefix("IMG_E") || item.name.contains("_edited.") ? "edited" : "original"
        return prefix + " " + (item.name as NSString).pathExtension.uppercased()
    }

    // Sample across the size distribution within each group. Include the
    // largest video explicitly and copy it in bounded chunks.
    static func sample(_ catalog: Catalog) -> Catalog {
        var result = Catalog(sourceID:catalog.sourceID)
        let groups = Dictionary(grouping:catalog.items,by:group)
        for key in groups.keys.sorted() {
            let sorted = groups[key]!.sorted { $0.bytes < $1.bytes }
            let count = min(sorted.count,16)
            for i in 0..<count { result.add(sorted[i*sorted.count/count]) }
        }
        if let largest = catalog.items.max(by:{ $0.bytes < $1.bytes }),
           !result.items.contains(where:{ $0.id == largest.id }) { result.add(largest) }
        return result
    }

    @MainActor static func main() async {
        setbuf(stdout,nil)
        do {
            let args = CommandLine.arguments
            let all = args.count == 3 && args[1] == "--all"
            guard (args.count == 2 || all), let path = args.last, path.hasPrefix("/") else {
                throw Problem("Usage: afc-trial [--all] /absolute/path/to/scratch-parent")
            }
            let start = ContinuousClock.now
            let catalog = try await Task.detached { try AFCReader().scan() }.value
            guard !catalog.items.isEmpty else { throw Problem("No media found.") }
            print("Scanned",catalog.items.count,"files,",catalog.bytes,"bytes in",ContinuousClock.now-start)
            let selected = all ? catalog : sample(catalog)
            let parent = URL(fileURLWithPath:path,isDirectory:true)
            let begin = ContinuousClock.now
            var batch = Catalog(sourceID:catalog.sourceID)
            var done = 0
            for item in selected.items {
                if !batch.items.isEmpty, batch.bytes + item.bytes > 1_000_000_000 || batch.items.count >= 500 {
                    try await verify(batch,in:parent,interrupt:done == 0)
                    done += batch.items.count
                    print("Progress",done,"of",selected.items.count)
                    batch = Catalog(sourceID:catalog.sourceID)
                }
                batch.add(item)
            }
            try await verify(batch,in:parent,interrupt:done == 0)
            print("Verified",selected.items.count,"files,",selected.bytes,"bytes in",ContinuousClock.now-begin)
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription+"\n").utf8))
            exit(1)
        }
    }

    // Keep scratch space bounded even if the phone holds more than the
    // destination can store. Each batch has its own journal and receipts.
    @MainActor static func verify(_ selected: Catalog, in parent: URL, interrupt: Bool) async throws {
        let free = try parent.resourceValues(forKeys:[.volumeAvailableCapacityKey]).volumeAvailableCapacity
        guard let free, Int64(free) > selected.bytes + 1_000_000_000 else {
            throw Problem("Not enough free space for the trial.")
        }
        let root = parent.appendingPathComponent(".afc-trial-"+UUID().uuidString,isDirectory:true)
        let fm = FileManager.default
        try fm.createDirectory(at:root,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        var cleaned = false
        defer { if !cleaned { try? fm.removeItem(at:root) } }
        let state = root.appending(path:"state")
        let folder = try BackupFolder(root,source:nil)
        let split = interrupt ? min(8,selected.items.count-1) : 0
        var verified = Set<Int>(), retries = 0
        var counts = [String:Int]()
        let begin = ContinuousClock.now
        for pass in 0...1 {
            let dest = try Destination(root,source:nil,receiptRoot:state)
            guard let plan = try ResumePlan.load(selected,folder:folder,state:state),
                  plan.copied + plan.existing == verified.count, plan.remaining.count + verified.count == selected.items.count else {
                throw Problem("Checkpoint mismatch.")
            }
            if pass == 1 { print("Resume restored",plan.copied + plan.existing,"verified files") }
            let job = Task {
                try await Backup(catalog:selected,destination:dest,plan:plan) { event in
                    switch event {
                    case .finished(let item,_):
                        verified.insert(item.id)
                        counts[group(item),default:0] += 1
                        if pass == 0 && verified.count == split { withUnsafeCurrentTask { $0?.cancel() } }
                    case .failed(_,let message,_): retries += 1; print("Failed attempt",message)
                    case .checkpointError(let message): print("Checkpoint error",message)
                    default: break
                    }
                }.run()
            }
            do { try await job.value }
            catch is CancellationError where pass == 0 && verified.count == split {}
            if split == 0 { break }
        }
        print("Verified",verified.count,"of",selected.items.count,"attempt failures",retries,"elapsed",ContinuousClock.now-begin)
        print("Counts",counts)
        guard verified.count == selected.items.count else { throw Problem("Incomplete AFC trial.") }
        try fm.removeItem(at:root)
        cleaned = true
        print("Bytes",selected.bytes,"largest",selected.items.map(\.bytes).max() ?? 0)
    }
}
