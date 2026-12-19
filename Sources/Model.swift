import SwiftUI

func sizeText(_ n: Int64) -> String {
    ByteCountFormatter.string(fromByteCount:n,countStyle:.file)
}

struct Activity: Identifiable {
    let id: Int
    let name: String
    let kind: Kind
    let size: Int64
    var bytes: Int64 = 0
    var status: String = "Copying"
    var problem = false
    init(_ item: Media) {
        id = item.id; name = item.name; kind = item.kind; size = item.bytes
    }
}

@MainActor final class Model: ObservableObject {
    let devices = Devices()
    @Published var source: Device?
    @Published var output: URL?
    @Published var space: Int64?
    @Published var scanning = false
    @Published var catalog = Catalog()
    @Published var status = "Select a device to start"
    @Published var running = false
    @Published var stopping = false
    @Published private(set) var paused = false
    private var session: Backup?
    @Published var attempted = false
    @Published var showIssues = false
    enum SpeedTarget { case read, write, both }
    enum SpeedPhase: Equatable { case idle, reading, writing(SpeedSample?) }
    @Published private(set) var speedPhase: SpeedPhase = .idle
    @Published var speeds = SpeedReport()
    @Published var liveSpeeds = SpeedReport()
    @Published private(set) var speedError: String?
    private var speedJob: Task<Void,Never>?
    var testing: Bool { speedPhase != .idle }
    var canTestRead: Bool { source != nil && !running && !testing && !scanning && total > 0 }
    var canTestWrite: Bool { output != nil && !running && !testing }
    var canTestBoth: Bool { canTestRead && canTestWrite }
    var canStart: Bool { canTestBoth && speeds.read != nil && speeds.write != nil && speedError == nil }
    private(set) var active: Activity?
    private(set) var recent = [Activity]()
    private(set) var issues = [String]()
    private(set) var copied = 0, existing = 0, failed = 0
    private(set) var bytes: Int64 = 0
    private var scan: Task<Catalog, Error>?
    private var job: Task<Void,Never>?
    private var generation = UUID()
    private var lastUpdate = ContinuousClock.now
    private var activity: NSObjectProtocol?
    private var stopReason = "Stopped"
    var done: Int { copied + existing }
    var total: Int { catalog.items.count }
    var fraction: Double { total == 0 ? 0 : Double(done)/Double(total) }
    var rows: [Activity] { active.map { [$0] + recent } ?? recent }
    var summary: String { "\(copied) copied   ·   \(existing) already saved   ·   \(failed) failed" }

    func start() {
        devices.didLose = { [weak self] key in
            guard let self else { return }
            func affected(_ url: URL?) -> Bool {
                guard let path = url?.path else { return false }
                return path == key || path.hasPrefix(key+"/")
            }
            if self.source?.id == key || affected(self.source?.url) {
                self.disconnected("Source disconnected")
                self.clearRead()
                self.generation = UUID()
                self.scan?.cancel()
                self.scanning = false
                self.source = nil
                self.status = "Source disconnected"
            }
            if affected(self.output) {
                self.disconnected("Destination disconnected")
                self.clearWrite()
                self.output = nil; self.space = nil
                self.status = "Destination disconnected"
            }
        }
        devices.status = { [weak self] text in
            guard let self, !self.running, !self.paused else { return }
            self.status = text
        }
        devices.didCatalog = { [weak self] items,id in
            guard let self, self.source?.camera != nil, !self.running, !self.paused else { return }
            self.read { try Catalog.camera(items,device:id) }
        }
        devices.start()
    }

    func choose(input: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = !input
        panel.allowsMultipleSelection = false
        panel.title = input ? "Select a source folder" : "Choose a backup folder"
        panel.message = input ? "Include photos and videos from subfolders." : "Choose a folder outside the source. Copies are grouped by year, capture day and extension, for example 2026/261219_HEIC."
        panel.prompt = input ? "Select" : "Use Folder"
        if !input { panel.directoryURL = output }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if input { select(Device(id:"folder",name:url.lastPathComponent,icon:"folder",url:url)) }
        else { setDestination(url) }
    }

    func setDestination(_ url: URL) {
        guard !running else { return }
        clearWrite()
        output = url.resolvingSymlinksInPath()
        updateSpace()
        if attempted { reset(); status = "Ready to back up" }
        testSpeed(missingOnly:true)
    }

    func select(_ device: Device) {
        guard !running else { return }
        generation = UUID()
        scan?.cancel()
        clearRead()
        catalog = Catalog()
        reset()
        source = device
        scanning = true
        status = device.camera == nil ? "Finding photos and videos…" : "Reading device library…"
        devices.open(device.camera)
        if let url = device.url { read { try Catalog.disk(url) } }
    }

    private func read(_ load: @escaping () throws -> Catalog) {
        scan?.cancel()
        clearRead()
        scanning = true
        let token = UUID()
        generation = token
        let task = Task.detached(priority:.userInitiated) { try load() }
        scan = task
        Task {
            let result = await task.result
            guard token == generation else { return }
            scanning = false
            switch result {
            case .success(let catalog):
                self.catalog = catalog
                issues = catalog.issues
                status = total > 0 ? "Ready to back up" : "No photos or videos found"
                testSpeed(missingOnly:true)
            case .failure(let error): status = error.localizedDescription
            }
        }
    }

    private func updateSpace() {
        let url = output
        space = nil
        Task {
            let value = await Task.detached {
                try? url?.resourceValues(forKeys:[.volumeAvailableCapacityKey]).volumeAvailableCapacity
            }.value
            if output == url { space = value.map(Int64.init) }
        }
    }

