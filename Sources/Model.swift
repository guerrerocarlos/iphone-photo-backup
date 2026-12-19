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
    @Published var sourceState: SourceState = .idle
    @Published private(set) var destinationLost = false
    @Published var catalog = Catalog()
    enum Phase { case idle, preparing, resuming, copying, retrying, stopping, stopped, complete, interrupted }
    @Published var phase: Phase = .idle
    var scanning: Bool { sourceState == .reading }
    var running: Bool {
        switch phase {
        case .preparing, .resuming, .copying, .retrying, .stopping: return true
        default: return false
        }
    }
    var stopping: Bool { phase == .stopping }
    var paused: Bool { phase == .stopped }
    var attempted: Bool { phase != .idle }
    private var session: Backup?
    @Published var showIssues = false
    enum SpeedTarget { case read, write, both }
    enum SpeedPhase: Equatable { case idle, reading, validating, writing(SpeedSample?) }
    @Published private(set) var speedPhase: SpeedPhase = .idle
    @Published var speeds = SpeedReport()
    @Published var liveSpeeds = SpeedReport()
    @Published private(set) var speedError: String?
    private var speedJob: Task<Void,Never>?
    var testing: Bool { speedPhase != .idle }
    var canTestRead: Bool {
        guard source != nil, !running, !testing, total > 0 else { return false }
        return sourceState == .idle || sourceState == .newMedia
    }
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
    var done: Int { copied + existing }
    var total: Int { catalog.items.count }
    var fraction: Double { total == 0 ? 0 : Double(done)/Double(total) }
    var rows: [Activity] { active.map { [$0] + recent } ?? recent }
    var summary: String { "\(copied) copied   ·   \(existing) already saved   ·   \(failed) failed" }

    func start() {
        devices.didLose = { [weak self] in self?.deviceLost($0) }
        devices.status = { [weak self] state in self?.sourceNotice(state) }
        devices.didCatalog = { [weak self] items,id in
            guard let self, self.source?.camera != nil, !self.attempted else { return }
            self.read { try Catalog.camera(items,device:id) }
        }
        devices.start()
    }

    func deviceLost(_ key: String) {
        func affected(_ url: URL?) -> Bool {
            guard let path = url?.path else { return false }
            return path == key || path.hasPrefix(key+"/")
        }
        if source?.id == key || affected(source?.url) {
            disconnected()
            clearRead()
            generation = UUID()
            scan?.cancel()
            sourceState = .disconnected
            source = nil
        }
        if affected(output) {
            disconnected()
            clearWrite()
            output = nil; space = nil
            destinationLost = true
        }
    }

    func sourceNotice(_ state: SourceState) {
        guard source != nil else { return }
        if attempted {
            // A device unlock must not replace an active catalog or a completed summary.
            // Explicitly selecting or refreshing a source resets the phase first.
            if state == .locked { sourceState = .locked }
            else if state == .reading { sourceState = .idle }
            return
        }
        if state == .newMedia && (scanning || sourceState == .locked) { return }
        sourceState = state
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
        destinationLost = false
        output = url.resolvingSymlinksInPath()
        updateSpace()
        if attempted { reset() }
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
        sourceState = .reading
        devices.open(device.camera)
        if let url = device.url { read { try Catalog.disk(url) } }
    }

    private func read(_ load: @escaping () throws -> Catalog) {
        scan?.cancel()
        clearRead()
        sourceState = .reading
        let token = UUID()
        generation = token
        let task = Task.detached(priority:.userInitiated) { try load() }
        scan = task
        Task {
            let result = await task.result
            guard token == generation else { return }
            switch result {
            case .success(let catalog):
                self.catalog = catalog
                issues = catalog.issues
                guard sourceState != .locked else { return }
                sourceState = .idle
                testSpeed(missingOnly:true)
            case .failure(let error): sourceState = .failed(error.localizedDescription)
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
        session = nil; phase = .idle
        active = nil; recent = []; issues = catalog.issues
        copied = 0; existing = 0; failed = 0; bytes = 0
    }

    func event(_ event: Event) {
        switch event {
        case .began(let item,let pass):
            if pass == 1 && phase == .copying { phase = .retrying }
            active = Activity(item)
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
            if !stopping { phase = .retrying }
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
        speedPhase = measureRead ? .reading : measureWrite ? .writing(speeds.read) : .validating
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
        phase = resuming ? .resuming : .preparing
        activity = ProcessInfo.processInfo.beginActivity(options:[.userInitiated,.idleSystemSleepDisabled],reason:"Backing up photos and videos")
        let snapshot = catalog
        job = Task {
            defer {
                if let activity { ProcessInfo.processInfo.endActivity(activity) }
                activity = nil
                job = nil
                active = nil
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
                phase = .copying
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
                phase = .complete
            } catch {
                phase = Task.isCancelled && self.source != nil && self.output != nil ? .stopped : .interrupted
                if !paused { session = nil }
                if !Task.isCancelled { issues.append(error.localizedDescription); showIssues = true }
            }
        }
    }

    private func disconnected() {
        session = nil
        if paused { phase = .interrupted }
        stop()
    }

    func stop() {
        if testing { cancelSpeedTest() }
        guard running else { return }
        phase = .stopping
        job?.cancel()
    }
}
