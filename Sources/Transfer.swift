import Foundation
import CryptoKit
import ImageCaptureCore

/// One owner for completion, cancellation and the inactivity timer. Never wait
/// on a stuck device delegate or let a late callback publish a partial file.
final class Transfer: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private var waiter: CheckedContinuation<String?,Error>?
    private var timer: Task<Void,Never>?
    private var handle: Progress?
    private let meter: TransferMeter
    private var received: Int64 = 0
    private var current: Int64 = 0
    private var streaming = false
    private var observedGrowth = false
    private var expected: Int64 = 0
    // Once a transfer starts, only a prolonged stall should interrupt it.
    private static let stallTimeout: Duration = .seconds(60)
    private var lastProgress: ContinuousClock.Instant?
    private var progressCount: Int64 = 0
    private var path: URL?
    private var report: ((Int64) -> Void)?

    init(meter: TransferMeter) { self.meter = meter }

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
                        guard let next = self?.tick(startDeadline) else { return }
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
                        case .camera(let camera):
                            let options: [ICDownloadOption:Any] = [
                                .downloadsDirectoryURL:folder, .saveAsFilename:item.name,
                                .overwrite:false, .deleteAfterSuccessfulDownload:false, .sidecarFiles:false
                            ]
                            let progress = camera.requestDownload(options: options) { [weak self] saved,error in
                                if let error { self?.finish(.failure(error)) }
                                else if saved == item.name { self?.finish(.success(nil)) }
                                else { self?.finish(.failure(Problem("Unexpected download name."))) }
                            }
                            lock.lock()
                            let cancel = done
                            if !done { handle = progress }
                            lock.unlock()
                            if cancel { progress?.cancel() }
                        }
                    } catch { finish(.failure(error)) }
                }
            }
        } onCancel: { self.finish(.failure(CancellationError()), cancel: true) }
    }

    private var finished: Bool { lock.withLock { done } }
    // Sample at the deadline too, in case bytes arrived since the last UI update.
    private func tick(_ startDeadline: ContinuousClock.Instant) -> ContinuousClock.Instant? {
        let (handle,path) = lock.withLock { (self.handle,self.path) }
        let units = handle?.completedUnitCount ?? 0
        let fraction = handle?.fractionCompleted ?? 0
        let length = path.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? NSNumber }?.int64Value ?? 0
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
        let deadline = lastProgress.map { $0 + Self.stallTimeout } ?? startDeadline
        if ContinuousClock.now >= deadline {
            let reason = lastProgress == nil ? "No data received before timeout." : "Transfer stalled for 60 seconds."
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
        guard try fm.attributesOfItem(atPath: source.path)[.type] as? FileAttributeType == .typeRegular,
              fm.createFile(atPath:target.path, contents:nil) else { throw Problem("Cannot open file.") }
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: target)
        defer { try? output.close() }
        var hash = SHA256()
        while !finished, let bytes = try input.read(upToCount: 1024*1024), !bytes.isEmpty {
            let count = Int64(bytes.count)
            guard lock.withLock({ () -> Bool in
                guard !done else { return false }
                observe(read:received + count,written:current)
                return true
            }) else { return }
            try output.write(contentsOf: bytes)
            lock.withLock {
                if !done { observe(read:received,written:current + count) }
            }
            hash.update(data:bytes)
        }
        guard !finished else { return }
        try output.synchronize()
        try output.close()
        finish(.success(hash.finalize().hex))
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
        let continuation = waiter, progress = handle
        waiter = nil; handle = nil; report = nil
        timer?.cancel(); timer = nil
        lock.unlock()
        continuation?.resume(with: result)
        if cancel, let progress {
            DispatchQueue.global(qos:.utility).async { progress.cancel() }
        }
    }
}