    private func reset() {
        session = nil; paused = false
        attempted = false
        active = nil; recent = []; issues = catalog.issues
        copied = 0; existing = 0; failed = 0; bytes = 0
    }

    func event(_ event: Event) {
        switch event {
        case .began(let item,_): active = Activity(item)
        case .progress(let id,let n,let checking):
            guard active?.id == id else { return }
            active?.bytes = n
            active?.status = checking ? "Checking" : "Copying"
        case .finished(let item,let created):
            if created { copied += 1 } else { existing += 1 }
            bytes += item.bytes
            var row = active ?? Activity(item)
            active = nil
            row.status = created ? "Copied" : "Already saved"
            recent.insert(row,at:0)
        case .failed(let item,let message,let final):
            var row = active ?? Activity(item)
            active = nil
            row.status = final ? "Failed" : "Retry queued"
            row.problem = true
            if final { failed += 1; issues.append(item.name + " — " + message) }
            recent.insert(row,at:0)
        case .retry:
            recent.removeAll { $0.problem }
            status = "Retrying missed files"
        }
        if recent.count > 20 { recent.removeLast() }
        if ContinuousClock.now - lastUpdate > .milliseconds(90) {
            lastUpdate = .now
            objectWillChange.send()
        }
    }

    func cancelSpeedTest() {
        speedJob?.cancel()
        speedJob = nil
        speedPhase = .idle
    }

    private func clearRead() {
        cancelSpeedTest()
        speeds.read = nil
        speedError = nil
    }

    private func clearWrite() {
        cancelSpeedTest()
        speeds.write = nil
        speedError = nil
    }

    func testSpeed(_ target: SpeedTarget = .both, missingOnly: Bool = false) {
        switch target {
        case .read: guard canTestRead else { return }
        case .write: guard canTestWrite else { return }
        case .both: guard canTestBoth else { return }
        }

        // A destination-only probe uses the default sample even during a source scan.
        let waitingForScan = scanning
        let snapshot = canTestRead ? catalog : Catalog()
        let sourceURL = source?.url, destination = output
        let measureRead = target != .write && (!missingOnly || speeds.read == nil)
        let measureWrite = target != .read && (!missingOnly || speeds.write == nil)
        speedPhase = measureRead ? .reading : .writing(speeds.read)
        speedJob = Task {
            var result = speeds
            do {
                if measureRead {
                    result.read = try await SpeedCheck.read(snapshot)
                    try Task.checkCancellation()
                }
                if target != .read, let destination {
                    // Validate the pair even when reusing a standalone write result.
                    let folder = try await Task.detached {
                        try BackupFolder(destination,source:sourceURL)
                    }.value
                    try Task.checkCancellation()
                    if measureWrite {
                        speedPhase = .writing(result.read)
                        result.write = try await SpeedCheck.write(snapshot,destination:folder)
                        try Task.checkCancellation()
                    }
                    speedError = nil
                }
                speeds = result
            } catch {
                guard !Task.isCancelled else { return }
                result.write = nil
                speeds = result
                speedError = error.localizedDescription
            }
            speedPhase = .idle
            speedJob = nil
            // The source catalog may have arrived during a standalone write test.
            if waitingForScan && canTestBoth && speedError == nil { testSpeed(missingOnly:true) }
        }
    }

    func run() {
        guard canStart, let output, let source else { return }
        let resuming = paused
        if !resuming { reset() }
        paused = false
        running = true; stopping = false
        attempted = true
        status = resuming ? "Resuming backup…" : "Preparing backup…"
        activity = ProcessInfo.processInfo.beginActivity(options:[.userInitiated,.idleSystemSleepDisabled],reason:"Backing up photos and videos")
        let snapshot = catalog
        job = Task {
            defer {
                if let activity { ProcessInfo.processInfo.endActivity(activity) }
                activity = nil
                job = nil
                active = nil
                running = false; stopping = false
                liveSpeeds = SpeedReport()
                updateSpace()
            }
            do {
                try Task.checkCancellation()
                let backup: Backup
                if let session {
                    backup = session
                } else {
                    let prepare = Task.detached { try Destination(output,source:source.url) }
                    let destination = try await withTaskCancellationHandler {
                        try await prepare.value
                    } onCancel: { prepare.cancel() }
                    try Task.checkCancellation()
                    backup = Backup(catalog:snapshot,destination:destination) { [weak self] in self?.event($0) }
                    session = backup
                }
                status = "Backing up"
                let meter = TransferMeter()
                let monitor = Task {
                    while !Task.isCancelled {
                        do { try await Task.sleep(for:.milliseconds(500)) } catch { return }
                        guard !Task.isCancelled else { return }
                        liveSpeeds = meter.sample()
                    }
                }
                defer { monitor.cancel() }
                try await backup.run(meter:meter)
                session = nil
                status = issues.isEmpty ? "Backup complete" : "Finished with issues"
            } catch {
                paused = Task.isCancelled && self.source != nil && self.output != nil
                if !paused { session = nil }
                status = Task.isCancelled ? stopReason : "Backup interrupted"
                if !Task.isCancelled { issues.append(error.localizedDescription); showIssues = true }
            }
        }
    }

    private func disconnected(_ reason: String) {
        session = nil
        paused = false
        cancelJob(reason)
    }

    func stop() {
        cancelJob("Backup stopped")
    }

    private func cancelJob(_ reason: String) {
        if testing { cancelSpeedTest() }
        guard running else { return }
        stopping = true; status = "Stopping…"; stopReason = reason; job?.cancel()
    }
}
