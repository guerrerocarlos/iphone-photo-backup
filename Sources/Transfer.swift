import Foundation
import CryptoKit
import ImageCaptureCore

/// Shared by one camera catalog, including Stop / Resume. Order device-wide
/// cancellation before submitting another file, even if requestDownload itself
/// blocks. No camera call runs under the transfer lock or on the UI thread.
final class CameraDownloads: @unchecked Sendable {
    fileprivate let queue = DispatchQueue(label:"camera.download",qos:.utility)
    // Access these only on queue. A cancellation callback can arrive
    // before the USB driver is ready to service the next request.
    fileprivate var recovering = false
    fileprivate var current: Request?
    fileprivate final class Request { var progress: Progress? }

    let recoveryLimit: Duration
    init(recoveryLimit: Duration = .seconds(65)) { self.recoveryLimit = recoveryLimit }

    struct Unresponsive: LocalizedError {
        var errorDescription: String? {
            "The camera did not respond after cancellation. Reconnect it and resume the backup."
        }
    }
}

/// One owner for completion, cancellation and the inactivity timer. Never wait
/// on a stuck device delegate or let a late callback publish a partial file.
final class Transfer: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private var waiter: CheckedContinuation<String?,Error>?
    private var timer: Task<Void,Never>?
    private var handle: Progress?
    private var cancelCamera: (() -> Void)?
    private var waitingUntil: ContinuousClock.Instant?
    private var submittedAt: ContinuousClock.Instant?
    private var waiting: (() -> Void)?
    private let meter: TransferMeter
    private var received: Int64 = 0
    private var current: Int64 = 0
    private var streaming = false
    private var observedGrowth = false
    private var expected: Int64 = 0
    // Once a transfer starts, only a prolonged stall should interrupt it.
    private var stallTimeout: Duration = .seconds(60)
    private var lastProgress: ContinuousClock.Instant?
    private var progressCount: Int64 = 0
    private var path: URL?
    private var report: ((Int64) -> Void)?

    init(meter: TransferMeter, waiting: @escaping () -> Void = {}) {
        self.meter = meter
        self.waiting = waiting
    }

    // Per-attempt high-water marks prevent duplicate ticks and the final size
    // reconciliation from counting the same bytes twice. Called under lock.
    private func observe(read: Int64, written: Int64) {
        let input = max(received, read), output = max(current, written)
        guard input > received || output > current else { return }
        meter.add(read:input - received, written:output - current)
        received = input
        current = output
        lastProgress = .now
    }

    func accountForCompletion(size: Int64) {
        lock.withLock { observe(read:size, written:size) }
    }

    func run(_ item: Media, in folder: URL, timeout: Duration,
             report: @escaping (Int64) -> Void) async throws -> String? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let file = folder.appendingPathComponent(item.name)
                lock.lock()
                if done { lock.unlock(); continuation.resume(throwing: CancellationError()); return }
                let startDeadline = ContinuousClock.now + timeout
                self.report = report
                expected = item.bytes
                if case .file = item.input { streaming = true }
                else { path = file }
                waiter = continuation
                timer = Task.detached { [weak self] in
                    var deadline = startDeadline
                    while !Task.isCancelled {
                        let sample = min(ContinuousClock.now + .milliseconds(250),deadline)
                        do { try await Task.sleep(until:sample,clock:.continuous) } catch { return }
                        guard let next = self?.tick(startDeadline,timeout:timeout) else { return }
                        deadline = next
                    }
                }
                lock.unlock()
                DispatchQueue.global(qos: .utility).async { [self] in
                    guard !finished else { return }
                    do {
                        switch item.input {
                        case .file(let url): try stream(url, file)
                        case .custom(let start): try start(file, self)
                        case .camera(let camera,let downloads):
                            let options: [ICDownloadOption:Any] = [
                                .downloadsDirectoryURL:folder, .saveAsFilename:item.name,
                                .overwrite:false, .deleteAfterSuccessfulDownload:false, .sidecarFiles:false
                            ]
                            let name = item.name
                            requestCameraDownload(on:downloads,cancel:{ camera.device?.cancelDownload() }) { finish in
                                camera.requestDownload(options:options) { saved,error in
                                    if let error { finish(.failure(error)) }
                                    else if saved == name { finish(.success(nil)) }
                                    else { finish(.failure(Problem("Unexpected download name."))) }
                                }
                            }
                        }
                    } catch { finish(.failure(error)) }
                }
            }
        } onCancel: { self.finish(.failure(CancellationError()), cancel: true) }
    }

    func requestCameraDownload(on downloads: CameraDownloads, cancel: @escaping () -> Void,
                               start: @escaping (@escaping (Result<String?,Error>) -> Void) -> Progress?) {
        let request = CameraDownloads.Request()
        lock.lock()
        defer { lock.unlock() }
        guard !done else { return }
        waitingUntil = .now + downloads.recoveryLimit
        cancelCamera = {
            downloads.queue.async {
                guard downloads.current === request else { return }
                downloads.recovering = true
                cancel()
                request.progress?.cancel()
                downloads.current = nil
            }
        }
        downloads.queue.async { [self] in
            lock.lock()
            guard !done else { lock.unlock(); return }
            submittedAt = .now
            if !downloads.recovering { waitingUntil = nil }
            downloads.recovering = false
            downloads.current = request
            lock.unlock()
            let progress = start { [weak self] result in self?.finish(result) }
            request.progress = progress
            lock.withLock { if !done { handle = progress } }
        }
    }

    private var finished: Bool { lock.withLock { done } }
    // Sample at the deadline too, in case bytes arrived since the last UI update.
    private func tick(_ startDeadline: ContinuousClock.Instant, timeout: Duration) -> ContinuousClock.Instant? {
        let (handle,path) = lock.withLock { (self.handle,self.path) }
        let units = handle?.completedUnitCount ?? 0
        let fraction = handle?.fractionCompleted ?? 0
        let size = path.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? NSNumber }?.int64Value
        let length = size ?? 0
        lock.lock()
        guard !done else { lock.unlock(); return nil }
        if !streaming {
            if units > progressCount {
                progressCount = units
                lastProgress = .now
            }
            let estimate = fraction.isFinite ? Int64(Double(expected) * min(1,max(0,fraction))) : 0
            // Image Capture may reserve the full destination length up front.
            // Until completion, only credit that much when progress confirms it.
            if length > 0 && length < expected { observedGrowth = true }
            let reserved = expected > 0 && length >= expected && !observedGrowth
            let staged = reserved ? estimate : length
            observe(read:max(staged,estimate), written:staged)
        }
        // Image Capture serializes USB reads. It may accept the next request
        // immediately but leave it queued behind a cancelled read. Wait for
        // this request's own staging file or progress before starting its
        // clock. A zero-byte file starts the clock, never counts as data.
        if let limit = waitingUntil {
            if submittedAt != nil && (size != nil || lastProgress != nil) {
                waitingUntil = nil
                submittedAt = .now
            } else if ContinuousClock.now >= limit {
                finishLocked(.failure(CameraDownloads.Unresponsive()),cancel:true)
                return nil
            } else {
                let notify = waiting
                waiting = nil
                lock.unlock()
                notify?()
                return limit
            }
        }
        let firstByteDeadline = submittedAt.map { $0 + timeout } ?? startDeadline
        let deadline = lastProgress.map { $0 + stallTimeout } ?? firstByteDeadline
        if ContinuousClock.now >= deadline {
            let reason = lastProgress == nil ? "No data received before timeout." : "Transfer stalled for \(stallTimeout.components.seconds) seconds."
            finishLocked(.failure(Problem(reason)),cancel:true)
            return nil
        }
        let callback = report
        let bytes = received
        lock.unlock()
        callback?(bytes)
        return deadline
    }

    private func stream(_ source: URL, _ target: URL) throws {
        let fm = FileManager.default
        guard try fm.attributesOfItem(atPath: source.path)[.type] as? FileAttributeType == .typeRegular
        else { throw Problem("Cannot open file.") }
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        try stream(to:target,read:{ try input.read(upToCount:1024*1024) })
    }

    // The caller owns the read-only source. Each chunk counts once, even
    // when the destination is visible to the progress sampler.
    func stream(to target: URL, idleLimit: Duration? = nil, read: () throws -> Data?, validate: () throws -> Void = {}) throws {
        let digest = try stageStream(to:target,idleLimit:idleLimit,read:read,validate:validate)
        if let digest { finish(.success(digest)) }
    }

    // For a shared transport, the caller must close and release the source
    // before signaling completion. The next transfer can start immediately.
    func stageStream(to target: URL, idleLimit: Duration?, read: () throws -> Data?,
                     validate: () throws -> Void) throws -> String? {
        guard lock.withLock({
            streaming = true
            if let idleLimit { stallTimeout = idleLimit }
            return !done
        }) else { return nil }
        guard FileManager.default.createFile(atPath:target.path,contents:nil) else { throw Problem("Cannot open file.") }
        let output = try FileHandle(forWritingTo: target)
        defer { try? output.close() }
        var hash = SHA256()
        while !finished, let bytes = try read(), !bytes.isEmpty {
            let count = Int64(bytes.count)
            guard lock.withLock({ () -> Bool in
                guard !done else { return false }
                observe(read:received + count,written:current)
                return true
            }) else { return nil }
            try output.write(contentsOf: bytes)
            lock.withLock {
                if !done { observe(read:received,written:current + count) }
            }
            hash.update(data:bytes)
        }
        guard !finished else { return nil }
        try validate()
        try output.synchronize()
        try output.close()
        return hash.finalize().hex
    }

    func finish(_ result: Result<String?,Error>, cancel: Bool = false) {
        lock.lock()
        guard !done else { lock.unlock(); return }
        finishLocked(result,cancel:cancel)
    }

    // Claim completion before releasing the lock so a concurrent read, Stop
    // or device callback cannot race the timeout decision.
    private func finishLocked(_ result: Result<String?,Error>, cancel: Bool) {
        done = true
        let continuation = waiter
        if cancel { cancelCamera?() }
        cancelCamera = nil
        waiter = nil; handle = nil; report = nil
        timer?.cancel(); timer = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}
