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
    enum Transport: String { case afc = "AFC", ptp = "PTP" }
    @Published private(set) var transport: Transport?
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
    private(set) var needsSpace = false
    var attempted: Bool { phase != .idle }
    private var session: Backup?
    private var plan: ResumePlan?
    private let stateRoot: URL
    init(stateRoot: URL = .applicationSupportDirectory) { self.stateRoot = stateRoot }
    var recovered: Bool { paused && plan?.restored == true }
    var nextFile: String? { plan?.remaining.first?.name }
    @Published var showIssues = false
    private(set) var failureReport: URL?
    private(set) var retryPass = 0
    enum SpeedTarget { case read, write, both }
    enum SpeedPhase: Equatable { case idle, reading, validating, restoring, writing(SpeedSample?) }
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
    private var forcePTP = false
    private var job: Task<Void,Never>?
    private var generation = UUID()
    private var lastUpdate = ContinuousClock.now
    private var activity: NSObjectProtocol?
    var done: Int { copied + existing }
    var total: Int { catalog.items.count }
    var fraction: Double { total == 0 ? 0 : Double(done)/Double(total) }
    var rows: [Activity] { active.map { [$0] + recent } ?? recent }
    var summary: String { "\(copied) copied   ·   \(existing) already saved   ·   \(failed) failed" }

    func start(alternate: Device? = nil) {
        devices.didLose = { [weak self] in self?.deviceLost($0) }
        devices.status = { [weak self] state in self?.sourceNotice(state) }
        devices.didCatalog = { [weak self] items,id in
            guard let self, self.transport == .ptp, self.source?.camera != nil, !self.attempted else { return }
            self.read { try Catalog.camera(items,device:id) }
        }
        devices.start(alternate:alternate)
    }

    // Consume the launch request once. A normal launch or a selection made
    // while the camera is being discovered must never start a backup.
    private var checkedLaunch = false
    func resumeCameraIfRequested() async {
        guard !checkedLaunch else { return }
        checkedLaunch = true
        let args = CommandLine.arguments
        guard let flag = args.firstIndex(of:"--resume-camera-backup"),
              let path = args.dropFirst(flag + 1).first, path.hasPrefix("/") else { return }
        let destination = URL(fileURLWithPath:path,isDirectory:true)
        let deadline = ContinuousClock.now + .seconds(30)
        while devices.cameras.isEmpty && ContinuousClock.now < deadline {
            guard source == nil, output == nil else { return }
            do { try await Task.sleep(for:.milliseconds(200)) } catch { return }
        }
        guard !Task.isCancelled, source == nil, output == nil,
              devices.cameras.count == 1, let device = devices.cameras.first else { return }
        select(device)
        let limit = ContinuousClock.now + .seconds(180)
        while scanning || sourceState == .locked {
            guard source?.id == device.id, output == nil, ContinuousClock.now < limit else { return }
            do { try await Task.sleep(for:.milliseconds(200)) } catch { return }
        }
        guard source?.id == device.id, output == nil, !attempted else { return }
        await resumeSavedCameraBackup(in:destination)
    }

    func resumeSavedCameraBackup(in destination: URL) async {
        guard !Task.isCancelled, (catalog.sourceID?.hasPrefix("camera:") == true || catalog.sourceID?.hasPrefix("afc:") == true),
              total > 0, !attempted, output == nil else { return }
        await startAfterSpeedCheck(in:destination,requireCheckpoint:true)
    }

    func startAfterSpeedCheck(in destination: URL, requireCheckpoint: Bool) async {
        let token = generation
        setDestination(destination)
        await speedJob?.value
        guard !Task.isCancelled, token == generation, (!requireCheckpoint || recovered), canStart,
              output == destination.resolvingSymlinksInPath() else { return }
        run()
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
            transport = nil
            if catalog.sourceID?.hasPrefix("afc:") == true { catalog = Catalog() }
        }
        if affected(output) {
            disconnected()
            clearWrite()
            output = nil; space = nil
            destinationLost = true
        }
    }

    func sourceNotice(_ state: SourceState) {
        guard let source, transport != .afc else { return }
        if !attempted, !forcePTP, sourceState == .locked, state == .reading, source.preferredAFC != nil {
            select(source)
            return
        }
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
        let resolved = url.resolvingSymlinksInPath()
        if paused && output == resolved { return }
        plan = nil
        clearWrite()
        destinationLost = false
        output = resolved
        updateSpace()
        if attempted { reset() }
        testSpeed(missingOnly:true)
    }

    func select(_ device: Device, usePTP: Bool = false) {
        guard !running else { return }
        generation = UUID()
        scan?.cancel()
        clearRead()
        catalog = Catalog()
        reset()
        source = device
        sourceState = .reading
        transport = nil
        forcePTP = usePTP
        if !usePTP, let preferred = device.preferredAFC {
            // During Refresh keep an already open fallback session until AFC
            // succeeds. A late close callback must not detach the next scan.
            if devices.opened !== device.camera { devices.open(nil) }
            transport = .afc
            read({ try await AFCScan.catalog(load:preferred) }, fallback:device)
        } else { openStandard(device) }
    }

    private func openStandard(_ device:Device) {
        transport = device.camera != nil || device.preferredAFC != nil ? .ptp : nil
        devices.open(device.camera)
        if let load = device.load { read(load) }
        else if let url = device.url { read { try Catalog.disk(url) } }
    }

    private func read(_ load: @escaping () async throws -> Catalog, fallback:Device? = nil) {
        scan?.cancel()
        clearRead()
        plan = nil
        sourceState = .reading
        let token = UUID()
        generation = token
        let task = Task.detached(priority:.userInitiated) { try await load() }
        scan = task
        Task {
            let result = await task.result
            guard token == generation else { return }
            scan = nil
            switch result {
            case .success(let catalog):
                if transport == .afc { devices.open(nil) }
                self.catalog = catalog
                issues = catalog.issues
                guard sourceState != .locked else { return }
                sourceState = .idle
                testSpeed(missingOnly:true)
            case .failure(let error):
                if let fallback { openStandard(fallback) }
                else { sourceState = .failed(error.localizedDescription) }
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
        needsSpace = false
        session = nil; plan = nil; phase = .idle
        active = nil; recent = []; issues = catalog.issues
        failureReport = nil; retryPass = 0
        copied = 0; existing = 0; failed = 0; bytes = 0
    }

    func event(_ event: Event) {
        switch event {
        case .began(let item,let pass):
            if pass != retryPass {
                retryPass = pass
                recent.removeAll { $0.problem }
            }
            if pass > 0 && phase == .copying { phase = .retrying }
            active = Activity(item)
        case .waitingForCamera(let id):
            guard active?.id == id else { return }
            active?.status = "Waiting"
            objectWillChange.send()
            return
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
            if final { failed += 1; issues.append(item.failureDescription(message)) }
            recent.insert(row,at:0)
        case .checkpointError(let reason):
            issues.append("Couldn’t save resume progress on this Mac — " + reason)
        case .failureReport(.success(let file)):
            failureReport = file
        case .failureReport(.failure(let error)):
            issues.append("Couldn’t save the failed files report — " + error.localizedDescription)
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
        let lookup = target == .both && canTestBoth && !attempted && plan == nil && snapshot.sourceID != nil
        let sourceURL = source?.url, destination = output
        let measureRead = target != .write && (!missingOnly || speeds.read == nil)
        let measureWrite = target != .read && (!missingOnly || speeds.write == nil)
        speedPhase = measureRead ? .reading : measureWrite ? .writing(speeds.read) : .validating
        speedJob = Task {
            var result = speeds
            do {
                try Task.checkCancellation()
                var sample = snapshot
                if lookup, let destination {
                    speedPhase = .restoring
                    let load = Task.detached(priority:.userInitiated) { [stateRoot] in
                        let folder = try BackupFolder(destination,source:sourceURL)
                        return try ResumePlan.load(snapshot,folder:folder,state:stateRoot)
                    }
                    let found = try await withTaskCancellationHandler {
                        try await load.value
                    } onCancel: { load.cancel() }
                    try Task.checkCancellation()
                    plan = found
                    if let found, found.restored {
                        restoreCounts(found)
                        phase = .stopped
                        sample = Catalog(items:Array(found.remaining))
                    }
                }
                if measureRead {
                    speedPhase = .reading
                    result.read = try await SpeedCheck.read(sample)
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
                        result.write = try await SpeedCheck.write(sample,destination:folder)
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

    private func restoreCounts(_ saved: ResumePlan) {
        copied = saved.copied
        existing = saved.existing
        bytes = saved.bytes
        failed = saved.issues.count
        issues = catalog.issues + saved.issues
    }

    func run() {
        guard canStart, let output, let source else { return }
        let prepared = plan
        let resuming = paused
        if !resuming { reset() }
        needsSpace = false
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
                    let prepare = Task.detached { [stateRoot] in
                        let migrate = snapshot.sourceID?.hasPrefix("afc:") == true
                        let destination = try Destination(output,source:source.url,receiptRoot:stateRoot,
                                                          reuseByContent:migrate,reserveBytes:migrate ? 5 * 1_073_741_824 : 0)
                        let queue = try prepared ?? ResumePlan.load(snapshot,folder:destination.validated,state:stateRoot)
                        return (destination,queue)
                    }
                    let (destination,queue) = try await withTaskCancellationHandler {
                        try await prepare.value
                    } onCancel: { prepare.cancel() }
                    try Task.checkCancellation()
                    if let queue, queue.restored { restoreCounts(queue) }
                    plan = nil
                    backup = Backup(catalog:snapshot,destination:destination,plan:queue) { [weak self] in self?.event($0) }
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
                needsSpace = error is DestinationFull && !Task.isCancelled && session != nil
                phase = (Task.isCancelled || needsSpace) && self.source != nil && self.output != nil ? .stopped : .interrupted
                if !paused { session = nil }
                if !Task.isCancelled && !needsSpace { issues.append(error.localizedDescription); showIssues = true }
            }
        }
    }

    private func disconnected() {
        plan = nil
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
